//! Theme library operations use the same platform paths as appearance settings.
use crate::ime_host::ImeHost;
use keytao_theme::theme_store::{
    self, ThemeAdjustments, ThemeExport, ThemeImportPreview, ThemeImportResult, ThemeSummary,
};
use std::path::{Path, PathBuf};

macro_rules! bundled_image {
    ($id:literal) => {
        (
            $id,
            include_bytes!(concat!(
                "../../keytao-theme/backgrounds/",
                $id,
                ".jpg"
            )),
        )
    };
}

const IMAGES: &[(&str, &[u8])] = &[
    bundled_image!("ridge-day"),
    bundled_image!("ridge-day-panel"),
    bundled_image!("ridge-night"),
    bundled_image!("ridge-night-panel"),
    bundled_image!("sky-day"),
    bundled_image!("sky-day-panel"),
    bundled_image!("sky-night"),
    bundled_image!("sky-night-panel"),
    bundled_image!("leaves-day"),
    bundled_image!("leaves-day-panel"),
    bundled_image!("leaves-night"),
    bundled_image!("leaves-night-panel"),
];

pub(crate) fn is_bundled_background(id: &str) -> bool {
    IMAGES.iter().any(|(name, _)| *name == id)
}

const LEGACY_PNG_KEPT: std::time::Duration = std::time::Duration::from_secs(7 * 24 * 60 * 60);

pub(crate) fn install_theme_backgrounds(theme_path: &Path) -> Result<(), String> {
    let directory = theme_path.with_file_name("theme-backgrounds");
    std::fs::create_dir_all(&directory).map_err(|error| error.to_string())?;
    if !std::fs::symlink_metadata(&directory).is_ok_and(|metadata| metadata.is_dir()) {
        return Err("Invalid theme background directory".into());
    }
    for &(id, bytes) in IMAGES {
        let path = directory.join(format!("{id}.jpg"));
        let mut needs_write = true;
        match std::fs::symlink_metadata(&path) {
            Ok(metadata) if !metadata.is_file() => {
                return Err("Invalid theme background file".into())
            }
            Ok(metadata) if metadata.len() == bytes.len() as u64 => {
                needs_write = false;
            }
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                return Err(error.to_string())
            }
            _ => (),
        }
        if needs_write {
            keytao_core::write_file_atomic(&path, bytes).map_err(|error| error.to_string())?;
        }
        // An input method of the previous version keeps running after an update and still reads
        // the PNG, so the old bundled file goes a week later. Other files are never touched.
        let settled = std::fs::metadata(&path)
            .and_then(|metadata| metadata.modified())
            .is_ok_and(|written| written.elapsed().is_ok_and(|age| age >= LEGACY_PNG_KEPT));
        let legacy = directory.join(format!("{id}.png"));
        if settled && std::fs::symlink_metadata(&legacy).is_ok_and(|metadata| metadata.is_file()) {
            let _ = std::fs::remove_file(&legacy);
        }
    }
    Ok(())
}

fn editor_platform() -> keytao_theme::editor::EditorPlatform {
    use keytao_theme::editor::EditorPlatform;
    match std::env::consts::OS {
        "macos" => EditorPlatform::Macos,
        "windows" => EditorPlatform::Windows,
        "android" => EditorPlatform::Android,
        "ios" => EditorPlatform::Ios,
        #[cfg(target_os = "linux")]
        "linux" => linux_editor_platform(
            &crate::ime_status::linux::active_ime_backends(),
            std::env::var_os("KEYTAO_IME_FORCE_OVERLAY").is_some(),
            std::env::var_os("DISPLAY").is_some(),
        ),
        #[cfg(not(target_os = "linux"))]
        "linux" => EditorPlatform::Linux,
        _ => EditorPlatform::Unsupported,
    }
}

#[cfg(any(target_os = "linux", test))]
fn linux_editor_platform(
    backends: &[String],
    force_overlay: bool,
    has_display: bool,
) -> keytao_theme::editor::EditorPlatform {
    use keytao_theme::editor::EditorPlatform;
    if !backends.is_empty()
        && backends
            .iter()
            .flat_map(|record| record.split(','))
            .all(|backend| {
                backend == "ibus"
                    // shortcut: ready records omit the IBus panel-owner probe; treat automatic overlays as system panels until renderer state is published.
                    || (backend == "ibus-engine" && !(force_overlay && has_display))
            })
    {
        EditorPlatform::LinuxKimpanel
    } else {
        EditorPlatform::Linux
    }
}

pub(crate) fn theme_path(host: &impl ImeHost) -> Result<PathBuf, String> {
    #[cfg(any(target_os = "android", target_os = "ios"))]
    return Ok(host.user_root()?.join("theme.yaml"));
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        let _ = host;
        keytao_theme::default_user_theme_path()
            .ok_or("Cannot determine keytao data directory".into())
    }
}

fn notify_mobile(host: &impl ImeHost, path: &Path) -> Result<(), String> {
    #[cfg(any(target_os = "android", target_os = "ios"))]
    host.write_reload_stamp(path.parent().ok_or("Missing theme directory")?)?;
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    let _ = (host, path);
    Ok(())
}

pub fn get_theme_library(host: impl ImeHost) -> Result<Vec<ThemeSummary>, String> {
    let path = theme_path(&host)?;
    if (path.is_file() || theme_store::has_adjustments_file(&path))
        && let Ok(true) = theme_store::refresh_current_theme(&path)
    {
        let _ = notify_mobile(&host, &path);
    }
    theme_store::list_themes(&path)
}

pub fn get_theme_editor(host: impl ImeHost) -> Result<String, String> {
    let path = theme_path(&host)?;
    if let Err(error) = install_theme_backgrounds(&path) {
        tracing::warn!(%error, "Could not install theme backgrounds");
    }
    theme_store::get_theme_editor(&path, editor_platform())
}

pub fn update_theme_editor(
    host: impl ImeHost,
    target: &str,
    path: &str,
    value_json: Option<&str>,
) -> Result<String, String> {
    let value = value_json
        .map(serde_json::from_str)
        .transpose()
        .map_err(|error| format!("Invalid theme edit JSON: {error}"))?;
    let theme_path = theme_path(&host)?;
    if path.ends_with(".backgroundImage")
        && value
            .as_ref()
            .and_then(serde_json::Value::as_str)
            .is_some_and(is_bundled_background)
    {
        install_theme_backgrounds(&theme_path)?;
    }
    let snapshot =
        theme_store::update_theme_editor(&theme_path, editor_platform(), target, path, value)?;
    notify_mobile(&host, &theme_path)?;
    Ok(snapshot)
}

pub fn set_theme_editor_color_scheme(
    host: impl ImeHost,
    color_scheme: Option<keytao_theme::UiColorScheme>,
) -> Result<String, String> {
    let theme_path = theme_path(&host)?;
    let snapshot =
        theme_store::set_theme_editor_color_scheme(&theme_path, editor_platform(), color_scheme)?;
    notify_mobile(&host, &theme_path)?;
    Ok(snapshot)
}

pub fn apply_theme(host: impl ImeHost, id: &str) -> Result<(), String> {
    let path = theme_path(&host)?;
    apply_theme_at(&path, id)?;
    notify_mobile(&host, &path)
}

pub fn apply_theme_at(theme_path: &Path, id: &str) -> Result<(), String> {
    if let Err(error) = install_theme_backgrounds(theme_path) {
        tracing::warn!(%error, "Could not install theme backgrounds");
    }
    theme_store::apply_theme(theme_path, id)
}

pub fn get_theme_adjustments(host: impl ImeHost) -> Result<ThemeAdjustments, String> {
    theme_store::get_theme_adjustments(&theme_path(&host)?)
}

pub fn clear_theme_adjustments(host: impl ImeHost, id: &str) -> Result<(), String> {
    let path = theme_path(&host)?;
    theme_store::clear_theme_adjustments(&path, id)?;
    notify_mobile(&host, &path)
}

pub fn set_theme_adjustment(
    host: impl ImeHost,
    key: &str,
    value_json: Option<&str>,
) -> Result<ThemeAdjustments, String> {
    let value = value_json
        .map(serde_json::from_str)
        .transpose()
        .map_err(|error| format!("Invalid theme adjustment JSON: {error}"))?;
    let path = theme_path(&host)?;
    let record = theme_store::set_theme_adjustment(&path, key, value)?;
    notify_mobile(&host, &path)?;
    Ok(record)
}

pub fn apply_synced_theme(
    host: impl ImeHost,
    theme_id: Option<&str>,
    adjustments_json: Option<&str>,
) -> Result<bool, String> {
    let path = theme_path(&host)?;
    if theme_id.is_some_and(|id| !id.trim().is_empty())
        && let Err(error) = install_theme_backgrounds(&path)
    {
        tracing::warn!(%error, "Could not install theme backgrounds");
    }
    let applied = theme_store::apply_synced_theme(&path, theme_id, adjustments_json)?;
    if applied {
        notify_mobile(&host, &path)?;
    }
    Ok(applied)
}

pub fn duplicate_theme(host: impl ImeHost, id: &str) -> Result<String, String> {
    theme_store::duplicate_theme(&theme_path(&host)?, id)
}

pub fn rename_theme(host: impl ImeHost, id: &str, name: &str) -> Result<(), String> {
    theme_store::rename_theme(&theme_path(&host)?, id, name)
}

pub fn delete_theme(host: impl ImeHost, id: &str) -> Result<(), String> {
    let path = theme_path(&host)?;
    theme_store::delete_theme(&path, id)?;
    notify_mobile(&host, &path)
}

pub fn export_theme(host: impl ImeHost, id: &str) -> Result<ThemeExport, String> {
    theme_store::export_theme(&theme_path(&host)?, id)
}

pub fn preview_theme_import(host: impl ImeHost, text: &str) -> Result<ThemeImportPreview, String> {
    theme_store::preview_theme_import(&theme_path(&host)?, text)
}

pub fn import_theme(
    host: impl ImeHost,
    text: &str,
    overwrite: bool,
) -> Result<ThemeImportResult, String> {
    let path = theme_path(&host)?;
    let result = theme_store::import_theme(&path, text, overwrite)?;
    if result.disposition == "overwritten" {
        notify_mobile(&host, &path)?;
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use keytao_theme::editor::EditorPlatform;

    #[test]
    fn bundled_backgrounds_are_installed_beside_the_theme_and_leave_custom_images_intact() {
        let root = tempfile::tempdir().unwrap();
        let theme = root.path().join("theme.yaml");
        install_theme_backgrounds(&theme).unwrap();
        let images = root.path().join("theme-backgrounds");
        for &(id, embedded) in IMAGES {
            let bytes = std::fs::read(images.join(format!("{id}.jpg"))).unwrap();
            assert_eq!(&bytes[..3], b"\xff\xd8\xff");
            assert_eq!(bytes.as_slice(), embedded);
            assert!(is_bundled_background(id));
        }
        // Retired pictures are no longer bundled, and existing files in theme-backgrounds stay.
        for retired in ["ink-mist", "tidal-blue", "dune-light"] {
            assert!(!is_bundled_background(retired));
        }
        let mut preset_images = std::collections::BTreeSet::new();
        for id in ["keytao.ridge", "keytao.sky", "keytao.leaves"] {
            let exported = theme_store::export_theme(&theme, id).unwrap();
            let source: serde_json::Value = serde_json::from_str(&exported.json).unwrap();
            for variant in ["light", "dark"] {
                let panel_id = source[variant]["pc"]["panel"]["backgroundImage"]
                    .as_str()
                    .unwrap();
                let kb_id = source[variant]["mobile"]["keyboard"]["backgroundImage"]
                    .as_str()
                    .unwrap();
                assert!(images.join(format!("{panel_id}.jpg")).is_file());
                assert!(images.join(format!("{kb_id}.jpg")).is_file());
                assert!(preset_images.insert(panel_id.to_owned()));
                assert!(preset_images.insert(kb_id.to_owned()));
            }
        }
        assert_eq!(preset_images.len(), 12);
        let custom = images.join("custom-image.png");
        let old_installed = images.join("ink-mist.png");
        let legacy_bundled = images.join("ridge-day.png");
        std::fs::write(&custom, b"personal").unwrap();
        std::fs::write(&old_installed, b"old-installed").unwrap();
        std::fs::write(&legacy_bundled, b"legacy-png").unwrap();
        std::fs::remove_file(images.join("ridge-day.jpg")).unwrap();
        install_theme_backgrounds(&theme).unwrap();
        assert!(images.join("ridge-day.jpg").is_file());
        assert!(legacy_bundled.is_file(), "a running input method of the old version needs it");
        std::fs::File::options()
            .write(true)
            .open(images.join("ridge-day.jpg"))
            .unwrap()
            .set_modified(std::time::SystemTime::now() - LEGACY_PNG_KEPT)
            .unwrap();
        install_theme_backgrounds(&theme).unwrap();
        assert!(!legacy_bundled.exists(), "the old bundled picture goes after a week");
        assert_eq!(std::fs::read(custom).unwrap(), b"personal");
        assert_eq!(std::fs::read(old_installed).unwrap(), b"old-installed");
    }

    #[test]
    fn linux_capabilities_disable_only_verified_system_panel_backends() {
        for records in [
            vec!["ibus"],
            vec!["ibus", "ibus"],
            vec!["ibus-engine"],
            vec!["ibus", "ibus-engine"],
        ] {
            let records: Vec<String> = records.into_iter().map(str::to_owned).collect();
            assert_eq!(
                linux_editor_platform(&records, false, true),
                EditorPlatform::LinuxKimpanel
            );
        }
        for records in [
            vec![],
            vec!["xim,ibus"],
            vec!["wayland", "ibus"],
            vec!["unknown"],
            vec![""],
            vec!["ibus,"],
        ] {
            let records: Vec<String> = records.into_iter().map(str::to_owned).collect();
            assert_eq!(
                linux_editor_platform(&records, false, true),
                EditorPlatform::Linux
            );
        }
        let engine = vec!["ibus-engine".to_owned()];
        assert_eq!(
            linux_editor_platform(&engine, true, true),
            EditorPlatform::Linux
        );
        assert_eq!(
            linux_editor_platform(&engine, true, false),
            EditorPlatform::LinuxKimpanel
        );
    }

    #[test]
    fn theme_library_adjustments_and_synced_theme_roundtrip() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("theme.yaml");
        apply_theme_at(&path, theme_store::BLANK_THEME_ID).unwrap();
        let rec = theme_store::set_theme_adjustment(
            &path,
            "accentColor",
            Some(serde_json::json!("#D87A32")),
        )
        .unwrap();
        assert_eq!(rec.accent_color.as_deref(), Some("#D87A32"));
        assert_eq!(
            theme_store::get_theme_adjustments(&path).unwrap().accent_color.as_deref(),
            Some("#D87A32")
        );
        assert!(!theme_store::apply_synced_theme(&path, Some("my.missing"), Some("{}")).unwrap());
        assert!(theme_store::apply_synced_theme(&path, Some(theme_store::BLANK_THEME_ID), Some("{}")).unwrap());
        assert!(theme_store::get_theme_adjustments(&path).unwrap().is_empty());
    }
}
