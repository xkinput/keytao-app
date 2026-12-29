//! Keyboard profile library, compilation to `keyboard.yaml`, schema recommendation,
//! and portable share / import / export.
//!
//! All paths are explicit: pass the active `keyboard.yaml` path; user sources live
//! in sibling `keyboards/<id>.yaml`.

use crate::{
    mobile_layout::{
        mobile_layout_json, mobile_layout_preview_json, resolve_mobile_layout_from_yaml,
        MobileLayout, DEFAULT_KEYBOARD_ID, KEYBOARD_SOURCE_VERSION,
    },
    share::THEME_SHARE_FILE_THRESHOLD,
};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine};
use flate2::{write::ZlibEncoder, Compression, Decompress, FlushDecompress, Status};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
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
const MAX_KEYBOARD_JSON_DEPTH: usize = 32;
const RETIRED_CALM_KEYBOARD_ID: &str = "keytao.calm26";

const BUILT_IN_KEYBOARDS: &[(&str, &str)] = &[
    ("keytao.qwerty26", include_str!("../keyboards/qwerty26.yaml")),
    ("keytao.pinyin9", include_str!("../keyboards/pinyin9.yaml")),
    ("keytao.keytao30", include_str!("../keyboards/keytao30.yaml")),
    ("keytao.keytao26", include_str!("../keyboards/keytao26.yaml")),
    ("keytao.keydo30", include_str!("../keyboards/keydo30.yaml")),
    ("keytao.lssp_3x5", include_str!("../keyboards/lssp_3x5.yaml")),
    ("keytao.lssp_4x4", include_str!("../keyboards/lssp_4x4.yaml")),
];

static STORE_LOCK: Mutex<()> = Mutex::new(());

fn lock_store() -> MutexGuard<'static, ()> {
    STORE_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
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

struct StoredKeyboard {
    id: String,
    built_in: bool,
    raw_yaml: String,
    layout: MobileLayout,
}

fn keyboards_dir(keyboard_path: &Path) -> PathBuf {
    keyboard_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("keyboards")
}

fn is_built_in_id(id: &str) -> bool {
    id == RETIRED_CALM_KEYBOARD_ID
        || BUILT_IN_KEYBOARDS.iter().any(|(built_in, _)| *built_in == id)
}

fn validate_keyboard_id(id: &str) -> Result<String, String> {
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
    Ok(trimmed.to_string())
}

pub fn canonical_keyboard_json(value: &Value) -> Result<String, String> {
    fn write(value: &Value, out: &mut String, depth: usize) -> Result<(), String> {
        if depth > MAX_KEYBOARD_JSON_DEPTH {
            return Err("键盘配置嵌套层数超过限制".into());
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

/// The id the IME renders, from the same resolver. An unreadable keyboard.yaml
/// yields "", which matches no keyboard instead of claiming the default is active.
fn active_keyboard_id(keyboard_path: &Path) -> String {
    crate::mobile_layout::resolve_mobile_layout_from_paths(None, Some(keyboard_path))
        .map(|layout| layout.id)
        .unwrap_or_default()
}

fn load_all_keyboards(keyboard_path: &Path) -> Vec<StoredKeyboard> {
    let mut items = Vec::new();
    for (id, yaml) in BUILT_IN_KEYBOARDS {
        let mut layout = resolve_mobile_layout_from_yaml(yaml);
        layout.id = (*id).to_string();
        items.push(StoredKeyboard {
            id: (*id).to_string(),
            built_in: true,
            raw_yaml: (*yaml).to_string(),
            layout,
        });
    }
    let dir = keyboards_dir(keyboard_path);
    if let Ok(entries) = fs::read_dir(&dir) {
        let mut files: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.is_file()
                    && matches!(
                        p.extension().and_then(|e| e.to_str()),
                        Some("yaml" | "yml" | "json")
                    )
            })
            .collect();
        files.sort();
        for path in files {
            let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else {
                continue;
            };
            if is_built_in_id(stem) {
                continue;
            }
            let Ok(raw) = fs::read_to_string(&path) else {
                continue;
            };
            let mut layout = resolve_mobile_layout_from_yaml(&raw);
            if layout.rows.is_empty() {
                continue;
            }
            if layout.id == DEFAULT_KEYBOARD_ID || layout.id.is_empty() {
                layout.id = stem.to_string();
            }
            items.push(StoredKeyboard {
                id: layout.id.clone(),
                built_in: false,
                raw_yaml: raw,
                layout,
            });
        }
    }
    items
}

fn to_summary(item: &StoredKeyboard, current_id: &str) -> Result<KeyboardSummary, String> {
    let preview_layout_json =
        mobile_layout_preview_json(&item.layout).map_err(|e| format!("序列化预览布局失败: {e}"))?;
    Ok(KeyboardSummary {
        id: item.id.clone(),
        name: item.layout.name.clone(),
        description: item.layout.description.clone(),
        built_in: item.built_in,
        current: item.id == current_id,
        has_mnemonics: item.layout.has_mnemonics,
        recommended_schemas: item.layout.recommended_schemas.clone(),
        preview_layout_json,
        variants: Vec::new(),
    })
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("创建目录失败: {e}"))?;
    }
    let tmp = path.with_extension("tmp");
    {
        let mut file = fs::File::create(&tmp).map_err(|e| format!("写入临时文件失败: {e}"))?;
        file.write_all(bytes)
            .map_err(|e| format!("写入文件失败: {e}"))?;
        file.sync_all().ok();
    }
    fs::rename(&tmp, path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("替换文件失败: {e}")
    })
}

fn keyboard_source_hash(value: &Value) -> Result<String, String> {
    let canonical = canonical_keyboard_json(value)?;
    let hash = format!("{:x}", Sha256::digest(canonical.as_bytes()));
    Ok(hash[..16].to_owned())
}

pub(crate) fn default_builtin_yaml() -> &'static str {
    BUILT_IN_KEYBOARDS
        .iter()
        .find(|(key, _)| *key == DEFAULT_KEYBOARD_ID)
        .expect("default built-in keyboard must exist")
        .1
}

pub(crate) fn current_compiled_builtin(source: &str) -> Option<&'static str> {
    if !source.contains("keyboardHash") {
        return None;
    }
    let mut value: Value = serde_yaml::from_str(source).ok()?;
    let object = value.as_object_mut()?;
    let id = object.remove("keyboardId")?;
    let stored_hash = object.remove("keyboardHash")?;
    let id = id.as_str()?;
    if value.pointer("/meta/id")?.as_str()? != id
        || stored_hash.as_str()? != keyboard_source_hash(&value).ok()?
    {
        return None;
    }
    let id = if id == RETIRED_CALM_KEYBOARD_ID {
        DEFAULT_KEYBOARD_ID
    } else {
        id
    };
    let (_, yaml) = BUILT_IN_KEYBOARDS.iter().find(|(key, _)| *key == id)?;
    Some(*yaml)
}

/// Compile a keyboard source document into `<userRoot>/keyboard.yaml` with
/// `keyboardId` and `keyboardHash` metadata preserved.
fn compile_keyboard_yaml(id: &str, raw_yaml: &str) -> Result<String, String> {
    let mut value: Value =
        serde_yaml::from_str(raw_yaml).map_err(|e| format!("解析键盘源失败: {e}"))?;
    let hash = keyboard_source_hash(&value)?;
    let object = value
        .as_object_mut()
        .ok_or("键盘配置根节点必须是对象")?;
    object.insert("keyboardId".into(), Value::String(id.to_string()));
    object.insert("keyboardHash".into(), Value::String(hash));
    if !object.contains_key("version") {
        object.insert(
            "version".into(),
            Value::Number(KEYBOARD_SOURCE_VERSION.into()),
        );
    }
    serde_yaml::to_string(&value).map_err(|e| format!("序列化 keyboard.yaml 失败: {e}"))
}

pub fn list_keyboards(keyboard_path: &Path) -> Result<Vec<KeyboardSummary>, String> {
    let _guard = lock_store();
    let current_id = active_keyboard_id(keyboard_path);
    let items = load_all_keyboards(keyboard_path);
    items
        .iter()
        .map(|item| to_summary(item, &current_id))
        .collect()
}

pub fn apply_keyboard(keyboard_path: &Path, id: &str) -> Result<KeyboardSummary, String> {
    let _guard = lock_store();
    let items = load_all_keyboards(keyboard_path);
    let target = items
        .iter()
        .find(|item| item.id == id)
        .ok_or_else(|| format!("未找到键盘方案：{id}"))?;
    let compiled = compile_keyboard_yaml(&target.id, &target.raw_yaml)?;
    write_atomic(keyboard_path, compiled.as_bytes())?;
    to_summary(target, &target.id)
}

pub fn delete_keyboard(keyboard_path: &Path, id: &str) -> Result<(), String> {
    let _guard = lock_store();
    if is_built_in_id(id) {
        return Err("内置键盘方案不可删除".into());
    }
    let id = validate_keyboard_id(id)?;
    let dir = keyboards_dir(keyboard_path);
    let mut removed = false;
    for ext in ["yaml", "yml", "json"] {
        let candidate = dir.join(format!("{id}.{ext}"));
        if candidate.is_file() {
            fs::remove_file(&candidate).map_err(|e| format!("删除键盘配置失败: {e}"))?;
            removed = true;
        }
    }
    if !removed {
        return Err(format!("未找到自定义键盘：{id}"));
    }
    if active_keyboard_id(keyboard_path) == id {
        let items = load_all_keyboards(keyboard_path);
        if let Some(default_kb) = items.iter().find(|item| item.id == DEFAULT_KEYBOARD_ID) {
            let compiled = compile_keyboard_yaml(&default_kb.id, &default_kb.raw_yaml)?;
            write_atomic(keyboard_path, compiled.as_bytes())?;
        }
    }
    Ok(())
}

pub fn recommended_keyboard_for_schema(
    keyboard_path: &Path,
    schema_id: &str,
) -> Result<Option<KeyboardSummary>, String> {
    let _guard = lock_store();
    let normalized = schema_id.trim().to_ascii_lowercase();
    if normalized.is_empty() {
        return Ok(None);
    }
    let current_id = active_keyboard_id(keyboard_path);
    let items = load_all_keyboards(keyboard_path);
    // Prefer explicit exact match (user custom keyboards first, then built-ins).
    if let Some(found) = items
        .iter()
        .filter(|item| !item.built_in)
        .chain(items.iter().filter(|item| item.built_in))
        .find(|item| {
            item.layout
                .recommended_schemas
                .iter()
                .any(|s| s.eq_ignore_ascii_case(&normalized))
        })
    {
        return Ok(Some(to_summary(found, &current_id)?));
    }
    // Heuristic fallback: pinyin / shuangpin / wubi / generic schemas -> standard 26-key.
    if normalized.contains("pinyin")
        || normalized.contains("shuangpin")
        || normalized.contains("wanxiang")
        || normalized.contains("rime_ice")
        || normalized.contains("rime_mint")
        || normalized.contains("rime_frost")
    {
        if let Some(default_kb) = items.iter().find(|item| item.id == DEFAULT_KEYBOARD_ID) {
            return Ok(Some(to_summary(default_kb, &current_id)?));
        }
    }
    Ok(None)
}

fn portable_keyboard_value(raw_yaml: &str) -> Result<Value, String> {
    let mut value: Value =
        serde_yaml::from_str(raw_yaml).map_err(|e| format!("解析键盘配置失败: {e}"))?;
    let object = value
        .as_object_mut()
        .ok_or("键盘配置根节点必须是对象")?;
    object.remove("keyboardId");
    object.remove("keyboardHash");
    object.insert(
        "version".into(),
        Value::Number(KEYBOARD_SOURCE_VERSION.into()),
    );
    Ok(value)
}

pub fn export_keyboard(keyboard_path: &Path, id: &str) -> Result<KeyboardExport, String> {
    let _guard = lock_store();
    let items = load_all_keyboards(keyboard_path);
    let target = items
        .iter()
        .find(|item| item.id == id)
        .ok_or_else(|| format!("未找到键盘方案：{id}"))?;
    let portable = portable_keyboard_value(&target.raw_yaml)?;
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
        id: target.id.clone(),
        file_name: format!("{}.keytao-keyboard.json", target.id),
        json,
        share_string,
        use_file,
    })
}

fn pasted_whitespace(ch: char) -> bool {
    ch.is_whitespace() || matches!(ch, '\u{200b}'..='\u{200d}' | '\u{feff}')
}

fn decode_keyboard_source(text: &str) -> Result<(Value, MobileLayout, Vec<String>), String> {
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
    let mut warnings = Vec::new();
    let (version, raw_id_opt) = {
        let object = value
            .as_object_mut()
            .ok_or("键盘配置根节点必须是 JSON 对象")?;
        object.remove("keyboardId");
        object.remove("keyboardHash");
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
    let layout = resolve_mobile_layout_from_yaml(&yaml_text);
    if layout.rows.is_empty() {
        return Err("键盘配置缺少有效的按键行（rows）".into());
    }
    let raw_id = raw_id_opt.as_deref().unwrap_or(&layout.id);
    if validate_keyboard_id(raw_id).is_err() {
        warnings.push("原键盘 ID 不规范，导入时将自动生成新 ID".into());
    }
    Ok((value, layout, warnings))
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

    fn clean_container(obj: &mut serde_json::Map<String, Value>) {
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
    }
}

fn suggest_non_conflicting_id(base_id: &str, existing: &BTreeSet<String>) -> String {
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
    if !existing.contains(&candidate) {
        return candidate;
    }
    for index in 2..1000 {
        let next = build(&format!("-{index}"));
        if !existing.contains(&next) {
            return next;
        }
    }
    build("-copy")
}

pub fn preview_keyboard_import(
    keyboard_path: &Path,
    text: &str,
) -> Result<KeyboardImportPreview, String> {
    let _guard = lock_store();
    let (_value, layout, warnings) = decode_keyboard_source(text)?;
    let existing: BTreeSet<String> = load_all_keyboards(keyboard_path)
        .into_iter()
        .map(|k| k.id)
        .collect();
    let valid_id = validate_keyboard_id(&layout.id).ok();
    let id = valid_id.clone().unwrap_or_else(|| "my.imported".into());
    let built_in_conflict = is_built_in_id(&id);
    let conflict = built_in_conflict || existing.contains(&id) || valid_id.is_none();
    let suggested_id = if conflict {
        suggest_non_conflicting_id(&id, &existing)
    } else {
        id.clone()
    };
    let suggested_name = if conflict {
        format!("{}（副本）", layout.name)
    } else {
        layout.name.clone()
    };
    let preview_layout_json =
        mobile_layout_preview_json(&layout).map_err(|e| format!("序列化预览失败: {e}"))?;
    Ok(KeyboardImportPreview {
        id,
        name: layout.name,
        suggested_id,
        suggested_name,
        conflict,
        built_in_conflict,
        has_mnemonics: layout.has_mnemonics,
        warnings,
        preview_layout_json,
    })
}

pub fn import_keyboard(
    keyboard_path: &Path,
    text: &str,
    overwrite: bool,
) -> Result<KeyboardImportResult, String> {
    let _guard = lock_store();
    let (mut value, layout, warnings) = decode_keyboard_source(text)?;
    let existing: BTreeSet<String> = load_all_keyboards(keyboard_path)
        .into_iter()
        .map(|k| k.id)
        .collect();
    let valid_id = validate_keyboard_id(&layout.id).ok();
    let source_id = valid_id.clone().unwrap_or_else(|| "my.imported".into());
    let built_in_conflict = is_built_in_id(&source_id);
    let exists = existing.contains(&source_id);

    let (final_id, final_name, disposition) = if !exists && !built_in_conflict && valid_id.is_some()
    {
        (source_id, layout.name.clone(), "imported".to_string())
    } else if overwrite && !built_in_conflict && valid_id.is_some() {
        (source_id, layout.name.clone(), "overwritten".to_string())
    } else {
        let next_id = suggest_non_conflicting_id(&source_id, &existing);
        let next_name = format!("{}（副本）", layout.name);
        (next_id, next_name, "copied".to_string())
    };

    let object = value
        .as_object_mut()
        .ok_or("键盘配置根节点必须是对象")?;
    object.insert(
        "version".into(),
        Value::Number(KEYBOARD_SOURCE_VERSION.into()),
    );
    let meta = object
        .entry("meta")
        .or_insert_with(|| Value::Object(serde_json::Map::new()));
    if let Some(meta_obj) = meta.as_object_mut() {
        meta_obj.insert("id".into(), Value::String(final_id.clone()));
        meta_obj.insert("name".into(), Value::String(final_name.clone()));
    }
    let yaml = serde_yaml::to_string(&value).map_err(|e| format!("序列化键盘源失败: {e}"))?;
    let target_file = keyboards_dir(keyboard_path).join(format!("{final_id}.yaml"));
    write_atomic(&target_file, yaml.as_bytes())?;

    if disposition == "overwritten" && active_keyboard_id(keyboard_path) == final_id {
        let compiled = compile_keyboard_yaml(&final_id, &yaml)?;
        write_atomic(keyboard_path, compiled.as_bytes())?;
    }

    Ok(KeyboardImportResult {
        id: final_id,
        name: final_name,
        disposition,
        warnings,
    })
}

fn layout_to_source_yaml(layout: &MobileLayout) -> Result<String, String> {
    let mut value = serde_json::to_value(layout).map_err(|e| format!("序列化键盘配置失败: {e}"))?;
    let object = value
        .as_object_mut()
        .ok_or("键盘配置根节点必须是 JSON 对象")?;
    object.remove("id");
    object.remove("name");
    object.remove("author");
    object.remove("description");
    object.remove("recommendedSchemas");
    let ascii_rows = object.remove("asciiRows");
    object.remove("hasMnemonics");
    object.remove("clipboardRowHeight");
    object.remove("clipboardDeleteHitWidth");
    object.insert(
        "version".into(),
        Value::Number(KEYBOARD_SOURCE_VERSION.into()),
    );
    object.insert("inheritsDefaultLayers".into(), Value::Bool(false));

    let mut meta = serde_json::Map::new();
    meta.insert("id".into(), Value::String(layout.id.clone()));
    meta.insert("name".into(), Value::String(layout.name.clone()));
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

    // English rows are written only when they resolve differently from what this
    // file inherits without them, so an untouched English layer keeps following DK.
    if let Some(ascii_rows) = ascii_rows {
        let resolved_ascii_rows = |value: &Value| -> Result<Value, String> {
            let yaml =
                serde_yaml::to_string(value).map_err(|e| format!("序列化键盘 YAML 失败: {e}"))?;
            serde_json::to_value(resolve_mobile_layout_from_yaml(&yaml).ascii_rows)
                .map_err(|e| format!("序列化键盘配置失败: {e}"))
        };
        let mut with_ascii_rows = value.clone();
        with_ascii_rows["asciiRows"] = ascii_rows;
        if resolved_ascii_rows(&with_ascii_rows)? != resolved_ascii_rows(&value)? {
            value = with_ascii_rows;
        }
    }

    let canonical = canonical_keyboard_json(&value)?;
    if canonical.len() > MAX_KEYBOARD_SOURCE_BYTES {
        return Err("键盘配置超过 256 KiB 上限".into());
    }
    serde_yaml::to_string(&value).map_err(|e| format!("序列化键盘 YAML 失败: {e}"))
}

pub fn get_keyboard_document(
    keyboard_path: &Path,
    id: &str,
) -> Result<KeyboardDocument, String> {
    let _guard = lock_store();
    let current_id = active_keyboard_id(keyboard_path);
    let items = load_all_keyboards(keyboard_path);
    let target = items
        .iter()
        .find(|item| item.id == id)
        .ok_or_else(|| format!("未找到键盘方案：{id}"))?;
    let layout_json =
        mobile_layout_json(&target.layout).map_err(|e| format!("序列化键盘文档失败: {e}"))?;
    Ok(KeyboardDocument {
        id: target.id.clone(),
        name: target.layout.name.clone(),
        description: target.layout.description.clone(),
        built_in: target.built_in,
        current: target.id == current_id,
        has_mnemonics: target.layout.has_mnemonics,
        recommended_schemas: target.layout.recommended_schemas.clone(),
        layout_json,
    })
}

pub fn save_keyboard_document(
    keyboard_path: &Path,
    id: &str,
    layout_json: &str,
    apply: bool,
) -> Result<KeyboardSummary, String> {
    let _guard = lock_store();
    if layout_json.len() > MAX_KEYBOARD_SHARE_TEXT_BYTES {
        return Err("键盘配置超过大小上限".into());
    }
    let mut layout: MobileLayout =
        serde_json::from_str(layout_json).map_err(|e| format!("解析键盘配置失败: {e}"))?;
    if layout.rows.is_empty() || layout.rows.iter().all(Vec::is_empty) {
        return Err("键盘至少需要包含一行有效按键".into());
    }
    let trimmed_name = layout.name.trim().to_string();
    if trimmed_name.is_empty() {
        return Err("键盘名称不能为空".into());
    }
    layout.name = trimmed_name;

    let items = load_all_keyboards(keyboard_path);
    let existing: BTreeSet<String> = items.iter().map(|k| k.id.clone()).collect();
    let source = items.iter().find(|k| k.id == id);

    let (final_id, forked) = if is_built_in_id(id) || validate_keyboard_id(id).is_err() {
        (suggest_non_conflicting_id(id, &existing), true)
    } else {
        (validate_keyboard_id(id)?, false)
    };
    if forked {
        if let Some(built_in_source) = source {
            if layout.name == built_in_source.layout.name {
                layout.name = format!("{}（自定义）", layout.name);
            }
        }
    }
    layout.id = final_id.clone();
    crate::mobile_layout::sanitize_layout_key_gaps(&mut layout);

    let yaml = layout_to_source_yaml(&layout)?;
    let mut resolved = resolve_mobile_layout_from_yaml(&yaml);
    resolved.id = final_id.clone();
    if resolved.rows.is_empty() {
        return Err("键盘配置缺少有效的按键行（rows）".into());
    }

    let target_file = keyboards_dir(keyboard_path).join(format!("{final_id}.yaml"));
    write_atomic(&target_file, yaml.as_bytes())?;

    let active_id = active_keyboard_id(keyboard_path);
    let should_apply = apply || active_id == final_id;
    if should_apply {
        let compiled = compile_keyboard_yaml(&final_id, &yaml)?;
        write_atomic(keyboard_path, compiled.as_bytes())?;
    }

    let stored = StoredKeyboard {
        id: final_id.clone(),
        built_in: false,
        raw_yaml: yaml,
        layout: resolved,
    };
    let current_id = if should_apply { final_id } else { active_id };
    to_summary(&stored, &current_id)
}

pub fn duplicate_keyboard(
    keyboard_path: &Path,
    id: &str,
    new_name: Option<&str>,
) -> Result<KeyboardSummary, String> {
    let _guard = lock_store();
    let current_id = active_keyboard_id(keyboard_path);
    let items = load_all_keyboards(keyboard_path);
    let source = items
        .iter()
        .find(|item| item.id == id)
        .ok_or_else(|| format!("未找到键盘方案：{id}"))?;
    let existing: BTreeSet<String> = items.iter().map(|k| k.id.clone()).collect();
    let final_id = suggest_non_conflicting_id(&source.id, &existing);
    let final_name = new_name
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| format!("{}（副本）", source.layout.name));

    let mut value = portable_keyboard_value(&source.raw_yaml)?;
    let object = value
        .as_object_mut()
        .ok_or("键盘配置根节点必须是对象")?;
    let meta = object
        .entry("meta")
        .or_insert_with(|| Value::Object(serde_json::Map::new()));
    if let Some(meta_obj) = meta.as_object_mut() {
        meta_obj.insert("id".into(), Value::String(final_id.clone()));
        meta_obj.insert("name".into(), Value::String(final_name));
    }
    let yaml = serde_yaml::to_string(&value).map_err(|e| format!("序列化键盘源失败: {e}"))?;
    let target_file = keyboards_dir(keyboard_path).join(format!("{final_id}.yaml"));
    write_atomic(&target_file, yaml.as_bytes())?;

    let mut resolved = resolve_mobile_layout_from_yaml(&yaml);
    resolved.id = final_id.clone();
    let stored = StoredKeyboard {
        id: final_id,
        built_in: false,
        raw_yaml: yaml,
        layout: resolved,
    };
    to_summary(&stored, &current_id)
}

pub fn rename_keyboard(
    keyboard_path: &Path,
    id: &str,
    new_name: &str,
) -> Result<KeyboardSummary, String> {
    let _guard = lock_store();
    if is_built_in_id(id) {
        return Err("内置键盘方案不可重命名".into());
    }
    let id = validate_keyboard_id(id)?;
    let trimmed = new_name.trim();
    if trimmed.is_empty() {
        return Err("键盘名称不能为空".into());
    }
    let items = load_all_keyboards(keyboard_path);
    let source = items
        .iter()
        .find(|item| item.id == id && !item.built_in)
        .ok_or_else(|| format!("未找到自定义键盘：{id}"))?;

    let mut value = portable_keyboard_value(&source.raw_yaml)?;
    let object = value
        .as_object_mut()
        .ok_or("键盘配置根节点必须是对象")?;
    let meta = object
        .entry("meta")
        .or_insert_with(|| Value::Object(serde_json::Map::new()));
    if let Some(meta_obj) = meta.as_object_mut() {
        meta_obj.insert("id".into(), Value::String(id.clone()));
        meta_obj.insert("name".into(), Value::String(trimmed.to_string()));
    }
    let yaml = serde_yaml::to_string(&value).map_err(|e| format!("序列化键盘源失败: {e}"))?;
    let target_file = keyboards_dir(keyboard_path).join(format!("{id}.yaml"));
    write_atomic(&target_file, yaml.as_bytes())?;

    let current_id = active_keyboard_id(keyboard_path);
    if current_id == id {
        let compiled = compile_keyboard_yaml(&id, &yaml)?;
        write_atomic(keyboard_path, compiled.as_bytes())?;
    }

    let mut resolved = resolve_mobile_layout_from_yaml(&yaml);
    resolved.id = id.clone();
    let stored = StoredKeyboard {
        id,
        built_in: false,
        raw_yaml: yaml,
        layout: resolved,
    };
    to_summary(&stored, &current_id)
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

    /// Every layout JSON the IME, library and editor read for shipped keyboards,
    /// one `name\tjson` line each, generated from base b965ed99.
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
            fs::write(&path, compile_keyboard_yaml(id, yaml).unwrap()).unwrap();
            let layout = resolve_mobile_layout_from_yaml(yaml);
            out += &format!(
                "{id} yaml\t{}\n{id} ime\t{}\n{id} preview\t{}\n",
                json(&layout),
                json(&resolve_mobile_layout_from_paths(None, Some(&path)).unwrap()),
                mobile_layout_preview_json(&layout).unwrap(),
            );
        }
        fs::remove_dir_all(dir).unwrap();
        out
    }

    #[test]
    fn built_in_layout_json_is_byte_identical_to_base_golden() {
        let golden = include_str!("../tests/fixtures/keyboard-layouts-golden.txt");
        let actual = layout_golden();
        for (actual, expected) in actual.lines().zip(golden.lines()) {
            let name = expected.split('\t').next().unwrap();
            assert!(actual == expected, "{name} layout JSON differs from base");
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

        fn find_key<'a>(rows: &'a [Vec<MobileKey>], value: &str) -> &'a MobileKey {
            rows.iter()
                .flatten()
                .find(|k| k.value.as_deref() == Some(value) && k.label == value)
                .unwrap_or_else(|| panic!("missing key {value}"))
        }

        let strip_acxv = |rows: &[Vec<MobileKey>]| -> Vec<Vec<Value>> {
            rows.iter()
                .map(|row| {
                    row.iter()
                        .filter(|k| !matches!(k.label.as_str(), "a" | "c" | "x" | "v"))
                        .map(|k| serde_json::to_value(k).unwrap())
                        .collect()
                })
                .collect()
        };

        // Table over every bundled layout: (id, zh_has_acxv_edit, en_has_acxv_edit, zh_swipe_is_symbol)
        let cases: &[(&str, bool, bool, bool)] = &[
            ("keytao.qwerty26", true, true, true),
            ("keytao.keytao26", true, true, true),
            ("keytao.keytao30", true, true, false),
            ("keytao.keydo30", false, false, false),
            ("keytao.pinyin9", false, false, false),
            ("keytao.lssp_3x5", false, false, false),
            ("keytao.lssp_4x4", false, false, false),
        ];
        assert_eq!(
            cases.len(),
            BUILT_IN_KEYBOARDS.len(),
            "table must cover every bundled keyboard"
        );

        let check_acxv_edit = |id: &str, mode: &str, rows: &[Vec<MobileKey>], swipe_is_symbol: bool| {
            for &(letter, hint, verb, symbol) in expected_edit_specs {
                let key = find_key(rows, letter);
                assert_eq!(key.hint.as_deref(), Some(hint), "{id} {mode} {letter} hint");
                assert_eq!(
                    key.long_press.as_ref(),
                    Some(&edit_cmd(verb)),
                    "{id} {mode} {letter} longPress"
                );
                let expected_swipe = if swipe_is_symbol {
                    input_cmd(symbol)
                } else {
                    edit_cmd(verb)
                };
                assert_eq!(
                    key.swipe_up.as_ref(),
                    Some(&expected_swipe),
                    "{id} {mode} {letter} swipeUp"
                );
            }
            if swipe_is_symbol {
                let a = find_key(rows, "a");
                assert_eq!(a.ascii_alternates.len(), 8, "{id} {mode} a asciiAlternates len");
                assert_eq!(a.ascii_alternates[0].label, "全选");
                assert_eq!(a.ascii_alternates[0].action.as_ref(), Some(&edit_cmd("selectAll")));
                assert_eq!(
                    a.ascii_alternates[1..]
                        .iter()
                        .map(|alt| (alt.label.as_str(), alt.value.as_deref()))
                        .collect::<Vec<_>>(),
                    vec![
                        ("@", Some("@")),
                        ("á", Some("á")),
                        ("à", Some("à")),
                        ("â", Some("â")),
                        ("ä", Some("ä")),
                        ("ã", Some("ã")),
                        ("å", Some("å")),
                    ],
                    "{id} {mode} a asciiAlternates tail"
                );

                let c = find_key(rows, "c");
                assert_eq!(c.ascii_alternates.len(), 3, "{id} {mode} c asciiAlternates len");
                assert_eq!(c.ascii_alternates[0].label, "复制");
                assert_eq!(c.ascii_alternates[0].action.as_ref(), Some(&edit_cmd("copy")));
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

        for &(id, zh_edit, en_edit, zh_swipe_is_symbol) in cases {
            let yaml = BUILT_IN_KEYBOARDS
                .iter()
                .find(|(bid, _)| *bid == id)
                .unwrap_or_else(|| panic!("missing builtin {id}"))
                .1;
            fs::write(&path, compile_keyboard_yaml(id, yaml).unwrap()).unwrap();
            let from_yaml = resolve_mobile_layout_from_yaml(yaml);
            let from_ime = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
            assert_eq!(
                serde_json::to_value(&from_yaml).unwrap(),
                serde_json::to_value(&from_ime).unwrap(),
                "{id}: yaml and IME resolved layouts must match"
            );

            if zh_edit {
                check_acxv_edit(id, "zh", &from_yaml.rows, zh_swipe_is_symbol);
            }
            if en_edit {
                check_acxv_edit(id, "en", &from_yaml.ascii_rows, true);
                assert_eq!(
                    strip_acxv(&from_yaml.ascii_rows),
                    strip_acxv(&shared_default.rows),
                    "{id}: non-a/c/x/v keys in asciiRows must match shared default"
                );
                if id == "keytao.qwerty26" {
                    assert_eq!(
                        strip_acxv(&from_yaml.rows),
                        strip_acxv(&shared_default.rows),
                        "{id}: non-a/c/x/v keys in rows must match shared default"
                    );
                }
            } else {
                // Other layouts keep the shared default English rows unchanged (no edit longPress on a/c/x/v).
                assert_eq!(
                    serde_json::to_value(&from_yaml.ascii_rows).unwrap(),
                    shared_rows_json,
                    "{id}: asciiRows must remain unchanged"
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

        let qwerty26 = resolve_mobile_layout_from_yaml(
            BUILT_IN_KEYBOARDS
                .iter()
                .find(|(id, _)| *id == DEFAULT_KEYBOARD_ID)
                .unwrap()
                .1,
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
                    ("a", "selectAll"),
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
                        key.long_press.as_ref(),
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

        // A Chinese-only edit on a keyboard inheriting default English rows, including the
        // ⇧/⌫ icons sanitize copies into the English rows, does not materialize asciiRows.
        let mut layout = document("keytao.keydo30");
        layout["rows"][0][0]["label"] = "Q!".into();
        layout["rows"][2][0]["icon"] = "filled".into();
        layout["rows"][2][8]["icon"] = "label".into();
        layout["rows"][2][8]["label"] = "删".into();
        let saved =
            save_keyboard_document(&path, "keytao.keydo30", &layout.to_string(), false).unwrap();
        assert!(
            !source(&saved.id).contains("asciiRows"),
            "unmodified asciiRows was written"
        );

        // A Chinese-only edit on keytao30 preserves its custom English edit-action rows.
        let mut k30 = document("keytao.keytao30");
        k30["rows"][0][0]["label"] = "Q!".into();
        let saved_k30 =
            save_keyboard_document(&path, "keytao.keytao30", &k30.to_string(), false).unwrap();
        assert!(
            source(&saved_k30.id).contains("asciiRows"),
            "custom asciiRows on keytao30 was dropped"
        );
        assert_eq!(document(&saved_k30.id)["asciiRows"], k30["asciiRows"]);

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
    fn unreadable_keyboard_yaml_is_an_error_not_the_default_layout() {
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
        assert!(resolve(None, Some(&path)).is_err());
        assert!(!list_keyboards(&path).unwrap().iter().any(|k| k.current));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn compiled_builtin_refresh_preserves_manual_edits_and_custom_keyboards() {
        let builtin = include_str!("../keyboards/keytao30.yaml");
        let previous = builtin.replace("键道6 分号键盘", "Previous");
        let compiled = compile_keyboard_yaml("keytao.keytao30", &previous).unwrap();
        assert_eq!(current_compiled_builtin(&compiled), Some(builtin));
        assert_eq!(
            current_compiled_builtin(&compiled.replace("Previous", "Edited")),
            None
        );
        let custom = compile_keyboard_yaml("custom.mine", &previous).unwrap();
        assert_eq!(current_compiled_builtin(&custom), None);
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
                "keytao.pinyin9",
                "keytao.keytao30",
                "keytao.keytao26",
                "keytao.keydo30",
                "keytao.lssp_3x5",
                "keytao.lssp_4x4",
            ]
        );
        let by_id = |id: &str| list.iter().find(|k| k.id == id).unwrap();
        for keyboard in &list {
            let preview: Value = serde_json::from_str(&keyboard.preview_layout_json).unwrap();
            let expected_height = if keyboard.id.starts_with("keytao.lssp_") {
                300.0
            } else {
                238.0
            };
            assert_eq!(preview["height"].as_f64(), Some(expected_height));
            assert_eq!(preview["candidateBarHeight"].as_f64(), Some(50.0));
            assert_eq!(preview["outerInset"].as_f64(), Some(6.0));
            assert_eq!(preview["verticalGap"].as_f64(), Some(6.0));
        }
        assert!(!by_id("keytao.qwerty26").has_mnemonics);
        assert!(by_id("keytao.keytao30").has_mnemonics);
        assert!(by_id("keytao.keytao26").has_mnemonics);
        assert!(by_id("keytao.keydo30").has_mnemonics);
        assert!(!by_id("keytao.lssp_3x5").has_mnemonics);
        assert!(!by_id("keytao.lssp_4x4").has_mnemonics);

        let matches = |schema: &str| {
            list.iter()
                .filter(|item| item.recommended_schemas.iter().any(|s| s == schema))
                .map(|item| item.id.as_str())
                .collect::<Vec<_>>()
        };
        for schema in [
            "keytao", "keytao-yjl", "keytao-dz", "keytao-bj", "xmjd", "xmjd-feiding", "xmjd6",
            "txjx", "snow_jiandao",
        ] {
            assert_eq!(
                matches(schema),
                ["keytao.keytao30", "keytao.keytao26"],
                "{schema}"
            );
        }
        assert_eq!(matches("keydo"), ["keytao.keydo30"]);
        assert_eq!(matches("keytao_pinyin_t9"), ["keytao.pinyin9"]);
        assert_eq!(matches("t9"), ["keytao.pinyin9"]);

        assert_eq!(
            recommended_keyboard_for_schema(&path, "keytao")
                .unwrap()
                .unwrap()
                .id,
            "keytao.keytao30"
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
            "keytao.lssp_3x5"
        );
        assert_eq!(
            recommended_keyboard_for_schema(&path, "rime_mint")
                .unwrap()
                .unwrap()
                .id,
            "keytao.qwerty26"
        );
        assert_eq!(
            recommended_keyboard_for_schema(&path, "custom_pinyin_xyz")
                .unwrap()
                .unwrap()
                .id,
            "keytao.qwerty26"
        );

        // Verify keytao30 bottom row has no "键" key and starts with "数".
        let k30 = resolve_mobile_layout_from_yaml(
            BUILT_IN_KEYBOARDS
                .iter()
                .find(|(id, _)| *id == "keytao.keytao30")
                .unwrap()
                .1,
        );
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
        assert_eq!(preview.suggested_id, "my.keydo30");

        let imported = import_keyboard(&path, &exported.share_string, false).unwrap();
        assert_eq!(imported.id, "my.keydo30");
        assert_eq!(imported.disposition, "copied");

        let list = list_keyboards(&path).unwrap();
        assert_eq!(list.len(), BUILT_IN_KEYBOARDS.len() + 1);
        assert!(list.iter().any(|k| k.id == "my.keydo30" && !k.built_in));

        // Apply imported then delete it -> falls back to default.
        apply_keyboard(&path, "my.keydo30").unwrap();
        delete_keyboard(&path, "my.keydo30").unwrap();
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
        layout.rows[0][0].swipe_up = Some(crate::mobile_layout::MobileCommand {
            command_type: "directInput".into(),
            value: Some("1".into()),
            fallback_value: None,
        });
        let edited_json = serde_json::to_string(&layout).unwrap();

        // Saving a built-in keyboard auto-forks to a custom keyboard and activates it.
        let saved = save_keyboard_document(&path, "keytao.qwerty26", &edited_json, true).unwrap();
        assert!(!saved.built_in);
        assert!(saved.current);
        assert_eq!(saved.id, "my.qwerty26");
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
        assert_eq!(imported.rows[2][0].icon, reloaded_layout.rows[2][0].icon);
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
}
