//! Online market client, bounded content cache, share sanitizer, installer, and local state.

use crate::{
    Core, CoreError,
    account::{API_BASE, ApiClient, account_id, same_account},
    cdn::DEFAULT_CDN_BASE_URL,
    events::CloudTransferProgress,
    http_client::{ClientProfile, cached_client},
    ime_host::ImeHost,
    keyboard_library,
    package_store::PackageStore,
    scheme::{build_client, build_client_with_redirects},
    scheme_info::{
        self, MAX_SCHEME_INFO_BYTES, MAX_SCHEME_PACKAGE_BYTES, MarketSchemeSummary,
        SCHEME_INFO_VERSION, SchemeInfo, validate_scheme_info_json,
    },
    theme_library,
};
use futures_util::StreamExt;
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
    io::{ErrorKind, Read as _, Write as _},
    path::{Path, PathBuf},
    sync::{LazyLock, Mutex},
    time::{Duration, SystemTime},
};

#[cfg(test)]
#[path = "market_tests.rs"]
mod market_tests;

#[path = "market_pictures.rs"]
mod market_pictures;

use market_pictures::{
    MAX_MARKET_THEME_PICTURES, PreparedPicture, collect_custom_picture_ids_in_value,
    fetch_verified_full_picture, fetch_verified_preview_picture, full_picture_cache_dir_for,
    is_custom_picture_id, prepare_picture_for_upload, preview_picture_cache_dir_for,
    rewrite_picture_ids_in_value, slot_background_rgb_for_id, validate_market_picture_url,
};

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
const TRANSFER_TIMEOUT: Duration = Duration::from_secs(120);
const MAX_SOURCE_CHARS: usize = 300;
const BUNDLED_SCHEME_KEY_PREFIX: &str = "local-bundled-";

static STATE_LOCK: Mutex<()> = Mutex::new(());
static INSTALL_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
static SHARE_CANCEL: LazyLock<tokio::sync::watch::Sender<u64>> =
    LazyLock::new(|| tokio::sync::watch::channel(0u64).0);

/// Requests cancellation of any in-flight share upload (scheme or theme with own pictures).
/// Checked before every upload step and immediately before publishing `POST /api/market/items`.
pub fn cancel_share() {
    SHARE_CANCEL.send_modify(|seq| *seq = seq.wrapping_add(1));
}

fn check_share_cancelled(cancel_gen: u64) -> Result<(), MarketError> {
    if *SHARE_CANCEL.borrow() != cancel_gen {
        return Err(MarketError::invalid("已停止分享"));
    }
    Ok(())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MarketKind {
    Theme,
    Scheme,
    Keyboard,
}

impl MarketKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Theme => "theme",
            Self::Scheme => "scheme",
            Self::Keyboard => "keyboard",
        }
    }

    pub const fn max_content_bytes(self) -> usize {
        match self {
            Self::Theme => MAX_THEME_SOURCE_BYTES,
            Self::Scheme => MAX_SCHEME_PACKAGE_BYTES,
            Self::Keyboard => MAX_KEYBOARD_CONTENT_BYTES,
        }
    }

    pub const fn is_supported_format_version(self, version: u32) -> bool {
        match self {
            Self::Theme => version == THEME_SOURCE_VERSION,
            Self::Scheme => version == SCHEME_INFO_VERSION,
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
    PictureMissing,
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

fn deserialize_string_or_null<'de, D>(deserializer: D) -> Result<String, D::Error>
where
    D: serde::Deserializer<'de>,
{
    Ok(Option::<String>::deserialize(deserializer)?.unwrap_or_default())
}

fn deserialize_optional_status<'de, D>(
    deserializer: D,
) -> Result<Option<MarketItemStatus>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let value = Option::<Value>::deserialize(deserializer)?;
    Ok(match value {
        Some(Value::String(s)) => match s.as_str() {
            "PUBLISHED" => Some(MarketItemStatus::Published),
            "HIDDEN" => Some(MarketItemStatus::Hidden),
            _ => None,
        },
        _ => None,
    })
}

fn parse_market_picture_value(entry: Value) -> MarketPicture {
    let malformed = MarketPicture {
        id: String::new(),
        url: None,
        preview_url: None,
        bytes: 0,
        width: 0,
        height: 0,
    };
    let Some(obj) = entry.as_object() else {
        return malformed;
    };
    let Some(id) = obj.get("id").and_then(Value::as_str) else {
        return malformed;
    };
    let opt_str = |key: &str| -> Result<Option<String>, ()> {
        match obj.get(key) {
            None | Some(Value::Null) => Ok(None),
            Some(Value::String(s)) => Ok(Some(s.clone())),
            Some(_) => Err(()),
        }
    };
    let opt_u64 = |key: &str| -> Result<u64, ()> {
        match obj.get(key) {
            None | Some(Value::Null) => Ok(0),
            Some(Value::Number(n)) => n.as_u64().ok_or(()),
            Some(_) => Err(()),
        }
    };
    let opt_u32 = |key: &str| -> Result<u32, ()> {
        match obj.get(key) {
            None | Some(Value::Null) => Ok(0),
            Some(Value::Number(n)) => n.as_u64().and_then(|v| u32::try_from(v).ok()).ok_or(()),
            Some(_) => Err(()),
        }
    };
    let (Ok(url), Ok(preview_url), Ok(bytes), Ok(width), Ok(height)) = (
        opt_str("url"),
        opt_str("previewUrl"),
        opt_u64("bytes"),
        opt_u32("width"),
        opt_u32("height"),
    ) else {
        return malformed;
    };
    MarketPicture {
        id: id.to_owned(),
        url,
        preview_url,
        bytes,
        width,
        height,
    }
}

fn deserialize_optional_pictures<'de, D>(
    deserializer: D,
) -> Result<Vec<MarketPicture>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let value = Option::<Value>::deserialize(deserializer)?;
    Ok(match value {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::Array(entries)) => entries.into_iter().map(parse_market_picture_value).collect(),
        Some(_) => vec![MarketPicture {
            id: String::new(),
            url: None,
            preview_url: None,
            bytes: 0,
            width: 0,
            height: 0,
        }],
    })
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketLoadedPictures {
    pub dir: String,
    pub changed: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketPicture {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preview_url: Option<String>,
    #[serde(default)]
    pub bytes: u64,
    #[serde(default)]
    pub width: u32,
    #[serde(default)]
    pub height: u32,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketItem {
    pub id: String,
    pub kind: MarketKind,
    pub name: String,
    #[serde(default, deserialize_with = "deserialize_string_or_null")]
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
    #[serde(
        default,
        deserialize_with = "deserialize_optional_status",
        skip_serializing_if = "Option::is_none"
    )]
    pub status: Option<MarketItemStatus>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub file_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub scheme: Option<MarketSchemeSummary>,
    #[serde(
        default,
        deserialize_with = "deserialize_optional_pictures",
        skip_serializing_if = "Vec::is_empty"
    )]
    pub pictures: Vec<MarketPicture>,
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub picture_cache_dir: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketLoadedKeyboard {
    pub preview: KeyboardImportPreview,
    pub content_hash: String,
    pub from_cache: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketLoadedScheme {
    pub info: SchemeInfo,
    pub content_hash: String,
    pub from_cache: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "lowercase")]
pub enum MarketLoadedItem {
    Theme(MarketLoadedTheme),
    Scheme(MarketLoadedScheme),
    Keyboard(MarketLoadedKeyboard),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketSharePreview {
    pub kind: MarketKind,
    pub local_id: String,
    pub default_name: String,
    pub removed_own_pictures: bool,
    #[serde(default)]
    pub has_own_pictures: bool,
    pub content_bytes: u64,
    pub max_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub light_preview_json: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dark_preview_json: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub keyboard_preview: Option<KeyboardImportPreview>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketShareCandidate {
    pub scheme_key: String,
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    pub package_source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_source: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketSchemeSharePreview {
    pub scheme_key: String,
    pub default_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_source: Option<String>,
    pub info: SchemeInfo,
    pub archive_bytes: u64,
    pub max_archive_bytes: u64,
    pub sha256: String,
    #[serde(default)]
    pub excluded_files: Vec<String>,
    #[serde(default)]
    pub excluded_count: u32,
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

fn is_false(value: &bool) -> bool {
    !*value
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InstalledMarketItem {
    pub kind: MarketKind,
    pub local_id: String,
    pub content_hash: String,
    #[serde(default, skip_serializing_if = "is_false")]
    pub report_pending: bool,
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
    item.file_url = item
        .file_url
        .map(|u| u.trim().to_owned())
        .filter(|u| !u.is_empty());
    item.source = item
        .source
        .map(|s| clean_market_text(&s))
        .filter(|s| !s.is_empty());
    if let Some(ref mut summary) = item.scheme {
        summary.version = summary
            .version
            .take()
            .map(|v| clean_market_text(&v))
            .filter(|v| !v.is_empty());
        summary.author = summary
            .author
            .take()
            .map(|a| clean_market_text(&a))
            .filter(|a| !a.is_empty());
    }
    for pic in &mut item.pictures {
        pic.id = pic.id.trim().to_owned();
        pic.url = pic
            .url
            .take()
            .map(|u| u.trim().to_owned())
            .filter(|u| !u.is_empty());
        pic.preview_url = pic
            .preview_url
            .take()
            .map(|u| u.trim().to_owned())
            .filter(|u| !u.is_empty());
    }
    item
}

fn parse_market_items_skipping_unknown(raw_items: Vec<Value>) -> Vec<MarketItem> {
    let mut items = Vec::with_capacity(raw_items.len());
    for raw in raw_items {
        match serde_json::from_value::<MarketItem>(raw) {
            Ok(item) => items.push(clean_market_item(item)),
            Err(error) => {
                tracing::warn!(%error, "Skipped market item with unknown kind or unreadable shape");
            }
        }
    }
    items
}

fn parse_single_market_item(value: Value, parse_err: &'static str) -> Result<MarketItem, MarketError> {
    let item_val = value.get("item").cloned().unwrap_or(value);
    if let Some(kind_str) = item_val.get("kind").and_then(Value::as_str)
        && !matches!(kind_str, "theme" | "scheme" | "keyboard")
    {
        return Err(MarketError::needs_app_update());
    }
    let item: MarketItem =
        serde_json::from_value(item_val).map_err(|_| MarketError::invalid(parse_err))?;
    Ok(clean_market_item(item))
}

fn market_cdn_base() -> String {
    std::env::var("KEYTAO_CDN_BASE_URL")
        .unwrap_or_else(|_| DEFAULT_CDN_BASE_URL.into())
        .trim()
        .trim_end_matches('/')
        .to_owned()
}

fn validate_market_file_url(
    file_url: Option<&str>,
    cdn_base: &str,
) -> Result<reqwest::Url, MarketError> {
    let raw = file_url
        .map(str::trim)
        .filter(|u| !u.is_empty())
        .ok_or_else(|| MarketError::new(MarketErrorCode::NotFound, "该条目暂无可下载文件"))?;
    let base_trimmed = cdn_base.trim().trim_end_matches('/');
    let expected_prefix = format!("{base_trimmed}/market/");
    if !raw.starts_with(&expected_prefix) {
        return Err(MarketError::invalid("文件下载地址不在允许的 CDN 范围内"));
    }
    let base = reqwest::Url::parse(base_trimmed)
        .map_err(|_| MarketError::invalid("市场 CDN 地址配置无效"))?;
    let url = reqwest::Url::parse(raw)
        .map_err(|_| MarketError::invalid("文件下载地址格式无效"))?;
    let scheme_ok = if url.scheme() == "https" {
        true
    } else {
        #[cfg(test)]
        {
            url.scheme() == "http" && matches!(url.host_str(), Some("127.0.0.1" | "localhost"))
        }
        #[cfg(not(test))]
        {
            false
        }
    };
    if !scheme_ok
        || url.scheme() != base.scheme()
        || url.host_str() != base.host_str()
        || url.port_or_known_default() != base.port_or_known_default()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || !url.path().starts_with("/market/")
        || url.path().len() <= "/market/".len()
        || url.path().contains("..")
        || url.path().contains('\\')
    {
        return Err(MarketError::invalid("文件下载地址不在允许的 CDN 范围内"));
    }
    Ok(url)
}

fn validate_upload_url(raw: &str) -> Result<reqwest::Url, MarketError> {
    let url = reqwest::Url::parse(raw.trim())
        .map_err(|_| MarketError::invalid("方案包上传地址无效"))?;
    let scheme_ok = if url.scheme() == "https" {
        true
    } else {
        #[cfg(test)]
        {
            url.scheme() == "http" && matches!(url.host_str(), Some("127.0.0.1" | "localhost"))
        }
        #[cfg(not(test))]
        {
            false
        }
    };
    if !scheme_ok
        || !url.username().is_empty()
        || url.password().is_some()
        || url.host_str().is_none()
    {
        return Err(MarketError::invalid("方案包上传地址无效"));
    }
    Ok(url)
}

fn market_storage_client() -> Result<reqwest::Client, MarketError> {
    cached_client(ClientProfile::CloudStorage, || {
        let builder = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(8));
        #[cfg(test)]
        let builder = builder.no_proxy();
        builder
    })
    .map_err(MarketError::invalid)
}

fn ensure_market_account(core: &Core, expected: Option<i64>) -> Result<(), MarketError> {
    if expected.is_some() && same_account(&core.state(), expected) {
        Ok(())
    } else {
        Err(MarketError::new(
            MarketErrorCode::Unauthorized,
            "登录状态已更改，请重新登录",
        ))
    }
}

/// Sanitize a Git repository URL for use as the default `source` field on share:
/// requires HTTPS and removes username, password, query parameters (tokens), and fragment.
pub fn sanitize_git_source_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    let mut url = reqwest::Url::parse(trimmed).ok()?;
    if url.scheme() != "https" || url.host_str().is_none() {
        return None;
    }
    let _ = url.set_username("");
    let _ = url.set_password(None);
    url.set_query(None);
    url.set_fragment(None);
    let cleaned = clean_market_text(url.as_str().trim_end_matches('/'));
    if cleaned.is_empty() || cleaned.chars().count() > MAX_SOURCE_CHARS {
        None
    } else {
        Some(cleaned)
    }
}

/// Whether an installed package is eligible to be shared as a market scheme.
/// Only user-brought Rime packages (local files/folders, Git, own cloud packages) are allowed.
/// Built-in, bundled, catalogue/recommended, and market-installed packages are refused.
pub fn is_shareable_scheme_package(
    key: &str,
    meta: &crate::packages::PackageMeta,
) -> bool {
    crate::scheme::is_local_scheme_key(key)
        && !key.starts_with(BUNDLED_SCHEME_KEY_PREFIX)
        && !crate::packages::git_import::is_recommended_scheme(key)
        && meta.engine.is_rime()
        && matches!(meta.source.as_str(), "local" | "git" | "cloud")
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
        Some("picture_missing") => MarketErrorCode::PictureMissing,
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
        MarketErrorCode::PictureMissing => "主题图片尚未就绪，请重试".into(),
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

async fn send_authenticated_for_account(
    core: &Core,
    api_base: &str,
    account: i64,
    method: Method,
    path: &str,
    body: Option<&Value>,
) -> Result<Response, MarketError> {
    ensure_market_account(core, Some(account))?;
    ApiClient::for_account(core, api_base, account)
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
    let obj = value
        .as_object()
        .ok_or_else(|| MarketError::invalid("解析市场列表失败"))?;
    let raw_items = obj
        .get("items")
        .and_then(Value::as_array)
        .cloned()
        .ok_or_else(|| MarketError::invalid("解析市场列表失败"))?;
    let stats_supported = raw_items.is_empty()
        || raw_items
            .iter()
            .any(|it| it.get("downloadCount").is_some() || it.get("likeCount").is_some());
    let next_cursor = obj
        .get("nextCursor")
        .and_then(Value::as_str)
        .map(str::to_owned);
    let mut items = parse_market_items_skipping_unknown(raw_items);
    let blocked: HashSet<String> = blocked_authors(core).into_iter().collect();
    if !blocked.is_empty() {
        items.retain(|item| !blocked.contains(&item.author.id));
    }
    Ok(MarketListPage {
        items,
        next_cursor,
        stats_supported,
    })
}

fn download_report_path(encoded_id: &str) -> String {
    format!(
        "/api/market/items/{encoded_id}/download?platform={}",
        percent_encode(std::env::consts::OS)
    )
}

async fn finish_download_report(
    core: &Core,
    id: &str,
    response: Response,
) -> Result<MarketItemStats, MarketError> {
    match read_json_value(response).await {
        Ok(value) => {
            let stats: MarketItemStats = serde_json::from_value(value)
                .map_err(|_| MarketError::invalid("解析下载统计响应失败"))?;
            clear_report_pending(core, id);
            Ok(stats)
        }
        Err(err) => {
            if err.code == MarketErrorCode::NotFound {
                clear_report_pending(core, id);
            }
            Err(err)
        }
    }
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
    let path = download_report_path(&encoded_id);
    let response = if core.state().authenticated_account_id().is_some() {
        send_authenticated(core, api_base, Method::POST, &path, None).await?
    } else {
        send_public(core, api_base, Method::POST, &path, None).await?
    };
    finish_download_report(core, id, response).await
}

pub async fn report_pending_downloads(core: &Core) -> BTreeMap<String, MarketItemStats> {
    report_pending_downloads_at(core, API_BASE).await
}

async fn report_pending_downloads_at(
    core: &Core,
    api_base: &str,
) -> BTreeMap<String, MarketItemStats> {
    let pending_ids: Vec<String> = {
        let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        load_state_lossy(&core.env().data_dir)
            .installed
            .into_iter()
            .filter_map(|(id, entry)| entry.report_pending.then_some(id))
            .collect()
    };
    let mut results = BTreeMap::new();
    let started_authenticated = core.state().authenticated_account_id().is_some();
    for id in pending_ids {
        if !is_report_pending(core, &id) {
            continue;
        }
        match record_download_at(core, api_base, &id).await {
            Ok(stats) => {
                results.insert(id, stats);
            }
            Err(err)
                if matches!(
                    err.code,
                    MarketErrorCode::Offline | MarketErrorCode::RateLimited
                ) =>
            {
                break;
            }
            Err(err)
                if err.code == MarketErrorCode::Unauthorized
                    && started_authenticated
                    && core.state().authenticated_account_id().is_none() =>
            {
                break;
            }
            Err(_) => {}
        }
    }
    results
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
    let download_path = download_report_path(&encoded_id);
    let like_path = format!("/api/market/items/{encoded_id}/like");
    let payload = json!({ "liked": liked });

    if report_download_first {
        let dl_resp =
            send_authenticated(core, api_base, Method::POST, &download_path, None).await?;
        let _ = finish_download_report(core, id, dl_resp).await?;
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
            let _ = finish_download_report(core, id, dl_resp).await?;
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
    let raw_items = value
        .as_object()
        .and_then(|obj| obj.get("items"))
        .and_then(Value::as_array)
        .ok_or_else(|| MarketError::invalid("解析市场标记列表失败"))?;
    let mut marks = Vec::with_capacity(raw_items.len());
    for raw in raw_items {
        if let Ok(mark) = serde_json::from_value::<MarketMark>(raw.clone())
            && !mark.id.trim().is_empty()
        {
            marks.push(mark);
        }
    }
    Ok(marks)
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
    parse_single_market_item(value, "解析市场条目失败")
}

pub async fn mine(core: &Core) -> Result<MarketMineResult, MarketError> {
    mine_at(core, API_BASE).await
}

async fn mine_at(core: &Core, api_base: &str) -> Result<MarketMineResult, MarketError> {
    let response =
        send_authenticated(core, api_base, Method::GET, "/api/market/mine?schemes=1", None)
            .await?;
    let value = read_json_value(response).await?;
    let obj = value
        .as_object()
        .ok_or_else(|| MarketError::invalid("解析我的分享列表失败"))?;
    let raw_items = obj
        .get("items")
        .and_then(Value::as_array)
        .cloned()
        .ok_or_else(|| MarketError::invalid("解析我的分享列表失败"))?;
    let limit = obj
        .get("limit")
        .and_then(Value::as_u64)
        .and_then(|v| u32::try_from(v).ok())
        .ok_or_else(|| MarketError::invalid("解析我的分享列表失败"))?;
    Ok(MarketMineResult {
        items: parse_market_items_skipping_unknown(raw_items),
        limit,
    })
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
    source: Option<&str>,
) -> Result<MarketItem, MarketError> {
    update_at(core, API_BASE, id, name, description, source).await
}

async fn update_at(
    core: &Core,
    api_base: &str,
    id: &str,
    name: Option<&str>,
    description: Option<&str>,
    source: Option<&str>,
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
    if let Some(source) = source {
        let cleaned = clean_market_text(source);
        if cleaned.is_empty() || cleaned.chars().count() > MAX_SOURCE_CHARS {
            return Err(MarketError::invalid("来源长度需为 1–300 个字符"));
        }
        body.insert("source".into(), Value::String(cleaned));
    }
    if body.is_empty() {
        return Err(MarketError::invalid("请提供要修改的名称、简介或来源"));
    }
    let path = format!("/api/market/items/{encoded_id}");
    let response =
        send_authenticated(core, api_base, Method::PATCH, &path, Some(&Value::Object(body)))
            .await?;
    let value = read_json_value(response).await?;
    parse_single_market_item(value, "解析更新响应失败")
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

fn read_state_object_lossy(data_dir: &Path) -> serde_json::Map<String, Value> {
    let path = data_dir.join(MARKET_STATE_FILE);
    match fs::read(&path) {
        Ok(bytes) => match serde_json::from_slice::<Value>(&bytes) {
            Ok(Value::Object(obj)) => obj,
            Ok(_) => {
                tracing::warn!(path = %path.display(), "Damaged market state file treated as empty");
                serde_json::Map::new()
            }
            Err(error) => {
                tracing::warn!(%error, path = %path.display(), "Damaged market state file treated as empty");
                serde_json::Map::new()
            }
        },
        Err(err) if err.kind() == ErrorKind::NotFound => serde_json::Map::new(),
        Err(error) => {
            tracing::warn!(%error, path = %path.display(), "Unreadable market state file treated as empty");
            serde_json::Map::new()
        }
    }
}

fn parse_state_from_object(
    obj: &serde_json::Map<String, Value>,
) -> (MarketLocalState, serde_json::Map<String, Value>) {
    let mut state = MarketLocalState::default();
    let mut preserved_unknown_installed = serde_json::Map::new();
    if let Some(Value::Object(map)) = obj.get("installed") {
        for (id, raw) in map {
            match serde_json::from_value::<InstalledMarketItem>(raw.clone()) {
                Ok(entry) => {
                    state.installed.insert(id.clone(), entry);
                }
                Err(_) => {
                    preserved_unknown_installed.insert(id.clone(), raw.clone());
                }
            }
        }
    }
    if let Some(Value::Array(authors)) = obj.get("blockedAuthors") {
        for author in authors {
            if let Some(id) = author.as_str() {
                state.blocked_authors.insert(id.to_owned());
            }
        }
    }
    (state, preserved_unknown_installed)
}

fn load_state_lossy(data_dir: &Path) -> MarketLocalState {
    let obj = read_state_object_lossy(data_dir);
    parse_state_from_object(&obj).0
}

fn save_state_value_atomic(data_dir: &Path, value: &Value) -> Result<(), MarketError> {
    fs::create_dir_all(data_dir).map_err(|e| MarketError::invalid(e.to_string()))?;
    let mut temp = tempfile::Builder::new()
        .prefix(".market-state-")
        .suffix(".tmp")
        .tempfile_in(data_dir)
        .map_err(|e| MarketError::invalid(e.to_string()))?;
    serde_json::to_writer_pretty(temp.as_file_mut(), value)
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
    let data_dir = &core.env().data_dir;
    let mut root = read_state_object_lossy(data_dir);
    let (mut state, mut installed_map) = parse_state_from_object(&root);
    mutate(&mut state);
    for (id, entry) in state.installed {
        let serialized =
            serde_json::to_value(entry).map_err(|e| MarketError::invalid(e.to_string()))?;
        installed_map.insert(id, serialized);
    }
    root.insert("installed".into(), Value::Object(installed_map));
    root.insert(
        "blockedAuthors".into(),
        serde_json::to_value(&state.blocked_authors)
            .map_err(|e| MarketError::invalid(e.to_string()))?,
    );
    save_state_value_atomic(data_dir, &Value::Object(root))
}

pub(crate) fn repoint_installed_local_id(
    core: &Core,
    kind: MarketKind,
    old_id: &str,
    new_id: &str,
) -> Result<(), MarketError> {
    let has_match = {
        let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        load_state_lossy(&core.env().data_dir)
            .installed
            .values()
            .any(|entry| entry.kind == kind && entry.local_id == old_id)
    };
    if !has_match {
        return Ok(());
    }
    update_local_state(core, |state| {
        for entry in state.installed.values_mut() {
            if entry.kind == kind && entry.local_id == old_id {
                entry.local_id = new_id.to_owned();
            }
        }
    })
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

fn is_report_pending(core: &Core, id: &str) -> bool {
    let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    load_state_lossy(&core.env().data_dir)
        .installed
        .get(id)
        .is_some_and(|entry| entry.report_pending)
}

fn clear_report_pending(core: &Core, id: &str) {
    let _guard = STATE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let data_dir = &core.env().data_dir;
    let mut root = read_state_object_lossy(data_dir);
    let (mut state, mut installed_map) = parse_state_from_object(&root);
    let Some(entry) = state.installed.get_mut(id) else {
        return;
    };
    if !entry.report_pending {
        return;
    }
    entry.report_pending = false;
    for (item_id, item) in state.installed {
        let Ok(serialized) = serde_json::to_value(item) else {
            return;
        };
        installed_map.insert(item_id, serialized);
    }
    root.insert("installed".into(), Value::Object(installed_map));
    root.insert(
        "blockedAuthors".into(),
        match serde_json::to_value(&state.blocked_authors) {
            Ok(v) => v,
            Err(_) => return,
        },
    );
    if let Err(error) = save_state_value_atomic(data_dir, &Value::Object(root)) {
        tracing::warn!(%error, id, "Failed to clear pending market download report");
    }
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
    let need_schemes = raw.values().any(|entry| entry.kind == MarketKind::Scheme);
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
    let existing_schemes: Option<HashSet<String>> = if need_schemes {
        let state = core.state();
        let store = PackageStore::new(core);
        Some(
            state
                .installed_packages
                .keys()
                .filter(|key| {
                    store
                        .checked_package_path(key)
                        .is_ok_and(|path| path.is_dir())
                        && store.read_meta(key).ok().flatten().is_some()
                })
                .cloned()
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
            MarketKind::Scheme => existing_schemes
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
        MarketKind::Scheme => {
            if !core.state().installed_packages.contains_key(&entry.local_id) {
                return Ok(None);
            }
            let store = PackageStore::new(core);
            if !store
                .checked_package_path(&entry.local_id)
                .is_ok_and(|path| path.is_dir())
            {
                return Ok(None);
            }
            let meta = store.read_meta(&entry.local_id).ok().flatten();
            Ok(meta.map(|m| {
                let name = m.display_name.unwrap_or_else(|| entry.local_id.clone());
                (entry.local_id, name)
            }))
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

fn is_kept_theme_picture(value: Option<&Value>, allowed_custom_ids: &HashSet<String>) -> bool {
    value.and_then(Value::as_str).is_some_and(|id| {
        theme_library::is_bundled_background(id) || allowed_custom_ids.contains(id)
    })
}

fn is_stripped_background_image(value: &Value, allowed_custom_ids: &HashSet<String>) -> bool {
    match value {
        Value::String(s) => {
            !s.is_empty()
                && !theme_library::is_bundled_background(s)
                && !allowed_custom_ids.contains(s)
        }
        _ => true,
    }
}

/// Walk the entire JSON value and remove every own picture ID (`custom-<64 hex>`,
/// excluding the bundled recipe IDs and any IDs in `allowed_custom_ids`), across
/// both known and unknown fields.
/// When `strip_unknown_bg_fields` is true (themes), any unknown non-bundled,
/// non-allowed `backgroundImage` value is also removed so unknown IDs count as no picture.
fn walk_strip_own_pictures(
    value: &mut Value,
    strip_unknown_bg_fields: bool,
    allowed_custom_ids: &HashSet<String>,
) -> bool {
    match value {
        Value::Object(map) => {
            let mut removed = false;
            let keys: Vec<String> = map.keys().cloned().collect();
            for key in keys {
                let remove_entry = match map.get(&key) {
                    Some(Value::String(s))
                        if is_own_picture_id(s) && !allowed_custom_ids.contains(s) =>
                    {
                        true
                    }
                    Some(v)
                        if strip_unknown_bg_fields
                            && key == "backgroundImage"
                            && is_stripped_background_image(v, allowed_custom_ids) =>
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
                    if walk_strip_own_pictures(child, strip_unknown_bg_fields, allowed_custom_ids) {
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
                if items[index]
                    .as_str()
                    .is_some_and(|s| is_own_picture_id(s) && !allowed_custom_ids.contains(s))
                {
                    items.remove(index);
                    removed = true;
                    continue;
                }
                if walk_strip_own_pictures(
                    &mut items[index],
                    strip_unknown_bg_fields,
                    allowed_custom_ids,
                ) {
                    removed = true;
                }
                index += 1;
            }
            removed
        }
        _ => false,
    }
}

/// Strip own pictures across the entire JSON for both themes and keyboards,
/// keeping any custom picture IDs listed in `allowed_custom_ids` (themes only).
/// For themes, preserves root kept pictures with variant `""` overrides and
/// cleans up orphaned `""` overrides when a theme slot loses its picture.
fn strip_own_pictures_from_document_except(
    value: &mut Value,
    kind: MarketKind,
    allowed_custom_ids: &HashSet<String>,
) -> bool {
    if kind == MarketKind::Keyboard {
        let empty = HashSet::new();
        return walk_strip_own_pictures(value, false, &empty);
    }

    // Track known theme slots before the whole-JSON walk so variant overrides
    // over a kept root picture turn into `""` instead of inheriting root's picture,
    // and orphaned `""` overrides are cleaned up when root has no kept picture.
    let slots: [&[&str]; 2] = [
        &["pc", "panel", "backgroundImage"],
        &["mobile", "keyboard", "backgroundImage"],
    ];
    let mut slot_had_removed = [false; 2];
    let mut variant_needs_empty_override = Vec::new();
    for (idx, slot) in slots.iter().enumerate() {
        let root_has_kept = is_kept_theme_picture(get_nested(value, slot), allowed_custom_ids);
        if get_nested(value, slot)
            .is_some_and(|v| is_stripped_background_image(v, allowed_custom_ids))
        {
            slot_had_removed[idx] = true;
        }
        for layer in ["light", "dark"] {
            let layer_path = [layer, slot[0], slot[1], slot[2]];
            if get_nested(value, &layer_path)
                .is_some_and(|v| is_stripped_background_image(v, allowed_custom_ids))
            {
                slot_had_removed[idx] = true;
                if root_has_kept {
                    variant_needs_empty_override.push(layer_path);
                }
            }
        }
    }

    let removed = walk_strip_own_pictures(value, true, allowed_custom_ids);

    for layer_path in variant_needs_empty_override {
        set_nested(value, &layer_path, Value::String(String::new()));
    }
    for (idx, slot) in slots.iter().enumerate() {
        if slot_had_removed[idx]
            && !is_kept_theme_picture(get_nested(value, slot), allowed_custom_ids)
        {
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

fn strip_own_pictures_from_document(value: &mut Value, kind: MarketKind) -> bool {
    let empty = HashSet::new();
    strip_own_pictures_from_document_except(value, kind, &empty)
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

pub(crate) fn json_container_depth(value: &Value) -> usize {
    match value {
        Value::Object(map) => 1 + map.values().map(json_container_depth).max().unwrap_or(0),
        Value::Array(items) => 1 + items.iter().map(json_container_depth).max().unwrap_or(0),
        _ => 0,
    }
}

fn validate_market_meta_id(kind: MarketKind, id: &str) -> Result<(), MarketError> {
    let (min_len, allow_upper) = match kind {
        MarketKind::Theme => (3usize, false),
        MarketKind::Keyboard => (1usize, true),
        MarketKind::Scheme => return Err(MarketError::invalid("方案条目不使用 meta.id 校验")),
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
    if keytao_theme::source::has_windows_reserved_segment(id) {
        return Err(MarketError::invalid("meta.id 格式无效或包含保留名称"));
    }
    for segment in id.split('.') {
        if segment.is_empty() {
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
    max_rows: usize,
    max_keys: usize,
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
        if *total_rows > max_rows {
            return Err(MarketError::invalid(format!(
                "键盘按键总行数超过 {max_rows} 行上限"
            )));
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
            if *total_keys > max_keys {
                return Err(MarketError::invalid(format!(
                    "键盘按键总数超过 {max_keys} 上限"
                )));
            }
        }
    }
    Ok(())
}

fn validate_keyboard_rows_and_layers(
    object: &serde_json::Map<String, Value>,
    require_rows: bool,
    max_rows: usize,
    max_keys: usize,
    total_rows: &mut usize,
    total_keys: &mut usize,
) -> Result<(), MarketError> {
    match object.get("rows").filter(|v| !v.is_null()) {
        Some(rows) => {
            validate_and_count_key_rows(rows, true, max_rows, max_keys, total_rows, total_keys)?
        }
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
            validate_and_count_key_rows(
                field_val, false, max_rows, max_keys, total_rows, total_keys,
            )?;
        }
    }
    if let Some(layers_val) = object.get("layers").filter(|v| !v.is_null()) {
        let layers = layers_val
            .as_object()
            .ok_or_else(|| MarketError::invalid("键盘 layers 必须是 JSON 对象"))?;
        for layer_val in layers.values() {
            if layer_val.is_null() {
                continue;
            }
            let layer_rows = layer_val
                .as_object()
                .and_then(|map| map.get("rows"))
                .unwrap_or(layer_val);
            validate_and_count_key_rows(
                layer_rows, false, max_rows, max_keys, total_rows, total_keys,
            )?;
        }
    }
    Ok(())
}

/// Shared structural validation for keyboard rows, layers, and variants used by
/// both market door checks and cloud sync archive checks.
pub(crate) fn validate_keyboard_rows_layers_variants(
    value: &Value,
    max_rows: usize,
    max_keys: usize,
    strict_market: bool,
) -> Result<(), MarketError> {
    let object = value
        .as_object()
        .ok_or_else(|| MarketError::invalid("内容根节点必须是 JSON 对象"))?;
    let meta = object
        .get("meta")
        .and_then(Value::as_object)
        .ok_or_else(|| MarketError::invalid("内容缺少 meta 对象"))?;
    keyboard_store::validate_keyboard_layout_value(value).map_err(MarketError::invalid)?;
    if strict_market && let Some(vname) = meta.get("variantName").filter(|v| !v.is_null()) {
        validate_market_variant_name(vname, "主变体名称")?;
    }
    let mut total_rows = 0usize;
    let mut total_keys = 0usize;
    let require_rows = object.get("inheritsDefaultLayers").and_then(Value::as_bool) != Some(true);
    validate_keyboard_rows_and_layers(
        object,
        require_rows,
        max_rows,
        max_keys,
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
            if strict_market {
                if let Some(rec) = variant_obj
                    .get("recommendedSchemas")
                    .filter(|v| !v.is_null())
                {
                    let schemas = rec.as_array().ok_or_else(|| {
                        MarketError::invalid("变体 recommendedSchemas 必须是数组")
                    })?;
                    if schemas.len() > 128 {
                        return Err(MarketError::invalid("变体推荐方案数量超出限制"));
                    }
                    for s in schemas {
                        let _ = s
                            .as_str()
                            .map(str::trim)
                            .filter(|s| !s.is_empty() && s.len() <= 64)
                            .ok_or_else(|| MarketError::invalid("变体推荐方案 ID 无效"))?;
                    }
                }
                if let Some(groups) = variant_obj.get("keyGroups").filter(|v| !v.is_null())
                    && !groups.is_object()
                {
                    return Err(MarketError::invalid("变体 keyGroups 必须是对象"));
                }
            }
            keyboard_store::validate_keyboard_variant_against_main(value, variant)
                .map_err(MarketError::invalid)?;
            validate_keyboard_rows_and_layers(
                variant_obj,
                false,
                max_rows,
                max_keys,
                &mut total_rows,
                &mut total_keys,
            )?;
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
            MarketKind::Theme | MarketKind::Scheme => "JSON 嵌套层数超过 12 层上限",
        }));
    }
    validate_nfc_unique_keys(value).map_err(MarketError::invalid)?;

    match kind {
        MarketKind::Scheme => {
            return Err(MarketError::invalid("方案内容请使用方案信息校验"));
        }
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
        validate_keyboard_rows_layers_variants(
            value,
            MAX_MARKET_KEYBOARD_ROWS,
            MAX_MARKET_KEYBOARD_KEYS,
            true,
        )?;
    }
    Ok(())
}

fn parse_and_validate_content(kind: MarketKind, content: &str) -> Result<Value, MarketError> {
    let value: Value =
        serde_json::from_str(content).map_err(|_| MarketError::invalid("内容不是有效的 JSON"))?;
    validate_market_document(kind, &value)?;
    Ok(value)
}

fn prepare_incoming_theme_json_with_pictures(
    content: &str,
    fallback_name: Option<&str>,
    allowed_custom_ids: &HashSet<String>,
) -> Result<(String, bool, Vec<String>), MarketError> {
    let mut value = parse_and_validate_content(MarketKind::Theme, content)?;
    strip_own_pictures_from_document_except(&mut value, MarketKind::Theme, allowed_custom_ids);
    clean_meta_texts(&mut value, fallback_name)?;
    let has_bundled = theme_uses_bundled_background(&value);
    let mut referenced = Vec::new();
    collect_custom_picture_ids_in_value(&value, &mut referenced);
    let canonical = canonical_json(&value).map_err(MarketError::invalid)?;
    Ok((canonical, has_bundled, referenced))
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

fn read_cached_scheme_info(cache_dir: &Path, item_id: &str, expected_hash: &str) -> Option<SchemeInfo> {
    let path = cache_dir.join(format!("scheme-{item_id}-{expected_hash}.json"));
    let meta = fs::symlink_metadata(&path).ok()?;
    if !meta.is_file() || meta.len() > MAX_SCHEME_INFO_BYTES as u64 {
        let _ = fs::remove_file(&path);
        return None;
    }
    let bytes = fs::read(&path).ok()?;
    if bytes.len() > MAX_SCHEME_INFO_BYTES {
        let _ = fs::remove_file(&path);
        return None;
    }
    let text = String::from_utf8(bytes).ok()?;
    let Ok(info) = validate_scheme_info_json(&text) else {
        let _ = fs::remove_file(&path);
        return None;
    };
    if let Ok(file) = fs::OpenOptions::new().write(true).open(&path) {
        let _ = file.set_modified(SystemTime::now());
    }
    Some(info)
}

fn write_cached_scheme_info(cache_dir: &Path, item_id: &str, hash: &str, bytes: &[u8]) {
    let key = format!("scheme-{item_id}-{hash}");
    write_cached_content(cache_dir, &key, bytes);
}

async fn fetch_verified_content(
    core: &Core,
    api_base: &str,
    cdn_base: &str,
    item: &MarketItem,
    allow_hidden_owner_content: bool,
) -> Result<(String, String, bool), MarketError> {
    let encoded_id = validate_item_id(&item.id)?;
    if item.kind == MarketKind::Scheme {
        return Err(MarketError::invalid("方案条目请通过方案接口读取"));
    }
    if !item.kind.is_supported_format_version(item.format_version) {
        return Err(MarketError::needs_app_update());
    }
    let expected_hash = normalize_sha256_hex(&item.content_hash)?;
    let max_bytes = item.kind.max_content_bytes();
    if item.content_bytes > max_bytes as u64 {
        return Err(MarketError::too_large("内容体积超出限制"));
    }

    // Owner's own HIDDEN theme/keyboard preview: authenticated `/content`, verified by
    // size and hash, never cached (`private, no-store`). Published items are strictly CDN-only.
    if allow_hidden_owner_content
        && item.status == Some(MarketItemStatus::Hidden)
        && item.file_url.is_none()
    {
        let path = format!("/api/market/items/{encoded_id}/content");
        let response = send_authenticated(core, api_base, Method::GET, &path, None).await?;
        let (bytes, actual_hash) = read_bounded_bytes(response, max_bytes).await?;
        if bytes.len() as u64 != item.content_bytes || actual_hash != expected_hash {
            return Err(MarketError::invalid("内容校验失败，哈希或大小不匹配"));
        }
        let text = String::from_utf8(bytes)
            .map_err(|_| MarketError::invalid("内容不是有效的 UTF-8 文本"))?;
        parse_and_validate_content(item.kind, &text)?;
        return Ok((text, expected_hash, false));
    }

    let file_url = validate_market_file_url(item.file_url.as_deref(), cdn_base)?;

    let cache_dir = cache_dir_for(core);
    if let Some(cached) = read_cached_content(&cache_dir, &expected_hash, max_bytes)
        && cached.len() as u64 == item.content_bytes
    {
        parse_and_validate_content(item.kind, &cached)?;
        return Ok((cached, expected_hash, true));
    }

    let client = build_client_with_redirects(core, false).map_err(MarketError::invalid)?;
    let response = client
        .get(file_url)
        .timeout(REQUEST_TIMEOUT)
        .send()
        .await
        .map_err(|_| MarketError::offline("网络不可用，请检查网络连接"))?;
    if response.status().is_redirection() {
        return Err(MarketError::invalid("文件下载地址不允许重定向"));
    }

    let (bytes, actual_hash) = read_bounded_bytes(response, max_bytes).await?;
    if bytes.len() as u64 != item.content_bytes || actual_hash != expected_hash {
        return Err(MarketError::invalid("内容校验失败，哈希或大小不匹配"));
    }
    let text = String::from_utf8(bytes)
        .map_err(|_| MarketError::invalid("内容不是有效的 UTF-8 文本"))?;
    parse_and_validate_content(item.kind, &text)?;
    write_cached_content(&cache_dir, &expected_hash, text.as_bytes());
    Ok((text, expected_hash, false))
}

pub async fn load_scheme_info(
    core: &Core,
    item: &MarketItem,
) -> Result<SchemeInfo, MarketError> {
    let (info, _) = load_scheme_info_at(core, API_BASE, item).await?;
    Ok(info)
}

async fn load_scheme_info_at(
    core: &Core,
    api_base: &str,
    item: &MarketItem,
) -> Result<(SchemeInfo, bool), MarketError> {
    let encoded_id = validate_item_id(&item.id)?;
    if item.kind != MarketKind::Scheme {
        return Err(MarketError::invalid("仅方案条目支持读取方案信息"));
    }
    if !item.kind.is_supported_format_version(item.format_version) {
        return Err(MarketError::needs_app_update());
    }
    let expected_hash = normalize_sha256_hex(&item.content_hash)?;
    let is_hidden = item.status == Some(MarketItemStatus::Hidden);
    let cache_dir = cache_dir_for(core);
    if !is_hidden
        && let Some(cached) = read_cached_scheme_info(&cache_dir, &item.id, &expected_hash)
    {
        return Ok((cached, true));
    }

    let path = format!("/api/market/items/{encoded_id}/content");
    let response = if core.state().authenticated_account_id().is_some() {
        match send_authenticated(core, api_base, Method::GET, &path, None).await {
            Ok(resp) if resp.status() != StatusCode::UNAUTHORIZED => resp,
            Ok(resp) if is_hidden => resp,
            Err(err) if is_hidden => return Err(err),
            Err(err) if err.code == MarketErrorCode::Offline => return Err(err),
            _ => send_public(core, api_base, Method::GET, &path, None).await?,
        }
    } else {
        send_public(core, api_base, Method::GET, &path, None).await?
    };

    let (bytes, _) = read_bounded_bytes(response, MAX_SCHEME_INFO_BYTES).await?;
    let text = String::from_utf8(bytes)
        .map_err(|_| MarketError::invalid("方案信息不是有效的 UTF-8 文本"))?;
    let info = validate_scheme_info_json(&text)?;
    if !is_hidden {
        write_cached_scheme_info(&cache_dir, &item.id, &expected_hash, text.as_bytes());
    }
    Ok((info, false))
}

// --- Share candidates, share preview & share ---

pub fn share_scheme_candidates(core: &Core) -> Result<Vec<MarketShareCandidate>, MarketError> {
    let store = PackageStore::new(core);
    let state = core.state();
    let mut candidates = Vec::new();
    for (key, pkg) in &state.installed_packages {
        if !store
            .checked_package_path(key)
            .is_ok_and(|path| path.is_dir())
        {
            continue;
        }
        let Ok(Some(meta)) = store.read_meta(key) else {
            continue;
        };
        if !is_shareable_scheme_package(key, &meta) {
            continue;
        }
        let display_name = meta
            .display_name
            .as_deref()
            .map(clean_market_text)
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| key.clone());
        let default_source = meta
            .git
            .as_ref()
            .and_then(|g| sanitize_git_source_url(&g.repo_url));
        candidates.push(MarketShareCandidate {
            scheme_key: key.clone(),
            display_name,
            version: pkg.version.clone().or(meta.version),
            package_source: meta.source,
            default_source,
        });
    }
    candidates.sort_by(|a, b| {
        a.display_name
            .cmp(&b.display_name)
            .then_with(|| a.scheme_key.cmp(&b.scheme_key))
    });
    Ok(candidates)
}

pub fn share_scheme_preview(
    core: &Core,
    scheme_key: &str,
) -> Result<MarketSchemeSharePreview, MarketError> {
    crate::scheme::validate_scheme_key(scheme_key).map_err(MarketError::invalid)?;
    let store = PackageStore::new(core);
    let meta = store
        .read_meta(scheme_key)
        .map_err(map_core_error)?
        .ok_or_else(|| MarketError::new(MarketErrorCode::NotFound, "本地方案不存在"))?;
    if !is_shareable_scheme_package(scheme_key, &meta) {
        return Err(MarketError::invalid(
            "内置、官方目录和从在线市场安装的方案不支持再次分享",
        ));
    }
    let built = scheme_info::build_market_scheme_from_store(core, scheme_key, false, None)?;
    let raw_name = meta
        .display_name
        .as_deref()
        .map(clean_market_text)
        .filter(|s| !s.is_empty())
        .or_else(|| built.info.schemas.first().map(|s| s.name.clone()))
        .unwrap_or_else(|| scheme_key.to_owned());
    let default_name: String = raw_name.chars().take(64).collect();
    let default_source = meta
        .git
        .as_ref()
        .and_then(|g| sanitize_git_source_url(&g.repo_url));
    Ok(MarketSchemeSharePreview {
        scheme_key: scheme_key.to_owned(),
        default_name,
        default_source,
        info: built.info,
        archive_bytes: built.archive_bytes,
        max_archive_bytes: MAX_SCHEME_PACKAGE_BYTES as u64,
        sha256: built.sha256,
        excluded_files: built.excluded_files,
        excluded_count: built.excluded_count,
    })
}

pub async fn share_scheme(
    core: &Core,
    scheme_key: &str,
    name: &str,
    description: &str,
    source: &str,
    expected_sha256: &str,
) -> Result<MarketItem, MarketError> {
    share_scheme_at(
        core,
        API_BASE,
        scheme_key,
        name,
        description,
        source,
        expected_sha256,
    )
    .await
}

async fn share_scheme_at(
    core: &Core,
    api_base: &str,
    scheme_key: &str,
    name: &str,
    description: &str,
    source: &str,
    expected_sha256: &str,
) -> Result<MarketItem, MarketError> {
    let mut cancel_rx = SHARE_CANCEL.subscribe();
    let cancel_gen = *cancel_rx.borrow_and_update();

    crate::scheme::validate_scheme_key(scheme_key).map_err(MarketError::invalid)?;
    let name = clean_market_text(name);
    if name.is_empty() || name.chars().count() > 64 {
        return Err(MarketError::invalid("名称长度需为 1–64 个字符"));
    }
    let description = clean_market_text(description);
    if description.chars().count() > 200 {
        return Err(MarketError::invalid("简介不能超过 200 个字符"));
    }
    let source = clean_market_text(source);
    if source.is_empty() || source.chars().count() > MAX_SOURCE_CHARS {
        return Err(MarketError::invalid("来源长度需为 1–300 个字符"));
    }
    let expected_sha256 = normalize_sha256_hex(expected_sha256)?;
    let Some(account) = account_id(core) else {
        return Err(MarketError::new(
            MarketErrorCode::Unauthorized,
            "请先登录 KeyTao 账号",
        ));
    };

    let store = PackageStore::new(core);
    let meta = store
        .read_meta(scheme_key)
        .map_err(map_core_error)?
        .ok_or_else(|| MarketError::new(MarketErrorCode::NotFound, "本地方案不存在"))?;
    if !is_shareable_scheme_package(scheme_key, &meta) {
        return Err(MarketError::invalid(
            "内置、官方目录和从在线市场安装的方案不支持再次分享",
        ));
    }

    // Re-read the stored package and rebuild the deterministic ZIP off the async runtime.
    let build_key = scheme_key.to_owned();
    let built = if let Some(build_core) = core.self_ref.upgrade() {
        tokio::task::spawn_blocking(move || {
            scheme_info::build_market_scheme_from_store(
                &build_core,
                &build_key,
                true,
                Some(MAX_SCHEME_PACKAGE_BYTES as u64),
            )
        })
        .await
        .map_err(|e| MarketError::invalid(format!("打包方案失败：{e}")))??
    } else {
        scheme_info::build_market_scheme_from_store(
            core,
            &build_key,
            true,
            Some(MAX_SCHEME_PACKAGE_BYTES as u64),
        )?
    };
    check_share_cancelled(cancel_gen)?;
    if built.archive_bytes > MAX_SCHEME_PACKAGE_BYTES as u64 {
        return Err(MarketError::too_large("方案包超过 30 MB 上限"));
    }
    if built.sha256 != expected_sha256 {
        return Err(MarketError::invalid("本地方案包已更改，请重新预览后再分享"));
    }
    let info_json = built.info.to_bounded_json()?;
    validate_scheme_info_json(&info_json)?;

    ensure_market_account(core, Some(account))?;
    check_share_cancelled(cancel_gen)?;

    let archive_size = built.archive_bytes;
    let progress = CloudTransferProgress {
        direction: "upload".into(),
        scheme_key: scheme_key.to_owned(),
        bytes_transferred: 0,
        total_bytes: archive_size,
    };
    core.emit(crate::CoreEvent::CloudTransferProgress(progress.clone()));

    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct PackageUploadTicket {
        package_id: String,
        upload_url: String,
        #[serde(default)]
        headers: BTreeMap<String, String>,
    }

    let pkg_body = json!({
        "size": archive_size,
        "sha256": built.sha256,
    });
    let ticket_resp = tokio::select! {
        biased;
        _ = cancel_rx.changed() => {
            return Err(MarketError::invalid("已停止分享"));
        }
        res = send_authenticated_for_account(
            core,
            api_base,
            account,
            Method::POST,
            "/api/market/packages",
            Some(&pkg_body),
        ) => res?,
    };
    check_share_cancelled(cancel_gen)?;
    let ticket_val = read_json_value(ticket_resp).await?;
    let ticket: PackageUploadTicket =
        serde_json::from_value(ticket_val).map_err(|_| MarketError::invalid("解析上传凭据失败"))?;
    if ticket.package_id.trim().is_empty() {
        return Err(MarketError::invalid("上传凭据缺少 packageId"));
    }
    let upload_url = validate_upload_url(&ticket.upload_url)?;

    ensure_market_account(core, Some(account))?;
    check_share_cancelled(cancel_gen)?;

    // Stream the deterministic ZIP from the temporary file with CloudTransferProgress.
    let zip_file = built
        .zip_file
        .ok_or_else(|| MarketError::invalid("缺少待上传的方案压缩包"))?;
    let client = market_storage_client()?;
    let mut put_req = client.put(upload_url).timeout(TRANSFER_TIMEOUT);
    for (k, v) in ticket.headers {
        if k.eq_ignore_ascii_case(reqwest::header::CONTENT_LENGTH.as_str()) {
            continue;
        }
        put_req = put_req.header(k, v);
    }

    let sink = core.sink.clone();
    let stream = futures_util::stream::unfold(
        (zip_file, 0u64, progress),
        move |(mut file, mut sent, mut progress)| {
            let sink = sink.clone();
            async move {
                if *SHARE_CANCEL.borrow() != cancel_gen {
                    return Some((
                        Err(std::io::Error::new(ErrorKind::Interrupted, "share cancelled")),
                        (file, archive_size, progress),
                    ));
                }
                if sent >= archive_size {
                    return None;
                }
                let mut chunk = vec![0u8; 64 * 1024];
                match file.as_file_mut().read(&mut chunk) {
                    Ok(0) => None,
                    Ok(n) => {
                        chunk.truncate(n);
                        sent = sent.saturating_add(n as u64);
                        progress.bytes_transferred = sent;
                        sink.emit(crate::CoreEvent::CloudTransferProgress(progress.clone()));
                        Some((Ok::<_, std::io::Error>(chunk), (file, sent, progress)))
                    }
                    Err(err) => Some((Err(err), (file, archive_size, progress))),
                }
            }
        },
    );
    let put_send = put_req
        .header(reqwest::header::CONTENT_LENGTH, archive_size)
        .body(reqwest::Body::wrap_stream(stream))
        .send();
    let put_resp = tokio::select! {
        biased;
        _ = cancel_rx.changed() => {
            return Err(MarketError::invalid("已停止分享"));
        }
        res = put_send => match res {
            Ok(resp) => resp,
            Err(_) => {
                check_share_cancelled(cancel_gen)?;
                return Err(MarketError::offline("方案包上传失败，请检查网络连接"));
            }
        }
    };
    check_share_cancelled(cancel_gen)?;
    if !put_resp.status().is_success() {
        return Err(parse_error_response(put_resp).await);
    }

    ensure_market_account(core, Some(account))?;
    // Final cancel check immediately before the publishing request (R7).
    check_share_cancelled(cancel_gen)?;

    let publish_body = json!({
        "kind": "scheme",
        "name": name,
        "description": description,
        "source": source,
        "packageId": ticket.package_id,
        "content": info_json,
    });
    let publish_resp = send_authenticated_for_account(
        core,
        api_base,
        account,
        Method::POST,
        "/api/market/items",
        Some(&publish_body),
    )
    .await?;
    let value = read_json_value(publish_resp).await?;
    parse_single_market_item(value, "解析分享响应失败")
}

struct PreparedShareTheme {
    json: String,
    value: Value,
    name: String,
    removed_own_pictures: bool,
    kept_picture_ids: Vec<String>,
    readable_pictures: BTreeMap<String, (String, Vec<u8>)>,
}

fn prepare_share_theme_in(
    paths: &StorePaths,
    local_id: &str,
    enforce_size_limit: bool,
) -> Result<PreparedShareTheme, MarketError> {
    let exported =
        theme_store::export_theme(&paths.theme_path, local_id).map_err(MarketError::invalid)?;
    let mut value: Value =
        serde_json::from_str(&exported.json).map_err(|e| MarketError::invalid(e.to_string()))?;
    let mut candidate_ids = Vec::new();
    collect_custom_picture_ids_in_value(&value, &mut candidate_ids);

    let mut readable_pictures = BTreeMap::new();
    let mut allowed_ids = HashSet::new();
    for id in candidate_ids {
        match crate::cloud_items::archive::read_local_background_image(&paths.theme_path, &id) {
            Ok(Some((ext, bytes))) => {
                allowed_ids.insert(id.clone());
                readable_pictures.insert(id, (ext, bytes));
            }
            Ok(None) => {}
            Err(err) => return Err(map_core_error(err)),
        }
    }

    let removed_own_pictures =
        strip_own_pictures_from_document_except(&mut value, MarketKind::Theme, &allowed_ids);
    let mut kept_picture_ids = Vec::new();
    collect_custom_picture_ids_in_value(&value, &mut kept_picture_ids);
    if kept_picture_ids.len() > MAX_MARKET_THEME_PICTURES {
        return Err(MarketError::invalid(format!(
            "一个主题最多只能包含 {MAX_MARKET_THEME_PICTURES} 张不同的自定义图片"
        )));
    }

    validate_market_document(MarketKind::Theme, &value)?;
    let canonical = canonical_json(&value).map_err(MarketError::invalid)?;
    let source = parse_theme_source_json(&canonical).map_err(MarketError::invalid)?;
    let json = export_theme_source_json(&source).map_err(MarketError::invalid)?;
    if enforce_size_limit && json.len() > MarketKind::Theme.max_content_bytes() {
        return Err(MarketError::too_large("主题内容超过 64 KiB 上限"));
    }
    let name = clean_market_text(source.name());
    Ok(PreparedShareTheme {
        json,
        value,
        name,
        removed_own_pictures,
        kept_picture_ids,
        readable_pictures,
    })
}

fn prepare_share_content_in(
    paths: &StorePaths,
    kind: MarketKind,
    local_id: &str,
    enforce_size_limit: bool,
) -> Result<(String, String, bool), MarketError> {
    match kind {
        MarketKind::Theme => {
            let prepared = prepare_share_theme_in(paths, local_id, enforce_size_limit)?;
            Ok((prepared.json, prepared.name, prepared.removed_own_pictures))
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
            if enforce_size_limit && json.len() > kind.max_content_bytes() {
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
        MarketKind::Scheme => Err(MarketError::invalid("方案分享请使用方案专用接口")),
    }
}

fn prepare_theme_for_upload_in(
    paths: &StorePaths,
    local_id: &str,
) -> Result<(String, Vec<PreparedPicture>), MarketError> {
    let mut prepared = prepare_share_theme_in(paths, local_id, false)?;
    if prepared.kept_picture_ids.is_empty() {
        if prepared.json.len() > MarketKind::Theme.max_content_bytes() {
            return Err(MarketError::too_large("主题内容超过 64 KiB 上限"));
        }
        return Ok((prepared.json, Vec::new()));
    }

    let mut id_map = BTreeMap::new();
    let mut upload_list = Vec::new();
    let mut seen_upload_ids = BTreeSet::new();

    for old_id in &prepared.kept_picture_ids {
        let (ext, raw_bytes) = prepared
            .readable_pictures
            .get(old_id)
            .ok_or_else(|| MarketError::invalid("无法读取主题背景图片"))?;
        let slot_bg = slot_background_rgb_for_id(&prepared.json, &prepared.value, old_id);
        let pic = prepare_picture_for_upload(ext, raw_bytes, slot_bg)?;
        id_map.insert(old_id.clone(), pic.id.clone());
        if seen_upload_ids.insert(pic.id.clone()) {
            upload_list.push(pic);
        }
    }

    rewrite_picture_ids_in_value(&mut prepared.value, &id_map);
    validate_market_document(MarketKind::Theme, &prepared.value)?;
    let canonical = canonical_json(&prepared.value).map_err(MarketError::invalid)?;
    let source = parse_theme_source_json(&canonical).map_err(MarketError::invalid)?;
    let json = export_theme_source_json(&source).map_err(MarketError::invalid)?;
    if json.len() > MarketKind::Theme.max_content_bytes() {
        return Err(MarketError::too_large("主题内容超过 64 KiB 上限"));
    }
    Ok((json, upload_list))
}

async fn upload_market_pictures(
    core: &Core,
    api_base: &str,
    account: i64,
    pictures: &[PreparedPicture],
    cancel_gen: u64,
    cancel_rx: &mut tokio::sync::watch::Receiver<u64>,
) -> Result<(), MarketError> {
    let client = ApiClient::for_account(core, api_base, account);
    for pic in pictures {
        ensure_market_account(core, Some(account))?;
        check_share_cancelled(cancel_gen)?;
        let headers = [("Content-Type", pic.content_type.to_owned())];
        let response = tokio::select! {
            biased;
            _ = cancel_rx.changed() => {
                return Err(MarketError::invalid("已停止分享"));
            }
            res = client.send_bytes(
                Method::POST,
                "/api/market/pictures",
                &headers,
                Some(pic.bytes.clone()),
                TRANSFER_TIMEOUT,
            ) => res.map_err(map_core_error)?,
        };
        check_share_cancelled(cancel_gen)?;
        if !response.status().is_success() {
            let mut err = parse_error_response(response).await;
            if err.code == MarketErrorCode::LimitReached {
                err.code = MarketErrorCode::RateLimited;
                err.message = "上传的图片太多了，请一小时后再试".into();
                err.retry_after_secs = None;
            }
            return Err(err);
        }
        let value = read_json_value(response).await?;
        if let Some(returned_id) = value
            .get("picture")
            .and_then(|p| p.get("id"))
            .and_then(Value::as_str)
            && returned_id != pic.id
        {
            return Err(MarketError::invalid("服务器返回的图片标识与上传内容不匹配"));
        }
    }
    Ok(())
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
    match kind {
        MarketKind::Theme => {
            let prepared = prepare_share_theme_in(paths, local_id, false)?;
            let content_bytes = prepared.json.len() as u64;
            let max_bytes = kind.max_content_bytes() as u64;
            let light = resolve_theme_editor_preview(&prepared.json, false)
                .map_err(MarketError::invalid)?;
            let dark = resolve_theme_editor_preview(&prepared.json, true)
                .map_err(MarketError::invalid)?;
            Ok(MarketSharePreview {
                kind,
                local_id: local_id.to_owned(),
                default_name: prepared.name,
                removed_own_pictures: prepared.removed_own_pictures,
                has_own_pictures: !prepared.kept_picture_ids.is_empty(),
                content_bytes,
                max_bytes,
                light_preview_json: Some(light),
                dark_preview_json: Some(dark),
                keyboard_preview: None,
            })
        }
        MarketKind::Keyboard => {
            let (content, default_name, removed_own_pictures) =
                prepare_share_content_in(paths, kind, local_id, false)?;
            let content_bytes = content.len() as u64;
            let max_bytes = kind.max_content_bytes() as u64;
            let preview = keyboard_store::preview_keyboard_import(&paths.keyboard_path, &content)
                .map_err(MarketError::invalid)?;
            Ok(MarketSharePreview {
                kind,
                local_id: local_id.to_owned(),
                default_name,
                removed_own_pictures,
                has_own_pictures: false,
                content_bytes,
                max_bytes,
                light_preview_json: None,
                dark_preview_json: None,
                keyboard_preview: Some(preview),
            })
        }
        MarketKind::Scheme => Err(MarketError::invalid("方案分享请使用方案专用接口")),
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
    let mut cancel_rx = SHARE_CANCEL.subscribe();
    let cancel_gen = *cancel_rx.borrow_and_update();

    let name = clean_market_text(name);
    if name.is_empty() || name.chars().count() > 64 {
        return Err(MarketError::invalid("名称长度需为 1–64 个字符"));
    }
    let description = clean_market_text(description);
    if description.chars().count() > 200 {
        return Err(MarketError::invalid("简介不能超过 200 个字符"));
    }
    let Some(account) = account_id(core) else {
        return Err(MarketError::new(
            MarketErrorCode::Unauthorized,
            "请先登录 KeyTao 账号",
        ));
    };

    let (content, upload_pictures) = match kind {
        MarketKind::Theme => {
            let paths_owned = paths.clone();
            let id_owned = local_id.to_owned();
            tokio::task::spawn_blocking(move || {
                prepare_theme_for_upload_in(&paths_owned, &id_owned)
            })
            .await
            .map_err(|e| MarketError::invalid(format!("准备主题图片失败：{e}")))??
        }
        MarketKind::Keyboard => {
            let (content, _, _) = prepare_share_content_in(paths, kind, local_id, true)?;
            (content, Vec::new())
        }
        MarketKind::Scheme => {
            return Err(MarketError::invalid("方案分享请使用方案专用接口"));
        }
    };

    let has_pictures = !upload_pictures.is_empty();
    if has_pictures {
        check_share_cancelled(cancel_gen)?;
        upload_market_pictures(
            core,
            api_base,
            account,
            &upload_pictures,
            cancel_gen,
            &mut cancel_rx,
        )
        .await?;
        check_share_cancelled(cancel_gen)?;
    }

    let body = json!({
        "kind": kind,
        "name": name,
        "description": description,
        "content": content,
    });
    let response = send_authenticated_for_account(
        core,
        api_base,
        account,
        Method::POST,
        "/api/market/items",
        Some(&body),
    )
    .await?;
    if !response.status().is_success() {
        let err = parse_error_response(response).await;
        if err.code == MarketErrorCode::PictureMissing && has_pictures {
            check_share_cancelled(cancel_gen)?;
            upload_market_pictures(
                core,
                api_base,
                account,
                &upload_pictures,
                cancel_gen,
                &mut cancel_rx,
            )
            .await?;
            check_share_cancelled(cancel_gen)?;
            let retry_resp = send_authenticated_for_account(
                core,
                api_base,
                account,
                Method::POST,
                "/api/market/items",
                Some(&body),
            )
            .await?;
            let value = read_json_value(retry_resp).await?;
            return parse_single_market_item(value, "解析分享响应失败");
        }
        return Err(err);
    }
    let value = read_json_value(response).await?;
    parse_single_market_item(value, "解析分享响应失败")
}

// --- Load (preview) & Install ---

pub async fn load(
    core: &Core,
    host: &impl ImeHost,
    item: &MarketItem,
) -> Result<MarketLoadedItem, MarketError> {
    let paths = StorePaths::from_host(host)?;
    let cdn_base = market_cdn_base();
    load_at_with_cdn(core, API_BASE, &cdn_base, &paths, item).await
}

#[cfg(test)]
async fn load_at(
    core: &Core,
    api_base: &str,
    paths: &StorePaths,
    item: &MarketItem,
) -> Result<MarketLoadedItem, MarketError> {
    load_at_with_cdn(core, api_base, api_base, paths, item).await
}

async fn load_at_with_cdn(
    core: &Core,
    api_base: &str,
    cdn_base: &str,
    paths: &StorePaths,
    item: &MarketItem,
) -> Result<MarketLoadedItem, MarketError> {
    validate_item_id(&item.id)?;
    if item.kind == MarketKind::Scheme {
        let expected_hash = normalize_sha256_hex(&item.content_hash)?;
        let (info, from_cache) = load_scheme_info_at(core, api_base, item).await?;
        return Ok(MarketLoadedItem::Scheme(MarketLoadedScheme {
            info,
            content_hash: expected_hash,
            from_cache,
        }));
    }
    let (content, content_hash, from_cache) =
        fetch_verified_content(core, api_base, cdn_base, item, true).await?;
    match item.kind {
        MarketKind::Theme => {
            let allowed_ids: HashSet<String> = item
                .pictures
                .iter()
                .filter(|p| is_custom_picture_id(&p.id))
                .map(|p| p.id.clone())
                .collect();
            let (sanitized, _, referenced_ids) = prepare_incoming_theme_json_with_pictures(
                &content,
                Some(&item.name),
                &allowed_ids,
            )?;
            let light =
                resolve_theme_editor_preview(&sanitized, false).map_err(MarketError::invalid)?;
            let dark =
                resolve_theme_editor_preview(&sanitized, true).map_err(MarketError::invalid)?;
            let picture_cache_dir = (!referenced_ids.is_empty())
                .then(|| preview_picture_cache_dir_for(core).to_string_lossy().into_owned());
            Ok(MarketLoadedItem::Theme(MarketLoadedTheme {
                light_preview_json: light,
                dark_preview_json: dark,
                content_hash,
                from_cache,
                picture_cache_dir,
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
        MarketKind::Scheme => unreachable!(),
    }
}

/// Download and verify market theme pictures into the bounded picture cache
/// (8 MiB `preview/`, 24 MiB `full/`).
/// When `full` is false, fetches only `previewUrl` (<= 256 KiB JPEG) for cards;
/// when `full` is true, fetches `url` (<= 1 MiB JPEG/PNG, SHA-256 verified) for detail views.
/// Reports `changed == true` when this call wrote at least one picture file into the cache.
pub async fn load_pictures(
    core: &Core,
    item: &MarketItem,
    full: bool,
) -> Result<MarketLoadedPictures, MarketError> {
    let cdn_base = market_cdn_base();
    load_pictures_at_with_cdn(core, &cdn_base, item, full).await
}

async fn load_pictures_at_with_cdn(
    core: &Core,
    cdn_base: &str,
    item: &MarketItem,
    full: bool,
) -> Result<MarketLoadedPictures, MarketError> {
    validate_item_id(&item.id)?;
    if item.kind != MarketKind::Theme || item.pictures.is_empty() {
        return Ok(MarketLoadedPictures {
            dir: String::new(),
            changed: false,
        });
    }
    let target_dir = if full {
        full_picture_cache_dir_for(core)
    } else {
        preview_picture_cache_dir_for(core)
    };
    let mut seen = BTreeSet::new();
    let mut changed = false;
    for pic in item.pictures.iter() {
        if seen.len() >= MAX_MARKET_THEME_PICTURES {
            break;
        }
        if !is_custom_picture_id(&pic.id) || !seen.insert(pic.id.as_str()) {
            continue;
        }
        if full {
            match fetch_verified_full_picture(core, cdn_base, None, pic).await {
                Ok((_, _, wrote)) => changed |= wrote,
                Err(error) => {
                    tracing::warn!(%error, picture_id = %pic.id, "Failed to load full market picture");
                }
            }
        } else {
            match fetch_verified_preview_picture(core, cdn_base, pic).await {
                Ok((_, wrote)) => changed |= wrote,
                Err(error) => {
                    tracing::warn!(%error, picture_id = %pic.id, "Failed to load market preview picture");
                }
            }
        }
    }
    if seen.is_empty() {
        return Ok(MarketLoadedPictures {
            dir: String::new(),
            changed: false,
        });
    }
    Ok(MarketLoadedPictures {
        dir: target_dir.to_string_lossy().into_owned(),
        changed,
    })
}

async fn download_verified_scheme_zip(
    core: &Core,
    cdn_base: &str,
    item: &MarketItem,
    expected_hash: &str,
) -> Result<tempfile::NamedTempFile, MarketError> {
    let file_url = validate_market_file_url(item.file_url.as_deref(), cdn_base)?;
    if item.content_bytes == 0 || item.content_bytes > MAX_SCHEME_PACKAGE_BYTES as u64 {
        return Err(if item.content_bytes == 0 {
            MarketError::invalid("方案包大小无效")
        } else {
            MarketError::too_large("方案包超过 30 MB 上限")
        });
    }

    let mut progress = CloudTransferProgress {
        direction: "download".into(),
        scheme_key: item.id.clone(),
        bytes_transferred: 0,
        total_bytes: item.content_bytes,
    };
    core.emit(crate::CoreEvent::CloudTransferProgress(progress.clone()));

    let client = build_client_with_redirects(core, false).map_err(MarketError::invalid)?;
    let response = client
        .get(file_url)
        .timeout(TRANSFER_TIMEOUT)
        .send()
        .await
        .map_err(|_| MarketError::offline("网络不可用，请检查网络连接"))?;
    if response.status().is_redirection() {
        return Err(MarketError::invalid("文件下载地址不允许重定向"));
    }
    if !response.status().is_success() {
        return Err(parse_error_response(response).await);
    }
    let declared_bytes = item.content_bytes;
    if response
        .content_length()
        .is_some_and(|len| len > declared_bytes)
    {
        return Err(if response
            .content_length()
            .is_some_and(|len| len > MAX_SCHEME_PACKAGE_BYTES as u64)
        {
            MarketError::too_large("方案包超过 30 MB 上限")
        } else {
            MarketError::invalid("方案包校验失败，哈希或大小不匹配")
        });
    }

    let cache_dir = core.env().cache_dir.clone();
    fs::create_dir_all(&cache_dir).map_err(|e| MarketError::invalid(e.to_string()))?;
    let mut temp_zip = tempfile::Builder::new()
        .prefix(".market-scheme-")
        .suffix(".zip")
        .tempfile_in(&cache_dir)
        .map_err(|e| MarketError::invalid(e.to_string()))?;

    let mut digest = Sha256::new();
    let mut stream = response.bytes_stream();
    while let Some(next_chunk) = tokio::time::timeout(REQUEST_TIMEOUT, stream.next())
        .await
        .map_err(|_| MarketError::offline("下载超时，请重试"))?
    {
        let chunk = next_chunk.map_err(|_| MarketError::offline("网络连接中断，请重试"))?;
        let next_total = progress.bytes_transferred.saturating_add(chunk.len() as u64);
        if next_total > declared_bytes {
            return Err(if next_total > MAX_SCHEME_PACKAGE_BYTES as u64 {
                MarketError::too_large("方案包超过 30 MB 上限")
            } else {
                MarketError::invalid("方案包校验失败，哈希或大小不匹配")
            });
        }
        temp_zip
            .as_file_mut()
            .write_all(&chunk)
            .map_err(|e| MarketError::invalid(format!("写入临时方案包失败：{e}")))?;
        digest.update(&chunk);
        progress.bytes_transferred = next_total;
        core.emit(crate::CoreEvent::CloudTransferProgress(progress.clone()));
    }
    temp_zip
        .as_file_mut()
        .flush()
        .map_err(|e| MarketError::invalid(format!("刷新临时方案包失败：{e}")))?;

    let actual_hash = format!("{:x}", digest.finalize());
    if progress.bytes_transferred != item.content_bytes || actual_hash != expected_hash {
        return Err(MarketError::invalid("方案包校验失败，哈希或大小不匹配"));
    }
    Ok(temp_zip)
}

pub async fn install(
    core: &Core,
    host: &impl ImeHost,
    item: &MarketItem,
) -> Result<MarketInstallResult, MarketError> {
    let paths = StorePaths::from_host(host)?;
    let cdn_base = market_cdn_base();
    install_at_with_notifier(core, &cdn_base, &paths, item, |theme_path| {
        crate::cloud_items::notify_mobile_dir(host, theme_path);
    })
    .await
}

#[cfg(test)]
async fn install_at(
    core: &Core,
    cdn_base: &str,
    paths: &StorePaths,
    item: &MarketItem,
) -> Result<MarketInstallResult, MarketError> {
    install_at_with_notifier(core, cdn_base, paths, item, |_| {}).await
}

async fn install_at_with_notifier(
    core: &Core,
    cdn_base: &str,
    paths: &StorePaths,
    item: &MarketItem,
    notify_mobile: impl FnOnce(&Path),
) -> Result<MarketInstallResult, MarketError> {
    validate_item_id(&item.id)?;
    if !item.kind.is_supported_format_version(item.format_version) {
        return Err(MarketError::needs_app_update());
    }
    let expected_hash = normalize_sha256_hex(&item.content_hash)?;
    if item.content_bytes > item.kind.max_content_bytes() as u64 {
        return Err(MarketError::too_large("内容体积超出限制"));
    }
    // Validate CDN fileUrl up front before acquiring locks or doing work.
    validate_market_file_url(item.file_url.as_deref(), cdn_base)?;

    let _install_guard = INSTALL_LOCK.lock().await;

    if let Some((local_id, local_name)) =
        find_live_installed_item(core, paths, &item.id, item.kind, &expected_hash)?
    {
        if let Err(error) = update_local_state(core, |state| {
            state.installed.insert(
                item.id.clone(),
                InstalledMarketItem {
                    kind: item.kind,
                    local_id: local_id.clone(),
                    content_hash: expected_hash.clone(),
                    report_pending: true,
                },
            );
        }) {
            tracing::warn!(%error, id = %item.id, "Failed to mark pending market download report");
        }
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

    if item.kind == MarketKind::Scheme {
        let temp_zip = download_verified_scheme_zip(core, cdn_base, item, &expected_hash).await?;
        let item_declares_scripts = item.scheme.as_ref().is_some_and(|s| s.has_scripts);
        let item_id = item.id.clone();
        let item_name = item.name.clone();
        let item_version = item.scheme.as_ref().and_then(|s| s.version.clone());
        // Single-reader inspection + extraction + library import off the async executor:
        // whatever `inspect_and_extract_market_zip` did not see cannot reach the library.
        let run_import = move |import_core: &Core| -> Result<(String, String), MarketError> {
            let cache_dir = import_core.env().cache_dir.clone();
            fs::create_dir_all(&cache_dir).map_err(|e| MarketError::invalid(e.to_string()))?;
            let stage = tempfile::Builder::new()
                .prefix(".market-extract-")
                .tempdir_in(&cache_dir)
                .map_err(|e| MarketError::invalid(format!("创建临时解压目录失败：{e}")))?;

            let zip_info =
                scheme_info::inspect_and_extract_market_zip(temp_zip.path(), stage.path())?;
            if !item_declares_scripts && zip_info.has_scripts {
                return Err(MarketError::invalid(
                    "方案包包含未声明的 Lua 脚本，已拒绝安装",
                ));
            }

            let display_name = {
                let cleaned = clean_market_text(&item_name);
                if cleaned.is_empty() {
                    zip_info
                        .schemas
                        .first()
                        .map(|s| s.name.clone())
                        .unwrap_or_else(|| item_id.clone())
                } else {
                    cleaned
                }
            };
            let version = item_version
                .or_else(|| zip_info.schemas.first().and_then(|s| s.version.clone()));
            let slug_hint = zip_info.schemas.first().map(|s| s.id.clone());
            let origin = format!("market:{item_id}");
            let local_id = crate::packages::import_market_scheme_from_stage(
                import_core,
                stage.path(),
                &display_name,
                version.as_deref(),
                &origin,
                slug_hint.as_deref(),
            )
            .map_err(map_core_error)?;
            Ok((local_id, display_name))
        };
        let (local_id, display_name) = if let Some(import_core) = core.self_ref.upgrade() {
            tokio::task::spawn_blocking(move || run_import(&import_core))
                .await
                .map_err(|e| MarketError::invalid(format!("安装方案压缩包失败：{e}")))??
        } else {
            run_import(core)?
        };

        let state_write = update_local_state(core, |state| {
            state.installed.insert(
                item.id.clone(),
                InstalledMarketItem {
                    kind: MarketKind::Scheme,
                    local_id: local_id.clone(),
                    content_hash: expected_hash.clone(),
                    report_pending: true,
                },
            );
        });
        if let Err(err) = state_write {
            let _ = PackageStore::new(core).remove(&local_id);
            return Err(err);
        }
        return Ok(MarketInstallResult {
            item_id: item.id.clone(),
            kind: MarketKind::Scheme,
            local_id,
            local_name: display_name,
            disposition: "imported".into(),
            content_hash: expected_hash,
            warnings: Vec::new(),
        });
    }

    let (content, content_hash, _) =
        fetch_verified_content(core, API_BASE, cdn_base, item, false).await?;
    let mut created_images: Vec<PathBuf> = Vec::new();
    let mut installed_theme_pictures = false;
    let (local_id, local_name, disposition, warnings) = match item.kind {
        MarketKind::Theme => {
            if item.pictures.iter().any(|pic| !is_custom_picture_id(&pic.id)) {
                return Err(MarketError::invalid("主题图片信息无效"));
            }
            let mut picture_map: BTreeMap<&str, &MarketPicture> = BTreeMap::new();
            for pic in &item.pictures {
                validate_market_picture_url(pic.url.as_deref(), cdn_base)?;
                picture_map.entry(pic.id.as_str()).or_insert(pic);
            }
            let allowed_ids: HashSet<String> =
                picture_map.keys().map(|id| (*id).to_owned()).collect();
            let (sanitized, has_bundled, referenced_ids) =
                prepare_incoming_theme_json_with_pictures(
                    &content,
                    Some(&item.name),
                    &allowed_ids,
                )?;
            if referenced_ids.len() > MAX_MARKET_THEME_PICTURES {
                return Err(MarketError::invalid(format!(
                    "主题自定义图片数量超过 {MAX_MARKET_THEME_PICTURES} 张上限"
                )));
            }
            let mut verified_images: Vec<(String, String, Vec<u8>)> =
                Vec::with_capacity(referenced_ids.len());
            for pic_id in &referenced_ids {
                let pic = picture_map
                    .get(pic_id.as_str())
                    .ok_or_else(|| MarketError::invalid("主题图片信息缺失"))?;
                let (ext, bytes, _) =
                    fetch_verified_full_picture(core, cdn_base, Some(&paths.theme_path), pic)
                        .await?;
                verified_images.push((pic_id.clone(), ext, bytes));
            }
            if has_bundled {
                theme_library::install_theme_backgrounds(&paths.theme_path)
                    .map_err(MarketError::invalid)?;
            }
            if !verified_images.is_empty() {
                created_images = crate::cloud_items::archive::install_theme_images(
                    &paths.theme_path,
                    &verified_images,
                )
                .map_err(map_core_error)?;
                installed_theme_pictures = true;
            }
            let imported = match theme_store::import_theme(&paths.theme_path, &sanitized, false) {
                Ok(imported) => imported,
                Err(err) => {
                    crate::cloud_items::archive::remove_created_theme_images(&created_images);
                    return Err(MarketError::invalid(err));
                }
            };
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
        MarketKind::Scheme => unreachable!(),
    };
    let state_write = update_local_state(core, |state| {
        state.installed.insert(
            item.id.clone(),
            InstalledMarketItem {
                kind: item.kind,
                local_id: local_id.clone(),
                content_hash: content_hash.clone(),
                report_pending: true,
            },
        );
    });
    if let Err(err) = state_write {
        crate::cloud_items::archive::remove_created_theme_images(&created_images);
        if disposition != "alreadyInstalled" {
            match item.kind {
                MarketKind::Theme => {
                    let _ = theme_store::delete_theme(&paths.theme_path, &local_id);
                }
                MarketKind::Keyboard => {
                    let _ = keyboard_store::delete_keyboard(&paths.keyboard_path, &local_id);
                }
                MarketKind::Scheme => {
                    let _ = PackageStore::new(core).remove(&local_id);
                }
            }
        }
        return Err(err);
    }
    if installed_theme_pictures {
        notify_mobile(&paths.theme_path);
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
