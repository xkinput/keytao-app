//! TinyASR language table, identifiers, and `tinyasr-config-1` reader/writer.

use crate::speech_models::{self, InstalledSpeechModel, is_safe_segment};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::Read,
    path::{Path, PathBuf},
};

pub const TINYASR_ID: &str = "tinyasr";
pub const TINYASR_CONFIG_FORMAT: &str = "tinyasr-config-1";
pub const TINYASR_CONFIG_FILE: &str = "tinyasr.json";
pub const TINYASR_PACK_FORMAT: &str = "tinyasr-pack-1";
pub const TINYASR_LID_ID: &str = "tinyasr-lid";
pub const TINYASR_LID_FILE: &str = "tinylid.bin";
pub const TINYASR_LID_FORMAT: &str = "tinyasr-lid-1";
pub const TINYASR_VAD_ID: &str = "tinyasr-vad";
pub const TINYASR_VAD_FILE: &str = "silero_vad.onnx";
pub const TINYASR_VAD_FORMAT: &str = "tinyasr-vad-1";
pub const TINYASR_LAST_LANGUAGE_FILE: &str = "last-language";

pub const ZH_ID: &str = "zh";
pub const ZH_SIMPLIFIED_CODE: &str = "zh-Hans";
pub const ZH_TRADITIONAL_CODE: &str = "zh-Hant";

const MAX_CONFIG_BYTES: u64 = 64 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TinyAsrLanguage {
    pub id: &'static str,
    pub name: &'static str,
    pub code: &'static str,
    pub lid: &'static str,
    pub pack: &'static str,
}

pub const PACKS: &[&str] = &["zh", "yue", "en-es-it-pt", "ja", "ko"];

pub const LANGUAGES: &[TinyAsrLanguage] = &[
    TinyAsrLanguage {
        id: "zh",
        name: "中文",
        code: "zh-Hans",
        lid: "zh",
        pack: "zh",
    },
    TinyAsrLanguage {
        id: "yue",
        name: "粤语",
        code: "yue",
        lid: "yue",
        pack: "yue",
    },
    TinyAsrLanguage {
        id: "en",
        name: "英语",
        code: "en",
        lid: "en",
        pack: "en-es-it-pt",
    },
    TinyAsrLanguage {
        id: "ja",
        name: "日语",
        code: "ja",
        lid: "ja",
        pack: "ja",
    },
    TinyAsrLanguage {
        id: "ko",
        name: "韩语",
        code: "ko",
        lid: "ko",
        pack: "ko",
    },
];

pub fn find_language_in<'a>(
    table: &'a [TinyAsrLanguage],
    id: &str,
) -> Option<&'a TinyAsrLanguage> {
    table.iter().find(|lang| lang.id == id)
}

pub fn find_language(id: &str) -> Option<&'static TinyAsrLanguage> {
    find_language_in(LANGUAGES, id)
}

pub fn language_index_in(table: &[TinyAsrLanguage], id: &str) -> Option<usize> {
    table.iter().position(|lang| lang.id == id)
}

pub fn language_index(id: &str) -> Option<usize> {
    language_index_in(LANGUAGES, id)
}

pub fn is_known_pack_in(table: &[TinyAsrLanguage], pack: &str) -> bool {
    table.iter().any(|lang| lang.pack == pack)
}

pub fn is_known_pack(pack: &str) -> bool {
    PACKS.contains(&pack)
}

pub fn languages_for_pack_in<'t, 'p>(
    table: &'t [TinyAsrLanguage],
    pack: &'p str,
) -> impl Iterator<Item = &'t TinyAsrLanguage> + 'p
where
    't: 'p,
{
    table.iter().filter(move |lang| lang.pack == pack)
}

pub fn languages_for_pack<'p>(
    pack: &'p str,
) -> impl Iterator<Item = &'static TinyAsrLanguage> + 'p {
    languages_for_pack_in(LANGUAGES, pack)
}

pub fn pack_model_id(pack: &str) -> String {
    format!("tinyasr-{pack}")
}

pub fn pack_file_name(pack: &str) -> String {
    format!("{pack}.tzf")
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TinyAsrConfigLanguage {
    pub id: String,
    pub code: String,
    pub lid: String,
    pub pack: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TinyAsrConfig {
    pub format: String,
    pub languages: Vec<TinyAsrConfigLanguage>,
    pub lid: String,
    pub vad: String,
}

/// Validates a relative path of the form `<model_id>/<version_dir>/<file_name>`.
pub fn parse_relative_model_path(rel: &str) -> Result<(&str, &str, &str), String> {
    if rel.contains('\\') || rel.starts_with('/') || rel.ends_with('/') {
        return Err(format!("invalid TinyASR relative path: {rel}"));
    }
    let mut parts = rel.split('/');
    let Some(seg0) = parts.next() else {
        return Err(format!("invalid TinyASR relative path: {rel}"));
    };
    let Some(seg1) = parts.next() else {
        return Err(format!("invalid TinyASR relative path: {rel}"));
    };
    let Some(seg2) = parts.next() else {
        return Err(format!("invalid TinyASR relative path: {rel}"));
    };
    if parts.next().is_some()
        || !is_safe_segment(seg0)
        || !is_safe_segment(seg1)
        || !is_safe_segment(seg2)
    {
        return Err(format!("invalid TinyASR relative path: {rel}"));
    }
    Ok((seg0, seg1, seg2))
}

/// Resolves a three-segment relative model path under `models_root`, rejecting
/// symlinks at every segment and requiring a regular file at the leaf.
pub fn resolve_relative_model_file(models_root: &Path, rel: &str) -> Result<PathBuf, String> {
    let (seg0, seg1, seg2) = parse_relative_model_path(rel)?;
    let dir0 = models_root.join(seg0);
    let meta0 = fs::symlink_metadata(&dir0)
        .map_err(|_| format!("TinyASR model directory missing: {rel}"))?;
    if !meta0.is_dir() || meta0.file_type().is_symlink() {
        return Err(format!("TinyASR model directory invalid: {rel}"));
    }
    let dir1 = dir0.join(seg1);
    let meta1 = fs::symlink_metadata(&dir1)
        .map_err(|_| format!("TinyASR version directory missing: {rel}"))?;
    if !meta1.is_dir() || meta1.file_type().is_symlink() {
        return Err(format!("TinyASR version directory invalid: {rel}"));
    }
    let file_path = dir1.join(seg2);
    let meta2 = fs::symlink_metadata(&file_path)
        .map_err(|_| format!("TinyASR model file missing: {rel}"))?;
    if !meta2.is_file() || meta2.file_type().is_symlink() {
        return Err(format!("TinyASR model file invalid: {rel}"));
    }
    Ok(file_path)
}

/// Returns the models root, defined as three levels above `<models_root>/tinyasr/<dir>/tinyasr.json`.
pub fn models_root_from_config_path(config_path: &Path) -> Option<&Path> {
    config_path.parent()?.parent()?.parent()
}

impl TinyAsrConfig {
    /// Validates format, non-empty ordered languages against `table`, codes/lids,
    /// and relative path syntax.
    pub fn validate_structure_for(&self, table: &[TinyAsrLanguage]) -> Result<(), String> {
        if self.format != TINYASR_CONFIG_FORMAT {
            return Err(format!("unsupported TinyASR config format: {}", self.format));
        }
        if self.languages.is_empty() {
            return Err("TinyASR config must enable at least one language".into());
        }
        let mut prev_index: Option<usize> = None;
        for lang in &self.languages {
            let index = language_index_in(table, &lang.id)
                .ok_or_else(|| format!("unknown TinyASR language: {}", lang.id))?;
            if prev_index.is_some_and(|prev| index <= prev) {
                return Err(format!(
                    "TinyASR languages must be unique and in table order: {}",
                    lang.id
                ));
            }
            prev_index = Some(index);
            let spec = &table[index];
            let valid_code = if spec.id == ZH_ID {
                lang.code == ZH_SIMPLIFIED_CODE || lang.code == ZH_TRADITIONAL_CODE
            } else {
                lang.code == spec.code
            };
            if !valid_code {
                return Err(format!(
                    "invalid TinyASR code '{}' for language '{}'",
                    lang.code, lang.id
                ));
            }
            if lang.lid != spec.lid {
                return Err(format!(
                    "invalid TinyASR lid '{}' for language '{}'",
                    lang.lid, lang.id
                ));
            }
            let (seg0, _, _) = parse_relative_model_path(&lang.pack)?;
            if seg0 != pack_model_id(spec.pack) {
                return Err(format!(
                    "TinyASR pack path '{}' does not match language '{}'",
                    lang.pack, lang.id
                ));
            }
        }
        let (lid_seg0, _, _) = parse_relative_model_path(&self.lid)?;
        if lid_seg0 != TINYASR_LID_ID {
            return Err(format!("invalid TinyASR lid path: {}", self.lid));
        }
        let (vad_seg0, _, _) = parse_relative_model_path(&self.vad)?;
        if vad_seg0 != TINYASR_VAD_ID {
            return Err(format!("invalid TinyASR vad path: {}", self.vad));
        }
        Ok(())
    }

    pub fn validate_structure(&self) -> Result<(), String> {
        self.validate_structure_for(LANGUAGES)
    }

    /// Validates structure against `table` and checks that every referenced pack, lid
    /// and vad file exists as a regular non-symlink file inside `models_root`.
    pub fn validate_files_for(
        &self,
        models_root: &Path,
        table: &[TinyAsrLanguage],
    ) -> Result<(), String> {
        self.validate_structure_for(table)?;
        for lang in &self.languages {
            resolve_relative_model_file(models_root, &lang.pack)?;
        }
        resolve_relative_model_file(models_root, &self.lid)?;
        resolve_relative_model_file(models_root, &self.vad)?;
        Ok(())
    }

    pub fn validate_files(&self, models_root: &Path) -> Result<(), String> {
        self.validate_files_for(models_root, LANGUAGES)
    }

    pub fn to_json_bytes_for(&self, table: &[TinyAsrLanguage]) -> Result<Vec<u8>, String> {
        self.validate_structure_for(table)?;
        serde_json::to_vec(self).map_err(|e| format!("failed to serialize TinyASR config: {e}"))
    }

    pub fn to_json_bytes(&self) -> Result<Vec<u8>, String> {
        self.to_json_bytes_for(LANGUAGES)
    }

    /// Returns `(json_bytes, version_16_hex, sha256_64_hex)`.
    pub fn content_version_for(
        &self,
        table: &[TinyAsrLanguage],
    ) -> Result<(Vec<u8>, String, String), String> {
        let bytes = self.to_json_bytes_for(table)?;
        let sha256 = format!("{:x}", Sha256::digest(&bytes));
        let version = sha256[..16].to_owned();
        Ok((bytes, version, sha256))
    }

    pub fn content_version(&self) -> Result<(Vec<u8>, String, String), String> {
        self.content_version_for(LANGUAGES)
    }

    pub fn is_traditional(&self) -> bool {
        self.languages
            .iter()
            .find(|lang| lang.id == ZH_ID)
            .is_some_and(|lang| lang.code == ZH_TRADITIONAL_CODE)
    }

    pub fn has_language(&self, id: &str) -> bool {
        self.languages.iter().any(|lang| lang.id == id)
    }
}

/// Reads and validates a `tinyasr-config-1` JSON file at `config_path` against `table`.
pub fn read_config_from_path_for(
    config_path: &Path,
    table: &[TinyAsrLanguage],
) -> Result<TinyAsrConfig, String> {
    let meta = fs::symlink_metadata(config_path)
        .map_err(|_| "TinyASR config file missing".to_owned())?;
    if !meta.is_file() || meta.file_type().is_symlink() || meta.len() > MAX_CONFIG_BYTES {
        return Err("TinyASR config file invalid".into());
    }
    let mut bytes = Vec::new();
    fs::File::open(config_path)
        .map_err(|_| "failed to open TinyASR config".to_owned())?
        .take(MAX_CONFIG_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "failed to read TinyASR config".to_owned())?;
    if bytes.len() as u64 > MAX_CONFIG_BYTES {
        return Err("TinyASR config exceeds maximum size".into());
    }
    let config: TinyAsrConfig = serde_json::from_slice(&bytes)
        .map_err(|e| format!("invalid TinyASR config JSON: {e}"))?;
    let models_root = models_root_from_config_path(config_path)
        .ok_or_else(|| "cannot resolve models root from TinyASR config path".to_owned())?;
    config.validate_files_for(models_root, table)?;
    Ok(config)
}

/// Reads and validates a `tinyasr-config-1` JSON file at `config_path`.
/// Every referenced pack, lid and vad path is resolved relative to the models root
/// (three levels above `config_path`) and must be a regular non-symlink file.
pub fn read_config_from_path(config_path: &Path) -> Result<TinyAsrConfig, String> {
    read_config_from_path_for(config_path, LANGUAGES)
}

/// Writes a validated `TinyAsrConfig` atomically to `config_path`.
pub fn write_config_to_path_for(
    config: &TinyAsrConfig,
    config_path: &Path,
    table: &[TinyAsrLanguage],
) -> Result<(), String> {
    let bytes = config.to_json_bytes_for(table)?;
    if let Some(parent) = config_path.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("failed to create TinyASR config directory: {e}"))?;
    }
    crate::write_file_atomic(config_path, &bytes)
        .map_err(|e| format!("failed to write TinyASR config: {e}"))
}

pub fn write_config_to_path(config: &TinyAsrConfig, config_path: &Path) -> Result<(), String> {
    write_config_to_path_for(config, config_path, LANGUAGES)
}

/// Reads the installed TinyASR record and its validated config under `models_root`
/// using `table`.
pub fn read_installed_config_for(
    models_root: &Path,
    table: &[TinyAsrLanguage],
) -> Option<(InstalledSpeechModel, TinyAsrConfig)> {
    let installed = speech_models::read_installed_for(models_root, TINYASR_ID, table)?;
    let config = read_config_from_path_for(&installed.model_path, table).ok()?;
    Some((installed, config))
}

/// Reads the installed TinyASR record and its validated config under `models_root`.
pub fn read_installed_config(models_root: &Path) -> Option<(InstalledSpeechModel, TinyAsrConfig)> {
    read_installed_config_for(models_root, LANGUAGES)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    fn temp_root(label: &str) -> PathBuf {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "keytao-tinyasr-{label}-{}-{now}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_dummy_file(models_root: &Path, rel: &str, bytes: &[u8]) {
        let path = models_root.join(rel);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, bytes).unwrap();
    }

    #[test]
    fn language_table_matches_contract_count_order_unique_ids_and_packs() {
        assert_eq!(LANGUAGES.len(), 5);
        assert_eq!(PACKS.len(), 5);

        let expected: &[(&str, &str, &str, &str, &str)] = &[
            ("zh", "中文", "zh-Hans", "zh", "zh"),
            ("yue", "粤语", "yue", "yue", "yue"),
            ("en", "英语", "en", "en", "en-es-it-pt"),
            ("ja", "日语", "ja", "ja", "ja"),
            ("ko", "韩语", "ko", "ko", "ko"),
        ];

        let mut seen_ids = HashSet::new();
        let mut seen_lids = HashSet::new();
        let mut used_packs = HashSet::new();
        let pack_set: HashSet<&str> = PACKS.iter().copied().collect();
        assert_eq!(pack_set.len(), PACKS.len());

        for (lang, &(exp_id, exp_name, exp_code, exp_lid, exp_pack)) in
            LANGUAGES.iter().zip(expected)
        {
            assert_eq!(lang.id, exp_id);
            assert_eq!(lang.name, exp_name);
            assert_eq!(lang.code, exp_code);
            assert_eq!(lang.lid, exp_lid);
            assert_eq!(lang.pack, exp_pack);
            assert!(seen_ids.insert(lang.id), "duplicate id: {}", lang.id);
            assert!(seen_lids.insert(lang.lid), "duplicate lid: {}", lang.lid);
            assert!(is_known_pack(lang.pack), "missing pack: {}", lang.pack);
            assert!(is_safe_segment(&pack_model_id(lang.pack)));
            assert!(is_safe_segment(&pack_file_name(lang.pack)));
            used_packs.insert(lang.pack);
        }
        assert_eq!(used_packs, pack_set);
    }

    #[test]
    fn config_round_trip_and_strict_validation() {
        let root = temp_root("config");
        let models_root = speech_models::models_dir(&root);
        let zh_rel = "tinyasr-zh/v1/zh.tzf";
        let en_rel = "tinyasr-en-es-it-pt/v2/en-es-it-pt.tzf";
        let lid_rel = "tinyasr-lid/v1/tinylid.bin";
        let vad_rel = "tinyasr-vad/v1/silero_vad.onnx";
        write_dummy_file(&models_root, zh_rel, b"zh-pack");
        write_dummy_file(&models_root, en_rel, b"en-pack");
        write_dummy_file(&models_root, lid_rel, b"lid-bin");
        write_dummy_file(&models_root, vad_rel, b"vad-onnx");

        let config = TinyAsrConfig {
            format: TINYASR_CONFIG_FORMAT.into(),
            languages: vec![
                TinyAsrConfigLanguage {
                    id: "zh".into(),
                    code: ZH_TRADITIONAL_CODE.into(),
                    lid: "zh".into(),
                    pack: zh_rel.into(),
                },
                TinyAsrConfigLanguage {
                    id: "en".into(),
                    code: "en".into(),
                    lid: "en".into(),
                    pack: en_rel.into(),
                },
            ],
            lid: lid_rel.into(),
            vad: vad_rel.into(),
        };
        let (bytes, version, sha256) = config.content_version().unwrap();
        assert_eq!(version.len(), 16);
        assert_eq!(sha256.len(), 64);
        assert!(sha256.starts_with(&version));
        assert!(config.is_traditional());

        let config_path = models_root
            .join(TINYASR_ID)
            .join(&version)
            .join(TINYASR_CONFIG_FILE);
        write_config_to_path(&config, &config_path).unwrap();
        assert_eq!(fs::read(&config_path).unwrap(), bytes);
        assert_eq!(read_config_from_path(&config_path).unwrap(), config);

        // Missing pack file is refused.
        fs::remove_file(models_root.join(en_rel)).unwrap();
        assert!(read_config_from_path(&config_path).is_err());

        // Path traversal, absolute path, wrong segment count, wrong format, empty languages refused.
        for bad in [
            "../tinyasr-zh/v1/zh.tzf",
            "/tinyasr-zh/v1/zh.tzf",
            "tinyasr-zh/zh.tzf",
            "tinyasr-zh/v1/a/zh.tzf",
            "tinyasr-zh\\v1\\zh.tzf",
        ] {
            assert!(parse_relative_model_path(bad).is_err(), "{bad}");
        }

        let mut empty = config.clone();
        empty.languages.clear();
        assert!(empty.validate_structure().is_err());

        let mut out_of_order = config.clone();
        out_of_order.languages.reverse();
        assert!(out_of_order.validate_structure().is_err());

        let mut wrong_format = config.clone();
        wrong_format.format = "tinyasr-config-2".into();
        assert!(wrong_format.validate_structure().is_err());

        fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn config_reader_rejects_symlinks() {
        use std::os::unix::fs::symlink;

        let root = temp_root("symlink");
        let models_root = speech_models::models_dir(&root);
        let outside = root.join("outside.tzf");
        fs::write(&outside, b"outside").unwrap();
        let zh_dir = models_root.join("tinyasr-zh/v1");
        fs::create_dir_all(&zh_dir).unwrap();
        symlink(&outside, zh_dir.join("zh.tzf")).unwrap();
        write_dummy_file(&models_root, "tinyasr-lid/v1/tinylid.bin", b"lid");
        write_dummy_file(&models_root, "tinyasr-vad/v1/silero_vad.onnx", b"vad");

        let config = TinyAsrConfig {
            format: TINYASR_CONFIG_FORMAT.into(),
            languages: vec![TinyAsrConfigLanguage {
                id: "zh".into(),
                code: ZH_SIMPLIFIED_CODE.into(),
                lid: "zh".into(),
                pack: "tinyasr-zh/v1/zh.tzf".into(),
            }],
            lid: "tinyasr-lid/v1/tinylid.bin".into(),
            vad: "tinyasr-vad/v1/silero_vad.onnx".into(),
        };
        let (_, version, _) = config.content_version().unwrap();
        let config_path = models_root
            .join(TINYASR_ID)
            .join(&version)
            .join(TINYASR_CONFIG_FILE);
        write_config_to_path(&config, &config_path).unwrap();
        assert!(read_config_from_path(&config_path).is_err());

        fs::remove_dir_all(&root).unwrap();
    }
}
