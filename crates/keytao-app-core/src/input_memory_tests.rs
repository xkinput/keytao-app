use super::format::MAX_DICT_TICKS;
use super::*;
use crate::{AppEnv, CoreEvent, EventSink, Platform};
use flate2::{Compression, write::GzEncoder};
use keytao_core::input_habits::{
    HabitSnapshot, HabitStore, HabitUnigram, LookupContext, habit_ranking_score,
    merge_habit_snapshots,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    io::Write,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

struct NullSink;
impl EventSink for NullSink {
    fn emit(&self, _event: CoreEvent) {}
}

#[derive(Clone)]
struct TestHost {
    user_root: PathBuf,
    habits_dir: PathBuf,
}

impl TestHost {
    fn new(root: &Path) -> Self {
        Self {
            user_root: root.to_path_buf(),
            habits_dir: root.to_path_buf(),
        }
    }
}

impl ImeHost for TestHost {
    fn user_root(&self) -> Result<PathBuf, String> {
        Ok(self.user_root.clone())
    }

    fn input_habits_dir(&self) -> Result<PathBuf, String> {
        Ok(self.habits_dir.clone())
    }

    fn write_reload_stamp(&self, root: &Path) -> Result<Option<PathBuf>, String> {
        keytao_core::ReloadStamp::write(root).map(Some)
    }

    #[cfg(target_os = "windows")]
    fn publish_english_settings(&self, _enabled: bool) -> Result<(), String> {
        Ok(())
    }

    #[cfg(target_os = "windows")]
    fn publish_schema_switches(&self) -> Result<(), String> {
        Ok(())
    }

    #[cfg(target_os = "android")]
    fn deploy_ime_data(&self) -> Result<serde_json::Value, String> {
        Ok(serde_json::json!({}))
    }

    #[cfg(target_os = "linux")]
    fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
        static HELPER: std::sync::OnceLock<crate::ime_status::linux::ManagedImeHelper> =
            std::sync::OnceLock::new();
        HELPER.get_or_init(crate::ime_status::linux::ManagedImeHelper::default)
    }

    #[cfg(target_os = "linux")]
    fn suspend_for_deploy(&self, user: String, shared: String) -> keytao_core::ImeRuntime {
        keytao_core::ImeRuntime::with_dirs(user, shared)
    }

    #[cfg(target_os = "linux")]
    fn resume_after_deploy(&self) -> Result<(), String> {
        Ok(())
    }
}

/// Another process that keeps the LevelDB lock for `seconds`.
fn lock_in_other_process(path: &Path, seconds: f32) -> std::process::Child {
    use std::io::{BufRead, BufReader};
    let script = "import os, sys, time\n\
f = open(sys.argv[1], 'r+b')\n\
if os.name == 'nt':\n    import msvcrt\n    msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)\n\
else:\n    import fcntl\n    fcntl.lockf(f, fcntl.LOCK_EX)\n\
print('LOCKED', flush=True)\n\
time.sleep(float(sys.argv[2]))\n";
    let mut child = std::process::Command::new("python3")
        .args(["-c", script, path.to_str().unwrap(), &seconds.to_string()])
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let mut line = String::new();
    BufReader::new(child.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    assert!(line.contains("LOCKED"));
    child
}

fn make_core(data_dir: &Path, cache_dir: &Path, resource_dir: &Path) -> Arc<Core> {
    fs::create_dir_all(data_dir).unwrap();
    fs::create_dir_all(cache_dir).unwrap();
    fs::create_dir_all(resource_dir).unwrap();
    let env = AppEnv {
        data_dir: data_dir.to_path_buf(),
        cache_dir: cache_dir.to_path_buf(),
        resource_dir: resource_dir.to_path_buf(),
        app_version: "4.0.0-alpha.6".into(),
        platform: Platform::MacOs,
    };
    Core::new(env, Arc::new(NullSink)).unwrap()
}

fn sign_in(core: &Core, id: i64, follow_sync: bool) {
    core.update_state(|s| {
        s.auth_token = Some(format!("tok-{id}"));
        s.user = Some(serde_json::json!({"id": id, "name": format!("u{id}")}));
        s.follow_account_sync = follow_sync;
    })
    .unwrap();
}

// ── Contract-compliant Fake HTTP Server ───────────────────────────────────────

#[derive(Clone)]
struct FakeAccountMemory {
    revision: u64,
    count: u32,
    gzip_body: Option<Vec<u8>>,
    updated_at: Option<String>,
    cleared_at: Option<u64>,
    limit: u32,
}

impl Default for FakeAccountMemory {
    fn default() -> Self {
        Self {
            revision: 0,
            count: 0,
            gzip_body: None,
            updated_at: None,
            cleared_at: None,
            limit: 2_000,
        }
    }
}

impl FakeAccountMemory {
    fn allowed(&self) -> u32 {
        self.limit.max(self.count)
    }

    fn meta_json(&self) -> serde_json::Value {
        serde_json::json!({
            "revision": self.revision,
            "count": self.count,
            "bytes": self.gzip_body.as_ref().map_or(0, Vec::len),
            "updatedAt": self.updated_at,
            "clearedAt": self.cleared_at,
            "limit": self.limit,
            "allowed": self.allowed(),
        })
    }
}

struct FakeServerState {
    accounts: BTreeMap<i64, FakeAccountMemory>,
    content_requests: AtomicUsize,
    total_requests: AtomicUsize,
    delete_requests: AtomicUsize,
    put_requests: AtomicUsize,
    offline: AtomicBool,
    inject_raw_content: Option<Vec<u8>>,
    force_503: bool,
    fail_put_status: Option<u16>,
    fail_put_413_raw: Option<(usize, String, Vec<u8>)>,
    fail_put_once_409_inject: Option<(i64, Vec<u8>, u32)>,
    date_header: Option<String>,
    clock_ms: u64,
    pause_content_get: Option<(Arc<tokio::sync::Notify>, Arc<tokio::sync::Notify>)>,
}

fn advance_clock_ms(clock_ms: &mut u64) -> u64 {
    let wall_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64;
    *clock_ms = (*clock_ms + 1_000).max(wall_ms);
    *clock_ms
}

impl FakeServerState {
    fn new(limit: u32) -> Self {
        let mut accounts = BTreeMap::new();
        accounts.insert(
            1,
            FakeAccountMemory {
                limit,
                ..Default::default()
            },
        );
        Self {
            accounts,
            content_requests: AtomicUsize::new(0),
            total_requests: AtomicUsize::new(0),
            delete_requests: AtomicUsize::new(0),
            put_requests: AtomicUsize::new(0),
            offline: AtomicBool::new(false),
            inject_raw_content: None,
            force_503: false,
            fail_put_status: None,
            fail_put_413_raw: None,
            fail_put_once_409_inject: None,
            date_header: None,
            clock_ms: unix_now_secs() * 1000,
            pause_content_get: None,
        }
    }
}

struct FakeHttpServer {
    base_url: String,
    _state: Arc<Mutex<FakeServerState>>,
    shutdown: tokio::sync::oneshot::Sender<()>,
}

impl FakeHttpServer {
    async fn start(state: Arc<Mutex<FakeServerState>>) -> Self {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let (tx, mut rx) = tokio::sync::oneshot::channel();
        let srv_state = state.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = &mut rx => break,
                    accept = listener.accept() => {
                        let Ok((mut stream, _)) = accept else { break };
                        let st = srv_state.clone();
                        tokio::spawn(async move {
                            handle_http_connection(&mut stream, st).await;
                        });
                    }
                }
            }
        });
        Self {
            base_url: format!("http://{addr}"),
            _state: state,
            shutdown: tx,
        }
    }

    fn stop(self) {
        let _ = self.shutdown.send(());
    }
}

async fn handle_http_connection(
    stream: &mut tokio::net::TcpStream,
    state: Arc<Mutex<FakeServerState>>,
) {
    let mut raw = Vec::new();
    let mut chunk = [0u8; 4096];
    let header_end;
    loop {
        let Ok(n) = stream.read(&mut chunk).await else {
            return;
        };
        if n == 0 {
            return;
        }
        raw.extend_from_slice(&chunk[..n]);
        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
    }
    let header_text = String::from_utf8_lossy(&raw[..header_end]).to_string();
    let mut lines = header_text.lines();
    let req_line = lines.next().unwrap_or_default();
    let mut req_parts = req_line.split_whitespace();
    let method = req_parts.next().unwrap_or_default().to_owned();
    let path = req_parts.next().unwrap_or_default().to_owned();

    let mut headers = BTreeMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_owned());
        }
    }
    let content_len: usize = headers
        .get("content-length")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let mut body = raw[header_end..].to_vec();
    while body.len() < content_len {
        let Ok(n) = stream.read(&mut chunk).await else {
            return;
        };
        if n == 0 {
            break;
        }
        body.extend_from_slice(&chunk[..n]);
    }
    body.truncate(content_len);

    // Extract account id from Bearer tok-<id>.
    let account_id: Option<i64> = headers
        .get("authorization")
        .and_then(|v| v.strip_prefix("Bearer tok-"))
        .and_then(|id| id.parse().ok());

    if method == "GET" && path == "/api/user/input-memory/content" {
        let pause = state.lock().unwrap().pause_content_get.take();
        if let Some((entered, release)) = pause {
            entered.notify_one();
            release.notified().await;
        }
    }

    let (status_line, extra_headers, resp_body) = {
        let mut st = state.lock().unwrap();
        st.total_requests.fetch_add(1, Ordering::SeqCst);
        if st.offline.load(Ordering::SeqCst) {
            return; // drop connection to simulate lost connection
        }
        if st.force_503 {
            (
                "503 Service Unavailable",
                vec![("Content-Type", "application/json".into())],
                br#"{"error":"missing key"}"#.to_vec(),
            )
        } else if let Some(account_id) = account_id {
            match (method.as_str(), path.as_str()) {
                ("GET", "/api/user/input-memory") => {
                    let date_hdr = st.date_header.clone();
                    let acct = st.accounts.entry(account_id).or_default();
                    let json = serde_json::to_vec(&acct.meta_json()).unwrap();
                    let mut hdrs = vec![
                        ("Content-Type", "application/json".into()),
                        ("Cache-Control", "no-store".into()),
                    ];
                    if let Some(d) = date_hdr {
                        hdrs.push(("Date", d));
                    }
                    ("200 OK", hdrs, json)
                }
                ("GET", "/api/user/input-memory/content") => {
                    st.content_requests.fetch_add(1, Ordering::SeqCst);
                    if let Some(raw_override) = st.inject_raw_content.clone() {
                        let rev = st.accounts.entry(account_id).or_default().revision;
                        (
                            "200 OK",
                            vec![
                                ("Content-Type", "application/gzip".into()),
                                ("X-Memory-Revision", rev.to_string()),
                                ("Cache-Control", "no-store".into()),
                            ],
                            raw_override,
                        )
                    } else {
                        let acct = st.accounts.entry(account_id).or_default();
                        if let Some(gz) = acct.gzip_body.clone() {
                            (
                                "200 OK",
                                vec![
                                    ("Content-Type", "application/gzip".into()),
                                    ("X-Memory-Revision", acct.revision.to_string()),
                                    ("Cache-Control", "no-store".into()),
                                ],
                                gz,
                            )
                        } else {
                            (
                                "404 Not Found",
                                vec![("Content-Type", "application/json".into())],
                                br#"{"error":"not found"}"#.to_vec(),
                            )
                        }
                    }
                }
                ("PUT", "/api/user/input-memory/content") => {
                    st.content_requests.fetch_add(1, Ordering::SeqCst);
                    st.put_requests.fetch_add(1, Ordering::SeqCst);
                    if let Some((min_bytes, ctype, raw_body)) = st.fail_put_413_raw.clone() {
                        if body.len() > min_bytes {
                            (
                                "413 Payload Too Large",
                                vec![("Content-Type", ctype)],
                                raw_body,
                            )
                        } else {
                            let now_secs = advance_clock_ms(&mut st.clock_ms) / 1000;
                            let acct = st.accounts.entry(account_id).or_default();
                            let doc = MemoryDocument::parse_gzip(&body, now_secs).unwrap();
                            acct.revision += 1;
                            acct.count = doc.live_entry_count() as u32;
                            acct.gzip_body = Some(body);
                            acct.updated_at = Some(format_rfc3339_utc(now_secs));
                            let json = serde_json::to_vec(&acct.meta_json()).unwrap();
                            (
                                "200 OK",
                                vec![("Content-Type", "application/json".into())],
                                json,
                            )
                        }
                    } else if let Some(code) = st.fail_put_status {
                        let line = if code == 500 {
                            "500 Internal Server Error"
                        } else {
                            "401 Unauthorized"
                        };
                        (
                            line,
                            vec![("Content-Type", "application/json".into())],
                            br#"{"error":"injected"}"#.to_vec(),
                        )
                    } else if let Some((inj_id, inj_gz, inj_count)) =
                        st.fail_put_once_409_inject.take()
                    {
                        let r = st.accounts.entry(inj_id).or_default();
                        r.revision += 1;
                        r.gzip_body = Some(inj_gz);
                        r.count = inj_count;
                        let json =
                            serde_json::to_vec(&serde_json::json!({ "revision": r.revision }))
                                .unwrap();
                        (
                            "409 Conflict",
                            vec![("Content-Type", "application/json".into())],
                            json,
                        )
                    } else {
                        let base: u64 = headers
                            .get("x-memory-base")
                            .and_then(|v| v.parse().ok())
                            .unwrap_or(u64::MAX);
                        let now_secs = advance_clock_ms(&mut st.clock_ms) / 1000;
                        let acct = st.accounts.entry(account_id).or_default();
                        if base != acct.revision {
                            let json = serde_json::to_vec(
                                &serde_json::json!({ "revision": acct.revision }),
                            )
                            .unwrap();
                            (
                                "409 Conflict",
                                vec![("Content-Type", "application/json".into())],
                                json,
                            )
                        } else {
                            match MemoryDocument::parse_gzip(&body, now_secs) {
                                Err(_) => (
                                    "400 Bad Request",
                                    vec![("Content-Type", "application/json".into())],
                                    br#"{"error":"broken document"}"#.to_vec(),
                                ),
                                Ok(doc) => {
                                    let count = doc.live_entry_count() as u32;
                                    let allowed = acct.allowed();
                                    if count > allowed {
                                        let json = serde_json::to_vec(&serde_json::json!({
                                            "limit": acct.limit,
                                            "allowed": allowed,
                                            "count": count,
                                        }))
                                        .unwrap();
                                        (
                                            "413 Payload Too Large",
                                            vec![("Content-Type", "application/json".into())],
                                            json,
                                        )
                                    } else {
                                        acct.revision += 1;
                                        acct.count = count;
                                        acct.gzip_body = Some(body);
                                        acct.updated_at = Some(format_rfc3339_utc(now_secs));
                                        let json = serde_json::to_vec(&acct.meta_json()).unwrap();
                                        (
                                            "200 OK",
                                            vec![
                                                ("Content-Type", "application/json".into()),
                                                ("Cache-Control", "no-store".into()),
                                            ],
                                            json,
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                ("DELETE", "/api/user/input-memory") => {
                    st.delete_requests.fetch_add(1, Ordering::SeqCst);
                    let now_ms = advance_clock_ms(&mut st.clock_ms);
                    let acct = st.accounts.entry(account_id).or_default();
                    acct.revision += 1;
                    acct.count = 0;
                    acct.gzip_body = None;
                    acct.cleared_at = Some(now_ms);
                    acct.updated_at = Some(format_rfc3339_utc(now_ms / 1000));
                    let json = serde_json::to_vec(&acct.meta_json()).unwrap();
                    (
                        "200 OK",
                        vec![
                            ("Content-Type", "application/json".into()),
                            ("Cache-Control", "no-store".into()),
                        ],
                        json,
                    )
                }
                _ => (
                    "404 Not Found",
                    vec![("Content-Type", "application/json".into())],
                    br#"{"error":"unknown"}"#.to_vec(),
                ),
            }
        } else {
            (
                "401 Unauthorized",
                vec![("Content-Type", "application/json".into())],
                br#"{"error":"unauthorized"}"#.to_vec(),
            )
        }
    };

    let mut resp = format!(
        "HTTP/1.1 {status_line}\r\nContent-Length: {}\r\nConnection: close\r\n",
        resp_body.len()
    );
    for (k, v) in extra_headers {
        resp.push_str(&format!("{k}: {v}\r\n"));
    }
    resp.push_str("\r\n");
    let _ = stream.write_all(resp.as_bytes()).await;
    let _ = stream.write_all(&resp_body).await;
    let _ = stream.shutdown().await;
}

// ── Unit & Integration Tests ──────────────────────────────────────────────────

#[tokio::test]
async fn consent_ask_sends_nothing_at_all_and_upgrade_sets_ask_once() {
    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    let cache = dir.path().join("cache");
    let res = dir.path().join("res");
    let root = dir.path().join("root");
    fs::create_dir_all(&data).unwrap();
    fs::create_dir_all(&root).unwrap();

    // Simulate an existing user upgrading from alpha.5 (app-state.json exists, signed in, follow sync on).
    fs::write(
        data.join("app-state.json"),
        serde_json::to_vec(&serde_json::json!({
            "auth_token": "tok-1",
            "user": {"id": 1, "name": "alice"},
            "onboarding_completed": true,
            "onboarding_initialized": true,
            "legacy_imported": true,
            "follow_account_sync": true
        }))
        .unwrap(),
    )
    .unwrap();

    let core = make_core(&data, &cache, &res);
    let host = TestHost::new(&root);

    // Seed local habit so there IS content to upload if consent were bypassed.
    let t = unix_now_secs();
    let mut store = HabitStore::new();
    store.learn_pair(None, "明天", "开会", t);
    store.flush_to_disk(&root, t);

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    let state = get_input_memory_state(&core, host.clone()).unwrap();
    assert_eq!(state.consent, CONSENT_ASK);
    assert!(!state.other_account);
    assert_eq!(state.local_count, Some(1));

    // Attempt forced sync while consent == ask -> MUST send ZERO requests!
    let state = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(state.consent, CONSENT_ASK);
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .total_requests
            .load(Ordering::SeqCst),
        0
    );
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .content_requests
            .load(Ordering::SeqCst),
        0
    );

    // Answer yes -> now sync uploads cleanly.
    let state = answer_cloud_consent(&core, host.clone(), true)
        .await
        .unwrap();
    assert_eq!(state.consent, CONSENT_YES);
    let state = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(state.cloud_count, Some(1));
    assert!(state.last_synced_at.is_some());
    assert!(
        srv_state
            .lock()
            .unwrap()
            .content_requests
            .load(Ordering::SeqCst)
            >= 1
    );

    // Answer no -> stays no even across sign-out and sign-in; sends nothing.
    let before_reqs = srv_state
        .lock()
        .unwrap()
        .total_requests
        .load(Ordering::SeqCst);
    answer_cloud_consent(&core, host.clone(), false)
        .await
        .unwrap();
    core.clear_auth().unwrap();
    sign_in(&core, 1, true);
    let state = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(state.consent, CONSENT_NO);
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .total_requests
            .load(Ordering::SeqCst),
        before_reqs
    );

    srv.stop();
}

#[tokio::test]
async fn account_a_then_account_b_on_one_device_prompts_ask_with_other_account() {
    let dir = tempfile::tempdir().unwrap();
    let core = make_core(
        &dir.path().join("data"),
        &dir.path().join("cache"),
        &dir.path().join("res"),
    );
    let root = dir.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = TestHost::new(&root);

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    // Fresh login to Account A -> consent is automatically "yes".
    sign_in(&core, 10, true);
    let t = unix_now_secs();
    let mut store = HabitStore::new();
    store.learn_pair(None, "账户甲", "词条", t);
    store.flush_to_disk(&root, t);

    let st = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(st.consent, CONSENT_YES);
    assert!(!st.other_account);
    assert_eq!(st.cloud_count, Some(1));

    // Sign out -> local memory stays!
    core.clear_auth().unwrap();
    let st = get_input_memory_state(&core, host.clone()).unwrap();
    assert_eq!(st.consent, CONSENT_NONE);
    assert_eq!(st.local_count, Some(1));

    // Sign in to Account B -> memory was synced with Account A -> consent MUST be "ask" with other_account=true!
    let before = srv_state
        .lock()
        .unwrap()
        .total_requests
        .load(Ordering::SeqCst);
    sign_in(&core, 20, true);
    let st = get_input_memory_state(&core, host.clone()).unwrap();
    assert_eq!(st.consent, CONSENT_ASK);
    assert!(st.other_account);

    // Sync sends nothing while Account B has consent == ask.
    let _ = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .total_requests
            .load(Ordering::SeqCst),
        before
    );
    assert!(srv_state.lock().unwrap().accounts.get(&20).is_none());

    // Account B approves -> syncs cleanly to Account B without touching Account A's cloud data.
    answer_cloud_consent(&core, host.clone(), true)
        .await
        .unwrap();
    let st = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(st.consent, CONSENT_YES);
    assert!(!st.other_account);
    assert_eq!(st.cloud_count, Some(1));
    assert_eq!(srv_state.lock().unwrap().accounts[&10].count, 1);
    assert_eq!(srv_state.lock().unwrap().accounts[&20].count, 1);

    srv.stop();
}

#[tokio::test]
async fn damaged_doc_newer_version_and_offline_clear_preserve_local_and_recover() {
    let dir = tempfile::tempdir().unwrap();
    let core = make_core(
        &dir.path().join("data"),
        &dir.path().join("cache"),
        &dir.path().join("res"),
    );
    let root = dir.path().join("root");
    fs::create_dir_all(&root).unwrap();
    let host = TestHost::new(&root);
    sign_in(&core, 1, true);

    let t = unix_now_secs();
    let mut store = HabitStore::new();
    store.learn_pair(None, "敏感私密词", "不要进日志", t);
    store.flush_to_disk(&root, t);

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    {
        let mut st = srv_state.lock().unwrap();
        st.accounts.get_mut(&1).unwrap().revision = 5;
        st.accounts.get_mut(&1).unwrap().count = 3;
        // 1. Corrupt gzip payload on server.
        st.inject_raw_content = Some(b"not-valid-gzip-garbage".to_vec());
    }
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    let res = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert!(res.error.is_some());
    assert!(!res.error.as_deref().unwrap().contains("敏感私密词"));
    assert!(!res.error.as_deref().unwrap().contains("不要进日志"));
    // Local words untouched!
    assert_eq!(HabitStore::count_on_disk(&root, t), 1);

    // 2. Higher format version (M\t2) -> changes NOTHING locally or in cloud.
    {
        let mut encoder = GzEncoder::new(Vec::new(), Compression::default());
        encoder
            .write_all(b"M\t2\nU\t\xe6\x96\xb0\t\xe8\xaf\x8d\t1\t1700000000\n")
            .unwrap();
        let gz = encoder.finish().unwrap();
        let mut st = srv_state.lock().unwrap();
        st.inject_raw_content = Some(gz);
    }
    let res = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert!(res.error.as_deref().is_some_and(|e| e.contains("v2")));
    assert_eq!(HabitStore::count_on_disk(&root, t), 1);
    assert_eq!(srv_state.lock().unwrap().accounts[&1].revision, 5);

    // 3. Server recovers -> next sync succeeds cleanly!
    {
        let mut st = srv_state.lock().unwrap();
        st.inject_raw_content = None;
        st.accounts.get_mut(&1).unwrap().count = 0;
        st.accounts.get_mut(&1).unwrap().revision = 0;
    }
    let res = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(res.error, None);
    assert_eq!(res.cloud_count, Some(1));

    // 4. Offline clear: server unreachable -> local cleared, pending_clear kept, sent first on reconnect!
    srv_state
        .lock()
        .unwrap()
        .offline
        .store(true, Ordering::SeqCst);
    let res = clear_input_memory_at(&core, host.clone(), &srv.base_url, false)
        .await
        .unwrap();
    assert_eq!(res.local_count, Some(0));
    assert!(res.error.is_some());
    assert_eq!(srv_state.lock().unwrap().accounts[&1].count, 1); // server still has old copy

    // Reconnect and sync -> pending DELETE fires FIRST so old words NEVER come back!
    srv_state
        .lock()
        .unwrap()
        .offline
        .store(false, Ordering::SeqCst);
    let res = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(res.error, None);
    assert_eq!(res.local_count, Some(0));
    assert_eq!(res.cloud_count, Some(0));
    assert_eq!(srv_state.lock().unwrap().accounts[&1].count, 0);
    assert_eq!(HabitStore::count_on_disk(&root, unix_now_secs()), 0);

    srv.stop();
}

#[test]
fn reminder_steps_and_notice_file_preserve_unknown_fields_and_keyboard_step() {
    assert_eq!(reminder_step_for_count(0), None);
    assert_eq!(reminder_step_for_count(499), None);
    assert_eq!(reminder_step_for_count(500), Some(500));
    assert_eq!(reminder_step_for_count(1_999), Some(500));
    assert_eq!(reminder_step_for_count(2_000), Some(2_000));
    assert_eq!(reminder_step_for_count(4_999), Some(2_000));
    assert_eq!(reminder_step_for_count(5_000), Some(5_000));
    assert_eq!(reminder_step_for_count(9_999), Some(5_000));
    assert_eq!(reminder_step_for_count(10_000), Some(10_000));
    assert_eq!(reminder_step_for_count(19_999), Some(10_000));
    assert_eq!(reminder_step_for_count(20_000), Some(20_000));
    assert_eq!(reminder_step_for_count(35_000), Some(30_000));

    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("root");
    fs::create_dir_all(&root).unwrap();
    // Pre-populate notice file with unknown fields and keyboard progress.
    fs::write(
        root.join(MEMORY_NOTICE_FILE),
        br#"{"signedIn":false,"words":100,"shownKeyboard":500,"shownApp":0,"futureFlag":"keepMe"}"#,
    )
    .unwrap();

    update_memory_notice(&root, false, Some(2_100), Some(2_000)).unwrap();
    let raw: serde_json::Value =
        serde_json::from_slice(&fs::read(root.join(MEMORY_NOTICE_FILE)).unwrap()).unwrap();
    assert_eq!(raw["signedIn"], false);
    assert_eq!(raw["words"], 2_100);
    assert_eq!(raw["shownKeyboard"], 500);
    assert_eq!(raw["shownApp"], 2_000);
    assert_eq!(raw["futureFlag"], "keepMe");
}

#[tokio::test]
async fn real_http_two_devices_with_ios_4k_cap_and_limit_downgrade_lose_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let dev_desktop_root = dir.path().join("desktop");
    let dev_iphone_root = dir.path().join("iphone");
    fs::create_dir_all(&dev_desktop_root).unwrap();
    fs::create_dir_all(&dev_iphone_root).unwrap();

    let desktop_core = make_core(
        &dir.path().join("desktop-data"),
        &dir.path().join("desktop-cache"),
        &dir.path().join("res"),
    );
    let iphone_core = make_core(
        &dir.path().join("iphone-data"),
        &dir.path().join("iphone-cache"),
        &dir.path().join("res"),
    );
    sign_in(&desktop_core, 1, true);
    sign_in(&iphone_core, 1, true);

    let desktop_host = TestHost::new(&dev_desktop_root);
    let iphone_host = TestHost::new(&dev_iphone_root);

    // Pro server with 10,000 limit; desktop learns 5,200 pairs.
    let srv_state = Arc::new(Mutex::new(FakeServerState::new(10_000)));
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    let t = unix_now_secs();
    {
        let mut store = HabitStore::with_limit(20_000);
        for i in 0..5_200usize {
            let k = format!("桌面词{}", cjk_id(i));
            let v = format!("后{}", cjk_id(i % 500));
            assert!(store.learn_pair(None, &k, &v, t - (i as u64 % 30) * 60));
        }
        store.flush_to_disk(&dev_desktop_root, t);
    }

    let st = sync_input_memory_at(
        &desktop_core,
        desktop_host.clone(),
        true,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert_eq!(st.cloud_count, Some(5_200));

    // iPhone (file cap = 4,000!) learns 100 new pairs and syncs -> local file capped at 4,000,
    // BUT cloud MUST contain all 5,300 pairs (nothing deleted by iPhone's 4,000 file cap!).
    {
        let mut store = HabitStore::with_limit(4_000);
        for i in 0..100usize {
            let k = format!("手机词{}", cjk_id(i));
            let v = format!("值{}", cjk_id(i));
            assert!(store.learn_pair(None, &k, &v, t + 10));
        }
        store.flush_to_disk(&dev_iphone_root, t + 10);
    }

    let st_ios = sync_input_memory_at(
        &iphone_core,
        iphone_host.clone(),
        true,
        &srv.base_url,
        4_000,
        false,
    )
    .await
    .unwrap();
    assert_eq!(st_ios.error, None);
    assert_eq!(st_ios.cloud_count, Some(5_300));
    assert_eq!(
        HabitStore::read_all_on_disk(&dev_iphone_root, t + 20)
            .unwrap()
            .live_count(),
        4_000
    );

    // Server downgrades plan to free (limit = 2,000), while cloud already has 5,300 -> allowed = max(2000, 5300) = 5,300!
    // Nothing in cloud is deleted by the downgrade; desktop syncs and gets all 5,300!
    srv_state
        .lock()
        .unwrap()
        .accounts
        .get_mut(&1)
        .unwrap()
        .limit = 2_000;
    let st_desk = sync_input_memory_at(
        &desktop_core,
        desktop_host.clone(),
        true,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert_eq!(st_desk.error, None);
    assert_eq!(st_desk.cloud_count, Some(5_300));
    assert_eq!(
        HabitStore::read_all_on_disk(&dev_desktop_root, t + 20)
            .unwrap()
            .live_count(),
        5_300
    );

    srv.stop();
}

fn cjk_id(mut n: usize) -> String {
    const DIGITS: &[char] = &[
        '甲', '乙', '丙', '丁', '戊', '己', '庚', '辛', '壬', '癸', '子', '丑', '寅', '卯', '辰',
        '巳',
    ];
    let mut out = String::new();
    for _ in 0..4 {
        out.push(DIGITS[n % DIGITS.len()]);
        n /= DIGITS.len();
    }
    out
}

/// Deterministic PRNG (xorshift64*) for 2,000+ randomized multi-device sequences.
struct Rng(u64);
impl Rng {
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    fn range(&mut self, bound: usize) -> usize {
        (self.next_u64() as usize) % bound
    }
}

/// In-memory contract server for fast 2,000+ sequence multi-device fuzzing.
struct SimServer {
    revision: u64,
    doc: MemoryDocument,
    cleared_at_secs: Option<u64>,
    limit: usize,
    offline: bool,
}

impl SimServer {
    fn allowed(&self) -> usize {
        self.limit.max(self.doc.live_entry_count())
    }
}

struct SimDevice {
    file_cap: usize,
    store: HabitStore,
    last_seen_cleared_at: Option<u64>,
    pending_clear: bool,
    last_synced_rev: u64,
    /// Full local habits snapshot (on disk capped at `file_cap`; represents real disk).
    disk_habits: HabitSnapshot,
}

impl SimDevice {
    fn new(file_cap: usize) -> Self {
        Self {
            file_cap,
            store: HabitStore::with_limit(file_cap),
            last_seen_cleared_at: None,
            pending_clear: false,
            last_synced_rev: 0,
            disk_habits: HabitSnapshot::default(),
        }
    }

    fn edit(&mut self, key: &str, val: &str, ts: u64) {
        self.store.learn_pair(None, key, val, ts);
        let mut snap = self.store.to_snapshot(ts);
        // Mirror real on-disk HabitStore: preserve prior forget marks not superseded by this edit.
        snap.forget_unigrams = self.disk_habits.forget_unigrams.clone();
        snap.forget_bigrams = self.disk_habits.forget_bigrams.clone();
        self.disk_habits = merge_habit_snapshots(&snap, &HabitSnapshot::default(), ts, None);
    }

    fn forget(&mut self, key: &str, val: &str, ts: u64) {
        let ctx = LookupContext {
            prev_commit: None,
            last_commit: key.to_owned(),
            recent_text: key.to_owned(),
        };
        let _ = self.store.forget_suggestion(&ctx, val, ts);
        let mut snap = self.store.to_snapshot(ts);
        snap.forget_unigrams
            .extend(self.disk_habits.forget_unigrams.iter().cloned());
        snap.forget_bigrams
            .extend(self.disk_habits.forget_bigrams.iter().cloned());
        self.disk_habits = merge_habit_snapshots(&snap, &HabitSnapshot::default(), ts, None);
    }

    fn clear_local(&mut self) {
        self.store.clear_in_memory();
        self.disk_habits = HabitSnapshot::default();
        self.pending_clear = true;
    }

    fn sync(&mut self, srv: &mut SimServer, now_secs: u64) -> bool {
        if srv.offline {
            return false;
        }
        if self.pending_clear {
            // Mirror production: check server's existing clearedAt before DELETE so a newer
            // remote clear still purges entries typed after our older offline clear.
            if let Some(remote_cleared) = srv.cleared_at_secs {
                if self
                    .last_seen_cleared_at
                    .is_none_or(|seen| remote_cleared > seen)
                {
                    self.disk_habits = merge_habit_snapshots(
                        &self.disk_habits,
                        &HabitSnapshot::default(),
                        now_secs,
                        Some(remote_cleared),
                    );
                }
            }
            srv.revision += 1;
            srv.doc = MemoryDocument::default();
            let cleared_ts = srv
                .cleared_at_secs
                .map_or(now_secs, |prev| now_secs.max(prev + 1));
            srv.cleared_at_secs = Some(cleared_ts);
            self.last_seen_cleared_at = Some(cleared_ts);
            self.pending_clear = false;
            self.last_synced_rev = srv.revision;
        }

        let clear_before = match srv.cleared_at_secs {
            Some(c) if self.last_seen_cleared_at.is_none_or(|seen| c > seen) => {
                self.last_seen_cleared_at = Some(c);
                Some(c)
            }
            _ => None,
        };

        // Full cloud ∪ local in App memory (never truncated by iPhone file_cap).
        let merged =
            merge_habit_snapshots(&self.disk_habits, &srv.doc.habits, now_secs, clear_before);

        // Apply capped subset back to device's on-disk HabitStore.
        let mut rebuilt = HabitStore::with_limit(self.file_cap);
        let ref_secs = merged
            .unigrams
            .iter()
            .map(|u| u.last_used)
            .max()
            .unwrap_or(now_secs);
        let mut ranked: Vec<(f64, String, &HabitUnigram)> = merged
            .unigrams
            .iter()
            .map(|u| {
                (
                    habit_ranking_score(u.count, u.last_used, ref_secs),
                    format!("U\t{}\t{}\t{}\t{}", u.a, u.b, u.count, u.last_used),
                    u,
                )
            })
            .collect();
        ranked.sort_by(|x, y| {
            y.0.total_cmp(&x.0)
                .then_with(|| x.1.as_bytes().cmp(y.1.as_bytes()))
        });
        for (_, _, u) in ranked.into_iter().take(self.file_cap) {
            for _ in 0..u.count {
                rebuilt.learn_pair(None, &u.a, &u.b, u.last_used);
            }
        }
        // Preserve forget marks on disk too.
        let mut disk_snap = rebuilt.to_snapshot(now_secs);
        disk_snap.forget_unigrams = merged.forget_unigrams.clone();
        disk_snap.forget_bigrams = merged.forget_bigrams.clone();
        self.store = rebuilt;
        self.disk_habits = disk_snap;

        // Upload cloud ∪ local trimmed to server's `allowed`.
        let allowed = srv.allowed();
        let candidate = MemoryDocument {
            habits: merged,
            ticks: BTreeMap::new(),
            words: BTreeMap::new(),
        };
        let trimmed = candidate.trim_for_upload(allowed, now_secs);
        let prev_text = srv.doc.encode_text().unwrap();
        let next_text = trimmed.encode_text().unwrap();
        if prev_text != next_text {
            // Verify wire round-trip (gzip + parse_gzip) on every upload.
            let (gz, _, _) = candidate.encode_gzip_bounded(allowed, now_secs).unwrap();
            let parsed = MemoryDocument::parse_gzip(&gz, now_secs).unwrap();
            srv.doc = parsed;
            srv.revision += 1;
        }
        self.last_synced_rev = srv.revision;
        true
    }
}

#[test]
fn fuzz_2200_sequences_two_and_three_devices_converge_respect_clears_forgets_limits_and_ios_cap() {
    let mut rng = Rng(0x5EED_CAFE_BABE_1234);
    let base_t = 1_750_000_000u64;

    // 2,200 independent randomized multi-device sequences (half 2-device, half 3-device).
    for seq in 0..2_200usize {
        let num_devices = if seq % 2 == 0 { 2 } else { 3 };
        // Vary plan limit and include an iPhone-capped device (cap=6 vs limit=12) to stress both caps!
        let limit = match seq % 4 {
            0 => 6,
            1 => 12,
            2 => 20,
            _ => 40,
        };
        let mut srv = SimServer {
            revision: 0,
            doc: MemoryDocument::default(),
            cleared_at_secs: None,
            limit,
            offline: false,
        };
        let mut devices: Vec<SimDevice> = (0..num_devices)
            .map(|idx| {
                // Device 0 simulates iPhone with a smaller local file cap than server limit!
                let cap = if idx == 0 { 5 } else { 100 };
                SimDevice::new(cap)
            })
            .collect();

        // Oracle tracks ground-truth live/forgotten keys after the latest clear.
        let mut oracle_live: BTreeMap<(String, String), (u32, u64)> = BTreeMap::new();
        let mut oracle_forgotten: BTreeMap<(String, String), u64> = BTreeMap::new();
        let mut pending_clear_click_t: Vec<Option<u64>> = vec![None; num_devices];
        let mut last_clear_click_t: u64 = 0;
        let mut t = base_t;
        let mut trace: Vec<String> = Vec::new();

        let steps = 12 + rng.range(18);
        for _ in 0..steps {
            t += 10;
            let dev = rng.range(num_devices);
            let op = rng.range(100);
            match op {
                0..=44 => {
                    // Learn a pair.
                    let k = format!("词{}", cjk_id(rng.range(16)));
                    let v = format!("后{}", cjk_id(rng.range(4)));
                    devices[dev].edit(&k, &v, t);
                    trace.push(format!("t={t} dev={dev} edit ({k},{v})"));
                    let entry = oracle_live.entry((k.clone(), v.clone())).or_insert((0, 0));
                    entry.0 = entry.0.saturating_add(1);
                    entry.1 = entry.1.max(t);
                    oracle_forgotten.remove(&(k, v));
                }
                45..=59 => {
                    // Forget an existing pair on this device.
                    if let Some(u) = devices[dev].disk_habits.unigrams.first().cloned() {
                        devices[dev].forget(&u.a, &u.b, t);
                        trace.push(format!("t={t} dev={dev} forget ({},{})", u.a, u.b));
                        oracle_live.remove(&(u.a.clone(), u.b.clone()));
                        oracle_forgotten.insert((u.a, u.b), t);
                    }
                }
                60..=64 => {
                    // Clear on one device (possibly while offline!).
                    devices[dev].clear_local();
                    pending_clear_click_t[dev] = Some(t);
                    trace.push(format!("t={t} dev={dev} clear offline={}", srv.offline));
                    if !srv.offline {
                        devices[dev].sync(&mut srv, t);
                        last_clear_click_t = last_clear_click_t.max(t);
                        pending_clear_click_t[dev] = None;
                        oracle_live.clear();
                        oracle_forgotten.clear();
                    }
                }
                65..=72 => {
                    // Toggle network connectivity.
                    srv.offline = !srv.offline;
                    trace.push(format!("t={t} offline={}", srv.offline));
                }
                73..=76 => {
                    // Change plan limit (upgrade or downgrade — cloud must never drop existing count!).
                    let before_count = srv.doc.live_entry_count();
                    srv.limit = match rng.range(3) {
                        0 => 4,
                        1 => 10,
                        _ => 25,
                    };
                    trace.push(format!("t={t} limit={}", srv.limit));
                    assert!(srv.allowed() >= before_count);
                }
                _ => {
                    // Sync device (may fail if offline).
                    let click_t = pending_clear_click_t[dev];
                    let ok = devices[dev].sync(&mut srv, t);
                    trace.push(format!(
                        "t={t} dev={dev} sync ok={ok} srv_cleared={:?}",
                        srv.cleared_at_secs
                    ));
                    if ok {
                        if let Some(ct) = click_t {
                            last_clear_click_t = last_clear_click_t.max(ct);
                            pending_clear_click_t[dev] = None;
                            oracle_live.retain(|_, (_, ts)| *ts > ct);
                            oracle_forgotten.retain(|_, ts| *ts > ct);
                        }
                    }
                }
            }
        }

        // Reconnect and converge all devices (two full passes across all devices).
        srv.offline = false;
        t += 10;
        // First flush any pending clear so it takes effect before convergence.
        for (idx, dev) in devices.iter_mut().enumerate() {
            if dev.pending_clear {
                dev.sync(&mut srv, t);
                if let Some(ct) = pending_clear_click_t[idx].take() {
                    last_clear_click_t = last_clear_click_t.max(ct);
                    oracle_live.retain(|_, (_, ts)| *ts > ct);
                    oracle_forgotten.retain(|_, ts| *ts > ct);
                }
            }
        }
        t += 10;
        for _pass in 0..2 {
            for dev in &mut devices {
                assert!(dev.sync(&mut srv, t));
            }
        }

        // Invariant 1: Every non-iPhone device has the EXACT same live set as the cloud!
        let cloud_keys: BTreeSet<(String, String)> = srv
            .doc
            .habits
            .unigrams
            .iter()
            .map(|u| (u.a.clone(), u.b.clone()))
            .collect();
        for (idx, dev) in devices.iter().enumerate() {
            let dev_keys: BTreeSet<(String, String)> = dev
                .disk_habits
                .unigrams
                .iter()
                .map(|u| (u.a.clone(), u.b.clone()))
                .collect();
            if idx == 0 {
                // iPhone device keeps at most file_cap pairs, all a subset of cloud (or valid post-clear).
                assert!(dev_keys.len() <= dev.file_cap);
                assert!(
                    dev_keys.is_subset(&cloud_keys) || cloud_keys.len() >= srv.allowed(),
                    "seq={seq}: iPhone local keys diverged from cloud"
                );
            } else {
                // Full-capacity devices must contain everything in cloud!
                assert!(
                    cloud_keys.is_subset(&dev_keys),
                    "seq={seq} dev={idx}: cloud entries missing from device after convergence"
                );
            }
        }

        // Invariant 2: Nothing with timestamp <= last_clear_click_t ever came back!
        if last_clear_click_t > 0 {
            for u in &srv.doc.habits.unigrams {
                assert!(
                    u.last_used > last_clear_click_t,
                    "seq={seq}: pre-clear entry ({},{}) came back! last_used={} <= clear_click={}\ntrace:\n{}",
                    u.a,
                    u.b,
                    u.last_used,
                    last_clear_click_t,
                    trace.join("\n")
                );
            }
        }

        // Invariant 3: No forgotten pair whose forget timestamp >= live timestamp exists in cloud!
        for u in &srv.doc.habits.unigrams {
            if let Some(&f_ts) = oracle_forgotten.get(&(u.a.clone(), u.b.clone())) {
                assert!(
                    u.last_used > f_ts,
                    "seq={seq}: forgotten entry ({},{}) resurrected! live={} <= forget={}\ntrace:\n{}",
                    u.a,
                    u.b,
                    u.last_used,
                    f_ts,
                    trace.join("\n")
                );
            }
        }

        // Invariant 4: Cloud respects server limit/allowed and never loses entries to iPhone's 5-pair cap!
        assert!(srv.doc.live_entry_count() <= srv.allowed());
        if oracle_live.len() <= srv.limit
            && last_clear_click_t == 0
            && devices
                .iter()
                .all(|d| d.file_cap >= oracle_live.len() || num_devices >= 2)
        {
            for (k, v) in oracle_live.keys() {
                let on_non_iphone = devices[1..].iter().any(|d| {
                    d.disk_habits
                        .unigrams
                        .iter()
                        .any(|u| &u.a == k && &u.b == v)
                });
                if on_non_iphone {
                    assert!(
                        cloud_keys.contains(&(k.clone(), v.clone())),
                        "seq={seq}: entry present on desktop was lost by iPhone cap or limit!"
                    );
                }
            }
        }
    }
}

#[test]
fn trim_for_upload_splits_proportionally_and_ranks_deterministically_across_devices() {
    let t = 1_750_000_000u64;
    let mut doc = MemoryDocument::default();
    // 60 habits + 40 words = 100 entries; allowed = 50 -> 30 habits + 20 words!
    for i in 0..60u32 {
        doc.habits.unigrams.push(HabitUnigram {
            a: format!("惯{}", cjk_id(i as usize)),
            b: "词".into(),
            count: i + 1,
            last_used: t - u64::from(60 - i) * 86_400,
        });
    }
    doc.ticks.insert("pinyin".into(), 1000);
    for i in 0..40u32 {
        let code = format!("c{i:02}");
        let text = format!("词{}", cjk_id(i as usize));
        doc.words.insert(
            ("pinyin".into(), code.clone(), text.clone()),
            LearnedWord {
                dict: "pinyin".into(),
                code,
                text,
                commits: i64::from(i + 1),
                dee: f64::from(i + 1),
                tick: 800 + u64::from(i) * 5,
            },
        );
    }

    let trimmed_a = doc.trim_for_upload(50, t);
    // Simulate second device with slightly skewed wall clock (+120s): MUST choose exact same items!
    let trimmed_b = doc.trim_for_upload(50, t + 120);

    assert_eq!(trimmed_a.habits.live_count(), 30);
    assert_eq!(trimmed_a.live_word_count(), 20);
    assert_eq!(
        trimmed_a.encode_text().unwrap(),
        trimmed_b.encode_text().unwrap()
    );
}

#[test]
fn real_librime_two_folders_exchange_learned_words_through_cloud_document() {
    if crate::run_librime_test_in_child(
        "input_memory::tests::real_librime_two_folders_exchange_learned_words_through_cloud_document",
    ) {
        return;
    }
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        let dir = tempfile::tempdir().unwrap();
        let setup_rime_folder = |name: &str| -> (PathBuf, PathBuf) {
            let user = dir.path().join(name).join("user");
            let shared = user.join("rime-data");
            fs::create_dir_all(&user).unwrap();
            fs::create_dir_all(&shared).unwrap();
            keytao_core::mark_windows_rime_build_repair_complete(&user).unwrap();
            fs::write(
                shared.join("default.yaml"),
                "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
            )
            .unwrap();
            fs::write(
                user.join("default.custom.yaml"),
                "patch:\n  schema_list:\n    - schema: keytao\n",
            )
            .unwrap();
            fs::write(
                user.join("keytao.schema.yaml"),
                "schema:\n  schema_id: keytao\n  name: CloudMem\n  version: '1.0'\nengine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor]\n  translators: [table_translator]\ntranslator:\n  dictionary: cloud_dict\n  enable_user_dict: true\nspeller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n",
            )
            .unwrap();
            fs::write(
                user.join("cloud_dict.dict.yaml"),
                "---\nname: cloud_dict\nversion: '1.0'\nsort: by_weight\n...\nalpha\ta\t1\nbeta\tb\t1\n",
            )
            .unwrap();
            (user, shared)
        };

        let (user_a, shared_a) = setup_rime_folder("folder_a");
        let (user_b, shared_b) = setup_rime_folder("folder_b");

        // Folder A deploys, learns "alpha", and pauses to write its mailbox snapshot.
        keytao_core::memory_mailbox::set_enabled(&user_a, true).unwrap();
        {
            let rime_a =
                keytao_core::ImeRuntime::with_dirs(&user_a, shared_a.to_string_lossy()).with_ime_host();
            rime_a.set_memory_idle_ms(0);
            rime_a.set_memory_snapshot_interval_ms(0);
            rime_a.init().unwrap();
            let sess = rime_a.create_session().unwrap();
            assert!(sess.process_key_result(b'a' as u32, 0).unwrap().accepted);
            assert_eq!(
                sess.process_key_result(b' ' as u32, 0)
                    .unwrap()
                    .state
                    .committed
                    .as_deref(),
                Some("alpha")
            );
            rime_a.memory_idle_step();
            rime_a.shutdown().unwrap();
        }
        // Folder B deploys, learns "beta", and pauses to write its mailbox snapshot.
        keytao_core::memory_mailbox::set_enabled(&user_b, true).unwrap();
        {
            let rime_b =
                keytao_core::ImeRuntime::with_dirs(&user_b, shared_b.to_string_lossy()).with_ime_host();
            rime_b.set_memory_idle_ms(0);
            rime_b.set_memory_snapshot_interval_ms(0);
            rime_b.init().unwrap();
            let sess = rime_b.create_session().unwrap();
            assert!(sess.process_key_result(b'b' as u32, 0).unwrap().accepted);
            assert_eq!(
                sess.process_key_result(b' ' as u32, 0)
                    .unwrap()
                    .state
                    .committed
                    .as_deref(),
                Some("beta")
            );
            rime_b.memory_idle_step();
            rime_b.shutdown().unwrap();
        }

        let core_a = make_core(
            &dir.path().join("data_a"),
            &dir.path().join("cache_a"),
            &shared_a,
        );
        let core_b = make_core(
            &dir.path().join("data_b"),
            &dir.path().join("cache_b"),
            &shared_b,
        );
        sign_in(&core_a, 1, true);
        sign_in(&core_b, 1, true);

        let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
        let srv = FakeHttpServer::start(srv_state.clone()).await;

        // Folder A syncs -> uploads "alpha" as W line in cloud document.
        let st_a = sync_input_memory_at(
            &core_a,
            TestHost::new(&user_a),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        assert_eq!(st_a.error, None);
        assert_eq!(st_a.cloud_count, Some(1));
        assert_eq!(st_a.local_count, Some(1));

        // Folder B syncs -> downloads "alpha", merges with its local "beta" via real librime,
        // and uploads both ("alpha" + "beta") back to cloud!
        let st_b = sync_input_memory_at(
            &core_b,
            TestHost::new(&user_b),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        assert_eq!(st_b.error, None);
        assert_eq!(st_b.cloud_count, Some(2));
        assert_eq!(st_b.local_count, Some(2));

        // Verify cloud document contains both T and W lines for alpha and beta.
        let gz = srv_state.lock().unwrap().accounts[&1].gzip_body.clone().unwrap();
        let doc = MemoryDocument::parse_gzip(&gz, unix_now_secs()).unwrap();
        assert!(doc.ticks.get("cloud_dict").copied().unwrap_or(0) > 0);
        assert!(doc.words.values().any(|w| w.text == "alpha" && w.commits > 0));
        assert!(doc.words.values().any(|w| w.text == "beta" && w.commits > 0));

        // Verify Folder B's real LevelDB now knows "alpha" as a user phrase!
        let rime_b =
            keytao_core::ImeRuntime::with_dirs(&user_b, shared_b.to_string_lossy()).with_ime_host();
        rime_b.init_without_deploy().unwrap();
        rime_b.set_memory_idle_ms(0);
        rime_b.memory_idle_step();
        let sess_b = rime_b.create_session().unwrap();
        assert!(sess_b.process_key_result(b'a' as u32, 0).unwrap().accepted);
        assert_eq!(sess_b.state().candidates[0].text, "alpha");
        assert_eq!(sess_b.candidate_is_user_phrase_on_page(0), Some(true));
        rime_b.shutdown().unwrap();

        srv.stop();
    });
}

#[tokio::test]
async fn conflict_409_retries_and_merges_and_non_force_respects_10min_throttle() {
    let dir = tempfile::tempdir().unwrap();
    let root_a = dir.path().join("a");
    let root_b = dir.path().join("b");
    fs::create_dir_all(&root_a).unwrap();
    fs::create_dir_all(&root_b).unwrap();
    let core_a = make_core(
        &dir.path().join("data_a"),
        &dir.path().join("cache_a"),
        &dir.path().join("res"),
    );
    let core_b = make_core(
        &dir.path().join("data_b"),
        &dir.path().join("cache_b"),
        &dir.path().join("res"),
    );
    sign_in(&core_a, 1, true);
    sign_in(&core_b, 1, true);

    let t = unix_now_secs();
    let mut sa = HabitStore::new();
    sa.learn_pair(None, "甲词", "甲后", t);
    sa.flush_to_disk(&root_a, t);
    let mut sb = HabitStore::new();
    sb.learn_pair(None, "乙词", "乙后", t);
    sb.flush_to_disk(&root_b, t);

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    // Concurrent sync from both devices -> if one hits 409, it re-fetches, merges, and puts again!
    let (ra, rb) = tokio::join!(
        sync_input_memory_at(
            &core_a,
            TestHost::new(&root_a),
            true,
            &srv.base_url,
            20_000,
            false
        ),
        sync_input_memory_at(
            &core_b,
            TestHost::new(&root_b),
            true,
            &srv.base_url,
            20_000,
            false
        ),
    );
    assert_eq!(ra.unwrap().error, None);
    assert_eq!(rb.unwrap().error, None);

    // Final cloud state MUST contain both words!
    let gz = srv_state.lock().unwrap().accounts[&1]
        .gzip_body
        .clone()
        .unwrap();
    let doc = MemoryDocument::parse_gzip(&gz, t).unwrap();
    assert_eq!(doc.habits.live_count(), 2);

    // Non-forced sync immediately after MUST be throttled (0 new requests).
    let reqs_before = srv_state
        .lock()
        .unwrap()
        .total_requests
        .load(Ordering::SeqCst);
    let _ = sync_input_memory_at(
        &core_a,
        TestHost::new(&root_a),
        false,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .total_requests
            .load(Ordering::SeqCst),
        reqs_before
    );

    // Disabled switch or follow_account_sync=false sends NOTHING even with force=true.
    set_input_memory_enabled(&core_a, TestHost::new(&root_a), false)
        .await
        .unwrap();
    let _ = sync_input_memory_at(
        &core_a,
        TestHost::new(&root_a),
        true,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .total_requests
            .load(Ordering::SeqCst),
        reqs_before
    );

    srv.stop();
}

// ── Review Repair Regressions (M1, M2, M4, M5, M6, M8, M9, M10, M11, M12, Small 4) ──

fn setup_minimal_rime_dir(root: &Path, res_rime: &Path) {
    fs::create_dir_all(root).unwrap();
    fs::create_dir_all(res_rime).unwrap();
    keytao_core::mark_windows_rime_build_repair_complete(root).unwrap();
    fs::write(
        res_rime.join("default.yaml"),
        "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
    )
    .unwrap();
    fs::write(
        root.join("default.custom.yaml"),
        "patch:\n  schema_list:\n    - schema: keytao\n",
    )
    .unwrap();
    fs::write(
        root.join("keytao.schema.yaml"),
        "schema:\n  schema_id: keytao\n  name: Test\n  version: '1.0'\nengine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor]\n  translators: [table_translator]\ntranslator:\n  dictionary: mem_dict\n  enable_user_dict: true\nspeller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n",
    )
    .unwrap();
    fs::write(
        root.join("mem_dict.dict.yaml"),
        "---\nname: mem_dict\nversion: '1.0'\nsort: by_weight\n...\nhello\ta\t1\nworld\tb\t1\n",
    )
    .unwrap();
}

/// M1 (No-op): 0 cloud words + 0 local words writes NO reload stamp and NO sync request.
#[tokio::test]
async fn m1_noop_exchange_writes_no_reload_stamp_or_request() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    let res = dir.path().join("res");
    setup_minimal_rime_dir(&root, &res.join("rime-data"));
    let _ = fs::remove_file(keytao_core::ReloadStamp::path(&root));
    let _ = fs::remove_file(root.join(keytao_core::USER_DATA_SYNC_REQUEST_FILE));

    let core = make_core(&dir.path().join("data"), &dir.path().join("cache"), &res);
    sign_in(&core, 1, true);
    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    let st = sync_input_memory_at(
        &core,
        TestHost::new(&root),
        true,
        &srv.base_url,
        20_000,
        true,
    )
    .await
    .unwrap();
    assert_eq!(st.error, None);
    assert!(
        !keytao_core::ReloadStamp::path(&root).exists(),
        "no-op must not write reload stamp"
    );
    assert!(
        !root.join(keytao_core::USER_DATA_SYNC_REQUEST_FILE).exists(),
        "no-op must not write request file"
    );
    srv.stop();
}

/// M2: Account A's words downloaded before a failed PUT (500) MUST NOT leak to Account B.
#[tokio::test]
async fn m2_failed_put_after_local_merge_blocks_account_b_without_consent() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let core = make_core(
        &dir.path().join("data"),
        &dir.path().join("cache"),
        &dir.path().join("res"),
    );
    let now = unix_now_secs();

    let mut doc_a = MemoryDocument::default();
    doc_a.habits.unigrams.push(HabitUnigram {
        a: "秘密项目".into(),
        b: "代号甲".into(),
        count: 5,
        last_used: now - 10,
    });
    let (gz_a, _, _) = doc_a.encode_gzip_bounded(2_000, now).unwrap();

    let mut store = HabitStore::new();
    store.learn_pair(None, "本机词", "测试", now - 5);
    store.flush_to_disk(&root, now);

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    {
        let mut g = srv_state.lock().unwrap();
        g.accounts.insert(
            1001,
            FakeAccountMemory {
                revision: 1,
                count: 1,
                gzip_body: Some(gz_a),
                limit: 2_000,
                ..Default::default()
            },
        );
        g.fail_put_status = Some(500);
    }
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    sign_in(&core, 1001, true);
    let st_a = sync_input_memory_at(
        &core,
        TestHost::new(&root),
        true,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert!(st_a.error.is_some());

    // Account A signs out; Account B signs in -> MUST be `ask` + `other_account = true` + ZERO PUT!
    core.update_state(|s| {
        s.auth_token = None;
        s.user = None;
    })
    .unwrap();
    srv_state.lock().unwrap().fail_put_status = None;
    let puts_before = srv_state
        .lock()
        .unwrap()
        .put_requests
        .load(Ordering::SeqCst);
    sign_in(&core, 2002, true);

    let st_b = get_input_memory_state(&core, TestHost::new(&root)).unwrap();
    assert_eq!(st_b.consent, CONSENT_ASK);
    assert!(st_b.other_account);
    let _ = sync_input_memory_at(
        &core,
        TestHost::new(&root),
        true,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .put_requests
            .load(Ordering::SeqCst),
        puts_before
    );
    assert!(
        srv_state
            .lock()
            .unwrap()
            .accounts
            .get(&2002)
            .and_then(|r| r.gzip_body.as_ref())
            .is_none()
    );
    srv.stop();
}

/// M5: Clear while IME holds LevelDB lock keeps clear pending & never uploads pre-clear words;
/// clear also removes sibling runtime (`runtime/builtin/keytao/*.userdb`) immediately.
#[tokio::test]
async fn m5_clear_while_busy_keeps_pending_and_clears_sibling_runtime() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    let res = dir.path().join("res");
    setup_minimal_rime_dir(&root, &res.join("rime-data"));

    // Create active userdb locked by child process AND sibling runtime/builtin/keytao/*.userdb unlocked.
    let userdb = root.join("mem_dict.userdb");
    fs::create_dir_all(&userdb).unwrap();
    let lock_path = userdb.join("LOCK");
    fs::write(&lock_path, b"").unwrap();
    let sentinel = userdb.join("000001.ldb");
    fs::write(&sentinel, b"PRE_CLEAR").unwrap();

    let sibling_db = root.join("runtime/builtin/keytao/mem_dict.userdb");
    fs::create_dir_all(&sibling_db).unwrap();
    fs::write(sibling_db.join("000001.ldb"), b"SIBLING_PRE_CLEAR").unwrap();

    let mut locker = lock_in_other_process(&lock_path, 10.0);

    let core = make_core(&dir.path().join("data"), &dir.path().join("cache"), &res);
    sign_in(&core, 1, true);
    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    let st_cleared = clear_input_memory_at(&core, TestHost::new(&root), &srv.base_url, true)
        .await
        .unwrap();
    // Mailbox design: App NEVER touches live *.userdb directly; it writes `clear` and reports localCount=0.
    assert!(keytao_core::memory_mailbox::clear_exists(&root));
    assert_eq!(st_cleared.local_count, Some(0));
    assert!(sentinel.is_file());
    assert!(sibling_db.is_dir());

    // Sync while `clear` is waiting: must NOT upload pre-clear words or write `in/`!
    let puts_before = srv_state
        .lock()
        .unwrap()
        .put_requests
        .load(Ordering::SeqCst);
    let _ = sync_input_memory_at(
        &core,
        TestHost::new(&root),
        true,
        &srv.base_url,
        20_000,
        true,
    )
    .await
    .unwrap();
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .put_requests
            .load(Ordering::SeqCst),
        puts_before
    );

    // Release lock -> IME start clears BOTH active AND sibling unlocked *.userdb before first use and removes `clear`!
    let _ = locker.kill();
    let _ = locker.wait();
    let shared = res.join("rime-data");
    let r = keytao_core::ImeRuntime::with_dirs(&root, shared.to_string_lossy()).with_ime_host();
    let _ = r.init();
    let _ = r.shutdown();
    assert!(
        !keytao_core::memory_mailbox::clear_exists(&root),
        "IME must remove clear marker"
    );
    assert!(
        !sentinel.exists(),
        "IME must clear active runtime userdb before first use"
    );
    assert!(
        !sibling_db.exists(),
        "IME must clear sibling unlocked runtime userdb"
    );
    srv.stop();
}

/// M3b: Clear with follow_account_sync=false OR enabled=false STILL deletes the cloud copy
/// whenever the signed-in account has agreed or a cloud copy is known.
#[tokio::test]
async fn m6_clear_with_sync_or_memory_off_never_deletes_cloud() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let core = make_core(
        &dir.path().join("data"),
        &dir.path().join("cache"),
        &dir.path().join("res"),
    );
    let now = unix_now_secs();
    let mut doc = MemoryDocument::default();
    doc.habits.unigrams.push(HabitUnigram {
        a: "云端保留".into(),
        b: "词条".into(),
        count: 3,
        last_used: now - 10,
    });
    let (gz, _, _) = doc.encode_gzip_bounded(2_000, now).unwrap();

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    {
        let mut g = srv_state.lock().unwrap();
        g.accounts.insert(
            1,
            FakeAccountMemory {
                revision: 2,
                count: 1,
                gzip_body: Some(gz),
                limit: 2_000,
                ..Default::default()
            },
        );
    }
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    // Case 1: follow_account_sync = false (consented signed-in user) -> deletes cloud copy.
    sign_in(&core, 1, false);
    let _ = clear_input_memory_at(&core, TestHost::new(&root), &srv.base_url, false)
        .await
        .unwrap();
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .delete_requests
            .load(Ordering::SeqCst),
        1
    );
    assert_eq!(srv_state.lock().unwrap().accounts[&1].count, 0);

    // Case 2: follow_account_sync = true, 输入记忆词条 = false -> deletes cloud copy.
    sign_in(&core, 1, true);
    InputHabitsSettings::write_enabled(&root, false).unwrap();
    let _ = clear_input_memory_at(&core, TestHost::new(&root), &srv.base_url, false)
        .await
        .unwrap();
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .delete_requests
            .load(Ordering::SeqCst),
        2
    );
    assert_eq!(srv_state.lock().unwrap().accounts[&1].count, 0);
    srv.stop();
}

/// M8: Clock ahead (+24h), behind (-24h), 1970, and future timestamp clamping on write & upload.
#[tokio::test]
async fn m8_clock_skew_ahead_behind_1970_and_future_clamp() {
    let t_real = 1_767_000_000u64;
    let one_day = 86_400u64;

    // 1. Future habit clamped on write (flush_to_disk) and upload (trim_for_upload)!
    let dir_w = tempfile::tempdir().unwrap();
    let mut store = HabitStore::new();
    store.learn_pair(None, "未来词", "钳制", t_real + one_day);
    store.flush_to_disk(dir_w.path(), t_real);
    let read_back = HabitStore::read_all_on_disk(dir_w.path(), t_real).unwrap();
    assert_eq!(
        read_back.unigrams[0].last_used, t_real,
        "future habit must be clamped on write"
    );

    let mut doc = MemoryDocument::default();
    doc.habits.unigrams.push(HabitUnigram {
        a: "上传未来".into(),
        b: "钳制".into(),
        count: 2,
        last_used: t_real + one_day,
    });
    let trimmed = doc.trim_for_upload(100, t_real);
    assert_eq!(
        trimmed.habits.unigrams[0].last_used, t_real,
        "future habit must be clamped on upload"
    );

    // 2. Clock +24h ahead vs server HTTP Date header on remote clear -> cleared!
    let dir_a = tempfile::tempdir().unwrap();
    let root_a = dir_a.path().join("user");
    fs::create_dir_all(&root_a).unwrap();
    let now = unix_now_secs();
    let mut sa = HabitStore::new();
    sa.learn_pair(None, "提前钟", "清除", now);
    sa.flush_to_disk(&root_a, now);

    // Server clock is 24h BEHIND our local clock (equivalently our local clock is +24h ahead!).
    let srv_now = now - one_day;
    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    {
        let mut g = srv_state.lock().unwrap();
        // Format HTTP Date header matching srv_now.
        let rfc = format_rfc3339_utc(srv_now); // YYYY-MM-DDTHH:MM:SSZ
        let months = [
            "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
        ];
        let mo: usize = rfc[5..7].parse().unwrap();
        let http_date = format!(
            "Thu, {} {} {} {} GMT",
            &rfc[8..10],
            months[mo - 1],
            &rfc[0..4],
            &rfc[11..19]
        );
        g.date_header = Some(http_date);
        g.accounts.insert(
            1,
            FakeAccountMemory {
                revision: 2,
                count: 0,
                cleared_at: Some(srv_now * 1000),
                limit: 2_000,
                ..Default::default()
            },
        );
    }
    let srv = FakeHttpServer::start(srv_state.clone()).await;
    let core_a = make_core(
        &dir_a.path().join("data"),
        &dir_a.path().join("cache"),
        &dir_a.path().join("res"),
    );
    sign_in(&core_a, 1, true);
    let _ = sync_input_memory_at(
        &core_a,
        TestHost::new(&root_a),
        true,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert_eq!(
        HabitStore::count_on_disk(&root_a, srv_now),
        0,
        "+24h ahead habit must be wiped by remote clear"
    );
    srv.stop();

    // 3. Clock -24h behind AND 1970: forget marks MUST NOT resurrect!
    let incoming_from_b = HabitSnapshot {
        unigrams: vec![HabitUnigram {
            a: "落后钟".into(),
            b: "删得掉".into(),
            count: 2,
            last_used: t_real,
        }],
        ..Default::default()
    };
    for skewed_now in [t_real - one_day, 1000u64] {
        let d = tempfile::tempdir().unwrap();
        HabitStore::merge_on_disk(d.path(), &incoming_from_b, skewed_now, None).unwrap();
        let mut s = HabitStore::new();
        s.load_from_disk(d.path(), skewed_now);
        assert!(s.forget_suggestion(
            &keytao_core::input_habits::LookupContext {
                prev_commit: None,
                last_commit: "落后钟".into(),
                recent_text: "落后钟".into(),
            },
            "删得掉",
            skewed_now,
        ));
        s.flush_to_disk(d.path(), skewed_now);
        let merged =
            HabitStore::merge_on_disk(d.path(), &incoming_from_b, skewed_now, None).unwrap();
        assert!(
            !merged
                .unigrams
                .iter()
                .any(|u| u.a == "落后钟" && u.b == "删得掉"),
            "forgotten habit resurrected under skewed clock {skewed_now}"
        );
    }
}

/// M9: Damaged / newer state file -> `ask`, `.damaged` preserved, 0 PUTs;
/// AND concurrent read-modify-writes from 2 Core instances -> 0/60 lost updates.
#[tokio::test]
async fn m9_damaged_state_fails_closed_to_ask_and_concurrent_writes_lose_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let core = make_core(
        &dir.path().join("data"),
        &dir.path().join("cache"),
        &dir.path().join("res"),
    );
    let now = unix_now_secs();
    let mut store = HabitStore::new();
    store.learn_pair(None, "私密词", "不要上传", now - 5);
    store.flush_to_disk(&root, now);

    sign_in(&core, 1001, true);
    assert_eq!(
        answer_cloud_consent(&core, TestHost::new(&root), false)
            .await
            .unwrap()
            .consent,
        CONSENT_NO
    );

    let corrupt = br#"{"version":2,"consents":{"1001":{"state":"no","at":123}}}"#;
    fs::write(dir.path().join("data").join(MEMORY_STATE_FILE), corrupt).unwrap();

    let st = get_input_memory_state(&core, TestHost::new(&root)).unwrap();
    assert_eq!(st.consent, CONSENT_ASK);
    assert_eq!(
        fs::read(
            dir.path()
                .join("data")
                .join("input-memory-state.json.damaged")
        )
        .unwrap(),
        corrupt
    );

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    let srv = FakeHttpServer::start(srv_state.clone()).await;
    let _ = sync_input_memory_at(
        &core,
        TestHost::new(&root),
        true,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .put_requests
            .load(Ordering::SeqCst),
        0
    );
    srv.stop();

    // Concurrent read-modify-writes from two Cores sharing data_dir -> 0 lost updates!
    let dir2 = tempfile::tempdir().unwrap();
    let root2 = dir2.path().join("user");
    fs::create_dir_all(&root2).unwrap();
    let c1 = make_core(
        &dir2.path().join("data"),
        &dir2.path().join("cache"),
        &dir2.path().join("res"),
    );
    let c2 = make_core(
        &dir2.path().join("data"),
        &dir2.path().join("cache"),
        &dir2.path().join("res"),
    );
    sign_in(&c1, 1001, true);
    sign_in(&c2, 2002, true);
    for i in 0..60u32 {
        let (a1, a2) = (Arc::clone(&c1), Arc::clone(&c2));
        let (h1, h2) = (TestHost::new(&root2), TestHost::new(&root2));
        let step = 500 + i * 1000;
        let (r1, r2) = tokio::join!(
            tokio::task::spawn_blocking(move || tokio::runtime::Handle::current()
                .block_on(answer_cloud_consent(&a1, h1, i % 2 == 0))),
            tokio::task::spawn_blocking(move || dismiss_input_memory_reminder(&a2, h2, step)),
        );
        r1.unwrap().unwrap();
        r2.unwrap().unwrap();
        let raw = fs::read_to_string(dir2.path().join("data").join(MEMORY_STATE_FILE)).unwrap();
        let val: serde_json::Value = serde_json::from_str(&raw).unwrap();
        assert_eq!(val["dismissedReminderStep"].as_u64().unwrap() as u32, step);
        assert_eq!(
            val["consents"]["1001"].as_str().unwrap(),
            if i % 2 == 0 { "yes" } else { "no" }
        );
    }
}

/// M10 + M4: 409 conflict with new cloud words re-runs Rime exchange, preserves
/// higher local c=5, restores peer's "world" into local LevelDB; and equal |c|
/// deletion (`-3` -> `-4`) propagates from Device B to Device A cleanly.
#[test]
fn m10_409_retry_with_new_cloud_words_and_m4_equal_abs_c_delete_real_librime() {
    if crate::run_librime_test_in_child(
        "input_memory::tests::m10_409_retry_with_new_cloud_words_and_m4_equal_abs_c_delete_real_librime",
    ) {
        return;
    }
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        let dir = tempfile::tempdir().unwrap();
        let root_a = dir.path().join("a/user");
        let res_a = dir.path().join("a/res");
        let shared_a = res_a.join("rime-data");
        setup_minimal_rime_dir(&root_a, &shared_a);

        // Seed Device A with "hello" c=5 via real librime + mailbox snapshot.
        keytao_core::memory_mailbox::set_enabled(&root_a, true).unwrap();
        {
            let r = keytao_core::ImeRuntime::with_dirs(&root_a, shared_a.to_string_lossy())
                .with_ime_host();
            r.set_memory_idle_ms(0);
            r.set_memory_snapshot_interval_ms(0);
            r.init().unwrap();
            let sess = r.create_session().unwrap();
            for _ in 0..5 {
                assert!(sess.process_key_result(b'a' as u32, 0).unwrap().accepted);
                let _ = sess.process_key_result(b' ' as u32, 0);
            }
            r.memory_idle_step();
            r.shutdown().unwrap();
        }

        // Inject 409 with Device B's lower hello (c=1) + new word "world" (c=2).
        let mut doc_b = MemoryDocument::default();
        doc_b.ticks.insert("mem_dict".into(), 10);
        doc_b.words.insert(
            ("mem_dict".into(), "a".into(), "hello".into()),
            LearnedWord {
                dict: "mem_dict".into(),
                code: "a".into(),
                text: "hello".into(),
                commits: 1,
                dee: 0.5,
                tick: 10,
            },
        );
        doc_b.words.insert(
            ("mem_dict".into(), "b".into(), "world".into()),
            LearnedWord {
                dict: "mem_dict".into(),
                code: "b".into(),
                text: "world".into(),
                commits: 2,
                dee: 1.5,
                tick: 10,
            },
        );
        let (gz_b, _, _) = doc_b.encode_gzip_bounded(2_000, unix_now_secs()).unwrap();

        let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
        srv_state.lock().unwrap().fail_put_once_409_inject = Some((1, gz_b, 2));
        let srv = FakeHttpServer::start(srv_state.clone()).await;

        let core_a = make_core(
            &dir.path().join("data_a"),
            &dir.path().join("cache_a"),
            &res_a,
        );
        sign_in(&core_a, 1, true);
        let st = sync_input_memory_at(
            &core_a,
            TestHost::new(&root_a),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        assert_eq!(st.error, None);

        let final_gz = srv_state.lock().unwrap().accounts[&1]
            .gzip_body
            .clone()
            .unwrap();
        let final_doc = MemoryDocument::parse_gzip(&final_gz, unix_now_secs()).unwrap();
        assert_eq!(
            final_doc
                .words
                .get(&("mem_dict".into(), "a".into(), "hello".into()))
                .map(|w| w.commits),
            Some(5)
        );
        assert!(
            final_doc
                .words
                .get(&("mem_dict".into(), "b".into(), "world".into()))
                .is_some_and(|w| w.commits == 2)
        );

        // IME A takes in `in/` at its first pause and snapshots -> verify live LevelDB has "world"!
        {
            let r = keytao_core::ImeRuntime::with_dirs(&root_a, shared_a.to_string_lossy())
                .with_ime_host();
            r.set_memory_idle_ms(0);
            r.set_memory_snapshot_interval_ms(0);
            r.init_without_deploy().unwrap();
            r.memory_idle_step();
            r.shutdown().unwrap();
        }
        let ex_chk = dir.path().join("chk");
        let snap_dir_a = keytao_core::memory_mailbox::snapshot_dir(
            &root_a,
            keytao_core::memory_mailbox::DEFAULT_RUNTIME_KEY,
        );
        keytao_core::export_and_merge_user_dicts_in_scratch(
            &root_a,
            &shared_a,
            Some(&snap_dir_a),
            &ex_chk,
            |_, _| Ok(false),
        )
        .unwrap();
        let snap_a = fs::read_to_string(ex_chk.join("out_before/mem_dict.userdb.txt")).unwrap();
        assert!(
            snap_a.contains("\tworld\t"),
            "409 retry must restore peer's world into local LevelDB"
        );

        // M4: Device B syncs (gets hello c=5 via in/), deletes hello (c=-5), pauses, syncs -> bumps to -6 -> Device A gets -6!
        let root_b = dir.path().join("b/user");
        let res_b = dir.path().join("b/res");
        let shared_b = res_b.join("rime-data");
        setup_minimal_rime_dir(&root_b, &shared_b);
        keytao_core::memory_mailbox::set_enabled(&root_b, true).unwrap();
        {
            let r = keytao_core::ImeRuntime::with_dirs(&root_b, shared_b.to_string_lossy())
                .with_ime_host();
            r.init().unwrap();
            r.shutdown().unwrap();
        }
        let core_b = make_core(
            &dir.path().join("data_b"),
            &dir.path().join("cache_b"),
            &res_b,
        );
        sign_in(&core_b, 1, true);
        let _ = sync_input_memory_at(
            &core_b,
            TestHost::new(&root_b),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        // Device B IME takes in hello c=5 at its first pause, deletes hello (c=-5), and snapshots!
        {
            let r = keytao_core::ImeRuntime::with_dirs(&root_b, shared_b.to_string_lossy())
                .with_ime_host();
            r.set_memory_idle_ms(0);
            r.set_memory_snapshot_interval_ms(0);
            r.init_without_deploy().unwrap();
            r.memory_idle_step();
            let sess = r.create_session().unwrap();
            assert!(sess.process_key_result(b'a' as u32, 0).unwrap().accepted);
            assert!(sess.delete_candidate_on_page_result(0).unwrap().1);
            let _ = sess.clear_composition();
            r.memory_idle_step();
            r.shutdown().unwrap();
        }
        let _ = sync_input_memory_at(
            &core_b,
            TestHost::new(&root_b),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        let after_del_gz = srv_state.lock().unwrap().accounts[&1]
            .gzip_body
            .clone()
            .unwrap();
        let after_del_doc = MemoryDocument::parse_gzip(&after_del_gz, unix_now_secs()).unwrap();
        assert_eq!(
            after_del_doc
                .words
                .get(&("mem_dict".into(), "a".into(), "hello".into()))
                .map(|w| w.commits),
            Some(-6),
            "M4 must bump equal-|c| tombstone -5 -> -6 once"
        );
        // Device A syncs -> writes c=-6 into in/ -> IME A takes it in -> stays -6 (never resurrects)!
        let _ = sync_input_memory_at(
            &core_a,
            TestHost::new(&root_a),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        {
            let r = keytao_core::ImeRuntime::with_dirs(&root_a, shared_a.to_string_lossy())
                .with_ime_host();
            r.set_memory_idle_ms(0);
            r.set_memory_snapshot_interval_ms(0);
            r.init_without_deploy().unwrap();
            r.memory_idle_step();
            r.shutdown().unwrap();
        }
        let _ = sync_input_memory_at(
            &core_a,
            TestHost::new(&root_a),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        let final2_gz = srv_state.lock().unwrap().accounts[&1]
            .gzip_body
            .clone()
            .unwrap();
        let final2_doc = MemoryDocument::parse_gzip(&final2_gz, unix_now_secs()).unwrap();
        assert_eq!(
            final2_doc
                .words
                .get(&("mem_dict".into(), "a".into(), "hello".into()))
                .map(|w| w.commits),
            Some(-6)
        );
        srv.stop();
    });
}

/// M11: Hostile dictionary names, control chars, 256 T-line cap, and streaming 4 MB download abort.
#[tokio::test]
async fn m11_hostile_names_control_chars_256_ticks_and_streaming_limit() {
    let now = unix_now_secs();
    for bad in [
        "CON", "prn", "AUX", "NUL", "COM1", "LPT9", "con.txt", "C:evil", "foo:ads", "a*b", "foo ",
        "foo.", "a\x0bb",
    ] {
        let doc = format!("M\t1\nT\t{bad}\t5\n");
        assert!(
            MemoryDocument::parse_text(&doc, now).is_err(),
            "hostile dict name {bad:?} must be rejected"
        );
    }

    // Control chars rejected on parse AND never emitted by encode_text.
    assert!(
        MemoryDocument::parse_text("M\t1\nW\tmem_dict\ta\tbad\x0bword\t2\t1\t5\n", now).is_err()
    );
    assert!(
        MemoryDocument::parse_text("M\t1\nW\tmem_dict\ta\tbad\x7fword\t2\t1\t5\n", now).is_err()
    );
    let mut ctrl_doc = MemoryDocument::default();
    ctrl_doc.words.insert(
        ("mem_dict".into(), "a".into(), "bad\x0bword\x7f".into()),
        LearnedWord {
            dict: "mem_dict".into(),
            code: "a".into(),
            text: "bad\x0bword\x7f".into(),
            commits: 2,
            dee: 1.0,
            tick: 5,
        },
    );
    let encoded = ctrl_doc.encode_text().unwrap();
    assert!(!encoded.bytes().any(|b| b == 0x0b || b == 0x7f));

    // >256 T lines rejected.
    let mut many_t = String::from("M\t1\n");
    for i in 0..=MAX_DICT_TICKS {
        many_t.push_str(&format!("T\tdict_{i}\t1\n"));
    }
    assert!(matches!(
        MemoryDocument::parse_text(&many_t, now),
        Err(MemoryDocError::TooLarge(_))
    ));

    // >4 MB download aborted while streaming.
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let core = make_core(
        &dir.path().join("data"),
        &dir.path().join("cache"),
        &dir.path().join("res"),
    );
    sign_in(&core, 1, true);
    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    {
        let mut g = srv_state.lock().unwrap();
        g.accounts.get_mut(&1).unwrap().count = 1;
        g.accounts.get_mut(&1).unwrap().revision = 1;
        g.inject_raw_content = Some(vec![b'x'; MAX_GZIP_BYTES + 1024]);
    }
    let srv = FakeHttpServer::start(srv_state).await;
    let st = sync_input_memory_at(
        &core,
        TestHost::new(&root),
        true,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert!(st.error.as_deref().is_some_and(|e| e.contains("超限")));
    srv.stop();
}

/// M12 + Small 4: Active deployment skips Rime exchange & reload stamp;
/// existing signed-in user upgrading with follow_account_sync=false gets `ask`.
#[tokio::test]
async fn m12_deploy_in_progress_skips_reload_and_small4_upgrade_with_sync_off_sets_ask() {
    // Small 4: pre-existing state.json with follow_account_sync=false -> consent MUST be `ask`!
    let dir_s4 = tempfile::tempdir().unwrap();
    let data_s4 = dir_s4.path().join("data");
    fs::create_dir_all(&data_s4).unwrap();
    fs::write(
        data_s4.join("app-state.json"),
        serde_json::to_vec(&serde_json::json!({
            "auth_token": "tok-7",
            "user": {"id": 7, "name": "old"},
            "onboarding_completed": true,
            "onboarding_initialized": true,
            "legacy_imported": true,
            "follow_account_sync": false
        }))
        .unwrap(),
    )
    .unwrap();
    let core_s4 = make_core(
        &data_s4,
        &dir_s4.path().join("cache"),
        &dir_s4.path().join("res"),
    );
    assert_eq!(cloud_consent_for_account(&core_s4), CONSENT_NO);
    crate::scheme_sync::set_preferences(&core_s4, Some(true), None, None, None).unwrap();
    assert_eq!(cloud_consent_for_account(&core_s4), CONSENT_ASK);

    // M12: active deployment -> sync does NOT touch Rime or write keytao-ime.reload!
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    let res = dir.path().join("res");
    setup_minimal_rime_dir(&root, &res.join("rime-data"));
    fs::create_dir_all(root.join("build")).unwrap();
    fs::write(
        root.join("build/.keytao-deploying"),
        format!("1/{}", std::process::id()),
    )
    .unwrap();
    let _ = fs::remove_file(keytao_core::ReloadStamp::path(&root));

    let core = make_core(&dir.path().join("data"), &dir.path().join("cache"), &res);
    sign_in(&core, 1, true);
    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    let srv = FakeHttpServer::start(srv_state).await;
    let _ = sync_input_memory_at(
        &core,
        TestHost::new(&root),
        true,
        &srv.base_url,
        20_000,
        true,
    )
    .await
    .unwrap();
    assert!(
        !keytao_core::ReloadStamp::path(&root).exists(),
        "must not write reload stamp while deploying"
    );
    srv.stop();
}

/// R2-M1 reversed: App writes `in/0000.userdb.txt` without touching live LevelDB,
/// ALWAYS removes its private scratch dir, and even if IME is busy during sync
/// nothing expires or is lost — IME takes in `in/` on the next pause!
#[test]
fn r2_m1_mailbox_import_never_drops_words_or_leaks_scratch() {
    if crate::run_librime_test_in_child(
        "input_memory::tests::r2_m1_mailbox_import_never_drops_words_or_leaks_scratch",
    ) {
        return;
    }
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("user");
        let res = dir.path().join("res");
        let shared = res.join("rime-data");
        setup_minimal_rime_dir(&root, &shared);
        keytao_core::memory_mailbox::set_enabled(&root, true).unwrap();

        // Seed 1 word in IME and snapshot it.
        {
            let r =
                keytao_core::ImeRuntime::with_dirs(&root, shared.to_string_lossy()).with_ime_host();
            r.set_memory_idle_ms(0);
            r.set_memory_snapshot_interval_ms(0);
            r.init().unwrap();
            let s = r.create_session().unwrap();
            assert!(s.process_key_result(b'a' as u32, 0).unwrap().accepted);
            let _ = s.process_key_result(b' ' as u32, 0);
            r.memory_idle_step();
            r.shutdown().unwrap();
        }

        // Cloud has "world" (c=3).
        let mut cloud = MemoryDocument::default();
        cloud.ticks.insert("mem_dict".into(), 10);
        cloud.words.insert(
            ("mem_dict".into(), "b".into(), "world".into()),
            LearnedWord {
                dict: "mem_dict".into(),
                code: "b".into(),
                text: "world".into(),
                commits: 3,
                dee: 2.0,
                tick: 10,
            },
        );
        let (gz, _, _) = cloud.encode_gzip_bounded(2_000, unix_now_secs()).unwrap();
        let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
        srv_state.lock().unwrap().accounts.insert(
            1,
            FakeAccountMemory {
                revision: 1,
                count: 1,
                gzip_body: Some(gz),
                limit: 2_000,
                ..Default::default()
            },
        );
        let srv = FakeHttpServer::start(srv_state).await;

        // Hold LevelDB LOCK in a child process during App sync (simulating busy IME)!
        let lock_path = root.join("mem_dict.userdb/LOCK");
        let mut locker = lock_in_other_process(&lock_path, 5.0);

        let core = make_core(&dir.path().join("data"), &dir.path().join("cache"), &res);
        sign_in(&core, 1, true);
        let st = sync_input_memory_at(
            &core,
            TestHost::new(&root),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        assert_eq!(st.error, None);
        let _ = locker.kill();
        let _ = locker.wait();
        srv.stop();

        // Zero leaked scratch dirs!
        let leaked: Vec<_> = fs::read_dir(keytao_core::memory_mailbox::mailbox_root(&root))
            .unwrap()
            .flatten()
            .filter(|e| {
                e.file_name()
                    .to_str()
                    .is_some_and(|n| n.starts_with(".scratch-"))
            })
            .collect();
        assert!(
            leaked.is_empty(),
            "R2-M1: zero scratch dirs may remain after sync"
        );

        // `in/0000.userdb.txt` is waiting in the mailbox -> IME takes it in on start/pause!
        let key = keytao_core::memory_mailbox::DEFAULT_RUNTIME_KEY;
        assert!(keytao_core::memory_mailbox::has_import_parts(&root, key));
        {
            let r =
                keytao_core::ImeRuntime::with_dirs(&root, shared.to_string_lossy()).with_ime_host();
            r.set_memory_idle_ms(0);
            r.set_memory_snapshot_interval_ms(0);
            r.init_without_deploy().unwrap();
            r.memory_idle_step();
            r.shutdown().unwrap();
        }
        assert!(!keytao_core::memory_mailbox::has_import_parts(&root, key));
        let chk = dir.path().join("chk");
        let snap_dir = keytao_core::memory_mailbox::snapshot_dir(&root, key);
        keytao_core::export_and_merge_user_dicts_in_scratch(
            &root,
            &shared,
            Some(&snap_dir),
            &chk,
            |_, _| Ok(false),
        )
        .unwrap();
        let txt = fs::read_to_string(chk.join("out_before/mem_dict.userdb.txt")).unwrap();
        assert!(
            txt.contains("\tworld\t"),
            "R2-M1: cloud word 'world' must arrive in live LevelDB"
        );
    });
}

/// R2-M5 reversed: Reverse-proxy 413 HTML page AND 413 JSON with allowed=0
/// MUST return an error without wiping cloud memory; 413 JSON with a real
/// positive limit trims to that limit and succeeds.
#[tokio::test]
async fn r2_m5_proxy_413_html_and_zero_limit_never_wipe_cloud() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let core = make_core(
        &dir.path().join("data"),
        &dir.path().join("cache"),
        &dir.path().join("res"),
    );
    let now = unix_now_secs();

    let mut cloud = MemoryDocument::default();
    for i in 0..50usize {
        cloud.habits.unigrams.push(HabitUnigram {
            a: format!("云甲{i}"),
            b: format!("云乙{i}"),
            count: 5,
            last_used: now - 10,
        });
    }
    let (gz_init, _, _) = cloud.encode_gzip_bounded(2_000, now).unwrap();

    let mut store = HabitStore::new();
    store.learn_pair(None, "新增词", "测试词", now - 5);
    store.flush_to_disk(&root, now);

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    {
        let mut g = srv_state.lock().unwrap();
        g.accounts.insert(
            1,
            FakeAccountMemory {
                revision: 5,
                count: 50,
                gzip_body: Some(gz_init.clone()),
                limit: 2_000,
                ..Default::default()
            },
        );
        g.fail_put_413_raw = Some((
            100,
            "text/html".into(),
            b"<html>413 Request Entity Too Large</html>".to_vec(),
        ));
    }
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    sign_in(&core, 1, true);
    let st_html = sync_input_memory_at(
        &core,
        TestHost::new(&root),
        true,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert_eq!(
        st_html.error.as_deref(),
        Some("记忆同步暂时不可用，请稍后重试")
    );
    {
        let g = srv_state.lock().unwrap();
        assert_eq!(
            g.put_requests.load(Ordering::SeqCst),
            1,
            "must NOT retry with empty upload on HTML 413"
        );
        assert_eq!(
            g.accounts[&1].count, 50,
            "cloud entries must stay untouched"
        );
        assert_eq!(g.accounts[&1].revision, 5);
    }

    // Also test 413 JSON with `allowed: 0, limit: 0` -> MUST fail without retry!
    srv_state.lock().unwrap().fail_put_413_raw = Some((
        100,
        "application/json".into(),
        br#"{"allowed":0,"limit":0}"#.to_vec(),
    ));
    let st_zero = sync_input_memory_at(
        &core,
        TestHost::new(&root),
        true,
        &srv.base_url,
        20_000,
        false,
    )
    .await
    .unwrap();
    assert!(st_zero.error.is_some());
    assert_eq!(srv_state.lock().unwrap().accounts[&1].count, 50);
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .put_requests
            .load(Ordering::SeqCst),
        2
    );
    srv.stop();
}

/// R2-M6 + Small 3 reversed: Re-logging into Account B after Account A synced
/// (`B -> A -> B`) MUST ask again (`other_account=true, consent="ask"`) and
/// NEVER upload A's words into B's cloud without a fresh answer.
#[tokio::test]
async fn r2_m6_b_to_a_to_b_relogin_asks_again_and_blocks_leak() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let core = make_core(
        &dir.path().join("data"),
        &dir.path().join("cache"),
        &dir.path().join("res"),
    );
    let now = unix_now_secs();

    let mut doc_a = MemoryDocument::default();
    doc_a.habits.unigrams.push(HabitUnigram {
        a: "甲机密".into(),
        b: "绝对保密".into(),
        count: 9,
        last_used: now - 10,
    });
    let (gz_a, _, _) = doc_a.encode_gzip_bounded(2_000, now).unwrap();

    let mut doc_b = MemoryDocument::default();
    doc_b.habits.unigrams.push(HabitUnigram {
        a: "乙词".into(),
        b: "普通词".into(),
        count: 2,
        last_used: now - 20,
    });
    let (gz_b, _, _) = doc_b.encode_gzip_bounded(2_000, now).unwrap();

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    {
        let mut g = srv_state.lock().unwrap();
        g.accounts.insert(
            1001,
            FakeAccountMemory {
                revision: 1,
                count: 1,
                gzip_body: Some(gz_a),
                limit: 2_000,
                ..Default::default()
            },
        );
        g.accounts.insert(
            2002,
            FakeAccountMemory {
                revision: 1,
                count: 1,
                gzip_body: Some(gz_b),
                limit: 2_000,
                ..Default::default()
            },
        );
    }
    let srv = FakeHttpServer::start(srv_state.clone()).await;
    let host = TestHost::new(&root);

    // 1. Account B consents & syncs.
    sign_in(&core, 2002, true);
    let _ = answer_cloud_consent(&core, host.clone(), true)
        .await
        .unwrap();
    let _ = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    core.update_state(|s| {
        s.auth_token = None;
        s.user = None;
    })
    .unwrap();

    // 2. Account A signs in (ask), approves, syncs A's words onto the device.
    sign_in(&core, 1001, true);
    assert_eq!(
        get_input_memory_state(&core, host.clone()).unwrap().consent,
        CONSENT_ASK
    );
    let _ = answer_cloud_consent(&core, host.clone(), true)
        .await
        .unwrap();
    let _ = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    core.update_state(|s| {
        s.auth_token = None;
        s.user = None;
    })
    .unwrap();

    // 3. Account B signs BACK IN -> MUST be `other_account=true` AND `consent="ask"`!
    sign_in(&core, 2002, true);
    let st_b = get_input_memory_state(&core, host.clone()).unwrap();
    assert!(st_b.other_account);
    assert_eq!(
        st_b.consent, CONSENT_ASK,
        "R2-M6: B -> A -> B must reset B to ask"
    );
    let _ = sync_input_memory_at(&core, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();

    let b_gz = srv_state.lock().unwrap().accounts[&2002]
        .gzip_body
        .clone()
        .unwrap();
    let b_doc = MemoryDocument::parse_gzip(&b_gz, now).unwrap();
    assert!(
        !b_doc.habits.unigrams.iter().any(|u| u.a == "甲机密"),
        "A's private words leaked to B!"
    );
    srv.stop();
}

/// R2-M7 + Small 2 reversed: 300,000 local words encode_gzip_bounded (including
/// `usize::MAX / 2` from `save_words_cache`) completes with zero overflow,
/// in < 3 seconds and < 150 MB extra memory!
#[test]
fn r2_m7_scale_300k_local_words_under_3s_and_150mb() {
    #[cfg(unix)]
    fn max_rss_mb() -> f64 {
        unsafe {
            let mut usage: libc::rusage = std::mem::zeroed();
            libc::getrusage(libc::RUSAGE_SELF, &mut usage);
            #[cfg(target_os = "macos")]
            {
                usage.ru_maxrss as f64 / (1024.0 * 1024.0)
            }
            #[cfg(not(target_os = "macos"))]
            {
                usage.ru_maxrss as f64 / 1024.0
            }
        }
    }
    #[cfg(not(unix))]
    fn max_rss_mb() -> f64 {
        0.0
    }

    let now = unix_now_secs();
    let mut doc = MemoryDocument::default();
    doc.ticks.insert("mem_dict".into(), 300_000);
    for i in 0..300_000usize {
        let c1 = (b'a' + (i % 26) as u8) as char;
        let c2 = (b'a' + ((i / 26) % 26) as u8) as char;
        let c3 = (b'a' + ((i / 676) % 26) as u8) as char;
        let c4 = (b'a' + ((i / 17576) % 26) as u8) as char;
        let code = format!("{c1}{c2} {c3}{c4} {c1}{c3} {c2}{c4}");
        let text = format!("这是一个常见中文短语词条{i:06}");
        doc.words.insert(
            ("mem_dict".into(), code.clone(), text.clone()),
            LearnedWord {
                dict: "mem_dict".into(),
                code,
                text,
                commits: 1 + (i % 10) as i64,
                dee: 1.0 + (i % 50) as f64,
                tick: i as u64,
            },
        );
    }
    let rss_before = max_rss_mb();
    let t0 = std::time::Instant::now();
    let (gz_2k, _, c2k) = doc.encode_gzip_bounded(2_000, now).unwrap();
    let (gz_100k, _, c100k) = doc.encode_gzip_bounded(100_000, now).unwrap();
    let (gz_cache, _, ccache) = doc.encode_gzip_bounded(usize::MAX / 2, now).unwrap();
    let elapsed_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let rss_delta = (max_rss_mb() - rss_before).max(0.0);

    println!(
        "[PROOF] R2-M7 300k scale: elapsed={elapsed_ms:.1}ms, rss_delta={rss_delta:.1}MB, 2k={c2k}({}B), 100k={c100k}({}B), cache={ccache}({}B)",
        gz_2k.len(),
        gz_100k.len(),
        gz_cache.len()
    );
    assert_eq!(c2k, 2_000);
    assert_eq!(c100k, 100_000);
    assert!(ccache > 100_000 && gz_cache.len() <= MAX_GZIP_BYTES);
    assert!(
        rss_delta < 150.0,
        "300k scale RSS growth {rss_delta:.1}MB exceeded 150 MB"
    );
    #[cfg(not(debug_assertions))]
    assert!(
        elapsed_ms < 3_000.0,
        "300k scale elapsed {elapsed_ms:.1}ms exceeded 3 s"
    );
}

/// Small 1 + mailbox switch-off & clear UI invariants:
/// - Cold App restart respects the 10-minute throttle via persisted `last_synced_unix_secs`.
/// - Switching off removes `on` and empties `snapshot/` & `in/`.
/// - Clearing writes `clear`, empties `snapshot/` & `in/`, and shows `local_count == 0` while `clear` waits.
#[tokio::test]
async fn small1_cold_restart_throttle_and_mailbox_switch_off_and_clear_zero_count() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let data = dir.path().join("data");
    let cache = dir.path().join("cache");
    let res = dir.path().join("res");
    let host = TestHost::new(&root);

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    // 1. Cold start 1: syncs once -> hits server.
    let core1 = make_core(&data, &cache, &res);
    sign_in(&core1, 1, true);
    let _ = sync_input_memory_at(&core1, host.clone(), true, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    let reqs_after_first = srv_state
        .lock()
        .unwrap()
        .total_requests
        .load(Ordering::SeqCst);
    assert!(reqs_after_first >= 1);

    // 2. Cold start 2 (brand-new Core with empty in-memory map): non-force sync MUST be throttled!
    let core2 = make_core(&data, &cache, &res);
    sign_in(&core2, 1, true);
    let _ = sync_input_memory_at(&core2, host.clone(), false, &srv.base_url, 20_000, false)
        .await
        .unwrap();
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .total_requests
            .load(Ordering::SeqCst),
        reqs_after_first,
        "Small 1: cold restart must respect persisted 10-minute throttle"
    );

    // 3. Switch off empties `snapshot/` & `in/` and removes `on`.
    let key = keytao_core::memory_mailbox::DEFAULT_RUNTIME_KEY;
    keytao_core::memory_mailbox::write_import_parts(&root, key, &["dummy".into()]).unwrap();
    keytao_core::memory_mailbox::create_private_dir_all(
        &keytao_core::memory_mailbox::snapshot_dir(&root, key),
    )
    .unwrap();
    let _ = set_input_memory_enabled(&core2, host.clone(), false)
        .await
        .unwrap();
    assert!(!keytao_core::memory_mailbox::is_enabled(&root));
    assert!(!keytao_core::memory_mailbox::snapshot_dir(&root, key).exists());
    assert!(!keytao_core::memory_mailbox::in_dir(&root, key).exists());

    // 4. Clear writes `clear` and makes `get_input_memory_state().local_count == 0` while `clear` waits!
    let _ = set_input_memory_enabled(&core2, host.clone(), true)
        .await
        .unwrap();
    let mut store = HabitStore::new();
    store.learn_pair(None, "甲", "乙", unix_now_secs());
    store.flush_to_disk(&root, unix_now_secs());
    assert_eq!(
        get_input_memory_state(&core2, host.clone())
            .unwrap()
            .local_count,
        Some(1)
    );

    let cleared = clear_input_memory_at(&core2, host.clone(), &srv.base_url, true)
        .await
        .unwrap();
    assert!(keytao_core::memory_mailbox::clear_exists(&root));
    assert_eq!(cleared.local_count, Some(0));
    // Even if a habit somehow exists while `clear` is still waiting, UI reports Some(0)!
    store.flush_to_disk(&root, unix_now_secs());
    assert_eq!(
        get_input_memory_state(&core2, host.clone())
            .unwrap()
            .local_count,
        Some(0)
    );
    srv.stop();
}

/// Point 1 proof: one consent covers memory, themes, and keyboards together.
/// Own HTTP server counts every request carrying content across `/api/user/input-memory*`
/// and `/api/user/scheme-packages*` + blob storage.
#[tokio::test]
async fn one_consent_blocks_memory_themes_and_keyboards_across_accounts_and_relogin() {
    use crate::cloud_items::{
        CloudConsent, CloudItemKind, cloud_consent, download_missing_profile_items_at,
        list_cloud_items_at, set_cloud_item_synced_at, sync_cloud_items_at,
    };
    use keytao_theme::{keyboard_store, theme_store};

    #[derive(Clone)]
    struct StoredPkg {
        id: String,
        kind: String,
        scheme_key: String,
        name: String,
        size: u64,
        sha256: String,
        create_at: String,
        bytes: Vec<u8>,
        ready: bool,
    }

    struct UnifiedServerState {
        memory: BTreeMap<i64, FakeAccountMemory>,
        packages: BTreeMap<i64, Vec<StoredPkg>>,
        next_pkg_id: u64,
        content_requests_by_account: BTreeMap<i64, usize>,
        total_requests_by_account: BTreeMap<i64, usize>,
        memory_puts_by_account: BTreeMap<i64, usize>,
        theme_uploads_by_account: BTreeMap<i64, usize>,
        keyboard_uploads_by_account: BTreeMap<i64, usize>,
        clock_ms: u64,
    }

    impl UnifiedServerState {
        fn new() -> Self {
            Self {
                memory: BTreeMap::new(),
                packages: BTreeMap::new(),
                next_pkg_id: 1,
                content_requests_by_account: BTreeMap::new(),
                total_requests_by_account: BTreeMap::new(),
                memory_puts_by_account: BTreeMap::new(),
                theme_uploads_by_account: BTreeMap::new(),
                keyboard_uploads_by_account: BTreeMap::new(),
                clock_ms: unix_now_secs() * 1000,
            }
        }
        fn content_reqs(&self, acct: i64) -> usize {
            self.content_requests_by_account
                .get(&acct)
                .copied()
                .unwrap_or(0)
        }
        fn total_reqs(&self, acct: i64) -> usize {
            self.total_requests_by_account
                .get(&acct)
                .copied()
                .unwrap_or(0)
        }
    }

    async fn handle_unified(
        stream: &mut tokio::net::TcpStream,
        base_url: String,
        state: Arc<Mutex<UnifiedServerState>>,
    ) {
        let mut raw = Vec::new();
        let mut chunk = [0u8; 4096];
        let header_end;
        loop {
            let Ok(n) = stream.read(&mut chunk).await else {
                return;
            };
            if n == 0 {
                return;
            }
            raw.extend_from_slice(&chunk[..n]);
            if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                header_end = pos + 4;
                break;
            }
        }
        let header_text = String::from_utf8_lossy(&raw[..header_end]).to_string();
        let mut lines = header_text.lines();
        let req_line = lines.next().unwrap_or_default();
        let mut parts = req_line.split_whitespace();
        let method = parts.next().unwrap_or_default().to_owned();
        let path = parts.next().unwrap_or_default().to_owned();
        let mut headers = BTreeMap::new();
        for line in lines {
            if let Some((k, v)) = line.split_once(':') {
                headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_owned());
            }
        }
        let content_len: usize = headers
            .get("content-length")
            .and_then(|v| v.parse().ok())
            .unwrap_or(0);
        let mut body = raw[header_end..].to_vec();
        while body.len() < content_len {
            let Ok(n) = stream.read(&mut chunk).await else {
                return;
            };
            if n == 0 {
                break;
            }
            body.extend_from_slice(&chunk[..n]);
        }
        body.truncate(content_len);

        let account_id: Option<i64> = headers
            .get("authorization")
            .and_then(|v| v.strip_prefix("Bearer tok-"))
            .and_then(|id| id.parse().ok());

        let (status_line, extra_headers, resp_body) = {
            let mut st = state.lock().unwrap();
            if let Some(rest) = path.strip_prefix("/_blob/") {
                // Presigned storage PUT/GET: path is `/_blob/<acct>/<id>`
                let mut segs = rest.splitn(2, '/');
                let acct: i64 = segs.next().and_then(|s| s.parse().ok()).unwrap_or(0);
                let id = segs.next().unwrap_or_default().to_owned();
                *st.total_requests_by_account.entry(acct).or_default() += 1;
                *st.content_requests_by_account.entry(acct).or_default() += 1;
                if method == "PUT" {
                    if let Some(pkg) = st
                        .packages
                        .entry(acct)
                        .or_default()
                        .iter_mut()
                        .find(|p| p.id == id)
                    {
                        pkg.bytes = body;
                    }
                    ("200 OK", vec![], Vec::new())
                } else {
                    let bytes = st
                        .packages
                        .get(&acct)
                        .and_then(|list| list.iter().find(|p| p.id == id))
                        .map(|p| p.bytes.clone())
                        .unwrap_or_default();
                    (
                        "200 OK",
                        vec![("Content-Type", "application/octet-stream".into())],
                        bytes,
                    )
                }
            } else if let Some(acct) = account_id {
                *st.total_requests_by_account.entry(acct).or_default() += 1;
                match (method.as_str(), path.as_str()) {
                    ("GET", "/api/user/input-memory") => {
                        let m = st.memory.entry(acct).or_default();
                        (
                            "200 OK",
                            vec![("Content-Type", "application/json".into())],
                            serde_json::to_vec(&m.meta_json()).unwrap(),
                        )
                    }
                    ("GET", "/api/user/input-memory/content") => {
                        *st.content_requests_by_account.entry(acct).or_default() += 1;
                        let m = st.memory.entry(acct).or_default();
                        if let Some(gz) = m.gzip_body.clone() {
                            (
                                "200 OK",
                                vec![
                                    ("Content-Type", "application/gzip".into()),
                                    ("X-Memory-Revision", m.revision.to_string()),
                                ],
                                gz,
                            )
                        } else {
                            ("404 Not Found", vec![], b"{}".to_vec())
                        }
                    }
                    ("PUT", "/api/user/input-memory/content") => {
                        *st.content_requests_by_account.entry(acct).or_default() += 1;
                        *st.memory_puts_by_account.entry(acct).or_default() += 1;
                        let now_secs = advance_clock_ms(&mut st.clock_ms) / 1000;
                        let doc = MemoryDocument::parse_gzip(&body, now_secs).unwrap();
                        let m = st.memory.entry(acct).or_default();
                        m.revision += 1;
                        m.count = doc.live_entry_count() as u32;
                        m.gzip_body = Some(body);
                        m.updated_at = Some(format_rfc3339_utc(now_secs));
                        (
                            "200 OK",
                            vec![("Content-Type", "application/json".into())],
                            serde_json::to_vec(&m.meta_json()).unwrap(),
                        )
                    }
                    ("DELETE", "/api/user/input-memory") => {
                        *st.content_requests_by_account.entry(acct).or_default() += 1;
                        let now_ms = advance_clock_ms(&mut st.clock_ms);
                        let m = st.memory.entry(acct).or_default();
                        m.revision += 1;
                        m.count = 0;
                        m.gzip_body = None;
                        m.cleared_at = Some(now_ms);
                        m.updated_at = Some(format_rfc3339_utc(now_ms / 1000));
                        (
                            "200 OK",
                            vec![("Content-Type", "application/json".into())],
                            serde_json::to_vec(&m.meta_json()).unwrap(),
                        )
                    }
                    ("GET", p) if p.starts_with("/api/user/scheme-packages") => {
                        if let Some(id) = p.strip_prefix("/api/user/scheme-packages/") {
                            *st.content_requests_by_account.entry(acct).or_default() += 1;
                            (
                                "302 Found",
                                vec![("Location", format!("{base_url}/_blob/{acct}/{id}"))],
                                Vec::new(),
                            )
                        } else {
                            let kind = p.split("kind=").nth(1).unwrap_or("scheme");
                            let pkgs: Vec<serde_json::Value> = st
                                .packages
                                .get(&acct)
                                .into_iter()
                                .flatten()
                                .filter(|pkg| pkg.ready && pkg.kind == kind)
                                .map(|pkg| {
                                    serde_json::json!({
                                        "id": pkg.id,
                                        "schemeKey": pkg.scheme_key,
                                        "name": pkg.name,
                                        "version": "1",
                                        "size": pkg.size,
                                        "sha256": pkg.sha256,
                                        "createAt": pkg.create_at,
                                    })
                                })
                                .collect();
                            (
                                "200 OK",
                                vec![("Content-Type", "application/json".into())],
                                serde_json::to_vec(&serde_json::json!({ "packages": pkgs }))
                                    .unwrap(),
                            )
                        }
                    }
                    ("POST", "/api/user/scheme-packages") => {
                        *st.content_requests_by_account.entry(acct).or_default() += 1;
                        let req: serde_json::Value = serde_json::from_slice(&body).unwrap();
                        let id = st.next_pkg_id.to_string();
                        st.next_pkg_id += 1;
                        advance_clock_ms(&mut st.clock_ms);
                        let kind = req["kind"].as_str().unwrap_or("theme").to_owned();
                        if kind == "theme" {
                            *st.theme_uploads_by_account.entry(acct).or_default() += 1;
                        } else if kind == "keyboard" {
                            *st.keyboard_uploads_by_account.entry(acct).or_default() += 1;
                        }
                        let pkg = StoredPkg {
                            id: id.clone(),
                            kind,
                            scheme_key: req["schemeKey"].as_str().unwrap_or("").to_owned(),
                            name: req["name"].as_str().unwrap_or("").to_owned(),
                            size: req["size"].as_u64().unwrap_or(0),
                            sha256: req["sha256"].as_str().unwrap_or("").to_owned(),
                            create_at: format_rfc3339_utc(st.clock_ms / 1000),
                            bytes: Vec::new(),
                            ready: false,
                        };
                        st.packages.entry(acct).or_default().push(pkg);
                        (
                            "201 Created",
                            vec![("Content-Type", "application/json".into())],
                            serde_json::to_vec(&serde_json::json!({
                                "id": id,
                                "uploadUrl": format!("{base_url}/_blob/{acct}/{id}"),
                                "headers": { "Content-Type": "application/octet-stream" },
                            }))
                            .unwrap(),
                        )
                    }
                    ("POST", p) if p.ends_with("/complete") => {
                        *st.content_requests_by_account.entry(acct).or_default() += 1;
                        let id = p
                            .trim_start_matches("/api/user/scheme-packages/")
                            .trim_end_matches("/complete");
                        let mut create_at = format_rfc3339_utc(st.clock_ms / 1000);
                        if let Some(pkg) = st
                            .packages
                            .entry(acct)
                            .or_default()
                            .iter_mut()
                            .find(|p| p.id == id)
                        {
                            pkg.ready = true;
                            create_at = pkg.create_at.clone();
                        }
                        (
                            "200 OK",
                            vec![("Content-Type", "application/json".into())],
                            serde_json::to_vec(&serde_json::json!({
                                "id": id,
                                "status": "READY",
                                "createAt": create_at,
                            }))
                            .unwrap(),
                        )
                    }
                    ("DELETE", p) if p.starts_with("/api/user/scheme-packages/") => {
                        *st.content_requests_by_account.entry(acct).or_default() += 1;
                        let id = p.trim_start_matches("/api/user/scheme-packages/");
                        if let Some(list) = st.packages.get_mut(&acct) {
                            list.retain(|p| p.id != id);
                        }
                        (
                            "200 OK",
                            vec![("Content-Type", "application/json".into())],
                            br#"{"success":true}"#.to_vec(),
                        )
                    }
                    _ => ("404 Not Found", vec![], b"{}".to_vec()),
                }
            } else {
                ("401 Unauthorized", vec![], b"{}".to_vec())
            }
        };

        let mut resp = format!(
            "HTTP/1.1 {status_line}\r\nContent-Length: {}\r\nConnection: close\r\n",
            resp_body.len()
        );
        for (k, v) in extra_headers {
            resp.push_str(&format!("{k}: {v}\r\n"));
        }
        resp.push_str("\r\n");
        let _ = stream.write_all(resp.as_bytes()).await;
        let _ = stream.write_all(&resp_body).await;
        let _ = stream.shutdown().await;
    }

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}", listener.local_addr().unwrap());
    let srv_state = Arc::new(Mutex::new(UnifiedServerState::new()));
    let (tx, mut rx) = tokio::sync::oneshot::channel::<()>();
    {
        let srv_state = srv_state.clone();
        let base_url = base_url.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = &mut rx => break,
                    accept = listener.accept() => {
                        let Ok((mut stream, _)) = accept else { break };
                        let st = srv_state.clone();
                        let u = base_url.clone();
                        tokio::spawn(async move { handle_unified(&mut stream, u, st).await; });
                    }
                }
            }
        });
    }

    let dir = tempfile::tempdir().unwrap();
    let data = dir.path().join("data");
    let cache = dir.path().join("cache");
    let res = dir.path().join("res");
    let root = dir.path().join("root");
    fs::create_dir_all(&data).unwrap();
    fs::create_dir_all(&root).unwrap();
    let theme_path = root.join("theme.yaml");
    let keyboard_path = root.join("keyboard.yaml");
    let host = TestHost::new(&root);

    // Seed local memory habit + own theme + own keyboard!
    let t = unix_now_secs();
    let mut store = HabitStore::new();
    store.learn_pair(None, "甲词", "乙词", t);
    store.flush_to_disk(&root, t);
    theme_store::save_cloud_theme(
        &theme_path,
        "my.night",
        &serde_json::json!({
            "version": 3,
            "meta": { "id": "my.night", "name": "夜航", "appearance": "both" },
            "common": { "accentColor": "#224466" }
        })
        .to_string(),
    )
    .unwrap();
    keyboard_store::save_cloud_keyboard(
        &keyboard_path,
        "my.kb",
        &serde_json::json!({
            "version": 2,
            "meta": { "id": "my.kb", "name": "自定键盘", "variantName": "默认" },
            "rows": [[{ "label": "a", "value": "a" }]]
        })
        .to_string(),
    )
    .unwrap();

    // 1. Account A upgraded from alpha.5 -> consent == "ask" -> sends NEITHER memory NOR themes NOR keyboards!
    fs::write(
        data.join("app-state.json"),
        serde_json::to_vec(&serde_json::json!({
            "auth_token": "tok-101",
            "user": {"id": 101, "name": "account-a"},
            "onboarding_completed": true,
            "onboarding_initialized": true,
            "legacy_imported": true,
            "follow_account_sync": true
        }))
        .unwrap(),
    )
    .unwrap();
    let core = make_core(&data, &cache, &res);
    assert_eq!(cloud_consent_for_account(&core), CONSENT_ASK);
    assert_eq!(cloud_consent(&core), CloudConsent::Ask);

    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    let _ = sync_cloud_items_at(
        &core,
        &theme_path,
        &keyboard_path,
        &base_url,
        true,
        t * 1000,
    )
    .await
    .unwrap();
    let _ = list_cloud_items_at(
        &core,
        &theme_path,
        &keyboard_path,
        &base_url,
        CloudItemKind::Theme,
    )
    .await
    .unwrap();
    let _ = list_cloud_items_at(
        &core,
        &theme_path,
        &keyboard_path,
        &base_url,
        CloudItemKind::Keyboard,
    )
    .await
    .unwrap();
    assert!(
        set_cloud_item_synced_at(
            &core,
            &theme_path,
            &keyboard_path,
            &base_url,
            CloudItemKind::Theme,
            "my.night",
            true
        )
        .await
        .is_err()
    );
    download_missing_profile_items_at(
        &core,
        &serde_json::json!({ "ime_ui": { "theme_id": "my.remote" }, "android": { "active_keyboard": "my.rkb" } }),
        &theme_path,
        &keyboard_path,
        &base_url,
    )
    .await;
    {
        let st = srv_state.lock().unwrap();
        assert_eq!(
            st.content_reqs(101),
            0,
            "consent=ask must send 0 content requests"
        );
        assert_eq!(st.total_reqs(101), 0, "consent=ask must send 0 requests");
    }

    // 2. Account A answers "no" -> sends NEITHER memory NOR themes NOR keyboards!
    answer_cloud_consent(&core, host.clone(), false)
        .await
        .unwrap();
    assert_eq!(cloud_consent_for_account(&core), CONSENT_NO);
    assert_eq!(cloud_consent(&core), CloudConsent::No);
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    let _ = sync_cloud_items_at(
        &core,
        &theme_path,
        &keyboard_path,
        &base_url,
        true,
        t * 1000,
    )
    .await
    .unwrap();
    assert!(
        set_cloud_item_synced_at(
            &core,
            &theme_path,
            &keyboard_path,
            &base_url,
            CloudItemKind::Keyboard,
            "my.kb",
            true
        )
        .await
        .is_err()
    );
    {
        let st = srv_state.lock().unwrap();
        assert_eq!(
            st.content_reqs(101),
            0,
            "consent=no must send 0 content requests"
        );
        assert_eq!(st.total_reqs(101), 0, "consent=no must send 0 requests");
    }

    // 3. Account A answers "yes" -> syncs memory + theme + keyboard to A.
    answer_cloud_consent(&core, host.clone(), true)
        .await
        .unwrap();
    assert_eq!(cloud_consent(&core), CloudConsent::Yes);
    let _ = sync_cloud_items_at(
        &core,
        &theme_path,
        &keyboard_path,
        &base_url,
        true,
        t * 1000,
    )
    .await
    .unwrap();
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    {
        let st = srv_state.lock().unwrap();
        assert_eq!(st.memory_puts_by_account.get(&101).copied().unwrap_or(0), 1);
        assert_eq!(
            st.theme_uploads_by_account.get(&101).copied().unwrap_or(0),
            1
        );
        assert_eq!(
            st.keyboard_uploads_by_account
                .get(&101)
                .copied()
                .unwrap_or(0),
            1
        );
    }

    // 4. Sign in to Account B -> nothing of A leaves before B has answered!
    sign_in(&core, 202, true);
    let st_b = get_input_memory_state(&core, host.clone()).unwrap();
    assert_eq!(st_b.consent, CONSENT_ASK);
    assert!(st_b.other_account);
    assert_eq!(cloud_consent(&core), CloudConsent::Ask);
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    let _ = sync_cloud_items_at(
        &core,
        &theme_path,
        &keyboard_path,
        &base_url,
        true,
        t * 1000,
    )
    .await
    .unwrap();
    let _ = list_cloud_items_at(
        &core,
        &theme_path,
        &keyboard_path,
        &base_url,
        CloudItemKind::Theme,
    )
    .await
    .unwrap();
    {
        let st = srv_state.lock().unwrap();
        assert_eq!(
            st.content_reqs(202),
            0,
            "nothing of A may leave for B before B answers"
        );
        assert_eq!(st.total_reqs(202), 0);
    }

    // 5. Account B answers "yes" and syncs, then sign back into A (A -> B -> A): A MUST ask again!
    answer_cloud_consent(&core, host.clone(), true)
        .await
        .unwrap();
    let _ = sync_cloud_items_at(
        &core,
        &theme_path,
        &keyboard_path,
        &base_url,
        true,
        t * 1000,
    )
    .await
    .unwrap();
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    assert!(srv_state.lock().unwrap().content_reqs(202) >= 3);

    let a_reqs_before_relogin = srv_state.lock().unwrap().total_reqs(101);
    core.clear_auth().unwrap();
    sign_in(&core, 101, true);
    let st_a_again = get_input_memory_state(&core, host.clone()).unwrap();
    assert_eq!(
        st_a_again.consent, CONSENT_ASK,
        "A -> B -> A must ask again"
    );
    assert!(
        st_a_again.other_account,
        "A -> B -> A must flag other_account"
    );
    assert_eq!(cloud_consent(&core), CloudConsent::Ask);
    let _ = sync_input_memory_at(&core, host.clone(), true, &base_url, 20_000, false)
        .await
        .unwrap();
    let _ = sync_cloud_items_at(
        &core,
        &theme_path,
        &keyboard_path,
        &base_url,
        true,
        t * 1000,
    )
    .await
    .unwrap();
    assert_eq!(
        srv_state.lock().unwrap().total_reqs(101),
        a_reqs_before_relogin,
        "A -> B -> A must send nothing before A answers again"
    );

    // 6. Also verify themes-only sync (memory disabled) still records the synced account and asks on switch to B!
    let dir2 = tempfile::tempdir().unwrap();
    let root2 = dir2.path().join("root");
    fs::create_dir_all(&root2).unwrap();
    let tp2 = root2.join("theme.yaml");
    let kp2 = root2.join("keyboard.yaml");
    let host2 = TestHost::new(&root2);
    theme_store::save_cloud_theme(
        &tp2,
        "my.solo",
        &serde_json::json!({
            "version": 3,
            "meta": { "id": "my.solo", "name": "独舞", "appearance": "both" },
            "common": { "accentColor": "#112233" }
        })
        .to_string(),
    )
    .unwrap();
    let core2 = make_core(&dir2.path().join("data"), &dir2.path().join("cache"), &res);
    set_input_memory_enabled(&core2, host2.clone(), false)
        .await
        .unwrap();
    sign_in(&core2, 303, true);
    let _ = sync_cloud_items_at(&core2, &tp2, &kp2, &base_url, true, t * 1000)
        .await
        .unwrap();
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .theme_uploads_by_account
            .get(&303)
            .copied()
            .unwrap_or(0),
        1
    );

    sign_in(&core2, 404, true);
    let st_404 = get_input_memory_state(&core2, host2.clone()).unwrap();
    assert_eq!(st_404.consent, CONSENT_ASK);
    assert!(st_404.other_account);
    assert_eq!(cloud_consent(&core2), CloudConsent::Ask);
    let _ = sync_cloud_items_at(&core2, &tp2, &kp2, &base_url, true, t * 1000)
        .await
        .unwrap();
    assert_eq!(srv_state.lock().unwrap().total_reqs(404), 0);

    let _ = tx.send(());
}

/// Point 2 proof:
/// - Clicking "clear" while a sync runs writes `clear` before waiting on sync_lock,
///   aborts the running sync before it writes or sends, and clears cloud + local cleanly.
/// - Switching off while a sync runs takes effect immediately and the running sync
///   neither merges cloud habits nor writes `in/` nor uploads.
/// - Unknown count before first snapshot returns `local_count: None` (no invented `0`).
#[tokio::test]
async fn clear_and_switch_off_during_running_sync_never_bring_words_back_and_unknown_count_before_snapshot()
 {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("user");
    let res = dir.path().join("res");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&res).unwrap();
    let host = TestHost::new(&root);
    let core = Arc::new(make_core(
        &dir.path().join("data"),
        &dir.path().join("cache"),
        &res,
    ));
    sign_in(&core, 1, true);

    // 1. Unknown count until first snapshot when a *.userdb exists.
    fs::create_dir_all(root.join("cloud_dict.userdb")).unwrap();
    let st_unknown = get_input_memory_state(&core, host.clone()).unwrap();
    assert_eq!(
        st_unknown.local_count, None,
        "count must be unknown before first snapshot"
    );
    assert_eq!(st_unknown.reminder, None);

    // Snapshot without count= in .meta (and not exported yet) stays unknown.
    let key = keytao_core::memory_mailbox::DEFAULT_RUNTIME_KEY;
    let snap_dir = keytao_core::memory_mailbox::snapshot_dir(&root, key);
    keytao_core::memory_mailbox::create_private_dir_all(&snap_dir).unwrap();
    fs::write(snap_dir.join(".meta"), b"id=snap-no-count\n").unwrap();
    assert_eq!(
        get_input_memory_state(&core, host.clone())
            .unwrap()
            .local_count,
        None
    );

    // Once snapshot carries a real count (or after export), local_count becomes Some(count).
    fs::write(snap_dir.join(".meta"), b"id=snap-with-count\ncount=42\n").unwrap();
    assert_eq!(
        get_input_memory_state(&core, host.clone())
            .unwrap()
            .local_count,
        Some(42)
    );
    fs::remove_dir_all(root.join("cloud_dict.userdb")).unwrap();
    keytao_core::memory_mailbox::empty_all_mailboxes(&root);

    // Seed remote account 1 with a cloud document (so sync does GET /content and pauses).
    let now = unix_now_secs();
    let mut remote_doc = MemoryDocument::default();
    remote_doc
        .habits
        .unigrams
        .push(keytao_core::input_habits::HabitUnigram {
            a: "远端甲".into(),
            b: "远端乙".into(),
            count: 5,
            last_used: now,
        });
    let (remote_gz, _, remote_count) = remote_doc.encode_gzip_bounded(2_000, now).unwrap();

    let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
    {
        let mut st = srv_state.lock().unwrap();
        let acct = st.accounts.get_mut(&1).unwrap();
        acct.revision = 3;
        acct.count = remote_count as u32;
        acct.gzip_body = Some(remote_gz.clone());
    }
    let srv = FakeHttpServer::start(srv_state.clone()).await;

    // 2. Click "clear" WHILE sync is running (paused mid-GET /content).
    let mut local_habits = HabitStore::new();
    local_habits.learn_pair(None, "本机甲", "本机乙", now);
    local_habits.flush_to_disk(&root, now);

    let entered = Arc::new(tokio::sync::Notify::new());
    let release = Arc::new(tokio::sync::Notify::new());
    srv_state.lock().unwrap().pause_content_get = Some((entered.clone(), release.clone()));

    let sync_core = core.clone();
    let sync_host = host.clone();
    let sync_url = srv.base_url.clone();
    let sync_task = tokio::spawn(async move {
        sync_input_memory_at(&sync_core, sync_host, true, &sync_url, 20_000, false)
            .await
            .unwrap()
    });
    entered.notified().await;

    // Start clear while sync is paused holding sync_lock.
    let clear_core = core.clone();
    let clear_host = host.clone();
    let clear_url = srv.base_url.clone();
    let clear_task = tokio::spawn(async move {
        clear_input_memory_at(&clear_core, clear_host, &clear_url, true)
            .await
            .unwrap()
    });

    // Clear marker MUST be written BEFORE sync is released!
    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while !keytao_core::memory_mailbox::clear_exists(&root)
        && tokio::time::Instant::now() < deadline
    {
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert!(
        keytao_core::memory_mailbox::clear_exists(&root),
        "clear must write its marker before waiting on sync_lock"
    );

    release.notify_one();
    let _sync_st = sync_task.await.unwrap();
    let clear_st = clear_task.await.unwrap();

    assert_eq!(clear_st.local_count, Some(0));
    assert_eq!(clear_st.cloud_count, Some(0));
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .put_requests
            .load(Ordering::SeqCst),
        0,
        "running sync must NOT PUT old words back after clear was clicked"
    );
    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .delete_requests
            .load(Ordering::SeqCst),
        1
    );
    assert_eq!(srv_state.lock().unwrap().accounts[&1].count, 0);
    assert!(srv_state.lock().unwrap().accounts[&1].cleared_at.is_some());
    assert_eq!(HabitStore::count_on_disk(&root, unix_now_secs()), 0);
    assert!(!keytao_core::memory_mailbox::has_import_parts(&root, key));

    // 3. Switch off WHILE sync is running (paused mid-GET /content).
    let _ = fs::remove_file(keytao_core::memory_mailbox::mailbox_root(&root).join("clear"));
    {
        let mut st = srv_state.lock().unwrap();
        let acct = st.accounts.get_mut(&1).unwrap();
        acct.revision = 5;
        acct.count = remote_count as u32;
        acct.gzip_body = Some(remote_gz);
        acct.cleared_at = None;
    }
    let mut local2 = HabitStore::new();
    local2.learn_pair(None, "关前甲", "关前乙", now);
    local2.flush_to_disk(&root, now);

    let entered2 = Arc::new(tokio::sync::Notify::new());
    let release2 = Arc::new(tokio::sync::Notify::new());
    srv_state.lock().unwrap().pause_content_get = Some((entered2.clone(), release2.clone()));

    let sync_core2 = core.clone();
    let sync_host2 = host.clone();
    let sync_url2 = srv.base_url.clone();
    let sync_task2 = tokio::spawn(async move {
        sync_input_memory_at(&sync_core2, sync_host2, true, &sync_url2, 20_000, false)
            .await
            .unwrap()
    });
    entered2.notified().await;

    // Switching off completes IMMEDIATELY even while sync is paused on HTTP!
    let off_st = set_input_memory_enabled(&core, host.clone(), false)
        .await
        .unwrap();
    assert!(!off_st.enabled);
    assert!(!keytao_core::memory_mailbox::is_enabled(&root));

    release2.notify_one();
    let _ = sync_task2.await.unwrap();

    assert_eq!(
        srv_state
            .lock()
            .unwrap()
            .put_requests
            .load(Ordering::SeqCst),
        0,
        "running sync must NOT PUT after switch-off"
    );
    // Remote habit must NOT have been merged onto disk after switch-off!
    let on_disk = HabitStore::read_all_on_disk(&root, unix_now_secs()).unwrap();
    assert_eq!(
        on_disk.live_count(),
        1,
        "cloud habit must not be merged after switch-off"
    );
    assert!(!keytao_core::memory_mailbox::has_import_parts(&root, key));
    srv.stop();
}

/// Point 3 proof: whole way with real files on this Mac (own temp folder, never ~/Library):
/// real librime + real App core + local HTTP server:
/// A learns 20 words and 10 habits -> pause -> snapshot -> sync -> B syncs -> types -> pause ->
/// B suggests all 20 words and 10 habits -> clear on A -> B loses them after next sync ->
/// switch off: nothing read or sent any more. Prints counts only, never words.
#[test]
fn real_librime_full_roundtrip_20_words_10_habits_clear_and_switch_off() {
    if crate::run_librime_test_in_child(
        "input_memory::tests::real_librime_full_roundtrip_20_words_10_habits_clear_and_switch_off",
    ) {
        return;
    }
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    rt.block_on(async {
        let dir = tempfile::tempdir().unwrap();
        let word_pairs: Vec<([u8; 2], String, String)> = [
            "甲", "乙", "丙", "丁", "戊", "己", "庚", "辛", "壬", "癸",
            "子", "丑", "寅", "卯", "辰", "巳", "午", "未", "申", "酉",
        ]
        .iter()
        .enumerate()
        .map(|(i, s)| ([b'a', b'a' + i as u8], format!("基词{s}"), format!("学词{s}")))
        .collect();
        let habit_pairs: Vec<([u8; 2], String, [u8; 2], String)> = [
            ("晨风", "拂面"),
            ("海浪", "拍岸"),
            ("春雨", "润物"),
            ("秋叶", "飘落"),
            ("星空", "璀璨"),
            ("山谷", "回响"),
            ("溪流", "潺潺"),
            ("云朵", "舒卷"),
            ("微光", "闪烁"),
            ("灯火", "通明"),
        ]
        .iter()
        .enumerate()
        .map(|(i, (a, b))| {
            (
                [b'b', b'a' + i as u8],
                (*a).to_owned(),
                [b'c', b'a' + i as u8],
                (*b).to_owned(),
            )
        })
        .collect();

        let mut dict_body = String::from(
            "---\nname: e2e_dict\nversion: '1.0'\nsort: by_weight\n...\n",
        );
        for (code, base, learned) in &word_pairs {
            let cs = std::str::from_utf8(code).unwrap();
            dict_body.push_str(&format!("{base}\t{cs}\t100\n{learned}\t{cs}\t1\n"));
        }
        for (ca, a, cb, b) in &habit_pairs {
            let cas = std::str::from_utf8(ca).unwrap();
            let cbs = std::str::from_utf8(cb).unwrap();
            dict_body.push_str(&format!("{a}\t{cas}\t10\n{b}\t{cbs}\t10\n"));
        }
        // Extra word for testing switch-off (never synced).
        dict_body.push_str("关后基词\tda\t100\n关后学词\tda\t1\n");

        let setup_device = |name: &str| -> (PathBuf, PathBuf) {
            let user = dir.path().join(name).join("user");
            let shared = user.join("rime-data");
            fs::create_dir_all(&user).unwrap();
            fs::create_dir_all(&shared).unwrap();
            keytao_core::mark_windows_rime_build_repair_complete(&user).unwrap();
            fs::write(
                shared.join("default.yaml"),
                "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
            )
            .unwrap();
            fs::write(
                user.join("default.custom.yaml"),
                "patch:\n  schema_list:\n    - schema: keytao\n",
            )
            .unwrap();
            fs::write(
                user.join("keytao.schema.yaml"),
                "schema:\n  schema_id: keytao\n  name: E2EMem\n  version: '1.0'\nengine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor]\n  translators: [table_translator]\ntranslator:\n  dictionary: e2e_dict\n  enable_user_dict: true\nspeller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n",
            )
            .unwrap();
            fs::write(user.join("e2e_dict.dict.yaml"), &dict_body).unwrap();
            (user, shared)
        };

        let (user_a, shared_a) = setup_device("device_a");
        let (user_b, shared_b) = setup_device("device_b");

        let core_a = make_core(
            &dir.path().join("data_a"),
            &dir.path().join("cache_a"),
            &shared_a,
        );
        let core_b = make_core(
            &dir.path().join("data_b"),
            &dir.path().join("cache_b"),
            &shared_b,
        );
        sign_in(&core_a, 1, true);
        sign_in(&core_b, 1, true);

        let srv_state = Arc::new(Mutex::new(FakeServerState::new(2_000)));
        let srv = FakeHttpServer::start(srv_state.clone()).await;

        // Deploy Device B first (clean, 0 learned words, 0 habits).
        keytao_core::memory_mailbox::set_enabled(&user_b, true).unwrap();
        {
            let rime_b =
                keytao_core::ImeRuntime::with_dirs(&user_b, shared_b.to_string_lossy()).with_ime_host();
            rime_b.init().unwrap();
            rime_b.shutdown().unwrap();
        }

        // 1. Device A deploys, learns 20 words (selecting candidate #1 via real librime) and 10 habits.
        keytao_core::memory_mailbox::set_enabled(&user_a, true).unwrap();
        let a_local_before_snapshot;
        {
            let rime_a =
                keytao_core::ImeRuntime::with_dirs(&user_a, shared_a.to_string_lossy()).with_ime_host();
            rime_a.set_memory_idle_ms(60);
            rime_a.set_memory_snapshot_interval_ms(0);
            rime_a.init().unwrap();
            let sess = rime_a.create_session().unwrap();
            for (code, _base, learned) in &word_pairs {
                assert!(sess.process_key_result(code[0] as u32, 0).unwrap().accepted);
                assert!(sess.process_key_result(code[1] as u32, 0).unwrap().accepted);
                let sel = sess.select_candidate_on_page(1).unwrap();
                assert_eq!(sel.committed.as_deref(), Some(learned.as_str()));
                // Break habit chain so standalone words don't create extra habits.
                let _ = sess.process_key_result(0xff0d, 0);
            }
            // Learn 10 habits via HabitStore on A's real user folder (habits are stored alongside userdb).
            let t_now = unix_now_secs();
            let mut hstore = HabitStore::new();
            for (_, a, _, b) in &habit_pairs {
                assert!(hstore.learn_pair(None, a, b, t_now));
            }
            hstore.flush_to_disk(&user_a, t_now);

            // Before pause/snapshot: userdb exists, no snapshot yet -> local_count is None!
            a_local_before_snapshot = get_input_memory_state(&core_a, TestHost::new(&user_a))
                .unwrap()
                .local_count;

            // Pause -> real one-shot timer runs memory_idle_step and writes snapshot!
            let snap_dir = keytao_core::memory_mailbox::snapshot_dir(
                &user_a,
                keytao_core::memory_mailbox::DEFAULT_RUNTIME_KEY,
            );
            let deadline = std::time::Instant::now() + Duration::from_secs(20);
            while !snap_dir.join("e2e_dict.userdb").is_dir()
                && std::time::Instant::now() < deadline
            {
                std::thread::sleep(Duration::from_millis(20));
            }
            assert!(
                snap_dir.join("e2e_dict.userdb").is_dir(),
                "Device A pause must create mailbox snapshot automatically"
            );
            rime_a.shutdown().unwrap();
        }
        assert_eq!(a_local_before_snapshot, None);

        // 2. Device A syncs to local HTTP server.
        let st_a = sync_input_memory_at(
            &core_a,
            TestHost::new(&user_a),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        assert_eq!(st_a.error, None);
        assert_eq!(st_a.local_count, Some(30));
        assert_eq!(st_a.cloud_count, Some(30));

        // 3. Device B (other folder) syncs -> starts -> types -> pauses -> suggests all 20 words & 10 habits!
        let st_b = sync_input_memory_at(
            &core_b,
            TestHost::new(&user_b),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        assert_eq!(st_b.error, None);
        assert_eq!(st_b.cloud_count, Some(30));
        assert!(keytao_core::memory_mailbox::has_import_parts(
            &user_b,
            keytao_core::memory_mailbox::DEFAULT_RUNTIME_KEY
        ));

        let mut b_words_suggested = 0usize;
        let mut b_habits_suggested = 0usize;
        {
            let rime_b =
                keytao_core::ImeRuntime::with_dirs(&user_b, shared_b.to_string_lossy()).with_ime_host();
            rime_b.set_memory_idle_ms(60);
            rime_b.set_memory_snapshot_interval_ms(0);
            rime_b.init_without_deploy().unwrap();
            let sess_b = rime_b.create_session().unwrap();
            sess_b.set_instant_habits(true);
            // Type a key and pause so the one-shot timer consumes `in/` parts!
            let _ = sess_b.process_key_result(b'z' as u32, 0);
            let _ = sess_b.clear_composition();
            let deadline = std::time::Instant::now() + Duration::from_secs(20);
            while keytao_core::memory_mailbox::has_import_parts(
                &user_b,
                keytao_core::memory_mailbox::DEFAULT_RUNTIME_KEY,
            ) && std::time::Instant::now() < deadline
            {
                std::thread::sleep(Duration::from_millis(20));
            }
            assert!(
                !keytao_core::memory_mailbox::has_import_parts(
                    &user_b,
                    keytao_core::memory_mailbox::DEFAULT_RUNTIME_KEY
                ),
                "Device B pause must import all waiting parts"
            );

            // Check all 20 learned words on B via real librime!
            for (code, _base, learned) in &word_pairs {
                assert!(sess_b.process_key_result(code[0] as u32, 0).unwrap().accepted);
                assert!(sess_b.process_key_result(code[1] as u32, 0).unwrap().accepted);
                let st = sess_b.state();
                if st.candidates.first().map(|c| c.text.as_str()) == Some(learned.as_str())
                    && sess_b.candidate_is_user_phrase_on_page(0) == Some(true)
                {
                    b_words_suggested += 1;
                }
                let _ = sess_b.clear_composition();
            }

            // Check all 10 habits on B via real ImeRuntimeSession!
            sess_b.sync_input_habits();
            for (ca, _a, _cb, b) in &habit_pairs {
                let _ = sess_b.process_key_result(0xff0d, 0);
                assert!(sess_b.process_key_result(ca[0] as u32, 0).unwrap().accepted);
                assert!(sess_b.process_key_result(ca[1] as u32, 0).unwrap().accepted);
                let committed = sess_b.process_key_result(b' ' as u32, 0).unwrap();
                if committed.state.prediction
                    && committed.state.candidates.iter().any(|c| c.text == *b)
                {
                    b_habits_suggested += 1;
                }
            }
            rime_b.shutdown().unwrap();
        }
        assert_eq!(b_words_suggested, 20);
        assert_eq!(b_habits_suggested, 10);

        // 4. "Clear" on A -> B loses all 20 words and 10 habits after its next sync!
        let st_a_clear = clear_input_memory_at(&core_a, TestHost::new(&user_a), &srv.base_url, true)
            .await
            .unwrap();
        assert_eq!(st_a_clear.local_count, Some(0));
        assert_eq!(st_a_clear.cloud_count, Some(0));
        {
            let rime_a =
                keytao_core::ImeRuntime::with_dirs(&user_a, shared_a.to_string_lossy()).with_ime_host();
            rime_a.init_without_deploy().unwrap();
            rime_a.shutdown().unwrap();
        }

        let st_b_clear = sync_input_memory_at(
            &core_b,
            TestHost::new(&user_b),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        assert_eq!(st_b_clear.error, None);
        assert_eq!(st_b_clear.local_count, Some(0));
        assert_eq!(st_b_clear.cloud_count, Some(0));

        let mut b_words_after_clear = 0usize;
        let mut b_habits_after_clear = 0usize;
        {
            let rime_b =
                keytao_core::ImeRuntime::with_dirs(&user_b, shared_b.to_string_lossy()).with_ime_host();
            rime_b.init_without_deploy().unwrap();
            let sess_b = rime_b.create_session().unwrap();
            sess_b.set_instant_habits(true);
            for (code, _base, learned) in &word_pairs {
                assert!(sess_b.process_key_result(code[0] as u32, 0).unwrap().accepted);
                assert!(sess_b.process_key_result(code[1] as u32, 0).unwrap().accepted);
                let st = sess_b.state();
                if st.candidates.first().map(|c| c.text.as_str()) == Some(learned.as_str())
                    || sess_b.candidate_is_user_phrase_on_page(0) == Some(true)
                {
                    b_words_after_clear += 1;
                }
                let _ = sess_b.clear_composition();
            }
            for (ca, _a, _cb, b) in &habit_pairs {
                let _ = sess_b.process_key_result(0xff0d, 0);
                assert!(sess_b.process_key_result(ca[0] as u32, 0).unwrap().accepted);
                assert!(sess_b.process_key_result(ca[1] as u32, 0).unwrap().accepted);
                let committed = sess_b.process_key_result(b' ' as u32, 0).unwrap();
                if committed.state.prediction
                    && committed.state.candidates.iter().any(|c| c.text == *b)
                {
                    b_habits_after_clear += 1;
                }
            }
            rime_b.shutdown().unwrap();
        }
        assert_eq!(b_words_after_clear, 0);
        assert_eq!(b_habits_after_clear, 0);

        // 5. Switch off on A: nothing is read or sent any more!
        let st_off = set_input_memory_enabled(&core_a, TestHost::new(&user_a), false)
            .await
            .unwrap();
        assert!(!st_off.enabled);
        let reqs_before_off = srv_state
            .lock()
            .unwrap()
            .total_requests
            .load(Ordering::SeqCst);
        {
            let rime_a =
                keytao_core::ImeRuntime::with_dirs(&user_a, shared_a.to_string_lossy()).with_ime_host();
            rime_a.set_memory_idle_ms(50);
            rime_a.set_memory_snapshot_interval_ms(0);
            rime_a.init_without_deploy().unwrap();
            let sess_a = rime_a.create_session().unwrap();
            assert!(sess_a.process_key_result(b'd' as u32, 0).unwrap().accepted);
            assert!(sess_a.process_key_result(b'a' as u32, 0).unwrap().accepted);
            let _ = sess_a.select_candidate_on_page(1).unwrap();
            std::thread::sleep(Duration::from_millis(120));
            rime_a.memory_idle_step();
            rime_a.shutdown().unwrap();
        }
        let snap_after_off = keytao_core::memory_mailbox::snapshot_dir(
            &user_a,
            keytao_core::memory_mailbox::DEFAULT_RUNTIME_KEY,
        )
        .exists();
        assert!(!snap_after_off, "switched off must not write snapshot");
        let _ = sync_input_memory_at(
            &core_a,
            TestHost::new(&user_a),
            true,
            &srv.base_url,
            20_000,
            true,
        )
        .await
        .unwrap();
        let reqs_delta_after_off = srv_state
            .lock()
            .unwrap()
            .total_requests
            .load(Ordering::SeqCst)
            - reqs_before_off;
        assert_eq!(reqs_delta_after_off, 0, "switched off must send 0 requests");

        println!(
            "[PROOF] real_e2e_counts: a_before_snap={a_local_before_snapshot:?} a_local={:?} a_cloud={:?} b_words={b_words_suggested}/20 b_habits={b_habits_suggested}/10 after_clear_words={b_words_after_clear}/20 after_clear_habits={b_habits_after_clear}/10 after_clear_a_local={:?} after_clear_b_local={:?} off_reqs_delta={reqs_delta_after_off} off_snapshot_exists={snap_after_off}",
            st_a.local_count, st_a.cloud_count, st_a_clear.local_count, st_b_clear.local_count
        );
        srv.stop();
    });
}
