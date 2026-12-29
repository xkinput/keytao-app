//! Storage location and installed-record reader for offline speech recognition models.
//!
//! Speech models are NOT Rime data: they live outside the Rime user root so
//! deployment, Rime/WebDAV sync, migration backup, package export, and orphan
//! cleanup never touch them. Each version occupies its own directory, and a
//! small JSON record beside it is written last so a partial download is never
//! seen as installed.

use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::Read,
    path::{Path, PathBuf},
};

pub const SPEECH_MODELS_DIR: &str = "speech-models";
pub const INSTALLED_MANIFEST_FILE: &str = "installed.json";
pub const SENSEVOICE_SMALL_ID: &str = "sensevoice-small";
pub const SENSEVOICE_SMALL_FORMAT: &str = "sensevoice-small-1";
pub const SENSEVOICE_SMALL_FILE: &str = "sensevoice-small-q8.gguf";
pub const TINYASR_ID: &str = crate::tinyasr::TINYASR_ID;
pub const TINYASR_CONFIG_FORMAT: &str = crate::tinyasr::TINYASR_CONFIG_FORMAT;
pub const TINYASR_CONFIG_FILE: &str = crate::tinyasr::TINYASR_CONFIG_FILE;

const MAX_MANIFEST_BYTES: u64 = 64 * 1024;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InstalledSpeechModelManifest {
    pub version: String,
    pub dir: String,
    pub file_name: String,
    pub size: u64,
    pub sha256: String,
    pub format: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InstalledSpeechModel {
    pub version: String,
    pub dir: String,
    pub file_name: String,
    pub size: u64,
    pub sha256: String,
    pub format: String,
    pub model_path: PathBuf,
}

/// Returns the speech-models root folder inside the App's data directory for
/// the current target platform.
///
/// - macOS:   `~/Library/Application Support/ink.rea.keytao-app/speech-models`
/// - Windows: `%LOCALAPPDATA%\ink.rea.keytao-app\speech-models`
/// - Linux:   `${XDG_DATA_HOME:-~/.local/share}/ink.rea.keytao-app/speech-models`
/// - Android: `<context.dataDir>/no_backup/speech-models` (shared by App and IME, excluded from Android Auto Backup)
/// - iOS:     `<AppGroup>/speech-models` (via [`models_dir_for_ios_user_root`])
pub fn models_dir(app_data_dir: &Path) -> PathBuf {
    #[cfg(target_os = "android")]
    {
        app_data_dir.join("no_backup").join(SPEECH_MODELS_DIR)
    }
    #[cfg(not(target_os = "android"))]
    {
        app_data_dir.join(SPEECH_MODELS_DIR)
    }
}

/// Android speech-models root inside `context.dataDir` (`no_backup/speech-models`).
pub fn android_models_dir(app_data_dir: &Path) -> PathBuf {
    app_data_dir.join("no_backup").join(SPEECH_MODELS_DIR)
}

/// iOS speech-models root beside the Rime `keytao/` folder inside the App Group container.
pub fn ios_models_dir(user_root: &Path) -> PathBuf {
    user_root
        .parent()
        .unwrap_or(user_root)
        .join(SPEECH_MODELS_DIR)
}

/// Default speech-models root on desktop platforms, shared by the App and IME processes.
pub fn default_models_dir() -> Option<PathBuf> {
    #[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
    {
        dirs::data_local_dir().map(|root| root.join("ink.rea.keytao-app").join(SPEECH_MODELS_DIR))
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    {
        None
    }
}

/// Resolves the desktop speech-models root from a Rime control root.
pub fn models_dir_for_control_root(control_root: &Path) -> Option<PathBuf> {
    crate::RuntimeDirs::app_data_root(control_root).map(|root| root.join(SPEECH_MODELS_DIR))
}

pub fn is_safe_segment(segment: &str) -> bool {
    !segment.is_empty()
        && segment.len() <= 128
        && !segment.starts_with('.')
        && !segment.contains("..")
        && segment.bytes().all(|byte| {
            byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.')
        })
}

pub fn is_valid_sha256(hex: &str) -> bool {
    hex.len() == 64 && hex.bytes().all(|byte| byte.is_ascii_hexdigit())
}

/// Returns `<models_root>/<model_id>` if `model_id` is a safe single path segment.
pub fn model_dir(models_root: &Path, model_id: &str) -> Option<PathBuf> {
    is_safe_segment(model_id).then(|| models_root.join(model_id))
}

/// Returns `<models_root>/<model_id>/installed.json`.
pub fn manifest_path(models_root: &Path, model_id: &str) -> Option<PathBuf> {
    model_dir(models_root, model_id).map(|dir| dir.join(INSTALLED_MANIFEST_FILE))
}

/// Returns `<models_root>/<model_id>/<dir_name>` if both segments are safe.
pub fn version_dir(models_root: &Path, model_id: &str, dir_name: &str) -> Option<PathBuf> {
    is_safe_segment(dir_name)
        .then(|| model_dir(models_root, model_id).map(|dir| dir.join(dir_name)))
        .flatten()
}

/// Reads and verifies the installed record for `model_id` under `models_root`.
///
/// Returns `None` if `installed.json` is absent, malformed, uses an unexpected
/// format, points to a symlink or missing file, or if the file size does not
/// match the recorded byte size.
pub fn read_installed(models_root: &Path, model_id: &str) -> Option<InstalledSpeechModel> {
    read_installed_for(models_root, model_id, crate::tinyasr::LANGUAGES)
}

/// Reads and verifies the installed record for `model_id` under `models_root`,
/// validating any TinyASR config or pack against `table`.
pub fn read_installed_for(
    models_root: &Path,
    model_id: &str,
    table: &[crate::tinyasr::TinyAsrLanguage],
) -> Option<InstalledSpeechModel> {
    let manifest_file = manifest_path(models_root, model_id)?;
    let mut prev_bytes: Option<Vec<u8>> = None;
    // An update replaces the record and then deletes the old folder: look again when the record
    // has changed since it was read.
    for _ in 0..4 {
        let meta = fs::symlink_metadata(&manifest_file).ok()?;
        if !meta.is_file() || meta.file_type().is_symlink() || meta.len() > MAX_MANIFEST_BYTES {
            return None;
        }
        let mut bytes = Vec::new();
        fs::File::open(&manifest_file)
            .ok()?
            .take(MAX_MANIFEST_BYTES + 1)
            .read_to_end(&mut bytes)
            .ok()?;
        if bytes.len() as u64 > MAX_MANIFEST_BYTES {
            return None;
        }
        if prev_bytes.as_deref() == Some(bytes.as_slice()) {
            return None;
        }
        if let Some(installed) = verify_installed_manifest(models_root, model_id, table, &bytes) {
            return Some(installed);
        }
        prev_bytes = Some(bytes);
    }
    None
}

fn verify_installed_manifest(
    models_root: &Path,
    model_id: &str,
    table: &[crate::tinyasr::TinyAsrLanguage],
    bytes: &[u8],
) -> Option<InstalledSpeechModel> {
    let record: InstalledSpeechModelManifest = serde_json::from_slice(bytes).ok()?;
    if record.version.trim().is_empty()
        || !is_safe_segment(&record.dir)
        || !is_safe_segment(&record.file_name)
        || record.size == 0
        || !is_valid_sha256(&record.sha256)
    {
        return None;
    }
    if model_id == SENSEVOICE_SMALL_ID {
        if record.format != SENSEVOICE_SMALL_FORMAT {
            return None;
        }
    } else if model_id == TINYASR_ID {
        if record.format != TINYASR_CONFIG_FORMAT {
            return None;
        }
    } else if model_id == crate::tinyasr::TINYASR_LID_ID {
        if record.format != crate::tinyasr::TINYASR_LID_FORMAT {
            return None;
        }
    } else if model_id == crate::tinyasr::TINYASR_VAD_ID {
        if record.format != crate::tinyasr::TINYASR_VAD_FORMAT {
            return None;
        }
    } else if let Some(pack) = model_id.strip_prefix("tinyasr-") {
        if !crate::tinyasr::is_known_pack_in(table, pack)
            || record.format != crate::tinyasr::TINYASR_PACK_FORMAT
        {
            return None;
        }
    } else if record.format.trim().is_empty() {
        return None;
    }
    let version_folder = version_dir(models_root, model_id, &record.dir)?;
    let dir_meta = fs::symlink_metadata(&version_folder).ok()?;
    if !dir_meta.is_dir() || dir_meta.file_type().is_symlink() {
        return None;
    }
    let model_path = version_folder.join(&record.file_name);
    let file_meta = fs::symlink_metadata(&model_path).ok()?;
    if !file_meta.is_file()
        || file_meta.file_type().is_symlink()
        || file_meta.len() != record.size
    {
        return None;
    }
    if model_id == TINYASR_ID
        && crate::tinyasr::read_config_from_path_for(&model_path, table).is_err()
    {
        return None;
    }
    Some(InstalledSpeechModel {
        version: record.version,
        dir: record.dir,
        file_name: record.file_name,
        size: record.size,
        sha256: record.sha256,
        format: record.format,
        model_path,
    })
}

/// Reads the installed offline speech model for the engine selected in `control_root`.
/// Returns `None` when the selected engine is `System` or when that engine's own model
/// is not installed; SenseVoice and TinyASR never stand in for one another.
pub fn read_selected(
    models_root: &Path,
    control_root: &Path,
    platform: crate::ai_shortcuts::AiShortcutPlatform,
) -> Option<InstalledSpeechModel> {
    let engine = crate::ai_shortcuts::read_voice_engine_for_platform(control_root, platform);
    let model_id = engine.offline_model_id()?;
    read_installed(models_root, model_id)
}

/// Reads the installed model from the default desktop speech-models folder.
pub fn read_default_installed(model_id: &str) -> Option<InstalledSpeechModel> {
    read_installed(&default_models_dir()?, model_id)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_root(label: &str) -> PathBuf {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "keytao-speech-models-{label}-{}-{now}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn read_installed_requires_manifest_and_exact_regular_file() {
        let root = temp_root("installed");
        let models_root = models_dir(&root);
        let dir_name = "2026-06-21-4ae45c94";
        let version_folder = version_dir(&models_root, SENSEVOICE_SMALL_ID, dir_name).unwrap();
        fs::create_dir_all(&version_folder).unwrap();
        let file_path = version_folder.join(SENSEVOICE_SMALL_FILE);
        fs::write(&file_path, b"model-payload").unwrap();

        // Without installed.json a partial download is never seen as installed.
        assert_eq!(read_installed(&models_root, SENSEVOICE_SMALL_ID), None);

        let manifest = InstalledSpeechModelManifest {
            version: "2026-06-21-4ae45c94".into(),
            dir: dir_name.into(),
            file_name: SENSEVOICE_SMALL_FILE.into(),
            size: 13,
            sha256: "a".repeat(64),
            format: SENSEVOICE_SMALL_FORMAT.into(),
        };
        let manifest_file = manifest_path(&models_root, SENSEVOICE_SMALL_ID).unwrap();
        fs::write(&manifest_file, serde_json::to_vec(&manifest).unwrap()).unwrap();

        let installed = read_installed(&models_root, SENSEVOICE_SMALL_ID).unwrap();
        assert_eq!(installed.version, "2026-06-21-4ae45c94");
        assert_eq!(installed.size, 13);
        assert_eq!(installed.model_path, file_path);

        // Wrong file size is rejected.
        fs::write(&file_path, b"short").unwrap();
        assert_eq!(read_installed(&models_root, SENSEVOICE_SMALL_ID), None);

        // Wrong format is rejected.
        fs::write(&file_path, b"model-payload").unwrap();
        let foreign = InstalledSpeechModelManifest {
            format: "sensevoice-small-2".into(),
            ..manifest
        };
        fs::write(&manifest_file, serde_json::to_vec(&foreign).unwrap()).unwrap();
        assert_eq!(read_installed(&models_root, SENSEVOICE_SMALL_ID), None);

        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn platform_paths_stay_outside_rime_user_root() {
        let app_data = Path::new("/data/user/0/ink.rea.keytao_app");
        assert_eq!(
            android_models_dir(app_data),
            PathBuf::from("/data/user/0/ink.rea.keytao_app/no_backup/speech-models")
        );
        let ios_user_root = Path::new("/private/var/mobile/Containers/Shared/AppGroup/ABC/keytao");
        assert_eq!(
            ios_models_dir(ios_user_root),
            PathBuf::from("/private/var/mobile/Containers/Shared/AppGroup/ABC/speech-models")
        );
        #[cfg(any(target_os = "macos", target_os = "windows", target_os = "linux"))]
        {
            let default_dir = default_models_dir().unwrap();
            let rime_root = crate::default_user_data_dir().unwrap();
            assert!(!default_dir.starts_with(&rime_root));
            assert!(default_dir.ends_with(Path::new("ink.rea.keytao-app").join(SPEECH_MODELS_DIR)));
        }
    }

    #[test]
    fn unsafe_segments_are_rejected() {
        let root = Path::new("/tmp/models");
        assert!(model_dir(root, "../escape").is_none());
        assert!(model_dir(root, ".hidden").is_none());
        assert!(version_dir(root, SENSEVOICE_SMALL_ID, "a/b").is_none());
        assert!(version_dir(root, SENSEVOICE_SMALL_ID, "..").is_none());
    }

    #[test]
    fn read_selected_and_read_installed_handle_tinyasr_without_cross_fallback() {
        use crate::ai_shortcuts::{
            AiShortcutPlatform, VoiceEngine, write_voice_engine_for_platform,
        };
        use crate::tinyasr::{
            TINYASR_LID_FILE, TINYASR_LID_FORMAT, TINYASR_LID_ID, TINYASR_PACK_FORMAT,
            TINYASR_VAD_FILE, TINYASR_VAD_FORMAT, TINYASR_VAD_ID, TinyAsrConfig,
            TinyAsrConfigLanguage, ZH_SIMPLIFIED_CODE, write_config_to_path,
        };

        assert_eq!(VoiceEngine::System.offline_model_id(), None);
        assert_eq!(
            VoiceEngine::SenseVoice.offline_model_id(),
            Some(SENSEVOICE_SMALL_ID)
        );
        assert_eq!(VoiceEngine::TinyAsr.offline_model_id(), Some(TINYASR_ID));
        assert_eq!(VoiceEngine::TinyAsr.as_str(), "tinyasr");
        for platform in [
            AiShortcutPlatform::MacOs,
            AiShortcutPlatform::Windows,
            AiShortcutPlatform::Linux,
            AiShortcutPlatform::Unsupported,
        ] {
            assert_eq!(
                VoiceEngine::TinyAsr.normalize_for_platform(platform),
                VoiceEngine::TinyAsr
            );
            assert_eq!(
                VoiceEngine::from_setting("tinyasr", platform),
                VoiceEngine::TinyAsr
            );
        }

        let root = temp_root("selected");
        let models_root = models_dir(&root);
        let control_root = root.join("rime");
        fs::create_dir_all(&control_root).unwrap();

        // Install SenseVoice only.
        let sv_dir = version_dir(&models_root, SENSEVOICE_SMALL_ID, "v1").unwrap();
        fs::create_dir_all(&sv_dir).unwrap();
        fs::write(sv_dir.join(SENSEVOICE_SMALL_FILE), b"sv-bytes").unwrap();
        fs::write(
            manifest_path(&models_root, SENSEVOICE_SMALL_ID).unwrap(),
            serde_json::to_vec(&InstalledSpeechModelManifest {
                version: "v1".into(),
                dir: "v1".into(),
                file_name: SENSEVOICE_SMALL_FILE.into(),
                size: 8,
                sha256: "a".repeat(64),
                format: SENSEVOICE_SMALL_FORMAT.into(),
            })
            .unwrap(),
        )
        .unwrap();

        // Selecting TinyASR must NOT fall back to installed SenseVoice.
        write_voice_engine_for_platform(&control_root, AiShortcutPlatform::MacOs, VoiceEngine::TinyAsr)
            .unwrap();
        assert_eq!(
            read_selected(&models_root, &control_root, AiShortcutPlatform::MacOs),
            None
        );

        // Install TinyASR pack, lid, vad, and config.
        let zh_dir = version_dir(&models_root, "tinyasr-zh", "p1").unwrap();
        let lid_dir = version_dir(&models_root, TINYASR_LID_ID, "l1").unwrap();
        let vad_dir = version_dir(&models_root, TINYASR_VAD_ID, "d1").unwrap();
        fs::create_dir_all(&zh_dir).unwrap();
        fs::create_dir_all(&lid_dir).unwrap();
        fs::create_dir_all(&vad_dir).unwrap();
        fs::write(zh_dir.join("zh.tzf"), b"zh-pack").unwrap();
        fs::write(lid_dir.join(TINYASR_LID_FILE), b"lid").unwrap();
        fs::write(vad_dir.join(TINYASR_VAD_FILE), b"vad").unwrap();
        for (id, dir, file, size, format) in [
            ("tinyasr-zh", "p1", "zh.tzf", 7u64, TINYASR_PACK_FORMAT),
            (TINYASR_LID_ID, "l1", TINYASR_LID_FILE, 3, TINYASR_LID_FORMAT),
            (TINYASR_VAD_ID, "d1", TINYASR_VAD_FILE, 3, TINYASR_VAD_FORMAT),
        ] {
            fs::write(
                manifest_path(&models_root, id).unwrap(),
                serde_json::to_vec(&InstalledSpeechModelManifest {
                    version: dir.into(),
                    dir: dir.into(),
                    file_name: file.into(),
                    size,
                    sha256: "b".repeat(64),
                    format: format.into(),
                })
                .unwrap(),
            )
            .unwrap();
            assert!(read_installed(&models_root, id).is_some(), "{id}");
        }

        let cfg = TinyAsrConfig {
            format: TINYASR_CONFIG_FORMAT.into(),
            languages: vec![TinyAsrConfigLanguage {
                id: "zh".into(),
                code: ZH_SIMPLIFIED_CODE.into(),
                lid: "zh".into(),
                pack: "tinyasr-zh/p1/zh.tzf".into(),
            }],
            lid: format!("{TINYASR_LID_ID}/l1/{TINYASR_LID_FILE}"),
            vad: format!("{TINYASR_VAD_ID}/d1/{TINYASR_VAD_FILE}"),
        };
        let (bytes, version, sha256) = cfg.content_version().unwrap();
        let cfg_dir = version_dir(&models_root, TINYASR_ID, &version).unwrap();
        fs::create_dir_all(&cfg_dir).unwrap();
        write_config_to_path(&cfg, &cfg_dir.join(TINYASR_CONFIG_FILE)).unwrap();
        fs::write(
            manifest_path(&models_root, TINYASR_ID).unwrap(),
            serde_json::to_vec(&InstalledSpeechModelManifest {
                version: version.clone(),
                dir: version.clone(),
                file_name: TINYASR_CONFIG_FILE.into(),
                size: bytes.len() as u64,
                sha256,
                format: TINYASR_CONFIG_FORMAT.into(),
            })
            .unwrap(),
        )
        .unwrap();

        let selected = read_selected(&models_root, &control_root, AiShortcutPlatform::MacOs)
            .expect("TinyASR config should be selected");
        assert_eq!(selected.version, version);
        assert_eq!(selected.format, TINYASR_CONFIG_FORMAT);

        // System on macOS returns None even when both offline models are installed.
        write_voice_engine_for_platform(&control_root, AiShortcutPlatform::MacOs, VoiceEngine::System)
            .unwrap();
        assert_eq!(
            read_selected(&models_root, &control_root, AiShortcutPlatform::MacOs),
            None
        );

        // Selecting SenseVoice returns SenseVoice, not TinyASR.
        write_voice_engine_for_platform(
            &control_root,
            AiShortcutPlatform::Windows,
            VoiceEngine::SenseVoice,
        )
        .unwrap();
        let sv = read_selected(&models_root, &control_root, AiShortcutPlatform::Windows).unwrap();
        assert_eq!(sv.format, SENSEVOICE_SMALL_FORMAT);

        // Removing SenseVoice must not fall back to TinyASR.
        fs::remove_file(manifest_path(&models_root, SENSEVOICE_SMALL_ID).unwrap()).unwrap();
        assert_eq!(
            read_selected(&models_root, &control_root, AiShortcutPlatform::Windows),
            None
        );

        fs::remove_dir_all(&root).unwrap();
    }
}
