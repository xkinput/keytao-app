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
            MarketKind::Keyboard => 2,
        },
        content_hash: sha256_hex(content.as_bytes()),
        content_bytes: content.len() as u64,
        published_at: "2026-12-28T00:00:00Z".into(),
        status: Some(MarketItemStatus::Published),
        note: None,
    }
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
    let recipe_id = "custom-f80ae9090305f6bd85369eb7bc27d3043777686b797c73c12c6bc2bad96c913d";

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
            status: Some(MarketItemStatus::Published),
            note: None,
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

    // Theme 2: built-in and recipe pictures MUST stay intact.
    let bundled = json!({
        "version": 3,
        "meta": { "id": "my.bundled", "name": "Bundled" },
        "light": {
            "pc": { "panel": { "backgroundImage": "ink-mist" } },
            "mobile": { "keyboard": { "backgroundImage": recipe_id } }
        },
        "dark": {
            "pc": { "panel": { "backgroundImage": "tidal-blue" } },
            "mobile": { "keyboard": { "backgroundImage": "dune-light" } }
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
    assert_eq!(sent_bundled.pointer("/light/pc/panel/backgroundImage"), Some(&json!("ink-mist")));
    assert_eq!(sent_bundled.pointer("/light/mobile/keyboard/backgroundImage"), Some(&json!(recipe_id)));
    assert_eq!(sent_bundled.pointer("/dark/pc/panel/backgroundImage"), Some(&json!("tidal-blue")));
    assert_eq!(sent_bundled.pointer("/dark/mobile/keyboard/backgroundImage"), Some(&json!("dune-light")));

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
            status: Some(MarketItemStatus::Published),
            note: None,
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
    let offline_loaded = load_at(&core, &dead_url, &paths, &item).await.unwrap();
    match offline_loaded {
        MarketLoadedItem::Theme(t) => assert!(t.from_cache),
        _ => panic!("expected theme"),
    }
    let installed = install_at(&core, &dead_url, &paths, &item).await.unwrap();
    assert_eq!(installed.local_id, "my.cached");

    // Uncached item fails with Offline.
    let uncached = sample_item("item-miss", MarketKind::Theme, &sample_theme_json("my.miss", "Miss", "#111111"));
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

    let page = list_at(&core, &url, MarketKind::Theme, Some("test"), None).await.unwrap();
    assert_eq!(page.items.len(), 1);
    assert_eq!(page.items[0].id, "id-good");
    assert_eq!(page.next_cursor.as_deref(), Some("cursor-2"));

    unblock_author(&core, "author-bad").unwrap();
    let page2 = list_at(&core, &url, MarketKind::Theme, Some("test"), None).await.unwrap();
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
            ("GET", "/api/market/mine") => {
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
    let updated = update_at(&core, &url, "mk-ops", Some("New Name"), Some("New Desc"))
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

    let rej_err = update_at(&core, &url, "rejected-id", Some("Bad"), None)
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
        "pc": { "panel": { "backgroundImage": "ink-mist" } },
        "dark": { "pc": { "panel": { "backgroundImage": "" } } }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &keep_override, false).unwrap();
    let (json_text, _, removed) = prepare_share_content_in(&paths, MarketKind::Theme, "my.keepdark").unwrap();
    assert!(!removed);
    let parsed: Value = serde_json::from_str(&json_text).unwrap();
    assert_eq!(parsed.pointer("/pc/panel/backgroundImage"), Some(&json!("ink-mist")));
    assert_eq!(parsed.pointer("/dark/pc/panel/backgroundImage"), Some(&json!("")));

    // Root bundled + light own picture -> light becomes "" (no picture), dark keeps root bundled.
    let override_own = json!({
        "version": 3,
        "meta": { "id": "my.rootbundled", "name": "Root Bundled" },
        "pc": { "panel": { "backgroundImage": "tidal-blue" } },
        "light": { "pc": { "panel": { "backgroundImage": own } } }
    })
    .to_string();
    theme_store::import_theme(&paths.theme_path, &override_own, false).unwrap();
    let (json_text, _, removed) = prepare_share_content_in(&paths, MarketKind::Theme, "my.rootbundled").unwrap();
    assert!(removed);
    let parsed: Value = serde_json::from_str(&json_text).unwrap();
    assert_eq!(parsed.pointer("/pc/panel/backgroundImage"), Some(&json!("tidal-blue")));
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

    let content = sample_theme_json("my.hidden", "Hidden", "#224466");
    let mut item = sample_item("item-hidden", MarketKind::Theme, &content);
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

    // 2. Signed-in owner loads HIDDEN item with bearer header.
    core.update_state(|state| {
        state.auth_token = Some("valid-owner-token".into());
        state.user = Some(json!({"id": 7}));
    })
    .unwrap();
    let body = content.clone();
    let (url, server) = start_fake_server(move |req| {
        if req.headers.get("authorization").map(String::as_str) == Some("Bearer valid-owner-token") {
            FakeAction::text("200 OK", body.clone())
        } else {
            FakeAction::json("404 Not Found", json!({ "error": "不存在", "code": "not_found" }))
        }
    })
    .await;
    let loaded = load_at(&core, &url, &paths, &item).await.unwrap();
    assert!(matches!(loaded, MarketLoadedItem::Theme(_)));
    server.abort();
}
