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
