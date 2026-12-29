use std::collections::HashSet;
use std::fs::{self, File};
use std::io::Read;
use std::path::Path;

use keytao_speech::Error as SpeechError;

/// Maximum size for a SenseVoice GGUF model file (Q8 is ~254 MiB; F32 < 1 GiB).
pub const MAX_GGUF_MODEL_BYTES: u64 = 2 * 1024 * 1024 * 1024;
/// Maximum size for a TinyASR `tinyasr-config-1` JSON config file.
pub const MAX_TINYASR_CONFIG_BYTES: u64 = 64 * 1024;
/// Maximum size for one unpacked TinyASR language pack (`.tzf`, ~30-65 MiB in practice).
pub const MAX_TINYASR_PACK_BYTES: u64 = 512 * 1024 * 1024;
/// Maximum size for the unpacked TinyASR language detector (`tinylid.bin`, ~4-10 MiB).
pub const MAX_TINYASR_LID_BYTES: u64 = 64 * 1024 * 1024;
/// Maximum size for the unpacked TinyASR VAD model (`silero_vad.onnx`, ~2-4 MiB).
pub const MAX_TINYASR_VAD_BYTES: u64 = 32 * 1024 * 1024;

pub const TINYASR_CONFIG_FORMAT: &str = "tinyasr-config-1";
const GGUF_MAGIC: &[u8; 4] = b"GGUF";
const TINYASR_LID_ID: &str = "tinyasr-lid";
const TINYASR_VAD_ID: &str = "tinyasr-vad";
const MAX_JSON_DEPTH: usize = 16;

/// Fast pre-mic model validation accepting both SenseVoice GGUF files and
/// TinyASR `tinyasr-config-1` JSON configs.
///
/// Requires a non-empty regular file (no symlinks) with a size limit fitting
/// each kind. For TinyASR configs, validates the JSON structure and checks
/// every referenced pack, lid, and vad file under the models root (three
/// levels above the config file).
pub fn check_model(path: &Path) -> Result<(), SpeechError> {
    let meta = fs::symlink_metadata(path)?;
    if !meta.is_file() || meta.file_type().is_symlink() || meta.len() == 0 {
        return Err(SpeechError::InvalidModel(
            "model path must be a non-empty regular file".into(),
        ));
    }

    let mut file = File::open(path)?;
    let mut prefix = [0u8; 4];
    let mut prefix_len = 0usize;
    while prefix_len < prefix.len() {
        let n = file.read(&mut prefix[prefix_len..])?;
        if n == 0 {
            break;
        }
        prefix_len += n;
    }

    if prefix_len == GGUF_MAGIC.len() && &prefix == GGUF_MAGIC {
        if meta.len() > MAX_GGUF_MODEL_BYTES {
            return Err(SpeechError::InvalidModel(format!(
                "GGUF model size {} exceeds limit {}",
                meta.len(),
                MAX_GGUF_MODEL_BYTES
            )));
        }
        keytao_speech::check_model(path)?;
        return Ok(());
    }

    if meta.len() > MAX_TINYASR_CONFIG_BYTES {
        return Err(SpeechError::InvalidModel(format!(
            "TinyASR config size {} exceeds limit {}",
            meta.len(),
            MAX_TINYASR_CONFIG_BYTES
        )));
    }

    let mut bytes = Vec::with_capacity(meta.len() as usize);
    bytes.extend_from_slice(&prefix[..prefix_len]);
    let remaining = (MAX_TINYASR_CONFIG_BYTES + 1).saturating_sub(prefix_len as u64);
    file.take(remaining).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_TINYASR_CONFIG_BYTES {
        return Err(SpeechError::InvalidModel(
            "TinyASR config exceeds maximum size".into(),
        ));
    }

    validate_tinyasr_config(path, &bytes)
}

fn validate_tinyasr_config(config_path: &Path, bytes: &[u8]) -> Result<(), SpeechError> {
    let text = std::str::from_utf8(bytes)
        .map_err(|_| SpeechError::InvalidModel("TinyASR config is not valid UTF-8".into()))?;
    let root = parse_json(text)?;
    let obj = root
        .as_object()
        .ok_or_else(|| SpeechError::InvalidModel("TinyASR config must be a JSON object".into()))?;

    let format = get_required_str(obj, "format")?;
    if format != TINYASR_CONFIG_FORMAT {
        return Err(SpeechError::UnsupportedStructure(format.to_owned()));
    }

    let languages = obj
        .iter()
        .find_map(|(k, v)| (k == "languages").then_some(v))
        .and_then(JsonValue::as_array)
        .ok_or_else(|| {
            SpeechError::InvalidModel("TinyASR config missing languages array".into())
        })?;
    if languages.is_empty() {
        return Err(SpeechError::InvalidModel(
            "TinyASR config must enable at least one language".into(),
        ));
    }

    let models_root = config_path
        .parent()
        .and_then(Path::parent)
        .and_then(Path::parent)
        .ok_or_else(|| {
            SpeechError::InvalidModel(
                "cannot resolve models root from TinyASR config path".into(),
            )
        })?;

    let mut seen_ids = HashSet::with_capacity(languages.len());
    for entry in languages {
        let lang = entry.as_object().ok_or_else(|| {
            SpeechError::InvalidModel("TinyASR language entry must be an object".into())
        })?;
        let id = get_required_nonempty_str(lang, "id")?;
        if !seen_ids.insert(id) {
            return Err(SpeechError::InvalidModel(format!(
                "duplicate TinyASR language id: {id}"
            )));
        }
        let _code = get_required_nonempty_str(lang, "code")?;
        let _lid = get_required_nonempty_str(lang, "lid")?;
        let pack = get_required_nonempty_str(lang, "pack")?;
        let (seg0, seg1, seg2) = parse_relative_model_path(pack)?;
        if !seg0.starts_with("tinyasr-") || seg0 == TINYASR_LID_ID || seg0 == TINYASR_VAD_ID {
            return Err(SpeechError::InvalidModel(format!(
                "invalid TinyASR pack directory: {pack}"
            )));
        }
        check_relative_regular_file(models_root, seg0, seg1, seg2, MAX_TINYASR_PACK_BYTES)?;
    }

    let lid = get_required_nonempty_str(obj, "lid")?;
    let (lid_seg0, lid_seg1, lid_seg2) = parse_relative_model_path(lid)?;
    if lid_seg0 != TINYASR_LID_ID {
        return Err(SpeechError::InvalidModel(format!(
            "invalid TinyASR lid path: {lid}"
        )));
    }
    check_relative_regular_file(
        models_root,
        lid_seg0,
        lid_seg1,
        lid_seg2,
        MAX_TINYASR_LID_BYTES,
    )?;

    let vad = get_required_nonempty_str(obj, "vad")?;
    let (vad_seg0, vad_seg1, vad_seg2) = parse_relative_model_path(vad)?;
    if vad_seg0 != TINYASR_VAD_ID {
        return Err(SpeechError::InvalidModel(format!(
            "invalid TinyASR vad path: {vad}"
        )));
    }
    check_relative_regular_file(
        models_root,
        vad_seg0,
        vad_seg1,
        vad_seg2,
        MAX_TINYASR_VAD_BYTES,
    )?;

    Ok(())
}

fn is_safe_segment(segment: &str) -> bool {
    !segment.is_empty()
        && segment.len() <= 128
        && !segment.starts_with('.')
        && !segment.contains("..")
        && segment
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.'))
}

fn parse_relative_model_path(rel: &str) -> Result<(&str, &str, &str), SpeechError> {
    if rel.contains('\\') || rel.starts_with('/') || rel.ends_with('/') {
        return Err(SpeechError::InvalidModel(format!(
            "invalid TinyASR relative path: {rel}"
        )));
    }
    let mut parts = rel.split('/');
    let (Some(seg0), Some(seg1), Some(seg2), None) =
        (parts.next(), parts.next(), parts.next(), parts.next())
    else {
        return Err(SpeechError::InvalidModel(format!(
            "invalid TinyASR relative path: {rel}"
        )));
    };
    if !is_safe_segment(seg0) || !is_safe_segment(seg1) || !is_safe_segment(seg2) {
        return Err(SpeechError::InvalidModel(format!(
            "unsafe segment in TinyASR relative path: {rel}"
        )));
    }
    Ok((seg0, seg1, seg2))
}

fn check_relative_regular_file(
    models_root: &Path,
    seg0: &str,
    seg1: &str,
    seg2: &str,
    max_bytes: u64,
) -> Result<(), SpeechError> {
    let dir0 = models_root.join(seg0);
    let meta0 = fs::symlink_metadata(&dir0)
        .map_err(|_| SpeechError::InvalidModel(format!("missing TinyASR directory: {seg0}")))?;
    if !meta0.is_dir() || meta0.file_type().is_symlink() {
        return Err(SpeechError::InvalidModel(format!(
            "invalid TinyASR directory: {seg0}"
        )));
    }
    let dir1 = dir0.join(seg1);
    let meta1 = fs::symlink_metadata(&dir1).map_err(|_| {
        SpeechError::InvalidModel(format!("missing TinyASR version directory: {seg0}/{seg1}"))
    })?;
    if !meta1.is_dir() || meta1.file_type().is_symlink() {
        return Err(SpeechError::InvalidModel(format!(
            "invalid TinyASR version directory: {seg0}/{seg1}"
        )));
    }
    let file_path = dir1.join(seg2);
    let meta2 = fs::symlink_metadata(&file_path).map_err(|_| {
        SpeechError::InvalidModel(format!("missing TinyASR file: {seg0}/{seg1}/{seg2}"))
    })?;
    if !meta2.is_file() || meta2.file_type().is_symlink() || meta2.len() == 0 {
        return Err(SpeechError::InvalidModel(format!(
            "invalid TinyASR file: {seg0}/{seg1}/{seg2}"
        )));
    }
    if meta2.len() > max_bytes {
        return Err(SpeechError::InvalidModel(format!(
            "TinyASR file {seg0}/{seg1}/{seg2} size {} exceeds limit {}",
            meta2.len(),
            max_bytes
        )));
    }
    Ok(())
}

fn get_required_str<'a>(obj: &'a [(String, JsonValue)], key: &str) -> Result<&'a str, SpeechError> {
    obj.iter()
        .find_map(|(k, v)| (k == key).then_some(v))
        .and_then(JsonValue::as_str)
        .ok_or_else(|| SpeechError::InvalidModel(format!("TinyASR config missing string field {key}")))
}

fn get_required_nonempty_str<'a>(
    obj: &'a [(String, JsonValue)],
    key: &str,
) -> Result<&'a str, SpeechError> {
    let s = get_required_str(obj, key)?;
    if s.trim().is_empty() {
        return Err(SpeechError::InvalidModel(format!(
            "TinyASR config field {key} must not be empty"
        )));
    }
    Ok(s)
}

// ── Minimal strict RFC 8259 JSON parser (zero extra crate dependencies) ──────

enum JsonValue {
    Null,
    Bool,
    Number,
    String(String),
    Array(Vec<JsonValue>),
    Object(Vec<(String, JsonValue)>),
}

impl JsonValue {
    fn as_str(&self) -> Option<&str> {
        match self {
            Self::String(s) => Some(s.as_str()),
            _ => None,
        }
    }

    fn as_array(&self) -> Option<&[JsonValue]> {
        match self {
            Self::Array(a) => Some(a.as_slice()),
            _ => None,
        }
    }

    fn as_object(&self) -> Option<&[(String, JsonValue)]> {
        match self {
            Self::Object(o) => Some(o.as_slice()),
            _ => None,
        }
    }
}

struct JsonParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

fn parse_json(input: &str) -> Result<JsonValue, SpeechError> {
    let mut parser = JsonParser {
        bytes: input.as_bytes(),
        pos: 0,
    };
    parser.skip_ws();
    let val = parser.parse_value(0)?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() {
        return Err(SpeechError::InvalidModel(
            "trailing characters in TinyASR config JSON".into(),
        ));
    }
    Ok(val)
}

impl<'a> JsonParser<'a> {
    fn skip_ws(&mut self) {
        while let Some(&b) = self.bytes.get(self.pos) {
            if matches!(b, b' ' | b'\t' | b'\r' | b'\n') {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn parse_value(&mut self, depth: usize) -> Result<JsonValue, SpeechError> {
        if depth > MAX_JSON_DEPTH {
            return Err(SpeechError::InvalidModel(
                "TinyASR config JSON nesting too deep".into(),
            ));
        }
        self.skip_ws();
        match self.peek() {
            Some(b'{') => self.parse_object(depth + 1),
            Some(b'[') => self.parse_array(depth + 1),
            Some(b'"') => self.parse_string().map(JsonValue::String),
            Some(b't') => self.expect_literal(b"true", JsonValue::Bool),
            Some(b'f') => self.expect_literal(b"false", JsonValue::Bool),
            Some(b'n') => self.expect_literal(b"null", JsonValue::Null),
            Some(b'-' | b'0'..=b'9') => self.parse_number(),
            _ => Err(SpeechError::InvalidModel(
                "invalid TinyASR config JSON value".into(),
            )),
        }
    }

    fn expect_literal(&mut self, lit: &[u8], val: JsonValue) -> Result<JsonValue, SpeechError> {
        if self.bytes[self.pos..].starts_with(lit) {
            self.pos += lit.len();
            Ok(val)
        } else {
            Err(SpeechError::InvalidModel(
                "invalid TinyASR config JSON literal".into(),
            ))
        }
    }

    fn parse_object(&mut self, depth: usize) -> Result<JsonValue, SpeechError> {
        self.pos += 1; // '{'
        self.skip_ws();
        let mut entries = Vec::new();
        let mut keys = HashSet::new();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(JsonValue::Object(entries));
        }
        loop {
            self.skip_ws();
            let key = self.parse_string()?;
            if !keys.insert(key.clone()) {
                return Err(SpeechError::InvalidModel(format!(
                    "duplicate JSON key in TinyASR config: {key}"
                )));
            }
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err(SpeechError::InvalidModel(
                    "expected ':' in TinyASR config JSON".into(),
                ));
            }
            self.pos += 1;
            let val = self.parse_value(depth)?;
            entries.push((key, val));
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(JsonValue::Object(entries));
                }
                _ => {
                    return Err(SpeechError::InvalidModel(
                        "expected ',' or '}' in TinyASR config JSON".into(),
                    ));
                }
            }
        }
    }

    fn parse_array(&mut self, depth: usize) -> Result<JsonValue, SpeechError> {
        self.pos += 1; // '['
        self.skip_ws();
        let mut items = Vec::new();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(JsonValue::Array(items));
        }
        loop {
            items.push(self.parse_value(depth)?);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    return Ok(JsonValue::Array(items));
                }
                _ => {
                    return Err(SpeechError::InvalidModel(
                        "expected ',' or ']' in TinyASR config JSON".into(),
                    ));
                }
            }
        }
    }

    fn parse_string(&mut self) -> Result<String, SpeechError> {
        if self.peek() != Some(b'"') {
            return Err(SpeechError::InvalidModel(
                "expected string in TinyASR config JSON".into(),
            ));
        }
        self.pos += 1;
        let mut out = String::new();
        while let Some(&b) = self.bytes.get(self.pos) {
            if b == b'"' {
                self.pos += 1;
                return Ok(out);
            }
            if b == b'\\' {
                self.pos += 1;
                let Some(&esc) = self.bytes.get(self.pos) else {
                    return Err(SpeechError::InvalidModel("truncated JSON escape".into()));
                };
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000c}'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        let code = self.parse_hex4()?;
                        if (0xD800..=0xDBFF).contains(&code) {
                            if !self.bytes[self.pos..].starts_with(b"\\u") {
                                return Err(SpeechError::InvalidModel(
                                    "unpaired high surrogate in JSON string".into(),
                                ));
                            }
                            self.pos += 2;
                            let low = self.parse_hex4()?;
                            if !(0xDC00..=0xDFFF).contains(&low) {
                                return Err(SpeechError::InvalidModel(
                                    "invalid low surrogate in JSON string".into(),
                                ));
                            }
                            let cp =
                                0x10000 + (((code as u32 - 0xD800) << 10) | (low as u32 - 0xDC00));
                            let ch = char::from_u32(cp).ok_or_else(|| {
                                SpeechError::InvalidModel("invalid Unicode surrogate".into())
                            })?;
                            out.push(ch);
                        } else {
                            let ch = char::from_u32(code as u32).ok_or_else(|| {
                                SpeechError::InvalidModel("invalid Unicode escape".into())
                            })?;
                            out.push(ch);
                        }
                    }
                    _ => {
                        return Err(SpeechError::InvalidModel(
                            "unknown escape in TinyASR config JSON".into(),
                        ));
                    }
                }
            } else if b < 0x20 {
                return Err(SpeechError::InvalidModel(
                    "unescaped control byte in TinyASR config JSON".into(),
                ));
            } else {
                let s = std::str::from_utf8(&self.bytes[self.pos..])
                    .map_err(|_| SpeechError::InvalidModel("invalid UTF-8 in JSON string".into()))?;
                let ch = s.chars().next().unwrap();
                out.push(ch);
                self.pos += ch.len_utf8();
            }
        }
        Err(SpeechError::InvalidModel(
            "unterminated string in TinyASR config JSON".into(),
        ))
    }

    fn parse_hex4(&mut self) -> Result<u16, SpeechError> {
        let Some(slice) = self.bytes.get(self.pos..self.pos + 4) else {
            return Err(SpeechError::InvalidModel(
                "truncated \\u escape in TinyASR config JSON".into(),
            ));
        };
        let s = std::str::from_utf8(slice)
            .map_err(|_| SpeechError::InvalidModel("invalid hex in \\u escape".into()))?;
        let val = u16::from_str_radix(s, 16)
            .map_err(|_| SpeechError::InvalidModel("invalid hex in \\u escape".into()))?;
        self.pos += 4;
        Ok(val)
    }

    fn parse_number(&mut self) -> Result<JsonValue, SpeechError> {
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        match self.peek() {
            Some(b'0') => self.pos += 1,
            Some(b'1'..=b'9') => {
                self.pos += 1;
                while matches!(self.peek(), Some(b'0'..=b'9')) {
                    self.pos += 1;
                }
            }
            _ => {
                return Err(SpeechError::InvalidModel(
                    "invalid number in TinyASR config JSON".into(),
                ));
            }
        }
        if self.peek() == Some(b'.') {
            self.pos += 1;
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(SpeechError::InvalidModel(
                    "invalid fractional number in TinyASR config JSON".into(),
                ));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e' | b'E')) {
            self.pos += 1;
            if matches!(self.peek(), Some(b'+' | b'-')) {
                self.pos += 1;
            }
            if !matches!(self.peek(), Some(b'0'..=b'9')) {
                return Err(SpeechError::InvalidModel(
                    "invalid exponent in TinyASR config JSON".into(),
                ));
            }
            while matches!(self.peek(), Some(b'0'..=b'9')) {
                self.pos += 1;
            }
        }
        Ok(JsonValue::Number)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn temp_root(label: &str) -> PathBuf {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "keytao-helper-model-check-{label}-{}-{now}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_tinyasr_fixture(models_root: &Path) -> PathBuf {
        for (rel, payload) in [
            ("tinyasr-zh/v1/zh.tzf", b"fake-zh-pack".as_slice()),
            ("tinyasr-en-es-it-pt/v1/en-es-it-pt.tzf", b"fake-en-pack"),
            ("tinyasr-lid/v1/tinylid.bin", b"fake-lid"),
            ("tinyasr-vad/v1/silero_vad.onnx", b"fake-vad"),
        ] {
            let p = models_root.join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(&p, payload).unwrap();
        }
        let cfg_path = models_root.join("tinyasr/0123456789abcdef/tinyasr.json");
        fs::create_dir_all(cfg_path.parent().unwrap()).unwrap();
        let json = r#"{
            "format": "tinyasr-config-1",
            "languages": [
                {"id": "zh", "code": "zh-Hans", "lid": "zh", "pack": "tinyasr-zh/v1/zh.tzf"},
                {"id": "en", "code": "en", "lid": "en", "pack": "tinyasr-en-es-it-pt/v1/en-es-it-pt.tzf"}
            ],
            "lid": "tinyasr-lid/v1/tinylid.bin",
            "vad": "tinyasr-vad/v1/silero_vad.onnx"
        }"#;
        fs::write(&cfg_path, json).unwrap();
        cfg_path
    }

    #[test]
    fn check_model_accepts_valid_tinyasr_config_and_valid_gguf() {
        let root = temp_root("valid");
        let models_root = root.join("speech-models");
        let cfg_path = write_tinyasr_fixture(&models_root);
        assert!(check_model(&cfg_path).is_ok());

        let gguf_path = root.join("sensevoice.gguf");
        keytao_speech::write_sparse_valid_model(&gguf_path).unwrap();
        assert!(check_model(&gguf_path).is_ok());

        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn check_model_rejects_bad_tinyasr_configs_and_size_limits() {
        let root = temp_root("invalid");
        let models_root = root.join("speech-models");
        let cfg_path = write_tinyasr_fixture(&models_root);

        // Missing file & directory rejected.
        assert!(check_model(&root.join("missing.json")).is_err());
        assert!(check_model(&models_root).is_err());

        // Oversized config (> 64 KiB) rejected.
        let big_cfg = models_root.join("tinyasr/bigcfg/tinyasr.json");
        fs::create_dir_all(big_cfg.parent().unwrap()).unwrap();
        let pad = " ".repeat(MAX_TINYASR_CONFIG_BYTES as usize + 16);
        fs::write(&big_cfg, format!(r#"{{"format":"tinyasr-config-1"{pad}}}"#)).unwrap();
        assert!(check_model(&big_cfg).is_err());

        // Wrong format rejected.
        let bad_fmt = models_root.join("tinyasr/badfmt/tinyasr.json");
        fs::create_dir_all(bad_fmt.parent().unwrap()).unwrap();
        fs::write(
            &bad_fmt,
            r#"{"format":"tinyasr-config-2","languages":[{"id":"zh","code":"zh-Hans","lid":"zh","pack":"tinyasr-zh/v1/zh.tzf"}],"lid":"tinyasr-lid/v1/tinylid.bin","vad":"tinyasr-vad/v1/silero_vad.onnx"}"#,
        )
        .unwrap();
        assert!(check_model(&bad_fmt).is_err());

        // Empty languages rejected.
        let empty_langs = models_root.join("tinyasr/emptylangs/tinyasr.json");
        fs::create_dir_all(empty_langs.parent().unwrap()).unwrap();
        fs::write(
            &empty_langs,
            r#"{"format":"tinyasr-config-1","languages":[],"lid":"tinyasr-lid/v1/tinylid.bin","vad":"tinyasr-vad/v1/silero_vad.onnx"}"#,
        )
        .unwrap();
        assert!(check_model(&empty_langs).is_err());

        // Path traversal rejected.
        let escape_cfg = models_root.join("tinyasr/escape/tinyasr.json");
        fs::create_dir_all(escape_cfg.parent().unwrap()).unwrap();
        fs::write(
            &escape_cfg,
            r#"{"format":"tinyasr-config-1","languages":[{"id":"zh","code":"zh-Hans","lid":"zh","pack":"../tinyasr-zh/v1/zh.tzf"}],"lid":"tinyasr-lid/v1/tinylid.bin","vad":"tinyasr-vad/v1/silero_vad.onnx"}"#,
        )
        .unwrap();
        assert!(check_model(&escape_cfg).is_err());

        // Oversized VAD file (sparse > 32 MiB) rejected.
        let vad_path = models_root.join("tinyasr-vad/v1/silero_vad.onnx");
        {
            let f = File::create(&vad_path).unwrap();
            f.set_len(MAX_TINYASR_VAD_BYTES + 1).unwrap();
        }
        assert!(check_model(&cfg_path).is_err());
        fs::write(&vad_path, b"fake-vad").unwrap();
        assert!(check_model(&cfg_path).is_ok());

        // Missing pack rejected.
        fs::remove_file(models_root.join("tinyasr-en-es-it-pt/v1/en-es-it-pt.tzf")).unwrap();
        assert!(check_model(&cfg_path).is_err());

        fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn check_model_rejects_symlinks_for_config_pack_and_gguf() {
        use std::os::unix::fs::symlink;

        let root = temp_root("symlink");
        let models_root = root.join("speech-models");
        let cfg_path = write_tinyasr_fixture(&models_root);

        // Symlink to config file rejected.
        let link_cfg = models_root.join("tinyasr/linkver/tinyasr.json");
        fs::create_dir_all(link_cfg.parent().unwrap()).unwrap();
        symlink(&cfg_path, &link_cfg).unwrap();
        assert!(check_model(&link_cfg).is_err());

        // Symlink to GGUF file rejected.
        let gguf_path = root.join("real.gguf");
        keytao_speech::write_sparse_valid_model(&gguf_path).unwrap();
        let link_gguf = root.join("link.gguf");
        symlink(&gguf_path, &link_gguf).unwrap();
        assert!(check_model(&link_gguf).is_err());

        // Symlink pack file rejected.
        let outside = root.join("outside.tzf");
        fs::write(&outside, b"outside").unwrap();
        let zh_pack = models_root.join("tinyasr-zh/v1/zh.tzf");
        fs::remove_file(&zh_pack).unwrap();
        symlink(&outside, &zh_pack).unwrap();
        assert!(check_model(&cfg_path).is_err());

        fs::remove_dir_all(&root).unwrap();
    }
}
