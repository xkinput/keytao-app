//! Turned-round reviewer proofs and regression tests for keytao-app-core
//! (M1, M3b, M3c, M4a, M4b, M5b, M6, Small 2, privacy, consent).

use crate::{
    AppEnv, Core, CoreEvent, EventSink, Platform,
    cloud_items::{
        CloudConsent, CloudItemKind, cloud_consent, list_cloud_items_at, set_cloud_item_synced_at,
        sync_cloud_items_at,
    },
    ime_host::ImeHost,
    input_memory::{
        CONSENT_ASK, MEMORY_STATE_FILE, answer_cloud_consent, clear_input_memory_at,
        get_input_memory_state, set_input_memory_enabled, sync_input_memory_at,
    },
    packages::restore_uninstalled_runtime,
    scheme_sync,
};
use keytao_core::input_habits::{HABITS_FILE, HabitStore, unix_now_secs};
use keytao_theme::theme_store;
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::{SystemTime, UNIX_EPOCH},
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::Notify;

struct NullSink;
impl EventSink for NullSink {
    fn emit(&self, _event: CoreEvent) {}
}

#[derive(Clone)]
struct ReviewHost {
    root: PathBuf,
}
impl ReviewHost {
    fn new(root: &Path) -> Self {
        Self {
            root: root.to_path_buf(),
        }
    }
}
impl ImeHost for ReviewHost {
    fn user_root(&self) -> Result<PathBuf, String> {
        Ok(self.root.clone())
    }
    fn input_habits_dir(&self) -> Result<PathBuf, String> {
        Ok(self.root.clone())
    }
    fn write_reload_stamp(&self, root: &Path) -> Result<Option<PathBuf>, String> {
        keytao_core::ReloadStamp::write(root).map(Some)
    }
    #[cfg(target_os = "windows")]
    fn publish_english_settings(&self, _: bool) -> Result<(), String> {
        Ok(())
    }
    #[cfg(target_os = "windows")]
    fn publish_schema_switches(&self) -> Result<(), String> {
        Ok(())
    }
    #[cfg(target_os = "android")]
    fn deploy_ime_data(&self) -> Result<serde_json::Value, String> {
        unreachable!()
    }
    #[cfg(target_os = "linux")]
    fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
        unreachable!()
    }
    #[cfg(target_os = "linux")]
    fn suspend_for_deploy(&self, _: String, _: String) -> keytao_core::ImeRuntime {
        unreachable!()
    }
    #[cfg(target_os = "linux")]
    fn resume_after_deploy(&self) -> Result<(), String> {
        Ok(())
    }
}

struct TmpDir(PathBuf);
impl TmpDir {
    fn new(label: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let p = std::env::temp_dir().join(format!(
            "keytao-final-app-{label}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&p).unwrap();
        Self(p)
    }
    fn path(&self) -> &Path {
        &self.0
    }
}
impl Drop for TmpDir {
    fn drop(&mut self) {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fn chmod_tree(p: &Path) {
                let _ = fs::set_permissions(p, fs::Permissions::from_mode(0o700));
                if let Ok(rd) = fs::read_dir(p) {
                    for e in rd.flatten() {
                        if e.file_type().is_ok_and(|t| t.is_dir()) {
                            chmod_tree(&e.path());
                        }
                    }
                }
            }
            chmod_tree(&self.0);
        }
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn make_core(dir: &Path) -> Arc<Core> {
    let data = dir.join("data");
    let cache = dir.join("cache");
    let res = dir.join("res");
    fs::create_dir_all(&data).unwrap();
    fs::create_dir_all(&cache).unwrap();
    fs::create_dir_all(&res).unwrap();
    Core::new(
        AppEnv {
            data_dir: data,
            cache_dir: cache,
            resource_dir: res,
            app_version: "4.0.0-alpha.6".into(),
            platform: Platform::MacOs,
        },
        Arc::new(NullSink),
    )
    .unwrap()
}

fn sign_in(core: &Core, id: i64, follow_sync: bool) {
    core.update_state(|s| {
        s.auth_token = Some(format!("tok-{id}"));
        s.user = Some(serde_json::json!({ "id": id, "username": format!("user{id}") }));
        s.follow_account_sync = follow_sync;
    })
    .unwrap();
}

fn seed_habit(root: &Path, a: &str, b: &str) {
    let mut store = HabitStore::new();
    store.load_from_disk(root, unix_now_secs());
    store.learn_pair(None, a, b, unix_now_secs());
    store.flush_to_disk(root, unix_now_secs());
}

fn seed_own_theme(theme_path: &Path, id: &str, name: &str) {
    fs::create_dir_all(theme_path.parent().unwrap()).unwrap();
    let doc = serde_json::json!({
        "version": 3,
        "meta": { "id": id, "name": name, "appearance": "both" },
        "common": { "accentColor": "#2F6BEB" }
    });
    theme_store::save_cloud_theme(theme_path, id, &doc.to_string()).unwrap();
}

async fn read_http_req(stream: &mut tokio::net::TcpStream) -> (String, String, Vec<u8>) {
    let mut buf = Vec::new();
    let mut tmp = [0u8; 4096];
    let header_end;
    loop {
        let n = stream.read(&mut tmp).await.unwrap();
        if n == 0 {
            return (String::new(), String::new(), Vec::new());
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
    }
    let header_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
    let first = header_str.lines().next().unwrap_or("");
    let mut parts = first.split_whitespace();
    let method = parts.next().unwrap_or("").to_owned();
    let path = parts.next().unwrap_or("").to_owned();
    let content_len: usize = header_str
        .lines()
        .find_map(|l| {
            let (k, v) = l.split_once(':')?;
            k.eq_ignore_ascii_case("content-length")
                .then(|| v.trim().parse().ok())
                .flatten()
        })
        .unwrap_or(0);
    let mut body = buf[header_end..].to_vec();
    while body.len() < content_len {
        let n = stream.read(&mut tmp).await.unwrap();
        if n == 0 {
            break;
        }
        body.extend_from_slice(&tmp[..n]);
    }
    body.truncate(content_len);
    (method, path, body)
}

async fn write_http_resp(
    stream: &mut tokio::net::TcpStream,
    status: u16,
    content_type: &str,
    extra_headers: &[(&str, String)],
    body: &[u8],
) {
    let mut head = format!(
        "HTTP/1.1 {status} OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (k, v) in extra_headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    let _ = stream.write_all(head.as_bytes()).await;
    let _ = stream.write_all(body).await;
    let _ = stream.shutdown().await;
}

/// M1 (Rust part): Rows carrying a different `kind` field (e.g. `"kind": "scheme"`)
/// are refused: never downloaded and never shown in theme/keyboard lists, while rows
/// without `kind` (live server a8af2f3) continue to work.
#[tokio::test]
async fn m1_mismatched_kind_rows_are_refused() {
    let tmp = TmpDir::new("m1");
    let root = tmp.path().join("root");
    let theme_path = root.join("theme.yaml");
    let kb_path = root.join("keyboard.yaml");
    fs::create_dir_all(&root).unwrap();

    let scheme_bytes = b"PK\x03\x04fake-rime-scheme-package-archive-bytes".to_vec();
    let scheme_sha = format!("{:x}", Sha256::digest(&scheme_bytes));
    let scheme_len = scheme_bytes.len();

    let downloaded_scheme = Arc::new(AtomicUsize::new(0));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());

    let dl_cl = downloaded_scheme.clone();
    let sha_cl = scheme_sha.clone();
    let bytes_cl = scheme_bytes.clone();
    let base_cl = base_url.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            if method == "GET" && path.starts_with("/api/user/scheme-packages?") {
                let body = serde_json::json!({
                    "packages": [{
                        "id": "42",
                        "kind": "scheme",
                        "schemeKey": "keytao",
                        "name": "键道6",
                        "size": scheme_len,
                        "sha256": sha_cl,
                        "createAt": "2026-12-30T10:00:00Z"
                    }]
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], body.as_bytes()).await;
            } else if method == "GET" && path == "/api/user/scheme-packages/42" {
                dl_cl.fetch_add(1, Ordering::SeqCst);
                let loc = format!("{base_cl}/blob/42");
                write_http_resp(&mut s, 302, "text/plain", &[("Location", loc)], b"").await;
            } else if method == "GET" && path == "/blob/42" {
                write_http_resp(&mut s, 200, "application/octet-stream", &[], &bytes_cl).await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"not found").await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 100, true);
    let _ = sync_cloud_items_at(
        &core,
        &theme_path,
        &kb_path,
        &base_url,
        true,
        1_700_000_000_000,
    )
    .await
    .unwrap();
    let themes_view = list_cloud_items_at(
        &core,
        &theme_path,
        &kb_path,
        &base_url,
        CloudItemKind::Theme,
    )
    .await
    .unwrap();
    srv.abort();

    assert_eq!(
        downloaded_scheme.load(Ordering::SeqCst),
        0,
        "row with kind=scheme must never be downloaded as theme/keyboard"
    );
    assert!(
        themes_view.iter().all(|i| i.key != "keytao"),
        "row with kind=scheme must never appear in theme list"
    );
}

/// M4a (turned-round Proof 2.2): Upgrading with `follow_account_sync == false` does NOT
/// ask consent immediately; switching it ON later asks once; `sync_cloud_items(force = true)`
/// stops when `follow_account_sync == false`, while explicit single-item actions keep working.
#[tokio::test]
async fn m4a_upgrade_follow_off_and_force_sync_respects_follow_off() {
    let tmp = TmpDir::new("m4a");
    let root = tmp.path().join("root");
    let theme_path = root.join("theme.yaml");
    let kb_path = root.join("keyboard.yaml");
    fs::create_dir_all(&root).unwrap();
    seed_own_theme(&theme_path, "my.local-1111111111", "私密主题");

    // Pre-create an alpha.5 state file (signed-in user, follow_account_sync = false).
    {
        let old_core = make_core(tmp.path());
        sign_in(&old_core, 7, false);
        let _ = fs::remove_file(old_core.env().data_dir.join(MEMORY_STATE_FILE));
    }

    let core = make_core(tmp.path());
    assert_ne!(
        cloud_consent(&core),
        CloudConsent::Ask,
        "upgrade with follow_account_sync=false must NOT ask consent"
    );
    assert_ne!(cloud_consent(&core), CloudConsent::Yes);

    // Turning follow_account_sync ON later asks once!
    scheme_sync::set_preferences(&core, Some(true), None, None, None).unwrap();
    assert_eq!(
        cloud_consent(&core),
        CloudConsent::Ask,
        "switching follow_account_sync on later must ask once"
    );

    // User agrees, then turns follow_account_sync OFF again.
    answer_cloud_consent(&core, ReviewHost::new(&root), true)
        .await
        .unwrap();
    scheme_sync::set_preferences(&core, Some(false), None, None, None).unwrap();
    assert!(!core.state().follow_account_sync);
    assert_eq!(cloud_consent(&core), CloudConsent::Yes);

    let hits = Arc::new(AtomicUsize::new(0));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let hits_cl = hits.clone();
    let base_cl = base_url.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            hits_cl.fetch_add(1, Ordering::SeqCst);
            if method == "GET" && path.starts_with("/api/user/scheme-packages") {
                write_http_resp(&mut s, 200, "application/json", &[], b"{\"packages\":[]}").await;
            } else if method == "POST" && path == "/api/user/scheme-packages" {
                let r =
                    serde_json::json!({"id":"1","uploadUrl":format!("{base_cl}/u/1"),"headers":{}})
                        .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], r.as_bytes()).await;
            } else if method == "PUT" {
                write_http_resp(&mut s, 200, "text/plain", &[], b"").await;
            } else if method == "POST" && path.ends_with("/complete") {
                write_http_resp(
                    &mut s,
                    200,
                    "application/json",
                    &[],
                    b"{\"id\":\"1\",\"createAt\":\"2026-12-31T00:00:00Z\"}",
                )
                .await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });

    // sync_cloud_items(force = true) MUST stop with 0 requests while follow_account_sync == false.
    let _ = sync_cloud_items_at(
        &core,
        &theme_path,
        &kb_path,
        &base_url,
        true,
        1_700_000_000_000,
    )
    .await
    .unwrap();
    assert_eq!(
        hits.load(Ordering::SeqCst),
        0,
        "sync_cloud_items(force=true) must NOT send requests when follow_account_sync is false"
    );

    // Explicit single-item action MUST still work while follow_account_sync == false!
    let item = set_cloud_item_synced_at(
        &core,
        &theme_path,
        &kb_path,
        &base_url,
        CloudItemKind::Theme,
        "my.local-1111111111",
        true,
    )
    .await
    .unwrap();
    srv.abort();
    assert!(item.synced && item.cloud);
    assert!(hits.load(Ordering::SeqCst) > 0);
}

/// M4b (turned-round Proof 2.3): Answering `no` or switching `follow_account_sync` off
/// while `sync_input_memory` or `sync_cloud_items` is in flight stops before upload/write.
#[tokio::test]
async fn m4b_consent_no_and_follow_off_stop_inflight_sync() {
    let tmp = TmpDir::new("m4b");
    let root = tmp.path().join("root");
    let theme_path = root.join("theme.yaml");
    let kb_path = root.join("keyboard.yaml");
    fs::create_dir_all(&root).unwrap();
    seed_habit(&root, "今天", "开会");
    seed_own_theme(&theme_path, "my.race-1234567890", "竞态主题");

    let core = make_core(tmp.path());
    sign_in(&core, 200, true);
    let host = ReviewHost::new(&root);

    let reached_get = Arc::new(Notify::new());
    let release_get = Arc::new(Notify::new());
    let put_count = Arc::new(AtomicUsize::new(0));
    let theme_upload_count = Arc::new(AtomicUsize::new(0));

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let rg = reached_get.clone();
    let rel = release_get.clone();
    let pc = put_count.clone();
    let tu = theme_upload_count.clone();
    let base_cl = base_url.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                rg.notify_one();
                rel.notified().await;
                write_http_resp(
                    &mut s,
                    200,
                    "application/json",
                    &[],
                    b"{\"revision\":0,\"count\":0,\"bytes\":0,\"updatedAt\":null,\"clearedAt\":null,\"limit\":2000,\"allowed\":2000}",
                )
                .await;
            } else if method == "PUT" && path == "/api/user/input-memory/content" {
                pc.fetch_add(1, Ordering::SeqCst);
                write_http_resp(
                    &mut s,
                    200,
                    "application/json",
                    &[],
                    b"{\"revision\":1,\"count\":1,\"bytes\":30,\"updatedAt\":\"2026-12-31T00:00:00Z\",\"clearedAt\":null,\"limit\":2000,\"allowed\":2000}",
                )
                .await;
            } else if method == "GET" && path.starts_with("/api/user/scheme-packages?kind=theme") {
                rg.notify_one();
                rel.notified().await;
                write_http_resp(&mut s, 200, "application/json", &[], b"{\"packages\":[]}").await;
            } else if method == "GET" && path.starts_with("/api/user/scheme-packages") {
                write_http_resp(&mut s, 200, "application/json", &[], b"{\"packages\":[]}").await;
            } else if method == "POST" && path == "/api/user/scheme-packages" {
                tu.fetch_add(1, Ordering::SeqCst);
                let r = serde_json::json!({"id":"11","uploadUrl":format!("{base_cl}/u/11"),"headers":{}}).to_string();
                write_http_resp(&mut s, 200, "application/json", &[], r.as_bytes()).await;
            } else if method == "PUT" {
                write_http_resp(&mut s, 200, "text/plain", &[], b"").await;
            } else if method == "POST" && path.ends_with("/complete") {
                write_http_resp(
                    &mut s,
                    200,
                    "application/json",
                    &[],
                    b"{\"id\":\"11\",\"createAt\":\"2026-12-31T00:00:00Z\"}",
                )
                .await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });

    // Test A: input_memory stopped by answer_cloud_consent(false)
    let c1 = core.clone();
    let h1 = host.clone();
    let u1 = base_url.clone();
    let task_mem =
        tokio::spawn(async move { sync_input_memory_at(&c1, h1, true, &u1, 20_000, false).await });
    reached_get.notified().await;
    answer_cloud_consent(&core, host.clone(), false)
        .await
        .unwrap();
    release_get.notify_one();
    let _ = task_mem.await.unwrap();
    assert_eq!(
        put_count.load(Ordering::SeqCst),
        0,
        "input_memory must NOT PUT after answer_cloud_consent(false)"
    );

    // Test B: cloud_items stopped by follow_account_sync=false & consent=no mid-sync
    answer_cloud_consent(&core, host.clone(), true)
        .await
        .unwrap();
    let c2 = core.clone();
    let tp2 = theme_path.clone();
    let kp2 = kb_path.clone();
    let u2 = base_url.clone();
    let task_items = tokio::spawn(async move {
        sync_cloud_items_at(&c2, &tp2, &kp2, &u2, false, 1_700_000_000_000).await
    });
    reached_get.notified().await;
    let _ = scheme_sync::set_preferences(&core, Some(false), None, None, None);
    answer_cloud_consent(&core, host.clone(), false)
        .await
        .unwrap();
    release_get.notify_one();
    let _ = task_items.await.unwrap();
    srv.abort();

    assert_eq!(
        theme_upload_count.load(Ordering::SeqCst),
        0,
        "cloud_items must NOT upload after consent=no / follow=false mid-sync"
    );
}

/// M3b + M3c (turned-round Proof 2.4): Clearing while 输入记忆词条 or 跟随账号同步 is off
/// deletes cloud copy (and offline wish is kept and flushed later even while off);
/// clearing wipes `*.userdb` inside `migrations/uninstalled/` and `migrations/repair-*`.
#[tokio::test]
async fn m3b_and_m3c_clear_while_off_and_offline_and_migration_backups() {
    let tmp = TmpDir::new("m3bc");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    seed_habit(&root, "早上", "咖啡");

    let cloud_gz = Arc::new(Mutex::new(Option::<Vec<u8>>::None));
    let cloud_rev = Arc::new(AtomicUsize::new(0));
    let cloud_count = Arc::new(AtomicUsize::new(0));
    let delete_calls = Arc::new(AtomicUsize::new(0));
    let fail_network = Arc::new(AtomicBool::new(false));

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let gz_cl = cloud_gz.clone();
    let rev_cl = cloud_rev.clone();
    let cnt_cl = cloud_count.clone();
    let del_cl = delete_calls.clone();
    let fail_cl = fail_network.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, body) = read_http_req(&mut s).await;
            if fail_cl.load(Ordering::SeqCst) {
                write_http_resp(
                    &mut s,
                    503,
                    "application/json",
                    &[],
                    b"{\"error\":\"offline\"}",
                )
                .await;
                continue;
            }
            if method == "GET" && path == "/api/user/input-memory" {
                let r = rev_cl.load(Ordering::SeqCst);
                let c = cnt_cl.load(Ordering::SeqCst);
                let b = gz_cl.lock().unwrap().as_ref().map_or(0, Vec::len);
                let resp = serde_json::json!({"revision":r,"count":c,"bytes":b,"updatedAt":"2026-12-31T00:00:00Z","clearedAt":null,"limit":2000,"allowed":2000}).to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "GET" && path == "/api/user/input-memory/content" {
                let g = gz_cl.lock().unwrap().clone();
                if let Some(bytes) = g {
                    write_http_resp(
                        &mut s,
                        200,
                        "application/gzip",
                        &[(
                            "X-Memory-Revision",
                            rev_cl.load(Ordering::SeqCst).to_string(),
                        )],
                        &bytes,
                    )
                    .await;
                } else {
                    write_http_resp(&mut s, 404, "application/json", &[], b"{}").await;
                }
            } else if method == "PUT" && path == "/api/user/input-memory/content" {
                *gz_cl.lock().unwrap() = Some(body.clone());
                let r = rev_cl.fetch_add(1, Ordering::SeqCst) + 1;
                cnt_cl.store(1, Ordering::SeqCst);
                let resp = serde_json::json!({"revision":r,"count":1,"bytes":body.len(),"updatedAt":"2026-12-31T00:00:00Z","clearedAt":null,"limit":2000,"allowed":2000}).to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "DELETE" && path == "/api/user/input-memory" {
                del_cl.fetch_add(1, Ordering::SeqCst);
                *gz_cl.lock().unwrap() = None;
                cnt_cl.store(0, Ordering::SeqCst);
                let r = rev_cl.fetch_add(1, Ordering::SeqCst) + 1;
                let resp = serde_json::json!({"revision":r,"count":0,"bytes":0,"updatedAt":null,"clearedAt":1_798_000_000_000u64,"limit":2000,"allowed":2000}).to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 300, true);
    let host = ReviewHost::new(&root);

    // 1. Sync "早上 -> 咖啡" to cloud.
    let st1 = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(st1.cloud_count, Some(1));

    // 2. Switch off 输入记忆词条, then clear -> cloud DELETE MUST be sent!
    set_input_memory_enabled(&core, host.clone(), false)
        .await
        .unwrap();
    let st_cleared = clear_input_memory_at(&core, host.clone(), &base_url, false)
        .await
        .unwrap();
    assert_eq!(st_cleared.local_count, Some(0));
    assert_eq!(
        delete_calls.load(Ordering::SeqCst),
        1,
        "clear while 输入记忆词条 is off must delete cloud copy"
    );

    // 3. Re-enable and sync -> word stays cleared!
    set_input_memory_enabled(&core, host.clone(), true)
        .await
        .unwrap();
    let st_after = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(st_after.local_count, Some(0));

    // 4. Offline clear while BOTH switches are off -> wish is kept and flushed later while STILL off!
    seed_habit(&root, "晚上", "散步");
    sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(cloud_count.load(Ordering::SeqCst), 1);
    set_input_memory_enabled(&core, host.clone(), false)
        .await
        .unwrap();
    scheme_sync::set_preferences(&core, Some(false), None, None, None).unwrap();
    fail_network.store(true, Ordering::SeqCst);
    let _ = clear_input_memory_at(&core, host.clone(), &base_url, false)
        .await
        .unwrap();
    assert_eq!(delete_calls.load(Ordering::SeqCst), 1);

    // Network comes back while switches are STILL off -> sync flushes pending_clear DELETE!
    fail_network.store(false, Ordering::SeqCst);
    let _ = sync_input_memory_at(&core, host.clone(), false, &base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(
        delete_calls.load(Ordering::SeqCst),
        2,
        "offline pending clear must be sent later even while switches remain off"
    );
    assert_eq!(cloud_count.load(Ordering::SeqCst), 0);
    srv.abort();

    // Part B (M3c): Uninstalled & repair backup userdbs are wiped, non-userdb files preserved.
    let uninst = root.join("migrations/uninstalled/my_pkg/my_dict.userdb");
    let uninst_keep = root.join("migrations/uninstalled/my_pkg/meta.json");
    let repair = root.join("migrations/repair-my_pkg-123/runtime/my_pkg/my_dict.userdb");
    let repair_keep = root.join("migrations/repair-my_pkg-123/runtime/my_pkg/config.yaml");
    fs::create_dir_all(&uninst).unwrap();
    fs::write(uninst.join("000005.ldb"), b"OLD").unwrap();
    fs::write(&uninst_keep, b"{}").unwrap();
    fs::create_dir_all(&repair).unwrap();
    fs::write(repair.join("000006.ldb"), b"OLD").unwrap();
    fs::write(&repair_keep, b"ok: true").unwrap();

    let _ = clear_input_memory_at(&core, host.clone(), &base_url, true).await;
    let runtime_target = keytao_core::RuntimeDirs::isolated_user_data_dir(&root, "my_pkg").unwrap();
    fs::create_dir_all(&runtime_target).unwrap();
    restore_uninstalled_runtime(&core, &root, "my_pkg").unwrap();
    assert!(
        !runtime_target.join("my_dict.userdb").exists(),
        "cleared learned words must NOT resurrect from migrations/uninstalled"
    );
    assert!(uninst_keep.is_file() || runtime_target.join("meta.json").is_file());
    assert!(
        !repair.exists(),
        "migrations/repair-* userdb must be removed"
    );
    assert!(
        repair_keep.is_file(),
        "non-userdb file in migrations/repair-* must remain"
    );
}

/// M5b (turned-round Proof 2.5): Unchanged sync does 1 GET meta, 0 GET content, 0 PUT,
/// and does NOT rewrite `.keytao-input-habits`; changed local habits still do the full path.
#[tokio::test]
async fn m5b_unchanged_sync_skips_content_and_habits_rewrite() {
    let tmp = TmpDir::new("m5b");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    seed_habit(&root, "下午", "开会");

    let cloud_gz = Arc::new(Mutex::new(Option::<Vec<u8>>::None));
    let get_meta_calls = Arc::new(AtomicUsize::new(0));
    let get_content_calls = Arc::new(AtomicUsize::new(0));
    let put_calls = Arc::new(AtomicUsize::new(0));
    let cloud_rev = Arc::new(AtomicUsize::new(0));
    let limit = Arc::new(AtomicUsize::new(2000));

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let gz_cl = cloud_gz.clone();
    let gm = get_meta_calls.clone();
    let gc = get_content_calls.clone();
    let pc = put_calls.clone();
    let rv = cloud_rev.clone();
    let lm = limit.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                gm.fetch_add(1, Ordering::SeqCst);
                let has = gz_cl.lock().unwrap().as_ref().map_or(0, Vec::len);
                let rev = rv.load(Ordering::SeqCst);
                let lim = lm.load(Ordering::SeqCst);
                let cnt = if rev > 0 { rev } else { 0 };
                let resp = serde_json::json!({"revision":rev,"count":cnt,"bytes":has,"updatedAt":"2026-12-31T00:00:00Z","clearedAt":null,"limit":lim,"allowed":lim}).to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "GET" && path == "/api/user/input-memory/content" {
                gc.fetch_add(1, Ordering::SeqCst);
                let bytes = gz_cl.lock().unwrap().clone().unwrap();
                write_http_resp(
                    &mut s,
                    200,
                    "application/gzip",
                    &[("X-Memory-Revision", rv.load(Ordering::SeqCst).to_string())],
                    &bytes,
                )
                .await;
            } else if method == "PUT" && path == "/api/user/input-memory/content" {
                pc.fetch_add(1, Ordering::SeqCst);
                *gz_cl.lock().unwrap() = Some(body.clone());
                let next_rev = rv.fetch_add(1, Ordering::SeqCst) + 1;
                let lim = lm.load(Ordering::SeqCst);
                let resp = serde_json::json!({"revision":next_rev,"count":next_rev,"bytes":body.len(),"updatedAt":"2026-12-31T00:00:00Z","clearedAt":null,"limit":lim,"allowed":lim}).to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 400, true);
    let host = ReviewHost::new(&root);

    // Sync #1 uploads.
    sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    let hdr_before = fs::read_to_string(root.join(HABITS_FILE))
        .unwrap()
        .lines()
        .next()
        .unwrap()
        .to_owned();
    let gm_before = get_meta_calls.load(Ordering::SeqCst);
    let gc_before = get_content_calls.load(Ordering::SeqCst);

    // Sync #2 with NOTHING changed -> 1 GET meta, 0 GET content, 0 PUT, habits untouched!
    sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    let hdr_after = fs::read_to_string(root.join(HABITS_FILE))
        .unwrap()
        .lines()
        .next()
        .unwrap()
        .to_owned();
    assert_eq!(get_meta_calls.load(Ordering::SeqCst) - gm_before, 1);
    assert_eq!(
        get_content_calls.load(Ordering::SeqCst) - gc_before,
        0,
        "unchanged sync must NOT download /content"
    );
    assert_eq!(
        hdr_before, hdr_after,
        "unchanged sync must NOT rewrite .keytao-input-habits"
    );
    assert_eq!(put_calls.load(Ordering::SeqCst), 1);

    // A higher plan: words which did not fit before must get their chance.
    let gc_before = get_content_calls.load(Ordering::SeqCst);
    limit.store(10_000, Ordering::SeqCst);
    sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(get_content_calls.load(Ordering::SeqCst) - gc_before, 1);

    // Sync after a local habit is added -> MUST do full path and PUT!
    seed_habit(&root, "明天", "出差");
    sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    srv.abort();
    assert_eq!(
        put_calls.load(Ordering::SeqCst),
        2,
        "changed local habits must take the full sync path"
    );
}

/// M6 (turned-round Proof 2.6): 413 error MUST NOT expose any limit number;
/// signed-out reminder MUST NOT appear when `输入记忆词条` is switched OFF.
#[tokio::test]
async fn m6_413_hides_limit_number_and_disabled_hides_reminder() {
    let tmp = TmpDir::new("m6");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();

    {
        let mut store = HabitStore::new();
        let now = unix_now_secs();
        for i in 0..550 {
            store.learn_pair(None, &format!("词{i}"), "后词", now);
        }
        store.flush_to_disk(&root, now);
    }
    let core = make_core(tmp.path());
    let host = ReviewHost::new(&root);

    let st_off = set_input_memory_enabled(&core, host.clone(), false)
        .await
        .unwrap();
    assert!(!st_off.enabled);
    assert_eq!(
        st_off.reminder, None,
        "App reminder must be hidden while 输入记忆词条 is off"
    );

    set_input_memory_enabled(&core, host.clone(), true)
        .await
        .unwrap();
    sign_in(&core, 500, true);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                write_http_resp(
                    &mut s,
                    200,
                    "application/json",
                    &[],
                    b"{\"revision\":0,\"count\":0,\"bytes\":0,\"updatedAt\":null,\"clearedAt\":null,\"limit\":2000,\"allowed\":2000}",
                )
                .await;
            } else if method == "PUT" {
                write_http_resp(
                    &mut s,
                    413,
                    "application/json",
                    &[],
                    b"{\"limit\":2000,\"allowed\":2000,\"count\":2500}",
                )
                .await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });
    let st_413 = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    srv.abort();
    let err = st_413.error.expect("413 should set a generic retry error");
    assert!(
        !err.chars().any(|c| c.is_ascii_digit()),
        "413 error must contain no limit number or status digits, got: {err}"
    );
}

/// Proof 2.7: Privacy canary audit.
#[tokio::test]
async fn privacy_canary_audit() {
    let tmp = TmpDir::new("p27");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let canary_a = "机密测试词甲";
    let canary_b = "机密测试词乙";
    seed_habit(&root, canary_a, canary_b);

    let core = make_core(tmp.path());
    sign_in(&core, 600, true);
    let host = ReviewHost::new(&root);

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                write_http_resp(
                    &mut s,
                    200,
                    "application/json",
                    &[],
                    b"{\"revision\":0,\"count\":0,\"bytes\":0,\"updatedAt\":null,\"clearedAt\":null,\"limit\":2000,\"allowed\":2000}",
                )
                .await;
            } else {
                write_http_resp(
                    &mut s,
                    500,
                    "application/json",
                    &[],
                    b"{\"error\":\"boom\"}",
                )
                .await;
            }
        }
    });
    let st = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    srv.abort();

    let err_str = st.error.unwrap_or_default();
    assert!(!err_str.contains(canary_a) && !err_str.contains(canary_b));

    let state_json =
        fs::read_to_string(core.env().data_dir.join(MEMORY_STATE_FILE)).unwrap_or_default();
    assert!(!state_json.contains(canary_a) && !state_json.contains(canary_b));
}

/// Proof 2.8: Account A -> B -> A consent revocation and damaged state fail-closed.
#[tokio::test]
async fn account_a_b_a_and_damaged_state() {
    let tmp = TmpDir::new("p28");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let core = make_core(tmp.path());
    let host = ReviewHost::new(&root);

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (_m, path, _b) = read_http_req(&mut s).await;
            if path == "/api/user/input-memory" {
                write_http_resp(
                    &mut s,
                    200,
                    "application/json",
                    &[],
                    b"{\"revision\":0,\"count\":0,\"bytes\":0,\"updatedAt\":null,\"clearedAt\":null,\"limit\":2000,\"allowed\":2000}",
                )
                .await;
            } else {
                write_http_resp(&mut s, 200, "application/json", &[], b"{\"packages\":[]}").await;
            }
        }
    });

    sign_in(&core, 1, true);
    assert_eq!(cloud_consent(&core), CloudConsent::Yes);
    sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();

    sign_in(&core, 2, true);
    let st_b = get_input_memory_state(&core, host.clone()).unwrap();
    assert_eq!(st_b.consent, CONSENT_ASK);
    assert!(st_b.other_account);

    answer_cloud_consent(&core, host.clone(), true)
        .await
        .unwrap();
    sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();

    sign_in(&core, 1, true);
    let st_a2 = get_input_memory_state(&core, host.clone()).unwrap();
    assert_eq!(st_a2.consent, CONSENT_ASK);
    assert!(st_a2.other_account);

    fs::write(core.env().data_dir.join(MEMORY_STATE_FILE), b"{corrupt").unwrap();
    let st_dmg = get_input_memory_state(&core, host.clone()).unwrap();
    assert_eq!(st_dmg.consent, CONSENT_ASK);
    assert!(
        core.env()
            .data_dir
            .join("input-memory-state.json.damaged")
            .is_file()
    );
    srv.abort();
}

/// Small 2: Remote clear with newer post-clear cloud words (`meta.count > 0`)
/// updates `cloud_count` / `last_synced_at` immediately while still pulling the
/// post-clear words on the next sync once the IME clears the mailbox marker.
#[tokio::test]
async fn small2_remote_clear_with_new_cloud_words_updates_metadata_and_still_pulls() {
    let tmp = TmpDir::new("small2");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let now = unix_now_secs();
    {
        let mut store = HabitStore::new();
        store.learn_pair(None, "旧词", "删除", now.saturating_sub(60));
        store.flush_to_disk(&root, now);
    }

    let mut post_clear_doc = crate::input_memory::MemoryDocument::default();
    post_clear_doc
        .habits
        .unigrams
        .push(keytao_core::input_habits::HabitUnigram {
            a: "新词".into(),
            b: "保留".into(),
            count: 2,
            last_used: now,
        });
    let (gz, _, _) = post_clear_doc.encode_gzip_bounded(2_000, now).unwrap();

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let gz_cl = gz.clone();
    let cleared_ms = now.saturating_sub(10).saturating_mul(1000);
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                let resp = serde_json::json!({
                    "revision": 5,
                    "count": 1,
                    "bytes": gz_cl.len(),
                    "updatedAt": "2026-12-31T12:00:00Z",
                    "clearedAt": cleared_ms,
                    "limit": 2000,
                    "allowed": 2000
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "GET" && path == "/api/user/input-memory/content" {
                write_http_resp(
                    &mut s,
                    200,
                    "application/gzip",
                    &[("X-Memory-Revision", "5".into())],
                    &gz_cl,
                )
                .await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 700, true);
    let host = ReviewHost::new(&root);

    // Sync #1 with enable_rime_exchange=true sees remote_clear + meta.count=1:
    // writes `clear` marker for IME, updates cloud_count/last_synced_at right away.
    let st1 = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, true)
        .await
        .unwrap();
    assert!(keytao_core::memory_mailbox::clear_exists(&root));
    assert_eq!(st1.cloud_count, Some(1));
    assert_eq!(st1.last_synced_at.as_deref(), Some("2026-12-31T12:00:00Z"));

    // Simulate IME consuming the clear marker; next sync MUST still pull cleanly
    // (must NOT falsely skip via M5b fast path!).
    let token = keytao_core::memory_mailbox::read_clear_token(&root).unwrap();
    keytao_core::memory_mailbox::remove_clear_if_matches(&root, &token);
    let st2 = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, true)
        .await
        .unwrap();
    srv.abort();
    assert_eq!(st2.cloud_count, Some(1));
    assert_eq!(st2.local_count, Some(1));
}

/// Point 10 (App fault 1): A fresh login in this version MUST keep consent = "yes"
/// after restarting Core before the first sync; a real upgrade from alpha.5 still gets "ask".
#[test]
fn point10_fresh_login_keeps_yes_after_restart_before_first_sync() {
    let tmp = TmpDir::new("p10");
    // 1. Fresh install + fresh login in this version (no sync yet), then restart Core.
    {
        let core1 = make_core(tmp.path());
        sign_in(&core1, 101, true);
        assert_eq!(cloud_consent(&core1), CloudConsent::Yes);
    }
    let core2 = make_core(tmp.path());
    assert_eq!(
        cloud_consent(&core2),
        CloudConsent::Yes,
        "fresh login must persist yes so restart before first sync does not flip to ask"
    );

    // 2. Real alpha.5 upgrade (app-state.json exists, input-memory-state.json does not) still asks.
    let tmp_upg = TmpDir::new("p10-upg");
    let data = tmp_upg.path().join("data");
    fs::create_dir_all(&data).unwrap();
    fs::write(
        data.join("app-state.json"),
        serde_json::to_vec(&serde_json::json!({
            "auth_token": "tok-old",
            "user": {"id": 202, "username": "old"},
            "onboarding_completed": true,
            "onboarding_initialized": true,
            "legacy_imported": true,
            "follow_account_sync": true
        }))
        .unwrap(),
    )
    .unwrap();
    let core_upg = make_core(tmp_upg.path());
    assert_eq!(
        cloud_consent(&core_upg),
        CloudConsent::Ask,
        "real alpha.5 upgrade with follow_account_sync=true must still ask"
    );
}

/// Point 11 (App fault 2): Isolated-runtime package upload exercises prepare_smoke_source
/// and the full cloud_packages::upload_at pipeline without ENOENT on `<tempdir>/build`.
#[tokio::test]
async fn point11_isolated_package_full_upload_creates_smoke_staging_dir() {
    let tmp = TmpDir::new("p11");
    let core = make_core(tmp.path());
    sign_in(&core, 111, true);

    let root = tmp.path().join("rime");
    let shared = core.env().resource_dir.join("rime-data");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&shared).unwrap();
    keytao_core::mark_windows_rime_build_repair_complete(&root).unwrap();
    fs::write(
        shared.join("default.yaml"),
        "config_version: '1.0'\nschema_list:\n  - schema: xmjd6\n",
    )
    .unwrap();

    // Store an official package (`xmjd`) in PackageStore, materialize & deploy it isolated.
    let mut zip_buf = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    zip_buf
        .start_file(
            "xmjd6.schema.yaml",
            zip::write::SimpleFileOptions::default(),
        )
        .unwrap();
    let schema_yaml = "schema:\n  schema_id: xmjd6\n  name: XMJD\n  version: '1.0'\n\
engine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor]\n  translators: [table_translator]\n\
translator:\n  dictionary: xmjd6\n\
speller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n";
    std::io::Write::write_all(&mut zip_buf, schema_yaml.as_bytes()).unwrap();
    zip_buf
        .start_file("xmjd6.dict.yaml", zip::write::SimpleFileOptions::default())
        .unwrap();
    std::io::Write::write_all(
        &mut zip_buf,
        b"---\nname: xmjd6\nversion: '1.0'\nsort: by_weight\n...\nhello\ta\t10\n",
    )
    .unwrap();
    let pkg_zip = zip_buf.finish().unwrap().into_inner();
    crate::packages::store_cloud_archive(
        &core,
        "xmjd",
        Some("v1"),
        "official",
        None,
        &pkg_zip,
        tmp.path(),
    )
    .unwrap();

    let migration_marker = root.join(keytao_core::RuntimeDirs::MIGRATION_MARKER);
    fs::create_dir_all(migration_marker.parent().unwrap()).unwrap();
    fs::write(
        migration_marker,
        serde_json::json!({
            "version": keytao_core::RuntimeDirs::MIGRATION_VERSION,
            "runtime_package": "xmjd"
        })
        .to_string(),
    )
    .unwrap();
    crate::runtime_materialize::materialize_installed_package(&core, &root, &shared, "xmjd")
        .unwrap();
    let (targets, _stages) =
        crate::runtime_materialize::prepare_deploy_targets(&core, &root, &shared, Some("xmjd"))
            .unwrap();
    keytao_core::isolated_deploy::deploy_packages(
        &root,
        &shared,
        Some(&core.env().data_dir),
        &targets,
        |_| {},
    )
    .unwrap();
    core.update_state(|s| s.active_scheme = Some("xmjd".into()))
        .unwrap();

    let completed = Arc::new(AtomicUsize::new(0));
    let put_bytes = Arc::new(Mutex::new(Vec::<u8>::new()));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let base_cl = base_url.clone();
    let comp_cl = completed.clone();
    let put_cl = put_bytes.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/scheme-packages" {
                let body = if comp_cl.load(Ordering::SeqCst) > 0 {
                    let (len, sha) = {
                        let uploaded = put_cl.lock().unwrap();
                        (uploaded.len(), format!("{:x}", Sha256::digest(&*uploaded)))
                    };
                    serde_json::json!({
                        "packages": [{
                            "id": "55",
                            "schemeKey": "xmjd",
                            "name": "xmjd",
                            "version": "v1",
                            "size": len,
                            "sha256": sha,
                            "createAt": "2026-12-31T12:00:00Z"
                        }]
                    })
                    .to_string()
                } else {
                    "{\"packages\":[]}".to_owned()
                };
                write_http_resp(&mut s, 200, "application/json", &[], body.as_bytes()).await;
            } else if method == "POST" && path == "/api/user/scheme-packages" {
                let r = serde_json::json!({
                    "id": "55",
                    "uploadUrl": format!("{base_cl}/u/55"),
                    "headers": {}
                })
                .to_string();
                write_http_resp(&mut s, 201, "application/json", &[], r.as_bytes()).await;
            } else if method == "PUT" && path == "/u/55" {
                *put_cl.lock().unwrap() = body;
                write_http_resp(&mut s, 201, "text/plain", &[], b"").await;
            } else if method == "POST" && path == "/api/user/scheme-packages/55/complete" {
                comp_cl.fetch_add(1, Ordering::SeqCst);
                let (len, sha) = {
                    let uploaded = put_cl.lock().unwrap();
                    (uploaded.len(), format!("{:x}", Sha256::digest(&*uploaded)))
                };
                let resp = serde_json::json!({
                    "package": {
                        "id": "55",
                        "schemeKey": "xmjd",
                        "name": "xmjd",
                        "version": "v1",
                        "size": len,
                        "sha256": sha,
                        "createAt": "2026-12-31T12:00:00Z"
                    }
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });

    let uploaded = crate::cloud_packages::upload_at(&core, "xmjd", &root, &base_url)
        .await
        .expect("isolated package upload must succeed through prepare_smoke_source");
    srv.abort();
    assert_eq!(uploaded.id, "55");
    assert_eq!(completed.load(Ordering::SeqCst), 1);
    assert!(!put_bytes.lock().unwrap().is_empty());
}

/// Point 12 (App fault 4): The InputMemoryState returned by `sync_input_memory`
/// (and `clear_input_memory`) MUST have `syncing == false`.
#[tokio::test]
async fn point12_sync_and_clear_return_syncing_false() {
    let tmp = TmpDir::new("p12");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let core = make_core(tmp.path());
    sign_in(&core, 121, true);
    let host = ReviewHost::new(&root);

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                write_http_resp(
                    &mut s,
                    200,
                    "application/json",
                    &[],
                    b"{\"revision\":0,\"count\":0,\"bytes\":0,\"updatedAt\":null,\"clearedAt\":null,\"limit\":2000,\"allowed\":2000}",
                )
                .await;
            } else if method == "DELETE" && path == "/api/user/input-memory" {
                write_http_resp(
                    &mut s,
                    200,
                    "application/json",
                    &[],
                    b"{\"revision\":1,\"count\":0,\"bytes\":0,\"updatedAt\":null,\"clearedAt\":1798000000000,\"limit\":2000,\"allowed\":2000}",
                )
                .await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });

    let st_sync = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    assert!(
        !st_sync.syncing,
        "sync_input_memory must return syncing == false"
    );

    let st_clear = clear_input_memory_at(&core, host, &base_url, false)
        .await
        .unwrap();
    srv.abort();
    assert!(
        !st_clear.syncing,
        "clear_input_memory must return syncing == false"
    );
}

/// Point 13 (App fault 5): Presigned storage URLs / tokens MUST NOT leak into error
/// text when storage transfer fails in `cloud_items` or `cloud_packages`.
#[tokio::test]
async fn point13_signed_storage_url_never_leaks_in_errors() {
    let tmp = TmpDir::new("p13");
    let root = tmp.path().join("root");
    let theme_path = root.join("theme.yaml");
    let kb_path = root.join("keyboard.yaml");
    fs::create_dir_all(&root).unwrap();
    seed_own_theme(&theme_path, "my.secret-1234567890", "保密主题");

    // Pick a closed localhost port so PUT/GET to the signed URL fails with a connection error.
    let dead_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let dead_port = dead_listener.local_addr().unwrap().port();
    drop(dead_listener);
    let secret_token = "HMAC_SUPER_SECRET_SIGNED_TOKEN_99999";
    let dead_upload_url = format!("http://127.0.0.1:{dead_port}/u/{secret_token}?sig=abc123");
    let dead_download_url = format!("http://127.0.0.1:{dead_port}/d/{secret_token}?sig=def456");

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let up_cl = dead_upload_url.clone();
    let dl_cl = dead_download_url.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            if method == "GET" && path.starts_with("/api/user/scheme-packages?") {
                write_http_resp(&mut s, 200, "application/json", &[], b"{\"packages\":[]}").await;
            } else if method == "POST" && path == "/api/user/scheme-packages" {
                let r = serde_json::json!({
                    "id": "77",
                    "uploadUrl": up_cl,
                    "headers": {}
                })
                .to_string();
                write_http_resp(&mut s, 201, "application/json", &[], r.as_bytes()).await;
            } else if method == "GET" && path == "/api/user/scheme-packages/88" {
                write_http_resp(
                    &mut s,
                    302,
                    "text/plain",
                    &[("Location", dl_cl.clone())],
                    b"",
                )
                .await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 131, true);

    // 1. cloud_items upload failure must not leak signed URL/token.
    let err_item = sync_cloud_items_at(
        &core,
        &theme_path,
        &kb_path,
        &base_url,
        true,
        1_700_000_000_000,
    )
    .await
    .unwrap_err()
    .to_string();
    assert!(
        !err_item.contains(secret_token) && !err_item.contains("/u/"),
        "cloud_items error leaked signed URL/token: {err_item}"
    );

    // 2. cloud_packages download failure must not leak signed URL/token.
    let err_pkg = crate::cloud_packages::download_at(&core, "88", &root, &base_url)
        .await
        .unwrap_err()
        .to_string();
    srv.abort();
    assert!(
        !err_pkg.contains(secret_token) && !err_pkg.contains("/d/"),
        "cloud_packages error leaked signed URL/token: {err_pkg}"
    );
}

/// Point 14 (App fault 6): ApiClient honors HTTP 429 + Retry-After (<= 2s each, <= 5 retries)
/// so 10 themes + 10 keyboards sync cleanly against a local server enforcing the exact
/// live 2 req / 1,000 ms sliding-window rate limit, with 0 errors and 0 leftover PENDING rows.
#[tokio::test]
async fn point14_rate_limit_429_retry_allows_10_themes_and_10_keyboards() {
    let tmp = TmpDir::new("p14");
    let root = tmp.path().join("root");
    let theme_path = root.join("theme.yaml");
    let kb_path = root.join("keyboard.yaml");
    fs::create_dir_all(&root).unwrap();

    for i in 0..10 {
        seed_own_theme(
            &theme_path,
            &format!("my.t{i:02}-1234567890"),
            &format!("主题{i}"),
        );
        let kb_id = format!("my.k{i:02}-1234567890");
        let kb_doc = serde_json::json!({
            "version": 2,
            "meta": { "id": kb_id, "name": format!("键盘{i}"), "variantName": "默认" },
            "rows": [[{ "label": "a", "value": "a" }]]
        });
        keytao_theme::keyboard_store::save_cloud_keyboard(&kb_path, &kb_id, &kb_doc.to_string())
            .unwrap();
    }

    #[derive(Clone)]
    struct StoredPkg {
        id: String,
        kind: String,
        scheme_key: String,
        name: String,
        size: u64,
        sha256: String,
        ready: bool,
    }

    let pkgs = Arc::new(Mutex::new(Vec::<StoredPkg>::new()));
    let next_id = Arc::new(AtomicUsize::new(1));
    let hit_429 = Arc::new(AtomicUsize::new(0));
    let window_hits = Arc::new(Mutex::new(Vec::<std::time::Instant>::new()));

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let base_cl = base_url.clone();
    let pkgs_cl = pkgs.clone();
    let id_cl = next_id.clone();
    let hit_cl = hit_429.clone();
    let win_cl = window_hits.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, body) = read_http_req(&mut s).await;
            // Exact live website limit on /api/user/scheme-packages*: 2 req / 1,000 ms.
            if path.starts_with("/api/user/scheme-packages") {
                let retry_after_secs = {
                    let now = std::time::Instant::now();
                    let mut guard = win_cl.lock().unwrap();
                    guard.retain(|t| {
                        now.duration_since(*t) < std::time::Duration::from_millis(1000)
                    });
                    if guard.len() >= 2 {
                        let rem_ms =
                            1000u64.saturating_sub(now.duration_since(guard[0]).as_millis() as u64);
                        Some(((rem_ms + 999) / 1000).max(1))
                    } else {
                        guard.push(now);
                        None
                    }
                };
                if let Some(secs) = retry_after_secs {
                    hit_cl.fetch_add(1, Ordering::SeqCst);
                    write_http_resp(
                        &mut s,
                        429,
                        "application/json",
                        &[("Retry-After", secs.to_string())],
                        b"{\"error\":\"\xe8\xaf\xb7\xe6\xb1\x82\xe8\xbf\x87\xe4\xba\x8e\xe9\xa2\x91\xe7\xb9\x81\"}",
                    )
                    .await;
                    continue;
                }
            }

            if method == "GET" && path.starts_with("/api/user/scheme-packages?kind=") {
                let kind = path.split("kind=").nth(1).unwrap_or("");
                let list: Vec<serde_json::Value> = pkgs_cl
                    .lock()
                    .unwrap()
                    .iter()
                    .filter(|p| p.ready && p.kind == kind)
                    .map(|p| {
                        serde_json::json!({
                            "id": p.id,
                            "schemeKey": p.scheme_key,
                            "name": p.name,
                            "size": p.size,
                            "sha256": p.sha256,
                            "createAt": "2026-12-31T12:00:00Z"
                        })
                    })
                    .collect();
                let resp = serde_json::json!({ "packages": list }).to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "POST" && path == "/api/user/scheme-packages" {
                let val: serde_json::Value = serde_json::from_slice(&body).unwrap();
                let id = id_cl.fetch_add(1, Ordering::SeqCst).to_string();
                pkgs_cl.lock().unwrap().push(StoredPkg {
                    id: id.clone(),
                    kind: val["kind"].as_str().unwrap_or("scheme").to_owned(),
                    scheme_key: val["schemeKey"].as_str().unwrap_or("").to_owned(),
                    name: val["name"].as_str().unwrap_or("").to_owned(),
                    size: val["size"].as_u64().unwrap_or(0),
                    sha256: val["sha256"].as_str().unwrap_or("").to_owned(),
                    ready: false,
                });
                let r = serde_json::json!({
                    "id": id,
                    "uploadUrl": format!("{base_cl}/u/{id}"),
                    "headers": {}
                })
                .to_string();
                write_http_resp(&mut s, 201, "application/json", &[], r.as_bytes()).await;
            } else if method == "PUT" && path.starts_with("/u/") {
                write_http_resp(&mut s, 201, "text/plain", &[], b"").await;
            } else if method == "POST" && path.ends_with("/complete") {
                let id = path
                    .strip_prefix("/api/user/scheme-packages/")
                    .and_then(|s| s.strip_suffix("/complete"))
                    .unwrap_or("");
                {
                    let mut guard = pkgs_cl.lock().unwrap();
                    if let Some(p) = guard.iter_mut().find(|p| p.id == id) {
                        p.ready = true;
                    }
                }
                let r =
                    serde_json::json!({ "id": id, "createAt": "2026-12-31T12:00:00Z" }).to_string();
                write_http_resp(&mut s, 200, "application/json", &[], r.as_bytes()).await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 141, true);
    let res = sync_cloud_items_at(
        &core,
        &theme_path,
        &kb_path,
        &base_url,
        true,
        1_700_000_000_000,
    )
    .await
    .expect("10 themes + 10 keyboards must succeed through 2 req/s 429 rate limit");
    srv.abort();

    let all = pkgs.lock().unwrap();
    let ready_themes = all.iter().filter(|p| p.ready && p.kind == "theme").count();
    let ready_kbs = all
        .iter()
        .filter(|p| p.ready && p.kind == "keyboard")
        .count();
    let pending = all.iter().filter(|p| !p.ready).count();
    assert!(
        hit_429.load(Ordering::SeqCst) > 0,
        "server must actually emit 429s"
    );
    assert_eq!(ready_themes, 10, "all 10 themes must be READY");
    assert_eq!(ready_kbs, 10, "all 10 keyboards must be READY");
    assert_eq!(pending, 0, "zero leftover PENDING uploads");
    assert_eq!(res.items.len(), 20);
}

/// R2-M2 (turned-round Proof 1D): App killed after `.keytao-memory/clear` is written
/// while waiting on `sync_lock` has already persisted `pendingClear: true`, so after
/// restart the cloud copy is deleted and no old words come back.
#[tokio::test]
async fn r2_m2_clear_killed_while_waiting_on_sync_lock_keeps_pending_clear() {
    use tokio::sync::Notify;

    let tmp = TmpDir::new("r2-m2");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);

    #[derive(Default)]
    struct MemSrv {
        rev: u64,
        count: u32,
        gz: Vec<u8>,
        deletes: usize,
        hold_next_get: bool,
    }
    let srv_state = Arc::new(Mutex::new(MemSrv::default()));
    let entered_get = Arc::new(Notify::new());
    let release_get = Arc::new(Notify::new());

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let st_cl = srv_state.clone();
    let ent_cl = entered_get.clone();
    let rel_cl = release_get.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                let should_hold = {
                    let mut st = st_cl.lock().unwrap();
                    let h = st.hold_next_get;
                    st.hold_next_get = false;
                    h
                };
                if should_hold {
                    ent_cl.notify_one();
                    rel_cl.notified().await;
                }
                let resp = {
                    let st = st_cl.lock().unwrap();
                    serde_json::json!({
                        "revision": st.rev,
                        "count": st.count,
                        "bytes": st.gz.len(),
                        "updatedAt": "2026-12-31T10:00:00Z",
                        "clearedAt": serde_json::Value::Null,
                        "limit": 2000,
                        "allowed": 2000
                    })
                    .to_string()
                };
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "GET" && path == "/api/user/input-memory/content" {
                let (gz, rev) = {
                    let st = st_cl.lock().unwrap();
                    (st.gz.clone(), st.rev)
                };
                write_http_resp(
                    &mut s,
                    200,
                    "application/gzip",
                    &[("X-Memory-Revision", rev.to_string())],
                    &gz,
                )
                .await;
            } else if method == "PUT" && path == "/api/user/input-memory/content" {
                let resp = {
                    let mut st = st_cl.lock().unwrap();
                    st.rev += 1;
                    st.gz = body;
                    st.count = 2;
                    serde_json::json!({
                        "revision": st.rev,
                        "count": st.count,
                        "bytes": st.gz.len(),
                        "updatedAt": "2026-12-31T10:01:00Z",
                        "clearedAt": serde_json::Value::Null,
                        "limit": 2000,
                        "allowed": 2000
                    })
                    .to_string()
                };
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "DELETE" && path == "/api/user/input-memory" {
                let resp = {
                    let mut st = st_cl.lock().unwrap();
                    st.deletes += 1;
                    st.rev += 1;
                    st.count = 0;
                    st.gz.clear();
                    serde_json::json!({
                        "revision": st.rev,
                        "count": 0,
                        "bytes": 0,
                        "updatedAt": "2026-12-31T10:02:00Z",
                        "clearedAt": 1_767_175_320_000u64,
                        "limit": 2000,
                        "allowed": 2000
                    })
                    .to_string()
                };
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 1, true);
    seed_habit(&root, "旧词甲", "旧词乙");
    seed_habit(&root, "旧词丙", "旧词丁");
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, false)
        .await
        .unwrap();
    assert_eq!(srv_state.lock().unwrap().count, 2);

    srv_state.lock().unwrap().hold_next_get = true;
    let c_sync = core.clone();
    let h_sync = host.clone();
    let u_sync = base_url.clone();
    let sync_task = tokio::spawn(async move {
        let _ = sync_input_memory_at(&c_sync, h_sync, true, &u_sync, 10_000, false).await;
    });
    entered_get.notified().await;

    let c_clr = core.clone();
    let h_clr = host.clone();
    let u_clr = base_url.clone();
    let clr_task = tokio::spawn(async move {
        let _ = clear_input_memory_at(&c_clr, h_clr, &u_clr, true).await;
    });
    for _ in 0..100 {
        if keytao_core::memory_mailbox::clear_exists(&root) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert!(keytao_core::memory_mailbox::clear_exists(&root));
    clr_task.abort();
    sync_task.abort();
    release_get.notify_one();
    tokio::time::sleep(std::time::Duration::from_millis(30)).await;

    let persisted_raw =
        fs::read_to_string(tmp.path().join("data").join(MEMORY_STATE_FILE)).unwrap();
    let persisted_json: serde_json::Value = serde_json::from_str(&persisted_raw).unwrap();
    assert_eq!(persisted_json["accounts"]["1"]["pendingClear"], true);

    if let Some(tok) = keytao_core::memory_mailbox::read_clear_token(&root) {
        keytao_core::memory_mailbox::remove_clear_if_matches(&root, &tok);
    }
    let _ = HabitStore::clear_on_disk(&root);

    let core2 = make_core(tmp.path());
    let state_after = sync_input_memory_at(&core2, host.clone(), true, &base_url, 10_000, false)
        .await
        .unwrap();
    srv.abort();
    assert_eq!(srv_state.lock().unwrap().deletes, 1);
    assert_eq!(HabitStore::count_on_disk(&root, unix_now_secs()), 0);
    assert_eq!(state_after.cloud_count, Some(0));
}

/// R2-M4(a) (turned-round Proof 5A): Habit flushed while PUT is in flight is not
/// stamped as synced and is uploaded on the next sync.
#[tokio::test]
async fn r2_m4a_put_toctou_does_not_skip_habit_flushed_during_put() {
    use tokio::sync::Notify;

    let tmp = TmpDir::new("r2-m4a");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);

    #[derive(Default)]
    struct Srv {
        rev: u64,
        count: u32,
        gz: Vec<u8>,
        get_content: usize,
        puts: usize,
        hold_put: bool,
    }
    let srv_state = Arc::new(Mutex::new(Srv::default()));
    let entered_put = Arc::new(Notify::new());
    let release_put = Arc::new(Notify::new());

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let st_cl = srv_state.clone();
    let ent_cl = entered_put.clone();
    let rel_cl = release_put.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                let resp = {
                    let st = st_cl.lock().unwrap();
                    serde_json::json!({
                        "revision": st.rev,
                        "count": st.count,
                        "bytes": st.gz.len(),
                        "updatedAt": "2026-12-31T10:00:00Z",
                        "clearedAt": serde_json::Value::Null,
                        "limit": 2000,
                        "allowed": 2000
                    })
                    .to_string()
                };
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "GET" && path == "/api/user/input-memory/content" {
                let (gz, rev) = {
                    let mut st = st_cl.lock().unwrap();
                    st.get_content += 1;
                    (st.gz.clone(), st.rev)
                };
                write_http_resp(
                    &mut s,
                    200,
                    "application/gzip",
                    &[("X-Memory-Revision", rev.to_string())],
                    &gz,
                )
                .await;
            } else if method == "PUT" && path == "/api/user/input-memory/content" {
                let should_hold = {
                    let mut st = st_cl.lock().unwrap();
                    let h = st.hold_put;
                    st.hold_put = false;
                    h
                };
                if should_hold {
                    ent_cl.notify_one();
                    rel_cl.notified().await;
                }
                let resp = {
                    let mut st = st_cl.lock().unwrap();
                    st.puts += 1;
                    st.rev += 1;
                    st.gz = body;
                    st.count = st.rev as u32;
                    serde_json::json!({
                        "revision": st.rev,
                        "count": st.count,
                        "bytes": st.gz.len(),
                        "updatedAt": "2026-12-31T10:01:00Z",
                        "clearedAt": serde_json::Value::Null,
                        "limit": 2000,
                        "allowed": 2000
                    })
                    .to_string()
                };
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 51, true);
    seed_habit(&root, "第一", "习惯");

    srv_state.lock().unwrap().hold_put = true;
    let c1 = core.clone();
    let h1 = host.clone();
    let u1 = base_url.clone();
    let sync1 = tokio::spawn(async move {
        sync_input_memory_at(&c1, h1, true, &u1, 10_000, false)
            .await
            .unwrap()
    });
    entered_put.notified().await;
    seed_habit(&root, "第二", "习惯");
    release_put.notify_one();
    let _ = sync1.await.unwrap();

    let puts_before = srv_state.lock().unwrap().puts;
    let gc_before = srv_state.lock().unwrap().get_content;
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, false)
        .await
        .unwrap();
    let puts_after = srv_state.lock().unwrap().puts;
    let gc_after = srv_state.lock().unwrap().get_content;
    srv.abort();

    assert_eq!(HabitStore::count_on_disk(&root, unix_now_secs()), 2);
    assert_eq!(puts_before, 1);
    assert_eq!(puts_after, 2);
    assert_eq!(gc_after - gc_before, 1);
}

/// R2-M4(b) (turned-round Proof 5B): On B -> A -> B when `sync_cloud_items` runs before
/// `sync_input_memory`, `record_synced_account` has already dropped other accounts' stamps
/// so `sync_input_memory` still pulls account B's cloud words.
#[tokio::test]
async fn r2_m4b_account_switch_clobber_by_sync_cloud_items() {
    use std::collections::BTreeMap;
    use tokio::io::AsyncReadExt as _;

    let tmp = TmpDir::new("r2-m4b");
    let root = tmp.path().join("root");
    let theme = root.join("theme.yaml");
    let kb = root.join("keyboard.yaml");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);

    let make_word_gz = |word: &str| -> Vec<u8> {
        use flate2::{Compression, write::GzEncoder};
        use std::io::Write as _;
        let text = format!("M\t1\nT\tmem_dict\t10\nW\tmem_dict\ta\t{word}\t5\t1.5\t10\n");
        let mut enc = GzEncoder::new(Vec::new(), Compression::default());
        enc.write_all(text.as_bytes()).unwrap();
        enc.finish().unwrap()
    };
    let gz_b = make_word_gz("账户乙专有词");
    let gz_a = make_word_gz("账户甲专有词");

    let b_get_content = Arc::new(AtomicUsize::new(0));
    let phase2 = Arc::new(AtomicBool::new(false));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let bgc = b_get_content.clone();
    let ph2 = phase2.clone();
    let srv = tokio::spawn(async move {
        let mut revs: BTreeMap<String, (u64, u32, Vec<u8>)> = BTreeMap::new();
        revs.insert("Bearer tok-2".into(), (1, 1, gz_b));
        revs.insert("Bearer tok-1".into(), (1, 1, gz_a));
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let mut buf = Vec::new();
            let mut chunk = [0u8; 4096];
            loop {
                let n = s.read(&mut chunk).await.unwrap();
                if n == 0 {
                    break;
                }
                buf.extend_from_slice(&chunk[..n]);
                if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    let header_end = pos + 4;
                    let hdr = String::from_utf8_lossy(&buf[..header_end]).to_string();
                    let mut lines = hdr.lines();
                    let first = lines.next().unwrap_or("");
                    let mut parts = first.split_whitespace();
                    let method = parts.next().unwrap_or("").to_owned();
                    let path = parts.next().unwrap_or("").to_owned();
                    let mut clen = 0usize;
                    let mut auth = String::new();
                    for l in lines {
                        if let Some((k, v)) = l.split_once(':') {
                            if k.eq_ignore_ascii_case("content-length") {
                                clen = v.trim().parse().unwrap_or(0);
                            } else if k.eq_ignore_ascii_case("authorization") {
                                auth = v.trim().to_owned();
                            }
                        }
                    }
                    while buf.len() < header_end + clen {
                        let m = s.read(&mut chunk).await.unwrap();
                        if m == 0 {
                            break;
                        }
                        buf.extend_from_slice(&chunk[..m]);
                    }
                    let body = buf[header_end..].to_vec();
                    if method == "GET" && path.starts_with("/api/user/scheme-packages") {
                        write_http_resp(&mut s, 200, "application/json", &[], b"{\"packages\":[]}")
                            .await;
                    } else if method == "GET" && path == "/api/user/input-memory" {
                        let (rev, count, gz) = revs.get(&auth).cloned().unwrap_or_default();
                        let resp = serde_json::json!({
                            "revision": rev,
                            "count": count,
                            "bytes": gz.len(),
                            "updatedAt": "2026-12-31T10:00:00Z",
                            "clearedAt": serde_json::Value::Null,
                            "limit": 2000,
                            "allowed": 2000
                        })
                        .to_string();
                        write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes())
                            .await;
                    } else if method == "GET" && path == "/api/user/input-memory/content" {
                        if ph2.load(Ordering::SeqCst) && auth.contains("tok-2") {
                            bgc.fetch_add(1, Ordering::SeqCst);
                        }
                        let (rev, _, gz) = revs.get(&auth).cloned().unwrap_or_default();
                        write_http_resp(
                            &mut s,
                            200,
                            "application/gzip",
                            &[("X-Memory-Revision", rev.to_string())],
                            &gz,
                        )
                        .await;
                    } else if method == "PUT" && path == "/api/user/input-memory/content" {
                        let entry = revs.entry(auth).or_default();
                        entry.0 += 1;
                        entry.1 = 2;
                        entry.2 = body;
                        let resp = serde_json::json!({
                            "revision": entry.0,
                            "count": entry.1,
                            "bytes": entry.2.len(),
                            "updatedAt": "2026-12-31T10:01:00Z",
                            "clearedAt": serde_json::Value::Null,
                            "limit": 2000,
                            "allowed": 2000
                        })
                        .to_string();
                        write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes())
                            .await;
                    }
                    break;
                }
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 2, true);
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, false)
        .await
        .unwrap();
    sign_in(&core, 1, true);
    let _ = answer_cloud_consent(&core, host.clone(), true)
        .await
        .unwrap();
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, false)
        .await
        .unwrap();
    sign_in(&core, 2, true);
    let _ = answer_cloud_consent(&core, host.clone(), true)
        .await
        .unwrap();
    phase2.store(true, Ordering::SeqCst);

    let _ = sync_cloud_items_at(&core, &theme, &kb, &base_url, true, 1_700_000_000_000)
        .await
        .unwrap();
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, false)
        .await
        .unwrap();
    srv.abort();

    assert_eq!(b_get_content.load(Ordering::SeqCst), 1);
}

/// R2-M4(c): When `execute_mailbox_rime_exchange` fails, the pending snapshot id is
/// not recorded into `lastSyncStamp`, so the next sync does not take the `unchanged` shortcut.
#[tokio::test]
async fn r2_m4c_failed_rime_exchange_does_not_stamp_snapshot_id() {
    let tmp = TmpDir::new("r2-m4c");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);

    // Point isolated migration marker at a package whose runtime dir does not exist so
    // `RuntimeDirs::resolve` inside `execute_mailbox_rime_exchange` fails cleanly on all OSes.
    let marker = root.join(keytao_core::RuntimeDirs::MIGRATION_MARKER);
    fs::create_dir_all(marker.parent().unwrap()).unwrap();
    fs::write(
        &marker,
        serde_json::json!({
            "version": keytao_core::RuntimeDirs::MIGRATION_VERSION,
            "runtime_package": "missing_pkg"
        })
        .to_string(),
    )
    .unwrap();
    let snap_dir = keytao_core::memory_mailbox::snapshot_dir(&root, "missing_pkg");
    fs::create_dir_all(&snap_dir).unwrap();
    fs::write(snap_dir.join(".meta"), "id=snap-unexchanged\ncount=1\n").unwrap();
    seed_habit(&root, "甲", "乙");

    let rev = Arc::new(AtomicUsize::new(0));
    let get_content = Arc::new(AtomicUsize::new(0));
    let gz_store: Arc<Mutex<Vec<u8>>> = Arc::new(Mutex::new(Vec::new()));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let rev_cl = rev.clone();
    let gc_cl = get_content.clone();
    let gz_cl = gz_store.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                let r = rev_cl.load(Ordering::SeqCst);
                let len = gz_cl.lock().unwrap().len();
                let resp = serde_json::json!({
                    "revision": r,
                    "count": if r > 0 { 1 } else { 0 },
                    "bytes": len,
                    "updatedAt": "2026-12-31T10:00:00Z",
                    "clearedAt": serde_json::Value::Null,
                    "limit": 2000,
                    "allowed": 2000
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "GET" && path == "/api/user/input-memory/content" {
                gc_cl.fetch_add(1, Ordering::SeqCst);
                let gz = gz_cl.lock().unwrap().clone();
                let r = rev_cl.load(Ordering::SeqCst);
                write_http_resp(
                    &mut s,
                    200,
                    "application/gzip",
                    &[("X-Memory-Revision", r.to_string())],
                    &gz,
                )
                .await;
            } else if method == "PUT" && path == "/api/user/input-memory/content" {
                let r = rev_cl.fetch_add(1, Ordering::SeqCst) + 1;
                *gz_cl.lock().unwrap() = body.clone();
                let resp = serde_json::json!({
                    "revision": r,
                    "count": 1,
                    "bytes": body.len(),
                    "updatedAt": "2026-12-31T10:01:00Z",
                    "clearedAt": serde_json::Value::Null,
                    "limit": 2000,
                    "allowed": 2000
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 53, true);
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, true)
        .await
        .unwrap();

    let persisted_raw =
        fs::read_to_string(tmp.path().join("data").join(MEMORY_STATE_FILE)).unwrap();
    let persisted_json: serde_json::Value = serde_json::from_str(&persisted_raw).unwrap();
    assert!(
        persisted_json["accounts"]["53"]["lastSyncStamp"]["snapshotId"].is_null(),
        "failed exchange must not stamp unexchanged snapshot id: {persisted_json}"
    );

    // Next sync must NOT take the unchanged shortcut while `snap-unexchanged` is pending.
    let gc_before = get_content.load(Ordering::SeqCst);
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, true)
        .await
        .unwrap();
    srv.abort();
    assert_eq!(get_content.load(Ordering::SeqCst) - gc_before, 1);
}

/// R2-M6 (Rust, turned-round Proof 6): A failed automatic sync may retry after 60 s
/// (not 10 min), a successful sync keeps the 10-minute cooldown, and switching accounts
/// clears `last_error`.
#[tokio::test]
async fn r2_m6_failed_auto_sync_retries_after_60s_and_account_change_clears_error() {
    let tmp = TmpDir::new("r2-m6");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);

    let mode = Arc::new(Mutex::new("429_forever"));
    let reqs = Arc::new(AtomicUsize::new(0));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let mode_cl = mode.clone();
    let reqs_cl = reqs.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            reqs_cl.fetch_add(1, Ordering::SeqCst);
            let m = *mode_cl.lock().unwrap();
            if m == "429_forever" {
                write_http_resp(
                    &mut s,
                    429,
                    "application/json",
                    &[("Retry-After", "0".to_owned())],
                    b"{\"error\":\"rate limited\"}",
                )
                .await;
            } else if method == "GET" && path == "/api/user/input-memory" {
                let resp = serde_json::json!({
                    "revision": 0,
                    "count": 0,
                    "bytes": 0,
                    "updatedAt": serde_json::Value::Null,
                    "clearedAt": serde_json::Value::Null,
                    "limit": 2000,
                    "allowed": 2000
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else {
                write_http_resp(&mut s, 200, "application/json", &[], b"{}").await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 61, true);

    // 1. Endless 429 terminates after 1 + 5 = 6 attempts and records error.
    let st_429 = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, false)
        .await
        .unwrap();
    assert_eq!(reqs.swap(0, Ordering::SeqCst), 6);
    assert!(st_429.error.is_some());

    // 2. Server recovers; automatic sync waits 60 s (not 10 min).
    *mode.lock().unwrap() = "ok";
    {
        let mut map = core.input_memory.last_sync_attempt.lock().unwrap();
        let entry = map.get_mut(&61).unwrap();
        entry.0 = unix_now_secs().saturating_sub(59);
    }
    let _ = sync_input_memory_at(&core, host.clone(), false, &base_url, 10_000, false)
        .await
        .unwrap();
    assert_eq!(
        reqs.swap(0, Ordering::SeqCst),
        0,
        "still within 60 s backoff"
    );

    {
        let mut map = core.input_memory.last_sync_attempt.lock().unwrap();
        let entry = map.get_mut(&61).unwrap();
        entry.0 = unix_now_secs().saturating_sub(61);
    }
    let st_ok = sync_input_memory_at(&core, host.clone(), false, &base_url, 10_000, false)
        .await
        .unwrap();
    assert_eq!(reqs.swap(0, Ordering::SeqCst), 1, "must retry after 60 s");
    assert_eq!(st_ok.error, None);

    // 3. Successful sync keeps the 10-minute cooldown.
    {
        let mut map = core.input_memory.last_sync_attempt.lock().unwrap();
        let entry = map.get_mut(&61).unwrap();
        entry.0 = unix_now_secs().saturating_sub(61);
    }
    let _ = sync_input_memory_at(&core, host.clone(), false, &base_url, 10_000, false)
        .await
        .unwrap();
    assert_eq!(
        reqs.swap(0, Ordering::SeqCst),
        0,
        "successful sync must keep 10-minute interval"
    );

    // 4. Switching accounts clears `last_error`.
    *mode.lock().unwrap() = "429_forever";
    let st_err = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, false)
        .await
        .unwrap();
    assert!(st_err.error.is_some());
    core.clear_auth().unwrap();
    sign_in(&core, 62, false);
    let st_acct62 = get_input_memory_state(&core, host.clone()).unwrap();
    srv.abort();
    assert_eq!(st_acct62.error, None);
}

/// W1: When writing `.keytao-input-habits` fails during a remote clear (normal sync
/// AND `flush_pending_clear`), `last_seen_cleared_at` must NOT be saved yet, the sync
/// must surface an error and upload nothing, and the next sync after the block clears
/// must delete the old habits while leaving the cloud empty.
#[tokio::test]
async fn w1_remote_clear_habit_write_failure_retries_without_losing_clear() {
    let tmp = TmpDir::new("w1");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);

    let now = unix_now_secs();
    {
        let mut store = HabitStore::new();
        store.learn_pair(None, "旧词甲", "旧词乙", now.saturating_sub(120));
        store.flush_to_disk(&root, now);
    }
    assert_eq!(HabitStore::count_on_disk(&root, now), 1);

    let puts = Arc::new(AtomicUsize::new(0));
    let deletes = Arc::new(AtomicUsize::new(0));
    let cleared_ms = now.saturating_sub(10).saturating_mul(1000);
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let puts_cl = puts.clone();
    let dels_cl = deletes.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                let resp = serde_json::json!({
                    "revision": 2,
                    "count": 0,
                    "bytes": 0,
                    "updatedAt": "2026-12-31T12:00:00Z",
                    "clearedAt": cleared_ms,
                    "limit": 2000,
                    "allowed": 2000
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "PUT" && path == "/api/user/input-memory/content" {
                puts_cl.fetch_add(1, Ordering::SeqCst);
                let resp = serde_json::json!({
                    "revision": 3,
                    "count": 1,
                    "bytes": 64,
                    "updatedAt": "2026-12-31T12:01:00Z",
                    "clearedAt": cleared_ms,
                    "limit": 2000,
                    "allowed": 2000
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "DELETE" && path == "/api/user/input-memory" {
                dels_cl.fetch_add(1, Ordering::SeqCst);
                let resp = serde_json::json!({
                    "revision": 3,
                    "count": 0,
                    "bytes": 0,
                    "updatedAt": "2026-12-31T12:02:00Z",
                    "clearedAt": cleared_ms + 1000,
                    "limit": 2000,
                    "allowed": 2000
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else {
                write_http_resp(&mut s, 404, "text/plain", &[], b"").await;
            }
        }
    });

    let core = make_core(tmp.path());
    sign_in(&core, 71, true);

    // Replace the habits lock file with a directory so `open_lock_file` fails immediately
    // on every OS (no chmod, no lock-timeout wait).
    let lock_path = root.join(".keytao-input-habits.lock");
    let _ = fs::remove_file(&lock_path);
    fs::create_dir(&lock_path).unwrap();

    // Sync #1 fails on habit clear: must report error, upload nothing, NOT write `clear`,
    // and NOT record `lastSeenClearedAt`.
    let st1 = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, true)
        .await
        .unwrap();
    assert!(
        st1.error.is_some(),
        "habit write failure must surface error"
    );
    assert_eq!(
        puts.load(Ordering::SeqCst),
        0,
        "must upload nothing on error"
    );
    assert!(
        !keytao_core::memory_mailbox::clear_exists(&root),
        "must not request word clear before habits clear succeeds"
    );
    assert_eq!(
        HabitStore::count_on_disk(&root, now),
        1,
        "old habit still on disk while blocked"
    );

    // Unblock habits lock file and sync again: remote clear must run again, remove the old
    // habit, keep cloud empty (0 PUTs), and request word clear.
    fs::remove_dir(&lock_path).unwrap();
    let st2 = sync_input_memory_at(&core, host.clone(), true, &base_url, 10_000, true)
        .await
        .unwrap();
    assert_eq!(st2.error, None);
    assert_eq!(
        HabitStore::count_on_disk(&root, now),
        0,
        "retry sync must clear old habits after earlier failure"
    );
    assert_eq!(
        puts.load(Ordering::SeqCst),
        0,
        "old habits must never be uploaded back to cloud"
    );
    assert_eq!(st2.cloud_count, Some(0));
    assert!(keytao_core::memory_mailbox::clear_exists(&root));

    // Also verify the `flush_pending_clear` path (`clear_habits_now = true`) propagates
    // habit-clear failure instead of dropping it and saving `lastSeenClearedAt`.
    let tmp2 = TmpDir::new("w1-pending");
    let root2 = tmp2.path().join("root");
    fs::create_dir_all(&root2).unwrap();
    let host2 = ReviewHost::new(&root2);
    {
        let mut store = HabitStore::new();
        store.learn_pair(None, "旧词丙", "旧词丁", now.saturating_sub(120));
        store.flush_to_disk(&root2, now);
    }
    let core2 = make_core(tmp2.path());
    sign_in(&core2, 72, true);
    // Mark pending_clear = true for account 72 while switching memory sync off so
    // `sync_input_memory_at` enters `flush_pending_clear`.
    fs::write(
        tmp2.path().join("data").join(MEMORY_STATE_FILE),
        serde_json::json!({
            "version": 1,
            "consents": { "72": "yes" },
            "accounts": { "72": { "pendingClear": true } }
        })
        .to_string(),
    )
    .unwrap();
    scheme_sync::set_preferences(&core2, Some(false), None, None, None).unwrap();

    let lock_path2 = root2.join(".keytao-input-habits.lock");
    let _ = fs::remove_file(&lock_path2);
    fs::create_dir(&lock_path2).unwrap();

    let st_p1 = sync_input_memory_at(&core2, host2.clone(), false, &base_url, 10_000, true)
        .await
        .unwrap();
    assert!(
        st_p1.error.is_some(),
        "flush_pending_clear must propagate habit clear error"
    );
    assert_eq!(deletes.load(Ordering::SeqCst), 0);

    fs::remove_dir(&lock_path2).unwrap();
    let st_p2 = sync_input_memory_at(&core2, host2.clone(), false, &base_url, 10_000, true)
        .await
        .unwrap();
    srv.abort();
    assert_eq!(st_p2.error, None);
    assert_eq!(HabitStore::count_on_disk(&root2, now), 0);
    assert_eq!(deletes.load(Ordering::SeqCst), 1);
}

fn advance_clock_ms(clock_ms: &mut u64) -> u64 {
    let wall_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64;
    *clock_ms = (*clock_ms + 1_000).max(wall_ms);
    *clock_ms
}

fn seed_words_cache(core: &Core, words: &[(&str, &str, &str, i64)]) {
    let mut doc = crate::input_memory::MemoryDocument::default();
    doc.ticks.insert("mem_dict".into(), 10);
    for (dict, code, text, c) in words {
        doc.words.insert(
            ((*dict).into(), (*code).into(), (*text).into()),
            crate::input_memory::LearnedWord {
                dict: (*dict).into(),
                code: (*code).into(),
                text: (*text).into(),
                commits: *c,
                dee: 1.0,
                tick: 10,
            },
        );
    }
    let (gz, _, _) = doc
        .encode_gzip_bounded(usize::MAX / 2, unix_now_secs())
        .unwrap();
    fs::write(core.env().data_dir.join(".input-memory-words-cache.gz"), gz).unwrap();
}

fn read_words_cache_count(core: &Core) -> usize {
    let p = core.env().data_dir.join(".input-memory-words-cache.gz");
    let Ok(bytes) = fs::read(p) else { return 0 };
    crate::input_memory::MemoryDocument::parse_gzip(&bytes, unix_now_secs())
        .map(|d| d.words.len())
        .unwrap_or(0)
}

#[derive(Default)]
struct R3MemSrvState {
    rev: u64,
    count: u32,
    gz: Vec<u8>,
    cleared_at: Option<u64>,
    clock_ms: u64,
    deletes: usize,
    puts: usize,
    hold_next_get: bool,
    offline: bool,
}

fn spawn_r3_mem_server() -> (
    String,
    Arc<Mutex<R3MemSrvState>>,
    Arc<Notify>,
    Arc<Notify>,
    tokio::task::JoinHandle<()>,
) {
    let srv_state = Arc::new(Mutex::new(R3MemSrvState::default()));
    let entered_get = Arc::new(Notify::new());
    let release_get = Arc::new(Notify::new());
    let std_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    std_listener.set_nonblocking(true).unwrap();
    let base_url = format!("http://{}", std_listener.local_addr().unwrap());
    let listener = tokio::net::TcpListener::from_std(std_listener).unwrap();
    let st_cl = srv_state.clone();
    let ent_cl = entered_get.clone();
    let rel_cl = release_get.clone();
    let handle = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, body) = read_http_req(&mut s).await;
            if st_cl.lock().unwrap().offline {
                write_http_resp(&mut s, 503, "application/json", &[], b"{\"error\":\"off\"}").await;
                continue;
            }
            if method == "GET" && path == "/api/user/input-memory" {
                let hold = {
                    let mut g = st_cl.lock().unwrap();
                    let h = g.hold_next_get;
                    g.hold_next_get = false;
                    h
                };
                if hold {
                    ent_cl.notify_one();
                    rel_cl.notified().await;
                }
                let resp = {
                    let g = st_cl.lock().unwrap();
                    serde_json::json!({
                        "revision": g.rev,
                        "count": g.count,
                        "bytes": g.gz.len(),
                        "updatedAt": "2027-01-01T00:00:00Z",
                        "clearedAt": g.cleared_at,
                        "limit": 2000,
                        "allowed": 2000
                    })
                    .to_string()
                };
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "GET" && path == "/api/user/input-memory/content" {
                let (rev, gz) = {
                    let g = st_cl.lock().unwrap();
                    (g.rev, g.gz.clone())
                };
                if gz.is_empty() {
                    write_http_resp(&mut s, 404, "text/plain", &[], b"none").await;
                } else {
                    write_http_resp(
                        &mut s,
                        200,
                        "application/gzip",
                        &[("X-Memory-Revision", rev.to_string())],
                        &gz,
                    )
                    .await;
                }
            } else if method == "PUT" && path == "/api/user/input-memory/content" {
                let doc = crate::input_memory::MemoryDocument::parse_gzip(&body, unix_now_secs())
                    .unwrap();
                let cnt = doc.live_entry_count() as u32;
                let resp = {
                    let mut g = st_cl.lock().unwrap();
                    g.rev += 1;
                    g.count = cnt;
                    g.gz = body;
                    g.puts += 1;
                    serde_json::json!({
                        "revision": g.rev,
                        "count": g.count,
                        "bytes": g.gz.len(),
                        "updatedAt": "2027-01-01T00:01:00Z",
                        "clearedAt": g.cleared_at,
                        "limit": 2000,
                        "allowed": 2000
                    })
                    .to_string()
                };
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "DELETE" && path == "/api/user/input-memory" {
                let resp = {
                    let mut g = st_cl.lock().unwrap();
                    let now_ms = advance_clock_ms(&mut g.clock_ms);
                    g.rev += 1;
                    g.count = 0;
                    g.gz.clear();
                    g.cleared_at = Some(now_ms);
                    g.deletes += 1;
                    serde_json::json!({
                        "revision": g.rev,
                        "count": 0,
                        "bytes": 0,
                        "updatedAt": "2027-01-01T00:02:00Z",
                        "clearedAt": now_ms,
                        "limit": 2000,
                        "allowed": 2000
                    })
                    .to_string()
                };
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            }
        }
    });
    (base_url, srv_state, entered_get, release_get, handle)
}

/// R3-M1 (C2B): App killed while `clear_input_memory_at` waits on `sync_lock`
/// (with IME consuming `.keytao-memory/clear` before restart) must delete the cloud
/// copy on restart and NEVER resurrect old habits or cached learned words.
#[tokio::test]
async fn r3_m1_c2b_clear_killed_at_sync_lock_after_ime_clears_does_not_resurrect() {
    let (base_url, srv_state, entered_get, release_get, srv) = spawn_r3_mem_server();

    let tmp = TmpDir::new("r3-c2b");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);
    let core1 = make_core(tmp.path());
    sign_in(&core1, 21, true);
    keytao_core::memory_mailbox::set_enabled(&root, true).unwrap();
    seed_habit(&root, "旧词甲", "旧词乙");
    seed_words_cache(&core1, &[("mem_dict", "a", "旧学习词", 5)]);

    let st = sync_input_memory_at(&core1, host.clone(), true, &base_url, 1000, false)
        .await
        .unwrap();
    assert_eq!(st.cloud_count, Some(2));
    let puts_after_seed = srv_state.lock().unwrap().puts;

    // Hold sync_lock with a slow sync.
    srv_state.lock().unwrap().hold_next_get = true;
    let c_sync = core1.clone();
    let h_sync = host.clone();
    let u_sync = base_url.clone();
    let sync_task = tokio::spawn(async move {
        let _ = sync_input_memory_at(&c_sync, h_sync, true, &u_sync, 1000, false).await;
    });
    entered_get.notified().await;

    // Start clear_input_memory_at: does local clear right away before awaiting sync_lock.
    let c_clr = core1.clone();
    let h_clr = host.clone();
    let u_clr = base_url.clone();
    let clr_task = tokio::spawn(async move {
        let _ = clear_input_memory_at(&c_clr, h_clr, &u_clr, true).await;
    });
    for _ in 0..80 {
        if keytao_core::memory_mailbox::clear_exists(&root) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    assert!(keytao_core::memory_mailbox::clear_exists(&root));
    let persisted_before_kill =
        fs::read_to_string(core1.env().data_dir.join(MEMORY_STATE_FILE)).unwrap();
    assert!(persisted_before_kill.contains("\"pendingClear\":true"));

    // Kill the App while waiting on sync_lock.
    clr_task.abort();
    sync_task.abort();
    release_get.notify_one();
    tokio::time::sleep(std::time::Duration::from_millis(30)).await;

    // Simulate IME consuming `.keytao-memory/clear` while App is restarting.
    if let Some(tok) = keytao_core::memory_mailbox::read_clear_token(&root) {
        keytao_core::memory_mailbox::remove_clear_if_matches(&root, &tok);
    }

    // Restart with fresh Core and sync.
    let core2 = make_core(tmp.path());
    sign_in(&core2, 21, true);
    let after_restart = sync_input_memory_at(&core2, host.clone(), true, &base_url, 1000, false)
        .await
        .unwrap();
    srv.abort();

    let (deletes, puts_after_restart, srv_count) = {
        let g = srv_state.lock().unwrap();
        (g.deletes, g.puts - puts_after_seed, g.count)
    };
    assert_eq!(deletes, 1, "restart must delete the cloud copy");
    assert_eq!(
        puts_after_restart, 0,
        "restart must NOT re-upload old habits or cached words"
    );
    assert_eq!(srv_count, 0, "cloud must remain empty");
    assert_eq!(after_restart.cloud_count, Some(0));
    assert_eq!(HabitStore::count_on_disk(&root, unix_now_secs()), 0);
    assert_eq!(read_words_cache_count(&core2), 0);
}

/// R3-M1 (sub-steps): Killed at EVERY sub-step between step 2 (`pending_clear` +
/// `pending_local_cut` persisted) and the end of step 3 (`pending_local_cut = None`),
/// plus a real step-3 failure when habits lock is obstructed: restart finishes local
/// cleanup, deletes cloud, writes `.keytao-memory/clear`, and uploads zero old entries.
#[tokio::test]
async fn r3_m1_killed_between_step2_and_end_of_step3_substeps_restart() {
    let (base_url, srv_state, _entered_get, _release_get, srv) = spawn_r3_mem_server();

    // Part A: Loop over every sub-step between step 2 and end of step 3 on disk.
    // 0: killed before clear_input_habits
    // 1: killed after clear_input_habits, before clear_words_cache
    // 2: killed after clear_words_cache, before clear_migration_backup_userdbs
    // 3: killed after clear_migration_backup_userdbs, before packages reset
    // 4: killed after packages reset, before request_clear
    // 5: killed after request_clear (IME already consumed clear), before pending_local_cut = None
    for substep in 0..=5usize {
        let now = unix_now_secs();
        let cut = now;
        let mut seed_doc = crate::input_memory::MemoryDocument::default();
        seed_doc
            .habits
            .unigrams
            .push(keytao_core::input_habits::HabitUnigram {
                a: "旧甲".into(),
                b: "旧乙".into(),
                count: 1,
                last_used: now.saturating_sub(30),
            });
        let (seed_gz, _, _) = seed_doc.encode_gzip_bounded(2_000, now).unwrap();
        {
            let mut g = srv_state.lock().unwrap();
            *g = R3MemSrvState {
                rev: 1,
                count: 1,
                gz: seed_gz,
                clock_ms: g.clock_ms,
                ..Default::default()
            };
        }

        let tmp = TmpDir::new(&format!("r3-substep-{substep}"));
        let root = tmp.path().join("root");
        fs::create_dir_all(&root).unwrap();
        let host = ReviewHost::new(&root);
        let core_prep = make_core(tmp.path());
        sign_in(&core_prep, 25, true);
        keytao_core::memory_mailbox::set_enabled(&root, true).unwrap();

        if substep == 0 {
            let mut store = HabitStore::new();
            store.learn_pair(None, "旧甲", "旧乙", now.saturating_sub(30));
            store.flush_to_disk(&root, now);
        }
        if substep <= 1 {
            seed_words_cache(&core_prep, &[("mem_dict", "a", "旧学习词", 4)]);
        }
        let backup_udb = root.join("migrations/uninstalled/my_pkg/old.userdb");
        if substep <= 2 {
            fs::create_dir_all(&backup_udb).unwrap();
            fs::write(backup_udb.join("000001.ldb"), b"OLD").unwrap();
        }
        let snap_dir = keytao_core::memory_mailbox::snapshot_dir(
            &root,
            keytao_core::memory_mailbox::DEFAULT_RUNTIME_KEY,
        );
        if substep <= 4 {
            fs::create_dir_all(&snap_dir).unwrap();
            fs::write(snap_dir.join(".meta"), "id=snap-old\ncount=2\n").unwrap();
        }
        let pkg_live = if substep <= 3 { 2 } else { 0 };
        let pkg_snap = if substep <= 3 {
            serde_json::json!("snap-old")
        } else {
            serde_json::Value::Null
        };
        fs::write(
            core_prep.env().data_dir.join(MEMORY_STATE_FILE),
            serde_json::json!({
                "version": 1,
                "consents": { "25": "yes" },
                "lastSyncedAccountId": 25,
                "accounts": {
                    "25": {
                        "revision": 1,
                        "cloudCount": 1,
                        "pendingClear": true,
                        "pendingLocalCut": cut
                    }
                },
                "packages": {
                    "__default__": {
                        "liveCount": pkg_live,
                        "lastSnapshotId": pkg_snap
                    }
                }
            })
            .to_string(),
        )
        .unwrap();
        drop(core_prep);

        let core_after = make_core(tmp.path());
        sign_in(&core_after, 25, true);
        let st1 = sync_input_memory_at(&core_after, host.clone(), true, &base_url, 1000, true)
            .await
            .unwrap();
        assert_eq!(st1.error, None, "substep {substep}: sync error");
        assert_eq!(
            HabitStore::count_on_disk(&root, unix_now_secs()),
            0,
            "substep {substep}: old habit must be removed"
        );
        assert_eq!(
            read_words_cache_count(&core_after),
            0,
            "substep {substep}: old words cache must be removed"
        );
        assert!(
            !backup_udb.exists(),
            "substep {substep}: migration backup userdb must be removed"
        );
        assert!(
            !snap_dir.exists(),
            "substep {substep}: old snapshot/ must be emptied"
        );
        assert!(
            keytao_core::memory_mailbox::clear_exists(&root),
            "substep {substep}: .keytao-memory/clear must be written on restart"
        );
        let persisted_after: serde_json::Value = serde_json::from_str(
            &fs::read_to_string(core_after.env().data_dir.join(MEMORY_STATE_FILE)).unwrap(),
        )
        .unwrap();
        assert_eq!(persisted_after["accounts"]["25"]["pendingClear"], false);
        assert!(persisted_after["accounts"]["25"]["pendingLocalCut"].is_null());
        assert_eq!(persisted_after["packages"]["__default__"]["liveCount"], 0);
        assert!(persisted_after["packages"]["__default__"]["lastSnapshotId"].is_null());

        let tok = keytao_core::memory_mailbox::read_clear_token(&root).unwrap();
        keytao_core::memory_mailbox::remove_clear_if_matches(&root, &tok);
        let st2 = sync_input_memory_at(&core_after, host.clone(), true, &base_url, 1000, true)
            .await
            .unwrap();
        let (deletes, puts, srv_count) = {
            let g = srv_state.lock().unwrap();
            (g.deletes, g.puts, g.count)
        };
        assert_eq!(deletes, 1, "substep {substep}: exactly one cloud DELETE");
        assert_eq!(puts, 0, "substep {substep}: zero old words/habits uploaded");
        assert_eq!(srv_count, 0, "substep {substep}: cloud must be empty");
        assert_eq!(st2.cloud_count, Some(0));
    }

    // Part B: Real failure during step 3 (obstructed habits lock file) leaves both marks on
    // disk and returns Err; after unblocking and restarting, sync finishes local + cloud clear.
    {
        let tmp = TmpDir::new("r3-step3-real-fail");
        let root = tmp.path().join("root");
        fs::create_dir_all(&root).unwrap();
        let host = ReviewHost::new(&root);
        let core1 = make_core(tmp.path());
        sign_in(&core1, 26, true);
        keytao_core::memory_mailbox::set_enabled(&root, true).unwrap();
        seed_habit(&root, "阻甲", "阻乙");
        seed_words_cache(&core1, &[("mem_dict", "a", "阻旧词", 3)]);
        {
            let mut g = srv_state.lock().unwrap();
            *g = R3MemSrvState {
                clock_ms: g.clock_ms,
                ..Default::default()
            };
        }
        let st_seed = sync_input_memory_at(&core1, host.clone(), true, &base_url, 1000, false)
            .await
            .unwrap();
        assert_eq!(st_seed.cloud_count, Some(2));
        let puts_seed = srv_state.lock().unwrap().puts;

        let lock_path = root.join(".keytao-input-habits.lock");
        let _ = fs::remove_file(&lock_path);
        fs::create_dir(&lock_path).unwrap();
        let err = clear_input_memory_at(&core1, host.clone(), &base_url, true)
            .await
            .unwrap_err();
        assert!(!err.is_empty());

        let persisted_mid: serde_json::Value = serde_json::from_str(
            &fs::read_to_string(core1.env().data_dir.join(MEMORY_STATE_FILE)).unwrap(),
        )
        .unwrap();
        assert_eq!(persisted_mid["accounts"]["26"]["pendingClear"], true);
        assert!(
            persisted_mid["accounts"]["26"]["pendingLocalCut"].is_u64(),
            "failed step 3 must keep pendingLocalCut on disk: {persisted_mid}"
        );

        fs::remove_dir(&lock_path).unwrap();
        let core2 = make_core(tmp.path());
        sign_in(&core2, 26, true);
        let st_done = sync_input_memory_at(&core2, host.clone(), true, &base_url, 1000, false)
            .await
            .unwrap();
        let (deletes, puts_after, srv_count) = {
            let g = srv_state.lock().unwrap();
            (g.deletes, g.puts - puts_seed, g.count)
        };
        assert_eq!(st_done.error, None);
        assert_eq!(deletes, 1);
        assert_eq!(puts_after, 0);
        assert_eq!(srv_count, 0);
        assert_eq!(HabitStore::count_on_disk(&root, unix_now_secs()), 0);
        assert_eq!(read_words_cache_count(&core2), 0);
    }

    srv.abort();
}

/// R3-M1 (non-repetition): Clear finished locally while offline, then new words and
/// habits are learned, App restarts, network returns and syncs -> cloud gets deleted
/// first, local clear is NOT repeated, and cloud ends up with EXACTLY the new entries.
#[tokio::test]
async fn r3_m1_offline_clear_finished_locally_then_new_words_and_habits_restart_sync() {
    let (base_url, srv_state, _entered_get, _release_get, srv) = spawn_r3_mem_server();

    let tmp = TmpDir::new("r3-offline-new");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);
    let core1 = make_core(tmp.path());
    sign_in(&core1, 27, true);
    keytao_core::memory_mailbox::set_enabled(&root, true).unwrap();
    seed_habit(&root, "旧词甲", "旧词乙");
    seed_words_cache(&core1, &[("mem_dict", "a", "旧学习词", 5)]);

    let st_seed = sync_input_memory_at(&core1, host.clone(), true, &base_url, 1000, false)
        .await
        .unwrap();
    assert_eq!(st_seed.cloud_count, Some(2));

    // Go offline and clear locally.
    srv_state.lock().unwrap().offline = true;
    let st_clr = clear_input_memory_at(&core1, host.clone(), &base_url, true)
        .await
        .unwrap();
    assert!(st_clr.error.is_some(), "offline DELETE must report error");
    assert_eq!(HabitStore::count_on_disk(&root, unix_now_secs()), 0);
    assert_eq!(read_words_cache_count(&core1), 0);
    assert!(keytao_core::memory_mailbox::clear_exists(&root));
    let persisted_mid: serde_json::Value = serde_json::from_str(
        &fs::read_to_string(core1.env().data_dir.join(MEMORY_STATE_FILE)).unwrap(),
    )
    .unwrap();
    assert_eq!(persisted_mid["accounts"]["27"]["pendingClear"], true);
    assert!(persisted_mid["accounts"]["27"]["pendingLocalCut"].is_null());

    // IME consumes clear marker while offline; user learns NEW habit + NEW word.
    let tok = keytao_core::memory_mailbox::read_clear_token(&root).unwrap();
    keytao_core::memory_mailbox::remove_clear_if_matches(&root, &tok);
    seed_habit(&root, "新词甲", "新词乙");
    seed_words_cache(&core1, &[("mem_dict", "b", "新学习词", 3)]);
    drop(core1);

    // App restarts and network comes back; sync with Rime exchange enabled.
    srv_state.lock().unwrap().offline = false;
    let core2 = make_core(tmp.path());
    sign_in(&core2, 27, true);
    let st_after = sync_input_memory_at(&core2, host.clone(), true, &base_url, 1000, true)
        .await
        .unwrap();
    srv.abort();

    assert_eq!(st_after.error, None);
    assert!(
        !keytao_core::memory_mailbox::clear_exists(&root),
        "already-finished local clear must NOT be repeated"
    );
    let (deletes, srv_count, srv_gz) = {
        let g = srv_state.lock().unwrap();
        (g.deletes, g.count, g.gz.clone())
    };
    assert_eq!(deletes, 1, "pending cloud DELETE must run first");
    assert_eq!(srv_count, 2, "cloud must hold exactly the 2 new entries");
    assert_eq!(st_after.cloud_count, Some(2));
    let cloud_doc =
        crate::input_memory::MemoryDocument::parse_gzip(&srv_gz, unix_now_secs()).unwrap();
    assert_eq!(cloud_doc.habits.unigrams.len(), 1);
    assert_eq!(cloud_doc.habits.unigrams[0].a, "新词甲");
    assert_eq!(cloud_doc.habits.unigrams[0].b, "新词乙");
    assert_eq!(cloud_doc.words.len(), 1);
    assert!(
        cloud_doc
            .words
            .contains_key(&("mem_dict".into(), "b".into(), "新学习词".into()))
    );
}

/// R3-M2 (C2D): While a slow sync holds `sync_lock`, `clear_input_memory_at` takes
/// effect locally AT ONCE (habits + words cache + single `.keytao-memory/clear` marker),
/// and once `sync_lock` is released it does NOT issue a second clear or wipe new habits.
#[tokio::test]
async fn r3_m2_c2d_clear_takes_effect_immediately_and_does_not_double_clear_new_words() {
    let (base_url, srv_state, entered_get, release_get, srv) = spawn_r3_mem_server();

    let tmp = TmpDir::new("r3-c2d");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);
    let core = make_core(tmp.path());
    sign_in(&core, 22, true);
    keytao_core::memory_mailbox::set_enabled(&root, true).unwrap();
    seed_habit(&root, "旧甲", "旧乙");
    seed_words_cache(&core, &[("mem_dict", "a", "旧学习词", 4)]);
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 1000, false)
        .await
        .unwrap();

    // Hold sync_lock with a slow sync.
    srv_state.lock().unwrap().hold_next_get = true;
    let c_sync = core.clone();
    let h_sync = host.clone();
    let u_sync = base_url.clone();
    let sync_task = tokio::spawn(async move {
        let _ = sync_input_memory_at(&c_sync, h_sync, true, &u_sync, 1000, false).await;
    });
    entered_get.notified().await;

    let c_clr = core.clone();
    let h_clr = host.clone();
    let u_clr = base_url.clone();
    let clr_task =
        tokio::spawn(async move { clear_input_memory_at(&c_clr, h_clr, &u_clr, true).await });
    for _ in 0..80 {
        if keytao_core::memory_mailbox::clear_exists(&root) {
            break;
        }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    let cut_mark = unix_now_secs();
    let tok1 = keytao_core::memory_mailbox::read_clear_token(&root);
    assert!(tok1.is_some(), "clear marker must be written at once");

    // Clear must have ALREADY taken effect locally while the slow sync is still running!
    assert_eq!(
        HabitStore::count_on_disk(&root, unix_now_secs()),
        0,
        "old habits must be cleared immediately while slow sync still holds sync_lock"
    );
    assert_eq!(
        read_words_cache_count(&core),
        0,
        "old words cache must be cleared immediately while slow sync still holds sync_lock"
    );

    // Simulate IME consuming clear #1 immediately, then user learns a NEW habit in the
    // next second (strictly after `cut`).
    keytao_core::memory_mailbox::remove_clear_if_matches(&root, tok1.as_deref().unwrap());
    while unix_now_secs() <= cut_mark {
        tokio::time::sleep(std::time::Duration::from_millis(25)).await;
    }
    seed_habit(&root, "新词甲", "新词乙");
    assert_eq!(HabitStore::count_on_disk(&root, unix_now_secs()), 1);

    // Release slow sync -> clear_input_memory_at resumes step 4 & 5.
    release_get.notify_one();
    let _ = sync_task.await;
    let clr_state = clr_task.await.unwrap().unwrap();
    srv.abort();

    assert_eq!(clr_state.error, None);
    assert_eq!(srv_state.lock().unwrap().deletes, 1);
    assert!(
        !keytao_core::memory_mailbox::clear_exists(&root),
        "must NOT write a second .keytao-memory/clear marker after sync_lock"
    );
    assert_eq!(
        HabitStore::count_on_disk(&root, unix_now_secs()),
        1,
        "new habit learned after clear #1 must survive step 4"
    );
}

/// A clear belongs to the account that asked for it, also when another one signs in
/// while the clear still waits for a running sync.
#[tokio::test]
async fn waiting_clear_never_deletes_the_cloud_copy_of_the_next_account() {
    let (base_url, srv_state, _entered, _release, srv) = spawn_r3_mem_server();
    let tmp = TmpDir::new("clear-next-account");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let core = make_core(tmp.path());
    sign_in(&core, 22, true);
    keytao_core::memory_mailbox::set_enabled(&root, true).unwrap();

    let _ = sync_input_memory_at(&core, ReviewHost::new(&root), true, &base_url, 1000, false).await;

    let running_sync = core.input_memory.sync_lock.lock().await;
    let (c, h, u) = (core.clone(), ReviewHost::new(&root), base_url.clone());
    let clear = tokio::spawn(async move { clear_input_memory_at(&c, h, &u, true).await });
    while !keytao_core::memory_mailbox::clear_exists(&root) {
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    let state_file = core.env().data_dir.join(MEMORY_STATE_FILE);
    let mut state: serde_json::Value =
        serde_json::from_slice(&fs::read(&state_file).unwrap()).unwrap();
    let mut next = state["accounts"]["22"].clone();
    next["pendingClear"] = false.into();
    next["cloudCount"] = 3.into();
    state["accounts"]["42"] = next;
    fs::write(&state_file, state.to_string()).unwrap();
    sign_in(&core, 42, true);
    drop(running_sync);
    clear.await.unwrap().unwrap();
    srv.abort();

    assert_eq!(srv_state.lock().unwrap().deletes, 0);
}

/// R3-M3 (C3C): Unwritable root when `.keytao-memory/on` is missing must surface the
/// error, ask nothing from the server, record `SYNC_RETRY_INTERVAL_SECS` (60 s), and
/// apply the remote clear once the folder becomes writable again.
#[cfg(unix)]
#[tokio::test]
async fn r3_m3_c3c_unwritable_root_without_on_marker_surfaces_error_and_retries_after_minute() {
    use std::os::unix::fs::PermissionsExt;

    let mut clock_ms = 0u64;
    let cleared_ms = advance_clock_ms(&mut clock_ms) + 60_000;
    let server_hits = Arc::new(AtomicUsize::new(0));
    let puts = Arc::new(AtomicUsize::new(0));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let hits_cl = server_hits.clone();
    let puts_cl = puts.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            hits_cl.fetch_add(1, Ordering::SeqCst);
            if method == "GET" && path == "/api/user/input-memory" {
                let resp = serde_json::json!({
                    "revision": 5,
                    "count": 0,
                    "bytes": 0,
                    "updatedAt": "2027-01-01T00:00:00Z",
                    "clearedAt": cleared_ms,
                    "limit": 2000,
                    "allowed": 2000
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "PUT" && path == "/api/user/input-memory/content" {
                puts_cl.fetch_add(1, Ordering::SeqCst);
                write_http_resp(&mut s, 500, "text/plain", &[], b"must not upload").await;
            }
        }
    });

    let tmp = TmpDir::new("r3-c3c");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);
    let core = make_core(tmp.path());
    sign_in(&core, 33, true);
    seed_habit(&root, "无标甲", "无标乙");

    // Make `root` non-writable BEFORE `.keytao-memory/on` exists.
    fs::set_permissions(&root, fs::Permissions::from_mode(0o500)).unwrap();

    let st_ro = sync_input_memory_at(&core, host.clone(), true, &base_url, 1000, true)
        .await
        .unwrap();
    let seen_ro = fs::read_to_string(core.env().data_dir.join(MEMORY_STATE_FILE))
        .unwrap_or_default()
        .contains("lastSeenClearedAt");
    let habits_ro = HabitStore::count_on_disk(&root, unix_now_secs());
    let cooldown_ro = core
        .input_memory
        .last_sync_attempt
        .lock()
        .unwrap()
        .get(&33)
        .copied();
    let hits_while_ro = server_hits.load(Ordering::SeqCst);

    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();

    assert!(
        st_ro.error.is_some(),
        "unwritable root without `on` marker must surface an error"
    );
    assert_eq!(
        hits_while_ro, 0,
        "must ask nothing from the server when `on` marker cannot be written"
    );
    assert!(!seen_ro);
    assert_eq!(habits_ro, 1);
    assert_eq!(
        cooldown_ro.map(|(_, interval)| interval),
        Some(crate::input_memory::SYNC_RETRY_INTERVAL_SECS),
        "failed sync must retry after SYNC_RETRY_INTERVAL_SECS (60 s)"
    );

    // Once writable again, next sync succeeds and applies the remote clear.
    let st_ok = sync_input_memory_at(&core, host.clone(), true, &base_url, 1000, true)
        .await
        .unwrap();
    srv.abort();
    assert_eq!(st_ok.error, None);
    assert_eq!(HabitStore::count_on_disk(&root, unix_now_secs()), 0);
    assert!(keytao_core::memory_mailbox::clear_exists(&root));
    assert_eq!(puts.load(Ordering::SeqCst), 0);
}

/// R3-M3 (C3D): When `flush_pending_clear` fails while `.keytao-memory/clear` is still
/// on disk (IME has not consumed it yet), `sync_input_memory_at` must surface the error
/// rather than hiding it behind `can_publish_memory`.
#[tokio::test]
async fn r3_m3_c3d_failed_pending_clear_delete_with_clear_marker_surfaces_error() {
    let fail_delete = Arc::new(AtomicBool::new(true));
    let clock = Arc::new(Mutex::new(0u64));
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let fdel_cl = fail_delete.clone();
    let clk_cl = clock.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                let resp = serde_json::json!({
                    "revision": 5,
                    "count": 0,
                    "bytes": 0,
                    "updatedAt": "2027-01-01T00:00:00Z",
                    "clearedAt": serde_json::Value::Null,
                    "limit": 2000,
                    "allowed": 2000
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "DELETE" && path == "/api/user/input-memory" {
                if fdel_cl.load(Ordering::SeqCst) {
                    write_http_resp(&mut s, 500, "text/plain", &[], b"server err").await;
                } else {
                    let now_ms = advance_clock_ms(&mut clk_cl.lock().unwrap());
                    let resp = serde_json::json!({
                        "revision": 6,
                        "count": 0,
                        "bytes": 0,
                        "updatedAt": "2027-01-01T00:01:00Z",
                        "clearedAt": now_ms,
                        "limit": 2000,
                        "allowed": 2000
                    })
                    .to_string();
                    write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
                }
            }
        }
    });

    let tmp = TmpDir::new("r3-c3d");
    let root = tmp.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = ReviewHost::new(&root);
    let core = make_core(tmp.path());
    sign_in(&core, 34, true);
    keytao_core::memory_mailbox::set_enabled(&root, true).unwrap();

    // Failing clear writes `.keytao-memory/clear` and sets `pending_clear = true`.
    let st_clr = clear_input_memory_at(&core, host.clone(), &base_url, true)
        .await
        .unwrap();
    assert!(keytao_core::memory_mailbox::clear_exists(&root));
    assert!(st_clr.error.is_some());

    // Sync while `.keytao-memory/clear` is still on disk and DELETE returns 500.
    let st_sync = sync_input_memory_at(&core, host.clone(), true, &base_url, 1000, true)
        .await
        .unwrap();
    assert!(
        st_sync.error.is_some(),
        "pending_clear DELETE failure must be shown even while .keytao-memory/clear exists"
    );

    // Server recovers -> sync succeeds and clears the error.
    fail_delete.store(false, Ordering::SeqCst);
    let st_ok = sync_input_memory_at(&core, host.clone(), true, &base_url, 1000, true)
        .await
        .unwrap();
    srv.abort();
    assert_eq!(st_ok.error, None);
}

/// R3 Small 1: Errors from `DELETE` in `clear_input_memory_at` and in the
/// `has_pending_clear && !can_sync_now` branch of `sync_input_memory_at` must NOT be
/// written into `last_error` if the account signed out or switched while in flight.
#[tokio::test]
async fn r3_small1_delete_error_not_written_after_account_signout_or_switch() {
    let entered_del = Arc::new(Notify::new());
    let release_del = Arc::new(Notify::new());

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let ent_cl = entered_del.clone();
    let rel_cl = release_del.clone();
    let srv = tokio::spawn(async move {
        loop {
            let Ok((mut s, _)) = listener.accept().await else {
                break;
            };
            let (method, path, _body) = read_http_req(&mut s).await;
            if method == "GET" && path == "/api/user/input-memory" {
                let resp = serde_json::json!({
                    "revision": 1,
                    "count": 0,
                    "bytes": 0,
                    "updatedAt": "2027-01-01T00:00:00Z",
                    "clearedAt": serde_json::Value::Null,
                    "limit": 2000,
                    "allowed": 2000
                })
                .to_string();
                write_http_resp(&mut s, 200, "application/json", &[], resp.as_bytes()).await;
            } else if method == "DELETE" && path == "/api/user/input-memory" {
                ent_cl.notify_one();
                rel_cl.notified().await;
                write_http_resp(&mut s, 500, "text/plain", &[], b"boom").await;
            }
        }
    });

    // Case A: Account switches while `clear_input_memory_at` DELETE is in flight.
    {
        let tmp = TmpDir::new("r3-s1-clear");
        let root = tmp.path().join("root");
        fs::create_dir_all(&root).unwrap();
        let host = ReviewHost::new(&root);
        let core = make_core(tmp.path());
        sign_in(&core, 41, true);

        let c_clr = core.clone();
        let h_clr = host.clone();
        let u_clr = base_url.clone();
        let task =
            tokio::spawn(async move { clear_input_memory_at(&c_clr, h_clr, &u_clr, false).await });
        entered_del.notified().await;

        // Switch to account 42 while account 41's DELETE is in flight.
        core.clear_auth().unwrap();
        sign_in(&core, 42, true);
        release_del.notify_one();
        let _ = task.await.unwrap().unwrap();

        let st_42 = get_input_memory_state(&core, host).unwrap();
        assert_eq!(
            st_42.error, None,
            "stale DELETE error from account 41 must not be written after switching to account 42"
        );
    }

    // Case B: Account signs out while `sync_input_memory_at` (`has_pending_clear && !can_sync_now`) DELETE is in flight.
    {
        let tmp = TmpDir::new("r3-s1-pending");
        let root = tmp.path().join("root");
        fs::create_dir_all(&root).unwrap();
        let host = ReviewHost::new(&root);
        let core = make_core(tmp.path());
        sign_in(&core, 43, false);
        fs::write(
            core.env().data_dir.join(MEMORY_STATE_FILE),
            serde_json::json!({
                "version": 1,
                "consents": { "43": "yes" },
                "accounts": { "43": { "pendingClear": true } }
            })
            .to_string(),
        )
        .unwrap();

        let c_sync = core.clone();
        let h_sync = host.clone();
        let u_sync = base_url.clone();
        let task = tokio::spawn(async move {
            sync_input_memory_at(&c_sync, h_sync, false, &u_sync, 1000, false).await
        });
        entered_del.notified().await;

        // Sign out while account 43's pending DELETE is in flight.
        core.clear_auth().unwrap();
        release_del.notify_one();
        let _ = task.await.unwrap().unwrap();

        let st_out = get_input_memory_state(&core, host).unwrap();
        assert_eq!(
            st_out.error, None,
            "stale pending DELETE error from account 43 must not be written after sign-out"
        );
    }

    srv.abort();
}
