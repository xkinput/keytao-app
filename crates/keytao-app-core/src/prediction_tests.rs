use super::*;
use keytao_core::{ComposingSnapshot, PredictionKind};
use serde_json::{Value, json};
use std::{
    io::{BufRead, BufReader, ErrorKind, Read, Write},
    net::{TcpListener, TcpStream},
    sync::mpsc,
    thread::{self, JoinHandle},
};
use tempfile::TempDir;

fn fixture() -> (TempDir, TcpListener, HttpPredictionProvider) {
    let state = tempfile::tempdir_in(env!("CARGO_MANIFEST_DIR")).unwrap();
    let socket = TcpListener::bind("127.0.0.1:0").unwrap();
    let provider = HttpPredictionProvider::new(
        &format!("http://{}", socket.local_addr().unwrap()),
        state.path().join(STATE_FILE),
    );
    (state, socket, provider)
}

fn write_token(provider: &HttpPredictionProvider, token: Option<&str>, version: u64) {
    let mut file = fs::File::create(&provider.state_file).unwrap();
    serde_json::to_writer(&mut file, &json!({"auth_token": token})).unwrap();
    file.set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(version))
        .unwrap();
}

fn request(context: &str) -> PredictionRequest {
    PredictionRequest {
        context: context.into(),
        composing: None,
        habits: Vec::new(),
    }
}

fn respond(
    listener: &TcpListener,
    status: &'static str,
    response: &'static str,
) -> JoinHandle<(String, Value)> {
    receive_request(listener, move |stream| {
        write!(
            stream,
            "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\nServer-Timing: auth;dur=1.5, model;dur=2, total;dur=3.5\r\n\r\n{response}",
            response.len(),
        ).unwrap();
    })
}

fn receive_request(
    listener: &TcpListener,
    respond: impl FnOnce(&mut TcpStream) + Send + 'static,
) -> JoinHandle<(String, Value)> {
    let listener = listener.try_clone().unwrap();
    thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut stream = BufReader::new(stream);
        let mut headers = String::new();
        loop {
            let mut line = String::new();
            assert_ne!(stream.read_line(&mut line).unwrap(), 0);
            if line == "\r\n" {
                break;
            }
            headers.push_str(&line);
        }
        let length = headers
            .lines()
            .find_map(|line| line.strip_prefix("content-length: ")?.parse().ok())
            .unwrap();
        let mut body = vec![0; length];
        stream.read_exact(&mut body).unwrap();
        respond(stream.get_mut());
        (headers, serde_json::from_slice(&body).unwrap())
    })
}

fn assert_no_request(listener: &TcpListener) {
    listener.set_nonblocking(true).unwrap();
    assert!(matches!(listener.accept(), Err(error) if error.kind() == ErrorKind::WouldBlock));
    listener.set_nonblocking(false).unwrap();
}

#[test]
fn transform_posts_authenticated_translation_with_default_target() {
    let (_state, listener, provider) = fixture();
    let client = HttpAiTransformClient::new(
        &format!("http://{}", listener.local_addr().unwrap()),
        provider.state_file.clone(),
    );
    let request = r#"{"mode":"translate","text":"你好","style":"formal"}"#;
    assert_eq!(
        serde_json::from_str::<Value>(&ai_transform_json(Some(&client), Some(request))).unwrap(),
        json!({"ok": false, "error": "请先登录 KeyTao App。", "code": "AUTH_REQUIRED"}),
    );
    write_token(&provider, Some("test-token"), 1);
    let server = respond(
        &listener,
        "200 OK",
        r#"{"result":"Hello","mode":"translate","detectedLang":"zh","targetLang":"en"}"#,
    );
    let response: Value =
        serde_json::from_str(&ai_transform_json(Some(&client), Some(request))).unwrap();
    let (headers, body) = server.join().unwrap();
    assert!(headers.starts_with("POST /api/ai/transform HTTP/1.1"));
    assert!(headers.contains("authorization: Bearer test-token\r\n"));
    assert_eq!(
        body,
        json!({"mode":"translate","text":"你好","targetLang":"en"})
    );
    assert_eq!(
        response,
        json!({"ok":true,"data":{"result":"Hello","mode":"translate","detectedLang":"zh","targetLang":"en"}})
    );
}

#[test]
fn transform_validates_text_and_maps_http_errors() {
    let (_state, listener, provider) = fixture();
    let client = HttpAiTransformClient::new(
        &format!("http://{}", listener.local_addr().unwrap()),
        provider.state_file.clone(),
    );
    write_token(&provider, Some("test-token"), 1);
    let mut request = AiTransformRequest::Polish {
        text: "你".repeat(501),
        style: "formal".into(),
    };
    assert_eq!(
        client.transform(&request).err().unwrap().error,
        "请输入 1–500 个字符。"
    );
    assert_no_request(&listener);
    if let AiTransformRequest::Polish { text, .. } = &mut request {
        *text = "你好".into();
    }
    for (status, expected) in [
        ("401 Unauthorized", "登录已过期，请重新登录 KeyTao App。"),
        ("403 Forbidden", "当前账号没有权限使用 AI 服务。"),
        (
            "422 Unprocessable Entity",
            "无法处理这段文本，请检查文本和选项。",
        ),
        ("429 Too Many Requests", "请求过于频繁，请稍后重试。"),
        ("503 Service Unavailable", "AI 服务暂时不可用，请稍后重试。"),
    ] {
        let server = respond(&listener, status, r#"{"error":"server error"}"#);
        assert_eq!(client.transform(&request).err().unwrap().error, expected);
        assert_eq!(
            server.join().unwrap().1,
            json!({"mode":"polish","text":"你好","style":"formal"})
        );
    }
    let server = respond(
        &listener,
        "400 Bad Request",
        r#"{"error":"不支持的目标语言"}"#,
    );
    assert_eq!(
        client.transform(&request).err().unwrap().error,
        "不支持的目标语言"
    );
    server.join().unwrap();
    let server = respond(
        &listener,
        "429 Too Many Requests",
        r#"{"error":"额度已用完","code":"DAILY_QUOTA_EXCEEDED","resetAt":"2026-12-07T16:00:00Z"}"#,
    );
    let failure = client.transform(&request).unwrap_err();
    assert_eq!(failure.code.as_deref(), Some("DAILY_QUOTA_EXCEEDED"));
    assert_eq!(failure.reset_at.as_deref(), Some("2026-12-07T16:00:00Z"));
    server.join().unwrap();
    let server = respond(
        &listener,
        "426 Upgrade Required",
        r#"{"error":"请升级至最新版 KeyTao App","code":"UPGRADE_REQUIRED"}"#,
    );
    let upgrade = client.transform(&request).unwrap_err();
    assert_eq!(upgrade.code.as_deref(), Some("UPGRADE_REQUIRED"));
    assert_eq!(upgrade.error, "请升级至最新版 KeyTao App");
    server.join().unwrap();
    for (code, body) in [
        ("TRIAL_EXHAUSTED", r#"{"code":"TRIAL_EXHAUSTED"}"#),
        ("TRIAL_EXPIRED", r#"{"code":"TRIAL_EXPIRED"}"#),
    ] {
        let server = respond(&listener, "403 Forbidden", body);
        assert_eq!(
            client.transform(&request).unwrap_err().code.as_deref(),
            Some(code)
        );
        server.join().unwrap();
    }
}

#[test]
fn transform_strips_harmless_editor_invisible_characters() {
    let (_state, listener, provider) = fixture();
    let client = HttpAiTransformClient::new(
        &format!("http://{}", listener.local_addr().unwrap()),
        provider.state_file.clone(),
    );
    write_token(&provider, Some("test-token"), 1);
    let server = respond(
        &listener,
        "200 OK",
        r#"{"result":"Go implement it","mode":"translate","detectedLang":"zh","targetLang":"en"}"#,
    );
    let request = AiTransformRequest::Translate {
        text: "\u{FEFF}去实现\u{200B}\u{FFFC}\u{200E}".into(),
        target_lang: "en".into(),
    };
    let response = client.transform(&request).unwrap();
    assert_eq!(response.result, "Go implement it");
    assert_eq!(
        server.join().unwrap().1,
        json!({"mode":"translate","text":"去实现","targetLang":"en"})
    );
}

#[test]
fn parses_success_and_omits_unknown_kinds() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);
    let server = respond(
        &listener,
        "200 OK",
        r#"{"items":[
        {"text":"甲","kind":"word"},{"text":"乙丙","kind":"phrase"},
        {"text":"丁。","kind":"sentence"},{"text":"☁","kind":"emoji"},
        {"text":"格式","kind":"correction","replace":"格试","deleteChars":5,"commitText":"格式不太对"},
        {"text":"戊","kind":"unknown"}] }"#,
    );

    let items = provider
        .predict(&request(&format!("prefix{} ", "测".repeat(64))))
        .unwrap();
    assert_eq!(
        items,
        [
            PredictionItem {
                text: "甲".into(),
                kind: PredictionKind::Word,
                replace: None,
                delete_chars: None,
                commit_text: None,
            },
            PredictionItem {
                text: "乙丙".into(),
                kind: PredictionKind::Phrase,
                replace: None,
                delete_chars: None,
                commit_text: None,
            },
            PredictionItem {
                text: "丁。".into(),
                kind: PredictionKind::Sentence,
                replace: None,
                delete_chars: None,
                commit_text: None,
            },
            PredictionItem {
                text: "☁".into(),
                kind: PredictionKind::Emoji,
                replace: None,
                delete_chars: None,
                commit_text: None,
            },
            PredictionItem {
                text: "格式".into(),
                kind: PredictionKind::Correction,
                replace: Some("格试".into()),
                delete_chars: Some(5),
                commit_text: Some("格式不太对".into()),
            },
        ]
    );
    let (headers, body) = server.join().unwrap();
    assert!(headers.starts_with("POST /api/ai/predict HTTP/1.1\r\n"));
    assert!(headers.contains("\r\nauthorization: Bearer test-token\r\n"));
    assert!(headers.contains("\r\nx-keytao-predict-protocol: 2\r\n"));
    assert!(headers.contains("\r\nx-keytao-predict-deadline-ms: 4500\r\n"));
    assert_eq!(body, json!({"context": "测".repeat(64)}));
}

#[test]
fn ignores_non_200_response() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);
    let server = respond(
        &listener,
        "429 Too Many Requests",
        r#"{"items":[{"text":"甲","kind":"word"}]}"#,
    );
    assert!(provider.predict(&request("测试")).unwrap().is_empty());
    server.join().unwrap();
}

#[test]
fn ignores_timeout() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);
    let (done, hold) = mpsc::channel();
    let server = receive_request(&listener, move |stream| {
        stream
            .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 12\r\n\r\n")
            .unwrap();
        hold.recv_timeout(Duration::from_secs(8)).unwrap();
    });
    let started = Instant::now();
    assert!(provider.predict(&request("测试")).unwrap().is_empty());
    assert!(started.elapsed() >= REQUEST_TIMEOUT);
    done.send(()).unwrap();
    server.join().unwrap();
}

#[test]
fn aborts_in_flight_request_when_cancelled() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);
    let (accepted_tx, accepted_rx) = mpsc::channel();
    let (done_tx, done_rx) = mpsc::channel();
    let server = receive_request(&listener, move |_stream| {
        let _ = accepted_tx.send(());
        let _ = done_rx.recv_timeout(Duration::from_secs(6));
    });
    let cancel = keytao_core::PredictionCancel::new();
    let cancel_trigger = cancel.clone();
    let canceller = thread::spawn(move || {
        accepted_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        cancel_trigger.cancel();
    });
    let started = Instant::now();
    assert!(
        provider
            .predict_cancellable(&request("正在输入测试"), &cancel)
            .unwrap()
            .is_empty()
    );
    assert!(
        started.elapsed() < Duration::from_secs(1),
        "cancelled HTTP request should abort immediately instead of waiting for REQUEST_TIMEOUT"
    );
    canceller.join().unwrap();
    let _ = done_tx.send(());
    server.join().unwrap();
}

#[test]
fn missing_or_null_token_sends_no_request() {
    let (_state, listener, provider) = fixture();
    assert!(!provider.can_predict());
    assert!(provider.predict(&request("测试")).unwrap().is_empty());
    fs::write(&provider.state_file, b"{}").unwrap();
    assert!(!provider.can_predict());
    assert!(provider.predict(&request("测试")).unwrap().is_empty());
    write_token(&provider, None, 1);
    assert!(!provider.can_predict());
    assert!(provider.predict(&request("测试")).unwrap().is_empty());
    assert_no_request(&listener);
    write_token(&provider, Some("valid-token"), 2);
    assert!(provider.can_predict());
}

#[test]
fn rereads_token_when_state_file_changes() {
    let (_state, listener, provider) = fixture();
    for (version, token) in [(1, "first-token"), (2, "next-token")] {
        write_token(&provider, Some(token), version);
        let server = respond(&listener, "200 OK", r#"{"items":[]}"#);
        provider.predict(&request("测试")).unwrap();
        let (headers, _) = server.join().unwrap();
        assert!(headers.contains(&format!("\r\nauthorization: Bearer {token}\r\n")));
    }
    write_token(&provider, None, 3);
    assert!(provider.predict(&request("测试")).unwrap().is_empty());
    assert_no_request(&listener);
}

#[test]
fn bounds_composing_body_and_skips_invalid_requests() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);
    let request = PredictionRequest {
        context: String::new(),
        composing: Some(ComposingSnapshot {
            input: " valid input ".into(),
            candidates: vec![
                String::new(),
                "含\u{0000}控制字元".into(),
                "测".repeat(33),
                "一".into(),
                "二".into(),
                "三".into(),
                "四".into(),
                "五".into(),
                "六".into(),
            ],
            preedit: Some(" 我今天去吃反 ".into()),
            selected_prefix: Some(" 我今天 ".into()),
        }),
        habits: Vec::new(),
    };
    let server = respond(&listener, "200 OK", r#"{"items":[]}"#);
    provider.predict(&request).unwrap();
    let (_, body) = server.join().unwrap();
    assert_eq!(
        body,
        json!({
            "context": "",
            "composing": {
                "input": "valid input",
                "candidates": ["一", "二", "三", "四", "五"],
                "preedit": "我今天去吃反",
                "selectedPrefix": "我今天"
            }
        })
    );

    let mut invalid = request.clone();
    invalid.composing.as_mut().unwrap().input = "控制".into();
    assert!(provider.predict(&invalid).unwrap().is_empty());
    invalid.composing.as_mut().unwrap().input = "x".repeat(65);
    assert!(provider.predict(&invalid).unwrap().is_empty());
    invalid.composing.as_mut().unwrap().input = " ".into();
    assert!(provider.predict(&invalid).unwrap().is_empty());
    invalid.composing = None;
    assert!(provider.predict(&invalid).unwrap().is_empty());
    invalid.context = "  ".into();
    assert!(provider.predict(&invalid).unwrap().is_empty());
    invalid.context = "含\u{0000}控制字元".into();
    assert!(provider.predict(&invalid).unwrap().is_empty());
    assert_no_request(&listener);
}

#[test]
fn protocol_v2_prepares_and_claims_sealed_predictions() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);

    let listener_clone = listener.try_clone().unwrap();
    let server = thread::spawn(move || {
        // 1. Prepare request
        let (stream, _) = listener_clone.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut reader = BufReader::new(stream);
        let mut prepare_headers = String::new();
        loop {
            let mut line = String::new();
            assert_ne!(reader.read_line(&mut line).unwrap(), 0);
            if line == "\r\n" {
                break;
            }
            prepare_headers.push_str(&line);
        }
        let len: usize = prepare_headers
            .lines()
            .find_map(|line| line.strip_prefix("content-length: ")?.parse().ok())
            .unwrap();
        let mut prepare_body = vec![0; len];
        reader.read_exact(&mut prepare_body).unwrap();
        let prepare_resp = r#"{"ready":true,"claimToken":"sealed-tok-123","count":1}"#;
        write!(
            reader.get_mut(),
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{prepare_resp}",
            prepare_resp.len(),
        )
        .unwrap();

        // 2. Claim request
        let (stream, _) = listener_clone.accept().unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut reader = BufReader::new(stream);
        let mut claim_headers = String::new();
        loop {
            let mut line = String::new();
            assert_ne!(reader.read_line(&mut line).unwrap(), 0);
            if line == "\r\n" {
                break;
            }
            claim_headers.push_str(&line);
        }
        let len: usize = claim_headers
            .lines()
            .find_map(|line| line.strip_prefix("content-length: ")?.parse().ok())
            .unwrap();
        let mut claim_body = vec![0; len];
        reader.read_exact(&mut claim_body).unwrap();
        let claim_resp = r#"{"items":[{"text":"你好世界","kind":"phrase"}]}"#;
        write!(
            reader.get_mut(),
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{claim_resp}",
            claim_resp.len(),
        )
        .unwrap();

        (
            prepare_headers,
            claim_headers,
            serde_json::from_slice::<Value>(&claim_body).unwrap(),
        )
    });

    let items = provider.predict(&request("你好")).unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0].text, "你好世界");
    let (prepare_headers, claim_headers, claim_body) = server.join().unwrap();
    assert!(prepare_headers.starts_with("POST /api/ai/predict HTTP/1.1\r\n"));
    assert!(prepare_headers.contains("\r\nx-keytao-predict-protocol: 2\r\n"));
    assert!(claim_headers.starts_with("POST /api/ai/predict HTTP/1.1\r\n"));
    assert!(claim_headers.contains("\r\nx-keytao-predict-protocol: 2\r\n"));
    assert!(claim_headers.contains("\r\nauthorization: Bearer test-token\r\n"));
    assert_eq!(claim_body, json!({"claimToken": "sealed-tok-123"}));
}

#[test]
fn protocol_v2_ready_false_does_not_call_claim() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);
    let server = respond(&listener, "200 OK", r#"{"ready":false,"items":[]}"#);
    assert!(provider.predict(&request("你好")).unwrap().is_empty());
    server.join().unwrap();
    assert_no_request(&listener);
}

#[test]
fn protocol_v2_cancelled_before_claim_never_calls_claim() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);
    let cancel = keytao_core::PredictionCancel::new();
    let cancel_for_server = cancel.clone();
    let server = receive_request(&listener, move |stream| {
        cancel_for_server.cancel();
        let resp = r#"{"ready":true,"claimToken":"should-never-claim","count":1}"#;
        let _ = write!(
            stream,
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{resp}",
            resp.len(),
        );
    });
    assert!(
        provider
            .predict_cancellable(&request("取消测试"), &cancel)
            .unwrap()
            .is_empty()
    );
    server.join().unwrap();
    assert_no_request(&listener);
}

#[test]
fn record_metrics_posts_count_only_payload_without_any_word_text() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);
    let server = respond(&listener, "200 OK", r#"{"ok":true,"recorded":true}"#);

    provider.record_metrics(keytao_core::InputMetricsDelta {
        word_commits: 12,
        space_word_commits: 9,
        tab_word_commits: 3,
        ai_shown_count: 5,
        ai_accepted_count: 2,
        ai_accepted_tab_count: 2,
        ai_accepted_space_count: 0,
        ai_accepted_other_count: 0,
        ai_correction_shown_count: 1,
        ai_correction_accepted_count: 1,
    });

    let (headers, body) = server.join().unwrap();
    assert!(headers.starts_with("POST /api/ai/metrics HTTP/1.1\r\n"));
    assert!(headers.contains("\r\nauthorization: Bearer test-token\r\n"));
    assert_eq!(
        body,
        json!({
            "wordCommits": 12,
            "spaceWordCommits": 9,
            "tabWordCommits": 3,
            "aiShownCount": 5,
            "aiAcceptedCount": 2,
            "aiAcceptedTabCount": 2,
            "aiAcceptedSpaceCount": 0,
            "aiAcceptedOtherCount": 0,
            "aiCorrectionShownCount": 1,
            "aiCorrectionAcceptedCount": 1,
        })
    );
}

#[test]
fn habits_sent_only_when_non_empty_and_400_disables_habits_for_process_life() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);

    // 1. Empty habits -> field omitted from JSON body.
    let server = respond(&listener, "200 OK", r#"{"items":[]}"#);
    provider.predict(&request("明天")).unwrap();
    let (_, body) = server.join().unwrap();
    assert_eq!(body, json!({"context": "明天"}));
    assert!(body.get("habits").is_none());

    // 2. Non-empty habits -> capped at 5 and sent as "habits".
    let server = respond(&listener, "200 OK", r#"{"items":[{"text":"下午三点","kind":"phrase"}]}"#);
    let with_habits = PredictionRequest {
        context: "明天".into(),
        composing: None,
        habits: vec![
            "下午".into(),
            "开会".into(),
            "见".into(),
            "吃饭".into(),
            "一起".into(),
            "第六个被截断".into(),
        ],
    };
    let items = provider.predict(&with_habits).unwrap();
    assert_eq!(items.len(), 1);
    let (_, body) = server.join().unwrap();
    assert_eq!(
        body,
        json!({
            "context": "明天",
            "habits": ["下午", "开会", "见", "吃饭", "一起"],
        })
    );

    // 3. Server rejects unknown field with 400 -> never retries that request,
    //    and leaves "habits" out for all subsequent requests.
    let server = respond(&listener, "400 Bad Request", r#"{"error":"unknown field habits"}"#);
    assert!(provider.predict(&with_habits).unwrap().is_empty());
    let (_, body) = server.join().unwrap();
    assert!(body.get("habits").is_some());
    assert_no_request(&listener); // Never retried!

    // 4. Subsequent request omits "habits" even though PredictionRequest carries them.
    let server = respond(&listener, "200 OK", r#"{"items":[{"text":"早上好","kind":"phrase"}]}"#);
    let items = provider.predict(&with_habits).unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0].text, "早上好");
    let (_, body) = server.join().unwrap();
    assert_eq!(body, json!({"context": "明天"}));
    assert!(body.get("habits").is_none());
}

#[test]
fn review_fault_http_400_unrelated_reason_permanently_disables_habits() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);

    let with_habits = PredictionRequest {
        context: "明天".into(),
        composing: None,
        habits: vec!["下午".into()],
    };

    // Unrelated HTTP 400 (body does NOT mention `habits`).
    let server = respond(
        &listener,
        "400 Bad Request",
        r#"{"error":"invalid context"}"#,
    );
    assert!(provider.predict(&with_habits).unwrap().is_empty());
    let (_, body) = server.join().unwrap();
    assert_eq!(body.get("habits"), Some(&json!(["下午"])));

    // Subsequent request MUST still send `habits`.
    let server = respond(
        &listener,
        "200 OK",
        r#"{"items":[{"text":"下午三点","kind":"phrase"}]}"#,
    );
    let items = provider.predict(&with_habits).unwrap();
    assert_eq!(items.len(), 1);
    let (_, body) = server.join().unwrap();
    assert_eq!(
        body.get("habits"),
        Some(&json!(["下午"])),
        "an unrelated HTTP 400 permanently turned off habits for the entire process life!"
    );
}

#[test]
fn small_7_http_400_body_read_is_bounded_to_4_kib() {
    let (_state, listener, provider) = fixture();
    write_token(&provider, Some("test-token"), 1);

    let with_habits = PredictionRequest {
        context: "明天".into(),
        composing: None,
        habits: vec!["下午".into()],
    };

    // Place "habits" past the 4 KiB read bound: must NOT disable habits.
    let mut padded = "x".repeat(5_000);
    padded.push_str(" habits");
    let padded: &'static str = Box::leak(padded.into_boxed_str());
    let server = respond(&listener, "400 Bad Request", padded);
    assert!(provider.predict(&with_habits).unwrap().is_empty());
    let _ = server.join().unwrap();

    // Next request must STILL include `habits` because reading stopped at 4 KiB.
    let server = respond(
        &listener,
        "200 OK",
        r#"{"items":[{"text":"下午三点","kind":"phrase"}]}"#,
    );
    assert_eq!(provider.predict(&with_habits).unwrap().len(), 1);
    let (_, body) = server.join().unwrap();
    assert_eq!(body.get("habits"), Some(&json!(["下午"])));
}
