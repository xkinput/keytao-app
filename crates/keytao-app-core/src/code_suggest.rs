use crate::http_client::{ClientProfile, cached_client};
use serde::Serialize;
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    sync::{LazyLock, OnceLock},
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
            | 0x30000..=0x323AF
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
        has_han |= is_han(ch);
    }
    (count > 0 && has_han).then_some(trimmed)
}

/// Normalizes an API code: trims whitespace, lowercases ASCII, and drops empty
/// codes or any code containing whitespace or non-ASCII-graphic characters.
pub fn normalize_code(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    (!trimmed.is_empty() && trimmed.bytes().all(|b| b.is_ascii_graphic()))
        .then(|| trimmed.to_ascii_lowercase())
}

/// Parses a `/api/phrases/infer` JSON payload defensively and orders `codes`
/// in final display order: same-word (`已收录`), free codes with `suggestion`
/// first, then codes taken by other words. Returns `None` if not a JSON object.
pub fn try_parse_code_suggest_response(bytes: &[u8], word: &str) -> Option<CodeSuggestionResult> {
    let Value::Object(root) = serde_json::from_slice::<Value>(bytes).ok()? else {
        return None;
    };

    let mut first_occupant: HashMap<String, String> = HashMap::new();
    for entry in root
        .get("candidateOccupancy")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let Some(obj) = entry.as_object() else { continue };
        let Some(code) = obj.get("code").and_then(Value::as_str).and_then(normalize_code) else {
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
            first_occupant.entry(code).or_insert_with(|| owner.to_owned());
        }
    }

    let trimmed_word = word.trim();
    let mut seen = HashSet::new();
    let (mut same_word, mut free, mut taken_other) = (Vec::new(), Vec::new(), Vec::new());
    for entry in root
        .get("codes")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
    {
        let Some(code) = entry.as_str().and_then(normalize_code) else {
            continue;
        };
        if !seen.insert(code.clone()) {
            continue;
        }
        let taken_by = first_occupant.get(&code).cloned();
        let item = CodeSuggestionItem { code, taken_by };
        match item.taken_by.as_deref() {
            None => free.push(item),
            Some(owner) if !trimmed_word.is_empty() && owner == trimmed_word => same_word.push(item),
            Some(_) => taken_other.push(item),
        }
    }

    if same_word.is_empty() && free.is_empty() && taken_other.is_empty() {
        return Some(CodeSuggestionResult::default());
    }

    let suggestion = root
        .get("suggestion")
        .and_then(Value::as_str)
        .and_then(normalize_code)
        .filter(|code| !first_occupant.contains_key(code))
        .or_else(|| free.first().map(|item| item.code.clone()));

    if let Some(preferred) = suggestion.as_deref()
        && let Some(idx) = free.iter().position(|item| item.code == preferred)
        && idx > 0
    {
        let chosen = free.remove(idx);
        free.insert(0, chosen);
    }

    same_word.extend(free);
    same_word.extend(taken_other);
    Some(CodeSuggestionResult {
        suggestion,
        codes: same_word,
    })
}

fn build_client() -> Result<reqwest::Client, String> {
    cached_client(ClientProfile::CodeSuggest, || {
        reqwest::Client::builder()
            .connect_timeout(REQUEST_TIMEOUT)
            .timeout(REQUEST_TIMEOUT)
            .redirect(reqwest::redirect::Policy::none())
    })
}

/// Fetches code suggestions for `word`.
/// Returns `None` on network/HTTP/timeout/parse failure (not cacheable) and
/// `Some(result)` when the server returned a valid JSON object (including empty `codes`).
pub async fn fetch_code_suggestions(word: &str) -> Option<CodeSuggestionResult> {
    fetch_code_suggestions_at(INFER_ENDPOINT, word, REQUEST_TIMEOUT, MAX_RESPONSE_BYTES).await
}

async fn fetch_code_suggestions_at(
    endpoint: &str,
    word: &str,
    timeout: Duration,
    max_bytes: usize,
) -> Option<CodeSuggestionResult> {
    let word = normalize_word(word)?;
    let client = build_client().ok()?;
    let request = async {
        let mut response = client.get(endpoint).query(&[("word", word)]).send().await.ok()?;
        if !response.status().is_success()
            || response.content_length().is_some_and(|len| len > max_bytes as u64)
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
        try_parse_code_suggest_response(&body, word)
    };
    tokio::time::timeout(timeout, request).await.ok().flatten()
}

static CODE_SUGGEST_RUNTIME: OnceLock<Option<tokio::runtime::Runtime>> = OnceLock::new();
static CODE_SUGGEST_GEN: LazyLock<tokio::sync::watch::Sender<u64>> =
    LazyLock::new(|| tokio::sync::watch::channel(0).0);

fn code_suggest_runtime() -> Option<&'static tokio::runtime::Runtime> {
    CODE_SUGGEST_RUNTIME
        .get_or_init(|| {
            tokio::runtime::Builder::new_multi_thread()
                .worker_threads(1)
                .thread_name("keytao-code-suggest")
                .enable_all()
                .build()
                .ok()
        })
        .as_ref()
}

fn next_suggest_generation() -> u64 {
    let mut next = 0;
    CODE_SUGGEST_GEN.send_modify(|epoch| {
        *epoch = epoch.wrapping_add(1);
        next = *epoch;
    });
    next
}

/// Cancels any running blocking code-suggestion request immediately.
pub fn cancel_code_suggest() {
    let _ = next_suggest_generation();
}

/// Blocking lookup for JNI callers running on a background thread without starting the IME engine.
/// Newest call (or [`cancel_code_suggest`]) cancels any in-flight blocking request immediately.
pub fn suggest_codes_blocking(word: &str) -> Option<CodeSuggestionResult> {
    suggest_codes_blocking_at(INFER_ENDPOINT, word, REQUEST_TIMEOUT, MAX_RESPONSE_BYTES)
}

fn suggest_codes_blocking_at(
    endpoint: &str,
    word: &str,
    timeout: Duration,
    max_bytes: usize,
) -> Option<CodeSuggestionResult> {
    let word = normalize_word(word)?;
    let epoch = next_suggest_generation();
    let mut rx = CODE_SUGGEST_GEN.subscribe();
    let rt = code_suggest_runtime()?;
    rt.block_on(async {
        let res = tokio::select! {
            res = fetch_code_suggestions_at(endpoint, word, timeout, max_bytes) => res,
            _ = rx.wait_for(|&current| current != epoch) => None,
        };
        if *CODE_SUGGEST_GEN.borrow() == epoch { res } else { None }
    })
}

pub fn suggest_codes_json(word: Option<&str>) -> Option<String> {
    serde_json::to_string(&word.and_then(suggest_codes_blocking)?).ok()
}

#[cfg(test)]
#[path = "code_suggest_tests.rs"]
mod tests;
