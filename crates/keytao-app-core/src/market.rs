//! Online market client, bounded content cache, share sanitizer, installer, and local state.

use crate::{
    Core, CoreError,
    account::{API_BASE, ApiClient},
    ime_host::ImeHost,
    keyboard_library,
    scheme::build_client,
    theme_library,
};
use keytao_theme::{
    THEME_SOURCE_VERSION,
    editor::resolve_theme_editor_preview,
    keyboard_store::{self, KeyboardImportPreview},
    mobile_layout::KEYBOARD_SOURCE_VERSION,
    share::{
        MAX_THEME_SOURCE_BYTES, canonical_json, export_theme_source_json, validate_nfc_unique_keys,
    },
    source::parse_theme_source_json,
    theme_store,
};
use reqwest::{Method, Response, StatusCode};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet, HashSet},
    fmt, fs,
    io::{ErrorKind, Write as _},
    path::{Path, PathBuf},
    sync::Mutex,
    time::{Duration, SystemTime},
};

#[cfg(test)]
#[path = "market_tests.rs"]
mod market_tests;

const MARKET_STATE_FILE: &str = "market-state.json";
const MARKET_CACHE_DIR: &str = "market-content";
const MAX_MARKET_CACHE_BYTES: u64 = 16 * 1024 * 1024;
const MAX_KEYBOARD_CONTENT_BYTES: usize = 256 * 1024;
const MAX_JSON_RESPONSE_BYTES: usize = 2 * 1024 * 1024;
const MAX_ERROR_RESPONSE_BYTES: usize = 64 * 1024;
const MAX_MARKET_JSON_DEPTH: usize = 12;
const MAX_MARKET_KEYBOARD_KEYS: usize = 2000;
const MAX_MARKET_KEYBOARD_ROWS: usize = 200;
const MAX_MARKET_KEYBOARD_VARIANTS: usize = keyboard_store::MAX_KEYBOARD_VARIANTS;
const MAX_MARKET_VARIANT_ID_LEN: usize = 32;
const MAX_MARKET_VARIANT_NAME_CHARS: usize = 20;
const DEFAULT_LIST_LIMIT: u32 = 24;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(15);

static STATE_LOCK: Mutex<()> = Mutex::new(());
static INSTALL_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MarketKind {
    Theme,
    Keyboard,
}

impl MarketKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Theme => "theme",
            Self::Keyboard => "keyboard",
        }
    }

    pub const fn max_content_bytes(self) -> usize {
        match self {
            Self::Theme => MAX_THEME_SOURCE_BYTES,
            Self::Keyboard => MAX_KEYBOARD_CONTENT_BYTES,
        }
    }

    pub const fn is_supported_format_version(self, version: u32) -> bool {
        match self {
            Self::Theme => version == THEME_SOURCE_VERSION,
            Self::Keyboard => version >= 1 && version <= KEYBOARD_SOURCE_VERSION,
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MarketSort {
    #[default]
    Downloads,
    Newest,
    Likes,
}

impl MarketSort {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Downloads => "downloads",
            Self::Newest => "newest",
            Self::Likes => "likes",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "SCREAMING_SNAKE_CASE")]
pub enum MarketItemStatus {
    Published,
    Hidden,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MarketReportReason {
    Infringement,
    Sexual,
    Violence,
    Spam,
    Other,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MarketErrorCode {
    Unauthorized,
    Forbidden,
    NotFound,
    Invalid,
    TextRejected,
    TooLarge,
    LimitReached,
    RateLimited,
    Unavailable,
    Offline,
    NeedsAppUpdate,
    NotDownloaded,
    OwnItem,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketError {
    pub code: MarketErrorCode,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retry_after_secs: Option<u32>,
}

impl MarketError {
    pub fn new(code: MarketErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            retry_after_secs: None,
        }
    }

    pub fn offline(message: impl Into<String>) -> Self {
        Self::new(MarketErrorCode::Offline, message)
    }

    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new(MarketErrorCode::Invalid, message)
    }

    pub fn too_large(message: impl Into<String>) -> Self {
        Self::new(MarketErrorCode::TooLarge, message)
    }

    pub fn needs_app_update() -> Self {
        Self::new(MarketErrorCode::NeedsAppUpdate, "需要更新 App")
    }
}

impl fmt::Display for MarketError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for MarketError {}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketAuthor {
    pub id: String,
    pub name: String,
}

fn default_true() -> bool {
    true
}

fn deserialize_market_count<'de, D>(deserializer: D) -> Result<u32, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let value = Option::<Value>::deserialize(deserializer)?;
    Ok(match value {
        Some(Value::Number(n)) => {
            if let Some(u) = n.as_u64() {
                u.min(u64::from(u32::MAX)) as u32
            } else if let Some(i) = n.as_i64() {
                i.clamp(0, i64::from(u32::MAX)) as u32
            } else if let Some(f) = n.as_f64() {
                if f.is_finite() && f > 0.0 {
                    f.min(f64::from(u32::MAX)) as u32
                } else {
                    0
                }
            } else {
                0
            }
        }
        _ => 0,
    })
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketItem {
    pub id: String,
    pub kind: MarketKind,
    pub name: String,
    #[serde(default)]
    pub description: String,
    pub author: MarketAuthor,
    pub format_version: u32,
    pub content_hash: String,
    pub content_bytes: u64,
    pub published_at: String,
    #[serde(default, deserialize_with = "deserialize_market_count")]
    pub download_count: u32,
    #[serde(default, deserialize_with = "deserialize_market_count")]
    pub like_count: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<MarketItemStatus>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketListPage {
    pub items: Vec<MarketItem>,
    pub next_cursor: Option<String>,
    #[serde(default = "default_true")]
    pub stats_supported: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketItemStats {
    #[serde(default, deserialize_with = "deserialize_market_count")]
    pub download_count: u32,
    #[serde(default, deserialize_with = "deserialize_market_count")]
    pub like_count: u32,
    #[serde(default)]
    pub liked: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketMark {
    pub id: String,
    #[serde(default)]
    pub liked: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketMineResult {
    pub items: Vec<MarketItem>,
    pub limit: u32,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketLoadedTheme {
    pub light_preview_json: String,
    pub dark_preview_json: String,
    pub content_hash: String,
    pub from_cache: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketLoadedKeyboard {
    pub preview: KeyboardImportPreview,
    pub content_hash: String,
    pub from_cache: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum MarketLoadedItem {
    Theme(MarketLoadedTheme),
    Keyboard(MarketLoadedKeyboard),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketSharePreview {
    pub kind: MarketKind,
    pub local_id: String,
    pub default_name: String,
    pub removed_own_pictures: bool,
    pub content_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub light_preview_json: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dark_preview_json: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keyboard_preview: Option<KeyboardImportPreview>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketInstallResult {
    pub item_id: String,
    pub kind: MarketKind,
    pub local_id: String,
    pub local_name: String,
    pub disposition: String,
    pub content_hash: String,
    pub warnings: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InstalledMarketItem {
    pub kind: MarketKind,
    pub local_id: String,
    pub content_hash: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketLocalState {
    #[serde(default)]
    pub installed: BTreeMap<String, InstalledMarketItem>,
    #[serde(default)]
    pub blocked_authors: BTreeSet<String>,
}

#[derive(Clone, Debug)]
struct StorePaths {
    theme_path: PathBuf,
    keyboard_path: PathBuf,
}

impl StorePaths {
    fn from_host(host: &impl ImeHost) -> Result<Self, MarketError> {
        Ok(Self {
            theme_path: theme_library::theme_path(host).map_err(MarketError::invalid)?,
            keyboard_path: keyboard_library::keyboard_path(host).map_err(MarketError::invalid)?,
        })
    }
}

#[derive(Deserialize)]
struct ItemEnvelope {
    item: MarketItem,
}

#[derive(Deserialize)]
struct MarksEnvelope {
    #[serde(default)]
    items: Vec<MarketMark>,
}

// --- Shared text cleaning (Contract Change 2) ---

fn is_stripped_market_char(c: char) -> bool {
    c.is_control()
        || matches!(
            c,
            '\u{00AD}'
                | '\u{061C}'
                | '\u{200B}'..='\u{200F}'
                | '\u{2028}'..='\u{202E}'
                | '\u{2060}'
                | '\u{2066}'..='\u{2069}'
                | '\u{FEFF}'
        )
}

/// Strip C0/C1 controls, U+2028/U+2029, bidi controls, and invisible/zero-width
/// characters per contract Change 2, then trim.
pub fn clean_market_text(text: &str) -> String {
    text.chars()
        .filter(|c| !is_stripped_market_char(*c))
        .collect::<String>()
        .trim()
        .to_owned()
}

fn clean_market_item(mut item: MarketItem) -> MarketItem {
    item.name = clean_market_text(&item.name);
    item.description = clean_market_text(&item.description);
    let author_name = clean_market_text(&item.author.name);
    item.author.name = if author_name.is_empty() {
        "键友".into()
    } else {
        author_name
    };
    item.note = item
        .note
        .map(|n| clean_market_text(&n))
        .filter(|n| !n.is_empty());
    item
}

fn clean_meta_texts(value: &mut Value, fallback_name: Option<&str>) -> Result<(), MarketError> {
    let Some(meta) = value.get_mut("meta").and_then(Value::as_object_mut) else {
        return Err(MarketError::invalid("缺少 meta 对象"));
    };
    for field in ["name", "variantName", "description", "author"] {
        if let Some(raw) = meta.get(field).and_then(Value::as_str) {
            let cleaned = clean_market_text(raw);
            meta.insert(field.into(), Value::String(cleaned));
        }
    }
    let current_name = meta
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_owned();
    if current_name.is_empty() {
        if let Some(fallback) = fallback_name.map(clean_market_text).filter(|s| !s.is_empty()) {
            meta.insert("name".into(), Value::String(fallback));
        } else {
            return Err(MarketError::invalid("名称不能为空"));
        }
    }
    if let Some(variants) = value.get_mut("variants").and_then(Value::as_array_mut) {
        for variant in variants {
            if let Some(variant_obj) = variant.as_object_mut() {
                if let Some(raw) = variant_obj.get("name").and_then(Value::as_str) {
                    let cleaned = clean_market_text(raw);
                    variant_obj.insert("name".into(), Value::String(cleaned));
                }
            }
        }
    }
    Ok(())
}

fn percent_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for byte in input.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(byte as char);
        } else {
            use fmt::Write as _;
            let _ = write!(&mut out, "%{byte:02X}");
        }
    }
    out
}

fn validate_item_id(id: &str) -> Result<String, MarketError> {
    if id.is_empty()
        || id != id.trim()
        || id.len() > 128
        || id.contains("..")
        || !id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    {
        return Err(MarketError::invalid("无效的市场条目 ID"));
    }
    Ok(percent_encode(id))
}

fn normalize_sha256_hex(hash: &str) -> Result<String, MarketError> {
    let trimmed = hash.trim();
    if trimmed.len() != 64 || !trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(MarketError::invalid("内容校验哈希无效"));
    }
    Ok(trimmed.to_ascii_lowercase())
}

fn map_core_error(error: CoreError) -> MarketError {
    match error {
        CoreError::Permission(message) => {
            MarketError::new(MarketErrorCode::Unauthorized, clean_market_text(&message))
        }
        CoreError::Network(_) => MarketError::offline("网络不可用，请检查网络连接"),
        CoreError::Other(message) => {
            if let Some(rest) = message
                .strip_prefix("HTTP 401: ")
                .or_else(|| message.strip_prefix("HTTP 403: "))
            {
                MarketError::new(MarketErrorCode::Unauthorized, clean_market_text(rest))
            } else if message.starts_with("HTTP 5") {
                let rest = message
                    .split_once(": ")
                    .map(|(_, m)| m)
                    .unwrap_or(&message);
                MarketError::new(MarketErrorCode::Unavailable, clean_market_text(rest))
            } else {
                MarketError::invalid(clean_market_text(&message))
            }
        }
        CoreError::Io(err) => MarketError::invalid(err.to_string()),
        CoreError::Parse(err) => MarketError::invalid(err.to_string()),
        CoreError::Unsupported(message) => MarketError::invalid(message),
    }
}

/// Single bounded streaming body reader used for every market response (success and error).
async fn read_body_limited(
    response: &mut Response,
    max_bytes: usize,
) -> Result<(Vec<u8>, String), MarketError> {
    if response
        .content_length()
        .is_some_and(|len| len > max_bytes as u64)
    {
        return Err(MarketError::too_large("内容体积超出限制"));
    }
    let mut bytes = Vec::new();
    let mut digest = Sha256::new();
    while let Some(chunk) = tokio::time::timeout(REQUEST_TIMEOUT, response.chunk())
        .await
        .map_err(|_| MarketError::offline("下载超时，请重试"))?
        .map_err(|_| MarketError::offline("网络连接中断，请重试"))?
    {
        if bytes.len().saturating_add(chunk.len()) > max_bytes {
            return Err(MarketError::too_large("内容体积超出限制"));
        }
        digest.update(&chunk);
        bytes.extend_from_slice(&chunk);
    }
    Ok((bytes, format!("{:x}", digest.finalize())))
}

async fn parse_error_response(mut response: Response) -> MarketError {
    let status = response.status();
    let retry_after_secs = response
        .headers()
        .get(reqwest::header::RETRY_AFTER)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.trim().parse::<u32>().ok());
    let parsed = read_body_limited(&mut response, MAX_ERROR_RESPONSE_BYTES)
        .await
        .ok()
        .and_then(|(bytes, _)| serde_json::from_slice::<Value>(&bytes).ok());
    let server_code = parsed
        .as_ref()
        .and_then(|v| v.get("code"))
        .and_then(Value::as_str);
    let server_message = parsed
        .as_ref()
        .and_then(|v| v.get("error"))
        .and_then(Value::as_str)
        .map(clean_market_text)
        .filter(|s| !s.is_empty());

    let code = match server_code {
        Some("unauthorized") => MarketErrorCode::Unauthorized,
        Some("forbidden") => MarketErrorCode::Forbidden,
        Some("not_found") => MarketErrorCode::NotFound,
        Some("invalid") => MarketErrorCode::Invalid,
        Some("text_rejected") => MarketErrorCode::TextRejected,
        Some("too_large") => MarketErrorCode::TooLarge,
        Some("limit_reached") => MarketErrorCode::LimitReached,
        Some("rate_limited") => MarketErrorCode::RateLimited,
        Some("unavailable") => MarketErrorCode::Unavailable,
        Some("not_downloaded") => MarketErrorCode::NotDownloaded,
        Some("own_item") => MarketErrorCode::OwnItem,
        _ => match status {
            StatusCode::UNAUTHORIZED => MarketErrorCode::Unauthorized,
            StatusCode::FORBIDDEN => MarketErrorCode::Forbidden,
            StatusCode::NOT_FOUND => MarketErrorCode::NotFound,
            StatusCode::BAD_REQUEST => MarketErrorCode::Invalid,
            StatusCode::UNPROCESSABLE_ENTITY => MarketErrorCode::TextRejected,
            StatusCode::PAYLOAD_TOO_LARGE => MarketErrorCode::TooLarge,
            StatusCode::CONFLICT => MarketErrorCode::LimitReached,
            StatusCode::TOO_MANY_REQUESTS => MarketErrorCode::RateLimited,
            status if status.is_server_error() => MarketErrorCode::Unavailable,
            _ => MarketErrorCode::Invalid,
        },
    };
    let message = server_message.unwrap_or_else(|| match code {
        MarketErrorCode::Unauthorized => "请先登录 KeyTao 账号".into(),
        MarketErrorCode::Forbidden => "没有权限执行此操作".into(),
        MarketErrorCode::NotFound => "未找到该市场内容".into(),
        MarketErrorCode::Invalid => "请求内容无效".into(),
        MarketErrorCode::TextRejected => "内容未通过审核检查".into(),
        MarketErrorCode::TooLarge => "内容体积超出限制".into(),
        MarketErrorCode::LimitReached => "已达到数量上限".into(),
        MarketErrorCode::RateLimited => "操作过于频繁，请稍后再试".into(),
        MarketErrorCode::Unavailable => "市场服务暂时不可用，请稍后再试".into(),
        MarketErrorCode::Offline => "网络不可用，请检查网络连接".into(),
        MarketErrorCode::NeedsAppUpdate => "需要更新 App".into(),
        MarketErrorCode::NotDownloaded => "下载后才能喜欢".into(),
        MarketErrorCode::OwnItem => "不能喜欢自己分享的内容".into(),
    });
    MarketError {
        code,
        message,
        retry_after_secs,
    }
}

async fn send_public(
    core: &Core,
    api_base: &str,
    method: Method,
    path: &str,
    body: Option<&Value>,
) -> Result<Response, MarketError> {
    let client = build_client(core).map_err(MarketError::invalid)?;
    let mut request = client
        .request(method, format!("{api_base}{path}"))
        .header("X-KeyTao-Client-Version", env!("CARGO_PKG_VERSION"))
        .timeout(REQUEST_TIMEOUT);
    if let Some(body) = body {
        request = request.json(body);
    }
    request
        .send()
        .await
        .map_err(|_| MarketError::offline("网络不可用，请检查网络连接"))
}

async fn send_authenticated(
    core: &Core,
    api_base: &str,
    method: Method,
    path: &str,
    body: Option<&Value>,
) -> Result<Response, MarketError> {
    ApiClient::new(core, api_base)
        .send_raw(method, path, body)
        .await
        .map_err(map_core_error)
}

async fn read_bounded_bytes(
    mut response: Response,
    max_bytes: usize,
) -> Result<(Vec<u8>, String), MarketError> {
    if !response.status().is_success() {
        return Err(parse_error_response(response).await);
    }
    read_body_limited(&mut response, max_bytes).await
}

async fn read_json_value(response: Response) -> Result<Value, MarketError> {
    let (bytes, _) = read_bounded_bytes(response, MAX_JSON_RESPONSE_BYTES).await?;
    serde_json::from_slice(&bytes).map_err(|_| MarketError::invalid("解析市场响应失败"))
}

pub async fn list(
    core: &Core,
    kind: MarketKind,
    query: Option<&str>,
    cursor: Option<&str>,
    sort: MarketSort,
) -> Result<MarketListPage, MarketError> {
    list_at(core, API_BASE, kind, query, cursor, sort).await
}

async fn list_at(
    core: &Core,
    api_base: &str,
    kind: MarketKind,
    query: Option<&str>,
    cursor: Option<&str>,
    sort: MarketSort,
) -> Result<MarketListPage, MarketError> {
    let q = query.map(str::trim).unwrap_or("");
    if q.chars().count() > 64 {
        return Err(MarketError::invalid("搜索关键词不能超过 64 个字符"));
    }
    let c = cursor.map(str::trim).unwrap_or("");
    let path = format!(
        "/api/market/items?kind={}&q={}&cursor={}&limit={}&sort={}",
        kind.as_str(),
        percent_encode(q),
        percent_encode(c),
        DEFAULT_LIST_LIMIT,
        sort.as_str(),
    );
    let response = send_public(core, api_base, Method::GET, &path, None).await?;
    let value = read_json_value(response).await?;
    let stats_supported = value
        .get("items")
        .and_then(Value::as_array)
        .is_none_or(|arr| {
            arr.is_empty()
                || arr
                    .iter()
                    .any(|it| it.get("downloadCount").is_some() || it.get("likeCount").is_some())
        });
    let mut page: MarketListPage =
        serde_json::from_value(value).map_err(|_| MarketError::invalid("解析市场列表失败"))?;
    page.stats_supported = stats_supported;
    page.items = page.items.into_iter().map(clean_market_item).collect();
    let blocked: HashSet<String> = blocked_authors(core).into_iter().collect();
    if !blocked.is_empty() {
        page.items
            .retain(|item| !blocked.contains(&item.author.id));
    }
    Ok(page)
}

pub async fn record_download(core: &Core, id: &str) -> Result<MarketItemStats, MarketError> {
    record_download_at(core, API_BASE, id).await
}

async fn record_download_at(
    core: &Core,
    api_base: &str,
    id: &str,
) -> Result<MarketItemStats, MarketError> {
    let encoded_id = validate_item_id(id)?;
    let path = format!("/api/market/items/{encoded_id}/download");
    let response = if core.state().authenticated_account_id().is_some() {
        send_authenticated(core, api_base, Method::POST, &path, None).await?
    } else {
        send_public(core, api_base, Method::POST, &path, None).await?
    };
    let value = read_json_value(response).await?;
    serde_json::from_value(value).map_err(|_| MarketError::invalid("解析下载统计响应失败"))
}

pub async fn set_like(
    core: &Core,
    id: &str,
    liked: bool,
    report_download_first: bool,
) -> Result<MarketItemStats, MarketError> {
    set_like_at(core, API_BASE, id, liked, report_download_first).await
}

async fn set_like_at(
    core: &Core,
    api_base: &str,
    id: &str,
    liked: bool,
    report_download_first: bool,
) -> Result<MarketItemStats, MarketError> {
    let encoded_id = validate_item_id(id)?;
    if core.state().authenticated_account_id().is_none() {
        return Err(MarketError::new(
            MarketErrorCode::Unauthorized,
            "请先登录 KeyTao 账号",
        ));
    }
    let download_path = format!("/api/market/items/{encoded_id}/download");
    let like_path = format!("/api/market/items/{encoded_id}/like");
    let payload = json!({ "liked": liked });

    if report_download_first {
        let dl_resp =
            send_authenticated(core, api_base, Method::POST, &download_path, None).await?;
        let _ = read_json_value(dl_resp).await?;
    }

    let response =
        send_authenticated(core, api_base, Method::PUT, &like_path, Some(&payload)).await?;
    if !response.status().is_success() {
        let err = parse_error_response(response).await;
        if err.code == MarketErrorCode::NotDownloaded
            && !report_download_first
            && is_item_recorded_installed(core, id)
        {
            let dl_resp =
                send_authenticated(core, api_base, Method::POST, &download_path, None).await?;
            let _ = read_json_value(dl_resp).await?;
            let retry_resp =
                send_authenticated(core, api_base, Method::PUT, &like_path, Some(&payload))
                    .await?;
            let value = read_json_value(retry_resp).await?;
            return serde_json::from_value(value)
                .map_err(|_| MarketError::invalid("解析喜欢状态响应失败"));
        }
        return Err(err);
    }
    let value = read_json_value(response).await?;
    serde_json::from_value(value).map_err(|_| MarketError::invalid("解析喜欢状态响应失败"))
}

pub async fn marks(core: &Core) -> Result<Vec<MarketMark>, MarketError> {
    marks_at(core, API_BASE).await
}

async fn marks_at(core: &Core, api_base: &str) -> Result<Vec<MarketMark>, MarketError> {
    let response = send_authenticated(core, api_base, Method::GET, "/api/market/marks", None).await?;
    let value = read_json_value(response).await?;
    let envelope: MarksEnvelope =
        serde_json::from_value(value).map_err(|_| MarketError::invalid("解析市场标记列表失败"))?;
    Ok(envelope
        .items
        .into_iter()
        .filter(|m| !m.id.trim().is_empty())
        .collect())
}

pub async fn get_item(core: &Core, id: &str) -> Result<MarketItem, MarketError> {
    get_item_at(core, API_BASE, id).await
}

async fn get_item_at(core: &Core, api_base: &str, id: &str) -> Result<MarketItem, MarketError> {
    let encoded_id = validate_item_id(id)?;
    let path = format!("/api/market/items/{encoded_id}");
    let response = if core.state().authenticated_account_id().is_some() {
        match send_authenticated(core, api_base, Method::GET, &path, None).await {
            Ok(resp) if resp.status() != StatusCode::UNAUTHORIZED => resp,
            _ => send_public(core, api_base, Method::GET, &path, None).await?,
        }
    } else {
        send_public(core, api_base, Method::GET, &path, None).await?
    };
    let value = read_json_value(response).await?;
    let item_val = value.get("item").cloned().unwrap_or(value);
    let item: MarketItem =
        serde_json::from_value(item_val).map_err(|_| MarketError::invalid("解析市场条目失败"))?;
    Ok(clean_market_item(item))
}

pub async fn mine(core: &Core) -> Result<MarketMineResult, MarketError> {
    mine_at(core, API_BASE).await
}

async fn mine_at(core: &Core, api_base: &str) -> Result<MarketMineResult, MarketError> {
    let response = send_authenticated(core, api_base, Method::GET, "/api/market/mine", None).await?;
    let value = read_json_value(response).await?;
    let mut result: MarketMineResult =
        serde_json::from_value(value).map_err(|_| MarketError::invalid("解析我的分享列表失败"))?;
    result.items = result.items.into_iter().map(clean_market_item).collect();
    Ok(result)
}

pub async fn report(
    core: &Core,
    id: &str,
    reason: MarketReportReason,
    detail: Option<&str>,
) -> Result<(), MarketError> {
    report_at(core, API_BASE, id, reason, detail).await
}

async fn report_at(
    core: &Core,
    api_base: &str,
    id: &str,
    reason: MarketReportReason,
    detail: Option<&str>,
) -> Result<(), MarketError> {
    let encoded_id = validate_item_id(id)?;
    let mut payload = json!({ "reason": reason });
    if let Some(detail) = detail.map(clean_market_text).filter(|s| !s.is_empty()) {
        if detail.chars().count() > 200 {
            return Err(MarketError::invalid("举报说明不能超过 200 个字符"));
        }
        payload["detail"] = Value::String(detail);
    }
    let path = format!("/api/market/items/{encoded_id}/report");
    let response = send_public(core, api_base, Method::POST, &path, Some(&payload)).await?;
    if !response.status().is_success() {
        return Err(parse_error_response(response).await);
    }
    Ok(())
}

pub async fn update(
    core: &Core,
    id: &str,
    name: Option<&str>,
    description: Option<&str>,
) -> Result<MarketItem, MarketError> {
    update_at(core, API_BASE, id, name, description).await
}

async fn update_at(
    core: &Core,
    api_base: &str,
    id: &str,
    name: Option<&str>,
    description: Option<&str>,
) -> Result<MarketItem, MarketError> {
    let encoded_id = validate_item_id(id)?;
    let mut body = serde_json::Map::new();
    if let Some(name) = name {
        let cleaned = clean_market_text(name);
        if cleaned.is_empty() || cleaned.chars().count() > 64 {
            return Err(MarketError::invalid("名称长度需为 1–64 个字符"));
        }
        body.insert("name".into(), Value::String(cleaned));
    }
    if let Some(description) = description {
        let cleaned = clean_market_text(description);
        if cleaned.chars().count() > 200 {
            return Err(MarketError::invalid("简介不能超过 200 个字符"));
        }
        body.insert("description".into(), Value::String(cleaned));
    }
    if body.is_empty() {
        return Err(MarketError::invalid("请提供要修改的名称或简介"));
    }
    let path = format!("/api/market/items/{encoded_id}");
    let response =
        send_authenticated(core, api_base, Method::PATCH, &path, Some(&Value::Object(body)))
            .await?;
    let value = read_json_value(response).await?;
    let item_val = value.get("item").cloned().unwrap_or(value);
    let item: MarketItem =
        serde_json::from_value(item_val).map_err(|_| MarketError::invalid("解析更新响应失败"))?;
    Ok(clean_market_item(item))
}

pub async fn withdraw(core: &Core, id: &str) -> Result<(), MarketError> {
    withdraw_at(core, API_BASE, id).await
}

async fn withdraw_at(core: &Core, api_base: &str, id: &str) -> Result<(), MarketError> {
    let encoded_id = validate_item_id(id)?;
    let path = format!("/api/market/items/{encoded_id}");
    let response = send_authenticated(core, api_base, Method::DELETE, &path, None).await?;
    if !response.status().is_success() {
        return Err(parse_error_response(response).await);
    }
    Ok(())
}

// --- Local state (installed items + blocked authors) ---

fn load_state_lossy(data_dir: &Path) -> MarketLocalState {
    let path = data_dir.join(MARKET_STATE_FILE);
    match fs::read(&path) {
        Ok(bytes) => match serde_json::from_slice(&bytes) {
            Ok(state) => state,
            Err(error) => {
                tracing::warn!(%error, path = %path.display(), "Damaged market state file treated as empty");
                MarketLocalState::default()
            }
        },
        Err(err) if err.kind() == ErrorKind::NotFound => MarketLocalState::default(),
        Err(error) => {
            tracing::warn!(%error, path = %path.display(), "Unreadable market state file treated as empty");
            MarketLocalState::default()
        }
    }
}

fn save_state_atomic(data_dir: &Path, state: &MarketLocalState) -> Result<(), MarketError> {
    fs::create_dir_all(data_dir).map_err(|e| MarketError::invalid(e.to_string()))?;
    let mut temp = tempfile::Builder::new()
        .prefix(".market-state-")
        .suffix(".tmp")
        .tempfile_in(data_dir)
        .map_err(|e| MarketError::invalid(e.to_string()))?;
    serde_json::to_writer_pretty(temp.as_file_mut(), state)
        .map_err(|e| MarketError::invalid(e.to_string()))?;
    temp.as_file()
        .sync_all()
        .map_err(|e| MarketError::invalid(e.to_string()))?;
    temp.persist(data_dir.join(MARKET_STATE_FILE))
        .map_err(|e| MarketError::invalid(e.error.to_string()))?;
    Ok(())
}

fn update_local_state(
    core: &Core,
    mutate: impl FnOnce(&mut MarketLocalState),
) -> Result<(), MarketError> {
    let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut state = load_state_lossy(&core.env().data_dir);
    mutate(&mut state);
    save_state_atomic(&core.env().data_dir, &state)
}

pub fn blocked_authors(core: &Core) -> Vec<String> {
    let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    load_state_lossy(&core.env().data_dir)
        .blocked_authors
        .into_iter()
        .collect()
}

fn is_item_recorded_installed(core: &Core, id: &str) -> bool {
    let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    load_state_lossy(&core.env().data_dir)
        .installed
        .contains_key(id)
}

pub fn block_author(core: &Core, author_id: &str) -> Result<(), MarketError> {
    let trimmed = author_id.trim();
    if trimmed.is_empty() {
        return Err(MarketError::invalid("无效的作者 ID"));
    }
    update_local_state(core, |state| {
        state.blocked_authors.insert(trimmed.to_owned());
    })
}

pub fn unblock_author(core: &Core, author_id: &str) -> Result<(), MarketError> {
    let trimmed = author_id.trim();
    update_local_state(core, |state| {
        state.blocked_authors.remove(trimmed);
    })
}

pub fn installed_items(
    core: &Core,
    host: &impl ImeHost,
) -> Result<BTreeMap<String, InstalledMarketItem>, MarketError> {
    let paths = StorePaths::from_host(host)?;
    installed_items_in(core, &paths)
}

fn installed_items_in(
    core: &Core,
    paths: &StorePaths,
) -> Result<BTreeMap<String, InstalledMarketItem>, MarketError> {
    let raw = {
        let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        load_state_lossy(&core.env().data_dir).installed
    };
    if raw.is_empty() {
        return Ok(raw);
    }
    let need_themes = raw.values().any(|entry| entry.kind == MarketKind::Theme);
    let need_keyboards = raw.values().any(|entry| entry.kind == MarketKind::Keyboard);
    let existing_themes: Option<HashSet<String>> = if need_themes {
        Some(
            theme_store::list_themes(&paths.theme_path)
                .map_err(MarketError::invalid)?
                .into_iter()
                .map(|theme| theme.id)
                .collect(),
        )
    } else {
        None
    };
    let existing_keyboards: Option<HashSet<String>> = if need_keyboards {
        Some(
            keyboard_store::list_keyboards(&paths.keyboard_path)
                .map_err(MarketError::invalid)?
                .into_iter()
                .map(|kb| kb.id)
                .collect(),
        )
    } else {
        None
    };
    Ok(raw
        .into_iter()
        .filter(|(_, entry)| match entry.kind {
            MarketKind::Theme => existing_themes
                .as_ref()
                .is_some_and(|ids| ids.contains(&entry.local_id)),
            MarketKind::Keyboard => existing_keyboards
                .as_ref()
                .is_some_and(|ids| ids.contains(&entry.local_id)),
        })
        .collect())
}

fn find_live_installed_item(
    core: &Core,
    paths: &StorePaths,
    item_id: &str,
    kind: MarketKind,
    expected_hash: &str,
) -> Result<Option<(String, String)>, MarketError> {
    let entry = {
        let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        load_state_lossy(&core.env().data_dir)
            .installed
            .remove(item_id)
    };
    let Some(entry) = entry else {
        return Ok(None);
    };
    if entry.kind != kind || entry.content_hash != expected_hash {
        return Ok(None);
    }
    match kind {
        MarketKind::Theme => {
            let found = theme_store::list_themes(&paths.theme_path)
                .map_err(MarketError::invalid)?
                .into_iter()
                .find(|theme| theme.id == entry.local_id);
            Ok(found.map(|theme| (theme.id, theme.name)))
        }
        MarketKind::Keyboard => {
            let found = keyboard_store::list_keyboards(&paths.keyboard_path)
                .map_err(MarketError::invalid)?
                .into_iter()
                .find(|kb| kb.id == entry.local_id);
            Ok(found.map(|kb| (kb.id, kb.name)))
        }
    }
}

// --- Whole-JSON own-picture removal (themes and keyboards, known and unknown fields) ---

fn get_nested<'a>(root: &'a Value, path: &[&str]) -> Option<&'a Value> {
    let mut current = root;
    for key in path {
        current = current.get(*key)?;
    }
    Some(current)
}

fn set_nested(root: &mut Value, path: &[&str], value: Value) {
    let mut current = root;
    for key in path {
        if !current.is_object() {
            *current = json!({});
        }
        current = &mut current[*key];
    }
    *current = value;
}

fn remove_nested_pruning(root: &mut Value, path: &[&str]) {
    let Some((first, rest)) = path.split_first() else {
        return;
    };
    let Some(object) = root.as_object_mut() else {
        return;
    };
    if rest.is_empty() {
        object.remove(*first);
    } else if let Some(child) = object.get_mut(*first) {
        remove_nested_pruning(child, rest);
        if child.as_object().is_some_and(serde_json::Map::is_empty) {
            object.remove(*first);
        }
    }
}

fn is_bundled_picture(value: Option<&Value>) -> bool {
    value
        .and_then(Value::as_str)
        .is_some_and(theme_library::is_bundled_background)
}

fn is_empty_picture_override(value: Option<&Value>) -> bool {
    value.and_then(Value::as_str) == Some("")
}

fn is_own_picture_id(id: &str) -> bool {
    (id.strip_prefix("custom-")
        .is_some_and(|hex| hex.len() == 64 && hex.bytes().all(|b| b.is_ascii_hexdigit()))
        || matches!(id, "ink-mist" | "tidal-blue" | "dune-light"))
        && !theme_library::is_bundled_background(id)
}

fn is_non_bundled_background_image(value: &Value) -> bool {
    match value {
        Value::String(s) => !s.is_empty() && !theme_library::is_bundled_background(s),
        _ => true,
    }
}

/// Walk the entire JSON value and remove every own picture ID (`custom-<64 hex>`,
/// excluding the bundled recipe IDs), across both known and unknown fields.
/// When `strip_unknown_bg_fields` is true (themes), any unknown non-bundled
/// `backgroundImage` value is also removed so unknown IDs count as no picture.
fn walk_strip_own_pictures(value: &mut Value, strip_unknown_bg_fields: bool) -> bool {
    match value {
        Value::Object(map) => {
            let mut removed = false;
            let keys: Vec<String> = map.keys().cloned().collect();
            for key in keys {
                let remove_entry = match map.get(&key) {
                    Some(Value::String(s)) if is_own_picture_id(s) => true,
                    Some(v)
                        if strip_unknown_bg_fields
                            && key == "backgroundImage"
                            && is_non_bundled_background_image(v) =>
                    {
                        true
                    }
                    _ => false,
                };
                if remove_entry {
                    map.remove(&key);
                    removed = true;
                    continue;
                }
                if let Some(child) = map.get_mut(&key) {
                    let was_non_empty_object =
                        child.as_object().is_some_and(|o| !o.is_empty());
                    if walk_strip_own_pictures(child, strip_unknown_bg_fields) {
                        removed = true;
                        if was_non_empty_object
                            && child.as_object().is_some_and(serde_json::Map::is_empty)
                        {
                            map.remove(&key);
                        }
                    }
                }
            }
            removed
        }
        Value::Array(items) => {
            let mut removed = false;
            let mut index = 0;
            while index < items.len() {
                if items[index].as_str().is_some_and(is_own_picture_id) {
                    items.remove(index);
                    removed = true;
                    continue;
                }
                if walk_strip_own_pictures(&mut items[index], strip_unknown_bg_fields) {
                    removed = true;
                }
                index += 1;
            }
            removed
        }
        _ => false,
    }
}

/// Strip own pictures across the entire JSON for both themes and keyboards.
/// For themes, preserves root bundled pictures with variant `""` overrides and
/// cleans up orphaned `""` overrides when a theme slot loses its picture.
fn strip_own_pictures_from_document(value: &mut Value, kind: MarketKind) -> bool {
    if kind == MarketKind::Keyboard {
        return walk_strip_own_pictures(value, false);
    }

    // Track known theme slots before the whole-JSON walk so variant overrides
    // over a bundled root picture turn into `""` instead of inheriting root's picture,
    // and orphaned `""` overrides are cleaned up when root has no bundled picture.
    let slots: [&[&str]; 2] = [
        &["pc", "panel", "backgroundImage"],
        &["mobile", "keyboard", "backgroundImage"],
    ];
    let mut slot_had_removed = [false; 2];
    let mut variant_needs_empty_override = Vec::new();
    for (idx, slot) in slots.iter().enumerate() {
        let root_has_bundled = is_bundled_picture(get_nested(value, slot));
        if get_nested(value, slot).is_some_and(is_non_bundled_background_image) {
            slot_had_removed[idx] = true;
        }
        for layer in ["light", "dark"] {
            let layer_path = [layer, slot[0], slot[1], slot[2]];
            if get_nested(value, &layer_path).is_some_and(is_non_bundled_background_image) {
                slot_had_removed[idx] = true;
                if root_has_bundled {
                    variant_needs_empty_override.push(layer_path);
                }
            }
        }
    }

    let removed = walk_strip_own_pictures(value, true);

    for layer_path in variant_needs_empty_override {
        set_nested(value, &layer_path, Value::String(String::new()));
    }
    for (idx, slot) in slots.iter().enumerate() {
        if slot_had_removed[idx] && !is_bundled_picture(get_nested(value, slot)) {
            if is_empty_picture_override(get_nested(value, slot)) {
                remove_nested_pruning(value, slot);
            }
            for layer in ["light", "dark"] {
                let layer_path = [layer, slot[0], slot[1], slot[2]];
                if is_empty_picture_override(get_nested(value, &layer_path)) {
                    remove_nested_pruning(value, &layer_path);
                }
            }
        }
    }
    removed
}

fn theme_uses_bundled_background(value: &Value) -> bool {
    for slot in [
        &["pc", "panel", "backgroundImage"][..],
        &["mobile", "keyboard", "backgroundImage"][..],
    ] {
        if is_bundled_picture(get_nested(value, slot)) {
            return true;
        }
        for layer in ["light", "dark"] {
            let layer_path = [layer, slot[0], slot[1], slot[2]];
            if is_bundled_picture(get_nested(value, &layer_path)) {
                return true;
            }
        }
    }
    false
}

// --- Market-door validation (Contract Change 2 parity) ---

fn json_container_depth(value: &Value) -> usize {
    match value {
        Value::Object(map) => 1 + map.values().map(json_container_depth).max().unwrap_or(0),
        Value::Array(items) => 1 + items.iter().map(json_container_depth).max().unwrap_or(0),
        _ => 0,
    }
}

fn is_windows_reserved_segment(segment: &str) -> bool {
    matches!(
        segment.to_ascii_lowercase().as_str(),
        "con"
            | "prn"
            | "aux"
            | "nul"
            | "com1"
            | "com2"
            | "com3"
            | "com4"
            | "com5"
            | "com6"
            | "com7"
            | "com8"
            | "com9"
            | "lpt1"
            | "lpt2"
            | "lpt3"
            | "lpt4"
            | "lpt5"
            | "lpt6"
            | "lpt7"
            | "lpt8"
            | "lpt9"
    )
}

fn validate_market_meta_id(kind: MarketKind, id: &str) -> Result<(), MarketError> {
    let (min_len, allow_upper) = match kind {
        MarketKind::Theme => (3usize, false),
        MarketKind::Keyboard => (1usize, true),
    };
    if id.len() < min_len || id.len() > 64 || !id.is_ascii() {
        return Err(MarketError::invalid("meta.id 长度或格式无效"));
    }
    if kind == MarketKind::Theme {
        let first = id.as_bytes()[0];
        if !(first.is_ascii_lowercase() || first.is_ascii_digit()) {
            return Err(MarketError::invalid("主题 meta.id 必须以小写字母或数字开头"));
        }
    }
    for segment in id.split('.') {
        if segment.is_empty() || is_windows_reserved_segment(segment) {
            return Err(MarketError::invalid("meta.id 格式无效或包含保留名称"));
        }
        let valid_chars = segment.bytes().all(|b| {
            b.is_ascii_lowercase()
                || b.is_ascii_digit()
                || (allow_upper && b.is_ascii_uppercase())
                || matches!(b, b'_' | b'-')
        });
        if !valid_chars {
            return Err(MarketError::invalid("meta.id 包含不支持的字符"));
        }
    }
    Ok(())
}

fn validate_and_count_key_rows(
    value: &Value,
    require_non_empty: bool,
    total_rows: &mut usize,
    total_keys: &mut usize,
) -> Result<(), MarketError> {
    let rows = value
        .as_array()
        .ok_or_else(|| MarketError::invalid("键盘按键行必须是数组"))?;
    if require_non_empty && rows.is_empty() {
        return Err(MarketError::invalid("键盘配置缺少有效的按键行（rows）"));
    }
    for row in rows {
        *total_rows = total_rows.saturating_add(1);
        if *total_rows > MAX_MARKET_KEYBOARD_ROWS {
            return Err(MarketError::invalid("键盘按键总行数超过 200 行上限"));
        }
        let keys = row
            .as_array()
            .filter(|keys| !keys.is_empty())
            .ok_or_else(|| MarketError::invalid("键盘按键行必须是非空数组"))?;
        for key in keys {
            let obj = key
                .as_object()
                .ok_or_else(|| MarketError::invalid("键盘按键必须是 JSON 对象"))?;
            if !obj.get("label").is_some_and(Value::is_string) {
                return Err(MarketError::invalid("键盘按键缺少字符串 label 字段"));
            }
            *total_keys = total_keys.saturating_add(1);
            if *total_keys > MAX_MARKET_KEYBOARD_KEYS {
                return Err(MarketError::invalid("键盘按键总数超过 2000 上限"));
            }
        }
    }
    Ok(())
}

fn validate_keyboard_rows_and_layers(
    object: &serde_json::Map<String, Value>,
    require_rows: bool,
    allow_null_layer_deletions: bool,
    total_rows: &mut usize,
    total_keys: &mut usize,
) -> Result<(), MarketError> {
    match object.get("rows").filter(|v| !v.is_null()) {
        Some(rows) => validate_and_count_key_rows(rows, true, total_rows, total_keys)?,
        None if require_rows => {
            return Err(MarketError::invalid("键盘配置缺少 rows 字段"));
        }
        None => {}
    }
    for optional_field in [
        "asciiRows",
        "ascii_rows",
        "numberRows",
        "number_rows",
        "symbolRows",
        "symbol_rows",
    ] {
        if let Some(field_val) = object.get(optional_field).filter(|v| !v.is_null()) {
            validate_and_count_key_rows(field_val, false, total_rows, total_keys)?;
        }
    }
    if let Some(layers_val) = object.get("layers").filter(|v| !v.is_null()) {
        let layers = layers_val
            .as_object()
            .ok_or_else(|| MarketError::invalid("键盘 layers 必须是 JSON 对象"))?;
        for layer_val in layers.values() {
            let _ = allow_null_layer_deletions;
            if layer_val.is_null() {
                continue;
            }
            let layer_rows = layer_val
                .as_object()
                .and_then(|map| map.get("rows"))
                .unwrap_or(layer_val);
            validate_and_count_key_rows(layer_rows, false, total_rows, total_keys)?;
        }
    }
    Ok(())
}

fn validate_market_variant_name(raw: &Value, label: &str) -> Result<(), MarketError> {
    let text = raw
        .as_str()
        .ok_or_else(|| MarketError::invalid(format!("{label}必须是字符串")))?;
    let cleaned = clean_market_text(text);
    let len = cleaned.chars().count();
    if len == 0 || len > MAX_MARKET_VARIANT_NAME_CHARS {
        return Err(MarketError::invalid(format!(
            "{label}长度须为 1–{MAX_MARKET_VARIANT_NAME_CHARS} 个字符"
        )));
    }
    Ok(())
}

fn validate_market_variant_id(raw: &Value) -> Result<&str, MarketError> {
    let id = raw
        .as_str()
        .ok_or_else(|| MarketError::invalid("键盘变体缺少字符串 id"))?;
    if id.is_empty()
        || id.len() > MAX_MARKET_VARIANT_ID_LEN
        || id == keyboard_store::MAIN_VARIANT_ID
        || !id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-'))
    {
        return Err(MarketError::invalid("键盘变体 id 格式无效"));
    }
    Ok(id)
}

fn validate_market_document(kind: MarketKind, value: &Value) -> Result<(), MarketError> {
    let object = value
        .as_object()
        .ok_or_else(|| MarketError::invalid("内容根节点必须是 JSON 对象"))?;
    if json_container_depth(value) > MAX_MARKET_JSON_DEPTH {
        return Err(MarketError::invalid(match kind {
            MarketKind::Keyboard => "该键盘配置结构较新，需要更新版 KeyTao 才能读取",
            MarketKind::Theme => "JSON 嵌套层数超过 12 层上限",
        }));
    }
    validate_nfc_unique_keys(value).map_err(MarketError::invalid)?;

    match kind {
        MarketKind::Theme => {
            let version = object
                .get("version")
                .and_then(Value::as_u64)
                .ok_or_else(|| MarketError::invalid("主题内容缺少版本号"))?;
            if version > u64::from(THEME_SOURCE_VERSION) {
                return Err(MarketError::needs_app_update());
            }
            if version != u64::from(THEME_SOURCE_VERSION) {
                return Err(MarketError::invalid("不支持的主题格式版本"));
            }
        }
        MarketKind::Keyboard => {
            if let Some(version) = object.get("version").and_then(Value::as_u64) {
                if version > u64::from(KEYBOARD_SOURCE_VERSION) {
                    return Err(MarketError::needs_app_update());
                }
                if version == 0 {
                    return Err(MarketError::invalid("不支持的键盘格式版本"));
                }
            }
        }
    }

    let meta = object
        .get("meta")
        .and_then(Value::as_object)
        .ok_or_else(|| MarketError::invalid("内容缺少 meta 对象"))?;
    let meta_id = meta
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| MarketError::invalid("内容缺少字符串 meta.id"))?;
    validate_market_meta_id(kind, meta_id)?;

    if kind == MarketKind::Keyboard {
        keyboard_store::validate_keyboard_layout_value(value).map_err(MarketError::invalid)?;
        if let Some(vname) = meta.get("variantName").filter(|v| !v.is_null()) {
            validate_market_variant_name(vname, "主变体名称")?;
        }
        let mut total_rows = 0usize;
        let mut total_keys = 0usize;
        let require_rows = object
            .get("inheritsDefaultLayers")
            .and_then(Value::as_bool)
            != Some(true);
        validate_keyboard_rows_and_layers(
            object,
            require_rows,
            false,
            &mut total_rows,
            &mut total_keys,
        )?;

        if let Some(variants_val) = object.get("variants").filter(|v| !v.is_null()) {
            let variants = variants_val
                .as_array()
                .ok_or_else(|| MarketError::invalid("键盘 variants 必须是数组"))?;
            if variants.len() > MAX_MARKET_KEYBOARD_VARIANTS {
                return Err(MarketError::invalid("键盘变体数量超过 8 个上限"));
            }
            let mut seen_ids = HashSet::new();
            for variant in variants {
                let variant_obj = variant
                    .as_object()
                    .ok_or_else(|| MarketError::invalid("键盘变体必须是 JSON 对象"))?;
                let vid = validate_market_variant_id(
                    variant_obj
                        .get("id")
                        .ok_or_else(|| MarketError::invalid("键盘变体缺少 id"))?,
                )?;
                if !seen_ids.insert(vid) {
                    return Err(MarketError::invalid("键盘变体 id 重复"));
                }
                validate_market_variant_name(
                    variant_obj
                        .get("name")
                        .ok_or_else(|| MarketError::invalid("键盘变体缺少 name"))?,
                    "变体名称",
                )?;
                if let Some(rec) = variant_obj
                    .get("recommendedSchemas")
                    .filter(|v| !v.is_null())
                {
                    let schemas = rec
                        .as_array()
                        .ok_or_else(|| MarketError::invalid("变体 recommendedSchemas 必须是数组"))?;
                    if schemas.len() > 128 {
                        return Err(MarketError::invalid("变体推荐方案数量超出限制"));
                    }
                    for s in schemas {
                        let s = s
                            .as_str()
                            .map(str::trim)
                            .filter(|s| !s.is_empty() && s.len() <= 64)
                            .ok_or_else(|| MarketError::invalid("变体推荐方案 ID 无效"))?;
                        let _ = s;
                    }
                }
                if let Some(groups) = variant_obj.get("keyGroups").filter(|v| !v.is_null()) {
                    if !groups.is_object() {
                        return Err(MarketError::invalid("变体 keyGroups 必须是对象"));
                    }
                }
                keyboard_store::validate_keyboard_variant_against_main(value, variant)
                    .map_err(MarketError::invalid)?;
                validate_keyboard_rows_and_layers(
                    variant_obj,
                    false,
                    true,
                    &mut total_rows,
                    &mut total_keys,
                )?;
            }
        }
    }
    Ok(())
}

fn parse_and_validate_content(kind: MarketKind, content: &str) -> Result<Value, MarketError> {
    let value: Value =
        serde_json::from_str(content).map_err(|_| MarketError::invalid("内容不是有效的 JSON"))?;
    validate_market_document(kind, &value)?;
    Ok(value)
}

fn prepare_incoming_theme_json(
    content: &str,
    fallback_name: Option<&str>,
) -> Result<(String, bool), MarketError> {
    let mut value = parse_and_validate_content(MarketKind::Theme, content)?;
    strip_own_pictures_from_document(&mut value, MarketKind::Theme);
    clean_meta_texts(&mut value, fallback_name)?;
    let has_bundled = theme_uses_bundled_background(&value);
    let canonical = canonical_json(&value).map_err(MarketError::invalid)?;
    Ok((canonical, has_bundled))
}

fn prepare_incoming_keyboard_json(
    content: &str,
    fallback_name: Option<&str>,
) -> Result<String, MarketError> {
    let mut value = parse_and_validate_content(MarketKind::Keyboard, content)?;
    strip_own_pictures_from_document(&mut value, MarketKind::Keyboard);
    clean_meta_texts(&mut value, fallback_name)?;
    keyboard_store::canonical_keyboard_json(&value).map_err(MarketError::invalid)
}

// --- Content cache (by content hash, <= 16 MiB, oldest removed first) ---

fn cache_dir_for(core: &Core) -> PathBuf {
    core.env().cache_dir.join(MARKET_CACHE_DIR)
}

fn read_cached_content(cache_dir: &Path, expected_hash: &str, max_bytes: usize) -> Option<String> {
    let path = cache_dir.join(format!("{expected_hash}.json"));
    let meta = fs::symlink_metadata(&path).ok()?;
    if !meta.is_file() || meta.len() > max_bytes as u64 {
        let _ = fs::remove_file(&path);
        return None;
    }
    let bytes = fs::read(&path).ok()?;
    if bytes.len() > max_bytes {
        let _ = fs::remove_file(&path);
        return None;
    }
    let actual_hash = format!("{:x}", Sha256::digest(&bytes));
    if actual_hash != expected_hash {
        let _ = fs::remove_file(&path);
        return None;
    }
    let text = match String::from_utf8(bytes) {
        Ok(text) => text,
        Err(_) => {
            let _ = fs::remove_file(&path);
            return None;
        }
    };
    if let Ok(file) = fs::OpenOptions::new().write(true).open(&path) {
        let _ = file.set_modified(SystemTime::now());
    }
    Some(text)
}

fn write_cached_content(cache_dir: &Path, hash: &str, bytes: &[u8]) {
    if fs::create_dir_all(cache_dir).is_err() {
        return;
    }
    let Ok(mut temp) = tempfile::Builder::new()
        .prefix(".market-")
        .suffix(".tmp")
        .tempfile_in(cache_dir)
    else {
        return;
    };
    if temp.write_all(bytes).is_err() {
        return;
    }
    let target = cache_dir.join(format!("{hash}.json"));
    if temp.persist(&target).is_ok() {
        prune_cache_to(cache_dir, MAX_MARKET_CACHE_BYTES, Some(hash));
    }
}

fn prune_cache_to(cache_dir: &Path, max_bytes: u64, keep_hash: Option<&str>) {
    let Ok(entries) = fs::read_dir(cache_dir) else {
        return;
    };
    let mut files = Vec::new();
    let mut total: u64 = 0;
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let Some(name) = entry.file_name().into_string().ok() else {
            continue;
        };
        if name.starts_with('.') || !name.ends_with(".json") {
            continue;
        }
        let stem = name.trim_end_matches(".json").to_owned();
        let size = meta.len();
        let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
        total = total.saturating_add(size);
        files.push((modified, stem, path, size));
    }
    if total <= max_bytes {
        return;
    }
    files.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    for (_, stem, path, size) in files {
        if total <= max_bytes {
            break;
        }
        if keep_hash == Some(stem.as_str()) {
            continue;
        }
        if fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(size);
        }
    }
}

async fn fetch_verified_content(
    core: &Core,
    api_base: &str,
    item: &MarketItem,
) -> Result<(String, String, bool), MarketError> {
    let encoded_id = validate_item_id(&item.id)?;
    if !item.kind.is_supported_format_version(item.format_version) {
        return Err(MarketError::needs_app_update());
    }
    let expected_hash = normalize_sha256_hex(&item.content_hash)?;
    let max_bytes = item.kind.max_content_bytes();
    if item.content_bytes > max_bytes as u64 {
        return Err(MarketError::too_large("内容体积超出限制"));
    }

    let cache_dir = cache_dir_for(core);
    if let Some(cached) = read_cached_content(&cache_dir, &expected_hash, max_bytes) {
        parse_and_validate_content(item.kind, &cached)?;
        return Ok((cached, expected_hash, true));
    }

    let path = format!("/api/market/items/{encoded_id}/content");
    let response = if core.state().authenticated_account_id().is_some() {
        match send_authenticated(core, api_base, Method::GET, &path, None).await {
            Ok(resp) if resp.status() != StatusCode::UNAUTHORIZED => resp,
            Ok(resp) if item.status == Some(MarketItemStatus::Hidden) => resp,
            Err(err) if item.status == Some(MarketItemStatus::Hidden) => return Err(err),
            Err(err) if err.code == MarketErrorCode::Offline => return Err(err),
            _ => send_public(core, api_base, Method::GET, &path, None).await?,
        }
    } else {
        send_public(core, api_base, Method::GET, &path, None).await?
    };

    let (bytes, actual_hash) = read_bounded_bytes(response, max_bytes).await?;
    if actual_hash != expected_hash {
        return Err(MarketError::invalid("内容校验失败，哈希不匹配"));
    }
    let text = String::from_utf8(bytes)
        .map_err(|_| MarketError::invalid("内容不是有效的 UTF-8 文本"))?;
    parse_and_validate_content(item.kind, &text)?;
    write_cached_content(&cache_dir, &expected_hash, text.as_bytes());
    Ok((text, expected_hash, false))
}

// --- Share preview & share ---

fn prepare_share_content_in(
    paths: &StorePaths,
    kind: MarketKind,
    local_id: &str,
) -> Result<(String, String, bool), MarketError> {
    match kind {
        MarketKind::Theme => {
            let exported = theme_store::export_theme(&paths.theme_path, local_id)
                .map_err(MarketError::invalid)?;
            let mut value: Value = serde_json::from_str(&exported.json)
                .map_err(|e| MarketError::invalid(e.to_string()))?;
            let removed_own_pictures = strip_own_pictures_from_document(&mut value, kind);
            validate_market_document(kind, &value)?;
            let canonical = canonical_json(&value).map_err(MarketError::invalid)?;
            let source = parse_theme_source_json(&canonical).map_err(MarketError::invalid)?;
            let json = export_theme_source_json(&source).map_err(MarketError::invalid)?;
            if json.len() > kind.max_content_bytes() {
                return Err(MarketError::too_large("主题内容超过 64 KiB 上限"));
            }
            let name = clean_market_text(source.name());
            Ok((json, name, removed_own_pictures))
        }
        MarketKind::Keyboard => {
            let exported = keyboard_store::export_keyboard(&paths.keyboard_path, local_id)
                .map_err(MarketError::invalid)?;
            let mut value: Value = serde_json::from_str(&exported.json)
                .map_err(|e| MarketError::invalid(e.to_string()))?;
            let removed_own_pictures = strip_own_pictures_from_document(&mut value, kind);
            validate_market_document(kind, &value)?;
            let json =
                keyboard_store::canonical_keyboard_json(&value).map_err(MarketError::invalid)?;
            if json.len() > kind.max_content_bytes() {
                return Err(MarketError::too_large("键盘内容超过 256 KiB 上限"));
            }
            let name = clean_market_text(
                value
                    .pointer("/meta/name")
                    .and_then(Value::as_str)
                    .unwrap_or(local_id),
            );
            Ok((json, name, removed_own_pictures))
        }
    }
}

pub fn share_preview(
    host: &impl ImeHost,
    kind: MarketKind,
    local_id: &str,
) -> Result<MarketSharePreview, MarketError> {
    let paths = StorePaths::from_host(host)?;
    share_preview_in(&paths, kind, local_id)
}

fn share_preview_in(
    paths: &StorePaths,
    kind: MarketKind,
    local_id: &str,
) -> Result<MarketSharePreview, MarketError> {
    let (content, default_name, removed_own_pictures) =
        prepare_share_content_in(paths, kind, local_id)?;
    let content_bytes = content.len() as u64;
    match kind {
        MarketKind::Theme => {
            let light =
                resolve_theme_editor_preview(&content, false).map_err(MarketError::invalid)?;
            let dark =
                resolve_theme_editor_preview(&content, true).map_err(MarketError::invalid)?;
            Ok(MarketSharePreview {
                kind,
                local_id: local_id.to_owned(),
                default_name,
                removed_own_pictures,
                content_bytes,
                light_preview_json: Some(light),
                dark_preview_json: Some(dark),
                keyboard_preview: None,
            })
        }
        MarketKind::Keyboard => {
            let preview = keyboard_store::preview_keyboard_import(&paths.keyboard_path, &content)
                .map_err(MarketError::invalid)?;
            Ok(MarketSharePreview {
                kind,
                local_id: local_id.to_owned(),
                default_name,
                removed_own_pictures,
                content_bytes,
                light_preview_json: None,
                dark_preview_json: None,
                keyboard_preview: Some(preview),
            })
        }
    }
}

pub async fn share(
    core: &Core,
    host: &impl ImeHost,
    kind: MarketKind,
    local_id: &str,
    name: &str,
    description: &str,
) -> Result<MarketItem, MarketError> {
    let paths = StorePaths::from_host(host)?;
    share_at(core, API_BASE, &paths, kind, local_id, name, description).await
}

async fn share_at(
    core: &Core,
    api_base: &str,
    paths: &StorePaths,
    kind: MarketKind,
    local_id: &str,
    name: &str,
    description: &str,
) -> Result<MarketItem, MarketError> {
    let name = clean_market_text(name);
    if name.is_empty() || name.chars().count() > 64 {
        return Err(MarketError::invalid("名称长度需为 1–64 个字符"));
    }
    let description = clean_market_text(description);
    if description.chars().count() > 200 {
        return Err(MarketError::invalid("简介不能超过 200 个字符"));
    }
    let (content, _, _) = prepare_share_content_in(paths, kind, local_id)?;
    let body = json!({
        "kind": kind,
        "name": name,
        "description": description,
        "content": content,
    });
    let response =
        send_authenticated(core, api_base, Method::POST, "/api/market/items", Some(&body)).await?;
    let value = read_json_value(response).await?;
    let envelope: ItemEnvelope =
        serde_json::from_value(value).map_err(|_| MarketError::invalid("解析分享响应失败"))?;
    Ok(clean_market_item(envelope.item))
}

// --- Load (preview) & Install ---

pub async fn load(
    core: &Core,
    host: &impl ImeHost,
    item: &MarketItem,
) -> Result<MarketLoadedItem, MarketError> {
    let paths = StorePaths::from_host(host)?;
    load_at(core, API_BASE, &paths, item).await
}

async fn load_at(
    core: &Core,
    api_base: &str,
    paths: &StorePaths,
    item: &MarketItem,
) -> Result<MarketLoadedItem, MarketError> {
    validate_item_id(&item.id)?;
    let (content, content_hash, from_cache) = fetch_verified_content(core, api_base, item).await?;
    match item.kind {
        MarketKind::Theme => {
            let (sanitized, _) = prepare_incoming_theme_json(&content, Some(&item.name))?;
            let light =
                resolve_theme_editor_preview(&sanitized, false).map_err(MarketError::invalid)?;
            let dark =
                resolve_theme_editor_preview(&sanitized, true).map_err(MarketError::invalid)?;
            Ok(MarketLoadedItem::Theme(MarketLoadedTheme {
                light_preview_json: light,
                dark_preview_json: dark,
                content_hash,
                from_cache,
            }))
        }
        MarketKind::Keyboard => {
            let sanitized = prepare_incoming_keyboard_json(&content, Some(&item.name))?;
            let preview = keyboard_store::preview_keyboard_import(&paths.keyboard_path, &sanitized)
                .map_err(MarketError::invalid)?;
            Ok(MarketLoadedItem::Keyboard(MarketLoadedKeyboard {
                preview,
                content_hash,
                from_cache,
            }))
        }
    }
}

pub async fn install(
    core: &Core,
    host: &impl ImeHost,
    item: &MarketItem,
) -> Result<MarketInstallResult, MarketError> {
    let paths = StorePaths::from_host(host)?;
    install_at(core, API_BASE, &paths, item).await
}

async fn install_at(
    core: &Core,
    api_base: &str,
    paths: &StorePaths,
    item: &MarketItem,
) -> Result<MarketInstallResult, MarketError> {
    validate_item_id(&item.id)?;
    if !item.kind.is_supported_format_version(item.format_version) {
        return Err(MarketError::needs_app_update());
    }
    let expected_hash = normalize_sha256_hex(&item.content_hash)?;
    if item.content_bytes > item.kind.max_content_bytes() as u64 {
        return Err(MarketError::too_large("内容体积超出限制"));
    }

    let _install_guard = INSTALL_LOCK.lock().await;

    if let Some((local_id, local_name)) =
        find_live_installed_item(core, paths, &item.id, item.kind, &expected_hash)?
    {
        return Ok(MarketInstallResult {
            item_id: item.id.clone(),
            kind: item.kind,
            local_id,
            local_name: clean_market_text(&local_name),
            disposition: "alreadyInstalled".into(),
            content_hash: expected_hash,
            warnings: Vec::new(),
        });
    }

    let (content, content_hash, _) = fetch_verified_content(core, api_base, item).await?;
    let (local_id, local_name, disposition, warnings) = match item.kind {
        MarketKind::Theme => {
            let (sanitized, has_bundled) =
                prepare_incoming_theme_json(&content, Some(&item.name))?;
            if has_bundled {
                theme_library::install_theme_backgrounds(&paths.theme_path)
                    .map_err(MarketError::invalid)?;
            }
            let imported = theme_store::import_theme(&paths.theme_path, &sanitized, false)
                .map_err(MarketError::invalid)?;
            (
                imported.id,
                clean_market_text(&imported.name),
                imported.disposition,
                imported.warnings,
            )
        }
        MarketKind::Keyboard => {
            let sanitized = prepare_incoming_keyboard_json(&content, Some(&item.name))?;
            let imported = keyboard_store::import_keyboard(&paths.keyboard_path, &sanitized, false)
                .map_err(MarketError::invalid)?;
            (
                imported.id,
                clean_market_text(&imported.name),
                imported.disposition,
                imported.warnings,
            )
        }
    };
    let state_write = update_local_state(core, |state| {
        state.installed.insert(
            item.id.clone(),
            InstalledMarketItem {
                kind: item.kind,
                local_id: local_id.clone(),
                content_hash: content_hash.clone(),
            },
        );
    });
    if let Err(err) = state_write {
        if disposition != "alreadyInstalled" {
            match item.kind {
                MarketKind::Theme => {
                    let _ = theme_store::delete_theme(&paths.theme_path, &local_id);
                }
                MarketKind::Keyboard => {
                    let _ = keyboard_store::delete_keyboard(&paths.keyboard_path, &local_id);
                }
            }
        }
        return Err(err);
    }
    Ok(MarketInstallResult {
        item_id: item.id.clone(),
        kind: item.kind,
        local_id,
        local_name,
        disposition,
        content_hash,
        warnings,
    })
}

#[cfg(test)]
mod v304_compat_tests {
    use super::*;

    #[test]
    fn market_accepts_v304_inherits_default_layers_without_rows_and_refuses_broken() {
        let v304_qwerty = json!({
            "version": 2,
            "meta": {
                "id": "my.qwerty26",
                "name": "标准 26 键（旧版）",
                "author": "KeyTao"
            },
            "inheritsDefaultLayers": true,
            "numberRow": "auto"
        });
        validate_market_document(MarketKind::Keyboard, &v304_qwerty)
            .expect("v3.0.4 inheritsDefaultLayers keyboard without rows must be accepted in Market");

        let v304_calm = json!({
            "version": 2,
            "meta": {
                "id": "my.calm26",
                "name": "静简26布局"
            },
            "inheritsDefaultLayers": true,
            "numberRow": "hidden"
        });
        validate_market_document(MarketKind::Keyboard, &v304_calm)
            .expect("v3.0.4 legacy-calm26 keyboard without rows must be accepted in Market");

        for bad in [
            json!({}),
            json!({"note": "not a keyboard"}),
            json!({"version": 2, "meta": {"id": "my.norows", "name": "No Rows"}}),
            json!({"version": 2, "meta": {"id": "my.false", "name": "False"}, "inheritsDefaultLayers": false}),
            json!({"version": 2, "meta": {"id": "my.empty", "name": "Empty"}, "inheritsDefaultLayers": true, "rows": []}),
            json!({"version": 2, "meta": {"id": "my.empty_in", "name": "EmptyIn"}, "inheritsDefaultLayers": true, "rows": [[]]}),
        ] {
            assert!(
                validate_market_document(MarketKind::Keyboard, &bad).is_err(),
                "Market must refuse invalid keyboard: {bad}"
            );
        }
    }
}
