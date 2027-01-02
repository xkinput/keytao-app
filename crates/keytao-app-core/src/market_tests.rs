use super::*;
use crate::{AppEnv, CoreEvent, EventSink, Platform};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    sync::{Arc, Mutex as StdMutex},
    time::SystemTime,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

struct NullSink;
impl EventSink for NullSink {
    fn emit(&self, _: CoreEvent) {}
}

fn open_core(dir: &Path) -> Arc<Core> {
    Core::new(
        AppEnv {
            data_dir: dir.join("data"),
            cache_dir: dir.join("cache"),
            resource_dir: dir.join("resources"),
            app_version: "4.0.0-test".into(),
            platform: Platform::MacOs,
        },
        Arc::new(NullSink),
    )
    .unwrap()
}

fn test_paths(dir: &Path) -> StorePaths {
    StorePaths {
        theme_path: dir.join("ime").join("theme.yaml"),
        keyboard_path: dir.join("ime").join("keyboard.yaml"),
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn sample_theme_json(id: &str, name: &str, accent: &str) -> String {
    json!({
        "version": 3,
        "meta": { "id": id, "name": name },
        "common": { "accentColor": accent }
    })
    .to_string()
}

fn sample_keyboard_json(id: &str, name: &str) -> String {
    json!({
        "version": 2,
        "meta": { "id": id, "name": name },
        "rows": [[{"label": "q", "output": "q"}]]
    })
    .to_string()
}

fn sample_item(id: &str, kind: MarketKind, content: &str) -> MarketItem {
    MarketItem {
        id: id.into(),
        kind,
        name: "Test Item".into(),
        description: "Desc".into(),
        author: MarketAuthor {
            id: "author-1".into(),
            name: "键友".into(),
        },
        format_version: match kind {
            MarketKind::Theme => 3,
            MarketKind::Scheme => 1,
            MarketKind::Keyboard => 2,
        },
        content_hash: sha256_hex(content.as_bytes()),
        content_bytes: content.len() as u64,
        published_at: "2026-12-28T00:00:00Z".into(),
        download_count: 0,
        like_count: 0,
        status: Some(MarketItemStatus::Published),
        note: None,
        file_url: None,
        source: None,
        scheme: None,
        pictures: Vec::new(),
    }
}

fn with_cdn_url(mut item: MarketItem, base: &str) -> MarketItem {
    let (folder, ext) = match item.kind {
        MarketKind::Theme => ("themes", "json"),
        MarketKind::Scheme => ("schemes", "zip"),
        MarketKind::Keyboard => ("keyboards", "json"),
    };
    item.file_url = Some(format!("{base}/market/{folder}/{}.{ext}", item.id));
    item
}

#[derive(Clone, Debug)]
struct RecordedRequest {
    method: String,
    path: String,
    headers: HashMap<String, String>,
    body: Vec<u8>,
}

enum FakeAction {
    Response {
        status: &'static str,
        headers: Vec<(&'static str, String)>,
        body: Vec<u8>,
    },
    CutOff {
        declared_length: usize,
        partial_body: Vec<u8>,
    },
}

impl FakeAction {
    fn json(status: &'static str, value: Value) -> Self {
        Self::Response {
            status,
            headers: vec![("Content-Type", "application/json".into())],
            body: value.to_string().into_bytes(),
        }
    }

    fn text(status: &'static str, body: impl Into<Vec<u8>>) -> Self {
        Self::Response {
            status,
            headers: vec![("Content-Type", "application/json".into())],
            body: body.into(),
        }
    }
}

async fn start_fake_server(
    handler: impl Fn(RecordedRequest) -> FakeAction + Send + Sync + 'static,
) -> (String, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let handler = Arc::new(handler);
    let task = tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let handler = handler.clone();
            tokio::spawn(async move {
                let mut raw = Vec::new();
                let mut buf = [0u8; 4096];
                let header_end = loop {
                    let n = match stream.read(&mut buf).await {
                        Ok(0) | Err(_) => return,
                        Ok(n) => n,
                    };
                    raw.extend_from_slice(&buf[..n]);
                    if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                        break pos;
                    }
                };
                let head = String::from_utf8_lossy(&raw[..header_end]).into_owned();
                let mut lines = head.lines();
                let request_line = lines.next().unwrap_or("");
                let mut parts = request_line.split_whitespace();
                let method = parts.next().unwrap_or("").to_owned();
                let path = parts.next().unwrap_or("").to_owned();
                let mut headers = HashMap::new();
                for line in lines {
                    if let Some((k, v)) = line.split_once(':') {
                        headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_owned());
                    }
                }
                let content_length = headers
                    .get("content-length")
                    .and_then(|v| v.parse::<usize>().ok())
                    .unwrap_or(0);
                let body_start = header_end + 4;
                while raw.len() < body_start + content_length {
                    let n = match stream.read(&mut buf).await {
                        Ok(0) | Err(_) => return,
                        Ok(n) => n,
                    };
                    raw.extend_from_slice(&buf[..n]);
                }
                let req = RecordedRequest {
                    method,
                    path,
                    headers,
                    body: raw[body_start..body_start + content_length].to_vec(),
                };
                match handler(req) {
                    FakeAction::Response {
                        status,
                        headers,
                        body,
                    } => {
                        let mut resp = format!(
                            "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n",
                            body.len()
                        );
                        for (k, v) in headers {
                            resp.push_str(&format!("{k}: {v}\r\n"));
                        }
                        resp.push_str("\r\n");
                        let _ = stream.write_all(resp.as_bytes()).await;
                        let _ = stream.write_all(&body).await;
                        let _ = stream.shutdown().await;
                    }
                    FakeAction::CutOff {
                        declared_length,
                        partial_body,
                    } => {
                        let head = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {declared_length}\r\nConnection: close\r\n\r\n"
                        );
                        let _ = stream.write_all(head.as_bytes()).await;
                        let _ = stream.write_all(&partial_body).await;
                        drop(stream);
                    }
                }
            });
        }
    });
    (url, task)
}

#[tokio::test]
async fn load_rejects_wrong_hash_and_never_caches_bad_content() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let expected_content = sample_theme_json("my.good", "Good", "#225588");
    let tampered_content = sample_theme_json("my.good", "Good", "#991111");
    let item = sample_item("item-hash", MarketKind::Theme, &expected_content);
    let (url, server) = start_fake_server(move |_| FakeAction::text("200 OK", tampered_content.clone())).await;
    let item = with_cdn_url(item, &url);

    let err = load_at(&core, &url, &paths, &item).await.unwrap_err();
    assert_eq!(err.code, MarketErrorCode::Invalid);
    assert!(!core.env().cache_dir.join(MARKET_CACHE_DIR).join(format!("{}.json", item.content_hash)).exists());
    server.abort();
}

#[tokio::test]
async fn load_rejects_oversized_content_while_reading() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let huge = "a".repeat(MAX_THEME_SOURCE_BYTES + 1024);
    let mut item = sample_item("item-big", MarketKind::Theme, &huge);
    // Lie in metadata so the streaming body reader must enforce the limit.
    item.content_bytes = 128;
    let body = huge.clone();
    let (url, server) = start_fake_server(move |_| FakeAction::text("200 OK", body.clone())).await;
    let item = with_cdn_url(item, &url);

    let err = load_at(&core, &url, &paths, &item).await.unwrap_err();
    assert_eq!(err.code, MarketErrorCode::TooLarge);
    server.abort();
}

#[tokio::test]
async fn load_rejects_cut_off_response() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let full = sample_theme_json("my.cut", "Cut", "#112233");
    let item = sample_item("item-cut", MarketKind::Theme, &full);
    let partial = full.as_bytes()[..full.len() / 2].to_vec();
    let full_len = full.len();
    let (url, server) = start_fake_server(move |_| FakeAction::CutOff {
        declared_length: full_len,
        partial_body: partial.clone(),
    })
    .await;
    let item = with_cdn_url(item, &url);

    let err = load_at(&core, &url, &paths, &item).await.unwrap_err();
    assert_eq!(err.code, MarketErrorCode::Offline);
    server.abort();
}

#[tokio::test]
async fn load_and_install_reject_unknown_format_version_without_network() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let content = sample_theme_json("my.future", "Future", "#112233");
    let mut theme_item = sample_item("item-v99", MarketKind::Theme, &content);
    theme_item.format_version = THEME_SOURCE_VERSION + 1;

    let hits = Arc::new(StdMutex::new(0usize));
    let hits_ref = hits.clone();
    let (url, server) = start_fake_server(move |_| {
        *hits_ref.lock().unwrap() += 1;
        FakeAction::text("200 OK", "{}")
    })
    .await;

    let load_err = load_at(&core, &url, &paths, &theme_item).await.unwrap_err();
    assert_eq!(load_err.code, MarketErrorCode::NeedsAppUpdate);
    let install_err = install_at(&core, &url, &paths, &theme_item).await.unwrap_err();
    assert_eq!(install_err.code, MarketErrorCode::NeedsAppUpdate);
    assert_eq!(*hits.lock().unwrap(), 0, "must not download unknown version");

    let mut kb_item = sample_item("kb-v99", MarketKind::Keyboard, &sample_keyboard_json("my.kb", "KB"));
    kb_item.format_version = KEYBOARD_SOURCE_VERSION + 1;
    assert_eq!(
        install_at(&core, &url, &paths, &kb_item).await.unwrap_err().code,
        MarketErrorCode::NeedsAppUpdate
    );
    server.abort();
}

#[tokio::test]
async fn install_conflict_with_own_theme_creates_copy_and_preserves_original() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());

    let own_theme = sample_theme_json("my.shared-id", "My Own", "#118844");
    theme_store::import_theme(&paths.theme_path, &own_theme, false).unwrap();

    let market_theme = sample_theme_json("my.shared-id", "Market Theme", "#CC3344");
    let item = sample_item("item-conflict", MarketKind::Theme, &market_theme);
    let content = market_theme.clone();
    let (url, server) = start_fake_server(move |_| FakeAction::text("200 OK", content.clone())).await;
    let item = with_cdn_url(item, &url);

    let installed = install_at(&core, &url, &paths, &item).await.unwrap();
    assert_eq!(installed.disposition, "copied");
    assert_ne!(installed.local_id, "my.shared-id");

    // Own theme must remain untouched.
    let own_exported = theme_store::export_theme(&paths.theme_path, "my.shared-id").unwrap();
    let own_val: Value = serde_json::from_str(&own_exported.json).unwrap();
    assert_eq!(own_val["common"]["accentColor"], "#118844FF");

    // Installed copy has market content.
    let copy_exported = theme_store::export_theme(&paths.theme_path, &installed.local_id).unwrap();
    let copy_val: Value = serde_json::from_str(&copy_exported.json).unwrap();
    assert_eq!(copy_val["common"]["accentColor"], "#CC3344FF");

    // Market state tracks the copy and deleting it marks it not installed.
    let map = installed_items_in(&core, &paths).unwrap();
    assert_eq!(map["item-conflict"].local_id, installed.local_id);
    assert_eq!(map["item-conflict"].content_hash, item.content_hash);

    theme_store::delete_theme(&paths.theme_path, &installed.local_id).unwrap();
    let map_after = installed_items_in(&core, &paths).unwrap();
    assert!(!map_after.contains_key("item-conflict"));

    server.abort();
}

#[tokio::test]
async fn share_strips_own_pictures_in_all_four_places_keeps_bundled_and_cleans_empty_dark_override() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-share".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let own_a = format!("custom-{}", "a".repeat(64));
    let own_b = format!("custom-{}", "b".repeat(64));
    let own_c = format!("custom-{}", "c".repeat(64));
    let own_d = format!("custom-{}", "d".repeat(64));
    let retired_recipe_id = "custom-f80ae9090305f6bd85369eb7bc27d3043777686b797c73c12c6bc2bad96c913d";

    // Theme 1: own pictures in all four places (candidate box light/dark, keyboard light/dark).
    let all_four = json!({
        "version": 3,
        "meta": { "id": "my.allfour", "name": "All Four" },
        "light": {
            "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": own_a } },
            "mobile": { "keyboard": { "background": "#EEEEEE", "backgroundImage": own_b } }
        },
        "dark": {
            "pc": { "panel": { "background": "#111111", "backgroundImage": own_c } },
            "mobile": { "keyboard": { "background": "#222222", "backgroundImage": own_d } }
        }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &all_four, false).unwrap();

    let preview = share_preview_in(&paths, MarketKind::Theme, "my.allfour").unwrap();
    assert!(preview.removed_own_pictures);

    let captured_uploads = Arc::new(StdMutex::new(Vec::<Value>::new()));
    let cap_ref = captured_uploads.clone();
    let (url, server) = start_fake_server(move |req| {
        assert_eq!(req.method, "POST");
        assert_eq!(req.path, "/api/market/items");
        assert_eq!(
            req.headers.get("authorization").map(String::as_str),
            Some("Bearer tok-share")
        );
        let payload: Value = serde_json::from_slice(&req.body).unwrap();
        // Verify exact contract upload body: only kind, name, description, content.
        let obj = payload.as_object().unwrap();
        assert_eq!(obj.len(), 4);
        let kind_str = obj["kind"].as_str().unwrap();
        let name = obj["name"].as_str().unwrap();
        let desc = obj["description"].as_str().unwrap();
        let content = obj["content"].as_str().unwrap();
        cap_ref.lock().unwrap().push(payload.clone());
        let item = MarketItem {
            id: "mk-1".into(),
            kind: if kind_str == "theme" {
                MarketKind::Theme
            } else {
                MarketKind::Keyboard
            },
            name: name.into(),
            description: desc.into(),
            author: MarketAuthor {
                id: "auth-7".into(),
                name: "Tester".into(),
            },
            format_version: 3,
            content_hash: sha256_hex(content.as_bytes()),
            content_bytes: content.len() as u64,
            published_at: "2026-12-28T00:00:00Z".into(),
            download_count: 0,
            like_count: 0,
            status: Some(MarketItemStatus::Published),
            note: None,
            file_url: None,
            source: None,
            scheme: None,
            pictures: Vec::new(),
        };
        FakeAction::json("201 Created", json!({ "item": item }))
    })
    .await;

    let shared = share_at(
        &core,
        &url,
        &paths,
        MarketKind::Theme,
        "my.allfour",
        "All Four Shared",
        "Clean theme",
    )
    .await
    .unwrap();
    assert_eq!(shared.id, "mk-1");

    let sent_content = captured_uploads.lock().unwrap()[0]["content"]
        .as_str()
        .unwrap()
        .to_owned();
    let sent_val: Value = serde_json::from_str(&sent_content).unwrap();
    for ptr in [
        "/pc/panel/backgroundImage",
        "/mobile/keyboard/backgroundImage",
        "/light/pc/panel/backgroundImage",
        "/light/mobile/keyboard/backgroundImage",
        "/dark/pc/panel/backgroundImage",
        "/dark/mobile/keyboard/backgroundImage",
    ] {
        assert!(sent_val.pointer(ptr).is_none(), "own image leaked at {ptr}");
    }

    // Preview must match EXACTLY what was sent!
    assert_eq!(
        preview.light_preview_json.as_deref(),
        Some(resolve_theme_editor_preview(&sent_content, false).unwrap().as_str())
    );
    assert_eq!(
        preview.dark_preview_json.as_deref(),
        Some(resolve_theme_editor_preview(&sent_content, true).unwrap().as_str())
    );

    // Theme 2: current bundled pictures MUST stay intact.
    let bundled = json!({
        "version": 3,
        "meta": { "id": "my.bundled", "name": "Bundled" },
        "light": {
            "pc": { "panel": { "backgroundImage": "ridge-day-panel" } },
            "mobile": { "keyboard": { "backgroundImage": "ridge-day" } }
        },
        "dark": {
            "pc": { "panel": { "backgroundImage": "sky-night-panel" } },
            "mobile": { "keyboard": { "backgroundImage": "leaves-night" } }
        }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &bundled, false).unwrap();
    let bundled_preview = share_preview_in(&paths, MarketKind::Theme, "my.bundled").unwrap();
    assert!(!bundled_preview.removed_own_pictures);
    let _ = share_at(&core, &url, &paths, MarketKind::Theme, "my.bundled", "Bundled", "").await.unwrap();
    let sent_bundled: Value = serde_json::from_str(
        captured_uploads.lock().unwrap()[1]["content"].as_str().unwrap(),
    )
    .unwrap();
    assert_eq!(sent_bundled.pointer("/light/pc/panel/backgroundImage"), Some(&json!("ridge-day-panel")));
    assert_eq!(sent_bundled.pointer("/light/mobile/keyboard/backgroundImage"), Some(&json!("ridge-day")));
    assert_eq!(sent_bundled.pointer("/dark/pc/panel/backgroundImage"), Some(&json!("sky-night-panel")));
    assert_eq!(sent_bundled.pointer("/dark/mobile/keyboard/backgroundImage"), Some(&json!("leaves-night")));

    // Retired bundled pictures (ink-mist, tidal-blue, dune-light, old recipe hashes) are kept
    // on the user's local theme, and treated like own pictures (stripped everywhere, including
    // non-backgroundImage unknown fields) on market share.
    let retired_pics = json!({
        "version": 3,
        "meta": { "id": "my.retiredpics", "name": "Retired Pics" },
        "light": {
            "pc": { "panel": { "backgroundImage": "ink-mist" } },
            "mobile": { "keyboard": { "backgroundImage": retired_recipe_id } }
        },
        "dark": {
            "pc": { "panel": { "backgroundImage": "tidal-blue" } },
            "mobile": { "keyboard": { "backgroundImage": "dune-light" } }
        },
        "extension": {
            "backdrop": "ink-mist",
            "alternates": ["tidal-blue", "dune-light"]
        }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &retired_pics, false).unwrap();
    // Local theme keeps its retired pictures intact.
    let local_export = theme_store::export_theme(&paths.theme_path, "my.retiredpics").unwrap();
    let local_val: Value = serde_json::from_str(&local_export.json).unwrap();
    assert_eq!(local_val.pointer("/light/pc/panel/backgroundImage"), Some(&json!("ink-mist")));
    assert_eq!(local_val.pointer("/dark/pc/panel/backgroundImage"), Some(&json!("tidal-blue")));
    assert_eq!(local_val.pointer("/dark/mobile/keyboard/backgroundImage"), Some(&json!("dune-light")));
    let (stripped_json, _, removed_retired) =
        prepare_share_content_in(&paths, MarketKind::Theme, "my.retiredpics", true).unwrap();
    assert!(removed_retired);
    let stripped_val: Value = serde_json::from_str(&stripped_json).unwrap();
    for ptr in [
        "/light/pc/panel/backgroundImage",
        "/light/mobile/keyboard/backgroundImage",
        "/dark/pc/panel/backgroundImage",
        "/dark/mobile/keyboard/backgroundImage",
        "/extension/backdrop",
    ] {
        assert!(stripped_val.pointer(ptr).is_none(), "retired image leaked at {ptr}");
    }
    assert_eq!(
        stripped_val.pointer("/extension/alternates"),
        Some(&json!([])),
        "retired image ids in non-backgroundImage arrays must also be stripped"
    );

    // Theme 3: light/root loses own picture -> dark must NOT keep empty "" override that changes look.
    let light_with_dark_empty = json!({
        "version": 3,
        "meta": { "id": "my.lightonly", "name": "Light Only" },
        "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": own_a } },
        "dark": { "pc": { "panel": { "backgroundImage": "" } } }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &light_with_dark_empty, false).unwrap();
    let light_preview = share_preview_in(&paths, MarketKind::Theme, "my.lightonly").unwrap();
    assert!(light_preview.removed_own_pictures);
    let _ = share_at(&core, &url, &paths, MarketKind::Theme, "my.lightonly", "Light Only", "").await.unwrap();
    let sent_light: Value = serde_json::from_str(
        captured_uploads.lock().unwrap()[2]["content"].as_str().unwrap(),
    )
    .unwrap();
    assert!(sent_light.get("dark").is_none(), "empty dark override must be removed: {sent_light}");
    // Without the stray empty dark section, inferred appearance is light (same look in dark mode).
    let expected_no_image = json!({
        "version": 3,
        "meta": { "id": "my.lightonly", "name": "Light Only" },
        "pc": { "panel": { "background": "#FFFFFF" } }
    })
    .to_string();
    assert_eq!(
        light_preview.dark_preview_json.as_deref(),
        Some(resolve_theme_editor_preview(&expected_no_image, true).unwrap().as_str())
    );

    server.abort();
}

#[tokio::test]
async fn retry_upload_returns_existing_item_on_200_without_duplicate() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-retry".into()), Some(json!({"id": 7})), false)
        .unwrap();
    theme_store::import_theme(&paths.theme_path, &sample_theme_json("my.retry", "Retry", "#336699"), false).unwrap();

    let seen = Arc::new(StdMutex::new(HashMap::<String, MarketItem>::new()));
    let seen_ref = seen.clone();
    let (url, server) = start_fake_server(move |req| {
        let payload: Value = serde_json::from_slice(&req.body).unwrap();
        let content = payload["content"].as_str().unwrap();
        let hash = sha256_hex(content.as_bytes());
        let mut map = seen_ref.lock().unwrap();
        if let Some(existing) = map.get(&hash) {
            return FakeAction::json("200 OK", json!({ "item": existing }));
        }
        let item = MarketItem {
            id: format!("mk-{}", map.len() + 1),
            kind: MarketKind::Theme,
            name: payload["name"].as_str().unwrap().into(),
            description: payload["description"].as_str().unwrap().into(),
            author: MarketAuthor { id: "u7".into(), name: "键友".into() },
            format_version: 3,
            content_hash: hash.clone(),
            content_bytes: content.len() as u64,
            published_at: "2026-12-28T00:00:00Z".into(),
            download_count: 0,
            like_count: 0,
            status: Some(MarketItemStatus::Published),
            note: None,
            file_url: None,
            source: None,
            scheme: None,
            pictures: Vec::new(),
        };
        map.insert(hash, item.clone());
        FakeAction::json("201 Created", json!({ "item": item }))
    })
    .await;

    let first = share_at(&core, &url, &paths, MarketKind::Theme, "my.retry", "Retry", "First").await.unwrap();
    let second = share_at(&core, &url, &paths, MarketKind::Theme, "my.retry", "Retry", "First").await.unwrap();
    assert_eq!(first.id, second.id);
    assert_eq!(seen.lock().unwrap().len(), 1);
    server.abort();
}

#[tokio::test]
async fn offline_with_cache_succeeds_and_without_cache_returns_offline() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let content = sample_theme_json("my.cached", "Cached", "#4477AA");
    let item = sample_item("item-cache", MarketKind::Theme, &content);
    let body = content.clone();
    let (url, server) = start_fake_server(move |_| FakeAction::text("200 OK", body.clone())).await;
    let item = with_cdn_url(item, &url);

    // Warm cache while online.
    let loaded = load_at(&core, &url, &paths, &item).await.unwrap();
    match loaded {
        MarketLoadedItem::Theme(t) => assert!(!t.from_cache),
        _ => panic!("expected theme"),
    }
    server.abort();

    // Pick a closed port to simulate offline.
    let closed_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let dead_url = format!("http://{}", closed_listener.local_addr().unwrap());
    drop(closed_listener);

    // Cached item still loads and installs offline!
    let offline_item = with_cdn_url(item.clone(), &dead_url);
    let offline_loaded = load_at(&core, &dead_url, &paths, &offline_item).await.unwrap();
    match offline_loaded {
        MarketLoadedItem::Theme(t) => assert!(t.from_cache),
        _ => panic!("expected theme"),
    }
    let installed = install_at(&core, &dead_url, &paths, &offline_item).await.unwrap();
    assert_eq!(installed.local_id, "my.cached");

    // Uncached item fails with Offline.
    let uncached = with_cdn_url(
        sample_item("item-miss", MarketKind::Theme, &sample_theme_json("my.miss", "Miss", "#111111")),
        &dead_url,
    );
    let err = load_at(&core, &dead_url, &paths, &uncached).await.unwrap_err();
    assert_eq!(err.code, MarketErrorCode::Offline);
}

#[tokio::test]
async fn ended_login_session_clears_token_and_returns_unauthorized() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    // Non-JWT / expired token: ApiClient::refresh clears token immediately on 401.
    core.import_legacy_state(Some("expired-token".into()), Some(json!({"id": 7})), false)
        .unwrap();
    let (url, server) = start_fake_server(|_| {
        FakeAction::json(
            "401 Unauthorized",
            json!({ "error": "登录已失效，请重新登录", "code": "unauthorized" }),
        )
    })
    .await;

    let err = mine_at(&core, &url).await.unwrap_err();
    assert_eq!(err.code, MarketErrorCode::Unauthorized);
    assert!(core.state().auth_token.is_none());
    assert!(core.state().user.is_none());
    server.abort();
}

#[tokio::test]
async fn damaged_state_file_is_treated_as_empty() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    fs::create_dir_all(&core.env().data_dir).unwrap();
    fs::write(core.env().data_dir.join(MARKET_STATE_FILE), b"{broken json").unwrap();

    assert!(blocked_authors(&core).is_empty());
    assert!(installed_items_in(&core, &paths).unwrap().is_empty());
    // Writing after damage recovers cleanly.
    block_author(&core, "bad-author").unwrap();
    assert_eq!(blocked_authors(&core), vec!["bad-author".to_string()]);
}

#[tokio::test]
async fn blocked_author_is_filtered_from_list() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    block_author(&core, "author-bad").unwrap();

    let mut good = sample_item("id-good", MarketKind::Theme, &sample_theme_json("my.a", "A", "#112233"));
    good.author.id = "author-good".into();
    let mut bad = sample_item("id-bad", MarketKind::Theme, &sample_theme_json("my.b", "B", "#445566"));
    bad.author.id = "author-bad".into();
    let page_json = json!({
        "items": [good, bad],
        "nextCursor": "cursor-2"
    });
    let (url, server) = start_fake_server(move |req| {
        assert_eq!(req.method, "GET");
        assert!(req.path.starts_with("/api/market/items?kind=theme"));
        FakeAction::json("200 OK", page_json.clone())
    })
    .await;

    let page = list_at(&core, &url, MarketKind::Theme, Some("test"), None, MarketSort::Downloads).await.unwrap();
    assert_eq!(page.items.len(), 1);
    assert_eq!(page.items[0].id, "id-good");
    assert_eq!(page.next_cursor.as_deref(), Some("cursor-2"));

    unblock_author(&core, "author-bad").unwrap();
    let page2 = list_at(&core, &url, MarketKind::Theme, Some("test"), None, MarketSort::Downloads).await.unwrap();
    assert_eq!(page2.items.len(), 2);
    server.abort();
}

#[tokio::test]
async fn cache_evicts_oldest_entries_above_limit() {
    let dir = tempfile::tempdir().unwrap();
    let cache_dir = dir.path().join("cache");
    fs::create_dir_all(&cache_dir).unwrap();
    let old_file = cache_dir.join(format!("{}.json", "1".repeat(64)));
    let mid_file = cache_dir.join(format!("{}.json", "2".repeat(64)));
    let new_file = cache_dir.join(format!("{}.json", "3".repeat(64)));

    let now = SystemTime::now();
    for (path, age_secs) in [(&old_file, 300u64), (&mid_file, 200), (&new_file, 10)] {
        let f = fs::File::create(path).unwrap();
        use std::io::Write as _;
        (&f).write_all(&[b'x'; 100]).unwrap();
        f.set_modified(now - Duration::from_secs(age_secs)).unwrap();
    }

    prune_cache_to(&cache_dir, 200, Some(&"3".repeat(64)));
    assert!(!old_file.exists(), "oldest file must be evicted first");
    assert!(mid_file.exists());
    assert!(new_file.exists());
}

#[tokio::test]
async fn endpoints_report_update_withdraw_mine_and_typed_errors() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    core.import_legacy_state(Some("tok-ops".into()), Some(json!({"id": 7})), false)
        .unwrap();
    let content = sample_theme_json("my.ops", "Ops", "#123456");
    let item = sample_item("mk-ops", MarketKind::Theme, &content);
    let item_for_srv = item.clone();
    let seen_requests = Arc::new(StdMutex::new(Vec::<RecordedRequest>::new()));
    let seen_ref = seen_requests.clone();

    let (url, server) = start_fake_server(move |req| {
        seen_ref.lock().unwrap().push(req.clone());
        match (req.method.as_str(), req.path.as_str()) {
            ("GET", "/api/market/mine?schemes=1") => {
                let mut hidden = item_for_srv.clone();
                hidden.status = Some(MarketItemStatus::Hidden);
                hidden.note = Some("违反规范".into());
                FakeAction::json("200 OK", json!({ "items": [hidden], "limit": 30 }))
            }
            ("POST", "/api/market/items/mk-ops/report") => FakeAction::Response {
                status: "204 No Content",
                headers: vec![],
                body: vec![],
            },
            ("PATCH", "/api/market/items/mk-ops") => {
                let body: Value = serde_json::from_slice(&req.body).unwrap();
                let mut updated = item_for_srv.clone();
                updated.name = body["name"].as_str().unwrap().into();
                updated.description = body["description"].as_str().unwrap().into();
                FakeAction::json("200 OK", json!({ "item": updated }))
            }
            ("DELETE", "/api/market/items/mk-ops") => FakeAction::Response {
                status: "204 No Content",
                headers: vec![],
                body: vec![],
            },
            ("POST", "/api/market/items/rate-id/report") => FakeAction::Response {
                status: "429 Too Many Requests",
                headers: vec![
                    ("Content-Type", "application/json".into()),
                    ("Retry-After", "42".into()),
                ],
                body: json!({ "error": "操作过于频繁，请稍后再试", "code": "rate_limited" })
                    .to_string()
                    .into_bytes(),
            },
            ("PATCH", "/api/market/items/rejected-id") => FakeAction::json(
                "422 Unprocessable Entity",
                json!({ "error": "包含敏感词", "code": "text_rejected" }),
            ),
            _ => FakeAction::json("404 Not Found", json!({ "error": "不存在", "code": "not_found" })),
        }
    })
    .await;

    let mine_res = mine_at(&core, &url).await.unwrap();
    assert_eq!(mine_res.limit, 30);
    assert_eq!(mine_res.items[0].status, Some(MarketItemStatus::Hidden));
    assert_eq!(mine_res.items[0].note.as_deref(), Some("违反规范"));

    report_at(&core, &url, "mk-ops", MarketReportReason::Spam, Some("垃圾广告"))
        .await
        .unwrap();
    let updated = update_at(&core, &url, "mk-ops", Some("New Name"), Some("New Desc"), None)
        .await
        .unwrap();
    assert_eq!(updated.name, "New Name");
    assert_eq!(updated.description, "New Desc");
    withdraw_at(&core, &url, "mk-ops").await.unwrap();

    let rate_err = report_at(&core, &url, "rate-id", MarketReportReason::Other, None)
        .await
        .unwrap_err();
    assert_eq!(rate_err.code, MarketErrorCode::RateLimited);
    assert_eq!(rate_err.retry_after_secs, Some(42));
    assert_eq!(rate_err.message, "操作过于频繁，请稍后再试");

    let rej_err = update_at(&core, &url, "rejected-id", Some("Bad"), None, None)
        .await
        .unwrap_err();
    assert_eq!(rej_err.code, MarketErrorCode::TextRejected);
    assert_eq!(rej_err.message, "包含敏感词");

    let nf_err = withdraw_at(&core, &url, "missing-id").await.unwrap_err();
    assert_eq!(nf_err.code, MarketErrorCode::NotFound);
    assert_eq!(nf_err.message, "不存在");

    server.abort();
}

#[tokio::test]
async fn unknown_picture_id_in_market_theme_counts_as_no_picture() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let missing_id = format!("custom-{}", "e".repeat(64));
    let theme = json!({
        "version": 3,
        "meta": { "id": "my.unknownpic", "name": "Unknown Pic" },
        "pc": { "panel": { "background": "#F5F5F5", "backgroundImage": missing_id } }
    })
    .to_string();
    let item = sample_item("item-unknownpic", MarketKind::Theme, &theme);
    let body = theme.clone();
    let (url, server) = start_fake_server(move |_| FakeAction::text("200 OK", body.clone())).await;
    let item = with_cdn_url(item, &url);

    let loaded = load_at(&core, &url, &paths, &item).await.unwrap();
    match loaded {
        MarketLoadedItem::Theme(t) => {
            let light_val: Value = serde_json::from_str(&t.light_preview_json).unwrap();
            assert!(light_val["panel"]["backgroundImage"].is_null());
        }
        _ => panic!("expected theme"),
    }
    let installed = install_at(&core, &url, &paths, &item).await.unwrap();
    let exported = theme_store::export_theme(&paths.theme_path, &installed.local_id).unwrap();
    let exported_val: Value = serde_json::from_str(&exported.json).unwrap();
    assert!(exported_val.pointer("/pc/panel/backgroundImage").is_none());
    server.abort();
}

#[tokio::test]
async fn keyboard_share_load_and_install_conflict_copy() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-kb".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let kb = sample_keyboard_json("my.kb-test", "My KB");
    keyboard_store::import_keyboard(&paths.keyboard_path, &kb, false).unwrap();

    let preview = share_preview_in(&paths, MarketKind::Keyboard, "my.kb-test").unwrap();
    assert!(!preview.removed_own_pictures);
    assert!(preview.keyboard_preview.is_some());

    let uploaded = Arc::new(StdMutex::new(None::<String>));
    let up_ref = uploaded.clone();
    let (url, server) = start_fake_server(move |req| {
        if req.method == "POST" && req.path == "/api/market/items" {
            let payload: Value = serde_json::from_slice(&req.body).unwrap();
            assert_eq!(payload["kind"], "keyboard");
            let content = payload["content"].as_str().unwrap().to_owned();
            *up_ref.lock().unwrap() = Some(content.clone());
            let item = sample_item("mk-kb-1", MarketKind::Keyboard, &content);
            FakeAction::json("201 Created", json!({ "item": item }))
        } else {
            let content = up_ref.lock().unwrap().clone().unwrap();
            FakeAction::text("200 OK", content)
        }
    })
    .await;

    let item = share_at(&core, &url, &paths, MarketKind::Keyboard, "my.kb-test", "My KB", "Layout").await.unwrap();
    let item = with_cdn_url(item, &url);
    let loaded = load_at(&core, &url, &paths, &item).await.unwrap();
    match loaded {
        MarketLoadedItem::Keyboard(k) => assert!(k.preview.conflict),
        _ => panic!("expected keyboard"),
    }
    let installed = install_at(&core, &url, &paths, &item).await.unwrap();
    assert_eq!(installed.disposition, "copied");
    assert_ne!(installed.local_id, "my.kb-test");

    let map = installed_items_in(&core, &paths).unwrap();
    assert_eq!(map["mk-kb-1"].local_id, installed.local_id);
    keyboard_store::delete_keyboard(&paths.keyboard_path, &installed.local_id).unwrap();
    assert!(!installed_items_in(&core, &paths).unwrap().contains_key("mk-kb-1"));
    server.abort();
}

#[tokio::test]
async fn bundled_root_picture_keeps_dark_empty_override_and_replaces_light_own_with_empty() {
    let dir = tempfile::tempdir().unwrap();
    let paths = test_paths(dir.path());
    let own = format!("custom-{}", "f".repeat(64));

    // Root bundled + dark "" override must stay intact.
    let keep_override = json!({
        "version": 3,
        "meta": { "id": "my.keepdark", "name": "Keep Dark" },
        "pc": { "panel": { "backgroundImage": "ridge-day-panel" } },
        "dark": { "pc": { "panel": { "backgroundImage": "" } } }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &keep_override, false).unwrap();
    let (json_text, _, removed) = prepare_share_content_in(&paths, MarketKind::Theme, "my.keepdark", true).unwrap();
    assert!(!removed);
    let parsed: Value = serde_json::from_str(&json_text).unwrap();
    assert_eq!(parsed.pointer("/pc/panel/backgroundImage"), Some(&json!("ridge-day-panel")));
    assert_eq!(parsed.pointer("/dark/pc/panel/backgroundImage"), Some(&json!("")));

    // Root bundled + light own picture -> light becomes "" (no picture), dark keeps root bundled.
    let override_own = json!({
        "version": 3,
        "meta": { "id": "my.rootbundled", "name": "Root Bundled" },
        "pc": { "panel": { "backgroundImage": "sky-day-panel" } },
        "light": { "pc": { "panel": { "backgroundImage": own } } }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &override_own, false).unwrap();
    let (json_text, _, removed) = prepare_share_content_in(&paths, MarketKind::Theme, "my.rootbundled", true).unwrap();
    assert!(removed);
    let parsed: Value = serde_json::from_str(&json_text).unwrap();
    assert_eq!(parsed.pointer("/pc/panel/backgroundImage"), Some(&json!("sky-day-panel")));
    assert_eq!(parsed.pointer("/light/pc/panel/backgroundImage"), Some(&json!("")));
}

#[tokio::test]
async fn install_rolls_back_local_theme_if_state_write_fails() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    fs::create_dir_all(&core.env().data_dir).unwrap();
    // Make market-state.json a directory so persisting fails.
    fs::create_dir(core.env().data_dir.join(MARKET_STATE_FILE)).unwrap();

    let theme = sample_theme_json("my.atomic", "Atomic", "#334455");
    let item = sample_item("item-atomic", MarketKind::Theme, &theme);
    let body = theme.clone();
    let (url, server) = start_fake_server(move |_| FakeAction::text("200 OK", body.clone())).await;
    let item = with_cdn_url(item, &url);

    assert!(install_at(&core, &url, &paths, &item).await.is_err());
    let themes = theme_store::list_themes(&paths.theme_path).unwrap();
    assert!(
        !themes.iter().any(|t| t.id == "my.atomic"),
        "rolled-back theme must not remain in theme store"
    );
    server.abort();
}

#[tokio::test]
async fn load_rejects_unknown_inner_json_version_and_does_not_cache() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let future_content = json!({
        "version": 99,
        "meta": { "id": "my.sneaky", "name": "Sneaky" }
    })
    .to_string();
    let item = sample_item("item-sneaky", MarketKind::Theme, &future_content);
    let body = future_content.clone();
    let (url, server) = start_fake_server(move |_| FakeAction::text("200 OK", body.clone())).await;
    let item = with_cdn_url(item, &url);

    let err = load_at(&core, &url, &paths, &item).await.unwrap_err();
    assert_eq!(err.code, MarketErrorCode::NeedsAppUpdate);
    assert!(
        !core
            .env()
            .cache_dir
            .join(MARKET_CACHE_DIR)
            .join(format!("{}.json", item.content_hash))
            .exists()
    );
    server.abort();
}

fn make_test_jwt(id: i64, iat: u64, exp: u64) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let encode = |bytes: &[u8]| {
        let mut out = String::new();
        for chunk in bytes.chunks(3) {
            let b0 = chunk[0] as u32;
            let b1 = chunk.get(1).copied().unwrap_or(0) as u32;
            let b2 = chunk.get(2).copied().unwrap_or(0) as u32;
            let triple = (b0 << 16) | (b1 << 8) | b2;
            out.push(TABLE[((triple >> 18) & 63) as usize] as char);
            out.push(TABLE[((triple >> 12) & 63) as usize] as char);
            if chunk.len() > 1 {
                out.push(TABLE[((triple >> 6) & 63) as usize] as char);
            }
            if chunk.len() > 2 {
                out.push(TABLE[(triple & 63) as usize] as char);
            }
        }
        out
    };
    let header = encode(br#"{"alg":"HS256","typ":"JWT"}"#);
    let payload = encode(json!({"id": id, "iat": iat, "exp": exp}).to_string().as_bytes());
    format!("{header}.{payload}.sig")
}

#[tokio::test]
async fn owner_can_load_hidden_item_with_auth_and_refresh_clears_expired_session() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let now = SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .unwrap()
        .as_secs();
    let jwt = make_test_jwt(7, now - 60, now + 3600);
    core.import_legacy_state(Some(jwt), Some(json!({"id": 7})), false)
        .unwrap();

    let scheme_info_json = json!({
        "version": 1,
        "schemas": [{ "id": "wubi86", "name": "五笔 86" }],
        "entryCount": 12,
        "hasScripts": false,
        "files": [{ "name": "wubi86.schema.yaml", "size": 64 }],
        "fileCount": 1,
        "totalBytes": 64
    })
    .to_string();
    let mut item = sample_item("item-hidden", MarketKind::Scheme, &scheme_info_json);
    item.status = Some(MarketItemStatus::Hidden);

    // 1. Server returns 401 on content AND 401 on /api/auth/refresh -> session cleared, Unauthorized.
    let (url, server) = start_fake_server(|req| {
        if req.path == "/api/auth/refresh" {
            FakeAction::json("401 Unauthorized", json!({ "error": "会话已结束", "code": "unauthorized" }))
        } else {
            FakeAction::json("401 Unauthorized", json!({ "error": "未登录", "code": "unauthorized" }))
        }
    })
    .await;
    let err = load_at(&core, &url, &paths, &item).await.unwrap_err();
    assert_eq!(err.code, MarketErrorCode::Unauthorized);
    assert!(core.state().auth_token.is_none());
    server.abort();

    // 2. Signed-in owner loads HIDDEN scheme info AND HIDDEN theme with bearer header (not cached).
    core.update_state(|state| {
        state.auth_token = Some("valid-owner-token".into());
        state.user = Some(json!({"id": 7}));
    })
    .unwrap();
    let theme_json = sample_theme_json("my.ownhidden", "Own Hidden Theme", "#1D4ED8");
    let mut hidden_theme = sample_item("item-hidden-theme", MarketKind::Theme, &theme_json);
    hidden_theme.status = Some(MarketItemStatus::Hidden);
    hidden_theme.file_url = None;

    let body = scheme_info_json.clone();
    let t_body = theme_json.clone();
    let (url, server) = start_fake_server(move |req| {
        if req.headers.get("authorization").map(String::as_str) != Some("Bearer valid-owner-token") {
            return FakeAction::json("404 Not Found", json!({ "error": "不存在", "code": "not_found" }));
        }
        match req.path.as_str() {
            "/api/market/items/item-hidden/content" => FakeAction::text("200 OK", body.clone()),
            "/api/market/items/item-hidden-theme/content" => {
                FakeAction::text("200 OK", t_body.clone())
            }
            _ => FakeAction::json("404 Not Found", json!({ "error": "不存在", "code": "not_found" })),
        }
    })
    .await;
    let loaded = load_at(&core, &url, &paths, &item).await.unwrap();
    assert!(matches!(loaded, MarketLoadedItem::Scheme(_)));
    let loaded_theme = load_at(&core, &url, &paths, &hidden_theme).await.unwrap();
    assert!(matches!(
        loaded_theme,
        MarketLoadedItem::Theme(MarketLoadedTheme { from_cache: false, .. })
    ));
    assert!(
        read_cached_content(
            &cache_dir_for(&core),
            &hidden_theme.content_hash,
            MAX_THEME_SOURCE_BYTES
        )
        .is_none(),
        "hidden own theme must not be cached"
    );
    server.abort();
}

#[tokio::test]
async fn share_walks_whole_json_and_strips_own_pictures_in_unknown_fields_and_keyboards() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-walk".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let own_a = format!("custom-{}", "a".repeat(64));
    let own_b = format!("custom-{}", "b".repeat(64));
    let own_c = format!("custom-{}", "c".repeat(64));

    let theme_with_unknown = json!({
        "version": 3,
        "meta": { "id": "my.unknownfield", "name": "Unknown Field" },
        "futurePanel": { "backgroundImage": own_a },
        "pc": { "candidate": { "backgroundImage": own_b } }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &theme_with_unknown, false).unwrap();

    let theme_preview = share_preview_in(&paths, MarketKind::Theme, "my.unknownfield").unwrap();
    assert!(
        theme_preview.removed_own_pictures,
        "own pictures in unknown theme fields must set removed_own_pictures"
    );

    let kb_with_own = json!({
        "version": 2,
        "meta": { "id": "my.kbpic", "name": "KB Pic" },
        "backgroundImage": own_c,
        "extra": { "nested": ["keep", own_a] },
        "rows": [[{"label": "q", "output": "q"}]]
    })
    .to_string();
    keyboard_store::import_keyboard(&paths.keyboard_path, &kb_with_own, false).unwrap();
    let kb_preview = share_preview_in(&paths, MarketKind::Keyboard, "my.kbpic").unwrap();
    assert!(
        kb_preview.removed_own_pictures,
        "own pictures in keyboard JSON must set removed_own_pictures"
    );

    let captured = Arc::new(StdMutex::new(Vec::<String>::new()));
    let cap_ref = captured.clone();
    let (url, server) = start_fake_server(move |req| {
        let payload: Value = serde_json::from_slice(&req.body).unwrap();
        let content = payload["content"].as_str().unwrap().to_owned();
        let kind = if payload["kind"] == "theme" {
            MarketKind::Theme
        } else {
            MarketKind::Keyboard
        };
        cap_ref.lock().unwrap().push(content.clone());
        let item = sample_item("mk-walk", kind, &content);
        FakeAction::json("201 Created", json!({ "item": item }))
    })
    .await;

    share_at(&core, &url, &paths, MarketKind::Theme, "my.unknownfield", "Unknown Field", "")
        .await
        .unwrap();
    share_at(&core, &url, &paths, MarketKind::Keyboard, "my.kbpic", "KB Pic", "")
        .await
        .unwrap();

    let sent = captured.lock().unwrap();
    assert!(!sent[0].contains(&own_a));
    assert!(!sent[0].contains(&own_b));
    assert_eq!(
        theme_preview.light_preview_json.as_deref(),
        Some(resolve_theme_editor_preview(&sent[0], false).unwrap().as_str())
    );
    assert!(!sent[1].contains(&own_c));
    assert!(!sent[1].contains(&own_a));
    assert!(sent[1].contains("\"keep\""));
    server.abort();
}

#[test]
fn market_share_bakes_active_theme_adjustments_without_mutating_source_file() {
    let dir = tempfile::tempdir().unwrap();
    let paths = StorePaths {
        theme_path: dir.path().join("theme.yaml"),
        keyboard_path: dir.path().join("keyboard.yaml"),
    };
    let own = sample_theme_json("my.adjusted-share", "Adjusted Share", "#336699");
    theme_store::import_theme(&paths.theme_path, &own, false).unwrap();
    theme_store::apply_theme(&paths.theme_path, "my.adjusted-share").unwrap();
    let source_before =
        std::fs::read_to_string(dir.path().join("themes/my.adjusted-share.yaml")).unwrap();

    theme_store::set_theme_adjustment(
        &paths.theme_path,
        "accentColor",
        Some(json!("#D87A32")),
    )
    .unwrap();
    let (shared_json, _, _) =
        prepare_share_content_in(&paths, MarketKind::Theme, "my.adjusted-share", true).unwrap();
    let shared: Value = serde_json::from_str(&shared_json).unwrap();
    assert_eq!(shared["common"]["accentColor"], "#D87A32FF");
    assert_eq!(
        std::fs::read_to_string(dir.path().join("themes/my.adjusted-share.yaml")).unwrap(),
        source_before
    );
}

#[tokio::test]
async fn error_response_body_is_bounded_and_aborts_oversized_error_stream() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let bytes_sent = Arc::new(StdMutex::new(0usize));
    let sent_ref = bytes_sent.clone();
    let server = tokio::spawn(async move {
        if let Ok((mut stream, _)) = listener.accept().await {
            let mut buf = [0u8; 1024];
            let _ = stream.read(&mut buf).await;
            let head = b"HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
            if stream.write_all(head).await.is_err() {
                return;
            }
            let chunk = vec![b'E'; 16 * 1024];
            let chunk_head = format!("{:x}\r\n", chunk.len());
            // Try streaming up to 16 MiB; client must abort well before 1 MiB.
            for _ in 0..1024 {
                if stream.write_all(chunk_head.as_bytes()).await.is_err()
                    || stream.write_all(&chunk).await.is_err()
                    || stream.write_all(b"\r\n").await.is_err()
                {
                    break;
                }
                *sent_ref.lock().unwrap() += chunk.len();
                tokio::time::sleep(Duration::from_millis(2)).await;
            }
        }
    });

    let err = get_item_at(&core, &url, "any-id").await.unwrap_err();
    assert_eq!(err.code, MarketErrorCode::Unavailable);
    // Give the server task a moment to notice connection close.
    let _ = tokio::time::timeout(Duration::from_secs(2), server).await;
    let total_sent = *bytes_sent.lock().unwrap();
    assert!(
        total_sent < 512 * 1024,
        "client buffered too much of hostile error body: {total_sent} bytes"
    );
}

#[tokio::test]
async fn server_texts_and_installed_local_names_are_cleaned_of_control_and_bidi_chars() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-clean".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let dirty_theme = json!({
        "version": 3,
        "meta": {
            "id": "my.cleantheme",
            "name": "Evil\u{202E}Theme\u{0007}\u{200E}\u{061C}\u{200B}"
        },
        "common": { "accentColor": "#224466" }
    })
    .to_string();
    let dirty_kb = json!({
        "version": 2,
        "meta": {
            "id": "my.cleankb",
            "name": "Many\u{202E}Keys\u{0007}\u{200F}\u{FEFF}"
        },
        "rows": [[{"label": "q", "output": "q"}]]
    })
    .to_string();

    let mut item_theme = sample_item("item-clean-t", MarketKind::Theme, &dirty_theme);
    item_theme.name = "Clean\u{202E}Name\u{0007}\u{200E}\u{061C}\u{200B}".into();
    item_theme.description = "Desc\u{00AD}\u{2028}Text\u{0085}\u{2060}".into();
    item_theme.author.name = "\u{202E}\u{0007}\u{200B}".into();
    item_theme.status = Some(MarketItemStatus::Hidden);
    item_theme.note = Some("Note\u{2066}Hidden\u{2069}\u{0009}".into());

    let item_kb = sample_item("item-clean-k", MarketKind::Keyboard, &dirty_kb);

    let item_for_srv = item_theme.clone();
    let theme_body = dirty_theme.clone();
    let kb_body = dirty_kb.clone();
    let (url, server) = start_fake_server(move |req| match req.path.as_str() {
        p if p.starts_with("/api/market/items?") => {
            FakeAction::json("200 OK", json!({ "items": [item_for_srv], "nextCursor": null }))
        }
        "/api/market/mine?schemes=1" => {
            FakeAction::json("200 OK", json!({ "items": [item_for_srv], "limit": 30 }))
        }
        "/market/themes/item-clean-t.json" => FakeAction::text("200 OK", theme_body.clone()),
        "/market/keyboards/item-clean-k.json" => FakeAction::text("200 OK", kb_body.clone()),
        _ => FakeAction::json("404 Not Found", json!({ "error": "not found", "code": "not_found" })),
    })
    .await;

    let page = list_at(&core, &url, MarketKind::Theme, None, None, MarketSort::Newest).await.unwrap();
    assert_eq!(page.items[0].name, "CleanName");
    assert_eq!(page.items[0].description, "DescText");
    assert_eq!(page.items[0].author.name, "键友");
    assert_eq!(page.items[0].note.as_deref(), Some("NoteHidden"));

    let mine_res = mine_at(&core, &url).await.unwrap();
    assert_eq!(mine_res.items[0].name, "CleanName");
    assert_eq!(mine_res.items[0].note.as_deref(), Some("NoteHidden"));

    let installed_theme = install_at(&core, &url, &paths, &with_cdn_url(item_theme, &url)).await.unwrap();
    assert_eq!(installed_theme.local_name, "EvilTheme");

    let installed_kb = install_at(&core, &url, &paths, &with_cdn_url(item_kb, &url)).await.unwrap();
    assert_eq!(installed_kb.local_name, "ManyKeys");

    server.abort();
}

#[tokio::test]
async fn item_id_is_validated_before_cache_hit_and_state_write() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let content = sample_theme_json("my.cachedid", "Cached ID", "#224466");
    let good_item = sample_item("good1", MarketKind::Theme, &content);
    let body = content.clone();
    let (url, server) = start_fake_server(move |_| FakeAction::text("200 OK", body.clone())).await;
    let good_item = with_cdn_url(good_item, &url);

    // Warm the cache with good1's content_hash.
    let _ = load_at(&core, &url, &paths, &good_item).await.unwrap();

    // Now try loading and installing with a hostile item.id pointing to the same cached hash.
    let mut evil = good_item.clone();
    evil.id = "../../evil".into();
    assert_eq!(
        load_at(&core, &url, &paths, &evil).await.unwrap_err().code,
        MarketErrorCode::Invalid
    );
    assert_eq!(
        install_at(&core, &url, &paths, &evil).await.unwrap_err().code,
        MarketErrorCode::Invalid
    );
    assert!(!installed_items_in(&core, &paths).unwrap().contains_key("../../evil"));
    server.abort();
}

#[tokio::test]
async fn market_door_enforces_change2_keyboard_limits_and_bounds_copy_id_to_64_chars() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-c2".into()), Some(json!({"id": 7})), false)
        .unwrap();

    // 1. Depth > 12 rejected at market door.
    let mut nested = json!("leaf");
    for _ in 0..13 {
        nested = json!({ "a": nested });
    }
    let deep_kb = json!({
        "version": 2,
        "meta": { "id": "my.deepkb", "name": "Deep" },
        "rows": [[{"label": "q", "output": "q"}]],
        "extra": nested
    })
    .to_string();

    // 2. NFC-colliding keys rejected at market door.
    let nfc_kb = "{\"version\":2,\"meta\":{\"id\":\"my.nfckb\",\"name\":\"NFC\"},\"rows\":[[{\"label\":\"q\"}]],\"e\\u0301\":1,\"\\u00e9\":2}".to_string();

    // 3. Invalid rows:[123] rejected (must not silently fall back to qwerty26).
    let bad_rows_kb = json!({
        "version": 2,
        "meta": { "id": "my.badrows", "name": "Bad Rows" },
        "rows": [123]
    })
    .to_string();

    // 4. Windows reserved meta.id 'my.CON' is rewritten on import, and even a pre-existing legacy file is refused at market door.
    let reserved_kb = sample_keyboard_json("my.CON", "Reserved");
    let imported_reserved =
        keyboard_store::import_keyboard(&paths.keyboard_path, &reserved_kb, false).unwrap();
    assert_ne!(imported_reserved.id, "my.CON");
    let legacy_kbs_dir = paths.keyboard_path.with_file_name("keyboards");
    fs::create_dir_all(&legacy_kbs_dir).unwrap();
    fs::write(legacy_kbs_dir.join("my.CON.yaml"), &reserved_kb).unwrap();
    assert_eq!(
        share_preview_in(&paths, MarketKind::Keyboard, "my.CON").unwrap_err().code,
        MarketErrorCode::Invalid
    );

    // 5. Valid 64-char keyboard ID on conflict produces <= 64 char copy ID that can be deleted.
    let id64 = format!("my.{}", "k".repeat(61));
    assert_eq!(id64.len(), 64);
    let existing64 = sample_keyboard_json(&id64, "Existing 64");
    keyboard_store::import_keyboard(&paths.keyboard_path, &existing64, false).unwrap();
    let incoming64 = json!({
        "version": 2,
        "meta": { "id": id64, "name": "Incoming 64" },
        "rows": [[{"label": "z", "output": "z"}]]
    })
    .to_string();

    let bodies = Arc::new(HashMap::from([
        ("/market/keyboards/deep.json".to_string(), deep_kb.clone()),
        ("/market/keyboards/nfc.json".to_string(), nfc_kb.clone()),
        ("/market/keyboards/badrows.json".to_string(), bad_rows_kb.clone()),
        ("/market/keyboards/reserved.json".to_string(), reserved_kb.clone()),
        ("/market/keyboards/id64.json".to_string(), incoming64.clone()),
    ]));
    let bodies_ref = bodies.clone();
    let (url, server) = start_fake_server(move |req| {
        if let Some(body) = bodies_ref.get(&req.path) {
            FakeAction::text("200 OK", body.clone())
        } else {
            FakeAction::json("404 Not Found", json!({ "error": "missing", "code": "not_found" }))
        }
    })
    .await;

    for (id, body) in [
        ("deep", &deep_kb),
        ("nfc", &nfc_kb),
        ("badrows", &bad_rows_kb),
        ("reserved", &reserved_kb),
    ] {
        let item = with_cdn_url(sample_item(id, MarketKind::Keyboard, body), &url);
        assert_eq!(
            load_at(&core, &url, &paths, &item).await.unwrap_err().code,
            MarketErrorCode::Invalid,
            "load must reject {id}"
        );
        assert_eq!(
            install_at(&core, &url, &paths, &item).await.unwrap_err().code,
            MarketErrorCode::Invalid,
            "install must reject {id}"
        );
    }

    let item64 = with_cdn_url(sample_item("id64", MarketKind::Keyboard, &incoming64), &url);
    let installed64 = install_at(&core, &url, &paths, &item64).await.unwrap();
    assert_eq!(installed64.disposition, "copied");
    assert!(
        installed64.local_id.len() <= 64,
        "copy id exceeded 64 chars: {} ({})",
        installed64.local_id,
        installed64.local_id.len()
    );
    keyboard_store::delete_keyboard(&paths.keyboard_path, &installed64.local_id).unwrap();

    // Also verify all built-in themes and keyboards pass market share_preview.
    for theme in theme_store::list_themes(&paths.theme_path).unwrap() {
        if theme.built_in {
            share_preview_in(&paths, MarketKind::Theme, &theme.id)
                .unwrap_or_else(|e| panic!("built-in theme {} failed share_preview: {e}", theme.id));
        }
    }
    for kb in keyboard_store::list_keyboards(&paths.keyboard_path).unwrap() {
        if kb.built_in {
            share_preview_in(&paths, MarketKind::Keyboard, &kb.id)
                .unwrap_or_else(|e| panic!("built-in keyboard {} failed share_preview: {e}", kb.id));
        }
    }

    server.abort();
}

#[tokio::test]
async fn market_door_refuses_keyboard_with_more_than_2000_key_buttons_across_all_layers() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());

    // Hostile keyboard with 2001 key buttons spread across rows, asciiRows, numberRows, symbolRows, and layers.
    let make_row = |prefix: &str, count: usize| -> Value {
        Value::Array(
            (0..count)
                .map(|i| json!({ "label": format!("{prefix}{i}") }))
                .collect(),
        )
    };
    let kb_2001 = json!({
        "version": 2,
        "meta": { "id": "my.manykeys", "name": "Many Keys" },
        "rows": [make_row("r", 400)],
        "asciiRows": [make_row("a", 400)],
        "numberRows": [make_row("n", 400)],
        "symbolRows": [make_row("s", 400)],
        "layers": { "extra": [make_row("l", 401)] }
    })
    .to_string();

    // Valid keyboard with 400 rich keys (many JSON properties > 2000, but only 400 key buttons <= 2000).
    let rich_row: Vec<Value> = (0..400)
        .map(|i| {
            json!({
                "label": format!("k{i}"),
                "output": format!("k{i}"),
                "hint": "1",
                "type": "character",
                "width": 1.0,
                "swipeUp": { "type": "input", "value": "1" }
            })
        })
        .collect();
    let kb_400_rich = json!({
        "version": 2,
        "meta": { "id": "my.rich400", "name": "Rich 400" },
        "rows": [rich_row]
    })
    .to_string();

    let kb_2001_body = kb_2001.clone();
    let kb_400_body = kb_400_rich.clone();
    let (url, server) = start_fake_server(move |req| match req.path.as_str() {
        "/market/keyboards/kb2001.json" => FakeAction::text("200 OK", kb_2001_body.clone()),
        "/market/keyboards/kb400.json" => FakeAction::text("200 OK", kb_400_body.clone()),
        _ => FakeAction::json("404 Not Found", json!({ "error": "missing", "code": "not_found" })),
    })
    .await;

    let item_2001 = with_cdn_url(sample_item("kb2001", MarketKind::Keyboard, &kb_2001), &url);
    assert_eq!(
        load_at(&core, &url, &paths, &item_2001).await.unwrap_err().code,
        MarketErrorCode::Invalid
    );
    assert_eq!(
        install_at(&core, &url, &paths, &item_2001).await.unwrap_err().code,
        MarketErrorCode::Invalid
    );

    let item_400 = with_cdn_url(sample_item("kb400", MarketKind::Keyboard, &kb_400_rich), &url);
    load_at(&core, &url, &paths, &item_400).await.unwrap();
    server.abort();
}

#[tokio::test]
async fn market_door_enforces_variant_count_key_row_and_name_limits() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());

    let make_row = |prefix: &str, count: usize| -> Value {
        Value::Array(
            (0..count)
                .map(|i| json!({ "label": format!("{prefix}{i}") }))
                .collect(),
        )
    };

    // Variant pushes total keys over 2000 (1000 main + 1001 variant).
    let variant_too_many_keys = json!({
        "version": 2,
        "meta": { "id": "my.var_keys", "name": "Var Keys", "variantName": "主" },
        "rows": [make_row("m", 1000)],
        "variants": [
            { "id": "v1", "name": "变体", "rows": [make_row("v", 1001)] }
        ]
    })
    .to_string();

    // More than 8 variants rejected.
    let nine_variants = json!({
        "version": 2,
        "meta": { "id": "my.var_nine", "name": "Nine Vars", "variantName": "主" },
        "rows": [[{"label": "a"}]],
        "variants": (1..=9).map(|i| json!({
            "id": format!("v{i}"),
            "name": format!("变体{i}")
        })).collect::<Vec<_>>()
    })
    .to_string();

    // Variant pushes total rows over 200 (100 main + 101 variant).
    let variant_too_many_rows = json!({
        "version": 2,
        "meta": { "id": "my.var_rows", "name": "Var Rows", "variantName": "主" },
        "rows": (0..100).map(|i| json!([{"label": format!("m{i}")}])).collect::<Vec<_>>(),
        "variants": [{
            "id": "v1",
            "name": "多行",
            "rows": (0..101).map(|i| json!([{"label": format!("v{i}")}])).collect::<Vec<_>>()
        }]
    })
    .to_string();

    // Variant name > 20 chars rejected.
    let variant_long_name = json!({
        "version": 2,
        "meta": { "id": "my.var_name", "name": "Var Name", "variantName": "主" },
        "rows": [[{"label": "a"}]],
        "variants": [{
            "id": "v1",
            "name": "一二三四五六七八九十一二三四五六七八九十一"
        }]
    })
    .to_string();

    let bodies = Arc::new(HashMap::from([
        ("/market/keyboards/vkeys.json".to_string(), variant_too_many_keys.clone()),
        ("/market/keyboards/vnine.json".to_string(), nine_variants.clone()),
        ("/market/keyboards/vrows.json".to_string(), variant_too_many_rows.clone()),
        ("/market/keyboards/vname.json".to_string(), variant_long_name.clone()),
    ]));
    let bodies_ref = bodies.clone();
    let (url, server) = start_fake_server(move |req| {
        if let Some(body) = bodies_ref.get(&req.path) {
            FakeAction::text("200 OK", body.clone())
        } else {
            FakeAction::json("404 Not Found", json!({ "error": "missing", "code": "not_found" }))
        }
    })
    .await;

    for (id, body) in [
        ("vkeys", &variant_too_many_keys),
        ("vnine", &nine_variants),
        ("vrows", &variant_too_many_rows),
        ("vname", &variant_long_name),
    ] {
        let item = with_cdn_url(sample_item(id, MarketKind::Keyboard, body), &url);
        assert_eq!(
            load_at(&core, &url, &paths, &item).await.unwrap_err().code,
            MarketErrorCode::Invalid,
            "load must reject {id}"
        );
        assert_eq!(
            install_at(&core, &url, &paths, &item).await.unwrap_err().code,
            MarketErrorCode::Invalid,
            "install must reject {id}"
        );
    }

    server.abort();
}

#[tokio::test]
async fn concurrent_install_of_same_keyboard_creates_only_one_local_copy() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let kb = sample_keyboard_json("my.goodkb", "Good KB");
    let item = sample_item("goodkb", MarketKind::Keyboard, &kb);
    let body = kb.clone();
    let (url, server) = start_fake_server(move |_| FakeAction::text("200 OK", body.clone())).await;
    let item = with_cdn_url(item, &url);

    let (r1, r2) = tokio::join!(
        install_at(&core, &url, &paths, &item),
        install_at(&core, &url, &paths, &item)
    );
    let r1 = r1.unwrap();
    let r2 = r2.unwrap();
    assert_eq!(r1.local_id, "my.goodkb");
    assert_eq!(r2.local_id, "my.goodkb");
    let mut dispositions = [r1.disposition.as_str(), r2.disposition.as_str()];
    dispositions.sort();
    assert_eq!(dispositions, ["alreadyInstalled", "imported"]);

    let custom_kbs: Vec<_> = keyboard_store::list_keyboards(&paths.keyboard_path)
        .unwrap()
        .into_iter()
        .filter(|k| !k.built_in)
        .collect();
    assert_eq!(custom_kbs.len(), 1, "must leave only one installed copy: {custom_kbs:?}");
    server.abort();
}

#[tokio::test]
async fn market_door_refuses_wrong_field_types_and_explains_deep_nesting_needs_update() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());

    let base = || {
        json!({
            "version": 2,
            "meta": { "id": "my.badtype", "name": "Bad Type" },
            "rows": [[{"label": "CUSTOM", "value": "z"}]]
        })
    };

    let bad_cases: Vec<(&str, Value)> = vec![
        ("height", {
            let mut v = base();
            v["height"] = json!("tall");
            v
        }),
        ("meta.name", {
            let mut v = base();
            v["meta"]["name"] = json!(12345);
            v
        }),
        ("weight", {
            let mut v = base();
            v["rows"][0][0]["weight"] = json!("wide");
            v
        }),
        ("action", {
            let mut v = base();
            v["rows"][0][0]["action"] = json!("click");
            v
        }),
        ("numberRow", {
            let mut v = base();
            v["numberRow"] = json!("bogus");
            v
        }),
        ("keyGroups", {
            let mut v = base();
            v["keyGroups"] = json!("oops");
            v
        }),
    ];

    let mut nested = json!("leaf");
    for _ in 0..13 {
        nested = json!({ "a": nested });
    }
    let deep_kb = json!({
        "version": 2,
        "meta": { "id": "my.deepkb", "name": "Deep" },
        "rows": [[{"label": "q"}]],
        "extra": nested
    })
    .to_string();

    let mut bodies_map = HashMap::new();
    for (field, val) in &bad_cases {
        bodies_map.insert(format!("/market/keyboards/{field}.json"), val.to_string());
    }
    bodies_map.insert("/market/keyboards/deep.json".to_string(), deep_kb.clone());
    let bodies = Arc::new(bodies_map);
    let bodies_ref = bodies.clone();
    let (url, server) = start_fake_server(move |req| {
        if let Some(body) = bodies_ref.get(&req.path) {
            FakeAction::text("200 OK", body.clone())
        } else {
            FakeAction::json("404 Not Found", json!({ "error": "missing", "code": "not_found" }))
        }
    })
    .await;

    for (field, val) in &bad_cases {
        let body = val.to_string();
        // Direct market validator (used by share / share_preview / load / install).
        let direct_err = validate_market_document(MarketKind::Keyboard, val)
            .expect_err(&format!("validate_market_document must refuse {field}"));
        assert!(
            direct_err.message.contains(field),
            "validate_market_document error for {field} must name field, got: {}",
            direct_err.message
        );
        let item = with_cdn_url(sample_item(field, MarketKind::Keyboard, &body), &url);
        let load_err = load_at(&core, &url, &paths, &item)
            .await
            .expect_err(&format!("market load must refuse {field}"));
        assert!(
            load_err.message.contains(field),
            "market load error for {field} must name field, got: {}",
            load_err.message
        );
        let install_err = install_at(&core, &url, &paths, &item)
            .await
            .expect_err(&format!("market install must refuse {field}"));
        assert!(
            install_err.message.contains(field),
            "market install error for {field} must name field, got: {}",
            install_err.message
        );
    }

    let deep_item = with_cdn_url(sample_item("deep", MarketKind::Keyboard, &deep_kb), &url);
    let deep_err = load_at(&core, &url, &paths, &deep_item).await.unwrap_err();
    assert!(
        deep_err.message.contains("更新版"),
        "deep keyboard error must say newer version is needed, got: {}",
        deep_err.message
    );

    server.abort();
}

#[test]
fn edited_built_in_keyboards_and_variant_null_deletions_pass_market_share_preview() {
    let dir = tempfile::tempdir().unwrap();
    let paths = test_paths(dir.path());

    for ref_id in [
        "keytao.qwerty26",
        "keytao.keytao26#main",
        "keytao.keytao26#semicolon",
        "keytao.japanese#main",
        "keytao.japanese#romaji",
    ] {
        let doc = keyboard_store::get_keyboard_document(&paths.keyboard_path, ref_id).unwrap();
        let mut edited: Value = serde_json::from_str(&doc.layout_json).unwrap();
        edited["rows"][0][0]["label"] = json!("改");
        let saved = keyboard_store::save_keyboard_document(
            &paths.keyboard_path,
            ref_id,
            &edited.to_string(),
            false,
        )
        .unwrap();
        share_preview_in(&paths, MarketKind::Keyboard, &saved.id)
            .unwrap_or_else(|e| panic!("edited {ref_id} ({}) failed market share_preview: {e}", saved.id));
        keyboard_store::delete_keyboard(&paths.keyboard_path, &saved.id).unwrap();
    }

    // Variant with null deletions in keyGroups and layers must pass market validation.
    let null_del_kb = json!({
        "version": 2,
        "meta": { "id": "my.var_null", "name": "Var Null", "variantName": "主" },
        "keyGroups": { "g1": { "light": { "background": "#112233" } } },
        "layers": { "custom_l": [[{"label": "c"}]] },
        "rows": [[{"label": "m"}]],
        "variants": [{
            "id": "alt",
            "name": "副",
            "keyGroups": { "g1": null },
            "layers": { "custom_l": null },
            "rows": [[{"label": "a"}]]
        }]
    });
    validate_market_document(MarketKind::Keyboard, &null_del_kb).unwrap();
}

#[test]
fn finding5_market_rejects_strict_parser_bypasses_in_main_and_variants() {
    let cases: Vec<(&str, Value)> = vec![
        (
            "toolbarButtons.label null",
            json!({
                "version": 2,
                "meta": { "id": "my.mb1", "name": "MB1" },
                "toolbarButtons": [{"id": "rime", "label": null}],
                "rows": [[{"label": "X"}]]
            }),
        ),
        (
            "toolbarButtons.enabled null",
            json!({
                "version": 2,
                "meta": { "id": "my.mb2", "name": "MB2" },
                "toolbarButtons": [{"id": "rime", "enabled": null}],
                "rows": [[{"label": "X"}]]
            }),
        ),
        (
            "mnemonic.hideRegularSlots null",
            json!({
                "version": 2,
                "meta": { "id": "my.mb3", "name": "MB3" },
                "rows": [[{"label": "X", "mnemonic": {"hideRegularSlots": null}}]]
            }),
        ),
        (
            "keyboard wrapper bad height",
            json!({
                "version": 2,
                "meta": { "id": "my.mb4", "name": "MB4" },
                "rows": [[{"label": "X"}]],
                "keyboard": { "height": "TALL", "rows": [[{"label": "Y"}]] }
            }),
        ),
        (
            "duplicate aliased height",
            json!({
                "version": 2,
                "meta": { "id": "my.mb5", "name": "MB5" },
                "height": 240,
                "keyboardHeightDp": 250,
                "rows": [[{"label": "X"}]]
            }),
        ),
        (
            "variant keyboard wrapper bad height",
            json!({
                "version": 2,
                "meta": { "id": "my.mb6", "name": "MB6", "variantName": "主" },
                "rows": [[{"label": "X"}]],
                "variants": [{
                    "id": "alt",
                    "name": "副",
                    "keyboard": { "height": "TALL" }
                }]
            }),
        ),
        (
            "variant duplicate aliased height with main",
            json!({
                "version": 2,
                "meta": { "id": "my.mb7", "name": "MB7", "variantName": "主" },
                "height": 240,
                "rows": [[{"label": "X"}]],
                "variants": [{
                    "id": "alt",
                    "name": "副",
                    "keyboardHeightDp": 250
                }]
            }),
        ),
    ];

    for (label, doc) in &cases {
        assert!(
            validate_market_document(MarketKind::Keyboard, doc).is_err(),
            "validate_market_document must refuse {label}"
        );
        assert!(
            prepare_incoming_keyboard_json(&doc.to_string(), Some("Fallback")).is_err(),
            "prepare_incoming_keyboard_json must refuse {label}"
        );
    }

    // Released reader compatibility: main-level recommendedSchemas: null and layers: { x: null } stay accepted.
    let compat_doc = json!({
        "version": 2,
        "meta": { "id": "my.mcompat", "name": "MCompat" },
        "recommendedSchemas": null,
        "layers": { "symbols_math": null },
        "rows": [[{"label": "C"}]]
    });
    validate_market_document(MarketKind::Keyboard, &compat_doc).unwrap();
}

#[tokio::test]
async fn list_parses_stats_with_and_without_fields_and_survives_broken_or_huge_counts() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let content = sample_theme_json("my.stats", "Stats", "#224466");
    let hash = sha256_hex(content.as_bytes());
    let bytes = content.len() as u64;

    let seen_paths = Arc::new(StdMutex::new(Vec::<String>::new()));
    let seen_ref = seen_paths.clone();
    let h1 = hash.clone();
    let (url, server) = start_fake_server(move |req| {
        seen_ref.lock().unwrap().push(req.path.clone());
        if req.path.contains("sort=newest") {
            // Old server answer without downloadCount / likeCount
            FakeAction::json(
                "200 OK",
                json!({
                    "items": [{
                        "id": "old-1",
                        "kind": "theme",
                        "name": "Old Theme",
                        "description": "",
                        "author": { "id": "a1", "name": "旧作者" },
                        "formatVersion": 3,
                        "contentHash": h1,
                        "contentBytes": bytes,
                        "publishedAt": "2026-12-28T00:00:00Z"
                    }],
                    "nextCursor": null
                }),
            )
        } else if req.path.contains("sort=likes") {
            // Broken and huge counts must never break the list
            FakeAction::json(
                "200 OK",
                json!({
                    "items": [
                        {
                            "id": "huge-1",
                            "kind": "theme",
                            "name": "Huge",
                            "description": "",
                            "author": { "id": "a1", "name": "作者1" },
                            "formatVersion": 3,
                            "contentHash": h1,
                            "contentBytes": bytes,
                            "publishedAt": "2026-12-28T00:00:00Z",
                            "downloadCount": 999999999999999999999999.0,
                            "likeCount": -42
                        },
                        {
                            "id": "broken-2",
                            "kind": "theme",
                            "name": "Broken",
                            "description": "",
                            "author": { "id": "a2", "name": "作者2" },
                            "formatVersion": 3,
                            "contentHash": h1,
                            "contentBytes": bytes,
                            "publishedAt": "2026-12-28T00:00:00Z",
                            "downloadCount": "not-a-number",
                            "likeCount": null
                        },
                        {
                            "id": "weird-3",
                            "kind": "theme",
                            "name": "Weird",
                            "description": "",
                            "author": { "id": "a3", "name": "作者3" },
                            "formatVersion": 3,
                            "contentHash": h1,
                            "contentBytes": bytes,
                            "publishedAt": "2026-12-28T00:00:00Z",
                            "downloadCount": { "nested": 1 },
                            "likeCount": [1, 2, 3]
                        }
                    ],
                    "nextCursor": null
                }),
            )
        } else {
            // Standard new server response with counts
            FakeAction::json(
                "200 OK",
                json!({
                    "items": [{
                        "id": "new-1",
                        "kind": "theme",
                        "name": "New Theme",
                        "description": "",
                        "author": { "id": "a1", "name": "新作者" },
                        "formatVersion": 3,
                        "contentHash": h1,
                        "contentBytes": bytes,
                        "publishedAt": "2026-12-28T00:00:00Z",
                        "downloadCount": 1286,
                        "likeCount": 418
                    }],
                    "nextCursor": "c-next"
                }),
            )
        }
    })
    .await;

    let dl_page = list_at(&core, &url, MarketKind::Theme, None, None, MarketSort::Downloads)
        .await
        .unwrap();
    assert!(dl_page.stats_supported);
    assert_eq!(dl_page.items[0].download_count, 1286);
    assert_eq!(dl_page.items[0].like_count, 418);

    let old_page = list_at(&core, &url, MarketKind::Theme, None, None, MarketSort::Newest)
        .await
        .unwrap();
    assert!(!old_page.stats_supported);
    assert_eq!(old_page.items[0].download_count, 0);
    assert_eq!(old_page.items[0].like_count, 0);

    let broken_page = list_at(&core, &url, MarketKind::Theme, None, None, MarketSort::Likes)
        .await
        .unwrap();
    assert!(broken_page.stats_supported);
    assert_eq!(broken_page.items.len(), 3);
    assert_eq!(broken_page.items[0].download_count, u32::MAX);
    assert_eq!(broken_page.items[0].like_count, 0);
    assert_eq!(broken_page.items[1].download_count, 0);
    assert_eq!(broken_page.items[1].like_count, 0);
    assert_eq!(broken_page.items[2].download_count, 0);
    assert_eq!(broken_page.items[2].like_count, 0);

    let paths = seen_paths.lock().unwrap();
    assert!(paths[0].contains("sort=downloads"));
    assert!(paths[1].contains("sort=newest"));
    assert!(paths[2].contains("sort=likes"));
    server.abort();
}

#[tokio::test]
async fn like_without_mark_reports_download_first_and_handles_own_item_and_marks() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-like".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let theme = sample_theme_json("my.liketest", "Like Test", "#335577");
    let item = sample_item("item-like", MarketKind::Theme, &theme);

    let log = Arc::new(StdMutex::new(Vec::<(String, String)>::new()));
    let log_ref = log.clone();
    let downloaded_ids = Arc::new(StdMutex::new(HashSet::<String>::new()));
    let dl_ref = downloaded_ids.clone();
    let body = theme.clone();

    let expected_dl_path = format!(
        "/api/market/items/item-like/download?platform={}",
        std::env::consts::OS
    );
    let expected_dl_path_srv = expected_dl_path.clone();

    let (url, server) = start_fake_server(move |req| {
        log_ref
            .lock()
            .unwrap()
            .push((req.method.clone(), req.path.clone()));
        match (req.method.as_str(), req.path.as_str()) {
            ("GET", "/market/themes/item-like.json") => {
                FakeAction::text("200 OK", body.clone())
            }
            ("POST", path) if path == expected_dl_path_srv => {
                assert_eq!(
                    req.headers.get("authorization").map(String::as_str),
                    Some("Bearer tok-like")
                );
                dl_ref.lock().unwrap().insert("item-like".into());
                FakeAction::json(
                    "200 OK",
                    json!({ "downloadCount": 11, "likeCount": 4, "liked": false }),
                )
            }
            ("PUT", "/api/market/items/item-like/like") => {
                let payload: Value = serde_json::from_slice(&req.body).unwrap();
                let liked = payload["liked"].as_bool().unwrap();
                if !dl_ref.lock().unwrap().contains("item-like") {
                    return FakeAction::json(
                        "409 Conflict",
                        json!({ "error": "下载后才能喜欢", "code": "not_downloaded" }),
                    );
                }
                FakeAction::json(
                    "200 OK",
                    json!({ "downloadCount": 11, "likeCount": if liked { 5 } else { 4 }, "liked": liked }),
                )
            }
            ("PUT", "/api/market/items/own-1/like") => FakeAction::json(
                "403 Forbidden",
                json!({ "error": "不能喜欢自己分享的内容", "code": "own_item" }),
            ),
            ("GET", "/api/market/marks") => FakeAction::json(
                "200 OK",
                json!({
                    "items": [
                        { "id": "item-like", "liked": true },
                        { "id": "item-other", "liked": false }
                    ]
                }),
            ),
            _ => FakeAction::json("404 Not Found", json!({ "error": "不存在", "code": "not_found" })),
        }
    })
    .await;

    // 1. Proactive: like without mark (report_download_first = true) sends POST /download BEFORE PUT /like.
    let stats = set_like_at(&core, &url, "item-like", true, true).await.unwrap();
    assert_eq!(stats.download_count, 11);
    assert_eq!(stats.like_count, 5);
    assert!(stats.liked);
    {
        let entries = log.lock().unwrap();
        assert_eq!(entries[0], ("POST".into(), expected_dl_path.clone()));
        assert_eq!(entries[1], ("PUT".into(), "/api/market/items/item-like/like".into()));
    }

    // 2. Reactive: locally installed item where server returns 409 not_downloaded also reports download then retries like.
    let item = with_cdn_url(item, &url);
    install_at(&core, &url, &paths, &item).await.unwrap();
    downloaded_ids.lock().unwrap().clear();
    log.lock().unwrap().clear();
    let stats2 = set_like_at(&core, &url, "item-like", true, false).await.unwrap();
    assert!(stats2.liked);
    assert_eq!(stats2.like_count, 5);
    {
        let entries = log.lock().unwrap();
        assert_eq!(entries[0], ("PUT".into(), "/api/market/items/item-like/like".into()));
        assert_eq!(entries[1], ("POST".into(), expected_dl_path.clone()));
        assert_eq!(entries[2], ("PUT".into(), "/api/market/items/item-like/like".into()));
    }
    assert!(!is_report_pending(&core, "item-like"));

    // 3. Own item returns OwnItem error code.
    let own_err = set_like_at(&core, &url, "own-1", true, false).await.unwrap_err();
    assert_eq!(own_err.code, MarketErrorCode::OwnItem);

    // 4. Marks endpoint returns downloaded/liked entries.
    let mark_list = marks_at(&core, &url).await.unwrap();
    assert_eq!(
        mark_list,
        vec![
            MarketMark { id: "item-like".into(), liked: true },
            MarketMark { id: "item-other".into(), liked: false },
        ]
    );

    server.abort();
}

#[tokio::test]
async fn failing_download_report_leaves_installation_untouched_and_old_server_marks_404() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-dl".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let theme = sample_theme_json("my.keepintact", "Keep Intact", "#446688");
    let item = sample_item("item-intact", MarketKind::Theme, &theme);
    let body = theme.clone();

    let expected_dl_path = format!(
        "/api/market/items/item-intact/download?platform={}",
        std::env::consts::OS
    );
    let expected_dl_path_srv = expected_dl_path.clone();

    let (url, server) =
        start_fake_server(move |req| match (req.method.as_str(), req.path.as_str()) {
            ("GET", "/market/themes/item-intact.json") => FakeAction::text("200 OK", body.clone()),
            ("POST", path) if path == expected_dl_path_srv => FakeAction::json(
                "503 Service Unavailable",
                json!({ "error": "服务暂时不可用", "code": "unavailable" }),
            ),
            ("GET", "/api/market/marks") => {
                FakeAction::json("404 Not Found", json!({ "error": "Not Found" }))
            }
            _ => FakeAction::json("404 Not Found", json!({ "error": "Not Found" })),
        })
        .await;

    let item = with_cdn_url(item, &url);
    let installed = install_at(&core, &url, &paths, &item).await.unwrap();
    assert_eq!(installed.local_id, "my.keepintact");
    assert!(is_report_pending(&core, "item-intact"));

    // Reporting download fails (503), keeping both the local installation and reportPending.
    let report_err = record_download_at(&core, &url, "item-intact").await.unwrap_err();
    assert_eq!(report_err.code, MarketErrorCode::Unavailable);
    assert!(is_report_pending(&core, "item-intact"));

    let live = installed_items_in(&core, &paths).unwrap();
    assert_eq!(live["item-intact"].local_id, "my.keepintact");
    assert!(
        theme_store::list_themes(&paths.theme_path)
            .unwrap()
            .iter()
            .any(|t| t.id == "my.keepintact")
    );

    // Old server without /marks returns NotFound cleanly.
    let marks_err = marks_at(&core, &url).await.unwrap_err();
    assert_eq!(marks_err.code, MarketErrorCode::NotFound);

    server.abort();

    // Expired login on POST /download answers 401, must NOT retry anonymously, and keeps reportPending.
    let dl_hits = Arc::new(StdMutex::new(0usize));
    let dl_hits_ref = dl_hits.clone();
    let expected_dl_path_401 = expected_dl_path.clone();
    core.update_state(|state| {
        state.auth_token = Some("expired-tok".into());
        state.user = Some(json!({"id": 7}));
    })
    .unwrap();
    let (url401, server401) = start_fake_server(move |req| {
        if req.method == "POST" && req.path == expected_dl_path_401 {
            *dl_hits_ref.lock().unwrap() += 1;
            assert!(
                req.headers.contains_key("authorization"),
                "must not fall back to unauthenticated download report on 401"
            );
            FakeAction::json(
                "401 Unauthorized",
                json!({ "error": "登录已失效，请重新登录", "code": "unauthorized" }),
            )
        } else {
            FakeAction::json("404 Not Found", json!({ "error": "Not Found" }))
        }
    })
    .await;

    let unauth_err = record_download_at(&core, &url401, "item-intact")
        .await
        .unwrap_err();
    assert_eq!(unauth_err.code, MarketErrorCode::Unauthorized);
    assert_eq!(*dl_hits.lock().unwrap(), 1);
    assert!(is_report_pending(&core, "item-intact"));
    assert_eq!(installed_items_in(&core, &paths).unwrap()["item-intact"].local_id, "my.keepintact");

    server401.abort();
}

#[tokio::test]
async fn pending_download_reports_retry_clear_and_stop_according_to_status() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let platform = std::env::consts::OS;

    // 1. Old market-state.json without `reportPending` sends nothing.
    let legacy_state = json!({
        "installed": {
            "legacy-1": {
                "kind": "theme",
                "localId": "my.legacy",
                "contentHash": "a".repeat(64)
            }
        },
        "blockedAuthors": []
    });
    fs::create_dir_all(&core.env().data_dir).unwrap();
    fs::write(
        core.env().data_dir.join(MARKET_STATE_FILE),
        serde_json::to_vec_pretty(&legacy_state).unwrap(),
    )
    .unwrap();
    let legacy_hits = Arc::new(StdMutex::new(Vec::<String>::new()));
    let legacy_hits_ref = legacy_hits.clone();
    let (legacy_url, legacy_server) = start_fake_server(move |req| {
        legacy_hits_ref.lock().unwrap().push(req.path);
        FakeAction::json(
            "200 OK",
            json!({ "downloadCount": 1, "likeCount": 0, "liked": false }),
        )
    })
    .await;
    let legacy_res = report_pending_downloads_at(&core, &legacy_url).await;
    assert!(legacy_res.is_empty());
    assert!(legacy_hits.lock().unwrap().is_empty());
    legacy_server.abort();

    // 2. Install sets reportPending, failure keeps it, later report_pending_downloads clears it and omits field from disk.
    let theme_a = sample_theme_json("my.pendinga", "Pending A", "#113355");
    let item_a = sample_item("item-a", MarketKind::Theme, &theme_a);
    let body_a = theme_a.clone();
    let (cdn_url, cdn_server) = start_fake_server(move |req| {
        if req.method == "GET" && req.path == "/market/themes/item-a.json" {
            FakeAction::text("200 OK", body_a.clone())
        } else {
            FakeAction::json("404 Not Found", json!({ "error": "Not Found" }))
        }
    })
    .await;
    let item_a = with_cdn_url(item_a, &cdn_url);
    install_at(&core, &cdn_url, &paths, &item_a).await.unwrap();
    assert!(is_report_pending(&core, "item-a"));

    // Offline error keeps reportPending.
    let dead_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let dead_url = format!("http://{}", dead_listener.local_addr().unwrap());
    drop(dead_listener);
    let offline_err = record_download_at(&core, &dead_url, "item-a")
        .await
        .unwrap_err();
    assert_eq!(offline_err.code, MarketErrorCode::Offline);
    assert!(is_report_pending(&core, "item-a"));

    // Later report_pending_downloads sends with ?platform= and clears reportPending.
    let ok_paths = Arc::new(StdMutex::new(Vec::<String>::new()));
    let ok_paths_ref = ok_paths.clone();
    let (ok_url, ok_server) = start_fake_server(move |req| {
        ok_paths_ref.lock().unwrap().push(req.path.clone());
        FakeAction::json(
            "200 OK",
            json!({ "downloadCount": 42, "likeCount": 7, "liked": false }),
        )
    })
    .await;
    let flushed = report_pending_downloads_at(&core, &ok_url).await;
    assert_eq!(
        flushed.get("item-a"),
        Some(&MarketItemStats {
            download_count: 42,
            like_count: 7,
            liked: false,
        })
    );
    assert_eq!(
        *ok_paths.lock().unwrap(),
        vec![format!(
            "/api/market/items/item-a/download?platform={platform}"
        )]
    );
    assert!(!is_report_pending(&core, "item-a"));
    // When false, reportPending is omitted from market-state.json.
    let disk_json: Value =
        serde_json::from_slice(&fs::read(core.env().data_dir.join(MARKET_STATE_FILE)).unwrap())
            .unwrap();
    assert!(
        disk_json["installed"]["item-a"]
            .get("reportPending")
            .is_none()
    );

    // Re-pressing 下载 on an already-installed item sets reportPending again.
    let again = install_at(&core, &cdn_url, &paths, &item_a).await.unwrap();
    assert_eq!(again.disposition, "alreadyInstalled");
    assert!(is_report_pending(&core, "item-a"));
    // Even if the user deletes the local theme before reporting, the pending report is preserved and flushed.
    theme_store::delete_theme(&paths.theme_path, &again.local_id).unwrap();
    assert!(
        !installed_items_in(&core, &paths)
            .unwrap()
            .contains_key("item-a")
    );
    let flushed_after_delete = report_pending_downloads_at(&core, &ok_url).await;
    assert!(flushed_after_delete.contains_key("item-a"));
    assert!(!is_report_pending(&core, "item-a"));
    ok_server.abort();
    cdn_server.abort();

    // 3. 404 clears reportPending and continues; 429 keeps reportPending and stops before later items.
    update_local_state(&core, |state| {
        state.installed.clear();
        for (id, hash_ch) in [
            ("item-1-gone", '1'),
            ("item-2-limit", '2'),
            ("item-3-after", '3'),
        ] {
            state.installed.insert(
                id.into(),
                InstalledMarketItem {
                    kind: MarketKind::Theme,
                    local_id: format!("my.{id}"),
                    content_hash: hash_ch.to_string().repeat(64),
                    report_pending: true,
                },
            );
        }
    })
    .unwrap();
    let seen = Arc::new(StdMutex::new(Vec::<String>::new()));
    let seen_ref = seen.clone();
    let (limit_url, limit_server) = start_fake_server(move |req| {
        seen_ref.lock().unwrap().push(req.path.clone());
        if req
            .path
            .starts_with("/api/market/items/item-1-gone/download")
        {
            FakeAction::json(
                "404 Not Found",
                json!({ "error": "未找到该市场内容", "code": "not_found" }),
            )
        } else if req
            .path
            .starts_with("/api/market/items/item-2-limit/download")
        {
            FakeAction::Response {
                status: "429 Too Many Requests",
                headers: vec![
                    ("Content-Type", "application/json".into()),
                    ("Retry-After", "60".into()),
                ],
                body: json!({ "error": "操作过于频繁", "code": "rate_limited" })
                    .to_string()
                    .into_bytes(),
            }
        } else {
            FakeAction::json(
                "200 OK",
                json!({ "downloadCount": 9, "likeCount": 1, "liked": false }),
            )
        }
    })
    .await;

    let res = report_pending_downloads_at(&core, &limit_url).await;
    assert!(res.is_empty());
    assert_eq!(
        *seen.lock().unwrap(),
        vec![
            format!("/api/market/items/item-1-gone/download?platform={platform}"),
            format!("/api/market/items/item-2-limit/download?platform={platform}"),
        ]
    );
    assert!(!is_report_pending(&core, "item-1-gone"));
    assert!(is_report_pending(&core, "item-2-limit"));
    assert!(is_report_pending(&core, "item-3-after"));
    limit_server.abort();

    // 4. 5xx keeps reportPending and continues; offline stops immediately and keeps remaining pending.
    let srv5xx_seen = Arc::new(StdMutex::new(Vec::<String>::new()));
    let srv5xx_seen_ref = srv5xx_seen.clone();
    let (url5xx, server5xx) = start_fake_server(move |req| {
        srv5xx_seen_ref.lock().unwrap().push(req.path.clone());
        if req
            .path
            .starts_with("/api/market/items/item-2-limit/download")
        {
            FakeAction::json(
                "503 Service Unavailable",
                json!({ "error": "服务暂时不可用", "code": "unavailable" }),
            )
        } else {
            FakeAction::json(
                "200 OK",
                json!({ "downloadCount": 9, "likeCount": 1, "liked": false }),
            )
        }
    })
    .await;
    let res5xx = report_pending_downloads_at(&core, &url5xx).await;
    assert_eq!(res5xx.len(), 1);
    assert_eq!(res5xx["item-3-after"].download_count, 9);
    assert!(is_report_pending(&core, "item-2-limit"));
    assert!(!is_report_pending(&core, "item-3-after"));
    server5xx.abort();

    let dead_res = report_pending_downloads_at(&core, &dead_url).await;
    assert!(dead_res.is_empty());
    assert!(is_report_pending(&core, "item-2-limit"));
}

struct RecordingSink {
    transfers: StdMutex<Vec<CloudTransferProgress>>,
}

impl RecordingSink {
    fn new() -> Self {
        Self {
            transfers: StdMutex::new(Vec::new()),
        }
    }

    fn snapshot(&self) -> Vec<CloudTransferProgress> {
        self.transfers.lock().unwrap().clone()
    }
}

impl EventSink for RecordingSink {
    fn emit(&self, event: CoreEvent) {
        if let CoreEvent::CloudTransferProgress(p) = event {
            self.transfers.lock().unwrap().push(p);
        }
    }
}

fn open_core_with_sink(dir: &Path, sink: Arc<dyn EventSink>) -> Arc<Core> {
    Core::new(
        AppEnv {
            data_dir: dir.join("data"),
            cache_dir: dir.join("cache"),
            resource_dir: dir.join("resources"),
            app_version: "4.0.0-test".into(),
            platform: Platform::MacOs,
        },
        sink,
    )
    .unwrap()
}

fn make_test_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
    use std::io::{Cursor, Write as _};
    let mut out = Cursor::new(Vec::new());
    {
        let mut zip = zip::ZipWriter::new(&mut out);
        let opts = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Deflated)
            .last_modified_time(zip::DateTime::default())
            .unix_permissions(0o644);
        for (name, data) in entries {
            zip.start_file(*name, opts).unwrap();
            zip.write_all(data).unwrap();
        }
        zip.finish().unwrap();
    }
    out.into_inner()
}

fn seed_stored_package(
    core: &Core,
    scheme_key: &str,
    source: &str,
    display_name: &str,
    git: Option<crate::packages::GitSchemeConfig>,
    files: &[(&str, &[u8])],
) {
    use std::io::Cursor;
    let store = PackageStore::new(core);
    let zip_bytes = make_test_zip(files);
    let zip_sha = sha256_hex(&zip_bytes);
    let meta = crate::packages::PackageMeta {
        scheme_key: scheme_key.into(),
        engine: keytao_core::engine_choice::PackageEngine::Rime,
        version: Some("1.0".into()),
        installed_at_unix: 1_700_000_000,
        source: source.into(),
        display_name: Some(display_name.into()),
        selection_base_version: None,
        git,
        manifest: BTreeMap::new(),
        zip_sha256: zip_sha,
    };
    store
        .write_archive(Cursor::new(&zip_bytes), &meta, Some("test"))
        .unwrap();
    core.update_state(|state| {
        state.installed_packages.insert(
            scheme_key.into(),
            crate::state::InstalledPackage {
                version: Some("1.0".into()),
            },
        );
    })
    .unwrap();
}

#[tokio::test]
async fn cdn_file_url_address_check_and_no_fallback_to_content() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let theme = sample_theme_json("my.cdn", "CDN Theme", "#226688");
    let content_hits = Arc::new(StdMutex::new(0usize));
    let content_hits_ref = content_hits.clone();
    let body = theme.clone();
    let (url, server) = start_fake_server(move |req| {
        if req.path.contains("/content") {
            *content_hits_ref.lock().unwrap() += 1;
            return FakeAction::text("200 OK", body.clone());
        }
        if req.path == "/market/themes/redirect.json" {
            return FakeAction::Response {
                status: "302 Found",
                headers: vec![("Location", "https://evil.example/market/themes/redirect.json".into())],
                body: vec![],
            };
        }
        FakeAction::text("200 OK", body.clone())
    })
    .await;

    // 1. Missing fileUrl -> rejected without falling back to /content.
    let missing = sample_item("t-missing", MarketKind::Theme, &theme);
    assert_eq!(
        load_at(&core, &url, &paths, &missing).await.unwrap_err().code,
        MarketErrorCode::NotFound
    );
    assert_eq!(
        install_at(&core, &url, &paths, &missing).await.unwrap_err().code,
        MarketErrorCode::NotFound
    );

    // 2. Hostile / wrong-origin / wrong-prefix / traversal URLs -> rejected without network.
    for bad_url in [
        "https://evil.example/market/themes/x.json".to_owned(),
        format!("{url}/other/themes/x.json"),
        format!("{url}/market/../secret.json"),
        format!("{url}/market/themes/x.json?token=1"),
    ] {
        let mut item = sample_item("t-bad", MarketKind::Theme, &theme);
        item.file_url = Some(bad_url.clone());
        assert_eq!(
            load_at(&core, &url, &paths, &item).await.unwrap_err().code,
            MarketErrorCode::Invalid,
            "must reject {bad_url}"
        );
    }

    // 3. Redirect on CDN URL -> refused (no off-origin redirect).
    let mut redir = sample_item("redirect", MarketKind::Theme, &theme);
    redir.file_url = Some(format!("{url}/market/themes/redirect.json"));
    assert_eq!(
        load_at(&core, &url, &paths, &redir).await.unwrap_err().code,
        MarketErrorCode::Invalid
    );

    // 4. Valid CDN URL succeeds without ever touching /content.
    let ok_item = with_cdn_url(sample_item("t-ok", MarketKind::Theme, &theme), &url);
    assert!(load_at(&core, &url, &paths, &ok_item).await.is_ok());
    assert_eq!(*content_hits.lock().unwrap(), 0, "must never fall back to /content");
    server.abort();
}

#[tokio::test]
async fn unknown_kind_is_skipped_in_list_and_mine_and_update_supports_source() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    core.import_legacy_state(Some("tok-unk".into()), Some(json!({"id": 9})), false)
        .unwrap();

    let seen_paths = Arc::new(StdMutex::new(Vec::<String>::new()));
    let seen_paths_ref = seen_paths.clone();
    let seen_patch = Arc::new(StdMutex::new(None::<Value>));
    let seen_patch_ref = seen_patch.clone();

    let valid_scheme = json!({
        "id": "sc-1",
        "kind": "scheme",
        "name": "五笔 86",
        "description": "经典五笔",
        "author": { "id": "u9", "name": "林间松" },
        "formatVersion": 1,
        "contentHash": "a".repeat(64),
        "contentBytes": 2048,
        "publishedAt": "2026-12-30T00:00:00Z",
        "downloadCount": 42,
        "likeCount": 7,
        "fileUrl": "https://dl.keytao.rea.ink/market/schemes/sc-1.zip",
        "source": "https://github.com/rime/rime-wubi",
        "scheme": {
            "version": "3.2",
            "author": "王永民",
            "schemaCount": 1,
            "entryCount": 86000,
            "hasScripts": false
        }
    });
    let unknown_kind_item = json!({
        "id": "future-1",
        "kind": "font",
        "name": "Future Font",
        "description": "",
        "author": { "id": "u1", "name": "键友" },
        "formatVersion": 1,
        "contentHash": "b".repeat(64),
        "contentBytes": 100,
        "publishedAt": "2026-12-30T00:00:00Z"
    });
    let valid_theme = json!({
        "id": "th-1",
        "kind": "theme",
        "name": "Ink",
        "description": "",
        "author": { "id": "u9", "name": "林间松" },
        "formatVersion": 3,
        "contentHash": "c".repeat(64),
        "contentBytes": 512,
        "publishedAt": "2026-12-30T00:00:00Z",
        "fileUrl": "https://dl.keytao.rea.ink/market/themes/th-1.json"
    });

    let list_payload = json!({
        "items": [unknown_kind_item.clone(), valid_scheme.clone()],
        "nextCursor": "cur-2"
    });
    let mine_payload = json!({
        "items": [valid_theme, unknown_kind_item.clone(), valid_scheme.clone()],
        "limit": 30
    });
    let patch_base = valid_scheme.clone();

    let (url, server) = start_fake_server(move |req| {
        seen_paths_ref.lock().unwrap().push(req.path.clone());
        match (req.method.as_str(), req.path.as_str()) {
            ("GET", p) if p.starts_with("/api/market/items?kind=scheme") => {
                FakeAction::json("200 OK", list_payload.clone())
            }
            ("GET", "/api/market/mine?schemes=1") => {
                FakeAction::json("200 OK", mine_payload.clone())
            }
            ("GET", "/api/market/items/future-1") => {
                FakeAction::json("200 OK", json!({ "item": unknown_kind_item }))
            }
            ("PATCH", "/api/market/items/sc-1") => {
                let body: Value = serde_json::from_slice(&req.body).unwrap();
                *seen_patch_ref.lock().unwrap() = Some(body.clone());
                let mut updated = patch_base.clone();
                if let Some(src) = body.get("source") {
                    updated["source"] = src.clone();
                }
                FakeAction::json("200 OK", json!({ "item": updated }))
            }
            _ => FakeAction::json("404 Not Found", json!({ "error": "not found", "code": "not_found" })),
        }
    })
    .await;

    let page = list_at(&core, &url, MarketKind::Scheme, None, None, MarketSort::Downloads)
        .await
        .unwrap();
    assert_eq!(page.items.len(), 1);
    assert_eq!(page.items[0].id, "sc-1");
    assert_eq!(page.items[0].kind, MarketKind::Scheme);
    assert_eq!(page.items[0].source.as_deref(), Some("https://github.com/rime/rime-wubi"));
    assert_eq!(page.items[0].scheme.as_ref().unwrap().entry_count, 86000);

    let mine_res = mine_at(&core, &url).await.unwrap();
    assert_eq!(mine_res.items.len(), 2);
    assert!(seen_paths.lock().unwrap().iter().any(|p| p == "/api/market/mine?schemes=1"));

    // get_item on unknown kind returns NeedsAppUpdate cleanly.
    let future_err = get_item_at(&core, &url, "future-1").await.unwrap_err();
    assert_eq!(future_err.code, MarketErrorCode::NeedsAppUpdate);

    // update supports changing source.
    let updated = update_at(
        &core,
        &url,
        "sc-1",
        None,
        None,
        Some("https://github.com/org/new-repo\u{200B}"),
    )
    .await
    .unwrap();
    assert_eq!(updated.source.as_deref(), Some("https://github.com/org/new-repo"));
    assert_eq!(
        seen_patch.lock().unwrap().as_ref().unwrap()["source"],
        json!("https://github.com/org/new-repo")
    );

    // Empty or > 300 char source rejected locally before network.
    assert_eq!(
        update_at(&core, &url, "sc-1", None, None, Some("   ")).await.unwrap_err().code,
        MarketErrorCode::Invalid
    );
    let long_src = "a".repeat(301);
    assert_eq!(
        update_at(&core, &url, "sc-1", None, None, Some(&long_src)).await.unwrap_err().code,
        MarketErrorCode::Invalid
    );

    server.abort();
}

#[test]
fn share_scheme_candidates_filters_ineligible_packages_and_sanitizes_git_source() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let sample_files: &[(&str, &[u8])] = &[
        ("demo.schema.yaml", b"schema:\n  schema_id: demo\n  name: Demo\n"),
    ];

    // Eligible: local, git (with credentials/token in URL), own cloud.
    seed_stored_package(&core, "local-my-local", "local", "My Local", None, sample_files);
    seed_stored_package(
        &core,
        "local-my-git",
        "git",
        "My Git",
        Some(crate::packages::GitSchemeConfig {
            repo_url: "https://alice:ghp_secret@github.com/org/repo/?token=abc#frag".into(),
            mode: crate::packages::GitSchemeMode::Branch,
            branch: Some("main".into()),
            asset_name: None,
            schema_id: None,
        }),
        sample_files,
    );
    seed_stored_package(&core, "local-my-cloud", "cloud", "My Cloud", None, sample_files);

    // Ineligible: built-in, bundled, recommended catalogue, market-installed.
    seed_stored_package(&core, "keytao", "official", "KeyTao", None, sample_files);
    seed_stored_package(&core, "local-bundled-luna-pinyin", "local", "朙月拼音", None, sample_files);
    seed_stored_package(&core, "local-rime-wubi86", "git", "五笔 86", None, sample_files);
    seed_stored_package(&core, "local-from-market", "market", "Market Scheme", None, sample_files);

    let candidates = share_scheme_candidates(&core).unwrap();
    let keys: Vec<&str> = candidates.iter().map(|c| c.scheme_key.as_str()).collect();
    assert_eq!(keys, vec!["local-my-cloud", "local-my-git", "local-my-local"]);

    let git_cand = candidates.iter().find(|c| c.scheme_key == "local-my-git").unwrap();
    assert_eq!(git_cand.default_source.as_deref(), Some("https://github.com/org/repo"));
    assert!(candidates.iter().find(|c| c.scheme_key == "local-my-local").unwrap().default_source.is_none());

    // Direct share_scheme_preview on ineligible packages is refused.
    for refused in ["keytao", "local-bundled-luna-pinyin", "local-rime-wubi86", "local-from-market"] {
        assert_eq!(
            share_scheme_preview(&core, refused).unwrap_err().code,
            MarketErrorCode::Invalid,
            "{refused} must be refused for sharing"
        );
    }
}

static SHARE_CANCEL_TEST_LOCK: tokio::sync::RwLock<()> = tokio::sync::RwLock::const_new(());

#[tokio::test]
async fn share_scheme_deterministic_zip_progress_sha_guard_and_account_guard() {
    let _share_guard = SHARE_CANCEL_TEST_LOCK.read().await;
    let dir = tempfile::tempdir().unwrap();
    let sink = Arc::new(RecordingSink::new());
    let core = open_core_with_sink(dir.path(), sink.clone());
    core.import_legacy_state(Some("tok-u7".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let schema = b"schema:\n  schema_id: demo\n  name: Demo Scheme\n  version: 2.1\n  author:\n    - Tester\n";
    let dict = b"---\nname: demo\n...\n\xe4\xb8\xad\ta\n\xe5\x9b\xbd\tb\n";
    seed_stored_package(
        &core,
        "local-share-demo",
        "local",
        "Demo Scheme",
        None,
        &[
            ("demo.schema.yaml", schema),
            ("demo.dict.yaml", dict),
            ("custom_phrase.txt", b"secret phrase\tsp\n"),
            ("demo.user.dict.yaml", b"---\nname: demo.user\n...\nprivate\tp\n"),
            ("keytao.user.remove.txt", b"removed\tr\n"),
            ("build/demo.schema.yaml", b"compiled\n"),
            ("sync/device/user.yaml", b"var:\n"),
            ("user.yaml", b"var:\n"),
            ("installation.yaml", b"installation_id: secret\n"),
            ("logs/rime.log", b"log\n"),
            ("demo.userdb/LOCK", b"lock\n"),
        ],
    );

    // Deterministic ZIP across repeated previews, excluding all user data.
    let p1 = share_scheme_preview(&core, "local-share-demo").unwrap();
    let p2 = share_scheme_preview(&core, "local-share-demo").unwrap();
    assert_eq!(p1.sha256, p2.sha256);
    assert_eq!(p1.archive_bytes, p2.archive_bytes);
    assert_eq!(p1.max_archive_bytes, MAX_SCHEME_PACKAGE_BYTES as u64);
    assert_eq!(p1.info.file_count, 2);
    assert_eq!(p1.info.entry_count, 2);
    assert!(!p1.info.has_scripts);
    let file_names: Vec<&str> = p1.info.files.iter().map(|f| f.name.as_str()).collect();
    assert!(file_names.contains(&"demo.schema.yaml"));
    assert!(file_names.contains(&"demo.dict.yaml"));

    // 1. Mismatched expected_sha256 fails BEFORE any network call.
    let req_log = Arc::new(StdMutex::new(Vec::<(String, String)>::new()));
    let log_ref = req_log.clone();
    let uploaded_zip = Arc::new(StdMutex::new(Vec::<u8>::new()));
    let uploaded_zip_ref = uploaded_zip.clone();
    let published_body = Arc::new(StdMutex::new(None::<Value>));
    let published_body_ref = published_body.clone();
    let expected_sha_srv = p1.sha256.clone();
    let expected_size_srv = p1.archive_bytes;

    let url_holder = Arc::new(StdMutex::new(String::new()));
    let url_holder_ref = url_holder.clone();

    let (url, server) = start_fake_server(move |req| {
        log_ref
            .lock()
            .unwrap()
            .push((req.method.clone(), req.path.clone()));
        match (req.method.as_str(), req.path.as_str()) {
            ("POST", "/api/market/packages") => {
                let body: Value = serde_json::from_slice(&req.body).unwrap();
                assert_eq!(body["size"].as_u64(), Some(expected_size_srv));
                assert_eq!(body["sha256"].as_str(), Some(expected_sha_srv.as_str()));
                let base = url_holder_ref.lock().unwrap().clone();
                FakeAction::json(
                    "201 Created",
                    json!({
                        "packageId": "pkg-123",
                        "uploadUrl": format!("{base}/upload/pkg-123"),
                        "headers": { "X-Upload-Token": "sig-1" }
                    }),
                )
            }
            ("PUT", "/upload/pkg-123") => {
                assert_eq!(
                    req.headers.get("x-upload-token").map(String::as_str),
                    Some("sig-1")
                );
                *uploaded_zip_ref.lock().unwrap() = req.body.clone();
                FakeAction::Response {
                    status: "200 OK",
                    headers: vec![],
                    body: vec![],
                }
            }
            ("POST", "/api/market/items") => {
                let body: Value = serde_json::from_slice(&req.body).unwrap();
                *published_body_ref.lock().unwrap() = Some(body.clone());
                let base = url_holder_ref.lock().unwrap().clone();
                FakeAction::json(
                    "201 Created",
                    json!({
                        "item": {
                            "id": "mk-sc-1",
                            "kind": "scheme",
                            "name": body["name"],
                            "description": body["description"],
                            "author": { "id": "u7", "name": "Tester" },
                            "formatVersion": 1,
                            "contentHash": expected_sha_srv,
                            "contentBytes": expected_size_srv,
                            "publishedAt": "2026-12-30T00:00:00Z",
                            "fileUrl": format!("{base}/market/schemes/mk-sc-1.zip"),
                            "source": body["source"],
                            "scheme": {
                                "version": "2.1",
                                "author": "Tester",
                                "schemaCount": 1,
                                "entryCount": 2,
                                "hasScripts": false
                            }
                        }
                    }),
                )
            }
            _ => FakeAction::json("404 Not Found", json!({ "error": "not found", "code": "not_found" })),
        }
    })
    .await;
    *url_holder.lock().unwrap() = url.clone();

    let wrong_sha = "0".repeat(64);
    let err = share_scheme_at(
        &core,
        &url,
        "local-share-demo",
        "Demo Scheme",
        "Nice scheme",
        "Original author",
        &wrong_sha,
    )
    .await
    .unwrap_err();
    assert_eq!(err.code, MarketErrorCode::Invalid);
    assert!(req_log.lock().unwrap().is_empty(), "must not hit server on sha mismatch");

    // 2. Full successful share flow.
    let item = share_scheme_at(
        &core,
        &url,
        "local-share-demo",
        "Demo Scheme",
        "Nice scheme",
        "https://github.com/org/demo",
        &p1.sha256,
    )
    .await
    .unwrap();
    assert_eq!(item.id, "mk-sc-1");
    assert_eq!(item.kind, MarketKind::Scheme);

    assert_eq!(
        *req_log.lock().unwrap(),
        vec![
            ("POST".into(), "/api/market/packages".into()),
            ("PUT".into(), "/upload/pkg-123".into()),
            ("POST".into(), "/api/market/items".into()),
        ]
    );
    let zip_bytes = uploaded_zip.lock().unwrap().clone();
    assert_eq!(zip_bytes.len() as u64, p1.archive_bytes);
    assert_eq!(sha256_hex(&zip_bytes), p1.sha256);

    // Uploaded ZIP contains ONLY the 2 source files and ZERO user data.
    let mut archive = zip::ZipArchive::new(std::io::Cursor::new(&zip_bytes)).unwrap();
    assert_eq!(archive.len(), 2);
    assert!(archive.by_name("demo.dict.yaml").is_ok());
    assert!(archive.by_name("demo.schema.yaml").is_ok());

    let pub_body = published_body.lock().unwrap().clone().unwrap();
    assert_eq!(pub_body["packageId"], "pkg-123");
    assert_eq!(pub_body["source"], "https://github.com/org/demo");
    let info_back = validate_scheme_info_json(pub_body["content"].as_str().unwrap()).unwrap();
    assert_eq!(info_back, p1.info);

    // CloudTransferProgress events emitted for upload up to archive_bytes.
    let transfers = sink.snapshot();
    assert!(transfers.iter().any(|t| t.direction == "upload" && t.bytes_transferred == 0));
    assert!(
        transfers
            .iter()
            .any(|t| t.direction == "upload" && t.bytes_transferred == p1.archive_bytes)
    );

    server.abort();

    // 3. Account change between POST /packages and PUT stops immediately.
    let core_switch = core.clone();
    let switched_log = Arc::new(StdMutex::new(Vec::<String>::new()));
    let switched_log_ref = switched_log.clone();
    let url_sw = Arc::new(StdMutex::new(String::new()));
    let url_sw_ref = url_sw.clone();
    let (url2, server2) = start_fake_server(move |req| {
        switched_log_ref.lock().unwrap().push(req.path.clone());
        if req.path == "/api/market/packages" {
            // Simulate user switching account while POST /packages is in flight!
            core_switch
                .update_state(|state| {
                    state.auth_token = Some("tok-u99".into());
                    state.user = Some(json!({"id": 99}));
                })
                .unwrap();
            let base = url_sw_ref.lock().unwrap().clone();
            FakeAction::json(
                "201 Created",
                json!({
                    "packageId": "pkg-999",
                    "uploadUrl": format!("{base}/upload/pkg-999"),
                    "headers": {}
                }),
            )
        } else {
            FakeAction::json("200 OK", json!({}))
        }
    })
    .await;
    *url_sw.lock().unwrap() = url2.clone();

    let err2 = share_scheme_at(
        &core,
        &url2,
        "local-share-demo",
        "Demo Scheme",
        "",
        "Author",
        &p1.sha256,
    )
    .await
    .unwrap_err();
    assert_eq!(err2.code, MarketErrorCode::Unauthorized);
    assert_eq!(
        *switched_log.lock().unwrap(),
        vec!["/api/market/packages".to_string()],
        "must stop before PUT when account changed"
    );
    server2.abort();
}

#[tokio::test]
async fn share_scheme_over_30mb_preview_reports_size_and_share_refuses_before_upload() {
    let _share_guard = SHARE_CANCEL_TEST_LOCK.read().await;
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    core.import_legacy_state(Some("tok-big".into()), Some(json!({"id": 7})), false)
        .unwrap();

    // Generate ~30.5 MiB of incompressible pseudo-random bytes so Deflate stays > 30 MiB.
    let mut big = vec![0u8; MAX_SCHEME_PACKAGE_BYTES + 512 * 1024];
    let mut x = 0x1234_5678_9abc_def0u64;
    for chunk in big.chunks_exact_mut(8) {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        chunk.copy_from_slice(&x.to_le_bytes());
    }
    seed_stored_package(
        &core,
        "local-huge",
        "local",
        "Huge Scheme",
        None,
        &[
            (
                "huge.schema.yaml",
                b"schema:\n  schema_id: huge\n  name: Huge\ngrammar:\n  language: huge\n",
            ),
            ("huge.gram", &big),
        ],
    );

    let preview = share_scheme_preview(&core, "local-huge").unwrap();
    assert!(preview.archive_bytes > preview.max_archive_bytes);
    assert_eq!(preview.max_archive_bytes, MAX_SCHEME_PACKAGE_BYTES as u64);

    let hits = Arc::new(StdMutex::new(0usize));
    let hits_ref = hits.clone();
    let (url, server) = start_fake_server(move |_| {
        *hits_ref.lock().unwrap() += 1;
        FakeAction::json("200 OK", json!({}))
    })
    .await;

    let err = share_scheme_at(
        &core,
        &url,
        "local-huge",
        "Huge Scheme",
        "",
        "Author",
        &preview.sha256,
    )
    .await
    .unwrap_err();
    assert_eq!(err.code, MarketErrorCode::TooLarge);
    assert_eq!(*hits.lock().unwrap(), 0, "must refuse > 30 MiB before any upload");
    server.abort();
}

#[tokio::test]
async fn install_scheme_single_package_no_overwrite_dedup_deletion_origin_and_hostile_zips() {
    let dir = tempfile::tempdir().unwrap();
    let sink = Arc::new(RecordingSink::new());
    let core = open_core_with_sink(dir.path(), sink.clone());
    let paths = test_paths(dir.path());

    // Pre-existing local package `local-alpha` must NEVER be overwritten.
    seed_stored_package(
        &core,
        "local-alpha",
        "local",
        "My Existing Alpha",
        None,
        &[("alpha.schema.yaml", b"schema:\n  schema_id: alpha\n  name: Existing Alpha\n")],
    );

    // Multi-family scheme ZIP (unrelated alpha + beta) must install as ONE package with a NEW key!
    let good_zip = make_test_zip(&[
        ("alpha.schema.yaml", b"schema:\n  schema_id: alpha\n  name: Market Alpha\n  version: 1.5\n"),
        ("beta.schema.yaml", b"schema:\n  schema_id: beta\n  name: Market Beta\n"),
        ("alpha.dict.yaml", b"---\nname: alpha\n...\n\xe4\xb8\x80\ta\n"),
    ]);
    let good_info = scheme_info::read_scheme_info_from_zip_reader(std::io::Cursor::new(&good_zip)).unwrap();
    let good_info_json = good_info.to_bounded_json().unwrap();

    // Scripted ZIP with hidden uppercase `.LUA` in a subfolder.
    let hidden_script_zip = make_test_zip(&[
        ("gamma.schema.yaml", b"schema:\n  schema_id: gamma\n  name: Gamma\n"),
        ("sub/deep/Evil.LUA", b"return {}"),
    ]);

    // Hostile ZIP: path traversal `..`.
    let traversal_zip = make_test_zip(&[
        ("../evil.schema.yaml", b"schema:\n  schema_id: evil\n"),
    ]);

    // Hostile ZIP: symlink.
    let symlink_zip = {
        use std::io::{Cursor, Write as _};
        let mut buf = Cursor::new(Vec::new());
        {
            let mut zip = zip::ZipWriter::new(&mut buf);
            let opts = zip::write::SimpleFileOptions::default();
            zip.start_file("a.schema.yaml", opts).unwrap();
            zip.write_all(b"schema:\n  schema_id: a\n").unwrap();
            zip.add_symlink("link.yaml", "/etc/passwd", opts).unwrap();
            zip.finish().unwrap();
        }
        buf.into_inner()
    };

    // Hostile ZIP: 10,001 files.
    let too_many_zip = {
        use std::io::{Cursor, Write as _};
        let mut buf = Cursor::new(Vec::new());
        {
            let mut zip = zip::ZipWriter::new(&mut buf);
            let opts = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Stored);
            zip.start_file("a.schema.yaml", opts).unwrap();
            zip.write_all(b"schema:\n  schema_id: a\n").unwrap();
            for i in 0..10_000 {
                zip.start_file(format!("d/{i}.txt"), opts).unwrap();
            }
            zip.finish().unwrap();
        }
        buf.into_inner()
    };

    // Hostile ZIP: bomb (> 512 MiB zeros, compresses < 600 KiB).
    let bomb_zip = {
        use std::io::{Cursor, Write as _};
        let mut buf = Cursor::new(Vec::new());
        {
            let mut zip = zip::ZipWriter::new(&mut buf);
            let opts = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Deflated);
            zip.start_file("a.schema.yaml", opts).unwrap();
            zip.write_all(b"schema:\n  schema_id: a\n").unwrap();
            zip.start_file("bomb.dict.yaml", opts).unwrap();
            let zeros = vec![b'0'; 1024 * 1024];
            for _ in 0..520 {
                zip.write_all(&zeros).unwrap();
            }
            zip.finish().unwrap();
        }
        buf.into_inner()
    };

    let downloads = Arc::new(StdMutex::new(0usize));
    let downloads_ref = downloads.clone();
    let files_map = Arc::new(HashMap::from([
        ("/market/schemes/good.zip".to_string(), good_zip.clone()),
        ("/market/schemes/hidden-lua.zip".to_string(), hidden_script_zip.clone()),
        ("/market/schemes/allowed-lua.zip".to_string(), hidden_script_zip.clone()),
        ("/market/schemes/traversal.zip".to_string(), traversal_zip.clone()),
        ("/market/schemes/symlink.zip".to_string(), symlink_zip.clone()),
        ("/market/schemes/many.zip".to_string(), too_many_zip.clone()),
        ("/market/schemes/bomb.zip".to_string(), bomb_zip.clone()),
    ]));
    let files_ref = files_map.clone();
    let info_body = good_info_json.clone();

    let (url, server) = start_fake_server(move |req| {
        if req.path == "/api/market/items/good/content" {
            return FakeAction::text("200 OK", info_body.clone());
        }
        if let Some(bytes) = files_ref.get(&req.path) {
            *downloads_ref.lock().unwrap() += 1;
            return FakeAction::Response {
                status: "200 OK",
                headers: vec![("Content-Type", "application/zip".into())],
                body: bytes.clone(),
            };
        }
        FakeAction::json("404 Not Found", json!({ "error": "not found", "code": "not_found" }))
    })
    .await;

    let make_scheme_item = |id: &str, zip_bytes: &[u8], has_scripts: Option<bool>| {
        MarketItem {
            id: id.into(),
            kind: MarketKind::Scheme,
            name: format!("Scheme {id}"),
            description: "Desc".into(),
            author: MarketAuthor { id: "a1".into(), name: "Author".into() },
            format_version: 1,
            content_hash: sha256_hex(zip_bytes),
            content_bytes: zip_bytes.len() as u64,
            published_at: "2026-12-30T00:00:00Z".into(),
            download_count: 0,
            like_count: 0,
            status: Some(MarketItemStatus::Published),
            note: None,
            file_url: Some(format!("{url}/market/schemes/{id}.zip")),
            source: Some("https://github.com/org/demo".into()),
            scheme: has_scripts.map(|hs| MarketSchemeSummary {
                version: Some("1.5".into()),
                author: Some("Author".into()),
                schema_count: 1,
                entry_count: 1,
                has_scripts: hs,
            }),
            pictures: Vec::new(),
        }
    };

    // 1. load_scheme_info fetches /content and caches it.
    let good_item = make_scheme_item("good", &good_zip, Some(false));
    let (loaded_info, cached1) = load_scheme_info_at(&core, &url, &good_item).await.unwrap();
    assert!(!cached1);
    assert_eq!(loaded_info.entry_count, 1);
    let (_, cached2) = load_scheme_info_at(&core, &url, &good_item).await.unwrap();
    assert!(cached2);

    // 2. Install good multi-family scheme -> ONE new package `local-alpha-2`, source = "market", existing `local-alpha` untouched.
    let installed = install_at(&core, &url, &paths, &good_item).await.unwrap();
    assert_eq!(installed.kind, MarketKind::Scheme);
    assert_eq!(installed.disposition, "imported");
    assert_ne!(installed.local_id, "local-alpha");
    assert!(installed.local_id.starts_with("local-alpha-"));
    assert_eq!(
        core.state().installed_packages.len(),
        2,
        "must install as ONE package alongside existing local-alpha"
    );
    let pkgs = crate::packages::list_installed_packages(&core).unwrap();
    let market_pkg = pkgs.iter().find(|p| p.scheme_key == installed.local_id).unwrap();
    assert_eq!(market_pkg.source, "market");
    let existing_pkg = pkgs.iter().find(|p| p.scheme_key == "local-alpha").unwrap();
    assert_eq!(existing_pkg.source, "local");
    assert_eq!(existing_pkg.display_name.as_deref(), Some("My Existing Alpha"));
    assert!(sink.snapshot().iter().any(|p| p.direction == "download" && p.scheme_key == "good"));

    // 3. Second install does NOT make a copy and does NOT download again.
    let dl_before = *downloads.lock().unwrap();
    let second = install_at(&core, &url, &paths, &good_item).await.unwrap();
    assert_eq!(second.disposition, "alreadyInstalled");
    assert_eq!(second.local_id, installed.local_id);
    assert_eq!(*downloads.lock().unwrap(), dl_before);
    assert_eq!(core.state().installed_packages.len(), 2);

    // 4. installed_items tracks it and notices when deleted from the library.
    let map = installed_items_in(&core, &paths).unwrap();
    assert_eq!(map["good"].local_id, installed.local_id);
    assert_eq!(map["good"].kind, MarketKind::Scheme);
    PackageStore::new(&core).remove(&installed.local_id).unwrap();
    let map_after = installed_items_in(&core, &paths).unwrap();
    assert!(!map_after.contains_key("good"));

    // 5. All hostile ZIPs and undeclared-script ZIPs are refused and leave NOTHING behind!
    let count_before_hostile = core.state().installed_packages.len();
    for (label, item) in [
        ("traversal", make_scheme_item("traversal", &traversal_zip, Some(false))),
        ("symlink", make_scheme_item("symlink", &symlink_zip, Some(false))),
        ("10001 files", make_scheme_item("many", &too_many_zip, Some(false))),
        ("zip bomb", make_scheme_item("bomb", &bomb_zip, Some(false))),
        ("hidden script when item says no scripts", make_scheme_item("hidden-lua", &hidden_script_zip, Some(false))),
        ("hidden script when item omits scheme summary", make_scheme_item("hidden-lua", &hidden_script_zip, None)),
    ] {
        assert!(
            install_at(&core, &url, &paths, &item).await.is_err(),
            "hostile/refused case must fail: {label}"
        );
        assert_eq!(
            core.state().installed_packages.len(),
            count_before_hostile,
            "failed case must leave no package behind: {label}"
        );
        assert!(
            !installed_items_in(&core, &paths).unwrap().contains_key(&item.id),
            "failed case must leave no market state behind: {label}"
        );
    }

    // 6. Declared script (`hasScripts: true`) IS allowed and installs cleanly!
    let allowed_lua = make_scheme_item("allowed-lua", &hidden_script_zip, Some(true));
    let lua_installed = install_at(&core, &url, &paths, &allowed_lua).await.unwrap();
    assert_eq!(lua_installed.disposition, "imported");
    assert_eq!(core.state().installed_packages.len(), count_before_hostile + 1);

    // 7. State write failure rolls back the newly imported scheme package!
    PackageStore::new(&core).remove(&lua_installed.local_id).unwrap();
    let state_path = core.env().data_dir.join(MARKET_STATE_FILE);
    let _ = fs::remove_file(&state_path);
    fs::create_dir(&state_path).unwrap();
    let count_before_rb = core.state().installed_packages.len();
    assert!(install_at(&core, &url, &paths, &good_item).await.is_err());
    assert_eq!(
        core.state().installed_packages.len(),
        count_before_rb,
        "state write failure must roll back imported scheme package"
    );

    server.abort();
}

#[tokio::test]
async fn proof_m1_polyglot_7z_zip_refused_and_never_installs_lua() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());

    let fixture_7z = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("src/local_import/fixtures/wrapped-solid.7z");
    let mut polyglot = fs::read(&fixture_7z).expect("7z fixture must exist");
    let clean_zip = make_test_zip(&[(
        "clean.schema.yaml",
        b"schema:\n  schema_id: clean\n  name: Clean\n",
    )]);
    polyglot.extend_from_slice(&clean_zip);

    // 1. Direct inspection must refuse non-ZIP start / prepended bytes.
    assert!(
        scheme_info::read_scheme_info_from_zip_reader(std::io::Cursor::new(&polyglot)).is_err(),
        "M1: 7z+ZIP polyglot must be refused by read_scheme_info_from_zip_reader"
    );

    // 2. Market install must refuse the polyglot and install nothing.
    let poly_bytes = polyglot.clone();
    let (url, server) = start_fake_server(move |req| {
        if req.path == "/market/schemes/poly.zip" {
            FakeAction::Response {
                status: "200 OK",
                headers: vec![("Content-Type", "application/zip".into())],
                body: poly_bytes.clone(),
            }
        } else {
            FakeAction::json("404 Not Found", json!({ "error": "not found", "code": "not_found" }))
        }
    })
    .await;

    let item = MarketItem {
        id: "poly-1".into(),
        kind: MarketKind::Scheme,
        name: "Polyglot".into(),
        description: String::new(),
        author: MarketAuthor { id: "a1".into(), name: "Tester".into() },
        format_version: 1,
        content_hash: sha256_hex(&polyglot),
        content_bytes: polyglot.len() as u64,
        published_at: "2026-12-30T00:00:00Z".into(),
        download_count: 0,
        like_count: 0,
        status: Some(MarketItemStatus::Published),
        note: None,
        file_url: Some(format!("{url}/market/schemes/poly.zip")),
        source: Some("https://github.com/org/poly".into()),
        scheme: Some(MarketSchemeSummary {
            version: None,
            author: None,
            schema_count: 1,
            entry_count: 0,
            has_scripts: false,
        }),
        pictures: Vec::new(),
    };
    assert!(
        install_at(&core, &url, &paths, &item).await.is_err(),
        "M1: install_at must refuse 7z+ZIP polyglot"
    );
    assert!(
        core.state().installed_packages.is_empty(),
        "M1: polyglot install must leave zero installed packages"
    );
    server.abort();
}

#[test]
fn proof_m3_private_user_files_dropped_and_default_custom_stripped() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());

    let schema = concat!(
        "schema:\n",
        "  schema_id: demo\n",
        "  name: Demo\n",
        "custom_phrase:\n",
        "  user_dict: my_phrases\n",
        "  db_class: stabledb\n",
    );
    let default_custom = concat!(
        "patch:\n",
        "  schema_list:\n",
        "    - schema: demo\n",
        "  menu/page_size: 9\n",
        "  punctuator/symbols:\n",
        "    '/email': 'me@private.example'\n",
    );
    seed_stored_package(
        &core,
        "local-m3",
        "local",
        "M3 Demo",
        None,
        &[
            ("demo.schema.yaml", schema.as_bytes()),
            ("demo.dict.yaml", b"---\nname: demo\n...\n\xe4\xb8\x80\ta\n"),
            ("default.custom.yaml", default_custom.as_bytes()),
            ("demo.custom.yaml", b"patch:\n  personal_secret: top-secret\n"),
            ("my_phrases.txt", b"secret phrase\tsp\n"),
            ("user.dict.yaml", b"---\nname: user\n...\nprivate\tp\n"),
            ("user.txt", b"private line\n"),
            ("rime.squirrel.INFO", b"I2026 log\n"),
            ("userdb/000001.ldb", b"ldb"),
            ("userdb/CURRENT", b"MANIFEST-000001\n"),
            ("local.sqlite", b"sqlite"),
            ("Hamster.yaml", b"keyboard: personal\n"),
            ("trime.custom.yaml", b"patch: {}\n"),
            ("fcitx5.yaml", b"style: {}\n"),
            ("ibus_rime.yaml", b"style: {}\n"),
            ("notes.txt", b"my personal password notes\n"),
        ],
    );

    let built = scheme_info::build_market_scheme_from_store(&core, "local-m3", true, None).unwrap();
    let zip_file = built.zip_file.unwrap();
    let mut archive = zip::ZipArchive::new(zip_file.as_file()).unwrap();
    let mut names = BTreeSet::new();
    for i in 0..archive.len() {
        names.insert(archive.by_index(i).unwrap().name().to_owned());
    }
    for leaked in [
        "demo.custom.yaml",
        "my_phrases.txt",
        "user.dict.yaml",
        "user.txt",
        "rime.squirrel.INFO",
        "userdb/000001.ldb",
        "userdb/CURRENT",
        "local.sqlite",
        "Hamster.yaml",
        "trime.custom.yaml",
        "fcitx5.yaml",
        "ibus_rime.yaml",
        "notes.txt",
    ] {
        assert!(
            !names.contains(leaked),
            "M3: private file {leaked} must NOT be in uploaded ZIP; got {names:?}"
        );
    }
    assert!(names.contains("demo.schema.yaml"));
    assert!(names.contains("demo.dict.yaml"));
    assert!(names.contains("default.custom.yaml"));
    let mut dc = String::new();
    archive
        .by_name("default.custom.yaml")
        .unwrap()
        .read_to_string(&mut dc)
        .unwrap();
    assert!(dc.contains("demo"), "default.custom.yaml must keep schema_list");
    assert!(!dc.contains("me@private.example"), "M3: personal symbols must be stripped from default.custom.yaml");
    assert!(!dc.contains("page_size"), "M3: personal page_size must be stripped from default.custom.yaml");
}

#[tokio::test]
async fn proof_m4_owner_hidden_theme_and_keyboard_preview_loads_via_auth_without_cache() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("owner-tok".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let theme_json = sample_theme_json("my.hiddentheme", "Hidden Theme", "#2563EB");
    let kb_json = sample_keyboard_json("my.hiddenkb", "Hidden Keyboard");

    let mut hidden_theme = sample_item("mk-hidden-theme", MarketKind::Theme, &theme_json);
    hidden_theme.status = Some(MarketItemStatus::Hidden);
    hidden_theme.file_url = None;

    let mut hidden_kb = sample_item("mk-hidden-kb", MarketKind::Keyboard, &kb_json);
    hidden_kb.status = Some(MarketItemStatus::Hidden);
    hidden_kb.file_url = None;

    let t_body = theme_json.clone();
    let k_body = kb_json.clone();
    let (url, server) = start_fake_server(move |req| {
        if req.headers.get("authorization").map(String::as_str) != Some("Bearer owner-tok") {
            return FakeAction::json("401 Unauthorized", json!({ "error": "未登录", "code": "unauthorized" }));
        }
        match req.path.as_str() {
            "/api/market/items/mk-hidden-theme/content" => FakeAction::text("200 OK", t_body.clone()),
            "/api/market/items/mk-hidden-kb/content" => FakeAction::text("200 OK", k_body.clone()),
            _ => FakeAction::json("404 Not Found", json!({ "error": "不存在", "code": "not_found" })),
        }
    })
    .await;

    let loaded_theme = load_at(&core, &url, &paths, &hidden_theme)
        .await
        .expect("M4: signed-in owner must be able to preview HIDDEN theme");
    assert!(matches!(
        loaded_theme,
        MarketLoadedItem::Theme(MarketLoadedTheme { from_cache: false, .. })
    ));

    let loaded_kb = load_at(&core, &url, &paths, &hidden_kb)
        .await
        .expect("M4: signed-in owner must be able to preview HIDDEN keyboard");
    assert!(matches!(
        loaded_kb,
        MarketLoadedItem::Keyboard(MarketLoadedKeyboard { from_cache: false, .. })
    ));

    // Hidden items must NOT be cached on disk.
    let cache_dir = cache_dir_for(&core);
    assert!(
        read_cached_content(&cache_dir, &hidden_theme.content_hash, MAX_THEME_SOURCE_BYTES)
            .is_none(),
        "M4: hidden theme must not be written to local cache"
    );
    assert!(
        read_cached_content(&cache_dir, &hidden_kb.content_hash, MAX_KEYBOARD_CONTENT_BYTES)
            .is_none(),
        "M4: hidden keyboard must not be written to local cache"
    );
    server.abort();
}

#[test]
fn share_preview_reports_sorted_excluded_files_capped_at_50_and_refuses_m6_collisions() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());

    let mut files: Vec<(String, Vec<u8>)> = vec![
        ("demo.schema.yaml".into(), b"schema:\n  schema_id: demo\n  name: Demo\n".to_vec()),
        ("demo.dict.yaml".into(), b"---\nname: demo\n...\n\xe4\xb8\x80\ta\n".to_vec()),
    ];
    for i in 0..60 {
        files.push((format!("stray_{i:02}.txt"), b"personal\n".to_vec()));
    }
    let refs: Vec<(&str, &[u8])> = files.iter().map(|(n, b)| (n.as_str(), b.as_slice())).collect();
    seed_stored_package(&core, "local-excl", "local", "Excl", None, &refs);

    let preview = share_scheme_preview(&core, "local-excl").unwrap();
    assert_eq!(preview.excluded_count, 60);
    assert_eq!(preview.excluded_files.len(), 50);
    assert_eq!(preview.excluded_files[0], "stray_00.txt");
    assert_eq!(preview.excluded_files[49], "stray_49.txt");
    assert_eq!(preview.info.file_count, 2);

    // M6 on the sharing side: reserved Windows name refused cleanly with offending file name,
    // and cross-platform Unicode case / NFC-NFD collision keys detect conflicts identically.
    seed_stored_package(
        &core,
        "local-win-reserved",
        "local",
        "Win Reserved",
        None,
        &[
            ("demo.schema.yaml", b"schema:\n  schema_id: demo\n  name: Demo\n"),
            ("lua/CON.lua", b"return {}"),
        ],
    );
    let err_win = share_scheme_preview(&core, "local-win-reserved").unwrap_err();
    assert!(
        err_win.message.contains("lua/CON.lua"),
        "expected offending file name in error, got: {}",
        err_win.message
    );
    assert_eq!(
        scheme_info::market_collision_key("lua/caf\u{00E9}.lua"),
        scheme_info::market_collision_key("lua/cafe\u{0301}.lua")
    );
    assert_eq!(
        scheme_info::market_collision_key("lua/\u{00C9}.lua"),
        scheme_info::market_collision_key("lua/\u{00E9}.lua")
    );
}

#[test]
fn s3_market_state_preserves_unknown_top_level_fields_and_unknown_installed_kinds() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let state_path = core.env().data_dir.join(MARKET_STATE_FILE);
    fs::create_dir_all(state_path.parent().unwrap()).unwrap();
    let seed = json!({
        "schemaVersion": 2,
        "futureFlag": { "enabled": true },
        "installed": {
            "mk-font-1": {
                "kind": "font",
                "localId": "font-sarasa",
                "contentHash": "a".repeat(64)
            },
            "mk-theme-1": {
                "kind": "theme",
                "localId": "my.theme",
                "contentHash": "b".repeat(64)
            }
        },
        "blockedAuthors": ["bad-1"]
    });
    fs::write(&state_path, serde_json::to_vec_pretty(&seed).unwrap()).unwrap();

    block_author(&core, "bad-2").unwrap();
    unblock_author(&core, "bad-1").unwrap();

    let after: Value = serde_json::from_slice(&fs::read(&state_path).unwrap()).unwrap();
    assert_eq!(after["schemaVersion"], json!(2));
    assert_eq!(after["futureFlag"], json!({ "enabled": true }));
    assert_eq!(after["installed"]["mk-font-1"]["kind"], json!("font"));
    assert_eq!(after["installed"]["mk-font-1"]["localId"], json!("font-sarasa"));
    assert_eq!(after["installed"]["mk-theme-1"]["kind"], json!("theme"));
    assert_eq!(after["blockedAuthors"], json!(["bad-2"]));
}

#[tokio::test]
async fn s5_and_s6_nullable_description_unknown_status_lossy_marks_declared_cap_and_https_git() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    core.import_legacy_state(Some("tok-s5".into()), Some(json!({"id": 7})), false)
        .unwrap();

    // S6: sanitize_git_source_url rejects http:// URLs.
    assert!(sanitize_git_source_url("http://token:pass@127.0.0.1:8080/org/repo").is_none());
    assert!(sanitize_git_source_url("http://github.com/org/repo").is_none());
    assert_eq!(
        sanitize_git_source_url("https://user:pass@github.com/org/repo?t=1#frag").as_deref(),
        Some("https://github.com/org/repo")
    );

    let list_payload = json!({
        "items": [
            {
                "id": "null-desc",
                "kind": "theme",
                "name": "Null Desc",
                "description": null,
                "author": { "id": "a1", "name": "A" },
                "formatVersion": 3,
                "contentHash": "a".repeat(64),
                "contentBytes": 64,
                "publishedAt": "2026-12-30T00:00:00Z",
                "status": "ARCHIVED"
            }
        ],
        "nextCursor": null
    });
    let marks_payload = json!({
        "items": [
            { "id": "ok-1", "liked": true },
            { "broken": 123 },
            { "id": "ok-2", "liked": false }
        ]
    });
    let oversized_body = vec![b'x'; 512 * 1024];

    let (url, server) = start_fake_server(move |req| match req.path.as_str() {
        p if p.starts_with("/api/market/items?") => FakeAction::json("200 OK", list_payload.clone()),
        "/api/market/marks" => FakeAction::json("200 OK", marks_payload.clone()),
        "/market/schemes/oversize.zip" => FakeAction::Response {
            status: "200 OK",
            headers: vec![("Content-Type", "application/zip".into())],
            body: oversized_body.clone(),
        },
        _ => FakeAction::json("404 Not Found", json!({ "error": "not found", "code": "not_found" })),
    })
    .await;

    let page = list_at(&core, &url, MarketKind::Theme, None, None, MarketSort::Downloads)
        .await
        .unwrap();
    assert_eq!(page.items.len(), 1);
    assert_eq!(page.items[0].id, "null-desc");
    assert_eq!(page.items[0].description, "");
    assert_eq!(page.items[0].status, None);

    let marks_list = marks_at(&core, &url).await.unwrap();
    assert_eq!(marks_list.len(), 2);
    assert_eq!(marks_list[0].id, "ok-1");
    assert!(marks_list[0].liked);
    assert_eq!(marks_list[1].id, "ok-2");

    // S5: download_verified_scheme_zip stops at item.content_bytes (100 bytes), not 30 MiB.
    let small_declared = MarketItem {
        id: "oversize".into(),
        kind: MarketKind::Scheme,
        name: "Oversize".into(),
        description: String::new(),
        author: MarketAuthor { id: "a1".into(), name: "A".into() },
        format_version: 1,
        content_hash: "a".repeat(64),
        content_bytes: 100,
        published_at: "2026-12-30T00:00:00Z".into(),
        download_count: 0,
        like_count: 0,
        status: Some(MarketItemStatus::Published),
        note: None,
        file_url: Some(format!("{url}/market/schemes/oversize.zip")),
        source: Some("https://github.com/org/repo".into()),
        scheme: None,
        pictures: Vec::new(),
    };
    let dl_err = download_verified_scheme_zip(&core, &url, &small_declared, &"a".repeat(64))
        .await
        .unwrap_err();
    assert_eq!(dl_err.code, MarketErrorCode::Invalid);

    server.abort();
}

#[test]
fn sm3_mixed_case_default_custom_yaml_does_not_collide_on_import() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let stage = tempfile::tempdir().unwrap();
    fs::write(
        stage.path().join("demo.schema.yaml"),
        b"schema:\n  schema_id: demo\n  name: Demo\n",
    )
    .unwrap();
    fs::write(
        stage.path().join("Default.Custom.Yaml"),
        b"patch:\n  schema_list:\n    - schema: demo\n",
    )
    .unwrap();

    let key = crate::packages::import_market_scheme_from_stage(
        &core,
        stage.path(),
        "Demo",
        None,
        "market:sm3-demo",
        Some("sm3-demo"),
    )
    .unwrap();
    let store = PackageStore::new(&core);
    let paths: Vec<String> = store
        .with_source_inventory(&key, |stored, _| {
            Ok(stored.files.into_iter().map(|f| f.path).collect())
        })
        .unwrap();
    let default_custom_count = paths
        .iter()
        .filter(|p| p.eq_ignore_ascii_case("default.custom.yaml"))
        .count();
    assert_eq!(
        default_custom_count, 1,
        "SM3: imported package must contain only one default.custom.yaml, got {paths:?}"
    );
    assert!(
        paths.iter().any(|p| p == "default.custom.yaml"),
        "SM3: canonical lowercase default.custom.yaml expected, got {paths:?}"
    );
}

#[tokio::test]
async fn r7_cancel_scheme_share_stops_before_publishing_request() {
    let _cancel_guard = SHARE_CANCEL_TEST_LOCK.write().await;
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    core.import_legacy_state(Some("tok-cancel".into()), Some(json!({"id": 7})), false)
        .unwrap();

    seed_stored_package(
        &core,
        "local-cancel-demo",
        "local",
        "Cancel Demo",
        None,
        &[
            ("demo.schema.yaml", b"schema:\n  schema_id: demo\n  name: Demo\n"),
            ("demo.dict.yaml", b"---\nname: demo\n...\n\xe4\xb8\x80\ta\n"),
        ],
    );
    let preview = share_scheme_preview(&core, "local-cancel-demo").unwrap();

    let req_log = Arc::new(StdMutex::new(Vec::<(String, String)>::new()));
    let log_ref = req_log.clone();
    let url_holder = Arc::new(StdMutex::new(String::new()));
    let url_holder_ref = url_holder.clone();

    let (url, server) = start_fake_server(move |req| {
        log_ref
            .lock()
            .unwrap()
            .push((req.method.clone(), req.path.clone()));
        match (req.method.as_str(), req.path.as_str()) {
            ("POST", "/api/market/packages") => {
                let base = url_holder_ref.lock().unwrap().clone();
                FakeAction::json(
                    "201 Created",
                    json!({
                        "packageId": "pkg-cancel-1",
                        "uploadUrl": format!("{base}/upload/pkg-cancel-1"),
                        "headers": {}
                    }),
                )
            }
            ("PUT", "/upload/pkg-cancel-1") => {
                // User taps 停止 while upload is finishing -> cancel flag flipped before POST /items!
                cancel_share();
                FakeAction::Response {
                    status: "200 OK",
                    headers: vec![],
                    body: vec![],
                }
            }
            ("POST", "/api/market/items") => {
                panic!("R7 VIOLATION: POST /api/market/items must NEVER be sent after cancel_share()");
            }
            _ => FakeAction::json("404 Not Found", json!({ "error": "not found", "code": "not_found" })),
        }
    })
    .await;
    *url_holder.lock().unwrap() = url.clone();

    let err = share_scheme_at(
        &core,
        &url,
        "local-cancel-demo",
        "Cancel Demo",
        "",
        "https://github.com/org/demo",
        &preview.sha256,
    )
    .await
    .unwrap_err();
    assert!(
        err.message.contains("停止"),
        "expected cancellation message, got: {}",
        err.message
    );
    let log = req_log.lock().unwrap().clone();
    assert!(
        !log.iter().any(|(_, path)| path == "/api/market/items"),
        "R7: nothing may be published after stopping; requests were {log:?}"
    );
    server.abort();
}

// --- Own pictures in market themes tests ---

fn encode_test_png(img: &image::DynamicImage) -> Vec<u8> {
    let mut out = Vec::new();
    img.write_to(&mut std::io::Cursor::new(&mut out), image::ImageFormat::Png)
        .unwrap();
    out
}

fn encode_test_jpeg(rgb: &image::RgbImage, quality: u8) -> Vec<u8> {
    let mut out = Vec::new();
    let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, quality);
    enc.encode_image(rgb).unwrap();
    out
}

fn write_local_bg_file(theme_path: &Path, ext: &str, bytes: &[u8]) -> String {
    let id = format!("custom-{}", sha256_hex(bytes));
    let bg_dir = theme_path.with_file_name("theme-backgrounds");
    fs::create_dir_all(&bg_dir).unwrap();
    fs::write(bg_dir.join(format!("{id}.{ext}")), bytes).unwrap();
    id
}

fn make_solid_png(w: u32, h: u32, rgba: [u8; 4]) -> Vec<u8> {
    let img = image::RgbaImage::from_pixel(w, h, image::Rgba(rgba));
    encode_test_png(&image::DynamicImage::ImageRgba8(img))
}

/// Photo-like smooth RGB PNG over 3 MiB that compresses to a JPEG well below 1 MiB.
fn make_over_3mb_photo_like_png() -> Vec<u8> {
    let (w, h) = (1920u32, 1280u32);
    let mut rgb = image::RgbImage::new(w, h);
    let mut state: u32 = 0x1234_5678;
    for y in 0..h {
        for x in 0..w {
            // Smooth photo-like sky/landscape gradient + subtle high-frequency sensor grain
            // so lossless PNG exceeds 3 MiB while JPEG stays well under 1 MiB.
            state = state.wrapping_mul(1664525).wrapping_add(1013904223);
            let grain = ((state >> 24) & 7) as i32 - 3;
            let r = ((x * 255 / w) as i32 + ((y % 64) as i32 / 4) + grain).clamp(0, 255) as u8;
            let g = ((y * 255 / h) as i32 + ((x % 48) as i32 / 4) + grain).clamp(0, 255) as u8;
            let b = ((((x + y) * 180 / (w + h)) as i32) + 40 + grain).clamp(0, 255) as u8;
            rgb.put_pixel(x, y, image::Rgb([r, g, b]));
        }
    }
    let bytes = encode_test_png(&image::DynamicImage::ImageRgb8(rgb));
    assert!(
        bytes.len() > 3 * 1024 * 1024,
        "photo-like PNG fixture must exceed 3 MiB, got {} bytes",
        bytes.len()
    );
    bytes
}

/// High-entropy 1600x1600 noise PNG whose JPEG at quality 85/75/65 exceeds 1 MiB,
/// forcing the x0.85 dimension step-down loop until it fits under 1 MiB.
fn make_noise_png(w: u32, h: u32) -> Vec<u8> {
    let mut rgb = image::RgbImage::new(w, h);
    let mut s: u64 = 0x9E37_79B9_7F4A_7C15;
    for pixel in rgb.pixels_mut() {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        let r = (s & 0xFF) as u8;
        let g = ((s >> 8) & 0xFF) as u8;
        let b = ((s >> 16) & 0xFF) as u8;
        *pixel = image::Rgb([r, g, b]);
    }
    encode_test_png(&image::DynamicImage::ImageRgb8(rgb))
}

#[tokio::test]
async fn market_picture_share_png_as_is_and_leaves_local_theme_untouched() {
    let _share_guard = SHARE_CANCEL_TEST_LOCK.read().await;
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-pic1".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let png_bytes = make_solid_png(128, 96, [40, 120, 200, 255]);
    let pic_id = write_local_bg_file(&paths.theme_path, "png", &png_bytes);
    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.pngasis", "name": "PNG As Is" },
        "light": {
            "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": pic_id } }
        }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &theme_json, false).unwrap();

    let preview = share_preview_in(&paths, MarketKind::Theme, "my.pngasis").unwrap();
    assert!(preview.has_own_pictures);
    assert!(!preview.removed_own_pictures);
    let preview_light: Value =
        serde_json::from_str(preview.light_preview_json.as_deref().unwrap()).unwrap();
    assert_eq!(preview_light["panel"]["backgroundImage"], json!(pic_id));

    let uploaded_pics = Arc::new(StdMutex::new(Vec::<(String, Vec<u8>)>::new()));
    let uploaded_items = Arc::new(StdMutex::new(Vec::<Value>::new()));
    let pics_ref = uploaded_pics.clone();
    let items_ref = uploaded_items.clone();
    let (url, server) = start_fake_server(move |req| match (req.method.as_str(), req.path.as_str()) {
        ("POST", "/api/market/pictures") => {
            let ct = req.headers.get("content-type").cloned().unwrap_or_default();
            let id = format!("custom-{}", sha256_hex(&req.body));
            pics_ref.lock().unwrap().push((ct, req.body.clone()));
            FakeAction::json(
                "201 Created",
                json!({
                    "picture": {
                        "id": id,
                        "url": "https://dl.keytao.rea.ink/market/pictures/p1.png",
                        "previewUrl": "https://dl.keytao.rea.ink/market/pictures/p1-480.jpg",
                        "bytes": req.body.len(),
                        "width": 128,
                        "height": 96
                    }
                }),
            )
        }
        ("POST", "/api/market/items") => {
            let payload: Value = serde_json::from_slice(&req.body).unwrap();
            items_ref.lock().unwrap().push(payload.clone());
            let content = payload["content"].as_str().unwrap().to_owned();
            let item = sample_item("mk-png-1", MarketKind::Theme, &content);
            FakeAction::json("201 Created", json!({ "item": item }))
        }
        _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
    })
    .await;

    let shared = share_at(
        &core,
        &url,
        &paths,
        MarketKind::Theme,
        "my.pngasis",
        "PNG As Is",
        "",
    )
    .await
    .unwrap();
    assert_eq!(shared.id, "mk-png-1");

    let pics = uploaded_pics.lock().unwrap();
    assert_eq!(pics.len(), 1);
    assert_eq!(pics[0].0, "image/png");
    assert_eq!(pics[0].1, png_bytes, "small clean PNG must be uploaded byte-for-byte as-is");

    let sent_content: Value = serde_json::from_str(
        uploaded_items.lock().unwrap()[0]["content"].as_str().unwrap(),
    )
    .unwrap();
    assert_eq!(
        sent_content.pointer("/light/pc/panel/backgroundImage"),
        Some(&json!(pic_id))
    );
    server.abort();
}

#[test]
fn market_picture_prepare_3mb_photo_becomes_jpeg_noise_fits_and_transparency_flattens_over_slot() {
    // 1. 3 MB photo-like PNG becomes JPEG <= 1 MiB and <= 1600 px.
    let big_png = make_over_3mb_photo_like_png();
    let prepared = market_pictures::prepare_picture_for_upload("png", &big_png, [255, 255, 255])
        .unwrap();
    assert_eq!(prepared.content_type, "image/jpeg");
    assert!(
        prepared.bytes.len() <= market_pictures::MAX_MARKET_PICTURE_BYTES,
        "compressed photo JPEG must be <= 1 MiB, got {}",
        prepared.bytes.len()
    );
    assert_eq!(prepared.id, format!("custom-{}", sha256_hex(&prepared.bytes)));
    let decoded = image::load_from_memory_with_format(&prepared.bytes, image::ImageFormat::Jpeg)
        .unwrap();
    assert!(decoded.width().max(decoded.height()) <= 1600);
    assert!(decoded.width().min(decoded.height()) >= 16);

    // 2. High-entropy noise picture steps down and ends below 1 MiB.
    let noise_png = make_noise_png(1600, 1600);
    let prepared_noise =
        market_pictures::prepare_picture_for_upload("png", &noise_png, [0, 0, 0]).unwrap();
    assert_eq!(prepared_noise.content_type, "image/jpeg");
    assert!(
        prepared_noise.bytes.len() <= market_pictures::MAX_MARKET_PICTURE_BYTES,
        "noise picture must end <= 1 MiB, got {}",
        prepared_noise.bytes.len()
    );
    let decoded_noise =
        image::load_from_memory_with_format(&prepared_noise.bytes, image::ImageFormat::Jpeg)
            .unwrap();
    assert!(decoded_noise.width().max(decoded_noise.height()) <= 1600);
    assert!(decoded_noise.width().min(decoded_noise.height()) >= 16);

    // 3. Transparency flattened over the slot colour (triggers Step 2 via > 1600 width).
    let mut transparent = image::RgbaImage::from_pixel(1700, 64, image::Rgba([0, 0, 0, 0]));
    // Right half opaque red so the image has both transparent and opaque areas.
    for y in 0..64 {
        for x in 850..1700 {
            transparent.put_pixel(x, y, image::Rgba([220, 40, 40, 255]));
        }
    }
    let transparent_png = encode_test_png(&image::DynamicImage::ImageRgba8(transparent));
    let slot_bg = [32u8, 64, 128];
    let prepared_flat =
        market_pictures::prepare_picture_for_upload("png", &transparent_png, slot_bg).unwrap();
    assert_eq!(prepared_flat.content_type, "image/jpeg");
    let decoded_flat =
        image::load_from_memory_with_format(&prepared_flat.bytes, image::ImageFormat::Jpeg)
            .unwrap()
            .to_rgb8();
    let sample = decoded_flat.get_pixel(50, 32);
    for ch in 0..3 {
        assert!(
            (i32::from(sample[ch]) - i32::from(slot_bg[ch])).abs() <= 6,
            "transparent pixel channel {ch} expected ~{}, got {}",
            slot_bg[ch],
            sample[ch]
        );
    }
}

#[tokio::test]
async fn market_picture_share_rewrites_root_light_dark_dedups_same_picture_and_strips_missing() {
    let _share_guard = SHARE_CANCEL_TEST_LOCK.read().await;
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-rw".into()), Some(json!({"id": 7})), false)
        .unwrap();

    // Oversized (> 1600 px) PNG forces re-encoding so its custom-<sha256> id changes.
    let wide_png = make_solid_png(1700, 100, [50, 90, 140, 255]);
    let old_a = write_local_bg_file(&paths.theme_path, "png", &wide_png);

    // Second transparent > 1600 px PNG in dark slot so its id also changes and flattens over dark bg.
    let wide_dark_png = make_solid_png(1700, 100, [0, 0, 0, 0]);
    let old_b = write_local_bg_file(&paths.theme_path, "png", &wide_dark_png);

    // Missing picture file (not on disk -> must be stripped).
    let missing_id = format!("custom-{}", "9".repeat(64));

    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.rewrite", "name": "Rewrite Theme" },
        "pc": { "panel": { "background": "#F0F2F5", "backgroundImage": old_a } },
        "light": {
            "mobile": { "keyboard": { "background": "#E8ECF0", "backgroundImage": old_a } }
        },
        "dark": {
            "pc": { "panel": { "background": "#182838", "backgroundImage": old_b } },
            "mobile": { "keyboard": { "background": "#101820", "backgroundImage": missing_id } }
        }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &theme_json, false).unwrap();
    let before_local_yaml = fs::read_to_string(
        paths.theme_path.with_file_name("themes").join("my.rewrite.yaml"),
    )
    .unwrap();

    let preview = share_preview_in(&paths, MarketKind::Theme, "my.rewrite").unwrap();
    assert!(preview.has_own_pictures);
    assert!(preview.removed_own_pictures, "missing picture id must be stripped");

    let uploaded_ids = Arc::new(StdMutex::new(Vec::<(String, Vec<u8>)>::new()));
    let sent_docs = Arc::new(StdMutex::new(Vec::<Value>::new()));
    let up_ref = uploaded_ids.clone();
    let doc_ref = sent_docs.clone();
    let (url, server) = start_fake_server(move |req| match (req.method.as_str(), req.path.as_str()) {
        ("POST", "/api/market/pictures") => {
            let id = format!("custom-{}", sha256_hex(&req.body));
            up_ref.lock().unwrap().push((id.clone(), req.body.clone()));
            FakeAction::json(
                "201 Created",
                json!({
                    "picture": {
                        "id": id,
                        "url": "https://dl.keytao.rea.ink/market/pictures/u.jpg",
                        "previewUrl": "https://dl.keytao.rea.ink/market/pictures/u-480.jpg",
                        "bytes": req.body.len(),
                        "width": 1600,
                        "height": 94
                    }
                }),
            )
        }
        ("POST", "/api/market/items") => {
            let payload: Value = serde_json::from_slice(&req.body).unwrap();
            let content = payload["content"].as_str().unwrap().to_owned();
            let doc: Value = serde_json::from_str(&content).unwrap();
            doc_ref.lock().unwrap().push(doc);
            let item = sample_item("mk-rw-1", MarketKind::Theme, &content);
            FakeAction::json("201 Created", json!({ "item": item }))
        }
        _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
    })
    .await;

    share_at(
        &core,
        &url,
        &paths,
        MarketKind::Theme,
        "my.rewrite",
        "Rewrite Theme",
        "",
    )
    .await
    .unwrap();

    // old_a appeared in TWO slots (root pc.panel + light mobile.keyboard) -> uploaded ONCE!
    // old_b appeared in dark pc.panel -> uploaded ONCE! Total = 2 uploads.
    let uploads = uploaded_ids.lock().unwrap();
    assert_eq!(uploads.len(), 2, "same picture in two slots must be uploaded once");
    let upload_by_id: HashMap<&str, &[u8]> = uploads
        .iter()
        .map(|(id, bytes)| (id.as_str(), bytes.as_slice()))
        .collect();

    let doc = &sent_docs.lock().unwrap()[0];
    let root_id = doc.pointer("/pc/panel/backgroundImage").and_then(Value::as_str).unwrap();
    let light_kb_id = doc
        .pointer("/light/mobile/keyboard/backgroundImage")
        .and_then(Value::as_str)
        .unwrap();
    let dark_panel_id = doc
        .pointer("/dark/pc/panel/backgroundImage")
        .and_then(Value::as_str)
        .unwrap();
    assert_eq!(root_id, light_kb_id);
    assert_ne!(root_id, old_a);
    assert_ne!(dark_panel_id, old_b);
    assert_ne!(root_id, dark_panel_id);
    assert!(upload_by_id.contains_key(root_id));
    assert!(upload_by_id.contains_key(dark_panel_id));
    assert!(
        doc.pointer("/dark/mobile/keyboard/backgroundImage").is_none(),
        "missing file must be stripped"
    );

    // Check dark transparent slot flattened over dark panel background (#182838).
    let dark_jpeg =
        image::load_from_memory_with_format(upload_by_id[dark_panel_id], image::ImageFormat::Jpeg)
            .unwrap()
            .to_rgb8();
    let px = dark_jpeg.get_pixel(10, 10);
    assert!((i32::from(px[0]) - 0x18).abs() <= 6);
    assert!((i32::from(px[1]) - 0x28).abs() <= 6);
    assert!((i32::from(px[2]) - 0x38).abs() <= 6);

    // User's own theme file and original PNG files remain completely untouched!
    let after_local_yaml = fs::read_to_string(
        paths.theme_path.with_file_name("themes").join("my.rewrite.yaml"),
    )
    .unwrap();
    assert_eq!(before_local_yaml, after_local_yaml);
    assert!(
        paths
            .theme_path
            .with_file_name("theme-backgrounds")
            .join(format!("{old_a}.png"))
            .is_file()
    );
    server.abort();
}

#[tokio::test]
async fn market_picture_share_five_different_pictures_fails_before_any_upload() {
    let _share_guard = SHARE_CANCEL_TEST_LOCK.read().await;
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-five".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let mut ids = Vec::new();
    for i in 0..5u8 {
        let png = make_solid_png(32, 32, [i * 40, 80, 120, 255]);
        ids.push(write_local_bg_file(&paths.theme_path, "png", &png));
    }
    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.fivepics", "name": "Five Pics" },
        "pc": { "panel": { "backgroundImage": ids[0] } },
        "light": {
            "pc": { "panel": { "backgroundImage": ids[1] } },
            "mobile": { "keyboard": { "backgroundImage": ids[2] } }
        },
        "dark": {
            "pc": { "panel": { "backgroundImage": ids[3] } },
            "mobile": { "keyboard": { "backgroundImage": ids[4] } }
        }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &theme_json, false).unwrap();

    let hits = Arc::new(StdMutex::new(0usize));
    let hits_ref = hits.clone();
    let (url, server) = start_fake_server(move |_| {
        *hits_ref.lock().unwrap() += 1;
        FakeAction::json("500 Internal Server Error", json!({ "error": "should not run" }))
    })
    .await;

    let err = share_at(
        &core,
        &url,
        &paths,
        MarketKind::Theme,
        "my.fivepics",
        "Five Pics",
        "",
    )
    .await
    .unwrap_err();
    assert_eq!(err.code, MarketErrorCode::Invalid);
    assert!(err.message.contains("4"), "expected clear limit message, got: {}", err.message);
    assert_eq!(*hits.lock().unwrap(), 0, "must fail before any upload");
    server.abort();
}

#[tokio::test]
async fn market_picture_share_retries_once_on_picture_missing_then_gives_up_with_server_text() {
    let _share_guard = SHARE_CANCEL_TEST_LOCK.read().await;
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-pm".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let png = make_solid_png(48, 48, [10, 120, 90, 255]);
    let pic_id = write_local_bg_file(&paths.theme_path, "png", &png);
    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.retrypm", "name": "Retry PM" },
        "light": { "pc": { "panel": { "backgroundImage": pic_id } } }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &theme_json, false).unwrap();

    // Case A: First POST /items returns picture_missing -> re-uploads pictures once -> second POST succeeds.
    let log_a = Arc::new(StdMutex::new(Vec::<String>::new()));
    let log_a_ref = log_a.clone();
    let item_attempts_a = Arc::new(StdMutex::new(0usize));
    let attempts_a_ref = item_attempts_a.clone();
    let (url_a, server_a) = start_fake_server(move |req| {
        log_a_ref.lock().unwrap().push(req.path.clone());
        match req.path.as_str() {
            "/api/market/pictures" => {
                let id = format!("custom-{}", sha256_hex(&req.body));
                FakeAction::json("201 Created", json!({ "picture": { "id": id } }))
            }
            "/api/market/items" => {
                let mut n = attempts_a_ref.lock().unwrap();
                *n += 1;
                if *n == 1 {
                    FakeAction::json(
                        "409 Conflict",
                        json!({ "code": "picture_missing", "error": "图片已失效，请重新上传" }),
                    )
                } else {
                    let payload: Value = serde_json::from_slice(&req.body).unwrap();
                    let content = payload["content"].as_str().unwrap().to_owned();
                    let item = sample_item("mk-pm-ok", MarketKind::Theme, &content);
                    FakeAction::json("201 Created", json!({ "item": item }))
                }
            }
            _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
        }
    })
    .await;

    let ok_item = share_at(
        &core,
        &url_a,
        &paths,
        MarketKind::Theme,
        "my.retrypm",
        "Retry PM",
        "",
    )
    .await
    .unwrap();
    assert_eq!(ok_item.id, "mk-pm-ok");
    assert_eq!(
        *log_a.lock().unwrap(),
        vec![
            "/api/market/pictures",
            "/api/market/items",
            "/api/market/pictures",
            "/api/market/items",
        ]
    );
    server_a.abort();

    // Case B: Always returns picture_missing -> retries ONCE then gives up with server's exact text.
    let log_b = Arc::new(StdMutex::new(Vec::<String>::new()));
    let log_b_ref = log_b.clone();
    let (url_b, server_b) = start_fake_server(move |req| {
        log_b_ref.lock().unwrap().push(req.path.clone());
        match req.path.as_str() {
            "/api/market/pictures" => {
                let id = format!("custom-{}", sha256_hex(&req.body));
                FakeAction::json("201 Created", json!({ "picture": { "id": id } }))
            }
            "/api/market/items" => FakeAction::json(
                "409 Conflict",
                json!({ "code": "picture_missing", "error": "服务端明确提示：图片缺失" }),
            ),
            _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
        }
    })
    .await;

    let err = share_at(
        &core,
        &url_b,
        &paths,
        MarketKind::Theme,
        "my.retrypm",
        "Retry PM",
        "",
    )
    .await
    .unwrap_err();
    assert_eq!(err.code, MarketErrorCode::PictureMissing);
    assert_eq!(err.message, "服务端明确提示：图片缺失");
    assert_eq!(
        *log_b.lock().unwrap(),
        vec![
            "/api/market/pictures",
            "/api/market/items",
            "/api/market/pictures",
            "/api/market/items",
        ]
    );
    server_b.abort();
}

#[tokio::test]
async fn market_picture_install_rejects_bad_hash_too_large_wrong_host_and_cutoff_installing_nothing() {
    let good_rgb = image::RgbImage::from_pixel(64, 64, image::Rgb([30, 80, 120]));
    let good_jpg = encode_test_jpeg(&good_rgb, 85);
    let good_id = format!("custom-{}", sha256_hex(&good_jpg));

    let other_rgb = image::RgbImage::from_pixel(64, 64, image::Rgb([200, 30, 30]));
    let other_jpg = encode_test_jpeg(&other_rgb, 85);
    let other_id = format!("custom-{}", sha256_hex(&other_jpg));

    // Theme referencing TWO pictures: pic 1 succeeds, pic 2 triggers each failure mode -> NOTHING installed!
    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.picfail", "name": "Pic Fail" },
        "light": {
            "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": good_id } },
            "mobile": { "keyboard": { "background": "#EEEEEE", "backgroundImage": other_id } }
        }
    })
    .to_string();

    for case in ["wrong_hash", "too_large", "wrong_host", "cut_off"] {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path());
        let paths = test_paths(dir.path());

        let t_body = theme_json.clone();
        let g_bytes = good_jpg.clone();
        let o_bytes = other_jpg.clone();
        let case_owned = case.to_owned();
        let (url, server) = start_fake_server(move |req| match req.path.as_str() {
            "/market/themes/mk-fail.json" => FakeAction::text("200 OK", t_body.clone()),
            "/market/pictures/good.jpg" => FakeAction::Response {
                status: "200 OK",
                headers: vec![("Content-Type", "image/jpeg".into())],
                body: g_bytes.clone(),
            },
            "/market/pictures/bad.jpg" => match case_owned.as_str() {
                "wrong_hash" => FakeAction::Response {
                    status: "200 OK",
                    headers: vec![("Content-Type", "image/jpeg".into())],
                    body: g_bytes.clone(), // valid JPEG but hash != other_id
                },
                "too_large" => FakeAction::Response {
                    status: "200 OK",
                    headers: vec![("Content-Type", "image/jpeg".into())],
                    body: vec![0xFF; market_pictures::MAX_MARKET_PICTURE_BYTES + 1024],
                },
                "cut_off" => FakeAction::CutOff {
                    declared_length: o_bytes.len(),
                    partial_body: o_bytes[..o_bytes.len() / 2].to_vec(),
                },
                _ => FakeAction::json("404 Not Found", json!({ "error": "nope" })),
            },
            _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
        })
        .await;

        let mut item = with_cdn_url(sample_item("mk-fail", MarketKind::Theme, &theme_json), &url);
        let second_url = if case == "wrong_host" {
            "https://evil.example.invalid/market/pictures/bad.jpg".to_owned()
        } else {
            format!("{url}/market/pictures/bad.jpg")
        };
        item.pictures = vec![
            MarketPicture {
                id: good_id.clone(),
                url: Some(format!("{url}/market/pictures/good.jpg")),
                preview_url: Some(format!("{url}/market/pictures/good-480.jpg")),
                bytes: good_jpg.len() as u64,
                width: 64,
                height: 64,
            },
            MarketPicture {
                id: other_id.clone(),
                url: Some(second_url),
                preview_url: Some(format!("{url}/market/pictures/bad-480.jpg")),
                bytes: other_jpg.len() as u64,
                width: 64,
                height: 64,
            },
        ];

        let err = install_at(&core, &url, &paths, &item).await.unwrap_err();
        assert!(!err.message.is_empty(), "{case}: expected Chinese error");
        let bg_dir = paths.theme_path.with_file_name("theme-backgrounds");
        assert!(
            !bg_dir.join(format!("{good_id}.jpg")).exists()
                && !bg_dir.join(format!("{other_id}.jpg")).exists(),
            "{case}: no picture may be written when any picture fails"
        );
        let themes_dir = paths.theme_path.with_file_name("themes");
        let own_themes = theme_store::list_own_theme_ids(&paths.theme_path).unwrap_or_default();
        assert!(
            own_themes.is_empty() && !themes_dir.join("my.picfail.yaml").exists(),
            "{case}: theme must not be imported when picture verification fails"
        );
        assert!(
            installed_items_in(&core, &paths).unwrap().is_empty(),
            "{case}: market-state must remain empty"
        );
        server.abort();
    }

    // Happy path: valid install writes picture atomically and preserves existing matching file.
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    // Pre-seed good_id locally so it stays untouched without downloading.
    write_local_bg_file(&paths.theme_path, "jpg", &good_jpg);
    let hits = Arc::new(StdMutex::new(Vec::<String>::new()));
    let hits_ref = hits.clone();
    let t_body = theme_json.clone();
    let o_bytes = other_jpg.clone();
    let (url, server) = start_fake_server(move |req| {
        hits_ref.lock().unwrap().push(req.path.clone());
        match req.path.as_str() {
            "/market/themes/mk-ok.json" => FakeAction::text("200 OK", t_body.clone()),
            "/market/pictures/other.jpg" => FakeAction::Response {
                status: "200 OK",
                headers: vec![("Content-Type", "image/jpeg".into())],
                body: o_bytes.clone(),
            },
            _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
        }
    })
    .await;

    let mut ok_item = with_cdn_url(sample_item("mk-ok", MarketKind::Theme, &theme_json), &url);
    ok_item.pictures = vec![
        MarketPicture {
            id: good_id.clone(),
            url: Some(format!("{url}/market/pictures/good.jpg")),
            preview_url: Some(format!("{url}/market/pictures/good-480.jpg")),
            bytes: good_jpg.len() as u64,
            width: 64,
            height: 64,
        },
        MarketPicture {
            id: other_id.clone(),
            url: Some(format!("{url}/market/pictures/other.jpg")),
            preview_url: Some(format!("{url}/market/pictures/other-480.jpg")),
            bytes: other_jpg.len() as u64,
            width: 64,
            height: 64,
        },
    ];
    let installed = install_at(&core, &url, &paths, &ok_item).await.unwrap();
    assert_eq!(installed.disposition, "installed");
    let bg_dir = paths.theme_path.with_file_name("theme-backgrounds");
    assert_eq!(fs::read(bg_dir.join(format!("{good_id}.jpg"))).unwrap(), good_jpg);
    assert_eq!(fs::read(bg_dir.join(format!("{other_id}.jpg"))).unwrap(), other_jpg);
    assert!(
        !hits.lock().unwrap().iter().any(|p| p.ends_with("good.jpg")),
        "existing local file with matching hash must stay without re-downloading"
    );
    let exported = theme_store::export_theme(&paths.theme_path, &installed.local_id).unwrap();
    let exported_val: Value = serde_json::from_str(&exported.json).unwrap();
    assert_eq!(
        exported_val.pointer("/light/pc/panel/backgroundImage"),
        Some(&json!(good_id))
    );
    assert_eq!(
        exported_val.pointer("/light/mobile/keyboard/backgroundImage"),
        Some(&json!(other_id))
    );
    server.abort();
}

#[tokio::test]
async fn market_picture_old_server_without_pictures_strips_and_old_apps_compat_holds() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let pic_id = format!("custom-{}", "c".repeat(64));
    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.oldsrv", "name": "Old Server" },
        "common": { "accentColor": "#2266AA" },
        "light": {
            "pc": { "panel": { "background": "#F7F8FA", "backgroundImage": pic_id } }
        }
    })
    .to_string();

    // 1. Old server omits `pictures` entirely -> deserializes cleanly, load & install strip custom id.
    let raw_item_json = json!({
        "id": "mk-old",
        "kind": "theme",
        "name": "Old Server",
        "description": "",
        "author": { "id": "a1", "name": "键友" },
        "formatVersion": 3,
        "contentHash": sha256_hex(theme_json.as_bytes()),
        "contentBytes": theme_json.len(),
        "publishedAt": "2027-01-02T00:00:00Z",
        "status": "PUBLISHED"
    });
    let item: MarketItem = serde_json::from_value(raw_item_json).unwrap();
    assert!(item.pictures.is_empty());

    let t_body = theme_json.clone();
    let (url, server) = start_fake_server(move |_| FakeAction::text("200 OK", t_body.clone())).await;
    let item = with_cdn_url(item, &url);

    let loaded = load_at(&core, &url, &paths, &item).await.unwrap();
    match loaded {
        MarketLoadedItem::Theme(t) => {
            assert!(t.picture_cache_dir.is_none());
            let light: Value = serde_json::from_str(&t.light_preview_json).unwrap();
            assert!(light["panel"]["backgroundImage"].is_null());
            assert_eq!(light["panel"]["background"]["red"], json!(0xF7));
        }
        _ => panic!("expected theme"),
    }
    let installed = install_at(&core, &url, &paths, &item).await.unwrap();
    let exported = theme_store::export_theme(&paths.theme_path, &installed.local_id).unwrap();
    let exported_val: Value = serde_json::from_str(&exported.json).unwrap();
    assert!(exported_val.pointer("/light/pc/panel/backgroundImage").is_none());
    assert_eq!(exported_val.pointer("/common/accentColor"), Some(&json!("#2266AAFF")));
    server.abort();

    // 2. Old Apps (3.x / alpha.5 / alpha.6) ignore `pictures`, check `contentHash` of theme JSON,
    //    strip `custom-...`, and keep the theme's colours.
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct OldAppMarketItem {
        id: String,
        content_hash: String,
        content_bytes: u64,
    }
    let new_server_json = json!({
        "id": "mk-new",
        "kind": "theme",
        "name": "New Server Theme",
        "description": "",
        "author": { "id": "a1", "name": "键友" },
        "formatVersion": 3,
        "contentHash": sha256_hex(theme_json.as_bytes()),
        "contentBytes": theme_json.len(),
        "publishedAt": "2027-01-02T00:00:00Z",
        "pictures": [{
            "id": pic_id,
            "url": "https://dl.keytao.rea.ink/market/pictures/u.jpg",
            "previewUrl": "https://dl.keytao.rea.ink/market/pictures/u-480.jpg",
            "bytes": 12345,
            "width": 800,
            "height": 600
        }]
    });
    let old_app_item: OldAppMarketItem = serde_json::from_value(new_server_json).unwrap();
    assert_eq!(old_app_item.id, "mk-new");
    assert_eq!(old_app_item.content_hash, sha256_hex(theme_json.as_bytes()));
    assert_eq!(old_app_item.content_bytes, theme_json.len() as u64);
    let empty = HashSet::new();
    let (old_sanitized, _, _) =
        prepare_incoming_theme_json_with_pictures(&theme_json, Some("New Server Theme"), &empty)
            .unwrap();
    let old_light: Value =
        serde_json::from_str(&resolve_theme_editor_preview(&old_sanitized, false).unwrap())
            .unwrap();
    assert!(old_light["panel"]["backgroundImage"].is_null());
    assert_eq!(old_light["panel"]["background"]["red"], json!(0xF7));
}

#[tokio::test]
async fn market_picture_cache_loads_preview_only_and_prunes_oldest_above_limit() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());

    let preview_rgb = image::RgbImage::from_pixel(64, 48, image::Rgb([40, 120, 180]));
    let preview_jpg = encode_test_jpeg(&preview_rgb, 72);
    let full_rgb = image::RgbImage::from_pixel(320, 240, image::Rgb([40, 120, 180]));
    let full_jpg = encode_test_jpeg(&full_rgb, 85);
    let pic_id = format!("custom-{}", sha256_hex(&full_jpg));

    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.cachedpic", "name": "Cached Pic" },
        "light": { "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": pic_id } } }
    })
    .to_string();

    let requested = Arc::new(StdMutex::new(Vec::<String>::new()));
    let req_ref = requested.clone();
    let t_body = theme_json.clone();
    let p_bytes = preview_jpg.clone();
    let f_bytes = full_jpg.clone();
    let (url, server) = start_fake_server(move |req| {
        req_ref.lock().unwrap().push(req.path.clone());
        match req.path.as_str() {
            "/market/themes/mk-cache.json" => FakeAction::text("200 OK", t_body.clone()),
            "/market/pictures/u-480.jpg" => FakeAction::Response {
                status: "200 OK",
                headers: vec![("Content-Type", "image/jpeg".into())],
                body: p_bytes.clone(),
            },
            "/market/pictures/u.jpg" => FakeAction::Response {
                status: "200 OK",
                headers: vec![("Content-Type", "image/jpeg".into())],
                body: f_bytes.clone(),
            },
            _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
        }
    })
    .await;

    let mut item = with_cdn_url(sample_item("mk-cache", MarketKind::Theme, &theme_json), &url);
    item.pictures = vec![MarketPicture {
        id: pic_id.clone(),
        url: Some(format!("{url}/market/pictures/u.jpg")),
        preview_url: Some(format!("{url}/market/pictures/u-480.jpg")),
        bytes: full_jpg.len() as u64,
        width: 320,
        height: 240,
    }];

    // Load theme JSON keeps pic_id and returns preview picture cache dir.
    let loaded = load_at(&core, &url, &paths, &item).await.unwrap();
    match loaded {
        MarketLoadedItem::Theme(t) => {
            assert!(t.picture_cache_dir.is_some());
            let light: Value = serde_json::from_str(&t.light_preview_json).unwrap();
            assert_eq!(light["panel"]["backgroundImage"], json!(pic_id));
        }
        _ => panic!("expected theme"),
    }

    // Card loads previewUrl ONLY (not full url); first write reports changed = true,
    // second call hits cache and reports changed = false.
    let preview_res = load_pictures_at_with_cdn(&core, &url, &item, false).await.unwrap();
    assert!(preview_res.changed);
    assert!(Path::new(&preview_res.dir).join(format!("{pic_id}.jpg")).is_file());
    assert!(requested.lock().unwrap().iter().any(|p| p == "/market/pictures/u-480.jpg"));
    assert!(!requested.lock().unwrap().iter().any(|p| p == "/market/pictures/u.jpg"));
    let preview_hit = load_pictures_at_with_cdn(&core, &url, &item, false).await.unwrap();
    assert!(!preview_hit.changed, "cache hit must report changed = false");

    // Detail loads full url into full/ subdir.
    let full_res = load_pictures_at_with_cdn(&core, &url, &item, true).await.unwrap();
    assert!(full_res.changed);
    assert!(Path::new(&full_res.dir).join(format!("{pic_id}.jpg")).is_file());
    assert!(requested.lock().unwrap().iter().any(|p| p == "/market/pictures/u.jpg"));
    let full_hit = load_pictures_at_with_cdn(&core, &url, &item, true).await.unwrap();
    assert!(!full_hit.changed, "full cache hit must report changed = false");
    server.abort();

    // Cache eviction: own folder `market-pictures`, oldest removed first, separate from `market-content`.
    let cache_root = market_pictures::picture_cache_dir_for(&core);
    let preview_sub = cache_root.join("preview");
    fs::create_dir_all(&preview_sub).unwrap();
    let old_file = preview_sub.join(format!("custom-{}.jpg", "1".repeat(64)));
    let mid_file = preview_sub.join(format!("custom-{}.jpg", "2".repeat(64)));
    let new_file = preview_sub.join(format!("custom-{}.jpg", "3".repeat(64)));
    fs::write(&old_file, vec![1u8; 4000]).unwrap();
    fs::write(&mid_file, vec![2u8; 4000]).unwrap();
    fs::write(&new_file, vec![3u8; 4000]).unwrap();
    let now = SystemTime::now();
    crate::set_test_mtime(&old_file, now - Duration::from_secs(300));
    crate::set_test_mtime(&mid_file, now - Duration::from_secs(200));
    crate::set_test_mtime(&new_file, now - Duration::from_secs(100));

    market_pictures::prune_picture_dir_to(&preview_sub, 8500, Some(&new_file));
    assert!(!old_file.exists(), "oldest cached picture must be evicted first");
    assert!(new_file.exists(), "newest cached picture must stay");
    assert!(
        core.env().cache_dir.join(MARKET_CACHE_DIR).join(format!("{}.json", item.content_hash)).is_file(),
        "picture cache pruning must never touch market-content cache"
    );
}

fn exif_tiff_orientation_le(orientation: u16) -> Vec<u8> {
    let mut tiff = Vec::new();
    tiff.extend_from_slice(b"II"); // little-endian
    tiff.extend_from_slice(&42u16.to_le_bytes());
    tiff.extend_from_slice(&8u32.to_le_bytes()); // IFD0 offset
    tiff.extend_from_slice(&1u16.to_le_bytes()); // 1 entry
    tiff.extend_from_slice(&0x0112u16.to_le_bytes()); // Orientation tag
    tiff.extend_from_slice(&3u16.to_le_bytes()); // SHORT
    tiff.extend_from_slice(&1u32.to_le_bytes()); // count = 1
    tiff.extend_from_slice(&orientation.to_le_bytes());
    tiff.extend_from_slice(&0u16.to_le_bytes());
    tiff.extend_from_slice(&0u32.to_le_bytes()); // next IFD = 0
    tiff
}

fn inject_jpeg_app1_exif(jpeg: &[u8], orientation: u16) -> Vec<u8> {
    let mut payload = b"Exif\0\0".to_vec();
    payload.extend_from_slice(&exif_tiff_orientation_le(orientation));
    let seg_len = (payload.len() + 2) as u16;
    let mut out = Vec::with_capacity(jpeg.len() + payload.len() + 4);
    out.extend_from_slice(&jpeg[..2]);
    out.extend_from_slice(&[0xFF, 0xE1]);
    out.extend_from_slice(&seg_len.to_be_bytes());
    out.extend_from_slice(&payload);
    out.extend_from_slice(&jpeg[2..]);
    out
}

fn inject_png_exif(png: &[u8], orientation: u16) -> Vec<u8> {
    let tiff = exif_tiff_orientation_le(orientation);
    let mut chunk = Vec::with_capacity(12 + tiff.len());
    chunk.extend_from_slice(&(tiff.len() as u32).to_be_bytes());
    chunk.extend_from_slice(b"eXIf");
    chunk.extend_from_slice(&tiff);
    let mut hasher = crc32fast::Hasher::new();
    hasher.update(b"eXIf");
    hasher.update(&tiff);
    chunk.extend_from_slice(&hasher.finalize().to_be_bytes());
    // Insert right after 8-byte signature + 25-byte IHDR chunk (offset 33).
    let mut out = Vec::with_capacity(png.len() + chunk.len());
    out.extend_from_slice(&png[..33]);
    out.extend_from_slice(&chunk);
    out.extend_from_slice(&png[33..]);
    out
}

fn rewrite_jpeg_component_ids(jpeg: &[u8], new_ids: [u8; 3]) -> Vec<u8> {
    let mut out = jpeg.to_vec();
    let mut pos = 2usize;
    while pos + 4 <= out.len() {
        if out[pos] != 0xFF {
            break;
        }
        while pos < out.len() && out[pos] == 0xFF {
            pos += 1;
        }
        let marker = out[pos];
        pos += 1;
        if marker == 0xD9 {
            break;
        }
        if matches!(marker, 0xD0..=0xD7 | 0x01) {
            continue;
        }
        let seg_len = u16::from_be_bytes([out[pos], out[pos + 1]]) as usize;
        if marker == 0xC0 {
            for (c, &id) in new_ids.iter().enumerate() {
                out[pos + 8 + 3 * c] = id;
            }
        } else if marker == 0xDA {
            for (c, &id) in new_ids.iter().enumerate() {
                out[pos + 3 + 2 * c] = id;
            }
            break;
        }
        pos += seg_len;
    }
    out
}

fn inject_jpeg_dri_before_sos(jpeg: &[u8], interval: u16) -> Vec<u8> {
    let mut pos = 2usize;
    while pos + 4 <= jpeg.len() {
        if jpeg[pos] != 0xFF {
            break;
        }
        let marker_start = pos;
        while pos < jpeg.len() && jpeg[pos] == 0xFF {
            pos += 1;
        }
        let marker = jpeg[pos];
        pos += 1;
        if marker == 0xDA {
            let mut out = Vec::with_capacity(jpeg.len() + 6);
            out.extend_from_slice(&jpeg[..marker_start]);
            out.extend_from_slice(&[0xFF, 0xDD, 0x00, 0x04]);
            out.extend_from_slice(&interval.to_be_bytes());
            out.extend_from_slice(&jpeg[marker_start..]);
            return out;
        }
        if matches!(marker, 0xD0..=0xD7 | 0x01 | 0xD9) {
            continue;
        }
        let seg_len = u16::from_be_bytes([jpeg[pos], jpeg[pos + 1]]) as usize;
        pos += seg_len;
    }
    panic!("SOS not found");
}

#[tokio::test]
async fn repair_f01_account_switch_during_picture_theme_share_does_not_publish_under_other_account() {
    let _share_guard = SHARE_CANCEL_TEST_LOCK.read().await;
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-acct-a".into()), Some(json!({"id": 10})), false)
        .unwrap();

    let png_bytes = make_solid_png(64, 64, [30, 90, 150, 255]);
    let pic_id = write_local_bg_file(&paths.theme_path, "png", &png_bytes);
    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.acctswitch", "name": "Acct Switch" },
        "light": { "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": pic_id } } }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &theme_json, false).unwrap();

    let core_for_srv = core.clone();
    let published_auths = Arc::new(StdMutex::new(Vec::<String>::new()));
    let pub_ref = published_auths.clone();
    let pic_uploads = Arc::new(StdMutex::new(Vec::<String>::new()));
    let up_ref = pic_uploads.clone();
    let (url, server) = start_fake_server(move |req| {
        let auth = req.headers.get("authorization").cloned().unwrap_or_default();
        match (req.method.as_str(), req.path.as_str()) {
            ("POST", "/api/market/pictures") => {
                up_ref.lock().unwrap().push(auth.clone());
                if auth == "Bearer tok-acct-a" {
                    // Simulate account switch to Account B right after Account A's picture upload.
                    core_for_srv
                        .update_state(|state| {
                            state.auth_token = Some("tok-acct-b".into());
                            state.user = Some(json!({"id": 20}));
                        })
                        .unwrap();
                }
                let id = format!("custom-{}", sha256_hex(&req.body));
                FakeAction::json("201 Created", json!({ "picture": { "id": id } }))
            }
            ("POST", "/api/market/items") => {
                if auth == "Bearer tok-acct-b" && !up_ref.lock().unwrap().iter().any(|a| a == "Bearer tok-acct-b") {
                    return FakeAction::json(
                        "409 Conflict",
                        json!({ "code": "picture_missing", "error": "图片不存在" }),
                    );
                }
                pub_ref.lock().unwrap().push(auth);
                let body: Value = serde_json::from_slice(&req.body).unwrap();
                let item = sample_item("mk-wrong-acct", MarketKind::Theme, body["content"].as_str().unwrap());
                FakeAction::json("201 Created", json!({ "item": item }))
            }
            _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
        }
    })
    .await;

    let err = share_at(
        &core,
        &url,
        &paths,
        MarketKind::Theme,
        "my.acctswitch",
        "Acct Switch",
        "",
    )
    .await
    .unwrap_err();
    assert_eq!(err.code, MarketErrorCode::Unauthorized);
    assert!(
        published_auths.lock().unwrap().is_empty(),
        "switching accounts mid-share must never publish under the other account"
    );
    assert!(
        !pic_uploads.lock().unwrap().iter().any(|a| a == "Bearer tok-acct-b"),
        "switching accounts mid-share must never upload pictures under the other account"
    );
    server.abort();
}

#[test]
fn repair_f02_exif_orientation_applied_for_jpeg_and_png_with_decode_limits() {
    // 1. JPEG with EXIF Orientation 6 (90° CW): 40x20 -> 20x40.
    let base_jpg = encode_test_jpeg(&image::RgbImage::from_pixel(40, 20, image::Rgb([10, 120, 210])), 85);
    let oriented_jpg = inject_jpeg_app1_exif(&base_jpg, 6);
    let out_jpg = prepare_picture_for_upload("jpg", &oriented_jpg, [255, 255, 255]).unwrap();
    let decoded_jpg = image::load_from_memory(&out_jpg.bytes).unwrap();
    assert_eq!(
        (decoded_jpg.width(), decoded_jpg.height()),
        (20, 40),
        "JPEG EXIF orientation 6 must rotate 40x20 to 20x40"
    );

    // 2. PNG with eXIf Orientation 6 (90° CW): 40x20 -> 20x40.
    let base_png = make_solid_png(40, 20, [10, 120, 210, 255]);
    let oriented_png = inject_png_exif(&base_png, 6);
    let out_png = prepare_picture_for_upload("png", &oriented_png, [255, 255, 255]).unwrap();
    let decoded_png = image::load_from_memory(&out_png.bytes).unwrap();
    assert_eq!(
        (decoded_png.width(), decoded_png.height()),
        (20, 40),
        "PNG eXIf orientation 6 must rotate 40x20 to 20x40"
    );

    // 3. Limits must still hold with into_decoder(): 4097x16 exceeds MAX_LOCAL_DECODE_EDGE (4096).
    let oversized_png = make_solid_png(4097, 16, [50, 50, 50, 255]);
    assert!(
        prepare_picture_for_upload("png", &oversized_png, [255, 255, 255]).is_err(),
        "oversized 4097x16 image must be rejected by decode limits"
    );
}

#[test]
fn repair_f03_non_panel_compatible_baseline_jpegs_are_reencoded() {
    let base_jpg = encode_test_jpeg(&image::RgbImage::from_pixel(32, 32, image::Rgb([30, 160, 80])), 85);

    // 1. 3-component JPEG with RGB component IDs ('R', 'G', 'B') must NOT pass through as-is.
    let rgb_id_jpg = rewrite_jpeg_component_ids(&base_jpg, *b"RGB");
    let prep_rgb = prepare_picture_for_upload("jpg", &rgb_id_jpg, [255, 255, 255]).unwrap();
    assert_ne!(
        prep_rgb.bytes, rgb_id_jpg,
        "JPEG with non-1,2,3 component IDs must be re-encoded for panel decoder"
    );

    // 2. Baseline JPEG with DRI restart interval marker must NOT pass through as-is.
    let dri_jpg = inject_jpeg_dri_before_sos(&base_jpg, 10);
    let prep_dri = prepare_picture_for_upload("jpg", &dri_jpg, [255, 255, 255]).unwrap();
    assert_ne!(
        prep_dri.bytes, dri_jpg,
        "JPEG with DRI restart marker must be re-encoded for panel decoder"
    );

    // 3. Multi-scan (non-interleaved) SOF0 JPEG (Ns=1 across 3 scans) must NOT be treated as panel baseline.
    let mut non_interleaved = vec![0xFF, 0xD8];
    // DQT table 0 + DHT DC 0 + DHT AC 0 (minimal headers)
    non_interleaved.extend_from_slice(&[0xFF, 0xDB, 0x00, 0x43, 0x00]);
    non_interleaved.extend_from_slice(&[1u8; 64]);
    non_interleaved.extend_from_slice(&[0xFF, 0xC4, 0x00, 0x14, 0x00, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    non_interleaved.extend_from_slice(&[0xFF, 0xC4, 0x00, 0x14, 0x10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    // SOF0 16x16, 3 comps (1,2,3) 1x1 sampling, q=0
    non_interleaved.extend_from_slice(&[0xFF, 0xC0, 0x00, 0x11, 8, 0, 16, 0, 16, 3, 1, 0x11, 0, 2, 0x11, 0, 3, 0x11, 0]);
    // 3 separate single-component scans (Ns=1)
    for comp_id in [1u8, 2, 3] {
        non_interleaved.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x08, 1, comp_id, 0x00, 0, 63, 0]);
        non_interleaved.extend_from_slice(&[0x00, 0x00]);
    }
    non_interleaved.extend_from_slice(&[0xFF, 0xD9]);
    let (_, _, is_panel_multi) = market_pictures::inspect_jpeg_strict(&non_interleaved, true).unwrap();
    assert!(
        !is_panel_multi,
        "non-interleaved multi-scan baseline JPEG must not pass panel baseline check"
    );

    // 4. SOF0 with >10 blocks per MCU (h=4,v=4 on comp 1 = 16+1+1=18 blocks) must NOT be panel baseline.
    let mut big_mcu = vec![0xFF, 0xD8];
    big_mcu.extend_from_slice(&[0xFF, 0xDB, 0x00, 0x43, 0x00]);
    big_mcu.extend_from_slice(&[1u8; 64]);
    big_mcu.extend_from_slice(&[0xFF, 0xC4, 0x00, 0x14, 0x00, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    big_mcu.extend_from_slice(&[0xFF, 0xC4, 0x00, 0x14, 0x10, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
    big_mcu.extend_from_slice(&[0xFF, 0xC0, 0x00, 0x11, 8, 0, 32, 0, 32, 3, 1, 0x44, 0, 2, 0x11, 0, 3, 0x11, 0]);
    big_mcu.extend_from_slice(&[0xFF, 0xDA, 0x00, 0x0C, 3, 1, 0x00, 2, 0x00, 3, 0x00, 0, 63, 0]);
    big_mcu.extend_from_slice(&[0x00, 0x00]);
    big_mcu.extend_from_slice(&[0xFF, 0xD9]);
    let (_, _, is_panel_mcu) = market_pictures::inspect_jpeg_strict(&big_mcu, true).unwrap();
    assert!(
        !is_panel_mcu,
        "JPEG with >10 blocks per MCU must not pass panel baseline check"
    );
}

#[tokio::test]
async fn repair_f04_missing_url_and_malformed_pictures_entry_keep_item_in_list_and_fail_install() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());

    let pic_id = format!("custom-{}", "a".repeat(64));
    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.nourl", "name": "No URL Theme" },
        "light": { "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": pic_id } } }
    })
    .to_string();
    let t_body = theme_json.clone();
    let (url, server) = start_fake_server(move |req| match req.path.as_str() {
        "/market/themes/mk-nourl.json" | "/market/themes/mk-malformed.json" => {
            FakeAction::text("200 OK", t_body.clone())
        }
        _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
    })
    .await;

    // Case 1: declared picture without url must FAIL install, never strip.
    let mut item_no_url = with_cdn_url(sample_item("mk-nourl", MarketKind::Theme, &theme_json), &url);
    item_no_url.pictures = vec![MarketPicture {
        id: pic_id.clone(),
        url: None,
        preview_url: Some(format!("{url}/market/pictures/u-480.jpg")),
        bytes: 1024,
        width: 64,
        height: 64,
    }];
    let err = install_at(&core, &url, &paths, &item_no_url).await.unwrap_err();
    assert!(!err.message.is_empty());
    assert!(
        theme_store::list_own_theme_ids(&paths.theme_path)
            .unwrap_or_default()
            .is_empty(),
        "declared picture without usable url must not strip and install"
    );

    // Case 2: malformed entry in `pictures` (missing id / wrong type) must NOT drop the item from list,
    // and installing such an item must fail with Chinese text without installing anything.
    let raw_malformed = json!({
        "id": "mk-malformed",
        "kind": "theme",
        "name": "Malformed Pics",
        "description": "",
        "author": { "id": "a1", "name": "键友" },
        "formatVersion": 3,
        "contentHash": sha256_hex(theme_json.as_bytes()),
        "contentBytes": theme_json.len(),
        "publishedAt": "2027-01-02T00:00:00Z",
        "fileUrl": format!("{url}/market/themes/mk-malformed.json"),
        "pictures": [
            { "url": format!("{url}/market/pictures/missing-id.jpg") },
            "not-an-object"
        ]
    });
    let parsed_list = parse_market_items_skipping_unknown(vec![raw_malformed]);
    assert_eq!(
        parsed_list.len(),
        1,
        "malformed picture entry must not drop the whole market item from the list"
    );
    let err2 = install_at(&core, &url, &paths, &parsed_list[0]).await.unwrap_err();
    assert!(!err2.message.is_empty());
    assert!(
        theme_store::list_own_theme_ids(&paths.theme_path)
            .unwrap_or_default()
            .is_empty(),
        "installing item with malformed pictures entry must fail and install nothing"
    );
    server.abort();
}

#[tokio::test]
async fn repair_f05_install_rolls_back_new_pictures_and_removes_corrupt_sibling_keeping_existing() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    let bg_dir = paths.theme_path.with_file_name("theme-backgrounds");

    let existing_png = make_solid_png(32, 32, [10, 20, 30, 255]);
    let existing_id = write_local_bg_file(&paths.theme_path, "png", &existing_png);
    let new_png = make_solid_png(32, 32, [200, 100, 50, 255]);
    let new_id = format!("custom-{}", sha256_hex(&new_png));

    // Part A: Corrupt sibling <new_id>.jpg shadows valid <new_id>.png -> must be removed on install.
    fs::write(bg_dir.join(format!("{new_id}.jpg")), b"corrupt-not-matching").unwrap();
    let theme_ok = json!({
        "version": 3,
        "meta": { "id": "my.siblingok", "name": "Sibling OK" },
        "light": {
            "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": existing_id } },
            "mobile": { "keyboard": { "background": "#FFFFFF", "backgroundImage": new_id } }
        }
    })
    .to_string();
    let t_ok = theme_ok.clone();
    let n_bytes = new_png.clone();
    let (url, server) = start_fake_server(move |req| match req.path.as_str() {
        "/market/themes/mk-sib.json" => FakeAction::text("200 OK", t_ok.clone()),
        "/market/pictures/new.png" => FakeAction::Response {
            status: "200 OK",
            headers: vec![("Content-Type", "image/png".into())],
            body: n_bytes.clone(),
        },
        _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
    })
    .await;
    let mut item_ok = with_cdn_url(sample_item("mk-sib", MarketKind::Theme, &theme_ok), &url);
    item_ok.pictures = vec![
        MarketPicture {
            id: existing_id.clone(),
            url: Some(format!("{url}/market/pictures/existing.png")),
            preview_url: None,
            bytes: existing_png.len() as u64,
            width: 32,
            height: 32,
        },
        MarketPicture {
            id: new_id.clone(),
            url: Some(format!("{url}/market/pictures/new.png")),
            preview_url: None,
            bytes: new_png.len() as u64,
            width: 32,
            height: 32,
        },
    ];
    install_at(&core, &url, &paths, &item_ok).await.unwrap();
    assert!(bg_dir.join(format!("{new_id}.png")).is_file());
    assert!(
        !bg_dir.join(format!("{new_id}.jpg")).exists(),
        "mismatched sibling .jpg must be removed when valid .png is written"
    );
    server.abort();

    // Part B: When a later step (update_local_state) fails, newly created picture is removed,
    // while pre-existing valid picture stays untouched!
    let dir2 = tempfile::tempdir().unwrap();
    let core2 = open_core(dir2.path());
    let paths2 = test_paths(dir2.path());
    let bg_dir2 = paths2.theme_path.with_file_name("theme-backgrounds");
    write_local_bg_file(&paths2.theme_path, "png", &existing_png);
    // Make market-state.json a directory so update_local_state fails after import_theme!
    fs::create_dir_all(core2.env().data_dir.join(MARKET_STATE_FILE)).unwrap();

    let t_fail = theme_ok.clone();
    let n_bytes2 = new_png.clone();
    let (url2, server2) = start_fake_server(move |req| match req.path.as_str() {
        "/market/themes/mk-rb.json" => FakeAction::text("200 OK", t_fail.clone()),
        "/market/pictures/new.png" => FakeAction::Response {
            status: "200 OK",
            headers: vec![("Content-Type", "image/png".into())],
            body: n_bytes2.clone(),
        },
        _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
    })
    .await;
    let mut item_rb = with_cdn_url(sample_item("mk-rb", MarketKind::Theme, &theme_ok), &url2);
    item_rb.pictures = vec![
        MarketPicture {
            id: existing_id.clone(),
            url: Some(format!("{url2}/market/pictures/existing.png")),
            preview_url: None,
            bytes: existing_png.len() as u64,
            width: 32,
            height: 32,
        },
        MarketPicture {
            id: new_id.clone(),
            url: Some(format!("{url2}/market/pictures/new.png")),
            preview_url: None,
            bytes: new_png.len() as u64,
            width: 32,
            height: 32,
        },
    ];
    assert!(install_at(&core2, &url2, &paths2, &item_rb).await.is_err());
    assert!(
        !bg_dir2.join(format!("{new_id}.png")).exists(),
        "newly created picture file must be removed when a later install step fails"
    );
    assert!(
        bg_dir2.join(format!("{existing_id}.png")).is_file(),
        "pre-existing valid picture file must never be removed on rollback"
    );
    server2.abort();
}

#[tokio::test]
async fn repair_f06_cancel_stops_theme_with_pictures_before_publish() {
    let _cancel_guard = SHARE_CANCEL_TEST_LOCK.write().await;
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-cancel".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let png1 = make_solid_png(32, 32, [10, 20, 30, 255]);
    let png2 = make_solid_png(32, 32, [40, 50, 60, 255]);
    let id1 = write_local_bg_file(&paths.theme_path, "png", &png1);
    let id2 = write_local_bg_file(&paths.theme_path, "png", &png2);
    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.cancelpic", "name": "Cancel Pic" },
        "light": {
            "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": id1 } },
            "mobile": { "keyboard": { "background": "#FFFFFF", "backgroundImage": id2 } }
        }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &theme_json, false).unwrap();

    let calls = Arc::new(StdMutex::new(Vec::<String>::new()));
    let calls_ref = calls.clone();
    let (url, server) = start_fake_server(move |req| {
        calls_ref.lock().unwrap().push(req.path.clone());
        match req.path.as_str() {
            "/api/market/pictures" => {
                // Cancel after first picture upload so neither second picture nor item publish runs.
                cancel_share();
                let id = format!("custom-{}", sha256_hex(&req.body));
                FakeAction::json("201 Created", json!({ "picture": { "id": id } }))
            }
            "/api/market/items" => {
                let body: Value = serde_json::from_slice(&req.body).unwrap();
                let item = sample_item("mk-cancelled", MarketKind::Theme, body["content"].as_str().unwrap());
                FakeAction::json("201 Created", json!({ "item": item }))
            }
            _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
        }
    })
    .await;

    let err = share_at(
        &core,
        &url,
        &paths,
        MarketKind::Theme,
        "my.cancelpic",
        "Cancel Pic",
        "",
    )
    .await
    .unwrap_err();
    assert!(err.message.contains("已停止分享"), "got: {}", err.message);
    assert_eq!(
        *calls.lock().unwrap(),
        vec!["/api/market/pictures"],
        "must stop before second picture upload and before POST /api/market/items"
    );
    server.abort();
}

#[tokio::test]
async fn repair_f07_picture_upload_limit_reached_returns_hourly_message_without_locking_limit_code() {
    let _share_guard = SHARE_CANCEL_TEST_LOCK.read().await;
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());
    core.import_legacy_state(Some("tok-lim".into()), Some(json!({"id": 7})), false)
        .unwrap();

    let png = make_solid_png(32, 32, [10, 20, 30, 255]);
    let pic_id = write_local_bg_file(&paths.theme_path, "png", &png);
    let theme_json = json!({
        "version": 3,
        "meta": { "id": "my.piclim", "name": "Pic Limit" },
        "light": { "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": pic_id } } }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &theme_json, false).unwrap();

    let (url, server) = start_fake_server(move |req| match req.path.as_str() {
        "/api/market/pictures" => FakeAction::json(
            "409 Conflict",
            json!({ "code": "limit_reached", "error": "" }),
        ),
        _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
    })
    .await;

    let err = share_at(
        &core,
        &url,
        &paths,
        MarketKind::Theme,
        "my.piclim",
        "Pic Limit",
        "",
    )
    .await
    .unwrap_err();
    assert_eq!(err.message, "上传的图片太多了，请一小时后再试");
    assert_ne!(
        err.code,
        MarketErrorCode::LimitReached,
        "picture upload 409 limit_reached must not return LimitReached that locks the share page"
    );
    server.abort();
}

#[tokio::test]
async fn repair_f09_separate_preview_full_cache_caps_and_inflight_dedup() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let cache_root = market_pictures::picture_cache_dir_for(&core);

    // Part A: Pruning full/ must NEVER evict files in preview/!
    let preview_dir = cache_root.join("preview");
    let full_dir = cache_root.join("full");
    fs::create_dir_all(&preview_dir).unwrap();
    fs::create_dir_all(&full_dir).unwrap();
    let preview_file = preview_dir.join(format!("custom-{}.jpg", "1".repeat(64)));
    fs::write(&preview_file, vec![1u8; 4096]).unwrap();
    let now = SystemTime::now();
    crate::set_test_mtime(&preview_file, now - Duration::from_secs(600));

    // Write 25 MiB of files into full/ -> triggers full/ pruning (24 MiB cap), preview/ must survive!
    let chunk = vec![0xABu8; 1024 * 1024]; // 1 MiB
    for i in 0..25usize {
        let p = full_dir.join(format!("custom-{:064x}.jpg", i + 10));
        fs::write(&p, &chunk).unwrap();
        crate::set_test_mtime(&p, now - Duration::from_secs((300 - i) as u64));
    }
    let last_jpg = encode_test_jpeg(&image::RgbImage::from_pixel(32, 32, image::Rgb([10, 20, 30])), 85);
    let last_id = format!("custom-{}", sha256_hex(&last_jpg));
    market_pictures::write_cached_picture(&cache_root, "full", &last_id, "jpg", &last_jpg);
    assert!(
        preview_file.exists(),
        "writing/pruning full/ cache must never evict preview/ cache files"
    );

    // Part B: Two concurrent downloads of the same picture ID must hit the CDN only ONCE!
    let full_jpg = encode_test_jpeg(&image::RgbImage::from_pixel(64, 64, image::Rgb([70, 140, 210])), 85);
    let pic_id = format!("custom-{}", sha256_hex(&full_jpg));
    let hits = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let hits_ref = hits.clone();
    let bytes_ref = full_jpg.clone();
    let (url, server) = start_fake_server(move |req| {
        if req.path == "/market/pictures/dedup.jpg" {
            hits_ref.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            std::thread::sleep(Duration::from_millis(80));
            FakeAction::Response {
                status: "200 OK",
                headers: vec![("Content-Type", "image/jpeg".into())],
                body: bytes_ref.clone(),
            }
        } else {
            FakeAction::json("404 Not Found", json!({ "error": "not found" }))
        }
    })
    .await;

    let pic = MarketPicture {
        id: pic_id.clone(),
        url: Some(format!("{url}/market/pictures/dedup.jpg")),
        preview_url: None,
        bytes: full_jpg.len() as u64,
        width: 64,
        height: 64,
    };
    let (r1, r2) = tokio::join!(
        fetch_verified_full_picture(&core, &url, None, &pic),
        fetch_verified_full_picture(&core, &url, None, &pic),
    );
    r1.unwrap();
    r2.unwrap();
    assert_eq!(
        hits.load(std::sync::atomic::Ordering::SeqCst),
        1,
        "concurrent downloads for the same picture ID must deduplicate to 1 HTTP request"
    );
    server.abort();
}

#[test]
fn repair_f13_downloaded_picture_dimension_limits() {
    // Full picture > 1600 px (e.g. 1601x32 PNG) must be rejected even if < 1 MiB.
    let too_wide_png = make_solid_png(1601, 32, [10, 20, 30, 255]);
    let too_wide_id = format!("custom-{}", sha256_hex(&too_wide_png));
    assert!(
        market_pictures::verify_full_picture_bytes(&too_wide_id, Some("png"), &too_wide_png).is_err(),
        "full PNG wider than 1600 px must be rejected"
    );

    // Full picture < 16 px (e.g. 15x32 PNG) must be rejected.
    let too_small_png = make_solid_png(15, 32, [10, 20, 30, 255]);
    let too_small_id = format!("custom-{}", sha256_hex(&too_small_png));
    assert!(
        market_pictures::verify_full_picture_bytes(&too_small_id, Some("png"), &too_small_png).is_err(),
        "full PNG narrower than 16 px must be rejected"
    );

    // Preview JPEG > 480 px (e.g. 481x64 JPEG) must be rejected even if < 256 KiB.
    let big_preview = encode_test_jpeg(&image::RgbImage::from_pixel(481, 64, image::Rgb([10, 20, 30])), 72);
    assert!(
        market_pictures::verify_preview_picture_bytes("jpg", &big_preview).is_err(),
        "preview JPEG wider than 480 px must be rejected"
    );
}

fn make_png_chunk(ctype: &[u8; 4], data: &[u8]) -> Vec<u8> {
    let mut chunk = Vec::with_capacity(12 + data.len());
    chunk.extend_from_slice(&(data.len() as u32).to_be_bytes());
    chunk.extend_from_slice(ctype);
    chunk.extend_from_slice(data);
    let mut hasher = crc32fast::Hasher::new();
    hasher.update(ctype);
    hasher.update(data);
    chunk.extend_from_slice(&hasher.finalize().to_be_bytes());
    chunk
}

fn png_chunk_types(bytes: &[u8]) -> Vec<[u8; 4]> {
    let mut out = Vec::new();
    let mut pos = 8usize;
    while pos + 12 <= bytes.len() {
        let len = u32::from_be_bytes(bytes[pos..pos + 4].try_into().unwrap()) as usize;
        let ctype: [u8; 4] = bytes[pos + 4..pos + 8].try_into().unwrap();
        out.push(ctype);
        pos += 12 + len;
    }
    out
}

#[test]
fn contract_update_png_chunk_whitelist_strips_mac_screenshot_chunks_losslessly_keeping_transparency() {
    // Transparent RGBA PNG (like a Mac screenshot carrying iCCP, eXIf(1), iTXt, pHYs, tIME + allowed sRGB/gAMA).
    let base_png = make_solid_png(64, 48, [40, 120, 200, 128]);
    let mut mac_png = Vec::new();
    mac_png.extend_from_slice(&base_png[..33]); // signature + IHDR
    mac_png.extend_from_slice(&make_png_chunk(b"sRGB", &[0]));
    mac_png.extend_from_slice(&make_png_chunk(b"gAMA", &45455u32.to_be_bytes()));
    mac_png.extend_from_slice(&make_png_chunk(b"iCCP", b"Display P3\0\0fake-icc"));
    mac_png.extend_from_slice(&make_png_chunk(b"eXIf", &exif_tiff_orientation_le(1)));
    mac_png.extend_from_slice(&make_png_chunk(b"iTXt", b"Comment\0\0\0\0\0screenshot"));
    mac_png.extend_from_slice(&make_png_chunk(b"pHYs", &[0, 0, 0x16, 0x25, 0, 0, 0x16, 0x25, 1]));
    mac_png.extend_from_slice(&make_png_chunk(b"tIME", &[0x07, 0xEB, 1, 2, 6, 0, 0]));
    mac_png.extend_from_slice(&base_png[33..]); // IDAT + IEND

    let prepared = prepare_picture_for_upload("png", &mac_png, [255, 255, 255]).unwrap();
    assert_eq!(prepared.content_type, "image/png");
    assert_eq!(prepared.id, format!("custom-{}", sha256_hex(&prepared.bytes)));
    assert_ne!(prepared.bytes, mac_png, "disallowed chunks must be stripped");

    let chunks = png_chunk_types(&prepared.bytes);
    for ctype in &chunks {
        assert!(
            matches!(
                ctype,
                b"IHDR" | b"PLTE" | b"tRNS" | b"sRGB" | b"gAMA" | b"cHRM" | b"IDAT" | b"IEND"
            ),
            "unexpected PNG chunk left after stripping: {:?}",
            std::str::from_utf8(ctype)
        );
    }
    assert!(chunks.contains(b"sRGB"));
    assert!(chunks.contains(b"gAMA"));

    // Transparency must remain intact (not flattened to JPEG).
    let decoded = image::load_from_memory(&prepared.bytes).unwrap().to_rgba8();
    assert_eq!(decoded.dimensions(), (64, 48));
    assert_eq!(decoded.get_pixel(0, 0)[3], 128);
}

#[tokio::test]
async fn contract_update_png_preview_accepted_and_format_mismatch_rejected() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());

    let preview_png = make_solid_png(120, 80, [40, 120, 200, 128]);
    let preview_jpg = encode_test_jpeg(&image::RgbImage::from_pixel(120, 80, image::Rgb([40, 120, 200])), 72);
    let big_preview_png = make_solid_png(481, 64, [40, 120, 200, 128]);

    // Real format must match URL ending; > 480 px PNG preview rejected.
    assert!(market_pictures::verify_preview_picture_bytes("png", &preview_png).is_ok());
    assert!(market_pictures::verify_preview_picture_bytes("jpg", &preview_png).is_err());
    assert!(market_pictures::verify_preview_picture_bytes("png", &preview_jpg).is_err());
    assert!(market_pictures::verify_preview_picture_bytes("png", &big_preview_png).is_err());

    let pic_id = format!("custom-{}", sha256_hex(&preview_png));
    let p_png = preview_png.clone();
    let p_jpg = preview_jpg.clone();
    let (url, server) = start_fake_server(move |req| match req.path.as_str() {
        "/market/pictures/alpha-480.png" => FakeAction::Response {
            status: "200 OK",
            headers: vec![("Content-Type", "image/png".into())],
            body: p_png.clone(),
        },
        "/market/pictures/mismatch-480.png" => FakeAction::Response {
            status: "200 OK",
            headers: vec![("Content-Type", "image/png".into())],
            body: p_jpg.clone(), // JPEG bytes served under .png URL -> must reject!
        },
        _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
    })
    .await;

    let mut item_ok = sample_item("mk-png-prev", MarketKind::Theme, "{}");
    item_ok.pictures = vec![MarketPicture {
        id: pic_id.clone(),
        url: Some(format!("{url}/market/pictures/alpha.png")),
        preview_url: Some(format!("{url}/market/pictures/alpha-480.png")),
        bytes: preview_png.len() as u64,
        width: 120,
        height: 80,
    }];
    let res = load_pictures_at_with_cdn(&core, &url, &item_ok, false).await.unwrap();
    assert!(res.changed);
    assert!(Path::new(&res.dir).join(format!("{pic_id}.png")).is_file());

    let bad_id = format!("custom-{}", "d".repeat(64));
    let mut item_bad = sample_item("mk-png-mismatch", MarketKind::Theme, "{}");
    item_bad.pictures = vec![MarketPicture {
        id: bad_id.clone(),
        url: Some(format!("{url}/market/pictures/mismatch.png")),
        preview_url: Some(format!("{url}/market/pictures/mismatch-480.png")),
        bytes: preview_jpg.len() as u64,
        width: 120,
        height: 80,
    }];
    let bad_res = load_pictures_at_with_cdn(&core, &url, &item_bad, false).await.unwrap();
    assert!(!bad_res.changed, "format mismatch preview must fail verification without writing");
    assert!(!Path::new(&bad_res.dir).join(format!("{bad_id}.png")).exists());
    server.abort();
}

#[test]
fn contract_update_jpeg_com_and_app_metadata_segments_never_pass_through() {
    let base_jpg = encode_test_jpeg(&image::RgbImage::from_pixel(32, 32, image::Rgb([80, 120, 160])), 85);

    // Inject COM (0xFE) after SOI.
    let mut with_com = Vec::new();
    with_com.extend_from_slice(&base_jpg[..2]);
    with_com.extend_from_slice(&[0xFF, 0xFE, 0x00, 0x07, b'h', b'e', b'l', b'l', b'o']);
    with_com.extend_from_slice(&base_jpg[2..]);
    let prep_com = prepare_picture_for_upload("jpg", &with_com, [255, 255, 255]).unwrap();
    assert_ne!(prep_com.bytes, with_com, "JPEG with COM must be re-encoded");
    assert!(market_pictures::inspect_jpeg_strict(&prep_com.bytes, true).is_some());

    // Inject APP2 ICC_PROFILE (0xE2) after SOI.
    let mut with_icc = Vec::new();
    with_icc.extend_from_slice(&base_jpg[..2]);
    with_icc.extend_from_slice(&[0xFF, 0xE2, 0x00, 0x06, b'I', b'C', b'C', 0]);
    with_icc.extend_from_slice(&base_jpg[2..]);
    let prep_icc = prepare_picture_for_upload("jpg", &with_icc, [255, 255, 255]).unwrap();
    assert_ne!(prep_icc.bytes, with_icc, "JPEG with APP2 ICC must be re-encoded");
    assert!(market_pictures::inspect_jpeg_strict(&prep_icc.bytes, true).is_some());
}

#[tokio::test]
async fn repair_f10_install_theme_with_pictures_notifies_mobile_reload_stamp() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let paths = test_paths(dir.path());

    let png = make_solid_png(32, 32, [10, 120, 200, 255]);
    let pic_id = format!("custom-{}", sha256_hex(&png));
    let theme_with_pic = json!({
        "version": 3,
        "meta": { "id": "my.mobstamp", "name": "Mobile Stamp" },
        "light": { "pc": { "panel": { "background": "#FFFFFF", "backgroundImage": pic_id } } }
    })
    .to_string();
    let plain_theme = json!({
        "version": 3,
        "meta": { "id": "my.plainstamp", "name": "Plain Stamp" },
        "light": { "pc": { "panel": { "background": "#FFFFFF" } } }
    })
    .to_string();

    let t1 = theme_with_pic.clone();
    let t2 = plain_theme.clone();
    let p_bytes = png.clone();
    let (url, server) = start_fake_server(move |req| match req.path.as_str() {
        "/market/themes/mk-pic.json" => FakeAction::text("200 OK", t1.clone()),
        "/market/themes/mk-plain.json" => FakeAction::text("200 OK", t2.clone()),
        "/market/pictures/p.png" => FakeAction::Response {
            status: "200 OK",
            headers: vec![("Content-Type", "image/png".into())],
            body: p_bytes.clone(),
        },
        _ => FakeAction::json("404 Not Found", json!({ "error": "not found" })),
    })
    .await;

    let mut pic_item = with_cdn_url(sample_item("mk-pic", MarketKind::Theme, &theme_with_pic), &url);
    pic_item.pictures = vec![MarketPicture {
        id: pic_id.clone(),
        url: Some(format!("{url}/market/pictures/p.png")),
        preview_url: None,
        bytes: png.len() as u64,
        width: 32,
        height: 32,
    }];
    let notified = Arc::new(StdMutex::new(Vec::<PathBuf>::new()));
    let n1 = notified.clone();
    install_at_with_notifier(&core, &url, &paths, &pic_item, |p| {
        n1.lock().unwrap().push(p.to_path_buf());
    })
    .await
    .unwrap();
    assert_eq!(
        *notified.lock().unwrap(),
        vec![paths.theme_path.clone()],
        "installing a theme with pictures must trigger mobile reload notification"
    );

    let plain_item = with_cdn_url(sample_item("mk-plain", MarketKind::Theme, &plain_theme), &url);
    notified.lock().unwrap().clear();
    let n2 = notified.clone();
    install_at_with_notifier(&core, &url, &paths, &plain_item, |p| {
        n2.lock().unwrap().push(p.to_path_buf());
    })
    .await
    .unwrap();
    assert!(
        notified.lock().unwrap().is_empty(),
        "installing a plain theme without pictures need not trigger picture reload stamp"
    );
    server.abort();
}

#[test]
fn repair2_f07_jpeg_tem_and_sos_component_order_are_not_panel_baseline() {
    let base_jpg = encode_test_jpeg(
        &image::RgbImage::from_pixel(32, 32, image::Rgb([40, 120, 200])),
        85,
    );
    let (_, _, base_ok) = market_pictures::inspect_jpeg_strict(&base_jpg, true).unwrap();
    assert!(base_ok, "baseline test JPEG must initially be panel_ok");

    // 1. Inject TEM (0xFF 0x01) right after SOI: contract forbids TEM, so panel_ok must be false.
    let mut with_tem = Vec::with_capacity(base_jpg.len() + 2);
    with_tem.extend_from_slice(&base_jpg[..2]);
    with_tem.extend_from_slice(&[0xFF, 0x01]);
    with_tem.extend_from_slice(&base_jpg[2..]);
    let (_, _, tem_ok) = market_pictures::inspect_jpeg_strict(&with_tem, true).unwrap();
    assert!(
        !tem_ok,
        "JPEG containing TEM (0xFF 0x01) must set panel_ok = false"
    );
    if let Ok(prep_tem) = prepare_picture_for_upload("jpg", &with_tem, [255, 255, 255]) {
        assert_ne!(
            prep_tem.bytes, with_tem,
            "JPEG containing TEM must never be passed through"
        );
    }

    // 2. Permute SOS component selectors from [1, 2, 3] to [1, 3, 2] while SOF0 stays [1, 2, 3].
    let mut reordered_sos = base_jpg.clone();
    let mut pos = 2usize;
    let mut patched = false;
    while pos + 4 <= reordered_sos.len() {
        assert_eq!(reordered_sos[pos], 0xFF);
        while pos < reordered_sos.len() && reordered_sos[pos] == 0xFF {
            pos += 1;
        }
        let marker = reordered_sos[pos];
        pos += 1;
        if marker == 0xD9 {
            break;
        }
        let seg_len = u16::from_be_bytes([reordered_sos[pos], reordered_sos[pos + 1]]) as usize;
        if marker == 0xDA {
            // SOS payload: Ns (1 byte), then (Cs_i, TdTa_i) pairs.
            assert_eq!(reordered_sos[pos + 2], 3);
            assert_eq!(reordered_sos[pos + 3], 1);
            assert_eq!(reordered_sos[pos + 5], 2);
            assert_eq!(reordered_sos[pos + 7], 3);
            reordered_sos[pos + 5] = 3;
            reordered_sos[pos + 7] = 2;
            patched = true;
            break;
        }
        pos += seg_len;
    }
    assert!(patched, "must locate SOS segment in baseline JPEG");
    let (_, _, reordered_ok) = market_pictures::inspect_jpeg_strict(&reordered_sos, true).unwrap();
    assert!(
        !reordered_ok,
        "JPEG whose SOS component order [1,3,2] differs from SOF0 [1,2,3] must set panel_ok = false"
    );
}
