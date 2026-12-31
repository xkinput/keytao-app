use crate::http_client::{ClientProfile, cached_client};
use serde::Serialize;
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    time::Duration,
};

const INFER_ENDPOINT: &str = "https://keytao.rea.ink/api/phrases/infer";
const REQUEST_TIMEOUT: Duration = Duration::from_secs(4);
const MAX_RESPONSE_BYTES: usize = 64 * 1024;
const MAX_WORD_CHARS: usize = 32;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct CodeSuggestionItem {
    pub code: String,
    pub taken_by: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct CodeSuggestionResult {
    pub suggestion: Option<String>,
    pub codes: Vec<CodeSuggestionItem>,
}

pub fn is_han(ch: char) -> bool {
    matches!(
        ch as u32,
        0x3007
            | 0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xF900..=0xFAFF
            | 0x20000..=0x2A6DF
            | 0x2A700..=0x2B73F
            | 0x2B740..=0x2B81F
            | 0x2B820..=0x2CEAF
            | 0x2CEB0..=0x2EBEF
            | 0x2EBF0..=0x2EE5F
            | 0x2F800..=0x2FA1F
            | 0x30000..=0x3134F
            | 0x31350..=0x323AF
    )
}

/// Trims the word and checks 1..=32 scalar values with at least one Han character.
pub fn normalize_word(word: &str) -> Option<&str> {
    let trimmed = word.trim();
    let mut count = 0usize;
    let mut has_han = false;
    for ch in trimmed.chars() {
        count += 1;
        if count > MAX_WORD_CHARS {
            return None;
        }
        if is_han(ch) {
            has_han = true;
        }
    }
    if count == 0 || !has_han {
        return None;
    }
    Some(trimmed)
}

/// Parses a `/api/phrases/infer` JSON payload defensively:
/// missing fields and unknown fields are ignored, and wrong types in one entry
/// never drop sibling entries.
pub fn parse_code_suggest_response(bytes: &[u8]) -> CodeSuggestionResult {
    let Ok(Value::Object(root)) = serde_json::from_slice::<Value>(bytes) else {
        return CodeSuggestionResult::default();
    };

    let mut first_occupant: HashMap<String, String> = HashMap::new();
    if let Some(entries) = root.get("candidateOccupancy").and_then(Value::as_array) {
        for entry in entries {
            let Some(obj) = entry.as_object() else {
                continue;
            };
            let Some(code) = obj
                .get("code")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let Some(occupants) = obj.get("occupants").and_then(Value::as_array) else {
                continue;
            };
            if let Some(owner) = occupants.iter().find_map(|occ| {
                occ.as_object()?
                    .get("word")?
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            }) {
                first_occupant
                    .entry(code.to_owned())
                    .or_insert_with(|| owner.to_owned());
            }
        }
    }

    let mut seen = HashSet::new();
    let mut codes = Vec::new();
    if let Some(entries) = root.get("codes").and_then(Value::as_array) {
        for entry in entries {
            let Some(code) = entry.as_str().map(str::trim).filter(|s| !s.is_empty()) else {
                continue;
            };
            if seen.insert(code.to_owned()) {
                let taken_by = first_occupant.get(code).cloned();
                codes.push(CodeSuggestionItem {
                    code: code.to_owned(),
                    taken_by,
                });
            }
        }
    }

    if codes.is_empty() {
        return CodeSuggestionResult::default();
    }

    let raw_suggestion = root
        .get("suggestion")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);

    let suggestion = raw_suggestion
        .filter(|code| !first_occupant.contains_key(code))
        .or_else(|| {
            codes
                .iter()
                .find(|item| item.taken_by.is_none())
                .map(|item| item.code.clone())
        });

    CodeSuggestionResult { suggestion, codes }
}

fn build_client() -> Result<reqwest::Client, String> {
    cached_client(ClientProfile::CodeSuggest, || {
        reqwest::Client::builder()
            .connect_timeout(REQUEST_TIMEOUT)
            .timeout(REQUEST_TIMEOUT)
            .redirect(reqwest::redirect::Policy::none())
    })
}

pub async fn fetch_code_suggestions(word: &str) -> CodeSuggestionResult {
    fetch_code_suggestions_at(INFER_ENDPOINT, word, REQUEST_TIMEOUT, MAX_RESPONSE_BYTES).await
}

async fn fetch_code_suggestions_at(
    endpoint: &str,
    word: &str,
    timeout: Duration,
    max_bytes: usize,
) -> CodeSuggestionResult {
    let Some(word) = normalize_word(word) else {
        return CodeSuggestionResult::default();
    };
    let Ok(client) = build_client() else {
        return CodeSuggestionResult::default();
    };
    let request = async {
        let mut response = client
            .get(endpoint)
            .query(&[("word", word)])
            .send()
            .await
            .ok()?;
        if !response.status().is_success() {
            return None;
        }
        if response
            .content_length()
            .is_some_and(|len| len > max_bytes as u64)
        {
            return None;
        }
        let mut body = Vec::new();
        while let Some(chunk) = response.chunk().await.ok()? {
            if body.len().saturating_add(chunk.len()) > max_bytes {
                return None;
            }
            body.extend_from_slice(&chunk);
        }
        Some(parse_code_suggest_response(&body))
    };
    tokio::time::timeout(timeout, request)
        .await
        .ok()
        .flatten()
        .unwrap_or_default()
}

thread_local! {
    static CODE_SUGGEST_RUNTIME: Option<tokio::runtime::Runtime> =
        tokio::runtime::Builder::new_current_thread().enable_all().build().ok();
}

/// Blocking lookup for JNI callers running on a background thread without starting the IME engine.
pub fn suggest_codes_blocking(word: &str) -> CodeSuggestionResult {
    if normalize_word(word).is_none() {
        return CodeSuggestionResult::default();
    }
    CODE_SUGGEST_RUNTIME.with(|runtime| {
        runtime
            .as_ref()
            .map(|rt| rt.block_on(fetch_code_suggestions(word)))
            .unwrap_or_default()
    })
}

pub fn suggest_codes_json(word: Option<&str>) -> String {
    let result = word.map(suggest_codes_blocking).unwrap_or_default();
    serde_json::to_string(&result)
        .unwrap_or_else(|_| r#"{"suggestion":null,"codes":[]}"#.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };

    // Real response saved from https://keytao.rea.ink/api/phrases/infer?word=高铁站
    const REAL_GAOTIEZHAN: &str = r#"{"word":"高铁站","type":"三字词","codes":["gtq","gtqo","gtqoi","gtqoio"],"altCodes":[],"candidateOccupancy":[{"code":"gtq","occupants":[{"word":"高铁站","weight":100}]},{"code":"gtqo","occupants":[]},{"code":"gtqoi","occupants":[]},{"code":"gtqoio","occupants":[]}],"flyKeyVariants":[],"pronunciationSource":"pinyin-pro-context","standardPronunciationStatus":"absent","phrasePinyins":["gāo","tiě","zhàn"],"contextPhrasePinyins":["gāo","tiě","zhàn"],"semanticPronunciationNeeded":false,"semanticPronunciationAccepted":false,"suggestion":"gtqo","suggestionStatus":"available","suggestionIndex":1,"isBaseConflict":true,"wordExists":[{"code":"gtq","weight":100,"type":"Phrase"}]}"#;

    // Real response saved from https://keytao.rea.ink/api/phrases/infer?word=方案库
    const REAL_FANGANKU: &str = r#"{"word":"方案库","type":"三字词","codes":["fxk","fxko","fxkoo","fxkooo"],"altCodes":[],"candidateOccupancy":[{"code":"fxk","occupants":[{"word":"复选框","weight":100}]},{"code":"fxko","occupants":[]},{"code":"fxkoo","occupants":[]},{"code":"fxkooo","occupants":[]}],"flyKeyVariants":[],"pronunciationSource":"pinyin-pro-context","standardPronunciationStatus":"absent","phrasePinyins":["fāng","àn","kù"],"contextPhrasePinyins":["fāng","àn","kù"],"semanticPronunciationNeeded":false,"semanticPronunciationAccepted":false,"suggestion":"fxko","suggestionStatus":"available","suggestionIndex":1,"isBaseConflict":true,"wordExists":[]}"#;

    #[test]
    fn parses_saved_real_responses() {
        let gtz = parse_code_suggest_response(REAL_GAOTIEZHAN.as_bytes());
        assert_eq!(gtz.suggestion.as_deref(), Some("gtqo"));
        assert_eq!(
            gtz.codes,
            vec![
                CodeSuggestionItem {
                    code: "gtq".into(),
                    taken_by: Some("高铁站".into()),
                },
                CodeSuggestionItem {
                    code: "gtqo".into(),
                    taken_by: None,
                },
                CodeSuggestionItem {
                    code: "gtqoi".into(),
                    taken_by: None,
                },
                CodeSuggestionItem {
                    code: "gtqoio".into(),
                    taken_by: None,
                },
            ]
        );

        let fxk = parse_code_suggest_response(REAL_FANGANKU.as_bytes());
        assert_eq!(fxk.suggestion.as_deref(), Some("fxko"));
        assert_eq!(fxk.codes[0].code, "fxk");
        assert_eq!(fxk.codes[0].taken_by.as_deref(), Some("复选框"));
        assert_eq!(fxk.codes[1].taken_by, None);
    }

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
        let parsed = parse_code_suggest_response(raw.as_bytes());
        // Suggestion had wrong type -> falls back to first code without occupants ("fxko").
        assert_eq!(parsed.suggestion.as_deref(), Some("fxko"));
        assert_eq!(
            parsed.codes,
            vec![
                CodeSuggestionItem {
                    code: "fxk".into(),
                    taken_by: Some("复选框".into()),
                },
                CodeSuggestionItem {
                    code: "fxko".into(),
                    taken_by: None,
                },
                CodeSuggestionItem {
                    code: "fxkoo".into(),
                    taken_by: None,
                },
            ]
        );
    }

    #[test]
    fn missing_fields_and_invalid_json_degrade_safely() {
        assert_eq!(
            parse_code_suggest_response(b"not json"),
            CodeSuggestionResult::default()
        );
        assert_eq!(
            parse_code_suggest_response(b"[1,2,3]"),
            CodeSuggestionResult::default()
        );
        assert_eq!(
            parse_code_suggest_response(b"{}"),
            CodeSuggestionResult::default()
        );
        // All codes occupied -> suggestion is None even if API suggested an occupied code.
        let all_taken = r#"{
            "codes": ["a", "b"],
            "candidateOccupancy": [
                {"code": "a", "occupants": [{"word": "一"}]},
                {"code": "b", "occupants": [{"word": "二"}]}
            ],
            "suggestion": "a"
        }"#;
        let parsed = parse_code_suggest_response(all_taken.as_bytes());
        assert_eq!(parsed.suggestion, None);
        assert_eq!(parsed.codes.len(), 2);
    }

    #[test]
    fn word_validation_enforces_han_and_length_limits() {
        assert_eq!(normalize_word(""), None);
        assert_eq!(normalize_word("   "), None);
        assert_eq!(normalize_word("abc123"), None);
        assert_eq!(normalize_word("  高铁站  "), Some("高铁站"));
        assert_eq!(normalize_word("AI助手"), Some("AI助手"));
        let thirty_two = "词".repeat(32);
        let thirty_three = "词".repeat(33);
        assert_eq!(normalize_word(&thirty_two), Some(thirty_two.as_str()));
        assert_eq!(normalize_word(&thirty_three), None);
        // Extension B Han character.
        assert_eq!(normalize_word("𠀀"), Some("𠀀"));
    }

    #[tokio::test]
    async fn http_fetch_sends_no_identifying_headers_and_enforces_limits() {
        // 1. Happy path: verify URL encoding and absence of auth/cookie/user-agent headers.
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 2048];
            let n = sock.read(&mut buf).await.unwrap();
            let req = String::from_utf8_lossy(&buf[..n]).to_string();
            let body = REAL_FANGANKU;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{}",
                body.len(),
                body
            );
            sock.write_all(resp.as_bytes()).await.unwrap();
            req
        });
        let url = format!("http://{addr}/api/phrases/infer");
        let res = fetch_code_suggestions_at(&url, " 方案库 ", Duration::from_secs(2), 64 * 1024).await;
        let req_text = server.await.unwrap();
        assert!(req_text.starts_with("GET /api/phrases/infer?word=%E6%96%B9%E6%A1%88%E5%BA%93 HTTP/1.1"));
        let lower = req_text.to_ascii_lowercase();
        assert!(!lower.contains("authorization:"));
        assert!(!lower.contains("cookie:"));
        assert!(!lower.contains("user-agent:"));
        assert_eq!(res.suggestion.as_deref(), Some("fxko"));

        // 2. Oversized response is rejected.
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 1024];
            let _ = sock.read(&mut buf).await;
            let body = REAL_FANGANKU;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = sock.write_all(resp.as_bytes()).await;
        });
        let url = format!("http://{addr}/api/phrases/infer");
        let too_big = fetch_code_suggestions_at(&url, "方案库", Duration::from_secs(2), 32).await;
        assert_eq!(too_big, CodeSuggestionResult::default());

        // 3. Slow server times out cleanly and returns empty result.
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        tokio::spawn(async move {
            let (_sock, _) = listener.accept().await.unwrap();
            tokio::time::sleep(Duration::from_secs(2)).await;
        });
        let url = format!("http://{addr}/api/phrases/infer");
        let timed_out = fetch_code_suggestions_at(&url, "方案库", Duration::from_millis(120), 64 * 1024).await;
        assert_eq!(timed_out, CodeSuggestionResult::default());

        // 4. Invalid word makes no network request at all.
        let skipped = fetch_code_suggestions_at(&url, "english", Duration::from_millis(120), 64 * 1024).await;
        assert_eq!(skipped, CodeSuggestionResult::default());
    }
}
