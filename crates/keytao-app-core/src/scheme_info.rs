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
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{BufRead, BufReader, Read, Seek, Write},
    path::{Path, PathBuf},
};

pub const SCHEME_INFO_VERSION: u32 = 1;
pub const MAX_SCHEME_INFO_BYTES: usize = 64 * 1024;
pub const MAX_SCHEME_PACKAGE_BYTES: usize = 30 * 1024 * 1024;
pub const MAX_SCHEME_FILES: usize = 10_000;
pub const MAX_SCHEME_EXPANDED_BYTES: u64 = 512 * 1024 * 1024;
pub const MAX_SCHEME_ENTRY_COUNT: u64 = 100_000_000;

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
const MAX_INCLUDE_DEPTH: usize = 8;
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
        let version = self
            .schemas
            .iter()
            .find_map(|s| s.version.clone().filter(|v| !v.is_empty()));
        let author = self
            .schemas
            .iter()
            .find_map(|s| s.authors.first().cloned().filter(|a| !a.is_empty()));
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

/// Returns `true` if a file path represents user data or build/runtime artifacts
/// that must never be packed into a shared market scheme ZIP.
pub fn is_excluded_from_market_share(relative: &str) -> bool {
    let lower = relative.to_ascii_lowercase();
    let file_name = lower.rsplit('/').next().unwrap_or(&lower);
    let top = lower.split('/').next().unwrap_or(&lower);
    if crate::package_activation::user_file(&lower)
        || crate::generic_rime::is_excluded_path(&lower)
        || matches!(top, "build" | "sync" | "log" | "logs")
        || lower.split('/').any(|part| {
            matches!(
                part,
                "build"
                    | "sync"
                    | "log"
                    | "logs"
                    | "__macosx"
                    | "installation.yaml"
                    | "user.yaml"
                    | "squirrel.yaml"
                    | "weasel.yaml"
                    | "squirrel.custom.yaml"
                    | "weasel.custom.yaml"
                    | "auth-tokens.json"
                    | "app-state.json"
            ) || part.contains(".userdb")
                || part.contains(".leveldb")
                || part.starts_with(".keytao-")
                || part.contains(".broken-")
                || part.ends_with(".log")
                || (part.starts_with('.') && part != crate::generic_rime::NOMEDIA_FILE)
        })
        || (file_name.starts_with("custom_phrase") && file_name.ends_with(".txt"))
        || file_name.ends_with(".user.dict.yaml")
        || file_name.ends_with(".user.yaml")
        || file_name.ends_with("_user.txt")
        || matches!(
            file_name,
            "user_dict.txt" | "keytao.user.remove.txt" | ".nomedia"
        )
    {
        return true;
    }
    false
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

/// Built deterministic market scheme ZIP + its matching SchemeInfo.
pub struct BuiltMarketSchemeZip {
    pub info: SchemeInfo,
    pub archive_bytes: u64,
    pub sha256: String,
    /// Temporary file holding the ZIP (only populated when `keep_file` is true).
    pub zip_file: Option<tempfile::NamedTempFile>,
}

/// Build a deterministic ZIP (sorted paths, fixed mtime `DateTime::default()`, `0o644`, Deflated)
/// and read `SchemeInfo` from a stored package's source files, excluding user data.
///
/// When `max_archive_bytes` is `Some(limit)`, stops immediately with `TooLarge` if the
/// compressed archive exceeds `limit` (before any upload). When `None` (preview mode),
/// still computes the exact compressed size and SHA-256 so the UI can show size vs limit.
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

    let (info, archive_bytes, sha256) = store
        .with_source_inventory(scheme_key, |stored, paths| {
            let mut entries: Vec<_> = stored
                .files
                .into_iter()
                .zip(paths)
                .filter(|(file, _)| !is_excluded_from_market_share(&file.path))
                .collect();
            entries.sort_by(|(a, _), (b, _)| a.path.cmp(&b.path));

            if entries.len() > MAX_SCHEME_FILES {
                return Err(CoreError::Other("方案包文件数超过 10,000 上限".into()));
            }
            let total_uncompressed: u64 = entries.iter().map(|(f, _)| f.size).sum();
            if total_uncompressed > MAX_SCHEME_EXPANDED_BYTES {
                return Err(CoreError::Other("方案包总大小超过 512 MiB 上限".into()));
            }

            // Build deterministic ZIP while verifying every stored file's sha256 and size.
            let options = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Deflated)
                .last_modified_time(zip::DateTime::default())
                .unix_permissions(0o644);
            let mut writer = zip::ZipWriter::new(temp_zip.as_file_mut());
            let mut buf = [0u8; 64 * 1024];
            for (file, path) in &entries {
                writer
                    .start_file(&file.path, options)
                    .map_err(|e| CoreError::Other(e.to_string()))?;
                let mut input = fs::File::open(path)?.take(file.size.saturating_add(1));
                let mut file_digest = Sha256::new();
                let mut written = 0u64;
                loop {
                    let n = input.read(&mut buf)?;
                    if n == 0 {
                        break;
                    }
                    writer.write_all(&buf[..n])?;
                    file_digest.update(&buf[..n]);
                    written += n as u64;
                }
                if written != file.size || format!("{:x}", file_digest.finalize()) != file.sha256 {
                    return Err(CoreError::Other(format!(
                        "方案文件校验失败：{}",
                        file.path
                    )));
                }
            }
            writer
                .finish()
                .map_err(|e| CoreError::Other(e.to_string()))?;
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
            temp_zip.as_file_mut().rewind()?;
            let sha256 = format!("{:x}", zip_digest.finalize());

            // Read SchemeInfo over the exact same filtered stored files.
            let disk_entries: Vec<DiskFileEntry> = entries
                .into_iter()
                .map(|(file, path)| DiskFileEntry {
                    relative: file.path,
                    size: file.size,
                    path,
                })
                .collect();
            let info = read_scheme_info_from_disk_entries(&disk_entries)
                .map_err(|e| CoreError::Other(e.message))?;
            Ok((info, archive_bytes, sha256))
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
        zip_file: keep_file.then_some(temp_zip),
    })
}

/// Read `SchemeInfo` directly from a list of in-memory files `(relative_path, bytes)`.
pub fn read_scheme_info_from_files(files: &[(String, Vec<u8>)]) -> Result<SchemeInfo, MarketError> {
    if files.len() > MAX_SCHEME_FILES {
        return Err(MarketError::invalid("方案包文件数超过 10,000 上限"));
    }
    let mut total_bytes = 0u64;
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
        if lower.ends_with(".lua") {
            has_scripts = true;
        }
        if lower.ends_with(".dict.yaml") {
            if seen_dicts.insert(lower.clone()) {
                let counted = count_dict_entries_stream(bytes.as_slice(), MAX_SCHEME_EXPANDED_BYTES)?;
                entry_count = entry_count.saturating_add(counted).min(MAX_SCHEME_ENTRY_COUNT);
            }
        } else if is_inspectable_yaml(&lower) && bytes.len() <= MAX_YAML_INSPECT_BYTES {
            yaml_raw.insert(path.clone(), bytes.clone());
        }
        file_infos.push(SchemeFileInfo {
            name: path.clone(),
            size,
        });
    }

    build_scheme_info(file_infos, total_bytes, entry_count, has_scripts, &yaml_raw)
}

struct DiskFileEntry {
    relative: String,
    size: u64,
    path: PathBuf,
}

fn read_scheme_info_from_disk_entries(
    entries: &[DiskFileEntry],
) -> Result<SchemeInfo, MarketError> {
    if entries.len() > MAX_SCHEME_FILES {
        return Err(MarketError::invalid("方案包文件数超过 10,000 上限"));
    }
    let mut total_bytes = 0u64;
    let mut has_scripts = false;
    let mut entry_count = 0u64;
    let mut yaml_raw = BTreeMap::<String, Vec<u8>>::new();
    let mut file_infos = Vec::with_capacity(entries.len());
    let mut seen_dicts = BTreeSet::new();

    for entry in entries {
        total_bytes = total_bytes.saturating_add(entry.size);
        if total_bytes > MAX_SCHEME_EXPANDED_BYTES {
            return Err(MarketError::too_large("方案包解压总大小超过 512 MiB 上限"));
        }
        let lower = entry.relative.to_ascii_lowercase();
        if lower.ends_with(".lua") {
            has_scripts = true;
        }
        if lower.ends_with(".dict.yaml") {
            if seen_dicts.insert(lower.clone()) {
                let file = fs::File::open(&entry.path)
                    .map_err(|e| MarketError::invalid(format!("无法读取词典 {}：{e}", entry.relative)))?;
                let counted = count_dict_entries_stream(
                    BufReader::with_capacity(64 * 1024, file.take(entry.size.saturating_add(1))),
                    entry.size.saturating_add(1),
                )?;
                entry_count = entry_count.saturating_add(counted).min(MAX_SCHEME_ENTRY_COUNT);
            }
        } else if is_inspectable_yaml(&lower) && entry.size <= MAX_YAML_INSPECT_BYTES as u64 {
            let mut bytes = Vec::with_capacity(entry.size as usize);
            if let Ok(file) = fs::File::open(&entry.path)
                && file
                    .take(MAX_YAML_INSPECT_BYTES as u64 + 1)
                    .read_to_end(&mut bytes)
                    .is_ok()
                && bytes.len() <= MAX_YAML_INSPECT_BYTES
            {
                yaml_raw.insert(entry.relative.clone(), bytes);
            }
        }
        file_infos.push(SchemeFileInfo {
            name: entry.relative.clone(),
            size: entry.size,
        });
    }

    build_scheme_info(file_infos, total_bytes, entry_count, has_scripts, &yaml_raw)
}

/// Read `SchemeInfo` from a ZIP file on disk with full hostile-ZIP protection
/// (path traversal, symlinks, 10,000 file limit, 512 MiB bomb limit on both headers
/// and actual decompressed streams, and case-insensitive hidden script detection).
pub fn read_scheme_info_from_zip(zip_path: &Path) -> Result<SchemeInfo, MarketError> {
    let file = fs::File::open(zip_path)
        .map_err(|e| MarketError::invalid(format!("无法打开方案压缩包：{e}")))?;
    read_scheme_info_from_zip_reader(BufReader::new(file))
}

pub fn read_scheme_info_from_zip_reader<R: Read + Seek>(
    reader: R,
) -> Result<SchemeInfo, MarketError> {
    let mut archive = zip::ZipArchive::new(reader)
        .map_err(|e| MarketError::invalid(format!("无法读取方案压缩包：{e}")))?;
    if archive.len() > MAX_ZIP_RAW_ENTRIES {
        return Err(MarketError::invalid("方案压缩包文件过多（超过 10,000 上限）"));
    }

    let mut raw_files: Vec<(usize, String, u64)> = Vec::new();
    let mut header_total_bytes = 0u64;
    let mut has_scripts = false;

    for index in 0..archive.len() {
        let entry = archive
            .by_index(index)
            .map_err(|e| MarketError::invalid(format!("读取压缩包条目失败：{e}")))?;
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
        crate::packages::validate_relative(normalized).map_err(MarketError::invalid)?;
        if is_dir {
            continue;
        }
        let lower = normalized.to_ascii_lowercase();
        if lower == "__macosx" || lower.starts_with("__macosx/") {
            continue;
        }
        // Detect any .lua script anywhere in the archive regardless of case or nesting.
        if lower.ends_with(".lua") {
            has_scripts = true;
        }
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

    // Unwrap a single top-level wrapper directory if present (e.g. GitHub release archives).
    let prefix = detect_zip_wrapper_prefix(&raw_files);
    let mut selected: Vec<(usize, String, u64)> = Vec::with_capacity(raw_files.len());
    let mut seen_lower = BTreeSet::new();
    for (index, raw_path, declared_size) in raw_files {
        let relative = match &prefix {
            Some(p) => match raw_path.strip_prefix(p) {
                Some(rest) if !rest.is_empty() => rest.to_owned(),
                _ => continue,
            },
            None => raw_path,
        };
        let lower = relative.to_ascii_lowercase();
        if lower.ends_with(".lua") {
            has_scripts = true;
        }
        if !seen_lower.insert(lower) {
            return Err(MarketError::invalid(format!(
                "方案压缩包存在大小写冲突文件：{relative}"
            )));
        }
        selected.push((index, relative, declared_size));
    }

    let mut total_bytes = 0u64;
    let mut actual_decompressed_budget = MAX_SCHEME_EXPANDED_BYTES;
    let mut entry_count = 0u64;
    let mut yaml_raw = BTreeMap::<String, Vec<u8>>::new();
    let mut file_infos = Vec::with_capacity(selected.len());
    let mut seen_dicts = BTreeSet::new();

    for (index, relative, declared_size) in selected {
        let lower = relative.to_ascii_lowercase();
        let need_dict = lower.ends_with(".dict.yaml") && seen_dicts.insert(lower.clone());
        let need_yaml = !lower.ends_with(".dict.yaml")
            && is_inspectable_yaml(&lower)
            && declared_size <= MAX_YAML_INSPECT_BYTES as u64;

        if need_dict {
            let entry = archive
                .by_index(index)
                .map_err(|e| MarketError::invalid(format!("读取压缩包词典失败：{e}")))?;
            let max_for_entry = declared_size.min(actual_decompressed_budget);
            let (counted, read_bytes) =
                count_dict_entries_stream_bounded(BufReader::with_capacity(64 * 1024, entry), max_for_entry)?;
            if read_bytes != declared_size {
                return Err(MarketError::invalid("方案压缩包文件解压大小与声明不符"));
            }
            actual_decompressed_budget = actual_decompressed_budget.saturating_sub(read_bytes);
            entry_count = entry_count.saturating_add(counted).min(MAX_SCHEME_ENTRY_COUNT);
        } else if need_yaml {
            let entry = archive
                .by_index(index)
                .map_err(|e| MarketError::invalid(format!("读取压缩包配置失败：{e}")))?;
            let limit = declared_size
                .min(MAX_YAML_INSPECT_BYTES as u64)
                .min(actual_decompressed_budget);
            let mut bytes = Vec::with_capacity(limit.min(64 * 1024) as usize);
            let n = entry
                .take(limit.saturating_add(1))
                .read_to_end(&mut bytes)
                .map_err(|e| MarketError::invalid(format!("解压方案配置失败：{e}")))?;
            if n as u64 > limit {
                return Err(MarketError::too_large("方案压缩包解压大小超出限制"));
            }
            if n as u64 != declared_size {
                return Err(MarketError::invalid("方案压缩包文件解压大小与声明不符"));
            }
            actual_decompressed_budget = actual_decompressed_budget.saturating_sub(n as u64);
            yaml_raw.insert(relative.clone(), bytes);
        } else {
            // Even for files we don't parse, verify the decompressed stream matches declared size
            // and stays within the 512 MiB budget to catch forged-header ZIP bombs!
            let mut entry = archive
                .by_index(index)
                .map_err(|e| MarketError::invalid(format!("读取压缩包条目失败：{e}")))?;
            let max_for_entry = declared_size.min(actual_decompressed_budget);
            let actual = drain_bounded(&mut entry, max_for_entry)?;
            if actual != declared_size {
                return Err(MarketError::invalid("方案压缩包文件解压大小与声明不符"));
            }
            actual_decompressed_budget = actual_decompressed_budget.saturating_sub(actual);
        }

        total_bytes = total_bytes.saturating_add(declared_size);
        if total_bytes > MAX_SCHEME_EXPANDED_BYTES {
            return Err(MarketError::too_large("方案压缩包解压后超过 512 MiB 限制"));
        }
        file_infos.push(SchemeFileInfo {
            name: relative,
            size: declared_size,
        });
    }

    build_scheme_info(file_infos, total_bytes, entry_count, has_scripts, &yaml_raw)
}

fn drain_bounded(reader: &mut dyn Read, max_bytes: u64) -> Result<u64, MarketError> {
    let mut buf = [0u8; 64 * 1024];
    let mut total = 0u64;
    loop {
        let n = reader
            .read(&mut buf)
            .map_err(|e| MarketError::invalid(format!("解压压缩包条目失败：{e}")))?;
        if n == 0 {
            return Ok(total);
        }
        total = total.saturating_add(n as u64);
        if total > max_bytes {
            return Err(MarketError::too_large("方案压缩包解压大小超出限制"));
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
            let rest_lower = rest.to_ascii_lowercase();
            if !rest_lower.contains('/') {
                if rest_lower.ends_with(".schema.yaml") {
                    return if current.is_empty() { None } else { Some(current) };
                }
                continue;
            }
            if let Some((child, name)) = rest.split_once('/') {
                let child_lower = child.to_ascii_lowercase();
                let name_lower = name.to_ascii_lowercase();
                if !child_lower.is_empty()
                    && !child_lower.starts_with('.')
                    && !matches!(child_lower.as_str(), "build" | "sync" | "log" | "logs" | "__macosx")
                {
                    child_dirs.insert(child);
                    if !name_lower.contains('/') && name_lower.ends_with(".schema.yaml") {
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

/// Stream-count entries in a `*.dict.yaml`: lines after `...` that are neither empty nor `#` comments.
pub fn count_dict_entries_stream(reader: impl BufRead, max_bytes: u64) -> Result<u64, MarketError> {
    let (count, _) = count_dict_entries_stream_bounded(reader, max_bytes)?;
    Ok(count)
}

fn count_dict_entries_stream_bounded(
    mut reader: impl BufRead,
    max_bytes: u64,
) -> Result<(u64, u64), MarketError> {
    let mut buf = Vec::with_capacity(256);
    let mut total_read = 0u64;
    let mut in_body = false;
    let mut count = 0u64;
    let mut first_line = true;

    loop {
        buf.clear();
        let n = reader
            .read_until(b'\n', &mut buf)
            .map_err(|e| MarketError::invalid(format!("读取词典流失败：{e}")))?;
        if n == 0 {
            break;
        }
        total_read = total_read.saturating_add(n as u64);
        if total_read > max_bytes {
            return Err(MarketError::too_large("方案压缩包词典解压超出大小限制"));
        }
        let mut slice: &[u8] = &buf;
        if first_line {
            first_line = false;
            if let Some(rest) = slice.strip_prefix(&[0xEF, 0xBB, 0xBF]) {
                slice = rest;
            }
        }
        let trimmed = trim_ascii_ws(slice);
        if !in_body {
            if trimmed == b"..." {
                in_body = true;
            }
            continue;
        }
        if !trimmed.is_empty() && trimmed[0] != b'#' {
            count = count.saturating_add(1);
        }
    }
    Ok((count, total_read))
}

fn trim_ascii_ws(mut bytes: &[u8]) -> &[u8] {
    while let Some((&first, rest)) = bytes.split_first() {
        if matches!(first, b' ' | b'\t' | b'\r' | b'\n') {
            bytes = rest;
        } else {
            break;
        }
    }
    while let Some((&last, rest)) = bytes.split_last() {
        if matches!(last, b' ' | b'\t' | b'\r' | b'\n') {
            bytes = rest;
        } else {
            break;
        }
    }
    bytes
}

fn parse_untidy_rime_yaml(bytes: &[u8]) -> Option<YamlValue> {
    let stripped = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(bytes);
    if let Ok(val) = crate::upload_bundle::read_rime_yaml(stripped) {
        return Some(val);
    }
    // Retry after normalizing BOM, C0 control chars, and indentation/separator tabs.
    let text = String::from_utf8_lossy(stripped);
    let mut cleaned = String::with_capacity(text.len());
    for line in text.split('\n') {
        let line = line.strip_suffix('\r').unwrap_or(line);
        let mut out_line = String::with_capacity(line.len());
        let mut in_indent = true;
        for ch in line.chars() {
            if in_indent && ch == '\t' {
                out_line.push_str("  ");
            } else if ch == '\t' {
                in_indent = false;
                out_line.push(' ');
            } else if ch.is_control() {
                // Skip stray C0/C1 controls that break strict YAML parsers.
            } else {
                if ch != ' ' {
                    in_indent = false;
                }
                out_line.push(ch);
            }
        }
        cleaned.push_str(&out_line);
        cleaned.push('\n');
    }
    crate::upload_bundle::read_rime_yaml(cleaned.as_bytes()).ok()
}

fn raw_yaml_mentions_lua_component(bytes: &[u8]) -> bool {
    let text = String::from_utf8_lossy(bytes);
    for line in text.lines() {
        let trimmed = line.trim_start();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        // Strip trailing comments outside quotes as a simple heuristic; err on the side of detecting lua_*.
        let lower = trimmed.to_ascii_lowercase();
        for needle in [
            "lua_processor",
            "lua_segmentor",
            "lua_translator",
            "lua_filter",
        ] {
            if let Some(pos) = lower.find(needle) {
                // Ignore if strictly after a `# ` comment marker.
                let before = &lower[..pos];
                if !before.contains('#') {
                    return true;
                }
            }
        }
    }
    false
}

fn yaml_contains_lua_component(value: &YamlValue) -> bool {
    match value {
        YamlValue::String(s) => {
            let trimmed = s.trim();
            trimmed
                .get(..4)
                .is_some_and(|p| p.eq_ignore_ascii_case("lua_"))
                && (trimmed.contains('@')
                    || trimmed.eq_ignore_ascii_case("lua_processor")
                    || trimmed.eq_ignore_ascii_case("lua_segmentor")
                    || trimmed.eq_ignore_ascii_case("lua_translator")
                    || trimmed.eq_ignore_ascii_case("lua_filter"))
        }
        YamlValue::Sequence(items) => items.iter().any(yaml_contains_lua_component),
        YamlValue::Mapping(map) => map.values().any(yaml_contains_lua_component),
        _ => false,
    }
}

fn build_scheme_info(
    file_infos: Vec<SchemeFileInfo>,
    total_bytes: u64,
    entry_count: u64,
    mut has_scripts: bool,
    yaml_raw: &BTreeMap<String, Vec<u8>>,
) -> Result<SchemeInfo, MarketError> {
    let file_count = file_infos.len() as u32;

    // Parse all inspectable YAML files tolerantly; a broken file never breaks the others.
    let mut parsed_docs = BTreeMap::<String, YamlValue>::new();
    for (path, bytes) in yaml_raw {
        if raw_yaml_mentions_lua_component(bytes) {
            has_scripts = true;
        }
        if let Some(doc) = parse_untidy_rime_yaml(bytes) {
            if yaml_contains_lua_component(&doc) {
                has_scripts = true;
            }
            parsed_docs.insert(path.clone(), doc);
        }
    }

    // Collect root `*.schema.yaml` files.
    let mut root_schema_ids = Vec::<String>::new();
    let mut root_schema_paths = BTreeMap::<String, String>::new();
    for info in &file_infos {
        if !info.name.contains('/')
            && info.name.to_ascii_lowercase().ends_with(".schema.yaml")
        {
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

    // Determine offered schemas (`schema_list` in default*.yaml, else non-dependency schemas).
    let default_list = read_default_schema_list(yaml_raw, &parsed_docs);
    let mut all_deps = BTreeSet::<String>::new();
    for (id, path) in &root_schema_paths {
        if let Some(bytes) = yaml_raw.get(path) {
            let text = String::from_utf8_lossy(bytes);
            let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
            all_deps.extend(keytao_core::parse_schema_dependencies(text));
        }
        if let Some(doc) = parsed_docs.get(path) {
            collect_dependencies_from_yaml(doc, &mut all_deps);
            collect_included_schema_deps(doc, &mut all_deps);
        }
        let _ = id;
    }

    let offered_ids: Vec<String> = {
        let from_default: Vec<String> = default_list
            .into_iter()
            .filter(|id| root_schema_paths.contains_key(id))
            .collect();
        let chosen = if !from_default.is_empty() {
            from_default
        } else {
            let primary: Vec<String> = root_schema_ids
                .iter()
                .filter(|id| !all_deps.contains(*id))
                .cloned()
                .collect();
            if primary.is_empty() {
                root_schema_ids.clone()
            } else {
                primary
            }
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
        let resolved_doc = parsed_docs.get(path).map(|doc| {
            let mut visited = BTreeSet::new();
            visited.insert((path.clone(), String::new()));
            let mut resolved = resolve_yaml_node(&parsed_docs, path, doc, doc, 0, &mut visited);
            // Overlay `<id>.custom.yaml` patch if present in package.
            let custom_path = format!("{id}.custom.yaml");
            if let Some(custom_doc) = parsed_docs.get(&custom_path)
                && let Some(patch) = custom_doc.get("patch")
            {
                apply_rime_patch(&mut resolved, patch, &parsed_docs, &custom_path, 0, &mut visited);
            }
            resolved
        });
        if let Some(ref resolved) = resolved_doc
            && yaml_contains_lua_component(resolved)
        {
            has_scripts = true;
        }
        let schema_info = extract_schema_info(
            &id,
            raw_bytes,
            resolved_doc.as_ref(),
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

    let reverse_lookup = doc
        .map(|d| extract_reverse_lookup(d, schema_names, dict_to_schema_name))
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
    schema_names: &BTreeMap<String, String>,
    dict_to_schema_name: &BTreeMap<String, String>,
) -> Vec<String> {
    let mut namespaces = Vec::<String>::new();
    let mut seen_ns = BTreeSet::<String>::new();

    if let Some(engine) = doc.get("engine") {
        for list_key in ["translators", "filters"] {
            if let Some(items) = engine.get(list_key).and_then(YamlValue::as_sequence) {
                for comp in items.iter().filter_map(YamlValue::as_str) {
                    let (kind, ns) = comp.split_once('@').unwrap_or((comp, "reverse_lookup"));
                    if matches!(
                        kind.trim(),
                        "reverse_lookup_translator" | "reverse_lookup_filter"
                    ) && seen_ns.insert(ns.trim().to_owned())
                    {
                        namespaces.push(ns.trim().to_owned());
                    }
                }
            }
        }
    }
    if doc.get("reverse_lookup").is_some_and(YamlValue::is_mapping)
        && seen_ns.insert("reverse_lookup".into())
    {
        namespaces.push("reverse_lookup".into());
    }

    let mut labels = Vec::new();
    for ns in namespaces {
        let Some(section) = doc.get(&ns).and_then(YamlValue::as_mapping) else {
            continue;
        };
        let label = section
            .get(YamlValue::String("tips".into()))
            .and_then(yaml_scalar_to_string)
            .map(|s| clean_reverse_lookup_tip(&s))
            .filter(|s| !s.is_empty())
            .or_else(|| {
                section
                    .get(YamlValue::String("dictionary".into()))
                    .and_then(yaml_scalar_to_string)
                    .map(|s| clean_inline_text(&s))
                    .filter(|s| !s.is_empty())
                    .map(|dict| {
                        schema_names
                            .get(&dict)
                            .or_else(|| dict_to_schema_name.get(&dict))
                            .cloned()
                            .unwrap_or(dict)
                    })
            })
            .or_else(|| {
                section
                    .get(YamlValue::String("schema".into()))
                    .and_then(yaml_scalar_to_string)
                    .map(|s| clean_inline_text(&s))
                    .filter(|s| !s.is_empty())
                    .map(|s| schema_names.get(&s).cloned().unwrap_or(s))
            });
        if let Some(label) = label {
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
) -> YamlValue {
    if depth >= MAX_INCLUDE_DEPTH {
        return value.clone();
    }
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
                    let rv = resolve_yaml_node(docs, current_path, current_doc, v, depth + 1, visited);
                    merged.insert(k.clone(), rv);
                }
                YamlValue::Mapping(merged)
            };

            if let Some(patch) = patch_val {
                apply_rime_patch(&mut result, patch, docs, current_path, depth + 1, visited);
            }
            result
        }
        YamlValue::Sequence(seq) => YamlValue::Sequence(
            seq.iter()
                .map(|v| resolve_yaml_node(docs, current_path, current_doc, v, depth + 1, visited))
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
) {
    if depth >= MAX_INCLUDE_DEPTH {
        return;
    }
    match patch {
        YamlValue::String(ref_str) => {
            let current_doc = docs.get(current_path);
            if let Some(doc) = current_doc
                && let Some((target_path, patch_node)) =
                    resolve_target_ref(docs, current_path, doc, ref_str)
            {
                let key = (target_path.clone(), format!("patch:{ref_str}"));
                if visited.insert(key.clone()) {
                    apply_rime_patch(target, patch_node, docs, &target_path, depth + 1, visited);
                    visited.remove(&key);
                }
            }
        }
        YamlValue::Sequence(items) => {
            for item in items {
                apply_rime_patch(target, item, docs, current_path, depth + 1, visited);
            }
        }
        YamlValue::Mapping(patch_map) => {
            for (k, v) in patch_map {
                let Some(key_str) = k.as_str() else {
                    continue;
                };
                if key_str == "__include" || key_str == "__patch" {
                    continue;
                }
                let resolved_val = docs
                    .get(current_path)
                    .map(|doc| resolve_yaml_node(docs, current_path, doc, v, depth + 1, visited))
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

        let files = vec![
            ("wubi86.schema.yaml".into(), schema_bytes),
            ("common.yaml".into(), common_yaml),
            ("broken.schema.yaml".into(), broken_yaml),
            ("pinyin_simp.schema.yaml".into(), dep_schema),
            ("wubi86.dict.yaml".into(), dict_a),
            ("sub/extra.dict.yaml".into(), dict_b),
            ("default.yaml".into(), b"schema_list:\n  - schema: wubi86\n".to_vec()),
        ];

        let info = read_scheme_info_from_files(&files).unwrap();
        assert_eq!(info.version, 1);
        assert!(!info.has_scripts);
        assert_eq!(info.entry_count, 4);
        assert_eq!(info.file_count, 7);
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
        assert!(paths.len() >= 5, "expected at least 5 real CDN zips, got {}", paths.len());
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
            println!(
                "CDN_VERIFY\t{name}\tentryCount={}\thasScripts={}\tfileCount={}\ttotalBytes={}\tjsonBytes={}\tschemas={:?}\tversion={:?}\tauthor={:?}\tswitches0={}\treverse0={:?}",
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
            );
        }
    }
}
