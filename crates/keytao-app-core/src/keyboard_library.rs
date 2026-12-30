//! Mobile keyboard profile library operations backed by `keytao-theme::keyboard_store`.

use crate::ime_host::ImeHost;
use keytao_theme::{
    keyboard_store::{
        self, KeyboardDocument, KeyboardExport, KeyboardImportPreview, KeyboardImportResult,
        KeyboardSummary, KeyboardVariantEditResult,
    },
    KeyboardProblem,
};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ActiveKeyboardStatus {
    pub id: String,
    pub variant: Option<String>,
    pub name: String,
    pub problem: Option<KeyboardProblem>,
}

pub(crate) fn keyboard_path(host: &impl ImeHost) -> Result<PathBuf, String> {
    #[cfg(any(target_os = "android", target_os = "ios"))]
    return Ok(host.user_root()?.join("keyboard.yaml"));
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        let _ = host;
        let theme_path = keytao_theme::default_user_theme_path()
            .ok_or("Cannot determine keytao data directory")?;
        Ok(theme_path
            .parent()
            .ok_or("Cannot determine keytao data directory")?
            .join("keyboard.yaml"))
    }
}

fn notify_mobile(host: &impl ImeHost, path: &Path) -> Result<(), String> {
    #[cfg(any(target_os = "android", target_os = "ios"))]
    host.write_reload_stamp(path.parent().ok_or("Missing keyboard directory")?)?;
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    let _ = (host, path);
    Ok(())
}

pub fn get_keyboard_library(host: impl ImeHost) -> Result<Vec<KeyboardSummary>, String> {
    let path = keyboard_path(&host)?;
    if let Ok(true) = keyboard_store::repair_and_complete_keyboards(&path) {
        let _ = notify_mobile(&host, &path);
    }
    keyboard_store::list_keyboards(&path)
}

pub fn get_active_keyboard_status(host: impl ImeHost) -> Result<ActiveKeyboardStatus, String> {
    let path = keyboard_path(&host)?;
    let resolved = keyboard_store::resolve_active_keyboard(&path);
    Ok(ActiveKeyboardStatus {
        id: resolved.id,
        variant: resolved.variant,
        name: resolved.name,
        problem: resolved.problem,
    })
}

pub fn apply_keyboard(host: impl ImeHost, id: &str) -> Result<KeyboardSummary, String> {
    let path = keyboard_path(&host)?;
    let summary = keyboard_store::apply_keyboard(&path, id)?;
    notify_mobile(&host, &path)?;
    Ok(summary)
}

pub fn delete_keyboard(host: impl ImeHost, id: &str) -> Result<(), String> {
    let path = keyboard_path(&host)?;
    keyboard_store::delete_keyboard(&path, id)?;
    notify_mobile(&host, &path)
}

pub fn export_keyboard(host: impl ImeHost, id: &str) -> Result<KeyboardExport, String> {
    keyboard_store::export_keyboard(&keyboard_path(&host)?, id)
}

pub fn preview_keyboard_import(
    host: impl ImeHost,
    text: &str,
) -> Result<KeyboardImportPreview, String> {
    keyboard_store::preview_keyboard_import(&keyboard_path(&host)?, text)
}

pub fn import_keyboard(
    host: impl ImeHost,
    text: &str,
    overwrite: bool,
) -> Result<KeyboardImportResult, String> {
    let path = keyboard_path(&host)?;
    let result = keyboard_store::import_keyboard(&path, text, overwrite)?;
    if result.disposition == "overwritten" {
        notify_mobile(&host, &path)?;
    }
    Ok(result)
}

pub fn recommended_keyboard_for_schema(
    host: impl ImeHost,
    schema_id: &str,
) -> Result<Option<KeyboardSummary>, String> {
    keyboard_store::recommended_keyboard_for_schema(&keyboard_path(&host)?, schema_id)
}

pub fn get_keyboard_document(host: impl ImeHost, id: &str) -> Result<KeyboardDocument, String> {
    keyboard_store::get_keyboard_document(&keyboard_path(&host)?, id)
}

pub fn save_keyboard_document(
    host: impl ImeHost,
    id: &str,
    layout_json: &str,
    apply: bool,
) -> Result<KeyboardSummary, String> {
    let path = keyboard_path(&host)?;
    let summary = keyboard_store::save_keyboard_document(&path, id, layout_json, apply)?;
    if summary.current {
        notify_mobile(&host, &path)?;
    }
    Ok(summary)
}

pub fn duplicate_keyboard(
    host: impl ImeHost,
    id: &str,
    new_name: Option<&str>,
) -> Result<KeyboardSummary, String> {
    keyboard_store::duplicate_keyboard(&keyboard_path(&host)?, id, new_name)
}

pub fn rename_keyboard(
    host: impl ImeHost,
    id: &str,
    new_name: &str,
) -> Result<KeyboardSummary, String> {
    let path = keyboard_path(&host)?;
    let summary = keyboard_store::rename_keyboard(&path, id, new_name)?;
    if summary.current {
        notify_mobile(&host, &path)?;
    }
    Ok(summary)
}

pub fn add_keyboard_variant(
    host: impl ImeHost,
    source_id: &str,
    name: &str,
    main_variant_name: Option<&str>,
    apply: bool,
) -> Result<KeyboardVariantEditResult, String> {
    let path = keyboard_path(&host)?;
    let result =
        keyboard_store::add_keyboard_variant(&path, source_id, name, main_variant_name, apply)?;
    if result.compiled_changed {
        notify_mobile(&host, &path)?;
    }
    Ok(result)
}

pub fn rename_keyboard_variant(
    host: impl ImeHost,
    id: &str,
    new_name: &str,
) -> Result<KeyboardVariantEditResult, String> {
    let path = keyboard_path(&host)?;
    let result = keyboard_store::rename_keyboard_variant(&path, id, new_name)?;
    if result.compiled_changed {
        notify_mobile(&host, &path)?;
    }
    Ok(result)
}

pub fn delete_keyboard_variant(
    host: impl ImeHost,
    id: &str,
) -> Result<KeyboardVariantEditResult, String> {
    let path = keyboard_path(&host)?;
    let result = keyboard_store::delete_keyboard_variant(&path, id)?;
    if result.compiled_changed {
        notify_mobile(&host, &path)?;
    }
    Ok(result)
}
