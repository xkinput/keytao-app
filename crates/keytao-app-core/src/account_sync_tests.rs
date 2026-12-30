use super::*;
use crate::{AppEnv, CoreEvent, EventSink, Platform, user_words};
use serde_json::{Value, json};
use std::{collections::VecDeque, path::PathBuf, sync::Arc};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    sync::oneshot,
};

struct Sink;
impl EventSink for Sink {
    fn emit(&self, _: CoreEvent) {}
}

struct Host(
    PathBuf,
    #[cfg(target_os = "linux")] crate::ime_status::linux::ManagedImeHelper,
);
impl ImeHost for Host {
    fn user_root(&self) -> Result<PathBuf, String> {
        Ok(self.0.clone())
    }
    fn write_reload_stamp(&self, _: &Path) -> Result<Option<PathBuf>, String> {
        Ok(None)
    }
    #[cfg(target_os = "windows")]
    fn publish_english_settings(&self, _: bool) -> Result<(), String> {
        Ok(())
    }
    #[cfg(target_os = "windows")]
    fn publish_schema_switches(&self) -> Result<(), String> {
        Ok(())
    }
    #[cfg(target_os = "linux")]
    fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
        &self.1
    }
    #[cfg(target_os = "linux")]
    fn suspend_for_deploy(&self, _: String, shared: String) -> keytao_core::ImeRuntime {
        keytao_core::ImeRuntime::with_dirs(self.0.clone(), shared)
    }
    #[cfg(target_os = "linux")]
    fn resume_after_deploy(&self) -> Result<(), String> {
        Ok(())
    }
}

fn fixture() -> (tempfile::TempDir, Arc<Core>, Host) {
    let dir = tempfile::tempdir().unwrap();
    let core = Core::new(
        AppEnv {
            data_dir: dir.path().join("data"),
            cache_dir: dir.path().join("cache"),
            resource_dir: dir.path().join("resources"),
            app_version: "test".into(),
            platform: Platform::MacOs,
        },
        Arc::new(Sink),
    )
    .unwrap();
    core.import_legacy_state(Some("fixture-token".into()), Some(json!({"id":7})), false)
        .unwrap();
    let host = Host(
        dir.path().join("rime"),
        #[cfg(target_os = "linux")]
        Default::default(),
    );
    std::fs::create_dir_all(&host.0).unwrap();
    std::fs::write(
        host.0.join("keytao.user.dict.yaml"),
        "# keep me\n---\nname: keytao.user\ncolumns: [code, text, weight]\n...\n",
    )
    .unwrap();
    (dir, core, host)
}

struct Server {
    url: String,
    stop: oneshot::Sender<()>,
    task: tokio::task::JoinHandle<Vec<String>>,
}

async fn server(responses: Vec<(&str, Value)>) -> Server {
    server_with_hook(responses, |_| {}).await
}

async fn server_with_hook(
    responses: Vec<(&str, Value)>,
    mut on_request: impl FnMut(&str) + Send + 'static,
) -> Server {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let responses: VecDeque<_> = responses
        .into_iter()
        .map(|(status, body)| (status.to_owned(), body.to_string()))
        .collect();
    let (stop, mut stopped) = oneshot::channel();
    let task = tokio::spawn(async move {
        let mut requests = Vec::new();
        let mut responses = responses;
        loop {
            let incoming = tokio::select! {
                _ = &mut stopped => break,
                incoming = listener.accept() => incoming,
            };
            let (mut stream, _) = incoming.unwrap();
            let mut bytes = Vec::new();
            let mut buffer = [0; 2048];
            loop {
                let count = stream.read(&mut buffer).await.unwrap();
                assert_ne!(count, 0);
                bytes.extend_from_slice(&buffer[..count]);
                if let Some(end) = bytes.windows(4).position(|w| w == b"\r\n\r\n") {
                    let headers = String::from_utf8_lossy(&bytes[..end]);
                    let length = headers
                        .lines()
                        .find_map(|line| {
                            line.to_ascii_lowercase()
                                .strip_prefix("content-length: ")
                                .map(|v| v.parse::<usize>().unwrap())
                        })
                        .unwrap_or(0);
                    if bytes.len() >= end + 4 + length {
                        break;
                    }
                }
            }
            let request = String::from_utf8(bytes).unwrap();
            on_request(&request);
            requests.push(request);
            let (status, body) = responses
                .pop_front()
                .unwrap_or_else(|| ("500 Internal Server Error".into(), "{}".into()));
            let response = format!(
                "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            stream.write_all(response.as_bytes()).await.unwrap();
        }
        requests
    });
    Server { url, stop, task }
}

impl Server {
    async fn finish(self) -> Vec<String> {
        self.stop.send(()).unwrap();
        self.task.await.unwrap()
    }
}

fn remote(word: &str, code: &str, id: i64) -> Value {
    json!({"id":id,"word":word,"code":code,"type":"Phrase","weight":123,"userId":7})
}

fn local(core: &Core, host: &Host) -> Vec<(String, String)> {
    let mut entries: Vec<_> = user_words::list_user_words(core, "keytao", &host.0)
        .unwrap()
        .into_iter()
        .map(|v| (v.word, v.code))
        .collect();
    entries.sort();
    entries
}

fn save_base_entries(
    root: &Path,
    account: i64,
    entries: &BTreeSet<(String, String, bool)>,
) -> Result<(), CoreError> {
    let lock = user_words::lock_user_words(root)?;
    super::save_base(root, account, entries, &lock)
}

fn save_base(
    root: &Path,
    account: i64,
    entries: &BTreeSet<(String, String)>,
) -> Result<(), CoreError> {
    save_base_entries(
        root,
        account,
        &entries
            .iter()
            .map(|(word, code)| (word.clone(), code.clone(), false))
            .collect(),
    )
}

fn base_words(base: &DictionaryBase) -> BTreeSet<(String, String)> {
    base.entries
        .iter()
        .filter(|entry| !entry.2)
        .map(|entry| (entry.0.clone(), entry.1.clone()))
        .collect()
}

fn remote_marker(word: &str, code: &str, id: i64) -> Value {
    let mut entry = remote(word, code, id);
    entry["remove"] = json!(true);
    entry
}

fn overlay_result() -> UserDictionarySyncResult {
    UserDictionarySyncResult {
        file_name: String::new(),
        path: String::new(),
        count: 0,
        updated_at: String::new(),
        import_table_patched: false,
        reload_stamp_path: None,
        overlay_changed: false,
        message: "已同步用户词条".into(),
        pending: false,
        local_deletions: vec![],
        server_deletions: vec![],
    }
}

#[tokio::test]
async fn private_overlays_pull_push_guard_versions_and_keep_both_conflicting_files() {
    let (_dir, core, host) = fixture();
    let runtime = host.0.join("runtime/keytao");
    std::fs::create_dir_all(&runtime).unwrap();
    std::fs::write(runtime.join("keytao.schema.yaml"), "schema: {}").unwrap();
    let doc = |version, word| json!({"schema":"keytao","version":version,"override":"","remove":format!("{word}\tab\n")});
    let initial = doc(1, "下载");
    let uploaded = doc(2, "上传");
    let competing = doc(3, "远端");
    let mock = server(vec![
        ("200 OK", json!({"overlays":[initial.clone()]})),
        ("200 OK", json!({"overlays":[initial.clone()]})),
        ("200 OK", json!({"overlays":[initial]})),
        ("200 OK", json!({"overlay":uploaded})),
        ("200 OK", json!({"overlays":[competing]})),
        ("200 OK", json!({"overlays":[]})),
    ])
    .await;
    let api = ApiClient::new(&core, &mock.url);
    let mut result = overlay_result();
    dictionary_overlays::sync(&api, &host, &mut result)
        .await
        .unwrap();
    assert!(result.overlay_changed);
    let directory = runtime.join(".keytao-dictionary/keytao");
    let removals = directory.join("remove.txt");
    assert_eq!(std::fs::read_to_string(&removals).unwrap(), "下载\tab\n");
    let mut result = overlay_result();
    dictionary_overlays::sync(&api, &host, &mut result)
        .await
        .unwrap();
    assert!(!result.overlay_changed);
    std::fs::write(&removals, "上传\tab\n").unwrap();
    dictionary_overlays::sync(&api, &host, &mut result)
        .await
        .unwrap();
    std::fs::write(&removals, "本地\tab\n").unwrap();
    dictionary_overlays::sync(&api, &host, &mut result)
        .await
        .unwrap();
    assert!(result.message.contains("云端副本"), "{}", result.message);
    assert_eq!(std::fs::read_to_string(&removals).unwrap(), "本地\tab\n");
    let conflict: Value =
        serde_json::from_slice(&std::fs::read(directory.join("cloud-conflict-7-v3.json")).unwrap())
            .unwrap();
    assert_eq!(conflict["remove"], "远端\tab\n");
    core.update_state(|state| state.user = Some(json!({"id":8})))
        .unwrap();
    let mut result = overlay_result();
    dictionary_overlays::sync(&ApiClient::new(&core, &mock.url), &host, &mut result)
        .await
        .unwrap();
    assert!(result.message.contains("另一个账号"));
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 6);
    let put = requests
        .iter()
        .filter(|r| r.starts_with("PUT "))
        .collect::<Vec<_>>();
    assert_eq!(put.len(), 1);
    let body: Value = serde_json::from_str(put[0].split_once("\r\n\r\n").unwrap().1).unwrap();
    assert_eq!(
        body,
        json!({"schema":"keytao","override":"","remove":"上传\tab\n","expectedVersion":1})
    );
}

#[tokio::test]
async fn private_overlays_older_server_and_failed_cas_leave_local_files_intact() {
    let (_dir, core, host) = fixture();
    let runtime = host.0.join("runtime/keytao");
    let overlay = runtime.join(".keytao-dictionary/keytao-yjl");
    std::fs::create_dir_all(&overlay).unwrap();
    std::fs::write(runtime.join("keytao-yjl.schema.yaml"), "translator: {dictionary: base}\n").unwrap();
    std::fs::write(runtime.join("base.dict.yaml"), "name: base\n...\n私词\tab\n").unwrap();
    crate::dictionary_editor::edit(
        &core, Some(7), &host.0, "keytao", "keytao-yjl", "ab", &["私词".into()], &[], None, false,
    ).unwrap();
    let mock = server(vec![
        ("404 Not Found", json!({})),
        ("200 OK", json!({"overlays":[]})),
        ("409 Conflict", json!({"error":"版本已变化"})),
        ("200 OK", json!({"overlays":[]})),
    ])
    .await;
    let api = ApiClient::new(&core, &mock.url);
    let mut result = overlay_result();
    dictionary_overlays::sync(&api, &host, &mut result)
        .await
        .unwrap();
    assert!(result.message.contains("尚未提供"));
    let mut result = overlay_result();
    dictionary_overlays::sync(&api, &host, &mut result)
        .await
        .unwrap();
    assert!(result.message.contains("409"));
    assert!(!result.overlay_changed);
    core.update_state(|state| state.user = Some(json!({"id":8})))
        .unwrap();
    let mut result = overlay_result();
    dictionary_overlays::sync(&ApiClient::new(&core, &mock.url), &host, &mut result)
        .await
        .unwrap();
    assert!(result.message.contains("另一个账号"));
    assert_eq!(
        std::fs::read_to_string(overlay.join("remove.txt")).unwrap(),
        "私词\tab\n"
    );
    let requests = mock.finish().await;
    assert_eq!(requests.iter().filter(|r| r.starts_with("PUT ")).count(), 1);
}

#[tokio::test]
async fn private_overlays_account_round_trip_keeps_offline_edits_local() {
    let (_dir, core, host) = fixture();
    let runtime = host.0.join("runtime/keytao");
    std::fs::create_dir_all(&runtime).unwrap();
    std::fs::write(runtime.join("keytao.schema.yaml"), "translator: {dictionary: base}\n").unwrap();
    std::fs::write(runtime.join("base.dict.yaml"), "name: base\n...\n私词\tab\n").unwrap();
    let cloud = json!({"overlays":[{"schema":"keytao","version":1,"override":"","remove":"原词\tcd\n"}]});
    let mock = server(vec![("200 OK", cloud.clone()), ("200 OK", cloud.clone()), ("200 OK", cloud.clone()), ("200 OK", cloud)]).await;
    let api = ApiClient::new(&core, &mock.url);
    dictionary_overlays::sync(&api, &host, &mut overlay_result()).await.unwrap();
    let directory = runtime.join(".keytao-dictionary/keytao");
    let removals = directory.join("remove.txt");
    core.update_state(|s| s.user = Some(json!({"id":8}))).unwrap();
    for stale_account in [None, Some(7)] {
        let error = crate::dictionary_editor::edit(
            &core, stale_account, &host.0, "keytao", "keytao", "ab", &["私词".into()], &[], None, false,
        ).unwrap_err();
        assert!(error.to_string().contains("登录状态已更改"));
        assert_eq!(std::fs::read_to_string(&removals).unwrap(), "原词\tcd\n");
    }
    crate::dictionary_editor::edit(
        &core, Some(8), &host.0, "keytao", "keytao", "ab", &["私词".into()], &[], None, false,
    ).unwrap();
    core.update_state(|s| s.user = Some(json!({"id":7}))).unwrap();
    let mut result = overlay_result();
    dictionary_overlays::sync(&api, &host, &mut result).await.unwrap();
    assert!(result.message.contains("无法确认本地修改"));
    assert!(std::fs::read_to_string(&removals).unwrap().contains("私词\tab"));
    core.clear_auth().unwrap();
    std::fs::write(&removals, "未登录私词\tef\n").unwrap();
    core.update_state(|s| { s.user = Some(json!({"id":7})); s.auth_token = Some("new-token".into()); }).unwrap();
    let mut result = overlay_result();
    dictionary_overlays::sync(&api, &host, &mut result).await.unwrap();
    assert!(result.message.contains("无法确认本地修改"));
    assert_eq!(std::fs::read_to_string(&removals).unwrap(), "未登录私词\tef\n");
    std::fs::write(&removals, "").unwrap();
    let mut result = overlay_result();
    dictionary_overlays::sync(&api, &host, &mut result).await.unwrap();
    assert!(result.overlay_changed);
    assert_eq!(std::fs::read_to_string(removals).unwrap(), "原词\tcd\n");
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 4);
    assert!(requests.iter().all(|r| r.starts_with("GET ")));
}

#[tokio::test]
async fn private_overlays_without_an_owner_stay_local_on_first_sync() {
    let (_dir, core, host) = fixture();
    let runtime = host.0.join("runtime/keytao");
    let directory = runtime.join(".keytao-dictionary/keytao");
    std::fs::create_dir_all(&directory).unwrap();
    std::fs::write(runtime.join("keytao.schema.yaml"), "schema: {}").unwrap();
    let removals = directory.join("remove.txt");
    std::fs::write(&removals, "旧词\tab\n").unwrap();
    let mock = server(vec![("200 OK", json!({"overlays":[]}))]).await;
    let mut result = overlay_result();
    dictionary_overlays::sync(&ApiClient::new(&core, &mock.url), &host, &mut result).await.unwrap();
    assert!(result.message.contains("无法确认本地修改"));
    assert_eq!(std::fs::read_to_string(removals).unwrap(), "旧词\tab\n");
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 1);
    assert!(requests[0].starts_with("GET "));
}

#[tokio::test]
async fn private_overlays_saved_by_owner_resume_after_login() {
    let (_dir, core, host) = fixture();
    let runtime = host.0.join("runtime/keytao");
    std::fs::create_dir_all(&runtime).unwrap();
    std::fs::write(runtime.join("keytao.schema.yaml"), "translator: {dictionary: base}\n").unwrap();
    std::fs::write(runtime.join("base.dict.yaml"), "name: base\n...\n私词\tab\n").unwrap();
    crate::dictionary_editor::edit(
        &core, Some(7), &host.0, "keytao", "keytao", "ab", &["私词".into()], &[], None, false,
    ).unwrap();
    core.update_state(|s| s.user = Some(json!({"id":8}))).unwrap();
    core.update_state(|s| s.user = Some(json!({"id":7}))).unwrap();
    let mock = server(vec![
        ("200 OK", json!({"overlays":[]})),
        ("200 OK", json!({"overlay":{"schema":"keytao","version":1,"override":"","remove":"私词\tab\n"}})),
    ]).await;
    dictionary_overlays::sync(&ApiClient::new(&core, &mock.url), &host, &mut overlay_result()).await.unwrap();
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 2);
    let (headers, body) = requests[1].split_once("\r\n\r\n").unwrap();
    assert!(headers.starts_with("PUT "));
    assert_eq!(serde_json::from_str::<Value>(body).unwrap()["remove"], "私词\tab\n");
}

#[tokio::test]
async fn private_overlays_acknowledge_upload_while_owner_keeps_editing() {
    let (_dir, core, host) = fixture();
    let runtime = host.0.join("runtime/keytao");
    std::fs::create_dir_all(&runtime).unwrap();
    std::fs::write(runtime.join("keytao.schema.yaml"), "schema: {}").unwrap();
    let removals = runtime.join(".keytao-dictionary/keytao/remove.txt");
    let snapshot = |version, word| json!({"schema":"keytao","version":version,"override":"","remove":format!("{word}\tab\n")});
    let first = snapshot(1, "初稿");
    let final_doc = snapshot(2, "修订");
    let edit_path = removals.clone();
    let mock = server_with_hook(vec![
        ("200 OK", json!({"overlays":[]})),
        ("200 OK", json!({"overlays":[]})),
        ("200 OK", json!({"overlay":first})),
        ("200 OK", json!({"overlays":[first]})),
        ("200 OK", json!({"overlay":final_doc})),
    ], move |request| {
        if request.starts_with("PUT ") && request.contains("初稿") {
            std::fs::write(&edit_path, "修订\tab\n").unwrap();
        }
    }).await;
    let api = ApiClient::new(&core, &mock.url);
    dictionary_overlays::sync(&api, &host, &mut overlay_result()).await.unwrap();
    std::fs::write(&removals, "初稿\tab\n").unwrap();
    for _ in 0..2 {
        let mut result = overlay_result();
        dictionary_overlays::sync(&api, &host, &mut result).await.unwrap();
        assert!(!result.message.contains("未完成"), "{}", result.message);
    }
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 5);
    assert!(requests[4].starts_with("PUT ") && requests[4].contains("修订"));
}

#[tokio::test]
async fn ime_word_action_provenance_signed_in_signed_out_and_concurrent_sync() {
    let (_dir, core, host) = fixture();
    let data_dir = core.env().data_dir.clone();
    let runtime = host.0.join("runtime/keytao");
    std::fs::create_dir_all(&runtime).unwrap();
    std::fs::write(runtime.join("keytao.schema.yaml"), "translator: {dictionary: keytao}\n").unwrap();
    std::fs::write(
        runtime.join("keytao.dict.yaml"),
        "name: keytao\nsort: original\n...\n甲\taa\n乙\taa\n丙\taa\n",
    )
    .unwrap();

    // Case 1: Account 7 is signed in in the App. Keyboard hides 乙 -> cloud sync uploads without question.
    crate::dictionary_editor::ime_candidate_word_action(
        &host.0,
        Some(&data_dir),
        "keytao",
        "keytao",
        "hide_candidate",
        "乙",
        "aa",
        None,
        None,
        None,
    )
    .unwrap();
    let overlay_dir = runtime.join(".keytao-dictionary/keytao");
    let first_remove = std::fs::read_to_string(overlay_dir.join("remove.txt")).unwrap();
    let first_override = std::fs::read_to_string(overlay_dir.join("override.dict.yaml")).unwrap();
    let v1 = json!({"schema":"keytao","version":1,"override":first_override,"remove":first_remove});
    let mock = server(vec![
        ("200 OK", json!({"overlays":[]})),
        ("200 OK", json!({"overlay":v1.clone()})),
    ])
    .await;
    let api = ApiClient::new(&core, &mock.url);
    let mut result = overlay_result();
    dictionary_overlays::sync(&api, &host, &mut result).await.unwrap();
    assert!(
        !result.message.contains("无法确认") && !result.message.contains("未完成"),
        "signed-in keyboard edit must sync without question: {}",
        result.message
    );
    let reqs = mock.finish().await;
    assert_eq!(reqs.iter().filter(|r| r.starts_with("PUT ")).count(), 1);

    // Case 2: Keyboard makes a second edit (pin 丙) WHILE App is mid-PUT uploading a first edit (hide 甲).
    // First sync acknowledges v2 without losing the concurrent edit; next sync uploads v3 cleanly.
    crate::dictionary_editor::ime_candidate_word_action(
        &host.0,
        Some(&data_dir),
        "keytao",
        "keytao",
        "hide_candidate",
        "甲",
        "aa",
        None,
        None,
        None,
    )
    .unwrap();
    let mid_remove = std::fs::read_to_string(overlay_dir.join("remove.txt")).unwrap();
    let mid_override = std::fs::read_to_string(overlay_dir.join("override.dict.yaml")).unwrap();
    let v2 = json!({"schema":"keytao","version":2,"override":mid_override,"remove":mid_remove});
    let concurrent_root = host.0.clone();
    let concurrent_data = data_dir.clone();
    let after_concurrent = std::sync::Arc::new(std::sync::Mutex::new(None::<(String, String)>));
    let after_slot = after_concurrent.clone();
    let overlay_dir_hook = overlay_dir.clone();
    let mock_concurrent = server_with_hook(
        vec![
            ("200 OK", json!({"overlays":[v1.clone()]})),
            ("200 OK", json!({"overlay":v2.clone()})),
        ],
        move |request| {
            if request.starts_with("PUT ") {
                crate::dictionary_editor::ime_candidate_word_action(
                    &concurrent_root,
                    Some(&concurrent_data),
                    "keytao",
                    "keytao",
                    "replace_candidate",
                    "丙",
                    "aa",
                    Some("丁"),
                    Some("aa"),
                    None,
                )
                .unwrap();
                let ov = std::fs::read_to_string(overlay_dir_hook.join("override.dict.yaml")).unwrap();
                let rm = std::fs::read_to_string(overlay_dir_hook.join("remove.txt")).unwrap();
                *after_slot.lock().unwrap() = Some((ov, rm));
            }
        },
    )
    .await;
    let mut r1 = overlay_result();
    dictionary_overlays::sync(&ApiClient::new(&core, &mock_concurrent.url), &host, &mut r1)
        .await
        .unwrap();
    assert!(!r1.message.contains("未完成"), "mid-PUT sync must succeed: {}", r1.message);
    let _ = mock_concurrent.finish().await;
    let (ov_v3, rm_v3) = after_concurrent.lock().unwrap().clone().expect("hook ran");
    assert!(ov_v3.contains("丁\taa"), "concurrent keyboard edit must be preserved on disk");
    let v3 = json!({"schema":"keytao","version":3,"override":ov_v3,"remove":rm_v3});
    let mock_followup = server(vec![
        ("200 OK", json!({"overlays":[v2.clone()]})),
        ("200 OK", json!({"overlay":v3.clone()})),
    ])
    .await;
    let mut r2 = overlay_result();
    dictionary_overlays::sync(&ApiClient::new(&core, &mock_followup.url), &host, &mut r2)
        .await
        .unwrap();
    assert!(
        !r2.message.contains("无法确认") && !r2.message.contains("未完成"),
        "follow-up sync after concurrent keyboard edit must upload cleanly: {}",
        r2.message
    );
    let reqs_followup = mock_followup.finish().await;
    assert_eq!(reqs_followup.iter().filter(|r| r.starts_with("PUT ")).count(), 1);
    assert!(reqs_followup[1].contains("丁\\taa"));

    // Case 3: Nobody is signed in in the App -> keyboard edit belongs to nobody (same as App edit).
    // If account 7 signs back in later, sync must NOT blindly claim/upload or lose the unowned edit.
    core.clear_auth().unwrap();
    crate::dictionary_editor::ime_candidate_word_action(
        &host.0,
        Some(&data_dir),
        "keytao",
        "keytao",
        "replace_candidate",
        "丁",
        "aa",
        Some("未登录词"),
        Some("aa"),
        None,
    )
    .unwrap();
    core.update_state(|s| {
        s.user = Some(json!({"id": 7}));
        s.auth_token = Some("signed-back-in-token".into());
    })
    .unwrap();
    let mock_unowned = server(vec![("200 OK", json!({"overlays":[v3]}))]).await;
    let mut r_unowned = overlay_result();
    dictionary_overlays::sync(&ApiClient::new(&core, &mock_unowned.url), &host, &mut r_unowned)
        .await
        .unwrap();
    assert!(
        r_unowned.message.contains("无法确认本地修改"),
        "unowned keyboard edit must stay local and not be silently claimed: {}",
        r_unowned.message
    );
    assert!(
        std::fs::read_to_string(overlay_dir.join("override.dict.yaml"))
            .unwrap()
            .contains("未登录词\taa"),
        "unowned keyboard edit must not be lost",
    );
    let reqs_unowned = mock_unowned.finish().await;
    assert_eq!(reqs_unowned.len(), 1);
    assert!(reqs_unowned[0].starts_with("GET "));
}

#[test]
fn old_remote_entries_and_sync_bases_default_to_personal_words() {
    let entry: RemoteEntry = serde_json::from_value(remote("word", "aaaa", 12)).unwrap();
    assert!(!entry.remove);
    let base: DictionaryBase = serde_json::from_value(json!({
        "instance": "legacy-instance",
        "entries": [["word", "aaaa"]],
    }))
    .unwrap();
    assert_eq!(
        base.entries,
        BTreeSet::from([("word".into(), "aaaa".into(), false)])
    );
}

#[tokio::test]
async fn regression_legacy_marker_posts_never_create_personal_rows() {
    let (_dir, core, host) = fixture();
    user_words::set_user_word_removed(&core, "keytao", &host.0, "stock", "aaaa", true).unwrap();
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("personal","bbbb",12)],"total":1}),
        ),
        ("200 OK", json!({"entry":remote("stock","aaaa",13)})),
    ])
    .await;
    let result =
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
    let requests = mock.finish().await;
    assert_eq!(
        requests.len(),
        1,
        "legacy servers must not receive marker POSTs"
    );
    result.unwrap();
    assert!(
        !std::fs::read_to_string(host.0.join("keytao.user.dict.yaml"))
            .unwrap()
            .contains("stock")
    );
}

#[tokio::test]
async fn regression_legacy_servers_keep_markers_local_and_sync_personal_words() {
    for empty_remote in [false, true] {
        for previously_synced in [false, true] {
            let (_dir, core, host) = fixture();
            user_words::set_user_word_removed(&core, "keytao", &host.0, "stock", "aaaa", true)
                .unwrap();
            user_words::add_user_word(&core, "keytao", &host.0, "personal", "cccc", None).unwrap();
            let marker = ("stock".into(), "aaaa".into(), true);
            if previously_synced {
                save_base_entries(&host.0, 7, &BTreeSet::from([marker.clone()])).unwrap();
            }
            let mut entries = Vec::new();
            if !empty_remote {
                entries.push(remote("remote", "bbbb", 12));
            }
            let mut synced = entries.clone();
            synced.push(remote("personal", "cccc", 13));
            let mock = server(vec![
                ("200 OK", json!({"total":entries.len(),"entries":entries})),
                ("200 OK", json!({"entry":remote("personal","cccc",13)})),
                ("200 OK", json!({"total":synced.len(),"entries":synced})),
            ])
            .await;
            for _ in 0..2 {
                let result =
                    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
                        .await;
                assert!(
                    result.is_ok(),
                    "legacy sync must succeed: {:?}",
                    result.err()
                );
                let markers = user_words::read_user_word_removals(&host.0).unwrap();
                assert_eq!(markers.len(), 1);
                assert_eq!(markers[0].word, "stock");
                let dictionary =
                    std::fs::read_to_string(host.0.join("keytao.user.dict.yaml")).unwrap();
                assert!(!dictionary.contains("stock"));
                assert!(dictionary.contains("personal"));
                assert_eq!(dictionary.contains("remote"), !empty_remote);
                let base: DictionaryBase =
                    serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
                assert_eq!(base.entries.contains(&marker), previously_synced);
            }
            let requests = mock.finish().await;
            assert_eq!(requests.len(), 3);
            assert_eq!(
                serde_json::from_str::<Value>(requests[1].split("\r\n\r\n").nth(1).unwrap())
                    .unwrap(),
                json!({"word":"personal","code":"cccc","type":"Phrase","replacePublic":false})
            );
        }
    }
}

#[tokio::test]
async fn regression_marker_upload_waits_for_explicit_server_support() {
    let (_dir, core, host) = fixture();
    user_words::set_user_word_removed(&core, "keytao", &host.0, "stock", "aaaa", true).unwrap();
    let mut supported = remote("personal", "bbbb", 12);
    supported["remove"] = json!(false);
    let mock = server(vec![
        ("200 OK", json!({"entries":[],"total":0})),
        ("200 OK", json!({"entries":[supported],"total":1})),
        ("200 OK", json!({"entry":remote_marker("stock","aaaa",13)})),
    ])
    .await;
    for _ in 0..2 {
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
    }
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 3);
    assert!(requests[0].starts_with("GET "));
    assert!(requests[1].starts_with("GET "));
    assert_eq!(
        serde_json::from_str::<Value>(requests[2].split("\r\n\r\n").nth(1).unwrap()).unwrap(),
        json!({"word":"stock","code":"aaaa","type":"Phrase","remove":true,"replacePublic":false})
    );
    let dictionary = std::fs::read_to_string(host.0.join("keytao.user.dict.yaml")).unwrap();
    assert!(!dictionary.contains("stock"));
}

#[tokio::test]
async fn regression_marker_deletion_history_survives_legacy_server() {
    let (_dir, core, host) = fixture();
    save_base_entries(
        &host.0,
        7,
        &BTreeSet::from([("stock".into(), "aaaa".into(), true)]),
    )
    .unwrap();
    let mut supported = remote("personal", "bbbb", 12);
    supported["remove"] = json!(false);
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("personal","bbbb",12)],"total":1}),
        ),
        (
            "200 OK",
            json!({"entries":[supported,remote_marker("stock","aaaa",13)],"total":2}),
        ),
        ("200 OK", json!({"success":true})),
    ])
    .await;
    for _ in 0..2 {
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
        assert!(
            user_words::read_user_word_removals(&host.0)
                .unwrap()
                .is_empty()
        );
    }
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 3);
    assert!(requests[2].starts_with("DELETE /api/user/dictionary/13 HTTP/1.1"));
    let base: DictionaryBase =
        serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
    assert!(base.entries.iter().all(|key| !key.2));
}

#[tokio::test]
async fn remove_markers_round_trip_without_becoming_dictionary_lines() {
    let (_dir, core, host) = fixture();
    user_words::set_user_word_removed(&core, "keytao", &host.0, "local", "aaaa", true).unwrap();
    let mock = server(vec![
        ("200 OK", json!({"entries":[remote_marker("remote","bbbb",12)],"total":1})),
        ("200 OK", json!({"entry":remote_marker("local","aaaa",13)})),
        ("200 OK", json!({"entries":[remote_marker("remote","bbbb",12),remote_marker("local","aaaa",13)],"total":2})),
    ])
    .await;
    for _ in 0..2 {
        let result = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
        assert_eq!(result.count, 2);
        let entries = user_words::list_user_words(&core, "keytao", &host.0).unwrap();
        assert_eq!(entries.len(), 2);
        assert!(entries.iter().all(|entry| entry.remove));
    }
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 3);
    assert_eq!(
        serde_json::from_str::<Value>(requests[1].split("\r\n\r\n").nth(1).unwrap()).unwrap(),
        json!({"word":"local","code":"aaaa","type":"Phrase","remove":true,"replacePublic":false})
    );
    let content = std::fs::read_to_string(host.0.join("keytao.user.dict.yaml")).unwrap();
    assert!(!content.contains("local"));
    assert!(!content.contains("remote"));
    assert_eq!(
        std::fs::read_to_string(host.0.join("keytao.user.remove.txt")).unwrap(),
        "local\taaaa\nremote\tbbbb\n"
    );
}

#[tokio::test]
async fn marker_and_same_word_personal_entry_sync_independently() {
    let (_dir, core, host) = fixture();
    user_words::add_user_word(&core, "keytao", &host.0, "same", "aaaa", None).unwrap();
    user_words::set_user_word_removed(&core, "keytao", &host.0, "same", "aaaa", true).unwrap();
    let mut personal = remote("same", "aaaa", 12);
    personal["remove"] = json!(false);
    let mock = server(vec![
        ("200 OK", json!({"entries":[personal],"total":1})),
        ("200 OK", json!({"entry":remote_marker("same","aaaa",13)})),
        (
            "200 OK",
            json!({"entries":[remote("same","aaaa",12),remote_marker("same","aaaa",13)],"total":2}),
        ),
    ])
    .await;
    for _ in 0..2 {
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
    }
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 3);
    let entries = user_words::list_user_words(&core, "keytao", &host.0).unwrap();
    assert_eq!(entries.len(), 2);
    assert_eq!(entries.iter().filter(|entry| entry.remove).count(), 1);
    let content = std::fs::read_to_string(host.0.join("keytao.user.dict.yaml")).unwrap();
    assert_eq!(
        content
            .lines()
            .filter(|line| line.split('\t').nth(1) == Some("same"))
            .count(),
        1
    );
    let base: DictionaryBase =
        serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
    assert_eq!(
        base.entries,
        BTreeSet::from([
            ("same".into(), "aaaa".into(), false),
            ("same".into(), "aaaa".into(), true),
        ])
    );
}

#[tokio::test]
async fn marker_deletions_preserve_same_word_personal_entries_on_both_sides() {
    for delete_on_server in [false, true] {
        let (_dir, core, host) = fixture();
        user_words::add_user_word(&core, "keytao", &host.0, "same", "aaaa", None).unwrap();
        user_words::set_user_word_removed(&core, "keytao", &host.0, "same", "aaaa", true).unwrap();
        save_base_entries(
            &host.0,
            7,
            &BTreeSet::from([
                ("same".into(), "aaaa".into(), false),
                ("same".into(), "aaaa".into(), true),
            ]),
        )
        .unwrap();
        let mut entries = vec![remote("same", "aaaa", 12)];
        entries[0]["remove"] = json!(false);
        if delete_on_server {
            user_words::set_user_word_removed(&core, "keytao", &host.0, "same", "aaaa", false)
                .unwrap();
            entries.push(remote_marker("same", "aaaa", 13));
        }
        let mock = server(vec![
            ("200 OK", json!({"total":entries.len(),"entries":entries})),
            ("200 OK", json!({"success":true})),
        ])
        .await;
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
        let requests = mock.finish().await;
        assert_eq!(requests.len(), if delete_on_server { 2 } else { 1 });
        if delete_on_server {
            assert!(requests[1].starts_with("DELETE /api/user/dictionary/13 HTTP/1.1"));
        }
        let local = user_words::list_user_words(&core, "keytao", &host.0).unwrap();
        assert_eq!(local.len(), 1);
        assert!(!local[0].remove);
        assert!(
            user_words::read_user_word_removals(&host.0)
                .unwrap()
                .is_empty()
        );
    }
}

#[tokio::test]
async fn marker_edit_during_sync_rejects_stale_pull() {
    let (_dir, core, host) = fixture();
    user_words::add_user_word(&core, "keytao", &host.0, "upload", "aaaa", None).unwrap();
    let editing_core = core.clone();
    let root = host.0.clone();
    let mock = server_with_hook(
        vec![
            (
                "200 OK",
                json!({"entries":[remote_marker("pulled","bbbb",12)],"total":1}),
            ),
            ("200 OK", json!({"entry":remote("upload","aaaa",13)})),
        ],
        move |request| {
            if request.starts_with("POST /api/user/dictionary HTTP/1.1") {
                user_words::set_user_word_removed(
                    &editing_core,
                    "keytao",
                    &root,
                    "edited",
                    "cccc",
                    true,
                )
                .unwrap();
            }
        },
    )
    .await;
    let result =
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
    assert_eq!(mock.finish().await.len(), 2);
    assert!(
        result
            .err()
            .unwrap()
            .to_string()
            .contains("changed during sync")
    );
    let markers = user_words::read_user_word_removals(&host.0).unwrap();
    assert_eq!(markers.len(), 1);
    assert_eq!(markers[0].word, "edited");
}

#[tokio::test]
async fn confirmed_deletions_match_remove_flag() {
    for remove in [false, true] {
        let (_dir, core, host) = fixture();
        save_base_entries(
            &host.0,
            7,
            &BTreeSet::from([
                ("same".into(), "aaaa".into(), false),
                ("same".into(), "aaaa".into(), true),
            ]),
        )
        .unwrap();
        let mock = server(vec![
            ("200 OK", json!({"entries":[remote("same","aaaa",12),remote_marker("same","aaaa",13)],"total":2})),
            ("200 OK", json!({"success":true})),
        ])
        .await;
        let result = sync_user_dictionary_at(
            &core,
            &host,
            "fixture-token".into(),
            &mock.url,
            Some(UserDictionaryDeletionConfirmation {
                local_deletions: Vec::new(),
                server_deletions: vec![UserDictionaryDeletion {
                    word: "same".into(),
                    code: "aaaa".into(),
                    remove,
                }],
            }),
        )
        .await
        .unwrap();
        assert!(!result.pending);
        let requests = mock.finish().await;
        assert_eq!(requests.len(), 2);
        let id = if remove { 13 } else { 12 };
        assert!(requests[1].starts_with(&format!("DELETE /api/user/dictionary/{id} HTTP/1.1")));
        let base: DictionaryBase =
            serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
        assert_eq!(
            base.entries,
            BTreeSet::from([("same".into(), "aaaa".into(), !remove)])
        );
    }
}

#[tokio::test]
async fn private_weights_round_trip_without_applying_public_phrase_minimum() {
    let (_dir, core, host) = fixture();
    let mut uploaded = Vec::new();
    for (id, weight) in [0, 80, 90, 1_000_000].into_iter().enumerate() {
        let code = format!("code{id}");
        user_words::add_user_word(&core, "keytao", &host.0, "word", &code, Some(weight.to_string())).unwrap();
        let mut entry = remote("word", &code, id as i64 + 1);
        entry["weight"] = json!(weight);
        uploaded.push(entry);
    }
    let mut responses = vec![("200 OK", json!({"entries":[],"total":0}))];
    responses.extend(uploaded.iter().map(|entry| ("200 OK", json!({"entry":entry}))));
    let api = server(responses).await;
    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &api.url, None).await.unwrap();
    let requests = api.finish().await;
    assert_eq!(requests.len(), 5);
    for (request, expected) in requests[1..].iter().zip(&uploaded) {
        let body: Value = serde_json::from_str(request.split_once("\r\n\r\n").unwrap().1).unwrap();
        assert_eq!(body["weight"], expected["weight"]);
    }

    let (_second, core, host) = fixture();
    let api = server(vec![("200 OK", json!({"entries":uploaded,"total":4}))]).await;
    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &api.url, None).await.unwrap();
    assert_eq!(api.finish().await.len(), 1);
    let rows = user_words::list_user_words(&core, "keytao", &host.0).unwrap();
    assert_eq!(rows.len(), 4);
    for (row, expected) in rows.iter().zip(uploaded) {
        assert_eq!(row.code, expected["code"].as_str().unwrap());
        assert_eq!(row.weight, Some(expected["weight"].to_string()));
    }
}

#[tokio::test]
async fn first_sync_unions_local_and_remote_preserving_file_and_remote_weight() {
    let (_dir, core, host) = fixture();
    user_words::add_user_word(&core, "keytao", &host.0, "local", "aaaa", None).unwrap();
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("remote","bbbb",12)],"total":1}),
        ),
        ("200 OK", json!({"entry":remote("local","aaaa",13)})),
    ])
    .await;
    let result =
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
    let requests = mock.finish().await;
    assert!(result.is_ok(), "{}", result.err().unwrap());
    assert_eq!(
        local(&core, &host),
        [
            ("local".into(), "aaaa".into()),
            ("remote".into(), "bbbb".into())
        ]
    );
    let contents = std::fs::read_to_string(host.0.join("keytao.user.dict.yaml")).unwrap();
    assert!(contents.starts_with("# keep me\n"));
    assert!(contents.contains("bbbb\tremote\t123"));
    assert!(requests[0].starts_with("GET /api/user/dictionary HTTP/1.1"));
    assert!(requests[1].starts_with("POST /api/user/dictionary HTTP/1.1"));
    assert_eq!(
        serde_json::from_str::<Value>(requests[1].split("\r\n\r\n").nth(1).unwrap()).unwrap(),
        json!({"word":"local","code":"aaaa","type":"Phrase","replacePublic":false})
    );
}

#[tokio::test]
async fn sync_batches_personal_rows_and_removal_markers_together() {
    let (_dir, core, host) = fixture();
    let dictionary = host.0.join(USER_DICTIONARY);
    let markers = host.0.join(USER_WORD_REMOVALS);
    let header = "# keep me\n---\nname: keytao.user\ncolumns: [code, text, weight]\n...\n";
    std::fs::write(
        &dictionary,
        format!("{header}aaaa\tdrop-first\t10\n# keep row comment\nkkkk\tkeep\t30\nbbbb\tdrop-last\t20\n"),
    )
    .unwrap();
    std::fs::write(&markers, "drop-marker\tdddd\n").unwrap();
    save_base_entries(
        &host.0,
        7,
        &BTreeSet::from([
            ("drop-first".into(), "aaaa".into(), false),
            ("drop-last".into(), "bbbb".into(), false),
            ("drop-marker".into(), "dddd".into(), true),
            ("keep".into(), "kkkk".into(), false),
        ]),
    )
    .unwrap();
    let before = std::fs::read_to_string(&dictionary).unwrap();
    let instance = dictionary_instance(&before).unwrap();
    let mock = server(vec![(
        "200 OK",
        json!({"entries":[
            remote("keep", "kkkk", 1), remote("new-a", "cccc", 2), remote("new-b", "eeee", 3),
            remote_marker("new-a", "cccc", 4), remote_marker("new-b", "eeee", 5)
        ], "total":5}),
    )])
    .await;

    let result = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
        .await
        .unwrap();
    assert!(!result.pending);
    assert_eq!(result.count, 5);
    assert_eq!(mock.finish().await.len(), 1);
    assert_eq!(
        std::fs::read_to_string(&dictionary).unwrap(),
        format!(
            "{header}# keep row comment\nkkkk\tkeep\t30\n{INSTANCE_PREFIX}{instance}\ncccc\tnew-a\t123\neeee\tnew-b\t123\n"
        ),
    );
    assert_eq!(
        std::fs::read_to_string(&markers).unwrap(),
        "new-a\tcccc\nnew-b\teeee\n"
    );
}

#[tokio::test]
async fn interrupted_upload_preserves_base_for_later_local_deletion() {
    for first_sync in [false, true] {
        let (_dir, core, host) = fixture();
        for (word, code) in [("keep", "kkkk"), ("A", "aaaa"), ("B", "bbbb")] {
            user_words::add_user_word(&core, "keytao", &host.0, word, code, None).unwrap();
        }
        if !first_sync {
            save_base(
                &host.0,
                7,
                &BTreeSet::from([("keep".into(), "kkkk".into())]),
            )
            .unwrap();
        }
        let mock = server(vec![
            (
                "200 OK",
                json!({"entries":[remote("keep","kkkk",12)],"total":1}),
            ),
            ("200 OK", json!({"entry":remote("A","aaaa",13)})),
            (
                "500 Internal Server Error",
                json!({"error":"upload failed"}),
            ),
            (
                "200 OK",
                json!({"entries":[remote("keep","kkkk",12),remote("A","aaaa",13)],"total":2}),
            ),
            ("200 OK", json!({"entry":remote("B","bbbb",14)})),
            ("200 OK", json!({"success":true})),
        ])
        .await;
        let error = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .err()
            .unwrap();
        assert!(error.to_string().contains("500"), "{error}");
        let entry = user_words::list_user_words(&core, "keytao", &host.0)
            .unwrap()
            .into_iter()
            .find(|entry| entry.word == "A")
            .unwrap();
        user_words::delete_user_word(
            &core,
            "keytao",
            &host.0,
            entry.id,
            &entry.word,
            &entry.code,
            entry.weight.as_deref(),
            entry.remove,
        )
            .unwrap();
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
        let requests = mock.finish().await;
        assert_eq!(
            local(&core, &host),
            [("B".into(), "bbbb".into()), ("keep".into(), "kkkk".into())],
            "sync resurrected an acknowledged upload after its local deletion (first_sync={first_sync})"
        );
        assert_eq!(requests.len(), 6);
        assert!(requests[0].starts_with("GET /api/user/dictionary HTTP/1.1"));
        for (index, word) in [(1, "A"), (2, "B"), (4, "B")] {
            assert!(requests[index].starts_with("POST /api/user/dictionary HTTP/1.1"));
            let body: Value =
                serde_json::from_str(requests[index].split("\r\n\r\n").nth(1).unwrap()).unwrap();
            assert_eq!(body["word"], word);
        }
        assert!(requests[3].starts_with("GET /api/user/dictionary HTTP/1.1"));
        assert!(requests[5].starts_with("DELETE /api/user/dictionary/13 HTTP/1.1"));
        let saved: DictionaryBase =
            serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
        assert_eq!(
            base_words(&saved),
            BTreeSet::from([("B".into(), "bbbb".into()), ("keep".into(), "kkkk".into())])
        );
    }
}

#[tokio::test]
async fn failed_sync_records_matching_entries_for_later_local_deletion() {
    let (_dir, core, host) = fixture();
    for (word, code) in [("shared", "ssss"), ("upload", "uuuu")] {
        user_words::add_user_word(&core, "keytao", &host.0, word, code, None).unwrap();
    }
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("shared","ssss",12)],"total":1}),
        ),
        (
            "500 Internal Server Error",
            json!({"error":"upload failed"}),
        ),
        (
            "200 OK",
            json!({"entries":[remote("shared","ssss",12)],"total":1}),
        ),
        ("200 OK", json!({"entry":remote("upload","uuuu",13)})),
        ("200 OK", json!({"success":true})),
    ])
    .await;
    let error = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
        .await
        .err()
        .unwrap();
    assert!(error.to_string().contains("500"), "{error}");
    let entry = user_words::list_user_words(&core, "keytao", &host.0)
        .unwrap()
        .into_iter()
        .find(|entry| entry.word == "shared")
        .unwrap();
    user_words::delete_user_word(
        &core,
        "keytao",
        &host.0,
        entry.id,
        &entry.word,
        &entry.code,
        entry.weight.as_deref(),
        entry.remove,
    )
        .unwrap();
    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
        .await
        .unwrap();
    let requests = mock.finish().await;
    assert_eq!(local(&core, &host), [("upload".into(), "uuuu".into())]);
    assert_eq!(requests.len(), 5);
    assert!(requests[4].starts_with("DELETE /api/user/dictionary/12 HTTP/1.1"));
}

#[tokio::test]
async fn failed_sync_preserves_original_error_when_dictionary_disappears() {
    let (_dir, core, host) = fixture();
    user_words::add_user_word(&core, "keytao", &host.0, "upload", "uuuu", None).unwrap();
    let dictionary = host.0.join("keytao.user.dict.yaml");
    let mock = server_with_hook(
        vec![
            ("200 OK", json!({"entries":[],"total":0})),
            (
                "500 Internal Server Error",
                json!({"error":"upload failed"}),
            ),
        ],
        move |request| {
            if request.starts_with("POST /api/user/dictionary HTTP/1.1") {
                std::fs::remove_file(&dictionary).unwrap();
            }
        },
    )
    .await;
    let error = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
        .await
        .err()
        .unwrap();
    assert_eq!(mock.finish().await.len(), 2);
    assert!(error.to_string().contains("500"), "{error}");
    assert!(error.to_string().contains("upload failed"), "{error}");
}

#[tokio::test]
async fn deleting_last_synced_word_propagates_to_server_and_empty_base() {
    let (_dir, core, host) = fixture();
    let path = host.0.join("keytao.user.dict.yaml");
    std::fs::write(&path, "---\nname: keytao.user\n...\nKeyTaoTest\tkttz\n").unwrap();
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("KeyTaoTest","kttz",12)],"total":1}),
        ),
        (
            "200 OK",
            json!({"entries":[remote("KeyTaoTest","kttz",12)],"total":1}),
        ),
        ("200 OK", json!({"success":true})),
        ("200 OK", json!({"entries":[],"total":0})),
    ])
    .await;
    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
        .await
        .unwrap();
    let before = std::fs::read_to_string(&path).unwrap();
    let instance = dictionary_instance(&before).unwrap().to_owned();
    let entry = user_words::list_user_words(&core, "keytao", &host.0)
        .unwrap()
        .remove(0);
    user_words::delete_user_word(
        &core,
        "keytao",
        &host.0,
        entry.id,
        &entry.word,
        &entry.code,
        entry.weight.as_deref(),
        entry.remove,
    )
        .unwrap();
    let deleted = std::fs::read_to_string(&path).unwrap();
    assert!(!deleted.contains("KeyTaoTest"));
    assert_eq!(dictionary_instance(&deleted), Some(instance.as_str()));
    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
        .await
        .unwrap();
    assert!(
        local(&core, &host).is_empty(),
        "sync resurrected a locally deleted word"
    );
    let saved: DictionaryBase =
        serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
    assert!(base_words(&saved).is_empty());
    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
        .await
        .unwrap();
    assert!(local(&core, &host).is_empty());
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 4);
    assert!(requests[2].starts_with("DELETE /api/user/dictionary/12 HTTP/1.1"));
}

#[tokio::test]
async fn deleting_all_base_words_with_new_local_word_still_deletes_on_server() {
    let (_dir, core, host) = fixture();
    user_words::add_user_word(&core, "keytao", &host.0, "KeyTaoTest", "kttz", None).unwrap();
    save_base(
        &host.0,
        7,
        &BTreeSet::from([("KeyTaoTest".into(), "kttz".into())]),
    )
    .unwrap();
    let entry = user_words::list_user_words(&core, "keytao", &host.0)
        .unwrap()
        .remove(0);
    user_words::delete_user_word(
        &core,
        "keytao",
        &host.0,
        entry.id,
        &entry.word,
        &entry.code,
        entry.weight.as_deref(),
        entry.remove,
    )
        .unwrap();
    user_words::add_user_word(&core, "keytao", &host.0, "new", "nnnn", None).unwrap();
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("KeyTaoTest","kttz",12)],"total":1}),
        ),
        ("200 OK", json!({"entry":remote("new","nnnn",13)})),
        ("200 OK", json!({"success":true})),
    ])
    .await;
    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
        .await
        .unwrap();
    let requests = mock.finish().await;
    assert_eq!(local(&core, &host), [("new".into(), "nnnn".into())]);
    assert_eq!(requests.len(), 3);
    assert!(requests[2].starts_with("DELETE /api/user/dictionary/12 HTTP/1.1"));
    let saved: DictionaryBase =
        serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
    assert_eq!(
        base_words(&saved),
        BTreeSet::from([("new".into(), "nnnn".into())])
    );
}

#[tokio::test]
async fn local_edit_during_sync_preserves_dictionary_and_records_uploaded_base() {
    for delete_word in [true, false] {
        let (_dir, core, host) = fixture();
        user_words::add_user_word(&core, "keytao", &host.0, "KeyTaoTest", "kttz", None).unwrap();
        save_base(
            &host.0,
            7,
            &BTreeSet::from([("KeyTaoTest".into(), "kttz".into())]),
        )
        .unwrap();
        user_words::add_user_word(&core, "keytao", &host.0, "upload", "uuuu", None).unwrap();
        let edited = Arc::new(std::sync::Mutex::new(Vec::new()));
        let edited_copy = edited.clone();
        let editing_core = core.clone();
        let root = host.0.clone();
        let mock = server_with_hook(vec![
            ("200 OK", json!({"entries":[remote("KeyTaoTest","kttz",12),remote("pulled","pppp",14)],"total":2})),
            ("200 OK", json!({"entry":remote("upload","uuuu",13)})),
        ], move |request| {
            if request.starts_with("POST /api/user/dictionary HTTP/1.1") {
                let entry = user_words::list_user_words(&editing_core, "keytao", &root).unwrap()
                    .into_iter().find(|entry| entry.word == "KeyTaoTest").unwrap();
                if delete_word {
                    user_words::delete_user_word(&editing_core, "keytao", &root, entry.id, &entry.word, &entry.code, entry.weight.as_deref(), entry.remove).unwrap();
                } else {
                    user_words::update_user_word(&editing_core, "keytao", &root, entry.id, &entry.word, &entry.code, entry.weight.as_deref(), entry.remove, &entry.word, &entry.code, Some("321".into())).unwrap();
                }
                *edited_copy.lock().unwrap() = std::fs::read(root.join("keytao.user.dict.yaml")).unwrap();
            }
        }).await;
        let result =
            sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
        assert_eq!(mock.finish().await.len(), 2);
        assert!(!edited.lock().unwrap().is_empty());
        assert_eq!(
            std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap(),
            *edited.lock().unwrap(),
            "stale sync changed the edited dictionary"
        );
        let saved: DictionaryBase =
            serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
        assert_eq!(
            base_words(&saved),
            BTreeSet::from([
                ("KeyTaoTest".into(), "kttz".into()),
                ("upload".into(), "uuuu".into()),
            ]),
            "only acknowledged server changes should advance the stale snapshot base"
        );
        assert!(result.is_err(), "sync must reject a stale local snapshot");
    }
}

#[tokio::test]
async fn review_readd_during_server_delete_survives_next_sync() {
    let (_dir, core, host) = fixture();
    user_words::add_user_word(&core, "keytao", &host.0, "X", "xxxx", None).unwrap();
    user_words::add_user_word(&core, "keytao", &host.0, "keep", "kkkk", None).unwrap();
    save_base(
        &host.0,
        7,
        &BTreeSet::from([("X".into(), "xxxx".into()), ("keep".into(), "kkkk".into())]),
    )
    .unwrap();
    let entry = user_words::list_user_words(&core, "keytao", &host.0)
        .unwrap()
        .into_iter()
        .find(|entry| entry.word == "X")
        .unwrap();
    user_words::delete_user_word(
        &core,
        "keytao",
        &host.0,
        entry.id,
        &entry.word,
        &entry.code,
        entry.weight.as_deref(),
        entry.remove,
    )
        .unwrap();
    let edited = Arc::new(std::sync::Mutex::new(Vec::new()));
    let edited_copy = edited.clone();
    let editing_core = core.clone();
    let root = host.0.clone();
    let mock = server_with_hook(
        vec![
            (
                "200 OK",
                json!({"entries":[remote("X","xxxx",12),remote("keep","kkkk",14)],"total":2}),
            ),
            ("200 OK", json!({"success":true})),
            (
                "200 OK",
                json!({"entries":[remote("keep","kkkk",14)],"total":1}),
            ),
            ("200 OK", json!({"entry":remote("X","xxxx",13)})),
        ],
        move |request| {
            if request.starts_with("DELETE /api/user/dictionary/12 HTTP/1.1") {
                user_words::add_user_word(&editing_core, "keytao", &root, "X", "xxxx", None)
                    .unwrap();
                *edited_copy.lock().unwrap() =
                    std::fs::read(root.join("keytao.user.dict.yaml")).unwrap();
            }
        },
    )
    .await;
    let result =
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
    assert!(result.is_err(), "sync must reject a stale local snapshot");
    assert!(!edited.lock().unwrap().is_empty());
    assert_eq!(
        std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap(),
        *edited.lock().unwrap(),
        "stale sync changed the re-added dictionary entry"
    );
    let saved: DictionaryBase =
        serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
        .await
        .unwrap();
    assert_eq!(
        local(&core, &host),
        [("X".into(), "xxxx".into()), ("keep".into(), "kkkk".into())]
    );
    assert_eq!(
        base_words(&saved),
        BTreeSet::from([("keep".into(), "kkkk".into())])
    );
    let requests = mock.finish().await;
    assert_eq!(
        requests
            .iter()
            .map(|request| request.lines().next().unwrap())
            .collect::<Vec<_>>(),
        [
            "GET /api/user/dictionary HTTP/1.1",
            "DELETE /api/user/dictionary/12 HTTP/1.1",
            "GET /api/user/dictionary HTTP/1.1",
            "POST /api/user/dictionary HTTP/1.1",
        ]
    );
}

#[tokio::test]
async fn review_delete_during_upload_not_resurrected() {
    for with_base in [true, false] {
        let (_dir, core, host) = fixture();
        user_words::add_user_word(&core, "keytao", &host.0, "keep", "kkkk", None).unwrap();
        if with_base {
            save_base(
                &host.0,
                7,
                &BTreeSet::from([("keep".into(), "kkkk".into())]),
            )
            .unwrap();
        }
        user_words::add_user_word(&core, "keytao", &host.0, "A", "aaaa", None).unwrap();
        assert_eq!(
            dictionary_instance(
                &std::fs::read_to_string(host.0.join("keytao.user.dict.yaml")).unwrap()
            )
            .is_some(),
            with_base
        );
        let edited = Arc::new(std::sync::Mutex::new(Vec::new()));
        let edited_copy = edited.clone();
        let editing_core = core.clone();
        let root = host.0.clone();
        let mock = server_with_hook(
            vec![
                (
                    "200 OK",
                    json!({"entries":[remote("keep","kkkk",12)],"total":1}),
                ),
                ("200 OK", json!({"entry":remote("A","aaaa",13)})),
                (
                    "200 OK",
                    json!({"entries":[remote("keep","kkkk",12),remote("A","aaaa",13)],"total":2}),
                ),
                ("200 OK", json!({"success":true})),
            ],
            move |request| {
                if request.starts_with("POST /api/user/dictionary HTTP/1.1") {
                    let entry = user_words::list_user_words(&editing_core, "keytao", &root)
                        .unwrap()
                        .into_iter()
                        .find(|entry| entry.word == "A")
                        .unwrap();
                    user_words::delete_user_word(
                        &editing_core,
                        "keytao",
                        &root,
                        entry.id,
                        &entry.word,
                        &entry.code,
                        entry.weight.as_deref(),
                        entry.remove,
                    )
                    .unwrap();
                    *edited_copy.lock().unwrap() =
                        std::fs::read(root.join("keytao.user.dict.yaml")).unwrap();
                }
            },
        )
        .await;
        let result =
            sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
        assert!(result.is_err(), "sync must reject a stale local snapshot");
        assert!(!edited.lock().unwrap().is_empty());
        assert_eq!(
            std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap(),
            *edited.lock().unwrap(),
            "stale sync changed the dictionary after the local deletion"
        );
        let saved: DictionaryBase =
            serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
        assert_eq!(local(&core, &host), [("keep".into(), "kkkk".into())]);
        assert_eq!(
            base_words(&saved),
            BTreeSet::from([("A".into(), "aaaa".into()), ("keep".into(), "kkkk".into())])
        );
        let requests = mock.finish().await;
        assert_eq!(
            requests
                .iter()
                .map(|request| request.lines().next().unwrap())
                .collect::<Vec<_>>(),
            [
                "GET /api/user/dictionary HTTP/1.1",
                "POST /api/user/dictionary HTTP/1.1",
                "GET /api/user/dictionary HTTP/1.1",
                "DELETE /api/user/dictionary/13 HTTP/1.1",
            ]
        );
    }
}

#[tokio::test]
async fn recreated_dictionary_during_upload_does_not_restore_old_base() {
    let (_dir, core, host) = fixture();
    user_words::add_user_word(&core, "keytao", &host.0, "keep", "kkkk", None).unwrap();
    save_base(
        &host.0,
        7,
        &BTreeSet::from([("keep".into(), "kkkk".into())]),
    )
    .unwrap();
    user_words::add_user_word(&core, "keytao", &host.0, "A", "aaaa", None).unwrap();
    let edited = Arc::new(std::sync::Mutex::new(Vec::new()));
    let edited_copy = edited.clone();
    let root = host.0.clone();
    let mock = server_with_hook(
        vec![
            (
                "200 OK",
                json!({"entries":[remote("keep","kkkk",12)],"total":1}),
            ),
            ("200 OK", json!({"entry":remote("A","aaaa",13)})),
        ],
        move |request| {
            if request.starts_with("POST /api/user/dictionary HTTP/1.1") {
                std::fs::remove_file(base_path(&root, 7)).unwrap();
                let content = b"# recreated\n---\nname: keytao.user\ncolumns: [code, text, weight]\n...\nrrrr\treset\t100\n";
                std::fs::write(root.join("keytao.user.dict.yaml"), content).unwrap();
                *edited_copy.lock().unwrap() = content.to_vec();
            }
        },
    )
    .await;
    let result =
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
    assert!(result.is_err(), "sync must reject a recreated dictionary");
    assert_eq!(mock.finish().await.len(), 2);
    let content = std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap();
    assert!(!edited.lock().unwrap().is_empty());
    assert_eq!(content, *edited.lock().unwrap());
    assert_eq!(
        dictionary_instance(std::str::from_utf8(&content).unwrap()),
        None
    );
    assert!(!base_path(&host.0, 7).try_exists().unwrap());
}

#[tokio::test]
async fn three_way_merge_table_covers_every_local_remote_base_membership() {
    let mut observed = Vec::new();
    for (in_local, in_remote, in_base) in [
        (true, true, false),
        (true, true, true),
        (true, false, false),
        (true, false, true),
        (false, true, false),
        (false, true, true),
        (false, false, false),
        (false, false, true),
    ] {
        let (_dir, core, host) = fixture();
        user_words::add_user_word(&core, "keytao", &host.0, "kept", "zzzz", None).unwrap();
        if in_local {
            user_words::add_user_word(&core, "keytao", &host.0, "word", "aaaa", None).unwrap();
        }
        save_base(
            &host.0,
            7,
            &if in_base {
                BTreeSet::from([
                    ("kept".into(), "zzzz".into()),
                    ("word".into(), "aaaa".into()),
                ])
            } else {
                BTreeSet::new()
            },
        )
        .unwrap();
        let mut entries = vec![remote("kept", "zzzz", 11)];
        if in_remote {
            entries.push(remote("word", "aaaa", 12));
        }
        let mock = server(vec![
            ("200 OK", json!({"total":entries.len(),"entries":entries})),
            (
                "200 OK",
                json!({"success":true,"entry":remote("word","aaaa",12)}),
            ),
        ])
        .await;
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
        let requests = mock.finish().await;
        let action = requests
            .get(1)
            .map(|request| request.split_whitespace().next().unwrap().to_owned());
        let base: DictionaryBase =
            serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
        let key = ("word".into(), "aaaa".into());
        observed.push((
            local(&core, &host).contains(&key),
            base_words(&base).contains(&key),
            action,
        ));
    }
    assert_eq!(
        observed,
        vec![
            (true, true, None),
            (true, true, None),
            (true, true, Some("POST".into())),
            (false, false, None),
            (true, true, None),
            (false, false, Some("DELETE".into())),
            (false, false, None),
            (false, false, None)
        ]
    );
}

#[tokio::test]
async fn remote_list_failure_or_malformed_response_never_deletes_or_updates_base() {
    for (status, body) in [
        ("500 Internal Server Error", json!({"error":"fixture"})),
        ("200 OK", json!({"entries":[],"total":1})),
        ("200 OK", json!({"entries":[]})),
        (
            "200 OK",
            json!({"entries":[{"id":12,"word":"word","code":"aaaa","type":"Phrase","weight":123,"userId":99}],"total":1}),
        ),
        (
            "200 OK",
            json!({"entries":[{"word":"bad","code":"aaaa"}],"total":1}),
        ),
    ] {
        let (_dir, core, host) = fixture();
        user_words::add_user_word(&core, "keytao", &host.0, "word", "aaaa", None).unwrap();
        save_base(
            &host.0,
            7,
            &BTreeSet::from([("word".into(), "aaaa".into())]),
        )
        .unwrap();
        let before = std::fs::read(base_path(&host.0, 7)).unwrap();
        let dictionary = std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap();
        let mock = server(vec![(status, body)]).await;
        assert!(
            sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
                .await
                .is_err()
        );
        let requests = mock.finish().await;
        assert_eq!(requests.len(), 1);
        assert!(requests[0].starts_with("GET /api/user/dictionary HTTP/1.1"));
        assert_eq!(std::fs::read(base_path(&host.0, 7)).unwrap(), before);
        assert_eq!(
            std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap(),
            dictionary
        );
    }
}

#[tokio::test]
async fn rate_limit_stops_sync_with_only_acknowledged_uploads_in_base() {
    let (_dir, core, host) = fixture();
    for (word, code) in [("first", "aaaa"), ("second", "bbbb"), ("third", "cccc")] {
        user_words::add_user_word(&core, "keytao", &host.0, word, code, None).unwrap();
    }
    save_base(&host.0, 7, &BTreeSet::new()).unwrap();
    let mock = server(vec![
        ("200 OK", json!({"entries":[],"total":0})),
        ("200 OK", json!({"entry":remote("first","aaaa",1)})),
        ("429 Too Many Requests", json!({"error":"too fast"})),
    ])
    .await;
    let error = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
        .await
        .err()
        .unwrap();
    let requests = mock.finish().await;
    assert!(error.to_string().contains("429"));
    assert_eq!(requests.len(), 3);
    let saved: DictionaryBase =
        serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
    assert_eq!(
        base_words(&saved),
        BTreeSet::from([("first".into(), "aaaa".into())])
    );
    assert_eq!(local(&core, &host).len(), 3);
}

pub(super) fn jwt(iat: u64, exp: u64) -> String {
    jwt_for(7, iat, exp)
}

fn jwt_for(id: i64, iat: u64, exp: u64) -> String {
    let source = json!({"id":id,"iat":iat,"exp":exp}).to_string();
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
    format!("e30.{output}.fixture-signature")
}

fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs()
}

#[tokio::test]
async fn unauthorized_refreshes_once_then_retries_with_the_new_bearer() {
    let (_dir, core, _host) = fixture();
    let old = jwt(now() - 172800, now() + 432000);
    let new = jwt(now(), now() + 604800);
    core.update_state(|state| state.auth_token = Some(old.clone()))
        .unwrap();
    let mock = server(vec![
        ("401 Unauthorized", json!({"error":"fixture"})),
        ("200 OK", json!({"token":new})),
        ("200 OK", json!({"entries":[],"total":0})),
    ])
    .await;
    let result = ApiClient::new(&core, &mock.url)
        .request(reqwest::Method::GET, "/api/user/dictionary", None)
        .await;
    let requests = mock.finish().await;
    assert!(result.is_ok(), "{result:?}");
    assert_eq!(requests.len(), 3);
    assert!(requests[1].starts_with("POST /api/auth/refresh HTTP/1.1"));
    assert!(requests[1].contains(&format!("authorization: Bearer {old}\r\n")));
    assert!(requests[2].contains(&format!("authorization: Bearer {new}\r\n")));
    assert_eq!(core.state().auth_token, Some(new));
}

#[tokio::test]
async fn startup_refreshes_only_old_unexpired_tokens_and_clears_expired_tokens() {
    let mut observed = Vec::new();
    for (age, remaining) in [(172800, 432000), (100, 604700), (604900, 0)] {
        let (_dir, core, _host) = fixture();
        let token = jwt(now() - age, now() + remaining);
        core.update_state(|state| state.auth_token = Some(token))
            .unwrap();
        let mock = server(vec![("200 OK", json!({"token":jwt(now(),now()+604800)}))]).await;
        startup_refresh_at(&core, &mock.url).await.unwrap();
        let requests = mock.finish().await;
        observed.push((requests.len(), core.state().auth_token.is_some()));
    }
    assert_eq!(observed, [(1, true), (0, true), (0, false)]);
}

#[tokio::test]
async fn failed_refresh_clears_the_session_without_retrying_the_action() {
    let (_dir, core, _host) = fixture();
    core.update_state(|state| state.auth_token = Some(jwt(now() - 172800, now() + 432000)))
        .unwrap();
    let mock = server(vec![
        ("401 Unauthorized", json!({"error":"fixture"})),
        ("401 Unauthorized", json!({"error":"invalid token"})),
    ])
    .await;
    assert!(
        ApiClient::new(&core, &mock.url)
            .request(reqwest::Method::GET, "/api/user/dictionary", None)
            .await
            .is_err()
    );
    let requests = mock.finish().await;
    assert_eq!(requests.len(), 2);
    assert!(core.state().auth_token.is_none());
    assert!(core.state().user.is_none());
}

#[tokio::test]
async fn malformed_or_expired_refreshed_token_cannot_replace_the_session() {
    let mut accepted = Vec::new();
    for refreshed in ["opaque-token".into(), jwt(now() - 700000, now() - 1)] {
        let (_dir, core, _host) = fixture();
        core.update_state(|state| state.auth_token = Some(jwt(now() - 172800, now() + 432000)))
            .unwrap();
        let mock = server(vec![("200 OK", json!({"token":refreshed}))]).await;
        let result = startup_refresh_at(&core, &mock.url).await;
        mock.finish().await;
        accepted.push((result.is_ok(), core.state().auth_token.is_some()));
    }
    assert_eq!(accepted, [(false, false), (false, false)]);
}

#[tokio::test]
async fn malformed_upsert_response_stops_before_remote_or_local_deletions() {
    let (_dir, core, host) = fixture();
    user_words::add_user_word(&core, "keytao", &host.0, "kept", "zzzz", None).unwrap();
    user_words::add_user_word(&core, "keytao", &host.0, "new", "aaaa", None).unwrap();
    save_base(
        &host.0,
        7,
        &BTreeSet::from([
            ("deleted".into(), "bbbb".into()),
            ("kept".into(), "zzzz".into()),
        ]),
    )
    .unwrap();
    let before = std::fs::read(base_path(&host.0, 7)).unwrap();
    let mut uploaded = remote("new", "aaaa", 13);
    uploaded["userId"] = json!(99);
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("deleted","bbbb",12),remote("kept","zzzz",11)],"total":2}),
        ),
        ("200 OK", json!({"entry":uploaded})),
        ("200 OK", json!({"success":true})),
    ])
    .await;
    let result =
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
    let requests = mock.finish().await;
    assert_eq!(
        requests.len(),
        2,
        "malformed upsert must stop before DELETE"
    );
    assert!(result.is_err());
    assert_eq!(std::fs::read(base_path(&host.0, 7)).unwrap(), before);
    assert_eq!(
        local(&core, &host),
        [
            ("kept".into(), "zzzz".into()),
            ("new".into(), "aaaa".into())
        ]
    );
}

#[tokio::test]
async fn missing_local_dictionary_restores_remote_union_without_deleting_from_saved_base() {
    let (_dir, core, host) = fixture();
    save_base(
        &host.0,
        7,
        &BTreeSet::from([("word".into(), "aaaa".into())]),
    )
    .unwrap();
    std::fs::remove_file(host.0.join("keytao.user.dict.yaml")).unwrap();
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("word","aaaa",12)],"total":1}),
        ),
        ("200 OK", json!({"success":true})),
    ])
    .await;
    let result =
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
    let requests = mock.finish().await;
    assert!(result.is_ok());
    assert_eq!(
        requests.len(),
        1,
        "missing dictionary must never be interpreted as local deletion"
    );
    assert_eq!(local(&core, &host), [("word".into(), "aaaa".into())]);
}

#[tokio::test]
async fn listing_recreated_local_dictionary_restores_remote_without_deleting_saved_base_entries() {
    let (_dir, core, host) = fixture();
    let expected = BTreeSet::from([
        ("X".into(), "aaaa".into()),
        ("Y".into(), "bbbb".into()),
        ("Z".into(), "cccc".into()),
    ]);
    save_base(&host.0, 7, &expected).unwrap();
    let path = host.0.join("keytao.user.dict.yaml");
    std::fs::remove_file(&path).unwrap();
    assert!(
        user_words::list_user_words(&core, "keytao", &host.0)
            .unwrap()
            .is_empty()
    );
    assert!(path.try_exists().unwrap());
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("X","aaaa",12),remote("Y","bbbb",13),remote("Z","cccc",14)],"total":3}),
        ),
        ("200 OK", json!({"success":true})),
        ("200 OK", json!({"success":true})),
        ("200 OK", json!({"success":true})),
    ])
    .await;
    let result =
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
    let requests = mock.finish().await;
    assert!(result.is_ok(), "{}", result.err().unwrap());
    assert_eq!(
        requests.len(),
        1,
        "listing a recreated dictionary must never cause DELETE requests"
    );
    assert!(requests[0].starts_with("GET /api/user/dictionary HTTP/1.1"));
    assert_eq!(
        local(&core, &host),
        expected.iter().cloned().collect::<Vec<_>>()
    );
    let saved: DictionaryBase =
        serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
    assert_eq!(base_words(&saved), expected);
    assert_eq!(result.unwrap().count, 3);
}

#[tokio::test]
async fn reset_local_dictionary_with_new_word_restores_remote_without_deleting_saved_base_entries()
{
    let (_dir, core, host) = fixture();
    let mut expected = BTreeSet::from([
        ("X".into(), "aaaa".into()),
        ("Y".into(), "bbbb".into()),
        ("Z".into(), "cccc".into()),
    ]);
    save_base(&host.0, 7, &expected).unwrap();
    std::fs::remove_file(host.0.join("keytao.user.dict.yaml")).unwrap();
    assert!(local(&core, &host).is_empty());
    user_words::add_user_word(&core, "keytao", &host.0, "W", "dddd", None).unwrap();
    assert_eq!(local(&core, &host), [("W".into(), "dddd".into())]);
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("X","aaaa",12),remote("Y","bbbb",13),remote("Z","cccc",14)],"total":3}),
        ),
        ("200 OK", json!({"entry":remote("W","dddd",15)})),
        ("200 OK", json!({"success":true})),
        ("200 OK", json!({"success":true})),
        ("200 OK", json!({"success":true})),
    ])
    .await;
    let result =
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
    let requests = mock.finish().await;
    assert!(result.is_ok(), "{}", result.err().unwrap());
    assert!(
        requests
            .iter()
            .all(|request| !request.starts_with("DELETE ")),
        "a new word in a reset dictionary must never cause cloud deletions"
    );
    assert_eq!(requests.len(), 2);
    assert!(requests[0].starts_with("GET /api/user/dictionary HTTP/1.1"));
    assert!(requests[1].starts_with("POST /api/user/dictionary HTTP/1.1"));
    let uploaded: Value =
        serde_json::from_str(requests[1].split("\r\n\r\n").nth(1).unwrap()).unwrap();
    assert_eq!(uploaded["word"], "W");
    assert_eq!(uploaded["code"], "dddd");
    expected.insert(("W".into(), "dddd".into()));
    assert_eq!(
        local(&core, &host),
        expected.iter().cloned().collect::<Vec<_>>()
    );
    let saved: DictionaryBase =
        serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
    assert_eq!(base_words(&saved), expected);
    assert_eq!(result.unwrap().count, 4);
}

#[tokio::test]
async fn reset_directory_with_readded_base_word_never_deletes_remote_words() {
    for (legacy, reset_directory) in [(false, true), (false, false), (true, true)] {
        let (_dir, core, host) = fixture();
        save_base(
            &host.0,
            7,
            &BTreeSet::from([
                ("X".into(), "aaaa".into()),
                ("Y".into(), "bbbb".into()),
                ("Z".into(), "cccc".into()),
            ]),
        )
        .unwrap();
        if legacy {
            std::fs::write(
                legacy_base_path(&core, 7),
                br#"[["X","aaaa"],["Y","bbbb"],["Z","cccc"]]"#,
            )
            .unwrap();
            std::fs::remove_file(base_path(&host.0, 7)).unwrap();
        }
        if reset_directory {
            std::fs::remove_dir_all(&host.0).unwrap();
            std::fs::create_dir_all(&host.0).unwrap();
        } else {
            std::fs::remove_file(host.0.join("keytao.user.dict.yaml")).unwrap();
        }
        for (word, code) in [("X", "aaaa"), ("W", "dddd")] {
            user_words::add_user_word(&core, "keytao", &host.0, word, code, None).unwrap();
        }
        let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("X","aaaa",12),remote("Y","bbbb",13),remote("Z","cccc",14)],"total":3}),
        ),
        ("200 OK", json!({"entry":remote("W","dddd",15)})),
        ("200 OK", json!({"success":true})),
        ("200 OK", json!({"success":true})),
    ])
    .await;
        let result =
            sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
        let requests = mock.finish().await;
        assert!(result.is_ok());
        assert!(
            requests
                .iter()
                .all(|request| !request.starts_with("DELETE "))
        );
        assert_eq!(
            local(&core, &host),
            [
                ("W".into(), "dddd".into()),
                ("X".into(), "aaaa".into()),
                ("Y".into(), "bbbb".into()),
                ("Z".into(), "cccc".into()),
            ]
        );
        assert!(host.0.join(".keytao-sync-base-7.json").is_file());
        assert!(!legacy_base_path(&core, 7).try_exists().unwrap());
    }
}

#[tokio::test]
async fn external_recreated_dictionary_with_stale_sidecar_never_deletes_remote_words() {
    let (_dir, core, host) = fixture();
    save_base(
        &host.0,
        7,
        &BTreeSet::from([
            ("X".into(), "aaaa".into()),
            ("Y".into(), "bbbb".into()),
            ("Z".into(), "cccc".into()),
        ]),
    )
    .unwrap();
    let dictionary = host.0.join("keytao.user.dict.yaml");
    std::fs::remove_file(&dictionary).unwrap();
    std::fs::write(
        &dictionary,
        "---\nname: keytao.user\ncolumns: [code, text, weight]\n...\naaaa\tX\t123\ndddd\tW\t123\n",
    )
    .unwrap();
    let mock = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("X","aaaa",12),remote("Y","bbbb",13),remote("Z","cccc",14)],"total":3}),
        ),
        ("200 OK", json!({"entry":remote("W","dddd",15)})),
        ("200 OK", json!({"success":true})),
        ("200 OK", json!({"success":true})),
    ])
    .await;

    let result =
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None).await;
    let requests = mock.finish().await;

    assert!(result.is_ok());
    assert!(
        requests
            .iter()
            .all(|request| !request.starts_with("DELETE ")),
        "an externally recreated dictionary must never reuse its stale sidecar for deletions"
    );
    assert_eq!(
        local(&core, &host),
        [
            ("W".into(), "dddd".into()),
            ("X".into(), "aaaa".into()),
            ("Y".into(), "bbbb".into()),
            ("Z".into(), "cccc".into()),
        ]
    );
}

#[tokio::test]
async fn bulk_deletions_without_confirmation_leave_both_sides_and_base_unchanged() {
    for delete_on_server in [false, true] {
        let (_dir, core, host) = fixture();
        let mut base = BTreeSet::from([("kept".into(), "zzzz".into())]);
        user_words::add_user_word(&core, "keytao", &host.0, "kept", "zzzz", None).unwrap();
        let mut entries = vec![remote("kept", "zzzz", 1)];
        for (id, word, code) in [
            (2, "A", "aaaa"),
            (3, "B", "bbbb"),
            (4, "C", "cccc"),
            (5, "D", "dddd"),
        ] {
            base.insert((word.into(), code.into()));
            if delete_on_server {
                entries.push(remote(word, code, id));
            } else {
                user_words::add_user_word(&core, "keytao", &host.0, word, code, None).unwrap();
            }
        }
        save_base(&host.0, 7, &base).unwrap();
        let base_before = std::fs::read(base_path(&host.0, 7)).unwrap();
        let dictionary_before = std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap();
        let mut responses = vec![("200 OK", json!({"total":entries.len(),"entries":entries}))];
        responses.extend((0..4).map(|_| ("200 OK", json!({"success":true}))));
        let mock = server(responses).await;
        let result = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
        let requests = mock.finish().await;
        assert_eq!(requests.len(), 1, "pending sync must not send DELETE");
        assert_eq!(
            std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap(),
            dictionary_before
        );
        assert_eq!(std::fs::read(base_path(&host.0, 7)).unwrap(), base_before);
        let result = serde_json::to_value(result).unwrap();
        assert_eq!(result["pending"], true);
        let side = if delete_on_server {
            "server_deletions"
        } else {
            "local_deletions"
        };
        assert_eq!(
            result[side],
            json!([
                {"word":"A","code":"aaaa","remove":false}, {"word":"B","code":"bbbb","remove":false},
                {"word":"C","code":"cccc","remove":false}, {"word":"D","code":"dddd","remove":false},
            ])
        );
    }
}

#[tokio::test]
async fn confirmed_local_deletions_recheck_growth_before_deleting() {
    confirmed_deletions_recheck_growth(false, 4).await;
}

#[tokio::test]
async fn confirmed_server_deletions_recheck_growth_before_deleting() {
    confirmed_deletions_recheck_growth(true, 4).await;
}

#[tokio::test]
async fn confirmed_deletions_preserve_small_unconfirmed_excess_on_both_sides() {
    for delete_on_server in [false, true] {
        for extra in 1..=3 {
            confirmed_deletions_recheck_growth(delete_on_server, extra).await;
        }
    }
}

async fn confirmed_deletions_recheck_growth(delete_on_server: bool, extra: usize) {
    let (_dir, core, host) = fixture();
    let mut base = BTreeSet::from([("kept".into(), "zzzz".into())]);
    user_words::add_user_word(&core, "keytao", &host.0, "kept", "zzzz", None).unwrap();
    let mut entries = vec![remote("kept", "zzzz", 1)];
    let mut initial_entries = entries.clone();
    let words = &["a", "b", "c", "d", "e", "f", "g", "h"][..4 + extra];
    for (index, word) in words.iter().enumerate() {
        base.insert(((*word).into(), (*word).into()));
        if delete_on_server {
            entries.push(remote(word, word, index as i64 + 2));
        }
        if !delete_on_server || index >= 4 {
            user_words::add_user_word(&core, "keytao", &host.0, word, word, None).unwrap();
        }
        if delete_on_server || index >= 4 {
            initial_entries.push(remote(word, word, index as i64 + 2));
        }
    }
    save_base(&host.0, 7, &base).unwrap();
    let initial = server(vec![(
        "200 OK",
        json!({"total":initial_entries.len(),"entries":initial_entries}),
    )])
    .await;
    let pending = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &initial.url, None)
        .await
        .unwrap();
    assert_eq!(initial.finish().await.len(), 1);
    assert!(pending.pending);
    assert_eq!(
        pending.local_deletions.len() + pending.server_deletions.len(),
        4
    );
    if delete_on_server {
        for entry in user_words::list_user_words(&core, "keytao", &host.0)
            .unwrap()
            .into_iter()
            .rev()
            .filter(|entry| entry.word != "kept")
        {
            user_words::delete_user_word(
                &core,
                "keytao",
                &host.0,
                entry.id,
                &entry.word,
                &entry.code,
                entry.weight.as_deref(),
                entry.remove,
            )
            .unwrap();
        }
    }
    let base_before = std::fs::read(base_path(&host.0, 7)).unwrap();
    let dictionary_before = std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap();
    let mut responses = vec![("200 OK", json!({"total":entries.len(),"entries":entries}))];
    responses.extend((0..8).map(|_| ("200 OK", json!({"success":true}))));
    let mock = server(responses).await;
    let result = sync_user_dictionary_at(
        &core,
        &host,
        "fixture-token".into(),
        &mock.url,
        Some(UserDictionaryDeletionConfirmation {
            local_deletions: pending.local_deletions,
            server_deletions: pending.server_deletions,
        }),
    )
    .await
    .unwrap();
    let requests = mock.finish().await;
    if extra <= 3 {
        assert!(!result.pending);
        assert_eq!(requests.len(), if delete_on_server { 5 } else { 1 });
        let mut expected = BTreeSet::from([("kept".into(), "zzzz".into())]);
        expected.extend(
            words[4..]
                .iter()
                .map(|word| ((*word).into(), (*word).into())),
        );
        let saved: DictionaryBase =
            serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
        assert_eq!(
            base_words(&saved),
            expected,
            "deferred deletions must remain in the base"
        );
        if delete_on_server {
            assert_eq!(local(&core, &host), [("kept".into(), "zzzz".into())]);
            for (request, id) in requests.iter().skip(1).zip(2..=5) {
                assert!(request.starts_with(&format!("DELETE /api/user/dictionary/{id} HTTP/1.1")));
            }
        } else {
            assert_eq!(
                local(&core, &host),
                expected.into_iter().collect::<Vec<_>>()
            );
        }
        return;
    }
    assert!(
        result.pending,
        "new deletions must require confirmation again"
    );
    assert_eq!(requests.len(), 1, "pending sync must not send DELETE");
    assert_eq!(std::fs::read(base_path(&host.0, 7)).unwrap(), base_before);
    assert_eq!(
        std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap(),
        dictionary_before
    );
    let deletions = if delete_on_server {
        result.server_deletions
    } else {
        result.local_deletions
    };
    assert_eq!(
        deletions
            .into_iter()
            .map(|entry| (entry.word, entry.code))
            .collect::<BTreeSet<_>>(),
        ["a", "b", "c", "d", "e", "f", "g", "h"]
            .map(|word| (word.into(), word.into()))
            .into()
    );
}

#[tokio::test]
async fn confirmed_deletions_recheck_combined_excess_before_deleting() {
    let (_dir, core, host) = fixture();
    let mut base = BTreeSet::from([("kept".into(), "zzzz".into())]);
    user_words::add_user_word(&core, "keytao", &host.0, "kept", "zzzz", None).unwrap();
    for word in ["a", "b", "c", "d", "e", "f", "g", "h"] {
        base.insert((word.into(), word.into()));
        if !matches!(word, "g" | "h") {
            user_words::add_user_word(&core, "keytao", &host.0, word, word, None).unwrap();
        }
    }
    save_base(&host.0, 7, &base).unwrap();
    let before = std::fs::read(base_path(&host.0, 7)).unwrap();
    let dictionary = std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap();
    let mock = server(vec![(
        "200 OK",
        json!({"total":3,"entries":[remote("kept","zzzz",1),remote("g","g",8),remote("h","h",9)]}),
    )])
    .await;
    let result = sync_user_dictionary_at(
        &core,
        &host,
        "fixture-token".into(),
        &mock.url,
        Some(UserDictionaryDeletionConfirmation {
            local_deletions: ["a", "b", "c", "d"]
                .map(|word| UserDictionaryDeletion {
                    word: word.into(),
                    code: word.into(),
                    remove: false,
                })
                .into(),
            server_deletions: Vec::new(),
        }),
    )
    .await
    .unwrap();
    assert_eq!(mock.finish().await.len(), 1);
    assert!(
        result.pending,
        "four new deletions across both sides require confirmation"
    );
    assert_eq!(result.local_deletions.len(), 6);
    assert_eq!(result.server_deletions.len(), 2);
    assert_eq!(std::fs::read(base_path(&host.0, 7)).unwrap(), before);
    assert_eq!(
        std::fs::read(host.0.join("keytao.user.dict.yaml")).unwrap(),
        dictionary
    );
}

#[tokio::test]
async fn confirmed_deletions_match_both_code_and_side() {
    for delete_on_server in [false, true] {
        let (_dir, core, host) = fixture();
        user_words::add_user_word(&core, "keytao", &host.0, "kept", "zzzz", None).unwrap();
        let mut entries = vec![remote("kept", "zzzz", 1)];
        for (id, code) in [(2, "old"), (3, "new")] {
            if delete_on_server {
                entries.push(remote("same", code, id));
            } else {
                user_words::add_user_word(&core, "keytao", &host.0, "same", code, None).unwrap();
            }
        }
        save_base(
            &host.0,
            7,
            &BTreeSet::from([
                ("kept".into(), "zzzz".into()),
                ("same".into(), "old".into()),
                ("same".into(), "new".into()),
            ]),
        )
        .unwrap();
        let confirmed = vec![UserDictionaryDeletion {
            word: "same".into(),
            code: "old".into(),
            remove: false,
        }];
        let wrong_side = vec![UserDictionaryDeletion {
            word: "same".into(),
            code: "new".into(),
            remove: false,
        }];
        let (local_deletions, server_deletions) = if delete_on_server {
            (wrong_side, confirmed)
        } else {
            (confirmed, wrong_side)
        };
        let mock = server(vec![
            ("200 OK", json!({"total":entries.len(),"entries":entries})),
            ("200 OK", json!({"success":true})),
        ])
        .await;
        let result = sync_user_dictionary_at(
            &core,
            &host,
            "fixture-token".into(),
            &mock.url,
            Some(UserDictionaryDeletionConfirmation {
                local_deletions,
                server_deletions,
            }),
        )
        .await
        .unwrap();
        let requests = mock.finish().await;
        assert!(!result.pending);
        assert_eq!(requests.len(), if delete_on_server { 2 } else { 1 });
        if delete_on_server {
            assert!(requests[1].starts_with("DELETE /api/user/dictionary/2 HTTP/1.1"));
        } else {
            assert_eq!(
                local(&core, &host),
                [
                    ("kept".into(), "zzzz".into()),
                    ("same".into(), "new".into()),
                ]
            );
        }
        let saved: DictionaryBase =
            serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
        assert_eq!(
            base_words(&saved),
            BTreeSet::from([
                ("kept".into(), "zzzz".into()),
                ("same".into(), "new".into()),
            ])
        );
    }
}

#[tokio::test]
async fn bulk_deletions_matching_confirmation_apply_to_both_sides_and_update_base() {
    for delete_on_server in [false, true] {
        let (_dir, core, host) = fixture();
        let mut base = BTreeSet::from([("kept".into(), "zzzz".into())]);
        user_words::add_user_word(&core, "keytao", &host.0, "kept", "zzzz", None).unwrap();
        let mut entries = vec![remote("kept", "zzzz", 1)];
        for (id, word, code) in [
            (2, "A", "aaaa"),
            (3, "B", "bbbb"),
            (4, "C", "cccc"),
            (5, "D", "dddd"),
        ] {
            base.insert((word.into(), code.into()));
            if delete_on_server {
                entries.push(remote(word, code, id));
            } else {
                user_words::add_user_word(&core, "keytao", &host.0, word, code, None).unwrap();
            }
        }
        save_base(&host.0, 7, &base).unwrap();
        let initial = server(vec![(
            "200 OK",
            json!({"total":entries.len(),"entries":entries}),
        )])
        .await;
        let pending =
            sync_user_dictionary_at(&core, &host, "fixture-token".into(), &initial.url, None)
                .await
                .unwrap();
        assert!(pending.pending);
        assert_eq!(initial.finish().await.len(), 1);
        let mut responses = vec![("200 OK", json!({"total":entries.len(),"entries":entries}))];
        responses.extend((0..4).map(|_| ("200 OK", json!({"success":true}))));
        let mock = server(responses).await;
        let result = sync_user_dictionary_at(
            &core,
            &host,
            "fixture-token".into(),
            &mock.url,
            Some(UserDictionaryDeletionConfirmation {
                local_deletions: pending.local_deletions,
                server_deletions: pending.server_deletions,
            }),
        )
        .await
        .unwrap();
        let requests = mock.finish().await;
        assert!(!result.pending);
        assert_eq!(local(&core, &host), [("kept".into(), "zzzz".into())]);
        assert_eq!(requests.len(), if delete_on_server { 5 } else { 1 });
        assert!(
            requests
                .iter()
                .skip(1)
                .all(|request| request.starts_with("DELETE /api/user/dictionary/"))
        );
        let saved: DictionaryBase =
            serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
        assert_eq!(
            base_words(&saved),
            BTreeSet::from([("kept".into(), "zzzz".into())])
        );
    }
}

#[tokio::test]
async fn legacy_base_migrates_once_only_for_an_existing_dictionary_instance() {
    for recreated in [false, true] {
        let (_dir, core, host) = fixture();
        user_words::add_user_word(&core, "keytao", &host.0, "X", "aaaa", None).unwrap();
        let legacy = legacy_base_path(&core, 7);
        std::fs::write(&legacy, br#"[["X","aaaa"],["Y","bbbb"],["Z","cccc"]]"#).unwrap();
        if recreated {
            let dictionary = host.0.join("keytao.user.dict.yaml");
            std::fs::remove_file(&dictionary).unwrap();
            std::fs::write(&dictionary, "---\nname: keytao.user\n...\nX\taaaa\n").unwrap();
            std::fs::File::options()
                .write(true)
                .open(&legacy)
                .unwrap()
                .set_times(
                    std::fs::FileTimes::new().set_modified(std::time::SystemTime::UNIX_EPOCH),
                )
                .unwrap();
        }
        let mock = server(vec![
            ("200 OK", json!({"entries":[remote("X","aaaa",12),remote("Y","bbbb",13),remote("Z","cccc",14)],"total":3})),
            ("200 OK", json!({"success":true})),
            ("200 OK", json!({"success":true})),
        ]).await;
        let result = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
        let requests = mock.finish().await;
        assert_eq!(requests.len(), if recreated { 1 } else { 3 });
        assert_eq!(result.count, if recreated { 3 } else { 1 });
        assert!(!legacy.try_exists().unwrap());
        assert!(base_path(&host.0, 7).is_file());
        std::fs::remove_dir_all(&host.0).unwrap();
        std::fs::create_dir_all(&host.0).unwrap();
        user_words::add_user_word(&core, "keytao", &host.0, "X", "aaaa", None).unwrap();
        let mock = server(vec![("200 OK", json!({"entries":[remote("X","aaaa",12),remote("Y","bbbb",13),remote("Z","cccc",14)],"total":3}))]).await;
        sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock.url, None)
            .await
            .unwrap();
        assert_eq!(
            mock.finish().await.len(),
            1,
            "legacy base must never return after migration"
        );
        assert_eq!(local(&core, &host).len(), 3);
    }
}

#[tokio::test]
async fn refreshed_token_for_another_account_is_cleared_without_retrying_the_action() {
    let (_dir, core, _host) = fixture();
    core.update_state(|state| state.auth_token = Some(jwt(now() - 172800, now() + 432000)))
        .unwrap();
    let mock = server(vec![
        ("401 Unauthorized", json!({"error":"fixture"})),
        ("200 OK", json!({"token":jwt_for(99,now(),now()+604800)})),
        ("200 OK", json!({"success":true})),
    ])
    .await;
    let result = ApiClient::new(&core, &mock.url)
        .request(reqwest::Method::DELETE, "/api/user/dictionary/12", None)
        .await;
    let requests = mock.finish().await;
    assert_eq!(
        requests.len(),
        2,
        "wrong-account refresh must not retry the action"
    );
    assert!(result.is_err());
    assert!(core.state().auth_token.is_none());
    assert!(core.state().user.is_none());
}

#[tokio::test]
async fn sync_error_persists_completed_base_under_held_lock_readded_word_survives() {
    let (_dir, core, host) = fixture();
    user_words::add_user_word(&core, "keytao", &host.0, "keep", "kkkk", None).unwrap();
    save_base(
        &host.0,
        7,
        &BTreeSet::from([
            ("X".into(), "xxxx".into()),
            ("Y".into(), "yyyy".into()),
            ("keep".into(), "kkkk".into()),
        ]),
    )
    .unwrap();

    let held =
        crate::package_fs::file_lease(&host.0.join(".keytao-user-words.lock"), false).unwrap();
    let mock1 = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("X","xxxx",11),remote("Y","yyyy",12),remote("keep","kkkk",13)],"total":3}),
        ),
        ("200 OK", json!({"success":true})),
        ("500 Internal Server Error", json!({"error":"boom"})),
    ])
    .await;
    let err = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock1.url, None)
        .await
        .err()
        .unwrap();
    assert!(!err.to_string().is_empty());
    assert_eq!(mock1.finish().await.len(), 3);
    drop(held);

    let saved: DictionaryBase =
        serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
    assert!(
        !base_words(&saved).contains(&("X".into(), "xxxx".into())),
        "acknowledged server DELETE of X must be persisted in base even while UserWordsLock is held"
    );

    user_words::add_user_word(&core, "keytao", &host.0, "X", "xxxx", None).unwrap();
    let mock2 = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("Y","yyyy",12),remote("keep","kkkk",13)],"total":2}),
        ),
        ("200 OK", json!({"entry":remote("X","xxxx",14)})),
        ("200 OK", json!({"success":true})),
    ])
    .await;
    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock2.url, None)
        .await
        .unwrap();
    assert_eq!(mock2.finish().await.len(), 3);
    let words = local(&core, &host);
    assert!(
        words.contains(&("X".into(), "xxxx".into())),
        "re-added X must survive next sync; got {words:?}"
    );
}

#[tokio::test]
async fn sync_error_persists_completed_base_under_held_lock_deleted_word_not_resurrected() {
    let (_dir, core, host) = fixture();
    user_words::add_user_word(&core, "keytao", &host.0, "keep", "kkkk", None).unwrap();
    save_base(&host.0, 7, &BTreeSet::from([("keep".into(), "kkkk".into())])).unwrap();
    user_words::add_user_word(&core, "keytao", &host.0, "A", "aaaa", None).unwrap();
    user_words::add_user_word(&core, "keytao", &host.0, "B", "bbbb", None).unwrap();

    let held =
        crate::package_fs::file_lease(&host.0.join(".keytao-user-words.lock"), false).unwrap();
    let mock1 = server(vec![
        ("200 OK", json!({"entries":[remote("keep","kkkk",10)],"total":1})),
        ("200 OK", json!({"entry":remote("A","aaaa",11)})),
        ("500 Internal Server Error", json!({"error":"boom"})),
    ])
    .await;
    let err = sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock1.url, None)
        .await
        .err()
        .unwrap();
    assert!(!err.to_string().is_empty());
    assert_eq!(mock1.finish().await.len(), 3);
    drop(held);

    let saved: DictionaryBase =
        serde_json::from_slice(&std::fs::read(base_path(&host.0, 7)).unwrap()).unwrap();
    assert!(
        base_words(&saved).contains(&("A".into(), "aaaa".into())),
        "acknowledged server POST of A must be persisted in base even while UserWordsLock is held"
    );

    let a_entry = user_words::list_user_words(&core, "keytao", &host.0)
        .unwrap()
        .into_iter()
        .find(|e| e.word == "A")
        .unwrap();
    user_words::delete_user_word(
        &core,
        "keytao",
        &host.0,
        a_entry.id,
        &a_entry.word,
        &a_entry.code,
        a_entry.weight.as_deref(),
        a_entry.remove,
    )
    .unwrap();
    let mock2 = server(vec![
        (
            "200 OK",
            json!({"entries":[remote("keep","kkkk",10),remote("A","aaaa",11)],"total":2}),
        ),
        ("200 OK", json!({"entry":remote("B","bbbb",12)})),
        ("200 OK", json!({"success":true})),
    ])
    .await;
    sync_user_dictionary_at(&core, &host, "fixture-token".into(), &mock2.url, None)
        .await
        .unwrap();
    assert_eq!(mock2.finish().await.len(), 3);
    let words = local(&core, &host);
    assert!(
        !words.contains(&("A".into(), "aaaa".into())),
        "locally deleted A must not be resurrected on next sync; got {words:?}"
    );
}
