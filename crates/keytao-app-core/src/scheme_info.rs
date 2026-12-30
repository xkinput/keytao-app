//! Rime scheme package inspection, Information JSON generation/validation,
//! user-data exclusion, and deterministic ZIP building for the online market.

use crate::{
    Core, CoreError,
    market::{MarketError, clean_market_text},
    package_store::PackageStore,
};
use serde::{Deserialize, Serialize};
use serde_yaml::Value as YamlValue;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    fs,
    io::{self, BufReader, Read, Seek, SeekFrom, Write},
    path::{Path, PathBuf},
};

pub const SCHEME_INFO_VERSION: u32 = 1;
pub const MAX_SCHEME_INFO_BYTES: usize = 64 * 1024;
pub const MAX_SCHEME_PACKAGE_BYTES: usize = 30 * 1024 * 1024;
pub const MAX_SCHEME_FILES: usize = 10_000;
pub const MAX_SCHEME_EXPANDED_BYTES: u64 = 512 * 1024 * 1024;
pub const MAX_SCHEME_ENTRY_COUNT: u64 = 100_000_000;
pub const MAX_EXCLUDED_PREVIEW_FILES: usize = 50;

const MAX_SCHEMAS: usize = 50;
const MAX_SCHEMA_ID_LEN: usize = 64;
const MAX_SCHEMA_NAME_CHARS: usize = 100;
const MAX_SCHEMA_VERSION_CHARS: usize = 40;
const MAX_SCHEMA_AUTHORS: usize = 20;
const MAX_SCHEMA_AUTHOR_CHARS: usize = 100;
const MAX_SCHEMA_DESCRIPTION_CHARS: usize = 500;
const MAX_SCHEMA_SWITCHES: usize = 40;
const MIN_SWITCH_STATES: usize = 2;
const MAX_SWITCH_STATES: usize = 12;
const MAX_SWITCH_STATE_CHARS: usize = 40;
const MIN_PAGE_SIZE: u32 = 1;
const MAX_PAGE_SIZE: u32 = 100;
const MAX_REVERSE_LOOKUP: usize = 10;
const MAX_REVERSE_LOOKUP_CHARS: usize = 40;
const MAX_DEPENDENCIES: usize = 40;
const MAX_LISTED_FILES: usize = 200;
const MAX_YAML_INSPECT_BYTES: usize = 4 * 1024 * 1024;
const MAX_TOTAL_YAML_INSPECT_BYTES: usize = 16 * 1024 * 1024;
const MAX_DICT_HEADER_SAMPLE_BYTES: usize = 64 * 1024;
const MAX_OPENCC_CONFIG_BYTES: usize = 1024 * 1024;
const MAX_LUA_REF_SCAN_BYTES: usize = 1024 * 1024;
const MAX_INCLUDE_DEPTH: usize = 8;
const MAX_YAML_RESOLVE_NODES: usize = 20_000;
const MAX_ZIP_RAW_ENTRIES: usize = MAX_SCHEME_FILES * 2;
const MAX_WRAPPER_UNWRAP_DEPTH: usize = 3;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SchemeInfo {
    pub version: u32,
    pub schemas: Vec<SchemeSchemaInfo>,
    pub entry_count: u64,
    pub has_scripts: bool,
    pub files: Vec<SchemeFileInfo>,
    pub file_count: u32,
    pub total_bytes: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SchemeSchemaInfo {
    pub id: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub authors: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub switches: Vec<Vec<String>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub page_size: Option<u32>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub reverse_lookup: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub dependencies: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SchemeFileInfo {
    pub name: String,
    pub size: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MarketSchemeSummary {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author: Option<String>,
    #[serde(default)]
    pub schema_count: u32,
    #[serde(default)]
    pub entry_count: u64,
    #[serde(default)]
    pub has_scripts: bool,
}

impl SchemeInfo {
    pub fn summary(&self) -> MarketSchemeSummary {
        let main = self.schemas.first();
        let version = main
            .and_then(|s| s.version.clone())
            .filter(|v| !v.is_empty());
        let author = main
            .and_then(|s| s.authors.first().cloned())
            .filter(|a| !a.is_empty());
        MarketSchemeSummary {
            version,
            author,
            schema_count: self.schemas.len() as u32,
            entry_count: self.entry_count,
            has_scripts: self.has_scripts,
        }
    }

    /// Serialize to compact JSON guaranteed to be `<= MAX_SCHEME_INFO_BYTES` (64 KiB).
    pub fn to_bounded_json(&self) -> Result<String, MarketError> {
        let mut info = self.clone();
        info.enforce_limits()?;
        let mut json = serde_json::to_string(&info)
            .map_err(|e| MarketError::invalid(format!("序列化方案信息失败：{e}")))?;
        if json.len() <= MAX_SCHEME_INFO_BYTES {
            return Ok(json);
        }

        // Progressive shortening: shrink listed files first (fileCount/totalBytes stay exact).
        while json.len() > MAX_SCHEME_INFO_BYTES && !info.files.is_empty() {
            let next_len = info.files.len() / 2;
            info.files.truncate(next_len);
            json = serde_json::to_string(&info)
                .map_err(|e| MarketError::invalid(format!("序列化方案信息失败：{e}")))?;
        }
        if json.len() <= MAX_SCHEME_INFO_BYTES {
            return Ok(json);
        }

        // Next shorten descriptions, switches, reverse_lookup, authors, dependencies.
        for max_desc in [200usize, 80, 0] {
            if json.len() <= MAX_SCHEME_INFO_BYTES {
                break;
            }
            for schema in &mut info.schemas {
                if max_desc == 0 {
                    schema.description = None;
                } else if let Some(desc) = schema.description.as_mut() {
                    *desc = truncate_chars(desc, max_desc);
                }
            }
            json = serde_json::to_string(&info)
                .map_err(|e| MarketError::invalid(format!("序列化方案信息失败：{e}")))?;
        }
        if json.len() > MAX_SCHEME_INFO_BYTES {
            for schema in &mut info.schemas {
                schema.switches.truncate(8);
                schema.authors.truncate(4);
                schema.reverse_lookup.truncate(4);
                schema.dependencies.truncate(8);
            }
            json = serde_json::to_string(&info)
                .map_err(|e| MarketError::invalid(format!("序列化方案信息失败：{e}")))?;
        }
        while json.len() > MAX_SCHEME_INFO_BYTES && info.schemas.len() > 1 {
            info.schemas.pop();
            json = serde_json::to_string(&info)
                .map_err(|e| MarketError::invalid(format!("序列化方案信息失败：{e}")))?;
        }
        if json.len() > MAX_SCHEME_INFO_BYTES {
            return Err(MarketError::too_large("方案信息超过 64 KiB 上限"));
        }
        Ok(json)
    }

    fn enforce_limits(&mut self) -> Result<(), MarketError> {
        self.version = SCHEME_INFO_VERSION;
        self.entry_count = self.entry_count.min(MAX_SCHEME_ENTRY_COUNT);
        self.schemas.truncate(MAX_SCHEMAS);
        for schema in &mut self.schemas {
            schema.name = truncate_chars(&clean_inline_text(&schema.name), MAX_SCHEMA_NAME_CHARS);
            if schema.name.is_empty() {
                schema.name = schema.id.clone();
            }
            schema.version = schema
                .version
                .as_deref()
                .map(|v| truncate_chars(&clean_inline_text(v), MAX_SCHEMA_VERSION_CHARS))
                .filter(|v| !v.is_empty());
            schema.authors = dedup_capped(
                schema
                    .authors
                    .iter()
                    .map(|a| truncate_chars(&clean_inline_text(a), MAX_SCHEMA_AUTHOR_CHARS))
                    .filter(|a| !a.is_empty()),
                MAX_SCHEMA_AUTHORS,
            );
            schema.description = schema
                .description
                .as_deref()
                .map(|d| truncate_chars(&clean_inline_text(d), MAX_SCHEMA_DESCRIPTION_CHARS))
                .filter(|d| !d.is_empty());
            let mut cleaned_switches = Vec::new();
            for states in &schema.switches {
                let mut labels: Vec<String> = states
                    .iter()
                    .map(|s| truncate_chars(&clean_inline_text(s), MAX_SWITCH_STATE_CHARS))
                    .filter(|s| !s.is_empty())
                    .take(MAX_SWITCH_STATES)
                    .collect();
                if labels.len() >= MIN_SWITCH_STATES {
                    labels.truncate(MAX_SWITCH_STATES);
                    cleaned_switches.push(labels);
                    if cleaned_switches.len() >= MAX_SCHEMA_SWITCHES {
                        break;
                    }
                }
            }
            schema.switches = cleaned_switches;
            schema.page_size = schema
                .page_size
                .filter(|&n| (MIN_PAGE_SIZE..=MAX_PAGE_SIZE).contains(&n));
            schema.reverse_lookup = dedup_capped(
                schema
                    .reverse_lookup
                    .iter()
                    .map(|r| truncate_chars(&clean_inline_text(r), MAX_REVERSE_LOOKUP_CHARS))
                    .filter(|r| !r.is_empty()),
                MAX_REVERSE_LOOKUP,
            );
            schema.dependencies = dedup_capped(
                schema
                    .dependencies
                    .iter()
                    .map(|d| clean_inline_text(d))
                    .filter(|d| is_valid_schema_id(d)),
                MAX_DEPENDENCIES,
            );
        }
        self.schemas.retain(|s| is_valid_schema_id(&s.id));
        if self.schemas.is_empty() {
            return Err(MarketError::invalid("方案包中未找到有效的 .schema.yaml 方案"));
        }
        self.files
            .sort_by(|a, b| b.size.cmp(&a.size).then_with(|| a.name.cmp(&b.name)));
        self.files.truncate(MAX_LISTED_FILES);
        Ok(())
    }
}

/// Strictly validate an incoming scheme Information JSON against all contract limits.
pub fn validate_scheme_info_json(raw: &str) -> Result<SchemeInfo, MarketError> {
    if raw.len() > MAX_SCHEME_INFO_BYTES {
        return Err(MarketError::too_large("方案信息超过 64 KiB 上限"));
    }
    let json_val: serde_json::Value =
        serde_json::from_str(raw).map_err(|_| MarketError::invalid("方案信息不是有效的 JSON"))?;
    if json_container_depth(&json_val) > 8 {
        return Err(MarketError::invalid("方案信息 JSON 嵌套层数超出限制"));
    }
    keytao_theme::share::validate_nfc_unique_keys(&json_val).map_err(MarketError::invalid)?;
    let info: SchemeInfo = serde_json::from_value(json_val)
        .map_err(|_| MarketError::invalid("方案信息格式无效或包含未知字段"))?;
    if info.version > SCHEME_INFO_VERSION {
        return Err(MarketError::needs_app_update());
    }
    if info.version != SCHEME_INFO_VERSION {
        return Err(MarketError::invalid("不支持的方案信息格式版本"));
    }
    if info.schemas.is_empty() || info.schemas.len() > MAX_SCHEMAS {
        return Err(MarketError::invalid("方案数量超出限制（需为 1–50 个）"));
    }
    if info.entry_count > MAX_SCHEME_ENTRY_COUNT {
        return Err(MarketError::invalid("词条数量超出限制"));
    }
    if info.file_count as usize > MAX_SCHEME_FILES {
        return Err(MarketError::invalid("方案文件数超出 10,000 上限"));
    }
    if info.total_bytes > MAX_SCHEME_EXPANDED_BYTES {
        return Err(MarketError::invalid("方案解压总大小超出 512 MiB 上限"));
    }
    if info.files.len() > MAX_LISTED_FILES {
        return Err(MarketError::invalid("文件列表超出 200 条上限"));
    }
    for file in &info.files {
        if file.name.is_empty() || file.name.chars().count() > 512 {
            return Err(MarketError::invalid("方案文件名无效"));
        }
    }
    for schema in &info.schemas {
        if !is_valid_schema_id(&schema.id) {
            return Err(MarketError::invalid("方案 ID 格式无效"));
        }
        if schema.name.is_empty() || schema.name.chars().count() > MAX_SCHEMA_NAME_CHARS {
            return Err(MarketError::invalid("方案名称无效或超出长度限制"));
        }
        if let Some(ref v) = schema.version
            && v.chars().count() > MAX_SCHEMA_VERSION_CHARS
        {
            return Err(MarketError::invalid("方案版本号超出长度限制"));
        }
        if schema.authors.len() > MAX_SCHEMA_AUTHORS
            || schema
                .authors
                .iter()
                .any(|a| a.is_empty() || a.chars().count() > MAX_SCHEMA_AUTHOR_CHARS)
        {
            return Err(MarketError::invalid("方案作者列表超出限制"));
        }
        if let Some(ref desc) = schema.description
            && desc.chars().count() > MAX_SCHEMA_DESCRIPTION_CHARS
        {
            return Err(MarketError::invalid("方案描述超出长度限制"));
        }
        if schema.switches.len() > MAX_SCHEMA_SWITCHES {
            return Err(MarketError::invalid("方案开关数量超出限制"));
        }
        for states in &schema.switches {
            if !(MIN_SWITCH_STATES..=MAX_SWITCH_STATES).contains(&states.len())
                || states
                    .iter()
                    .any(|s| s.is_empty() || s.chars().count() > MAX_SWITCH_STATE_CHARS)
            {
                return Err(MarketError::invalid("方案开关状态列表无效"));
            }
        }
        if let Some(ps) = schema.page_size
            && !(MIN_PAGE_SIZE..=MAX_PAGE_SIZE).contains(&ps)
        {
            return Err(MarketError::invalid("候选数 pageSize 超出限制"));
        }
        if schema.reverse_lookup.len() > MAX_REVERSE_LOOKUP
            || schema
                .reverse_lookup
                .iter()
                .any(|r| r.is_empty() || r.chars().count() > MAX_REVERSE_LOOKUP_CHARS)
        {
            return Err(MarketError::invalid("反查列表超出限制"));
        }
        if schema.dependencies.len() > MAX_DEPENDENCIES
            || schema.dependencies.iter().any(|d| !is_valid_schema_id(d))
        {
            return Err(MarketError::invalid("依赖方案列表无效"));
        }
    }
    Ok(info)
}

fn has_windows_illegal_filename_char(segment: &str) -> bool {
    segment
        .bytes()
        .any(|b| matches!(b, b'<' | b'>' | b'"' | b'|' | b'?' | b'*'))
}

fn is_windows_reserved_device_name(segment: &str) -> bool {
    let stem = segment
        .split('.')
        .next()
        .unwrap_or(segment)
        .trim_end_matches(' ');
    matches!(
        stem.to_ascii_lowercase().as_str(),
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
            | "com\u{00b9}"
            | "com\u{00b2}"
            | "com\u{00b3}"
            | "lpt1"
            | "lpt2"
            | "lpt3"
            | "lpt4"
            | "lpt5"
            | "lpt6"
            | "lpt7"
            | "lpt8"
            | "lpt9"
            | "lpt\u{00b9}"
            | "lpt\u{00b2}"
            | "lpt\u{00b3}"
    )
}

/// Strict path check for market packages (both sharing and installing):
/// enforces `validate_relative` plus Windows illegal filename characters and reserved device names.
pub(crate) fn validate_market_relative(relative: &str) -> Result<(), MarketError> {
    crate::packages::validate_relative(relative)
        .map_err(|_| MarketError::invalid(format!("方案包包含不安全路径：{relative}")))?;
    if relative.split('/').any(has_windows_illegal_filename_char) {
        return Err(MarketError::invalid(format!(
            "方案包包含 Windows 不允许的文件名字符：{relative}"
        )));
    }
    if relative.split('/').any(is_windows_reserved_device_name) {
        return Err(MarketError::invalid(format!(
            "方案包包含 Windows 系统保留文件名：{relative}"
        )));
    }
    Ok(())
}

fn nfc_normalize(text: &str) -> String {
    if text.is_ascii() {
        return text.to_owned();
    }
    keytao_theme::share::canonical_json(&serde_json::Value::String(text.to_owned()))
        .ok()
        .and_then(|json| serde_json::from_str::<String>(&json).ok())
        .unwrap_or_else(|| text.to_owned())
}

/// Cross-platform collision key for market packages: Unicode NFC + full Unicode lowercase + NFC.
pub(crate) fn market_collision_key(relative: &str) -> String {
    if relative.is_ascii() {
        return relative.to_ascii_lowercase();
    }
    nfc_normalize(&nfc_normalize(relative).to_lowercase())
}

fn is_frontend_config_name(file_name: &str) -> bool {
    if matches!(
        file_name,
        "rime.yaml" | "rime.yml" | "rime.conf" | "profile"
    ) || file_name.ends_with(".trime.yaml")
        || file_name.ends_with(".trime.yml")
    {
        return true;
    }
    for prefix in [
        "squirrel",
        "weasel",
        "hamster",
        "trime",
        "ibus_rime",
        "ibus-rime",
        "fcitx",
        "yuanshu",
        "cang",
        "hallelujah",
    ] {
        if let Some(rest) = file_name.strip_prefix(prefix)
            && (rest.is_empty()
                || rest.starts_with(['.', '-', '_'])
                || rest.as_bytes()[0].is_ascii_digit())
        {
            return true;
        }
    }
    false
}

fn is_rime_glog_name(file_name: &str) -> bool {
    (file_name.starts_with("rime.")
        || file_name.starts_with("squirrel.")
        || file_name.starts_with("weasel."))
        && (file_name.contains(".info")
            || file_name.contains(".warning")
            || file_name.contains(".error")
            || file_name.contains(".fatal"))
}

fn is_database_file(lower: &str, file_name: &str) -> bool {
    file_name.ends_with(".ldb")
        || file_name.ends_with(".sst")
        || file_name.ends_with(".kct")
        || file_name.ends_with(".sqlite")
        || file_name.ends_with(".sqlite3")
        || file_name.ends_with(".db-wal")
        || file_name.ends_with(".db-shm")
        || file_name.ends_with(".mdb")
        || file_name.ends_with(".lmdb")
        || (file_name.ends_with(".db") && !lower.starts_with("lua/"))
        || matches!(
            file_name,
            "current" | "lock" | "log" | "log.old" | "predict.db" | "history.db" | "thumbs.db"
        )
        || file_name.starts_with("manifest-")
}

fn matches_excluded_user_dict(
    lower: &str,
    file_name: &str,
    excluded_user_dicts: &BTreeSet<String>,
) -> bool {
    if excluded_user_dicts.is_empty() {
        return false;
    }
    if excluded_user_dicts.contains(lower) {
        return true;
    }
    for ud in excluded_user_dicts {
        if !ud.contains('/') && file_name == ud {
            return true;
        }
        // Only apply directory-prefix matching to `.userdb` directories, never bare stems
        // (so `user_dict: demo` never drops a dictionary folder `demo/base.dict.yaml`).
        if ud.ends_with(".userdb") && lower.starts_with(&format!("{ud}/")) {
            return true;
        }
    }
    false
}

/// Hard denylist of files that must ALWAYS be dropped from a shared market scheme ZIP.
/// Top-level runtime/build/sync/log directories and front-end configs never reach into `lua/*.lua`.
fn is_always_excluded_from_market_share(
    relative: &str,
    excluded_user_dicts: &BTreeSet<String>,
) -> bool {
    let lower = relative.to_ascii_lowercase();
    let file_name = lower.rsplit('/').next().unwrap_or(&lower);
    let top = lower.split('/').next().unwrap_or(&lower);
    let is_lua_code =
        lower.starts_with("lua/") && (lower.ends_with(".lua") || lower.ends_with(".luac"));

    if matches!(
        top,
        "build"
            | "sync"
            | "log"
            | "logs"
            | "userdb"
            | "__macosx"
            | "backup"
            | "backups"
            | "trime_themes"
    ) || lower.split('/').any(|part| {
        matches!(
            part,
            "__macosx"
                | "installation.yaml"
                | "installation.custom.yaml"
                | "user.yaml"
                | "auth-tokens.json"
                | "app-state.json"
                | "system volume information"
                | "$recycle.bin"
                | "thumbs.db"
                | "desktop.ini"
        ) || part.contains(".userdb")
            || part.contains(".leveldb")
            || part.starts_with(".keytao-")
            || part.contains(".broken-")
            || part.starts_with('.')
    }) || (!is_lua_code && is_frontend_config_name(file_name))
        || file_name.ends_with(".log")
        || file_name.contains(".log.")
        || is_rime_glog_name(file_name)
        || is_database_file(&lower, file_name)
        || (file_name.starts_with("custom_phrase")
            && (file_name.ends_with(".txt")
                || file_name.ends_with(".dict.yaml")
                || file_name.ends_with(".dict.yml")))
        || matches!(
            file_name,
            "user.dict.yaml"
                | "user.dict.yml"
                | "user.txt"
                | "user_dict.txt"
                | "keytao.user.remove.txt"
                | ".nomedia"
        )
        || file_name.ends_with(".user.dict.yaml")
        || file_name.ends_with("_user.dict.yaml")
        || file_name.ends_with(".user.dict.yml")
        || file_name.ends_with("_user.dict.yml")
        || file_name.ends_with(".user.yaml")
        || file_name.ends_with(".user.yml")
        || file_name.ends_with("_user.txt")
        || matches_excluded_user_dict(&lower, file_name, excluded_user_dicts)
    {
        return true;
    }
    false
}

/// Returns `true` if a file path represents user data, front-end config, or build/runtime
/// artifacts that must never be packed into a shared market scheme ZIP.
pub fn is_excluded_from_market_share(relative: &str) -> bool {
    let lower = relative.to_ascii_lowercase();
    if is_always_excluded_from_market_share(relative, &BTreeSet::new()) {
        return true;
    }
    !lower.contains('/')
        && (lower.ends_with(".custom.yaml") || lower.ends_with(".custom.yml"))
        && lower != "default.custom.yaml"
        && lower != "default-custom.yaml"
}

fn is_root_doc_or_license(file_name: &str) -> bool {
    let ext_ok = match file_name.rsplit_once('.') {
        Some((_, ext)) => matches!(ext, "txt" | "md" | "rst"),
        None => true,
    };
    if !ext_ok {
        return false;
    }
    file_name == "source.txt"
        || file_name.starts_with("readme")
        || file_name.starts_with("license")
        || file_name.starts_with("copying")
        || file_name.starts_with("notice")
        || file_name.starts_with("authors")
        || file_name.starts_with("copyright")
        || file_name.starts_with("changelog")
        || file_name.starts_with("apache-")
        || file_name.starts_with("gpl-")
        || file_name.starts_with("lgpl-")
        || file_name.starts_with("mit")
        || file_name.ends_with("-authors")
        || file_name.contains("license")
}

fn is_root_logo(file_name: &str, root_schema_ids: &BTreeSet<String>) -> bool {
    let Some((stem, ext)) = file_name.rsplit_once('.') else {
        return false;
    };
    ext == "ico"
        || (matches!(ext, "png" | "svg")
            && (stem == "logo"
                || root_schema_ids
                    .iter()
                    .any(|id| id.eq_ignore_ascii_case(stem))))
}

fn normalize_ref_token(raw: &str) -> Option<String> {
    let cleaned = raw
        .trim()
        .trim_matches('"')
        .trim_matches('\'')
        .replace('\\', "/");
    let cleaned = cleaned.trim_start_matches("./").trim();
    if cleaned.is_empty() || cleaned.contains("..") || cleaned.starts_with('/') {
        return None;
    }
    Some(cleaned.to_ascii_lowercase())
}

fn insert_user_dict_patterns(raw: &str, out: &mut BTreeSet<String>) {
    let Some(norm) = normalize_ref_token(raw) else {
        return;
    };
    out.insert(norm.clone());
    if !norm.ends_with(".txt") {
        out.insert(format!("{norm}.txt"));
    }
    if !norm.ends_with(".userdb") {
        out.insert(format!("{norm}.userdb"));
    }
}

fn normalize_opencc_ref(raw: &str) -> Vec<String> {
    let cleaned = raw
        .trim()
        .trim_matches('"')
        .trim_matches('\'')
        .replace('\\', "/");
    let cleaned = cleaned.trim_start_matches("./").trim();
    if cleaned.is_empty() || cleaned.starts_with('/') {
        return Vec::new();
    }
    let lower = cleaned.to_ascii_lowercase();
    if let Some(rest) = lower.strip_prefix("../") {
        if rest.is_empty() || rest.contains("..") {
            return Vec::new();
        }
        return vec![rest.to_owned()];
    }
    if lower.contains("..") {
        return Vec::new();
    }
    if lower.contains('/') {
        vec![lower.clone(), format!("opencc/{lower}")]
    } else {
        vec![format!("opencc/{lower}"), lower]
    }
}

fn push_yaml_target_candidates(raw: &str, preset: bool, out: &mut Vec<String>) {
    let trimmed = raw.trim().trim_end_matches('?');
    let file_part = if preset {
        trimmed
    } else {
        match trimmed.split_once(':') {
            Some((id, _)) if !id.is_empty() => id,
            None if trimmed.ends_with(".yaml") || trimmed.ends_with(".yml") => trimmed,
            _ => return,
        }
    };
    let Some(norm) = normalize_ref_token(file_part) else {
        return;
    };
    if norm.ends_with(".yaml") || norm.ends_with(".yml") {
        out.push(norm);
    } else if norm.ends_with(".schema") {
        out.push(format!("{norm}.yaml"));
    } else if preset {
        out.push(format!("{norm}.yaml"));
        out.push(format!("{norm}.yml"));
        out.push(format!("{norm}.symbols.yaml"));
    } else {
        out.push(format!("{norm}.yaml"));
        out.push(format!("{norm}.yml"));
        out.push(format!("{norm}.schema.yaml"));
    }
}

fn collect_yaml_target_refs(value: &YamlValue, preset: bool, out: &mut Vec<String>) {
    match value {
        YamlValue::String(s) => push_yaml_target_candidates(s, preset, out),
        YamlValue::Sequence(items) => {
            for item in items {
                collect_yaml_target_refs(item, preset, out);
            }
        }
        YamlValue::Tagged(t) => collect_yaml_target_refs(&t.value, preset, out),
        _ => {}
    }
}

fn collect_str_list(value: &YamlValue, out: &mut Vec<String>) {
    match value {
        YamlValue::String(s) => out.push(s.clone()),
        YamlValue::Sequence(items) => {
            for item in items {
                if let Some(s) = item.as_str() {
                    out.push(s.to_owned());
                }
            }
        }
        YamlValue::Tagged(t) => collect_str_list(&t.value, out),
        _ => {}
    }
}

fn collect_yaml_share_refs(
    value: &YamlValue,
    raw_user_dicts: &mut BTreeSet<String>,
    stabledb_subfolder_dicts: &mut BTreeSet<String>,
    referenced: &mut Vec<String>,
    yaml_strings: &mut BTreeSet<String>,
    in_grammar: bool,
) {
    match value {
        YamlValue::Mapping(map) => {
            let is_stabledb = map
                .get(YamlValue::String("db_class".into()))
                .and_then(YamlValue::as_str)
                .is_some_and(|s| s.trim().eq_ignore_ascii_case("stabledb"));

            for (k, v) in map {
                let Some(key_str) = k.as_str() else {
                    collect_yaml_share_refs(
                        v,
                        raw_user_dicts,
                        stabledb_subfolder_dicts,
                        referenced,
                        yaml_strings,
                        false,
                    );
                    continue;
                };
                let leaf = key_str
                    .rsplit('/')
                    .find(|part| !part.starts_with('@'))
                    .unwrap_or(key_str);

                match leaf {
                    "user_dict" => {
                        if let Some(s) = v.as_str()
                            && let Some(norm) = normalize_ref_token(s)
                        {
                            // Static read-only subfolder stabledb tables (e.g. `en_dicts/cn_en`,
                            // `dicts/rime_ice.cn_en`) are scheme data; root `user_dict` and
                            // non-stabledb user dicts stay private.
                            if is_stabledb && norm.contains('/') {
                                stabledb_subfolder_dicts.insert(norm.clone());
                                referenced.push(norm.clone());
                                if !norm.ends_with(".txt") {
                                    referenced.push(format!("{norm}.txt"));
                                }
                            } else {
                                raw_user_dicts.insert(norm);
                            }
                        }
                        continue;
                    }
                    "dictionary" => {
                        let mut names = Vec::new();
                        collect_str_list(v, &mut names);
                        for s in names {
                            if let Some(norm) = normalize_ref_token(&s) {
                                referenced.push(norm.clone());
                                referenced.push(format!("{norm}.dict.yaml"));
                                referenced.push(format!("{norm}.dict.yml"));
                                referenced.push(format!("{norm}.txt"));
                            }
                        }
                    }
                    "import_tables" | "packs" => {
                        let mut names = Vec::new();
                        collect_str_list(v, &mut names);
                        for s in names {
                            if let Some(norm) = normalize_ref_token(&s) {
                                referenced.push(norm.clone());
                                referenced.push(format!("{norm}.dict.yaml"));
                                referenced.push(format!("{norm}.dict.yml"));
                                if leaf == "packs" && !norm.contains('/') {
                                    referenced.push(format!("packs/{norm}.dict.yaml"));
                                    referenced.push(format!("packs/{norm}.dict.yml"));
                                }
                            }
                        }
                    }
                    "dependencies" => {
                        let mut names = Vec::new();
                        collect_str_list(v, &mut names);
                        for s in names {
                            if let Some(norm) = normalize_ref_token(&s) {
                                referenced.push(format!("{norm}.schema.yaml"));
                            }
                        }
                    }
                    "import_preset" => {
                        collect_yaml_target_refs(v, true, referenced);
                    }
                    "__include" | "__patch" => {
                        collect_yaml_target_refs(v, false, referenced);
                    }
                    "opencc_config" => {
                        let mut names = Vec::new();
                        collect_str_list(v, &mut names);
                        for s in names {
                            referenced.extend(normalize_opencc_ref(&s));
                        }
                    }
                    "vocabulary" => {
                        if let Some(s) = v.as_str()
                            && let Some(norm) = normalize_ref_token(s)
                        {
                            referenced.push(norm.clone());
                            referenced.push(format!("{norm}.txt"));
                            referenced.push(format!("{norm}.dict.yaml"));
                            referenced.push(format!("{norm}.gram"));
                        }
                    }
                    "language" if in_grammar || key_str.contains("grammar") => {
                        if let Some(s) = v.as_str()
                            && let Some(norm) = normalize_ref_token(s)
                        {
                            referenced.push(norm.clone());
                            referenced.push(format!("{norm}.gram"));
                            referenced.push(format!("grammar/{norm}"));
                            referenced.push(format!("grammar/{norm}.gram"));
                        }
                    }
                    "grammar" => {
                        if let Some(s) = v.as_str()
                            && let Some(norm) = normalize_ref_token(s)
                        {
                            referenced.push(norm.clone());
                            referenced.push(format!("{norm}.gram"));
                            referenced.push(format!("grammar/{norm}"));
                            referenced.push(format!("grammar/{norm}.gram"));
                        }
                    }
                    _ => {}
                }
                let next_grammar = leaf == "grammar";
                collect_yaml_share_refs(
                    v,
                    raw_user_dicts,
                    stabledb_subfolder_dicts,
                    referenced,
                    yaml_strings,
                    next_grammar,
                );
            }
        }
        YamlValue::Sequence(seq) => {
            for item in seq {
                collect_yaml_share_refs(
                    item,
                    raw_user_dicts,
                    stabledb_subfolder_dicts,
                    referenced,
                    yaml_strings,
                    in_grammar,
                );
            }
        }
        YamlValue::String(s) => {
            if let Some(norm) = normalize_ref_token(s) {
                if norm.starts_with("opencc/") {
                    referenced.push(norm.clone());
                }
                if norm.contains('.') {
                    yaml_strings.insert(norm);
                }
            }
        }
        YamlValue::Tagged(t) => collect_yaml_share_refs(
            &t.value,
            raw_user_dicts,
            stabledb_subfolder_dicts,
            referenced,
            yaml_strings,
            in_grammar,
        ),
        _ => {}
    }
}

fn collect_resolved_stabledb_refs(
    value: &YamlValue,
    stabledb_subfolder_dicts: &mut BTreeSet<String>,
    referenced: &mut Vec<String>,
) {
    match value {
        YamlValue::Mapping(map) => {
            let is_stabledb = map
                .get(YamlValue::String("db_class".into()))
                .and_then(YamlValue::as_str)
                .is_some_and(|s| s.trim().eq_ignore_ascii_case("stabledb"));
            if is_stabledb
                && let Some(ud) = map
                    .get(YamlValue::String("user_dict".into()))
                    .and_then(YamlValue::as_str)
                && let Some(norm) = normalize_ref_token(ud)
                && norm.contains('/')
            {
                stabledb_subfolder_dicts.insert(norm.clone());
                referenced.push(norm.clone());
                if !norm.ends_with(".txt") {
                    referenced.push(format!("{norm}.txt"));
                }
            }
            for v in map.values() {
                collect_resolved_stabledb_refs(v, stabledb_subfolder_dicts, referenced);
            }
        }
        YamlValue::Sequence(seq) => {
            for item in seq {
                collect_resolved_stabledb_refs(item, stabledb_subfolder_dicts, referenced);
            }
        }
        YamlValue::Tagged(t) => {
            collect_resolved_stabledb_refs(&t.value, stabledb_subfolder_dicts, referenced);
        }
        _ => {}
    }
}

fn collect_raw_user_dict_lines(bytes: &[u8], raw_user_dicts: &mut BTreeSet<String>) {
    let text = String::from_utf8_lossy(bytes);
    for line in text.lines() {
        let trimmed = line.trim_start();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let Some((key, rest)) = trimmed.split_once(':') else {
            continue;
        };
        let leaf = key.trim().rsplit('/').next().unwrap_or(key.trim());
        if leaf == "user_dict" {
            let val = rest.split('#').next().unwrap_or("").trim();
            if let Some(norm) = normalize_ref_token(val) {
                raw_user_dicts.insert(norm);
            }
        }
    }
}

fn extract_lua_string_literals(text: &str, out: &mut BTreeSet<String>) {
    let bytes = text.as_bytes();
    let mut i = 0;
    let push_lit = |raw: &str, out: &mut BTreeSet<String>| {
        let cleaned = raw.trim().replace('\\', "/").to_ascii_lowercase();
        let cleaned = cleaned.trim_start_matches("./");
        if !cleaned.is_empty() && cleaned.len() <= 256 && cleaned.contains('.') {
            out.insert(cleaned.to_owned());
        }
    };
    while i < bytes.len() {
        if bytes[i..].starts_with(b"--") {
            i += 2;
            if bytes.get(i) == Some(&b'[') {
                let start = i;
                i += 1;
                while bytes.get(i) == Some(&b'=') {
                    i += 1;
                }
                if bytes.get(i) == Some(&b'[') {
                    let end = format!("]{}]", "=".repeat(i - start - 1));
                    i += 1;
                    i = text[i..]
                        .find(&end)
                        .map_or(bytes.len(), |n| i + n + end.len());
                    continue;
                }
            }
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
        } else if bytes[i] == b'[' {
            let start = i;
            let mut delim = i + 1;
            while bytes.get(delim) == Some(&b'=') {
                delim += 1;
            }
            if bytes.get(delim) == Some(&b'[') {
                let close = format!("]{}]", "=".repeat(delim - start - 1));
                let content = delim + 1;
                let end = text[content..]
                    .find(&close)
                    .map_or(bytes.len(), |n| content + n);
                push_lit(&text[content..end], out);
                i = (end + close.len()).min(bytes.len());
            } else {
                i += 1;
            }
        } else if matches!(bytes[i], b'\'' | b'"') {
            let quote = bytes[i];
            i += 1;
            let start = i;
            while i < bytes.len() && bytes[i] != quote {
                if bytes[i] == b'\\' {
                    i += 1;
                }
                i += 1;
            }
            push_lit(&text[start..i.min(bytes.len())], out);
            i += usize::from(i < bytes.len());
        } else {
            i += 1;
        }
    }
}

fn collect_opencc_json_files(
    value: &serde_json::Value,
    config_parent: &str,
    referenced: &mut Vec<String>,
) {
    match value {
        serde_json::Value::Object(map) => {
            if let Some(file_str) = map.get("file").and_then(serde_json::Value::as_str)
                && let Some(norm) = normalize_ref_token(file_str)
            {
                referenced.push(norm.clone());
                if !config_parent.is_empty() {
                    referenced.push(format!("{config_parent}/{norm}"));
                }
                if !norm.contains('/') {
                    referenced.push(format!("opencc/{norm}"));
                }
            }
            for child in map.values() {
                collect_opencc_json_files(child, config_parent, referenced);
            }
        }
        serde_json::Value::Array(items) => {
            for item in items {
                collect_opencc_json_files(item, config_parent, referenced);
            }
        }
        _ => {}
    }
}

fn build_stripped_default_custom(
    bytes: &[u8],
    root_schema_ids: &BTreeSet<String>,
) -> Option<Vec<u8>> {
    let mut yaml_raw = BTreeMap::new();
    yaml_raw.insert("default.custom.yaml".to_owned(), bytes.to_vec());
    let mut parsed_docs = BTreeMap::new();
    if let Some(doc) = parse_untidy_rime_yaml(bytes) {
        parsed_docs.insert("default.custom.yaml".to_owned(), doc);
    }
    let list = read_default_schema_list(&yaml_raw, &parsed_docs);
    let mut kept = Vec::new();
    let mut seen = BTreeSet::new();
    for id in list {
        if root_schema_ids.contains(&id) && is_valid_schema_id(&id) && seen.insert(id.clone()) {
            kept.push(id);
        }
    }
    if kept.is_empty() {
        return None;
    }
    let mut out = String::from("patch:\n  schema_list:\n");
    for id in kept {
        out.push_str(&format!("    - schema: {id}\n"));
    }
    Some(out.into_bytes())
}

#[derive(Clone, Debug)]
pub(crate) enum PlannedShareAction {
    KeepDisk,
    KeepBytes(Vec<u8>),
}

pub(crate) struct ShareFilterPlan {
    pub(crate) kept: Vec<(String, PlannedShareAction)>,
    pub(crate) excluded_all: Vec<String>,
}

/// Pure share-file planner (allowlist graph walk + hard never-list + `default.custom.yaml` stripping)
/// shared by `build_market_scheme_from_store` and verification tests.
///
/// A file enters the package only because it is a root scheme/dict/default seed, a `lua/` script,
/// an `opencc/` asset, or transitively reached from the kept YAMLs/OpenCC configs/Lua scripts.
pub(crate) fn plan_market_share_files<'a>(
    entries: &[(String, u64)],
    mut read_bounded: impl FnMut(&str, usize) -> Option<Vec<u8>>,
) -> ShareFilterPlan {
    let empty_ud = BTreeSet::new();
    let mut entry_map = BTreeMap::<String, (&str, u64)>::new();
    let mut root_schema_ids = BTreeSet::new();
    let mut default_custom_bytes: Option<Vec<u8>> = None;

    for (rel, size) in entries {
        let lower = rel.to_ascii_lowercase();
        entry_map.entry(lower.clone()).or_insert((rel.as_str(), *size));

        let is_root = !lower.contains('/');
        if is_root
            && rel.ends_with(".schema.yaml")
            && !is_always_excluded_from_market_share(rel, &empty_ud)
        {
            let stem = &rel[..rel.len() - ".schema.yaml".len()];
            if is_valid_schema_id(stem) {
                root_schema_ids.insert(stem.to_owned());
            }
        }
        if is_root && (lower == "default.custom.yaml" || lower == "default-custom.yaml") {
            if *size <= MAX_YAML_INSPECT_BYTES as u64
                && let Some(bytes) = read_bounded(rel, MAX_YAML_INSPECT_BYTES)
                && (lower == "default.custom.yaml" || default_custom_bytes.is_none())
            {
                default_custom_bytes = Some(bytes);
            }
        }
    }

    let mut keep_lower = BTreeSet::<String>::new();
    let mut queue = VecDeque::<String>::new();
    let mut lua_non_code_candidates = Vec::<String>::new();

    let enqueue = |cand: &str,
                   entry_map: &BTreeMap<String, (&str, u64)>,
                   keep_lower: &mut BTreeSet<String>,
                   queue: &mut VecDeque<String>| {
        if let Some((orig, _)) = entry_map.get(cand)
            && !is_always_excluded_from_market_share(orig, &empty_ud)
            && keep_lower.insert(cand.to_owned())
        {
            queue.push_back(cand.to_owned());
        }
    };

    // Seed the allowlist with root scheme files, root dicts, default.yaml, Lua code, and opencc/.
    for (rel, _) in entries {
        let lower = rel.to_ascii_lowercase();
        let file_name = lower.rsplit('/').next().unwrap_or(&lower);
        let is_root = !lower.contains('/');

        if is_always_excluded_from_market_share(rel, &empty_ud) {
            continue;
        }
        if is_root && (lower.ends_with(".custom.yaml") || lower.ends_with(".custom.yml")) {
            continue;
        }

        let is_seed = if is_root {
            rel.ends_with(".schema.yaml")
                || lower.ends_with(".dict.yaml")
                || lower.ends_with(".dict.yml")
                || lower == "default.yaml"
                || lower == "rime.lua"
                || lower == "essay.txt"
                || (lower.ends_with(".fixed.txt")
                    && root_schema_ids
                        .iter()
                        .any(|id| lower == format!("{}.fixed.txt", id.to_ascii_lowercase())))
                || is_root_logo(file_name, &root_schema_ids)
                || is_root_doc_or_license(file_name)
        } else if lower.starts_with("lua/") {
            if lower.ends_with(".lua") || lower.ends_with(".luac") {
                true
            } else {
                lua_non_code_candidates.push(lower.clone());
                false
            }
        } else if lower.starts_with("opencc/") {
            matches!(
                file_name.rsplit_once('.').map(|(_, ext)| ext),
                Some("json" | "ocd" | "ocd2" | "txt" | "tsv" | "lua")
            )
        } else {
            false
        };

        if is_seed {
            enqueue(&lower, &entry_map, &mut keep_lower, &mut queue);
        }
    }

    // Transitive BFS over kept YAMLs, dictionary headers, and OpenCC JSON configs.
    let mut parsed_yaml_docs = BTreeMap::<String, YamlValue>::new();
    let mut raw_user_dicts = BTreeSet::<String>::new();
    let mut stabledb_subfolder_dicts = BTreeSet::<String>::new();
    let mut yaml_strings = BTreeSet::<String>::new();

    while let Some(lower) = queue.pop_front() {
        let Some(&(orig, size)) = entry_map.get(&lower) else {
            continue;
        };
        let mut discovered = Vec::<String>::new();

        if lower.ends_with(".dict.yaml") || lower.ends_with(".dict.yml") {
            if let Some(bytes) = read_bounded(orig, MAX_DICT_HEADER_SAMPLE_BYTES) {
                let header = split_dict_header_bytes(&bytes);
                if let Some(doc) = parse_untidy_rime_yaml(header) {
                    collect_yaml_share_refs(
                        &doc,
                        &mut raw_user_dicts,
                        &mut stabledb_subfolder_dicts,
                        &mut discovered,
                        &mut yaml_strings,
                        false,
                    );
                }
            }
        } else if is_inspectable_yaml(&lower) && size <= MAX_YAML_INSPECT_BYTES as u64 {
            if let Some(bytes) = read_bounded(orig, MAX_YAML_INSPECT_BYTES) {
                if let Some(doc) = parse_untidy_rime_yaml(&bytes) {
                    collect_yaml_share_refs(
                        &doc,
                        &mut raw_user_dicts,
                        &mut stabledb_subfolder_dicts,
                        &mut discovered,
                        &mut yaml_strings,
                        false,
                    );
                    parsed_yaml_docs.insert(orig.to_owned(), doc);
                } else {
                    collect_raw_user_dict_lines(&bytes, &mut raw_user_dicts);
                }
            }
        } else if lower.ends_with(".json") && size <= MAX_OPENCC_CONFIG_BYTES as u64 {
            if let Some(bytes) = read_bounded(orig, MAX_OPENCC_CONFIG_BYTES)
                && let Ok(val) = serde_json::from_slice::<serde_json::Value>(&bytes)
            {
                let parent = lower.rsplit_once('/').map(|(p, _)| p).unwrap_or("");
                collect_opencc_json_files(&val, parent, &mut discovered);
            }
        }

        for cand in discovered {
            enqueue(&cand, &entry_map, &mut keep_lower, &mut queue);
        }
    }

    // Resolve root schemas (__include / __patch) so schemas inheriting `db_class: stabledb`
    // (e.g. double_pinyin_* patching `cn_en/user_dict: en_dicts/cn_en_flypy`) keep their tables.
    for id in &root_schema_ids {
        let schema_path = format!("{id}.schema.yaml");
        if let Some(resolved) = resolve_schema_doc(id, &schema_path, &parsed_yaml_docs) {
            let mut discovered = Vec::new();
            collect_resolved_stabledb_refs(
                &resolved,
                &mut stabledb_subfolder_dicts,
                &mut discovered,
            );
            for cand in discovered {
                enqueue(&cand, &entry_map, &mut keep_lower, &mut queue);
            }
        }
    }

    let mut excluded_user_dicts = BTreeSet::new();
    for ud in &raw_user_dicts {
        if !stabledb_subfolder_dicts.contains(ud) {
            insert_user_dict_patterns(ud, &mut excluded_user_dicts);
        }
    }

    // Keep non-`.lua` files inside `lua/` (e.g. data `.txt`/`.db`) ONLY when referenced by
    // a kept Lua script or YAML config (unreferenced databases and text files stay out).
    if !lua_non_code_candidates.is_empty() {
        let mut ref_literals = yaml_strings;
        for lower in &keep_lower {
            if lower == "rime.lua" || lower.ends_with(".lua") {
                if let Some(&(orig, size)) = entry_map.get(lower)
                    && size <= MAX_LUA_REF_SCAN_BYTES as u64
                    && let Some(bytes) = read_bounded(orig, MAX_LUA_REF_SCAN_BYTES)
                {
                    let text = String::from_utf8_lossy(&bytes);
                    extract_lua_string_literals(&text, &mut ref_literals);
                }
            }
        }
        for cand in lua_non_code_candidates {
            let sub_rel = cand.strip_prefix("lua/").unwrap_or(&cand);
            let fname = cand.rsplit('/').next().unwrap_or(&cand);
            if !fname.contains('.') {
                continue;
            }
            let slash_sub = format!("/{sub_rel}");
            let slash_fname = format!("/{fname}");
            let referenced = ref_literals.iter().any(|lit| {
                lit == &cand
                    || lit == sub_rel
                    || lit == fname
                    || lit.ends_with(&slash_sub)
                    || lit.ends_with(&slash_fname)
            });
            if referenced {
                keep_lower.insert(cand);
            }
        }
    }

    // Final classification: Keep / KeepBytes (stripped default.custom.yaml) / Drop.
    let mut kept = Vec::new();
    let mut excluded_all = Vec::new();
    let mut emitted_default_custom = false;

    for (rel, _) in entries {
        let lower = rel.to_ascii_lowercase();
        let is_root = !lower.contains('/');

        if is_always_excluded_from_market_share(rel, &excluded_user_dicts) {
            excluded_all.push(rel.clone());
            continue;
        }

        if is_root && (lower == "default.custom.yaml" || lower == "default-custom.yaml") {
            if !emitted_default_custom
                && let Some(raw) = default_custom_bytes.as_deref()
                && let Some(stripped) = build_stripped_default_custom(raw, &root_schema_ids)
            {
                emitted_default_custom = true;
                kept.push((rel.clone(), PlannedShareAction::KeepBytes(stripped)));
            } else {
                excluded_all.push(rel.clone());
            }
            continue;
        }

        if is_root && (lower.ends_with(".custom.yaml") || lower.ends_with(".custom.yml")) {
            excluded_all.push(rel.clone());
            continue;
        }

        if keep_lower.contains(&lower) {
            kept.push((rel.clone(), PlannedShareAction::KeepDisk));
        } else {
            excluded_all.push(rel.clone());
        }
    }

    excluded_all.sort();
    ShareFilterPlan { kept, excluded_all }
}

fn split_dict_header_bytes(bytes: &[u8]) -> &[u8] {
    let bytes = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(bytes);
    let mut offset = 0usize;
    while offset < bytes.len() {
        let end = bytes[offset..]
            .iter()
            .position(|&b| b == b'\n' || b == b'\r')
            .map(|p| offset + p)
            .unwrap_or(bytes.len());
        let line = &bytes[offset..end];
        if let Some(rest) = line.strip_prefix(b"...")
            && rest.iter().all(|&b| matches!(b, b' ' | b'\t'))
        {
            return &bytes[..offset];
        }
        offset = if end < bytes.len() {
            if bytes[end] == b'\r' && bytes.get(end + 1) == Some(&b'\n') {
                end + 2
            } else {
                end + 1
            }
        } else {
            bytes.len()
        };
    }
    bytes
}

pub fn is_valid_schema_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= MAX_SCHEMA_ID_LEN
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

fn json_container_depth(value: &serde_json::Value) -> usize {
    match value {
        serde_json::Value::Object(map) => 1 + map.values().map(json_container_depth).max().unwrap_or(0),
        serde_json::Value::Array(items) => 1 + items.iter().map(json_container_depth).max().unwrap_or(0),
        _ => 0,
    }
}

/// Normalize newlines and tabs into spaces before applying contract text cleaning,
/// so multi-line YAML scalars (`description: |`) remain readable without C0 controls.
fn clean_inline_text(raw: &str) -> String {
    let mut normalized = String::with_capacity(raw.len());
    let mut prev_space = false;
    for ch in raw.chars() {
        if matches!(ch, '\r' | '\n' | '\t') {
            if !prev_space {
                normalized.push(' ');
                prev_space = true;
            }
        } else {
            prev_space = ch == ' ';
            normalized.push(ch);
        }
    }
    clean_market_text(&normalized)
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        text.to_owned()
    } else {
        text.chars().take(max_chars).collect::<String>().trim_end().to_owned()
    }
}

fn dedup_capped(iter: impl Iterator<Item = String>, cap: usize) -> Vec<String> {
    let mut out = Vec::new();
    let mut seen = BTreeSet::new();
    for item in iter {
        if seen.insert(item.clone()) {
            out.push(item);
            if out.len() >= cap {
                break;
            }
        }
    }
    out
}

/// Write+Seek wrapper that aborts ZIP creation immediately once output exceeds `limit`.
struct BoundedZipSink<W> {
    inner: W,
    limit: Option<u64>,
    pos: u64,
    max_pos: u64,
    exceeded: bool,
}

impl<W> BoundedZipSink<W> {
    fn new(inner: W, limit: Option<u64>) -> Self {
        Self {
            inner,
            limit,
            pos: 0,
            max_pos: 0,
            exceeded: false,
        }
    }
}

impl<W: Write> Write for BoundedZipSink<W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self.exceeded {
            // Silently absorb ZipWriter::drop's trailing finish writes without touching disk.
            return Ok(buf.len());
        }
        let next = self.pos.saturating_add(buf.len() as u64);
        if let Some(limit) = self.limit
            && next > limit
        {
            self.exceeded = true;
            return Err(io::Error::other("__TOO_LARGE__"));
        }
        let n = self.inner.write(buf)?;
        self.pos = self.pos.saturating_add(n as u64);
        if self.pos > self.max_pos {
            self.max_pos = self.pos;
        }
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

impl<W: Seek> Seek for BoundedZipSink<W> {
    fn seek(&mut self, pos: SeekFrom) -> io::Result<u64> {
        let new_pos = self.inner.seek(pos)?;
        self.pos = new_pos;
        if self.pos > self.max_pos {
            self.max_pos = self.pos;
        }
        Ok(new_pos)
    }
}

/// Built deterministic market scheme ZIP + its matching SchemeInfo and excluded-file summary.
pub struct BuiltMarketSchemeZip {
    pub info: SchemeInfo,
    pub archive_bytes: u64,
    pub sha256: String,
    /// Sorted list of dropped file paths (capped at 50 for preview).
    pub excluded_files: Vec<String>,
    /// Total count of dropped files from the stored package.
    pub excluded_count: u32,
    /// Temporary file holding the ZIP (only populated when `keep_file` is true).
    pub zip_file: Option<tempfile::NamedTempFile>,
}

fn read_file_prefix_bounded(path: &Path, max_bytes: usize) -> Option<Vec<u8>> {
    let file = fs::File::open(path).ok()?;
    let mut out = Vec::new();
    let mut buf = [0u8; 64 * 1024];
    let mut taken = file.take(max_bytes as u64);
    loop {
        let n = taken.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        out.extend_from_slice(&buf[..n]);
    }
    Some(out)
}

/// Build a deterministic ZIP (sorted paths, fixed mtime `DateTime::default()`, `0o644`, Deflated)
/// and read `SchemeInfo` from a stored package's source files, keeping only what the scheme needs
/// and dropping personal user data.
///
/// When `max_archive_bytes` is `Some(limit)`, stops immediately with `TooLarge` during ZIP
/// writing if the compressed archive exceeds `limit` (before any upload).
pub fn build_market_scheme_from_store(
    core: &Core,
    scheme_key: &str,
    keep_file: bool,
    max_archive_bytes: Option<u64>,
) -> Result<BuiltMarketSchemeZip, MarketError> {
    let store = PackageStore::new(core);
    let cache_dir = core.env().cache_dir.clone();
    fs::create_dir_all(&cache_dir).map_err(|e| MarketError::invalid(e.to_string()))?;

    let mut temp_zip = tempfile::Builder::new()
        .prefix(".market-share-")
        .suffix(".zip")
        .tempfile_in(&cache_dir)
        .map_err(|e| MarketError::invalid(e.to_string()))?;

    let (info, archive_bytes, sha256, excluded_files, excluded_count) = store
        .with_source_inventory(scheme_key, |stored, paths| {
            let mut all_entries: Vec<_> = stored.files.into_iter().zip(paths).collect();
            all_entries.sort_by(|(a, _), (b, _)| a.path.cmp(&b.path));

            let path_map: BTreeMap<String, PathBuf> = all_entries
                .iter()
                .map(|(f, p)| (f.path.clone(), p.clone()))
                .collect();
            let meta_list: Vec<(String, u64)> = all_entries
                .iter()
                .map(|(f, _)| (f.path.clone(), f.size))
                .collect();

            let plan = plan_market_share_files(&meta_list, |rel, max| {
                path_map
                    .get(rel)
                    .and_then(|p| read_file_prefix_bounded(p, max))
            });

            let action_map: BTreeMap<String, PlannedShareAction> =
                plan.kept.into_iter().collect();
            let mut entries = Vec::with_capacity(action_map.len());
            for (file, disk_path) in all_entries {
                if let Some(action) = action_map.get(&file.path) {
                    entries.push((file, disk_path, action.clone()));
                }
            }

            if entries.len() > MAX_SCHEME_FILES {
                return Err(CoreError::Other("方案包文件数超过 10,000 上限".into()));
            }

            // Enforce Rule 5 / M6 cross-platform path safety on the sharing side too.
            let mut seen_keys = BTreeMap::<String, String>::new();
            let mut total_uncompressed = 0u64;
            for (file, _, action) in &entries {
                let archive_name = match action {
                    PlannedShareAction::KeepBytes(_) => "default.custom.yaml",
                    _ => file.path.as_str(),
                };
                validate_market_relative(archive_name)
                    .map_err(|e| CoreError::Other(e.message))?;
                let key = market_collision_key(archive_name);
                if let Some(prev) = seen_keys.insert(key, archive_name.to_owned()) {
                    return Err(CoreError::Other(format!(
                        "方案包存在跨平台文件名冲突（大小写或 Unicode 编码重复）：{archive_name} 与 {prev}"
                    )));
                }
                let out_size = match action {
                    PlannedShareAction::KeepBytes(bytes) => bytes.len() as u64,
                    _ => file.size,
                };
                total_uncompressed = total_uncompressed.saturating_add(out_size);
                if total_uncompressed > MAX_SCHEME_EXPANDED_BYTES {
                    return Err(CoreError::Other("方案包总大小超过 512 MiB 上限".into()));
                }
            }

            // Build deterministic ZIP with immediate size abort when max_archive_bytes is Some.
            let options = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Deflated)
                .last_modified_time(zip::DateTime::default())
                .unix_permissions(0o644);
            let sink = BoundedZipSink::new(temp_zip.as_file_mut(), max_archive_bytes);
            let mut writer = zip::ZipWriter::new(sink);
            let mut buf = [0u8; 64 * 1024];

            let map_zip_err = |e: zip::result::ZipError| -> CoreError {
                let msg = e.to_string();
                if msg.contains("__TOO_LARGE__") {
                    CoreError::Other("__TOO_LARGE__".into())
                } else {
                    CoreError::Other(msg)
                }
            };

            for (file, path, action) in &entries {
                // Always verify the stored file's integrity on disk first.
                let mut input = fs::File::open(path)?.take(file.size.saturating_add(1));
                let mut file_digest = Sha256::new();
                let mut read_len = 0u64;

                match action {
                    PlannedShareAction::KeepBytes(stripped_bytes) => {
                        loop {
                            let n = input.read(&mut buf)?;
                            if n == 0 {
                                break;
                            }
                            file_digest.update(&buf[..n]);
                            read_len += n as u64;
                        }
                        if read_len != file.size
                            || format!("{:x}", file_digest.finalize()) != file.sha256
                        {
                            return Err(CoreError::Other(format!(
                                "方案文件校验失败：{}",
                                file.path
                            )));
                        }
                        writer
                            .start_file("default.custom.yaml", options)
                            .map_err(map_zip_err)?;
                        writer.write_all(stripped_bytes).map_err(|e| {
                            if e.to_string().contains("__TOO_LARGE__") {
                                CoreError::Other("__TOO_LARGE__".into())
                            } else {
                                CoreError::Io(e)
                            }
                        })?;
                    }
                    PlannedShareAction::KeepDisk => {
                        writer
                            .start_file(&file.path, options)
                            .map_err(map_zip_err)?;
                        loop {
                            let n = input.read(&mut buf)?;
                            if n == 0 {
                                break;
                            }
                            writer.write_all(&buf[..n]).map_err(|e| {
                                if e.to_string().contains("__TOO_LARGE__") {
                                    CoreError::Other("__TOO_LARGE__".into())
                                } else {
                                    CoreError::Io(e)
                                }
                            })?;
                            file_digest.update(&buf[..n]);
                            read_len += n as u64;
                        }
                        if read_len != file.size
                            || format!("{:x}", file_digest.finalize()) != file.sha256
                        {
                            return Err(CoreError::Other(format!(
                                "方案文件校验失败：{}",
                                file.path
                            )));
                        }
                    }
                }
            }
            let sink = writer.finish().map_err(map_zip_err)?;
            if sink.exceeded {
                return Err(CoreError::Other("__TOO_LARGE__".into()));
            }
            temp_zip.as_file_mut().flush()?;
            let archive_bytes = temp_zip.as_file().metadata()?.len();
            if let Some(limit) = max_archive_bytes
                && archive_bytes > limit
            {
                return Err(CoreError::Other("__TOO_LARGE__".into()));
            }

            temp_zip.as_file_mut().rewind()?;
            let mut zip_digest = Sha256::new();
            loop {
                let n = temp_zip.as_file_mut().read(&mut buf)?;
                if n == 0 {
                    break;
                }
                zip_digest.update(&buf[..n]);
            }
            let sha256 = format!("{:x}", zip_digest.finalize());

            // Read SchemeInfo through the EXACT same ZIP reader used on the installing side,
            // guaranteeing identical hasScripts, file list, and metadata on both sides.
            temp_zip.as_file_mut().rewind()?;
            let info = read_scheme_info_from_zip_reader(BufReader::new(temp_zip.as_file_mut()))
                .map_err(|e| CoreError::Other(e.message))?;
            temp_zip.as_file_mut().rewind()?;

            let excluded_count = plan.excluded_all.len() as u32;
            let excluded_files: Vec<String> = plan
                .excluded_all
                .into_iter()
                .take(MAX_EXCLUDED_PREVIEW_FILES)
                .collect();
            Ok((info, archive_bytes, sha256, excluded_files, excluded_count))
        })
        .map_err(|e| {
            let msg = e.to_string();
            if msg == "__TOO_LARGE__" {
                MarketError::too_large("方案包超过 30 MB 上限")
            } else {
                MarketError::invalid(msg)
            }
        })?;

    Ok(BuiltMarketSchemeZip {
        info,
        archive_bytes,
        sha256,
        excluded_files,
        excluded_count,
        zip_file: keep_file.then_some(temp_zip),
    })
}

fn is_lua_script_path(relative: &str) -> bool {
    let lower = relative.to_ascii_lowercase();
    let file_name = lower.rsplit('/').next().unwrap_or(&lower);
    lower.starts_with("lua/")
        || lower.contains("/lua/")
        || file_name == "rime.lua"
        || lower.ends_with(".lua")
        || lower.ends_with(".luac")
}

/// Read `SchemeInfo` directly from a list of in-memory files `(relative_path, bytes)`.
pub fn read_scheme_info_from_files(files: &[(String, Vec<u8>)]) -> Result<SchemeInfo, MarketError> {
    if files.len() > MAX_SCHEME_FILES {
        return Err(MarketError::invalid("方案包文件数超过 10,000 上限"));
    }
    let mut total_bytes = 0u64;
    let mut total_yaml_bytes = 0usize;
    let mut has_scripts = false;
    let mut entry_count = 0u64;
    let mut yaml_raw = BTreeMap::<String, Vec<u8>>::new();
    let mut file_infos = Vec::with_capacity(files.len());
    let mut seen_dicts = BTreeSet::new();

    for (path, bytes) in files {
        let size = bytes.len() as u64;
        total_bytes = total_bytes.saturating_add(size);
        if total_bytes > MAX_SCHEME_EXPANDED_BYTES {
            return Err(MarketError::too_large("方案包解压总大小超过 512 MiB 上限"));
        }
        let lower = path.to_ascii_lowercase();
        if is_lua_script_path(path) {
            has_scripts = true;
        }
        if lower.ends_with(".dict.yaml") {
            let mut slice = bytes.as_slice();
            let (counted, _, header_truncated, header_sample) =
                count_dict_entries_stream_bounded(&mut slice, MAX_SCHEME_EXPANDED_BYTES, None)?;
            if inspect_dict_header_for_lua(header_truncated, &header_sample) {
                has_scripts = true;
            }
            if seen_dicts.insert(lower.clone()) {
                entry_count = entry_count.saturating_add(counted).min(MAX_SCHEME_ENTRY_COUNT);
            }
        } else if is_inspectable_yaml(&lower) {
            if bytes.len() <= MAX_YAML_INSPECT_BYTES
                && total_yaml_bytes.saturating_add(bytes.len()) <= MAX_TOTAL_YAML_INSPECT_BYTES
            {
                total_yaml_bytes = total_yaml_bytes.saturating_add(bytes.len());
                yaml_raw.insert(path.clone(), bytes.clone());
            } else {
                has_scripts = true;
            }
        }
        file_infos.push(SchemeFileInfo {
            name: path.clone(),
            size,
        });
    }

    build_scheme_info(
        file_infos,
        total_bytes,
        entry_count,
        has_scripts,
        &yaml_raw,
        None,
    )
}

/// Read `SchemeInfo` from a ZIP file on disk with full hostile-ZIP protection.
pub fn read_scheme_info_from_zip(zip_path: &Path) -> Result<SchemeInfo, MarketError> {
    let file = fs::File::open(zip_path)
        .map_err(|e| MarketError::invalid(format!("无法打开方案压缩包：{e}")))?;
    inspect_market_zip_reader(BufReader::new(file), None)
}

pub fn read_scheme_info_from_zip_reader<R: Read + Seek>(
    reader: R,
) -> Result<SchemeInfo, MarketError> {
    inspect_market_zip_reader(reader, None)
}

/// Single-reader market ZIP inspector and extractor: reads the ZIP once, enforces strict ZIP
/// header/offset, cross-platform path safety, bounded decompression, and Lua script detection,
/// and extracts ONLY the exact checked bytes into `dest`.
pub(crate) fn inspect_and_extract_market_zip(
    zip_path: &Path,
    dest: &Path,
) -> Result<SchemeInfo, MarketError> {
    let file = fs::File::open(zip_path)
        .map_err(|e| MarketError::invalid(format!("无法打开方案压缩包：{e}")))?;
    inspect_market_zip_reader(BufReader::new(file), Some(dest))
}

fn open_strict_market_zip<R: Read + Seek>(
    mut reader: R,
) -> Result<zip::ZipArchive<R>, MarketError> {
    reader
        .rewind()
        .map_err(|e| MarketError::invalid(format!("无法读取方案压缩包：{e}")))?;
    let mut magic = [0u8; 4];
    reader
        .read_exact(&mut magic)
        .map_err(|_| MarketError::invalid("方案压缩包格式无效：文件必须以有效的 ZIP 条目开头"))?;
    if magic != *b"PK\x03\x04" {
        return Err(MarketError::invalid(
            "方案压缩包格式无效：文件必须以有效的 ZIP 条目开头",
        ));
    }
    reader
        .rewind()
        .map_err(|e| MarketError::invalid(format!("无法读取方案压缩包：{e}")))?;
    let archive = zip::ZipArchive::new(reader)
        .map_err(|e| MarketError::invalid(format!("无法读取方案压缩包：{e}")))?;
    if archive.offset() != 0 {
        return Err(MarketError::invalid(
            "方案压缩包格式无效：压缩包起始位置前存在多余字节",
        ));
    }
    if archive.len() > MAX_ZIP_RAW_ENTRIES {
        return Err(MarketError::invalid("方案压缩包文件过多（超过 10,000 上限）"));
    }
    Ok(archive)
}

fn inspect_market_zip_reader<R: Read + Seek>(
    reader: R,
    extract_dest: Option<&Path>,
) -> Result<SchemeInfo, MarketError> {
    let mut archive = open_strict_market_zip(reader)?;

    let mut raw_files: Vec<(usize, String, u64)> = Vec::new();
    let mut header_total_bytes = 0u64;
    let mut min_header_start: Option<u64> = None;

    for index in 0..archive.len() {
        let entry = archive
            .by_index(index)
            .map_err(|e| MarketError::invalid(format!("读取压缩包条目失败：{e}")))?;
        let header_start = entry.header_start();
        min_header_start = Some(min_header_start.map_or(header_start, |m| m.min(header_start)));

        let raw_name = entry.name().to_owned();
        let is_dir = entry.is_dir() || raw_name.ends_with('/');
        let is_symlink = entry.is_symlink()
            || entry
                .unix_mode()
                .is_some_and(|mode| mode & 0o170000 == 0o120000);
        if is_symlink {
            return Err(MarketError::invalid(format!(
                "方案压缩包不能包含符号链接：{raw_name}"
            )));
        }
        let normalized = raw_name.trim_start_matches("./").trim_end_matches('/');
        if normalized.is_empty() {
            if is_dir {
                continue;
            }
            return Err(MarketError::invalid("方案压缩包包含无效路径"));
        }
        crate::packages::validate_relative(normalized)
            .map_err(|_| MarketError::invalid(format!("方案包包含不安全路径：{normalized}")))?;
        if is_dir {
            continue;
        }
        let lower = normalized.to_ascii_lowercase();
        if lower == "__macosx" || lower.starts_with("__macosx/") {
            continue;
        }
        validate_market_relative(normalized)?;
        if raw_files.len() >= MAX_SCHEME_FILES {
            return Err(MarketError::invalid("方案压缩包文件过多（超过 10,000 上限）"));
        }
        let declared_size = entry.size();
        header_total_bytes = header_total_bytes.saturating_add(declared_size);
        if header_total_bytes > MAX_SCHEME_EXPANDED_BYTES {
            return Err(MarketError::too_large("方案压缩包解压后超过 512 MiB 限制"));
        }
        raw_files.push((index, normalized.to_owned(), declared_size));
    }

    if min_header_start.is_some_and(|start| start != 0) {
        return Err(MarketError::invalid(
            "方案压缩包格式无效：压缩包起始位置前存在多余字节",
        ));
    }

    // Unwrap a single top-level wrapper directory if present (e.g. GitHub release archives).
    let prefix = detect_zip_wrapper_prefix(&raw_files);
    let wrapper_hint = prefix.as_deref().and_then(extract_wrapper_name_hint);

    let mut selected: Vec<(usize, String, u64)> = Vec::with_capacity(raw_files.len());
    let mut seen_keys = BTreeMap::<String, String>::new();
    let mut has_scripts = false;

    for (index, raw_path, declared_size) in raw_files {
        let relative = match &prefix {
            Some(p) => match raw_path.strip_prefix(p) {
                Some(rest) if !rest.is_empty() => rest.to_owned(),
                _ => continue,
            },
            None => raw_path,
        };
        validate_market_relative(&relative)?;
        let key = market_collision_key(&relative);
        if let Some(prev) = seen_keys.insert(key, relative.clone()) {
            return Err(MarketError::invalid(format!(
                "方案压缩包存在跨平台文件名冲突（大小写或 Unicode 编码重复）：{relative} 与 {prev}"
            )));
        }
        if is_lua_script_path(&relative) {
            has_scripts = true;
        }
        if let Some(dest) = extract_dest {
            crate::packages::safe_path(dest, &relative).map_err(MarketError::invalid)?;
        }
        selected.push((index, relative, declared_size));
    }

    let mut total_bytes = 0u64;
    let mut total_yaml_bytes = 0usize;
    let mut actual_decompressed_budget = MAX_SCHEME_EXPANDED_BYTES;
    let mut entry_count = 0u64;
    let mut yaml_raw = BTreeMap::<String, Vec<u8>>::new();
    let mut file_infos = Vec::with_capacity(selected.len());
    let mut seen_dicts = BTreeSet::new();

    for (index, relative, declared_size) in selected {
        let lower = relative.to_ascii_lowercase();
        let mut out_file = if let Some(dest) = extract_dest {
            let target =
                crate::packages::safe_path(dest, &relative).map_err(MarketError::invalid)?;
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent)
                    .map_err(|e| MarketError::invalid(format!("创建解压目录失败：{e}")))?;
            }
            Some(
                fs::File::create_new(&target)
                    .map_err(|e| MarketError::invalid(format!("写入解压文件失败：{e}")))?,
            )
        } else {
            None
        };

        let mut entry = archive
            .by_index(index)
            .map_err(|e| MarketError::invalid(format!("读取压缩包条目失败：{e}")))?;
        let max_for_entry = declared_size.min(actual_decompressed_budget);

        let actual_read = if lower.ends_with(".dict.yaml") {
            let (counted, read_bytes, header_truncated, header_sample) =
                count_dict_entries_stream_bounded(&mut entry, max_for_entry, out_file.as_mut())?;
            if inspect_dict_header_for_lua(header_truncated, &header_sample) {
                has_scripts = true;
            }
            if seen_dicts.insert(lower.clone()) {
                entry_count = entry_count.saturating_add(counted).min(MAX_SCHEME_ENTRY_COUNT);
            }
            read_bytes
        } else if is_inspectable_yaml(&lower) {
            let remaining_yaml = MAX_TOTAL_YAML_INSPECT_BYTES.saturating_sub(total_yaml_bytes);
            let capture_limit = if declared_size <= MAX_YAML_INSPECT_BYTES as u64
                && declared_size <= remaining_yaml as u64
            {
                MAX_YAML_INSPECT_BYTES.min(remaining_yaml)
            } else {
                0
            };
            let (read_bytes, captured) =
                read_yaml_stream_bounded(&mut entry, max_for_entry, capture_limit, out_file.as_mut())?;
            if let Some(bytes) = captured {
                total_yaml_bytes = total_yaml_bytes.saturating_add(bytes.len());
                yaml_raw.insert(relative.clone(), bytes);
            } else {
                has_scripts = true;
            }
            read_bytes
        } else {
            drain_bounded(&mut entry, max_for_entry, out_file.as_mut())?
        };

        if actual_read != declared_size {
            return Err(MarketError::invalid("方案压缩包文件解压大小与声明不符"));
        }
        actual_decompressed_budget = actual_decompressed_budget.saturating_sub(actual_read);

        total_bytes = total_bytes.saturating_add(declared_size);
        if total_bytes > MAX_SCHEME_EXPANDED_BYTES {
            return Err(MarketError::too_large("方案压缩包解压后超过 512 MiB 限制"));
        }
        file_infos.push(SchemeFileInfo {
            name: relative,
            size: declared_size,
        });
    }

    build_scheme_info(
        file_infos,
        total_bytes,
        entry_count,
        has_scripts,
        &yaml_raw,
        wrapper_hint.as_deref(),
    )
}

fn extract_wrapper_name_hint(prefix: &str) -> Option<String> {
    let seg = prefix.trim_end_matches('/').rsplit('/').next()?.trim();
    if seg.is_empty() {
        return None;
    }
    let trimmed = seg
        .strip_suffix("-main")
        .or_else(|| seg.strip_suffix("-master"))
        .unwrap_or(seg);
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

fn drain_bounded(
    reader: &mut dyn Read,
    max_bytes: u64,
    mut write_to: Option<&mut fs::File>,
) -> Result<u64, MarketError> {
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let remaining = max_bytes.saturating_add(1).saturating_sub(total);
        if remaining == 0 {
            return Err(MarketError::too_large("方案压缩包解压大小超出限制"));
        }
        let to_read = (buf.len() as u64).min(remaining) as usize;
        let n = reader
            .read(&mut buf[..to_read])
            .map_err(|e| MarketError::invalid(format!("解压压缩包条目失败：{e}")))?;
        if n == 0 {
            return Ok(total);
        }
        total = total.saturating_add(n as u64);
        if total > max_bytes {
            return Err(MarketError::too_large("方案压缩包解压大小超出限制"));
        }
        if let Some(out) = write_to.as_deref_mut() {
            out.write_all(&buf[..n])
                .map_err(|e| MarketError::invalid(format!("写入解压文件失败：{e}")))?;
        }
    }
}

fn read_yaml_stream_bounded(
    reader: &mut dyn Read,
    max_bytes: u64,
    capture_limit: usize,
    mut write_to: Option<&mut fs::File>,
) -> Result<(u64, Option<Vec<u8>>), MarketError> {
    if capture_limit == 0 {
        let total = drain_bounded(reader, max_bytes, write_to)?;
        return Ok((total, None));
    }
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    let mut captured = Some(Vec::with_capacity(capture_limit.min(64 * 1024)));

    loop {
        let remaining = max_bytes.saturating_add(1).saturating_sub(total);
        if remaining == 0 {
            return Err(MarketError::too_large("方案压缩包解压大小超出限制"));
        }
        let to_read = (buf.len() as u64).min(remaining) as usize;
        let n = reader
            .read(&mut buf[..to_read])
            .map_err(|e| MarketError::invalid(format!("解压方案配置失败：{e}")))?;
        if n == 0 {
            return Ok((total, captured));
        }
        total = total.saturating_add(n as u64);
        if total > max_bytes {
            return Err(MarketError::too_large("方案压缩包解压大小超出限制"));
        }
        let slice = &buf[..n];
        if let Some(out) = write_to.as_deref_mut() {
            out.write_all(slice)
                .map_err(|e| MarketError::invalid(format!("写入解压文件失败：{e}")))?;
        }
        if let Some(cap) = captured.as_mut() {
            if cap.len().saturating_add(n) <= capture_limit {
                cap.extend_from_slice(slice);
            } else {
                captured = None;
            }
        }
    }
}

fn detect_zip_wrapper_prefix(entries: &[(usize, String, u64)]) -> Option<String> {
    let mut current = String::new();
    for _ in 0..=MAX_WRAPPER_UNWRAP_DEPTH {
        let mut child_dirs = BTreeSet::new();
        let mut with_schema = BTreeSet::new();
        for (_, path, _) in entries {
            let Some(rest) = path.strip_prefix(&current) else {
                continue;
            };
            if !rest.contains('/') {
                if rest.ends_with(".schema.yaml") {
                    return if current.is_empty() { None } else { Some(current) };
                }
                continue;
            }
            if let Some((child, name)) = rest.split_once('/') {
                let child_lower = child.to_ascii_lowercase();
                if !child_lower.is_empty()
                    && !child_lower.starts_with('.')
                    && !matches!(
                        child_lower.as_str(),
                        "build" | "sync" | "log" | "logs" | "__macosx"
                    )
                {
                    child_dirs.insert(child);
                    if !name.contains('/') && name.ends_with(".schema.yaml") {
                        with_schema.insert(child);
                    }
                }
            }
        }
        if with_schema.len() == 1 {
            return Some(format!("{current}{}/", with_schema.first()?));
        }
        if child_dirs.len() == 1 {
            let only = child_dirs.into_iter().next()?;
            current = format!("{current}{only}/");
        } else {
            break;
        }
    }
    None
}

fn is_inspectable_yaml(lower_path: &str) -> bool {
    lower_path.ends_with(".yaml") || lower_path.ends_with(".yml")
}

/// Case-insensitive ASCII scan for `lua_processor`, `lua_segmentor`, `lua_translator`, `lua_filter`.
fn slice_contains_lua_needle(bytes: &[u8]) -> bool {
    const MIN_LEN: usize = 10; // "lua_filter"
    if bytes.len() < MIN_LEN {
        return false;
    }
    let end = bytes.len() - MIN_LEN;
    let mut i = 0;
    while i <= end {
        if matches!(bytes[i], b'l' | b'L')
            && matches!(bytes[i + 1], b'u' | b'U')
            && matches!(bytes[i + 2], b'a' | b'A')
            && bytes[i + 3] == b'_'
        {
            let tail = &bytes[i + 4..];
            if (tail.len() >= 6 && tail[..6].eq_ignore_ascii_case(b"filter"))
                || (tail.len() >= 9 && tail[..9].eq_ignore_ascii_case(b"processor"))
                || (tail.len() >= 9 && tail[..9].eq_ignore_ascii_case(b"segmentor"))
                || (tail.len() >= 10 && tail[..10].eq_ignore_ascii_case(b"translator"))
            {
                return true;
            }
        }
        i += 1;
    }
    false
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum HeaderDotsState {
    Col0,
    Dot1,
    Dot2,
    Dot3,
    TrailingWs,
    Other,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum BodyLineState {
    LeadingWs,
    Comment,
    Entry,
}

/// Fixed-memory streaming counter for `*.dict.yaml`: counts entries after column-0 `...`
/// and captures the YAML header (up to 64 KiB) for complete `serde_yaml` inspection.
pub fn count_dict_entries_stream(
    mut reader: impl Read,
    max_bytes: u64,
) -> Result<u64, MarketError> {
    let (count, _, _, _) = count_dict_entries_stream_bounded(&mut reader, max_bytes, None)?;
    Ok(count)
}

fn inspect_dict_header_for_lua(header_truncated: bool, header_sample: &[u8]) -> bool {
    if header_truncated {
        return true;
    }
    let header_only = split_dict_header_bytes(header_sample);
    let (_, has_lua) = parse_rime_yaml_checked(header_only);
    has_lua
}

fn count_dict_entries_stream_bounded(
    reader: &mut dyn Read,
    max_bytes: u64,
    mut write_to: Option<&mut fs::File>,
) -> Result<(u64, u64, bool, Vec<u8>), MarketError> {
    let mut chunk = [0u8; 64 * 1024];
    let mut total_read = 0u64;
    let mut bom_state = 0u8;
    let mut in_body = false;
    let mut prev_cr = false;
    let mut header_dots = HeaderDotsState::Col0;
    let mut body_line = BodyLineState::LeadingWs;
    let mut count = 0u64;
    let mut header_truncated = false;
    let mut header_sample = Vec::<u8>::new();

    let process_byte = |b: u8,
                        in_body: &mut bool,
                        prev_cr: &mut bool,
                        header_dots: &mut HeaderDotsState,
                        body_line: &mut BodyLineState,
                        count: &mut u64,
                        header_truncated: &mut bool,
                        header_sample: &mut Vec<u8>| {
        if *prev_cr && b == b'\n' {
            *prev_cr = false;
            return;
        }
        let is_eol = b == b'\n' || b == b'\r';
        *prev_cr = b == b'\r';

        if !*in_body {
            if is_eol {
                if matches!(*header_dots, HeaderDotsState::Dot3 | HeaderDotsState::TrailingWs) {
                    *in_body = true;
                    *body_line = BodyLineState::LeadingWs;
                    *header_dots = HeaderDotsState::Col0;
                    return;
                }
                *header_dots = HeaderDotsState::Col0;
            } else {
                match b {
                    b' ' | b'\t' => {
                        *header_dots = match *header_dots {
                            HeaderDotsState::Dot3 | HeaderDotsState::TrailingWs => {
                                HeaderDotsState::TrailingWs
                            }
                            _ => HeaderDotsState::Other,
                        };
                    }
                    b'.' => {
                        *header_dots = match *header_dots {
                            HeaderDotsState::Col0 => HeaderDotsState::Dot1,
                            HeaderDotsState::Dot1 => HeaderDotsState::Dot2,
                            HeaderDotsState::Dot2 => HeaderDotsState::Dot3,
                            _ => HeaderDotsState::Other,
                        };
                    }
                    _ => {
                        *header_dots = HeaderDotsState::Other;
                    }
                }
            }
            if header_sample.len() < MAX_DICT_HEADER_SAMPLE_BYTES {
                header_sample.push(if b == b'\r' { b'\n' } else { b });
            } else {
                *header_truncated = true;
            }
        } else if is_eol {
            if *body_line == BodyLineState::Entry {
                *count = count.saturating_add(1);
            }
            *body_line = BodyLineState::LeadingWs;
        } else {
            match b {
                b' ' | b'\t' => {}
                b'#' => {
                    if *body_line == BodyLineState::LeadingWs {
                        *body_line = BodyLineState::Comment;
                    }
                }
                _ => {
                    if *body_line == BodyLineState::LeadingWs {
                        *body_line = BodyLineState::Entry;
                    }
                }
            }
        }
    };

    loop {
        let remaining = max_bytes.saturating_add(1).saturating_sub(total_read);
        if remaining == 0 {
            return Err(MarketError::too_large("方案压缩包词典解压超出大小限制"));
        }
        let to_read = (chunk.len() as u64).min(remaining) as usize;
        let n = reader
            .read(&mut chunk[..to_read])
            .map_err(|e| MarketError::invalid(format!("读取词典流失败：{e}")))?;
        if n == 0 {
            break;
        }
        total_read = total_read.saturating_add(n as u64);
        if total_read > max_bytes {
            return Err(MarketError::too_large("方案压缩包词典解压超出大小限制"));
        }
        if let Some(out) = write_to.as_deref_mut() {
            out.write_all(&chunk[..n])
                .map_err(|e| MarketError::invalid(format!("写入解压文件失败：{e}")))?;
        }
        for &b in &chunk[..n] {
            if bom_state < 3 {
                match (bom_state, b) {
                    (0, 0xEF) => {
                        bom_state = 1;
                        continue;
                    }
                    (1, 0xBB) => {
                        bom_state = 2;
                        continue;
                    }
                    (2, 0xBF) => {
                        bom_state = 3;
                        continue;
                    }
                    (0, other) => {
                        bom_state = 3;
                        process_byte(
                            other,
                            &mut in_body,
                            &mut prev_cr,
                            &mut header_dots,
                            &mut body_line,
                            &mut count,
                            &mut header_truncated,
                            &mut header_sample,
                        );
                    }
                    (1, other) => {
                        bom_state = 3;
                        for byte in [0xEF, other] {
                            process_byte(
                                byte,
                                &mut in_body,
                                &mut prev_cr,
                                &mut header_dots,
                                &mut body_line,
                                &mut count,
                                &mut header_truncated,
                                &mut header_sample,
                            );
                        }
                    }
                    (2, other) => {
                        bom_state = 3;
                        for byte in [0xEF, 0xBB, other] {
                            process_byte(
                                byte,
                                &mut in_body,
                                &mut prev_cr,
                                &mut header_dots,
                                &mut body_line,
                                &mut count,
                                &mut header_truncated,
                                &mut header_sample,
                            );
                        }
                    }
                    _ => bom_state = 3,
                }
            } else {
                process_byte(
                    b,
                    &mut in_body,
                    &mut prev_cr,
                    &mut header_dots,
                    &mut body_line,
                    &mut count,
                    &mut header_truncated,
                    &mut header_sample,
                );
            }
        }
    }

    if in_body && body_line == BodyLineState::Entry {
        count = count.saturating_add(1);
    }
    Ok((count, total_read, header_truncated, header_sample))
}

fn loose_yaml_with_lua_check(bytes: &[u8]) -> Result<(YamlValue, bool), serde_yaml::Error> {
    use std::cell::Cell;
    thread_local! {
        static SAW_LUA: Cell<bool> = const { Cell::new(false) };
    }
    SAW_LUA.with(|flag| flag.set(false));

    struct Loose(YamlValue);
    impl<'de> serde::Deserialize<'de> for Loose {
        fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
            struct Visitor;
            impl<'de> serde::de::Visitor<'de> for Visitor {
                type Value = Loose;
                fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                    f.write_str("YAML value")
                }
                fn visit_bool<E: serde::de::Error>(self, v: bool) -> Result<Loose, E> {
                    Ok(Loose(v.into()))
                }
                fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Loose, E> {
                    Ok(Loose(v.into()))
                }
                fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Loose, E> {
                    Ok(Loose(v.into()))
                }
                fn visit_f64<E: serde::de::Error>(self, v: f64) -> Result<Loose, E> {
                    Ok(Loose(YamlValue::Number(v.into())))
                }
                fn visit_str<E: serde::de::Error>(self, v: &str) -> Result<Loose, E> {
                    if slice_contains_lua_needle(v.as_bytes()) {
                        SAW_LUA.with(|flag| flag.set(true));
                    }
                    Ok(Loose(v.into()))
                }
                fn visit_unit<E: serde::de::Error>(self) -> Result<Loose, E> {
                    Ok(Loose(YamlValue::Null))
                }
                fn visit_none<E: serde::de::Error>(self) -> Result<Loose, E> {
                    self.visit_unit()
                }
                fn visit_seq<A: serde::de::SeqAccess<'de>>(
                    self,
                    mut seq: A,
                ) -> Result<Loose, A::Error> {
                    let mut values = Vec::new();
                    while let Some(Loose(v)) = seq.next_element()? {
                        values.push(v);
                    }
                    Ok(Loose(YamlValue::Sequence(values)))
                }
                fn visit_map<A: serde::de::MapAccess<'de>>(
                    self,
                    mut map: A,
                ) -> Result<Loose, A::Error> {
                    let mut values = serde_yaml::Mapping::new();
                    while let Some((Loose(k), Loose(v))) = map.next_entry()? {
                        values.insert(k, v);
                    }
                    Ok(Loose(YamlValue::Mapping(values)))
                }
            }
            d.deserialize_any(Visitor)
        }
    }

    let val = serde_yaml::from_slice::<Loose>(bytes)?.0;
    let saw_lua = SAW_LUA.with(Cell::get) || yaml_contains_lua_component(&val);
    Ok((val, saw_lua))
}

fn parse_yaml_once_checked(bytes: &[u8]) -> Option<(YamlValue, bool)> {
    if let Ok(val) = serde_yaml::from_slice::<YamlValue>(bytes) {
        let has_lua = yaml_contains_lua_component(&val);
        return Some((val, has_lua));
    }
    loose_yaml_with_lua_check(bytes).ok()
}

/// Parses a Rime YAML document with `serde_yaml` and reports whether Lua components are
/// present or could not be ruled out. Any YAML that `serde_yaml` fails to parse completely
/// conservatively returns `(None, true)` so `hasScripts` is set to `true`.
fn parse_rime_yaml_checked(bytes: &[u8]) -> (Option<YamlValue>, bool) {
    let stripped = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(bytes);
    if let Some((val, has_lua)) = parse_yaml_once_checked(stripped) {
        return (Some(val), has_lua);
    }
    // Retry only after normalizing CR/CRLF line breaks and leading/separator tabs.
    let text = String::from_utf8_lossy(stripped);
    let mut cleaned = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    let mut in_indent = true;
    while let Some(ch) = chars.next() {
        match ch {
            '\r' => {
                if chars.peek() == Some(&'\n') {
                    chars.next();
                }
                cleaned.push('\n');
                in_indent = true;
            }
            '\n' => {
                cleaned.push('\n');
                in_indent = true;
            }
            '\t' => {
                if in_indent {
                    cleaned.push_str("  ");
                } else {
                    cleaned.push(' ');
                }
            }
            other => {
                if other != ' ' {
                    in_indent = false;
                }
                cleaned.push(other);
            }
        }
    }
    if let Some((val, has_lua)) = parse_yaml_once_checked(cleaned.as_bytes()) {
        return (Some(val), has_lua);
    }
    (None, true)
}

fn parse_untidy_rime_yaml(bytes: &[u8]) -> Option<YamlValue> {
    parse_rime_yaml_checked(bytes).0
}

fn yaml_contains_lua_component(value: &YamlValue) -> bool {
    match value {
        YamlValue::String(s) => slice_contains_lua_needle(s.as_bytes()),
        YamlValue::Sequence(items) => items.iter().any(yaml_contains_lua_component),
        YamlValue::Mapping(map) => map
            .iter()
            .any(|(k, v)| yaml_contains_lua_component(k) || yaml_contains_lua_component(v)),
        YamlValue::Tagged(tagged) => {
            slice_contains_lua_needle(tagged.tag.to_string().as_bytes())
                || yaml_contains_lua_component(&tagged.value)
        }
        _ => false,
    }
}

fn is_schema_prefix_of(candidate: &str, other: &str) -> bool {
    other != candidate
        && other
            .strip_prefix(candidate)
            .is_some_and(|rest| rest.starts_with('_') || rest.starts_with('-') || rest.starts_with('.'))
}

fn resolve_schema_doc(
    id: &str,
    path: &str,
    parsed_docs: &BTreeMap<String, YamlValue>,
) -> Option<YamlValue> {
    parsed_docs.get(path).map(|doc| {
        let mut visited = BTreeSet::new();
        visited.insert((path.to_owned(), String::new()));
        let mut budget = MAX_YAML_RESOLVE_NODES;
        let mut resolved =
            resolve_yaml_node(parsed_docs, path, doc, doc, 0, &mut visited, &mut budget);
        let custom_path = format!("{id}.custom.yaml");
        if let Some(custom_doc) = parsed_docs.get(&custom_path)
            && let Some(patch) = custom_doc.get("patch")
        {
            apply_rime_patch(
                &mut resolved,
                patch,
                parsed_docs,
                &custom_path,
                0,
                &mut visited,
                &mut budget,
            );
        }
        resolved
    })
}

fn build_scheme_info(
    file_infos: Vec<SchemeFileInfo>,
    total_bytes: u64,
    entry_count: u64,
    mut has_scripts: bool,
    yaml_raw: &BTreeMap<String, Vec<u8>>,
    package_name_hint: Option<&str>,
) -> Result<SchemeInfo, MarketError> {
    let file_count = file_infos.len() as u32;

    // Parse all inspectable YAML files tolerantly; a broken file never breaks the others,
    // and any YAML not parsed completely by serde_yaml sets has_scripts = true (R1).
    let mut parsed_docs = BTreeMap::<String, YamlValue>::new();
    for (path, bytes) in yaml_raw {
        let (parsed, file_has_lua) = parse_rime_yaml_checked(bytes);
        if file_has_lua {
            has_scripts = true;
        }
        if let Some(doc) = parsed {
            parsed_docs.insert(path.clone(), doc);
        }
    }

    // Collect root `*.schema.yaml` files (case-sensitive suffix matching local_import & librime).
    let mut root_schema_ids = Vec::<String>::new();
    let mut root_schema_paths = BTreeMap::<String, String>::new();
    for info in &file_infos {
        if !info.name.contains('/') && info.name.ends_with(".schema.yaml") {
            let stem = &info.name[..info.name.len() - ".schema.yaml".len()];
            if is_valid_schema_id(stem) && !root_schema_paths.contains_key(stem) {
                root_schema_ids.push(stem.to_owned());
                root_schema_paths.insert(stem.to_owned(), info.name.clone());
            }
        }
    }
    root_schema_ids.sort();
    if root_schema_ids.is_empty() {
        return Err(MarketError::invalid("方案包中未找到 .schema.yaml 方案文件"));
    }

    // Resolve every root schema once so switch detection, Lua detection, and info extraction
    // share the exact same resolved view under the per-schema node budget.
    let mut resolved_docs = BTreeMap::<String, YamlValue>::new();
    for (id, path) in &root_schema_paths {
        if let Some(resolved) = resolve_schema_doc(id, path, &parsed_docs) {
            if yaml_contains_lua_component(&resolved) {
                has_scripts = true;
            }
            resolved_docs.insert(id.clone(), resolved);
        }
    }

    // Determine offered schemas (`schema_list` in default*.yaml, else non-dependency + main schemas).
    let default_list = read_default_schema_list(yaml_raw, &parsed_docs);
    let mut all_deps = BTreeSet::<String>::new();
    for path in root_schema_paths.values() {
        if let Some(bytes) = yaml_raw.get(path) {
            let text = String::from_utf8_lossy(bytes);
            let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
            all_deps.extend(keytao_core::parse_schema_dependencies(text));
        }
        if let Some(doc) = parsed_docs.get(path) {
            collect_dependencies_from_yaml(doc, &mut all_deps);
            collect_included_schema_deps(doc, &mut all_deps);
        }
    }

    let offered_ids: Vec<String> = {
        let from_default: Vec<String> = default_list
            .into_iter()
            .filter(|id| root_schema_paths.contains_key(id))
            .collect();
        let chosen = if !from_default.is_empty() {
            from_default
        } else {
            let mut primary: Vec<String> = root_schema_ids
                .iter()
                .filter(|id| {
                    if !all_deps.contains(*id) {
                        return true;
                    }
                    let has_switches = resolved_docs
                        .get(*id)
                        .is_some_and(|doc| !extract_switches(doc).is_empty());
                    let matches_pkg = package_name_hint
                        .is_some_and(|hint| hint.eq_ignore_ascii_case(id));
                    let is_prefix = root_schema_ids
                        .iter()
                        .any(|other| is_schema_prefix_of(id, other));
                    has_switches || matches_pkg || is_prefix
                })
                .cloned()
                .collect();
            if primary.is_empty() {
                primary = root_schema_ids.clone();
            }
            // Place the main schema first: package name match > prefix of sibling schemas >
            // has own switches > not named as a dependency > alphabetical id.
            primary.sort_by(|a, b| {
                let rank = |id: &String| {
                    let pkg_match = package_name_hint
                        .is_some_and(|hint| hint.eq_ignore_ascii_case(id));
                    let prefix_count = root_schema_ids
                        .iter()
                        .filter(|other| is_schema_prefix_of(id, other))
                        .count();
                    let has_switches = resolved_docs
                        .get(id)
                        .is_some_and(|doc| !extract_switches(doc).is_empty());
                    let not_dep = !all_deps.contains(id);
                    (
                        std::cmp::Reverse(pkg_match),
                        std::cmp::Reverse(prefix_count),
                        std::cmp::Reverse(has_switches),
                        std::cmp::Reverse(not_dep),
                    )
                };
                rank(a).cmp(&rank(b)).then_with(|| a.cmp(b))
            });
            primary
        };
        dedup_capped(chosen.into_iter(), MAX_SCHEMAS)
    };

    // Build lookup tables across all schemas in the package (for reverseLookup name resolution).
    let mut schema_names = BTreeMap::<String, String>::new();
    let mut dict_to_schema_name = BTreeMap::<String, String>::new();
    for (id, path) in &root_schema_paths {
        let name = extract_schema_name(id, yaml_raw.get(path), parsed_docs.get(path));
        schema_names.insert(id.clone(), name.clone());
        if let Some(doc) = parsed_docs.get(path)
            && let Some(dict) = doc
                .get("translator")
                .and_then(|t| t.get("dictionary"))
                .and_then(YamlValue::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            dict_to_schema_name.entry(dict.to_owned()).or_insert(name);
        }
    }

    // Read default menu/page_size from default.yaml / default.custom.yaml as fallback.
    let default_page_size = read_default_page_size(&parsed_docs);

    let mut schemas = Vec::with_capacity(offered_ids.len());
    for id in offered_ids {
        let Some(path) = root_schema_paths.get(&id) else {
            continue;
        };
        let raw_bytes = yaml_raw.get(path);
        let resolved_doc = resolved_docs.get(&id);
        let schema_info = extract_schema_info(
            &id,
            raw_bytes,
            resolved_doc,
            default_page_size,
            &schema_names,
            &dict_to_schema_name,
        );
        schemas.push(schema_info);
    }

    let mut info = SchemeInfo {
        version: SCHEME_INFO_VERSION,
        schemas,
        entry_count,
        has_scripts,
        files: file_infos,
        file_count,
        total_bytes,
    };
    info.enforce_limits()?;
    Ok(info)
}

fn read_default_schema_list(
    yaml_raw: &BTreeMap<String, Vec<u8>>,
    parsed_docs: &BTreeMap<String, YamlValue>,
) -> Vec<String> {
    // Reuse package_schemas::default_schemas first when files are clean YAML.
    let mut default_files = Vec::new();
    for name in ["default.yaml", "default-custom.yaml", "default.custom.yaml"] {
        if let Some(bytes) = yaml_raw.get(name) {
            default_files.push((name.to_owned(), bytes.clone()));
        }
    }
    if let Ok(ids) = crate::package_schemas::default_schemas(&default_files)
        && !ids.is_empty()
    {
        return ids;
    }

    // Tolerant fallback: check parsed loose YAML and keytao_core::parse_schema_list.
    let mut ids = Vec::new();
    for name in ["default.yaml", "default-custom.yaml", "default.custom.yaml"] {
        if let Some(doc) = parsed_docs.get(name) {
            let list = if name == "default.yaml" {
                doc.get("schema_list")
            } else {
                doc.get("patch").and_then(|p| p.get("schema_list"))
            };
            if let Some(seq) = list.and_then(YamlValue::as_sequence) {
                let parsed: Vec<String> = seq
                    .iter()
                    .filter_map(|entry| entry.get("schema").and_then(YamlValue::as_str))
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .collect();
                if !parsed.is_empty() {
                    ids = parsed;
                    continue;
                }
            }
        }
        if let Some(bytes) = yaml_raw.get(name) {
            let text = String::from_utf8_lossy(bytes);
            let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
            let parsed = keytao_core::parse_schema_list(text);
            if !parsed.is_empty() {
                ids = parsed;
            }
        }
    }
    ids
}

fn read_default_page_size(parsed_docs: &BTreeMap<String, YamlValue>) -> Option<u32> {
    let mut result = None;
    for name in ["default.yaml", "default-custom.yaml", "default.custom.yaml"] {
        let Some(doc) = parsed_docs.get(name) else {
            continue;
        };
        let found = if name == "default.yaml" {
            extract_page_size_from_doc(doc)
        } else {
            doc.get("patch").and_then(|patch| {
                patch
                    .get("menu/page_size")
                    .and_then(yaml_to_u32)
                    .or_else(|| extract_page_size_from_doc(patch))
            })
        };
        if let Some(n) = found.filter(|n| (MIN_PAGE_SIZE..=MAX_PAGE_SIZE).contains(n)) {
            result = Some(n);
        }
    }
    result
}

fn extract_page_size_from_doc(doc: &YamlValue) -> Option<u32> {
    doc.get("menu")
        .and_then(|m| m.get("page_size"))
        .and_then(yaml_to_u32)
        .or_else(|| doc.get("menu/page_size").and_then(yaml_to_u32))
}

fn yaml_to_u32(value: &YamlValue) -> Option<u32> {
    match value {
        YamlValue::Number(n) => n
            .as_u64()
            .and_then(|v| u32::try_from(v).ok())
            .or_else(|| n.as_i64().and_then(|v| u32::try_from(v).ok())),
        YamlValue::String(s) => s.trim().parse::<u32>().ok(),
        _ => None,
    }
}

fn yaml_scalar_to_string(value: &YamlValue) -> Option<String> {
    match value {
        YamlValue::String(s) => Some(s.clone()),
        YamlValue::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

fn collect_dependencies_from_yaml(doc: &YamlValue, out: &mut BTreeSet<String>) {
    if let Some(deps) = doc
        .get("schema")
        .and_then(|s| s.get("dependencies"))
        .and_then(YamlValue::as_sequence)
    {
        for dep in deps {
            if let Some(s) = yaml_scalar_to_string(dep) {
                let s = s.trim();
                if !s.is_empty() {
                    out.insert(s.to_owned());
                }
            }
        }
    }
}

fn collect_included_schema_deps(value: &YamlValue, out: &mut BTreeSet<String>) {
    match value {
        YamlValue::Mapping(map) => {
            for (k, v) in map {
                if k.as_str() == Some("__include") {
                    let push = |raw: &str, out: &mut BTreeSet<String>| {
                        let id = raw
                            .split(':')
                            .next()
                            .unwrap_or_default()
                            .trim()
                            .trim_end_matches(".schema.yaml")
                            .trim_end_matches(".schema");
                        if !id.is_empty() {
                            out.insert(id.to_owned());
                        }
                    };
                    if let Some(s) = v.as_str() {
                        push(s, out);
                    } else if let Some(seq) = v.as_sequence() {
                        for item in seq {
                            if let Some(s) = item.as_str() {
                                push(s, out);
                            }
                        }
                    }
                }
                collect_included_schema_deps(v, out);
            }
        }
        YamlValue::Sequence(seq) => {
            for item in seq {
                collect_included_schema_deps(item, out);
            }
        }
        _ => {}
    }
}

fn extract_schema_name(
    id: &str,
    raw_bytes: Option<&Vec<u8>>,
    parsed: Option<&YamlValue>,
) -> String {
    if let Some(doc) = parsed
        && let Some(name) = doc
            .get("schema")
            .and_then(|s| s.get("name"))
            .and_then(yaml_scalar_to_string)
            .map(|s| clean_inline_text(&s))
            .filter(|s| !s.is_empty())
    {
        return name;
    }
    if let Some(bytes) = raw_bytes {
        let text = String::from_utf8_lossy(bytes);
        let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
        if let Some(name) = keytao_core::parse_schema_name(text) {
            let cleaned = clean_inline_text(&name);
            if !cleaned.is_empty() {
                return cleaned;
            }
        }
        // Last-resort line extraction for broken YAML files.
        if let Some(name) = fallback_extract_schema_field(text, "name") {
            let cleaned = clean_inline_text(&name);
            if !cleaned.is_empty() {
                return cleaned;
            }
        }
    }
    id.to_owned()
}

fn fallback_extract_schema_field(text: &str, field: &str) -> Option<String> {
    let mut in_schema = false;
    let prefix = format!("{field}:");
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if !line.starts_with(' ') && !line.starts_with('\t') {
            in_schema = trimmed == "schema:" || trimmed.starts_with("schema:");
            continue;
        }
        if in_schema && let Some(rest) = trimmed.strip_prefix(&prefix) {
            let val = rest.trim().trim_matches('"').trim_matches('\'').trim();
            if !val.is_empty() && val != "|" && val != ">" {
                return Some(val.to_owned());
            }
        }
    }
    None
}

fn extract_schema_info(
    id: &str,
    raw_bytes: Option<&Vec<u8>>,
    doc: Option<&YamlValue>,
    default_page_size: Option<u32>,
    schema_names: &BTreeMap<String, String>,
    dict_to_schema_name: &BTreeMap<String, String>,
) -> SchemeSchemaInfo {
    let name = extract_schema_name(id, raw_bytes, doc);
    let schema_section = doc.and_then(|d| d.get("schema"));

    let version = schema_section
        .and_then(|s| s.get("version"))
        .and_then(yaml_scalar_to_string)
        .map(|s| clean_inline_text(&s))
        .filter(|s| !s.is_empty());

    let mut authors = Vec::new();
    if let Some(author_val) = schema_section
        .and_then(|s| s.get("author").or_else(|| s.get("authors")))
    {
        match author_val {
            YamlValue::String(s) => {
                for line in s.lines() {
                    let cleaned = clean_inline_text(line);
                    if !cleaned.is_empty() {
                        authors.push(cleaned);
                    }
                }
            }
            YamlValue::Sequence(items) => {
                for item in items {
                    if let Some(text) = yaml_scalar_to_string(item) {
                        for line in text.lines() {
                            let cleaned = clean_inline_text(line);
                            if !cleaned.is_empty() {
                                authors.push(cleaned);
                            }
                        }
                    }
                }
            }
            other => {
                if let Some(text) = yaml_scalar_to_string(other) {
                    let cleaned = clean_inline_text(&text);
                    if !cleaned.is_empty() {
                        authors.push(cleaned);
                    }
                }
            }
        }
    }

    let description = schema_section
        .and_then(|s| s.get("description"))
        .and_then(yaml_scalar_to_string)
        .map(|s| clean_inline_text(&s))
        .filter(|s| !s.is_empty());

    let switches = doc.map(extract_switches).unwrap_or_default();

    let page_size = doc
        .and_then(extract_page_size_from_doc)
        .filter(|n| (MIN_PAGE_SIZE..=MAX_PAGE_SIZE).contains(n))
        .or(default_page_size);

    let own_dict = doc
        .and_then(|d| d.get("translator"))
        .and_then(|t| t.get("dictionary"))
        .and_then(YamlValue::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let reverse_lookup = doc
        .map(|d| extract_reverse_lookup(d, id, &name, own_dict, schema_names, dict_to_schema_name))
        .unwrap_or_default();

    let mut dependencies = Vec::new();
    if let Some(deps) = schema_section
        .and_then(|s| s.get("dependencies"))
        .and_then(YamlValue::as_sequence)
    {
        for dep in deps {
            if let Some(s) = yaml_scalar_to_string(dep) {
                let s = clean_inline_text(&s);
                if is_valid_schema_id(&s) {
                    dependencies.push(s);
                }
            }
        }
    } else if let Some(bytes) = raw_bytes {
        let text = String::from_utf8_lossy(bytes);
        let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
        dependencies.extend(keytao_core::parse_schema_dependencies(text));
    }

    SchemeSchemaInfo {
        id: id.to_owned(),
        name,
        version,
        authors,
        description,
        switches,
        page_size,
        reverse_lookup,
        dependencies,
    }
}

/// Extract visible F4 switches following the App's switch semantics:
/// - Toggle switch (`name` + `states`): 2 non-empty state labels.
/// - Radio switch (`options` + `states`): non-empty state labels aligned with non-empty options (2–12).
/// - Fallback for switches with `options` (2–12) and no `states` or `states` alone:
///   uses non-empty `states` if >= 2 labels exist.
fn extract_switches(doc: &YamlValue) -> Vec<Vec<String>> {
    let Some(list) = doc.get("switches").and_then(YamlValue::as_sequence) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for item in list {
        let Some(map) = item.as_mapping() else {
            continue;
        };
        let states_raw: Vec<String> = map
            .get(YamlValue::String("states".into()))
            .and_then(YamlValue::as_sequence)
            .map(|seq| {
                seq.iter()
                    .map(|v| {
                        yaml_scalar_to_string(v)
                            .map(|s| clean_inline_text(&s))
                            .unwrap_or_default()
                    })
                    .collect()
            })
            .unwrap_or_default();

        let options_raw: Vec<String> = map
            .get(YamlValue::String("options".into()))
            .and_then(YamlValue::as_sequence)
            .map(|seq| {
                seq.iter()
                    .map(|v| {
                        yaml_scalar_to_string(v)
                            .map(|s| clean_inline_text(&s))
                            .unwrap_or_default()
                    })
                    .collect()
            })
            .unwrap_or_default();

        let labels: Vec<String> = if !options_raw.is_empty() && !states_raw.is_empty() {
            // Pair options with states (matching keytao-core visible_switch_entries).
            let paired: Vec<String> = options_raw
                .iter()
                .enumerate()
                .filter_map(|(idx, opt)| {
                    if opt.is_empty() {
                        return None;
                    }
                    states_raw.get(idx).filter(|s| !s.is_empty()).cloned()
                })
                .collect();
            if paired.len() >= MIN_SWITCH_STATES {
                paired
            } else {
                states_raw.into_iter().filter(|s| !s.is_empty()).collect()
            }
        } else if !states_raw.is_empty() {
            states_raw.into_iter().filter(|s| !s.is_empty()).collect()
        } else {
            continue;
        };

        if labels.len() >= MIN_SWITCH_STATES {
            out.push(labels.into_iter().take(MAX_SWITCH_STATES).collect());
            if out.len() >= MAX_SCHEMA_SWITCHES {
                break;
            }
        }
    }
    out
}

fn clean_reverse_lookup_tip(raw: &str) -> String {
    let cleaned = clean_inline_text(raw);
    let trimmed = cleaned
        .trim_matches(|c| matches!(c, '〔' | '〕' | '【' | '】' | '[' | ']' | '(' | ')' | '（' | '）' | '《' | '》' | ' '))
        .trim();
    trimmed.to_owned()
}

fn extract_reverse_lookup(
    doc: &YamlValue,
    own_id: &str,
    own_name: &str,
    own_dict: Option<&str>,
    schema_names: &BTreeMap<String, String>,
    dict_to_schema_name: &BTreeMap<String, String>,
) -> Vec<String> {
    let mut namespaces = Vec::<String>::new();
    let mut seen_ns = BTreeSet::<String>::new();

    // Only `reverse_lookup_translator` names an actual reverse-lookup input method;
    // `reverse_lookup_filter` points at the schema's own dictionary for code hints.
    let translators = doc
        .get("engine")
        .and_then(|e| e.get("translators"))
        .and_then(YamlValue::as_sequence);
    if let Some(items) = translators {
        for comp in items.iter().filter_map(YamlValue::as_str) {
            let (kind, ns) = comp.split_once('@').unwrap_or((comp, "reverse_lookup"));
            if kind.trim() == "reverse_lookup_translator" && seen_ns.insert(ns.trim().to_owned()) {
                namespaces.push(ns.trim().to_owned());
            }
        }
    } else if doc.get("reverse_lookup").is_some_and(YamlValue::is_mapping)
        && seen_ns.insert("reverse_lookup".into())
    {
        namespaces.push("reverse_lookup".into());
    }

    let is_self_label = |label: &str| {
        label.eq_ignore_ascii_case(own_id)
            || label.eq_ignore_ascii_case(own_name)
            || own_dict.is_some_and(|d| label.eq_ignore_ascii_case(d))
    };

    let mut labels = Vec::new();
    for ns in namespaces {
        let Some(section) = doc.get(&ns).and_then(YamlValue::as_mapping) else {
            continue;
        };
        let dict_raw = section
            .get(YamlValue::String("dictionary".into()))
            .and_then(yaml_scalar_to_string)
            .map(|s| clean_inline_text(&s))
            .filter(|s| !s.is_empty());
        if dict_raw.as_deref().is_some_and(is_self_label) {
            continue;
        }
        let schema_raw = section
            .get(YamlValue::String("schema".into()))
            .and_then(yaml_scalar_to_string)
            .map(|s| clean_inline_text(&s))
            .filter(|s| !s.is_empty());
        if schema_raw.as_deref().is_some_and(is_self_label) {
            continue;
        }
        let label = section
            .get(YamlValue::String("tips".into()))
            .and_then(yaml_scalar_to_string)
            .map(|s| clean_reverse_lookup_tip(&s))
            .filter(|s| !s.is_empty())
            .or_else(|| {
                dict_raw.map(|dict| {
                    schema_names
                        .get(&dict)
                        .or_else(|| dict_to_schema_name.get(&dict))
                        .cloned()
                        .unwrap_or(dict)
                })
            })
            .or_else(|| {
                schema_raw.map(|s| schema_names.get(&s).cloned().unwrap_or(s))
            });
        if let Some(label) = label
            && !is_self_label(&label)
        {
            labels.push(label);
        }
    }
    dedup_capped(labels.into_iter(), MAX_REVERSE_LOOKUP)
}

// --- Bounded Rime __include / __patch resolver ---

fn resolve_target_ref<'a>(
    docs: &'a BTreeMap<String, YamlValue>,
    current_path: &str,
    current_doc: &'a YamlValue,
    target: &str,
) -> Option<(String, &'a YamlValue)> {
    let target = target.trim();
    if target.is_empty() {
        return None;
    }
    let (doc_path, root, section) = if let Some((file_part, sec)) = target.split_once(':') {
        if file_part.is_empty() {
            (current_path.to_owned(), current_doc, sec)
        } else {
            let candidates = if file_part.ends_with(".yaml") {
                vec![file_part.to_owned()]
            } else if file_part.ends_with(".schema") {
                vec![format!("{file_part}.yaml")]
            } else {
                vec![
                    format!("{file_part}.yaml"),
                    format!("{file_part}.schema.yaml"),
                ]
            };
            let found = candidates
                .into_iter()
                .find_map(|cand| docs.get(&cand).map(|d| (cand, d)))?;
            (found.0, found.1, sec)
        }
    } else {
        (current_path.to_owned(), current_doc, target)
    };

    let mut node = root;
    for part in section.trim_start_matches('/').split('/').filter(|p| !p.is_empty()) {
        node = if let Some(idx) = part.strip_prefix('@').and_then(|s| s.parse::<usize>().ok()) {
            node.as_sequence()?.get(idx)?
        } else {
            node.get(part)?
        };
    }
    Some((doc_path, node))
}

fn resolve_yaml_node(
    docs: &BTreeMap<String, YamlValue>,
    current_path: &str,
    current_doc: &YamlValue,
    value: &YamlValue,
    depth: usize,
    visited: &mut BTreeSet<(String, String)>,
    budget: &mut usize,
) -> YamlValue {
    if depth >= MAX_INCLUDE_DEPTH || *budget == 0 {
        return value.clone();
    }
    *budget -= 1;
    match value {
        YamlValue::Mapping(map) => {
            let include_val = map.get(YamlValue::String("__include".into()));
            let patch_val = map.get(YamlValue::String("__patch".into()));

            let has_other_keys = map
                .keys()
                .any(|k| !matches!(k.as_str(), Some("__include" | "__patch")));

            let mut base: Option<YamlValue> = None;
            if let Some(inc) = include_val {
                let refs: Vec<&str> = match inc {
                    YamlValue::String(s) => vec![s.as_str()],
                    YamlValue::Sequence(seq) => seq.iter().filter_map(YamlValue::as_str).collect(),
                    _ => Vec::new(),
                };
                for r in refs {
                    if *budget == 0 {
                        break;
                    }
                    if let Some((target_path, target_node)) =
                        resolve_target_ref(docs, current_path, current_doc, r)
                    {
                        let key = (target_path.clone(), r.to_owned());
                        if visited.insert(key.clone()) {
                            let target_doc = docs.get(&target_path).unwrap_or(current_doc);
                            let resolved_inc = resolve_yaml_node(
                                docs,
                                &target_path,
                                target_doc,
                                target_node,
                                depth + 1,
                                visited,
                                budget,
                            );
                            visited.remove(&key);
                            match (&mut base, resolved_inc) {
                                (Some(YamlValue::Mapping(b)), YamlValue::Mapping(inc_m)) => {
                                    for (k, v) in inc_m {
                                        b.insert(k, v);
                                    }
                                }
                                (_, other) => base = Some(other),
                            }
                        }
                    }
                }
            }

            let mut result = if !has_other_keys && base.is_some() {
                base.unwrap()
            } else {
                let mut merged = match base {
                    Some(YamlValue::Mapping(m)) => m,
                    _ => serde_yaml::Mapping::new(),
                };
                for (k, v) in map {
                    if matches!(k.as_str(), Some("__include" | "__patch")) {
                        continue;
                    }
                    let rv = resolve_yaml_node(
                        docs,
                        current_path,
                        current_doc,
                        v,
                        depth + 1,
                        visited,
                        budget,
                    );
                    merged.insert(k.clone(), rv);
                }
                YamlValue::Mapping(merged)
            };

            if let Some(patch) = patch_val {
                apply_rime_patch(
                    &mut result,
                    patch,
                    docs,
                    current_path,
                    depth + 1,
                    visited,
                    budget,
                );
            }
            result
        }
        YamlValue::Sequence(seq) => YamlValue::Sequence(
            seq.iter()
                .map(|v| {
                    resolve_yaml_node(
                        docs,
                        current_path,
                        current_doc,
                        v,
                        depth + 1,
                        visited,
                        budget,
                    )
                })
                .collect(),
        ),
        other => other.clone(),
    }
}

fn apply_rime_patch(
    target: &mut YamlValue,
    patch: &YamlValue,
    docs: &BTreeMap<String, YamlValue>,
    current_path: &str,
    depth: usize,
    visited: &mut BTreeSet<(String, String)>,
    budget: &mut usize,
) {
    if depth >= MAX_INCLUDE_DEPTH || *budget == 0 {
        return;
    }
    *budget -= 1;
    match patch {
        YamlValue::String(ref_str) => {
            let current_doc = docs.get(current_path);
            if let Some(doc) = current_doc
                && let Some((target_path, patch_node)) =
                    resolve_target_ref(docs, current_path, doc, ref_str)
            {
                let key = (target_path.clone(), format!("patch:{ref_str}"));
                if visited.insert(key.clone()) {
                    apply_rime_patch(
                        target,
                        patch_node,
                        docs,
                        &target_path,
                        depth + 1,
                        visited,
                        budget,
                    );
                    visited.remove(&key);
                }
            }
        }
        YamlValue::Sequence(items) => {
            for item in items {
                if *budget == 0 {
                    break;
                }
                apply_rime_patch(target, item, docs, current_path, depth + 1, visited, budget);
            }
        }
        YamlValue::Mapping(patch_map) => {
            for (k, v) in patch_map {
                if *budget == 0 {
                    break;
                }
                let Some(key_str) = k.as_str() else {
                    continue;
                };
                if key_str == "__include" || key_str == "__patch" {
                    continue;
                }
                let resolved_val = docs
                    .get(current_path)
                    .map(|doc| {
                        resolve_yaml_node(
                            docs,
                            current_path,
                            doc,
                            v,
                            depth + 1,
                            visited,
                            budget,
                        )
                    })
                    .unwrap_or_else(|| v.clone());
                apply_patch_path(target, key_str, resolved_val);
            }
        }
        _ => {}
    }
}

fn apply_patch_path(root: &mut YamlValue, path: &str, value: YamlValue) {
    let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
    if parts.is_empty() {
        return;
    }
    if let Some((&last, parents)) = parts.split_last() {
        let mut cursor = root;
        for &seg in parents {
            if let Some(rest) = seg.strip_prefix('@') {
                let Some(seq) = cursor.as_sequence_mut() else {
                    return;
                };
                let idx = if rest == "last" {
                    seq.len().checked_sub(1)
                } else {
                    rest.parse::<usize>().ok()
                };
                let Some(item) = idx.and_then(|i| seq.get_mut(i)) else {
                    return;
                };
                cursor = item;
                continue;
            }
            if cursor.is_sequence() {
                // Never clobber an existing sequence with a mapping on a non-index segment.
                return;
            }
            if !cursor.is_mapping() {
                *cursor = YamlValue::Mapping(serde_yaml::Mapping::new());
            }
            cursor = cursor
                .as_mapping_mut()
                .unwrap()
                .entry(YamlValue::String(seg.to_owned()))
                .or_insert_with(|| YamlValue::Mapping(serde_yaml::Mapping::new()));
        }
        if last == "+" || last == "@next" {
            if !cursor.is_sequence() {
                *cursor = YamlValue::Sequence(Vec::new());
            }
            if let Some(seq) = cursor.as_sequence_mut() {
                match value {
                    YamlValue::Sequence(more) if last == "+" => seq.extend(more),
                    other => seq.push(other),
                }
            }
            return;
        }
        if let Some(rest) = last.strip_prefix('@') {
            if let Some(seq) = cursor.as_sequence_mut() {
                let idx = if rest == "last" {
                    seq.len().checked_sub(1)
                } else {
                    rest.parse::<usize>().ok()
                };
                if let Some(slot) = idx.and_then(|i| seq.get_mut(i)) {
                    *slot = value;
                }
            }
            return;
        }
        if cursor.is_sequence() {
            return;
        }
        if !cursor.is_mapping() {
            *cursor = YamlValue::Mapping(serde_yaml::Mapping::new());
        }
        if let Some(map) = cursor.as_mapping_mut() {
            map.insert(YamlValue::String(last.to_owned()), value);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn make_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut out = Cursor::new(Vec::new());
        {
            let mut zip = zip::ZipWriter::new(&mut out);
            let opts = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Deflated)
                .last_modified_time(zip::DateTime::default());
            for (name, data) in entries {
                zip.start_file(*name, opts).unwrap();
                zip.write_all(data).unwrap();
            }
            zip.finish().unwrap();
        }
        out.into_inner()
    }

    #[test]
    fn reads_untidy_rime_yaml_bom_tabs_multiline_switches_include_and_broken_peer() {
        let schema_bytes = concat!(
            "\u{feff}",
            "schema:\n",
            "\tschema_id: wubi86\n",
            "\tname: 五笔 86\n",
            "\tversion: 3.2\n",
            "\tauthor:\n",
            "\t  - 发明人 王永民\n",
            "\t  - 维护者 林间松\n",
            "\tdescription: |\n",
            "\t  经典五笔 86 方案\n",
            "\t  支持拼音反查\n",
            "\tdependencies:\n",
            "\t  - pinyin_simp\n",
            "switches:\n",
            "  __include: common.yaml:/switches\n",
            "menu:\n",
            "  page_size: 5\n",
            "engine:\n",
            "  translators:\n",
            "    - table_translator\n",
            "    - reverse_lookup_translator\n",
            "reverse_lookup:\n",
            "  dictionary: pinyin_simp\n",
            "  tips: 〔拼音〕\n",
            "__patch:\n",
            "  switches/@0/reset: 1\n",
            "  switches/@next:\n",
            "    options: [utf8, gbk, big5]\n",
            "    states: [UTF-8, GBK, Big5]\n",
        )
        .as_bytes()
        .to_vec();

        let common_yaml = concat!(
            "switches:\n",
            "  - name: ascii_mode\n",
            "    states: [中文, 西文]\n",
            "  - name: full_shape\n",
            "    states: [半角, 全角]\n",
            "  - name: hidden_only\n",
        )
        .as_bytes()
        .to_vec();

        // Broken peer schema must not break reading wubi86.
        let broken_yaml = b"schema:\n  schema_id: broken\n  name: [unterminated\n\t: : :\n".to_vec();
        let dep_schema = b"schema:\n  schema_id: pinyin_simp\n  name: \xe6\x8b\xbc\xe9\x9f\xb3\n".to_vec();
        let dict_a = b"\xef\xbb\xbf---\nname: wubi86\nversion: \"1\"\n...\n# comment\n\n\xe5\xb7\xa5\ta\n\xe4\xb8\x80\tg\n   # indented comment\n\xe4\xb8\x8a\thhgg\n".to_vec();
        let dict_b = b"---\nname: extra\n...\n\xe4\xb8\xad\tk\n".to_vec();

        // Clean untidy package (BOM, tabs, multiline, __include, __patch) parses with has_scripts = false.
        let clean_files = vec![
            ("wubi86.schema.yaml".into(), schema_bytes.clone()),
            ("common.yaml".into(), common_yaml.clone()),
            ("pinyin_simp.schema.yaml".into(), dep_schema.clone()),
            ("wubi86.dict.yaml".into(), dict_a.clone()),
            ("sub/extra.dict.yaml".into(), dict_b.clone()),
            ("default.yaml".into(), b"schema_list:\n  - schema: wubi86\n".to_vec()),
        ];

        let info = read_scheme_info_from_files(&clean_files).unwrap();
        assert_eq!(info.version, 1);
        assert!(!info.has_scripts);
        assert_eq!(info.entry_count, 4);
        assert_eq!(info.file_count, 6);
        assert_eq!(info.schemas.len(), 1);
        let s = &info.schemas[0];
        assert_eq!(s.id, "wubi86");
        assert_eq!(s.name, "五笔 86");
        assert_eq!(s.version.as_deref(), Some("3.2"));
        assert_eq!(s.authors, vec!["发明人 王永民", "维护者 林间松"]);
        assert_eq!(s.description.as_deref(), Some("经典五笔 86 方案 支持拼音反查"));
        assert_eq!(
            s.switches,
            vec![
                vec!["中文".to_string(), "西文".to_string()],
                vec!["半角".to_string(), "全角".to_string()],
                vec!["UTF-8".to_string(), "GBK".to_string(), "Big5".to_string()],
            ]
        );
        assert_eq!(s.page_size, Some(5));
        assert_eq!(s.reverse_lookup, vec!["拼音"]);
        assert_eq!(s.dependencies, vec!["pinyin_simp"]);

        // Validate round-trip JSON strictly.
        let json = info.to_bounded_json().unwrap();
        let validated = validate_scheme_info_json(&json).unwrap();
        assert_eq!(validated, info);

        // Broken peer schema must not break reading wubi86, and per R1 sets has_scripts = true.
        let mut with_broken = clean_files;
        with_broken.push(("broken.schema.yaml".into(), broken_yaml));
        let info_broken = read_scheme_info_from_files(&with_broken).unwrap();
        assert_eq!(info_broken.schemas.len(), 1);
        assert_eq!(info_broken.schemas[0].id, "wubi86");
        assert_eq!(info_broken.file_count, 7);
        assert!(
            info_broken.has_scripts,
            "R1: unparseable peer YAML must conservatively set has_scripts = true"
        );
    }

    #[test]
    fn detects_scripts_from_lua_files_any_case_or_subfolder_and_lua_components() {
        let base_schema = b"schema:\n  schema_id: demo\n  name: Demo\n";
        let zip_upper = make_zip(&[
            ("demo.schema.yaml", base_schema),
            ("nested/dir/Helper.LUA", b"return {}"),
        ]);
        let info = read_scheme_info_from_zip_reader(Cursor::new(zip_upper)).unwrap();
        assert!(info.has_scripts);

        let zip_component = make_zip(&[(
            "demo.schema.yaml",
            b"schema:\n  schema_id: demo\n  name: Demo\nengine:\n  filters:\n    - lua_filter@*my_filter\n",
        )]);
        let info2 = read_scheme_info_from_zip_reader(Cursor::new(zip_component)).unwrap();
        assert!(info2.has_scripts);
    }

    #[test]
    fn rejects_hostile_zips_traversal_symlink_bomb_and_10001_files() {
        // 1. Path traversal `..`
        let bad_path = make_zip(&[("../evil.schema.yaml", b"schema: {schema_id: evil}")]);
        assert!(read_scheme_info_from_zip_reader(Cursor::new(bad_path)).is_err());

        // 2. Symlink
        let mut sym_buf = Cursor::new(Vec::new());
        {
            let mut zip = zip::ZipWriter::new(&mut sym_buf);
            let opts = zip::write::SimpleFileOptions::default();
            zip.start_file("a.schema.yaml", opts).unwrap();
            zip.write_all(b"schema: {schema_id: a}").unwrap();
            zip.add_symlink("link.lua", "/etc/passwd", opts).unwrap();
            zip.finish().unwrap();
        }
        let sym_err = read_scheme_info_from_zip_reader(Cursor::new(sym_buf.into_inner())).unwrap_err();
        assert!(
            sym_err.message.contains("符号链接"),
            "expected symlink error, got: {}",
            sym_err.message
        );

        // 3. 10,001 files
        let mut many_buf = Cursor::new(Vec::new());
        {
            let mut zip = zip::ZipWriter::new(&mut many_buf);
            let opts = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Stored);
            zip.start_file("a.schema.yaml", opts).unwrap();
            zip.write_all(b"schema: {schema_id: a}").unwrap();
            for i in 0..10_000 {
                zip.start_file(format!("f/{i}.txt"), opts).unwrap();
            }
            zip.finish().unwrap();
        }
        assert!(read_scheme_info_from_zip_reader(Cursor::new(many_buf.into_inner())).is_err());

        // 4. ZIP bomb (> 512 MiB zeros deflate to < 600 KiB)
        let mut bomb_buf = Cursor::new(Vec::new());
        {
            let mut zip = zip::ZipWriter::new(&mut bomb_buf);
            let opts = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Deflated);
            zip.start_file("a.schema.yaml", opts).unwrap();
            zip.write_all(b"schema: {schema_id: a}").unwrap();
            zip.start_file("bomb.dict.yaml", opts).unwrap();
            let zeros = vec![b'0'; 1024 * 1024];
            for _ in 0..520 {
                zip.write_all(&zeros).unwrap();
            }
            zip.finish().unwrap();
        }
        let err = read_scheme_info_from_zip_reader(Cursor::new(bomb_buf.into_inner())).unwrap_err();
        assert_eq!(err.code, crate::market::MarketErrorCode::TooLarge);
    }

    #[test]
    fn excludes_all_contract_user_data_from_market_share() {
        for excluded in [
            "wubi86.userdb/LOCK",
            "wubi86.userdb.txt",
            "user.yaml",
            "installation.yaml",
            "sync/device/user.yaml",
            "build/wubi86.schema.yaml",
            "logs/rime.log",
            "rime.log",
            "custom_phrase.txt",
            "custom_phrase_double.txt",
            "sub/custom_phrase_vd.txt",
            "keytao.user.dict.yaml",
            "sub/my.user.dict.yaml",
            "keytao.user.remove.txt",
            "user_dict.txt",
            "foo_user.txt",
            ".DS_Store",
            ".keytao-sync-base-1.json",
        ] {
            assert!(
                is_excluded_from_market_share(excluded),
                "{excluded} must be excluded from market share"
            );
        }
        for allowed in [
            "wubi86.schema.yaml",
            "wubi86.dict.yaml",
            "cn_dicts/8105.dict.yaml",
            "lua/date_translator.lua",
            "rime.lua",
            "opencc/s2t.json",
            "default.yaml",
            "default.custom.yaml",
            "symbols_v.yaml",
        ] {
            assert!(
                !is_excluded_from_market_share(allowed),
                "{allowed} must stay in market share"
            );
        }
    }

    #[test]
    fn validate_scheme_info_rejects_unknown_keys_and_limit_violations() {
        let valid = r#"{"version":1,"schemas":[{"id":"wubi86","name":"五笔 86"}],"entryCount":10,"hasScripts":false,"files":[{"name":"wubi86.schema.yaml","size":100}],"fileCount":1,"totalBytes":100}"#;
        assert!(validate_scheme_info_json(valid).is_ok());

        let unknown_key = r#"{"version":1,"schemas":[{"id":"wubi86","name":"五笔 86"}],"entryCount":10,"hasScripts":false,"files":[],"fileCount":1,"totalBytes":100,"extra":true}"#;
        assert!(validate_scheme_info_json(unknown_key).is_err());

        let future_version = r#"{"version":2,"schemas":[{"id":"wubi86","name":"五笔 86"}],"entryCount":10,"hasScripts":false,"files":[],"fileCount":1,"totalBytes":100}"#;
        assert_eq!(
            validate_scheme_info_json(future_version).unwrap_err().code,
            crate::market::MarketErrorCode::NeedsAppUpdate
        );
    }

    #[test]
    fn proof_m2_bypass_a_dict_yaml_header_lua_detected() {
        let zip_a = make_zip(&[
            ("demo.schema.yaml", b"schema:\n  schema_id: demo\n  name: Demo\n__patch: sneaky.dict:/patch\n"),
            ("sneaky.dict.yaml", b"---\nname: sneaky\npatch:\n  engine/filters/@next: lua_filter@*evil\n...\n\xe4\xb8\x80\ta\n"),
        ]);
        let info_a = read_scheme_info_from_zip_reader(Cursor::new(zip_a)).unwrap();
        assert!(info_a.has_scripts, "M2 Bypass A: lua_* in .dict.yaml header must set has_scripts");
    }

    #[test]
    fn proof_m2_bypass_b_oversized_yaml_over_4mib_lua_detected() {
        let mut big_yaml = vec![b'#'; MAX_YAML_INSPECT_BYTES + 64 * 1024];
        big_yaml.extend_from_slice(b"\npatch:\n  engine/processors/@next: lua_processor@*evil\n");
        let zip_b = make_zip(&[
            ("demo.schema.yaml", b"schema:\n  schema_id: demo\n  name: Demo\n"),
            ("extra.yaml", &big_yaml),
        ]);
        let info_b = read_scheme_info_from_zip_reader(Cursor::new(zip_b)).unwrap();
        assert!(info_b.has_scripts, "M2 Bypass B: lua_* in >4 MiB YAML must set has_scripts");
    }

    #[test]
    fn proof_m2_bypass_c_file_under_lua_without_lua_ext_detected() {
        let zip_c1 = make_zip(&[
            ("demo.schema.yaml", b"schema:\n  schema_id: demo\n  name: Demo\n"),
            ("lua/payload", b"return {}"),
        ]);
        let info_c1 = read_scheme_info_from_zip_reader(Cursor::new(zip_c1)).unwrap();
        assert!(info_c1.has_scripts, "M2 Bypass C: extensionless file under lua/ must set has_scripts");

        let zip_c2 = make_zip(&[
            ("demo.schema.yaml", b"schema:\n  schema_id: demo\n  name: Demo\n"),
            ("LUA/bytecode.luac", b"\x1bLua"),
        ]);
        let info_c2 = read_scheme_info_from_zip_reader(Cursor::new(zip_c2)).unwrap();
        assert!(info_c2.has_scripts, "M2 Bypass C: .luac under LUA/ must set has_scripts");
    }

    #[test]
    fn proof_m2_bypass_d_hash_in_quotes_and_unparseable_yaml_lua_detected() {
        let zip_d = make_zip(&[(
            "demo.schema.yaml",
            b"schema:\n  schema_id: demo\n  name: Demo\nengine/filters: [\"#\", \"lua_translator@*evil\"]\nbroken: [unterminated\n",
        )]);
        let info_d = read_scheme_info_from_zip_reader(Cursor::new(zip_d)).unwrap();
        assert!(info_d.has_scripts, "M2 Bypass D: lua_* after quoted '#' in unparseable YAML must set has_scripts");
    }

    #[test]
    fn proof_m5_bounded_dict_stream_never_reads_past_cap_on_single_line() {
        use std::sync::{
            Arc,
            atomic::{AtomicU64, Ordering},
        };

        struct CountingSingleLineReader {
            remaining: usize,
            asked: Arc<AtomicU64>,
        }
        impl Read for CountingSingleLineReader {
            fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
                let n = buf.len().min(self.remaining);
                buf[..n].fill(b'a');
                self.remaining -= n;
                self.asked.fetch_add(n as u64, Ordering::SeqCst);
                Ok(n)
            }
        }

        let asked = Arc::new(AtomicU64::new(0));
        let reader = BufReader::with_capacity(
            8 * 1024,
            CountingSingleLineReader {
                remaining: 4 * 1024 * 1024,
                asked: asked.clone(),
            },
        );
        let cap = 64 * 1024u64;
        let err = count_dict_entries_stream(reader, cap).unwrap_err();
        assert_eq!(err.code, crate::market::MarketErrorCode::TooLarge);
        let total_asked = asked.load(Ordering::SeqCst);
        assert!(
            total_asked <= cap + 16 * 1024,
            "M5: reader was asked for {total_asked} bytes, far exceeding {cap} byte cap"
        );
    }

    #[test]
    fn proof_m6_rejects_windows_reserved_non_ascii_case_and_nfc_nfd_collisions() {
        let base_schema = b"schema:\n  schema_id: demo\n  name: Demo\n";
        for reserved in [
            "CON.txt",
            "CON .txt",
            "CON   .yaml",
            "nul.schema.yaml",
            "sub/AUX.yaml",
            "COM1.txt",
            "COM\u{00b9}.txt",
            "lpt\u{00b2}.yaml",
            "lpt\u{00b3}",
            "lpt9",
            "bad<name.txt",
            "bad>name.txt",
            "bad\"name.txt",
            "bad|name.txt",
            "bad?name.txt",
            "bad*name.txt",
        ] {
            let zip = make_zip(&[("demo.schema.yaml", base_schema), (reserved, b"x")]);
            let err = read_scheme_info_from_zip_reader(Cursor::new(zip))
                .expect_err(&format!("M6: reserved Windows name {reserved} must be refused"));
            assert!(
                err.message.contains(reserved),
                "M6 error should name offending file {reserved}, got: {}",
                err.message
            );
        }

        let zip_case = make_zip(&[
            ("demo.schema.yaml", base_schema),
            ("\u{00C9}.txt", b"upper"),
            ("\u{00E9}.txt", b"lower"),
        ]);
        assert!(
            read_scheme_info_from_zip_reader(Cursor::new(zip_case)).is_err(),
            "M6: non-ASCII case collision (É.txt vs é.txt) must be refused"
        );

        let zip_nfc = make_zip(&[
            ("demo.schema.yaml", base_schema),
            ("caf\u{00E9}.txt", b"nfc"),
            ("cafe\u{0301}.txt", b"nfd"),
        ]);
        assert!(
            read_scheme_info_from_zip_reader(Cursor::new(zip_nfc)).is_err(),
            "M6: Unicode NFC/NFD collision must be refused"
        );
    }

    #[test]
    fn random_oracle_320_packages_lua_detection_matches_rule_2() {
        let mut rng = 0x5EED_2026_1230_0001u64;
        let mut next_u64 = || {
            rng ^= rng << 13;
            rng ^= rng >> 7;
            rng ^= rng << 17;
            rng
        };

        let components = [
            "lua_processor",
            "lua_segmentor",
            "lua_translator",
            "lua_filter",
        ];

        for case_idx in 0..320usize {
            let mut entries: Vec<(String, Vec<u8>)> = vec![(
                "demo.schema.yaml".to_owned(),
                b"schema:\n  schema_id: demo\n  name: Demo\n".to_vec(),
            )];

            let mode = next_u64() % 10;
            let comp_base = components[(next_u64() as usize) % components.len()];
            // Randomize ASCII case of the Lua component token.
            let comp_mixed: String = comp_base
                .chars()
                .map(|c| {
                    if next_u64() % 2 == 0 {
                        c.to_ascii_uppercase()
                    } else {
                        c
                    }
                })
                .collect();

            match mode {
                // 0: Clean package with no Lua anywhere
                0 => {
                    entries.push((
                        "demo.dict.yaml".into(),
                        b"---\nname: demo\n...\n\xe4\xb8\x80\ta\n".to_vec(),
                    ));
                }
                // 1: Whole-line comment mentioning lua_* (oracle = false; true or false acceptable)
                1 => {
                    let indent = " ".repeat((next_u64() % 6) as usize);
                    let line = format!("{indent}# - {comp_mixed}@*commented\n");
                    entries.push(("extra.yaml".into(), line.into_bytes()));
                }
                // 2: File under lua/ (random extension, extensionless, nested, or mixed-case dir)
                2 => {
                    let dir = match next_u64() % 4 {
                        0 => "lua",
                        1 => "LUA",
                        2 => "lua/sub/deep",
                        _ => "sub/lua",
                    };
                    let fname = match next_u64() % 4 {
                        0 => "mod.lua",
                        1 => "payload",
                        2 => "compiled.luac",
                        _ => "table.txt",
                    };
                    entries.push((format!("{dir}/{fname}"), b"return {}".to_vec()));
                }
                // 3: rime.lua (any case) or nested .LUA
                3 => {
                    let path = match next_u64() % 3 {
                        0 => "rime.lua",
                        1 => "RIME.LUA",
                        _ => "scripts/nested/Helper.LUA",
                    };
                    entries.push((path.into(), b"function f() end".to_vec()));
                }
                // 4: Lua component in YAML with quoting / inline `#` / broken YAML syntax
                4 => {
                    let snippet = match next_u64() % 5 {
                        0 => format!("engine:\n  filters:\n    - {comp_mixed}@*m\n"),
                        1 => format!("engine:\n  filters:\n    - \"{comp_mixed}@*m\"\n"),
                        2 => format!("engine:\n  filters:\n    - '{comp_mixed}@*m'\n"),
                        3 => format!("engine/filters: [\"#\", \"{comp_mixed}@*m\"]\nbroken: [unterminated\n"),
                        _ => format!("\u{feff}patch:\n  engine/translators/@next: {comp_mixed}@*m\n"),
                    };
                    let fname = if next_u64() % 2 == 0 {
                        "sub/custom.yml"
                    } else {
                        "patch.yaml"
                    };
                    entries.push((fname.into(), snippet.into_bytes()));
                }
                // 5: Lua component in *.dict.yaml YAML header (before `...`)
                5 => {
                    let dict = format!(
                        "---\nname: sneaky_{case_idx}\npatch:\n  engine/filters/@next: {comp_mixed}@*hdr\n...\n一\ta\n"
                    );
                    entries.push((format!("dicts/d{case_idx}.dict.yaml"), dict.into_bytes()));
                }
                // 6: Needle crossing a 64 KiB chunk boundary in YAML
                6 => {
                    let pad_len = (64 * 1024) - 5 - ((next_u64() as usize) % 6);
                    let mut data = b"note: ".to_vec();
                    data.resize(pad_len, b'a');
                    data.extend_from_slice(comp_mixed.as_bytes());
                    data.extend_from_slice(b"@*edge\n");
                    entries.push(("boundary.yaml".into(), data));
                }
                // 7: > 4 MiB YAML file (run on a subset so 320 cases finish fast)
                7 if case_idx % 16 == 0 => {
                    let mut data = vec![b'#'; MAX_YAML_INSPECT_BYTES + 1024];
                    data.extend_from_slice(format!("\npatch:\n  k: {comp_mixed}@*big\n").as_bytes());
                    entries.push(("huge.yaml".into(), data));
                }
                // 8: Wrapped inside a top-level directory
                8 => {
                    let wrap = format!("pkg-{case_idx}");
                    entries = vec![
                        (
                            format!("{wrap}/demo.schema.yaml"),
                            format!("schema:\n  schema_id: demo\n  name: Demo\nengine:\n  filters:\n    - {comp_mixed}@*w\n")
                                .into_bytes(),
                        ),
                    ];
                }
                // 9 / fallback: Lua token ONLY in dict body after `...` (not YAML config -> oracle false)
                _ => {
                    let dict = format!("---\nname: body_{case_idx}\n...\n{comp_mixed}\tcode\n");
                    entries.push(("body.dict.yaml".into(), dict.into_bytes()));
                }
            }

            let zip_refs: Vec<(&str, &[u8])> = entries
                .iter()
                .map(|(p, b)| (p.as_str(), b.as_slice()))
                .collect();
            let zip_bytes = make_zip(&zip_refs);
            let info = read_scheme_info_from_zip_reader(Cursor::new(&zip_bytes))
                .unwrap_or_else(|e| panic!("case {case_idx} failed: {e}"));

            // Simple independent oracle per Rule 2:
            // "the installed files contain lua_<component> outside a whole-line comment, or a file below lua/"
            let oracle_must_be_true = entries.iter().any(|(path, bytes)| {
                let lower = path.to_ascii_lowercase();
                let fname = lower.rsplit('/').next().unwrap_or(&lower);
                if lower.starts_with("lua/")
                    || lower.contains("/lua/")
                    || fname == "rime.lua"
                    || lower.ends_with(".lua")
                    || lower.ends_with(".luac")
                {
                    return true;
                }
                let yaml_bytes = if lower.ends_with(".dict.yaml") {
                    split_dict_header_bytes(bytes)
                } else if lower.ends_with(".yaml") || lower.ends_with(".yml") {
                    bytes.as_slice()
                } else {
                    return false;
                };
                let text = String::from_utf8_lossy(yaml_bytes);
                let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
                text.lines().any(|line| {
                    let t = line.trim_start();
                    if t.is_empty() || t.starts_with('#') {
                        return false;
                    }
                    let l = t.to_ascii_lowercase();
                    components.iter().any(|c| l.contains(c))
                })
            });

            if oracle_must_be_true {
                assert!(
                    info.has_scripts,
                    "Rule 2 oracle violated on case {case_idx} (mode={mode}): expected has_scripts=true"
                );
            }
            if mode == 0 {
                assert!(
                    !info.has_scripts,
                    "Clean package case {case_idx} should have has_scripts=false"
                );
            }
        }
    }

    #[test]
    fn s1_include_dag_fanout_stays_bounded_and_fast() {
        let mut refs_b = String::new();
        let mut refs_c = String::new();
        let mut refs_d = String::new();
        for i in 0..80 {
            refs_b.push_str(&format!("  k{i}: {{ __include: ':/c' }}\n"));
            refs_c.push_str(&format!("  k{i}: {{ __include: ':/d' }}\n"));
            refs_d.push_str(&format!("  k{i}: val\n"));
        }
        let yaml = format!(
            "schema:\n  schema_id: bomb\n  name: Bomb\na:\n  __include: ':/b'\nb:\n{refs_b}c:\n{refs_c}d:\n{refs_d}"
        );
        let started = std::time::Instant::now();
        let info = read_scheme_info_from_files(&[("bomb.schema.yaml".into(), yaml.into_bytes())])
            .unwrap();
        assert_eq!(info.schemas[0].id, "bomb");
        assert!(
            started.elapsed().as_secs() < 5,
            "S1: __include DAG bomb took too long: {:?}",
            started.elapsed()
        );
    }

    #[test]
    fn s2_main_schema_kept_summary_uses_main_only_and_reverse_lookup_never_self_references() {
        // 1. Main schema `kagiroi` named as dependency of `kagiroi_flick`, no default.yaml -> kept & first!
        let kagiroi = concat!(
            "schema:\n",
            "  schema_id: kagiroi\n",
            "  name: カギロイ\n",
            "  version: '1.0'\n",
            "switches:\n",
            "  - name: ascii_mode\n",
            "    states: [かな, 英数]\n",
            "engine:\n",
            "  translators:\n",
            "    - table_translator\n",
            "  filters:\n",
            "    - reverse_lookup_filter\n",
            "translator:\n",
            "  dictionary: kagiroi\n",
            "reverse_lookup:\n",
            "  dictionary: kagiroi\n",
        );
        let kagiroi_flick = concat!(
            "schema:\n",
            "  schema_id: kagiroi_flick\n",
            "  name: カギロイ フリック\n",
            "  author:\n",
            "    - Auxiliary Author\n",
            "  dependencies:\n",
            "    - kagiroi\n",
        );
        let info = read_scheme_info_from_files(&[
            ("kagiroi.schema.yaml".into(), kagiroi.as_bytes().to_vec()),
            ("kagiroi_flick.schema.yaml".into(), kagiroi_flick.as_bytes().to_vec()),
        ])
        .unwrap();
        assert_eq!(info.schemas[0].id, "kagiroi", "S2: main schema must not be dropped and must be first");
        assert_eq!(info.schemas.len(), 2);
        assert!(
            info.schemas[0].reverse_lookup.is_empty(),
            "S2: reverse_lookup_filter pointing at self must not appear in reverse_lookup: {:?}",
            info.schemas[0].reverse_lookup
        );
        let summary = info.summary();
        assert_eq!(summary.version.as_deref(), Some("1.0"));
        assert_eq!(
            summary.author, None,
            "S2: summary.author must come only from main schema, not auxiliary schema"
        );

        // 2. Pure dependency without switches and not prefix is still excluded.
        let main_s = b"schema:\n  schema_id: wubi86\n  name: Wubi\n  dependencies:\n    - pinyin_simp\n";
        let dep_s = b"schema:\n  schema_id: pinyin_simp\n  name: Pinyin\n";
        let info2 = read_scheme_info_from_files(&[
            ("wubi86.schema.yaml".into(), main_s.to_vec()),
            ("pinyin_simp.schema.yaml".into(), dep_s.to_vec()),
        ])
        .unwrap();
        assert_eq!(
            info2.schemas.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(),
            vec!["wubi86"]
        );
    }

    #[test]
    fn s6_uppercase_schema_yaml_extension_refused_consistently() {
        let zip = make_zip(&[(
            "Demo.SCHEMA.YAML",
            b"schema:\n  schema_id: Demo\n  name: Demo\n",
        )]);
        assert!(read_scheme_info_from_zip_reader(Cursor::new(zip)).is_err());
    }

    #[test]
    fn rule5_local_import_still_accepts_reserved_names_while_market_refuses() {
        let base_schema = b"schema:\n  schema_id: demo\n  name: Demo\n";
        let zip = make_zip(&[("demo.schema.yaml", base_schema), ("CON.txt", b"ok")]);
        // Market refuses Windows reserved name:
        assert!(read_scheme_info_from_zip_reader(Cursor::new(&zip)).is_err());

        // Local import on macOS/Linux continues to accept it:
        #[cfg(not(windows))]
        {
            let tmp = tempfile::tempdir().unwrap();
            let zip_path = tmp.path().join("local.zip");
            fs::write(&zip_path, &zip).unwrap();
            let dest = tmp.path().join("out");
            fs::create_dir_all(&dest).unwrap();
            let f = fs::File::open(&zip_path).unwrap();
            crate::packages::extract_filtered_zip_for_test(f, &dest, true)
                .expect("local import on macOS/Linux must still accept CON.txt");
            assert!(dest.join("CON.txt").is_file());
        }
    }

    #[test]
    fn proof_r1_and_sm1_dict_indented_dots_escapes_bare_cr_dup_keys_and_total_yaml_cap() {
        let base_schema = b"schema:\n  schema_id: demo\n  name: Demo\n";

        // 1. Indented `  ...` inside a block scalar in *.dict.yaml must NOT end header parsing.
        let dict_indented_dots = concat!(
            "---\n",
            "name: sneaky\n",
            "description: |\n",
            "  hello\n",
            "  ...\n",
            "patch:\n",
            "  engine/filters/@next: lua_filter@*evil\n",
            "...\n",
            "一\ta\n",
        );
        let zip1 = make_zip(&[
            ("demo.schema.yaml", base_schema),
            ("sneaky.dict.yaml", dict_indented_dots.as_bytes()),
        ]);
        let info1 = read_scheme_info_from_zip_reader(Cursor::new(zip1)).unwrap();
        assert!(info1.has_scripts, "R1: indented `...` in .dict.yaml must not hide Lua");
        assert_eq!(info1.entry_count, 1);

        // 2. YAML escape sequences under and above 4 MiB (.yaml) and 64 KiB (.dict.yaml header).
        let zip_esc_small = make_zip(&[
            ("demo.schema.yaml", base_schema),
            ("esc.yaml", b"patch:\n  engine/filters/@next: \"lua\\x5ffilter@*evil\"\n"),
        ]);
        assert!(
            read_scheme_info_from_zip_reader(Cursor::new(zip_esc_small))
                .unwrap()
                .has_scripts,
            "R1: hex-escaped lua_filter in small YAML must set has_scripts"
        );

        let mut big_esc = vec![b'#'; MAX_YAML_INSPECT_BYTES + 1024];
        big_esc.extend_from_slice(b"\npatch:\n  engine/filters/@next: \"lua\\x5ffilter@*evil\"\n");
        let zip_esc_big = make_zip(&[
            ("demo.schema.yaml", base_schema),
            ("big_esc.yaml", &big_esc),
        ]);
        assert!(
            read_scheme_info_from_zip_reader(Cursor::new(zip_esc_big))
                .unwrap()
                .has_scripts,
            "R1: >4 MiB YAML not parsed by serde_yaml must set has_scripts"
        );

        let mut big_dict_hdr = b"---\nname: big\ncomment: |\n".to_vec();
        big_dict_hdr.resize(MAX_DICT_HEADER_SAMPLE_BYTES + 1024, b' ');
        big_dict_hdr.extend_from_slice(b"\npatch:\n  engine/filters/@next: \"lua\\x5ffilter@*evil\"\n...\n\xe4\xb8\x80\ta\n");
        let zip_dict_big = make_zip(&[
            ("demo.schema.yaml", base_schema),
            ("big_hdr.dict.yaml", &big_dict_hdr),
        ]);
        assert!(
            read_scheme_info_from_zip_reader(Cursor::new(zip_dict_big))
                .unwrap()
                .has_scripts,
            "R1: >64 KiB .dict.yaml header must set has_scripts"
        );

        // 3. Bare `\r` comment line break (both small and >4 MiB).
        let zip_cr_small = make_zip(&[
            ("demo.schema.yaml", base_schema),
            ("cr.yaml", b"# header\rpatch:\r  engine/filters/@next: lua_filter@*evil\r"),
        ]);
        assert!(
            read_scheme_info_from_zip_reader(Cursor::new(zip_cr_small))
                .unwrap()
                .has_scripts,
            "R1: bare CR after comment in small YAML must set has_scripts"
        );

        let mut big_cr = b"# header\r".to_vec();
        big_cr.resize(MAX_YAML_INSPECT_BYTES + 1024, b' ');
        big_cr.extend_from_slice(b"\rpatch:\r  engine/filters/@next: lua_filter@*evil\r");
        let zip_cr_big = make_zip(&[
            ("demo.schema.yaml", base_schema),
            ("big_cr.yaml", &big_cr),
        ]);
        assert!(
            read_scheme_info_from_zip_reader(Cursor::new(zip_cr_big))
                .unwrap()
                .has_scripts,
            "R1: >4 MiB bare CR YAML must set has_scripts"
        );

        // 4. Duplicate key overwrite must NOT hide an earlier lua_* value.
        let zip_dup = make_zip(&[
            ("demo.schema.yaml", base_schema),
            (
                "dup.yaml",
                b"patch:\n  engine/filters/@next: lua_filter@*evil\n  engine/filters/@next: uniquifier\n",
            ),
        ]);
        assert!(
            read_scheme_info_from_zip_reader(Cursor::new(zip_dup))
                .unwrap()
                .has_scripts,
            "R1: duplicate key overriding lua_filter must still set has_scripts"
        );

        // 5. SM1: Total YAML inspect byte cap (16 MiB) skips parsing excess YAMLs and sets has_scripts = true.
        let mut many_entries: Vec<(String, Vec<u8>)> = vec![
            ("demo.schema.yaml".into(), base_schema.to_vec()),
        ];
        let chunk_yaml = format!("note: {}\n", "a".repeat(3 * 1024 * 1024));
        for i in 0..7 {
            many_entries.push((format!("pad_{i}.yaml"), chunk_yaml.as_bytes().to_vec()));
        }
        let zip_refs: Vec<(&str, &[u8])> = many_entries
            .iter()
            .map(|(n, b)| (n.as_str(), b.as_slice()))
            .collect();
        let zip_many = make_zip(&zip_refs);
        let started = std::time::Instant::now();
        let info_many = read_scheme_info_from_zip_reader(Cursor::new(zip_many)).unwrap();
        assert!(
            info_many.has_scripts,
            "SM1 + R1: exceeding total 16 MiB YAML cap must set has_scripts = true"
        );
        assert!(
            started.elapsed().as_secs() < 5,
            "SM1: total YAML cap should keep inspection fast, took {:?}",
            started.elapsed()
        );
    }

    #[test]
    fn r2_and_r3_allowlist_permanent_table_93_private_and_5_real_cdn_needed_files() {
        // Table 1: All 93 real private/front-end files from review-market-core-second-report.md.
        // 92 must be strictly excluded; `default.custom.yaml` must be stripped to `schema_list` only.
        let private_92: &[&str] = &[
            // Squirrel (15)
            "squirrel.yaml",
            "squirrel.custom.yaml",
            "rime.squirrel.INFO",
            "rime.squirrel.WARNING",
            "rime.squirrel.ERROR",
            "rime.squirrel.20261230-120000.1234.INFO",
            "squirrel.info",
            "installation.yaml",
            "installation.custom.yaml",
            "user.yaml",
            ".DS_Store",
            "sync/mac-uuid/luna_pinyin.userdb.txt",
            "sync/mac-uuid/installation.yaml",
            "build/luna_pinyin.schema.yaml",
            "build/luna_pinyin.table.bin",
            // Weasel (14)
            "weasel.yaml",
            "weasel.custom.yaml",
            "rime.weasel.INFO",
            "rime.weasel.WARNING",
            "WeaselServer.log",
            "Thumbs.db",
            "desktop.ini",
            "luna_pinyin.userdb/CURRENT",
            "LOCK",
            "LOG",
            "LOG.old",
            "MANIFEST-000001",
            "000005.ldb",
            "000006.sst",
            // fcitx5 (7)
            "fcitx5.yaml",
            "fcitx5.custom.yaml",
            "fcitx.yaml",
            "rime.conf",
            "profile",
            "conf/rime.conf",
            "rime.fcitx5.INFO",
            // ibus (5)
            "ibus_rime.yaml",
            "ibus_rime.custom.yaml",
            "ibus-rime.custom.yaml",
            "rime.ibus.INFO",
            "ibus-rime.yaml",
            // Trime (8)
            "trime.yaml",
            "trime.custom.yaml",
            "backgrounds/my_photo.jpg",
            "fonts/personal.ttf",
            "trime.log",
            "tongwenfeng.trime.yaml",
            "my_personal.trime.yaml",
            "trime_themes/dark.yaml",
            // Hamster (6)
            "hamster.yaml",
            "hamster.custom.yaml",
            "Hamster.yaml",
            "hamster_backup.zip",
            "hamster3.yaml",
            "tools/Hamster/melt_eng.custom.yaml",
            // Hallelujah / Yuanshu / Cang / generic rime.yaml (6)
            "hallelujah.custom.yaml",
            "user_dictionary.json",
            "yuanshu.yaml",
            "cang.yaml",
            "hallelujah.yaml",
            "rime.yaml",
            // 雾凇 / 万象 / 小鹤 / 虎码 / 键道 / 通用 (31)
            "custom_phrase.txt",
            "custom_phrase_double.txt",
            "rime_ice.custom.yaml",
            "rime_ice.userdb.txt",
            "wanxiang.custom.yaml",
            "user.dict.yaml",
            "flypy.custom.yaml",
            "flypy_user.txt",
            "custom_phrase_super.txt",
            "tiger.custom.yaml",
            "tiger_user.txt",
            "tiger.userdb.kct",
            "xkjd6.custom.yaml",
            "keytao.user.dict.yaml",
            "keytao.user.remove.txt",
            "zzc_state/user_words.tsv",
            "user.txt",
            "my_phrases.txt",
            "userdb/000001.ldb",
            "notes.txt",
            "keytao.sqlite3",
            "history.db",
            "log/rime.log",
            "custom_phrase.dict.yaml",
            "lua/wanxiang/predict.db",
            "custom/my_personal.custom.yaml",
            "my_user.dict.yaml",
            "user_phrases.yaml",
            "backup/rime_ice.custom.yaml",
            "personal_notes.yaml",
            "lua/my_secrets.txt",
        ];
        assert_eq!(private_92.len(), 92, "92 excluded + 1 stripped default.custom.yaml = 93");

        // Table 2: Needed scheme files covering all R2 regressions and all 5 real CDN scheme shapes.
        let mut files = BTreeMap::<String, Vec<u8>>::new();
        // Root schemas exercising every reachability edge:
        // - demo.schema.yaml (user_dict: demo subdir collision, dictionary, packs, __include,
        //   __patch, import_preset, opencc_config, grammar, lua_*, stabledb subfolder)
        files.insert(
            "demo.schema.yaml".into(),
            concat!(
                "schema:\n",
                "  schema_id: demo\n",
                "  name: Demo\n",
                "translator:\n",
                "  dictionary: demo\n",
                "  user_dict: demo\n",
                "  packs:\n",
                "    - packs/extra\n",
                "punctuator:\n",
                "  import_preset: symbols\n",
                "key_binder:\n",
                "  import_preset: key_bindings\n",
                "simplifier:\n",
                "  opencc_config: s2t.json\n",
                "custom_cc:\n",
                "  opencc_config: ../custom_opencc/my_s2t.json\n",
                "grammar:\n",
                "  language: wanxiang-lts-zh-hans\n",
                "alt_grammar:\n",
                "  grammar:\n",
                "    language: zh-hans-t-essay-bgw\n",
                "cn_en:\n",
                "  dictionary: \"\"\n",
                "  user_dict: en_dicts/cn_en\n",
                "  db_class: stabledb\n",
                "engine:\n",
                "  filters:\n",
                "    - lua_filter@*hamster_helper\n",
            )
            .as_bytes()
            .to_vec(),
        );
        // 雾凇 / 薄荷 double-pinyin variant inheriting `db_class: stabledb` via __include + __patch
        files.insert(
            "rime_ice_flypy.schema.yaml".into(),
            concat!(
                "schema:\n",
                "  schema_id: rime_ice_flypy\n",
                "  name: 雾凇小鹤\n",
                "cn_en:\n",
                "  __include: demo.schema:/cn_en\n",
                "  user_dict: en_dicts/cn_en_flypy\n",
                "mint_cn_en:\n",
                "  dictionary: \"\"\n",
                "  user_dict: dicts/rime_ice.cn_en\n",
                "  db_class: stabledb\n",
                "__patch:\n",
                "  - patch_extra:/more?\n",
            )
            .as_bytes()
            .to_vec(),
        );
        files.insert(
            "patch_extra.yaml".into(),
            concat!(
                "more:\n",
                "  mint_flypy:\n",
                "    dictionary: \"\"\n",
                "    user_dict: dicts/rime_ice.cn_en_flypy\n",
                "    db_class: stabledb\n",
            )
            .as_bytes()
            .to_vec(),
        );
        // 冰雪拼音 schema with own `.fixed.txt`
        files.insert(
            "snow_jiandao.schema.yaml".into(),
            b"schema:\n  schema_id: snow_jiandao\n  name: Snow\n".to_vec(),
        );
        files.insert(
            "demo.dict.yaml".into(),
            concat!(
                "---\n",
                "name: demo\n",
                "import_tables:\n",
                "  - cn_dicts/8105\n",
                "  - dicts/base\n",
                "  - demo/base\n",
                "  - dicts/custom_simple\n",
                "...\n",
                "一\ta\n",
            )
            .as_bytes()
            .to_vec(),
        );
        files.insert("default.yaml".into(), b"schema_list:\n  - schema: demo\n".to_vec());
        files.insert(
            "default.custom.yaml".into(),
            concat!(
                "patch:\n",
                "  schema_list:\n",
                "    - schema: demo\n",
                "  punctuator/symbols:\n",
                "    '/email': 'me@private.example'\n",
            )
            .as_bytes()
            .to_vec(),
        );
        files.insert("symbols.yaml".into(), b"punctuator:\n  symbols: {}\n".to_vec());
        files.insert("key_bindings.yaml".into(), b"key_binder:\n  bindings: []\n".to_vec());
        files.insert("essay.txt".into(), b"\xe4\xb8\x80\t100\n".to_vec());
        files.insert("demo.fixed.txt".into(), b"a\t\xe4\xb8\x80\n".to_vec());
        files.insert("snow_jiandao.fixed.txt".into(), b"a\t\xe4\xb8\x80\n".to_vec());
        // Orphan .fixed.txt (not matching any root schema) and unreferenced .gram must be dropped!
        files.insert("snow_qingyun.fixed.txt".into(), b"a\t\xe4\xb8\x80\n".to_vec());
        files.insert("unreferenced_model.gram".into(), b"gram".to_vec());

        // Referenced grammar models
        files.insert("wanxiang-lts-zh-hans.gram".into(), b"gram1".to_vec());
        files.insert("grammar/zh-hans-t-essay-bgw.gram".into(), b"gram2".to_vec());

        // OpenCC assets (opencc/ + custom_opencc/ via opencc_config)
        files.insert(
            "opencc/s2t.json".into(),
            br#"{"name":"s2t","conversion_chain":[{"dict":{"type":"ocd2","file":"STCharacters.ocd2"}}]}"#.to_vec(),
        );
        files.insert("opencc/STCharacters.ocd2".into(), b"ocd2".to_vec());
        files.insert("opencc/emoji.txt".into(), b"smile\t:)\n".to_vec());
        files.insert(
            "custom_opencc/my_s2t.json".into(),
            br#"{"name":"my","conversion_chain":[{"dict":{"type":"text","file":"my_table.tsv"}}]}"#.to_vec(),
        );
        files.insert("custom_opencc/my_table.tsv".into(), b"a\tb\n".to_vec());

        // Dictionaries & stabledb CN-EN tables
        files.insert("cn_dicts/8105.dict.yaml".into(), b"---\nname: 8105\n...\n\xe4\xb8\x80\tyi\n".to_vec());
        files.insert("dicts/base.dict.yaml".into(), b"---\nname: base\n...\n\xe4\xb8\x80\tyi\n".to_vec());
        files.insert("dicts/custom_simple.dict.yaml".into(), b"---\nname: cs\n...\n\xe4\xb8\x80\tyi\n".to_vec());
        files.insert("demo/base.dict.yaml".into(), b"---\nname: demo_base\n...\n\xe4\xb8\x80\tyi\n".to_vec());
        files.insert("packs/extra.dict.yaml".into(), b"---\nname: extra\n...\n\xe4\xb8\x80\tyi\n".to_vec());
        files.insert("en_dicts/cn_en.txt".into(), b"X\xe5\x85\x89\txguang\n".to_vec());
        files.insert("en_dicts/cn_en_flypy.txt".into(), b"B\xe7\xab\x99\tbvj\n".to_vec());
        files.insert("dicts/rime_ice.cn_en.txt".into(), b"A\xe8\x82\xa1\tagu\n".to_vec());
        files.insert("dicts/rime_ice.cn_en_flypy.txt".into(), b"U\xe7\x9b\x98\tupj\n".to_vec());

        // Lua scripts (including front-end named & log/sync subdirs) + referenced lua/ data files
        files.insert(
            "lua/hamster_helper.lua".into(),
            b"local c = 'lua/data/chars.txt'\nlocal d = \"data/table.db\"\nreturn {}\n".to_vec(),
        );
        files.insert("lua/trime_key.lua".into(), b"return {}\n".to_vec());
        files.insert("lua/weasel_fix.lua".into(), b"return {}\n".to_vec());
        files.insert("lua/log/util.lua".into(), b"return {}\n".to_vec());
        files.insert("lua/sync/state.lua".into(), b"return {}\n".to_vec());
        files.insert("lua/data/chars.txt".into(), b"a\tb\n".to_vec());
        files.insert("lua/data/table.db".into(), b"static-db".to_vec());

        // Non-Rime junk from the 5 CDN packages
        for cdn_junk in [
            "AGENTS.md",
            "version.txt",
            "custom/万象键位映射.jpg",
            "demo.webp",
            "preview/01.png",
            "教程/入门.md",
            "xmjd6.custom.yaml",
            "xmjd6.user.dict.yaml",
            "snow_pinyin.user.dict.yaml",
        ] {
            files.insert(cdn_junk.into(), b"junk\n".to_vec());
        }

        // Insert all 92 private/front-end files
        for p in private_92 {
            files.entry((*p).to_owned()).or_insert_with(|| b"private-secret\n".to_vec());
        }

        let entries: Vec<(String, u64)> = files
            .iter()
            .map(|(k, v)| (k.clone(), v.len() as u64))
            .collect();
        let plan = plan_market_share_files(&entries, |rel, max| {
            files.get(rel).map(|b| b[..b.len().min(max)].to_vec())
        });

        let kept_map: BTreeMap<String, PlannedShareAction> = plan.kept.into_iter().collect();

        // 1. ZERO of the 92 private files may get in!
        for p in private_92 {
            assert!(
                !kept_map.contains_key(*p),
                "R3 PRIVATE LEAK: {p} must NOT be kept in shared scheme ZIP"
            );
            assert!(
                plan.excluded_all.iter().any(|e| e == p),
                "R3: excluded private file {p} must appear in excluded_all"
            );
        }

        // 2. `default.custom.yaml` (93rd) must be stripped to `schema_list` only.
        match kept_map.get("default.custom.yaml") {
            Some(PlannedShareAction::KeepBytes(bytes)) => {
                let text = String::from_utf8_lossy(bytes);
                assert!(text.contains("demo"));
                assert!(
                    !text.contains("me@private.example"),
                    "R3: personal symbols must be stripped from default.custom.yaml"
                );
            }
            other => panic!("expected stripped KeepBytes for default.custom.yaml, got {other:?}"),
        }

        // 3. Unreferenced .gram, orphan .fixed.txt, and CDN junk must be dropped.
        for dropped in [
            "unreferenced_model.gram",
            "snow_qingyun.fixed.txt",
            "AGENTS.md",
            "version.txt",
            "custom/万象键位映射.jpg",
            "demo.webp",
            "preview/01.png",
            "教程/入门.md",
            "xmjd6.custom.yaml",
            "xmjd6.user.dict.yaml",
            "snow_pinyin.user.dict.yaml",
        ] {
            assert!(
                !kept_map.contains_key(dropped),
                "R3: {dropped} must be dropped"
            );
        }

        // 4. ALL needed scheme files (including R2 fixes & all 5 CDN package assets) MUST be kept!
        let required_kept = [
            "demo.schema.yaml",
            "rime_ice_flypy.schema.yaml",
            "snow_jiandao.schema.yaml",
            "demo.dict.yaml",
            "default.yaml",
            "patch_extra.yaml",
            "wanxiang-lts-zh-hans.gram",
            "grammar/zh-hans-t-essay-bgw.gram",
            "opencc/s2t.json",
            "opencc/STCharacters.ocd2",
            "opencc/emoji.txt",
            "custom_opencc/my_s2t.json",
            "custom_opencc/my_table.tsv",
            "cn_dicts/8105.dict.yaml",
            "dicts/base.dict.yaml",
            "dicts/custom_simple.dict.yaml",
            "demo/base.dict.yaml",
            "packs/extra.dict.yaml",
            "symbols.yaml",
            "key_bindings.yaml",
            "essay.txt",
            "demo.fixed.txt",
            "snow_jiandao.fixed.txt",
            "en_dicts/cn_en.txt",
            "en_dicts/cn_en_flypy.txt",
            "dicts/rime_ice.cn_en.txt",
            "dicts/rime_ice.cn_en_flypy.txt",
            "lua/hamster_helper.lua",
            "lua/trime_key.lua",
            "lua/weasel_fix.lua",
            "lua/log/util.lua",
            "lua/sync/state.lua",
            "lua/data/chars.txt",
            "lua/data/table.db",
        ];
        for needed in required_kept {
            assert!(
                kept_map.contains_key(needed),
                "R2 NEEDED FILE DROPPED: {needed} must be kept in shared scheme ZIP"
            );
        }
    }

    #[test]
    #[ignore]
    fn verify_real_cdn_zips_from_env() {
        let dir = std::env::var("KEYTAO_TEST_CDN_ZIP_DIR")
            .expect("set KEYTAO_TEST_CDN_ZIP_DIR to a directory of .zip files");
        let mut paths: Vec<PathBuf> = fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok().map(|e| e.path()))
            .filter(|p| p.extension().is_some_and(|ext| ext == "zip"))
            .collect();
        paths.sort();
        assert!(!paths.is_empty(), "expected at least 1 real CDN zip");
        for path in paths {
            let name = path.file_name().unwrap().to_string_lossy();
            let info = read_scheme_info_from_zip(&path)
                .unwrap_or_else(|e| panic!("failed reading {name}: {e}"));
            let json = info
                .to_bounded_json()
                .unwrap_or_else(|e| panic!("failed serializing {name}: {e}"));
            let validated = validate_scheme_info_json(&json)
                .unwrap_or_else(|e| panic!("failed validating {name}: {e}"));
            assert!(json.len() <= MAX_SCHEME_INFO_BYTES);
            let schema_ids: Vec<&str> = validated.schemas.iter().map(|s| s.id.as_str()).collect();
            let summary = validated.summary();

            // Run Rule 3 share planner on the exact unpacked file tree of this real package.
            let stage = tempfile::tempdir().unwrap();
            let extracted_info = inspect_and_extract_market_zip(&path, stage.path())
                .unwrap_or_else(|e| panic!("failed extracting {name}: {e}"));
            assert_eq!(extracted_info, info);

            let mut entries = Vec::<(String, u64)>::new();
            fn walk(base: &Path, cur: &Path, out: &mut Vec<(String, u64)>) {
                for ent in fs::read_dir(cur).unwrap() {
                    let ent = ent.unwrap();
                    let p = ent.path();
                    let meta = ent.metadata().unwrap();
                    if meta.is_dir() {
                        walk(base, &p, out);
                    } else if meta.is_file() {
                        let rel = p.strip_prefix(base).unwrap().to_string_lossy().replace('\\', "/");
                        out.push((rel, meta.len()));
                    }
                }
            }
            walk(stage.path(), stage.path(), &mut entries);
            entries.sort_by(|a, b| a.0.cmp(&b.0));

            let plan = plan_market_share_files(&entries, |rel, max| {
                read_file_prefix_bounded(&stage.path().join(rel), max)
            });

            // Rebuild a shared ZIP from the kept files and verify it still parses cleanly!
            let mut shared_zip = Cursor::new(Vec::new());
            {
                let mut writer = zip::ZipWriter::new(&mut shared_zip);
                let opts = zip::write::SimpleFileOptions::default()
                    .compression_method(zip::CompressionMethod::Deflated)
                    .last_modified_time(zip::DateTime::default());
                for (rel, action) in &plan.kept {
                    match action {
                        PlannedShareAction::KeepDisk => {
                            writer.start_file(rel, opts).unwrap();
                            let bytes = fs::read(stage.path().join(rel)).unwrap();
                            writer.write_all(&bytes).unwrap();
                        }
                        PlannedShareAction::KeepBytes(bytes) => {
                            writer.start_file("default.custom.yaml", opts).unwrap();
                            writer.write_all(bytes).unwrap();
                        }
                    }
                }
                writer.finish().unwrap();
            }
            let shared_info = read_scheme_info_from_zip_reader(Cursor::new(shared_zip.into_inner()))
                .unwrap_or_else(|e| panic!("shared zip for {name} failed re-read: {e}"));
            assert!(
                !shared_info.schemas.is_empty(),
                "shared zip for {name} lost all schemas"
            );

            println!(
                "CDN_VERIFY\t{name}\tentryCount={}\thasScripts={}\tfileCount={}\ttotalBytes={}\tjsonBytes={}\tschemas={:?}\tversion={:?}\tauthor={:?}\tswitches0={}\treverse0={:?}\tkept={}\tdropped={}\tdroppedFiles={:?}\tsharedSchemas={:?}\tsharedEntries={}",
                validated.entry_count,
                validated.has_scripts,
                validated.file_count,
                validated.total_bytes,
                json.len(),
                schema_ids,
                summary.version,
                summary.author,
                validated.schemas.first().map(|s| s.switches.len()).unwrap_or(0),
                validated.schemas.first().map(|s| s.reverse_lookup.as_slice()).unwrap_or(&[]),
                plan.kept.len(),
                plan.excluded_all.len(),
                plan.excluded_all,
                shared_info.schemas.iter().map(|s| s.id.as_str()).collect::<Vec<_>>(),
                shared_info.entry_count,
            );
        }
    }
}
