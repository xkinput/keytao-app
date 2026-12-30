use super::*;
use crate::{AppEnv, CoreEvent, EventSink, Platform, package_store::PackageStore};
use serde_json::json;
use std::sync::Arc;

struct Sink;
impl EventSink for Sink {
    fn emit(&self, _: CoreEvent) {}
}

fn fixture() -> (tempfile::TempDir, Arc<Core>) {
    let dir = tempfile::tempdir().unwrap();
    let core = Core::new(
        AppEnv {
            data_dir: dir.path().join("data"),
            cache_dir: dir.path().join("cache"),
            resource_dir: dir.path().join("resources"),
            app_version: "fixture".into(),
            platform: Platform::MacOs,
        },
        Arc::new(Sink),
    )
    .unwrap();
    core.import_legacy_state(
        Some("private-token".into()),
        Some(json!({"id":7,"email":"private@example.invalid"})),
        false,
    )
    .unwrap();
    (dir, core)
}

#[test]
fn hidden_schemes_round_trip_filters_invalid_keys_and_groups_variants() {
    let (_dir, core) = fixture();
    let settings = json!({"hidden_schemes": [
        "xmjd-feiding", "xmjd", "builtin/xmjd", "rime_ice", "easy_en", "wanxiang",
        "rime_mint", "rime_frost", "triple_pinyin_lssp", "txjx", "keytao", "builtin/keytao",
        "local-custom", "../bad", "unknown", 7, null,
    ]});
    let expected = json!({"hidden_schemes": [
        "easy_en", "local-custom", "rime_frost", "rime_ice", "rime_mint", "triple_pinyin_lssp", "txjx",
        "wanxiang", "xmjd",
    ]});
    assert_eq!(sanitize_settings(&settings), expected);
    assert_eq!(sanitize_settings(&expected), expected);
    assert_eq!(
        sanitize_settings(&json!({"hidden_schemes": "txjx"})),
        json!({})
    );
    let saved = set_preferences(&core, None, None, None, Some(settings)).unwrap();
    assert_eq!(saved["settings"], expected);
    let env = core.env().clone();
    drop(core);
    let restarted = Core::new(env, Arc::new(Sink)).unwrap();
    assert_eq!(sync_state(&restarted)["settings"], expected);
    assert_eq!(export_profile(&restarted).unwrap()["settings"], expected);
    let shown = set_preferences(
        &restarted,
        None,
        None,
        None,
        Some(json!({"hidden_schemes": []})),
    )
    .unwrap();
    assert_eq!(shown["settings"], json!({"hidden_schemes": []}));
}

#[test]
fn appearance_sync_round_trip_preserves_theme_adjustments_and_strips_legacy_keys() {
    let (_dir, core) = fixture();
    for adjustments in [
        json!({}),
        json!({"accentColor": "#112233", "cornerRadius": 0.0, "backgroundColor": "#ABCDEF"}),
        json!({
            "cornerRadius": 28.0,
            "fontFamily": "PingFang SC, Noto Sans SC",
            "fontWeight": "bold",
            "fontSize": 22.0,
            "orientation": "vertical"
        }),
    ] {
        let settings = json!({"ime_ui": {"theme_adjustments": adjustments}});
        assert_eq!(sanitize_settings(&settings), settings);
        core.update_state(|state| state.scheme_sync_settings = settings.clone())
            .unwrap();
        let profile = export_profile(&core).unwrap();
        let parsed: SchemeProfile = serde_json::from_value(profile).unwrap();
        assert_eq!(sanitize_profile_settings(&parsed.settings), settings);
    }
    // Invalid values and unknown keys inside theme_adjustments are dropped tolerantly.
    assert_eq!(
        sanitize_profile_settings(&json!({"ime_ui": {
            "theme_adjustments": {
                "accentColor": "not-a-color",
                "backgroundColor": "#12345678",
                "cornerRadius": 99.0,
                "fontSize": 4.0,
                "fontWeight": "giant",
                "orientation": "diagonal",
                "unknownKey": true,
            }
        }})),
        json!({"ime_ui": {"theme_adjustments": {"cornerRadius": 28.0, "fontSize": 10.0}}})
    );
    // Legacy flat look keys are stripped from synced profiles.
    assert_eq!(
        sanitize_profile_settings(&json!({"ime_ui": {
            "color_scheme": "dark",
            "accent_color": "#112233",
            "corner_radius": 8.0,
            "background_color": "#1A2B3C",
            "orientation": "vertical",
            "font_size": 22.0,
            "style_choices_only": true,
        }})),
        json!({"ime_ui": {"color_scheme": "dark"}})
    );
}

#[tokio::test]
async fn scheme_library_preferences_survive_restart_and_cloud_restore() {
    let (dir, core) = fixture();
    let saved = set_preferences(
        &core,
        None,
        None,
        None,
        Some(json!({"scheme_library": {
            "tags": [],
            "order": ["pinyin", "mine", "pinyin", "unknown", 1, "wubi"],
        }})),
    )
    .unwrap();
    let expected = json!({"tags": [], "order": ["pinyin", "mine", "wubi"]});
    assert_eq!(saved["settings"]["scheme_library"], expected);

    let env = core.env().clone();
    drop(core);
    let restarted = Core::new(env, Arc::new(Sink)).unwrap();
    assert_eq!(sync_state(&restarted)["settings"]["scheme_library"], expected);
    assert!(export_profile(&restarted).unwrap()["settings"].get("scheme_library").is_none());

    apply_profile_at(
        &restarted,
        json!({
            "version": 1, "active_scheme": null, "packages": [],
            "settings": {"scheme_library": {"tags": ["builtin"]}},
        }),
        dir.path(),
        "http://127.0.0.1:1",
    )
    .await
    .unwrap();
    assert_eq!(sync_state(&restarted)["settings"]["scheme_library"], expected);
}

#[test]
fn profile_strips_retired_built_in_themes_and_keeps_current_ones() {
    let ui = |id: &str| {
        json!({"ime_ui": {
            "theme_id": id, "color_scheme": "dark", "accent_color": "#007AFF",
            "corner_radius": 15.0, "background_color": "#F9F9F9",
            "orientation": "horizontal", "font_size": 17.0, "embedded_composition": true,
        }})
    };
    for retired in [
        "keytao.system",
        "keytao.standard",
        "keytao.default",
        "keytao.kde",
        "keytao.ios",
        "keytao.celadon",
        "keytao.art-ink",
    ] {
        assert_eq!(
            sanitize_profile_settings(&ui(retired)),
            json!({"ime_ui": {
                "color_scheme": "dark", "embedded_composition": true,
            }}),
            "{retired}"
        );
    }
    for current in [
        "keytao.blank",
        "keytao.peach",
        "keytao.ridge",
        "keytao.liquid-glass",
        "keytao.material-you",
        "keytao.macos",
        "keytao.windows",
        "keytao.gnome",
    ] {
        // Built-in themes carry only theme_id + color_scheme + local behavior flags, never look fields.
        assert_eq!(
            sanitize_profile_settings(&ui(current)),
            json!({"ime_ui": {
                "theme_id": current, "color_scheme": "dark", "embedded_composition": true,
            }}),
            "{current}"
        );
    }
    // Current built-in themes keep theme_id + theme_adjustments + color_scheme + local behavior flags.
    let with_adjustments = json!({"ime_ui": {
        "theme_id": "keytao.blank",
        "color_scheme": "dark",
        "theme_adjustments": {"accentColor": "#D87A32", "cornerRadius": 4.0},
        "accent_color": "#007AFF",
        "embedded_composition": true,
    }});
    assert_eq!(
        sanitize_profile_settings(&with_adjustments),
        json!({"ime_ui": {
            "theme_id": "keytao.blank",
            "color_scheme": "dark",
            "theme_adjustments": {"accentColor": "#D87A32", "cornerRadius": 4.0},
            "embedded_composition": true,
        }})
    );
    // Own themes also keep theme_id + theme_adjustments and drop legacy keys.
    let own = json!({"ime_ui": {
        "theme_id": "my.blank-2",
        "color_scheme": "dark",
        "theme_adjustments": {"accentColor": "#D87A32"},
        "style_choices_only": true,
        "accent_color": "#D87A32",
        "embedded_composition": true,
    }});
    assert_eq!(
        sanitize_profile_settings(&own),
        json!({"ime_ui": {
            "theme_id": "my.blank-2",
            "color_scheme": "dark",
            "theme_adjustments": {"accentColor": "#D87A32"},
            "embedded_composition": true,
        }})
    );
    // Retired built-in themes strip theme_adjustments too so they cannot leak onto default.
    assert_eq!(
        sanitize_profile_settings(&json!({"ime_ui": {
            "theme_id": "keytao.calm",
            "color_scheme": "dark",
            "theme_adjustments": {"accentColor": "#D87A32"},
        }})),
        json!({"ime_ui": {"color_scheme": "dark"}})
    );
    assert_eq!(sanitize_profile_settings(&json!({})), json!({}));
}

#[test]
fn profile_does_not_carry_the_untouched_default_of_an_earlier_version() {
    let ui = |accent: Value| {
        json!({"ime_ui": {"theme_id": "my.current", "color_scheme": "auto",
            "accent_color": accent, "corner_radius": null, "background_color": ""}})
    };
    let theme_id = |input| sanitize_profile_settings(&input)["ime_ui"]["theme_id"].clone();
    assert_eq!(theme_id(ui(Value::Null)), Value::Null);
    assert_eq!(theme_id(ui(json!("#D87A32"))), "my.current");
}

#[test]
fn clipboard_sync_preserves_explicit_values_and_clamps_limits() {
    let settings = json!({"android": {
        "clipboard_history_enabled": false,
        "clipboard_history_limit": -10,
        "clipboard_suggestion_enabled": false,
        "clipboard_suggestion_timeout_sec": 500,
        "clipboard_return_after_paste": false,
        "clipboard_hide_sensitive": false,
    }});
    let mut expected = settings.clone();
    expected["android"]["clipboard_history_limit"] = json!(10);
    expected["android"]["clipboard_suggestion_timeout_sec"] = json!(120);
    assert_eq!(sanitize_settings(&settings), expected);
    assert_eq!(sanitize_settings(&expected), expected);
    assert_eq!(
        sanitize_settings(&json!({"android": {
            "clipboard_history_limit": "50", "clipboard_suggestion_timeout_sec": 5.5,
            "clipboard_history_enabled": null, "clipboard_suggestion_enabled": 0,
            "clipboard_return_after_paste": {}, "clipboard_hide_sensitive": "false",
        }})),
        json!({"android": {
            "clipboard_history_limit": 50, "clipboard_suggestion_timeout_sec": 30,
            "clipboard_history_enabled": true, "clipboard_suggestion_enabled": true,
            "clipboard_return_after_paste": true, "clipboard_hide_sensitive": true,
        }})
    );
    assert_eq!(
        sanitize_settings(&json!({"android": {}})),
        json!({"android": {}})
    );
}

#[test]
fn profile_serialization_excludes_secrets_paths_logs_and_banner_state() {
    let (_dir, core) = fixture();
    core.update_state(|state| {
        state
            .dismissed_scheme_updates
            .insert("xmjd".into(), "banner".into());
        state.scheme_sync_settings = json!({
            "download_source":"gitee", "selected_scheme":"xmjd-feiding",
            "auth_token":"nested-secret", "log_dir":"/private/logs",
            "ime_ui":{"theme_adjustments":{"accentColor":"#112233"},"theme_path":"/private/theme"},
            "android":{"haptics_enabled":true,"device_path":"/private/device"}
        });
    })
    .unwrap();
    let profile = export_profile(&core).unwrap();
    assert_eq!(
        profile,
        json!({
            "version":1,"active_scheme":null,"packages":[],
            "settings":{"download_source":"gitee","selected_scheme":"xmjd-feiding",
                "ime_ui":{"theme_adjustments":{"accentColor":"#112233"}},"android":{"haptics_enabled":true}}
        })
    );
}

#[tokio::test]
async fn custom_git_sources_survive_restart_and_stay_local_to_the_device() {
    let (dir, core) = fixture();
    let settings = json!({"custom_git_schemes":[
        {"scheme_key":"local-default","repo_url":"https://github.com/acme/default","mode":"branch"},
        {"scheme_key":"local-demo","repo_url":"https://github.com/acme/demo","mode":"release","asset_name":"full.zip","display_name":"Demo"},
        {"scheme_key":"local-dev","repo_url":"https://github.com/acme/dev/tree/dev","mode":"branch","branch":"dev"},
        {"scheme_key":"../bad","repo_url":"https://github.com/acme/bad","mode":"release"},
        {"scheme_key":"local-ftp","repo_url":"ftp://example.com/repo","mode":"release"}
    ]});
    let expected = json!({"custom_git_schemes":[
        {"scheme_key":"local-default","repo_url":"https://github.com/acme/default","mode":"branch","branch":null,"asset_name":null,"display_name":null},
        {"scheme_key":"local-demo","repo_url":"https://github.com/acme/demo","mode":"release","branch":null,"asset_name":"full.zip","display_name":"Demo"},
        {"scheme_key":"local-dev","repo_url":"https://github.com/acme/dev/tree/dev","mode":"branch","branch":"dev","asset_name":null,"display_name":null}
    ]});
    assert_eq!(
        set_preferences(&core, None, None, None, Some(settings)).unwrap()["settings"],
        expected
    );
    let profile = export_profile(&core).unwrap();
    assert!(profile["settings"].get("custom_git_schemes").is_none());
    let env = core.env().clone();
    drop(core);

    let restarted = Core::new(env, Arc::new(Sink)).unwrap();
    assert_eq!(sync_state(&restarted)["settings"], expected);
    let remote_profile = json!({
        "version":1,
        "active_scheme":null,
        "packages":[],
        "settings":{"download_source":"github","custom_git_schemes":[]}
    });
    let result = apply_profile_at(&restarted, remote_profile, dir.path(), "http://127.0.0.1:1")
        .await
        .unwrap();
    assert_eq!(
        sync_state(&restarted)["settings"]["custom_git_schemes"],
        expected["custom_git_schemes"]
    );
    assert!(result["settings"].get("custom_git_schemes").is_none());
}

#[test]
fn account_change_clears_private_package_references_but_token_refresh_preserves_them() {
    let (_dir, core) = fixture();
    core.update_state(|state| {
        state.scheme_cloud_ids.insert("xmjd".into(), "1".into());
    })
    .unwrap();
    core.update_state(|state| state.auth_token = Some("refreshed-token".into()))
        .unwrap();
    assert_eq!(
        core.state()
            .scheme_cloud_ids
            .get("xmjd")
            .map(String::as_str),
        Some("1")
    );
    core.update_state(|state| {
        state.user = Some(json!({"id":8}));
    })
    .unwrap();
    assert!(core.state().scheme_cloud_ids.is_empty());
}

#[test]
fn cloud_package_without_reference_keeps_its_source_in_the_profile() {
    let (_dir, core) = fixture();
    let store = PackageStore::new(&core);
    std::fs::create_dir_all(store.package_path("xmjd")).unwrap();
    std::fs::write(
        store.metadata_path("xmjd"),
        json!({
            "key":"xmjd", "scheme_key":"xmjd", "version":"v1",
            "installed_at":0, "installed_at_unix":0, "source":"cloud",
            "origin":null, "files":[], "manifest":{}, "zip_sha256":"a".repeat(64),
        })
        .to_string(),
    )
    .unwrap();
    core.update_state(|state| {
        state.installed_packages.insert(
            "xmjd".into(),
            crate::state::InstalledPackage {
                version: Some("v1".into()),
            },
        );
    })
    .unwrap();
    assert_eq!(
        export_profile(&core).unwrap()["packages"][0]["source"],
        format!("cloud-sha256:{}", "a".repeat(64))
    );
}

#[tokio::test]
async fn apply_preserves_unlisted_packages_and_requires_separate_activation_confirmation() {
    let (dir, core) = fixture();
    core.update_state(|state| {
        for key in ["keytao", "xmjd"] {
            state.installed_packages.insert(
                key.into(),
                crate::state::InstalledPackage {
                    version: Some("v1".into()),
                },
            );
        }
        state.active_scheme = Some("keytao".into());
    })
    .unwrap();
    let profile = json!({"version":1,"active_scheme":"xmjd","packages":[
        {"scheme_key":"xmjd","version":"v1","source":"official"}
    ],"settings":{"download_source":"github"}});
    let result = apply_profile_at(&core, profile, dir.path(), "http://127.0.0.1:1")
        .await
        .unwrap();
    assert_eq!(
        core.state().scheme_sync_settings,
        json!({"download_source":"github"})
    );
    assert_eq!(core.state().installed_packages.len(), 2);
    assert_eq!(core.state().active_scheme.as_deref(), Some("keytao"));
    assert_eq!(result["active_scheme"], "xmjd");
}

#[tokio::test]
async fn package_storage_503_keeps_profile_put_get_working() {
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };
    let (_dir, core) = fixture();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let profile = export_profile(&core).unwrap();
    let expected = profile.clone();
    let task = tokio::spawn(async move {
        let mut requests = Vec::new();
        for (status, body) in [
            (
                "503 Service Unavailable",
                json!({"error":"storage unavailable"}),
            ),
            (
                "200 OK",
                json!({"profile":expected,"updateAt":"2026-11-11T00:00:00Z"}),
            ),
            (
                "200 OK",
                json!({"profile":expected,"updateAt":"2026-11-11T00:00:00Z"}),
            ),
        ] {
            let Ok(Ok((mut stream, _))) =
                tokio::time::timeout(std::time::Duration::from_secs(3), listener.accept()).await
            else {
                break;
            };
            let mut bytes = Vec::new();
            loop {
                let mut buffer = [0; 2048];
                let count = stream.read(&mut buffer).await.unwrap();
                assert_ne!(count, 0);
                bytes.extend_from_slice(&buffer[..count]);
                if let Some(end) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
                    let headers = String::from_utf8_lossy(&bytes[..end]).to_lowercase();
                    let length = headers
                        .lines()
                        .find_map(|line| line.strip_prefix("content-length: "))
                        .map(|v| v.parse::<usize>().unwrap())
                        .unwrap_or(0);
                    if bytes.len() >= end + 4 + length {
                        break;
                    }
                }
            }
            requests.push(String::from_utf8(bytes).unwrap());
            let body = body.to_string();
            stream.write_all(format!("HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).as_bytes()).await.unwrap();
        }
        requests
    });
    let packages = crate::cloud_packages::list_at(&core, &url).await;
    let upload = upload_profile_at(&core, &url).await;
    let download = fetch_profile_at(&core, &url).await;
    let requests = task.await.unwrap();
    assert!(packages.is_err());
    assert!(upload.is_ok(), "{upload:?}");
    assert!(download.is_ok(), "{download:?}");
    assert_eq!(requests.len(), 3);
    assert!(requests[1].starts_with("PUT /api/user/scheme-profile "));
    assert!(requests[2].starts_with("GET /api/user/scheme-profile "));
    let body: Value = serde_json::from_str(requests[1].split("\r\n\r\n").nth(1).unwrap()).unwrap();
    assert_eq!(body, json!({"data":profile}));
}

#[tokio::test]
async fn cloud_reference_for_another_scheme_is_rejected_before_storing() {
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };
    let (dir, core) = fixture();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut request = Vec::new();
        let mut buffer = [0; 4096];
        while !request.ends_with(b"\r\n\r\n") {
            let count = stream.read(&mut buffer).await.unwrap();
            assert_ne!(count, 0, "request ended prematurely");
            request.extend_from_slice(&buffer[..count]);
        }
        let body = json!({"packages":[{"id":1,"schemeKey":"keytao","name":"fixture","version":"v1","size":10,"sha256":"a".repeat(64),"createAt":"2026-11-11T00:00:00Z"}]}).to_string();
        stream.write_all(format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).as_bytes()).await.unwrap();
    });
    let profile = json!({"version":1,"active_scheme":"xmjd","packages":[{"scheme_key":"xmjd","version":"v1","source":"cloud:1"}],"settings":{}});
    let error = apply_profile_at(&core, profile, dir.path(), &url)
        .await
        .unwrap_err();
    task.await.unwrap();
    assert!(error.to_string().contains("来源不匹配"), "{error}");
    assert!(core.state().installed_packages.is_empty());
}

#[tokio::test]
async fn fetch_does_not_overwrite_last_sync_at_and_dirty_state_persists_across_restart() {
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };
    let (dir, core) = fixture();

    // Theme & key sound profile sanitize cleanly and mark profile_dirty on disk.
    let saved = set_preferences(
        &core,
        Some(true),
        None,
        None,
        Some(json!({
            "ime_ui": {
                "theme_id": "keytao.neumorphism",
                "color_scheme": "dark",
                "candidate_panel_max_width": 640.0
            },
            "android": {
                "key_sound_enabled": false,
                "key_sound_profile": "mahjong_thock"
            }
        })),
    )
    .unwrap();
    assert_eq!(saved["profile_dirty"], json!(true));
    assert_eq!(saved["settings"]["ime_ui"]["theme_id"], "keytao.neumorphism");
    assert_eq!(saved["settings"]["android"]["key_sound_profile"], "mahjong_thock");
    assert_eq!(saved["last_sync_at"], Value::Null);

    // Restarting before upload completes preserves profile_dirty = true on disk.
    let env = core.env().clone();
    drop(core);
    let restarted = Core::new(env, Arc::new(Sink)).unwrap();
    assert_eq!(sync_state(&restarted)["profile_dirty"], json!(true));
    assert_eq!(sync_state(&restarted)["last_sync_at"], Value::Null);

    // Fetch returns a remote timestamp, but MUST NOT overwrite last_sync_at or clear dirty.
    let exported = export_profile(&restarted).unwrap();
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server_profile = exported.clone();
    let task = tokio::spawn(async move {
        for body in [
            json!({"profile": server_profile, "updateAt": "2026-12-04T09:00:00Z"}),
            json!({"profile": server_profile, "updateAt": "2026-12-04T10:00:00Z"}),
        ] {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut bytes = Vec::new();
            loop {
                let mut buffer = [0; 2048];
                let count = stream.read(&mut buffer).await.unwrap();
                assert_ne!(count, 0);
                bytes.extend_from_slice(&buffer[..count]);
                if let Some(end) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
                    let headers = String::from_utf8_lossy(&bytes[..end]).to_lowercase();
                    let length = headers
                        .lines()
                        .find_map(|line| line.strip_prefix("content-length: "))
                        .map(|v| v.parse::<usize>().unwrap())
                        .unwrap_or(0);
                    if bytes.len() >= end + 4 + length {
                        break;
                    }
                }
            }
            let payload = body.to_string();
            stream
                .write_all(
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{payload}",
                        payload.len()
                    )
                    .as_bytes(),
                )
                .await
                .unwrap();
        }
    });

    let fetched = fetch_profile_at(&restarted, &url).await.unwrap();
    assert_eq!(fetched["updateAt"], "2026-12-04T09:00:00Z");
    assert_eq!(sync_state(&restarted)["last_sync_at"], Value::Null);
    assert_eq!(sync_state(&restarted)["profile_dirty"], json!(true));

    // Upload succeeds -> records last_sync_at and clears profile_dirty.
    let uploaded = upload_profile_at(&restarted, &url).await.unwrap();
    task.await.unwrap();
    assert_eq!(uploaded["updateAt"], "2026-12-04T10:00:00Z");
    assert_eq!(sync_state(&restarted)["last_sync_at"], "2026-12-04T10:00:00Z");
    assert_eq!(sync_state(&restarted)["profile_dirty"], json!(false));

    // Applying a newer cloud profile with _cloud_update_at records timestamp & clears dirty.
    let mut remote = exported;
    remote["_cloud_update_at"] = json!("2026-12-04T11:30:00Z");
    apply_profile_at(&restarted, remote, dir.path(), "http://127.0.0.1:1")
        .await
        .unwrap();
    assert_eq!(sync_state(&restarted)["last_sync_at"], "2026-12-04T11:30:00Z");
    assert_eq!(sync_state(&restarted)["profile_dirty"], json!(false));
}

#[test]
fn desktop_voice_and_ai_shortcuts_are_excluded_from_synced_settings() {
    let (_dir, core) = fixture();
    let state = set_preferences(
        &core,
        Some(true),
        None,
        None,
        Some(json!({
            "desktop_english_mode": "schema",
            "voiceHotkey": "Control+Alt+v",
            "voiceEngine": "sensevoice",
            "desktop_voice_hotkey": "Control+Alt+v",
            "desktop_voice_engine": "sensevoice",
            "aiAssistantHotkey": "Control+Alt+k",
        })),
    )
    .unwrap();
    assert_eq!(state["settings"], json!({"desktop_english_mode": "schema"}));
    let exported = export_profile(&core).unwrap();
    assert_eq!(exported["settings"], json!({"desktop_english_mode": "schema"}));
    let text = exported.to_string();
    for forbidden in [
        "voiceHotkey",
        "voiceEngine",
        "desktop_voice_hotkey",
        "desktop_voice_engine",
        "aiAssistantHotkey",
    ] {
        assert!(!text.contains(forbidden), "synced profile leaked {forbidden}");
    }
}

#[tokio::test]
async fn shared_profile_sync_state_json_cases() {
    let cases: Vec<Value> =
        serde_json::from_str(include_str!("../fixtures/profile_sync_state_cases.json")).unwrap();
    assert!(!cases.is_empty());
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let (dir, core) = fixture();
        if let Some(account) = case["initial"]["account"].as_i64() {
            core.update_state(|state| {
                state.auth_token = Some(format!("token-{account}"));
                state.user = Some(json!({"id": account}));
            })
            .unwrap();
        }
        let mut snaps: std::collections::HashMap<String, (u64, Option<i64>)> =
            std::collections::HashMap::new();
        let mut uploads: std::collections::HashMap<
            String,
            (Value, Value, u64, Option<i64>, bool),
        > = std::collections::HashMap::new();
        for (idx, step) in case["steps"].as_array().unwrap().iter().enumerate() {
            let ctx = format!("{name} step {idx} ({step})");
            match step["op"].as_str().unwrap() {
                "snapshot" => {
                    let s = sync_state(&core);
                    let rev = s["revision"].as_u64().unwrap();
                    let acc = core.state().authenticated_account_id();
                    snaps.insert(step["save_as"].as_str().unwrap().to_owned(), (rev, acc));
                }
                "set_follow" => {
                    let follow = step["follow"].as_bool().unwrap();
                    set_preferences(&core, Some(follow), None, None, None).unwrap();
                }
                "corrupt_package_meta" => {
                    let key = step["scheme_key"].as_str().unwrap();
                    let store = PackageStore::new(&core);
                    std::fs::create_dir_all(store.package_path(key)).unwrap();
                    std::fs::write(store.metadata_path(key), b"{not valid json").unwrap();
                }
                "set_settings" => {
                    let mut payload = step["settings"].clone();
                    if let Some(dirty) = step.get("sync_dirty").and_then(Value::as_bool) {
                        payload["_sync_dirty"] = json!(dirty);
                    }
                    if let Some(ts) = step.get("ack_sync_at").and_then(Value::as_str) {
                        payload["_ack_sync_at"] = json!(ts);
                    }
                    if let Some(acc) = step.get("ack_account").and_then(Value::as_i64) {
                        payload["_ack_account"] = json!(acc);
                    }
                    if let Some(prof) = step.get("ack_profile") {
                        payload["_ack_profile"] = prof.clone();
                    }
                    if let Some(kind) = step.get("ack_kind").and_then(Value::as_str) {
                        payload["_ack_kind"] = json!(kind);
                    }
                    let res = set_preferences(&core, None, None, None, Some(payload));
                    if step.get("expect_error").and_then(Value::as_bool) == Some(true) {
                        assert!(res.is_err(), "{ctx}: expected error");
                    } else {
                        let res = res.unwrap();
                        if let Some(was_dirty) = step.get("expect_was_dirty").and_then(Value::as_bool) {
                            assert_eq!(res["was_dirty"], json!(was_dirty), "{ctx}");
                        }
                    }
                }
                "meta" => {
                    let mut payload = json!({"_meta_only": true});
                    if let Some(dirty) = step.get("sync_dirty").and_then(Value::as_bool) {
                        payload["_sync_dirty"] = json!(dirty);
                    }
                    if step.get("upload_whole").and_then(Value::as_bool) == Some(true) {
                        payload["_upload_whole"] = json!(true);
                    }
                    if let Some(ts) = step.get("ack_sync_at").and_then(Value::as_str) {
                        payload["_ack_sync_at"] = json!(ts);
                    }
                    if let Some(acc) = step.get("ack_account").and_then(Value::as_i64) {
                        payload["_ack_account"] = json!(acc);
                    }
                    if let Some(prof) = step.get("ack_profile") {
                        payload["_ack_profile"] = prof.clone();
                    }
                    if let Some(kind) = step.get("ack_kind").and_then(Value::as_str) {
                        payload["_ack_kind"] = json!(kind);
                    }
                    let res = set_preferences(&core, None, None, None, Some(payload));
                    if step.get("expect_error").and_then(Value::as_bool) == Some(true) {
                        assert!(res.is_err(), "{ctx}: expected error");
                    } else {
                        let res = res.unwrap();
                        if let Some(was_dirty) = step.get("expect_was_dirty").and_then(Value::as_bool) {
                            assert_eq!(res["was_dirty"], json!(was_dirty), "{ctx}");
                        }
                    }
                }
                "change_active_scheme" => {
                    let scheme = step["scheme"].as_str().map(str::to_owned);
                    core.update_state(|state| state.active_scheme = scheme)
                        .unwrap();
                }
                "install_package" => {
                    let key = step["scheme_key"].as_str().unwrap().to_owned();
                    let version = step["version"].as_str().map(str::to_owned);
                    let from_sync = step.get("from_sync").and_then(Value::as_bool).unwrap_or(false);
                    core.update_state_with_post(
                        |state| {
                            state
                                .installed_packages
                                .insert(key.clone(), crate::state::InstalledPackage { version });
                        },
                        |before, next, ()| {
                            if from_sync {
                                next.scheme_profile_dirty = before.scheme_profile_dirty;
                                if next.last_local_profile.is_some() {
                                    let raw_local =
                                        export_raw_local_profile_from_state(&core, next)?;
                                    profile_parts::put_part_in_base(
                                        &mut next.last_local_profile,
                                        &raw_local,
                                        &format!("package:{key}"),
                                    );
                                }
                            }
                            Ok(())
                        },
                    )
                    .unwrap();
                }
                "switch_account" => {
                    let account = step["account"].as_i64().unwrap();
                    core.update_state(|state| {
                        state.auth_token = Some(format!("token-{account}"));
                        state.user = Some(json!({"id": account}));
                    })
                    .unwrap();
                }
                "logout" => {
                    core.clear_auth().unwrap();
                }
                "ack" => {
                    let (rev, acc) = snaps[step["from"].as_str().unwrap()];
                    let omit_account = step
                        .get("omit_account")
                        .and_then(Value::as_bool)
                        .unwrap_or(false);
                    let mut payload = json!({
                        "_meta_only": true,
                        "_ack_revision": rev,
                    });
                    if let Some(ts) = step.get("sync_at").and_then(Value::as_str) {
                        payload["_ack_sync_at"] = json!(ts);
                    }
                    if !omit_account
                        && let Some(acc) = acc
                    {
                        payload["_ack_account"] = json!(acc);
                    }
                    if let Some(prof) = step.get("ack_profile") {
                        payload["_ack_profile"] = prof.clone();
                    }
                    let res = set_preferences(&core, None, None, None, Some(payload)).unwrap();
                    if let Some(was_dirty) = step.get("expect_was_dirty").and_then(Value::as_bool) {
                        assert_eq!(res["was_dirty"], json!(was_dirty), "{ctx}");
                    }
                }
                "upload_begin" => {
                    let state = core.state();
                    let raw_local = export_raw_local_profile_from_state(&core, &state).unwrap();
                    let merged = merge(
                        core.env().platform,
                        &raw_local,
                        state.last_local_profile.as_ref(),
                        state.last_cloud_profile.as_ref(),
                        state.upload_whole_profile,
                    );
                    uploads.insert(
                        step["save_as"].as_str().unwrap().to_owned(),
                        (
                            raw_local,
                            merged,
                            state.scheme_profile_revision.get(),
                            state.authenticated_account_id(),
                            state.upload_whole_profile,
                        ),
                    );
                }
                "upload_finish" => {
                    let (raw_local, merged, rev, acc, was_whole) =
                        uploads[step["from"].as_str().unwrap()].clone();
                    let ts = step.get("sync_at").and_then(Value::as_str).map(str::to_owned);
                    core.update_state(|state| {
                        if acc.is_none() || state.authenticated_account_id() != acc {
                            return;
                        }
                        if was_whole {
                            state.upload_whole_profile = false;
                        }
                        state.pending_apply = None;
                        if let Some(ts) = ts.as_deref() {
                            state.last_scheme_sync_at = Some(ts.to_owned());
                            state.last_cloud_profile = Some(merged.clone());
                            state.last_local_profile = Some(raw_local.clone());
                        }
                        if state.scheme_profile_revision.get() == rev {
                            state.scheme_profile_dirty = false;
                        }
                    })
                    .unwrap();
                }
                "apply" => {
                    let mut profile = json!({
                        "version": 1,
                        "active_scheme": step.get("active_scheme").cloned().unwrap_or(Value::Null),
                        "packages": step.get("packages").cloned().unwrap_or_else(|| json!([])),
                        "settings": step["settings"].clone(),
                    });
                    if let Some(offer) = step.get("offer") {
                        profile["_offer"] = offer.clone();
                    }
                    if let Some(tag) = step.get("base_from").and_then(Value::as_str) {
                        profile["_base_revision"] = json!(snaps[tag].0);
                    }
                    if let Some(ts) = step.get("sync_at").and_then(Value::as_str) {
                        profile["_cloud_update_at"] = json!(ts);
                    }
                    if step.get("packages_only").and_then(Value::as_bool) == Some(true) {
                        profile["_packages_only"] = json!(true);
                    }
                    apply_profile_at(&core, profile, dir.path(), "http://127.0.0.1:1")
                        .await
                        .unwrap();
                }
                "assert" => {
                    let mem = sync_state(&core);
                    let disk = crate::AppState::load(&core.env().data_dir).unwrap();
                    assert_eq!(
                        disk.last_cloud_profile.is_some(),
                        disk.last_local_profile.is_some(),
                        "{ctx}: invariant seen iff base violated"
                    );
                    let expected_dirty = step["dirty"].as_bool().unwrap();
                    let expected_sync_at = step["last_sync_at"].as_str().map(str::to_owned);
                    assert_eq!(mem["profile_dirty"], json!(expected_dirty), "{ctx}");
                    assert_eq!(disk.scheme_profile_dirty, expected_dirty, "{ctx} (disk)");
                    assert_eq!(
                        mem["last_sync_at"].as_str().map(str::to_owned),
                        expected_sync_at,
                        "{ctx}"
                    );
                    assert_eq!(disk.last_scheme_sync_at, expected_sync_at, "{ctx} (disk)");
                    if let Some(expected_whole) = step.get("upload_whole_profile").and_then(Value::as_bool) {
                        assert_eq!(disk.upload_whole_profile, expected_whole, "{ctx} (disk whole)");
                    }
                    if let Some(expected_pending) = step.get("pending_apply") {
                        assert_eq!(&mem["pending_apply"], expected_pending, "{ctx}");
                        let disk_pending = serde_json::to_value(&disk.pending_apply).unwrap();
                        assert_eq!(&disk_pending, expected_pending, "{ctx} (disk pending)");
                    }
                    if let Some(expected_seen) = step.get("last_cloud_profile") {
                        assert_eq!(&mem["last_cloud_profile"], expected_seen, "{ctx}");
                        let disk_seen = disk.last_cloud_profile.unwrap_or(Value::Null);
                        assert_eq!(&disk_seen, expected_seen, "{ctx} (disk)");
                    }
                    if let Some(expected_base) = step.get("last_local_profile") {
                        assert!(mem.get("last_local_profile").is_none(), "{ctx}: base must not be in sync_state");
                        let disk_base = disk.last_local_profile.unwrap_or(Value::Null);
                        assert_eq!(&disk_base, expected_base, "{ctx} (disk base)");
                    }
                    if let Some(expected_settings) = step.get("settings") {
                        assert_eq!(&mem["settings"], expected_settings, "{ctx}");
                        assert_eq!(&disk.scheme_sync_settings, expected_settings, "{ctx} (disk)");
                    }
                    let rev = mem["revision"].as_u64().unwrap();
                    if let Some(tag) = step.get("revision_gt").and_then(Value::as_str) {
                        assert!(rev > snaps[tag].0, "{ctx}: rev {rev} not > {}", snaps[tag].0);
                    }
                    if let Some(tag) = step.get("revision_eq").and_then(Value::as_str) {
                        assert_eq!(rev, snaps[tag].0, "{ctx}");
                    }
                }
                other => panic!("unknown step op {other} in {ctx}"),
            }
        }
    }
}

struct DirModeGuard {
    #[cfg(unix)]
    path: std::path::PathBuf,
    #[cfg(windows)]
    _held: std::fs::File,
}

impl DirModeGuard {
    fn read_only(path: &std::path::Path) -> Self {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o555)).unwrap();
            Self {
                path: path.to_path_buf(),
            }
        }
        #[cfg(windows)]
        {
            use std::os::windows::fs::OpenOptionsExt;
            use windows::Win32::Storage::FileSystem::FILE_SHARE_READ;
            // Directory read-only bits do not block file creation on Windows; holding
            // app-state.json without write/delete sharing makes `AppState::save` fail.
            let file = std::fs::OpenOptions::new()
                .read(true)
                .share_mode(FILE_SHARE_READ.0)
                .open(path.join(crate::state::STATE_FILE))
                .unwrap();
            Self { _held: file }
        }
    }
}

#[cfg(unix)]
impl Drop for DirModeGuard {
    fn drop(&mut self) {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&self.path, std::fs::Permissions::from_mode(0o755));
    }
}

fn minimal_package_zip() -> (Vec<u8>, String) {
    use sha2::{Digest, Sha256};
    use std::io::Write;
    let mut cursor = std::io::Cursor::new(Vec::new());
    {
        let mut zip = zip::ZipWriter::new(&mut cursor);
        zip.start_file("xmjd.schema.yaml", zip::write::SimpleFileOptions::default())
            .unwrap();
        zip.write_all(b"schema:\n  schema_id: xmjd\n").unwrap();
        zip.finish().unwrap();
    }
    let bytes = cursor.into_inner();
    let sha = format!("{:x}", Sha256::digest(&bytes));
    (bytes, sha)
}

async fn read_http_request(stream: &mut tokio::net::TcpStream) -> String {
    use tokio::io::AsyncReadExt;
    let mut bytes = Vec::new();
    loop {
        let mut buffer = [0; 2048];
        let count = stream.read(&mut buffer).await.unwrap();
        assert_ne!(count, 0, "HTTP request ended early");
        bytes.extend_from_slice(&buffer[..count]);
        if let Some(end) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
            let headers = String::from_utf8_lossy(&bytes[..end]).to_lowercase();
            let length = headers
                .lines()
                .find_map(|line| line.strip_prefix("content-length: "))
                .map(|v| v.parse::<usize>().unwrap())
                .unwrap_or(0);
            if bytes.len() >= end + 4 + length {
                break;
            }
        }
    }
    String::from_utf8_lossy(&bytes).into_owned()
}

#[tokio::test]
async fn profile_sync_moment_phase_matrix_persists_to_disk() {
    use tokio::{io::AsyncWriteExt, net::TcpListener, sync::oneshot};

    #[derive(Clone, Copy, Debug)]
    enum Moment {
        None,
        Change,
        AccountChange,
        Logout,
        FailedRequest,
        FailedWrite,
    }

    const INITIAL_SYNC_AT: &str = "2026-12-28T00:00:00Z";
    const NEW_SYNC_AT: &str = "2026-12-29T10:00:00Z";

    fn setup_dirty_account() -> (tempfile::TempDir, Arc<Core>) {
        let (dir, core) = fixture();
        core.update_state(|state| {
            state.last_scheme_sync_at = Some(INITIAL_SYNC_AT.into());
        })
        .unwrap();
        set_preferences(
            &core,
            Some(true),
            None,
            None,
            Some(json!({"selected_scheme": "xmjd"})),
        )
        .unwrap();
        assert!(crate::AppState::load(&core.env().data_dir).unwrap().scheme_profile_dirty);
        (dir, core)
    }

    // 1. Phase: during upload (all 5 moments + baseline)
    for moment in [
        Moment::None,
        Moment::Change,
        Moment::AccountChange,
        Moment::Logout,
        Moment::FailedRequest,
        Moment::FailedWrite,
    ] {
        let (_dir, core) = setup_dirty_account();
        let exported = export_profile(&core).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let (arrived_tx, arrived_rx) = oneshot::channel::<()>();
        let (release_tx, release_rx) = oneshot::channel::<()>();
        let status = if matches!(moment, Moment::FailedRequest) {
            "500 Internal Server Error"
        } else {
            "200 OK"
        };
        let body = if matches!(moment, Moment::FailedRequest) {
            json!({"error": "server failed"}).to_string()
        } else {
            json!({"profile": exported, "updateAt": NEW_SYNC_AT}).to_string()
        };
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let _ = read_http_request(&mut stream).await;
            let _ = arrived_tx.send(());
            let _ = release_rx.await;
            let resp = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            stream.write_all(resp.as_bytes()).await.unwrap();
        });

        let core_upload = Arc::clone(&core);
        let url_upload = url.clone();
        let upload_task = tokio::spawn(async move { upload_profile_at(&core_upload, &url_upload).await });
        arrived_rx.await.unwrap();

        let mut _ro_guard = None;
        match moment {
            Moment::None | Moment::FailedRequest => {}
            Moment::Change => {
                set_preferences(
                    &core,
                    None,
                    None,
                    None,
                    Some(json!({"selected_scheme": "txjx"})),
                )
                .unwrap();
            }
            Moment::AccountChange => {
                core.update_state(|state| {
                    state.auth_token = Some("token-8".into());
                    state.user = Some(json!({"id": 8}));
                })
                .unwrap();
            }
            Moment::Logout => {
                core.clear_auth().unwrap();
            }
            Moment::FailedWrite => {
                _ro_guard = Some(DirModeGuard::read_only(&core.env().data_dir));
            }
        }
        let _ = release_tx.send(());
        let result = upload_task.await.unwrap();
        server.await.unwrap();
        drop(_ro_guard);

        let disk = crate::AppState::load(&core.env().data_dir).unwrap();
        let label = format!("during upload / {moment:?}");
        match moment {
            Moment::None => {
                let value = result.expect(&label);
                assert_eq!(value["dirty"], json!(false), "{label}");
                assert_eq!(value["account_changed"], json!(false), "{label}");
                assert!(!disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at.as_deref(), Some(NEW_SYNC_AT), "{label}");
            }
            Moment::Change => {
                let value = result.expect(&label);
                assert_eq!(value["dirty"], json!(true), "{label}");
                assert_eq!(value["account_changed"], json!(false), "{label}");
                assert!(disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at.as_deref(), Some(NEW_SYNC_AT), "{label}");
                assert_eq!(disk.scheme_sync_settings["selected_scheme"], "txjx", "{label}");
            }
            Moment::AccountChange => {
                let value = result.expect(&label);
                assert_eq!(value["account_changed"], json!(true), "{label}");
                assert_eq!(value["dirty"], json!(false), "{label}");
                assert_eq!(disk.user.as_ref().unwrap()["id"], 8, "{label}");
                assert!(!disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at, None, "{label}");
            }
            Moment::Logout => {
                let value = result.expect(&label);
                assert_eq!(value["account_changed"], json!(true), "{label}");
                assert_eq!(value["dirty"], json!(false), "{label}");
                assert_eq!(disk.user, None, "{label}");
                assert!(!disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at, None, "{label}");
            }
            Moment::FailedRequest | Moment::FailedWrite => {
                assert!(result.is_err(), "{label}: expected error, got {result:?}");
                assert!(disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at.as_deref(), Some(INITIAL_SYNC_AT), "{label}");
            }
        }
    }

    // 2. Phase: between fetch and acknowledge (all 5 moments + baseline)
    for moment in [
        Moment::None,
        Moment::Change,
        Moment::AccountChange,
        Moment::Logout,
        Moment::FailedRequest,
        Moment::FailedWrite,
    ] {
        let (_dir, core) = setup_dirty_account();
        let exported = export_profile(&core).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let status = if matches!(moment, Moment::FailedRequest) {
            "500 Internal Server Error"
        } else {
            "200 OK"
        };
        let body = if matches!(moment, Moment::FailedRequest) {
            json!({"error": "fetch failed"}).to_string()
        } else {
            json!({"profile": exported, "updateAt": NEW_SYNC_AT}).to_string()
        };
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let _ = read_http_request(&mut stream).await;
            let resp = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            stream.write_all(resp.as_bytes()).await.unwrap();
        });

        let fetched = fetch_profile_at(&core, &url).await;
        server.await.unwrap();
        let label = format!("between fetch and acknowledge / {moment:?}");
        if matches!(moment, Moment::FailedRequest) {
            assert!(fetched.is_err(), "{label}");
            let disk = crate::AppState::load(&core.env().data_dir).unwrap();
            assert!(disk.scheme_profile_dirty, "{label}");
            assert_eq!(disk.last_scheme_sync_at.as_deref(), Some(INITIAL_SYNC_AT), "{label}");
            continue;
        }
        let fetched = fetched.expect(&label);
        let rev_before_export = sync_state(&core)["revision"].as_u64().unwrap();
        let account_before = core.state().authenticated_account_id().unwrap();
        let _local = export_profile(&core).unwrap();

        let mut _ro_guard = None;
        match moment {
            Moment::None | Moment::FailedRequest => {}
            Moment::Change => {
                set_preferences(
                    &core,
                    None,
                    None,
                    None,
                    Some(json!({"selected_scheme": "txjx"})),
                )
                .unwrap();
            }
            Moment::AccountChange => {
                core.update_state(|state| {
                    state.auth_token = Some("token-8".into());
                    state.user = Some(json!({"id": 8}));
                })
                .unwrap();
            }
            Moment::Logout => {
                core.clear_auth().unwrap();
            }
            Moment::FailedWrite => {
                _ro_guard = Some(DirModeGuard::read_only(&core.env().data_dir));
            }
        }

        let ack_result = set_preferences(
            &core,
            None,
            None,
            None,
            Some(json!({
                "_meta_only": true,
                "_ack_sync_at": fetched["updateAt"],
                "_ack_revision": rev_before_export,
                "_ack_account": account_before,
            })),
        );
        drop(_ro_guard);

        let disk = crate::AppState::load(&core.env().data_dir).unwrap();
        match moment {
            Moment::None => {
                let value = ack_result.expect(&label);
                assert_eq!(value["profile_dirty"], json!(false), "{label}");
                assert!(!disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at.as_deref(), Some(NEW_SYNC_AT), "{label}");
            }
            Moment::Change => {
                let value = ack_result.expect(&label);
                assert_eq!(value["profile_dirty"], json!(true), "{label}");
                assert!(disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at.as_deref(), Some(NEW_SYNC_AT), "{label}");
            }
            Moment::AccountChange => {
                let value = ack_result.expect(&label);
                assert_eq!(value["profile_dirty"], json!(false), "{label}");
                assert_eq!(disk.user.as_ref().unwrap()["id"], 8, "{label}");
                assert!(!disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at, None, "{label}");
            }
            Moment::Logout => {
                let value = ack_result.expect(&label);
                assert_eq!(value["profile_dirty"], json!(false), "{label}");
                assert_eq!(disk.user, None, "{label}");
                assert!(!disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at, None, "{label}");
            }
            Moment::FailedWrite => {
                assert!(ack_result.is_err(), "{label}");
                assert!(disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at.as_deref(), Some(INITIAL_SYNC_AT), "{label}");
            }
            Moment::FailedRequest => unreachable!(),
        }
    }

    // 3. Phase: during apply (with a real cloud package install; all 5 moments + baseline)
    let (zip_bytes, zip_sha) = minimal_package_zip();
    for moment in [
        Moment::None,
        Moment::Change,
        Moment::AccountChange,
        Moment::Logout,
        Moment::FailedRequest,
        Moment::FailedWrite,
    ] {
        let (dir, core) = fixture();
        core.update_state(|state| {
            state.follow_account_sync = true;
            state.last_scheme_sync_at = Some(INITIAL_SYNC_AT.into());
        })
        .unwrap();
        let user_root = dir.path().join("rime");
        std::fs::create_dir_all(&user_root).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let url = format!("http://{addr}");
        let (arrived_tx, arrived_rx) = oneshot::channel::<()>();
        let (release_tx, release_rx) = oneshot::channel::<()>();
        let zip_clone = zip_bytes.clone();
        let sha_clone = zip_sha.clone();
        let fail_req = matches!(moment, Moment::FailedRequest);
        let server = tokio::spawn(async move {
            let mut arrived_tx = Some(arrived_tx);
            let mut release_rx = Some(release_rx);
            // apply_profile_at requests: 1) list packages, 2) download_at list packages,
            // 3) 302 download_url, 4) GET /pkg.zip
            for _ in 0..4 {
                let Ok(Ok((mut stream, _))) = tokio::time::timeout(
                    std::time::Duration::from_secs(3),
                    listener.accept(),
                )
                .await
                else {
                    break;
                };
                let req = read_http_request(&mut stream).await;
                let path = req
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().nth(1))
                    .unwrap_or("");
                if path == "/api/user/scheme-packages" {
                    let body = json!({"packages":[{
                        "id": 1,
                        "schemeKey": "xmjd",
                        "name": "xmjd",
                        "version": "v1",
                        "size": zip_clone.len(),
                        "sha256": sha_clone,
                        "createAt": "2026-12-28T00:00:00Z",
                    }]})
                    .to_string();
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                        body.len()
                    );
                    stream.write_all(resp.as_bytes()).await.unwrap();
                } else if path == "/api/user/scheme-packages/1" {
                    let loc = format!("http://{addr}/pkg.zip");
                    let resp = format!(
                        "HTTP/1.1 302 Found\r\nLocation: {loc}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    );
                    stream.write_all(resp.as_bytes()).await.unwrap();
                } else if path == "/pkg.zip" {
                    if let Some(tx) = arrived_tx.take() {
                        let _ = tx.send(());
                    }
                    if let Some(rx) = release_rx.take() {
                        let _ = rx.await;
                    }
                    if fail_req {
                        let resp = "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
                        stream.write_all(resp.as_bytes()).await.unwrap();
                    } else {
                        let header = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            zip_clone.len()
                        );
                        stream.write_all(header.as_bytes()).await.unwrap();
                        stream.write_all(&zip_clone).await.unwrap();
                    }
                }
            }
        });

        let remote_profile = json!({
            "version": 1,
            "active_scheme": "xmjd",
            "packages": [{"scheme_key": "xmjd", "version": "v1", "source": "cloud:1"}],
            "settings": {"selected_scheme": "xmjd", "download_source": "github"},
            "_cloud_update_at": NEW_SYNC_AT,
        });
        let core_apply = Arc::clone(&core);
        let root_apply = user_root.clone();
        let url_apply = url.clone();
        let apply_task = tokio::spawn(async move {
            apply_profile_at(&core_apply, remote_profile, &root_apply, &url_apply).await
        });
        arrived_rx.await.unwrap();

        let mut _ro_guard = None;
        match moment {
            Moment::None | Moment::FailedRequest => {}
            Moment::Change => {
                set_preferences(
                    &core,
                    None,
                    None,
                    None,
                    Some(json!({"selected_scheme": "txjx"})),
                )
                .unwrap();
            }
            Moment::AccountChange => {
                core.update_state(|state| {
                    state.auth_token = Some("token-8".into());
                    state.user = Some(json!({"id": 8}));
                })
                .unwrap();
            }
            Moment::Logout => {
                core.clear_auth().unwrap();
            }
            Moment::FailedWrite => {
                _ro_guard = Some(DirModeGuard::read_only(&core.env().data_dir));
            }
        }
        let _ = release_tx.send(());
        let result = apply_task.await.unwrap();
        server.await.unwrap();
        drop(_ro_guard);

        let disk = crate::AppState::load(&core.env().data_dir).unwrap();
        let label = format!("during apply / {moment:?}");
        match moment {
            Moment::None => {
                let value = result.expect(&label);
                assert_eq!(value["dirty"], json!(false), "{label}");
                assert_eq!(value["account_changed"], json!(false), "{label}");
                assert!(!disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at.as_deref(), Some(NEW_SYNC_AT), "{label}");
                assert!(disk.installed_packages.contains_key("xmjd"), "{label}");
            }
            Moment::Change => {
                let value = result.expect(&label);
                assert_eq!(value["dirty"], json!(true), "{label}");
                assert_eq!(value["account_changed"], json!(false), "{label}");
                assert!(disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at.as_deref(), Some(NEW_SYNC_AT), "{label}");
                assert!(disk.installed_packages.contains_key("xmjd"), "{label}");
            }
            Moment::AccountChange => {
                assert!(result.is_err(), "{label}: expected permission error on account switch");
                assert_eq!(disk.user.as_ref().unwrap()["id"], 8, "{label}");
                assert!(!disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at, None, "{label}");
                assert!(!disk.installed_packages.contains_key("xmjd"), "{label}");
            }
            Moment::Logout => {
                assert!(result.is_err(), "{label}: expected permission error on logout");
                assert_eq!(disk.user, None, "{label}");
                assert!(!disk.scheme_profile_dirty, "{label}");
                assert_eq!(disk.last_scheme_sync_at, None, "{label}");
                assert!(!disk.installed_packages.contains_key("xmjd"), "{label}");
            }
            Moment::FailedRequest | Moment::FailedWrite => {
                assert!(result.is_err(), "{label}: expected error, got {result:?}");
                assert!(!disk.scheme_profile_dirty, "{label}: failed apply must leave no dirty trace");
                assert_eq!(disk.scheme_sync_settings, Value::Null, "{label}: failed apply must leave settings untouched");
                assert_eq!(disk.last_scheme_sync_at.as_deref(), Some(INITIAL_SYNC_AT), "{label}");
            }
        }
    }
}

fn test_jwt_for(id: i64, iat: u64, exp: u64) -> String {
    let source = json!({"id": id, "iat": iat, "exp": exp}).to_string();
    let alphabet = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut output = String::new();
    let mut bits = 0u32;
    let mut count = 0;
    for byte in source.bytes() {
        bits = (bits << 8) | u32::from(byte);
        count += 8;
        while count >= 6 {
            count -= 6;
            output.push(alphabet[((bits >> count) & 63) as usize] as char);
        }
    }
    if count > 0 {
        output.push(alphabet[((bits << (6 - count)) & 63) as usize] as char);
    }
    format!("e30.{output}.sig")
}

#[tokio::test]
async fn upload_401_account_switch_during_refresh_never_sends_a_with_b_token() {
    use std::sync::{
        Arc, Mutex,
        atomic::{AtomicUsize, Ordering},
    };
    use tokio::{io::AsyncWriteExt, net::TcpListener};

    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let tok_a1 = test_jwt_for(7, now.saturating_sub(60), now + 3600);
    let tok_a2 = test_jwt_for(7, now, now + 7200);
    let tok_b = test_jwt_for(8, now, now + 3600);

    let (_dir, core) = fixture();
    core.update_state(|state| {
        state.auth_token = Some(tok_a1.clone());
        state.user = Some(json!({"id": 7}));
    })
    .unwrap();
    set_preferences(&core, Some(true), None, None, Some(json!({"selected_scheme": "xmjd"})))
        .unwrap();

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let seen: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
    let put_count = Arc::new(AtomicUsize::new(0));
    let refresh_count = Arc::new(AtomicUsize::new(0));
    let core_srv = Arc::clone(&core);
    let seen_srv = Arc::clone(&seen);
    let put_srv = Arc::clone(&put_count);
    let refresh_srv = Arc::clone(&refresh_count);
    let tok_a2_srv = tok_a2.clone();
    let tok_b_srv = tok_b.clone();

    let server = tokio::spawn(async move {
        for _ in 0..3 {
            let Ok(Ok((mut stream, _))) =
                tokio::time::timeout(std::time::Duration::from_millis(600), listener.accept()).await
            else {
                break;
            };
            let req = read_http_request(&mut stream).await;
            seen_srv.lock().unwrap().push(req.clone());
            let (status, body) = if req.starts_with("PUT /api/user/scheme-profile ") {
                put_srv.fetch_add(1, Ordering::SeqCst);
                ("401 Unauthorized", json!({"error": "expired"}).to_string())
            } else if req.starts_with("POST /api/auth/refresh ") {
                refresh_srv.fetch_add(1, Ordering::SeqCst);
                // Switch account A (id=7) -> B (id=8) while refresh is in flight.
                core_srv
                    .update_state(|state| {
                        state.auth_token = Some(tok_b_srv.clone());
                        state.user = Some(json!({"id": 8}));
                    })
                    .unwrap();
                ("200 OK", json!({"token": tok_a2_srv}).to_string())
            } else {
                panic!("unexpected request: {req}");
            };
            let resp = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            stream.write_all(resp.as_bytes()).await.unwrap();
        }
    });

    let err = upload_profile_at(&core, &url).await.unwrap_err();
    server.await.unwrap();
    assert!(matches!(err, CoreError::Permission(_)), "expected Permission, got {err:?}");
    assert_eq!(put_count.load(Ordering::SeqCst), 1, "attempt 1 must not send");
    assert_eq!(refresh_count.load(Ordering::SeqCst), 1);
    let reqs = seen.lock().unwrap();
    assert!(
        reqs.iter().all(|r| !r.contains(&tok_b)),
        "account A upload must never use account B's token"
    );
    let disk = crate::AppState::load(&core.env().data_dir).unwrap();
    assert_eq!(disk.user.as_ref().unwrap()["id"], 8);
    assert_eq!(disk.auth_token.as_deref(), Some(tok_b.as_str()));
    assert_eq!(disk.last_scheme_sync_at, None);
    assert!(!disk.scheme_profile_dirty);
}

#[tokio::test]
async fn upload_401_account_switch_during_put_stops_before_refresh() {
    use std::sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    };
    use tokio::{io::AsyncWriteExt, net::TcpListener};

    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    // Expired token for A: if the post-401 account check is missing, refresh()
    // rejects it as "登录已过期，请重新登录" instead of aborting on account switch.
    let tok_a = test_jwt_for(7, now.saturating_sub(120), now.saturating_sub(10));
    let tok_b = test_jwt_for(8, now, now + 3600);

    let (_dir, core) = fixture();
    core.update_state(|state| {
        state.auth_token = Some(tok_a);
        state.user = Some(json!({"id": 7}));
    })
    .unwrap();
    set_preferences(&core, Some(true), None, None, Some(json!({"selected_scheme": "xmjd"})))
        .unwrap();

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let refresh_count = Arc::new(AtomicUsize::new(0));
    let core_srv = Arc::clone(&core);
    let refresh_srv = Arc::clone(&refresh_count);
    let tok_b_srv = tok_b.clone();

    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let req = read_http_request(&mut stream).await;
        assert!(req.starts_with("PUT /api/user/scheme-profile "));
        // Switch account A (id=7) -> B (id=8) while initial PUT is in flight, before 401 arrives.
        core_srv
            .update_state(|state| {
                state.auth_token = Some(tok_b_srv.clone());
                state.user = Some(json!({"id": 8}));
            })
            .unwrap();
        let body = json!({"error": "expired"}).to_string();
        let resp = format!(
            "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(resp.as_bytes()).await.unwrap();
        if let Ok(Ok((mut extra, _))) =
            tokio::time::timeout(std::time::Duration::from_millis(300), listener.accept()).await
        {
            let extra_req = read_http_request(&mut extra).await;
            if extra_req.starts_with("POST /api/auth/refresh ") {
                refresh_srv.fetch_add(1, Ordering::SeqCst);
            }
        }
    });

    let err = upload_profile_at(&core, &url).await.unwrap_err();
    server.await.unwrap();
    assert_eq!(refresh_count.load(Ordering::SeqCst), 0);
    // Must abort at the post-401 account check ("请先登录 KeyTao 账号"), not enter refresh() ("登录状态已更改").
    assert!(
        matches!(&err, CoreError::Permission(msg) if msg == "请先登录 KeyTao 账号"),
        "expected post-401 account check error, got {err:?}"
    );
    let disk = crate::AppState::load(&core.env().data_dir).unwrap();
    assert_eq!(disk.user.as_ref().unwrap()["id"], 8);
    assert_eq!(disk.auth_token.as_deref(), Some(tok_b.as_str()));
}

#[test]
fn desktop_switcher_hotkey_and_mnemonic_hints_survive_sanitize_and_export() {
    let (_dir, core) = fixture();
    let input = json!({
        "desktop_switcher_hotkey": "F4",
        "android": {
            "mnemonic_hints_enabled": true,
            "haptics_enabled": false,
        }
    });
    assert_eq!(sanitize_settings(&input), input);
    assert_eq!(
        sanitize_settings(&json!({
            "desktop_switcher_hotkey": "Control+grave",
            "android": {"mnemonic_hints_enabled": false}
        })),
        json!({
            "desktop_switcher_hotkey": "Control+grave",
            "android": {"mnemonic_hints_enabled": false}
        })
    );
    assert_eq!(
        sanitize_settings(&json!({
            "desktop_switcher_hotkey": "disabled",
        })),
        json!({"desktop_switcher_hotkey": "disabled"})
    );
    assert_eq!(
        sanitize_settings(&json!({
            "desktop_switcher_hotkey": "schema",
        })),
        json!({"desktop_switcher_hotkey": "schema"})
    );
    // Invalid values are dropped like neighbours.
    assert_eq!(
        sanitize_settings(&json!({
            "desktop_switcher_hotkey": "",
            "android": {"mnemonic_hints_enabled": "yes"}
        })),
        json!({"android": {}})
    );
    assert_eq!(
        sanitize_settings(&json!({"desktop_switcher_hotkey": "not-a-valid-key"})),
        json!({})
    );
    set_preferences(&core, None, None, None, Some(input.clone())).unwrap();
    assert_eq!(export_profile(&core).unwrap()["settings"], input);
}

#[test]
fn export_fills_only_foreign_keys_per_platform_and_keeps_wire_schema() {
    let seen = json!({
        "version": 1,
        "active_scheme": "xmjd",
        "packages": [{"scheme_key": "xmjd", "version": "1", "source": "official"}],
        "settings": {
            "selected_scheme": "xmjd",
            "hidden_schemes": ["txjx"],
            "desktop_english_mode": "schema",
            "desktop_english_switch_key": "shift",
            "desktop_switcher_hotkey": "F4",
            "android": {
                "haptics_enabled": false,
                "mnemonic_hints_enabled": true,
            },
            "ime_ui": {
                "theme_id": "keytao.macos",
                "theme_adjustments": {"cornerRadius": 12.0},
                "color_scheme": "dark",
                "embedded_composition": false,
                "hide_candidate_panel": true,
                "candidate_panel_max_width": null,
                "show_tray_mode_indicator": false,
            }
        }
    });

    // Windows owns desktop_* and all ime_ui leaves including show_tray_mode_indicator;
    // fills only android.
    let win = fill_foreign_settings(
        Platform::Windows,
        json!({
            "selected_scheme": "keytao",
            "desktop_english_mode": "ascii",
            "ime_ui": {
                "theme_id": "keytao.windows",
                "theme_adjustments": {},
                "color_scheme": "light",
                "embedded_composition": true,
                "hide_candidate_panel": false,
                "candidate_panel_max_width": 600.0,
                "show_tray_mode_indicator": true,
            }
        }),
        Some(&seen),
    );
    assert_eq!(win["android"], seen["settings"]["android"]);
    assert_eq!(win["desktop_english_mode"], "ascii");
    assert_eq!(win["ime_ui"]["show_tray_mode_indicator"], true);
    assert_eq!(win["ime_ui"]["theme_id"], "keytao.windows");
    assert_eq!(win["ime_ui"]["candidate_panel_max_width"], 600.0);
    assert!(win.get("hidden_schemes").is_none());

    // Mac and Linux fill android and show_tray_mode_indicator, never own keys or theme.
    for desktop in [Platform::MacOs, Platform::Linux] {
        let out = fill_foreign_settings(
            desktop,
            json!({
                "selected_scheme": "keytao",
                "ime_ui": {
                    "color_scheme": "auto",
                    "embedded_composition": true,
                    "hide_candidate_panel": false,
                    "candidate_panel_max_width": 520.0,
                }
            }),
            Some(&seen),
        );
        assert_eq!(out["android"], seen["settings"]["android"], "{desktop:?}");
        assert_eq!(out["ime_ui"]["show_tray_mode_indicator"], false, "{desktop:?}");
        assert_eq!(out["ime_ui"]["embedded_composition"], true, "{desktop:?}");
        assert_eq!(out["ime_ui"]["candidate_panel_max_width"], 520.0, "{desktop:?}");
        assert!(out["ime_ui"].get("theme_id").is_none(), "{desktop:?}");
        assert!(out["ime_ui"].get("theme_adjustments").is_none(), "{desktop:?}");
        assert!(out.get("desktop_english_mode").is_none(), "{desktop:?}");
    }

    // Android and iOS fill desktop_* and desktop leaves of ime_ui (including null max width),
    // never android, color_scheme, theme_id/theme_adjustments, hidden_schemes, or selected_scheme.
    for phone in [Platform::Android, Platform::Ios] {
        let out = fill_foreign_settings(
            phone,
            json!({
                "selected_scheme": "keytao",
                "android": {"haptics_enabled": true},
                "ime_ui": {
                    "color_scheme": "light",
                }
            }),
            Some(&seen),
        );
        assert_eq!(out["desktop_english_mode"], "schema", "{phone:?}");
        assert_eq!(out["desktop_english_switch_key"], "Shift", "{phone:?}");
        assert_eq!(out["desktop_switcher_hotkey"], "F4", "{phone:?}");
        assert_eq!(out["ime_ui"]["embedded_composition"], false, "{phone:?}");
        assert_eq!(out["ime_ui"]["hide_candidate_panel"], true, "{phone:?}");
        assert!(
            out["ime_ui"].as_object().unwrap().contains_key("candidate_panel_max_width")
                && out["ime_ui"]["candidate_panel_max_width"].is_null(),
            "{phone:?}: null max width must survive"
        );
        assert_eq!(out["ime_ui"]["show_tray_mode_indicator"], false, "{phone:?}");
        assert_eq!(out["android"], json!({"haptics_enabled": true}), "{phone:?}");
        assert_eq!(out["ime_ui"]["color_scheme"], "light", "{phone:?}");
        assert!(out["ime_ui"].get("theme_id").is_none(), "{phone:?}");
        assert!(out["ime_ui"].get("theme_adjustments").is_none(), "{phone:?}");
        assert_eq!(out["selected_scheme"], "keytao", "{phone:?}");
        assert!(out.get("hidden_schemes").is_none(), "{phone:?}");
    }

    // Full export_profile wires platform from Core::env and adds no extra top-level fields.
    let dir = tempfile::tempdir().unwrap();
    let android_core = Core::new(
        AppEnv {
            data_dir: dir.path().join("data"),
            cache_dir: dir.path().join("cache"),
            resource_dir: dir.path().join("resources"),
            app_version: "fixture".into(),
            platform: Platform::Android,
        },
        Arc::new(Sink),
    )
    .unwrap();
    android_core
        .update_state(|state| {
            state.scheme_sync_settings = json!({
                "selected_scheme": "keytao",
                "android": {"haptics_enabled": true},
                "ime_ui": {"color_scheme": "auto"},
            });
            state.last_cloud_profile = Some(seen.clone());
            state.last_local_profile = Some(seen.clone());
        })
        .unwrap();
    let exported = export_profile(&android_core).unwrap();
    let top_keys: BTreeSet<_> = exported.as_object().unwrap().keys().cloned().collect();
    assert_eq!(
        top_keys,
        BTreeSet::from([
            "active_scheme".into(),
            "packages".into(),
            "settings".into(),
            "version".into(),
        ])
    );
    assert_eq!(exported["settings"]["desktop_switcher_hotkey"], "F4");
    assert_eq!(exported["settings"]["ime_ui"]["show_tray_mode_indicator"], false);
    assert_eq!(exported["settings"]["android"]["haptics_enabled"], true);
}

#[tokio::test]
async fn seen_profile_set_by_upload_apply_and_meta_and_protected_on_failed_write() {
    use tokio::{io::AsyncWriteExt, net::TcpListener};

    let (dir, core) = fixture();
    set_preferences(
        &core,
        Some(true),
        None,
        None,
        Some(json!({"selected_scheme": "xmjd"})),
    )
    .unwrap();
    let exported = export_profile(&core).unwrap();

    // 1. Upload sets last_cloud_profile = what was sent (even if server echoes something else).
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server_profile = exported.clone();
    let server = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let _ = read_http_request(&mut stream).await;
        let body = json!({"profile": server_profile, "updateAt": "2026-12-29T10:00:00Z"}).to_string();
        let resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(resp.as_bytes()).await.unwrap();
    });
    upload_profile_at(&core, &url).await.unwrap();
    server.await.unwrap();
    let disk = crate::AppState::load(&core.env().data_dir).unwrap();
    assert_eq!(disk.last_scheme_sync_at.as_deref(), Some("2026-12-29T10:00:00Z"));
    assert_eq!(disk.last_cloud_profile.as_ref(), Some(&exported));
    assert_eq!(sync_state(&core)["last_cloud_profile"], exported);

    // 2. Apply sets last_cloud_profile = sanitized applied cloud profile.
    let remote = json!({
        "version": 1,
        "active_scheme": null,
        "packages": [],
        "settings": {
            "selected_scheme": "txjx",
            "ime_ui": {"color_scheme": "dark", "accent_color": "#112233"}
        },
        "_cloud_update_at": "2026-12-29T11:00:00Z",
    });
    apply_profile_at(&core, remote, dir.path(), "http://127.0.0.1:1")
        .await
        .unwrap();
    let expected_applied = json!({
        "version": 1,
        "active_scheme": null,
        "packages": [],
        "settings": {
            "selected_scheme": "txjx",
            "ime_ui": {"color_scheme": "dark"}
        }
    });
    let disk = crate::AppState::load(&core.env().data_dir).unwrap();
    assert_eq!(disk.last_scheme_sync_at.as_deref(), Some("2026-12-29T11:00:00Z"));
    assert_eq!(disk.last_cloud_profile.as_ref(), Some(&expected_applied));

    // 3. Failed disk write leaves previous last_cloud_profile and last_scheme_sync_at untouched.
    {
        let _ro = DirModeGuard::read_only(&core.env().data_dir);
        let failed = set_preferences(
            &core,
            None,
            None,
            None,
            Some(json!({
                "_meta_only": true,
                "_ack_sync_at": "2026-12-29T12:00:00Z",
                "_ack_account": 7,
                "_ack_profile": {
                    "version": 1,
                    "active_scheme": null,
                    "packages": [],
                    "settings": {"selected_scheme": "keytao"}
                }
            })),
        );
        assert!(failed.is_err());
        drop(_ro);
        let disk = crate::AppState::load(&core.env().data_dir).unwrap();
        assert_eq!(disk.last_scheme_sync_at.as_deref(), Some("2026-12-29T11:00:00Z"));
        assert_eq!(disk.last_cloud_profile.as_ref(), Some(&expected_applied));
    }

    // 4. Switching account clears both last_scheme_sync_at and last_cloud_profile.
    core.update_state(|state| {
        state.auth_token = Some("token-8".into());
        state.user = Some(json!({"id": 8}));
    })
    .unwrap();
    let disk = crate::AppState::load(&core.env().data_dir).unwrap();
    assert_eq!(disk.last_scheme_sync_at, None);
    assert_eq!(disk.last_cloud_profile, None);
    assert_eq!(disk.last_local_profile, None);
}

fn prof(active: Option<&str>, pkgs: Value, settings: Value) -> Value {
    json!({
        "version": 1,
        "active_scheme": active,
        "packages": pkgs,
        "settings": settings,
    })
}

fn pkg_json(key: &str, version: &str, source: &str) -> Value {
    json!({"scheme_key": key, "version": version, "source": source})
}

#[test]
fn profile_merge_table() {
    let kt = pkg_json("keytao", "1", "official");
    let xm = pkg_json("xmjd", "1", "official");
    let tx = pkg_json("txjx", "1", "official");

    let cases: Vec<(&str, Value, Value, Value, Value)> = vec![
        (
            "unchanged part takes seen (including kept different active_scheme and theme)",
            prof(Some("xmjd"), json!([kt, xm]), json!({"ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {}, "color_scheme": "dark"}})),
            prof(Some("xmjd"), json!([kt, xm]), json!({"ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {}, "color_scheme": "auto"}})),
            prof(Some("keytao"), json!([kt, xm]), json!({"ime_ui": {"theme_id": "keytao.blank", "theme_adjustments": {}, "color_scheme": "auto"}})),
            prof(Some("keytao"), json!([kt, xm]), json!({"ime_ui": {"theme_id": "keytao.blank", "theme_adjustments": {}, "color_scheme": "dark"}})),
        ),
        (
            "absent in both local and base takes seen (foreign settings & refused packages)",
            prof(Some("keytao"), json!([kt]), json!({"android": {"number_row_enabled": true}})),
            prof(Some("keytao"), json!([kt]), json!({"android": {"number_row_enabled": false}})),
            prof(Some("keytao"), json!([kt, xm]), json!({"desktop_english_mode": "ascii", "android": {"number_row_enabled": false}})),
            prof(Some("keytao"), json!([kt, xm]), json!({"desktop_english_mode": "ascii", "android": {"number_row_enabled": true}})),
        ),
        (
            "explicit null is a value, missing is absent",
            prof(None, json!([]), json!({"ime_ui": {"candidate_panel_max_width": null}})),
            prof(None, json!([]), json!({"ime_ui": {"candidate_panel_max_width": 600.0}})),
            prof(None, json!([]), json!({"ime_ui": {"candidate_panel_max_width": 600.0}})),
            prof(None, json!([]), json!({"ime_ui": {"candidate_panel_max_width": null}})),
        ),
        (
            "missing local and missing base preserves explicit null in seen",
            prof(None, json!([]), json!({})),
            prof(None, json!([]), json!({})),
            prof(None, json!([]), json!({"ime_ui": {"candidate_panel_max_width": null}})),
            prof(None, json!([]), json!({"ime_ui": {"candidate_panel_max_width": null}})),
        ),
        (
            "empty hidden_schemes equals missing: clearing it uploads absence",
            prof(None, json!([]), json!({"hidden_schemes": []})),
            prof(None, json!([]), json!({"hidden_schemes": ["xmjd"]})),
            prof(None, json!([]), json!({"hidden_schemes": ["xmjd"]})),
            prof(None, json!([]), json!({})),
        ),
        (
            "empty hidden_schemes equals missing: unchanged empty keeps seen",
            prof(None, json!([]), json!({"hidden_schemes": []})),
            prof(None, json!([]), json!({})),
            prof(None, json!([]), json!({"hidden_schemes": ["xmjd"]})),
            prof(None, json!([]), json!({"hidden_schemes": ["xmjd"]})),
        ),
        (
            "numbers compare as doubles (8 == 8.0 keeps seen)",
            prof(None, json!([]), json!({"android": {"swipe_threshold_dp": 34}})),
            prof(None, json!([]), json!({"android": {"swipe_threshold_dp": 34.0}})),
            prof(None, json!([]), json!({"android": {"swipe_threshold_dp": 48.0}})),
            prof(None, json!([]), json!({"android": {"swipe_threshold_dp": 48.0}})),
        ),
        (
            "look travels as one unit (changing adjustments sends local theme_id + adjustments together)",
            prof(None, json!([]), json!({"ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {"cornerRadius": 10.0}}})),
            prof(None, json!([]), json!({"ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {}}})),
            prof(None, json!([]), json!({"ime_ui": {"theme_id": "keytao.blank", "theme_adjustments": {"cornerRadius": 4.0}}})),
            prof(None, json!([]), json!({"ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {"cornerRadius": 10.0}}})),
        ),
        (
            "merged active_scheme keeps its package from seen when local uninstalled it",
            prof(Some("keytao"), json!([kt]), json!({})),
            prof(Some("keytao"), json!([kt, xm]), json!({})),
            prof(Some("xmjd"), json!([kt, xm]), json!({})),
            prof(Some("xmjd"), json!([kt, xm]), json!({})),
        ),
        (
            "merged active_scheme falls back to local active_scheme if neither local nor seen has its package",
            prof(Some("keytao"), json!([kt]), json!({})),
            prof(Some("keytao"), json!([kt]), json!({})),
            prof(Some("txjx"), json!([kt]), json!({})),
            prof(Some("keytao"), json!([kt]), json!({})),
        ),
        (
            "uninstalling a package locally removes it when not merged active_scheme",
            prof(Some("keytao"), json!([kt]), json!({})),
            prof(Some("keytao"), json!([kt, tx]), json!({})),
            prof(Some("keytao"), json!([kt, tx]), json!({})),
            prof(Some("keytao"), json!([kt]), json!({})),
        ),
    ];

    for (label, local, base, seen, expected) in cases {
        assert_eq!(
            profile_parts::merge_profiles(&local, &base, &seen),
            expected,
            "{label}"
        );
    }

    // With upload_whole_profile=true -> full local export + foreign filling.
    // Without seen -> full local export. With seen and !upload_whole_profile -> never sends full local export.
    let raw = prof(Some("keytao"), json!([kt]), json!({"android": {"number_row_enabled": true}}));
    let seen = prof(Some("xmjd"), json!([kt, xm]), json!({"desktop_english_mode": "ascii"}));
    assert_eq!(
        merge(Platform::Android, &raw, Some(&raw), Some(&seen), true),
        prof(
            Some("keytao"),
            json!([kt]),
            json!({"desktop_english_mode": "ascii", "android": {"number_row_enabled": true}}),
        )
    );
    assert_eq!(
        merge(Platform::Android, &raw, None, None, false),
        raw
    );
    assert_eq!(
        merge(Platform::Android, &raw, None, Some(&seen), false),
        seen
    );
}

#[test]
fn profile_offer_table() {
    let kt = pkg_json("keytao", "1", "official");
    let xm = pkg_json("xmjd", "1", "official");

    let cases: Vec<(&str, Value, Option<Value>, Value)> = vec![
        (
            "without seen -> all parts of cloud",
            prof(Some("xmjd"), json!([kt, xm]), json!({"ime_ui": {"color_scheme": "dark"}})),
            None,
            prof(Some("xmjd"), json!([kt, xm]), json!({"ime_ui": {"color_scheme": "dark"}})),
        ),
        (
            "only changed parts appear; refused theme, active_scheme and package omitted",
            prof(
                Some("xmjd"),
                json!([kt, xm]),
                json!({"ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {}, "color_scheme": "dark"}}),
            ),
            Some(prof(
                Some("xmjd"),
                json!([kt, xm]),
                json!({"ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {}, "color_scheme": "auto"}}),
            )),
            prof(None, json!([]), json!({"ime_ui": {"color_scheme": "dark"}})),
        ),
        (
            "emptied hidden_schemes appears as []",
            prof(None, json!([]), json!({})),
            Some(prof(None, json!([]), json!({"hidden_schemes": ["xmjd"]}))),
            prof(None, json!([]), json!({"hidden_schemes": []})),
        ),
        (
            "other vanished parts do not appear in offer",
            prof(None, json!([kt]), json!({})),
            Some(prof(
                Some("xmjd"),
                json!([kt, xm]),
                json!({"desktop_english_mode": "ascii", "ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {}}}),
            )),
            prof(None, json!([]), json!({})),
        ),
        (
            "numbers equal as doubles produce empty offer",
            prof(None, json!([]), json!({"android": {"swipe_threshold_dp": 34}})),
            Some(prof(None, json!([]), json!({"android": {"swipe_threshold_dp": 34.0}}))),
            prof(None, json!([]), json!({})),
        ),
        (
            "look offered as one unit when only theme_adjustments changed",
            prof(None, json!([]), json!({"ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {"cornerRadius": 12.0}}})),
            Some(prof(None, json!([]), json!({"ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {}}})),),
            prof(None, json!([]), json!({"ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {"cornerRadius": 12.0}}})),
        ),
        (
            "reset candidate_panel_max_width to null appears as explicit null",
            prof(None, json!([]), json!({"ime_ui": {"candidate_panel_max_width": null}})),
            Some(prof(None, json!([]), json!({"ime_ui": {"candidate_panel_max_width": 600.0}}))),
            prof(None, json!([]), json!({"ime_ui": {"candidate_panel_max_width": null}})),
        ),
    ];

    for (label, cloud, seen, expected) in cases {
        assert_eq!(
            profile_parts::compute_offer(&cloud, seen.as_ref()),
            expected,
            "{label}"
        );
    }
}

#[test]
fn profile_base_and_overlay_table() {
    let kt = pkg_json("keytao", "1", "official");
    let xm = pkg_json("xmjd", "1", "official");

    // 1. filter_base omits parts neither in new seen nor in old base.
    let phone_local = prof(
        Some("keytao"),
        json!([kt, xm]),
        json!({
            "android": {"number_row_enabled": true, "haptics_enabled": false},
            "ime_ui": {"color_scheme": "auto", "theme_id": "keytao.blank", "theme_adjustments": {}},
        }),
    );
    let mac_cloud = prof(
        Some("keytao"),
        json!([kt]),
        json!({
            "desktop_english_mode": "ascii",
            "ime_ui": {"color_scheme": "dark", "theme_id": "keytao.macos", "theme_adjustments": {}},
        }),
    );
    assert_eq!(
        profile_parts::filter_base(&phone_local, Some(&mac_cloud), None),
        prof(
            Some("keytao"),
            json!([kt]),
            json!({"ime_ui": {"color_scheme": "auto", "theme_id": "keytao.blank", "theme_adjustments": {}}}),
        ),
        "never-known android leaves and local-only xmjd must stay out of base"
    );

    // 2. filter_base retains parts that were in old base (e.g. refused emptied hidden_schemes).
    let local_with_hidden = prof(None, json!([]), json!({"hidden_schemes": ["xmjd"]}));
    let cloud_empty_hidden = prof(None, json!([]), json!({}));
    assert_eq!(
        profile_parts::filter_base(
            &local_with_hidden,
            Some(&cloud_empty_hidden),
            Some(&local_with_hidden)
        ),
        local_with_hidden,
        "part in old base survives even when emptied in new seen"
    );

    // 3. update_base_with_offer sets only offer parts to current local.
    let old_base = prof(
        Some("keytao"),
        json!([kt]),
        json!({"selected_scheme": "keytao", "ime_ui": {"color_scheme": "auto"}, "hidden_schemes": ["xmjd"]}),
    );
    let current_local = prof(
        Some("keytao"),
        json!([kt]),
        json!({"selected_scheme": "txjx", "ime_ui": {"color_scheme": "dark"}, "hidden_schemes": []}),
    );
    let offer = prof(
        None,
        json!([]),
        json!({"ime_ui": {"color_scheme": "dark"}, "hidden_schemes": []}),
    );
    assert_eq!(
        profile_parts::update_base_with_offer(Some(&old_base), &current_local, &offer),
        Some(prof(
            Some("keytao"),
            json!([kt]),
            json!({"selected_scheme": "keytao", "ime_ui": {"color_scheme": "dark"}}),
        )),
        "only offer parts (color_scheme and emptied hidden_schemes) update; dirty selected_scheme keeps old base"
    );
    assert_eq!(
        profile_parts::update_base_with_offer(None, &current_local, &offer),
        None,
        "base None stays None when accepting a partial offer"
    );

    // 4. overlay_offer_settings preserves untouched local settings, look, hidden_schemes, and local-only keys.
    let local_settings = json!({
        "selected_scheme": "keytao",
        "hidden_schemes": ["xmjd"],
        "scheme_library": {"tags": ["mine"]},
        "ime_ui": {
            "theme_id": "keytao.macos",
            "theme_adjustments": {"cornerRadius": 12.0},
            "color_scheme": "auto",
            "hide_candidate_panel": false,
        }
    });
    let partial_offer = prof(None, json!([]), json!({"ime_ui": {"color_scheme": "dark"}}));
    assert_eq!(
        profile_parts::overlay_offer_settings(&local_settings, &partial_offer),
        json!({
            "selected_scheme": "keytao",
            "hidden_schemes": ["xmjd"],
            "scheme_library": {"tags": ["mine"]},
            "ime_ui": {
                "theme_id": "keytao.macos",
                "theme_adjustments": {"cornerRadius": 12.0},
                "color_scheme": "dark",
                "hide_candidate_panel": false,
            }
        })
    );
    let clear_hidden_offer = prof(None, json!([]), json!({"hidden_schemes": []}));
    assert_eq!(
        profile_parts::overlay_offer_settings(&local_settings, &clear_hidden_offer)["hidden_schemes"],
        json!([])
    );
}

#[tokio::test]
async fn upload_merge_fetch_offer_apply_partial_and_export_failure_base_none() {
    use tokio::{io::AsyncWriteExt, net::TcpListener};

    let (dir, core) = fixture();
    // Seed state: kept different theme (macos vs cloud blank), clean with base and seen.
    let seen = prof(
        Some("keytao"),
        json!([pkg_json("keytao", "1", "official"), pkg_json("xmjd", "1", "official")]),
        json!({
            "ime_ui": {"theme_id": "keytao.blank", "theme_adjustments": {}, "color_scheme": "auto"}
        }),
    );
    core.update_state(|state| {
        state.installed_packages.insert(
            "keytao".into(),
            crate::state::InstalledPackage {
                version: Some("1".into()),
            },
        );
        state.active_scheme = Some("keytao".into());
        state.scheme_sync_settings = json!({
            "ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {}, "color_scheme": "auto"}
        });
    })
    .unwrap();
    let rev0 = sync_state(&core)["revision"].as_u64().unwrap();
    set_preferences(
        &core,
        Some(true),
        None,
        None,
        Some(json!({
            "_meta_only": true,
            "_ack_revision": rev0,
            "_ack_account": 7,
            "_ack_sync_at": "2026-12-29T10:00:00Z",
            "_ack_profile": seen,
        })),
    )
    .unwrap();
    let disk0 = crate::AppState::load(&core.env().data_dir).unwrap();
    assert!(disk0.last_local_profile.is_some());
    assert!(sync_state(&core).get("last_local_profile").is_none());

    // Change only color_scheme locally; upload must keep cloud's theme (keytao.blank) and xmjd package.
    set_preferences(
        &core,
        None,
        None,
        None,
        Some(json!({
            "ime_ui": {"theme_id": "keytao.macos", "theme_adjustments": {}, "color_scheme": "dark"}
        })),
    )
    .unwrap();
    // export_profile stays the unmerged local view.
    assert_eq!(
        export_profile(&core).unwrap()["settings"]["ime_ui"]["theme_id"],
        "keytao.macos"
    );

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let mut bodies = Vec::new();
        // 1: merged PUT, 2: GET (changed color_scheme to light), 3: full PUT after _drop_base
        for i in 0..3 {
            let (mut stream, _) = listener.accept().await.unwrap();
            let req = read_http_request(&mut stream).await;
            let body_str = req.split("\r\n\r\n").nth(1).unwrap_or("").to_owned();
            bodies.push((req.lines().next().unwrap_or("").to_owned(), body_str.clone()));
            let resp_body = if i == 1 {
                let mut remote = serde_json::from_str::<Value>(&bodies[0].1).unwrap()["data"].clone();
                remote["settings"]["ime_ui"]["color_scheme"] = json!("light");
                json!({"profile": remote, "updateAt": "2026-12-29T10:02:00Z"}).to_string()
            } else {
                let sent = serde_json::from_str::<Value>(&body_str).unwrap()["data"].clone();
                json!({"profile": sent, "updateAt": format!("2026-12-29T10:0{} :00Z", i + 1).replace(' ', "")}).to_string()
            };
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp_body}",
                resp_body.len()
            );
            stream.write_all(resp.as_bytes()).await.unwrap();
        }
        bodies
    });

    // 1. Merged upload sends cloud's theme + xmjd + local color_scheme=dark.
    upload_profile_at(&core, &url).await.unwrap();
    let disk1 = crate::AppState::load(&core.env().data_dir).unwrap();
    assert_eq!(
        disk1.last_cloud_profile.as_ref().unwrap()["settings"]["ime_ui"]["theme_id"],
        "keytao.blank",
        "seen = merged profile that was sent"
    );
    assert_eq!(
        disk1.last_local_profile.as_ref().unwrap()["settings"]["ime_ui"]["theme_id"],
        "keytao.macos",
        "base = raw local export"
    );

    // 2. Fetch returns partial offer beside full profile.
    let fetched = fetch_profile_at(&core, &url).await.unwrap();
    assert_eq!(
        fetched["offer"],
        prof(None, json!([]), json!({"ime_ui": {"color_scheme": "light"}}))
    );
    assert_eq!(
        fetched["profile"]["settings"]["ime_ui"]["theme_id"],
        "keytao.blank"
    );

    // Apply partial offer: must NOT install xmjd, must NOT touch theme_id, must NOT return active_scheme.
    let mut apply_payload = fetched["profile"].clone();
    apply_payload["_offer"] = fetched["offer"].clone();
    apply_payload["_cloud_update_at"] = fetched["updateAt"].clone();
    let applied = apply_profile_at(&core, apply_payload, dir.path(), "http://127.0.0.1:1")
        .await
        .unwrap();
    assert_eq!(applied["active_scheme"], Value::Null);
    assert!(!core.state().installed_packages.contains_key("xmjd"));
    assert_eq!(
        core.state().scheme_sync_settings["ime_ui"]["theme_id"],
        "keytao.macos"
    );
    assert_eq!(
        core.state().scheme_sync_settings["ime_ui"]["color_scheme"],
        "light"
    );

    // 3. Manual upload (_upload_whole) keeps base and sends full local profile (macos theme, no xmjd).
    set_preferences(
        &core,
        None,
        None,
        None,
        Some(json!({"_meta_only": true, "_upload_whole": true, "_ack_account": 7})),
    )
    .unwrap();
    let disk_whole = crate::AppState::load(&core.env().data_dir).unwrap();
    assert!(disk_whole.upload_whole_profile);
    assert!(disk_whole.last_local_profile.is_some());
    upload_profile_at(&core, &url).await.unwrap();
    assert!(!crate::AppState::load(&core.env().data_dir).unwrap().upload_whole_profile);

    let bodies = server.await.unwrap();
    let first_put: Value = serde_json::from_str(&bodies[0].1).unwrap();
    assert_eq!(first_put["data"]["settings"]["ime_ui"]["theme_id"], "keytao.blank");
    assert_eq!(first_put["data"]["packages"].as_array().unwrap().len(), 2);
    let manual_put: Value = serde_json::from_str(&bodies[2].1).unwrap();
    assert_eq!(manual_put["data"]["settings"]["ime_ui"]["theme_id"], "keytao.macos");
    assert_eq!(manual_put["data"]["packages"].as_array().unwrap().len(), 1);

    // 4. Export failure inside clean ack fails the whole ack like a failed disk write (nothing changes).
    let before_err = crate::AppState::load(&core.env().data_dir).unwrap();
    let store = PackageStore::new(&core);
    std::fs::create_dir_all(store.package_path("keytao")).unwrap();
    std::fs::write(store.metadata_path("keytao"), b"{not valid json").unwrap();
    let err = set_preferences(
        &core,
        None,
        None,
        None,
        Some(json!({
            "_meta_only": true,
            "_ack_sync_at": "2026-12-29T10:09:00Z",
            "_ack_account": 7,
            "_ack_profile": seen,
        })),
    );
    assert!(err.is_err(), "export failure in ack must fail the whole ack");
    let disk_after_err = crate::AppState::load(&core.env().data_dir).unwrap();
    assert_eq!(disk_after_err.last_local_profile, before_err.last_local_profile);
    assert_eq!(disk_after_err.last_cloud_profile, before_err.last_cloud_profile);
    assert_eq!(disk_after_err.last_scheme_sync_at, before_err.last_scheme_sync_at);
}

#[test]
fn update_state_with_post_skips_post_when_account_changes() {
    use std::sync::atomic::{AtomicUsize, Ordering};

    let (_dir, core) = fixture();
    let calls = AtomicUsize::new(0);

    // Control: same account runs post.
    let p = prof(None, json!([]), json!({"selected_scheme": "keytao"}));
    core.update_state_with_post(
        |state| state.scheme_sync_settings = json!({"selected_scheme": "keytao"}),
        |_, next, _| {
            calls.fetch_add(1, Ordering::SeqCst);
            next.last_cloud_profile = Some(p.clone());
            next.last_local_profile = Some(p.clone());
            Ok(())
        },
    )
    .unwrap();
    assert_eq!(calls.load(Ordering::SeqCst), 1);
    assert!(crate::AppState::load(&core.env().data_dir).unwrap().last_local_profile.is_some());

    // 1. Account switch (auth_token + user.id changed) must NOT run post.
    let bad = prof(None, json!([]), json!({"selected_scheme": "bad"}));
    core.update_state_with_post(
        |state| {
            state.auth_token = Some("token-8".into());
            state.user = Some(json!({"id": 8}));
        },
        |_, next, _| {
            calls.fetch_add(1, Ordering::SeqCst);
            next.last_cloud_profile = Some(bad.clone());
            next.last_local_profile = Some(bad.clone());
            Ok(())
        },
    )
    .unwrap();
    assert_eq!(calls.load(Ordering::SeqCst), 1, "post must not run on account switch");
    assert_eq!(
        crate::AppState::load(&core.env().data_dir).unwrap().last_local_profile,
        None
    );

    // 2. Changing only user.id (user_id_changed) must NOT run post.
    core.update_state_with_post(
        |state| {
            state.user = Some(json!({"id": 9}));
        },
        |_, next, _| {
            calls.fetch_add(1, Ordering::SeqCst);
            next.last_cloud_profile = Some(bad.clone());
            next.last_local_profile = Some(bad.clone());
            Ok(())
        },
    )
    .unwrap();
    assert_eq!(calls.load(Ordering::SeqCst), 1, "post must not run on user_id_changed");
    assert_eq!(
        crate::AppState::load(&core.env().data_dir).unwrap().last_local_profile,
        None
    );

    // 3. Logout (auth_token=None, user=None) must NOT run post.
    core.update_state_with_post(
        |state| {
            state.auth_token = None;
            state.user = None;
        },
        |_, next, _| {
            calls.fetch_add(1, Ordering::SeqCst);
            next.last_cloud_profile = Some(bad.clone());
            next.last_local_profile = Some(bad.clone());
            Ok(())
        },
    )
    .unwrap();
    assert_eq!(calls.load(Ordering::SeqCst), 1, "post must not run on logout");
    assert_eq!(
        crate::AppState::load(&core.env().data_dir).unwrap().last_local_profile,
        None
    );
}

#[test]
fn android_keyboard_height_scale_matches_patch_android_settings() {
    assert_eq!(
        sanitize_settings(&json!({"android": {"keyboard_height_scale": 103}})),
        json!({"android": {"keyboard_height_scale": 100}})
    );
    assert_eq!(
        sanitize_settings(&json!({"android": {"keyboard_height_scale": 105.5}})),
        json!({"android": {"keyboard_height_scale": 100}})
    );
    for valid in [85, 90, 100, 115, 130] {
        assert_eq!(
            sanitize_settings(&json!({"android": {"keyboard_height_scale": valid}})),
            json!({"android": {"keyboard_height_scale": valid}})
        );
    }
    assert_eq!(
        sanitize_settings(&json!({"android": {"keyboard_height_scale": 80}})),
        json!({"android": {}})
    );
    assert_eq!(
        sanitize_settings(&json!({"android": {"keyboard_height_scale": 135}})),
        json!({"android": {}})
    );
}

#[test]
fn scheme_library_and_hidden_schemes_keep_japanese_and_language_addons() {
    let cleaned = sanitize_settings(&json!({
        "hidden_schemes": ["kagiroi", "jaroomaji", "bopomofo", "unknown_pkg"],
        "scheme_library": {
            "tags": ["mine", "jiandao", "pinyin", "japanese", "bogus"],
            "order": ["mine", "jiandao", "pinyin", "wubi", "flypy", "builtin", "japanese"],
        },
    }));
    assert_eq!(
        cleaned["hidden_schemes"],
        json!(["bopomofo", "jaroomaji", "kagiroi"])
    );
    assert_eq!(
        cleaned["scheme_library"]["tags"],
        json!(["mine", "jiandao", "pinyin", "japanese"])
    );
    assert_eq!(
        cleaned["scheme_library"]["order"],
        json!(["mine", "jiandao", "pinyin", "wubi", "flypy", "builtin", "japanese"])
    );
}
