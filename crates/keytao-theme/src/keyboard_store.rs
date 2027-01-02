//! Keyboard profile library, compilation to `keyboard.yaml`, schema recommendation,
//! and portable share / import / export.
//!
//! All paths are explicit: pass the active `keyboard.yaml` path; user sources live
//! in sibling `keyboards/<id>.yaml`.

use crate::{
    mobile_layout::{
        default_layer_names, extract_header_hints, extract_layout_id_and_variant,
        log_keyboard_fallback, mobile_layout_json, parse_mobile_layout_value_strict,
        parse_mobile_layout_yaml_tolerant, resolve_ascii_rows_from_partial,
        resolve_mobile_layout_from_partial, resolve_mobile_layout_from_yaml,
        resolve_mobile_layout_from_yaml_with_built_in, resolve_mobile_layout_preview_from_partial,
        KeyboardProblem, MobileKey, MobileLayout, PartialMobileLayout, DEFAULT_KEYBOARD_ID,
        DEFAULT_MOBILE_LAYOUT_YAML, KEYBOARD_SOURCE_VERSION,
    },
    share::THEME_SHARE_FILE_THRESHOLD,
};
#[cfg(test)]
use crate::mobile_layout::mobile_layout_preview_json;
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use flate2::{write::ZlibEncoder, Compression, Decompress, FlushDecompress, Status};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};
use std::{
    borrow::Cow,
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard},
};
use unicode_normalization::UnicodeNormalization;

pub const KEYBOARD_SHARE_PREFIX: &str = "keytao-keyboard:";
pub const KEYBOARD_SHARE_FILE_THRESHOLD: usize = THEME_SHARE_FILE_THRESHOLD;
pub const MAX_KEYBOARD_SOURCE_BYTES: usize = 256 * 1024;
pub const MAX_KEYBOARD_SHARE_TEXT_BYTES: usize = 384 * 1024;
pub const MAIN_VARIANT_ID: &str = "main";
pub const MAX_KEYBOARD_VARIANTS: usize = 8;
const MAX_KEYBOARD_JSON_DEPTH: usize = 32;
const MAX_LAST_VARIANTS: usize = 64;
const DEFAULT_MAIN_VARIANT_NAME: &str = "默认";
const RETIRED_CALM_KEYBOARD_ID: &str = "keytao.calm26";
const LEGACY_KEYTAO30_ID: &str = "keytao.keytao30";
const LEGACY_LSSP_4X4_ID: &str = "keytao.lssp_4x4";
const KEYBOARD_LAST_VARIANTS_FIELD: &str = "keyboardLastVariants";

const BUILT_IN_KEYBOARDS: &[(&str, &str)] = &[
    ("keytao.qwerty26", include_str!("../keyboards/qwerty26.yaml")),
    ("keytao.keytao26", include_str!("../keyboards/keytao26.yaml")),
    ("keytao.keydo30", include_str!("../keyboards/keydo30.yaml")),
    ("keytao.pinyin9", include_str!("../keyboards/pinyin9.yaml")),
    ("keytao.lssp_3x5", include_str!("../keyboards/lssp_3x5.yaml")),
    ("keytao.bopomofo", include_str!("../keyboards/bopomofo.yaml")),
    ("keytao.stroke", include_str!("../keyboards/stroke.yaml")),
    ("keytao.handwriting", include_str!("../keyboards/handwriting.yaml")),
    ("keytao.japanese", include_str!("../keyboards/japanese.yaml")),
];

static STORE_LOCK: Mutex<()> = Mutex::new(());
const STORE_LOCK_FILE: &str = ".keyboard-store.lock";
pub const LAST_GOOD_KEYBOARD_FILE: &str = ".keyboard.last-good.json";
const STORE_LOCK_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);
const STORE_LOCK_POLL: std::time::Duration = std::time::Duration::from_millis(5);

/// Single source of truth for the active keyboard across the keyboard library
/// (`current`), App preview, editor, Android, and iPhone.
#[derive(Clone, Debug)]
pub struct ResolvedActiveKeyboard {
    pub id: String,
    pub variant: Option<String>,
    pub name: String,
    pub layout: MobileLayout,
    pub problem: Option<KeyboardProblem>,
    pub last_variants: BTreeMap<String, String>,
}

struct StoreLock {
    _file: Option<fs::File>,
    _in_process: MutexGuard<'static, ()>,
}

fn lock_store_write(keyboard_path: &Path) -> Result<StoreLock, String> {
    let in_process = STORE_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let lock_path = keyboard_path.with_file_name(STORE_LOCK_FILE);
    let dir = lock_path
        .parent()
        .filter(|dir| !dir.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let fallback = |in_process| Ok(StoreLock { _file: None, _in_process: in_process });
    if !dir.is_dir() && fs::create_dir_all(dir).is_err() {
        return fallback(in_process);
    }
    if fs::symlink_metadata(&lock_path).is_ok_and(|meta| !meta.is_file()) {
        return fallback(in_process);
    }
    let Ok(file) = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .open(&lock_path)
    else {
        return fallback(in_process);
    };
    let deadline = std::time::Instant::now() + STORE_LOCK_TIMEOUT;
    loop {
        match crate::file_lock::lock_file(&file, false) {
            Ok(()) => return Ok(StoreLock { _file: Some(file), _in_process: in_process }),
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                if std::time::Instant::now() >= deadline {
                    return Err(format!(
                        "键盘配置正被占用，请稍后重试（锁超时：{}）",
                        lock_path.display()
                    ));
                }
                std::thread::sleep(STORE_LOCK_POLL);
            }
            Err(_) => return fallback(in_process),
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct KeyboardVariantSummary {
    pub id: String,
    pub name: String,
    pub current: bool,
    pub has_mnemonics: bool,
    pub recommended_schemas: Vec<String>,
    pub preview_layout_json: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct KeyboardSummary {
    pub id: String,
    pub name: String,
    pub description: Option<String>,
    pub built_in: bool,
    pub current: bool,
    pub has_mnemonics: bool,
    pub recommended_schemas: Vec<String>,
    pub preview_layout_json: String,
    #[serde(default)]
    pub variants: Vec<KeyboardVariantSummary>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct KeyboardVariantEditResult {
    pub summary: KeyboardSummary,
    pub open_id: String,
    #[serde(skip)]
    pub compiled_changed: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct KeyboardDocument {
    pub id: String,
    pub name: String,
    pub description: Option<String>,
    pub built_in: bool,
    pub current: bool,
    pub has_mnemonics: bool,
    pub recommended_schemas: Vec<String>,
    pub layout_json: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct KeyboardExport {
    pub id: String,
    pub file_name: String,
    pub json: String,
    pub share_string: String,
    pub use_file: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct KeyboardImportPreview {
    pub id: String,
    pub name: String,
    pub suggested_id: String,
    pub suggested_name: String,
    pub conflict: bool,
    pub built_in_conflict: bool,
    pub has_mnemonics: bool,
    pub warnings: Vec<String>,
    pub preview_layout_json: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct KeyboardImportResult {
    pub id: String,
    pub name: String,
    pub disposition: String,
    pub warnings: Vec<String>,
}

#[derive(Clone)]
struct StoredVariant {
    id: String,
    name: String,
    has_mnemonics: bool,
    recommended_schemas: Vec<String>,
    preview_layout_json: String,
}

#[cfg(test)]
thread_local! {
    static TEST_USER_FILE_READS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    static TEST_USER_FILE_PARSES: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
}

#[derive(Clone)]
struct StoredKeyboard {
    id: String,
    name: String,
    description: Option<String>,
    built_in: bool,
    remapped_from: Option<String>,
    source_paths: Vec<PathBuf>,
    raw_yaml: Cow<'static, str>,
    has_mnemonics: bool,
    recommended_schemas: Vec<String>,
    preview_layout_json: String,
    variants: Vec<StoredVariant>,
}

fn find_builtin_yaml(id: &str) -> Option<(&'static str, &'static str)> {
    BUILT_IN_KEYBOARDS
        .iter()
        .copied()
        .find(|(bid, _)| *bid == id)
}

fn compiled_value_hash(merged_value: &Value) -> Option<String> {
    let mut value = merged_value.clone();
    let object = value.as_object_mut()?;
    strip_compile_metadata(object);
    object.remove("variants");
    if let Some(meta) = object.get_mut("meta").and_then(Value::as_object_mut) {
        meta.remove("variantName");
    }
    if !object.contains_key("version") {
        object.insert(
            "version".into(),
            Value::Number(KEYBOARD_SOURCE_VERSION.into()),
        );
    }
    keyboard_source_hash(&value).ok()
}

fn load_builtin_keyboards(
    default_rows_cache: &mut Option<Vec<Vec<MobileKey>>>,
) -> Vec<StoredKeyboard> {
    static CACHE: std::sync::OnceLock<Vec<StoredKeyboard>> = std::sync::OnceLock::new();
    let mut parse = || {
        BUILT_IN_KEYBOARDS
            .iter()
            .filter_map(|&(id, yaml)| {
                parse_stored_keyboard_inner(
                    Cow::Borrowed(yaml),
                    id,
                    None,
                    true,
                    false,
                    default_rows_cache,
                )
                .ok()
                .map(|(kb, _, _)| kb)
            })
            .collect()
    };
    // The iPhone keyboard shares this code and must not keep every layout in its 60 MB.
    if cfg!(target_os = "ios") {
        return parse();
    }
    CACHE.get_or_init(parse).clone()
}

impl StoredKeyboard {
    fn has_variants(&self) -> bool {
        !self.variants.is_empty()
    }

    fn variant(&self, variant_id: &str) -> Option<&StoredVariant> {
        self.variants.iter().find(|v| v.id == variant_id)
    }

    fn resolve_variant(
        &self,
        requested: Option<&str>,
        last_variant: Option<&str>,
    ) -> Result<Option<&StoredVariant>, String> {
        if !self.has_variants() {
            return match requested {
                None | Some(MAIN_VARIANT_ID) => Ok(None),
                Some(other) => Err(format!("未找到键盘变体：{}#{other}", self.id)),
            };
        }
        let chosen_id = match requested {
            Some(v) => v,
            None => last_variant
                .filter(|v| self.variant(v).is_some())
                .unwrap_or(MAIN_VARIANT_ID),
        };
        let variant = self
            .variant(chosen_id)
            .ok_or_else(|| format!("未找到键盘变体：{}#{chosen_id}", self.id))?;
        Ok(Some(variant))
    }

    fn summary_union_recommended_schemas(&self) -> Vec<String> {
        if !self.has_variants() {
            return self.recommended_schemas.clone();
        }
        let mut seen = BTreeSet::new();
        let mut out = Vec::new();
        for variant in &self.variants {
            for schema in &variant.recommended_schemas {
                let key = schema.to_ascii_lowercase();
                if seen.insert(key) {
                    out.push(schema.clone());
                }
            }
        }
        out
    }

    fn parse_clean_raw_value(&self) -> Result<Value, String> {
        let mut cache = None;
        let (_, clean_raw, _) = parse_stored_keyboard_inner(
            self.raw_yaml.clone(),
            &self.id,
            Some(&self.id),
            self.built_in,
            true,
            &mut cache,
        )?;
        Ok(clean_raw.expect("keep_clean_raw_value returns Some"))
    }

    fn merged_value_for_variant(&self, variant_id: Option<&str>) -> Result<Value, String> {
        let mut raw_value: Value =
            serde_yaml::from_str(&self.raw_yaml).map_err(|e| format!("解析键盘配置失败: {e}"))?;
        if !raw_value.is_object() {
            return Err("键盘配置根节点必须是对象".into());
        }
        sanitize_json_key_gaps(&mut raw_value);
        let raw_variants = raw_value.as_object_mut().and_then(|o| o.remove("variants"));
        strip_source_non_merged_fields_in_place(&mut raw_value);
        let main_merged = raw_value;
        match variant_id {
            None | Some(MAIN_VARIANT_ID) => Ok(main_merged),
            Some(vid) => {
                let variant_obj = raw_variants
                    .as_ref()
                    .and_then(Value::as_array)
                    .and_then(|arr| {
                        arr.iter().find(|entry| {
                            entry.get("id").and_then(Value::as_str) == Some(vid)
                        })
                    })
                    .and_then(Value::as_object)
                    .ok_or_else(|| format!("未找到键盘变体：{}#{vid}", self.id))?;
                let (merged, _) = merge_variant_value(&main_merged, variant_obj)?;
                Ok(merged)
            }
        }
    }

    fn resolve_layout_for_variant(&self, variant_id: Option<&str>) -> Result<MobileLayout, String> {
        let mut layout = match self
            .merged_value_for_variant(variant_id)
            .and_then(|merged| {
                let partial = parse_mobile_layout_value_strict(&merged)?;
                Ok(resolve_mobile_layout_from_partial(partial, self.built_in))
            }) {
            Ok(layout) => layout,
            Err(_) => {
                // Tolerant fallback for stored user files that contain one damaged field.
                let parsed = parse_mobile_layout_yaml_tolerant(&self.raw_yaml);
                let Some(partial) = parsed.partial.filter(|p| p.has_valid_rows()) else {
                    return Err(format!("无法解析键盘方案：{}", self.id));
                };
                if !parsed.warnings.is_empty() {
                    log_keyboard_fallback(&self.id, "field_repaired", &parsed.warnings.join("; "));
                }
                resolve_mobile_layout_from_partial(partial, self.built_in)
            }
        };
        layout.id = self.id.clone();
        layout.variant_id = if self.has_variants() {
            Some(variant_id.unwrap_or(MAIN_VARIANT_ID).to_string())
        } else {
            None
        };
        Ok(layout)
    }
}

#[derive(Clone, Debug, Default)]
struct ActiveKeyboardState {
    id: String,
    variant: Option<String>,
    last_variants: BTreeMap<String, String>,
}

impl ActiveKeyboardState {
    fn preferred_variant_for(&self, keyboard_id: &str) -> Option<&str> {
        if self.id == keyboard_id {
            self.variant
                .as_deref()
                .or_else(|| self.last_variants.get(keyboard_id).map(String::as_str))
        } else {
            self.last_variants.get(keyboard_id).map(String::as_str)
        }
    }

    fn remember_active_variant(&mut self) {
        if !self.id.is_empty() {
            if let Some(variant) = self.variant.as_deref() {
                self.last_variants
                    .insert(self.id.clone(), variant.to_string());
            }
        }
    }
}

fn keyboards_dir(keyboard_path: &Path) -> PathBuf {
    keyboard_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("keyboards")
}

fn migrate_keyboard_ref(raw: &str) -> (String, Option<String>) {
    let trimmed = raw.trim();
    let (base, variant) = match trimmed.split_once('#') {
        Some((b, v)) => (b.trim(), Some(v.trim())),
        None => (trimmed, None),
    };
    match (base, variant) {
        (LEGACY_KEYTAO30_ID, None | Some(MAIN_VARIANT_ID)) => {
            ("keytao.keytao26".to_string(), Some("semicolon".to_string()))
        }
        (LEGACY_LSSP_4X4_ID, None | Some(MAIN_VARIANT_ID)) => {
            ("keytao.lssp_3x5".to_string(), Some("4x4".to_string()))
        }
        (RETIRED_CALM_KEYBOARD_ID, None | Some(MAIN_VARIANT_ID)) => {
            (DEFAULT_KEYBOARD_ID.to_string(), None)
        }
        _ => (base.to_string(), variant.map(str::to_string)),
    }
}

fn is_built_in_id(id: &str) -> bool {
    let base = id.split('#').next().unwrap_or(id).trim();
    find_taken_id(std::iter::empty(), base).is_some()
}

/// Returns the existing ID (built-in or user) that matches `candidate`
/// (exact match first, then ignoring ASCII case), or `None` if not taken.
fn find_taken_id<'a>(
    existing: impl IntoIterator<Item = &'a str>,
    candidate: &str,
) -> Option<&'a str> {
    let mut case_match = None;
    for id in BUILT_IN_KEYBOARDS
        .iter()
        .map(|(id, _)| *id)
        .chain([
            RETIRED_CALM_KEYBOARD_ID,
            LEGACY_KEYTAO30_ID,
            LEGACY_LSSP_4X4_ID,
        ])
        .chain(existing)
    {
        if id == candidate {
            return Some(id);
        }
        if case_match.is_none() && id.eq_ignore_ascii_case(candidate) {
            case_match = Some(id);
        }
    }
    case_match
}

fn is_valid_variant_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 32
        && id != MAIN_VARIANT_ID
        && id
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-'))
}

fn validate_variant_name(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    let count = trimmed.chars().count();
    (1..=20).contains(&count).then(|| trimmed.to_string())
}

pub fn validate_keyboard_id(id: &str) -> Result<String, String> {
    let trimmed = id.trim();
    if trimmed.is_empty() || trimmed.len() > 64 {
        return Err("键盘 ID 长度必须为 1–64 字符".into());
    }
    if trimmed.contains("..") || trimmed.starts_with('.') || trimmed.ends_with('.') {
        return Err("键盘 ID 格式无效".into());
    }
    if !trimmed
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
    {
        return Err("键盘 ID 仅支持字母、数字、点、下划线和连字符".into());
    }
    if crate::source::has_windows_reserved_segment(trimmed) {
        return Err("键盘 ID 不能使用系统保留设备名".into());
    }
    Ok(trimmed.to_string())
}

pub fn canonical_keyboard_json(value: &Value) -> Result<String, String> {
    fn write(value: &Value, out: &mut String, depth: usize) -> Result<(), String> {
        if depth > MAX_KEYBOARD_JSON_DEPTH {
            return Err("该键盘配置结构较新，需要更新版 KeyTao 才能读取".into());
        }
        match value {
            Value::Null => out.push_str("null"),
            Value::Bool(v) => out.push_str(if *v { "true" } else { "false" }),
            Value::Number(n) => {
                let f = n.as_f64().ok_or("键盘配置数值超出范围")?;
                if !f.is_finite() {
                    return Err("键盘配置数值必须有限".into());
                }
                out.push_str(ryu_js::Buffer::new().format_finite(f));
            }
            Value::String(s) => {
                out.push_str(
                    &serde_json::to_string(&s.nfc().collect::<String>())
                        .map_err(|e| e.to_string())?,
                );
            }
            Value::Array(items) => {
                out.push('[');
                for (i, item) in items.iter().enumerate() {
                    if i != 0 {
                        out.push(',');
                    }
                    write(item, out, depth + 1)?;
                }
                out.push(']');
            }
            Value::Object(map) => {
                let mut entries: Vec<_> = map
                    .iter()
                    .map(|(k, v)| (k.nfc().collect::<String>(), v))
                    .collect();
                entries.sort_by(|(a, _), (b, _)| a.encode_utf16().cmp(b.encode_utf16()));
                if entries.windows(2).any(|w| w[0].0 == w[1].0) {
                    return Err("键盘配置存在 NFC 归一化冲突键名".into());
                }
                out.push('{');
                for (i, (k, v)) in entries.into_iter().enumerate() {
                    if i != 0 {
                        out.push(',');
                    }
                    out.push_str(&serde_json::to_string(&k).map_err(|e| e.to_string())?);
                    out.push(':');
                    write(v, out, depth + 1)?;
                }
                out.push('}');
            }
        }
        if out.len() > MAX_KEYBOARD_SOURCE_BYTES {
            return Err("键盘配置超过 256 KiB 上限".into());
        }
        Ok(())
    }
    let mut out = String::new();
    write(value, &mut out, 0)?;
    Ok(out)
}

fn strip_compile_metadata(object: &mut Map<String, Value>) {
    object.remove("keyboardId");
    object.remove("keyboardHash");
    object.remove("keyboardVariant");
    object.remove(KEYBOARD_LAST_VARIANTS_FIELD);
}

fn strip_source_non_merged_fields_in_place(value: &mut Value) {
    if let Some(obj) = value.as_object_mut() {
        strip_compile_metadata(obj);
        obj.remove("variants");
        if let Some(meta) = obj.get_mut("meta").and_then(Value::as_object_mut) {
            meta.remove("variantName");
        }
    }
}

fn strip_source_non_merged_fields(raw_value: &Value) -> Value {
    let mut value = raw_value.clone();
    strip_source_non_merged_fields_in_place(&mut value);
    value
}

fn field_path(prefix: &str, name: &str) -> String {
    if prefix.is_empty() {
        name.to_string()
    } else {
        format!("{prefix}.{name}")
    }
}

fn expect_opt_string(obj: &Map<String, Value>, prefix: &str, name: &str) -> Result<(), String> {
    if let Some(val) = obj.get(name).filter(|v| !v.is_null()) {
        if !val.is_string() {
            return Err(format!(
                "字段 {} 类型错误：应为字符串",
                field_path(prefix, name)
            ));
        }
    }
    Ok(())
}

fn expect_req_string(obj: &Map<String, Value>, prefix: &str, name: &str) -> Result<(), String> {
    match obj.get(name) {
        Some(val) if val.is_string() => Ok(()),
        _ => Err(format!(
            "字段 {} 缺失或类型错误：应为字符串",
            field_path(prefix, name)
        )),
    }
}

fn expect_opt_bool(obj: &Map<String, Value>, prefix: &str, name: &str) -> Result<(), String> {
    if let Some(val) = obj.get(name).filter(|v| !v.is_null()) {
        if !val.is_boolean() {
            return Err(format!(
                "字段 {} 类型错误：应为布尔值",
                field_path(prefix, name)
            ));
        }
    }
    Ok(())
}

fn expect_opt_number(obj: &Map<String, Value>, prefix: &str, name: &str) -> Result<(), String> {
    if let Some(val) = obj.get(name).filter(|v| !v.is_null()) {
        if !val.as_f64().is_some_and(f64::is_finite) {
            return Err(format!(
                "字段 {} 类型错误：应为数字",
                field_path(prefix, name)
            ));
        }
    }
    Ok(())
}

fn expect_string_array_value(val: &Value, path: &str) -> Result<(), String> {
    let arr = val
        .as_array()
        .ok_or_else(|| format!("字段 {path} 类型错误：应为字符串数组"))?;
    for (i, item) in arr.iter().enumerate() {
        if !item.is_string() {
            return Err(format!("字段 {path}[{i}] 类型错误：应为字符串"));
        }
    }
    Ok(())
}

fn validate_command_json(val: &Value, path: &str) -> Result<(), String> {
    if val.is_null() {
        return Ok(());
    }
    let obj = val
        .as_object()
        .ok_or_else(|| format!("字段 {path} 类型错误：应为对象"))?;
    expect_req_string(obj, path, "type")?;
    expect_opt_string(obj, path, "value")?;
    expect_opt_string(obj, path, "fallbackValue")?;
    Ok(())
}

fn validate_alternate_json(val: &Value, path: &str) -> Result<(), String> {
    let obj = val
        .as_object()
        .ok_or_else(|| format!("字段 {path} 类型错误：应为对象"))?;
    expect_req_string(obj, path, "label")?;
    expect_opt_string(obj, path, "value")?;
    expect_opt_string(obj, path, "rimeValue")?;
    if let Some(action) = obj.get("action") {
        validate_command_json(action, &field_path(path, "action"))?;
    }
    Ok(())
}

fn validate_stack_item_json(val: &Value, path: &str) -> Result<(), String> {
    let obj = val
        .as_object()
        .ok_or_else(|| format!("字段 {path} 类型错误：应为对象"))?;
    expect_req_string(obj, path, "label")?;
    for field in ["value", "asciiLabel", "asciiValue", "rimeValue"] {
        expect_opt_string(obj, path, field)?;
    }
    for cmd in ["action", "asciiAction"] {
        if let Some(v) = obj.get(cmd) {
            validate_command_json(v, &field_path(path, cmd))?;
        }
    }
    Ok(())
}

fn validate_key_json(val: &Value, path: &str) -> Result<(), String> {
    let obj = val
        .as_object()
        .ok_or_else(|| format!("字段 {path} 类型错误：应为对象"))?;
    expect_req_string(obj, path, "label")?;
    for field in [
        "accessibilityLabel",
        "icon",
        "value",
        "asciiLabel",
        "asciiValue",
        "rimeValue",
        "hint",
        "bottomHint",
        "style",
        "group",
    ] {
        expect_opt_string(obj, path, field)?;
    }
    for field in ["weight", "stackItemHeight"] {
        expect_opt_number(obj, path, field)?;
    }
    if let Some(span) = obj.get("rowSpan").filter(|v| !v.is_null()) {
        if !span.as_u64().is_some_and(|n| n <= u8::MAX as u64) {
            return Err(format!(
                "字段 {} 类型错误：应为 0–255 的整数",
                field_path(path, "rowSpan")
            ));
        }
    }
    if let Some(slots) = obj.get("slots").filter(|v| !v.is_null()) {
        let slots_path = field_path(path, "slots");
        let slots_obj = slots
            .as_object()
            .ok_or_else(|| format!("字段 {slots_path} 类型错误：应为对象"))?;
        for field in [
            "topLeft",
            "topCenter",
            "topRight",
            "centerLeft",
            "centerRight",
            "labelSub",
            "bottomLeft",
            "bottomCenter",
            "bottomRight",
        ] {
            expect_opt_string(slots_obj, &slots_path, field)?;
        }
        if let Some(lines) = slots_obj.get("bottomLines") {
            expect_string_array_value(lines, &field_path(&slots_path, "bottomLines"))?;
        }
    }
    if let Some(mnemonic) = obj.get("mnemonic").filter(|v| !v.is_null()) {
        let m_path = field_path(path, "mnemonic");
        let m_obj = mnemonic
            .as_object()
            .ok_or_else(|| format!("字段 {m_path} 类型错误：应为对象"))?;
        for field in ["top", "topBadge", "tone", "group"] {
            expect_opt_string(m_obj, &m_path, field)?;
        }
        if let Some(lines) = m_obj.get("bottomLines") {
            expect_string_array_value(lines, &field_path(&m_path, "bottomLines"))?;
        }
        if let Some(val) = m_obj.get("hideRegularSlots") {
            if !val.is_boolean() {
                return Err(format!(
                    "字段 {} 类型错误：应为布尔值",
                    field_path(&m_path, "hideRegularSlots")
                ));
            }
        }
    }
    for cmd in [
        "action",
        "asciiAction",
        "swipeUp",
        "swipeDown",
        "swipeLeft",
        "swipeRight",
        "longPress",
        "asciiLongPress",
    ] {
        if let Some(v) = obj.get(cmd) {
            validate_command_json(v, &field_path(path, cmd))?;
        }
    }
    for alt_field in ["alternates", "asciiAlternates"] {
        if let Some(alts) = obj.get(alt_field) {
            let alt_path = field_path(path, alt_field);
            let arr = alts
                .as_array()
                .ok_or_else(|| format!("字段 {alt_path} 类型错误：应为数组"))?;
            for (i, item) in arr.iter().enumerate() {
                validate_alternate_json(item, &format!("{alt_path}[{i}]"))?;
            }
        }
    }
    if let Some(stack) = obj.get("stack") {
        let stack_path = field_path(path, "stack");
        let arr = stack
            .as_array()
            .ok_or_else(|| format!("字段 {stack_path} 类型错误：应为数组"))?;
        for (i, item) in arr.iter().enumerate() {
            validate_stack_item_json(item, &format!("{stack_path}[{i}]"))?;
        }
    }
    Ok(())
}

fn validate_rows_field_json(
    val: &Value,
    path: &str,
    reject_empty_inner: bool,
) -> Result<(), String> {
    let rows = val
        .as_array()
        .ok_or_else(|| format!("字段 {path} 类型错误：应为二维按键数组"))?;
    for (r, row) in rows.iter().enumerate() {
        let keys = row
            .as_array()
            .ok_or_else(|| format!("字段 {path}[{r}] 类型错误：应为按键数组"))?;
        if reject_empty_inner && keys.is_empty() {
            return Err(format!("字段 {path}[{r}] 不能为空按键行"));
        }
        for (k, key) in keys.iter().enumerate() {
            validate_key_json(key, &format!("{path}[{r}][{k}]"))?;
        }
    }
    Ok(())
}

fn validate_key_groups_field_json(
    val: &Value,
    path: &str,
    allow_null_deletions: bool,
) -> Result<(), String> {
    let map = val
        .as_object()
        .ok_or_else(|| format!("字段 {path} 类型错误：应为对象"))?;
    for (group_name, group_val) in map {
        if allow_null_deletions && group_val.is_null() {
            continue;
        }
        let g_path = field_path(path, group_name);
        let g_obj = group_val
            .as_object()
            .ok_or_else(|| format!("字段 {g_path} 类型错误：应为对象"))?;
        for mode in ["light", "dark"] {
            if let Some(style_val) = g_obj.get(mode).filter(|v| !v.is_null()) {
                let s_path = field_path(&g_path, mode);
                let s_obj = style_val
                    .as_object()
                    .ok_or_else(|| format!("字段 {s_path} 类型错误：应为对象"))?;
                for field in ["background", "foreground", "hintForeground", "borderColor"] {
                    expect_opt_string(s_obj, &s_path, field)?;
                }
            }
        }
    }
    Ok(())
}

fn validate_layers_field_json(val: &Value, path: &str) -> Result<(), String> {
    let map = val
        .as_object()
        .ok_or_else(|| format!("字段 {path} 类型错误：应为对象"))?;
    for (name, layer) in map {
        if name.trim().is_empty() {
            return Err(format!("字段 {path} 包含空层名"));
        }
        if layer.is_null() {
            continue;
        }
        let l_path = field_path(path, name);
        if let Some(layer_obj) = layer.as_object() {
            let rows = layer_obj.get("rows").ok_or_else(|| {
                format!("字段 {l_path} 类型错误：应为按键行数组或包含 rows 的对象")
            })?;
            validate_rows_field_json(rows, &field_path(&l_path, "rows"), true)?;
        } else if layer.is_array() {
            validate_rows_field_json(layer, &l_path, true)?;
        } else {
            return Err(format!(
                "字段 {l_path} 类型错误：应为按键行数组或包含 rows 的对象"
            ));
        }
    }
    Ok(())
}

fn validate_floating_field_json(val: &Value, path: &str) -> Result<(), String> {
    let obj = val
        .as_object()
        .ok_or_else(|| format!("字段 {path} 类型错误：应为对象"))?;
    expect_opt_number(obj, path, "margin")?;
    expect_opt_number(obj, path, "marginDp")?;
    for profile in ["portrait", "landscape"] {
        if let Some(p_val) = obj.get(profile).filter(|v| !v.is_null()) {
            let p_path = field_path(path, profile);
            let p_obj = p_val
                .as_object()
                .ok_or_else(|| format!("字段 {p_path} 类型错误：应为对象"))?;
            expect_opt_bool(p_obj, &p_path, "enabled")?;
            expect_opt_number(p_obj, &p_path, "scale")?;
        }
    }
    Ok(())
}

fn validate_toolbar_buttons_field_json(val: &Value, path: &str) -> Result<(), String> {
    let arr = val
        .as_array()
        .ok_or_else(|| format!("字段 {path} 类型错误：应为数组"))?;
    for (i, item) in arr.iter().enumerate() {
        let item_path = format!("{path}[{i}]");
        let obj = item
            .as_object()
            .ok_or_else(|| format!("字段 {item_path} 类型错误：应为对象"))?;
        expect_req_string(obj, &item_path, "id")?;
        if let Some(val) = obj.get("label") {
            if !val.is_string() {
                return Err(format!(
                    "字段 {} 类型错误：应为字符串",
                    field_path(&item_path, "label")
                ));
            }
        }
        expect_opt_string(obj, &item_path, "icon")?;
        if let Some(val) = obj.get("enabled") {
            if !val.is_boolean() {
                return Err(format!(
                    "字段 {} 类型错误：应为布尔值",
                    field_path(&item_path, "enabled")
                ));
            }
        }
        for cmd in ["action", "longPress"] {
            if let Some(v) = obj.get(cmd) {
                validate_command_json(v, &field_path(&item_path, cmd))?;
            }
        }
    }
    Ok(())
}

fn validate_keyboard_object(
    obj: &Map<String, Value>,
    prefix: &str,
    allow_null_deletions: bool,
) -> Result<(), String> {
    if !allow_null_deletions {
        if let Some(ver) = obj.get("version").filter(|v| !v.is_null()) {
            if !ver.as_u64().is_some_and(|v| v <= u32::MAX as u64) {
                return Err(format!(
                    "字段 {} 类型错误：应为整数",
                    field_path(prefix, "version")
                ));
            }
        }
        if let Some(meta) = obj.get("meta").filter(|v| !v.is_null()) {
            let meta_path = field_path(prefix, "meta");
            let meta_obj = meta
                .as_object()
                .ok_or_else(|| format!("字段 {meta_path} 类型错误：应为对象"))?;
            for field in ["id", "name", "variantName", "author", "description"] {
                expect_opt_string(meta_obj, &meta_path, field)?;
            }
            if let Some(rec) = meta_obj.get("recommendedSchemas") {
                expect_string_array_value(rec, &field_path(&meta_path, "recommendedSchemas"))?;
            }
        }
    }

    for field in [
        "id",
        "variantId",
        "name",
        "author",
        "description",
        "keyboardId",
        "keyboardVariant",
        "keyboardName",
        "hintAlign",
        "bottomHintAlign",
    ] {
        expect_opt_string(obj, prefix, field)?;
    }

    for field in [
        "builtIn",
        "adaptiveHeight",
        "inheritsDefaultLayers",
        "symbolAutoReturn",
        "hasMnemonics",
    ] {
        expect_opt_bool(obj, prefix, field)?;
    }

    expect_opt_string(obj, prefix, "keyRules")?;
    if let Some(nr) = obj.get("numberRow").filter(|v| !v.is_null()) {
        let nr_path = field_path(prefix, "numberRow");
        let Some(s) = nr.as_str() else {
            return Err(format!(
                "字段 {nr_path} 类型错误：应为 auto、embedded 或 hidden"
            ));
        };
        if !matches!(s, "auto" | "embedded" | "hidden") {
            return Err(format!(
                "字段 {nr_path} 取值无效：应为 auto、embedded 或 hidden"
            ));
        }
    }

    for field in [
        "height",
        "keyboardHeightDp",
        "candidateBarHeight",
        "candidateBarHeightDp",
        "clipboardRowHeight",
        "clipboardDeleteHitWidth",
        "bottomInset",
        "keyboardBottomInsetDp",
        "horizontalGap",
        "horizontalGapDp",
        "verticalGap",
        "verticalGapDp",
        "outerInset",
        "outerInsetDp",
        "maxKeyHeight",
        "maxKeyHeightDp",
    ] {
        expect_opt_number(obj, prefix, field)?;
    }

    if let Some(phrases) = obj.get("phrases").filter(|v| !v.is_null()) {
        expect_string_array_value(phrases, &field_path(prefix, "phrases"))?;
    }
    if let Some(rec) = obj.get("recommendedSchemas").filter(|v| !v.is_null()) {
        expect_string_array_value(rec, &field_path(prefix, "recommendedSchemas"))?;
    }
    if let Some(kb) = obj.get("keyboard").filter(|v| !v.is_null()) {
        let kb_path = field_path(prefix, "keyboard");
        let kb_obj = kb
            .as_object()
            .ok_or_else(|| format!("字段 {kb_path} 类型错误：应为对象"))?;
        validate_keyboard_object(kb_obj, &kb_path, allow_null_deletions)?;
    }
    if let Some(tb) = obj.get("toolbarButtons").filter(|v| !v.is_null()) {
        validate_toolbar_buttons_field_json(tb, &field_path(prefix, "toolbarButtons"))?;
    }
    if let Some(floating) = obj.get("floating").filter(|v| !v.is_null()) {
        validate_floating_field_json(floating, &field_path(prefix, "floating"))?;
    }
    if let Some(groups) = obj.get("keyGroups").filter(|v| !v.is_null()) {
        validate_key_groups_field_json(groups, &field_path(prefix, "keyGroups"), allow_null_deletions)?;
    }
    if let Some(rows) = obj.get("rows").filter(|v| !v.is_null()) {
        validate_rows_field_json(rows, &field_path(prefix, "rows"), true)?;
    }
    for field in ["asciiRows", "numberRows", "symbolRows"] {
        if let Some(rows) = obj.get(field).filter(|v| !v.is_null()) {
            validate_rows_field_json(rows, &field_path(prefix, field), false)?;
        }
    }
    for field in ["layers", "pages", "keyboards"] {
        if let Some(layers) = obj.get(field).filter(|v| !v.is_null()) {
            validate_layers_field_json(layers, &field_path(prefix, field))?;
        }
    }

    Ok(())
}

fn parse_strict_main_partial(value: &Value) -> Result<(Value, PartialMobileLayout), String> {
    let obj = value.as_object().ok_or("键盘配置根节点必须是对象")?;
    validate_keyboard_object(obj, "", false)?;
    let main_merged = strip_source_non_merged_fields(value);
    let partial = parse_mobile_layout_value_strict(&main_merged)?;
    if !partial.has_valid_rows() {
        return Err("键盘配置缺少有效的按键行（rows）".into());
    }
    Ok((main_merged, partial))
}

/// Validates field types on a keyboard document or resolved layout JSON, returning
/// a clear Chinese error naming the offending field, then runs the same strict
/// parser the keyboard process uses. Shared by share-text/file import, market
/// preview/install/share, and saving.
pub fn validate_keyboard_layout_value(value: &Value) -> Result<(), String> {
    parse_strict_main_partial(value).map(|_| ())
}

/// Validates field types on a keyboard variant object (allowing `null` deletions
/// inside `keyGroups` and `layers`).
pub fn validate_keyboard_variant_value(value: &Value) -> Result<(), String> {
    let obj = value
        .as_object()
        .ok_or("键盘变体必须是对象")?;
    validate_keyboard_object(obj, "", true)
}

/// Validates a keyboard variant object merged onto its main keyboard through
/// both the field check and the strict keyboard layout parser.
pub fn validate_keyboard_variant_against_main(
    main_value: &Value,
    variant_value: &Value,
) -> Result<(), String> {
    let variant_obj = variant_value.as_object().ok_or("键盘变体必须是对象")?;
    let main_merged = strip_source_non_merged_fields(main_value);
    merge_variant_value(&main_merged, variant_obj).map(|_| ())
}

fn map_has_key_rules(obj: &Map<String, Value>) -> bool {
    obj.get("keyRules")
        .and_then(Value::as_str)
        .is_some_and(|s| !s.trim().is_empty())
}

fn merge_variant_value(
    main_merged: &Value,
    variant_obj: &Map<String, Value>,
) -> Result<(Value, PartialMobileLayout), String> {
    validate_keyboard_object(variant_obj, "", true)?;
    let mut main_clean = main_merged.clone();
    let main_has_rules = main_clean
        .as_object()
        .is_some_and(map_has_key_rules);
    if !main_has_rules {
        strip_legacy_backspace_long_press_in_json(&mut main_clean);
    }
    let variant_has_rules = if variant_obj.contains_key("keyRules") {
        map_has_key_rules(variant_obj)
    } else {
        main_has_rules
    };
    let variant_clean = if !variant_has_rules {
        let mut v = Value::Object(variant_obj.clone());
        strip_legacy_backspace_long_press_in_json(&mut v);
        v.as_object().cloned().unwrap_or_else(|| variant_obj.clone())
    } else {
        variant_obj.clone()
    };
    let variant_obj = &variant_clean;
    let mut merged = main_clean
        .as_object()
        .cloned()
        .ok_or("主键盘根节点必须是对象")?;

    if let Some(rec) = variant_obj.get("recommendedSchemas") {
        if !rec.is_null() {
            let arr = rec
                .as_array()
                .ok_or("变体 recommendedSchemas 必须是字符串数组")?;
            let mut schemas = Vec::with_capacity(arr.len());
            for item in arr {
                let s = item
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .ok_or("变体 recommendedSchemas 仅支持非空字符串")?;
                schemas.push(Value::String(s.to_string()));
            }
            let meta = merged
                .entry("meta")
                .or_insert_with(|| Value::Object(Map::new()));
            let meta_obj = meta.as_object_mut().ok_or("meta 必须是对象")?;
            meta_obj.insert("recommendedSchemas".into(), Value::Array(schemas));
        }
    }

    for (key, val) in variant_obj {
        if matches!(
            key.as_str(),
            "id" | "name"
                | "recommendedSchemas"
                | "version"
                | "meta"
                | "variants"
                | "keyboardId"
                | "keyboardHash"
                | "keyboardVariant"
                | "keyboardLastVariants"
        ) {
            continue;
        }
        if val.is_null() {
            continue;
        }
        match key.as_str() {
            "keyGroups" => {
                let incoming = val.as_object().ok_or("变体 keyGroups 必须是对象")?;
                let target = merged
                    .entry("keyGroups")
                    .or_insert_with(|| Value::Object(Map::new()));
                if !target.is_object() {
                    *target = Value::Object(Map::new());
                }
                let target_map = target.as_object_mut().unwrap();
                for (gk, gv) in incoming {
                    if gv.is_null() {
                        target_map.remove(gk);
                    } else {
                        target_map.insert(gk.clone(), gv.clone());
                    }
                }
                if target_map.is_empty() {
                    merged.remove("keyGroups");
                }
            }
            "layers" => {
                let incoming = val.as_object().ok_or("变体 layers 必须是对象")?;
                let default_layers = default_layer_names();
                let target = merged
                    .entry("layers")
                    .or_insert_with(|| Value::Object(Map::new()));
                if !target.is_object() {
                    *target = Value::Object(Map::new());
                }
                let target_map = target.as_object_mut().unwrap();
                for (lk, lv) in incoming {
                    if lv.is_null() {
                        if default_layers.contains(lk) {
                            target_map.insert(lk.clone(), Value::Null);
                        } else {
                            target_map.remove(lk);
                        }
                    } else {
                        target_map.insert(lk.clone(), lv.clone());
                    }
                }
                if target_map.is_empty() {
                    merged.remove("layers");
                }
            }
            "rows" => {
                if val.as_array().is_none_or(Vec::is_empty) {
                    return Err("变体缺少有效的按键行（rows）".into());
                }
                merged.insert(key.clone(), val.clone());
            }
            "asciiRows" | "numberRows" | "symbolRows" => {
                merged.insert(key.clone(), val.clone());
            }
            _ => {
                merged.insert(key.clone(), val.clone());
            }
        }
    }

    let merged_value = Value::Object(merged);
    canonical_keyboard_json(&merged_value)?;
    let partial = parse_mobile_layout_value_strict(&merged_value)?;
    if !partial.has_valid_rows() {
        return Err("变体缺少有效的按键行（rows）".into());
    }
    Ok((merged_value, partial))
}

fn parse_stored_keyboard_inner(
    raw_yaml: Cow<'static, str>,
    fallback_id: &str,
    override_id: Option<&str>,
    built_in: bool,
    keep_clean_raw_value: bool,
    default_rows_cache: &mut Option<Vec<Vec<MobileKey>>>,
) -> Result<(StoredKeyboard, Option<Value>, Vec<String>), String> {
    let mut raw_value: Value =
        serde_yaml::from_str(&raw_yaml).map_err(|e| format!("解析键盘配置失败: {e}"))?;
    if !raw_value.is_object() {
        return Err("键盘配置根节点必须是对象".into());
    }
    sanitize_json_key_gaps(&mut raw_value);
    {
        let obj = raw_value.as_object().ok_or("键盘配置根节点必须是对象")?;
        validate_keyboard_object(obj, "", false)?;
    }

    let raw_meta_id = raw_value
        .pointer("/meta/id")
        .or_else(|| raw_value.pointer("/keyboard/meta/id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let main_variant_name = validate_variant_name(
        raw_value
            .pointer("/meta/variantName")
            .and_then(Value::as_str),
    )
    .unwrap_or_else(|| DEFAULT_MAIN_VARIANT_NAME.to_string());

    let (raw_variants, main_merged, mut retained_raw) = if keep_clean_raw_value {
        let raw_variants = raw_value.get("variants").cloned();
        let main_merged = strip_source_non_merged_fields(&raw_value);
        (raw_variants, main_merged, Some(raw_value))
    } else {
        let raw_variants = raw_value.as_object_mut().and_then(|o| o.remove("variants"));
        strip_source_non_merged_fields_in_place(&mut raw_value);
        (raw_variants, raw_value, None)
    };

    let main_partial = parse_mobile_layout_value_strict(&main_merged)?;
    if !main_partial.has_valid_rows() {
        return Err("键盘配置缺少有效的按键行（rows）".into());
    }
    let mut main_preview =
        resolve_mobile_layout_preview_from_partial(main_partial, built_in, default_rows_cache);
    if main_preview.rows.is_empty() {
        return Err("键盘配置缺少有效的按键行（rows）".into());
    }

    let id = if let Some(forced) = override_id {
        forced.to_string()
    } else if built_in {
        fallback_id.to_string()
    } else if let Some(mid) = raw_meta_id
        .as_deref()
        .filter(|mid| validate_keyboard_id(mid).is_ok())
    {
        mid.to_string()
    } else {
        fallback_id.to_string()
    };
    main_preview.id = id.clone();

    let mut warnings = Vec::new();
    let mut valid_variant_values = Vec::new();
    let mut parsed_variants = Vec::new();

    if let Some(raw_variants) = raw_variants {
        if raw_variants.is_null() {
            // No variants.
        } else if let Some(items) = raw_variants.as_array() {
            let mut seen_ids = BTreeSet::new();
            for (index, entry) in items.iter().enumerate() {
                if parsed_variants.len() >= MAX_KEYBOARD_VARIANTS {
                    warnings.push(format!(
                        "变体数量超过 {MAX_KEYBOARD_VARIANTS} 个上限，超出部分已忽略"
                    ));
                    break;
                }
                let Some(variant_obj) = entry.as_object() else {
                    warnings.push(format!("已跳过第 {} 个无效变体（不是对象）", index + 1));
                    continue;
                };
                let Some(variant_id) = variant_obj.get("id").and_then(Value::as_str) else {
                    warnings.push(format!("已跳过第 {} 个变体（缺少 id）", index + 1));
                    continue;
                };
                if !is_valid_variant_id(variant_id) {
                    warnings.push(format!("已跳过无效变体 id：{variant_id}"));
                    continue;
                }
                if !seen_ids.insert(variant_id.to_string()) {
                    warnings.push(format!("已跳过重复变体 id：{variant_id}"));
                    continue;
                }
                let Some(variant_name) =
                    validate_variant_name(variant_obj.get("name").and_then(Value::as_str))
                else {
                    warnings.push(format!("已跳过变体 {variant_id}（名称须为 1–20 字符）"));
                    continue;
                };
                match merge_variant_value(&main_merged, variant_obj) {
                    Ok((merged_value, variant_partial)) => {
                        drop(merged_value);
                        let mut vpreview = resolve_mobile_layout_preview_from_partial(
                            variant_partial,
                            built_in,
                            default_rows_cache,
                        );
                        if vpreview.rows.is_empty() || vpreview.rows.iter().any(Vec::is_empty) {
                            warnings.push(format!("已跳过变体 {variant_id}（按键行为空）"));
                            continue;
                        }
                        vpreview.id = id.clone();
                        vpreview.variant_id = Some(variant_id.to_string());
                        let preview_layout_json = vpreview
                            .to_preview_json()
                            .map_err(|e| format!("序列化预览布局失败: {e}"))?;
                        if keep_clean_raw_value {
                            valid_variant_values.push(entry.clone());
                        }
                        parsed_variants.push(StoredVariant {
                            id: variant_id.to_string(),
                            name: variant_name,
                            has_mnemonics: vpreview.has_mnemonics,
                            recommended_schemas: vpreview.recommended_schemas,
                            preview_layout_json,
                        });
                    }
                    Err(err) => {
                        warnings.push(format!("已跳过损坏变体 {variant_id}：{err}"));
                    }
                }
            }
        } else {
            warnings.push("键盘 variants 必须是数组，已忽略".into());
        }
    }
    drop(main_merged);

    let (main_preview_json, variants) = if parsed_variants.is_empty() {
        main_preview.variant_id = None;
        let preview_json = main_preview
            .to_preview_json()
            .map_err(|e| format!("序列化预览布局失败: {e}"))?;
        (preview_json, Vec::new())
    } else {
        main_preview.variant_id = Some(MAIN_VARIANT_ID.to_string());
        let preview_json = main_preview
            .to_preview_json()
            .map_err(|e| format!("序列化预览布局失败: {e}"))?;
        let mut all = Vec::with_capacity(parsed_variants.len() + 1);
        all.push(StoredVariant {
            id: MAIN_VARIANT_ID.to_string(),
            name: main_variant_name,
            has_mnemonics: main_preview.has_mnemonics,
            recommended_schemas: main_preview.recommended_schemas.clone(),
            preview_layout_json: preview_json.clone(),
        });
        all.extend(parsed_variants);
        (preview_json, all)
    };

    if let Some(raw_obj) = retained_raw.as_mut().and_then(Value::as_object_mut) {
        if valid_variant_values.is_empty() {
            raw_obj.remove("variants");
        } else {
            raw_obj.insert("variants".into(), Value::Array(valid_variant_values));
        }
    }

    Ok((
        StoredKeyboard {
            id,
            name: main_preview.name,
            description: main_preview.description,
            built_in,
            remapped_from: None,
            source_paths: Vec::new(),
            raw_yaml,
            has_mnemonics: main_preview.has_mnemonics,
            recommended_schemas: main_preview.recommended_schemas,
            preview_layout_json: main_preview_json,
            variants,
        },
        retained_raw,
        warnings,
    ))
}

fn parse_stored_keyboard(
    raw_yaml: &str,
    fallback_id: &str,
    built_in: bool,
) -> Result<(StoredKeyboard, Vec<String>), String> {
    let mut cache = None;
    let (kb, _, warnings) = parse_stored_keyboard_inner(
        Cow::Owned(raw_yaml.to_string()),
        fallback_id,
        None,
        built_in,
        false,
        &mut cache,
    )?;
    Ok((kb, warnings))
}

fn read_last_variants_from_value(value: &Value) -> BTreeMap<String, String> {
    let Some(map) = value
        .get(KEYBOARD_LAST_VARIANTS_FIELD)
        .and_then(Value::as_object)
    else {
        return BTreeMap::new();
    };
    let mut out = BTreeMap::new();
    for (k, v) in map {
        if out.len() >= MAX_LAST_VARIANTS {
            break;
        }
        let Some(variant_str) = v.as_str().map(str::trim) else {
            continue;
        };
        if variant_str != MAIN_VARIANT_ID && !is_valid_variant_id(variant_str) {
            continue;
        }
        let (migrated_base, migrated_var) = migrate_keyboard_ref(k);
        if validate_keyboard_id(&migrated_base).is_err() {
            continue;
        }
        let final_var = migrated_var.unwrap_or_else(|| variant_str.to_string());
        out.insert(migrated_base, final_var);
    }
    out
}

fn read_last_variants(content: &str) -> BTreeMap<String, String> {
    if !content.contains(KEYBOARD_LAST_VARIANTS_FIELD) {
        return BTreeMap::new();
    }
    let Ok(value) = serde_yaml::from_str::<Value>(content) else {
        return BTreeMap::new();
    };
    read_last_variants_from_value(&value)
}

fn extension_priority(path: &Path) -> u8 {
    match path.extension().and_then(|e| e.to_str()) {
        Some(ext) if ext.eq_ignore_ascii_case("yaml") => 0,
        Some(ext) if ext.eq_ignore_ascii_case("yml") => 1,
        Some(ext) if ext.eq_ignore_ascii_case("json") => 2,
        _ => 3,
    }
}

fn canonical_stem_rank(path: &Path, id: &str) -> u8 {
    match path.file_stem().and_then(|s| s.to_str()) {
        Some(stem) if stem == id => 0,
        Some(stem) if stem.eq_ignore_ascii_case(id) => 1,
        _ => 2,
    }
}

fn collect_occupied_file_stems(keyboard_path: &Path) -> Vec<String> {
    let dir = keyboards_dir(keyboard_path);
    let Ok(entries) = fs::read_dir(&dir) else {
        return Vec::new();
    };
    let mut stems = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if extension_priority(&path) >= 3 {
            continue;
        }
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        if name.starts_with('.') {
            continue;
        }
        if let Some(stem) = path.file_stem().and_then(|s| s.to_str()) {
            if !stem.is_empty() {
                stems.push(stem.to_string());
            }
        }
    }
    stems
}

fn collect_taken_ids(keyboard_path: &Path, items: &[StoredKeyboard]) -> Vec<String> {
    let mut taken: Vec<String> = items.iter().map(|k| k.id.clone()).collect();
    taken.extend(collect_occupied_file_stems(keyboard_path));
    taken
}

fn path_is_owned(candidate: &Path, owned_paths: &[PathBuf]) -> bool {
    if owned_paths.iter().any(|p| p == candidate) {
        return true;
    }
    let Ok(cand_canon) = fs::canonicalize(candidate) else {
        return false;
    };
    owned_paths
        .iter()
        .any(|p| fs::canonicalize(p).is_ok_and(|o| o == cand_canon))
}

fn is_path_occupied_by_other(dir: &Path, candidate: &Path, owned_paths: &[PathBuf]) -> bool {
    let Some(target_name) = candidate.file_name().and_then(|n| n.to_str()) else {
        return false;
    };
    match fs::read_dir(dir) {
        Ok(entries) => {
            for entry in entries.flatten() {
                let entry_path = entry.path();
                let matches_name = entry
                    .file_name()
                    .to_str()
                    .is_some_and(|n| n.eq_ignore_ascii_case(target_name));
                if matches_name && !path_is_owned(&entry_path, owned_paths) {
                    return true;
                }
            }
            false
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
        Err(_) => fs::symlink_metadata(candidate).is_ok() && !path_is_owned(candidate, owned_paths),
    }
}

fn resolve_write_target_path(
    keyboard_path: &Path,
    preferred_stem: &str,
    owned_paths: &[PathBuf],
    allow_fallback_to_owned: bool,
) -> PathBuf {
    let dir = keyboards_dir(keyboard_path);
    let canonical = dir.join(format!("{preferred_stem}.yaml"));
    if !is_path_occupied_by_other(&dir, &canonical, owned_paths) {
        return canonical;
    }
    if allow_fallback_to_owned {
        if let Some(existing_yaml) = owned_paths.iter().find(|p| extension_priority(p) == 0) {
            return existing_yaml.clone();
        }
        if let Some(first_owned) = owned_paths.first() {
            return first_owned.clone();
        }
    }
    for index in 2..1000 {
        let candidate = dir.join(format!("{preferred_stem}-{index}.yaml"));
        if !is_path_occupied_by_other(&dir, &candidate, owned_paths) {
            return candidate;
        }
    }
    canonical
}

fn serialize_source_for_path(path: &Path, value: &Value) -> Result<String, String> {
    if extension_priority(path) == 2 {
        serde_json::to_string_pretty(value).map_err(|e| format!("序列化键盘源失败: {e}"))
    } else {
        serde_yaml::to_string(value).map_err(|e| format!("序列化键盘源失败: {e}"))
    }
}

fn remove_other_source_paths(old_paths: &[PathBuf], keep_path: &Path) {
    let keep_canon = fs::canonicalize(keep_path).ok();
    for old in old_paths {
        if old == keep_path {
            continue;
        }
        if let (Some(k), Ok(o)) = (&keep_canon, fs::canonicalize(old)) {
            if k == &o {
                continue;
            }
        }
        if old.is_file() {
            let _ = fs::remove_file(old);
        }
    }
}

fn set_meta_fields(value: &mut Value, id: Option<&str>, name: Option<&str>) {
    fn update_meta(obj: &mut Map<String, Value>, id: Option<&str>, name: Option<&str>) {
        let meta = obj
            .entry("meta")
            .or_insert_with(|| Value::Object(Map::new()));
        if let Some(meta_obj) = meta.as_object_mut() {
            if let Some(id) = id {
                meta_obj.insert("id".into(), Value::String(id.to_string()));
            }
            if let Some(name) = name {
                meta_obj.insert("name".into(), Value::String(name.to_string()));
            }
        }
        if name.is_some() {
            obj.remove("keyboardName");
        }
    }
    let Some(obj) = value.as_object_mut() else {
        return;
    };
    update_meta(obj, id, name);
    if let Some(kb_obj) = obj.get_mut("keyboard").and_then(Value::as_object_mut) {
        update_meta(kb_obj, id, name);
    }
}

fn set_meta_variant_name(value: &mut Value, variant_name: Option<&str>) {
    fn update(obj: &mut Map<String, Value>, variant_name: Option<&str>) {
        match variant_name {
            Some(name) => {
                let meta = obj
                    .entry("meta")
                    .or_insert_with(|| Value::Object(Map::new()));
                if let Some(meta_obj) = meta.as_object_mut() {
                    meta_obj.insert("variantName".into(), Value::String(name.to_string()));
                }
            }
            None => {
                if let Some(meta_obj) = obj.get_mut("meta").and_then(Value::as_object_mut) {
                    meta_obj.remove("variantName");
                }
            }
        }
    }
    let Some(obj) = value.as_object_mut() else {
        return;
    };
    update(obj, variant_name);
    if let Some(kb_obj) = obj.get_mut("keyboard").and_then(Value::as_object_mut) {
        update(kb_obj, variant_name);
    }
}

fn write_compiled_or_rollback(
    keyboard_path: &Path,
    compiled: &str,
    rollback_new_file: Option<&Path>,
) -> Result<(), String> {
    write_atomic(keyboard_path, compiled.as_bytes()).map_err(|err| {
        if let Some(path) = rollback_new_file {
            let _ = fs::remove_file(path);
        }
        err
    })
}

fn write_source_and_optional_compiled(
    keyboard_path: &Path,
    target_path: &Path,
    serialized: &str,
    compiled: Option<&str>,
    compiled_first: bool,
    old_source_paths: &[PathBuf],
    remove_others: bool,
) -> Result<(), String> {
    if let Some(compiled_yaml) = compiled {
        let (first, second) = if compiled_first {
            (
                (keyboard_path, compiled_yaml.as_bytes()),
                (target_path, serialized.as_bytes()),
            )
        } else {
            (
                (target_path, serialized.as_bytes()),
                (keyboard_path, compiled_yaml.as_bytes()),
            )
        };
        crate::write_two_files_atomic(first, second)
            .map_err(|e| format!("写入文件失败: {e}"))?;
    } else {
        write_atomic(target_path, serialized.as_bytes())?;
    }
    if remove_others {
        remove_other_source_paths(old_source_paths, target_path);
    }
    Ok(())
}

fn rewrite_compiled_last_variants(
    keyboard_path: &Path,
    last_variants: &BTreeMap<String, String>,
) -> Result<Option<String>, String> {
    let existing = match fs::read_to_string(keyboard_path) {
        Ok(content) => content,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(format!("读取 keyboard.yaml 失败: {err}")),
    };
    let mut value: Value =
        serde_yaml::from_str(&existing).map_err(|e| format!("解析 keyboard.yaml 失败: {e}"))?;
    let object = value
        .as_object_mut()
        .ok_or("keyboard.yaml 根节点必须是对象")?;
    if last_variants.is_empty() {
        object.remove(KEYBOARD_LAST_VARIANTS_FIELD);
    } else {
        let mut lv_map = Map::new();
        for (k, v) in last_variants.iter().take(MAX_LAST_VARIANTS) {
            lv_map.insert(k.clone(), Value::String(v.clone()));
        }
        object.insert(KEYBOARD_LAST_VARIANTS_FIELD.into(), Value::Object(lv_map));
    }
    serde_yaml::to_string(&value)
        .map(Some)
        .map_err(|e| format!("序列化 keyboard.yaml 失败: {e}"))
}

fn user_keyboard_matches_hash(user_kb: &StoredKeyboard, stored_hash: &str) -> bool {
    let matches_with_version = |mut val: Value| {
        if let Some(obj) = val.as_object_mut() {
            obj.entry("version")
                .or_insert_with(|| Value::Number(KEYBOARD_SOURCE_VERSION.into()));
        }
        keyboard_source_hash(&val).ok().as_deref() == Some(stored_hash)
    };
    let Ok(mut raw_val) = serde_yaml::from_str::<Value>(&user_kb.raw_yaml) else {
        return false;
    };
    if keyboard_source_hash(&raw_val).ok().as_deref() == Some(stored_hash)
        || matches_with_version(strip_source_non_merged_fields(&raw_val))
    {
        return true;
    }
    sanitize_json_key_gaps(&mut raw_val);
    if keyboard_source_hash(&raw_val).ok().as_deref() == Some(stored_hash) {
        return true;
    }
    let raw_variants = raw_val.as_object_mut().and_then(|o| o.remove("variants"));
    strip_source_non_merged_fields_in_place(&mut raw_val);
    let main_merged = raw_val;
    if matches_with_version(main_merged.clone()) {
        return true;
    }
    if let Some(items) = raw_variants.as_ref().and_then(Value::as_array) {
        for entry in items {
            let Some(variant_obj) = entry.as_object() else {
                continue;
            };
            if let Ok((merged, _)) = merge_variant_value(&main_merged, variant_obj) {
                if matches_with_version(merged) {
                    return true;
                }
            }
        }
    }
    false
}

fn read_user_keyboard_file(path: &Path) -> Option<String> {
    #[cfg(test)]
    TEST_USER_FILE_READS.with(|c| c.set(c.get() + 1));
    fs::read_to_string(path).ok()
}

fn parse_user_keyboard_file(
    raw: String,
    stem: &str,
    default_rows_cache: &mut Option<Vec<Vec<MobileKey>>>,
) -> Option<StoredKeyboard> {
    #[cfg(test)]
    TEST_USER_FILE_PARSES.with(|c| c.set(c.get() + 1));
    if let Ok((kb, _, _)) = parse_stored_keyboard_inner(
        Cow::Owned(raw.clone()),
        stem,
        None,
        false,
        false,
        default_rows_cache,
    ) {
        return Some(kb);
    }
    // Tolerant fallback so one damaged field in a stored user library file
    // does not hide the user's keyboard from their library.
    let parsed = parse_mobile_layout_yaml_tolerant(&raw);
    if parsed.syntax_error.is_some() || parsed.rows_damaged {
        return None;
    }
    let partial = parsed.partial?;
    if !partial.has_valid_rows() {
        return None;
    }
    let mut preview =
        resolve_mobile_layout_preview_from_partial(partial, false, default_rows_cache);
    if preview.rows.is_empty() {
        return None;
    }
    let id = if validate_keyboard_id(&preview.id).is_ok() && preview.id != DEFAULT_KEYBOARD_ID {
        preview.id.clone()
    } else if validate_keyboard_id(stem).is_ok() {
        stem.to_string()
    } else {
        preview.id.clone()
    };
    preview.id = id.clone();
    let preview_layout_json = preview.to_preview_json().ok()?;
    if !parsed.warnings.is_empty() {
        log_keyboard_fallback(&id, "library_field_repaired", &parsed.warnings.join("; "));
    }
    Some(StoredKeyboard {
        id,
        name: preview.name,
        description: preview.description,
        built_in: false,
        remapped_from: None,
        source_paths: Vec::new(),
        raw_yaml: Cow::Owned(raw),
        has_mnemonics: preview.has_mnemonics,
        recommended_schemas: preview.recommended_schemas,
        preview_layout_json,
        variants: Vec::new(),
    })
}

fn contains_ascii_case_insensitive(haystack: &str, needle: &str) -> bool {
    let h = haystack.as_bytes();
    let n = needle.as_bytes();
    if n.is_empty() {
        return true;
    }
    h.len() >= n.len() && h.windows(n.len()).any(|w| w.eq_ignore_ascii_case(n))
}

fn has_colliding_user_keyboard_on_disk(keyboard_path: &Path, raw_id: &str) -> bool {
    let dir = keyboards_dir(keyboard_path);
    let Ok(entries) = fs::read_dir(&dir) else {
        return false;
    };
    let mut default_rows_cache = None;
    for path in entries.flatten().map(|e| e.path()) {
        if !path.is_file() || extension_priority(&path) >= 3 {
            continue;
        }
        let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
            continue;
        };
        let stem_matches = stem.eq_ignore_ascii_case(raw_id);
        let Some(raw) = read_user_keyboard_file(&path) else {
            continue;
        };
        if !stem_matches && !contains_ascii_case_insensitive(&raw, raw_id) {
            continue;
        }
        let Some(stored) = parse_user_keyboard_file(raw, stem, &mut default_rows_cache) else {
            continue;
        };
        if stored.id.eq_ignore_ascii_case(raw_id) {
            return true;
        }
    }
    false
}

fn load_user_keyboards_with_cache(
    keyboard_path: &Path,
    default_rows_cache: &mut Option<Vec<Vec<MobileKey>>>,
) -> Vec<StoredKeyboard> {
    let dir = keyboards_dir(keyboard_path);
    let Ok(entries) = fs::read_dir(&dir) else {
        return Vec::new();
    };
    let mut occupied_entries: Vec<(PathBuf, String)> = Vec::new();
    let mut grouped: BTreeMap<String, Vec<(PathBuf, StoredKeyboard)>> = BTreeMap::new();
    for path in entries.flatten().map(|e| e.path()) {
        if extension_priority(&path) >= 3 {
            continue;
        }
        let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
            continue;
        };
        if path
            .file_name()
            .and_then(|n| n.to_str())
            .is_some_and(|n| !n.starts_with('.'))
            && !stem.is_empty()
        {
            occupied_entries.push((path.clone(), stem.to_string()));
        }
        if !path.is_file() {
            continue;
        }
        let Some(raw) = read_user_keyboard_file(&path) else {
            continue;
        };
        let Some(stored) = parse_user_keyboard_file(raw, stem, default_rows_cache) else {
            continue;
        };
        grouped
            .entry(stored.id.clone())
            .or_default()
            .push((path, stored));
    }

    let mut normal = Vec::new();
    let mut colliding = Vec::new();
    for mut group in grouped.into_values() {
        group.sort_by(|(pa, ka), (pb, kb)| {
            canonical_stem_rank(pa, &ka.id)
                .cmp(&canonical_stem_rank(pb, &kb.id))
                .then_with(|| extension_priority(pa).cmp(&extension_priority(pb)))
                .then_with(|| pa.cmp(pb))
        });
        let source_paths: Vec<PathBuf> = group.iter().map(|(p, _)| p.clone()).collect();
        let (_, mut winner) = group.remove(0);
        winner.source_paths = source_paths;
        if is_built_in_id(&winner.id) {
            colliding.push(winner);
        } else {
            normal.push(winner);
        }
    }

    let mut assigned_ids: Vec<String> = normal.iter().map(|k| k.id.clone()).collect();
    let mut taken_ids: Vec<String> = assigned_ids.clone();
    taken_ids.extend(occupied_entries.iter().map(|(_, s)| s.clone()));
    for kb in &mut colliding {
        let raw_id = kb.id.clone();
        let own_stem = kb
            .source_paths
            .first()
            .and_then(|p| p.file_stem())
            .and_then(|s| s.to_str())
            .filter(|stem| {
                validate_keyboard_id(stem).is_ok()
                    && !is_built_in_id(stem)
                    && find_taken_id(assigned_ids.iter().map(String::as_str), stem).is_none()
                    && !occupied_entries.iter().any(|(p, s)| {
                        s.eq_ignore_ascii_case(stem) && !kb.source_paths.contains(p)
                    })
            })
            .map(str::to_string);
        let remapped_id = own_stem
            .unwrap_or_else(|| suggest_deterministic_remap_id(&raw_id, &taken_ids));
        assigned_ids.push(remapped_id.clone());
        taken_ids.push(remapped_id.clone());
        let source_paths = std::mem::take(&mut kb.source_paths);
        let raw_yaml = std::mem::replace(&mut kb.raw_yaml, Cow::Borrowed(""));
        if let Ok((mut rebuilt, _, _)) = parse_stored_keyboard_inner(
            raw_yaml,
            &remapped_id,
            Some(&remapped_id),
            false,
            false,
            default_rows_cache,
        ) {
            rebuilt.remapped_from = Some(raw_id);
            rebuilt.source_paths = source_paths;
            *kb = rebuilt;
        } else {
            kb.remapped_from = Some(raw_id);
            kb.id = remapped_id;
            kb.source_paths = source_paths;
        }
    }

    normal.extend(colliding);
    normal
}

fn load_user_keyboards(keyboard_path: &Path) -> Vec<StoredKeyboard> {
    let mut default_rows_cache = None;
    load_user_keyboards_with_cache(keyboard_path, &mut default_rows_cache)
}

fn load_all_keyboards(keyboard_path: &Path) -> Vec<StoredKeyboard> {
    let mut default_rows_cache = None;
    let mut items = load_builtin_keyboards(&mut default_rows_cache);
    items.extend(load_user_keyboards_with_cache(
        keyboard_path,
        &mut default_rows_cache,
    ));
    items
}

fn find_colliding_user_keyboard<'a>(
    items: &'a [StoredKeyboard],
    raw_id: &str,
    stored_hash: &str,
) -> Option<&'a StoredKeyboard> {
    items
        .iter()
        .find(|kb| {
            kb.remapped_from
                .as_deref()
                .is_some_and(|orig| orig.eq_ignore_ascii_case(raw_id))
                && user_keyboard_matches_hash(kb, stored_hash)
        })
        .or_else(|| {
            items
                .iter()
                .find(|kb| kb.remapped_from.as_deref() == Some(raw_id))
        })
        .or_else(|| {
            items.iter().find(|kb| {
                kb.remapped_from
                    .as_deref()
                    .is_some_and(|orig| orig.eq_ignore_ascii_case(raw_id))
            })
        })
}

fn last_good_keyboard_path(keyboard_path: &Path) -> PathBuf {
    keyboard_path.with_file_name(LAST_GOOD_KEYBOARD_FILE)
}

fn last_good_keyboard_matches(keyboard_path: &Path, layout: &MobileLayout) -> bool {
    let mut snapshot = layout.clone();
    snapshot.problem = None;
    let Ok(json) = mobile_layout_json(&snapshot) else {
        return false;
    };
    fs::read(last_good_keyboard_path(keyboard_path))
        .ok()
        .as_deref()
        == Some(json.as_bytes())
}

fn save_last_good_keyboard(keyboard_path: &Path, layout: &MobileLayout) {
    let mut snapshot = layout.clone();
    snapshot.problem = None;
    let Ok(json) = mobile_layout_json(&snapshot) else {
        return;
    };
    let path = last_good_keyboard_path(keyboard_path);
    if fs::read(&path).ok().as_deref() == Some(json.as_bytes()) {
        return;
    }
    let Some(parent) = path.parent() else {
        return;
    };
    if !parent.is_dir() {
        return;
    }
    let tmp = parent.join(format!(
        ".keyboard.last-good.{}.{}.tmp",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0)
    ));
    if fs::write(&tmp, json.as_bytes()).is_ok() {
        if fs::rename(&tmp, &path).is_err() {
            let _ = fs::remove_file(&tmp);
        }
    } else {
        let _ = fs::remove_file(&tmp);
    }
}

fn load_last_good_keyboard(keyboard_path: &Path) -> Option<MobileLayout> {
    let path = last_good_keyboard_path(keyboard_path);
    let content = fs::read_to_string(&path).ok()?;
    let mut layout: MobileLayout = serde_json::from_str(&content).ok()?;
    if layout.rows.is_empty() || layout.rows.iter().any(Vec::is_empty) {
        return None;
    }
    layout.problem = None;
    Some(crate::mobile_layout::sanitize(layout))
}

fn find_library_keyboard_for_recovery<'a>(
    keyboard_path: &Path,
    requested_id: &str,
    items: Option<&'a [StoredKeyboard]>,
) -> Option<StoredKeyboard> {
    let (migrated_base, _) = migrate_keyboard_ref(requested_id);
    if let Some(items) = items {
        if let Some(kb) = items
            .iter()
            .find(|k| k.id == requested_id || k.id == migrated_base)
            .or_else(|| {
                items.iter().find(|k| {
                    k.remapped_from
                        .as_deref()
                        .is_some_and(|orig| orig.eq_ignore_ascii_case(requested_id))
                })
            })
        {
            return Some(kb.clone());
        }
    } else {
        let user_items = load_user_keyboards(keyboard_path);
        if let Some(kb) = user_items
            .iter()
            .find(|k| k.id == requested_id || k.id == migrated_base)
            .or_else(|| {
                user_items.iter().find(|k| {
                    k.remapped_from
                        .as_deref()
                        .is_some_and(|orig| orig.eq_ignore_ascii_case(requested_id))
                })
            })
        {
            return Some(kb.clone());
        }
        if let Some((builtin_id, yaml)) = find_builtin_yaml(&migrated_base) {
            let mut cache = None;
            if let Ok((kb, _, _)) = parse_stored_keyboard_inner(
                Cow::Borrowed(yaml),
                builtin_id,
                None,
                true,
                false,
                &mut cache,
            ) {
                return Some(kb);
            }
        }
    }
    None
}

fn resolve_default_active_keyboard() -> ResolvedActiveKeyboard {
    let layout = default_builtin_layout();
    ResolvedActiveKeyboard {
        id: layout.id.clone(),
        variant: layout.variant_id.clone(),
        name: layout.name.clone(),
        layout,
        problem: None,
        last_variants: BTreeMap::new(),
    }
}

fn resolve_fallback_chain(
    keyboard_path: &Path,
    requested_id: Option<String>,
    requested_variant: Option<String>,
    last_variants: BTreeMap<String, String>,
    reason: &str,
    items: Option<&[StoredKeyboard]>,
) -> ResolvedActiveKeyboard {
    let log_id = requested_id.as_deref().unwrap_or("unknown");

    // 1. Library file of the same id.
    let mut can_reapply = false;
    if let Some(req_id) = requested_id.as_deref() {
        let ref_str = match requested_variant.as_deref() {
            Some(v) if !v.is_empty() => format!("{req_id}#{v}"),
            _ => req_id.to_string(),
        };
        let (migrated_id, migrated_variant) = migrate_keyboard_ref(&ref_str);
        let target_variant = migrated_variant.as_deref().or(requested_variant.as_deref());
        if let Some(lib_kb) =
            find_library_keyboard_for_recovery(keyboard_path, req_id, items)
                .or_else(|| find_library_keyboard_for_recovery(keyboard_path, &migrated_id, items))
        {
            can_reapply = true;
            let chosen_variant = lib_kb
                .resolve_variant(
                    target_variant,
                    last_variants.get(&lib_kb.id).map(String::as_str),
                )
                .ok()
                .flatten()
                .map(|v| v.id.clone())
                .or_else(|| lib_kb.has_variants().then(|| MAIN_VARIANT_ID.to_string()));
            if let Ok(mut layout) = lib_kb.resolve_layout_for_variant(chosen_variant.as_deref()) {
                log_keyboard_fallback(&layout.id, "library", reason);
                let problem = KeyboardProblem {
                    code: "library_fallback".into(),
                    message: "当前键盘文件无法读取，已从键盘库恢复".into(),
                    requested_id: Some(lib_kb.id.clone()),
                    requested_variant: layout.variant_id.clone(),
                    can_reapply: true,
                    fell_back_to_default: false,
                };
                layout.problem = Some(problem.clone());
                return ResolvedActiveKeyboard {
                    id: layout.id.clone(),
                    variant: layout.variant_id.clone(),
                    name: layout.name.clone(),
                    layout,
                    problem: Some(problem),
                    last_variants,
                };
            }
        }
    }

    // 2. Last good result.
    if let Some(mut last_good) = load_last_good_keyboard(keyboard_path) {
        log_keyboard_fallback(&last_good.id, "last_good", reason);
        let problem = KeyboardProblem {
            code: "last_good_fallback".into(),
            message: "当前键盘文件无法读取，已保留上次可用的键盘".into(),
            requested_id,
            requested_variant,
            can_reapply,
            fell_back_to_default: false,
        };
        last_good.problem = Some(problem.clone());
        return ResolvedActiveKeyboard {
            id: last_good.id.clone(),
            variant: last_good.variant_id.clone(),
            name: last_good.name.clone(),
            layout: last_good,
            problem: Some(problem),
            last_variants,
        };
    }

    // 3. Bundled default (never silent).
    log_keyboard_fallback(log_id, "default", reason);
    let mut layout = default_builtin_layout();
    let problem = KeyboardProblem {
        code: "default_fallback".into(),
        message: "当前键盘文件无法读取，已暂时使用默认键盘".into(),
        requested_id,
        requested_variant,
        can_reapply,
        fell_back_to_default: true,
    };
    layout.problem = Some(problem.clone());
    ResolvedActiveKeyboard {
        id: layout.id.clone(),
        variant: layout.variant_id.clone(),
        name: layout.name.clone(),
        layout,
        problem: Some(problem),
        last_variants,
    }
}

fn compiled_hash_mismatch(content: &str) -> bool {
    if !content.contains("keyboardHash") {
        return false;
    }
    let Ok(mut value) = serde_yaml::from_str::<Value>(content) else {
        return false;
    };
    let Some(obj) = value.as_object_mut() else {
        return false;
    };
    let Some(stored_hash) = obj
        .remove("keyboardHash")
        .and_then(|v| v.as_str().map(str::to_string))
    else {
        return false;
    };
    obj.remove("keyboardId");
    obj.remove("keyboardVariant");
    obj.remove(KEYBOARD_LAST_VARIANTS_FIELD);
    keyboard_source_hash(&value)
        .ok()
        .is_some_and(|actual| actual != stored_hash)
}

fn header_and_content_disagree(partial: &crate::mobile_layout::PartialMobileLayout) -> bool {
    match partial.header_and_meta_ids() {
        (Some(kid), Some(mid)) => migrate_keyboard_ref(kid).0 != migrate_keyboard_ref(mid).0,
        _ => false,
    }
}

fn keyboard_yaml_content_hash(content: &str) -> Option<String> {
    let mut value = serde_yaml::from_str::<Value>(content).ok()?;
    let obj = value.as_object_mut()?;
    strip_compile_metadata(obj);
    obj.remove("variants");
    if let Some(meta) = obj.get_mut("meta").and_then(Value::as_object_mut) {
        meta.remove("variantName");
    }
    obj.entry("version")
        .or_insert_with(|| Value::Number(KEYBOARD_SOURCE_VERSION.into()));
    keyboard_source_hash(&value).ok()
}

fn resolve_active_keyboard_from_content(
    keyboard_path: &Path,
    content: &str,
    items: Option<&[StoredKeyboard]>,
) -> ResolvedActiveKeyboard {
    if content == DEFAULT_MOBILE_LAYOUT_YAML {
        return resolve_default_active_keyboard();
    }
    if let Some(header) = inspect_compiled_builtin(content, true) {
        let colliding = if !header.matches_current_builtin_hash {
            if let Some(items) = items {
                find_colliding_user_keyboard(items, &header.raw_id, &header.stored_hash)
                    .map(|kb| kb.id.clone())
            } else if has_colliding_user_keyboard_on_disk(keyboard_path, &header.raw_id) {
                let user_items = load_user_keyboards(keyboard_path);
                find_colliding_user_keyboard(&user_items, &header.raw_id, &header.stored_hash)
                    .map(|kb| kb.id.clone())
            } else {
                None
            }
        } else {
            None
        };
        if colliding.is_none() {
            let last_variants = header.last_variants.clone();
            if let Some(layout) = layout_from_compiled_builtin(header) {
                return ResolvedActiveKeyboard {
                    id: layout.id.clone(),
                    variant: layout.variant_id.clone(),
                    name: layout.name.clone(),
                    layout,
                    problem: None,
                    last_variants,
                };
            }
        }
    }

    let last_variants = read_last_variants(content);
    let (hint_id, hint_variant) = extract_header_hints(content);
    let parsed = parse_mobile_layout_yaml_tolerant(content);

    let truncated_before_rows = parsed
        .partial
        .as_ref()
        .is_some_and(|p| !p.has_rows() && !p.has_version())
        && compiled_hash_mismatch(content);
    let id_mismatch = parsed
        .partial
        .as_ref()
        .is_some_and(header_and_content_disagree);

    // An active file is unusable if YAML syntax failed, if its `rows` field was
    // damaged to zero text-producing keys, if it was truncated before `rows:`,
    // if `keyboardId` and `meta.id` disagree, or if it has no usable layout.
    let usable = parsed.syntax_error.is_none()
        && !parsed.rows_damaged
        && !truncated_before_rows
        && !id_mismatch
        && parsed
            .partial
            .as_ref()
            .is_some_and(|p| p.has_usable_active_layout());

    if !usable {
        let reason = if id_mismatch {
            "keyboardId and meta.id disagree".into()
        } else if truncated_before_rows {
            "active keyboard file truncated before rows".into()
        } else {
            parsed
                .syntax_error
                .or_else(|| (!parsed.warnings.is_empty()).then(|| parsed.warnings.join("; ")))
                .unwrap_or_else(|| "active keyboard file has no usable layout".into())
        };
        return resolve_fallback_chain(
            keyboard_path,
            hint_id,
            hint_variant,
            last_variants,
            &reason,
            items,
        );
    }

    let partial = parsed.partial.expect("usable implies partial is Some");
    let mut layout = resolve_mobile_layout_from_partial(partial, false);

    // Preserve remapped id for a colliding user keyboard whose active file still
    // carries its pre-remap built-in id.
    if is_built_in_id(&layout.id) {
        if let Some(header) = inspect_compiled_builtin(content, false) {
            if !header.matches_current_builtin_hash {
                let remapped = if let Some(items) = items {
                    find_colliding_user_keyboard(items, &header.raw_id, &header.stored_hash)
                        .map(|kb| kb.id.clone())
                } else {
                    let user_items = load_user_keyboards(keyboard_path);
                    find_colliding_user_keyboard(&user_items, &header.raw_id, &header.stored_hash)
                        .map(|kb| kb.id.clone())
                };
                if let Some(new_id) = remapped {
                    layout.id = new_id;
                }
            }
        }
    }

    let problem = if !parsed.warnings.is_empty() {
        let reason = parsed.warnings.join("; ");
        log_keyboard_fallback(&layout.id, "field_repaired", &reason);
        Some(KeyboardProblem {
            code: "field_repaired".into(),
            message: format!("已跳过无法读取的字段：{reason}"),
            requested_id: Some(layout.id.clone()),
            requested_variant: layout.variant_id.clone(),
            can_reapply: false,
            fell_back_to_default: false,
        })
    } else {
        None
    };

    ResolvedActiveKeyboard {
        id: layout.id.clone(),
        variant: layout.variant_id.clone(),
        name: layout.name.clone(),
        layout,
        problem,
        last_variants,
    }
}

/// Single source of truth: resolves the active keyboard at `keyboard_path` and
/// returns the real `id`, `variant`, `name`, `layout`, and any fallback `problem`.
pub fn resolve_active_keyboard(keyboard_path: &Path) -> ResolvedActiveKeyboard {
    resolve_active_keyboard_with_items(keyboard_path, None)
}

pub(crate) fn resolve_active_keyboard_io(
    keyboard_path: &Path,
) -> std::io::Result<ResolvedActiveKeyboard> {
    let bytes = match fs::read(keyboard_path) {
        Ok(bytes) => bytes,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(resolve_default_active_keyboard());
        }
        Err(err) => return Err(err),
    };
    match String::from_utf8(bytes) {
        Ok(content) => Ok(resolve_active_keyboard_from_content(
            keyboard_path,
            &content,
            None,
        )),
        Err(err) => Ok(resolve_fallback_chain(
            keyboard_path,
            None,
            None,
            BTreeMap::new(),
            &format!("invalid utf-8: {err}"),
            None,
        )),
    }
}

fn resolve_active_keyboard_with_items(
    keyboard_path: &Path,
    items: Option<&[StoredKeyboard]>,
) -> ResolvedActiveKeyboard {
    let content = match fs::read_to_string(keyboard_path) {
        Ok(content) => content,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return resolve_default_active_keyboard();
        }
        Err(err) => {
            return resolve_fallback_chain(
                keyboard_path,
                None,
                None,
                BTreeMap::new(),
                &format!("read failed: {err}"),
                items,
            );
        }
    };
    resolve_active_keyboard_from_content(keyboard_path, &content, items)
}

/// The active keyboard id, active variant, and remembered last variants, reusing
/// `items` so the user folder is never scanned a second time.
fn read_active_state_for_items(
    keyboard_path: &Path,
    items: &[StoredKeyboard],
) -> ActiveKeyboardState {
    let resolved = resolve_active_keyboard_with_items(keyboard_path, Some(items));
    ActiveKeyboardState {
        id: resolved.id,
        variant: resolved.variant,
        last_variants: resolved.last_variants,
    }
}

/// Fast path for switching to a built-in keyboard without reading `keyboards/`.
/// Returns `None` whenever `keyboard.yaml` needs library lookup or fallback resolution.
fn try_read_active_state_without_folder(keyboard_path: &Path) -> Option<ActiveKeyboardState> {
    let active_content = match fs::read_to_string(keyboard_path) {
        Ok(content) => content,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Some(ActiveKeyboardState {
                id: DEFAULT_KEYBOARD_ID.to_string(),
                variant: None,
                last_variants: BTreeMap::new(),
            });
        }
        Err(_) => return None,
    };
    if active_content == DEFAULT_MOBILE_LAYOUT_YAML {
        return Some(ActiveKeyboardState {
            id: DEFAULT_KEYBOARD_ID.to_string(),
            variant: None,
            last_variants: BTreeMap::new(),
        });
    }
    if let Some(header) = inspect_compiled_builtin(&active_content, false) {
        if header.matches_current_builtin_hash {
            return Some(ActiveKeyboardState {
                id: header.base_id.to_string(),
                variant: header.variant_id,
                last_variants: header.last_variants,
            });
        }
        return None;
    }
    let parsed = parse_mobile_layout_yaml_tolerant(&active_content);
    if parsed.syntax_error.is_some()
        || parsed.rows_damaged
        || parsed
            .partial
            .as_ref()
            .is_some_and(|p| !p.has_rows() && !p.has_version() && compiled_hash_mismatch(&active_content))
        || parsed
            .partial
            .as_ref()
            .is_some_and(header_and_content_disagree)
        || !parsed
            .partial
            .as_ref()
            .is_some_and(|p| p.has_usable_active_layout())
    {
        return None;
    }
    let last_variants = read_last_variants(&active_content);
    let (id, variant) = extract_layout_id_and_variant(&active_content);
    if is_built_in_id(&id) {
        return None;
    }
    Some(ActiveKeyboardState {
        id,
        variant,
        last_variants,
    })
}

fn load_store_state(
    keyboard_path: &Path,
) -> (ActiveKeyboardState, ResolvedActiveKeyboard, Vec<StoredKeyboard>) {
    let items = load_all_keyboards(keyboard_path);
    let resolved = resolve_active_keyboard_with_items(keyboard_path, Some(&items));
    let active = ActiveKeyboardState {
        id: resolved.id.clone(),
        variant: resolved.variant.clone(),
        last_variants: resolved.last_variants.clone(),
    };
    (active, resolved, items)
}

fn to_summary(
    item: &StoredKeyboard,
    active: &ActiveKeyboardState,
    active_layout: Option<&MobileLayout>,
) -> Result<KeyboardSummary, String> {
    let is_current_kb = item.id == active.id;
    let active_preview_json = if is_current_kb {
        active_layout.and_then(|layout| crate::mobile_layout::mobile_layout_preview_json(layout).ok())
    } else {
        None
    };
    let active_has_mnemonics = if is_current_kb {
        active_layout.map(|layout| layout.has_mnemonics)
    } else {
        None
    };
    if !item.has_variants() {
        return Ok(KeyboardSummary {
            id: item.id.clone(),
            name: item.name.clone(),
            description: item.description.clone(),
            built_in: item.built_in,
            current: is_current_kb,
            has_mnemonics: active_has_mnemonics.unwrap_or(item.has_mnemonics),
            recommended_schemas: item.recommended_schemas.clone(),
            preview_layout_json: active_preview_json
                .unwrap_or_else(|| item.preview_layout_json.clone()),
            variants: Vec::new(),
        });
    }

    let matched_variant_id: Option<&str> = if is_current_kb {
        match active.variant.as_deref() {
            Some(v) => item.variant(v).map(|_| v),
            None => Some(MAIN_VARIANT_ID).filter(|v| item.variant(v).is_some()),
        }
    } else {
        None
    };
    let preview_variant = if is_current_kb {
        matched_variant_id
            .and_then(|v| item.variant(v))
            .unwrap_or(&item.variants[0])
    } else {
        active
            .last_variants
            .get(&item.id)
            .and_then(|v| item.variant(v))
            .unwrap_or(&item.variants[0])
    };

    let mut variant_summaries = Vec::with_capacity(item.variants.len() + 1);
    for variant in &item.variants {
        let is_cur_variant = is_current_kb && matched_variant_id == Some(variant.id.as_str());
        variant_summaries.push(KeyboardVariantSummary {
            id: format!("{}#{}", item.id, variant.id),
            name: variant.name.clone(),
            current: is_cur_variant,
            has_mnemonics: if is_cur_variant {
                active_has_mnemonics.unwrap_or(variant.has_mnemonics)
            } else {
                variant.has_mnemonics
            },
            recommended_schemas: variant.recommended_schemas.clone(),
            preview_layout_json: if is_cur_variant {
                active_preview_json
                    .clone()
                    .unwrap_or_else(|| variant.preview_layout_json.clone())
            } else {
                variant.preview_layout_json.clone()
            },
        });
    }
    // If keyboard.yaml holds a variant that no longer exists in the library file,
    // never mark `main` as current; expose the exact active layout as current.
    if is_current_kb && matched_variant_id.is_none() {
        if let Some(av) = active.variant.as_deref().filter(|s| !s.is_empty()) {
            variant_summaries.push(KeyboardVariantSummary {
                id: format!("{}#{}", item.id, av),
                name: av.to_string(),
                current: true,
                has_mnemonics: active_has_mnemonics.unwrap_or(preview_variant.has_mnemonics),
                recommended_schemas: active_layout
                    .map(|layout| layout.recommended_schemas.clone())
                    .unwrap_or_default(),
                preview_layout_json: active_preview_json
                    .clone()
                    .unwrap_or_else(|| preview_variant.preview_layout_json.clone()),
            });
        }
    }

    Ok(KeyboardSummary {
        id: item.id.clone(),
        name: item.name.clone(),
        description: item.description.clone(),
        built_in: item.built_in,
        current: is_current_kb,
        has_mnemonics: active_has_mnemonics.unwrap_or(preview_variant.has_mnemonics),
        recommended_schemas: item.summary_union_recommended_schemas(),
        preview_layout_json: active_preview_json
            .unwrap_or_else(|| preview_variant.preview_layout_json.clone()),
        variants: variant_summaries,
    })
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    crate::write_file_atomic(path, bytes).map_err(|e| format!("写入文件失败: {e}"))
}

fn keyboard_source_hash(value: &Value) -> Result<String, String> {
    let canonical = canonical_keyboard_json(value)?;
    let hash = format!("{:x}", Sha256::digest(canonical.as_bytes()));
    Ok(hash[..16].to_owned())
}

pub(crate) fn default_builtin_layout() -> MobileLayout {
    let (id, yaml) =
        find_builtin_yaml(DEFAULT_KEYBOARD_ID).expect("default built-in keyboard must exist");
    let mut layout = resolve_mobile_layout_from_yaml_with_built_in(yaml, true);
    layout.id = id.to_string();
    layout.variant_id = None;
    layout
}

struct CompiledBuiltinMatch {
    raw_id: String,
    stored_hash: String,
    last_variants: BTreeMap<String, String>,
    base_id: &'static str,
    variant_id: Option<String>,
    matches_current_builtin_hash: bool,
    chosen_merged_value: Option<Value>,
}

fn inspect_compiled_builtin(
    source: &str,
    need_merged_value: bool,
) -> Option<CompiledBuiltinMatch> {
    if !source.contains("keyboardHash") {
        return None;
    }
    let (raw_id, stored_hash, raw_variant, last_variants) = {
        let mut value: Value = serde_yaml::from_str(source).ok()?;
        let last_variants = read_last_variants_from_value(&value);
        let object = value.as_object_mut()?;
        let raw_id = object.remove("keyboardId")?;
        let stored_hash = object.remove("keyboardHash")?;
        let raw_variant = object
            .remove("keyboardVariant")
            .and_then(|v| v.as_str().map(str::to_string));
        let _last_variants = object.remove(KEYBOARD_LAST_VARIANTS_FIELD);
        let raw_id = raw_id.as_str()?.to_string();
        let stored_hash = stored_hash.as_str()?.to_string();
        if !is_built_in_id(&raw_id) {
            return None;
        }
        let meta_id = value
            .pointer("/meta/id")
            .or_else(|| value.pointer("/keyboard/meta/id"))
            .and_then(Value::as_str)?;
        if meta_id != raw_id || stored_hash != keyboard_source_hash(&value).ok()? {
            return None;
        }
        (raw_id, stored_hash, raw_variant, last_variants)
    };
    let ref_str = match raw_variant.as_deref() {
        Some(v) if !v.is_empty() => format!("{raw_id}#{v}"),
        _ => raw_id.clone(),
    };
    let (base_id, requested_variant) = migrate_keyboard_ref(&ref_str);
    let (builtin_id, builtin_yaml) = find_builtin_yaml(&base_id)?;

    let mut builtin_val: Value = serde_yaml::from_str(builtin_yaml).ok()?;
    sanitize_json_key_gaps(&mut builtin_val);
    let raw_variants = builtin_val
        .as_object_mut()
        .and_then(|o| o.remove("variants"));
    strip_source_non_merged_fields_in_place(&mut builtin_val);
    let main_merged = builtin_val;

    let valid_variant_objs: Vec<(String, &Map<String, Value>)> = raw_variants
        .as_ref()
        .and_then(Value::as_array)
        .map(|items| {
            let mut seen = BTreeSet::new();
            let mut out = Vec::new();
            for entry in items {
                if out.len() >= MAX_KEYBOARD_VARIANTS {
                    break;
                }
                let Some(obj) = entry.as_object() else {
                    continue;
                };
                let Some(vid) = obj.get("id").and_then(Value::as_str) else {
                    continue;
                };
                if !is_valid_variant_id(vid) || !seen.insert(vid.to_string()) {
                    continue;
                }
                if validate_variant_name(obj.get("name").and_then(Value::as_str)).is_none() {
                    continue;
                }
                out.push((vid.to_string(), obj));
            }
            out
        })
        .unwrap_or_default();

    if valid_variant_objs.is_empty() {
        let matches = compiled_value_hash(&main_merged).as_deref() == Some(stored_hash.as_str());
        return Some(CompiledBuiltinMatch {
            raw_id,
            stored_hash,
            last_variants,
            base_id: builtin_id,
            variant_id: None,
            matches_current_builtin_hash: matches,
            chosen_merged_value: need_merged_value.then_some(main_merged),
        });
    }

    let chosen_vid = requested_variant
        .as_deref()
        .filter(|v| *v == MAIN_VARIANT_ID || valid_variant_objs.iter().any(|(id, _)| id == v))
        .unwrap_or(MAIN_VARIANT_ID)
        .to_string();

    let chosen_merged = if chosen_vid == MAIN_VARIANT_ID {
        main_merged.clone()
    } else {
        let (_, chosen_obj) = valid_variant_objs
            .iter()
            .find(|(id, _)| id == &chosen_vid)?;
        merge_variant_value(&main_merged, chosen_obj).ok()?.0
    };

    let mut matches = compiled_value_hash(&chosen_merged).as_deref() == Some(stored_hash.as_str());
    if !matches {
        if chosen_vid != MAIN_VARIANT_ID
            && compiled_value_hash(&main_merged).as_deref() == Some(stored_hash.as_str())
        {
            matches = true;
        } else {
            for (vid, obj) in &valid_variant_objs {
                if vid == &chosen_vid {
                    continue;
                }
                if let Ok((merged, _)) = merge_variant_value(&main_merged, obj) {
                    if compiled_value_hash(&merged).as_deref() == Some(stored_hash.as_str()) {
                        matches = true;
                        break;
                    }
                }
            }
        }
    }

    Some(CompiledBuiltinMatch {
        raw_id,
        stored_hash,
        last_variants,
        base_id: builtin_id,
        variant_id: Some(chosen_vid),
        matches_current_builtin_hash: matches,
        chosen_merged_value: need_merged_value.then_some(chosen_merged),
    })
}

fn layout_from_compiled_builtin(header: CompiledBuiltinMatch) -> Option<MobileLayout> {
    let chosen_merged = header.chosen_merged_value?;
    let partial = parse_mobile_layout_value_strict(&chosen_merged).ok()?;
    drop(chosen_merged);
    let mut layout = resolve_mobile_layout_from_partial(partial, true);
    layout.id = header.base_id.to_string();
    layout.variant_id = header.variant_id;
    Some(layout)
}

pub(crate) fn resolve_compiled_builtin_for_path(
    keyboard_path: &Path,
    source: &str,
) -> Option<MobileLayout> {
    let header = inspect_compiled_builtin(source, true)?;
    if !header.matches_current_builtin_hash
        && has_colliding_user_keyboard_on_disk(keyboard_path, &header.raw_id)
    {
        return None;
    }
    layout_from_compiled_builtin(header)
}

#[cfg(test)]
fn resolve_compiled_builtin(source: &str) -> Option<MobileLayout> {
    let header = inspect_compiled_builtin(source, true)?;
    layout_from_compiled_builtin(header)
}

/// Compile a merged keyboard variant document into `<userRoot>/keyboard.yaml`
/// with `keyboardId`, `keyboardHash`, optional `keyboardVariant`, and
/// `keyboardLastVariants` (all left out of the hash).
fn compile_merged_keyboard_yaml(
    id: &str,
    variant_id: Option<&str>,
    merged_value: &Value,
    last_variants: &BTreeMap<String, String>,
) -> Result<String, String> {
    let mut value = merged_value.clone();
    {
        let object = value
            .as_object_mut()
            .ok_or("键盘配置根节点必须是对象")?;
        strip_compile_metadata(object);
        object.remove("variants");
        if let Some(meta) = object.get_mut("meta").and_then(Value::as_object_mut) {
            meta.remove("variantName");
        }
        if !object.contains_key("version") {
            object.insert(
                "version".into(),
                Value::Number(KEYBOARD_SOURCE_VERSION.into()),
            );
        }
    }
    let hash = keyboard_source_hash(&value)?;
    let object = value.as_object_mut().unwrap();
    object.insert("keyboardId".into(), Value::String(id.to_string()));
    object.insert("keyboardHash".into(), Value::String(hash));
    if let Some(variant) = variant_id.filter(|v| !v.is_empty()) {
        object.insert("keyboardVariant".into(), Value::String(variant.to_string()));
    }
    if !last_variants.is_empty() {
        let mut lv_map = Map::new();
        for (k, v) in last_variants.iter().take(MAX_LAST_VARIANTS) {
            lv_map.insert(k.clone(), Value::String(v.clone()));
        }
        object.insert(KEYBOARD_LAST_VARIANTS_FIELD.into(), Value::Object(lv_map));
    }
    serde_yaml::to_string(&value).map_err(|e| format!("序列化 keyboard.yaml 失败: {e}"))
}

#[cfg(test)]
fn compile_keyboard_yaml(id: &str, raw_yaml: &str) -> Result<String, String> {
    let value: Value =
        serde_yaml::from_str(raw_yaml).map_err(|e| format!("解析键盘源失败: {e}"))?;
    compile_merged_keyboard_yaml(id, None, &value, &BTreeMap::new())
}

pub fn list_keyboards(keyboard_path: &Path) -> Result<Vec<KeyboardSummary>, String> {
    let (active, resolved, items) = load_store_state(keyboard_path);
    items
        .iter()
        .map(|item| to_summary(item, &active, Some(&resolved.layout)))
        .collect()
}

fn apply_target_keyboard(
    keyboard_path: &Path,
    target: &StoredKeyboard,
    requested_variant: Option<&str>,
    mut active: ActiveKeyboardState,
) -> Result<ActiveKeyboardState, String> {
    let last_for_target = active.preferred_variant_for(&target.id).map(str::to_string);
    let chosen_variant =
        target.resolve_variant(requested_variant, last_for_target.as_deref())?;
    active.remember_active_variant();
    let variant_id = match chosen_variant {
        Some(v) => {
            active.last_variants.insert(target.id.clone(), v.id.clone());
            Some(v.id.as_str())
        }
        None => None,
    };
    let mut merged_value = target.merged_value_for_variant(variant_id)?;
    let mut migrated_path: Option<PathBuf> = None;
    let mut rollback_path: Option<PathBuf> = None;
    if target.remapped_from.is_some() {
        let mut migrated = portable_keyboard_value(&target.raw_yaml)?;
        set_meta_fields(&mut migrated, Some(&target.id), None);
        let target_path =
            resolve_write_target_path(keyboard_path, &target.id, &target.source_paths, false);
        let migrated_yaml = serialize_source_for_path(&target_path, &migrated)?;
        let existed = fs::symlink_metadata(&target_path).is_ok();
        write_atomic(&target_path, migrated_yaml.as_bytes())?;
        if !existed {
            rollback_path = Some(target_path.clone());
        }
        migrated_path = Some(target_path);
        set_meta_fields(&mut merged_value, Some(&target.id), None);
    }
    let compiled = compile_merged_keyboard_yaml(
        &target.id,
        variant_id,
        &merged_value,
        &active.last_variants,
    )?;
    write_compiled_or_rollback(keyboard_path, &compiled, rollback_path.as_deref())?;
    if let Some(target_path) = migrated_path.as_deref() {
        remove_other_source_paths(&target.source_paths, target_path);
    }
    if let Ok(resolved_layout) = target.resolve_layout_for_variant(variant_id) {
        save_last_good_keyboard(keyboard_path, &resolved_layout);
    }
    active.id = target.id.clone();
    active.variant = variant_id.map(str::to_string);
    Ok(active)
}

pub fn apply_keyboard(keyboard_path: &Path, id: &str) -> Result<KeyboardSummary, String> {
    let (base_id, requested_variant) = migrate_keyboard_ref(id);
    if let Some((builtin_id, yaml)) = find_builtin_yaml(&base_id) {
        let mut default_rows_cache = None;
        let (target, _, _) = parse_stored_keyboard_inner(
            Cow::Borrowed(yaml),
            builtin_id,
            None,
            true,
            false,
            &mut default_rows_cache,
        )?;
        let guard = lock_store_write(keyboard_path)?;
        let active = match try_read_active_state_without_folder(keyboard_path) {
            Some(active) => active,
            None => {
                let user_items = load_user_keyboards_with_cache(
                    keyboard_path,
                    &mut default_rows_cache,
                );
                read_active_state_for_items(keyboard_path, &user_items)
            }
        };
        let active =
            apply_target_keyboard(keyboard_path, &target, requested_variant.as_deref(), active)?;
        drop(guard);
        return to_summary(&target, &active, None);
    }
    let guard = lock_store_write(keyboard_path)?;
    let user_items = load_user_keyboards(keyboard_path);
    let active = read_active_state_for_items(keyboard_path, &user_items);
    let target = user_items
        .iter()
        .find(|item| item.id == base_id)
        .ok_or_else(|| format!("未找到键盘方案：{id}"))?;
    let active =
        apply_target_keyboard(keyboard_path, target, requested_variant.as_deref(), active)?;
    drop(guard);
    to_summary(target, &active, None)
}

pub fn delete_keyboard(keyboard_path: &Path, id: &str) -> Result<(), String> {
    let (base_id, _) = migrate_keyboard_ref(id);
    if is_built_in_id(&base_id) {
        return Err("内置键盘方案不可删除".into());
    }
    let _guard = lock_store_write(keyboard_path)?;
    let user_items = load_user_keyboards(keyboard_path);
    let mut active = read_active_state_for_items(keyboard_path, &user_items);
    let target = user_items
        .iter()
        .find(|item| !item.built_in && item.id == base_id)
        .ok_or_else(|| format!("未找到自定义键盘：{base_id}"))?;
    if !target.source_paths.iter().any(|candidate| candidate.is_file()) {
        return Err(format!("未找到自定义键盘：{base_id}"));
    }
    active.last_variants.remove(&target.id);
    let old_keyboard_bytes = if active.id == target.id {
        let prev = fs::read(keyboard_path).ok();
        if let Some((default_id, default_yaml)) = find_builtin_yaml(DEFAULT_KEYBOARD_ID) {
            let mut default_val: Value =
                serde_yaml::from_str(default_yaml).map_err(|e| format!("解析键盘配置失败: {e}"))?;
            sanitize_json_key_gaps(&mut default_val);
            strip_source_non_merged_fields_in_place(&mut default_val);
            let compiled = compile_merged_keyboard_yaml(
                default_id,
                None,
                &default_val,
                &active.last_variants,
            )?;
            write_atomic(keyboard_path, compiled.as_bytes())?;
        }
        prev
    } else {
        None
    };
    let mut removed = false;
    for candidate in &target.source_paths {
        if candidate.is_file() {
            if let Err(err) = fs::remove_file(candidate) {
                if !removed {
                    if let Some(prev) = old_keyboard_bytes.as_deref() {
                        let _ = write_atomic(keyboard_path, prev);
                    }
                }
                return Err(format!("删除键盘配置失败: {err}"));
            }
            removed = true;
        }
    }
    if active.id == target.id {
        save_last_good_keyboard(keyboard_path, &default_builtin_layout());
    } else if load_last_good_keyboard(keyboard_path).is_some_and(|lg| lg.id == target.id) {
        let current = resolve_active_keyboard(keyboard_path);
        if current.problem.is_none() {
            save_last_good_keyboard(keyboard_path, &current.layout);
        } else {
            let _ = fs::remove_file(last_good_keyboard_path(keyboard_path));
        }
    }
    Ok(())
}

fn find_matching_variant<'a>(
    item: &'a StoredKeyboard,
    schema_id: &str,
    preferred_variant: Option<&str>,
) -> Option<Option<&'a StoredVariant>> {
    if !item.has_variants() {
        return item
            .recommended_schemas
            .iter()
            .any(|s| s.eq_ignore_ascii_case(schema_id))
            .then_some(None);
    }
    if let Some(pref_id) = preferred_variant {
        if let Some(pref) = item.variant(pref_id) {
            if pref
                .recommended_schemas
                .iter()
                .any(|s| s.eq_ignore_ascii_case(schema_id))
            {
                return Some(Some(pref));
            }
        }
    }
    for variant in &item.variants {
        if preferred_variant == Some(variant.id.as_str()) {
            continue;
        }
        if variant
            .recommended_schemas
            .iter()
            .any(|s| s.eq_ignore_ascii_case(schema_id))
        {
            return Some(Some(variant));
        }
    }
    None
}

pub fn recommended_keyboard_for_schema(
    keyboard_path: &Path,
    schema_id: &str,
) -> Result<Option<KeyboardSummary>, String> {
    let normalized = schema_id.trim();
    if normalized.is_empty() {
        return Ok(None);
    }
    let (active, resolved, items) = load_store_state(keyboard_path);

    let ordered_items = items
        .iter()
        .filter(|item| item.id == active.id)
        .chain(
            items
                .iter()
                .filter(|item| !item.built_in && item.id != active.id),
        )
        .chain(
            items
                .iter()
                .filter(|item| item.built_in && item.id != active.id),
        );

    for item in ordered_items {
        let preferred = active.preferred_variant_for(&item.id);
        if let Some(matched_variant) = find_matching_variant(item, normalized, preferred) {
            let mut summary = to_summary(item, &active, Some(&resolved.layout))?;
            if let Some(variant) = matched_variant {
                let active_variant_id = if item.id == active.id {
                    match active.variant.as_deref() {
                        Some(v) => item.variant(v).map(|_| v).unwrap_or(""),
                        None => MAIN_VARIANT_ID,
                    }
                } else {
                    ""
                };
                summary.id = format!("{}#{}", item.id, variant.id);
                summary.current = item.id == active.id && variant.id == active_variant_id;
                summary.has_mnemonics = variant.has_mnemonics;
                summary.preview_layout_json = variant.preview_layout_json.clone();
            }
            return Ok(Some(summary));
        }
    }
    Ok(None)
}

/// Required explicit fields for every own keyboard so future changes to
/// `default-keyboard.yaml` never alter a keyboard the user saved or copied.
/// Only emoji and symbol category pages under `layers` may still be inherited.
const OWN_KEYBOARD_REQUIRED_FIELDS: &[&str] = &[
    "rows",
    "asciiRows",
    "numberRow",
    "numberRows",
    "symbolRows",
    "height",
    "candidateBarHeight",
    "bottomInset",
    "horizontalGap",
    "verticalGap",
    "outerInset",
    "maxKeyHeight",
    "symbolAutoReturn",
    "phrases",
    "floating",
];

fn own_keyboard_missing_explicit_fields(value: &Value) -> bool {
    let Some(obj) = value.as_object() else {
        return false;
    };
    OWN_KEYBOARD_REQUIRED_FIELDS
        .iter()
        .any(|key| !obj.contains_key(*key))
}

/// Fills any missing required explicit fields on an own keyboard source value
/// from its resolved layout (using the present default) without changing
/// anything visible. Returns `Ok(true)` if any field was added.
fn complete_own_keyboard_value(value: &mut Value) -> Result<bool, String> {
    if !own_keyboard_missing_explicit_fields(value) {
        return Ok(false);
    }
    let main_merged = strip_source_non_merged_fields(value);
    let partial = parse_mobile_layout_value_strict(&main_merged)?;
    let resolved = resolve_mobile_layout_from_partial(partial, false);
    let obj = value
        .as_object_mut()
        .ok_or("键盘配置根节点必须是对象")?;
    let mut changed = false;
    macro_rules! put_missing {
        ($key:literal, $val:expr) => {
            if !obj.contains_key($key) {
                let json_val = serde_json::to_value($val)
                    .map_err(|e| format!("序列化键盘配置失败: {e}"))?;
                obj.insert($key.to_string(), json_val);
                changed = true;
            }
        };
    }
    put_missing!("rows", &resolved.rows);
    if !resolved.ascii_rows.is_empty() {
        put_missing!("asciiRows", &resolved.ascii_rows);
    }
    put_missing!("numberRow", &resolved.number_row);
    put_missing!("numberRows", &resolved.number_rows);
    put_missing!("symbolRows", &resolved.symbol_rows);
    put_missing!("height", &resolved.height);
    put_missing!("candidateBarHeight", &resolved.candidate_bar_height);
    put_missing!("bottomInset", &resolved.bottom_inset);
    put_missing!("horizontalGap", &resolved.horizontal_gap);
    put_missing!("verticalGap", &resolved.vertical_gap);
    put_missing!("outerInset", &resolved.outer_inset);
    put_missing!("maxKeyHeight", &resolved.max_key_height);
    put_missing!("symbolAutoReturn", &resolved.symbol_auto_return);
    put_missing!("phrases", &resolved.phrases);
    put_missing!("floating", &resolved.floating);
    Ok(changed)
}

/// One-time startup maintenance:
/// 1. Completes existing own keyboards in `keyboards/` and active `keyboard.yaml`
///    that omit rows, number row mode, number/symbol layers, sizes,
///    `symbolAutoReturn`, or `phrases` from the present default without changing
///    anything visible.
/// 2. Recovers `keyboard.yaml` automatically if it was damaged/unusable while
///    its header names a keyboard that still exists in the library.
/// 3. Recompiles active `keyboard.yaml` when its own library file is strictly
///    newer (mtime) and produces a different compiled layout (while leaving
///    hand-edited newer `keyboard.yaml` or removed-variant layouts untouched).
/// 4. Refreshes `.keyboard.last-good.json` under the store write lock when the
///    active keyboard is clean.
pub fn repair_and_complete_keyboards(keyboard_path: &Path) -> Result<bool, String> {
    let mut changed = false;

    // Step 1: check if any own keyboard needs completion (read-only scan first).
    let active_mtime = fs::metadata(keyboard_path)
        .ok()
        .and_then(|m| m.modified().ok());
    let mut needs_completion: Vec<PathBuf> = Vec::new();
    let kb_dir = keyboards_dir(keyboard_path);
    if let Ok(entries) = fs::read_dir(&kb_dir) {
        for path in entries.flatten().map(|e| e.path()) {
            if !path.is_file() || extension_priority(&path) >= 3 {
                continue;
            }
            if path
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.starts_with('.'))
            {
                continue;
            }
            let Ok(raw) = fs::read_to_string(&path) else {
                continue;
            };
            let Ok(val) = serde_yaml::from_str::<Value>(&raw) else {
                continue;
            };
            if own_keyboard_missing_explicit_fields(&val) {
                needs_completion.push(path);
            }
        }
    }

    // Step 2: inspect active keyboard state (read-only first), including pre-completion
    // library mtime so Step 1 writes never falsely trigger a newer-library recompile.
    let resolved_before = resolve_active_keyboard(keyboard_path);
    let needs_active_recovery = resolved_before
        .problem
        .as_ref()
        .is_some_and(|p| p.code == "library_fallback");
    let active_is_clean_own = resolved_before.problem.is_none()
        && !is_built_in_id(&resolved_before.id)
        && keyboard_path.is_file();
    let needs_active_completion = active_is_clean_own
        && fs::read_to_string(keyboard_path)
            .ok()
            .and_then(|raw| serde_yaml::from_str::<Value>(&raw).ok())
            .is_some_and(|val| own_keyboard_missing_explicit_fields(&val));
    let mut lib_is_newer_before_completion = false;
    if active_is_clean_own {
        if let Some(kb_mtime) = active_mtime {
            let user_items = load_user_keyboards(keyboard_path);
            if let Some(target) = user_items.iter().find(|k| !k.built_in && k.id == resolved_before.id) {
                let lib_mtime = target
                    .source_paths
                    .first()
                    .and_then(|p| fs::metadata(p).ok())
                    .and_then(|m| m.modified().ok());
                if lib_mtime.is_some_and(|lm| lm > kb_mtime) {
                    lib_is_newer_before_completion = true;
                }
            }
        }
    }
    let needs_last_good_refresh = resolved_before.problem.is_none()
        && keyboard_path.is_file()
        && !last_good_keyboard_matches(keyboard_path, &resolved_before.layout);

    if !needs_completion.is_empty()
        || needs_active_recovery
        || needs_active_completion
        || lib_is_newer_before_completion
        || needs_last_good_refresh
    {
        let _guard = lock_store_write(keyboard_path)?;

        for path in needs_completion {
            let Ok(raw) = fs::read_to_string(&path) else {
                continue;
            };
            let Ok(mut val) = serde_yaml::from_str::<Value>(&raw) else {
                continue;
            };
            sanitize_json_key_gaps(&mut val);
            if matches!(complete_own_keyboard_value(&mut val), Ok(true)) {
                if let Ok(serialized) = serialize_source_for_path(&path, &val) {
                    if write_atomic(&path, serialized.as_bytes()).is_ok() {
                        changed = true;
                    }
                }
            }
        }

        // Re-evaluate active keyboard after own-keyboard completion.
        let resolved = resolve_active_keyboard(keyboard_path);
        let mut active_recompiled = false;
        if resolved
            .problem
            .as_ref()
            .is_some_and(|p| p.code == "library_fallback")
        {
            let target_ref = match resolved.variant.as_deref() {
                Some(v) if !v.is_empty() => format!("{}#{v}", resolved.id),
                _ => resolved.id.clone(),
            };
            let items = load_all_keyboards(keyboard_path);
            if let Some(target) = items.iter().find(|k| k.id == resolved.id) {
                let mut active = ActiveKeyboardState {
                    id: resolved.id.clone(),
                    variant: resolved.variant.clone(),
                    last_variants: resolved.last_variants.clone(),
                };
                if let Ok(merged_value) =
                    target.merged_value_for_variant(resolved.variant.as_deref())
                {
                    if let Ok(compiled) = compile_merged_keyboard_yaml(
                        &target.id,
                        resolved.variant.as_deref(),
                        &merged_value,
                        &active.last_variants,
                    ) {
                        if write_atomic(keyboard_path, compiled.as_bytes()).is_ok() {
                            log_keyboard_fallback(
                                &target_ref,
                                "auto_recovered",
                                "recompiled active keyboard.yaml from library",
                            );
                            active.remember_active_variant();
                            save_last_good_keyboard(keyboard_path, &resolved.layout);
                            changed = true;
                            active_recompiled = true;
                        }
                    }
                }
            }
        } else if resolved.problem.is_none()
            && !is_built_in_id(&resolved.id)
            && lib_is_newer_before_completion
        {
            let user_items = load_user_keyboards(keyboard_path);
            if let Some(target) = user_items.iter().find(|k| !k.built_in && k.id == resolved.id) {
                let chosen_variant: Option<Option<&str>> = if target.has_variants() {
                    match resolved.variant.as_deref() {
                        Some(v) if target.variant(v).is_some() => Some(Some(v)),
                        Some(_) => None, // Removed variant: keep keyboard.yaml untouched.
                        None => Some(Some(MAIN_VARIANT_ID)),
                    }
                } else {
                    match resolved.variant.as_deref() {
                        None | Some(MAIN_VARIANT_ID) => Some(None),
                        Some(_) => None, // Removed variant: keep keyboard.yaml untouched.
                    }
                };
                if let Some(variant_opt) = chosen_variant {
                    if let Ok(merged_value) = target.merged_value_for_variant(variant_opt) {
                        let current_hash = fs::read_to_string(keyboard_path)
                            .ok()
                            .and_then(|raw| keyboard_yaml_content_hash(&raw));
                        let next_hash = compiled_value_hash(&merged_value);
                        if next_hash.is_some() && next_hash != current_hash {
                            if let Ok(compiled) = compile_merged_keyboard_yaml(
                                &target.id,
                                variant_opt,
                                &merged_value,
                                &resolved.last_variants,
                            ) {
                                if write_atomic(keyboard_path, compiled.as_bytes()).is_ok() {
                                    if let Ok(next_layout) =
                                        target.resolve_layout_for_variant(variant_opt)
                                    {
                                        save_last_good_keyboard(keyboard_path, &next_layout);
                                    }
                                    changed = true;
                                    active_recompiled = true;
                                }
                            }
                        }
                    }
                }
            }
        }

        // Complete active own keyboard.yaml itself if it still omits required fields.
        if !active_recompiled
            && resolved.problem.is_none()
            && !is_built_in_id(&resolved.id)
            && keyboard_path.is_file()
        {
            if let Ok(raw) = fs::read_to_string(keyboard_path) {
                if let Ok(mut val) = serde_yaml::from_str::<Value>(&raw) {
                    if own_keyboard_missing_explicit_fields(&val) {
                        if let Some(obj) = val.as_object_mut() {
                            strip_compile_metadata(obj);
                        }
                        sanitize_json_key_gaps(&mut val);
                        if matches!(complete_own_keyboard_value(&mut val), Ok(true)) {
                            if let Ok(compiled) = compile_merged_keyboard_yaml(
                                &resolved.id,
                                resolved.variant.as_deref(),
                                &val,
                                &resolved.last_variants,
                            ) {
                                if write_atomic(keyboard_path, compiled.as_bytes()).is_ok() {
                                    changed = true;
                                }
                            }
                        }
                    }
                }
            }
        }

        // Step 3: refresh last-good snapshot under the store write lock.
        let final_resolved = resolve_active_keyboard(keyboard_path);
        if final_resolved.problem.is_none()
            && keyboard_path.is_file()
            && !last_good_keyboard_matches(keyboard_path, &final_resolved.layout)
        {
            save_last_good_keyboard(keyboard_path, &final_resolved.layout);
        }
    }

    Ok(changed)
}

fn portable_keyboard_value(raw_yaml: &str) -> Result<Value, String> {
    let mut value: Value =
        serde_yaml::from_str(raw_yaml).map_err(|e| format!("解析键盘配置失败: {e}"))?;
    let object = value
        .as_object_mut()
        .ok_or("键盘配置根节点必须是对象")?;
    strip_compile_metadata(object);
    object.insert(
        "version".into(),
        Value::Number(KEYBOARD_SOURCE_VERSION.into()),
    );
    Ok(value)
}

/// Whether `id` belongs to the built-in keyboard namespace (`keytao.*`).
pub fn is_built_in_keyboard_id(id: &str) -> bool {
    let (base_id, _) = migrate_keyboard_ref(id);
    is_built_in_id(&base_id)
}

/// Whether `id` (optionally with `#variant`) is an installed user-owned keyboard
/// in `keyboards/` (and has the requested variant when `#variant` is specified).
pub fn is_own_keyboard_installed(keyboard_path: &Path, id: &str) -> bool {
    let (base_id, requested_variant) = migrate_keyboard_ref(id);
    if is_built_in_id(&base_id) {
        return false;
    }
    let user_items = load_user_keyboards(keyboard_path);
    let Some(target) = user_items.iter().find(|item| !item.built_in && item.id == base_id) else {
        return false;
    };
    if let Some(v) = requested_variant.as_deref() {
        if target.has_variants() {
            return target.variant(v).is_some();
        }
        return v == MAIN_VARIANT_ID;
    }
    true
}

/// Apply a synced keyboard ref (`<id>` or `<id>#<variant>`) only if it exists
/// locally. If missing, leave the user's current keyboard untouched and return `Ok(false)`.
pub fn apply_synced_keyboard(keyboard_path: &Path, id: &str) -> Result<bool, String> {
    let trimmed = id.trim();
    if trimmed.is_empty() {
        return Ok(false);
    }
    let (base_id, requested_variant) = migrate_keyboard_ref(trimmed);
    if let Some((builtin_id, yaml)) = find_builtin_yaml(&base_id) {
        if let Some(v) = requested_variant.as_deref() {
            let mut cache = None;
            let (target, _, _) = parse_stored_keyboard_inner(
                Cow::Borrowed(yaml),
                builtin_id,
                None,
                true,
                false,
                &mut cache,
            )?;
            if target.has_variants() {
                if target.variant(v).is_none() {
                    return Ok(false);
                }
            } else if v != MAIN_VARIANT_ID {
                return Ok(false);
            }
        }
        apply_keyboard(keyboard_path, trimmed)?;
        return Ok(true);
    }
    let user_items = load_user_keyboards(keyboard_path);
    let Some(target) = user_items.iter().find(|item| !item.built_in && item.id == base_id) else {
        return Ok(false);
    };
    if let Some(v) = requested_variant.as_deref() {
        if target.has_variants() {
            if target.variant(v).is_none() {
                return Ok(false);
            }
        } else if v != MAIN_VARIANT_ID {
            return Ok(false);
        }
    }
    apply_keyboard(keyboard_path, trimmed)?;
    Ok(true)
}

/// Snapshot of a user-owned keyboard prepared for cloud sync.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OwnKeyboardEntry {
    pub id: String,
    pub name: String,
    pub export_json: String,
    pub modified_epoch_ms: u64,
}

fn keyboard_file_mtime_epoch_ms(paths: &[PathBuf]) -> u64 {
    paths
        .iter()
        .filter_map(|p| {
            fs::metadata(p)
                .and_then(|m| m.modified())
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_millis().min(u64::MAX as u128) as u64)
        })
        .max()
        .unwrap_or(0)
}

fn build_own_keyboard_entry(item: StoredKeyboard) -> Result<OwnKeyboardEntry, String> {
    let mut portable = portable_keyboard_value(&item.raw_yaml)?;
    set_meta_fields(&mut portable, Some(&item.id), Some(&item.name));
    sanitize_json_key_gaps(&mut portable);
    complete_own_keyboard_value(&mut portable)?;
    let raw_json = canonical_keyboard_json(&portable)?;
    let (mut clean, meta, _) = decode_keyboard_source(&raw_json)?;
    if let Some(obj) = clean.as_object_mut() {
        obj.insert(
            "version".into(),
            Value::Number(KEYBOARD_SOURCE_VERSION.into()),
        );
    }
    set_meta_fields(&mut clean, Some(&item.id), Some(&meta.name));
    sanitize_json_key_gaps(&mut clean);
    complete_own_keyboard_value(&mut clean)?;
    let export_json = canonical_keyboard_json(&clean)?;
    let modified_epoch_ms = keyboard_file_mtime_epoch_ms(&item.source_paths);
    Ok(OwnKeyboardEntry {
        id: item.id,
        name: meta.name,
        export_json,
        modified_epoch_ms,
    })
}

/// List all user-owned keyboards (excluding built-ins) with canonical export JSON
/// (carrying all variants) and modification time.
pub fn list_own_keyboards_for_cloud(keyboard_path: &Path) -> Result<Vec<OwnKeyboardEntry>, String> {
    let user_items = load_user_keyboards(keyboard_path);
    let mut own = Vec::new();
    for item in user_items.into_iter().filter(|item| !item.built_in) {
        own.push(build_own_keyboard_entry(item)?);
    }
    own.sort_by(|a, b| a.id.cmp(&b.id));
    Ok(own)
}

/// Read and export a single user-owned keyboard for cloud upload.
pub fn read_own_keyboard_for_cloud(
    keyboard_path: &Path,
    id: &str,
) -> Result<Option<OwnKeyboardEntry>, String> {
    let Some(item) = load_user_keyboards(keyboard_path)
        .into_iter()
        .find(|item| !item.built_in && item.id == id)
    else {
        return Ok(None);
    };
    build_own_keyboard_entry(item).map(Some)
}

fn unused_copy_keyboard_name(user_items: &[StoredKeyboard], original_name: &str) -> String {
    let existing: std::collections::HashSet<&str> =
        user_items.iter().map(|k| k.name.as_str()).collect();
    crate::next_numbered_copy_name(&existing, original_name, None)
}

/// Save a cloud-synced own keyboard under its exact `id`. Recompiles `keyboard.yaml`
/// only if `id` is already the active keyboard (writing compiled first, then source,
/// atomically with rollback so settings and keyboard always agree); never switches
/// the active keyboard family.
pub fn save_cloud_keyboard(
    keyboard_path: &Path,
    id: &str,
    source_json: &str,
) -> Result<String, String> {
    let id = validate_keyboard_id(id)?;
    if is_built_in_id(&id) {
        return Err("内置键盘不可作为云端自定义条目保存".into());
    }
    let (mut value, meta, _) = decode_keyboard_source(source_json)?;
    if meta.id != id {
        return Err("云端键盘标识与内容 meta.id 不一致".into());
    }
    let _guard = lock_store_write(keyboard_path)?;
    let user_items = load_user_keyboards(keyboard_path);
    let mut active = read_active_state_for_items(keyboard_path, &user_items);
    let object = value
        .as_object_mut()
        .ok_or("键盘配置根节点必须是对象")?;
    object.insert(
        "version".into(),
        Value::Number(KEYBOARD_SOURCE_VERSION.into()),
    );
    set_meta_fields(&mut value, Some(&id), Some(&meta.name));
    sanitize_json_key_gaps(&mut value);
    complete_own_keyboard_value(&mut value)?;
    canonical_keyboard_json(&value)?;
    let owned_paths = user_items
        .iter()
        .find(|k| !k.built_in && k.id == id)
        .map(|k| k.source_paths.as_slice())
        .unwrap_or(&[]);
    let target_path = resolve_write_target_path(keyboard_path, &id, owned_paths, true);
    let serialized = serialize_source_for_path(&target_path, &value)?;
    drop(value);

    let (stored, _) = parse_stored_keyboard(&serialized, &id, false)?;
    let mut compiled_to_write = None;
    let mut resolved_for_last_good = None;
    if active.id == id {
        let variant_id = if stored.has_variants() {
            let chosen = active
                .variant
                .as_deref()
                .and_then(|v| stored.variant(v))
                .unwrap_or(&stored.variants[0]);
            active.last_variants.insert(id.clone(), chosen.id.clone());
            Some(chosen.id.as_str())
        } else {
            active.last_variants.remove(&id);
            None
        };
        let merged_value = stored.merged_value_for_variant(variant_id)?;
        compiled_to_write = Some(compile_merged_keyboard_yaml(
            &id,
            variant_id,
            &merged_value,
            &active.last_variants,
        )?);
        resolved_for_last_good = stored.resolve_layout_for_variant(variant_id).ok();
    }
    // Write compiled keyboard.yaml first and source second via write_two_files_atomic:
    // on error neither changes; on crash between renames source stays old so next sync
    // converges both files cleanly.
    write_source_and_optional_compiled(
        keyboard_path,
        &target_path,
        &serialized,
        compiled_to_write.as_deref(),
        true,
        owned_paths,
        !owned_paths.is_empty(),
    )?;
    if let Some(resolved_layout) = resolved_for_last_good {
        save_last_good_keyboard(keyboard_path, &resolved_layout);
    }
    Ok(meta.name)
}

/// Allocate a fresh globally unique `my.<slug>-<10 hex>` keyboard ID for moving a
/// conflicting local own keyboard off `old_id`.
pub fn allocate_cloud_move_keyboard_id(keyboard_path: &Path, old_id: &str) -> Result<String, String> {
    let _guard = lock_store_write(keyboard_path)?;
    let user_items = load_user_keyboards(keyboard_path);
    let existing = collect_taken_ids(keyboard_path, &user_items);
    Ok(suggest_non_conflicting_id(old_id, &existing))
}

/// Step 1 of the conflict move rule: copy this device's own keyboard from `old_id`
/// under `new_id` with the next free numbered name, without touching `old_id` or
/// `keyboard.yaml`. Idempotent if `new_id` already exists on disk.
pub fn copy_own_keyboard_to_id(
    keyboard_path: &Path,
    old_id: &str,
    new_id: &str,
) -> Result<(String, String), String> {
    let old_id = validate_keyboard_id(old_id)?;
    let new_id = validate_keyboard_id(new_id)?;
    if is_built_in_id(&old_id) || is_built_in_id(&new_id) {
        return Err("内置键盘不可移动为自定义副本".into());
    }
    let _guard = lock_store_write(keyboard_path)?;
    let user_items = load_user_keyboards(keyboard_path);
    if let Some(existing) = user_items.iter().find(|k| !k.built_in && k.id == new_id) {
        return Ok((existing.id.clone(), existing.name.clone()));
    }
    let old_kb = user_items
        .iter()
        .find(|k| !k.built_in && k.id == old_id)
        .ok_or_else(|| format!("未找到本地键盘：{old_id}"))?;
    let mut value = portable_keyboard_value(&old_kb.raw_yaml)?;
    let next_name = unused_copy_keyboard_name(&user_items, &old_kb.name);
    set_meta_fields(&mut value, Some(&new_id), Some(&next_name));
    sanitize_json_key_gaps(&mut value);
    complete_own_keyboard_value(&mut value)?;
    canonical_keyboard_json(&value)?;
    let target_path = resolve_write_target_path(keyboard_path, &new_id, &[], false);
    let serialized = serialize_source_for_path(&target_path, &value)?;
    drop(value);
    write_atomic(&target_path, serialized.as_bytes())?;
    Ok((new_id, next_name))
}

/// Step 2 of the conflict move rule: move local pointers (`keyboard.yaml` active
/// keyboard including `#variant`, and `lastVariants`) from `old_id` to `new_id`
/// while preserving the exact layout and variant. Returns `true` if `keyboard.yaml`
/// was updated. Idempotent across crash recovery.
pub fn repoint_keyboard_references(
    keyboard_path: &Path,
    old_id: &str,
    new_id: &str,
) -> Result<bool, String> {
    let old_id = validate_keyboard_id(old_id)?;
    let new_id = validate_keyboard_id(new_id)?;
    let _guard = lock_store_write(keyboard_path)?;
    let user_items = load_user_keyboards(keyboard_path);
    let mut active = read_active_state_for_items(keyboard_path, &user_items);
    let mut last_variants_changed = false;
    if let Some(prev_variant) = active.last_variants.remove(&old_id) {
        active
            .last_variants
            .entry(new_id.clone())
            .or_insert(prev_variant);
        last_variants_changed = true;
    }
    if active.id == old_id {
        let new_kb = user_items
            .iter()
            .find(|k| !k.built_in && k.id == new_id)
            .ok_or_else(|| format!("未找到移动后的本地键盘：{new_id}"))?;
        let variant_id = if new_kb.has_variants() {
            let chosen = active
                .variant
                .as_deref()
                .and_then(|v| new_kb.variant(v))
                .unwrap_or(&new_kb.variants[0]);
            active
                .last_variants
                .insert(new_id.clone(), chosen.id.clone());
            Some(chosen.id.as_str())
        } else {
            active.last_variants.remove(&new_id);
            None
        };
        let merged_value = new_kb.merged_value_for_variant(variant_id)?;
        let compiled = compile_merged_keyboard_yaml(
            &new_id,
            variant_id,
            &merged_value,
            &active.last_variants,
        )?;
        write_atomic(keyboard_path, compiled.as_bytes())?;
        if let Ok(resolved_layout) = new_kb.resolve_layout_for_variant(variant_id) {
            save_last_good_keyboard(keyboard_path, &resolved_layout);
        }
        return Ok(true);
    }
    if last_variants_changed {
        if let Some(compiled) = rewrite_compiled_last_variants(keyboard_path, &active.last_variants)?
        {
            write_atomic(keyboard_path, compiled.as_bytes())?;
        }
    }
    Ok(false)
}

pub fn export_keyboard(keyboard_path: &Path, id: &str) -> Result<KeyboardExport, String> {
    let (base_id, _) = migrate_keyboard_ref(id);
    let (target_id, portable) = if let Some((builtin_id, yaml)) = find_builtin_yaml(&base_id) {
        (builtin_id.to_string(), portable_keyboard_value(yaml)?)
    } else {
        let user_items = load_user_keyboards(keyboard_path);
        let target = user_items
            .iter()
            .find(|item| item.id == base_id)
            .ok_or_else(|| format!("未找到键盘方案：{id}"))?;
        let mut portable = portable_keyboard_value(&target.raw_yaml)?;
        if target.remapped_from.is_some() {
            set_meta_fields(&mut portable, Some(&target.id), None);
        }
        (target.id.clone(), portable)
    };
    let json = canonical_keyboard_json(&portable)?;
    let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
    encoder
        .write_all(json.as_bytes())
        .map_err(|e| e.to_string())?;
    let compressed = encoder.finish().map_err(|e| e.to_string())?;
    let share_string = format!(
        "{KEYBOARD_SHARE_PREFIX}{KEYBOARD_SOURCE_VERSION}:{}",
        URL_SAFE_NO_PAD.encode(compressed)
    );
    let use_file = share_string.len() > KEYBOARD_SHARE_FILE_THRESHOLD;
    Ok(KeyboardExport {
        id: target_id.clone(),
        file_name: format!("{target_id}.keytao-keyboard.json"),
        json,
        share_string,
        use_file,
    })
}

fn pasted_whitespace(ch: char) -> bool {
    ch.is_whitespace() || matches!(ch, '\u{200b}'..='\u{200d}' | '\u{feff}')
}

struct DecodedKeyboardMeta {
    id: String,
    name: String,
    has_mnemonics: bool,
    preview_layout_json: String,
}

fn decode_keyboard_source(
    text: &str,
) -> Result<(Value, DecodedKeyboardMeta, Vec<String>), String> {
    let trimmed = text.trim_matches(pasted_whitespace);
    let raw_json = if trimmed.starts_with('{') {
        let mut cleaned = String::new();
        let (mut quoted, mut escaped) = (false, false);
        for ch in trimmed.chars() {
            if matches!(ch, '\u{200b}'..='\u{200d}' | '\u{feff}')
                || (!quoted && ch.is_whitespace())
            {
                continue;
            }
            cleaned.push(ch);
            if cleaned.len() > MAX_KEYBOARD_SHARE_TEXT_BYTES {
                return Err("键盘配置文本超过 384 KiB 上限".into());
            }
            if escaped {
                escaped = false;
            } else if quoted && ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                quoted = !quoted;
            }
        }
        cleaned
    } else {
        let mut cleaned = String::with_capacity(text.len().min(MAX_KEYBOARD_SHARE_TEXT_BYTES));
        for ch in text.chars().filter(|ch| !pasted_whitespace(*ch)) {
            cleaned.push(ch);
            if cleaned.len() > MAX_KEYBOARD_SHARE_TEXT_BYTES {
                return Err("键盘分享串超过 384 KiB 上限".into());
            }
        }
        let rest = cleaned
            .strip_prefix(KEYBOARD_SHARE_PREFIX)
            .ok_or("请粘贴有效的键盘分享串（keytao-keyboard:2:...）或 JSON")?;
        let (version_str, encoded) = rest.split_once(':').ok_or("键盘分享串缺少版本号")?;
        let version: u32 = version_str
            .parse()
            .map_err(|_| "键盘分享串版本号无效")?;
        if version > KEYBOARD_SOURCE_VERSION {
            return Err("该键盘配置需要更新版 KeyTao 才能导入".into());
        }
        if version == 0 {
            return Err("键盘分享串版本号无效".into());
        }
        let compressed = URL_SAFE_NO_PAD
            .decode(encoded)
            .map_err(|e| format!("分享串 Base64 解码失败: {e}"))?;
        let mut output = vec![0u8; MAX_KEYBOARD_SOURCE_BYTES + 1];
        let mut decoder = Decompress::new(true);
        let status = decoder
            .decompress(&compressed, &mut output, FlushDecompress::Finish)
            .map_err(|e| format!("分享串解压失败: {e}"))?;
        if decoder.total_out() > MAX_KEYBOARD_SOURCE_BYTES as u64 {
            return Err("键盘配置解压后超过 256 KiB 上限".into());
        }
        if status != Status::StreamEnd || decoder.total_in() != compressed.len() as u64 {
            return Err("键盘分享串数据不完整或已损坏".into());
        }
        output.truncate(decoder.total_out() as usize);
        String::from_utf8(output).map_err(|_| "键盘分享串不是有效的 UTF-8 文本".to_string())?
    };

    let mut value: Value =
        serde_json::from_str(&raw_json).map_err(|e| format!("键盘 JSON 解析失败: {e}"))?;
    drop(raw_json);
    canonical_keyboard_json(&value)?;
    let (version, raw_id_opt) = {
        let object = value
            .as_object_mut()
            .ok_or("键盘配置根节点必须是 JSON 对象")?;
        strip_compile_metadata(object);
        let version = object
            .get("version")
            .and_then(Value::as_u64)
            .unwrap_or(KEYBOARD_SOURCE_VERSION as u64);
        let raw_id_opt = object
            .get("meta")
            .and_then(|m| m.get("id"))
            .and_then(Value::as_str)
            .map(str::to_string);
        (version, raw_id_opt)
    };
    if version > KEYBOARD_SOURCE_VERSION as u64 {
        return Err("该键盘配置版本高于当前支持版本（v2）".into());
    }
    sanitize_json_key_gaps(&mut value);
    let yaml_text = serde_yaml::to_string(&value).map_err(|e| e.to_string())?;
    drop(value);
    let fallback_id = raw_id_opt.as_deref().unwrap_or("my.imported");
    let mut default_rows_cache = None;
    let (stored, clean_raw, mut warnings) = parse_stored_keyboard_inner(
        Cow::Owned(yaml_text),
        fallback_id,
        raw_id_opt.as_deref(),
        false,
        true,
        &mut default_rows_cache,
    )?;
    let clean_raw = clean_raw.expect("keep_clean_raw_value returns Some");
    let raw_id = raw_id_opt.as_deref().unwrap_or(&stored.id);
    if validate_keyboard_id(raw_id).is_err() {
        warnings.push("原键盘 ID 不规范，导入时将自动生成新 ID".into());
    }
    canonical_keyboard_json(&clean_raw)?;
    let meta = DecodedKeyboardMeta {
        id: raw_id.to_string(),
        name: stored.name,
        has_mnemonics: stored.has_mnemonics,
        preview_layout_json: stored.preview_layout_json,
    };
    Ok((clean_raw, meta, warnings))
}

fn sanitize_json_key_gaps(root: &mut Value) {
    fn clean_rows(rows: &mut Value) {
        let Some(row_list) = rows.as_array_mut() else {
            return;
        };
        for row in row_list {
            let Some(keys) = row.as_array_mut() else {
                continue;
            };
            for key in keys {
                let Some(obj) = key.as_object_mut() else {
                    continue;
                };
                for field in ["gapLeft", "gapRight"] {
                    let valid = obj
                        .get(field)
                        .and_then(Value::as_f64)
                        .is_some_and(|v| v.is_finite() && v > 0.0 && v <= 3.0);
                    if !valid {
                        obj.remove(field);
                    }
                }
            }
        }
    }

    fn clean_container(obj: &mut Map<String, Value>) {
        for field in ["rows", "asciiRows", "numberRows", "symbolRows"] {
            if let Some(rows) = obj.get_mut(field) {
                clean_rows(rows);
            }
        }
        for field in ["layers", "pages", "keyboards"] {
            if let Some(layers) = obj.get_mut(field).and_then(Value::as_object_mut) {
                for layer in layers.values_mut() {
                    if let Some(rows) = layer.as_object_mut().and_then(|map| map.get_mut("rows")) {
                        clean_rows(rows);
                    } else {
                        clean_rows(layer);
                    }
                }
            }
        }
    }

    if let Some(obj) = root.as_object_mut() {
        clean_container(obj);
        if let Some(kb) = obj.get_mut("keyboard").and_then(Value::as_object_mut) {
            clean_container(kb);
        }
        if let Some(en) = obj.get_mut("english").and_then(Value::as_object_mut) {
            clean_container(en);
        }
        if let Some(variants) = obj.get_mut("variants").and_then(Value::as_array_mut) {
            for variant in variants {
                if let Some(variant_obj) = variant.as_object_mut() {
                    clean_container(variant_obj);
                }
            }
        }
    }
}

fn suggest_deterministic_remap_id(base_id: &str, existing: &[String]) -> String {
    let cleaned: String = base_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c.to_ascii_lowercase()
            } else {
                '-'
            }
        })
        .collect();
    let slug = cleaned
        .strip_prefix("keytao.")
        .or_else(|| cleaned.strip_prefix("my."))
        .unwrap_or(&cleaned)
        .trim_matches(|c| c == '.' || c == '-');
    let slug = if slug.is_empty() { "custom" } else { slug };
    let build = |suffix: &str| {
        let max_slug = 64usize.saturating_sub("my.".len() + suffix.len());
        let prefix = slug[..slug.len().min(max_slug)].trim_end_matches(['.', '-']);
        let prefix = if prefix.is_empty() { "custom" } else { prefix };
        format!("my.{prefix}{suffix}")
    };
    let candidate = build("");
    if find_taken_id(existing.iter().map(String::as_str), &candidate).is_none() {
        return candidate;
    }
    for index in 2..1000 {
        let next = build(&format!("-{index}"));
        if find_taken_id(existing.iter().map(String::as_str), &next).is_none() {
            return next;
        }
    }
    build("-copy")
}

fn suggest_non_conflicting_id(base_id: &str, existing: &[String]) -> String {
    let cleaned: String = base_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c.to_ascii_lowercase()
            } else {
                '-'
            }
        })
        .collect();
    let slug = cleaned
        .strip_prefix("keytao.")
        .or_else(|| cleaned.strip_prefix("my."))
        .unwrap_or(&cleaned)
        .trim_matches(|c| c == '.' || c == '-');
    let slug = if slug.is_empty() { "custom" } else { slug };
    let build = |suffix: &str| {
        let max_slug = 64usize.saturating_sub("my.".len() + suffix.len());
        let prefix = slug[..slug.len().min(max_slug)].trim_end_matches(['.', '-']);
        let prefix = if prefix.is_empty() { "custom" } else { prefix };
        format!("my.{prefix}{suffix}")
    };
    for _ in 0..1024 {
        let candidate = build(&format!("-{}", crate::random_id_token()));
        if validate_keyboard_id(&candidate).is_ok()
            && find_taken_id(existing.iter().map(String::as_str), &candidate).is_none()
        {
            return candidate;
        }
    }
    build("-copy")
}

pub fn preview_keyboard_import(
    keyboard_path: &Path,
    text: &str,
) -> Result<KeyboardImportPreview, String> {
    let (value, meta, warnings) = decode_keyboard_source(text)?;
    let user_items = load_user_keyboards(keyboard_path);
    let existing = collect_taken_ids(keyboard_path, &user_items);
    let valid_id = validate_keyboard_id(&meta.id).ok();
    let id = valid_id.clone().unwrap_or_else(|| "my.imported".into());
    let built_in_conflict = is_built_in_id(&id);
    let conflict = built_in_conflict
        || find_taken_id(existing.iter().map(String::as_str), &id).is_some()
        || valid_id.is_none();
    let suggested_id = if conflict {
        suggest_non_conflicting_id(&id, &existing)
    } else {
        id.clone()
    };
    let suggested_name = if conflict {
        format!("{}（副本）", meta.name)
    } else {
        meta.name.clone()
    };
    Ok(KeyboardImportPreview {
        id,
        name: meta.name,
        suggested_id,
        suggested_name,
        conflict,
        built_in_conflict,
        has_mnemonics: meta.has_mnemonics,
        warnings,
        preview_layout_json: preview_json_with_layers(&meta.preview_layout_json, &value)?,
    })
}

/// Card JSON plus the number and symbol rows, for previews with a layer switch.
/// Other layers appear by name only: the symbol page needs just their names.
fn preview_json_with_layers(card_json: &str, source: &Value) -> Result<String, String> {
    let layout = resolve_mobile_layout_from_yaml(&source.to_string());
    // Through text: `to_value` would widen every f32 to a long f64.
    let rows_value = |rows: &[Vec<MobileKey>]| -> serde_json::Result<Value> {
        serde_json::from_str(&serde_json::to_string(rows)?)
    };
    let names: Map<String, Value> = layout
        .layers
        .into_keys()
        .map(|name| (name, Value::Array(Vec::new())))
        .collect();
    let build = || -> serde_json::Result<String> {
        let mut preview: Value = serde_json::from_str(card_json)?;
        preview["numberRows"] = rows_value(&layout.number_rows)?;
        preview["symbolRows"] = rows_value(&layout.symbol_rows)?;
        preview["layers"] = Value::Object(names);
        serde_json::to_string(&preview)
    };
    build().map_err(|e| format!("序列化预览布局失败: {e}"))
}

pub fn import_keyboard(
    keyboard_path: &Path,
    text: &str,
    overwrite: bool,
) -> Result<KeyboardImportResult, String> {
    let (mut value, meta, warnings) = decode_keyboard_source(text)?;
    let _guard = lock_store_write(keyboard_path)?;
    let user_items = load_user_keyboards(keyboard_path);
    let mut active = read_active_state_for_items(keyboard_path, &user_items);
    let existing = collect_taken_ids(keyboard_path, &user_items);
    let valid_id = validate_keyboard_id(&meta.id).ok();
    let source_id = valid_id.clone().unwrap_or_else(|| "my.imported".into());
    let built_in_conflict = is_built_in_id(&source_id);
    let taken = find_taken_id(existing.iter().map(String::as_str), &source_id).map(str::to_string);
    let existing_user_kb = user_items
        .iter()
        .find(|k| !k.built_in && k.id == source_id)
        .or_else(|| {
            user_items
                .iter()
                .find(|k| !k.built_in && k.id.eq_ignore_ascii_case(&source_id))
        });

    let (final_id, final_name, disposition) =
        if taken.is_none() && !built_in_conflict && valid_id.is_some() {
            (source_id, meta.name.clone(), "imported".to_string())
        } else if overwrite && !built_in_conflict && valid_id.is_some() {
            if let Some(old_kb) = existing_user_kb {
                (
                    old_kb.id.clone(),
                    meta.name.clone(),
                    "overwritten".to_string(),
                )
            } else {
                let next_id = suggest_non_conflicting_id(&source_id, &existing);
                let next_name = format!("{}（副本）", meta.name);
                (next_id, next_name, "copied".to_string())
            }
        } else {
            let next_id = suggest_non_conflicting_id(&source_id, &existing);
            let next_name = format!("{}（副本）", meta.name);
            (next_id, next_name, "copied".to_string())
        };

    let object = value
        .as_object_mut()
        .ok_or("键盘配置根节点必须是对象")?;
    object.insert(
        "version".into(),
        Value::Number(KEYBOARD_SOURCE_VERSION.into()),
    );
    set_meta_fields(&mut value, Some(&final_id), Some(&final_name));
    sanitize_json_key_gaps(&mut value);
    complete_own_keyboard_value(&mut value)?;
    canonical_keyboard_json(&value)?;
    let owned_kb = (disposition == "overwritten")
        .then(|| user_items.iter().find(|k| !k.built_in && k.id == final_id))
        .flatten();
    let owned_paths = owned_kb.map(|k| k.source_paths.as_slice()).unwrap_or(&[]);
    let target_path = resolve_write_target_path(
        keyboard_path,
        &final_id,
        owned_paths,
        disposition == "overwritten",
    );
    let serialized = serialize_source_for_path(&target_path, &value)?;
    drop(value);
    let target_existed = fs::symlink_metadata(&target_path).is_ok();
    write_atomic(&target_path, serialized.as_bytes())?;

    if disposition == "overwritten" && active.id == final_id {
        if let Ok((stored, _)) = parse_stored_keyboard(&serialized, &final_id, false) {
            let variant_id = if stored.has_variants() {
                let chosen = active
                    .variant
                    .as_deref()
                    .and_then(|v| stored.variant(v))
                    .unwrap_or(&stored.variants[0]);
                active.last_variants.insert(final_id.clone(), chosen.id.clone());
                Some(chosen.id.as_str())
            } else {
                active.last_variants.remove(&final_id);
                None
            };
            let merged_value = stored.merged_value_for_variant(variant_id)?;
            let compiled = compile_merged_keyboard_yaml(
                &final_id,
                variant_id,
                &merged_value,
                &active.last_variants,
            )?;
            write_compiled_or_rollback(
                keyboard_path,
                &compiled,
                (!target_existed).then_some(target_path.as_path()),
            )?;
            if let Ok(resolved_layout) = stored.resolve_layout_for_variant(variant_id) {
                save_last_good_keyboard(keyboard_path, &resolved_layout);
            }
        }
    }
    if let Some(old_kb) = owned_kb {
        remove_other_source_paths(&old_kb.source_paths, &target_path);
    }

    Ok(KeyboardImportResult {
        id: final_id,
        name: final_name,
        disposition,
        warnings,
    })
}

const KNOWN_META_KEYS: &[&str] = &[
    "id",
    "name",
    "variantName",
    "author",
    "description",
    "recommendedSchemas",
];

const KNOWN_SOURCE_TOP_KEYS: &[&str] = &[
    "version",
    "meta",
    "inheritsDefaultLayers",
    "adaptiveHeight",
    "keyRules",
    "numberRow",
    "keyGroups",
    "height",
    "keyboardHeightDp",
    "candidateBarHeight",
    "candidateBarHeightDp",
    "bottomInset",
    "keyboardBottomInsetDp",
    "horizontalGap",
    "horizontalGapDp",
    "verticalGap",
    "verticalGapDp",
    "outerInset",
    "outerInsetDp",
    "maxKeyHeight",
    "maxKeyHeightDp",
    "symbolAutoReturn",
    "hintAlign",
    "bottomHintAlign",
    "phrases",
    "toolbarButtons",
    "floating",
    "rows",
    "asciiRows",
    "numberRows",
    "symbolRows",
    "layers",
    "pages",
    "keyboards",
    "variants",
    "keyboardId",
    "keyboardHash",
    "keyboardVariant",
    "keyboardLastVariants",
    "keyboardName",
    "id",
    "variantId",
    "name",
    "builtIn",
    "author",
    "description",
    "recommendedSchemas",
    "hasMnemonics",
    "clipboardRowHeight",
    "clipboardDeleteHitWidth",
];

fn copy_unknown_keys(target: &mut Map<String, Value>, source: Option<&Map<String, Value>>, known: &[&str]) {
    let Some(source) = source else {
        return;
    };
    for (k, v) in source {
        if !known.contains(&k.as_str()) && !target.contains_key(k) {
            target.insert(k.clone(), v.clone());
        }
    }
}

fn strip_legacy_backspace_long_press_in_json(doc: &mut Value) {
    use crate::mobile_layout::{is_legacy_backspace_clear_all, MobileCommand};

    fn parse_cmd(v: Option<&Value>) -> Option<MobileCommand> {
        v.and_then(|val| serde_json::from_value::<MobileCommand>(val.clone()).ok())
    }

    fn clean_rows(rows: &mut Value) {
        let Some(rows_arr) = rows.as_array_mut() else {
            return;
        };
        for row in rows_arr {
            let Some(keys_arr) = row.as_array_mut() else {
                continue;
            };
            for key in keys_arr {
                let Some(obj) = key.as_object_mut() else {
                    continue;
                };
                let is_bs = parse_cmd(obj.get("action"))
                    .is_some_and(|c| c.command_type == "backspace")
                    || parse_cmd(obj.get("asciiAction"))
                        .is_some_and(|c| c.command_type == "backspace");
                if !is_bs {
                    continue;
                }
                if !parse_cmd(obj.get("swipeUp")).is_some_and(|c| is_legacy_backspace_clear_all(&c)) {
                    continue;
                }
                if parse_cmd(obj.get("longPress")).is_some_and(|c| is_legacy_backspace_clear_all(&c)) {
                    obj.remove("longPress");
                }
                if parse_cmd(obj.get("asciiLongPress"))
                    .is_some_and(|c| is_legacy_backspace_clear_all(&c))
                {
                    obj.remove("asciiLongPress");
                }
            }
        }
    }

    fn clean_container(obj: &mut Map<String, Value>) {
        for field in [
            "rows",
            "asciiRows",
            "ascii_rows",
            "numberRows",
            "number_rows",
            "symbolRows",
            "symbol_rows",
        ] {
            if let Some(rows) = obj.get_mut(field) {
                clean_rows(rows);
            }
        }
        for field in ["layers", "pages", "keyboards"] {
            if let Some(layers) = obj.get_mut(field).and_then(Value::as_object_mut) {
                for layer in layers.values_mut() {
                    if let Some(rows) = layer.as_object_mut().and_then(|map| map.get_mut("rows")) {
                        clean_rows(rows);
                    } else {
                        clean_rows(layer);
                    }
                }
            }
        }
    }

    let Some(obj) = doc.as_object_mut() else {
        return;
    };
    clean_container(obj);
    if let Some(kb) = obj.get_mut("keyboard") {
        strip_legacy_backspace_long_press_in_json(kb);
    }
    if let Some(en) = obj.get_mut("english") {
        strip_legacy_backspace_long_press_in_json(en);
    }
    if let Some(variants) = obj.get_mut("variants").and_then(Value::as_array_mut) {
        for entry in variants {
            let entry_marked = entry.as_object().is_some_and(map_has_key_rules);
            if !entry_marked {
                strip_legacy_backspace_long_press_in_json(entry);
            }
        }
    }
}

fn sizes(layout: &MobileLayout) -> [f32; 5] {
    [
        layout.height,
        layout.vertical_gap,
        layout.max_key_height,
        layout.bottom_inset,
        layout.candidate_bar_height,
    ]
}

fn layout_to_source_value(
    layout: &MobileLayout,
    variant_name: Option<&str>,
    variants: Option<&Value>,
    existing_source: Option<&Value>,
) -> Result<Value, String> {
    let default_layout = resolve_mobile_layout_from_yaml_with_built_in("", false);
    let can_inherit_defaults = !layout.number_rows.is_empty()
        && !layout.symbol_rows.is_empty()
        && default_layout
            .layers
            .keys()
            .all(|k| layout.layers.contains_key(k));

    fn ser(v: &impl Serialize) -> Result<Value, String> {
        serde_json::to_value(v).map_err(|e| format!("序列化键盘配置失败: {e}"))
    }

    let mut object = Map::new();
    object.insert(
        "version".into(),
        Value::Number(KEYBOARD_SOURCE_VERSION.into()),
    );
    object.insert(
        "keyRules".into(),
        Value::String(crate::mobile_layout::KEY_RULES_VERSION.into()),
    );
    object.insert(
        "inheritsDefaultLayers".into(),
        Value::Bool(can_inherit_defaults),
    );

    if layout.adaptive_height {
        object.insert("adaptiveHeight".into(), Value::Bool(true));
    } else if existing_source.and_then(|s| s.get("adaptiveHeight")) == Some(&Value::Bool(false)) {
        object.insert("adaptiveHeight".into(), Value::Bool(false));
    }

    object.insert("numberRow".into(), ser(&layout.number_row)?);
    if !layout.key_groups.is_empty() {
        object.insert("keyGroups".into(), ser(&layout.key_groups)?);
    }
    object.insert("height".into(), ser(&layout.height)?);
    object.insert(
        "candidateBarHeight".into(),
        ser(&layout.candidate_bar_height)?,
    );
    object.insert("bottomInset".into(), ser(&layout.bottom_inset)?);
    object.insert("horizontalGap".into(), ser(&layout.horizontal_gap)?);
    object.insert("verticalGap".into(), ser(&layout.vertical_gap)?);
    object.insert("outerInset".into(), ser(&layout.outer_inset)?);
    object.insert("maxKeyHeight".into(), ser(&layout.max_key_height)?);
    object.insert("symbolAutoReturn".into(), ser(&layout.symbol_auto_return)?);
    if let Some(align) = &layout.hint_align {
        object.insert("hintAlign".into(), Value::String(align.clone()));
    }
    if let Some(align) = &layout.bottom_hint_align {
        object.insert("bottomHintAlign".into(), Value::String(align.clone()));
    }
    object.insert("phrases".into(), ser(&layout.phrases)?);
    if !layout.toolbar_buttons.is_empty()
        && (!can_inherit_defaults || layout.toolbar_buttons != default_layout.toolbar_buttons)
    {
        object.insert("toolbarButtons".into(), ser(&layout.toolbar_buttons)?);
    }
    object.insert("floating".into(), ser(&layout.floating)?);
    object.insert("rows".into(), ser(&layout.rows)?);
    if !layout.ascii_rows.is_empty() {
        object.insert("asciiRows".into(), ser(&layout.ascii_rows)?);
    }
    object.insert("numberRows".into(), ser(&layout.number_rows)?);
    object.insert("symbolRows".into(), ser(&layout.symbol_rows)?);
    if !layout.layers.is_empty() {
        let mut layers_obj = Map::new();
        for (k, v) in &layout.layers {
            if !can_inherit_defaults || default_layout.layers.get(k) != Some(v) {
                layers_obj.insert(k.clone(), ser(v)?);
            }
        }
        if !layers_obj.is_empty() {
            object.insert("layers".into(), Value::Object(layers_obj));
        }
    }
    drop(default_layout);

    let mut meta = Map::new();
    copy_unknown_keys(
        &mut meta,
        existing_source
            .and_then(|s| s.get("meta"))
            .and_then(Value::as_object),
        KNOWN_META_KEYS,
    );
    meta.insert("id".into(), Value::String(layout.id.clone()));
    meta.insert("name".into(), Value::String(layout.name.clone()));
    if let Some(vname) = variant_name.and_then(|s| validate_variant_name(Some(s))) {
        meta.insert("variantName".into(), Value::String(vname));
    }
    if let Some(author) = layout
        .author
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        meta.insert("author".into(), Value::String(author.to_string()));
    }
    if let Some(description) = layout
        .description
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        meta.insert("description".into(), Value::String(description.to_string()));
    }
    if !layout.recommended_schemas.is_empty() {
        meta.insert(
            "recommendedSchemas".into(),
            Value::Array(
                layout
                    .recommended_schemas
                    .iter()
                    .map(|s| Value::String(s.clone()))
                    .collect(),
            ),
        );
    }
    object.insert("meta".into(), Value::Object(meta));
    copy_unknown_keys(
        &mut object,
        existing_source.and_then(Value::as_object),
        KNOWN_SOURCE_TOP_KEYS,
    );

    let mut value = Value::Object(object);

    if let Some(variants) = variants.filter(|v| v.as_array().is_some_and(|a| !a.is_empty())) {
        if let Some(obj) = value.as_object_mut() {
            obj.insert("variants".into(), variants.clone());
        }
    }

    let canonical = canonical_keyboard_json(&value)?;
    if canonical.len() > MAX_KEYBOARD_SOURCE_BYTES {
        return Err("键盘配置超过 256 KiB 上限".into());
    }
    Ok(value)
}

fn collect_variant_used_groups_and_layers<'a>(
    layout: &'a MobileLayout,
    variant_obj: Option<&Map<String, Value>>,
) -> (BTreeSet<&'a str>, BTreeSet<&'a str>) {
    fn scan_cmd<'a>(
        cmd: Option<&'a crate::mobile_layout::MobileCommand>,
        pending_layers: &mut Vec<&'a str>,
    ) {
        if let Some(c) = cmd {
            if c.command_type == "keyboardMode" {
                if let Some(v) = c.value.as_deref() {
                    pending_layers.push(v);
                }
            }
        }
    }

    fn scan_key<'a>(
        key: &'a crate::mobile_layout::MobileKey,
        used_groups: &mut BTreeSet<&'a str>,
        pending_layers: &mut Vec<&'a str>,
    ) {
        if let Some(g) = key.group.as_deref() {
            used_groups.insert(g);
        }
        if let Some(g) = key.mnemonic.as_deref().and_then(|m| m.group.as_deref()) {
            used_groups.insert(g);
        }
        for cmd in [
            key.action.as_deref(),
            key.ascii_action.as_deref(),
            key.swipe_up.as_deref(),
            key.swipe_down.as_deref(),
            key.swipe_left.as_deref(),
            key.swipe_right.as_deref(),
            key.long_press.as_deref(),
            key.ascii_long_press.as_deref(),
        ] {
            scan_cmd(cmd, pending_layers);
        }
        for item in &key.stack {
            scan_cmd(item.action.as_ref(), pending_layers);
            scan_cmd(item.ascii_action.as_ref(), pending_layers);
        }
        for item in key.alternates.iter().chain(&key.ascii_alternates) {
            scan_cmd(item.action.as_ref(), pending_layers);
        }
    }

    let mut used_groups = BTreeSet::new();
    let mut used_layers = BTreeSet::new();
    let mut pending_layers = Vec::new();

    for key in layout
        .rows
        .iter()
        .chain(&layout.ascii_rows)
        .chain(&layout.number_rows)
        .chain(&layout.symbol_rows)
        .flatten()
    {
        scan_key(key, &mut used_groups, &mut pending_layers);
    }
    for btn in &layout.toolbar_buttons {
        scan_cmd(btn.action.as_ref(), &mut pending_layers);
        scan_cmd(btn.long_press.as_ref(), &mut pending_layers);
    }
    if let Some(own_layers) = variant_obj
        .and_then(|o| o.get("layers"))
        .and_then(Value::as_object)
    {
        for (lname, lval) in own_layers {
            if !lval.is_null() {
                if let Some((k, _)) = layout.layers.get_key_value(lname.as_str()) {
                    pending_layers.push(k.as_str());
                }
            }
        }
    }

    while let Some(layer_name) = pending_layers.pop() {
        if let Some((k, rows)) = layout.layers.get_key_value(layer_name) {
            if used_layers.insert(k.as_str()) {
                for key in rows.iter().flatten() {
                    scan_key(key, &mut used_groups, &mut pending_layers);
                }
            }
        }
    }

    (used_groups, used_layers)
}

fn rebase_variants_on_main_save(
    src: &StoredKeyboard,
    src_raw_value: &Value,
    new_main_layout: &MobileLayout,
) -> Result<Option<Value>, String> {
    let Some(mut variants_val) = src_raw_value.get("variants").cloned() else {
        return Ok(None);
    };
    let old_main_layout = src.resolve_layout_for_variant(Some(MAIN_VARIANT_ID))?;
    let removed_groups: Vec<String> = old_main_layout
        .key_groups
        .keys()
        .filter(|k| !new_main_layout.key_groups.contains_key(*k))
        .cloned()
        .collect();
    let removed_layers: Vec<String> = old_main_layout
        .layers
        .keys()
        .filter(|k| !new_main_layout.layers.contains_key(*k))
        .cloned()
        .collect();
    if removed_groups.is_empty() && removed_layers.is_empty() {
        return Ok(Some(variants_val));
    }
    let Some(arr) = variants_val.as_array_mut() else {
        return Ok(Some(variants_val));
    };
    for entry in arr.iter_mut() {
        let Some(entry_obj) = entry.as_object_mut() else {
            continue;
        };
        let Some(vid) = entry_obj.get("id").and_then(Value::as_str).map(str::to_string) else {
            continue;
        };
        if src.variant(&vid).is_none() {
            continue;
        }
        let old_variant_layout = src.resolve_layout_for_variant(Some(&vid))?;
        let (used_groups, used_layers) =
            collect_variant_used_groups_and_layers(&old_variant_layout, Some(entry_obj));

        for g in &removed_groups {
            if !used_groups.contains(g.as_str()) {
                continue;
            }
            let already_declared = entry_obj
                .get("keyGroups")
                .and_then(Value::as_object)
                .is_some_and(|m| m.contains_key(g));
            if !already_declared {
                if let Some(group_def) = old_main_layout.key_groups.get(g) {
                    let groups_val = entry_obj
                        .entry("keyGroups")
                        .or_insert_with(|| Value::Object(Map::new()));
                    if !groups_val.is_object() {
                        *groups_val = Value::Object(Map::new());
                    }
                    groups_val.as_object_mut().unwrap().insert(
                        g.clone(),
                        serde_json::to_value(group_def).map_err(|e| e.to_string())?,
                    );
                }
            }
        }

        for l in &removed_layers {
            if !used_layers.contains(l.as_str()) {
                continue;
            }
            let already_declared = entry_obj
                .get("layers")
                .and_then(Value::as_object)
                .is_some_and(|m| m.contains_key(l));
            if !already_declared {
                if let Some(layer_rows) = old_main_layout.layers.get(l) {
                    let layers_val = entry_obj
                        .entry("layers")
                        .or_insert_with(|| Value::Object(Map::new()));
                    if !layers_val.is_object() {
                        *layers_val = Value::Object(Map::new());
                    }
                    layers_val.as_object_mut().unwrap().insert(
                        l.clone(),
                        serde_json::to_value(layer_rows).map_err(|e| e.to_string())?,
                    );
                }
            }
        }
    }
    Ok(Some(variants_val))
}

fn diff_variant_against_main(
    main_merged_value: &Value,
    main_layout: &MobileLayout,
    edited_layout: &MobileLayout,
    variant_id: &str,
    variant_name: &str,
    existing_variant: Option<&Map<String, Value>>,
) -> Result<Value, String> {
    fn ser(v: &impl Serialize) -> Result<Value, String> {
        serde_json::to_value(v).map_err(|e| format!("序列化键盘配置失败: {e}"))
    }

    let mut variant = Map::new();
    variant.insert("id".into(), Value::String(variant_id.to_string()));
    variant.insert("name".into(), Value::String(variant_name.to_string()));

    let adaptive_height = Value::Bool(edited_layout.adaptive_height);
    if edited_layout.adaptive_height != main_layout.adaptive_height
        || existing_variant.and_then(|v| v.get("adaptiveHeight")) == Some(&adaptive_height)
    {
        variant.insert("adaptiveHeight".into(), adaptive_height);
    }

    if edited_layout.recommended_schemas != main_layout.recommended_schemas {
        variant.insert(
            "recommendedSchemas".into(),
            Value::Array(
                edited_layout
                    .recommended_schemas
                    .iter()
                    .map(|s| Value::String(s.clone()))
                    .collect(),
            ),
        );
    }

    // keyGroups: merged by key; store differing entries and null tombstones for deletions.
    let mut diff_groups = Map::new();
    for (k, v) in &edited_layout.key_groups {
        if main_layout.key_groups.get(k) != Some(v) {
            diff_groups.insert(k.clone(), ser(v)?);
        }
    }
    for k in main_layout.key_groups.keys() {
        if !edited_layout.key_groups.contains_key(k) {
            diff_groups.insert(k.clone(), Value::Null);
        }
    }
    if !diff_groups.is_empty() {
        variant.insert("keyGroups".into(), Value::Object(diff_groups));
    }

    // layers: merged by key; store differing entries and null tombstones for deletions.
    let mut diff_layers = Map::new();
    for (k, v) in &edited_layout.layers {
        if main_layout.layers.get(k) != Some(v) {
            diff_layers.insert(k.clone(), ser(v)?);
        }
    }
    for k in main_layout.layers.keys() {
        if !edited_layout.layers.contains_key(k) {
            diff_layers.insert(k.clone(), Value::Null);
        }
    }
    if !diff_layers.is_empty() {
        variant.insert("layers".into(), Value::Object(diff_layers));
    }

    if edited_layout.number_row != main_layout.number_row {
        variant.insert("numberRow".into(), ser(&edited_layout.number_row)?);
    }
    if edited_layout.height != main_layout.height {
        variant.insert("height".into(), ser(&edited_layout.height)?);
    }
    if edited_layout.candidate_bar_height != main_layout.candidate_bar_height {
        variant.insert(
            "candidateBarHeight".into(),
            ser(&edited_layout.candidate_bar_height)?,
        );
    }
    if edited_layout.bottom_inset != main_layout.bottom_inset {
        variant.insert("bottomInset".into(), ser(&edited_layout.bottom_inset)?);
    }
    if edited_layout.horizontal_gap != main_layout.horizontal_gap {
        variant.insert(
            "horizontalGap".into(),
            ser(&edited_layout.horizontal_gap)?,
        );
    }
    if edited_layout.vertical_gap != main_layout.vertical_gap {
        variant.insert("verticalGap".into(), ser(&edited_layout.vertical_gap)?);
    }
    if edited_layout.outer_inset != main_layout.outer_inset {
        variant.insert("outerInset".into(), ser(&edited_layout.outer_inset)?);
    }
    if edited_layout.max_key_height != main_layout.max_key_height {
        variant.insert("maxKeyHeight".into(), ser(&edited_layout.max_key_height)?);
    }
    if edited_layout.symbol_auto_return != main_layout.symbol_auto_return {
        variant.insert(
            "symbolAutoReturn".into(),
            ser(&edited_layout.symbol_auto_return)?,
        );
    }
    if edited_layout.floating != main_layout.floating {
        variant.insert("floating".into(), ser(&edited_layout.floating)?);
    }
    if edited_layout.rows != main_layout.rows {
        variant.insert("rows".into(), ser(&edited_layout.rows)?);
    }
    if edited_layout.number_rows != main_layout.number_rows {
        variant.insert("numberRows".into(), ser(&edited_layout.number_rows)?);
    }
    if edited_layout.symbol_rows != main_layout.symbol_rows {
        variant.insert("symbolRows".into(), ser(&edited_layout.symbol_rows)?);
    }

    if edited_layout.hint_align != main_layout.hint_align {
        let val = edited_layout.hint_align.as_deref().unwrap_or("");
        variant.insert("hintAlign".into(), Value::String(val.to_string()));
    }
    if edited_layout.bottom_hint_align != main_layout.bottom_hint_align {
        let val = edited_layout.bottom_hint_align.as_deref().unwrap_or("");
        variant.insert("bottomHintAlign".into(), Value::String(val.to_string()));
    }

    if edited_layout.phrases != main_layout.phrases {
        variant.insert("phrases".into(), ser(&edited_layout.phrases)?);
    }
    if edited_layout.toolbar_buttons != main_layout.toolbar_buttons {
        variant.insert(
            "toolbarButtons".into(),
            ser(&edited_layout.toolbar_buttons)?,
        );
    }

    // Only write asciiRows if omitting it does not already resolve to the same English rows.
    if !edited_layout.ascii_rows.is_empty() {
        let (_, resolved_partial) = merge_variant_value(main_merged_value, &variant)?;
        let resolved_without = resolve_ascii_rows_from_partial(resolved_partial);
        if resolved_without != edited_layout.ascii_rows {
            variant.insert("asciiRows".into(), ser(&edited_layout.ascii_rows)?);
        }
    }

    copy_unknown_keys(&mut variant, existing_variant, KNOWN_SOURCE_TOP_KEYS);
    Ok(Value::Object(variant))
}

pub fn get_keyboard_document(
    keyboard_path: &Path,
    id: &str,
) -> Result<KeyboardDocument, String> {
    let (base_id, requested_variant) = migrate_keyboard_ref(id);
    let (target, active) = if let Some((builtin_id, yaml)) = find_builtin_yaml(&base_id) {
        let mut default_rows_cache = None;
        let (target, _, _) = parse_stored_keyboard_inner(
            Cow::Borrowed(yaml),
            builtin_id,
            None,
            true,
            false,
            &mut default_rows_cache,
        )?;
        let active = match try_read_active_state_without_folder(keyboard_path) {
            Some(active) => active,
            None => {
                let user_items =
                    load_user_keyboards_with_cache(keyboard_path, &mut default_rows_cache);
                read_active_state_for_items(keyboard_path, &user_items)
            }
        };
        (target, active)
    } else {
        let user_items = load_user_keyboards(keyboard_path);
        let active = read_active_state_for_items(keyboard_path, &user_items);
        let target = user_items
            .into_iter()
            .find(|item| item.id == base_id)
            .ok_or_else(|| format!("未找到键盘方案：{id}"))?;
        (target, active)
    };
    if let Some(req_var) = requested_variant.as_deref() {
        if target.id == active.id
            && active.variant.as_deref() == Some(req_var)
            && target.variant(req_var).is_none()
        {
            let resolved = resolve_active_keyboard(keyboard_path);
            let layout_json = mobile_layout_json(&resolved.layout)
                .map_err(|e| format!("序列化键盘文档失败: {e}"))?;
            return Ok(KeyboardDocument {
                id: format!("{}#{req_var}", target.id),
                name: resolved.layout.name,
                description: resolved.layout.description,
                built_in: target.built_in,
                current: true,
                has_mnemonics: resolved.layout.has_mnemonics,
                recommended_schemas: resolved.layout.recommended_schemas,
                layout_json,
            });
        }
    }
    let last_for_target = active.preferred_variant_for(&target.id);
    let chosen_variant = target.resolve_variant(requested_variant.as_deref(), last_for_target)?;
    let (doc_id, variant_id, current) = match chosen_variant {
        Some(v) => {
            let active_variant_id = if target.id == active.id {
                match active.variant.as_deref() {
                    Some(av) => target.variant(av).map(|_| av).unwrap_or(""),
                    None => MAIN_VARIANT_ID,
                }
            } else {
                ""
            };
            (
                format!("{}#{}", target.id, v.id),
                Some(v.id.as_str()),
                target.id == active.id && v.id == active_variant_id,
            )
        }
        None => (target.id.clone(), None, target.id == active.id),
    };
    let layout = target.resolve_layout_for_variant(variant_id)?;
    let layout_json =
        mobile_layout_json(&layout).map_err(|e| format!("序列化键盘文档失败: {e}"))?;
    Ok(KeyboardDocument {
        id: doc_id,
        name: layout.name,
        description: layout.description,
        built_in: target.built_in,
        current,
        has_mnemonics: layout.has_mnemonics,
        recommended_schemas: layout.recommended_schemas,
        layout_json,
    })
}

pub fn save_keyboard_document(
    keyboard_path: &Path,
    id: &str,
    layout_json: &str,
    apply: bool,
) -> Result<KeyboardSummary, String> {
    if layout_json.len() > MAX_KEYBOARD_SHARE_TEXT_BYTES {
        return Err("键盘配置超过大小上限".into());
    }
    let mut raw_layout_value: Value =
        serde_json::from_str(layout_json).map_err(|e| format!("解析键盘配置失败: {e}"))?;
    {
        let obj = raw_layout_value
            .as_object()
            .ok_or("键盘配置根节点必须是对象")?;
        validate_keyboard_object(obj, "", false)?;
    }
    strip_source_non_merged_fields_in_place(&mut raw_layout_value);
    {
        let partial = parse_mobile_layout_value_strict(&raw_layout_value)?;
        if !partial.has_valid_rows() {
            return Err("键盘配置缺少有效的按键行（rows）".into());
        }
    }
    let mut layout: MobileLayout =
        serde_json::from_value(raw_layout_value).map_err(|e| format!("解析键盘配置失败: {e}"))?;
    if layout.rows.is_empty() || layout.rows.iter().any(Vec::is_empty) {
        return Err("键盘至少需要包含一行有效按键，且不能包含空行".into());
    }
    let trimmed_name = layout.name.trim().to_string();
    if trimmed_name.is_empty() {
        return Err("键盘名称不能为空".into());
    }
    layout.name = trimmed_name;

    let guard = lock_store_write(keyboard_path)?;
    let mut default_rows_cache = None;
    let user_items = load_user_keyboards_with_cache(keyboard_path, &mut default_rows_cache);
    let mut active = read_active_state_for_items(keyboard_path, &user_items);
    let (base_id, requested_variant) = migrate_keyboard_ref(id);
    let existing = collect_taken_ids(keyboard_path, &user_items);
    let builtin_source = find_builtin_yaml(&base_id).and_then(|(bid, yaml)| {
        parse_stored_keyboard_inner(
            Cow::Borrowed(yaml),
            bid,
            None,
            true,
            false,
            &mut default_rows_cache,
        )
        .ok()
        .map(|(kb, _, _)| kb)
    });
    let source = builtin_source
        .as_ref()
        .or_else(|| user_items.iter().find(|k| k.id == base_id));

    let (final_id, forked) = if is_built_in_id(&base_id)
        || validate_keyboard_id(&base_id).is_err()
        || (source.is_none()
            && find_taken_id(existing.iter().map(String::as_str), &base_id).is_some())
    {
        (suggest_non_conflicting_id(&base_id, &existing), true)
    } else {
        (validate_keyboard_id(&base_id)?, false)
    };
    if forked {
        if let Some(built_in_source) = source {
            if layout.name == built_in_source.name {
                layout.name = format!("{}（自定义）", layout.name);
            }
        }
    }
    layout.id = final_id.clone();
    layout.built_in = false;
    layout.key_rules = Some(crate::mobile_layout::KEY_RULES_VERSION.into());
    let mut layout = crate::mobile_layout::sanitize_fields(layout);

    let resolved_target_variant: Option<String> = if let Some(src) = source {
        if src.has_variants() {
            let last_for_src = active.preferred_variant_for(&src.id);
            let chosen = src.resolve_variant(requested_variant.as_deref(), last_for_src)?;
            chosen.map(|v| v.id.clone())
        } else {
            if let Some(v) = requested_variant.as_deref() {
                if v != MAIN_VARIANT_ID {
                    return Err(format!("未找到键盘变体：{id}"));
                }
            }
            None
        }
    } else {
        if let Some(v) = requested_variant.as_deref() {
            if v != MAIN_VARIANT_ID {
                return Err(format!("未找到键盘变体：{id}"));
            }
        }
        None
    };

    // The height follows the screen until the user sets a size.
    if let Some(src) = source {
        layout.adaptive_height &= src
            .resolve_layout_for_variant(resolved_target_variant.as_deref())
            .is_ok_and(|before| sizes(&before) == sizes(&layout));
    }

    let source_value = match (source, resolved_target_variant.as_deref()) {
        // Saving a non-main variant: keep main keyboard and other variants intact,
        // storing only differences to main inside the edited variant.
        (Some(src), Some(target_var_id)) if target_var_id != MAIN_VARIANT_ID => {
            let target_variant = src
                .variant(target_var_id)
                .ok_or_else(|| format!("未找到键盘变体：{id}"))?;
            let mut doc = portable_keyboard_value(&src.raw_yaml)?;
            let had_key_rules = doc
                .get("keyRules")
                .and_then(Value::as_str)
                .is_some_and(|s| !s.trim().is_empty());
            if !had_key_rules {
                strip_legacy_backspace_long_press_in_json(&mut doc);
            }
            {
                let obj = doc.as_object_mut().ok_or("键盘配置根节点必须是对象")?;
                obj.insert(
                    "keyRules".into(),
                    Value::String(crate::mobile_layout::KEY_RULES_VERSION.into()),
                );
                if src.built_in {
                    // Built-in keyboards follow the screen without saying so.
                    obj.insert("adaptiveHeight".into(), Value::Bool(true));
                }
                let meta = obj
                    .entry("meta")
                    .or_insert_with(|| Value::Object(Map::new()));
                if let Some(meta_obj) = meta.as_object_mut() {
                    meta_obj.insert("id".into(), Value::String(final_id.clone()));
                    meta_obj.insert("name".into(), Value::String(layout.name.clone()));
                    if let Some(desc) = layout
                        .description
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        meta_obj.insert("description".into(), Value::String(desc.to_string()));
                    } else {
                        meta_obj.remove("description");
                    }
                    if let Some(author) = layout
                        .author
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        meta_obj.insert("author".into(), Value::String(author.to_string()));
                    } else {
                        meta_obj.remove("author");
                    }
                }
            }
            let main_merged = strip_source_non_merged_fields(&doc);
            let main_partial = parse_mobile_layout_value_strict(&main_merged)?;
            let mut main_resolved = resolve_mobile_layout_from_partial(main_partial, false);
            main_resolved.id = final_id.clone();

            let existing_variant = doc
                .get("variants")
                .and_then(Value::as_array)
                .and_then(|arr| {
                    arr.iter()
                        .find(|entry| entry.get("id").and_then(Value::as_str) == Some(target_var_id))
                })
                .and_then(Value::as_object)
                .cloned();

            let new_variant_entry = diff_variant_against_main(
                &main_merged,
                &main_resolved,
                &layout,
                target_var_id,
                &target_variant.name,
                existing_variant.as_ref(),
            )?;

            let variants_arr = doc
                .get_mut("variants")
                .and_then(Value::as_array_mut)
                .ok_or_else(|| format!("未找到键盘变体：{id}"))?;
            let slot = variants_arr
                .iter_mut()
                .find(|entry| entry.get("id").and_then(Value::as_str) == Some(target_var_id))
                .ok_or_else(|| format!("未找到键盘变体：{id}"))?;
            *slot = new_variant_entry;
            complete_own_keyboard_value(&mut doc)?;
            canonical_keyboard_json(&doc)?;
            doc
        }
        // Saving the main keyboard of an existing (or forked) multi-variant keyboard:
        // copy removed groups/layers still used by a variant into that variant, and
        // preserve meta.variantName, adaptiveHeight, and unknown fields.
        (Some(src), Some(MAIN_VARIANT_ID)) => {
            let src_raw_value = src.parse_clean_raw_value()?;
            let main_variant_name = src_raw_value
                .pointer("/meta/variantName")
                .and_then(Value::as_str)
                .or_else(|| src.variants.first().map(|v| v.name.as_str()));
            let mut rebased_variants = rebase_variants_on_main_save(src, &src_raw_value, &layout)?;
            let had_key_rules = src_raw_value
                .get("keyRules")
                .and_then(Value::as_str)
                .is_some_and(|s| !s.trim().is_empty());
            if !had_key_rules {
                if let Some(variants) = rebased_variants.as_mut() {
                    if let Some(arr) = variants.as_array_mut() {
                        for entry in arr {
                            strip_legacy_backspace_long_press_in_json(entry);
                        }
                    }
                }
            }
            let existing_src = (!forked).then_some(&src_raw_value);
            layout_to_source_value(
                &layout,
                main_variant_name,
                rebased_variants.as_ref(),
                existing_src,
            )?
        }
        // Saving a keyboard without variants (existing, forked, or brand new).
        _ => {
            let existing_src_val = if !forked {
                match source {
                    Some(s) => Some(s.parse_clean_raw_value()?),
                    None => None,
                }
            } else {
                None
            };
            layout_to_source_value(&layout, None, None, existing_src_val.as_ref())?
        }
    };
    drop(layout);

    let owned_paths = if !forked {
        source.map(|s| s.source_paths.as_slice()).unwrap_or(&[])
    } else {
        &[]
    };
    let target_path = resolve_write_target_path(
        keyboard_path,
        &final_id,
        owned_paths,
        !forked && source.is_some_and(|s| s.remapped_from.is_none()),
    );
    let serialized = serialize_source_for_path(&target_path, &source_value)?;
    drop(source_value);
    let (stored, _) = parse_stored_keyboard(&serialized, &final_id, false)?;

    let was_active = active.id == final_id;
    let should_apply = apply || was_active;
    let mut compiled_to_write = None;
    let mut next_active_variant = None;
    if should_apply {
        active.remember_active_variant();
        let compile_variant_id = if stored.has_variants() {
            let chosen_id = if apply {
                resolved_target_variant
                    .as_deref()
                    .or_else(|| active.last_variants.get(&final_id).map(String::as_str))
                    .unwrap_or(MAIN_VARIANT_ID)
            } else {
                active.variant.as_deref().unwrap_or(MAIN_VARIANT_ID)
            };
            let chosen = stored.variant(chosen_id).unwrap_or(&stored.variants[0]);
            active
                .last_variants
                .insert(final_id.clone(), chosen.id.clone());
            Some(chosen.id.clone())
        } else {
            None
        };
        let merged_value = stored.merged_value_for_variant(compile_variant_id.as_deref())?;
        compiled_to_write = Some(compile_merged_keyboard_yaml(
            &final_id,
            compile_variant_id.as_deref(),
            &merged_value,
            &active.last_variants,
        )?);
        next_active_variant = compile_variant_id;
    }
    write_source_and_optional_compiled(
        keyboard_path,
        &target_path,
        &serialized,
        compiled_to_write.as_deref(),
        false,
        owned_paths,
        !forked && source.is_some(),
    )?;
    if should_apply {
        if let Ok(resolved_layout) = stored.resolve_layout_for_variant(next_active_variant.as_deref()) {
            save_last_good_keyboard(keyboard_path, &resolved_layout);
        }
        active.id = final_id;
        active.variant = next_active_variant;
    }
    drop(guard);

    to_summary(&stored, &active, None)
}

fn load_variant_edit_source(
    keyboard_path: &Path,
    base_id: &str,
    user_items: &[StoredKeyboard],
    default_rows_cache: &mut Option<Vec<Vec<MobileKey>>>,
) -> Result<(StoredKeyboard, String, bool), String> {
    let builtin_source = find_builtin_yaml(base_id).and_then(|(bid, yaml)| {
        parse_stored_keyboard_inner(
            Cow::Borrowed(yaml),
            bid,
            None,
            true,
            false,
            default_rows_cache,
        )
        .ok()
        .map(|(kb, _, _)| kb)
    });
    let source = builtin_source
        .or_else(|| user_items.iter().find(|k| k.id == base_id).cloned())
        .ok_or_else(|| format!("未找到键盘方案：{base_id}"))?;
    let existing = collect_taken_ids(keyboard_path, user_items);
    let (final_id, forked) = if source.built_in
        || is_built_in_id(base_id)
        || validate_keyboard_id(base_id).is_err()
    {
        (suggest_non_conflicting_id(base_id, &existing), true)
    } else {
        (validate_keyboard_id(base_id)?, false)
    };
    Ok((source, final_id, forked))
}

fn prepare_editable_variant_doc(
    source: &StoredKeyboard,
    final_id: &str,
    forked: bool,
) -> Result<Value, String> {
    let mut doc = portable_keyboard_value(&source.raw_yaml)?;
    if forked {
        let forked_name = source
            .built_in
            .then(|| format!("{}（自定义）", source.name));
        set_meta_fields(&mut doc, Some(final_id), forked_name.as_deref());
    } else if source.remapped_from.is_some() {
        set_meta_fields(&mut doc, Some(final_id), None);
    }
    Ok(doc)
}

enum VariantCommitMode<'a> {
    Add { new_vid: &'a str, apply: bool },
    Rename { target_vid: &'a str },
    Delete { target_vid: &'a str },
}

#[allow(clippy::too_many_arguments)]
fn commit_variant_edit(
    keyboard_path: &Path,
    source: &StoredKeyboard,
    final_id: String,
    forked: bool,
    doc: Value,
    mut active: ActiveKeyboardState,
    guard: StoreLock,
    mode: VariantCommitMode<'_>,
) -> Result<KeyboardVariantEditResult, String> {
    canonical_keyboard_json(&doc)?;

    let owned_paths = if !forked {
        source.source_paths.as_slice()
    } else {
        &[]
    };
    let target_path = resolve_write_target_path(
        keyboard_path,
        &final_id,
        owned_paths,
        !forked && source.remapped_from.is_none(),
    );
    let serialized = serialize_source_for_path(&target_path, &doc)?;
    drop(doc);
    let (stored, _) = parse_stored_keyboard(&serialized, &final_id, false)?;

    let was_source_active = active.id == source.id;
    let mut compiled_to_write = None;
    let mut next_active_id = None;
    let mut next_active_variant = None;
    let compiled_first = matches!(mode, VariantCommitMode::Delete { .. }) && !forked;

    match mode {
        VariantCommitMode::Add { new_vid, apply } => {
            if apply || (was_source_active && forked) {
                active.remember_active_variant();
                let chosen_id = if apply {
                    new_vid
                } else {
                    active
                        .variant
                        .as_deref()
                        .filter(|v| stored.variant(v).is_some())
                        .unwrap_or(MAIN_VARIANT_ID)
                };
                let chosen = stored.variant(chosen_id).unwrap_or(&stored.variants[0]);
                active
                    .last_variants
                    .insert(final_id.clone(), chosen.id.clone());
                let merged_value = stored.merged_value_for_variant(Some(&chosen.id))?;
                compiled_to_write = Some(compile_merged_keyboard_yaml(
                    &final_id,
                    Some(&chosen.id),
                    &merged_value,
                    &active.last_variants,
                )?);
                next_active_id = Some(final_id.clone());
                next_active_variant = Some(chosen.id.clone());
            }
        }
        VariantCommitMode::Rename { .. } => {
            if was_source_active && forked {
                active.remember_active_variant();
                let chosen_id = active
                    .variant
                    .as_deref()
                    .filter(|v| stored.variant(v).is_some())
                    .unwrap_or(MAIN_VARIANT_ID);
                let chosen = stored.variant(chosen_id).unwrap_or(&stored.variants[0]);
                active
                    .last_variants
                    .insert(final_id.clone(), chosen.id.clone());
                let merged_value = stored.merged_value_for_variant(Some(&chosen.id))?;
                compiled_to_write = Some(compile_merged_keyboard_yaml(
                    &final_id,
                    Some(&chosen.id),
                    &merged_value,
                    &active.last_variants,
                )?);
                next_active_id = Some(final_id.clone());
                next_active_variant = Some(chosen.id.clone());
            }
        }
        VariantCommitMode::Delete { target_vid } => {
            if was_source_active {
                let needs_compiled = forked
                    || active.variant.as_deref() == Some(target_vid)
                    || !stored.has_variants()
                    || active
                        .last_variants
                        .get(&final_id)
                        .is_some_and(|v| v == target_vid);
                if needs_compiled {
                    active.remember_active_variant();
                    let compile_variant_id = if stored.has_variants() {
                        let chosen_id = if active.variant.as_deref() == Some(target_vid) {
                            MAIN_VARIANT_ID
                        } else {
                            active
                                .variant
                                .as_deref()
                                .filter(|v| stored.variant(v).is_some())
                                .unwrap_or(MAIN_VARIANT_ID)
                        };
                        let chosen = stored.variant(chosen_id).unwrap_or(&stored.variants[0]);
                        active
                            .last_variants
                            .insert(final_id.clone(), chosen.id.clone());
                        Some(chosen.id.clone())
                    } else {
                        active.last_variants.remove(&final_id);
                        None
                    };
                    let merged_value =
                        stored.merged_value_for_variant(compile_variant_id.as_deref())?;
                    compiled_to_write = Some(compile_merged_keyboard_yaml(
                        &final_id,
                        compile_variant_id.as_deref(),
                        &merged_value,
                        &active.last_variants,
                    )?);
                    next_active_id = Some(final_id.clone());
                    next_active_variant = compile_variant_id;
                }
            } else if !forked {
                let was_last_used = active
                    .last_variants
                    .get(&final_id)
                    .is_some_and(|v| v == target_vid);
                let needs_cleanup = was_last_used
                    || (!stored.has_variants() && active.last_variants.contains_key(&final_id));
                if needs_cleanup {
                    if stored.has_variants() {
                        active
                            .last_variants
                            .insert(final_id.clone(), MAIN_VARIANT_ID.to_string());
                    } else {
                        active.last_variants.remove(&final_id);
                    }
                    compiled_to_write =
                        rewrite_compiled_last_variants(keyboard_path, &active.last_variants)?;
                }
            }
        }
    }

    let compiled_changed = compiled_to_write.is_some();
    write_source_and_optional_compiled(
        keyboard_path,
        &target_path,
        &serialized,
        compiled_to_write.as_deref(),
        compiled_first,
        owned_paths,
        !forked,
    )?;
    if let Some(id) = next_active_id {
        if let Ok(resolved_layout) = stored.resolve_layout_for_variant(next_active_variant.as_deref()) {
            save_last_good_keyboard(keyboard_path, &resolved_layout);
        }
        active.id = id;
        active.variant = next_active_variant;
    }
    drop(guard);

    let summary = to_summary(&stored, &active, None)?;
    let open_id = match mode {
        VariantCommitMode::Add { new_vid, .. } => format!("{final_id}#{new_vid}"),
        VariantCommitMode::Rename { target_vid } => format!("{final_id}#{target_vid}"),
        VariantCommitMode::Delete { .. } => {
            if stored.has_variants() {
                format!("{final_id}#{MAIN_VARIANT_ID}")
            } else {
                final_id
            }
        }
    };
    Ok(KeyboardVariantEditResult {
        summary,
        open_id,
        compiled_changed,
    })
}

fn ensure_unique_variant_name(
    source: &StoredKeyboard,
    candidate: &str,
    ignore_variant_id: Option<&str>,
) -> Result<(), String> {
    if source.variants.iter().any(|v| {
        ignore_variant_id.is_none_or(|ignored| v.id != ignored) && v.name.trim() == candidate
    }) {
        return Err(format!("变体名称「{candidate}」已存在"));
    }
    Ok(())
}

fn next_free_variant_id(doc: &Value) -> String {
    let existing: BTreeSet<&str> = doc
        .get("variants")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|entry| entry.get("id").and_then(Value::as_str))
                .collect()
        })
        .unwrap_or_default();
    let mut n: usize = 2;
    loop {
        let candidate = format!("v{n}");
        if !existing.contains(candidate.as_str()) {
            return candidate;
        }
        n += 1;
    }
}

pub fn add_keyboard_variant(
    keyboard_path: &Path,
    source_id: &str,
    name: &str,
    main_variant_name: Option<&str>,
    apply: bool,
) -> Result<KeyboardVariantEditResult, String> {
    let trimmed_name =
        validate_variant_name(Some(name)).ok_or("变体名称长度须为 1–20 字符")?;

    let guard = lock_store_write(keyboard_path)?;
    let mut default_rows_cache = None;
    let user_items = load_user_keyboards_with_cache(keyboard_path, &mut default_rows_cache);
    let active = read_active_state_for_items(keyboard_path, &user_items);
    let (base_id, requested_variant) = migrate_keyboard_ref(source_id);
    let (source, final_id, forked) =
        load_variant_edit_source(keyboard_path, &base_id, &user_items, &mut default_rows_cache)?;

    let (source_variant_id, initial_main_name) = if source.has_variants() {
        let last_for_src = active.preferred_variant_for(&source.id);
        let chosen = source
            .resolve_variant(requested_variant.as_deref(), last_for_src)?
            .ok_or_else(|| format!("未找到键盘变体：{source_id}"))?;
        ensure_unique_variant_name(&source, &trimmed_name, None)?;
        (chosen.id.clone(), None)
    } else {
        if let Some(v) = requested_variant.as_deref() {
            if v != MAIN_VARIANT_ID {
                return Err(format!("未找到键盘变体：{source_id}"));
            }
        }
        let main_name = validate_variant_name(main_variant_name)
            .ok_or("现有布局的名称长度须为 1–20 字符")?;
        if main_name == trimmed_name {
            return Err(format!("变体名称「{trimmed_name}」已存在"));
        }
        (MAIN_VARIANT_ID.to_string(), Some(main_name))
    };

    let mut doc = prepare_editable_variant_doc(&source, &final_id, forked)?;
    if let Some(main_name) = initial_main_name.as_deref() {
        set_meta_variant_name(&mut doc, Some(main_name));
    }

    let existing_count = doc
        .get("variants")
        .and_then(Value::as_array)
        .map_or(0, Vec::len);
    if existing_count >= MAX_KEYBOARD_VARIANTS {
        return Err(format!(
            "变体数量已达上限（最多 {MAX_KEYBOARD_VARIANTS} 个）"
        ));
    }

    let new_vid = next_free_variant_id(&doc);
    let new_entry = if source_variant_id == MAIN_VARIANT_ID {
        let mut map = Map::new();
        map.insert("id".into(), Value::String(new_vid.clone()));
        map.insert("name".into(), Value::String(trimmed_name));
        Value::Object(map)
    } else {
        let mut cloned = doc
            .get("variants")
            .and_then(Value::as_array)
            .and_then(|arr| {
                arr.iter().find(|entry| {
                    entry.get("id").and_then(Value::as_str) == Some(source_variant_id.as_str())
                })
            })
            .and_then(Value::as_object)
            .cloned()
            .ok_or_else(|| format!("未找到键盘变体：{source_id}"))?;
        cloned.insert("id".into(), Value::String(new_vid.clone()));
        cloned.insert("name".into(), Value::String(trimmed_name));
        Value::Object(cloned)
    };

    {
        let obj = doc.as_object_mut().ok_or("键盘配置根节点必须是对象")?;
        let variants_val = obj
            .entry("variants")
            .or_insert_with(|| Value::Array(Vec::new()));
        if !variants_val.is_array() {
            *variants_val = Value::Array(Vec::new());
        }
        variants_val.as_array_mut().unwrap().push(new_entry);
    }

    commit_variant_edit(
        keyboard_path,
        &source,
        final_id,
        forked,
        doc,
        active,
        guard,
        VariantCommitMode::Add {
            new_vid: &new_vid,
            apply,
        },
    )
}

pub fn rename_keyboard_variant(
    keyboard_path: &Path,
    id: &str,
    new_name: &str,
) -> Result<KeyboardVariantEditResult, String> {
    let trimmed_name =
        validate_variant_name(Some(new_name)).ok_or("变体名称长度须为 1–20 字符")?;

    let guard = lock_store_write(keyboard_path)?;
    let mut default_rows_cache = None;
    let user_items = load_user_keyboards_with_cache(keyboard_path, &mut default_rows_cache);
    let active = read_active_state_for_items(keyboard_path, &user_items);
    let (base_id, requested_variant) = migrate_keyboard_ref(id);
    let (source, final_id, forked) =
        load_variant_edit_source(keyboard_path, &base_id, &user_items, &mut default_rows_cache)?;

    if !source.has_variants() {
        return Err("该键盘没有可重命名的变体".into());
    }
    let last_for_src = active.preferred_variant_for(&source.id);
    let target_variant = source
        .resolve_variant(requested_variant.as_deref(), last_for_src)?
        .ok_or_else(|| format!("未找到键盘变体：{id}"))?;
    let target_vid = target_variant.id.clone();
    ensure_unique_variant_name(&source, &trimmed_name, Some(&target_vid))?;

    let mut doc = prepare_editable_variant_doc(&source, &final_id, forked)?;
    if target_vid == MAIN_VARIANT_ID {
        set_meta_variant_name(&mut doc, Some(&trimmed_name));
    } else {
        let slot = doc
            .get_mut("variants")
            .and_then(Value::as_array_mut)
            .and_then(|arr| {
                arr.iter_mut().find(|entry| {
                    entry.get("id").and_then(Value::as_str) == Some(target_vid.as_str())
                })
            })
            .and_then(Value::as_object_mut)
            .ok_or_else(|| format!("未找到键盘变体：{id}"))?;
        slot.insert("name".into(), Value::String(trimmed_name));
    }

    commit_variant_edit(
        keyboard_path,
        &source,
        final_id,
        forked,
        doc,
        active,
        guard,
        VariantCommitMode::Rename {
            target_vid: &target_vid,
        },
    )
}

pub fn delete_keyboard_variant(
    keyboard_path: &Path,
    id: &str,
) -> Result<KeyboardVariantEditResult, String> {
    let guard = lock_store_write(keyboard_path)?;
    let mut default_rows_cache = None;
    let user_items = load_user_keyboards_with_cache(keyboard_path, &mut default_rows_cache);
    let active = read_active_state_for_items(keyboard_path, &user_items);
    let (base_id, requested_variant) = migrate_keyboard_ref(id);
    let (source, final_id, forked) =
        load_variant_edit_source(keyboard_path, &base_id, &user_items, &mut default_rows_cache)?;

    if !source.has_variants() {
        return Err("该键盘没有可删除的变体".into());
    }
    let last_for_src = active.preferred_variant_for(&source.id);
    let target_variant = source
        .resolve_variant(requested_variant.as_deref(), last_for_src)?
        .ok_or_else(|| format!("未找到键盘变体：{id}"))?;
    let target_vid = target_variant.id.clone();
    if target_vid == MAIN_VARIANT_ID {
        return Err("主布局变体不可删除".into());
    }

    let mut doc = prepare_editable_variant_doc(&source, &final_id, forked)?;
    let remaining_empty = {
        let arr = doc
            .get_mut("variants")
            .and_then(Value::as_array_mut)
            .ok_or_else(|| format!("未找到键盘变体：{id}"))?;
        let pos = arr
            .iter()
            .position(|entry| entry.get("id").and_then(Value::as_str) == Some(target_vid.as_str()))
            .ok_or_else(|| format!("未找到键盘变体：{id}"))?;
        arr.remove(pos);
        arr.is_empty()
    };
    if remaining_empty {
        if let Some(obj) = doc.as_object_mut() {
            obj.remove("variants");
        }
        set_meta_variant_name(&mut doc, None);
    }

    commit_variant_edit(
        keyboard_path,
        &source,
        final_id,
        forked,
        doc,
        active,
        guard,
        VariantCommitMode::Delete {
            target_vid: &target_vid,
        },
    )
}

pub fn duplicate_keyboard(
    keyboard_path: &Path,
    id: &str,
    new_name: Option<&str>,
) -> Result<KeyboardSummary, String> {
    let guard = lock_store_write(keyboard_path)?;
    let mut default_rows_cache = None;
    let user_items = load_user_keyboards_with_cache(keyboard_path, &mut default_rows_cache);
    let active = read_active_state_for_items(keyboard_path, &user_items);
    let (base_id, _) = migrate_keyboard_ref(id);
    let builtin_source = find_builtin_yaml(&base_id).and_then(|(bid, yaml)| {
        parse_stored_keyboard_inner(
            Cow::Borrowed(yaml),
            bid,
            None,
            true,
            false,
            &mut default_rows_cache,
        )
        .ok()
        .map(|(kb, _, _)| kb)
    });
    let source = builtin_source
        .as_ref()
        .or_else(|| user_items.iter().find(|item| item.id == base_id))
        .ok_or_else(|| format!("未找到键盘方案：{id}"))?;
    let existing = collect_taken_ids(keyboard_path, &user_items);
    let final_id = suggest_non_conflicting_id(&source.id, &existing);
    let final_name = new_name
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| format!("{}（副本）", source.name));

    let mut value = portable_keyboard_value(&source.raw_yaml)?;
    set_meta_fields(&mut value, Some(&final_id), Some(&final_name));
    complete_own_keyboard_value(&mut value)?;
    let target_path = resolve_write_target_path(keyboard_path, &final_id, &[], false);
    let serialized = serialize_source_for_path(&target_path, &value)?;
    drop(value);
    write_atomic(&target_path, serialized.as_bytes())?;
    drop(guard);

    let (stored, _) = parse_stored_keyboard(&serialized, &final_id, false)?;
    to_summary(&stored, &active, None)
}

pub fn rename_keyboard(
    keyboard_path: &Path,
    id: &str,
    new_name: &str,
) -> Result<KeyboardSummary, String> {
    let (base_id, _) = migrate_keyboard_ref(id);
    if is_built_in_id(&base_id) {
        return Err("内置键盘方案不可重命名".into());
    }
    let trimmed = new_name.trim();
    if trimmed.is_empty() {
        return Err("键盘名称不能为空".into());
    }
    let guard = lock_store_write(keyboard_path)?;
    let user_items = load_user_keyboards(keyboard_path);
    let active = read_active_state_for_items(keyboard_path, &user_items);
    let source = user_items
        .iter()
        .find(|item| item.id == base_id && !item.built_in)
        .ok_or_else(|| format!("未找到自定义键盘：{base_id}"))?;

    let valid_id = validate_keyboard_id(&source.id).ok();
    let preferred_stem = valid_id
        .as_deref()
        .or_else(|| {
            source
                .source_paths
                .first()
                .and_then(|p| p.file_stem())
                .and_then(|s| s.to_str())
        })
        .ok_or_else(|| format!("未找到自定义键盘：{base_id}"))?;
    let target_path = resolve_write_target_path(
        keyboard_path,
        preferred_stem,
        &source.source_paths,
        source.remapped_from.is_none(),
    );

    let mut value = portable_keyboard_value(&source.raw_yaml)?;
    set_meta_fields(&mut value, valid_id.as_deref(), Some(trimmed));
    let serialized = serialize_source_for_path(&target_path, &value)?;
    drop(value);
    let (stored, _) = parse_stored_keyboard(&serialized, &source.id, false)?;
    let target_existed = fs::symlink_metadata(&target_path).is_ok();
    write_atomic(&target_path, serialized.as_bytes())?;

    if active.id == source.id {
        let variant_ref = if stored.has_variants() {
            let chosen = active
                .variant
                .as_deref()
                .and_then(|v| stored.variant(v))
                .unwrap_or(&stored.variants[0]);
            Some(chosen.id.as_str())
        } else {
            None
        };
        let merged_value = stored.merged_value_for_variant(variant_ref)?;
        let compiled = compile_merged_keyboard_yaml(
            &source.id,
            variant_ref,
            &merged_value,
            &active.last_variants,
        )?;
        write_compiled_or_rollback(
            keyboard_path,
            &compiled,
            (!target_existed).then_some(target_path.as_path()),
        )?;
        if let Ok(resolved_layout) = stored.resolve_layout_for_variant(variant_ref) {
            save_last_good_keyboard(keyboard_path, &resolved_layout);
        }
    }
    remove_other_source_paths(&source.source_paths, &target_path);
    drop(guard);

    to_summary(&stored, &active, None)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_keyboard_path(name: &str) -> (PathBuf, PathBuf) {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!("keytao-kb-{name}-{nonce}"));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("keyboard.yaml");
        (dir, path)
    }

    /// Every layout JSON the IME, library and editor read for shipped keyboards
    /// and every variant of multi-variant keyboards, one `name\tjson` line each.
    fn layout_golden() -> String {
        use crate::mobile_layout::{resolve_mobile_layout_from_paths, DEFAULT_MOBILE_LAYOUT_YAML};
        let (dir, path) = temp_keyboard_path("golden");
        let json = |layout: &MobileLayout| mobile_layout_json(layout).unwrap();
        let mut out = format!(
            "default paths\t{}\ndefault yaml\t{}\n",
            json(&resolve_mobile_layout_from_paths(None, None).unwrap()),
            json(&resolve_mobile_layout_from_yaml(DEFAULT_MOBILE_LAYOUT_YAML)),
        );
        for (id, yaml) in BUILT_IN_KEYBOARDS {
            let (stored, warnings) = parse_stored_keyboard(yaml, id, true).unwrap();
            assert!(warnings.is_empty(), "{id} has unexpected warnings: {warnings:?}");
            if stored.has_variants() {
                for variant in &stored.variants {
                    let ref_id = format!("{id}#{}", variant.id);
                    apply_keyboard(&path, &ref_id).unwrap();
                    let ime = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
                    let layout = stored.resolve_layout_for_variant(Some(&variant.id)).unwrap();
                    assert_eq!(
                        variant.preview_layout_json,
                        mobile_layout_preview_json(&layout).unwrap(),
                        "{ref_id} lightweight preview must match full layout preview"
                    );
                    out += &format!(
                        "{ref_id} yaml\t{}\n{ref_id} ime\t{}\n{ref_id} preview\t{}\n",
                        json(&layout),
                        json(&ime),
                        variant.preview_layout_json,
                    );
                }
            } else {
                apply_keyboard(&path, id).unwrap();
                let ime = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
                let layout = stored.resolve_layout_for_variant(None).unwrap();
                assert_eq!(
                    stored.preview_layout_json,
                    mobile_layout_preview_json(&layout).unwrap(),
                    "{id} lightweight preview must match full layout preview"
                );
                out += &format!(
                    "{id} yaml\t{}\n{id} ime\t{}\n{id} preview\t{}\n",
                    json(&layout),
                    json(&ime),
                    stored.preview_layout_json,
                );
            }
        }
        fs::remove_dir_all(dir).unwrap();
        out
    }

    #[test]
    fn built_in_layout_json_is_byte_identical_to_base_golden() {
        let actual = layout_golden();
        if std::env::var_os("UPDATE_KEYBOARD_GOLDEN").is_some() {
            let path = Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("tests/fixtures/keyboard-layouts-golden.txt");
            fs::write(path, &actual).unwrap();
            return;
        }
        let golden = include_str!("../tests/fixtures/keyboard-layouts-golden.txt");
        for (actual, expected) in actual.lines().zip(golden.lines()) {
            let name = expected.split('\t').next().unwrap();
            assert!(actual == expected, "{name} layout JSON differs from golden");
        }
        assert_eq!(actual.lines().count(), golden.lines().count());
    }

    #[test]
    fn edit_long_press_table_over_all_bundled_layouts() {
        use crate::mobile_layout::{
            resolve_mobile_layout_from_paths, MobileCommand, MobileKey, DEFAULT_MOBILE_LAYOUT_YAML,
        };

        let (dir, path) = temp_keyboard_path("edit-long-press");
        let shared_default = resolve_mobile_layout_from_yaml(DEFAULT_MOBILE_LAYOUT_YAML);
        let shared_rows_json = serde_json::to_value(&shared_default.rows).unwrap();

        let edit_cmd = |verb: &str| MobileCommand {
            command_type: "edit".into(),
            value: Some(verb.into()),
            fallback_value: None,
        };
        let input_cmd = |value: &str| MobileCommand {
            command_type: "input".into(),
            value: Some(value.into()),
            fallback_value: None,
        };

        let expected_edit_specs: &[(&str, &str, &str, &str)] = &[
            ("a", "☑", "selectAll", "@"),
            ("x", "✂", "cut", "/"),
            ("c", "❐", "copy", ":"),
            ("v", "▣", "paste", ";"),
        ];
        // Common symbols on the 26-key boards: what the key shows is typed as it is, also in Chinese mode.
        let expected_symbols = [
            ("a", "@"),
            ("s", "#"),
            ("d", "%"),
            ("f", "/"),
            ("g", ":"),
            ("h", "~"),
            ("z", "-"),
        ];

        fn find_key<'a>(rows: &'a [Vec<MobileKey>], value: &str) -> &'a MobileKey {
            rows.iter()
                .flatten()
                .find(|k| k.value.as_deref() == Some(value) && k.label == value)
                .unwrap_or_else(|| panic!("missing key {value}"))
        }

        let strip_changed = |rows: &[Vec<MobileKey>]| -> Vec<Vec<Value>> {
            rows.iter()
                .map(|row| {
                    row.iter()
                        .filter(|k| {
                            !matches!(k.label.as_str(), "a" | "c" | "x" | "v")
                                && !expected_symbols.iter().any(|(label, _)| k.label == *label)
                        })
                        .map(|k| serde_json::to_value(k).unwrap())
                        .collect()
                })
                .collect()
        };

        // Table over every bundled layout & variant: (ref_id, zh_has_acxv_edit, en_has_acxv_edit, zh_swipe_is_symbol)
        let cases: &[(&str, bool, bool, bool)] = &[
            ("keytao.qwerty26", true, true, true),
            ("keytao.keytao26#main", true, true, true),
            ("keytao.keytao26#semicolon", true, true, false),
            ("keytao.keydo30", false, false, false),
            ("keytao.pinyin9", false, false, false),
            ("keytao.lssp_3x5#main", false, false, false),
            ("keytao.lssp_3x5#4x4", false, false, false),
            ("keytao.bopomofo", false, false, false),
            ("keytao.stroke", false, false, false),
            ("keytao.handwriting", false, false, false),
            ("keytao.japanese#main", false, false, false),
            ("keytao.japanese#romaji", false, false, false),
        ];
        let total_variants: usize = BUILT_IN_KEYBOARDS
            .iter()
            .map(|(id, yaml)| {
                let (stored, _) = parse_stored_keyboard(yaml, id, true).unwrap();
                stored.variants.len().max(1)
            })
            .sum();
        assert_eq!(
            cases.len(),
            total_variants,
            "table must cover every bundled keyboard and variant"
        );

        let check_acxv_edit =
            |id: &str, mode: &str, rows: &[Vec<MobileKey>], swipe_is_symbol: bool| {
                for &(letter, hint, verb, symbol) in expected_edit_specs {
                    if swipe_is_symbol && letter == "a" {
                        continue;
                    }
                    let key = find_key(rows, letter);
                    assert_eq!(key.hint.as_deref(), Some(hint), "{id} {mode} {letter} hint");
                    assert_eq!(
                        key.long_press.as_deref(),
                        Some(&edit_cmd(verb)),
                        "{id} {mode} {letter} longPress"
                    );
                    let expected_swipe = if swipe_is_symbol {
                        input_cmd(symbol)
                    } else {
                        edit_cmd(verb)
                    };
                    assert_eq!(
                        key.swipe_up.as_deref(),
                        Some(&expected_swipe),
                        "{id} {mode} {letter} swipeUp"
                    );
                }
                if swipe_is_symbol {
                    for (letter, symbol) in expected_symbols {
                        let key = find_key(rows, letter);
                        assert_eq!(
                            key.hint.as_deref(),
                            Some(symbol),
                            "{id} {mode} {letter} hint"
                        );
                        let command = key.long_press.as_deref().unwrap();
                        assert_eq!(
                            (command.command_type.as_str(), command.value.as_deref()),
                            ("directInput", Some(symbol)),
                            "{id} {mode} {letter} longPress"
                        );
                    }
                    let a = find_key(rows, "a");
                    assert!(
                        a.swipe_up.is_none(),
                        "{id} {mode} a swipe follows the long press"
                    );
                    for choices in [&a.alternates, &a.ascii_alternates] {
                        assert_eq!(choices[0].label, "@");
                        assert_eq!(choices[0].action.as_ref(), a.long_press.as_deref());
                        assert_eq!(choices[1].label, "全选");
                        assert_eq!(choices[1].action.as_ref(), Some(&edit_cmd("selectAll")));
                    }
                    assert_eq!(
                        a.ascii_alternates[2..]
                            .iter()
                            .map(|alt| (alt.label.as_str(), alt.value.as_deref()))
                            .collect::<Vec<_>>(),
                        ["á", "à", "â", "ä", "ã", "å"].map(|c| (c, Some(c))),
                        "{id} {mode} a asciiAlternates tail"
                    );

                    let c = find_key(rows, "c");
                    assert_eq!(
                        c.ascii_alternates.len(),
                        3,
                        "{id} {mode} c asciiAlternates len"
                    );
                    assert_eq!(c.ascii_alternates[0].label, "复制");
                    assert_eq!(
                        c.ascii_alternates[0].action.as_ref(),
                        Some(&edit_cmd("copy"))
                    );
                    assert_eq!(
                        c.ascii_alternates[1..]
                            .iter()
                            .map(|alt| (alt.label.as_str(), alt.value.as_deref()))
                            .collect::<Vec<_>>(),
                        vec![(":", Some(":")), ("ç", Some("ç"))],
                        "{id} {mode} c asciiAlternates tail"
                    );
                }
            };

        for &(ref_id, zh_edit, en_edit, zh_swipe_is_symbol) in cases {
            apply_keyboard(&path, ref_id).unwrap();
            let doc = get_keyboard_document(&path, ref_id).unwrap();
            let from_yaml: MobileLayout = serde_json::from_str(&doc.layout_json).unwrap();
            let from_ime = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
            assert_eq!(
                serde_json::to_value(&from_yaml).unwrap(),
                serde_json::to_value(&from_ime).unwrap(),
                "{ref_id}: document and IME resolved layouts must match"
            );
            assert!(from_ime.built_in, "{ref_id}: builtIn must be true");
            assert!(from_ime.adaptive_height, "{ref_id}: adaptiveHeight must be true");

            if zh_edit {
                check_acxv_edit(ref_id, "zh", &from_yaml.rows, zh_swipe_is_symbol);
            }
            if en_edit {
                check_acxv_edit(ref_id, "en", &from_yaml.ascii_rows, true);
                assert_eq!(
                    strip_changed(&from_yaml.ascii_rows),
                    strip_changed(&shared_default.rows),
                    "{ref_id}: all other keys in asciiRows must match shared default"
                );
                if ref_id == "keytao.qwerty26" {
                    assert_eq!(
                        strip_changed(&from_yaml.rows),
                        strip_changed(&shared_default.rows),
                        "{ref_id}: all other keys in rows must match shared default"
                    );
                }
            } else {
                // Other layouts keep the shared default English rows unchanged (no edit longPress on a/c/x/v).
                assert_eq!(
                    serde_json::to_value(&from_yaml.ascii_rows).unwrap(),
                    shared_rows_json,
                    "{ref_id}: asciiRows must remain unchanged"
                );
            }
        }

        // Custom user keyboards inheriting default layers must also remain unchanged.
        let custom = resolve_mobile_layout_from_yaml(
            "version: 2\nmeta:\n  id: my.custom\n  name: Custom\ninheritsDefaultLayers: true\n",
        );
        assert_eq!(serde_json::to_value(&custom.rows).unwrap(), shared_rows_json);
        assert_eq!(serde_json::to_value(&custom.ascii_rows).unwrap(), shared_rows_json);

        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn seeded_default_missing_and_none_paths_resolve_to_qwerty26_while_edited_keeps_old_rows() {
        use crate::mobile_layout::{
            resolve_mobile_layout_from_paths, MobileCommand, DEFAULT_MOBILE_LAYOUT_YAML,
        };

        let (dir, seeded_path) = temp_keyboard_path("seeded-default");
        let missing_path = dir.join("missing.yaml");
        let edited_path = dir.join("edited.yaml");

        let qwerty26 = resolve_mobile_layout_from_yaml_with_built_in(
            BUILT_IN_KEYBOARDS
                .iter()
                .find(|(id, _)| *id == DEFAULT_KEYBOARD_ID)
                .unwrap()
                .1,
            true,
        );
        let qwerty26_json = serde_json::to_value(&qwerty26).unwrap();

        fs::write(&seeded_path, DEFAULT_MOBILE_LAYOUT_YAML).unwrap();

        for (label, resolved) in [
            (
                "seeded default-keyboard.yaml",
                resolve_mobile_layout_from_paths(None, Some(&seeded_path)).unwrap(),
            ),
            (
                "missing file",
                resolve_mobile_layout_from_paths(None, Some(&missing_path)).unwrap(),
            ),
            (
                "None paths",
                resolve_mobile_layout_from_paths(None, None).unwrap(),
            ),
        ] {
            assert_eq!(
                serde_json::to_value(&resolved).unwrap(),
                qwerty26_json,
                "{label} must resolve equal to chosen keytao.qwerty26"
            );
            for (mode, rows) in [("zh", &resolved.rows), ("en", &resolved.ascii_rows)] {
                for (letter, verb) in [
                    ("x", "cut"),
                    ("c", "copy"),
                    ("v", "paste"),
                ] {
                    let key = rows
                        .iter()
                        .flatten()
                        .find(|k| k.label == letter)
                        .unwrap();
                    assert_eq!(
                        key.long_press.as_deref(),
                        Some(&MobileCommand {
                            command_type: "edit".into(),
                            value: Some(verb.into()),
                            fallback_value: None,
                        }),
                        "{label} {mode} {letter}"
                    );
                }
            }
        }

        // Default content plus one change of the user keeps the old rows and the change.
        let edited_yaml = DEFAULT_MOBILE_LAYOUT_YAML.replacen("height: 238", "height: 260", 1);
        assert_ne!(edited_yaml, DEFAULT_MOBILE_LAYOUT_YAML);
        fs::write(&edited_path, &edited_yaml).unwrap();
        let edited = resolve_mobile_layout_from_paths(None, Some(&edited_path)).unwrap();
        let shared_default = resolve_mobile_layout_from_yaml(DEFAULT_MOBILE_LAYOUT_YAML);
        assert_eq!(edited.height, 260.0);
        assert_eq!(
            serde_json::to_value(&edited.rows).unwrap(),
            serde_json::to_value(&shared_default.rows).unwrap(),
            "edited default file must keep old rows"
        );
        assert_eq!(
            serde_json::to_value(&edited.ascii_rows).unwrap(),
            serde_json::to_value(&shared_default.ascii_rows).unwrap(),
            "edited default file must keep old asciiRows"
        );

        // A custom keyboard file with inheritsDefaultLayers: true also keeps default-keyboard.yaml rows.
        let custom_path = dir.join("custom.yaml");
        fs::write(
            &custom_path,
            "version: 2\nmeta:\n  id: my.custom\n  name: Custom\ninheritsDefaultLayers: true\n",
        )
        .unwrap();
        let custom = resolve_mobile_layout_from_paths(None, Some(&custom_path)).unwrap();
        assert_eq!(custom.id, "my.custom");
        assert_eq!(
            serde_json::to_value(&custom.rows).unwrap(),
            serde_json::to_value(&shared_default.rows).unwrap()
        );
        assert_eq!(
            serde_json::to_value(&custom.ascii_rows).unwrap(),
            serde_json::to_value(&shared_default.ascii_rows).unwrap()
        );

        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn save_writes_ascii_rows_only_when_changed_and_round_trips_hint_fields() {
        let (dir, path) = temp_keyboard_path("ascii-save");
        let source =
            |id: &str| fs::read_to_string(keyboards_dir(&path).join(format!("{id}.yaml"))).unwrap();
        let document = |id: &str| -> Value {
            serde_json::from_str(&get_keyboard_document(&path, id).unwrap().layout_json).unwrap()
        };

        // Own keyboards now write all rows (including English asciiRows), number
        // row mode, number/symbol layers, and sizes explicitly so future default
        // changes never alter a saved keyboard.
        let mut layout = document("keytao.keydo30");
        layout["rows"][0][0]["label"] = "Q!".into();
        layout["rows"][2][0]["icon"] = "filled".into();
        layout["rows"][2][8]["icon"] = "label".into();
        layout["rows"][2][8]["label"] = "删".into();
        let saved =
            save_keyboard_document(&path, "keytao.keydo30", &layout.to_string(), false).unwrap();
        assert!(
            source(&saved.id).contains("asciiRows"),
            "saved own keyboard must write asciiRows explicitly"
        );

        // A Chinese-only edit on legacy keytao30 (migrated to keytao.keytao26#semicolon)
        // preserves main's custom English edit-action rows without duplicating asciiRows into the variant.
        let mut k30 = document("keytao.keytao30");
        k30["rows"][0][0]["label"] = "Q!".into();
        let saved_k30 =
            save_keyboard_document(&path, "keytao.keytao30", &k30.to_string(), false).unwrap();
        assert!(
            source(&saved_k30.id).contains("asciiRows"),
            "custom asciiRows on keytao26 was dropped"
        );
        assert_eq!(
            document(&format!("{}#semicolon", saved_k30.id))["asciiRows"],
            k30["asciiRows"]
        );

        // An English edit is written and resolves back identically on the editor and IME paths.
        let mut edited = document(&saved.id);
        edited["asciiRows"][0][0]["swipeDown"] = serde_json::json!({"type": "input", "value": "1"});
        edited["asciiRows"][0][0]["bottomHint"] = "1".into();
        edited["rows"][0][0]["bottomHint"] = "Q".into();
        edited["hintAlign"] = "center".into();
        edited["bottomHintAlign"] = "left".into();
        save_keyboard_document(&path, &saved.id, &edited.to_string(), true).unwrap();
        assert!(
            source(&saved.id).contains("asciiRows"),
            "modified asciiRows was not written"
        );
        let ime: Value = serde_json::from_str(
            &mobile_layout_json(
                &crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap(),
            )
            .unwrap(),
        )
        .unwrap();
        for reloaded in [document(&saved.id), ime] {
            for key in ["asciiRows", "rows", "hintAlign", "bottomHintAlign"] {
                assert_eq!(reloaded[key], edited[key], "{key}");
            }
        }
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn unreadable_keyboard_yaml_agrees_across_app_and_ime() {
        use crate::mobile_layout::resolve_mobile_layout_from_paths as resolve;
        let (dir, path) = temp_keyboard_path("unreadable");
        assert_eq!(resolve(None, Some(&path)).unwrap().id, DEFAULT_KEYBOARD_ID);
        let custom = duplicate_keyboard(&path, DEFAULT_KEYBOARD_ID, Some("Mine")).unwrap();
        apply_keyboard(&path, &custom.id).unwrap();
        let current = list_keyboards(&path)
            .unwrap()
            .into_iter()
            .find(|k| k.current);
        assert_eq!(current.map(|k| k.id), Some(custom.id.clone()));
        assert_eq!(resolve(None, Some(&path)).unwrap().id, custom.id);
        fs::write(&path, [0xff, 0xfe]).unwrap();
        // With last-good snapshot present, both App and IME recover the last good keyboard.
        let ime_recovered = resolve(None, Some(&path)).unwrap();
        assert_eq!(ime_recovered.id, custom.id);
        assert_eq!(
            ime_recovered.problem.as_ref().map(|p| p.code.as_str()),
            Some("last_good_fallback")
        );
        let recovered = list_keyboards(&path)
            .unwrap()
            .into_iter()
            .find(|k| k.current);
        assert_eq!(recovered.map(|k| k.id), Some(custom.id.clone()));
        // Without last-good snapshot, both App and IME fall back to default with problem notice.
        let _ = fs::remove_file(last_good_keyboard_path(&path));
        let ime_fallback = resolve(None, Some(&path)).unwrap();
        assert_eq!(ime_fallback.id, DEFAULT_KEYBOARD_ID);
        assert!(ime_fallback
            .problem
            .as_ref()
            .is_some_and(|p| p.fell_back_to_default));
        let fallback_list = list_keyboards(&path).unwrap();
        let fallback_cur = fallback_list.into_iter().find(|k| k.current);
        assert_eq!(fallback_cur.map(|k| k.id), Some(DEFAULT_KEYBOARD_ID.to_string()));
        let active_status = resolve_active_keyboard(&path);
        assert!(active_status.problem.as_ref().is_some_and(|p| p.fell_back_to_default));
        // Real OS I/O error (e.g. keyboard.yaml replaced by a directory) still propagates Err.
        fs::remove_file(&path).unwrap();
        fs::create_dir(&path).unwrap();
        assert!(resolve(None, Some(&path)).is_err());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn compiled_builtin_refresh_preserves_manual_edits_and_custom_keyboards() {
        let (stored, _) = parse_stored_keyboard(
            include_str!("../keyboards/keytao26.yaml"),
            "keytao.keytao26",
            true,
        )
        .unwrap();
        let semicolon_merged = stored.merged_value_for_variant(Some("semicolon")).unwrap();
        let semicolon_layout = stored.resolve_layout_for_variant(Some("semicolon")).unwrap();
        let mut previous = semicolon_merged.clone();
        previous["meta"]["name"] = Value::String("Previous".into());
        let compiled = compile_merged_keyboard_yaml(
            "keytao.keytao26",
            Some("semicolon"),
            &previous,
            &BTreeMap::from([("keytao.keytao26".to_string(), "semicolon".to_string())]),
        )
        .unwrap();
        let refreshed_layout = resolve_compiled_builtin(&compiled)
            .expect("unmodified compiled built-in variant must refresh");
        assert_eq!(refreshed_layout.id, "keytao.keytao26");
        assert_eq!(refreshed_layout.variant_id.as_deref(), Some("semicolon"));
        assert_eq!(refreshed_layout.name, "键道6");
        assert_eq!(
            serde_json::to_value(&refreshed_layout.rows).unwrap(),
            serde_json::to_value(&semicolon_layout.rows).unwrap()
        );
        assert!(resolve_compiled_builtin(&compiled.replace("Previous", "Edited")).is_none());

        // Legacy compiled keytao.keytao30 (no keyboardVariant) refreshes to keytao.keytao26#semicolon.
        let mut legacy30 = semicolon_merged;
        legacy30["meta"]["id"] = Value::String("keytao.keytao30".into());
        legacy30["meta"]["name"] = Value::String("键道6 分号键盘".into());
        let compiled_legacy =
            compile_merged_keyboard_yaml("keytao.keytao30", None, &legacy30, &BTreeMap::new())
                .unwrap();
        let refreshed_legacy_layout = resolve_compiled_builtin(&compiled_legacy)
            .expect("legacy compiled keytao30 must refresh to keytao26#semicolon");
        assert_eq!(refreshed_legacy_layout.id, "keytao.keytao26");
        assert_eq!(
            refreshed_legacy_layout.variant_id.as_deref(),
            Some("semicolon")
        );
        assert_eq!(
            serde_json::to_value(&refreshed_legacy_layout.rows).unwrap(),
            serde_json::to_value(&semicolon_layout.rows).unwrap()
        );

        let custom = compile_merged_keyboard_yaml(
            "custom.mine",
            None,
            &previous,
            &BTreeMap::new(),
        )
        .unwrap();
        assert!(resolve_compiled_builtin(&custom).is_none());
    }

    #[test]
    fn retired_calm_layout_resolves_to_standard_without_overwriting_edits() {
        let (dir, path) = temp_keyboard_path("retired-calm");
        let calm = include_str!("../tests/fixtures/legacy-calm26.yaml");
        let compiled = compile_keyboard_yaml(RETIRED_CALM_KEYBOARD_ID, calm).unwrap();
        fs::write(&path, &compiled).unwrap();
        assert_eq!(
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path))
                .unwrap()
                .id,
            DEFAULT_KEYBOARD_ID
        );
        let list = list_keyboards(&path).unwrap();
        assert!(!list.iter().any(|layout| layout.id == RETIRED_CALM_KEYBOARD_ID));
        assert!(list
            .iter()
            .any(|layout| layout.id == DEFAULT_KEYBOARD_ID && layout.current));
        let edited = compiled.replace("静简26布局", "My Edited Layout");
        fs::write(&path, &edited).unwrap();
        assert_eq!(
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path))
                .unwrap()
                .name,
            "My Edited Layout"
        );
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn built_in_keyboards_resolve_with_expected_mnemonics_and_recommendations() {
        let (dir, path) = temp_keyboard_path("builtins");
        let list = list_keyboards(&path).unwrap();
        let ids: Vec<_> = list.iter().map(|k| k.id.as_str()).collect();
        assert_eq!(
            ids,
            [
                "keytao.qwerty26",
                "keytao.keytao26",
                "keytao.keydo30",
                "keytao.pinyin9",
                "keytao.lssp_3x5",
                "keytao.bopomofo",
                "keytao.stroke",
                "keytao.handwriting",
                "keytao.japanese",
            ]
        );
        let names: Vec<_> = list.iter().map(|k| k.name.as_str()).collect();
        assert_eq!(
            names,
            [
                "标准 26 键",
                "键道6",
                "Colemak DH",
                "T9 键盘",
                "李氏三拼",
                "注音",
                "笔画",
                "手写",
                "日语",
            ]
        );
        let by_id = |id: &str| list.iter().find(|k| k.id == id).unwrap();
        for keyboard in &list {
            let preview: Value = serde_json::from_str(&keyboard.preview_layout_json).unwrap();
            let expected_height = match keyboard.id.as_str() {
                "keytao.lssp_3x5" => 300.0,
                "keytao.bopomofo" => 268.0,
                _ => 238.0,
            };
            assert_eq!(preview["height"].as_f64(), Some(expected_height), "{}", keyboard.id);
            assert_eq!(preview["candidateBarHeight"].as_f64(), Some(50.0));
            assert_eq!(preview["outerInset"].as_f64(), Some(6.0));
            assert_eq!(preview["verticalGap"].as_f64(), Some(6.0));
            assert_eq!(preview["builtIn"], Value::Bool(true));
            assert_eq!(preview["adaptiveHeight"], Value::Bool(true));
        }
        assert!(!by_id("keytao.qwerty26").has_mnemonics);
        assert!(by_id("keytao.keytao26").has_mnemonics);
        assert!(by_id("keytao.keydo30").has_mnemonics);
        assert!(!by_id("keytao.pinyin9").has_mnemonics);
        assert!(!by_id("keytao.lssp_3x5").has_mnemonics);
        assert!(!by_id("keytao.bopomofo").has_mnemonics);
        assert!(!by_id("keytao.stroke").has_mnemonics);
        assert!(!by_id("keytao.handwriting").has_mnemonics);
        assert!(!by_id("keytao.japanese").has_mnemonics);

        // Variant metadata checks.
        assert!(by_id("keytao.qwerty26").variants.is_empty());
        assert!(by_id("keytao.keydo30").variants.is_empty());
        assert!(by_id("keytao.pinyin9").variants.is_empty());
        assert!(by_id("keytao.bopomofo").variants.is_empty());
        assert!(by_id("keytao.stroke").variants.is_empty());
        assert!(by_id("keytao.handwriting").variants.is_empty());
        assert!(by_id("keytao.handwriting").recommended_schemas.is_empty());

        let k26_vars: Vec<_> = by_id("keytao.keytao26")
            .variants
            .iter()
            .map(|v| (v.id.as_str(), v.name.as_str(), v.has_mnemonics))
            .collect();
        assert_eq!(
            k26_vars,
            [
                ("keytao.keytao26#main", "26 键", true),
                ("keytao.keytao26#semicolon", "分号键盘", true),
            ]
        );
        let lssp_vars: Vec<_> = by_id("keytao.lssp_3x5")
            .variants
            .iter()
            .map(|v| (v.id.as_str(), v.name.as_str()))
            .collect();
        assert_eq!(
            lssp_vars,
            [
                ("keytao.lssp_3x5#main", "3×5"),
                ("keytao.lssp_3x5#4x4", "4×4"),
            ]
        );
        let jp_vars: Vec<_> = by_id("keytao.japanese")
            .variants
            .iter()
            .map(|v| (v.id.as_str(), v.name.as_str(), v.recommended_schemas.clone()))
            .collect();
        assert_eq!(
            jp_vars,
            [
                ("keytao.japanese#main", "12 键", vec!["kagiroi_flick".to_string()]),
                (
                    "keytao.japanese#romaji",
                    "26 键",
                    vec!["kagiroi".to_string(), "jaroomaji".to_string()],
                ),
            ]
        );
        assert_eq!(
            by_id("keytao.japanese").recommended_schemas,
            ["kagiroi_flick", "kagiroi", "jaroomaji"]
        );

        let matches = |schema: &str| {
            list.iter()
                .filter(|item| item.recommended_schemas.iter().any(|s| s == schema))
                .map(|item| item.id.as_str())
                .collect::<Vec<_>>()
        };
        for schema in [
            "keytao",
            "keytao-yjl",
            "keytao-dz",
            "keytao-bj",
            "xmjd6",
            "txjx",
            "snow_jiandao",
        ] {
            assert_eq!(matches(schema), ["keytao.keytao26"], "{schema}");
        }
        // Helper schemes and package keys are never recommended.
        for excluded in [
            "keytao-cx",
            "xmjd",
            "xmjd-feiding",
            "xmjd6.gbk",
            "xmjd6.o",
            "xmjd6.cx",
            "txjx.danzi",
            "txjx.cx",
            "txjx.gbk",
            "custom_pinyin_xyz",
        ] {
            assert!(
                recommended_keyboard_for_schema(&path, excluded)
                    .unwrap()
                    .is_none(),
                "{excluded} must not match any keyboard"
            );
        }
        assert_eq!(matches("keydo"), ["keytao.keydo30"]);
        for t9 in ["keytao_pinyin_t9", "t9", "rime_frost_t9", "wanxiang_t9"] {
            assert_eq!(matches(t9), ["keytao.pinyin9"], "{t9}");
        }
        for bop in ["bopomofo", "bopomofo_tw"] {
            assert_eq!(matches(bop), ["keytao.bopomofo"], "{bop}");
        }
        for stroke_schema in ["stroke", "rime_frost_stroke_t9"] {
            assert_eq!(matches(stroke_schema), ["keytao.stroke"], "{stroke_schema}");
        }

        assert_eq!(
            recommended_keyboard_for_schema(&path, "keytao")
                .unwrap()
                .unwrap()
                .id,
            "keytao.keytao26#main"
        );
        assert_eq!(
            recommended_keyboard_for_schema(&path, "keydo")
                .unwrap()
                .unwrap()
                .id,
            "keytao.keydo30"
        );
        assert_eq!(
            recommended_keyboard_for_schema(&path, "triple_pinyin_lssp")
                .unwrap()
                .unwrap()
                .id,
            "keytao.lssp_3x5#main"
        );
        assert_eq!(
            recommended_keyboard_for_schema(&path, "rime_mint")
                .unwrap()
                .unwrap()
                .id,
            "keytao.qwerty26"
        );
        assert_eq!(
            recommended_keyboard_for_schema(&path, "kagiroi_flick")
                .unwrap()
                .unwrap()
                .id,
            "keytao.japanese#main"
        );
        assert_eq!(
            recommended_keyboard_for_schema(&path, "kagiroi")
                .unwrap()
                .unwrap()
                .id,
            "keytao.japanese#romaji"
        );
        assert_eq!(
            recommended_keyboard_for_schema(&path, "jaroomaji")
                .unwrap()
                .unwrap()
                .id,
            "keytao.japanese#romaji"
        );

        // Verify semicolon variant bottom row has no "键" key and starts with "数".
        let k30: MobileLayout = serde_json::from_str(
            &get_keyboard_document(&path, "keytao.keytao26#semicolon")
                .unwrap()
                .layout_json,
        )
        .unwrap();
        assert_eq!(k30.rows.len(), 4);
        assert_eq!(k30.rows[3][0].label, "数");
        assert!(k30.rows[3].iter().all(|k| k.label != "键"));
        let keydo = resolve_mobile_layout_from_yaml(include_str!("../keyboards/keydo30.yaml"));
        for layout in [k30, keydo] {
            let reverse_lookup = layout.rows[1].iter().find(|k| k.label == "g").unwrap();
            assert_eq!(reverse_lookup.hint.as_deref(), Some("`"));
            for command in [&reverse_lookup.swipe_up, &reverse_lookup.long_press] {
                assert_eq!(command.as_ref().and_then(|c| c.value.as_deref()), Some("`"));
            }
        }

        // Verify lssp_3x5 has embedded numberRow and rowSpan=3 stacked left symbol column.
        let l35 = resolve_mobile_layout_from_yaml(
            BUILT_IN_KEYBOARDS
                .iter()
                .find(|(id, _)| *id == "keytao.lssp_3x5")
                .unwrap()
                .1,
        );
        assert_eq!(l35.number_row, crate::mobile_layout::MobileNumberRowMode::Embedded);
        assert_eq!(l35.rows[1][0].row_span, Some(3));
        assert_eq!(l35.rows[1][0].stack.len(), 10);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn apply_export_import_and_delete_round_trip() {
        let (dir, path) = temp_keyboard_path("roundtrip");
        let applied = apply_keyboard(&path, "keytao.keydo30").unwrap();
        assert_eq!(applied.id, "keytao.keydo30");
        assert!(applied.current);
        assert!(path.is_file());

        let exported = export_keyboard(&path, "keytao.keydo30").unwrap();
        assert!(exported.share_string.starts_with("keytao-keyboard:2:"));
        assert_eq!(exported.file_name, "keytao.keydo30.keytao-keyboard.json");

        // Built-in conflict imports as a copy.
        let preview = preview_keyboard_import(&path, &exported.share_string).unwrap();
        assert!(preview.conflict);
        assert!(preview.built_in_conflict);
        assert!(preview.has_mnemonics);
        assert!(preview.suggested_id.starts_with("my.keydo30-"));

        let imported = import_keyboard(&path, &exported.share_string, false).unwrap();
        assert!(imported.id.starts_with("my.keydo30-"));
        assert_eq!(imported.disposition, "copied");

        let list = list_keyboards(&path).unwrap();
        assert_eq!(list.len(), BUILT_IN_KEYBOARDS.len() + 1);
        assert!(list.iter().any(|k| k.id == imported.id && !k.built_in));

        // Apply imported then delete it -> falls back to default.
        apply_keyboard(&path, &imported.id).unwrap();
        delete_keyboard(&path, &imported.id).unwrap();
        let after = list_keyboards(&path).unwrap();
        assert_eq!(after.len(), BUILT_IN_KEYBOARDS.len());
        assert!(after
            .iter()
            .find(|k| k.id == DEFAULT_KEYBOARD_ID)
            .unwrap()
            .current);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn document_edit_auto_forks_builtin_updates_custom_and_supports_duplicate_rename() {
        let (dir, path) = temp_keyboard_path("doc-edit");

        // Load built-in document and edit first key label + swipeUp.
        let doc = get_keyboard_document(&path, "keytao.qwerty26").unwrap();
        assert!(doc.built_in);
        let mut layout: MobileLayout = serde_json::from_str(&doc.layout_json).unwrap();
        layout.rows[0][0].label = "Q!".into();
        layout.rows[2][0].icon = Some(crate::mobile_layout::MobileKeyIcon::Filled);
        let backspace = layout.rows[2].last_mut().unwrap();
        backspace.icon = Some(crate::mobile_layout::MobileKeyIcon::Label);
        backspace.ascii_action = backspace.action.take();
        layout.height = 272.0;
        layout.rows[0][0].swipe_up = Some(Box::new(crate::mobile_layout::MobileCommand {
            command_type: "directInput".into(),
            value: Some("1".into()),
            fallback_value: None,
        }));
        let edited_json = serde_json::to_string(&layout).unwrap();

        // Saving a built-in keyboard auto-forks to a custom keyboard and activates it.
        let saved = save_keyboard_document(&path, "keytao.qwerty26", &edited_json, true).unwrap();
        assert!(!saved.built_in);
        assert!(saved.current);
        assert!(saved.id.starts_with("my.qwerty26-"), "unexpected id: {}", saved.id);
        assert_eq!(saved.name, "标准 26 键（自定义）");

        let reloaded = get_keyboard_document(&path, &saved.id).unwrap();
        let reloaded_layout: MobileLayout = serde_json::from_str(&reloaded.layout_json).unwrap();
        assert_eq!(reloaded_layout.rows[0][0].label, "Q!");
        assert_eq!(reloaded_layout.height, 272.0);
        for rows in [&reloaded_layout.rows, &reloaded_layout.ascii_rows] {
            assert_eq!(
                rows[2][0].icon,
                Some(crate::mobile_layout::MobileKeyIcon::Filled)
            );
            assert_eq!(
                rows[2].last().unwrap().icon,
                Some(crate::mobile_layout::MobileKeyIcon::Label)
            );
        }
        let exported = export_keyboard(&path, &saved.id).unwrap();
        let (_, imported, _) = decode_keyboard_source(&exported.share_string).unwrap();
        let imported_preview: MobileLayout =
            serde_json::from_str(&imported.preview_layout_json).unwrap();
        assert_eq!(
            imported_preview.rows[2][0].icon,
            reloaded_layout.rows[2][0].icon
        );
        assert_eq!(
            reloaded_layout.rows[0][0]
                .swipe_up
                .as_ref()
                .and_then(|c| c.value.as_deref()),
            Some("1")
        );

        // Saving the custom keyboard again updates it in place.
        let mut updated = reloaded_layout;
        updated.name = "我的专属键盘".into();
        let saved2 = save_keyboard_document(
            &path,
            &saved.id,
            &serde_json::to_string(&updated).unwrap(),
            true,
        )
        .unwrap();
        assert_eq!(saved2.id, saved.id);
        assert_eq!(saved2.name, "我的专属键盘");

        // Duplicate and rename.
        let dup = duplicate_keyboard(&path, &saved.id, Some("副本一")).unwrap();
        assert_ne!(dup.id, saved.id);
        assert_eq!(dup.name, "副本一");
        let renamed = rename_keyboard(&path, &dup.id, "已重命名键盘").unwrap();
        assert_eq!(renamed.name, "已重命名键盘");
        assert!(rename_keyboard(&path, "keytao.qwerty26", "nope").is_err());

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn save_duplicate_export_and_import_preserve_key_gaps() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-kb-gaps-{}-{}",
            std::process::id(),
            line!()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("keyboard.yaml");

        let doc = get_keyboard_document(&path, "keytao.qwerty26").unwrap();
        let mut layout: Value = serde_json::from_str(&doc.layout_json).unwrap();
        layout["rows"][0][4]["gapRight"] = serde_json::json!(1.0);
        layout["rows"][1][0]["gapLeft"] = serde_json::json!(0.5);
        layout["rows"][1][1]["gapLeft"] = serde_json::json!(0.0);
        layout["asciiRows"][0][4]["gapRight"] = serde_json::json!(0.75);

        let saved = save_keyboard_document(&path, &doc.id, &layout.to_string(), false).unwrap();
        let saved_doc = get_keyboard_document(&path, &saved.id).unwrap();
        let saved_json: Value = serde_json::from_str(&saved_doc.layout_json).unwrap();
        assert_eq!(saved_json["rows"][0][4]["gapRight"], 1.0);
        assert_eq!(saved_json["rows"][1][0]["gapLeft"], 0.5);
        assert!(saved_json["rows"][1][1].get("gapLeft").is_none());
        assert_eq!(saved_json["asciiRows"][0][4]["gapRight"], 0.75);

        let copied = duplicate_keyboard(&path, &saved.id, Some("副本")).unwrap();
        let copied_json: Value =
            serde_json::from_str(&get_keyboard_document(&path, &copied.id).unwrap().layout_json)
                .unwrap();
        assert_eq!(copied_json["rows"][0][4]["gapRight"], 1.0);
        assert_eq!(copied_json["asciiRows"][0][4]["gapRight"], 0.75);

        let exported = export_keyboard(&path, &saved.id).unwrap();
        let imported = import_keyboard(&path, &exported.share_string, false).unwrap();
        let imported_json: Value = serde_json::from_str(
            &get_keyboard_document(&path, &imported.id)
                .unwrap()
                .layout_json,
        )
        .unwrap();
        assert_eq!(imported_json["rows"][0][4]["gapRight"], 1.0);
        assert_eq!(imported_json["rows"][1][0]["gapLeft"], 0.5);
        assert_eq!(imported_json["asciiRows"][0][4]["gapRight"], 0.75);

        // Bad gapLeft/gapRight values (text, numeric string, bool, list, negative, too large)
        // drop only the invalid field across save, preview import, and import without discarding the key/keyboard.
        let mut dirty_layout: Value = serde_json::from_str(&saved_doc.layout_json).unwrap();
        dirty_layout["rows"][0][0]["label"] = serde_json::json!("mycustom");
        dirty_layout["rows"][0][0]["gapLeft"] = serde_json::json!("abc");
        dirty_layout["rows"][0][0]["gapRight"] = serde_json::json!("0.5");
        dirty_layout["rows"][0][1]["gapLeft"] = serde_json::json!(true);
        dirty_layout["rows"][0][1]["gapRight"] = serde_json::json!([1, 2]);
        dirty_layout["rows"][0][2]["gapLeft"] = serde_json::json!(-0.5);
        dirty_layout["rows"][0][2]["gapRight"] = serde_json::json!(9.0);
        dirty_layout["rows"][0][3]["gapLeft"] = serde_json::json!(1.25);

        let saved_bad =
            save_keyboard_document(&path, &saved.id, &dirty_layout.to_string(), false).unwrap();
        let saved_bad_json: Value = serde_json::from_str(
            &get_keyboard_document(&path, &saved_bad.id)
                .unwrap()
                .layout_json,
        )
        .unwrap();
        assert_eq!(saved_bad_json["rows"][0][0]["label"], "mycustom");
        assert!(saved_bad_json["rows"][0][0].get("gapLeft").is_none());
        assert!(saved_bad_json["rows"][0][0].get("gapRight").is_none());
        assert!(saved_bad_json["rows"][0][1].get("gapLeft").is_none());
        assert!(saved_bad_json["rows"][0][1].get("gapRight").is_none());
        assert!(saved_bad_json["rows"][0][2].get("gapLeft").is_none());
        assert!(saved_bad_json["rows"][0][2].get("gapRight").is_none());
        assert_eq!(saved_bad_json["rows"][0][3]["gapLeft"], 1.25);

        let mut import_obj: Value = serde_json::from_str(&exported.json).unwrap();
        import_obj["rows"][0][0]["label"] = serde_json::json!("imported_custom");
        import_obj["rows"][0][0]["gapLeft"] = serde_json::json!("0.5");
        import_obj["rows"][0][0]["gapRight"] = serde_json::json!(5.0);
        import_obj["layers"] = serde_json::json!({
            "obj_layer": {
                "rows": [[
                    {"label": "c", "value": "c", "gapLeft": "bad_in_obj_layer", "gapRight": 4.5},
                    {"label": "d", "value": "d", "gapLeft": 0.75}
                ]]
            }
        });
        let preview = preview_keyboard_import(&path, &import_obj.to_string()).unwrap();
        let preview_json: Value = serde_json::from_str(&preview.preview_layout_json).unwrap();
        assert_eq!(preview_json["rows"][0][0]["label"], "imported_custom");
        // The market page switches layers on this JSON; library cards stay short.
        for field in ["numberRows", "symbolRows"] {
            assert!(!preview_json[field].as_array().unwrap().is_empty());
            assert_eq!(preview_json[field], saved_bad_json[field], "{field}");
        }
        assert_eq!(preview_json["layers"]["obj_layer"], serde_json::json!([]));
        assert!(preview.preview_layout_json.len() < 24 * 1024);
        assert!(preview_json["rows"][0][0].get("gapLeft").is_none());
        assert!(preview_json["rows"][0][0].get("gapRight").is_none());

        let imported_bad = import_keyboard(&path, &import_obj.to_string(), false).unwrap();
        let raw_saved_yaml: serde_yaml::Value = serde_yaml::from_str(
            &fs::read_to_string(keyboards_dir(&path).join(format!("{}.yaml", imported_bad.id)))
                .unwrap(),
        )
        .unwrap();
        let raw_obj_row = &raw_saved_yaml["layers"]["obj_layer"]["rows"][0];
        assert!(raw_obj_row[0].get("gapLeft").is_none());
        assert!(raw_obj_row[0].get("gapRight").is_none());
        assert_eq!(raw_obj_row[1]["gapLeft"].as_f64(), Some(0.75));
        let imported_bad_json: Value = serde_json::from_str(
            &get_keyboard_document(&path, &imported_bad.id)
                .unwrap()
                .layout_json,
        )
        .unwrap();
        assert_eq!(imported_bad_json["rows"][0][0]["label"], "imported_custom");
        assert!(imported_bad_json["rows"][0][0].get("gapLeft").is_none());
        assert!(imported_bad_json["rows"][0][0].get("gapRight").is_none());
        assert_eq!(imported_bad_json["rows"][1][0]["gapLeft"], 0.5);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn symbol_keywords_cover_all_built_in_symbol_layers() {
        let keywords: std::collections::BTreeMap<String, Vec<String>> =
            serde_json::from_str(include_str!("../resources/symbol-keywords.json"))
                .expect("symbol-keywords.json must be valid JSON object");

        assert!(!keywords.is_empty());

        for (symbol, words) in &keywords {
            assert!(!symbol.is_empty(), "empty symbol key in symbol-keywords.json");
            assert!(!words.is_empty(), "no keywords for symbol {symbol:?}");
            let mut seen = BTreeSet::new();
            let mut has_zh = false;
            let mut has_en = false;
            for word in words {
                assert_eq!(word, word.trim(), "untrimmed keyword {word:?} for {symbol:?}");
                assert!(!word.is_empty(), "empty keyword for {symbol:?}");
                assert_eq!(
                    *word,
                    word.to_lowercase(),
                    "non-lowercase keyword {word:?} for {symbol:?}"
                );
                assert!(
                    seen.insert(word.as_str()),
                    "duplicate keyword {word:?} for {symbol:?}"
                );
                if word.chars().any(|c| ('\u{4E00}'..='\u{9FFF}').contains(&c)) {
                    has_zh = true;
                }
                if word.chars().any(|c| c.is_ascii_lowercase()) {
                    has_en = true;
                }
            }
            assert!(has_zh, "missing Chinese keyword for {symbol:?}");
            assert!(has_en, "missing English keyword for {symbol:?}");
        }

        let mut checked_symbols = BTreeSet::new();
        for (id, raw_yaml) in BUILT_IN_KEYBOARDS {
            let layout = resolve_mobile_layout_from_yaml(raw_yaml);

            let mut symbol_row_groups: Vec<(&str, &[Vec<crate::mobile_layout::MobileKey>])> =
                vec![("symbols", &layout.symbol_rows)];
            for (name, rows) in &layout.layers {
                if name.starts_with("symbols") && !name.starts_with("symbols_emoji") {
                    symbol_row_groups.push((name.as_str(), rows.as_slice()));
                }
            }

            for (layer_name, rows) in symbol_row_groups {
                for row in rows {
                    for key in row {
                        if key.action.is_some() {
                            continue;
                        }
                        let text = key
                            .value
                            .as_deref()
                            .filter(|value| !value.is_empty())
                            .unwrap_or(key.label.as_str());
                        if text.is_empty() {
                            continue;
                        }
                        checked_symbols.insert(text.to_string());
                        assert!(
                            keywords.contains_key(text),
                            "built-in symbol {text:?} from {id}/{layer_name} missing in symbol-keywords.json"
                        );
                    }
                }
            }
        }

        assert!(
            checked_symbols.len() >= 600,
            "expected all built-in symbol layers to be checked, got {}",
            checked_symbols.len()
        );
    }

    #[test]
    fn variants_merge_inheritance_and_override_semantics() {
        let yaml = r##"
version: 2
meta:
  id: my.merge_test
  name: 合并测试
  variantName: 主布局
  recommendedSchemas: [schema_a]
inheritsDefaultLayers: true
height: 250
keyGroups:
  baseGroup:
    light: { background: "#FFFFFF" }
  overrideGroup:
    light: { background: "#111111" }
rows:
  - [ { label: "a", value: "a" } ]
layers:
  layer_a:
    - [ { label: "LA", value: "LA" } ]
  layer_b:
    - [ { label: "LB", value: "LB" } ]
variants:
  - id: alt
    name: 变体一
    height: 280
    keyGroups:
      overrideGroup:
        light: { background: "#222222" }
      extraGroup:
        light: { background: "#333333" }
    layers:
      layer_b:
        - [ { label: "LB2", value: "LB2" } ]
      layer_c:
        - [ { label: "LC", value: "LC" } ]
    rows:
      - [ { label: "b", value: "b" } ]
  - id: custom_rec
    name: 变体二
    recommendedSchemas: [schema_b, schema_c]
"##;
        let (stored, warnings) = parse_stored_keyboard(yaml, "my.merge_test", false).unwrap();
        assert!(warnings.is_empty(), "unexpected warnings: {warnings:?}");
        assert_eq!(stored.variants.len(), 3);
        assert_eq!(stored.variants[0].id, "main");
        assert_eq!(stored.variants[0].name, "主布局");

        let alt_layout = stored.resolve_layout_for_variant(Some("alt")).unwrap();
        assert_eq!(alt_layout.height, 280.0);
        assert_eq!(alt_layout.rows[0][0].label, "b");
        assert_eq!(alt_layout.recommended_schemas, ["schema_a"]);
        assert_eq!(
            alt_layout.key_groups["baseGroup"].light.as_ref().unwrap().background.as_deref(),
            Some("#FFFFFF")
        );
        assert_eq!(
            alt_layout.key_groups["overrideGroup"].light.as_ref().unwrap().background.as_deref(),
            Some("#222222")
        );
        assert_eq!(
            alt_layout.key_groups["extraGroup"].light.as_ref().unwrap().background.as_deref(),
            Some("#333333")
        );
        assert_eq!(alt_layout.layers["layer_a"][0][0].label, "LA");
        assert_eq!(alt_layout.layers["layer_b"][0][0].label, "LB2");
        assert_eq!(alt_layout.layers["layer_c"][0][0].label, "LC");

        let custom_rec_layout = stored.resolve_layout_for_variant(Some("custom_rec")).unwrap();
        assert_eq!(custom_rec_layout.height, 250.0);
        assert_eq!(custom_rec_layout.rows[0][0].label, "a");
        assert_eq!(custom_rec_layout.recommended_schemas, ["schema_b", "schema_c"]);
        assert_eq!(
            stored.summary_union_recommended_schemas(),
            ["schema_a", "schema_b", "schema_c"]
        );
    }

    #[test]
    fn broken_variants_are_skipped_with_warnings_while_main_works() {
        let (dir, path) = temp_keyboard_path("broken-variants");
        let import_json = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.broken_vars", "name": "含坏变体", "variantName": "主" },
            "rows": [[{"label": "q", "value": "q"}]],
            "variants": [
                "not-an-object",
                {"id": "main", "name": "非法main"},
                {"id": "BadUpper", "name": "大写ID"},
                {"id": "has#hash", "name": "井号ID"},
                {"id": "empty_name", "name": "   "},
                {"id": "too_long_name", "name": "一二三四五六七八九十一二三四五六七八九十一"},
                {"id": "empty_rows", "name": "空行", "rows": []},
                {"id": "missing_label", "name": "缺标签", "rows": [[{"value": "x"}]]},
                {"id": "bad_groups", "name": "坏分组", "keyGroups": "oops"},
                {"id": "bad_height", "name": "坏高度", "height": "not-a-number"},
                {
                    "id": "good1",
                    "name": "好变体1",
                    "rows": [[{"label": "g1", "value": "a", "gapLeft": "bad", "gapRight": 9.0}]]
                },
                {"id": "good1", "name": "重复ID", "rows": [[{"label": "dup"}]]},
                {"id": "good2", "name": "好2"},
                {"id": "good3", "name": "好3"},
                {"id": "good4", "name": "好4"},
                {"id": "good5", "name": "好5"},
                {"id": "good6", "name": "好6"},
                {"id": "good7", "name": "好7"},
                {"id": "good8", "name": "好8"},
                {"id": "good9", "name": "超过上限"}
            ]
        });

        let preview = preview_keyboard_import(&path, &import_json.to_string()).unwrap();
        assert_eq!(preview.name, "含坏变体");
        assert!(
            preview.warnings.len() >= 11,
            "expected warnings for all broken/duplicate/excess variants, got {:?}",
            preview.warnings
        );

        let imported = import_keyboard(&path, &import_json.to_string(), false).unwrap();
        let list = list_keyboards(&path).unwrap();
        let kb = list.iter().find(|k| k.id == imported.id).unwrap();
        // Main + 8 valid variants (good1..good8); good9 and all broken entries skipped.
        assert_eq!(kb.variants.len(), 9);
        assert_eq!(kb.variants[0].id, format!("{}#main", imported.id));
        assert_eq!(kb.variants[1].id, format!("{}#good1", imported.id));
        assert_eq!(kb.variants[8].id, format!("{}#good8", imported.id));

        // Bad key gaps inside good1 were sanitized without dropping good1.
        let good1_doc = get_keyboard_document(&path, &format!("{}#good1", imported.id)).unwrap();
        let good1_json: Value = serde_json::from_str(&good1_doc.layout_json).unwrap();
        assert_eq!(good1_json["rows"][0][0]["label"], "g1");
        assert!(good1_json["rows"][0][0].get("gapLeft").is_none());
        assert!(good1_json["rows"][0][0].get("gapRight").is_none());

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn old_ids_migrate_in_every_entry_point() {
        let (dir, path) = temp_keyboard_path("old-ids");

        // 1. apply_keyboard
        let applied30 = apply_keyboard(&path, "keytao.keytao30").unwrap();
        assert_eq!(applied30.id, "keytao.keytao26");
        assert!(applied30.current);
        assert!(applied30
            .variants
            .iter()
            .any(|v| v.id == "keytao.keytao26#semicolon" && v.current));

        let applied4x4 = apply_keyboard(&path, "keytao.lssp_4x4").unwrap();
        assert_eq!(applied4x4.id, "keytao.lssp_3x5");
        assert!(applied4x4
            .variants
            .iter()
            .any(|v| v.id == "keytao.lssp_3x5#4x4" && v.current));

        let applied_calm = apply_keyboard(&path, "keytao.calm26").unwrap();
        assert_eq!(applied_calm.id, "keytao.qwerty26");
        assert!(applied_calm.current);

        // 2. get_keyboard_document
        let doc30 = get_keyboard_document(&path, "keytao.keytao30").unwrap();
        assert_eq!(doc30.id, "keytao.keytao26#semicolon");
        let doc4x4 = get_keyboard_document(&path, "keytao.lssp_4x4").unwrap();
        assert_eq!(doc4x4.id, "keytao.lssp_3x5#4x4");
        let doc_calm = get_keyboard_document(&path, "keytao.calm26").unwrap();
        assert_eq!(doc_calm.id, "keytao.qwerty26");

        // 3. save_keyboard_document auto-forks built-in carrying all variants
        let mut edit4x4: Value = serde_json::from_str(&doc4x4.layout_json).unwrap();
        edit4x4["rows"][0][1]["label"] = "B!".into();
        let saved4x4 =
            save_keyboard_document(&path, "keytao.lssp_4x4", &edit4x4.to_string(), true).unwrap();
        assert!(!saved4x4.built_in);
        assert!(saved4x4.id.starts_with("my.lssp_3x5-"), "unexpected id: {}", saved4x4.id);
        assert_eq!(saved4x4.variants.len(), 2);
        let expected_v4 = format!("{}#4x4", saved4x4.id);
        assert!(saved4x4
            .variants
            .iter()
            .any(|v| v.id == expected_v4 && v.current));

        // 4. duplicate_keyboard & export_keyboard
        let dup30 = duplicate_keyboard(&path, "keytao.keytao30", Some("分号副本")).unwrap();
        assert_eq!(dup30.variants.len(), 2);
        let exp30 = export_keyboard(&path, "keytao.keytao30").unwrap();
        assert_eq!(exp30.id, "keytao.keytao26");
        assert!(exp30.json.contains("\"semicolon\""));

        // 5. preview_keyboard_import & import_keyboard with legacy meta.id
        let legacy_json = serde_json::json!({
            "version": 2,
            "meta": { "id": "keytao.keytao30", "name": "旧版分号" },
            "rows": [[{"label": "q", "value": "q"}]]
        });
        let preview = preview_keyboard_import(&path, &legacy_json.to_string()).unwrap();
        assert!(preview.built_in_conflict);
        assert!(preview.conflict);
        let imported = import_keyboard(&path, &legacy_json.to_string(), true).unwrap();
        assert_eq!(imported.disposition, "copied");
        assert!(imported.id.starts_with("my.keytao30-"), "unexpected id: {}", imported.id);

        // 6. delete_keyboard & rename_keyboard reject legacy built-in ids
        for legacy in ["keytao.keytao30", "keytao.lssp_4x4", "keytao.calm26"] {
            assert!(delete_keyboard(&path, legacy).is_err(), "delete {legacy}");
            assert!(
                rename_keyboard(&path, legacy, "nope").is_err(),
                "rename {legacy}"
            );
        }

        // 7. User own copy in keyboards/ whose meta.id is a legacy built-in id cannot shadow built-in
        let shadow_file = keyboards_dir(&path).join("my.shadow.yaml");
        fs::write(
            &shadow_file,
            "version: 2\nmeta:\n  id: keytao.keytao30\n  name: Shadow\nrows:\n  - [{label: s, value: s}]\n",
        )
        .unwrap();
        let list = list_keyboards(&path).unwrap();
        assert!(list.iter().any(|k| k.id == "my.shadow" && !k.built_in));
        assert!(!list.iter().any(|k| k.id == "keytao.keytao30"));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn last_used_variant_persists_and_drives_plain_apply_and_preview() {
        let (dir, path) = temp_keyboard_path("last-variant");

        apply_keyboard(&path, "keytao.keytao26#semicolon").unwrap();
        let semicolon_preview = list_keyboards(&path)
            .unwrap()
            .into_iter()
            .find(|k| k.id == "keytao.keytao26")
            .unwrap()
            .preview_layout_json;

        // Switch away to qwerty26: keyboard.yaml preserves lastVariants for keytao.keytao26.
        apply_keyboard(&path, "keytao.qwerty26").unwrap();
        let raw_compiled = fs::read_to_string(&path).unwrap();
        assert!(raw_compiled.contains(KEYBOARD_LAST_VARIANTS_FIELD));
        assert!(resolve_compiled_builtin(&raw_compiled).is_some());

        // List still shows semicolon preview for keytao.keytao26.
        let list = list_keyboards(&path).unwrap();
        let k26 = list.iter().find(|k| k.id == "keytao.keytao26").unwrap();
        assert!(!k26.current);
        assert_eq!(k26.preview_layout_json, semicolon_preview);

        // Plain id apply restores last used variant (semicolon).
        let reapplied = apply_keyboard(&path, "keytao.keytao26").unwrap();
        assert!(reapplied.current);
        assert!(reapplied
            .variants
            .iter()
            .any(|v| v.id == "keytao.keytao26#semicolon" && v.current));

        // Explicit #main switches back to main and updates last used variant.
        let main = apply_keyboard(&path, "keytao.keytao26#main").unwrap();
        assert!(main
            .variants
            .iter()
            .any(|v| v.id == "keytao.keytao26#main" && v.current));
        apply_keyboard(&path, "keytao.qwerty26").unwrap();
        let plain_again = apply_keyboard(&path, "keytao.keytao26").unwrap();
        assert!(plain_again
            .variants
            .iter()
            .any(|v| v.id == "keytao.keytao26#main" && v.current));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn recommendation_order_and_exact_matching() {
        let (dir, path) = temp_keyboard_path("recommend-order");

        // Case-insensitive exact match.
        assert_eq!(
            recommended_keyboard_for_schema(&path, "KAGIROI")
                .unwrap()
                .unwrap()
                .id,
            "keytao.japanese#romaji"
        );
        // Unknown schema with "pinyin" / "wanxiang" / "shuangpin" returns None (no word search).
        for unknown in ["my_pinyin_x", "wanxiang_custom", "shuangpin_abc", "unknown"] {
            assert!(
                recommended_keyboard_for_schema(&path, unknown)
                    .unwrap()
                    .is_none(),
                "{unknown} should not match"
            );
        }

        // Active keyboard's active variant comes first.
        apply_keyboard(&path, "keytao.keytao26#semicolon").unwrap();
        let rec_active = recommended_keyboard_for_schema(&path, "keytao")
            .unwrap()
            .unwrap();
        assert_eq!(rec_active.id, "keytao.keytao26#semicolon");
        assert!(rec_active.current);

        // Active keyboard's other variant matches before own/built-in keyboards.
        apply_keyboard(&path, "keytao.japanese#main").unwrap();
        let rec_other = recommended_keyboard_for_schema(&path, "kagiroi")
            .unwrap()
            .unwrap();
        assert_eq!(rec_other.id, "keytao.japanese#romaji");
        assert!(!rec_other.current);

        // Own keyboard comes before non-active built-ins, but after active keyboard.
        let own_yaml = r#"
version: 2
meta:
  id: my.custom_jd
  name: 我的键道
  recommendedSchemas: [keytao]
rows:
  - [ { label: "a", value: "a" } ]
"#;
        fs::create_dir_all(keyboards_dir(&path)).unwrap();
        fs::write(keyboards_dir(&path).join("my.custom_jd.yaml"), own_yaml).unwrap();

        // While japanese is active, own keyboard beats built-in keytao.keytao26.
        let rec_own = recommended_keyboard_for_schema(&path, "keytao")
            .unwrap()
            .unwrap();
        assert_eq!(rec_own.id, "my.custom_jd");

        // While keytao.keytao26#semicolon is active, active keyboard beats own keyboard.
        apply_keyboard(&path, "keytao.keytao26#semicolon").unwrap();
        let rec_active_wins = recommended_keyboard_for_schema(&path, "keytao")
            .unwrap()
            .unwrap();
        assert_eq!(rec_active_wins.id, "keytao.keytao26#semicolon");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn save_variant_stores_only_diff_and_save_main_preserves_variants() {
        let (dir, path) = temp_keyboard_path("variant-diff-save");

        // Edit built-in keytao.keytao26#semicolon -> auto-forks to my.keytao26 with diff only.
        let doc = get_keyboard_document(&path, "keytao.keytao26#semicolon").unwrap();
        let mut edited: Value = serde_json::from_str(&doc.layout_json).unwrap();
        edited["rows"][0][0]["label"] = "Q*".into();
        edited["keyGroups"]["extra"] = serde_json::json!({
            "light": { "background": "#FFEEAA" }
        });
        let saved =
            save_keyboard_document(&path, "keytao.keytao26#semicolon", &edited.to_string(), true)
                .unwrap();
        let saved_id = saved.id.clone();
        assert!(saved_id.starts_with("my.keytao26-"), "unexpected id: {saved_id}");
        assert_eq!(saved.variants.len(), 2);

        let raw_file: Value = serde_yaml::from_str(
            &fs::read_to_string(keyboards_dir(&path).join(format!("{saved_id}.yaml"))).unwrap(),
        )
        .unwrap();
        let variant_obj = raw_file["variants"][0].as_object().unwrap();
        assert_eq!(variant_obj["id"], "semicolon");
        assert!(variant_obj.contains_key("rows"));
        assert!(variant_obj.get("numberRows").is_none());
        assert!(variant_obj.get("symbolRows").is_none());
        assert!(variant_obj.get("layers").is_none());
        assert!(variant_obj.get("asciiRows").is_none());
        assert!(variant_obj.get("height").is_none());
        // stroke matches main so it is omitted; guide and extra differ from main so they are stored.
        let vgroups = variant_obj["keyGroups"].as_object().unwrap();
        assert!(!vgroups.contains_key("stroke"));
        assert!(vgroups.contains_key("guide"));
        assert!(vgroups.contains_key("extra"));

        // Save an edit to main -> variants stay intact and semicolon inherits main's new height.
        let main_ref = format!("{saved_id}#main");
        let semi_ref = format!("{saved_id}#semicolon");
        let main_doc = get_keyboard_document(&path, &main_ref).unwrap();
        let mut main_edited: Value = serde_json::from_str(&main_doc.layout_json).unwrap();
        main_edited["height"] = serde_json::json!(262.0);
        main_edited["rows"][0][0]["label"] = "M*".into();
        save_keyboard_document(&path, &main_ref, &main_edited.to_string(), false).unwrap();

        let reloaded_main: Value = serde_json::from_str(
            &get_keyboard_document(&path, &main_ref)
                .unwrap()
                .layout_json,
        )
        .unwrap();
        let reloaded_semi: Value = serde_json::from_str(
            &get_keyboard_document(&path, &semi_ref)
                .unwrap()
                .layout_json,
        )
        .unwrap();
        assert_eq!(reloaded_main["rows"][0][0]["label"], "M*");
        assert_eq!(reloaded_main["height"], 262.0);
        assert_eq!(reloaded_semi["rows"][0][0]["label"], "Q*");
        assert_eq!(reloaded_semi["height"], 262.0);

        // Duplicate, export, share string, and import round trip carry all variants.
        let dup = duplicate_keyboard(&path, &saved_id, Some("完整副本")).unwrap();
        assert_eq!(dup.variants.len(), 2);
        let exported = export_keyboard(&path, &saved_id).unwrap();
        let imported = import_keyboard(&path, &exported.share_string, false).unwrap();
        let list = list_keyboards(&path).unwrap();
        let imp_summary = list.iter().find(|k| k.id == imported.id).unwrap();
        assert_eq!(imp_summary.variants.len(), 2);
        let imp_semi: Value = serde_json::from_str(
            &get_keyboard_document(&path, &format!("{}#semicolon", imported.id))
                .unwrap()
                .layout_json,
        )
        .unwrap();
        assert_eq!(imp_semi["rows"][0][0]["label"], "Q*");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn share_text_with_variants_decodes_main_keyboard_like_v3_0_4() {
        // Exact v3.0.4 structs (no `variants`, no `variantName`, no `accessibilityLabel`):
        // v3.0.4 had no `#[serde(deny_unknown_fields)]` so unknown fields are ignored.
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct V304Meta {
            id: Option<String>,
            name: Option<String>,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct V304Key {
            label: String,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct V304Layout {
            version: Option<u32>,
            meta: Option<V304Meta>,
            rows: Option<Vec<Vec<V304Key>>>,
        }

        let (dir, path) = temp_keyboard_path("v304-compat");
        for (id, expected_name, expected_first_label) in [
            ("keytao.keytao26", "键道6", "q"),
            ("keytao.lssp_3x5", "李氏三拼", "1"),
            ("keytao.japanese", "日语", "123"),
        ] {
            let exported = export_keyboard(&path, id).unwrap();
            assert!(exported.share_string.starts_with("keytao-keyboard:2:"));
            let encoded = exported
                .share_string
                .strip_prefix("keytao-keyboard:2:")
                .unwrap();
            let compressed = URL_SAFE_NO_PAD.decode(encoded).unwrap();
            let mut out = vec![0u8; MAX_KEYBOARD_SOURCE_BYTES + 1];
            let mut dec = Decompress::new(true);
            let status = dec
                .decompress(&compressed, &mut out, FlushDecompress::Finish)
                .unwrap();
            assert_eq!(status, Status::StreamEnd);
            out.truncate(dec.total_out() as usize);
            let json_str = String::from_utf8(out).unwrap();
            let value: Value = serde_json::from_str(&json_str).unwrap();
            assert!(value.get("variants").is_some());
            let yaml = serde_yaml::to_string(&value).unwrap();
            let v304: V304Layout = serde_yaml::from_str(&yaml).unwrap();
            assert_eq!(v304.version, Some(2));
            assert_eq!(v304.meta.as_ref().and_then(|m| m.id.as_deref()), Some(id));
            assert_eq!(
                v304.meta.as_ref().and_then(|m| m.name.as_deref()),
                Some(expected_name)
            );
            assert_eq!(
                v304.rows.as_ref().unwrap()[0][0].label,
                expected_first_label
            );
        }
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn new_built_in_keyboards_bopomofo_stroke_and_japanese_match_spec() {
        let (dir, path) = temp_keyboard_path("new-keyboards");
        let shared_en = serde_json::to_value(
            resolve_mobile_layout_from_yaml(crate::mobile_layout::DEFAULT_MOBILE_LAYOUT_YAML)
                .ascii_rows,
        )
        .unwrap();

        // 1. Bopomofo
        let bop_doc = get_keyboard_document(&path, "keytao.bopomofo").unwrap();
        let bop: MobileLayout = serde_json::from_str(&bop_doc.layout_json).unwrap();
        assert_eq!(bop.rows.len(), 5);
        assert_eq!(
            bop.rows.iter().map(Vec::len).collect::<Vec<_>>(),
            [11, 10, 10, 11, 6]
        );
        assert_eq!(serde_json::to_value(&bop.ascii_rows).unwrap(), shared_en);
        for key in bop.rows.iter().flatten() {
            assert!(
                key.accessibility_label.as_deref().is_some_and(|s| !s.is_empty()),
                "bopomofo key {:?} missing accessibilityLabel",
                key.label
            );
        }
        let expected_bop = [
            ("ㄅ", "1"), ("ㄆ", "q"), ("ㄇ", "a"), ("ㄈ", "z"),
            ("ㄉ", "2"), ("ㄊ", "w"), ("ㄋ", "s"), ("ㄌ", "x"),
            ("ㄍ", "e"), ("ㄎ", "d"), ("ㄏ", "c"), ("ㄐ", "r"),
            ("ㄑ", "f"), ("ㄒ", "v"), ("ㄓ", "5"), ("ㄔ", "t"),
            ("ㄕ", "g"), ("ㄖ", "b"), ("ㄗ", "y"), ("ㄘ", "h"),
            ("ㄙ", "n"), ("ㄧ", "u"), ("ㄨ", "j"), ("ㄩ", "m"),
            ("ㄚ", "8"), ("ㄛ", "i"), ("ㄜ", "k"), ("ㄝ", ","),
            ("ㄞ", "9"), ("ㄟ", "o"), ("ㄠ", "l"), ("ㄡ", "."),
            ("ㄢ", "0"), ("ㄣ", "p"), ("ㄤ", ";"), ("ㄥ", "/"),
            ("ㄦ", "-"), ("ˊ", "6"), ("ˇ", "3"), ("ˋ", "4"), ("˙", "7"),
        ];
        for (label, code) in expected_bop {
            let key = bop
                .rows
                .iter()
                .flatten()
                .find(|k| k.label == label)
                .unwrap_or_else(|| panic!("missing bopomofo key {label}"));
            assert_eq!(key.rime_value.as_deref(), Some(code), "bopomofo {label}");
        }
        for tone in ["ˇ", "ˋ", "ˊ", "˙"] {
            let key = bop.rows[0].iter().find(|k| k.label == tone).unwrap();
            assert_eq!(key.group.as_deref(), Some("tone"), "tone key {tone}");
        }
        for (i, digit) in ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"].iter().enumerate() {
            let lp = bop.rows[0][i].long_press.as_ref().unwrap();
            assert_eq!(lp.command_type, "directInput");
            assert_eq!(lp.value.as_deref(), Some(*digit));
        }

        // 2. Stroke
        let stroke_doc = get_keyboard_document(&path, "keytao.stroke").unwrap();
        let stroke: MobileLayout = serde_json::from_str(&stroke_doc.layout_json).unwrap();
        assert_eq!(stroke.rows.len(), 4);
        assert_eq!(serde_json::to_value(&stroke.ascii_rows).unwrap(), shared_en);
        for key in stroke.rows.iter().flatten() {
            assert!(
                key.accessibility_label.as_deref().is_some_and(|s| !s.is_empty()),
                "stroke key {:?} missing accessibilityLabel",
                key.label
            );
        }
        for (label, code, sub) in [
            ("一", "h", Some("横")),
            ("丨", "s", Some("竖")),
            ("丿", "p", Some("撇")),
            ("丶", "n", Some("点捺")),
            ("乛", "z", Some("折")),
            ("分词", "'", None),
        ] {
            let key = stroke
                .rows
                .iter()
                .flatten()
                .find(|k| k.label == label)
                .unwrap_or_else(|| panic!("missing stroke key {label}"));
            assert_eq!(key.rime_value.as_deref(), Some(code), "stroke {label}");
            if let Some(sub_name) = sub {
                assert_eq!(
                    key.slots.as_ref().and_then(|s| s.bottom_center.as_deref()),
                    Some(sub_name)
                );
            }
        }

        // 3. Japanese (12-key main + 26-key romaji)
        let jp12_doc = get_keyboard_document(&path, "keytao.japanese#main").unwrap();
        let jp12: MobileLayout = serde_json::from_str(&jp12_doc.layout_json).unwrap();
        assert_eq!(jp12.rows.len(), 4);
        assert_eq!(serde_json::to_value(&jp12.ascii_rows).unwrap(), shared_en);
        for key in jp12.rows.iter().flatten() {
            assert!(
                key.accessibility_label.as_deref().is_some_and(|s| !s.is_empty()),
                "jp12 key {:?} missing accessibilityLabel",
                key.label
            );
        }
        let kana_groups = [
            ("あ", "a", ("い", "b"), ("う", "c"), ("え", "d"), ("お", "e")),
            ("か", "f", ("き", "g"), ("く", "i"), ("け", "j"), ("こ", "k")),
            ("さ", "l", ("し", "m"), ("す", "n"), ("せ", "o"), ("そ", "p")),
            ("た", "q", ("ち", "r"), ("つ", "s"), ("て", "t"), ("と", "u")),
            ("な", "v", ("に", "w"), ("ぬ", "x"), ("ね", "y"), ("の", "z")),
            ("は", "A", ("ひ", "B"), ("ふ", "C"), ("へ", "D"), ("ほ", "E")),
            ("ま", "F", ("み", "G"), ("む", "H"), ("め", "I"), ("も", "J")),
            ("ら", "N", ("り", "O"), ("る", "P"), ("れ", "Q"), ("ろ", "R")),
        ];
        for (tap, tc, (l, lc), (u, uc), (r, rc), (d, dc)) in kana_groups {
            let key = jp12.rows.iter().flatten().find(|k| k.label == tap).unwrap();
            assert_eq!(key.rime_value.as_deref(), Some(tc));
            assert_eq!(key.swipe_left.as_ref().and_then(|c| c.value.as_deref()), Some(lc));
            assert_eq!(key.swipe_up.as_ref().and_then(|c| c.value.as_deref()), Some(uc));
            assert_eq!(key.swipe_right.as_ref().and_then(|c| c.value.as_deref()), Some(rc));
            assert_eq!(key.swipe_down.as_ref().and_then(|c| c.value.as_deref()), Some(dc));
            let slots = key.slots.as_ref().unwrap();
            assert_eq!(slots.center_left.as_deref(), Some(l));
            assert_eq!(slots.top_center.as_deref(), Some(u));
            assert_eq!(slots.center_right.as_deref(), Some(r));
            assert_eq!(slots.bottom_center.as_deref(), Some(d));
        }
        let dakuten = jp12.rows[3].iter().find(|k| k.label == "゛゜小").unwrap();
        assert_eq!(dakuten.rime_value.as_deref(), Some("X"));
        let enter12 = jp12.rows[2].last().unwrap();
        assert_eq!(enter12.row_span, Some(2));

        let jp26_doc = get_keyboard_document(&path, "keytao.japanese#romaji").unwrap();
        let jp26: MobileLayout = serde_json::from_str(&jp26_doc.layout_json).unwrap();
        assert_eq!(jp26.rows.len(), 4);
        assert_eq!(serde_json::to_value(&jp26.ascii_rows).unwrap(), shared_en);
        for key in jp26.rows.iter().flatten() {
            assert!(
                key.accessibility_label.as_deref().is_some_and(|s| !s.is_empty()),
                "jp26 key {:?} missing accessibilityLabel",
                key.label
            );
        }
        let letters: String = jp26
            .rows
            .iter()
            .flatten()
            .filter_map(|k| k.value.as_deref())
            .filter(|v| v.len() == 1 && v.as_bytes()[0].is_ascii_lowercase())
            .collect();
        assert_eq!(letters, "qwertyuiopasdfghjklzxcvbnm");
        assert!(jp26.rows[3]
            .iter()
            .any(|k| k.label == "ー" && k.rime_value.as_deref() == Some("-")));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn qwerty26_recommends_rime_frost_moqi_single_xh_snow_pinyin_and_terra_pinyin_12345() {
        let (dir, path) = temp_keyboard_path("qwerty26-extra-schemas");
        for schema in [
            "rime_frost_moqi_single_xh",
            "snow_pinyin",
            "terra_pinyin_12345",
        ] {
            let rec = recommended_keyboard_for_schema(&path, schema)
                .unwrap()
                .unwrap_or_else(|| panic!("expected recommendation for {schema}"));
            assert_eq!(rec.id, "keytao.qwerty26", "schema {schema}");
        }
        let _ = fs::remove_dir_all(dir);
    }

    fn encode_test_share_string(json: &str) -> String {
        let mut encoder = ZlibEncoder::new(Vec::new(), Compression::default());
        encoder.write_all(json.as_bytes()).unwrap();
        let compressed = encoder.finish().unwrap();
        format!(
            "{KEYBOARD_SHARE_PREFIX}{KEYBOARD_SOURCE_VERSION}:{}",
            URL_SAFE_NO_PAD.encode(compressed)
        )
    }

    #[test]
    fn wrong_field_types_are_refused_naming_field_on_import_and_save_while_ime_falls_back() {
        let (dir, path) = temp_keyboard_path("wrong-field-types");
        let base_source = || {
            serde_json::json!({
                "version": 2,
                "meta": { "id": "my.badtype", "name": "Bad Type" },
                "rows": [[{"label": "CUSTOM", "value": "z"}]]
            })
        };

        let bad_cases: Vec<(&str, Value)> = vec![
            ("height", {
                let mut v = base_source();
                v["height"] = serde_json::json!("tall");
                v
            }),
            ("meta.name", {
                let mut v = base_source();
                v["meta"]["name"] = serde_json::json!(12345);
                v
            }),
            ("weight", {
                let mut v = base_source();
                v["rows"][0][0]["weight"] = serde_json::json!("wide");
                v
            }),
            ("action", {
                let mut v = base_source();
                v["rows"][0][0]["action"] = serde_json::json!("click");
                v
            }),
            ("numberRow", {
                let mut v = base_source();
                v["numberRow"] = serde_json::json!("bogus");
                v
            }),
            ("keyGroups", {
                let mut v = base_source();
                v["keyGroups"] = serde_json::json!("oops");
                v
            }),
        ];

        for (expected_field, doc) in &bad_cases {
            let json_str = doc.to_string();
            let share_str = encode_test_share_string(&json_str);
            for (door, input) in [("file_json", json_str.as_str()), ("share_text", share_str.as_str())] {
                let err = preview_keyboard_import(&path, input)
                    .expect_err(&format!("preview ({door}) must refuse {expected_field}"));
                assert!(
                    err.contains(expected_field),
                    "preview ({door}) error for {expected_field} must name field, got: {err}"
                );
                let err = import_keyboard(&path, input, false)
                    .expect_err(&format!("import ({door}) must refuse {expected_field}"));
                assert!(
                    err.contains(expected_field),
                    "import ({door}) error for {expected_field} must name field, got: {err}"
                );
            }
        }

        // Saving door also refuses wrong field types with a Chinese message naming the field.
        let doc = get_keyboard_document(&path, "keytao.qwerty26").unwrap();
        let save_cases: Vec<(&str, Value)> = vec![
            ("height", {
                let mut v: Value = serde_json::from_str(&doc.layout_json).unwrap();
                v["height"] = serde_json::json!("tall");
                v
            }),
            ("name", {
                let mut v: Value = serde_json::from_str(&doc.layout_json).unwrap();
                v["name"] = serde_json::json!(12345);
                v
            }),
            ("weight", {
                let mut v: Value = serde_json::from_str(&doc.layout_json).unwrap();
                v["rows"][0][0]["weight"] = serde_json::json!("wide");
                v
            }),
            ("action", {
                let mut v: Value = serde_json::from_str(&doc.layout_json).unwrap();
                v["rows"][0][0]["action"] = serde_json::json!("click");
                v
            }),
            ("numberRow", {
                let mut v: Value = serde_json::from_str(&doc.layout_json).unwrap();
                v["numberRow"] = serde_json::json!("bogus");
                v
            }),
            ("keyGroups", {
                let mut v: Value = serde_json::from_str(&doc.layout_json).unwrap();
                v["keyGroups"] = serde_json::json!("oops");
                v
            }),
        ];
        for (expected_field, payload) in &save_cases {
            let err = save_keyboard_document(&path, "keytao.qwerty26", &payload.to_string(), false)
                .expect_err(&format!("save must refuse {expected_field}"));
            assert!(
                err.contains(expected_field),
                "save error for {expected_field} must name field, got: {err}"
            );
        }

        // Tolerant resolution drops only the damaged field (`height: "tall"`) and keeps user rows.
        fs::write(&path, "height: \"tall\"\nrows: [[{label: CUSTOM, value: z}]]\n").unwrap();
        let ime = crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert_eq!(ime.rows[0][0].label, "CUSTOM");
        assert_eq!(ime.height, 238.0);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn deeply_nested_keyboard_message_asks_for_newer_app() {
        let (dir, path) = temp_keyboard_path("deep-nesting");
        let mut nested = serde_json::json!("leaf");
        for _ in 0..35 {
            nested = serde_json::json!({ "a": nested });
        }
        let deep = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.deep", "name": "Deep" },
            "rows": [[{"label": "q"}]],
            "extra": nested
        })
        .to_string();
        let err = preview_keyboard_import(&path, &deep).unwrap_err();
        assert!(
            err.contains("更新版"),
            "deep nesting error must say newer version is needed, got: {err}"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn save_keyboard_document_rejects_any_empty_row() {
        let (dir, path) = temp_keyboard_path("save-empty-row");
        let doc = get_keyboard_document(&path, "keytao.qwerty26").unwrap();
        let mut layout: Value = serde_json::from_str(&doc.layout_json).unwrap();
        layout["rows"].as_array_mut().unwrap().push(serde_json::json!([]));
        let err = save_keyboard_document(&path, &doc.id, &layout.to_string(), false)
            .expect_err("save must reject layout containing an empty row");
        assert!(
            err.contains("按键行") || err.contains("空"),
            "unexpected error: {err}"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn save_uses_inherits_default_layers_stays_compact_and_shrinks_legacy_long_files() {
        let (dir, path) = temp_keyboard_path("compact-save");

        let count_rows_and_keys = |val: &Value| -> (usize, usize) {
            fn count_matrix(v: &Value, r: &mut usize, k: &mut usize) {
                if let Some(rows) = v.as_array() {
                    for row in rows {
                        *r += 1;
                        if let Some(keys) = row.as_array() {
                            *k += keys.len();
                        }
                    }
                }
            }
            fn count_container(obj: &Map<String, Value>, r: &mut usize, k: &mut usize) {
                for f in ["rows", "asciiRows", "numberRows", "symbolRows"] {
                    if let Some(v) = obj.get(f) {
                        count_matrix(v, r, k);
                    }
                }
                if let Some(layers) = obj.get("layers").and_then(Value::as_object) {
                    for lv in layers.values() {
                        if let Some(rows) = lv.as_object().and_then(|m| m.get("rows")) {
                            count_matrix(rows, r, k);
                        } else {
                            count_matrix(lv, r, k);
                        }
                    }
                }
            }
            let (mut r, mut k) = (0, 0);
            if let Some(obj) = val.as_object() {
                count_container(obj, &mut r, &mut k);
                if let Some(vars) = obj.get("variants").and_then(Value::as_array) {
                    for v in vars {
                        if let Some(vo) = v.as_object() {
                            count_container(vo, &mut r, &mut k);
                        }
                    }
                }
            }
            (r, k)
        };

        for ref_id in [
            "keytao.qwerty26",
            "keytao.keytao26#main",
            "keytao.keytao26#semicolon",
            "keytao.japanese#main",
            "keytao.japanese#romaji",
        ] {
            let doc = get_keyboard_document(&path, ref_id).unwrap();
            let mut edited: Value = serde_json::from_str(&doc.layout_json).unwrap();
            edited["rows"][0][0]["label"] = serde_json::json!("改");
            let saved = save_keyboard_document(&path, ref_id, &edited.to_string(), false).unwrap();

            // Reload target and verify exact keys + change.
            let target_reload_id = match ref_id.split_once('#') {
                Some((_, v)) => format!("{}#{v}", saved.id),
                None => saved.id.clone(),
            };
            let reloaded: Value = serde_json::from_str(
                &get_keyboard_document(&path, &target_reload_id)
                    .unwrap()
                    .layout_json,
            )
            .unwrap();
            assert_eq!(reloaded["rows"], edited["rows"], "{ref_id}: rows mismatch");
            assert_eq!(
                reloaded["asciiRows"], edited["asciiRows"],
                "{ref_id}: asciiRows mismatch"
            );
            assert_eq!(
                reloaded["numberRows"], edited["numberRows"],
                "{ref_id}: numberRows mismatch"
            );
            assert_eq!(
                reloaded["symbolRows"], edited["symbolRows"],
                "{ref_id}: symbolRows mismatch"
            );
            assert_eq!(
                reloaded["layers"], edited["layers"],
                "{ref_id}: layers mismatch"
            );

            // Emoji and symbol category pages remain inherited, keeping exports compact
            // even though rows, asciiRows, numberRows, symbolRows, numberRow and sizes are explicit.
            let exported = export_keyboard(&path, &saved.id).unwrap();
            assert!(
                exported.share_string.len() <= 8000,
                "{ref_id}: share_string too long ({} chars > 8000)",
                exported.share_string.len()
            );
            let exported_val: Value = serde_json::from_str(&exported.json).unwrap();
            assert_eq!(
                exported_val["inheritsDefaultLayers"],
                serde_json::json!(true),
                "{ref_id}: must save with inheritsDefaultLayers: true"
            );
            let (rows, keys) = count_rows_and_keys(&exported_val);
            assert!(rows <= 200, "{ref_id}: rows {rows} > 200");
            assert!(keys <= 2000, "{ref_id}: keys {keys} > 2000");

            // Clean up forked keyboard so next iteration starts fresh.
            delete_keyboard(&path, &saved.id).unwrap();
        }

        // Changing a key inside a default layer writes that layer in full and omits untouched default layers.
        let doc = get_keyboard_document(&path, "keytao.qwerty26").unwrap();
        let mut edited_layer: Value = serde_json::from_str(&doc.layout_json).unwrap();
        edited_layer["layers"]["symbols_math"][0][0]["label"] = serde_json::json!("±");
        let saved_layer =
            save_keyboard_document(&path, "keytao.qwerty26", &edited_layer.to_string(), false)
                .unwrap();
        let raw_saved: Value = serde_yaml::from_str(
            &fs::read_to_string(keyboards_dir(&path).join(format!("{}.yaml", saved_layer.id)))
                .unwrap(),
        )
        .unwrap();
        assert_eq!(raw_saved["inheritsDefaultLayers"], serde_json::json!(true));
        let saved_layers = raw_saved["layers"].as_object().unwrap();
        assert!(saved_layers.contains_key("symbols_math"));
        assert_eq!(
            saved_layers.len(),
            1,
            "untouched default layers must not be written: {:?}",
            saved_layers.keys().collect::<Vec<_>>()
        );
        let reloaded_layer: Value = serde_json::from_str(
            &get_keyboard_document(&path, &saved_layer.id)
                .unwrap()
                .layout_json,
        )
        .unwrap();
        assert_eq!(reloaded_layer["layers"]["symbols_math"][0][0]["label"], "±");
        assert!(reloaded_layer["layers"]["symbols_en"].is_array());

        // A long-form file saved by an older App (inheritsDefaultLayers: false, all default layers materialized)
        // shrinks to compact form on the next save while keeping identical keys.
        let mut long_val: Value = serde_json::from_str(&doc.layout_json).unwrap();
        long_val["id"] = serde_json::json!("my.legacy_long");
        long_val["name"] = serde_json::json!("Legacy Long");
        long_val["rows"][0][0]["label"] = serde_json::json!("旧");
        let mut long_source = long_val.clone();
        let obj = long_source.as_object_mut().unwrap();
        for k in [
            "id",
            "name",
            "builtIn",
            "adaptiveHeight",
            "author",
            "description",
            "recommendedSchemas",
            "hasMnemonics",
            "clipboardRowHeight",
            "clipboardDeleteHitWidth",
        ] {
            obj.remove(k);
        }
        obj.insert("version".into(), serde_json::json!(2));
        obj.insert("inheritsDefaultLayers".into(), serde_json::json!(false));
        obj.insert(
            "meta".into(),
            serde_json::json!({"id": "my.legacy_long", "name": "Legacy Long"}),
        );
        let long_yaml = serde_yaml::to_string(&long_source).unwrap();
        assert!(long_yaml.len() > 80_000, "fixture should be long-form");
        let long_file = keyboards_dir(&path).join("my.legacy_long.yaml");
        fs::create_dir_all(long_file.parent().unwrap()).unwrap();
        fs::write(&long_file, &long_yaml).unwrap();

        let loaded_long = get_keyboard_document(&path, "my.legacy_long").unwrap();
        save_keyboard_document(&path, "my.legacy_long", &loaded_long.layout_json, false).unwrap();
        let shrunk_yaml = fs::read_to_string(&long_file).unwrap();
        assert!(
            shrunk_yaml.len() < 30_000,
            "legacy long file did not shrink: {} bytes",
            shrunk_yaml.len()
        );
        let exported_shrunk = export_keyboard(&path, "my.legacy_long").unwrap();
        assert!(!exported_shrunk.use_file);
        let reloaded_shrunk = get_keyboard_document(&path, "my.legacy_long").unwrap();
        let reloaded_shrunk_val: Value = serde_json::from_str(&reloaded_shrunk.layout_json).unwrap();
        assert_eq!(reloaded_shrunk_val["rows"][0][0]["label"], "旧");
        assert_eq!(reloaded_shrunk_val["numberRows"], long_val["numberRows"]);
        assert_eq!(reloaded_shrunk_val["layers"], long_val["layers"]);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn own_copy_follows_the_screen_until_a_size_is_edited() {
        let (dir, path) = temp_keyboard_path("adaptive-copy");
        let open = |id: &str| -> Value {
            serde_json::from_str(&get_keyboard_document(&path, id).unwrap().layout_json).unwrap()
        };
        let save = |id: &str, layout: &Value| {
            save_keyboard_document(&path, id, &layout.to_string(), true)
                .unwrap()
                .id
        };
        for (built_in, other) in [
            ("keytao.lssp_3x5", Some("4x4")),
            ("keytao.keytao26#semicolon", Some("main")),
            ("keytao.qwerty26", None),
        ] {
            let mut layout = open(built_in);
            layout["rows"][0][0]["label"] = "x".into();
            let copy = save(built_in, &layout);
            let edited = match built_in.split_once('#') {
                Some((_, variant)) => format!("{copy}#{variant}"),
                None => copy.clone(),
            };
            for id in [Some(edited.clone()), other.map(|v| format!("{copy}#{v}"))]
                .iter()
                .flatten()
            {
                assert_eq!(open(id)["adaptiveHeight"], Value::Bool(true), "{id}");
            }

            let mut layout = open(&edited);
            assert_eq!(layout["rows"][0][0]["label"], "x");
            layout["height"] = 250.into();
            save(&edited, &layout);
            let layout = open(&edited);
            assert_eq!(layout["adaptiveHeight"], Value::Bool(false), "{edited}");
            save(&edited, &layout);
            assert_eq!(
                open(&edited)["adaptiveHeight"],
                Value::Bool(false),
                "{edited}"
            );
        }
        for field in ["height", "verticalGap", "candidateBarHeight"] {
            let mut layout = open("keytao.qwerty26");
            layout[field] = (layout[field].as_f64().unwrap() + 2.0).into();
            let copy = save("keytao.qwerty26", &layout);
            assert_eq!(open(&copy)["adaptiveHeight"], Value::Bool(false), "{field}");
        }
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn save_main_copies_removed_group_and_layer_to_variants_and_preserves_fields() {
        let (dir, path) = temp_keyboard_path("rebase-and-preserve");
        let kb_yaml = r##"
version: 2
customTopField: 42
adaptiveHeight: true
meta:
  id: my.preserve
  name: Preserve Test
  variantName: 主
  description: initial desc
  author: Tester
  customMetaField: hello
numberRow: auto
height: 240
keyGroups:
  used_g:
    light: { background: "#112233" }
  unused_g:
    light: { background: "#445566" }
layers:
  used_l:
    - [ { label: "L1", value: "l1", group: "used_g" } ]
  unused_l:
    - [ { label: "U1", value: "u1" } ]
rows:
  - [ { label: "a", value: "a", group: "used_g", action: { type: keyboardMode, value: used_l } } ]
variants:
  - id: alt
    name: 副
    customVariantField: ["keep-me"]
    rows:
      - [ { label: "b", value: "b", action: { type: keyboardMode, value: used_l } } ]
"##;
        let kb_file = keyboards_dir(&path).join("my.preserve.yaml");
        fs::create_dir_all(kb_file.parent().unwrap()).unwrap();
        fs::write(&kb_file, kb_yaml).unwrap();

        // 1. Save #alt with updated description and modified key: unknown fields, adaptiveHeight, description survive.
        let alt_doc = get_keyboard_document(&path, "my.preserve#alt").unwrap();
        let mut alt_val: Value = serde_json::from_str(&alt_doc.layout_json).unwrap();
        assert_eq!(alt_val["adaptiveHeight"], serde_json::json!(true));
        alt_val["description"] = serde_json::json!("updated desc");
        alt_val["rows"][0][0]["label"] = serde_json::json!("b2");
        save_keyboard_document(&path, "my.preserve#alt", &alt_val.to_string(), false).unwrap();

        let after_alt: Value = serde_yaml::from_str(&fs::read_to_string(&kb_file).unwrap()).unwrap();
        assert_eq!(after_alt["customTopField"], serde_json::json!(42));
        assert_eq!(after_alt["adaptiveHeight"], serde_json::json!(true));
        assert_eq!(after_alt["meta"]["customMetaField"], serde_json::json!("hello"));
        assert_eq!(after_alt["meta"]["description"], serde_json::json!("updated desc"));
        assert_eq!(
            after_alt["variants"][0]["customVariantField"],
            serde_json::json!(["keep-me"])
        );

        // 2. Save #main: change height/numberRow (wanted to reach #alt), remove used_g/unused_g/used_l/unused_l.
        //    used_l (and transitively used_g referenced inside used_l) must be copied into #alt;
        //    unused_g and unused_l must NOT be copied; unknown fields survive. The edited
        //    height counts, so the automatic one ends.
        let main_doc = get_keyboard_document(&path, "my.preserve#main").unwrap();
        let mut main_val: Value = serde_json::from_str(&main_doc.layout_json).unwrap();
        main_val["height"] = serde_json::json!(280.0);
        main_val["numberRow"] = serde_json::json!("hidden");
        main_val["keyGroups"].as_object_mut().unwrap().clear();
        main_val["layers"].as_object_mut().unwrap().remove("used_l");
        main_val["layers"].as_object_mut().unwrap().remove("unused_l");
        main_val["rows"][0][0]["group"] = Value::Null;
        save_keyboard_document(&path, "my.preserve#main", &main_val.to_string(), false).unwrap();

        let after_main: Value =
            serde_yaml::from_str(&fs::read_to_string(&kb_file).unwrap()).unwrap();
        assert_eq!(after_main["customTopField"], serde_json::json!(42));
        assert_eq!(after_main["adaptiveHeight"], Value::Null);
        assert_eq!(after_main["meta"]["customMetaField"], serde_json::json!("hello"));
        assert_eq!(after_main["meta"]["description"], serde_json::json!("updated desc"));
        assert_eq!(
            after_main["variants"][0]["customVariantField"],
            serde_json::json!(["keep-me"])
        );

        let reloaded_alt: Value = serde_json::from_str(
            &get_keyboard_document(&path, "my.preserve#alt")
                .unwrap()
                .layout_json,
        )
        .unwrap();
        assert_eq!(reloaded_alt["height"], serde_json::json!(280.0));
        assert_eq!(reloaded_alt["numberRow"], serde_json::json!("hidden"));
        assert_eq!(reloaded_alt["adaptiveHeight"], serde_json::json!(false));
        assert!(
            reloaded_alt["keyGroups"].get("used_g").is_some(),
            "used_g must be copied into #alt when removed from #main"
        );
        assert!(
            reloaded_alt["keyGroups"].get("unused_g").is_none(),
            "unused_g must not be copied into #alt"
        );
        assert!(
            reloaded_alt["layers"].get("used_l").is_some(),
            "used_l must be copied into #alt when removed from #main"
        );
        assert!(
            reloaded_alt["layers"].get("unused_l").is_none(),
            "unused_l must not be copied into #alt"
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn variant_can_remove_inherited_group_and_layer_with_null_and_alpha3_reads_main() {
        let (dir, path) = temp_keyboard_path("variant-null-delete");
        let kb_yaml = r##"
version: 2
meta:
  id: my.var_del
  name: Variant Delete
  variantName: 主
keyGroups:
  g1:
    light: { background: "#112233" }
layers:
  custom_l:
    - [ { label: "C1", value: "c1" } ]
rows:
  - [ { label: "m", value: "m", group: "g1" } ]
variants:
  - id: alt
    name: 副
    rows:
      - [ { label: "a", value: "a" } ]
"##;
        let kb_file = keyboards_dir(&path).join("my.var_del.yaml");
        fs::create_dir_all(kb_file.parent().unwrap()).unwrap();
        fs::write(&kb_file, kb_yaml).unwrap();

        // Remove inherited keyGroup g1, custom layer custom_l, and default layer symbols_math on #alt.
        let alt_doc = get_keyboard_document(&path, "my.var_del#alt").unwrap();
        let mut alt_val: Value = serde_json::from_str(&alt_doc.layout_json).unwrap();
        assert!(alt_val["keyGroups"].get("g1").is_some());
        assert!(alt_val["layers"].get("custom_l").is_some());
        assert!(alt_val["layers"].get("symbols_math").is_some());
        alt_val["keyGroups"].as_object_mut().unwrap().remove("g1");
        alt_val["layers"].as_object_mut().unwrap().remove("custom_l");
        alt_val["layers"]
            .as_object_mut()
            .unwrap()
            .remove("symbols_math");

        save_keyboard_document(&path, "my.var_del#alt", &alt_val.to_string(), false).unwrap();

        // Source YAML must record null deletions in variant.
        let saved_src: Value = serde_yaml::from_str(&fs::read_to_string(&kb_file).unwrap()).unwrap();
        assert_eq!(saved_src["variants"][0]["keyGroups"]["g1"], Value::Null);
        assert_eq!(saved_src["variants"][0]["layers"]["custom_l"], Value::Null);
        assert_eq!(
            saved_src["variants"][0]["layers"]["symbols_math"],
            Value::Null
        );

        // Reloading #alt must keep them removed; #main must keep them intact.
        let reloaded_alt: Value = serde_json::from_str(
            &get_keyboard_document(&path, "my.var_del#alt")
                .unwrap()
                .layout_json,
        )
        .unwrap();
        assert!(reloaded_alt.get("keyGroups").is_none());
        assert!(reloaded_alt["layers"].get("custom_l").is_none());
        assert!(reloaded_alt["layers"].get("symbols_math").is_none());

        let reloaded_main: Value = serde_json::from_str(
            &get_keyboard_document(&path, "my.var_del#main")
                .unwrap()
                .layout_json,
        )
        .unwrap();
        assert!(reloaded_main["keyGroups"].get("g1").is_some());
        assert!(reloaded_main["layers"].get("custom_l").is_some());
        assert!(reloaded_main["layers"].get("symbols_math").is_some());

        // Old App (v4.0.0-alpha.3) reader model: ignores top-level `variants`, does NOT allow `null`
        // inside `keyGroups` or `layers` on main. Verify exported JSON/share text parses cleanly as main.
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Alpha3PartialLayout {
            meta: Option<crate::mobile_layout::MobileKeyboardMeta>,
            key_groups: Option<BTreeMap<String, crate::mobile_layout::MobileKeyGroup>>,
            rows: Option<Vec<Vec<crate::mobile_layout::MobileKey>>>,
            layers: Option<BTreeMap<String, Vec<Vec<crate::mobile_layout::MobileKey>>>>,
        }
        let exported = export_keyboard(&path, "my.var_del").unwrap();
        let alpha3_parsed: Alpha3PartialLayout =
            serde_json::from_str(&exported.json).expect("alpha.3 reader must open main layout");
        assert_eq!(
            alpha3_parsed.meta.unwrap().id.as_deref(),
            Some("my.var_del")
        );
        assert!(alpha3_parsed.key_groups.unwrap().contains_key("g1"));
        assert!(alpha3_parsed.layers.unwrap().contains_key("custom_l"));
        assert_eq!(alpha3_parsed.rows.unwrap()[0][0].label, "m");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn plain_active_id_after_legacy_upgrade_keeps_active_variant() {
        for (legacy_id, base_id, expected_var) in [
            ("keytao.keytao30", "keytao.keytao26", "semicolon"),
            ("keytao.lssp_4x4", "keytao.lssp_3x5", "4x4"),
        ] {
            let (dir, path) = temp_keyboard_path(&format!("plain-active-{expected_var}"));
            // Simulate a v3.0.4 / v4.0.0-alpha.3 compiled keyboard.yaml with no keyboardLastVariants.
            let legacy_source = serde_json::json!({
                "version": 2,
                "meta": { "id": legacy_id, "name": "Legacy" },
                "rows": [[{"label": "x", "value": "x"}]]
            });
            let compiled = compile_merged_keyboard_yaml(
                legacy_id,
                None,
                &legacy_source,
                &BTreeMap::new(),
            )
            .unwrap();
            assert!(!compiled.contains(KEYBOARD_LAST_VARIANTS_FIELD));
            fs::write(&path, &compiled).unwrap();

            let expected_ref = format!("{base_id}#{expected_var}");

            // Plain ID get_keyboard_document must resolve to active variant, not #main.
            let doc = get_keyboard_document(&path, base_id).unwrap();
            assert_eq!(
                doc.id, expected_ref,
                "get_keyboard_document({base_id}) must open active variant {expected_ref}"
            );

            // Plain ID apply_keyboard must keep active variant, not switch to #main.
            let applied = apply_keyboard(&path, base_id).unwrap();
            assert!(applied.current);
            let active_var = applied
                .variants
                .iter()
                .find(|v| v.current)
                .expect("must have an active variant");
            assert_eq!(
                active_var.id, expected_ref,
                "apply_keyboard({base_id}) must stay on {expected_ref}"
            );

            // Reset back to legacy keyboard.yaml (no keyboardLastVariants) and test save_keyboard_document.
            fs::write(&path, &compiled).unwrap();
            let mut edited: Value = serde_json::from_str(&doc.layout_json).unwrap();
            edited["rows"][0][0]["label"] = serde_json::json!("改");
            let saved = save_keyboard_document(&path, base_id, &edited.to_string(), true).unwrap();
            let saved_var = saved
                .variants
                .iter()
                .find(|v| v.current)
                .expect("forked saved keyboard must have active variant");
            assert_eq!(
                saved_var.id,
                format!("{}#{expected_var}", saved.id),
                "save_keyboard_document({base_id}) must save to active variant"
            );

            let _ = fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn user_keyboard_colliding_with_new_builtin_id_is_kept_under_my_name_with_active_state() {
        let (dir, path) = temp_keyboard_path("colliding-builtin-id");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        // Simulate v3.0.4 / v4.0.0-alpha.3 imported user keyboards with IDs that later became built-ins.
        let user_jp = serde_json::json!({
            "version": 2,
            "meta": { "id": "keytao.japanese", "name": "My Custom JP" },
            "rows": [[{"label": "MY-JP", "value": "j"}]]
        });
        fs::write(
            dir_kb.join("keytao.japanese.yaml"),
            serde_yaml::to_string(&user_jp).unwrap(),
        )
        .unwrap();
        let compiled_jp =
            compile_merged_keyboard_yaml("keytao.japanese", None, &user_jp, &BTreeMap::new())
                .unwrap();
        fs::write(&path, &compiled_jp).unwrap();

        let user_bopo = serde_json::json!({
            "version": 2,
            "meta": { "id": "keytao.bopomofo", "name": "My Custom Bopo" },
            "rows": [[{"label": "MY-BP", "value": "b"}]]
        });
        fs::write(
            dir_kb.join("keytao.bopomofo.yaml"),
            serde_yaml::to_string(&user_bopo).unwrap(),
        )
        .unwrap();

        // 1. Before App opens (IME read-only path): must NOT overwrite user's active layout with new built-in.
        let ime_before =
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert!(!ime_before.built_in);
        assert_eq!(ime_before.name, "My Custom JP");
        assert_eq!(ime_before.rows[0][0].label, "MY-JP");

        // 2. Listing remaps colliding user keyboards in memory without touching disk.
        let list = list_keyboards(&path).unwrap();
        let builtin_jp = list
            .iter()
            .find(|k| k.id == "keytao.japanese")
            .expect("built-in keytao.japanese must be present");
        assert!(builtin_jp.built_in);
        assert!(!builtin_jp.current);

        let migrated_jp = list
            .iter()
            .find(|k| k.id == "my.japanese")
            .expect("user keyboard must be kept under my.japanese");
        assert!(!migrated_jp.built_in);
        assert!(migrated_jp.current);
        assert_eq!(migrated_jp.name, "My Custom JP");

        let migrated_bopo = list
            .iter()
            .find(|k| k.id == "my.bopomofo")
            .expect("inactive user keyboard must be kept under my.bopomofo");
        assert!(!migrated_bopo.built_in);
        assert!(!migrated_bopo.current);
        assert_eq!(migrated_bopo.name, "My Custom Bopo");

        assert!(dir_kb.join("keytao.japanese.yaml").is_file());
        assert!(!dir_kb.join("my.japanese.yaml").exists());
        assert!(dir_kb.join("keytao.bopomofo.yaml").is_file());
        assert!(!dir_kb.join("my.bopomofo.yaml").exists());

        // 3. User actions (save / rename) write my.<name>.yaml and remove the old file only after write succeeds.
        rename_keyboard(&path, "my.bopomofo", "My Custom Bopo Renamed").unwrap();
        assert!(dir_kb.join("my.bopomofo.yaml").is_file());
        assert!(!dir_kb.join("keytao.bopomofo.yaml").exists());

        let doc_jp = get_keyboard_document(&path, "my.japanese").unwrap();
        save_keyboard_document(&path, "my.japanese", &doc_jp.layout_json, true).unwrap();
        assert!(dir_kb.join("my.japanese.yaml").is_file());
        assert!(!dir_kb.join("keytao.japanese.yaml").exists());

        // 4. IME after save renders user's custom layout under my.japanese.
        let ime_after =
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert_eq!(ime_after.id, "my.japanese");
        assert!(!ime_after.built_in);
        assert_eq!(ime_after.rows[0][0].label, "MY-JP");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn save_rename_and_import_remove_older_json_or_yml_file_for_same_id() {
        let (dir, path) = temp_keyboard_path("one-file-per-kb");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        // Case 1: rename removes .json after writing .yaml.
        let json_kb = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.jsonkb", "name": "Old Name" },
            "rows": [[{"label": "a", "value": "a"}]]
        });
        fs::write(dir_kb.join("my.jsonkb.json"), json_kb.to_string()).unwrap();
        let renamed = rename_keyboard(&path, "my.jsonkb", "New Name").unwrap();
        assert_eq!(renamed.name, "New Name");
        assert!(dir_kb.join("my.jsonkb.yaml").is_file());
        assert!(!dir_kb.join("my.jsonkb.json").exists());
        let matches: Vec<_> = list_keyboards(&path)
            .unwrap()
            .into_iter()
            .filter(|k| k.id == "my.jsonkb")
            .collect();
        assert_eq!(matches.len(), 1);
        assert_eq!(matches[0].name, "New Name");

        // Case 2: save removes .yml after writing .yaml.
        let yml_kb = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.ymlkb", "name": "Yml Name" },
            "rows": [[{"label": "b", "value": "b"}]]
        });
        fs::write(
            dir_kb.join("my.ymlkb.yml"),
            serde_yaml::to_string(&yml_kb).unwrap(),
        )
        .unwrap();
        let doc = get_keyboard_document(&path, "my.ymlkb").unwrap();
        let mut edited: Value = serde_json::from_str(&doc.layout_json).unwrap();
        edited["rows"][0][0]["label"] = serde_json::json!("b2");
        save_keyboard_document(&path, "my.ymlkb", &edited.to_string(), false).unwrap();
        assert!(dir_kb.join("my.ymlkb.yaml").is_file());
        assert!(!dir_kb.join("my.ymlkb.yml").exists());
        let matches: Vec<_> = list_keyboards(&path)
            .unwrap()
            .into_iter()
            .filter(|k| k.id == "my.ymlkb")
            .collect();
        assert_eq!(matches.len(), 1);

        // Case 3: overwrite import removes .json after writing .yaml.
        let old_imp = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.impkb", "name": "Old Imp" },
            "rows": [[{"label": "c", "value": "c"}]]
        });
        fs::write(dir_kb.join("my.impkb.json"), old_imp.to_string()).unwrap();
        let new_imp = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.impkb", "name": "New Imp" },
            "rows": [[{"label": "c2", "value": "c2"}]]
        });
        let imported = import_keyboard(&path, &new_imp.to_string(), true).unwrap();
        assert_eq!(imported.disposition, "overwritten");
        assert!(dir_kb.join("my.impkb.yaml").is_file());
        assert!(!dir_kb.join("my.impkb.json").exists());
        let matches: Vec<_> = list_keyboards(&path)
            .unwrap()
            .into_iter()
            .filter(|k| k.id == "my.impkb")
            .collect();
        assert_eq!(matches.len(), 1);
        assert_eq!(matches[0].name, "New Imp");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn finding1_case_insensitive_ids_prevent_overwrite_across_all_doors() {
        let (dir, path) = temp_keyboard_path("finding1-case");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        let upper_alpha = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.Alpha", "name": "Upper Alpha" },
            "rows": [[{"label": "UPPER", "value": "u"}]]
        });
        fs::write(
            dir_kb.join("my.Alpha.yaml"),
            serde_yaml::to_string(&upper_alpha).unwrap(),
        )
        .unwrap();

        // 1. Duplicate must not pick "my.alpha" and overwrite my.Alpha.yaml.
        let dup = duplicate_keyboard(&path, "my.Alpha", Some("Copy of Alpha")).unwrap();
        assert!(
            !dup.id.eq_ignore_ascii_case("my.Alpha"),
            "duplicate id must not collide case-insensitively: {}",
            dup.id
        );
        let list = list_keyboards(&path).unwrap();
        assert_eq!(
            list.iter().find(|k| k.id == "my.Alpha").map(|k| k.name.as_str()),
            Some("Upper Alpha"),
            "duplicate must preserve original my.Alpha"
        );

        // 2. Import with differing case counts as conflict; overwrite=false copies; overwrite=true keeps existing ID.
        let lower_alpha = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.alpha", "name": "Lower Alpha" },
            "rows": [[{"label": "LOWER", "value": "l"}]]
        });
        let preview = preview_keyboard_import(&path, &lower_alpha.to_string()).unwrap();
        assert!(preview.conflict, "my.alpha must conflict with my.Alpha");
        assert!(
            !preview.suggested_id.eq_ignore_ascii_case("my.Alpha"),
            "suggested_id must not collide case-insensitively: {}",
            preview.suggested_id
        );

        let copied = import_keyboard(&path, &lower_alpha.to_string(), false).unwrap();
        assert_eq!(copied.disposition, "copied");
        assert!(!copied.id.eq_ignore_ascii_case("my.Alpha"));
        assert_eq!(
            list_keyboards(&path)
                .unwrap()
                .iter()
                .find(|k| k.id == "my.Alpha")
                .map(|k| k.name.as_str()),
            Some("Upper Alpha")
        );

        let overwritten = import_keyboard(&path, &lower_alpha.to_string(), true).unwrap();
        assert_eq!(overwritten.disposition, "overwritten");
        assert_eq!(
            overwritten.id, "my.Alpha",
            "overwriting differing-case id must keep the existing id"
        );

        // 3. Save with differing case alongside my.Beta.json must not delete my.Beta.json.
        let upper_beta = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.Beta", "name": "Upper Beta" },
            "rows": [[{"label": "BETA", "value": "b"}]]
        });
        fs::write(dir_kb.join("my.Beta.json"), upper_beta.to_string()).unwrap();
        let doc = get_keyboard_document(&path, "keytao.qwerty26").unwrap();
        let saved = save_keyboard_document(&path, "my.beta", &doc.layout_json, false).unwrap();
        assert!(
            !saved.id.eq_ignore_ascii_case("my.Beta"),
            "saving new my.beta must not collide with my.Beta: {}",
            saved.id
        );
        assert!(
            dir_kb.join("my.Beta.json").is_file(),
            "my.Beta.json must stay intact"
        );

        // 4. Remap of colliding built-in id must not overwrite my.Japanese.yaml.
        let upper_jp = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.Japanese", "name": "Existing Upper JP" },
            "rows": [[{"label": "EX-JP", "value": "e"}]]
        });
        fs::write(
            dir_kb.join("my.Japanese.yaml"),
            serde_yaml::to_string(&upper_jp).unwrap(),
        )
        .unwrap();
        let colliding_jp = serde_json::json!({
            "version": 2,
            "meta": { "id": "keytao.japanese", "name": "Colliding JP" },
            "rows": [[{"label": "COL-JP", "value": "c"}]]
        });
        fs::write(
            dir_kb.join("keytao.japanese.yaml"),
            serde_yaml::to_string(&colliding_jp).unwrap(),
        )
        .unwrap();
        let list = list_keyboards(&path).unwrap();
        assert_eq!(
            list.iter()
                .find(|k| k.id == "my.Japanese")
                .map(|k| k.name.as_str()),
            Some("Existing Upper JP")
        );
        assert_eq!(
            list.iter()
                .find(|k| k.id == "my.japanese-2")
                .map(|k| k.name.as_str()),
            Some("Colliding JP")
        );

        // 5. Built-in ID check is case-insensitive (KEYTAO.STROKE.yaml is remapped, does not disable built-in).
        let upper_builtin = serde_json::json!({
            "version": 2,
            "meta": { "id": "KEYTAO.STROKE", "name": "Upper Builtin" },
            "rows": [[{"label": "UP-ST", "value": "s"}]]
        });
        fs::write(
            dir_kb.join("KEYTAO.STROKE.yaml"),
            serde_yaml::to_string(&upper_builtin).unwrap(),
        )
        .unwrap();
        apply_keyboard(&path, "keytao.stroke").unwrap();
        let ime_stroke =
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert!(ime_stroke.built_in, "KEYTAO.STROKE.yaml must not break built-in keytao.stroke");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn finding2_cross_process_writes_serialize_without_enoent_or_corruption() {
        const CHILD_MODE: &str = "KEYTAO_KB_LOCK_CHILD";
        const CHILD_PATH: &str = "KEYTAO_KB_LOCK_PATH";
        fn apply_with_busy_retry(path: &Path, target: &str) -> Result<KeyboardSummary, String> {
            for attempt in 0..10 {
                match apply_keyboard(path, target) {
                    Ok(summary) => return Ok(summary),
                    Err(err) if err.contains("锁超时") && attempt < 9 => {
                        std::thread::sleep(std::time::Duration::from_millis(5));
                    }
                    Err(err) => return Err(err),
                }
            }
            unreachable!()
        }
        if let Ok(mode) = std::env::var(CHILD_MODE) {
            let kb_path = PathBuf::from(std::env::var(CHILD_PATH).unwrap());
            if mode == "apply_loop" {
                for i in 0..40 {
                    let target = if i % 2 == 0 {
                        "keytao.qwerty26"
                    } else {
                        "keytao.stroke"
                    };
                    apply_with_busy_retry(&kb_path, target).unwrap();
                    std::thread::sleep(std::time::Duration::from_millis(2));
                }
            }
            return;
        }

        let (dir, path) = temp_keyboard_path("finding2-cross-proc");
        apply_keyboard(&path, "keytao.qwerty26").unwrap();

        let exe = std::env::current_exe().unwrap();
        let mut child = std::process::Command::new(&exe)
            .args([
                "--exact",
                "keyboard_store::tests::finding2_cross_process_writes_serialize_without_enoent_or_corruption",
            ])
            .env(CHILD_MODE, "apply_loop")
            .env(CHILD_PATH, &path)
            .spawn()
            .unwrap();

        for i in 0..40 {
            let target = if i % 2 == 0 {
                "keytao.bopomofo"
            } else {
                "keytao.pinyin9"
            };
            apply_with_busy_retry(&path, target)
                .unwrap_or_else(|e| panic!("parent apply_keyboard failed at iter {i}: {e}"));
            let raw = fs::read_to_string(&path).unwrap();
            let parsed: Value = serde_yaml::from_str(&raw)
                .unwrap_or_else(|e| panic!("corrupted keyboard.yaml at iter {i}: {e}\n{raw}"));
            assert!(
                parsed.get("keyboardId").and_then(Value::as_str).is_some(),
                "incomplete keyboard.yaml at iter {i}"
            );
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        assert!(child.wait().unwrap().success(), "child process failed");

        // Lock file must exist beside keyboards/ and never appear in list_keyboards.
        assert!(
            list_keyboards(&path)
                .unwrap()
                .iter()
                .all(|k| !k.id.contains("lock"))
        );

        // Read-only folder must remain readable without creating any lock file.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let (ro_dir, ro_path) = temp_keyboard_path("finding2-readonly");
            apply_keyboard(&ro_path, "keytao.qwerty26").unwrap();
            let lock_file = ro_path.with_file_name(".keyboard-store.lock");
            let _ = fs::remove_file(&lock_file);
            fs::set_permissions(&ro_dir, fs::Permissions::from_mode(0o555)).unwrap();
            let list_res = list_keyboards(&ro_path);
            let _ = fs::set_permissions(&ro_dir, fs::Permissions::from_mode(0o755));
            assert!(list_res.is_ok(), "read-only folder must stay readable");
            assert!(
                !lock_file.exists(),
                "reading must not create a lock file"
            );
            let _ = fs::remove_dir_all(ro_dir);
        }

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn finding3_colliding_user_keyboard_remaps_in_memory_only_and_uses_hash_for_active() {
        // (a) Non-keyboard files at colliding paths are ignored everywhere and never moved/deleted.
        {
            let (dir, path) = temp_keyboard_path("finding3-non-kb");
            let dir_kb = keyboards_dir(&path);
            fs::create_dir_all(&dir_kb).unwrap();
            apply_keyboard(&path, "keytao.japanese#main").unwrap();
            fs::write(dir_kb.join("keytao.japanese.json"), r#"{"note":"not a keyboard"}"#).unwrap();

            let list = list_keyboards(&path).unwrap();
            assert!(
                list.iter().all(|k| k.id != "my.japanese"),
                "non-keyboard json must not appear as my.japanese"
            );
            assert!(dir_kb.join("keytao.japanese.json").is_file(), "junk file must not be deleted on list");
            assert!(!dir_kb.join("my.japanese.yaml").exists(), "list must not write my.japanese.yaml");
            let ime =
                crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
            assert!(ime.built_in, "junk file must not disable built-in refresh");

            // Invalid YAML at legacy keytao.keytao30 must not block legacy migration.
            let legacy = serde_json::json!({
                "version": 2,
                "meta": { "id": "keytao.keytao30", "name": "Old 30" },
                "rows": [[{"label": "x", "value": "x"}]]
            });
            let compiled =
                compile_merged_keyboard_yaml("keytao.keytao30", None, &legacy, &BTreeMap::new())
                    .unwrap();
            fs::write(&path, &compiled).unwrap();
            fs::write(dir_kb.join("keytao.keytao30.json"), "not valid yaml: [").unwrap();
            let ime_legacy =
                crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
            assert!(ime_legacy.built_in);
            assert_eq!(ime_legacy.id, "keytao.keytao26");
            assert_eq!(ime_legacy.variant_id.as_deref(), Some("semicolon"));
            let _ = fs::remove_dir_all(dir);
        }

        // (b) Syncing an old colliding user file onto a device using built-in must NOT hijack active built-in.
        {
            let (dir, path) = temp_keyboard_path("finding3-sync-builtin");
            let dir_kb = keyboards_dir(&path);
            fs::create_dir_all(&dir_kb).unwrap();
            apply_keyboard(&path, "keytao.japanese#main").unwrap();

            let user_jp = serde_json::json!({
                "version": 2,
                "meta": { "id": "keytao.japanese", "name": "My Custom JP" },
                "rows": [[{"label": "MY-JP", "value": "j"}]]
            });
            fs::write(
                dir_kb.join("keytao.japanese.yaml"),
                serde_yaml::to_string(&user_jp).unwrap(),
            )
            .unwrap();

            let list = list_keyboards(&path).unwrap();
            let builtin = list.iter().find(|k| k.id == "keytao.japanese").unwrap();
            assert!(builtin.built_in && builtin.current, "built-in must remain current");
            let user = list.iter().find(|k| k.id == "my.japanese").unwrap();
            assert!(!user.built_in && !user.current, "synced user file must be inactive");
            assert!(dir_kb.join("keytao.japanese.yaml").is_file(), "list must not remove old file");
            assert!(!dir_kb.join("my.japanese.yaml").exists(), "list must not write new file");

            let ime =
                crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
            assert!(ime.built_in && ime.id == "keytao.japanese");
            let _ = fs::remove_dir_all(dir);
        }

        // (c) Active colliding user keyboard (matching keyboardHash): list does no writes; apply writes my.<name>.yaml and keeps old file; save/rename remove old file only after write succeeds.
        {
            let (dir, path) = temp_keyboard_path("finding3-active-user");
            let dir_kb = keyboards_dir(&path);
            fs::create_dir_all(&dir_kb).unwrap();
            let user_jp = serde_json::json!({
                "version": 2,
                "meta": { "id": "keytao.japanese", "name": "My Custom JP" },
                "rows": [[{"label": "MY-JP", "value": "j"}]]
            });
            let user_yaml = serde_yaml::to_string(&user_jp).unwrap();
            fs::write(dir_kb.join("keytao.japanese.yaml"), &user_yaml).unwrap();
            let compiled = compile_keyboard_yaml("keytao.japanese", &user_yaml).unwrap();
            fs::write(&path, &compiled).unwrap();

            // Listing performs ZERO disk writes/deletes while showing my.japanese as current.
            let list = list_keyboards(&path).unwrap();
            assert!(list.iter().any(|k| k.id == "my.japanese" && k.current && !k.built_in));
            assert!(list.iter().any(|k| k.id == "keytao.japanese" && !k.current && k.built_in));
            assert!(dir_kb.join("keytao.japanese.yaml").is_file());
            assert!(!dir_kb.join("my.japanese.yaml").exists());

            // apply writes my.japanese.yaml, updates keyboard.yaml, and removes superseded keytao.japanese.yaml.
            let applied = apply_keyboard(&path, "my.japanese").unwrap();
            assert_eq!(applied.id, "my.japanese");
            assert!(applied.current);
            assert!(dir_kb.join("my.japanese.yaml").is_file());
            assert!(
                !dir_kb.join("keytao.japanese.yaml").exists(),
                "apply must remove superseded colliding file after keyboard.yaml succeeds"
            );
            assert_eq!(
                list_keyboards(&path)
                    .unwrap()
                    .iter()
                    .filter(|k| !k.built_in && k.id.starts_with("my.japanese"))
                    .count(),
                1
            );

            let _ = fs::remove_dir_all(dir);
        }

        // (d) Partial read-only (<userRoot> read-only, keyboards/ writable): rename fails without deleting old file.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let (dir, path) = temp_keyboard_path("finding3-partial-ro");
            let dir_kb = keyboards_dir(&path);
            fs::create_dir_all(&dir_kb).unwrap();
            let user_jp = serde_json::json!({
                "version": 2,
                "meta": { "id": "keytao.japanese", "name": "My Custom JP" },
                "rows": [[{"label": "MY-JP", "value": "j"}]]
            });
            let user_yaml = serde_yaml::to_string(&user_jp).unwrap();
            fs::write(dir_kb.join("keytao.japanese.yaml"), &user_yaml).unwrap();
            let compiled = compile_keyboard_yaml("keytao.japanese", &user_yaml).unwrap();
            fs::write(&path, &compiled).unwrap();

            fs::set_permissions(&path, fs::Permissions::from_mode(0o444)).unwrap();
            fs::set_permissions(&dir, fs::Permissions::from_mode(0o555)).unwrap();

            let list = list_keyboards(&path).unwrap();
            assert!(list.iter().any(|k| k.id == "my.japanese" && k.current));
            assert!(dir_kb.join("keytao.japanese.yaml").is_file());
            let rename_res = rename_keyboard(&path, "my.japanese", "Renamed JP");
            assert!(rename_res.is_err(), "rename must fail when keyboard.yaml cannot be written");
            assert!(
                dir_kb.join("keytao.japanese.yaml").is_file(),
                "old file must NOT be deleted when keyboard.yaml write fails"
            );

            let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o755));
            let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o644));
            let ime =
                crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
            assert!(!ime.built_in && ime.rows[0][0].label == "MY-JP");
            let _ = fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn finding4_filename_differs_from_meta_id_and_invalid_id_can_rename_and_delete() {
        let (dir, path) = temp_keyboard_path("finding4-filename-id");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        // 1. custom_file.json with meta.id: my.real_id uses meta.id and preserves active highlight.
        let real_kb = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.real_id", "name": "Real KB" },
            "rows": [[{"label": "R", "value": "r"}]]
        });
        fs::write(dir_kb.join("custom_file.json"), real_kb.to_string()).unwrap();
        let compiled =
            compile_merged_keyboard_yaml("my.real_id", None, &real_kb, &BTreeMap::new()).unwrap();
        fs::write(&path, &compiled).unwrap();

        let list = list_keyboards(&path).unwrap();
        let real = list
            .iter()
            .find(|k| k.id == "my.real_id")
            .expect("must use valid meta.id instead of filename");
        assert!(real.current, "active highlight must match meta.id");
        let doc = get_keyboard_document(&path, "my.real_id").unwrap();
        assert_eq!(doc.name, "Real KB");

        // 2. my.shared.json (meta.id: my.other) and my.shared.yaml (meta.id: my.shared): both visible,
        //    and renaming/deleting my.shared never touches my.shared.json.
        let other_kb = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.other", "name": "Other KB" },
            "rows": [[{"label": "O", "value": "o"}]]
        });
        let shared_kb = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.shared", "name": "Shared KB" },
            "rows": [[{"label": "S", "value": "s"}]]
        });
        fs::write(dir_kb.join("my.shared.json"), other_kb.to_string()).unwrap();
        fs::write(
            dir_kb.join("my.shared.yaml"),
            serde_yaml::to_string(&shared_kb).unwrap(),
        )
        .unwrap();

        let list = list_keyboards(&path).unwrap();
        assert!(list.iter().any(|k| k.id == "my.other"));
        assert!(list.iter().any(|k| k.id == "my.shared"));

        rename_keyboard(&path, "my.shared", "Shared Renamed").unwrap();
        assert!(
            dir_kb.join("my.shared.json").is_file(),
            "renaming my.shared must not delete my.shared.json belonging to my.other"
        );
        delete_keyboard(&path, "my.shared").unwrap();
        assert!(
            dir_kb.join("my.shared.json").is_file(),
            "deleting my.shared must not delete my.shared.json belonging to my.other"
        );

        // 3. Two files with the same id (.yaml and .json): .yaml wins, .json stays on list, removed on rename.
        let dup_yaml = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.dup_id", "name": "Dup YAML" },
            "rows": [[{"label": "Y", "value": "y"}]]
        });
        let dup_json = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.dup_id", "name": "Dup JSON" },
            "rows": [[{"label": "J", "value": "j"}]]
        });
        fs::write(dir_kb.join("dup_a.yaml"), serde_yaml::to_string(&dup_yaml).unwrap()).unwrap();
        fs::write(dir_kb.join("dup_b.json"), dup_json.to_string()).unwrap();
        let list = list_keyboards(&path).unwrap();
        let dup_matches: Vec<_> = list.iter().filter(|k| k.id == "my.dup_id").collect();
        assert_eq!(dup_matches.len(), 1);
        assert_eq!(dup_matches[0].name, "Dup YAML", ".yaml must win over .json for same id");
        assert!(dir_kb.join("dup_b.json").is_file(), "secondary file must not be deleted on list");
        rename_keyboard(&path, "my.dup_id", "Dup Renamed").unwrap();
        assert!(dir_kb.join("my.dup_id.yaml").is_file());
        assert!(!dir_kb.join("dup_a.yaml").exists());
        assert!(!dir_kb.join("dup_b.json").exists(), "secondary file must be deleted on rename");

        // 4. Non-ASCII filename without meta.id can be renamed and deleted.
        let cn_kb = serde_json::json!({
            "version": 2,
            "meta": { "name": "中文无ID" },
            "rows": [[{"label": "中", "value": "z"}]]
        });
        fs::write(
            dir_kb.join("我的键盘.yaml"),
            serde_yaml::to_string(&cn_kb).unwrap(),
        )
        .unwrap();
        let list = list_keyboards(&path).unwrap();
        assert!(list.iter().any(|k| k.id == "我的键盘"));

        let renamed = rename_keyboard(&path, "我的键盘", "改名中文键盘").unwrap();
        assert_eq!(renamed.name, "改名中文键盘");
        delete_keyboard(&path, "我的键盘").unwrap();
        assert!(!dir_kb.join("我的键盘.yaml").exists());

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn finding5_strict_parser_catches_bypasses_and_keeps_released_null_compat() {
        let (dir, path) = temp_keyboard_path("finding5-strict");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        let bypass_cases: Vec<(&str, Value)> = vec![
            (
                "toolbarButtons.label null",
                serde_json::json!({
                    "version": 2,
                    "meta": { "id": "my.b1", "name": "B1" },
                    "toolbarButtons": [{"id": "rime", "label": null}],
                    "rows": [[{"label": "X", "value": "x"}]]
                }),
            ),
            (
                "toolbarButtons.enabled null",
                serde_json::json!({
                    "version": 2,
                    "meta": { "id": "my.b2", "name": "B2" },
                    "toolbarButtons": [{"id": "rime", "enabled": null}],
                    "rows": [[{"label": "X", "value": "x"}]]
                }),
            ),
            (
                "mnemonic.hideRegularSlots null",
                serde_json::json!({
                    "version": 2,
                    "meta": { "id": "my.b3", "name": "B3" },
                    "rows": [[{"label": "X", "mnemonic": {"hideRegularSlots": null}}]]
                }),
            ),
            (
                "keyboard wrapper bad height",
                serde_json::json!({
                    "version": 2,
                    "meta": { "id": "my.b4", "name": "B4" },
                    "rows": [[{"label": "X", "value": "x"}]],
                    "keyboard": { "height": "TALL", "rows": [[{"label": "Y"}]] }
                }),
            ),
            (
                "duplicate aliased height",
                serde_json::json!({
                    "version": 2,
                    "meta": { "id": "my.b5", "name": "B5" },
                    "height": 240,
                    "keyboardHeightDp": 250,
                    "rows": [[{"label": "X", "value": "x"}]]
                }),
            ),
            (
                "duplicate aliased layers",
                serde_json::json!({
                    "version": 2,
                    "meta": { "id": "my.b5b", "name": "B5B" },
                    "layers": { "a": [[{"label": "1"}]] },
                    "pages": { "b": [[{"label": "2"}]] },
                    "rows": [[{"label": "X", "value": "x"}]]
                }),
            ),
            (
                "missing rows",
                serde_json::json!({
                    "version": 2,
                    "meta": { "id": "my.b6", "name": "B6" }
                }),
            ),
        ];

        for (label, doc) in &bypass_cases {
            let json_str = doc.to_string();
            let share_str = encode_test_share_string(&json_str);
            assert!(
                preview_keyboard_import(&path, &json_str).is_err(),
                "file preview must refuse {label}"
            );
            assert!(
                preview_keyboard_import(&path, &share_str).is_err(),
                "share preview must refuse {label}"
            );
            assert!(
                import_keyboard(&path, &json_str, false).is_err(),
                "file import must refuse {label}"
            );
            assert!(
                save_keyboard_document(&path, "my.save_check", &json_str, false).is_err(),
                "save must refuse {label}"
            );
        }

        // Variant with malformed keyboard wrapper must NOT silently become QWERTY26.
        let bad_variant = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.bvar", "name": "BadVar", "variantName": "主" },
            "rows": [[{"label": "M", "value": "m"}]],
            "variants": [{
                "id": "v1",
                "name": "坏变体",
                "keyboard": { "height": "TALL" }
            }]
        });
        let preview = preview_keyboard_import(&path, &bad_variant.to_string()).unwrap();
        assert!(
            !preview.warnings.is_empty(),
            "malformed variant must produce warning, not silently become QWERTY26"
        );
        let imp = import_keyboard(&path, &bad_variant.to_string(), false).unwrap();
        let loaded = list_keyboards(&path)
            .unwrap()
            .into_iter()
            .find(|k| k.id == imp.id)
            .unwrap();
        assert!(
            loaded.variants.is_empty(),
            "malformed variant must be skipped, never replaced by QWERTY26"
        );

        // Released reader compatibility: main-level recommendedSchemas: null and layers: { x: null } stay accepted.
        let compat_kb = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.compat_null", "name": "Compat Null" },
            "recommendedSchemas": null,
            "layers": { "symbols_math": null },
            "rows": [[{"label": "C", "value": "c"}]]
        });
        fs::write(
            dir_kb.join("my.compat_null.yaml"),
            serde_yaml::to_string(&compat_kb).unwrap(),
        )
        .unwrap();
        let list = list_keyboards(&path).unwrap();
        assert!(
            list.iter().any(|k| k.id == "my.compat_null"),
            "released null fields must remain readable in list_keyboards"
        );
        assert!(preview_keyboard_import(&path, &compat_kb.to_string()).is_ok());

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn finding7b_empty_inner_row_in_layer_is_refused_on_save_and_import() {
        let (dir, path) = temp_keyboard_path("finding7b-empty-layer-row");
        let doc = get_keyboard_document(&path, "keytao.qwerty26").unwrap();
        let mut edited: Value = serde_json::from_str(&doc.layout_json).unwrap();
        edited["layers"]["my_empty_row"] = serde_json::json!([[]]);
        assert!(
            save_keyboard_document(&path, &doc.id, &edited.to_string(), false).is_err(),
            "save must refuse empty inner row inside layers"
        );

        let import_doc = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.empty_layer_row", "name": "Empty Layer Row" },
            "rows": [[{"label": "a", "value": "a"}]],
            "layers": { "custom": [[]] }
        });
        assert!(
            preview_keyboard_import(&path, &import_doc.to_string()).is_err(),
            "preview_keyboard_import must refuse empty inner row inside layers"
        );
        assert!(
            import_keyboard(&path, &import_doc.to_string(), false).is_err(),
            "import_keyboard must refuse empty inner row inside layers"
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn finding6_switching_away_after_legacy_upgrade_remembers_active_variant() {
        for (legacy_id, base_id, expected_var) in [
            ("keytao.keytao30", "keytao.keytao26", "semicolon"),
            ("keytao.lssp_4x4", "keytao.lssp_3x5", "4x4"),
        ] {
            let (dir, path) = temp_keyboard_path(&format!("finding6-{expected_var}"));
            let legacy_source = serde_json::json!({
                "version": 2,
                "meta": { "id": legacy_id, "name": "Legacy" },
                "rows": [[{"label": "x", "value": "x"}]]
            });
            let compiled =
                compile_merged_keyboard_yaml(legacy_id, None, &legacy_source, &BTreeMap::new())
                    .unwrap();
            fs::write(&path, &compiled).unwrap();

            // Switch away to another keyboard, then switch back with plain base ID.
            apply_keyboard(&path, "keytao.qwerty26").unwrap();
            let back = apply_keyboard(&path, base_id).unwrap();
            let active_var = back
                .variants
                .iter()
                .find(|v| v.current)
                .expect("must have active variant");
            assert_eq!(
                active_var.id,
                format!("{base_id}#{expected_var}"),
                "switching away from legacy {legacy_id} and back to {base_id} must remember #{expected_var}"
            );

            let _ = fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn v304_inherits_default_layers_without_rows_is_listed_applied_imported_and_preserved() {
        let (dir, path) = temp_keyboard_path("fault2-v304-inherits");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        // Exact v3.0.4 qwerty26.yaml (inheritsDefaultLayers: true, no rows) duplicated as my.qwerty26.
        let v304_qwerty = r#"version: 2

meta:
  id: "my.qwerty26"
  name: "标准 26 键（旧版副本）"
  author: "KeyTao"
  description: "默认 26 键全键盘，适用于拼音及通用方案（无助记）"
  recommendedSchemas:
    - "rime_mint"
    - "wanxiang"

inheritsDefaultLayers: true
numberRow: auto
"#;
        fs::write(dir_kb.join("my.qwerty26.yaml"), v304_qwerty).unwrap();
        let compiled = compile_keyboard_yaml("my.qwerty26", v304_qwerty).unwrap();
        fs::write(&path, &compiled).unwrap();

        // 1. Listed and marked current; never hidden.
        let list = list_keyboards(&path).unwrap();
        let entry = list
            .iter()
            .find(|k| k.id == "my.qwerty26")
            .expect("v3.0.4 inheritsDefaultLayers keyboard must appear in list_keyboards");
        assert!(!entry.built_in);
        assert!(entry.current);
        assert_eq!(entry.name, "标准 26 键（旧版副本）");

        // 2. Can be applied and exported, and duplicating keytao.qwerty26 must NOT overwrite it.
        let applied = apply_keyboard(&path, "my.qwerty26").unwrap();
        assert_eq!(applied.id, "my.qwerty26");
        assert!(applied.current);
        let dup = duplicate_keyboard(&path, "keytao.qwerty26", Some("新副本")).unwrap();
        assert_ne!(dup.id, "my.qwerty26");
        assert_eq!(
            fs::read_to_string(dir_kb.join("my.qwerty26.yaml")).unwrap(),
            v304_qwerty,
            "duplicating keytao.qwerty26 must never overwrite existing v3.0.4 my.qwerty26.yaml"
        );

        // 3. Exported JSON and share string (plus legacy-calm26.yaml) can be previewed and imported.
        let exported = export_keyboard(&path, "my.qwerty26").unwrap();
        assert!(preview_keyboard_import(&path, &exported.json).is_ok());
        assert!(preview_keyboard_import(&path, &exported.share_string).is_ok());
        let imported_json = import_keyboard(&path, &exported.json, false).unwrap();
        assert_eq!(imported_json.disposition, "copied");
        let imported_share = import_keyboard(&path, &exported.share_string, false).unwrap();
        assert_eq!(imported_share.disposition, "copied");

        let calm_yaml = include_str!("../tests/fixtures/legacy-calm26.yaml");
        let mut calm_val: Value = serde_yaml::from_str(calm_yaml).unwrap();
        calm_val["meta"]["id"] = Value::String("my.calm26".into());
        let calm_json = calm_val.to_string();
        assert!(preview_keyboard_import(&path, &calm_json).is_ok());
        let imported_calm = import_keyboard(&path, &calm_json, false).unwrap();
        assert_eq!(imported_calm.id, "my.calm26");

        // 4. Bare {}, {"note": ...}, bare {"inheritsDefaultLayers": true}, missing flag, and empty rows stay refused.
        for bad in [
            "{}".to_string(),
            r#"{"note":"not a keyboard"}"#.to_string(),
            r#"{"inheritsDefaultLayers":true}"#.to_string(),
            r#"{"version":2,"meta":{"id":"my.norows","name":"No Rows"}}"#.to_string(),
            r#"{"version":2,"meta":{"id":"my.emptyrows","name":"Empty"},"inheritsDefaultLayers":true,"rows":[]}"#.to_string(),
            r#"{"version":2,"meta":{"id":"my.emptyinner","name":"EmptyInner"},"inheritsDefaultLayers":true,"rows":[[]]}"#.to_string(),
        ] {
            assert!(
                preview_keyboard_import(&path, &bad).is_err(),
                "must refuse invalid payload: {bad}"
            );
            assert!(
                import_keyboard(&path, &bad, false).is_err(),
                "import must refuse invalid payload: {bad}"
            );
        }

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn applying_remapped_keyboard_multiple_times_leaves_single_entry() {
        let (dir, path) = temp_keyboard_path("fault1-apply-remapped");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        let user_jp = serde_json::json!({
            "version": 2,
            "meta": { "id": "keytao.japanese", "name": "My Custom JP", "variantName": "默认" },
            "rows": [[{"label": "JP-MAIN", "value": "j"}]],
            "variants": [{
                "id": "alt",
                "name": "备用",
                "rows": [[{"label": "JP-ALT", "value": "a"}]]
            }]
        });
        fs::write(
            dir_kb.join("keytao.japanese.yaml"),
            serde_yaml::to_string(&user_jp).unwrap(),
        )
        .unwrap();

        let first = apply_keyboard(&path, "my.japanese#alt").unwrap();
        assert_eq!(first.id, "my.japanese");
        assert!(dir_kb.join("my.japanese.yaml").is_file());
        assert!(
            !dir_kb.join("keytao.japanese.yaml").exists(),
            "apply must remove superseded colliding file after keyboard.yaml succeeds"
        );

        let second = apply_keyboard(&path, "my.japanese#main").unwrap();
        assert_eq!(second.id, "my.japanese");
        let third = apply_keyboard(&path, "my.japanese").unwrap();
        assert_eq!(third.id, "my.japanese");

        let custom_jp: Vec<_> = list_keyboards(&path)
            .unwrap()
            .into_iter()
            .filter(|k| !k.built_in && k.id.starts_with("my.japanese"))
            .collect();
        assert_eq!(
            custom_jp.len(),
            1,
            "repeated apply on remapped keyboard must leave exactly one entry, got: {:?}",
            custom_jp.iter().map(|k| &k.id).collect::<Vec<_>>()
        );
        assert_eq!(custom_jp[0].id, "my.japanese");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn writes_never_overwrite_unrelated_or_broken_or_unreadable_occupied_files() {
        let (dir, path) = temp_keyboard_path("fault3-occupied-paths");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        // 1. my.foo.yaml holds meta.id: my.bar; import(my.foo, overwrite=false/true) must not touch it.
        let bar_kb = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.bar", "name": "Bar Keyboard" },
            "rows": [[{"label": "BAR", "value": "b"}]]
        });
        let bar_yaml = serde_yaml::to_string(&bar_kb).unwrap();
        fs::write(dir_kb.join("my.foo.yaml"), &bar_yaml).unwrap();

        let incoming_foo = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.foo", "name": "Incoming Foo" },
            "rows": [[{"label": "FOO", "value": "f"}]]
        });
        let preview = preview_keyboard_import(&path, &incoming_foo.to_string()).unwrap();
        assert!(preview.conflict, "occupied stem my.foo.yaml must report conflict");
        assert_ne!(preview.suggested_id, "my.foo");

        let imp_copy = import_keyboard(&path, &incoming_foo.to_string(), false).unwrap();
        assert_eq!(imp_copy.disposition, "copied");
        assert_ne!(imp_copy.id, "my.foo");
        assert_eq!(
            fs::read_to_string(dir_kb.join("my.foo.yaml")).unwrap(),
            bar_yaml,
            "import(overwrite=false) must not overwrite unrelated my.foo.yaml"
        );

        let imp_ow = import_keyboard(&path, &incoming_foo.to_string(), true).unwrap();
        assert_eq!(imp_ow.disposition, "copied");
        assert_eq!(
            fs::read_to_string(dir_kb.join("my.foo.yaml")).unwrap(),
            bar_yaml,
            "import(overwrite=true) must not overwrite unrelated file belonging to my.bar"
        );

        // 2. my.qwerty26.yaml holds meta.id: my.baz; duplicate(keytao.qwerty26) must not overwrite it.
        let baz_kb = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.baz", "name": "Baz Keyboard" },
            "rows": [[{"label": "BAZ", "value": "z"}]]
        });
        let baz_yaml = serde_yaml::to_string(&baz_kb).unwrap();
        fs::write(dir_kb.join("my.qwerty26.yaml"), &baz_yaml).unwrap();
        let dup = duplicate_keyboard(&path, "keytao.qwerty26", Some("Dup Q")).unwrap();
        assert_ne!(dup.id, "my.qwerty26");
        assert_eq!(
            fs::read_to_string(dir_kb.join("my.qwerty26.yaml")).unwrap(),
            baz_yaml,
            "duplicate_keyboard must not overwrite unrelated my.qwerty26.yaml"
        );

        // 3. other.yaml holds meta.id: my.foo; rename/save of my.foo must not overwrite my.foo.yaml (my.bar).
        fs::write(dir_kb.join("other.yaml"), serde_yaml::to_string(&incoming_foo).unwrap()).unwrap();
        let renamed_foo = rename_keyboard(&path, "my.foo", "Foo Renamed").unwrap();
        assert_eq!(renamed_foo.name, "Foo Renamed");
        assert_eq!(
            fs::read_to_string(dir_kb.join("my.foo.yaml")).unwrap(),
            bar_yaml,
            "rename_keyboard must not overwrite unrelated my.foo.yaml"
        );
        let foo_doc = get_keyboard_document(&path, "my.foo").unwrap();
        save_keyboard_document(&path, "my.foo", &foo_doc.layout_json, false).unwrap();
        assert_eq!(
            fs::read_to_string(dir_kb.join("my.foo.yaml")).unwrap(),
            bar_yaml,
            "save_keyboard_document must not overwrite unrelated my.foo.yaml"
        );

        // 4. 我的键盘.yaml holds meta.id: my.other + 我的键盘.json has no meta.id; rename("我的键盘") must preserve my.other.
        let other_cn = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.other", "name": "Other CN" },
            "rows": [[{"label": "O", "value": "o"}]]
        });
        let other_cn_yaml = serde_yaml::to_string(&other_cn).unwrap();
        fs::write(dir_kb.join("我的键盘.yaml"), &other_cn_yaml).unwrap();
        let cn_json = serde_json::json!({
            "version": 2,
            "meta": { "name": "无ID中文" },
            "rows": [[{"label": "中", "value": "z"}]]
        });
        fs::write(dir_kb.join("我的键盘.json"), cn_json.to_string()).unwrap();
        let renamed_cn = rename_keyboard(&path, "我的键盘", "改名中文").unwrap();
        assert_eq!(renamed_cn.name, "改名中文");
        assert_eq!(
            fs::read_to_string(dir_kb.join("我的键盘.yaml")).unwrap(),
            other_cn_yaml,
            "renaming 我的键盘 must not overwrite 我的键盘.yaml belonging to my.other"
        );
        assert!(list_keyboards(&path).unwrap().iter().any(|k| k.id == "我的键盘" && k.name == "改名中文"));

        // 5. Broken draft at my.japanese.yaml must not be overwritten when applying remapped keytao.japanese.yaml.
        let broken_draft = "version: 2\nmeta: [\n";
        fs::write(dir_kb.join("my.japanese.yaml"), broken_draft).unwrap();
        let col_jp = serde_json::json!({
            "version": 2,
            "meta": { "id": "keytao.japanese", "name": "Custom JP" },
            "rows": [[{"label": "J", "value": "j"}]]
        });
        fs::write(dir_kb.join("keytao.japanese.yaml"), serde_yaml::to_string(&col_jp).unwrap()).unwrap();
        let list = list_keyboards(&path).unwrap();
        let remapped = list.iter().find(|k| !k.built_in && k.name == "Custom JP").unwrap();
        assert_ne!(remapped.id, "my.japanese", "remap must avoid occupied broken my.japanese.yaml");
        apply_keyboard(&path, &remapped.id).unwrap();
        assert_eq!(
            fs::read_to_string(dir_kb.join("my.japanese.yaml")).unwrap(),
            broken_draft,
            "apply must never overwrite broken draft my.japanese.yaml"
        );

        // 6. Unreadable (chmod 000) file at my.secret.yaml must never be overwritten by import or save.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let secret_path = dir_kb.join("my.secret.yaml");
            let secret_content = "secret: true\n";
            fs::write(&secret_path, secret_content).unwrap();
            fs::set_permissions(&secret_path, fs::Permissions::from_mode(0o000)).unwrap();

            let incoming_secret = serde_json::json!({
                "version": 2,
                "meta": { "id": "my.secret", "name": "Incoming Secret" },
                "rows": [[{"label": "S", "value": "s"}]]
            });
            let imp_secret = import_keyboard(&path, &incoming_secret.to_string(), false).unwrap();
            assert_eq!(imp_secret.disposition, "copied");
            assert_ne!(imp_secret.id, "my.secret");

            let doc = get_keyboard_document(&path, "keytao.qwerty26").unwrap();
            let saved_secret = save_keyboard_document(&path, "my.secret", &doc.layout_json, false).unwrap();
            assert_ne!(saved_secret.id, "my.secret");

            fs::set_permissions(&secret_path, fs::Permissions::from_mode(0o644)).unwrap();
            assert_eq!(
                fs::read_to_string(&secret_path).unwrap(),
                secret_content,
                "chmod 000 file my.secret.yaml must remain untouched"
            );
        }

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn differing_case_existing_ids_stay_separate_and_do_not_cross_delete() {
        let (dir, path) = temp_keyboard_path("fault4-exact-case-group");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        let upper_alpha = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.Alpha", "name": "Upper Alpha" },
            "rows": [[{"label": "U", "value": "u"}]]
        });
        let lower_alpha = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.alpha", "name": "Lower Alpha" },
            "rows": [[{"label": "L", "value": "l"}]]
        });
        fs::write(dir_kb.join("file_a.yaml"), serde_yaml::to_string(&upper_alpha).unwrap()).unwrap();
        fs::write(dir_kb.join("file_b.yaml"), serde_yaml::to_string(&lower_alpha).unwrap()).unwrap();

        let list = list_keyboards(&path).unwrap();
        assert!(list.iter().any(|k| k.id == "my.Alpha" && k.name == "Upper Alpha"));
        assert!(list.iter().any(|k| k.id == "my.alpha" && k.name == "Lower Alpha"));

        // Renaming my.Alpha must keep file_b.yaml (my.alpha) intact.
        let renamed = rename_keyboard(&path, "my.Alpha", "Upper Alpha Renamed").unwrap();
        assert_eq!(renamed.id, "my.Alpha");
        assert_eq!(renamed.name, "Upper Alpha Renamed");
        assert!(dir_kb.join("file_b.yaml").is_file(), "rename of my.Alpha must not delete file_b.yaml");

        // Deleting my.Alpha must keep file_b.yaml (my.alpha) intact.
        delete_keyboard(&path, "my.Alpha").unwrap();
        assert!(dir_kb.join("file_b.yaml").is_file(), "delete of my.Alpha must not delete file_b.yaml");
        let list_after = list_keyboards(&path).unwrap();
        assert!(list_after.iter().all(|k| k.id != "my.Alpha"));
        assert!(list_after.iter().any(|k| k.id == "my.alpha" && k.name == "Lower Alpha"));

        // New ID check remains case-insensitive.
        let dup = duplicate_keyboard(&path, "my.alpha", Some("Dup")).unwrap();
        assert!(!dup.id.eq_ignore_ascii_case("my.alpha"));

        let _ = fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[test]
    fn delete_updates_keyboard_yaml_before_unlinking_user_file() {
        use std::os::unix::fs::PermissionsExt;

        let (dir, path) = temp_keyboard_path("fault7-delete-order");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        let user_jp = serde_json::json!({
            "version": 2,
            "meta": { "id": "keytao.japanese", "name": "My Custom JP" },
            "rows": [[{"label": "MY-JP", "value": "j"}]]
        });
        let user_yaml = serde_yaml::to_string(&user_jp).unwrap();
        fs::write(dir_kb.join("keytao.japanese.yaml"), &user_yaml).unwrap();
        let compiled = compile_keyboard_yaml("keytao.japanese", &user_yaml).unwrap();
        fs::write(&path, &compiled).unwrap();

        // Make keyboard.yaml and <userRoot> read-only while keyboards/ stays writable.
        fs::set_permissions(&path, fs::Permissions::from_mode(0o444)).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o555)).unwrap();

        let err = delete_keyboard(&path, "my.japanese");
        let _ = fs::set_permissions(&dir, fs::Permissions::from_mode(0o755));
        let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o644));

        assert!(err.is_err(), "delete must fail when keyboard.yaml cannot be updated");
        assert!(
            dir_kb.join("keytao.japanese.yaml").is_file(),
            "user file must NOT be unlinked when keyboard.yaml write fails"
        );
        let ime = crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert!(!ime.built_in && ime.rows[0][0].label == "MY-JP");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn canonical_id_filename_wins_over_sync_conflict_copy() {
        let (dir, path) = temp_keyboard_path("fault8-canonical-winner");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        let original = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.foo", "name": "Original V2" },
            "rows": [[{"label": "V2", "value": "2"}]]
        });
        let conflict = serde_json::json!({
            "version": 2,
            "meta": { "id": "my.foo", "name": "Sync Conflict V1" },
            "rows": [[{"label": "V1", "value": "1"}]]
        });
        fs::write(dir_kb.join("my.foo.yaml"), serde_yaml::to_string(&original).unwrap()).unwrap();
        fs::write(dir_kb.join("my.foo (1).yaml"), serde_yaml::to_string(&conflict).unwrap()).unwrap();

        let list = list_keyboards(&path).unwrap();
        let foo = list.iter().find(|k| k.id == "my.foo").unwrap();
        assert_eq!(foo.name, "Original V2", "my.foo.yaml must win over my.foo (1).yaml");

        let doc = get_keyboard_document(&path, "my.foo").unwrap();
        let parsed: Value = serde_json::from_str(&doc.layout_json).unwrap();
        assert_eq!(parsed["rows"][0][0]["label"], "V2");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn rename_updates_legacy_keyboard_wrapped_files() {
        let (dir, path) = temp_keyboard_path("fault9-legacy-wrapper");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        let wrapped = r#"keyboard:
  meta:
    id: keytao.japanese
    name: Wrapped Old
  rows:
    - [ { label: "W", value: "w" } ]
"#;
        fs::write(dir_kb.join("keytao.japanese.yaml"), wrapped).unwrap();

        let renamed = rename_keyboard(&path, "my.japanese", "Wrapped New").unwrap();
        assert_eq!(renamed.name, "Wrapped New");

        let listed = list_keyboards(&path)
            .unwrap()
            .into_iter()
            .find(|k| k.id == "my.japanese")
            .unwrap();
        assert_eq!(listed.name, "Wrapped New");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn active_colliding_user_keyboard_survives_rename_and_edits_while_chosen_builtin_stays_builtin() {
        // (a) Active colliding user keyboard with a different filename (custom_jp.yaml, meta.id: keytao.japanese).
        {
            let (dir, path) = temp_keyboard_path("fault5-renamed-file");
            let dir_kb = keyboards_dir(&path);
            fs::create_dir_all(&dir_kb).unwrap();

            let user_jp = serde_json::json!({
                "version": 2,
                "meta": { "id": "keytao.japanese", "name": "My Alpha3 JP" },
                "rows": [[{"label": "MY-JP", "value": "j"}]]
            });
            let user_yaml = serde_yaml::to_string(&user_jp).unwrap();
            fs::write(dir_kb.join("custom_jp.yaml"), &user_yaml).unwrap();
            let compiled = compile_keyboard_yaml("keytao.japanese", &user_yaml).unwrap();
            fs::write(&path, &compiled).unwrap();

            let ime = crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
            assert!(!ime.built_in, "renamed colliding user keyboard must not be hijacked by built-in");
            assert_eq!(ime.rows[0][0].label, "MY-JP");

            let list = list_keyboards(&path).unwrap();
            let user_entry = list
                .iter()
                .find(|k| !k.built_in && k.name == "My Alpha3 JP")
                .expect("custom_jp.yaml must be listed");
            assert_eq!(user_entry.id, "custom_jp");
            assert!(user_entry.current, "renamed colliding user keyboard must stay active in App");
            assert!(
                !list.iter().find(|k| k.id == "keytao.japanese").unwrap().current,
                "built-in keytao.japanese must not be marked current"
            );

            // Sibling my.foo.yaml (meta.id: keytao.japanese) must not collide with my.foo.json (meta.id: my.foo).
            let foo_json = serde_json::json!({
                "version": 2,
                "meta": { "id": "my.foo", "name": "Foo JSON" },
                "rows": [[{"label": "F", "value": "f"}]]
            });
            fs::write(dir_kb.join("my.foo.json"), foo_json.to_string()).unwrap();
            let col_foo = serde_json::json!({
                "version": 2,
                "meta": { "id": "keytao.stroke", "name": "Col Stroke" },
                "rows": [[{"label": "S", "value": "s"}]]
            });
            fs::write(dir_kb.join("my.foo.yaml"), serde_yaml::to_string(&col_foo).unwrap()).unwrap();
            let list2 = list_keyboards(&path).unwrap();
            assert!(list2.iter().any(|k| k.id == "my.foo" && k.name == "Foo JSON"));
            assert!(list2.iter().any(|k| k.id == "my.stroke" && k.name == "Col Stroke"));

            let _ = fs::remove_dir_all(dir);
        }

        // (b) Active colliding user keyboard whose source file was edited after apply (apply=false / synced).
        {
            let (dir, path) = temp_keyboard_path("fault5-edited-source");
            let dir_kb = keyboards_dir(&path);
            fs::create_dir_all(&dir_kb).unwrap();

            let v1 = serde_json::json!({
                "version": 2,
                "meta": { "id": "keytao.japanese", "name": "My JP V1" },
                "rows": [[{"label": "JP-V1", "value": "1"}]]
            });
            let v2 = serde_json::json!({
                "version": 2,
                "meta": { "id": "keytao.japanese", "name": "My JP V2" },
                "rows": [[{"label": "JP-V2", "value": "2"}]]
            });
            let v1_yaml = serde_yaml::to_string(&v1).unwrap();
            let v2_yaml = serde_yaml::to_string(&v2).unwrap();
            fs::write(dir_kb.join("keytao.japanese.yaml"), &v2_yaml).unwrap();
            let compiled_v1 = compile_keyboard_yaml("keytao.japanese", &v1_yaml).unwrap();
            fs::write(&path, &compiled_v1).unwrap();

            let ime = crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
            assert!(!ime.built_in, "edited colliding user keyboard must not be hijacked by built-in");
            assert_eq!(ime.rows[0][0].label, "JP-V1");

            let list = list_keyboards(&path).unwrap();
            let user_entry = list.iter().find(|k| k.id == "my.japanese").unwrap();
            assert!(user_entry.current, "edited colliding user keyboard must stay active in App");
            assert!(!list.iter().find(|k| k.id == "keytao.japanese").unwrap().current);

            let _ = fs::remove_dir_all(dir);
        }

        // (c) Built-in chosen by user stays built-in when colliding file arrives later (same or different filename).
        {
            let (dir, path) = temp_keyboard_path("fault5-chosen-builtin");
            let dir_kb = keyboards_dir(&path);
            fs::create_dir_all(&dir_kb).unwrap();
            apply_keyboard(&path, "keytao.japanese#main").unwrap();

            let synced = serde_json::json!({
                "version": 2,
                "meta": { "id": "keytao.japanese", "name": "Synced JP" },
                "rows": [[{"label": "SYNC-JP", "value": "s"}]]
            });
            fs::write(dir_kb.join("custom_jp.yaml"), serde_yaml::to_string(&synced).unwrap()).unwrap();

            let ime = crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
            assert!(ime.built_in, "chosen built-in must stay built-in after colliding file arrives");
            assert_eq!(ime.id, "keytao.japanese");

            let list = list_keyboards(&path).unwrap();
            assert!(list.iter().find(|k| k.id == "keytao.japanese").unwrap().current);
            let user_entry = list.iter().find(|k| !k.built_in && k.name == "Synced JP").unwrap();
            assert!(!user_entry.current);

            let _ = fs::remove_dir_all(dir);
        }
    }

    #[test]
    fn switching_and_resolving_built_in_skips_unrelated_user_files_and_loads_folder_at_most_once() {
        let (dir, path) = temp_keyboard_path("fault6-no-unrelated-reads");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        let reset_counters = || {
            TEST_USER_FILE_READS.with(|c| c.set(0));
            TEST_USER_FILE_PARSES.with(|c| c.set(0));
        };
        let counts = || {
            (
                TEST_USER_FILE_READS.with(|c| c.get()),
                TEST_USER_FILE_PARSES.with(|c| c.get()),
            )
        };

        for i in 0..6 {
            let kb = serde_json::json!({
                "version": 2,
                "meta": { "id": format!("my.unrelated_{i}"), "name": format!("Unrelated {i}") },
                "rows": [[{"label": format!("U{i}"), "value": "u"}]]
            });
            fs::write(
                dir_kb.join(format!("my.unrelated_{i}.yaml")),
                serde_yaml::to_string(&kb).unwrap(),
            )
            .unwrap();
        }

        // 1. Built-in -> built-in switch + IME resolve must read and parse ZERO unrelated user files.
        apply_keyboard(&path, "keytao.qwerty26").unwrap();
        reset_counters();
        apply_keyboard(&path, "keytao.japanese#main").unwrap();
        let ime_builtin =
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert!(ime_builtin.built_in && ime_builtin.id == "keytao.japanese");
        assert_eq!(
            counts(),
            (0, 0),
            "built-in switch + IME resolve must read and parse 0 unrelated user files"
        );

        // 2. Switching to a user keyboard + IME resolve must load the user folder at most once.
        reset_counters();
        apply_keyboard(&path, "my.unrelated_0").unwrap();
        let ime_user =
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert!(!ime_user.built_in && ime_user.id == "my.unrelated_0");
        assert_eq!(
            counts(),
            (6, 6),
            "apply_keyboard(user) + IME resolve must load the 6 user files at most once"
        );

        // 3. list_keyboards must load the user folder exactly once (not twice).
        reset_counters();
        let list = list_keyboards(&path).unwrap();
        assert!(list.iter().any(|k| k.id == "my.unrelated_0" && k.current));
        assert_eq!(
            counts(),
            (6, 6),
            "list_keyboards must load the 6 user files exactly once"
        );

        // 4. Older/updated built-in hash with unrelated user files must parse ZERO unrelated user files.
        let (qwerty_kb, _) = parse_stored_keyboard(
            find_builtin_yaml("keytao.qwerty26").unwrap().1,
            "keytao.qwerty26",
            true,
        )
        .unwrap();
        let mut old_qwerty = qwerty_kb.merged_value_for_variant(None).unwrap();
        old_qwerty["meta"]["name"] = Value::String("Old Builtin Name".into());
        let compiled_old = compile_merged_keyboard_yaml(
            "keytao.qwerty26",
            None,
            &old_qwerty,
            &BTreeMap::new(),
        )
        .unwrap();
        fs::write(&path, &compiled_old).unwrap();

        reset_counters();
        let refreshed =
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert!(refreshed.built_in && refreshed.name == "标准 26 键");
        assert_eq!(
            TEST_USER_FILE_PARSES.with(|c| c.get()),
            0,
            "unrelated user files must never be YAML-parsed even when built-in hash differs"
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn key_rules_marker_strips_legacy_backspace_long_press_and_preserves_intentional_saves() {
        let (dir, path) = temp_keyboard_path("key-rules-backspace");
        let legacy_yaml = r#"version: 2
meta:
  id: my.legacy_bs
  name: Legacy BS
rows:
  - - { label: "a", value: "a" }
    - { label: "⌫", action: { type: backspace }, swipeUp: { type: edit, value: clearAll }, longPress: { type: edit, value: clearAll } }
"#;
        let user_file = dir.join("keyboards").join("my.legacy_bs.yaml");
        fs::create_dir_all(user_file.parent().unwrap()).unwrap();
        fs::write(&user_file, legacy_yaml).unwrap();
        fs::write(&path, legacy_yaml).unwrap();

        // Both editor (get_keyboard_document) and IME (resolve_mobile_layout_from_paths) strip the leftover.
        let doc = get_keyboard_document(&path, "my.legacy_bs").unwrap();
        let editor_json: Value = serde_json::from_str(&doc.layout_json).unwrap();
        assert!(editor_json["rows"][0][1].get("longPress").is_none());
        let ime_layout =
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert!(ime_layout.rows[0][1].long_press.is_none());

        // User intentionally sets backspace longPress == swipeUp and saves -> keyRules marker preserves it.
        let mut edited = editor_json;
        edited["rows"][0][1]["longPress"] = serde_json::json!({"type": "edit", "value": "clearAll"});
        save_keyboard_document(&path, "my.legacy_bs", &edited.to_string(), true).unwrap();

        let saved_src = fs::read_to_string(&user_file).unwrap();
        assert!(saved_src.contains("keyRules"), "saved source must carry keyRules marker");
        let reloaded_doc = get_keyboard_document(&path, "my.legacy_bs").unwrap();
        let reloaded_json: Value = serde_json::from_str(&reloaded_doc.layout_json).unwrap();
        assert_eq!(reloaded_json["rows"][0][1]["longPress"]["value"], "clearAll");
        let reloaded_ime =
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert_eq!(
            reloaded_ime.rows[0][1]
                .long_press
                .as_deref()
                .and_then(|c| c.value.as_deref()),
            Some("clearAll")
        );

        // Share / import round-trip keeps the marker and intentional backspace longPress.
        let exported = export_keyboard(&path, "my.legacy_bs").unwrap();
        let imported = import_keyboard(&path, &exported.share_string, false).unwrap();
        let imp_doc = get_keyboard_document(&path, &imported.id).unwrap();
        let imp_json: Value = serde_json::from_str(&imp_doc.layout_json).unwrap();
        assert_eq!(imp_json["rows"][0][1]["longPress"]["value"], "clearAll");

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn repair_m6_save_does_not_write_propagated_icon_and_m9_variant_and_containers() {
        let (dir, path) = temp_keyboard_path("repair-m6-m9");
        let kb_dir = keyboards_dir(&path);
        fs::create_dir_all(&kb_dir).unwrap();

        // M6: saving Chinese Shift icon on a keyboard with asciiRows must not write icon into saved asciiRows.
        let mut qwerty: Value =
            serde_json::from_str(&get_keyboard_document(&path, "keytao.qwerty26").unwrap().layout_json)
                .unwrap();
        qwerty["rows"][2][0]["icon"] = "filled".into();
        let saved_m6 = save_keyboard_document(&path, "keytao.qwerty26", &qwerty.to_string(), false).unwrap();
        let saved_yaml = fs::read_to_string(kb_dir.join(format!("{}.yaml", saved_m6.id))).unwrap();
        let saved_val: Value = serde_yaml::from_str(&saved_yaml).unwrap();
        assert!(
            saved_val["asciiRows"][2][0].get("icon").is_none(),
            "M6: propagated icon must NOT be written into saved asciiRows"
        );

        // M9: variant with keyRules: v2 must NOT disable stripping legacy clearAll from unmarked parent.
        let parent_variant_yaml = r#"version: 2
meta:
  id: my.m9_var
  name: M9 Variant
  variantName: Main
rows:
  - - { label: "⌫", action: { type: backspace }, swipeUp: { type: edit, value: clearAll }, longPress: { type: edit, value: clearAll, fallbackValue: null } }
variants:
  - id: v2
    name: V2
    keyRules: v2
    height: 250
"#;
        fs::write(kb_dir.join("my.m9_var.yaml"), parent_variant_yaml).unwrap();
        let var_doc = get_keyboard_document(&path, "my.m9_var#v2").unwrap();
        let var_json: Value = serde_json::from_str(&var_doc.layout_json).unwrap();
        assert!(
            var_json["rows"][0][0].get("longPress").is_none(),
            "M9: unmarked parent clearAll must be stripped even when variant carries keyRules: v2"
        );

        // M9: saving a variant of a legacy file with object-valued layers & non-clearAll longPress.
        let containers_yaml = r#"version: 2
meta:
  id: my.m9_containers
  name: M9 Containers
  variantName: Main
rows:
  - - { label: "a", value: "a" }
    - { label: "⌫", action: { type: backspace }, swipeUp: { type: edit, value: paste }, longPress: { type: edit, value: paste } }
layers:
  custom:
    rows:
      - - { label: "⌫", action: { type: backspace }, swipeUp: { type: edit, value: clearAll }, longPress: { type: edit, value: clearAll, fallbackValue: null } }
variants:
  - id: v2
    name: V2
    height: 260
"#;
        fs::write(kb_dir.join("my.m9_containers.yaml"), containers_yaml).unwrap();
        let mut v2_doc: Value =
            serde_json::from_str(&get_keyboard_document(&path, "my.m9_containers#v2").unwrap().layout_json)
                .unwrap();
        v2_doc["height"] = 264.into();
        save_keyboard_document(&path, "my.m9_containers#v2", &v2_doc.to_string(), false).unwrap();
        let saved_containers: Value =
            serde_yaml::from_str(&fs::read_to_string(kb_dir.join("my.m9_containers.yaml")).unwrap())
                .unwrap();
        assert!(
            saved_containers["layers"]["custom"]["rows"][0][0]
                .get("longPress")
                .is_none(),
            "M9: object-valued layer legacy clearAll with fallbackValue:null must be stripped on save"
        );
        assert_eq!(
            saved_containers["rows"][0][1]["longPress"]["value"], "paste",
            "M9: non-clearAll Backspace longPress must be preserved on save"
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn variant_add_copies_main_or_variant_enforces_names_ids_and_limit() {
        let (dir, path) = temp_keyboard_path("variant-add");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();
        let src_file = dir_kb.join("my.board.yaml");
        fs::write(
            &src_file,
            r#"version: 2
adaptiveHeight: true
customRoot: keep-root
meta:
  id: my.board
  name: 我的键盘
  description: 保留说明
  customMeta: keep-meta
height: 266
rows:
  - - { label: q, value: q }
    - { label: w, value: w }
"#,
        )
        .unwrap();

        // First variant on a keyboard without variants requires valid main_variant_name.
        assert!(add_keyboard_variant(&path, "my.board", "单手", None, false).is_err());
        assert!(add_keyboard_variant(&path, "my.board", "单手", Some("   "), false).is_err());
        assert!(
            add_keyboard_variant(&path, "my.board", "单手", Some(&"甲".repeat(21)), false).is_err()
        );
        assert!(add_keyboard_variant(&path, "my.board", "默认", Some(" 默认 "), false).is_err());
        assert!(add_keyboard_variant(&path, "my.board", "   ", Some("标准"), false).is_err());
        assert!(
            add_keyboard_variant(&path, "my.board", &"乙".repeat(21), Some("标准"), false).is_err()
        );

        // Add first variant copying main -> stores no differences, sets meta.variantName, gets id v2.
        let r1 = add_keyboard_variant(&path, "my.board", "  单手  ", Some("  标准  "), false)
            .unwrap();
        assert_eq!(r1.open_id, "my.board#v2");
        assert!(!r1.summary.current);
        assert_eq!(
            r1.summary
                .variants
                .iter()
                .map(|v| (v.id.as_str(), v.name.as_str()))
                .collect::<Vec<_>>(),
            vec![("my.board#main", "标准"), ("my.board#v2", "单手")]
        );
        let raw1: Value = serde_yaml::from_str(&fs::read_to_string(&src_file).unwrap()).unwrap();
        assert_eq!(raw1["adaptiveHeight"], Value::Bool(true));
        assert_eq!(raw1["customRoot"], serde_json::json!("keep-root"));
        assert_eq!(raw1["meta"]["description"], serde_json::json!("保留说明"));
        assert_eq!(raw1["meta"]["customMeta"], serde_json::json!("keep-meta"));
        assert_eq!(raw1["meta"]["variantName"], serde_json::json!("标准"));
        assert_eq!(
            raw1["variants"][0],
            serde_json::json!({ "id": "v2", "name": "单手" }),
            "copy of main must store no differences"
        );

        // Duplicate name against main or existing variant is rejected.
        assert!(add_keyboard_variant(&path, "my.board#main", "标准", None, false).is_err());
        assert!(add_keyboard_variant(&path, "my.board#main", "单手", None, false).is_err());

        // Inject custom diff + unknown field on v2, then copy v2 -> takes over entry with unknown fields.
        let mut with_extra = raw1.clone();
        with_extra["variants"][0]["height"] = serde_json::json!(290);
        with_extra["variants"][0]["adaptiveHeight"] = serde_json::json!(false);
        with_extra["variants"][0]["unknownVarField"] = serde_json::json!({"k": 42});
        fs::write(&src_file, serde_yaml::to_string(&with_extra).unwrap()).unwrap();

        let r2 = add_keyboard_variant(&path, "my.board#v2", "左手", None, false).unwrap();
        assert_eq!(r2.open_id, "my.board#v3");
        let raw2: Value = serde_yaml::from_str(&fs::read_to_string(&src_file).unwrap()).unwrap();
        assert_eq!(raw2["variants"][1]["id"], serde_json::json!("v3"));
        assert_eq!(raw2["variants"][1]["name"], serde_json::json!("左手"));
        assert_eq!(raw2["variants"][1]["height"], serde_json::json!(290));
        assert_eq!(raw2["variants"][1]["adaptiveHeight"], Value::Bool(false));
        assert_eq!(
            raw2["variants"][1]["unknownVarField"],
            serde_json::json!({"k": 42})
        );

        // Delete v2, then add again -> reuses smallest free id `v2`!
        let del = delete_keyboard_variant(&path, "my.board#v2").unwrap();
        assert_eq!(del.open_id, "my.board#main");
        let r3 = add_keyboard_variant(&path, "my.board#main", "紧凑", None, false).unwrap();
        assert_eq!(r3.open_id, "my.board#v2");
        assert_eq!(
            r3.summary
                .variants
                .iter()
                .map(|v| (v.id.as_str(), v.name.as_str()))
                .collect::<Vec<_>>(),
            vec![
                ("my.board#main", "标准"),
                ("my.board#v3", "左手"),
                ("my.board#v2", "紧凑"),
            ]
        );

        // Fill up to MAX_KEYBOARD_VARIANTS (8 non-main), then the 9th must fail.
        for i in 3..=MAX_KEYBOARD_VARIANTS {
            let res =
                add_keyboard_variant(&path, "my.board#main", &format!("变体{i}"), None, false)
                    .unwrap();
            assert_eq!(res.summary.variants.len(), i + 1);
        }
        assert!(
            add_keyboard_variant(&path, "my.board#main", "超限变体", None, false).is_err(),
            "adding beyond MAX_KEYBOARD_VARIANTS must fail"
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn variant_rename_main_and_non_main_preserves_order_and_fields() {
        let (dir, path) = temp_keyboard_path("variant-rename");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();
        let src_file = dir_kb.join("my.ren.yaml");
        fs::write(
            &src_file,
            r#"version: 2
adaptiveHeight: true
meta:
  id: my.ren
  name: 重命名测试
  variantName: 主布局
rows:
  - - { label: a, value: a }
variants:
  - id: alt1
    name: 副一
    unknownX: 1
  - id: alt2
    name: 副二
    unknownY: 2
"#,
        )
        .unwrap();

        // Rename main updates meta.variantName.
        let r_main = rename_keyboard_variant(&path, "my.ren#main", "  主方案  ").unwrap();
        assert_eq!(r_main.open_id, "my.ren#main");
        assert_eq!(
            r_main
                .summary
                .variants
                .iter()
                .map(|v| (v.id.as_str(), v.name.as_str()))
                .collect::<Vec<_>>(),
            vec![
                ("my.ren#main", "主方案"),
                ("my.ren#alt1", "副一"),
                ("my.ren#alt2", "副二"),
            ]
        );

        // Duplicate name or invalid length fails.
        assert!(rename_keyboard_variant(&path, "my.ren#alt1", "主方案").is_err());
        assert!(rename_keyboard_variant(&path, "my.ren#alt1", "副二").is_err());
        assert!(rename_keyboard_variant(&path, "my.ren#alt1", "   ").is_err());
        assert!(rename_keyboard_variant(&path, "my.ren#alt1", &"名".repeat(21)).is_err());

        // Rename non-main preserves order, unknown fields, and adaptiveHeight.
        let r_alt = rename_keyboard_variant(&path, "my.ren#alt1", "新副一").unwrap();
        assert_eq!(r_alt.open_id, "my.ren#alt1");
        let raw: Value = serde_yaml::from_str(&fs::read_to_string(&src_file).unwrap()).unwrap();
        assert_eq!(raw["adaptiveHeight"], Value::Bool(true));
        assert_eq!(raw["meta"]["variantName"], serde_json::json!("主方案"));
        assert_eq!(raw["variants"][0]["id"], serde_json::json!("alt1"));
        assert_eq!(raw["variants"][0]["name"], serde_json::json!("新副一"));
        assert_eq!(raw["variants"][0]["unknownX"], serde_json::json!(1));
        assert_eq!(raw["variants"][1]["id"], serde_json::json!("alt2"));
        assert_eq!(raw["variants"][1]["unknownY"], serde_json::json!(2));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn variant_delete_handles_main_rejection_active_last_used_and_last_one() {
        let (dir, path) = temp_keyboard_path("variant-delete");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();
        let src_file = dir_kb.join("my.del.yaml");
        fs::write(
            &src_file,
            r#"version: 2
meta:
  id: my.del
  name: 删除测试
  variantName: 主
rows:
  - - { label: M, value: m }
variants:
  - id: v2
    name: 副二
    rows:
      - - { label: V2, value: v2 }
  - id: v3
    name: 副三
    rows:
      - - { label: V3, value: v3 }
"#,
        )
        .unwrap();

        // Main cannot be deleted.
        assert!(delete_keyboard_variant(&path, "my.del#main").is_err());

        // 1. Delete active variant -> main takes its place and keyboard.yaml is rewritten.
        apply_keyboard(&path, "my.del#v2").unwrap();
        let ime_before =
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert_eq!(ime_before.rows[0][0].label, "V2");

        let d1 = delete_keyboard_variant(&path, "my.del#v2").unwrap();
        assert_eq!(d1.open_id, "my.del#main");
        assert!(d1.summary.current);
        assert!(d1.summary.variants[0].current);
        assert_eq!(d1.summary.variants.len(), 2);
        let ime_after =
            crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        assert_eq!(ime_after.rows[0][0].label, "M");
        assert_eq!(ime_after.variant_id.as_deref(), Some("main"));

        // 2. Make v3 the last-used variant on my.del, then switch active to qwerty26.
        // Deleting v3 (last-used AND last non-main variant) updates keyboard.yaml's lastVariants
        // while keeping qwerty26 active, and removes `variants` & `meta.variantName`.
        apply_keyboard(&path, "my.del#v3").unwrap();
        apply_keyboard(&path, "keytao.qwerty26").unwrap();
        let compiled_before = fs::read_to_string(&path).unwrap();
        assert!(compiled_before.contains("my.del: v3"));

        let d2 = delete_keyboard_variant(&path, "my.del#v3").unwrap();
        assert_eq!(d2.open_id, "my.del");
        assert!(!d2.summary.current);
        assert!(d2.summary.variants.is_empty());
        let raw_after: Value =
            serde_yaml::from_str(&fs::read_to_string(&src_file).unwrap()).unwrap();
        assert!(raw_after.get("variants").is_none());
        assert!(raw_after["meta"].get("variantName").is_none());
        let compiled_after = fs::read_to_string(&path).unwrap();
        assert!(compiled_after.contains("keyboardId: keytao.qwerty26"));
        assert!(!compiled_after.contains("my.del: v3"));

        // 3. Also verify deleting a last-used variant when OTHER variants still remain sets lastVariants[id] = main.
        add_keyboard_variant(&path, "my.del", "甲", Some("主"), false).unwrap();
        add_keyboard_variant(&path, "my.del#main", "乙", None, false).unwrap();
        apply_keyboard(&path, "my.del#v2").unwrap();
        apply_keyboard(&path, "keytao.qwerty26").unwrap();
        let d3 = delete_keyboard_variant(&path, "my.del#v2").unwrap();
        assert_eq!(d3.open_id, "my.del#main");
        assert!(!d3.summary.current);
        let compiled_d3 = fs::read_to_string(&path).unwrap();
        assert!(compiled_d3.contains("keyboardId: keytao.qwerty26"));
        assert!(compiled_d3.contains("my.del: main"));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn variant_ops_on_builtin_fork_active_and_inactive_and_rollback_on_write_failure() {
        let (dir, path) = temp_keyboard_path("variant-builtin");

        // 1. Built-in NOT active: add/rename/delete fork without activating copy.
        apply_keyboard(&path, "keytao.qwerty26").unwrap();
        let add_inactive =
            add_keyboard_variant(&path, "keytao.keytao26#semicolon", "单手", None, false).unwrap();
        assert_eq!(add_inactive.summary.name, "键道6（自定义）");
        assert!(!add_inactive.summary.built_in);
        assert!(!add_inactive.summary.current);
        assert!(add_inactive.open_id.ends_with("#v2"));
        assert_eq!(
            list_keyboards(&path)
                .unwrap()
                .iter()
                .find(|k| k.current)
                .unwrap()
                .id,
            "keytao.qwerty26"
        );

        let ren_inactive =
            rename_keyboard_variant(&path, "keytao.lssp_3x5#main", "三乘五").unwrap();
        assert_eq!(ren_inactive.summary.name, "李氏三拼（自定义）");
        assert!(!ren_inactive.summary.current);
        assert_eq!(ren_inactive.summary.variants[0].name, "三乘五");

        let del_inactive = delete_keyboard_variant(&path, "keytao.japanese#romaji").unwrap();
        assert_eq!(del_inactive.summary.name, "日语（自定义）");
        assert!(!del_inactive.summary.current);
        assert!(del_inactive.summary.variants.is_empty());
        assert_eq!(del_inactive.open_id, del_inactive.summary.id);

        // 2. Built-in ACTIVE:
        //    - add with apply=false: copy becomes active with the SAME active variant (semicolon), open_id is new v2.
        apply_keyboard(&path, "keytao.keytao26#semicolon").unwrap();
        let add_active_no_apply =
            add_keyboard_variant(&path, "keytao.keytao26#main", "右手", None, false).unwrap();
        assert!(add_active_no_apply.summary.current);
        assert!(add_active_no_apply.open_id.ends_with("#v2"));
        let active_var = add_active_no_apply
            .summary
            .variants
            .iter()
            .find(|v| v.current)
            .unwrap();
        assert!(
            active_var.id.ends_with("#semicolon"),
            "copy must stay on previously active semicolon variant when apply=false"
        );

        //    - add with apply=true: copy becomes active with the NEW variant.
        apply_keyboard(&path, "keytao.keytao26#semicolon").unwrap();
        let add_active_apply =
            add_keyboard_variant(&path, "keytao.keytao26#main", "左手", None, true).unwrap();
        assert!(add_active_apply.summary.current);
        let active_var2 = add_active_apply
            .summary
            .variants
            .iter()
            .find(|v| v.current)
            .unwrap();
        assert_eq!(active_var2.id, add_active_apply.open_id);

        //    - rename on active built-in: copy becomes active with the same variant.
        apply_keyboard(&path, "keytao.lssp_3x5#4x4").unwrap();
        let ren_active = rename_keyboard_variant(&path, "keytao.lssp_3x5#main", "标准3x5").unwrap();
        assert!(ren_active.summary.current);
        assert!(ren_active.open_id.ends_with("#main"));
        assert!(ren_active
            .summary
            .variants
            .iter()
            .find(|v| v.current)
            .unwrap()
            .id
            .ends_with("#4x4"));

        //    - delete active variant on active built-in: copy becomes active on main (no variants left).
        apply_keyboard(&path, "keytao.japanese#romaji").unwrap();
        let del_active = delete_keyboard_variant(&path, "keytao.japanese#romaji").unwrap();
        assert!(del_active.summary.current);
        assert!(del_active.summary.variants.is_empty());
        assert_eq!(del_active.open_id, del_active.summary.id);

        // 3. Failure while writing keyboard.yaml leaves neither a half copy nor another active keyboard.
        let (fail_dir, fail_path) = temp_keyboard_path("variant-fail");
        // Make keyboard.yaml a directory so write_atomic(keyboard_path) fails (while read returns IsADirectory -> default active = keytao.qwerty26).
        fs::create_dir_all(&fail_path).unwrap();
        let kb_dir = keyboards_dir(&fail_path);
        let err = add_keyboard_variant(&fail_path, "keytao.qwerty26", "单手", Some("标准"), true);
        assert!(err.is_err(), "writing to directory keyboard.yaml must fail");
        let files_left: Vec<_> = fs::read_dir(&kb_dir)
            .into_iter()
            .flatten()
            .flatten()
            .map(|e| e.file_name())
            .collect();
        assert!(
            files_left.is_empty(),
            "failed built-in fork must roll back its newly created copy, found: {files_left:?}"
        );

        // Also verify rollback when modifying an existing active user keyboard fails to write keyboard.yaml.
        let (fail_user_dir, fail_user_path) = temp_keyboard_path("variant-fail-user");
        let fail_user_kb_dir = keyboards_dir(&fail_user_path);
        fs::create_dir_all(&fail_user_kb_dir).unwrap();
        let user_file = fail_user_kb_dir.join("my.failkb.yaml");
        let original_user_yaml = r#"version: 2
meta:
  id: my.failkb
  name: 回滚测试
  variantName: 主
rows:
  - - { label: a, value: a }
variants:
  - id: v2
    name: 副二
"#;
        fs::write(&user_file, original_user_yaml).unwrap();
        apply_keyboard(&fail_user_path, "my.failkb#v2").unwrap();
        // Replace keyboard.yaml with a read-only parent? Easier: make keyboard.yaml a directory after copying active state?
        // Actually if keyboard.yaml is a directory, active falls back to qwerty26, so pass apply=true to force writing keyboard.yaml!
        fs::remove_file(&fail_user_path).unwrap();
        fs::create_dir_all(&fail_user_path).unwrap();
        let err_user =
            add_keyboard_variant(&fail_user_path, "my.failkb#main", "副三", None, true);
        assert!(err_user.is_err());
        assert_eq!(
            fs::read_to_string(&user_file).unwrap(),
            original_user_yaml,
            "failed write to keyboard.yaml must restore original user keyboard file"
        );

        let _ = fs::remove_dir_all(dir);
        let _ = fs::remove_dir_all(fail_dir);
        let _ = fs::remove_dir_all(fail_user_dir);
    }

    #[test]
    fn variant_round_trip_add_edit_save_main_keeps_inheritance() {
        let (dir, path) = temp_keyboard_path("variant-roundtrip");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();
        let src_file = dir_kb.join("my.inherit.yaml");
        fs::write(
            &src_file,
            r##"version: 2
meta:
  id: my.inherit
  name: 继承测试
height: 260
keyGroups:
  g1:
    light: { background: "#111111", foreground: "#EEEEEE" }
rows:
  - - { label: q, value: q, group: g1 }
    - { label: w, value: w }
symbolRows:
  - - { label: "，", value: "，" }
"##,
        )
        .unwrap();

        // 1. Add v2 as copy of main.
        let added =
            add_keyboard_variant(&path, "my.inherit", "变体二", Some("主"), false).unwrap();
        assert_eq!(added.open_id, "my.inherit#v2");

        // 2. Edit ONLY `rows` on v2 and save.
        let v2_doc = get_keyboard_document(&path, "my.inherit#v2").unwrap();
        let mut v2_val: Value = serde_json::from_str(&v2_doc.layout_json).unwrap();
        v2_val["rows"][0][0]["label"] = serde_json::json!("Q2");
        save_keyboard_document(&path, "my.inherit#v2", &v2_val.to_string(), false).unwrap();

        // 3. Edit `height`, `symbolRows`, and `keyGroups.g1` on main and save.
        let main_doc = get_keyboard_document(&path, "my.inherit#main").unwrap();
        let mut main_val: Value = serde_json::from_str(&main_doc.layout_json).unwrap();
        main_val["height"] = serde_json::json!(296);
        main_val["symbolRows"][0][0]["label"] = serde_json::json!("！");
        main_val["keyGroups"]["g1"]["light"]["background"] = serde_json::json!("#222222");
        save_keyboard_document(&path, "my.inherit#main", &main_val.to_string(), false).unwrap();

        // 4. Reload v2: its edited rows remain, while height, symbolRows, and keyGroups inherit main!
        let v2_after = get_keyboard_document(&path, "my.inherit#v2").unwrap();
        let v2_after_val: Value = serde_json::from_str(&v2_after.layout_json).unwrap();
        assert_eq!(v2_after_val["rows"][0][0]["label"], serde_json::json!("Q2"));
        assert_eq!(v2_after_val["height"].as_f64(), Some(296.0));
        assert_eq!(
            v2_after_val["symbolRows"][0][0]["label"],
            serde_json::json!("！")
        );
        assert_eq!(
            v2_after_val["keyGroups"]["g1"]["light"]["background"],
            serde_json::json!("#222222")
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn m2_two_file_atomic_write_handles_disk_full_rename_order_and_zero_space_rollback() {
        use crate::atomic_write_faults::{with_hook, HookState};

        let has_tmp_files = |dir: &Path| {
            fs::read_dir(dir)
                .into_iter()
                .flatten()
                .flatten()
                .any(|e| e.file_name().to_string_lossy().ends_with(".tmp"))
        };

        let (dir, path) = temp_keyboard_path("m2-disk-full");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();
        let src_file = dir_kb.join("my.del.yaml");
        let original_src = r#"version: 2
meta:
  id: my.del
  name: 空间不足测试
  variantName: 主
rows:
  - - { label: M, value: m }
variants:
  - id: v2
    name: 副二
    rows:
      - - { label: V2, value: v2 }
"#;
        fs::write(&src_file, original_src).unwrap();
        apply_keyboard(&path, "my.del#v2").unwrap();
        let original_compiled = fs::read_to_string(&path).unwrap();

        // 1a. Disk runs out of space on the first temp file (ENOSPC): neither file changes, no .tmp left.
        let (res, _) = with_hook(
            HookState {
                write_budget: Some(original_src.len() + 32),
                ..Default::default()
            },
            || delete_keyboard_variant(&path, "my.del#v2"),
        );
        assert!(res.is_err(), "delete must fail when disk lacks space");
        assert_eq!(
            fs::read_to_string(&src_file).unwrap(),
            original_src,
            "ENOSPC must not leave source file mutated without keyboard.yaml"
        );
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            original_compiled,
            "ENOSPC must leave keyboard.yaml unchanged"
        );
        assert!(!has_tmp_files(&dir), "no .tmp left in root dir");
        assert!(!has_tmp_files(&dir_kb), "no .tmp left in keyboards dir");

        // 1b. Disk has space for backup + first temp file, then hits ENOSPC on the second temp file:
        //     zero renames happen, both target files stay untouched, and all temp files are removed.
        let (res_second_tmp, hook_second_tmp) = with_hook(
            HookState {
                write_budget: Some(original_compiled.len() * 2 + 16),
                ..Default::default()
            },
            || delete_keyboard_variant(&path, "my.del#v2"),
        );
        assert!(
            res_second_tmp.is_err(),
            "delete must fail when second temp file hits ENOSPC"
        );
        assert!(
            hook_second_tmp.writes.len() >= 3,
            "backup + first temp + failing second temp must be attempted before any rename: {:?}",
            hook_second_tmp.writes
        );
        assert!(
            hook_second_tmp.renames.is_empty(),
            "no rename may occur if staging the second temp file failed: {:?}",
            hook_second_tmp.renames
        );
        assert_eq!(fs::read_to_string(&src_file).unwrap(), original_src);
        assert_eq!(fs::read_to_string(&path).unwrap(), original_compiled);
        assert!(!has_tmp_files(&dir), "no .tmp left in root dir");
        assert!(!has_tmp_files(&dir_kb), "no .tmp left in keyboards dir");

        // 2. Delete on existing user keyboard renames keyboard.yaml FIRST, then source file.
        //    When the 2nd rename fails with 0 bytes left on disk (no writes allowed after 1st rename),
        //    keyboard.yaml rolls back via rename from its pre-written backup copy.
        let (res2, hook2) = with_hook(
            HookState {
                fail_rename_at: Some(2),
                fail_writes_after_first_rename: true,
                ..Default::default()
            },
            || delete_keyboard_variant(&path, "my.del#v2"),
        );
        assert!(res2.is_err(), "2nd rename failure must return Err");
        assert_eq!(
            hook2.renames.first().map(PathBuf::as_path),
            Some(path.as_path()),
            "deleting an existing keyboard variant must rename keyboard.yaml first"
        );
        assert_eq!(
            hook2.renames.get(1).map(PathBuf::as_path),
            Some(src_file.as_path()),
            "source file must be renamed second when deleting"
        );
        assert_eq!(
            hook2.renames.get(2).map(PathBuf::as_path),
            Some(path.as_path()),
            "rollback must rename pre-written backup back over keyboard.yaml"
        );
        assert_eq!(fs::read_to_string(&src_file).unwrap(), original_src);
        assert_eq!(fs::read_to_string(&path).unwrap(), original_compiled);
        assert!(!has_tmp_files(&dir));
        assert!(!has_tmp_files(&dir_kb));

        // 3. Adding (with apply=true) renames source file FIRST, then keyboard.yaml;
        //    when 2nd rename fails with 0 space left, source rolls back via rename.
        let (res3, hook3) = with_hook(
            HookState {
                fail_rename_at: Some(2),
                fail_writes_after_first_rename: true,
                ..Default::default()
            },
            || add_keyboard_variant(&path, "my.del#main", "副三", None, true),
        );
        assert!(res3.is_err());
        assert_eq!(
            hook3.renames.first().map(PathBuf::as_path),
            Some(src_file.as_path()),
            "adding a variant must rename source file first"
        );
        assert_eq!(
            hook3.renames.get(1).map(PathBuf::as_path),
            Some(path.as_path()),
            "keyboard.yaml must be renamed second when adding"
        );
        assert_eq!(
            hook3.renames.get(2).map(PathBuf::as_path),
            Some(src_file.as_path()),
            "rollback must rename pre-written backup back over source file"
        );
        assert_eq!(fs::read_to_string(&src_file).unwrap(), original_src);
        assert_eq!(fs::read_to_string(&path).unwrap(), original_compiled);
        assert!(!has_tmp_files(&dir));
        assert!(!has_tmp_files(&dir_kb));

        // 4. Making an own copy (forking active built-in, even on delete) renames source file FIRST,
        //    and removes the new copy if the 2nd rename fails.
        apply_keyboard(&path, "keytao.japanese#romaji").unwrap();
        let compiled_jp = fs::read_to_string(&path).unwrap();
        let (res4, hook4) = with_hook(
            HookState {
                fail_rename_at: Some(2),
                fail_writes_after_first_rename: true,
                ..Default::default()
            },
            || delete_keyboard_variant(&path, "keytao.japanese#romaji"),
        );
        assert!(res4.is_err());
        let first_rename = hook4
            .renames
            .first()
            .expect("making an own copy must rename the new source file first");
        assert_eq!(first_rename.parent(), Some(dir_kb.as_path()));
        let first_name = first_rename.file_name().unwrap().to_str().unwrap();
        assert!(
            first_name.starts_with("my.japanese-") && first_name.ends_with(".yaml"),
            "unexpected forked keyboard filename: {first_name}"
        );
        assert_eq!(
            hook4.renames.get(1).map(PathBuf::as_path),
            Some(path.as_path()),
        );
        assert!(
            !first_rename.exists(),
            "failed fork must remove the newly created copy"
        );
        assert_eq!(fs::read_to_string(&path).unwrap(), compiled_jp);
        assert!(!has_tmp_files(&dir));
        assert!(!has_tmp_files(&dir_kb));

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn m3_variant_ops_preserve_unknown_and_excess_entries_and_limit_counts_all_entries() {
        let (dir, path) = temp_keyboard_path("m3-unknown-variants");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();

        // 1. Add, rename, and delete next to unknown/skipped variants keep them verbatim.
        let src_file = dir_kb.join("my.unk.yaml");
        fs::write(
            &src_file,
            r#"version: 2
meta:
  id: my.unk
  name: 未知变体保留
  variantName: 主布局
rows:
  - - { label: a, value: a }
variants:
  - id: v2
    name: 已知变体
  - id: future_v3
    name: 未来变体
    rows: []
    futureMode: quantum
  - id: future_v4
    futureOnly: true
"#,
        )
        .unwrap();

        let added = add_keyboard_variant(&path, "my.unk#main", "新增", None, false).unwrap();
        assert_eq!(added.open_id, "my.unk#v3");
        let raw_after_add: Value =
            serde_yaml::from_str(&fs::read_to_string(&src_file).unwrap()).unwrap();
        let vars_add = raw_after_add["variants"].as_array().unwrap();
        assert_eq!(vars_add.len(), 4);
        assert_eq!(vars_add[1]["id"], serde_json::json!("future_v3"));
        assert_eq!(vars_add[1]["futureMode"], serde_json::json!("quantum"));
        assert_eq!(vars_add[2]["id"], serde_json::json!("future_v4"));
        assert_eq!(vars_add[2]["futureOnly"], Value::Bool(true));

        rename_keyboard_variant(&path, "my.unk#v2", "已知改名").unwrap();
        let raw_after_ren: Value =
            serde_yaml::from_str(&fs::read_to_string(&src_file).unwrap()).unwrap();
        let vars_ren = raw_after_ren["variants"].as_array().unwrap();
        assert_eq!(vars_ren.len(), 4);
        assert_eq!(vars_ren[0]["name"], serde_json::json!("已知改名"));
        assert_eq!(vars_ren[1]["futureMode"], serde_json::json!("quantum"));
        assert_eq!(vars_ren[2]["futureOnly"], Value::Bool(true));

        delete_keyboard_variant(&path, "my.unk#v3").unwrap();
        let del_last_known = delete_keyboard_variant(&path, "my.unk#v2").unwrap();
        assert_eq!(del_last_known.open_id, "my.unk");
        assert!(del_last_known.summary.variants.is_empty());
        let raw_after_del: Value =
            serde_yaml::from_str(&fs::read_to_string(&src_file).unwrap()).unwrap();
        let vars_del = raw_after_del["variants"].as_array().unwrap();
        assert_eq!(vars_del.len(), 2);
        assert_eq!(vars_del[0]["id"], serde_json::json!("future_v3"));
        assert_eq!(vars_del[0]["futureMode"], serde_json::json!("quantum"));
        assert_eq!(vars_del[1]["id"], serde_json::json!("future_v4"));
        assert_eq!(vars_del[1]["futureOnly"], Value::Bool(true));

        // 2. File with ONLY an unknown entry `v2` keeps it and allocates `v3` when adding.
        let only_unk_file = dir_kb.join("my.onlyunk.yaml");
        fs::write(
            &only_unk_file,
            r#"version: 2
meta:
  id: my.onlyunk
  name: 仅未知变体
rows:
  - - { label: a, value: a }
variants:
  - id: v2
    futureOnly: true
"#,
        )
        .unwrap();
        let add_only =
            add_keyboard_variant(&path, "my.onlyunk", "新变体", Some("主"), false).unwrap();
        assert_eq!(add_only.open_id, "my.onlyunk#v3");
        let raw_only: Value =
            serde_yaml::from_str(&fs::read_to_string(&only_unk_file).unwrap()).unwrap();
        let vars_only = raw_only["variants"].as_array().unwrap();
        assert_eq!(vars_only.len(), 2);
        assert_eq!(vars_only[0]["id"], serde_json::json!("v2"));
        assert_eq!(vars_only[0]["futureOnly"], Value::Bool(true));
        assert_eq!(vars_only[1]["id"], serde_json::json!("v3"));

        // 3. The limit of 8 counts ALL entries in the file (7 valid + 1 unknown = 8 -> cannot add 9th).
        let cap_file = dir_kb.join("my.cap.yaml");
        let mut cap_yaml = String::from(
            "version: 2\nmeta:\n  id: my.cap\n  name: 上限测试\n  variantName: 主\nrows:\n  - - { label: a, value: a }\nvariants:\n",
        );
        for i in 2..=8 {
            cap_yaml.push_str(&format!("  - id: v{i}\n    name: 变体{i}\n"));
        }
        cap_yaml.push_str("  - id: future_v9\n    futureOnly: true\n");
        fs::write(&cap_file, &cap_yaml).unwrap();
        assert!(
            add_keyboard_variant(&path, "my.cap#main", "第九个", None, false).is_err(),
            "limit of 8 must count unknown/skipped entries too"
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn s4_add_and_rename_on_active_custom_keyboard_skip_keyboard_yaml_rewrite() {
        use crate::atomic_write_faults::{with_hook, HookState};

        let (dir, path) = temp_keyboard_path("s4-no-rewrite");
        let dir_kb = keyboards_dir(&path);
        fs::create_dir_all(&dir_kb).unwrap();
        let src_file = dir_kb.join("my.s4.yaml");
        fs::write(
            &src_file,
            r#"version: 2
meta:
  id: my.s4
  name: 不重写测试
  variantName: 主
rows:
  - - { label: a, value: a }
variants:
  - id: v2
    name: 副二
"#,
        )
        .unwrap();
        apply_keyboard(&path, "my.s4#v2").unwrap();

        // Add (apply=false) on already-custom active keyboard must NOT write keyboard.yaml.
        let (add_res, add_hook) = with_hook(HookState::default(), || {
            add_keyboard_variant(&path, "my.s4#main", "副三", None, false)
        });
        assert!(!add_res.unwrap().compiled_changed);
        assert!(
            add_hook.writes.iter().all(|(p, _)| p != &path),
            "add(apply=false) on active custom keyboard must not write keyboard.yaml: {:?}",
            add_hook.writes
        );
        assert!(
            add_hook.renames.iter().all(|p| p != &path),
            "add(apply=false) on active custom keyboard must not rename keyboard.yaml"
        );

        // Rename on already-custom active keyboard must NOT write keyboard.yaml.
        let (ren_res, ren_hook) = with_hook(HookState::default(), || {
            rename_keyboard_variant(&path, "my.s4#v2", "新副二")
        });
        assert!(!ren_res.unwrap().compiled_changed);
        assert!(
            ren_hook.writes.iter().all(|(p, _)| p != &path),
            "rename on active custom keyboard must not write keyboard.yaml: {:?}",
            ren_hook.writes
        );

        // Deleting a non-active variant while another variant remains active must NOT write keyboard.yaml.
        let (del_res, del_hook) = with_hook(HookState::default(), || {
            delete_keyboard_variant(&path, "my.s4#v3")
        });
        assert!(!del_res.unwrap().compiled_changed);
        assert!(
            del_hook.writes.iter().all(|(p, _)| p != &path),
            "deleting non-active variant while others remain must not write keyboard.yaml: {:?}",
            del_hook.writes
        );

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn unique_ids_across_devices_and_cloud_keyboard_store_helpers() {
        let (dir_a, path_a) = temp_keyboard_path("cloud-id-a");
        let (dir_b, path_b) = temp_keyboard_path("cloud-id-b");
        let kb_a = duplicate_keyboard(&path_a, "keytao.keytao26", Some("我的键道")).unwrap();
        let kb_b = duplicate_keyboard(&path_b, "keytao.keytao26", Some("我的键道")).unwrap();
        assert!(kb_a.id.starts_with("my.keytao26-"));
        assert!(kb_b.id.starts_with("my.keytao26-"));
        assert_ne!(kb_a.id, kb_b.id, "two devices duplicating the same built-in must not collide");

        // Missing keyboard leaves active keyboard untouched.
        apply_keyboard(&path_b, "keytao.pinyin9").unwrap();
        assert!(!apply_synced_keyboard(&path_b, &kb_a.id).unwrap());
        assert_eq!(resolve_active_keyboard(&path_b).id, "keytao.pinyin9");

        // Cloud export -> save_cloud_keyboard preserves exact ID, variants, and canonical JSON.
        let own_a = list_own_keyboards_for_cloud(&path_a).unwrap();
        assert_eq!(own_a.len(), 1);
        assert_eq!(own_a[0].id, kb_a.id);
        save_cloud_keyboard(&path_b, &kb_a.id, &own_a[0].export_json).unwrap();
        let own_b = list_own_keyboards_for_cloud(&path_b).unwrap();
        let fetched = own_b.iter().find(|k| k.id == kb_a.id).unwrap();
        assert_eq!(fetched.export_json, own_a[0].export_json);

        // Once downloaded, apply_synced_keyboard switches cleanly.
        assert!(apply_synced_keyboard(&path_b, &format!("{}#semicolon", kb_a.id)).unwrap());
        let resolved = resolve_active_keyboard(&path_b);
        assert_eq!(resolved.id, kb_a.id);
        assert_eq!(resolved.variant.as_deref(), Some("semicolon"));

        // Conflict move copies local keyboard to a fresh unique ID and repoints active keyboard + variant.
        let move_id = allocate_cloud_move_keyboard_id(&path_b, &kb_a.id).unwrap();
        assert_ne!(move_id, kb_a.id);
        let (copy_id, copy_name) =
            copy_own_keyboard_to_id(&path_b, &kb_a.id, &move_id).unwrap();
        assert_eq!(copy_id, move_id);
        assert_eq!(copy_name, "我的键道 2");
        assert!(repoint_keyboard_references(&path_b, &kb_a.id, &move_id).unwrap());
        let after_move = resolve_active_keyboard(&path_b);
        assert_eq!(after_move.id, move_id);
        assert_eq!(after_move.variant.as_deref(), Some("semicolon"));
        assert!(is_own_keyboard_installed(&path_b, &kb_a.id));
        assert!(is_own_keyboard_installed(&path_b, &copy_id));
        assert!(is_own_keyboard_installed(&path_b, &format!("{copy_id}#semicolon")));
        assert!(!is_own_keyboard_installed(&path_b, &format!("{copy_id}#missing")));

        let _ = fs::remove_dir_all(dir_a);
        let _ = fs::remove_dir_all(dir_b);
    }

    #[test]
    fn handwriting_keyboard_layout_share_copy_resize_and_delete_pad_safely() {
        let (dir, path) = temp_keyboard_path("handwriting_lifecycle");

        // Built-in metadata and position after keytao.stroke.
        let list = list_keyboards(&path).unwrap();
        let stroke_idx = list.iter().position(|k| k.id == "keytao.stroke").unwrap();
        let hw_idx = list.iter().position(|k| k.id == "keytao.handwriting").unwrap();
        assert_eq!(hw_idx, stroke_idx + 1);
        assert_eq!(list[hw_idx].name, "手写");
        assert!(list[hw_idx].recommended_schemas.is_empty());

        // Apply and verify writing area key + inherited English/numbers/symbols.
        apply_keyboard(&path, "keytao.handwriting").unwrap();
        let active = resolve_active_keyboard(&path);
        assert_eq!(active.id, "keytao.handwriting");
        assert_eq!(active.layout.rows.len(), 4);
        let pad = &active.layout.rows[0][0];
        assert_eq!(pad.row_span, Some(3));
        assert_eq!(pad.weight, Some(5.5));
        assert_eq!(
            pad.action.as_deref().map(|a| a.command_type.as_str()),
            Some("handwriting")
        );
        // Bottom row matches approved handwriting-kb-1.html: 123 ， 空格 。 ↵
        // (iPhone prepends globe automatically; English toggle is in the default toolbar).
        let bottom_row = &active.layout.rows[3];
        let bottom_labels: Vec<&str> = bottom_row.iter().map(|k| k.label.as_str()).collect();
        assert_eq!(bottom_labels, vec!["123", "，", "空格", "。", "↵"]);
        assert!(
            bottom_row.iter().any(|k| {
                k.long_press.as_deref().map(|a| a.command_type.as_str())
                    == Some("nextInputMethod")
            }),
            "handwriting bottom row must keep nextInputMethod long-press"
        );
        assert!(!active.layout.ascii_rows.is_empty());
        assert!(!active.layout.number_rows.is_empty());
        assert!(!active.layout.symbol_rows.is_empty());

        // Share / export / import round-trip preserves the handwriting action.
        let exported = export_keyboard(&path, "keytao.handwriting").unwrap();
        let preview = preview_keyboard_import(&path, &exported.share_string).unwrap();
        assert_eq!(preview.name, "手写");
        let imported = import_keyboard(&path, &exported.share_string, false).unwrap();
        let imp_doc = get_keyboard_document(&path, &imported.id).unwrap();
        let imp_json: Value = serde_json::from_str(&imp_doc.layout_json).unwrap();
        assert_eq!(imp_json["rows"][0][0]["action"]["type"], "handwriting");

        // Duplicate, resize writing area weight, and save.
        let copy = duplicate_keyboard(&path, "keytao.handwriting", Some("我的手写")).unwrap();
        let copy_doc = get_keyboard_document(&path, &copy.id).unwrap();
        let mut edited: Value = serde_json::from_str(&copy_doc.layout_json).unwrap();
        edited["rows"][0][0]["weight"] = serde_json::json!(4.2);
        save_keyboard_document(&path, &copy.id, &edited.to_string(), false).unwrap();
        let resized = get_keyboard_document(&path, &copy.id).unwrap();
        let resized_json: Value = serde_json::from_str(&resized.layout_json).unwrap();
        assert_eq!(resized_json["rows"][0][0]["weight"], 4.2);

        // Deleting the writing area key is allowed and resolves cleanly without crashing.
        let mut no_pad = resized_json.clone();
        no_pad["rows"][0].as_array_mut().unwrap().remove(0);
        save_keyboard_document(&path, &copy.id, &no_pad.to_string(), true).unwrap();
        let resolved_no_pad = resolve_active_keyboard(&path);
        assert_eq!(resolved_no_pad.id, copy.id);
        assert!(resolved_no_pad.problem.is_none());

        let _ = fs::remove_dir_all(dir);
    }
}
