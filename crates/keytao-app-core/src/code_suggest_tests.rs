use super::*;
use std::io::{Read, Write};
use std::net::TcpListener as StdTcpListener;
use std::time::Instant;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

const REAL_FANGANKU: &str = r#"{"word":"方案库","type":"三字词","codes":["fxk","fxko","fxkoo","fxkooo"],"candidateOccupancy":[{"code":"fxk","occupants":[{"word":"复选框","weight":100}]},{"code":"fxko","occupants":[]},{"code":"fxkoo","occupants":[]},{"code":"fxkooo","occupants":[]}],"suggestion":"fxko"}"#;

#[test]
fn damaged_entries_do_not_lose_valid_siblings() {
    let raw = r#"{
        "codes": [123, null, " fxk ", "", "fxko", "fxko", {"nested": true}, "fxkoo"],
        "candidateOccupancy": [
            "not-an-object",
            {"code": 42, "occupants": [{"word": "ignored"}]},
            {"code": "fxk", "occupants": [null, 99, {"word": 7}, {"word": "复选框"}, {"word": "第二词"}]},
            {"code": "fxko", "occupants": "wrong-type"},
            {"code": "fxkoo", "occupants": []}
        ],
        "suggestion": 456,
        "unknownField": {"a": [1, 2, 3]}
    }"#;
    let parsed = try_parse_code_suggest_response(raw.as_bytes(), "方案库").unwrap();
    assert_eq!(parsed.suggestion.as_deref(), Some("fxko"));
    assert_eq!(
        parsed.codes,
        vec![
            CodeSuggestionItem {
                code: "fxko".into(),
                taken_by: None,
            },
            CodeSuggestionItem {
                code: "fxkoo".into(),
                taken_by: None,
            },
            CodeSuggestionItem {
                code: "fxk".into(),
                taken_by: Some("复选框".into()),
            },
        ]
    );
}

#[test]
fn missing_fields_and_invalid_json_degrade_safely() {
    assert_eq!(try_parse_code_suggest_response(b"not json", "测"), None);
    assert_eq!(try_parse_code_suggest_response(b"[1,2,3]", "测"), None);
    assert_eq!(
        try_parse_code_suggest_response(b"{}", "测"),
        Some(CodeSuggestionResult::default())
    );
    let all_taken = r#"{
        "codes": ["a", "b"],
        "candidateOccupancy": [
            {"code": "a", "occupants": [{"word": "一"}]},
            {"code": "b", "occupants": [{"word": "二"}]}
        ],
        "suggestion": "a"
    }"#;
    let parsed = try_parse_code_suggest_response(all_taken.as_bytes(), "测").unwrap();
    assert_eq!(parsed.suggestion, None);
    assert_eq!(parsed.codes.len(), 2);
}

#[test]
fn shared_parity_fixture_c1_to_c7() {
    let fixture: Value =
        serde_json::from_str(include_str!("../fixtures/code_suggest_parity.json")).unwrap();

    for case in fixture["parseCases"].as_array().unwrap() {
        let id = case["id"].as_str().unwrap();
        let word = case["word"].as_str().unwrap();
        let raw = case["rawApiJson"].as_str().unwrap();
        let parsed = try_parse_code_suggest_response(raw.as_bytes(), word)
            .unwrap_or_else(|| panic!("{id}: expected valid JSON object"));

        assert_eq!(
            parsed.suggestion.as_deref(),
            case["expectedSuggestion"].as_str(),
            "{id}: suggestion"
        );

        let expected_norm_codes: Vec<CodeSuggestionItem> = case["normalizedResult"]["codes"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| CodeSuggestionItem {
                code: c["code"].as_str().unwrap().to_owned(),
                taken_by: c["taken_by"].as_str().map(str::to_owned),
            })
            .collect();
        assert_eq!(parsed.codes, expected_norm_codes, "{id}: ordered codes");

        let expected_chips = case["expectedChips"].as_array().unwrap();
        assert_eq!(parsed.codes.len(), expected_chips.len(), "{id}: chip count");
        for (actual, expected) in parsed.codes.iter().zip(expected_chips) {
            assert_eq!(
                actual.code,
                expected["code"].as_str().unwrap(),
                "{id}: chip code"
            );
            assert_eq!(
                actual.taken_by.is_some(),
                expected["taken"].as_bool().unwrap(),
                "{id}: taken flag"
            );
            let actual_secondary = actual
                .taken_by
                .as_deref()
                .map(|owner| if owner == word.trim() { "已收录" } else { owner });
            assert_eq!(
                actual_secondary,
                expected["secondary"].as_str(),
                "{id}: chip secondary"
            );
        }
    }

    for case in fixture["wordValidationCases"].as_array().unwrap() {
        let id = case["id"].as_str().unwrap();
        assert_eq!(
            normalize_word(case["input"].as_str().unwrap()),
            case["expected"].as_str(),
            "{id}: normalize_word"
        );
    }
}

#[test]
fn blocking_shared_runtime_reuses_keepalive_across_threads_and_cancels_promptly() {
    let listener = StdTcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || {
        for _ in 0..3 {
            let Ok((mut stream, _)) = listener.accept() else {
                break;
            };
            let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
            let mut buf = [0u8; 1024];
            for _ in 0..4 {
                match stream.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(_) => {
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nContent-Length: {}\r\n\r\n{}",
                            REAL_FANGANKU.len(),
                            REAL_FANGANKU
                        );
                        if stream.write_all(resp.as_bytes()).is_err() {
                            break;
                        }
                    }
                }
            }
        }
    });
    let url = format!("http://{addr}/api/phrases/infer");
    let url1 = url.clone();
    let t1 = std::thread::spawn(move || {
        let res = suggest_codes_blocking_at(&url1, "方案库", Duration::from_secs(2), 64 * 1024);
        std::thread::sleep(Duration::from_millis(250));
        res
    });
    std::thread::sleep(Duration::from_millis(80));
    let url2 = url.clone();
    let t2_start = Instant::now();
    let r2 = std::thread::spawn(move || {
        suggest_codes_blocking_at(&url2, "方案库", Duration::from_secs(2), 64 * 1024)
    })
    .join()
    .unwrap();
    assert!(t2_start.elapsed() < Duration::from_millis(500));
    assert_eq!(r2.as_ref().and_then(|r| r.suggestion.as_deref()), Some("fxko"));
    let _ = t1.join().unwrap();

    let t3_start = Instant::now();
    let r3 = std::thread::spawn(move || {
        suggest_codes_blocking_at(&url, "方案库", Duration::from_secs(2), 64 * 1024)
    })
    .join()
    .unwrap();
    assert!(t3_start.elapsed() < Duration::from_millis(500));
    assert_eq!(r3.as_ref().and_then(|r| r.suggestion.as_deref()), Some("fxko"));
    drop(server);

    let slow_listener = StdTcpListener::bind("127.0.0.1:0").unwrap();
    let slow_addr = slow_listener.local_addr().unwrap();
    let (accepted_tx, accepted_rx) = std::sync::mpsc::channel();
    let _slow_server = std::thread::spawn(move || {
        if let Ok((_stream, _)) = slow_listener.accept() {
            let _ = accepted_tx.send(());
            std::thread::sleep(Duration::from_secs(3));
        }
    });
    let slow_url = format!("http://{slow_addr}/api/phrases/infer");
    let slow_start = Instant::now();
    let slow_thread = std::thread::spawn(move || {
        suggest_codes_blocking_at(&slow_url, "方案库", Duration::from_secs(4), 64 * 1024)
    });
    accepted_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    cancel_code_suggest();
    assert_eq!(slow_thread.join().unwrap(), None);
    assert!(slow_start.elapsed() < Duration::from_millis(800));
}

#[tokio::test]
async fn http_fetch_sends_no_identifying_headers_and_distinguishes_empty_from_failure() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await.unwrap();
        let mut buf = [0u8; 2048];
        let n = sock.read(&mut buf).await.unwrap();
        let req = String::from_utf8_lossy(&buf[..n]).to_string();
        let resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            REAL_FANGANKU.len(),
            REAL_FANGANKU
        );
        sock.write_all(resp.as_bytes()).await.unwrap();
        req
    });
    let url = format!("http://{addr}/api/phrases/infer");
    let res = fetch_code_suggestions_at(&url, " 方案库 ", Duration::from_secs(2), 64 * 1024)
        .await
        .expect("happy path must return Some");
    let req_text = server.await.unwrap();
    assert!(req_text.starts_with("GET /api/phrases/infer?word=%E6%96%B9%E6%A1%88%E5%BA%93 HTTP/1.1"));
    let lower = req_text.to_ascii_lowercase();
    assert!(!lower.contains("authorization:"));
    assert!(!lower.contains("cookie:"));
    assert!(!lower.contains("user-agent:"));
    assert_eq!(res.suggestion.as_deref(), Some("fxko"));

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await.unwrap();
        let mut buf = [0u8; 1024];
        let _ = sock.read(&mut buf).await;
        let body = r#"{"codes":[],"suggestion":null}"#;
        let resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
            body.len(),
            body
        );
        let _ = sock.write_all(resp.as_bytes()).await;
    });
    let url = format!("http://{addr}/api/phrases/infer");
    assert_eq!(
        fetch_code_suggestions_at(&url, "方案库", Duration::from_secs(2), 64 * 1024).await,
        Some(CodeSuggestionResult::default())
    );

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await.unwrap();
        let mut buf = [0u8; 1024];
        let _ = sock.read(&mut buf).await;
        let _ = sock
            .write_all(b"HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\n\r\n")
            .await;
    });
    let url = format!("http://{addr}/api/phrases/infer");
    assert_eq!(
        fetch_code_suggestions_at(&url, "方案库", Duration::from_secs(2), 64 * 1024).await,
        None
    );

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await.unwrap();
        let mut buf = [0u8; 1024];
        let _ = sock.read(&mut buf).await;
        let resp = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{}",
            REAL_FANGANKU.len(),
            REAL_FANGANKU
        );
        let _ = sock.write_all(resp.as_bytes()).await;
    });
    let url = format!("http://{addr}/api/phrases/infer");
    assert_eq!(
        fetch_code_suggestions_at(&url, "方案库", Duration::from_secs(2), 32).await,
        None
    );

    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        let (_sock, _) = listener.accept().await.unwrap();
        tokio::time::sleep(Duration::from_secs(2)).await;
    });
    let url = format!("http://{addr}/api/phrases/infer");
    assert_eq!(
        fetch_code_suggestions_at(&url, "方案库", Duration::from_millis(120), 64 * 1024).await,
        None
    );
    assert_eq!(
        fetch_code_suggestions_at(&url, "english", Duration::from_millis(120), 64 * 1024).await,
        None
    );
}
