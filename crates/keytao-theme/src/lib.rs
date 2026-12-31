//! Shared KeyTao IME theme language.
//!
//! This crate owns the cross-platform theme schema, default values, merge rules,
//! and view models. Platform frontends render the resolved model with their own
//! native UI stack.
//!
//! The shared theme covers desktop candidates, mode hints and mobile appearance.
//! Mobile layout and geometry live in [`mobile_layout`], resolved separately
//! from `keyboard.yaml`; v3 theme sources compile to backward-compatible v2.

pub mod ai_card;
mod default_look;
pub mod editor;
#[path = "../../keytao-core/src/file_lock.rs"]
mod file_lock;
pub mod font_resolution;
pub mod keyboard_store;
pub mod material_you;
pub mod mobile_layout;
pub mod mobile_theme;
pub mod panel_hit;
pub mod share;
pub mod source;
pub mod text_metrics;
pub mod theme_store;
pub mod voice_bar;
pub use source::THEME_SOURCE_VERSION;

use serde::{Deserialize, Deserializer, Serialize};
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};

/// Compatibility aliases for call sites that still use the pre-split names.
/// New code should use the [`mobile_layout`] module directly.
pub use keyboard_store::{resolve_active_keyboard, ResolvedActiveKeyboard};
pub use mobile_layout::{
    default_mobile_layout_yaml as default_keyboard_yaml,
    mobile_layout_json as resolved_keyboard_json,
    resolve_mobile_layout_from_paths as resolve_keyboard_from_paths,
    KeyboardProblem, MobileLayout as KeyboardTheme,
};

pub const THEME_SCHEMA_VERSION: u32 = 2;

/// Generates a 10-hex-character (40-bit) OS-seeded random token for globally
/// unique user theme and keyboard IDs without adding crate dependencies.
pub(crate) fn random_id_token() -> String {
    use sha2::{Digest, Sha256};
    use std::{
        collections::hash_map::RandomState,
        hash::BuildHasher,
        time::{SystemTime, UNIX_EPOCH},
    };
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let mut hasher = Sha256::new();
    hasher.update(RandomState::new().hash_one(seq).to_le_bytes());
    hasher.update(RandomState::new().hash_one(now).to_le_bytes());
    hasher.update(std::process::id().to_le_bytes());
    hasher.update(seq.to_le_bytes());
    hasher.update(now.to_le_bytes());
    let digest = hasher.finalize();
    format!(
        "{:02x}{:02x}{:02x}{:02x}{:02x}",
        digest[0], digest[1], digest[2], digest[3], digest[4]
    )
}

/// Shared copy-name numbering (`"Foo 2"`, `"Foo 3"`, …) used by both theme and keyboard stores.
pub(crate) fn next_numbered_copy_name(
    existing: &std::collections::HashSet<&str>,
    original_name: &str,
    max_graphemes: Option<usize>,
) -> String {
    use unicode_segmentation::UnicodeSegmentation;
    let trimmed = original_name
        .trim()
        .trim_end_matches("（副本）")
        .trim_end_matches(" (copy)")
        .trim_end();
    let stripped = trimmed
        .rsplit_once(' ')
        .filter(|(prefix, suffix)| {
            !prefix.is_empty()
                && !suffix.is_empty()
                && suffix.bytes().all(|b| b.is_ascii_digit())
                && suffix.parse::<u64>().is_ok_and(|n| n >= 2)
        })
        .map(|(prefix, _)| prefix.trim_end())
        .unwrap_or(trimmed);
    let base = if stripped.is_empty() {
        original_name.trim()
    } else {
        stripped
    };
    for n in 2u64.. {
        let suffix = format!(" {n}");
        let prefix = match max_graphemes {
            Some(limit) => {
                let max_base = limit.saturating_sub(suffix.len());
                let truncated: String = base.graphemes(true).take(max_base).collect();
                truncated.trim_end().to_owned()
            }
            None => base.to_owned(),
        };
        let candidate = format!("{prefix}{suffix}");
        if !existing.contains(candidate.as_str()) {
            return candidate;
        }
    }
    unreachable!()
}
pub const DEFAULT_THEME_YAML: &str = include_str!("../default-theme.yaml");
pub const MIN_CANDIDATE_FONT_SIZE: f32 = 10.0;
pub const MAX_CANDIDATE_FONT_SIZE: f32 = 36.0;
pub const MIN_CANDIDATE_PANEL_MAX_WIDTH: f32 = 240.0;
pub const MAX_CANDIDATE_PANEL_MAX_WIDTH: f32 = 2400.0;
pub const DEFAULT_CANDIDATE_PANEL_MAX_WIDTH: f32 = 640.0;
// The shadow of a panel is part of its window, so its size stays bounded.
const MAX_SHADOW_OFFSET: f32 = 16.0;
const MAX_SHADOW_BLUR: f32 = 32.0;
const IME_UI_RADIUS_CHANGED: u8 = 1;
const IME_UI_BACKGROUND_CHANGED: u8 = 2;
const IME_UI_ORIENTATION_CHANGED: u8 = 4;
const IME_UI_FONT_SIZE_CHANGED: u8 = 8;

/// Update the active v3 source, then atomically compile its v2 `theme.yaml`.
/// Local UI settings stay in the compiled document and are never shared.
/// An omitted accent preserves the existing override, including its absence.
pub fn write_ime_ui_settings_to_path(
    theme_path: &Path,
    color_scheme: UiColorScheme,
    orientation: PanelOrientation,
    accent_color: Option<String>,
    font_size: f32,
    corner_radius: Option<f32>,
    background_color: String,
) -> Result<(), String> {
    write_ime_ui_settings_to_path_with_changes(
        theme_path,
        color_scheme,
        orientation,
        accent_color,
        font_size,
        corner_radius,
        background_color,
        None,
    )
}

/// A supplied mask identifies the App controls explicitly changed by the user.
/// Bits 0–3 are corner radius, background color, orientation, and font size.
pub fn write_ime_ui_settings_to_path_with_changes(
    theme_path: &Path,
    color_scheme: UiColorScheme,
    orientation: PanelOrientation,
    accent_color: Option<String>,
    font_size: f32,
    corner_radius: Option<f32>,
    background_color: String,
    changed_fields: Option<u8>,
) -> Result<(), String> {
    let accent_color = match accent_color {
        Some(value) if value.trim().is_empty() => Some(String::new()),
        Some(value) => Some(normalize_hex_color(&value)?),
        None => None,
    };
    let font_size = normalize_candidate_font_size(font_size)?;
    let corner_radius = corner_radius.map(normalize_corner_radius).transpose()?;
    let background_color = normalize_background_color(&background_color)?;
    theme_store::write_source_settings(
        theme_path,
        color_scheme,
        accent_color,
        Some(corner_radius),
        Some(background_color),
        Some(orientation),
        Some(font_size),
        changed_fields,
    )
}

/// Atomically update the mobile keyboard's color scheme and, when supplied,
/// its source accent. `None` preserves it; an empty string removes it.
pub fn write_theme_ui_to_path(
    theme_path: &Path,
    color_scheme: UiColorScheme,
    accent_color: Option<String>,
) -> Result<(), String> {
    write_theme_appearance_to_path(theme_path, color_scheme, accent_color, None, None)
}

/// Update appearance while preserving omitted values. `Some(None)` removes the
/// radius override; an empty color string removes that color override.
pub fn write_theme_appearance_to_path(
    theme_path: &Path,
    color_scheme: UiColorScheme,
    accent_color: Option<String>,
    corner_radius: Option<Option<f32>>,
    background_color: Option<String>,
) -> Result<(), String> {
    let accent_color = match accent_color {
        Some(value) if value.trim().is_empty() => Some(String::new()),
        Some(value) => Some(normalize_hex_color(&value)?),
        None => None,
    };
    let corner_radius = corner_radius
        .map(|value| value.map(normalize_corner_radius).transpose())
        .transpose()?;
    let background_color = background_color
        .map(|value| normalize_background_color(&value))
        .transpose()?;
    theme_store::write_source_settings(
        theme_path,
        color_scheme,
        accent_color,
        corner_radius,
        background_color,
        None,
        None,
        Some(IME_UI_RADIUS_CHANGED | IME_UI_BACKGROUND_CHANGED),
    )
}

fn normalize_hex_color(value: &str) -> Result<String, String> {
    let hex = value.trim().strip_prefix('#').unwrap_or(value.trim());
    if hex.len() != 6 || !hex.chars().all(|ch| ch.is_ascii_hexdigit()) {
        return Err("主题色必须是 #RRGGBB 格式".into());
    }
    Ok(format!("#{}", hex.to_ascii_uppercase()))
}

fn normalize_candidate_font_size(value: f32) -> Result<f32, String> {
    if !value.is_finite() {
        return Err("候选字号必须是有效数字".into());
    }
    Ok(value.clamp(MIN_CANDIDATE_FONT_SIZE, MAX_CANDIDATE_FONT_SIZE))
}

fn normalize_corner_radius(value: f32) -> Result<f32, String> {
    if !value.is_finite() {
        return Err("圆角必须是有效数字".into());
    }
    Ok(value.clamp(0.0, 28.0))
}

pub fn normalize_candidate_panel_max_width(value: f32) -> Result<f32, String> {
    if !value.is_finite() {
        return Err("候选条最大宽度必须是有效数字".into());
    }
    Ok(value
        .round()
        .clamp(MIN_CANDIDATE_PANEL_MAX_WIDTH, MAX_CANDIDATE_PANEL_MAX_WIDTH))
}

fn normalize_background_color(value: &str) -> Result<String, String> {
    if value.trim().is_empty() {
        Ok(String::new())
    } else {
        normalize_hex_color(value)
    }
}

const WINDOWS_REPLACE_DELAYS_MS: [u64; 7] = [10, 20, 40, 80, 160, 320, 370];

fn is_windows_transient_replace_error(error: &std::io::Error) -> bool {
    matches!(error.raw_os_error(), Some(5 | 32 | 33))
}

fn retry_replace_with<T>(
    mut action: impl FnMut() -> std::io::Result<T>,
    mut sleep: impl FnMut(Duration),
    windows: bool,
) -> std::io::Result<T> {
    let mut delays = WINDOWS_REPLACE_DELAYS_MS.into_iter();
    loop {
        match action() {
            Err(error) if windows && is_windows_transient_replace_error(&error) => {
                if let Some(delay) = delays.next() {
                    sleep(Duration::from_millis(delay));
                } else {
                    return Err(error);
                }
            }
            result => return result,
        }
    }
}

fn retry_windows_replace<T>(action: impl FnMut() -> std::io::Result<T>) -> std::io::Result<T> {
    retry_replace_with(action, std::thread::sleep, cfg!(windows))
}

fn stage_temp_file_with(
    path: &Path,
    content: &[u8],
    on_open: impl FnOnce(&fs::File),
    remove_temp: impl FnOnce(&Path) -> std::io::Result<()>,
) -> std::io::Result<PathBuf> {
    static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);
    let dir = path
        .parent()
        .filter(|dir| !dir.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(dir)?;
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("theme");
    let temporary = dir.join(format!(
        ".{name}.{}.{}.tmp",
        std::process::id(),
        TEMP_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let write_outcome = {
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temporary)?;
        on_open(&file);
        file.write_all(content)?;
        file.sync_all()
        // `file` drops (closes) here before rename or temporary-file removal.
    };
    if let Err(err) = write_outcome {
        let _ = remove_temp(&temporary);
        return Err(err);
    }
    Ok(temporary)
}

fn remove_temp_file(tmp: &Path) -> std::io::Result<()> {
    retry_windows_replace(|| match fs::remove_file(tmp) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        other => other,
    })
}

fn rename_temp_file(tmp: &Path, dst: &Path) -> std::io::Result<()> {
    #[cfg(test)]
    atomic_write_faults::before_rename(dst)?;
    retry_windows_replace(|| fs::rename(tmp, dst))
}

fn stage_temp_file(path: &Path, content: &[u8]) -> std::io::Result<PathBuf> {
    #[cfg(test)]
    atomic_write_faults::before_write(path, content.len())?;
    stage_temp_file_with(path, content, |_| {}, remove_temp_file)
}

fn write_file_atomic_with(
    path: &Path,
    content: &[u8],
    on_open: impl FnOnce(&fs::File),
    rename: impl FnOnce(&Path, &Path) -> std::io::Result<()>,
    mut remove_temp: impl FnMut(&Path) -> std::io::Result<()>,
) -> std::io::Result<()> {
    let temporary = stage_temp_file_with(path, content, on_open, &mut remove_temp)?;
    let outcome = rename(&temporary, path);
    if outcome.is_err() {
        let _ = remove_temp(&temporary);
    }
    outcome
}

#[cfg(test)]
pub(crate) mod atomic_write_faults {
    use std::cell::RefCell;
    use std::path::{Path, PathBuf};

    #[derive(Default)]
    pub(crate) struct HookState {
        /// Remaining bytes allowed to be written across temp files; `None` = unlimited.
        pub(crate) write_budget: Option<usize>,
        /// Optional 1-based rename call index that fails with an I/O error.
        pub(crate) fail_rename_at: Option<usize>,
        /// When true, once the first rename runs, any further temp-file write fails with StorageFull.
        pub(crate) fail_writes_after_first_rename: bool,
        pub(crate) rename_count: usize,
        pub(crate) renames: Vec<PathBuf>,
        pub(crate) writes: Vec<(PathBuf, usize)>,
    }

    thread_local! {
        static STATE: RefCell<Option<HookState>> = const { RefCell::new(None) };
    }

    pub(crate) fn with_hook<R>(state: HookState, f: impl FnOnce() -> R) -> (R, HookState) {
        STATE.with(|slot| *slot.borrow_mut() = Some(state));
        struct Reset;
        impl Drop for Reset {
            fn drop(&mut self) {
                STATE.with(|slot| {
                    let _ = slot.borrow_mut().take();
                });
            }
        }
        let reset = Reset;
        let out = f();
        std::mem::forget(reset);
        let final_state = STATE.with(|slot| slot.borrow_mut().take().unwrap_or_default());
        (out, final_state)
    }

    pub(crate) fn before_write(target: &Path, len: usize) -> std::io::Result<()> {
        STATE.with(|slot| {
            let mut borrow = slot.borrow_mut();
            let Some(state) = borrow.as_mut() else {
                return Ok(());
            };
            state.writes.push((target.to_path_buf(), len));
            if state.fail_writes_after_first_rename && state.rename_count > 0 {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::StorageFull,
                    "simulated disk full after rename",
                ));
            }
            if let Some(budget) = state.write_budget.as_mut() {
                if len > *budget {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::StorageFull,
                        "simulated disk full (ENOSPC)",
                    ));
                }
                *budget -= len;
            }
            Ok(())
        })
    }

    pub(crate) fn before_rename(dst: &Path) -> std::io::Result<()> {
        STATE.with(|slot| {
            let mut borrow = slot.borrow_mut();
            let Some(state) = borrow.as_mut() else {
                return Ok(());
            };
            state.rename_count += 1;
            state.renames.push(dst.to_path_buf());
            if state.fail_rename_at == Some(state.rename_count) {
                return Err(std::io::Error::other("simulated rename failure"));
            }
            Ok(())
        })
    }
}

pub(crate) fn write_file_atomic(path: &Path, content: &[u8]) -> std::io::Result<()> {
    #[cfg(test)]
    atomic_write_faults::before_write(path, content.len())?;
    write_file_atomic_with(path, content, |_| {}, rename_temp_file, remove_temp_file)
}

/// Write and sync two files' temporary copies (plus a pre-written rollback copy
/// of `first` when it already exists) before performing any rename.
///
/// Renames `first` then `second`. If the second rename fails, `first` is
/// restored via rename from its pre-written backup (needing no extra disk
/// space), or removed if it did not exist before.
pub(crate) fn write_two_files_atomic(
    first: (&Path, &[u8]),
    second: (&Path, &[u8]),
) -> std::io::Result<()> {
    let first_backup = if fs::symlink_metadata(first.0).is_ok() {
        let old_bytes = fs::read(first.0)?;
        Some(stage_temp_file(first.0, &old_bytes)?)
    } else {
        None
    };

    let first_tmp = match stage_temp_file(first.0, first.1) {
        Ok(tmp) => tmp,
        Err(err) => {
            if let Some(backup) = first_backup.as_deref() {
                let _ = remove_temp_file(backup);
            }
            return Err(err);
        }
    };

    let second_tmp = match stage_temp_file(second.0, second.1) {
        Ok(tmp) => tmp,
        Err(err) => {
            let _ = remove_temp_file(&first_tmp);
            if let Some(backup) = first_backup.as_deref() {
                let _ = remove_temp_file(backup);
            }
            return Err(err);
        }
    };

    if let Err(err) = rename_temp_file(&first_tmp, first.0) {
        let _ = remove_temp_file(&first_tmp);
        let _ = remove_temp_file(&second_tmp);
        if let Some(backup) = first_backup.as_deref() {
            let _ = remove_temp_file(backup);
        }
        return Err(err);
    }

    if let Err(err) = rename_temp_file(&second_tmp, second.0) {
        let _ = remove_temp_file(&second_tmp);
        match first_backup.as_deref() {
            Some(backup) => {
                if rename_temp_file(backup, first.0).is_err() {
                    let _ = remove_temp_file(backup);
                }
            }
            None => {
                let _ = remove_temp_file(first.0);
            }
        }
        return Err(err);
    }

    if let Some(backup) = first_backup.as_deref() {
        let _ = remove_temp_file(backup);
    }
    Ok(())
}

fn write_theme_yaml_atomic(theme_path: &Path, root: &serde_yaml::Value) -> Result<(), String> {
    let content = serde_yaml::to_string(root).map_err(|e| format!("序列化主题配置失败: {e}"))?;
    write_file_atomic(theme_path, content.as_bytes())
        .map_err(|e| format!("写入主题配置失败 {}: {e}", theme_path.display()))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PanelOrientation {
    Horizontal,
    Vertical,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CommentPosition {
    #[default]
    Inline,
    Below,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FontWeight {
    UltraLight,
    Thin,
    Light,
    Regular,
    Medium,
    SemiBold,
    Bold,
    Heavy,
    Black,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UiColorScheme {
    Auto,
    Light,
    Dark,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub enum EffectiveColorScheme {
    Light,
    Dark,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RgbaColor {
    pub red: u8,
    pub green: u8,
    pub blue: u8,
    pub alpha: u8,
}

pub fn preedit_caret_color(text_color: RgbaColor) -> RgbaColor {
    with_alpha(text_color, (text_color.alpha as f32 * 0.35).round() as u8)
}

/// One drop shadow. `blur_radius` has the CSS meaning, two standard deviations.
#[derive(Clone, Copy, Debug, Deserialize, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShadowLayer {
    pub color: RgbaColor,
    pub offset_y: f32,
    pub blur_radius: f32,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PanelShadow {
    pub color: RgbaColor,
    pub offset_y: f32,
    pub blur_radius: f32,
    pub margin: f32,
    /// The second, closer shadow of the theme.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub contact: Option<ShadowLayer>,
    /// Set by the theme, so it fades like a CSS shadow. The shared one is denser at the edge.
    #[serde(skip)]
    pub themed: bool,
}

/// The shadow of the panel or the mode hint: the layers of the theme, else the shared one.
pub fn resolved_panel_shadow(enabled: bool, layers: &[ShadowLayer]) -> Option<PanelShadow> {
    let shared = [ShadowLayer {
        color: rgba(0, 0, 0, 40),
        offset_y: 8.0,
        blur_radius: 16.0,
    }];
    let themed = !layers.is_empty();
    let layers = if themed { layers } else { &shared };
    enabled.then(|| PanelShadow {
        color: layers[0].color,
        offset_y: layers[0].offset_y,
        blur_radius: layers[0].blur_radius,
        margin: layers
            .iter()
            .map(|layer| layer.offset_y.abs() + layer.blur_radius)
            .fold(0.0, f32::max),
        contact: layers.get(1).copied(),
        themed,
    })
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedImeTheme {
    pub version: u32,
    pub ui: UiTheme,
    pub font: FontTheme,
    pub panel: PanelTheme,
    pub candidate: CandidateTheme,
    pub navigation: NavigationTheme,
    pub mode_hint: ModeHintTheme,
    pub mobile: serde_json::Value,
}

#[derive(Clone, Debug)]
pub struct UiTheme {
    pub color_scheme: UiColorScheme,
    pub effective_color_scheme: EffectiveColorScheme,
    pub accent_color: Option<RgbaColor>,
    pub corner_radius: Option<f32>,
    pub background_color: Option<RgbaColor>,
    pub embedded_composition: bool,
    pub hide_candidate_panel: bool,
    pub show_tray_mode_indicator: bool,
    pub candidate_panel_max_width: Option<f32>,
}

impl Serialize for UiTheme {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeStruct;

        let len = if self.candidate_panel_max_width.is_some() {
            10
        } else {
            9
        };
        let mut state = serializer.serialize_struct("UiTheme", len)?;
        state.serialize_field("colorScheme", &self.color_scheme)?;
        state.serialize_field("effectiveColorScheme", &self.effective_color_scheme)?;
        state.serialize_field("accentColor", &self.accent_color)?;
        state.serialize_field("cornerRadius", &self.corner_radius)?;
        state.serialize_field("backgroundColor", &self.background_color)?;
        state.serialize_field("embeddedComposition", &self.embedded_composition)?;
        state.serialize_field("hideCandidatePanel", &self.hide_candidate_panel)?;
        state.serialize_field("showTrayModeIndicator", &self.show_tray_mode_indicator)?;
        if let Some(max_width) = self.candidate_panel_max_width {
            state.serialize_field("candidatePanelMaxWidth", &max_width)?;
        }
        state.serialize_field(
            "effectiveEmbeddedComposition",
            &self.effective_embedded_composition(),
        )?;
        state.end()
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FontTheme {
    pub family: Option<String>,
    pub effective_family: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub effective_file: Option<String>,
    #[serde(skip_serializing_if = "is_zero_font_index")]
    pub effective_index: u32,
    pub size: f32,
    pub label_size: f32,
    pub comment_size: f32,
    pub preedit_size: f32,
    pub weight: FontWeight,
}

fn is_zero_font_index(index: &u32) -> bool {
    *index == 0
}

#[derive(Clone, Copy, Debug, Default, Deserialize, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum PanelMaterial {
    #[default]
    Flat,
    Frosted,
    Liquid,
}

impl PanelMaterial {
    fn is_flat(&self) -> bool {
        *self == Self::Flat
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PanelTheme {
    pub orientation: PanelOrientation,
    pub background: RgbaColor,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub background_image: Option<String>,
    /// Two or three stops over `background`, or empty.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub background_gradient: Vec<RgbaColor>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub background_gradient_angle: Option<f32>,
    /// A light line along the top edge, inside the border.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub highlight_color: Option<RgbaColor>,
    #[serde(skip_serializing_if = "PanelMaterial::is_flat")]
    pub material: PanelMaterial,
    pub border_color: RgbaColor,
    pub border_width: f32,
    pub corner_radius: f32,
    pub padding_x: f32,
    pub padding_y: f32,
    pub padding_top: f32,
    pub padding_right: f32,
    pub padding_bottom: f32,
    pub padding_left: f32,
    #[serde(skip)]
    padding_overrides: [Option<f32>; 4],
    pub gap: f32,
    pub preedit_gap: f32,
    /// Room beside the code line, more than the panel gives, and its least height.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preedit_padding_x: Option<f32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preedit_min_height: Option<f32>,
    pub min_width: f32,
    pub max_width: f32,
    pub max_height: f32,
    pub screen_margin: f32,
    pub shadow: bool,
    /// At most two, the widest first. Empty for the shared shadow.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub shadow_layers: Vec<ShadowLayer>,
}

impl PanelTheme {
    pub fn scale_preedit(&mut self, scale: f32) {
        for value in [&mut self.preedit_padding_x, &mut self.preedit_min_height]
            .into_iter()
            .flatten()
        {
            *value *= scale;
        }
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CandidateTheme {
    pub background: RgbaColor,
    pub hover_background: RgbaColor,
    pub pressed_background: RgbaColor,
    pub pressed_foreground: RgbaColor,
    pub selected_background: RgbaColor,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub selected_background_gradient: Vec<RgbaColor>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_background_gradient_angle: Option<f32>,
    pub foreground: RgbaColor,
    pub selected_foreground: RgbaColor,
    pub label_color: RgbaColor,
    pub selected_label_color: RgbaColor,
    pub comment_color: RgbaColor,
    pub selected_comment_color: RgbaColor,
    pub comment_position: CommentPosition,
    pub border_color: RgbaColor,
    pub selected_border_color: RgbaColor,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected_indicator_color: Option<RgbaColor>,
    pub border_width: f32,
    pub corner_radius: f32,
    pub padding_x: f32,
    pub padding_y: f32,
    pub inline_gap: f32,
    pub min_height: f32,
    pub max_width: f32,
    pub separator_visible: bool,
    pub separator_color: RgbaColor,
    pub label_suffix: String,
    pub vertical_full_width: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct NavigationTheme {
    pub foreground: RgbaColor,
    pub disabled_foreground: RgbaColor,
    pub hover_background: RgbaColor,
    pub button_size: f32,
    pub corner_radius: f32,
    pub hide_horizontal: bool,
    pub hide_horizontal_embedded: bool,
    pub hide_vertical: bool,
    pub hide_vertical_embedded: bool,
}

impl NavigationTheme {
    pub fn is_hidden(&self, orientation: PanelOrientation, embedded: bool) -> bool {
        match (orientation, embedded) {
            (PanelOrientation::Horizontal, false) => self.hide_horizontal,
            (PanelOrientation::Horizontal, true) => self.hide_horizontal_embedded,
            (PanelOrientation::Vertical, false) => self.hide_vertical,
            (PanelOrientation::Vertical, true) => self.hide_vertical_embedded,
        }
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModeHintTheme {
    pub background: RgbaColor,
    pub foreground: RgbaColor,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text_outline_color: Option<RgbaColor>,
    pub border_color: RgbaColor,
    pub border_width: f32,
    pub font_size: f32,
    pub width: f32,
    pub height: f32,
    pub corner_radius: f32,
    pub duration: f32,
    pub shadow: bool,
    pub chinese_text: String,
    pub english_text: String,
}

#[derive(Clone, Debug, Default)]
pub struct UiCapabilities {
    pub supports_custom_colors: bool,
    pub supports_vertical: bool,
    pub supports_hover: bool,
    pub supports_shadow: bool,
    pub supports_separator: bool,
    pub system_lookup_table_only: bool,
}

impl UiCapabilities {
    pub fn full_custom() -> Self {
        Self {
            supports_custom_colors: true,
            supports_vertical: true,
            supports_hover: true,
            supports_shadow: true,
            supports_separator: true,
            system_lookup_table_only: false,
        }
    }

    pub fn system_lookup_table() -> Self {
        Self {
            system_lookup_table_only: true,
            ..Self::default()
        }
    }
}

#[derive(Clone, Debug)]
pub struct CandidatePanelInput {
    pub preedit: String,
    pub candidates: Vec<ThemeCandidate>,
    pub highlighted_candidate_index: usize,
    pub page: usize,
    pub is_last_page: bool,
    pub select_keys: Option<String>,
}

#[derive(Clone, Debug, Default)]
pub struct ThemeCandidate {
    pub text: String,
    pub comment: Option<String>,
    pub replace: Option<String>,
    pub delete_chars: Option<usize>,
    pub replace_tail: Option<String>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CandidatePanelModel {
    pub preedit: Option<String>,
    pub orientation: PanelOrientation,
    pub candidates: Vec<CandidateOptionModel>,
    pub navigation: PageNavigationModel,
    pub capabilities: ResolvedCapabilities,
}

#[derive(Clone, Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CandidateOptionModel {
    pub index: usize,
    pub label: String,
    pub text: String,
    pub comment: Option<String>,
    pub selected: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub replace: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub delete_chars: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub replace_tail: Option<String>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PageNavigationModel {
    pub can_go_previous: bool,
    pub can_go_next: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedCapabilities {
    pub custom_colors: bool,
    pub vertical: bool,
    pub hover: bool,
    pub shadow: bool,
    pub separator: bool,
    pub system_lookup_table_only: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModeHintModel {
    pub ascii_mode: bool,
    pub text: String,
}

#[derive(Default)]
pub struct ThemeResolver {
    default_theme_path: Option<PathBuf>,
    user_theme_path: Option<PathBuf>,
    system_scheme: Option<EffectiveColorScheme>,
    cache: Mutex<ThemeCache>,
}

#[derive(Clone, Debug)]
struct ThemeCache {
    signature: String,
    theme: Arc<ResolvedImeTheme>,
    checked_at: Option<Instant>,
}

impl Default for ThemeCache {
    fn default() -> Self {
        Self {
            signature: String::new(),
            theme: Arc::new(ResolvedImeTheme::default()),
            checked_at: None,
        }
    }
}

impl ThemeResolver {
    pub fn new(default_theme_path: Option<PathBuf>, user_theme_path: Option<PathBuf>) -> Self {
        Self::with_system_scheme(default_theme_path, user_theme_path, None)
    }

    pub fn with_system_scheme(
        default_theme_path: Option<PathBuf>,
        user_theme_path: Option<PathBuf>,
        system_scheme: Option<EffectiveColorScheme>,
    ) -> Self {
        Self {
            default_theme_path,
            user_theme_path,
            system_scheme,
            cache: Mutex::new(ThemeCache::default()),
        }
    }

    pub fn from_default_locations() -> Self {
        Self::new(default_bundled_theme_path(), default_user_theme_path())
    }

    pub fn invalidate(&self) {
        if let Ok(mut cache) = self.cache.lock() {
            cache.checked_at = None;
            cache.signature.clear();
        }
    }

    pub fn current(&self) -> ResolvedImeTheme {
        (*self.current_arc()).clone()
    }

    pub fn current_arc(&self) -> Arc<ResolvedImeTheme> {
        self.current_with_system_probe(resolver_system_effective_color_scheme, None)
    }

    /// Key-path fast lookup: reuses the cached `Arc<ResolvedImeTheme>` without
    /// hitting the filesystem when checked within `max_age`.
    pub fn current_cached_within(&self, max_age: Duration) -> Arc<ResolvedImeTheme> {
        self.current_with_system_probe(resolver_system_effective_color_scheme, Some(max_age))
    }

    /// Hot-path theme lookup for desktop IME keystrokes (500 ms stat cooldown).
    pub fn current_for_key_path(&self) -> Arc<ResolvedImeTheme> {
        self.current_cached_within(Duration::from_millis(500))
    }

    fn current_with_system_probe(
        &self,
        probe: impl FnOnce() -> EffectiveColorScheme,
        max_age: Option<Duration>,
    ) -> Arc<ResolvedImeTheme> {
        self.current_with_known_system_scheme(self.system_scheme, max_age)
            .unwrap_or_else(|| {
                self.current_with_known_system_scheme(Some(probe()), max_age)
                    .expect("system color scheme is known")
            })
    }

    fn current_with_known_system_scheme(
        &self,
        system_scheme: Option<EffectiveColorScheme>,
        max_age: Option<Duration>,
    ) -> Option<Arc<ResolvedImeTheme>> {
        let Ok(mut cache) = self.cache.lock() else {
            return Some(Arc::new(self.resolve(system_scheme?)));
        };
        if let (Some(max_age), Some(checked_at)) = (max_age, cache.checked_at) {
            if !cache.signature.is_empty() && checked_at.elapsed() < max_age {
                return Some(Arc::clone(&cache.theme));
            }
        }
        let mut scheme = match cache.theme.ui.color_scheme {
            UiColorScheme::Auto => system_scheme?,
            UiColorScheme::Light => EffectiveColorScheme::Light,
            UiColorScheme::Dark => EffectiveColorScheme::Dark,
        };
        let mut signature = self.signature(scheme);
        if cache.signature == signature {
            cache.checked_at = Some(Instant::now());
            return Some(Arc::clone(&cache.theme));
        }
        let mut theme = self.resolve(scheme);
        if theme.ui.color_scheme == UiColorScheme::Auto
            && cache.theme.ui.color_scheme != UiColorScheme::Auto
        {
            let actual_scheme = system_scheme?;
            if scheme != actual_scheme {
                scheme = actual_scheme;
                signature = self.signature(scheme);
                theme = self.resolve(scheme);
            }
        }
        let theme = Arc::new(theme);
        cache.signature = signature;
        cache.theme = Arc::clone(&theme);
        cache.checked_at = Some(Instant::now());
        Some(theme)
    }

    fn resolve(&self, scheme: EffectiveColorScheme) -> ResolvedImeTheme {
        resolve_theme_from_paths_with_system_scheme(
            self.default_theme_path.as_deref(),
            self.user_theme_path.as_deref(),
            scheme,
        )
    }

    fn signature(&self, system_scheme: EffectiveColorScheme) -> String {
        let mut parts = [
            self.default_theme_path.as_deref(),
            self.user_theme_path.as_deref(),
        ]
        .into_iter()
        .flatten()
        .map(path_signature)
        .collect::<Vec<_>>();
        if let Some(user_theme_path) = self.user_theme_path.as_deref() {
            parts.push(path_signature(&theme_store::adjustments_path(
                user_theme_path,
            )));
            parts.push(font_resolution::user_fonts_dir_signature(
                &font_resolution::user_fonts_dir(user_theme_path),
            ));
        }
        parts.push(format!("system:{system_scheme:?}"));
        parts.join("|")
    }
}

pub fn default_user_theme_path() -> Option<PathBuf> {
    if let Ok(value) = std::env::var("KEYTAO_IME_THEME_PATH") {
        let trimmed = value.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed));
        }
    }

    #[cfg(target_os = "macos")]
    {
        return dirs::home_dir().map(|home| home.join("Library/keytao/theme.yaml"));
    }
    #[cfg(target_os = "windows")]
    {
        return dirs::config_dir().map(|dir| dir.join("keytao/theme.yaml"));
    }
    #[cfg(target_os = "linux")]
    {
        return dirs::data_local_dir().map(|dir| dir.join("keytao/theme.yaml"));
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    {
        None
    }
}

pub fn default_bundled_theme_path() -> Option<PathBuf> {
    if let Ok(value) = std::env::var("KEYTAO_IME_DEFAULT_THEME_PATH") {
        let trimmed = value.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed));
        }
    }

    let exe_dir = std::env::current_exe()
        .ok()
        .and_then(|path| path.parent().map(Path::to_path_buf))?;
    let candidates = [
        exe_dir.join("default-theme.yaml"),
        exe_dir.join("theme.yaml"),
        exe_dir.join("resources").join("default-theme.yaml"),
        exe_dir.join("resources").join("theme.yaml"),
        exe_dir.join("runtime").join("default-theme.yaml"),
        exe_dir
            .join("resources")
            .join("runtime")
            .join("default-theme.yaml"),
        exe_dir
            .join("..")
            .join("runtime")
            .join("default-theme.yaml"),
        exe_dir
            .join("..")
            .join("lib")
            .join("keytao-app")
            .join("runtime")
            .join("default-theme.yaml"),
        exe_dir
            .join("..")
            .join("lib")
            .join("keytao-app")
            .join("resources")
            .join("runtime")
            .join("default-theme.yaml"),
    ];
    candidates.into_iter().find(|path| path.is_file())
}

pub fn resolve_theme_from_paths(
    default_theme_path: Option<&Path>,
    user_theme_path: Option<&Path>,
) -> ResolvedImeTheme {
    resolve_theme_from_paths_with_system_scheme(
        default_theme_path,
        user_theme_path,
        cached_system_effective_color_scheme(),
    )
}

pub fn resolve_theme_from_paths_with_system_scheme(
    default_theme_path: Option<&Path>,
    user_theme_path: Option<&Path>,
    system_scheme: EffectiveColorScheme,
) -> ResolvedImeTheme {
    resolve_theme_with_pending_settings(default_theme_path, user_theme_path, system_scheme, None)
}

/// Scale candidate spacing and secondary fonts from the default candidate size.
pub fn scaled_candidate_panel(theme: &ResolvedImeTheme) -> ResolvedImeTheme {
    static DEFAULT_FONT_SIZE: OnceLock<f32> = OnceLock::new();
    let default_size = DEFAULT_FONT_SIZE.get_or_init(|| {
        default_partial_theme()
            .font
            .as_ref()
            .and_then(|font| font.size)
            .map(|size| clamp(size, MIN_CANDIDATE_FONT_SIZE, MAX_CANDIDATE_FONT_SIZE))
            .unwrap_or(17.0)
    });
    let scale = theme.font.size / *default_size;
    let mut theme = theme.clone();
    theme.font.label_size *= scale;
    theme.font.comment_size *= scale;
    theme.font.preedit_size *= scale;
    theme.panel.padding_x *= scale;
    theme.panel.padding_y *= scale;
    theme.panel.padding_top *= scale;
    theme.panel.padding_right *= scale;
    theme.panel.padding_bottom *= scale;
    theme.panel.padding_left *= scale;
    theme.panel.gap *= scale;
    theme.panel.preedit_gap *= scale;
    theme.panel.scale_preedit(scale);
    theme.candidate.padding_x *= scale;
    theme.candidate.padding_y *= scale;
    theme.candidate.inline_gap *= scale;
    theme.candidate.min_height *= scale;
    theme.navigation.button_size *= scale;
    theme
}

/// Resolve unsaved App settings without changing the user's theme document.
/// Candidate metrics match the native panels' default-size scaling.
pub fn resolve_candidate_panel_preview_from_paths(
    default_theme_path: Option<&Path>,
    user_theme_path: Option<&Path>,
    system_scheme: EffectiveColorScheme,
    color_scheme: UiColorScheme,
    accent_color: &str,
    font_size: f32,
    corner_radius: Option<f32>,
    background_color: &str,
) -> Result<ResolvedImeTheme, String> {
    let accent_color = normalize_hex_color(accent_color)?;
    let font_size = normalize_candidate_font_size(font_size)?;
    let corner_radius = corner_radius.map(normalize_corner_radius).transpose()?;
    let background_color = normalize_background_color(background_color)?;
    if let Some((raw_source, mut record)) = theme_store::drawn_theme_source_parts(user_theme_path)? {
        let current = resolve_theme_from_paths(default_theme_path, user_theme_path);
        let current_accent = current
            .ui
            .accent_color
            .or(Some(current.candidate.selected_label_color));
        if !theme_store::matches_shortcut_color(current_accent, &accent_color) {
            record.accent_color = Some(accent_color);
        }
        if corner_radius != current.ui.corner_radius {
            record.corner_radius = corner_radius;
        }
        if background_color.is_empty() {
            if record.background_color.is_some() {
                record.background_color = None;
            }
        } else if !theme_store::matches_shortcut_color(current.ui.background_color, &background_color)
        {
            record.background_color = Some(background_color);
        }
        if (font_size - current.font.size).abs() > 1e-6 {
            record.font_size = Some(font_size);
        }
        let source = theme_store::adjusted(&raw_source, &record)?;
        let scheme = match color_scheme {
            UiColorScheme::Auto => system_scheme,
            UiColorScheme::Light => EffectiveColorScheme::Light,
            UiColorScheme::Dark => EffectiveColorScheme::Dark,
        };
        let mut theme = source::resolve_theme_source(&source, scheme);
        if let Some(path) = user_theme_path {
            theme
                .font
                .resolve_family_in(Some(&font_resolution::user_fonts_dir(path)));
        }
        let local = current.ui;
        theme.ui.color_scheme = color_scheme;
        theme.ui.embedded_composition = local.embedded_composition;
        theme.ui.hide_candidate_panel = local.hide_candidate_panel;
        theme.ui.show_tray_mode_indicator = local.show_tray_mode_indicator;
        return Ok(scaled_candidate_panel(&theme));
    }
    let pending = PartialTheme {
        ui: Some(PartialUiTheme {
            color_scheme: Some(color_scheme),
            accent_color: parse_color(&accent_color),
            corner_radius: Some(corner_radius),
            background_color: Some(parse_color(&background_color)),
            ..Default::default()
        }),
        font: Some(PartialFontTheme {
            size: Some(font_size),
            ..Default::default()
        }),
        ..Default::default()
    };
    let theme = resolve_theme_with_pending_settings(
        default_theme_path,
        user_theme_path,
        system_scheme,
        Some(pending),
    );
    Ok(scaled_candidate_panel(&theme))
}

fn default_theme_yaml_value() -> &'static serde_yaml::Value {
    static BASE: OnceLock<serde_yaml::Value> = OnceLock::new();
    BASE.get_or_init(|| {
        serde_yaml::from_str::<serde_yaml::Value>(DEFAULT_THEME_YAML)
            .expect("bundled default-theme.yaml must be valid YAML")
    })
}

fn default_partial_theme() -> &'static PartialTheme {
    static PARTIAL: OnceLock<PartialTheme> = OnceLock::new();
    PARTIAL.get_or_init(|| {
        serde_yaml::from_str::<PartialTheme>(DEFAULT_THEME_YAML)
            .expect("bundled default-theme.yaml must parse as PartialTheme")
    })
}

pub(crate) fn default_legacy_theme(scheme: EffectiveColorScheme) -> &'static ResolvedImeTheme {
    static LIGHT: OnceLock<ResolvedImeTheme> = OnceLock::new();
    static DARK: OnceLock<ResolvedImeTheme> = OnceLock::new();
    let slot = match scheme {
        EffectiveColorScheme::Light => &LIGHT,
        EffectiveColorScheme::Dark => &DARK,
    };
    slot.get_or_init(|| {
        resolve_legacy_partials_in(vec![default_partial_theme().clone()], scheme, None)
    })
}

pub(crate) fn resolve_local_ui_from_json(
    base: &serde_json::Value,
    system_scheme: EffectiveColorScheme,
) -> UiTheme {
    let mut ui = UiTheme::default();
    if let Some(partial_ui) = default_partial_theme().ui.clone() {
        ui.apply(partial_ui);
    }
    if base.as_object().is_some_and(|obj| !obj.is_empty()) {
        if let Ok(partial) = serde_json::from_value::<PartialTheme>(base.clone()) {
            if let Some(partial_ui) = partial.ui {
                ui.apply(partial_ui);
            }
        }
    }
    ui.effective_color_scheme = match ui.color_scheme {
        UiColorScheme::Auto => system_scheme,
        UiColorScheme::Light => EffectiveColorScheme::Light,
        UiColorScheme::Dark => EffectiveColorScheme::Dark,
    };
    ui
}

fn resolve_theme_with_pending_settings(
    default_theme_path: Option<&Path>,
    user_theme_path: Option<&Path>,
    system_scheme: EffectiveColorScheme,
    pending_settings: Option<PartialTheme>,
) -> ResolvedImeTheme {
    let [bundled, user] = [default_theme_path, user_theme_path].map(|path| {
        let content = fs::read_to_string(path?).ok()?;
        source::parse_compilation_base_yaml(&content).ok().map(|(value, _)| value)
    });
    // Only a bundled file that somebody changed is a choice.
    if pending_settings.is_none()
        && bundled
            .as_ref()
            .is_none_or(|value| value == default_theme_yaml_value())
    {
        let user = user.as_ref().map_or(Ok(serde_json::json!({})), serde_json::to_value);
        let unchosen = user
            .ok()
            .and_then(|user| theme_store::unchosen_theme(user_theme_path, &user, system_scheme));
        if let Some(theme) = unchosen {
            return theme;
        }
    }
    let fonts_dir = user_theme_path.map(font_resolution::user_fonts_dir);
    resolve_runtime_theme_in(
        bundled.into_iter().chain(user),
        system_scheme,
        pending_settings,
        fonts_dir.as_deref(),
    )
}

fn resolve_runtime_theme(
    overlays: impl IntoIterator<Item = serde_yaml::Value>,
    system_scheme: EffectiveColorScheme,
    pending_settings: Option<PartialTheme>,
) -> ResolvedImeTheme {
    resolve_runtime_theme_in(overlays, system_scheme, pending_settings, None)
}

fn resolve_runtime_theme_in(
    overlays: impl IntoIterator<Item = serde_yaml::Value>,
    system_scheme: EffectiveColorScheme,
    pending_settings: Option<PartialTheme>,
    user_fonts_dir: Option<&Path>,
) -> ResolvedImeTheme {
    let mut partials = vec![default_partial_theme().clone()];
    let mut compiled = None;
    for mut value in overlays {
        let partial = match PartialTheme::deserialize(&value) {
            Ok(partial) => partial,
            Err(_) => {
                repair_theme_fields(&mut value, &|value| {
                    PartialTheme::deserialize(value).is_ok()
                });
                PartialTheme::deserialize(&value).expect("repaired theme mapping")
            }
        };
        if value.get("themeHash").is_some() {
            if let Ok(value) = serde_json::to_value(value) {
                compiled = Some(value);
            }
        }
        partials.push(partial);
    }
    let has_pending = pending_settings.is_some();
    partials.extend(pending_settings);
    let mut theme = resolve_legacy_partials_in(partials, system_scheme, user_fonts_dir);
    if let Some(compiled) = compiled.filter(|_| !has_pending) {
        restore_compiled_theme(&mut theme, &compiled);
    }
    theme
}

fn repair_theme_fields(
    value: &mut serde_yaml::Value,
    validate: &dyn Fn(&serde_yaml::Value) -> bool,
) {
    let Some(mapping) = value.as_mapping_mut() else {
        return;
    };
    let mut kept = serde_yaml::Mapping::new();
    for (key, mut field) in std::mem::take(mapping) {
        let validate_field = |field: &serde_yaml::Value| {
            let mut candidate = kept.clone();
            candidate.insert(key.clone(), field.clone());
            validate(&serde_yaml::Value::Mapping(candidate))
        };
        if !validate_field(&field) {
            repair_theme_fields(&mut field, &validate_field);
            if !validate_field(&field) {
                eprintln!("Warning: invalid theme field {key:?}; ignoring it");
                continue;
            }
        }
        kept.insert(key, field);
    }
    *mapping = kept;
}

fn restore_compiled_theme(theme: &mut ResolvedImeTheme, compiled: &serde_json::Value) {
    let variant = if theme.ui.effective_color_scheme == EffectiveColorScheme::Dark {
        "dark"
    } else {
        "light"
    };
    if let Some(metadata) = compiled.get("resolvedUi").and_then(|v| v.get(variant)) {
        let layers = [&compiled["ui"], metadata];
        let parse_compiled_color = |value: &serde_json::Value| value.as_str().and_then(parse_color);
        assign(
            &mut theme.ui.accent_color,
            compiled_ui_value(layers, "accentColor", parse_compiled_color),
        );
        assign(
            &mut theme.ui.corner_radius,
            compiled_ui_value(layers, "cornerRadius", |value| {
                value.as_f64().map(|v| v as f32).filter(|v| v.is_finite())
            }),
        );
        assign(
            &mut theme.ui.background_color,
            compiled_ui_value(layers, "backgroundColor", parse_compiled_color),
        );
        if let Some(scheme) = metadata
            .get("effectiveColorScheme")
            .and_then(|v| v.as_str())
            .and_then(parse_effective_color_scheme)
        {
            theme.ui.effective_color_scheme = scheme;
        }
    }
    if let Some(mobile) = if variant == "dark" {
        compiled.pointer("/dark/mobile")
    } else {
        compiled.get("mobile")
    } {
        theme.mobile = mobile_theme::resolve_mobile_theme(
            theme,
            mobile,
            theme.ui.effective_color_scheme == EffectiveColorScheme::Dark,
        );
        // Keep compiled-only states intact while filling newly added fields.
        source::merge(&mut theme.mobile, mobile);
    }
}

fn compiled_ui_value<T>(
    layers: [&serde_json::Value; 2],
    key: &str,
    parse: impl Fn(&serde_json::Value) -> Option<T>,
) -> Option<Option<T>> {
    layers
        .into_iter()
        .filter_map(|layer| layer.get(key))
        .find_map(|value| {
            if value.is_null()
                || (key == "backgroundColor"
                    && value.as_str().is_some_and(|color| color.trim().is_empty()))
            {
                Some(None)
            } else {
                parse(value).map(Some)
            }
        })
}

pub(crate) fn resolve_compiled_theme_yaml(
    yaml: &str,
    scheme: EffectiveColorScheme,
) -> ResolvedImeTheme {
    let overlay = source::parse_compilation_base_yaml(yaml)
        .ok()
        .map(|(value, _)| value);
    resolve_runtime_theme(overlay, scheme, None)
}

/// The frozen v2 resolver used to prove migration equivalence without disk I/O.
pub(crate) fn resolve_legacy_theme_yaml(
    yaml: &str,
    scheme: EffectiveColorScheme,
) -> ResolvedImeTheme {
    if yaml.trim().is_empty() {
        return default_legacy_theme(scheme).clone();
    }
    let mut partials = vec![default_partial_theme().clone()];
    if let Ok(partial) = serde_yaml::from_str(yaml) {
        partials.push(partial);
    }
    resolve_legacy_partials(partials, scheme)
}

fn resolve_legacy_partials(
    partials: Vec<PartialTheme>,
    system_scheme: EffectiveColorScheme,
) -> ResolvedImeTheme {
    resolve_legacy_partials_in(partials, system_scheme, None)
}

fn resolve_legacy_partials_in(
    partials: Vec<PartialTheme>,
    system_scheme: EffectiveColorScheme,
    user_fonts_dir: Option<&Path>,
) -> ResolvedImeTheme {
    let mut ui = UiTheme::default();
    for partial in &partials {
        if let Some(partial_ui) = partial.ui.clone() {
            ui.apply(partial_ui);
        }
    }
    ui.effective_color_scheme = match ui.color_scheme {
        UiColorScheme::Auto => system_scheme,
        UiColorScheme::Light => EffectiveColorScheme::Light,
        UiColorScheme::Dark => EffectiveColorScheme::Dark,
    };

    let resolve_variant = |scheme| {
        let mut theme = ResolvedImeTheme::schema_base(ui.clone());
        for partial in &partials {
            theme.apply(partial.clone());
            if scheme == EffectiveColorScheme::Light {
                if let Some(light) = partial.light.clone() {
                    theme.apply_variant(light);
                }
            } else if let Some(dark) = partial.dark.clone() {
                theme.apply_variant(dark);
            }
        }
        theme
    };
    let mut theme = resolve_variant(ui.effective_color_scheme);
    theme.ui = ui.clone();
    if let Some(radius) = ui.corner_radius {
        theme.panel.corner_radius = radius;
        theme.candidate.corner_radius = radius * 9.0 / 13.0;
        theme.navigation.corner_radius = radius * 8.0 / 13.0;
        theme.mode_hint.corner_radius = radius * 11.0 / 13.0;
    }
    if let Some(background) = ui.background_color {
        theme.panel.background = with_alpha(background, theme.panel.background.alpha);
        theme.panel.background_gradient.clear();
        let alternate_scheme = match ui.effective_color_scheme {
            EffectiveColorScheme::Light => EffectiveColorScheme::Dark,
            EffectiveColorScheme::Dark => EffectiveColorScheme::Light,
        };
        let alternate = resolve_variant(alternate_scheme);
        if contrast_ratio(background, alternate.candidate.foreground)
            > contrast_ratio(background, theme.candidate.foreground)
        {
            // Keep text and its interaction surfaces paired without changing layout or panel alpha.
            theme.panel.border_color = alternate.panel.border_color;
            theme.candidate.background = alternate.candidate.background;
            theme.candidate.hover_background = alternate.candidate.hover_background;
            theme.candidate.pressed_background = alternate.candidate.pressed_background;
            theme.candidate.pressed_foreground = alternate.candidate.pressed_foreground;
            theme.candidate.selected_background = alternate.candidate.selected_background;
            theme.candidate.selected_background_gradient =
                alternate.candidate.selected_background_gradient;
            theme.candidate.selected_background_gradient_angle =
                alternate.candidate.selected_background_gradient_angle;
            theme.candidate.foreground = alternate.candidate.foreground;
            theme.candidate.selected_foreground = alternate.candidate.selected_foreground;
            theme.candidate.label_color = alternate.candidate.label_color;
            theme.candidate.selected_label_color = alternate.candidate.selected_label_color;
            theme.candidate.comment_color = alternate.candidate.comment_color;
            theme.candidate.selected_comment_color = alternate.candidate.selected_comment_color;
            theme.candidate.border_color = alternate.candidate.border_color;
            theme.candidate.selected_border_color = alternate.candidate.selected_border_color;
            theme.candidate.selected_indicator_color = alternate.candidate.selected_indicator_color;
            theme.candidate.separator_color = alternate.candidate.separator_color;
            theme.navigation.foreground = alternate.navigation.foreground;
            theme.navigation.disabled_foreground = alternate.navigation.disabled_foreground;
            theme.navigation.hover_background = alternate.navigation.hover_background;
            theme.mode_hint.background = alternate.mode_hint.background;
            theme.mode_hint.foreground = alternate.mode_hint.foreground;
            theme.mode_hint.border_color = alternate.mode_hint.border_color;
        }
    }
    if let Some(accent_color) = ui.accent_color {
        theme.apply_accent_color(accent_color);
    }

    let mut theme = theme.sanitized_in(user_fonts_dir);
    theme.mobile = mobile_theme::resolve_mobile_theme(
        &theme,
        &serde_json::Value::Null,
        theme.ui.effective_color_scheme == EffectiveColorScheme::Dark,
    );
    theme
}

pub fn resolved_theme_json(theme: &ResolvedImeTheme) -> Result<String, serde_json::Error> {
    let mut resolved = serde_json::to_value(theme)?;
    mobile_theme::apply_background_opacity(&mut resolved["mobile"]);
    resolved["font"]["family"] =
        serde_json::Value::String(theme.font.family.clone().unwrap_or_default());
    serde_json::to_string(&resolved)
}

/// Renderer metadata is separate from the frozen v2 resolved-theme contract.
pub fn resolved_renderer_theme_json(theme: &ResolvedImeTheme) -> Result<String, serde_json::Error> {
    let mut resolved: serde_json::Value = serde_json::from_str(&resolved_theme_json(theme)?)?;
    resolved["candidate"]["preeditCaretColor"] =
        serde_json::to_value(preedit_caret_color(theme.candidate.foreground))?;
    let shadow = |enabled| resolved_panel_shadow(enabled, &theme.panel.shadow_layers);
    resolved["panel"]["shadowStyle"] = serde_json::to_value(shadow(theme.panel.shadow))?;
    resolved["modeHint"]["shadowStyle"] = serde_json::to_value(shadow(theme.mode_hint.shadow))?;
    if theme.mode_hint_follows_panel() {
        for field in ["backgroundGradient", "backgroundGradientAngle", "highlightColor"] {
            if let Some(value) = resolved["panel"].get(field).cloned() {
                resolved["modeHint"][field] = value;
            }
        }
    }
    resolved["modeHint"]["textOutlineColor"] =
        serde_json::to_value(theme.mode_hint_outline_color())?;
    serde_json::to_string(&resolved)
}

impl ResolvedImeTheme {
    fn schema_base(ui: UiTheme) -> Self {
        Self {
            version: THEME_SCHEMA_VERSION,
            ui,
            font: FontTheme {
                family: None,
                effective_family: None,
                effective_file: None,
                effective_index: 0,
                size: 17.0,
                label_size: 13.0,
                comment_size: 14.0,
                preedit_size: 13.0,
                weight: FontWeight::SemiBold,
            },
            panel: PanelTheme {
                orientation: PanelOrientation::Horizontal,
                background_image: None,
                background_gradient: Vec::new(),
                background_gradient_angle: None,
                highlight_color: None,
                material: PanelMaterial::Flat,
                background: rgba(0xF8, 0xFA, 0xFF, 0xF2),
                border_color: rgba(0xB8, 0xC3, 0xD0, 0xFF),
                border_width: 1.0,
                corner_radius: 13.0,
                padding_x: 8.0,
                padding_y: 8.0,
                padding_top: 8.0,
                padding_right: 8.0,
                padding_bottom: 8.0,
                padding_left: 8.0,
                padding_overrides: [None; 4],
                gap: 3.0,
                preedit_gap: 8.0,
                preedit_padding_x: None,
                preedit_min_height: None,
                min_width: 0.0,
                max_width: 320.0,
                max_height: 460.0,
                screen_margin: 8.0,
                shadow: true,
                shadow_layers: Vec::new(),
            },
            candidate: CandidateTheme {
                background: rgba(0, 0, 0, 0),
                hover_background: rgba(0xF1, 0xF6, 0xFF, 0xFF),
                pressed_background: rgba(0xD4, 0xE7, 0xFF, 0xFF),
                pressed_foreground: rgba(0x14, 0x23, 0x3B, 0xFF),
                selected_background: rgba(0xE6, 0xF0, 0xFF, 0xFF),
                selected_background_gradient: Vec::new(),
                selected_background_gradient_angle: None,
                foreground: rgba(0x26, 0x34, 0x42, 0xFF),
                selected_foreground: rgba(0x24, 0x32, 0x41, 0xFF),
                label_color: rgba(0x7F, 0x8D, 0x9C, 0xFF),
                selected_label_color: rgba(0x4A, 0x8D, 0xF6, 0xFF),
                comment_color: rgba(0x84, 0x92, 0x9E, 0xFF),
                selected_comment_color: rgba(0x61, 0x72, 0x86, 0xFF),
                comment_position: CommentPosition::Inline,
                border_color: rgba(0, 0, 0, 0),
                selected_border_color: rgba(0x5D, 0xA7, 0xD7, 0xFF),
                selected_indicator_color: None,
                border_width: 1.0,
                corner_radius: 9.0,
                padding_x: 8.0,
                padding_y: 4.0,
                inline_gap: 3.0,
                min_height: 28.0,
                max_width: 190.0,
                separator_visible: false,
                separator_color: rgba(0xDC, 0xE7, 0xF7, 0xFF),
                label_suffix: ".".to_string(),
                vertical_full_width: false,
            },
            navigation: NavigationTheme {
                foreground: rgba(0x68, 0x76, 0x84, 0xFF),
                disabled_foreground: rgba(0xA5, 0xB0, 0xB8, 0xFF),
                hover_background: rgba(0xF1, 0xF6, 0xFF, 0xFF),
                button_size: 24.0,
                corner_radius: 8.0,
                hide_horizontal: false,
                hide_horizontal_embedded: false,
                hide_vertical: false,
                hide_vertical_embedded: false,
            },
            mode_hint: ModeHintTheme {
                background: rgba(0x2D, 0x4B, 0x63, 0xFF),
                foreground: rgba(0xFF, 0xFF, 0xFF, 0xFF),
                text_outline_color: None,
                border_color: rgba(0x5D, 0xA7, 0xD7, 0xFF),
                border_width: 1.0,
                font_size: 18.0,
                width: 38.0,
                height: 30.0,
                corner_radius: 11.0,
                duration: 0.75,
                shadow: true,
                chinese_text: "中".to_string(),
                english_text: "英".to_string(),
            },
            mobile: serde_json::Value::Null,
        }
    }

    pub fn candidate_panel_model(
        &self,
        input: CandidatePanelInput,
        capabilities: &UiCapabilities,
    ) -> CandidatePanelModel {
        let orientation = if self.panel.orientation == PanelOrientation::Vertical
            && capabilities.supports_vertical
        {
            PanelOrientation::Vertical
        } else {
            PanelOrientation::Horizontal
        };
        let selected = input
            .highlighted_candidate_index
            .min(input.candidates.len().saturating_sub(1));
        let select_keys = input
            .select_keys
            .unwrap_or_else(|| "1234567890".to_string());
        let candidates = input
            .candidates
            .into_iter()
            .enumerate()
            .map(|(index, candidate)| {
                let key = select_keys
                    .chars()
                    .nth(index)
                    .map(|ch| ch.to_string())
                    .unwrap_or_else(|| (index + 1).to_string());
                CandidateOptionModel {
                    index,
                    label: format!("{key}{}", self.candidate.label_suffix),
                    text: candidate.text,
                    comment: candidate.comment.filter(|comment| !comment.is_empty()),
                    selected: index == selected,
                    replace: candidate.replace,
                    delete_chars: candidate.delete_chars,
                    replace_tail: candidate.replace_tail,
                }
            })
            .collect();

        let preedit = (!input.preedit.is_empty()).then_some(input.preedit);
        let embedded = self.ui.effective_embedded_composition() || preedit.is_none();
        let hide_nav = self.navigation.is_hidden(orientation, embedded);

        CandidatePanelModel {
            preedit,
            orientation,
            candidates,
            navigation: PageNavigationModel {
                can_go_previous: !hide_nav && input.page > 0,
                can_go_next: !hide_nav && !input.is_last_page,
            },
            capabilities: ResolvedCapabilities {
                custom_colors: capabilities.supports_custom_colors,
                vertical: capabilities.supports_vertical,
                hover: capabilities.supports_hover,
                shadow: capabilities.supports_shadow,
                separator: capabilities.supports_separator,
                system_lookup_table_only: capabilities.system_lookup_table_only,
            },
        }
    }

    pub fn mode_hint_model(&self, ascii_mode: bool) -> ModeHintModel {
        ModeHintModel {
            ascii_mode,
            text: if ascii_mode {
                self.mode_hint.english_text.clone()
            } else {
                self.mode_hint.chinese_text.clone()
            },
        }
    }

    /// A mode hint in the color of the panel also takes its gradient and top light.
    pub fn mode_hint_follows_panel(&self) -> bool {
        self.mode_hint.background == self.panel.background
    }

    pub fn mode_hint_outline_color(&self) -> RgbaColor {
        self.mode_hint.text_outline_color.unwrap_or_else(|| {
            if relative_luminance(self.mode_hint.foreground) >= 0.18 {
                rgba(16, 16, 16, 240)
            } else {
                rgba(255, 255, 255, 255)
            }
        })
    }

    fn apply(&mut self, partial: PartialTheme) {
        if let Some(version) = partial.version {
            self.version = version;
        }
        if let Some(ui) = partial.ui {
            self.ui.apply(ui);
        }
        self.apply_variant(PartialThemeVariant {
            font: partial.font,
            panel: partial.panel,
            candidate: partial.candidate,
            navigation: partial.navigation,
            mode_hint: partial.mode_hint,
        });
    }

    fn apply_variant(&mut self, partial: PartialThemeVariant) {
        if let Some(font) = partial.font {
            self.font.apply(font);
        }
        if let Some(panel) = partial.panel {
            self.panel.apply(panel);
        }
        if let Some(candidate) = partial.candidate {
            self.candidate.apply(candidate);
        }
        if let Some(navigation) = partial.navigation {
            self.navigation.apply(navigation);
        }
        if let Some(mode_hint) = partial.mode_hint {
            self.mode_hint.apply(mode_hint);
        }
    }

    fn apply_accent_color(&mut self, accent: RgbaColor) {
        let panel_background = self.panel.background;
        // Follow the actual background, which a custom color may have flipped.
        let is_dark = relative_luminance(panel_background) < 0.18;
        let selected_weight = if is_dark { 0.42 } else { 0.18 };
        let pressed_weight = if is_dark { 0.54 } else { 0.28 };
        let hover_weight = if is_dark { 0.22 } else { 0.09 };

        self.candidate.selected_label_color = opaque(accent);
        self.candidate.selected_border_color = opaque(accent);
        self.candidate.selected_background =
            with_alpha(mix_color(panel_background, accent, selected_weight), 0xff);
        self.candidate.selected_background_gradient.clear();
        self.candidate.pressed_background =
            with_alpha(mix_color(panel_background, accent, pressed_weight), 0xff);
        self.candidate.hover_background =
            with_alpha(mix_color(panel_background, accent, hover_weight), 0xff);
        self.mode_hint.border_color = opaque(accent);
    }

    fn sanitized(self) -> Self {
        self.sanitized_in(None)
    }
}

/// Single source of truth for PC numeric field clamp bounds shared by
/// `ResolvedImeTheme::sanitized_in` and `source::sanitize_pc_number`.
pub(crate) const PC_NUMBER_BOUNDS: &[(&str, f32, f32)] = &[
    ("font.size", MIN_CANDIDATE_FONT_SIZE, MAX_CANDIDATE_FONT_SIZE),
    ("font.labelSize", 9.0, 28.0),
    ("font.commentSize", 9.0, 28.0),
    ("font.preeditSize", 9.0, 28.0),
    ("panel.borderWidth", 0.0, 4.0),
    ("panel.cornerRadius", 0.0, 28.0),
    ("panel.paddingX", 0.0, 32.0),
    ("panel.paddingY", 0.0, 28.0),
    ("panel.paddingTop", 0.0, 28.0),
    ("panel.paddingRight", 0.0, 32.0),
    ("panel.paddingBottom", 0.0, 28.0),
    ("panel.paddingLeft", 0.0, 32.0),
    ("panel.gap", 0.0, 24.0),
    ("panel.preeditGap", 0.0, 48.0),
    ("panel.preeditPaddingX", 0.0, 28.0),
    ("panel.preeditMinHeight", 0.0, 48.0),
    ("panel.minWidth", 0.0, 480.0),
    ("panel.maxWidth", 160.0, 2400.0),
    ("panel.maxHeight", 80.0, 1600.0),
    ("panel.screenMargin", 0.0, 40.0),
    ("candidate.borderWidth", 0.0, 3.0),
    ("candidate.cornerRadius", 0.0, 24.0),
    ("candidate.paddingX", 0.0, 28.0),
    ("candidate.paddingY", 0.0, 24.0),
    ("candidate.inlineGap", 0.0, 18.0),
    ("candidate.minHeight", 20.0, 72.0),
    ("candidate.maxWidth", 72.0, 640.0),
    ("navigation.buttonSize", 18.0, 56.0),
    ("navigation.cornerRadius", 0.0, 20.0),
    ("modeHint.borderWidth", 0.0, 4.0),
    ("modeHint.fontSize", 10.0, 42.0),
    ("modeHint.width", 28.0, 180.0),
    ("modeHint.height", 22.0, 140.0),
    ("modeHint.cornerRadius", 0.0, 32.0),
    ("modeHint.duration", 0.15, 4.0),
];

pub(crate) fn pc_number_bounds(path: &str) -> Option<(f32, f32)> {
    PC_NUMBER_BOUNDS
        .iter()
        .find_map(|&(key, min, max)| (key == path).then_some((min, max)))
}

fn clamp_pc(value: f32, path: &str) -> f32 {
    let (min, max) = pc_number_bounds(path).expect("known pc numeric field");
    clamp(value, min, max)
}

impl ResolvedImeTheme {
    fn sanitized_in(mut self, user_fonts_dir: Option<&Path>) -> Self {
        self.version = THEME_SCHEMA_VERSION;
        self.font.size = clamp_pc(self.font.size, "font.size");
        self.font.label_size = clamp_pc(self.font.label_size, "font.labelSize");
        self.font.comment_size = clamp_pc(self.font.comment_size, "font.commentSize");
        self.font.preedit_size = clamp_pc(self.font.preedit_size, "font.preeditSize");
        self.panel.border_width = clamp_pc(self.panel.border_width, "panel.borderWidth");
        self.panel.corner_radius = clamp_pc(self.panel.corner_radius, "panel.cornerRadius");
        self.panel.padding_x = clamp_pc(self.panel.padding_x, "panel.paddingX");
        self.panel.padding_y = clamp_pc(self.panel.padding_y, "panel.paddingY");
        self.panel.padding_top = clamp_pc(
            self.panel.padding_overrides[0].unwrap_or(self.panel.padding_y),
            "panel.paddingTop",
        );
        self.panel.padding_right = clamp_pc(
            self.panel.padding_overrides[1].unwrap_or(self.panel.padding_x),
            "panel.paddingRight",
        );
        self.panel.padding_bottom = clamp_pc(
            self.panel.padding_overrides[2].unwrap_or(self.panel.padding_y),
            "panel.paddingBottom",
        );
        self.panel.padding_left = clamp_pc(
            self.panel.padding_overrides[3].unwrap_or(self.panel.padding_x),
            "panel.paddingLeft",
        );
        for (stops, angle) in [
            (
                &mut self.panel.background_gradient,
                &mut self.panel.background_gradient_angle,
            ),
            (
                &mut self.candidate.selected_background_gradient,
                &mut self.candidate.selected_background_gradient_angle,
            ),
        ] {
            if !matches!(stops.len(), 2 | 3) {
                stops.clear();
            }
            *angle = angle
                .filter(|_| !stops.is_empty())
                .map(|angle| clamp(angle, 0.0, 360.0));
        }
        self.panel.shadow_layers.truncate(2);
        for layer in &mut self.panel.shadow_layers {
            layer.offset_y = clamp(layer.offset_y, 0.0, MAX_SHADOW_OFFSET);
            layer.blur_radius = clamp(layer.blur_radius, 0.0, MAX_SHADOW_BLUR);
        }
        self.panel.gap = clamp_pc(self.panel.gap, "panel.gap");
        self.panel.preedit_gap = clamp_pc(self.panel.preedit_gap, "panel.preeditGap");
        let panel = &mut self.panel;
        panel.preedit_padding_x = panel
            .preedit_padding_x
            .map(|value| clamp_pc(value, "panel.preeditPaddingX"));
        panel.preedit_min_height = panel
            .preedit_min_height
            .map(|value| clamp_pc(value, "panel.preeditMinHeight"));
        self.panel.min_width = clamp_pc(self.panel.min_width, "panel.minWidth");
        self.panel.max_width = clamp_pc(self.panel.max_width, "panel.maxWidth");
        self.panel.max_height = clamp_pc(self.panel.max_height, "panel.maxHeight");
        self.panel.screen_margin = clamp_pc(self.panel.screen_margin, "panel.screenMargin");
        self.candidate.border_width =
            clamp_pc(self.candidate.border_width, "candidate.borderWidth");
        self.candidate.corner_radius =
            clamp_pc(self.candidate.corner_radius, "candidate.cornerRadius");
        self.candidate.padding_x = clamp_pc(self.candidate.padding_x, "candidate.paddingX");
        self.candidate.padding_y = clamp_pc(self.candidate.padding_y, "candidate.paddingY");
        self.candidate.inline_gap = clamp_pc(self.candidate.inline_gap, "candidate.inlineGap");
        self.candidate.min_height = clamp_pc(self.candidate.min_height, "candidate.minHeight");
        self.candidate.max_width = clamp_pc(self.candidate.max_width, "candidate.maxWidth");
        self.navigation.button_size =
            clamp_pc(self.navigation.button_size, "navigation.buttonSize");
        self.navigation.corner_radius =
            clamp_pc(self.navigation.corner_radius, "navigation.cornerRadius");
        self.mode_hint.border_width =
            clamp_pc(self.mode_hint.border_width, "modeHint.borderWidth");
        self.mode_hint.font_size = clamp_pc(self.mode_hint.font_size, "modeHint.fontSize");
        self.mode_hint.width = clamp_pc(self.mode_hint.width, "modeHint.width");
        self.mode_hint.height = clamp_pc(self.mode_hint.height, "modeHint.height");
        self.mode_hint.corner_radius =
            clamp_pc(self.mode_hint.corner_radius, "modeHint.cornerRadius");
        self.mode_hint.duration = clamp_pc(self.mode_hint.duration, "modeHint.duration");
        self.font.resolve_family_in(user_fonts_dir);
        self
    }
}

/// The base below every theme file, not the look of a KeyTao without one.
impl Default for ResolvedImeTheme {
    fn default() -> Self {
        default_legacy_theme(EffectiveColorScheme::Light).clone()
    }
}

impl Default for UiTheme {
    fn default() -> Self {
        Self {
            color_scheme: UiColorScheme::Auto,
            effective_color_scheme: EffectiveColorScheme::Light,
            accent_color: None,
            corner_radius: None,
            background_color: None,
            embedded_composition: true,
            hide_candidate_panel: false,
            show_tray_mode_indicator: true,
            candidate_panel_max_width: None,
        }
    }
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialTheme {
    version: Option<u32>,
    ui: Option<PartialUiTheme>,
    font: Option<PartialFontTheme>,
    panel: Option<PartialPanelTheme>,
    candidate: Option<PartialCandidateTheme>,
    navigation: Option<PartialNavigationTheme>,
    #[serde(alias = "mode_hint")]
    mode_hint: Option<PartialModeHintTheme>,
    light: Option<PartialThemeVariant>,
    #[serde(alias = "night")]
    dark: Option<PartialThemeVariant>,
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialThemeVariant {
    font: Option<PartialFontTheme>,
    panel: Option<PartialPanelTheme>,
    candidate: Option<PartialCandidateTheme>,
    navigation: Option<PartialNavigationTheme>,
    #[serde(alias = "mode_hint")]
    mode_hint: Option<PartialModeHintTheme>,
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialUiTheme {
    #[serde(alias = "color_scheme")]
    color_scheme: Option<UiColorScheme>,
    #[serde(alias = "embedded_composition")]
    embedded_composition: Option<bool>,
    #[serde(alias = "hide_candidate_panel")]
    hide_candidate_panel: Option<bool>,
    #[serde(alias = "show_tray_mode_indicator")]
    show_tray_mode_indicator: Option<bool>,
    #[serde(
        default,
        alias = "candidate_panel_max_width",
        deserialize_with = "optional_candidate_panel_max_width"
    )]
    candidate_panel_max_width: Option<Option<f32>>,
    #[serde(alias = "night_mode")]
    night_mode: Option<bool>,
    #[serde(default, deserialize_with = "optional_color")]
    accent_color: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_corner_radius")]
    corner_radius: Option<Option<f32>>,
    #[serde(default, deserialize_with = "optional_background_color")]
    background_color: Option<Option<RgbaColor>>,
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialFontTheme {
    family: Option<String>,
    size: Option<f32>,
    label_size: Option<f32>,
    comment_size: Option<f32>,
    preedit_size: Option<f32>,
    weight: Option<FontWeight>,
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialPanelTheme {
    orientation: Option<PanelOrientation>,
    background_image: Option<String>,
    material: Option<PanelMaterial>,
    #[serde(default, deserialize_with = "optional_color")]
    background: Option<RgbaColor>,
    background_gradient: Option<Vec<RgbaColor>>,
    background_gradient_angle: Option<f32>,
    #[serde(default, deserialize_with = "optional_color")]
    highlight_color: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    border_color: Option<RgbaColor>,
    border_width: Option<f32>,
    corner_radius: Option<f32>,
    padding_x: Option<f32>,
    padding_y: Option<f32>,
    padding_top: Option<f32>,
    padding_right: Option<f32>,
    padding_bottom: Option<f32>,
    padding_left: Option<f32>,
    gap: Option<f32>,
    preedit_gap: Option<f32>,
    preedit_padding_x: Option<f32>,
    preedit_min_height: Option<f32>,
    min_width: Option<f32>,
    max_width: Option<f32>,
    max_height: Option<f32>,
    screen_margin: Option<f32>,
    shadow: Option<bool>,
    shadow_layers: Option<Vec<ShadowLayer>>,
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialCandidateTheme {
    #[serde(default, deserialize_with = "optional_color")]
    background: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    hover_background: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    pressed_background: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    pressed_foreground: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    selected_background: Option<RgbaColor>,
    selected_background_gradient: Option<Vec<RgbaColor>>,
    selected_background_gradient_angle: Option<f32>,
    #[serde(default, deserialize_with = "optional_color")]
    foreground: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    selected_foreground: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    label_color: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    selected_label_color: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    comment_color: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    selected_comment_color: Option<RgbaColor>,
    comment_position: Option<String>,
    #[serde(default, deserialize_with = "optional_color")]
    border_color: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    selected_border_color: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    selected_indicator_color: Option<RgbaColor>,
    border_width: Option<f32>,
    corner_radius: Option<f32>,
    padding_x: Option<f32>,
    padding_y: Option<f32>,
    inline_gap: Option<f32>,
    min_height: Option<f32>,
    max_width: Option<f32>,
    separator_visible: Option<bool>,
    #[serde(default, deserialize_with = "optional_color")]
    separator_color: Option<RgbaColor>,
    label_suffix: Option<String>,
    vertical_full_width: Option<bool>,
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialNavigationTheme {
    #[serde(default, deserialize_with = "optional_color")]
    foreground: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    disabled_foreground: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    hover_background: Option<RgbaColor>,
    button_size: Option<f32>,
    corner_radius: Option<f32>,
    hide_horizontal: Option<bool>,
    hide_horizontal_embedded: Option<bool>,
    hide_vertical: Option<bool>,
    hide_vertical_embedded: Option<bool>,
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialModeHintTheme {
    #[serde(default, deserialize_with = "optional_color")]
    background: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_color")]
    foreground: Option<RgbaColor>,
    #[serde(default, deserialize_with = "optional_outline_color")]
    text_outline_color: Option<Option<RgbaColor>>,
    #[serde(default, deserialize_with = "optional_color")]
    border_color: Option<RgbaColor>,
    border_width: Option<f32>,
    font_size: Option<f32>,
    width: Option<f32>,
    height: Option<f32>,
    corner_radius: Option<f32>,
    duration: Option<f32>,
    shadow: Option<bool>,
    chinese_text: Option<String>,
    english_text: Option<String>,
}

impl UiTheme {
    pub fn effective_embedded_composition(&self) -> bool {
        self.hide_candidate_panel || self.embedded_composition
    }

    fn apply(&mut self, partial: PartialUiTheme) {
        if let Some(color_scheme) = partial.color_scheme {
            self.color_scheme = color_scheme;
        } else if let Some(night_mode) = partial.night_mode {
            self.color_scheme = if night_mode {
                UiColorScheme::Dark
            } else {
                UiColorScheme::Light
            };
        }
        if let Some(accent_color) = partial.accent_color {
            self.accent_color = Some(accent_color);
        }
        assign(&mut self.corner_radius, partial.corner_radius);
        assign(&mut self.background_color, partial.background_color);
        if let Some(embedded_composition) = partial.embedded_composition {
            self.embedded_composition = embedded_composition;
        }
        if let Some(hide_candidate_panel) = partial.hide_candidate_panel {
            self.hide_candidate_panel = hide_candidate_panel;
        }
        if let Some(show_tray_mode_indicator) = partial.show_tray_mode_indicator {
            self.show_tray_mode_indicator = show_tray_mode_indicator;
        }
        assign(
            &mut self.candidate_panel_max_width,
            partial.candidate_panel_max_width,
        );
    }
}

impl FontTheme {
    fn apply(&mut self, partial: PartialFontTheme) {
        if let Some(family) = partial.family {
            self.family = (!family.trim().is_empty()).then_some(family);
        }
        assign(&mut self.size, partial.size);
        assign(&mut self.label_size, partial.label_size);
        assign(&mut self.comment_size, partial.comment_size);
        assign(&mut self.preedit_size, partial.preedit_size);
        assign(&mut self.weight, partial.weight);
    }
}

impl PanelTheme {
    fn apply(&mut self, partial: PartialPanelTheme) {
        if let Some(id) = partial.background_image {
            self.background_image = Some(id).filter(|id| is_theme_background_id(id));
        }
        assign(&mut self.material, partial.material);
        assign(&mut self.orientation, partial.orientation);
        assign(&mut self.background, partial.background);
        assign(&mut self.background_gradient, partial.background_gradient);
        assign(
            &mut self.background_gradient_angle,
            partial.background_gradient_angle.map(Some),
        );
        if let Some(color) = partial.highlight_color {
            self.highlight_color = (color.alpha > 0).then_some(color);
        }
        assign(&mut self.border_color, partial.border_color);
        assign(&mut self.border_width, partial.border_width);
        assign(&mut self.corner_radius, partial.corner_radius);
        assign(&mut self.padding_x, partial.padding_x);
        assign(&mut self.padding_y, partial.padding_y);
        for (value, side) in self.padding_overrides.iter_mut().zip([
            partial.padding_top,
            partial.padding_right,
            partial.padding_bottom,
            partial.padding_left,
        ]) {
            if side.is_some() {
                *value = side;
            }
        }
        assign(&mut self.gap, partial.gap);
        assign(&mut self.preedit_gap, partial.preedit_gap);
        assign(&mut self.preedit_padding_x, partial.preedit_padding_x.map(Some));
        assign(&mut self.preedit_min_height, partial.preedit_min_height.map(Some));
        assign(&mut self.min_width, partial.min_width);
        assign(&mut self.max_width, partial.max_width);
        assign(&mut self.max_height, partial.max_height);
        assign(&mut self.screen_margin, partial.screen_margin);
        assign(&mut self.shadow, partial.shadow);
        assign(&mut self.shadow_layers, partial.shadow_layers);
    }
}

pub fn is_builtin_theme_background(id: &str) -> bool {
    matches!(
        id,
        "ridge-day"
            | "ridge-day-panel"
            | "ridge-night"
            | "ridge-night-panel"
            | "sky-day"
            | "sky-day-panel"
            | "sky-night"
            | "sky-night-panel"
            | "leaves-day"
            | "leaves-day-panel"
            | "leaves-night"
            | "leaves-night-panel"
    )
}

fn is_retired_theme_background(id: &str) -> bool {
    matches!(id, "ink-mist" | "tidal-blue" | "dune-light")
}

/// Wallpaper sources reference only images in the local theme-backgrounds directory.
pub fn is_theme_background_id(id: &str) -> bool {
    is_builtin_theme_background(id)
        || is_retired_theme_background(id)
        || id.strip_prefix("custom-").is_some_and(|hash| {
            hash.len() == 64
                && hash
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        })
}

impl CandidateTheme {
    fn apply(&mut self, partial: PartialCandidateTheme) {
        assign(&mut self.background, partial.background);
        assign(&mut self.hover_background, partial.hover_background);
        assign(&mut self.pressed_background, partial.pressed_background);
        assign(&mut self.pressed_foreground, partial.pressed_foreground);
        assign(&mut self.selected_background, partial.selected_background);
        assign(
            &mut self.selected_background_gradient,
            partial.selected_background_gradient,
        );
        assign(
            &mut self.selected_background_gradient_angle,
            partial.selected_background_gradient_angle.map(Some),
        );
        assign(&mut self.foreground, partial.foreground);
        assign(&mut self.selected_foreground, partial.selected_foreground);
        assign(&mut self.label_color, partial.label_color);
        assign(&mut self.selected_label_color, partial.selected_label_color);
        assign(&mut self.comment_color, partial.comment_color);
        assign(
            &mut self.selected_comment_color,
            partial.selected_comment_color,
        );
        match partial.comment_position.as_deref() {
            Some("inline") => self.comment_position = CommentPosition::Inline,
            Some("below") => self.comment_position = CommentPosition::Below,
            _ => (),
        }
        assign(&mut self.border_color, partial.border_color);
        assign(
            &mut self.selected_border_color,
            partial.selected_border_color,
        );
        if let Some(color) = partial.selected_indicator_color {
            self.selected_indicator_color = (color.alpha > 0).then_some(color);
        }
        assign(&mut self.border_width, partial.border_width);
        assign(&mut self.corner_radius, partial.corner_radius);
        assign(&mut self.padding_x, partial.padding_x);
        assign(&mut self.padding_y, partial.padding_y);
        assign(&mut self.inline_gap, partial.inline_gap);
        assign(&mut self.min_height, partial.min_height);
        assign(&mut self.max_width, partial.max_width);
        assign(&mut self.separator_visible, partial.separator_visible);
        assign(&mut self.separator_color, partial.separator_color);
        if let Some(label_suffix) = partial.label_suffix {
            self.label_suffix = label_suffix;
        }
        assign(&mut self.vertical_full_width, partial.vertical_full_width);
    }
}

impl NavigationTheme {
    fn apply(&mut self, partial: PartialNavigationTheme) {
        assign(&mut self.foreground, partial.foreground);
        assign(&mut self.disabled_foreground, partial.disabled_foreground);
        assign(&mut self.hover_background, partial.hover_background);
        assign(&mut self.button_size, partial.button_size);
        assign(&mut self.corner_radius, partial.corner_radius);
        assign(&mut self.hide_horizontal, partial.hide_horizontal);
        assign(
            &mut self.hide_horizontal_embedded,
            partial.hide_horizontal_embedded,
        );
        assign(&mut self.hide_vertical, partial.hide_vertical);
        assign(
            &mut self.hide_vertical_embedded,
            partial.hide_vertical_embedded,
        );
    }
}

impl ModeHintTheme {
    fn apply(&mut self, partial: PartialModeHintTheme) {
        assign(&mut self.background, partial.background);
        assign(&mut self.foreground, partial.foreground);
        assign(&mut self.text_outline_color, partial.text_outline_color);
        assign(&mut self.border_color, partial.border_color);
        assign(&mut self.border_width, partial.border_width);
        assign(&mut self.font_size, partial.font_size);
        assign(&mut self.width, partial.width);
        assign(&mut self.height, partial.height);
        assign(&mut self.corner_radius, partial.corner_radius);
        assign(&mut self.duration, partial.duration);
        assign(&mut self.shadow, partial.shadow);
        if let Some(chinese_text) = partial.chinese_text {
            self.chinese_text = chinese_text;
        }
        if let Some(english_text) = partial.english_text {
            self.english_text = english_text;
        }
    }
}

impl<'de> Deserialize<'de> for RgbaColor {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = String::deserialize(deserializer)?;
        parse_color(&value).ok_or_else(|| serde::de::Error::custom("invalid color"))
    }
}

fn optional_color<'de, D>(deserializer: D) -> Result<Option<RgbaColor>, D::Error>
where
    D: Deserializer<'de>,
{
    let value = Option::<String>::deserialize(deserializer)?;
    value
        .map(|value| parse_color(&value).ok_or_else(|| serde::de::Error::custom("invalid color")))
        .transpose()
}

fn optional_outline_color<'de, D>(deserializer: D) -> Result<Option<Option<RgbaColor>>, D::Error>
where
    D: Deserializer<'de>,
{
    optional_color(deserializer).map(Some)
}

fn optional_corner_radius<'de, D>(deserializer: D) -> Result<Option<Option<f32>>, D::Error>
where
    D: Deserializer<'de>,
{
    let value = serde_yaml::Value::deserialize(deserializer)?;
    if value.is_null() {
        return Ok(Some(None));
    }
    Ok(value
        .as_f64()
        .and_then(|value| normalize_corner_radius(value as f32).ok())
        .map(Some))
}

fn optional_candidate_panel_max_width<'de, D>(
    deserializer: D,
) -> Result<Option<Option<f32>>, D::Error>
where
    D: Deserializer<'de>,
{
    let value = serde_yaml::Value::deserialize(deserializer)?;
    if value.is_null() {
        return Ok(Some(None));
    }
    Ok(value
        .as_f64()
        .and_then(|value| normalize_candidate_panel_max_width(value as f32).ok())
        .map(Some))
}

fn optional_background_color<'de, D>(deserializer: D) -> Result<Option<Option<RgbaColor>>, D::Error>
where
    D: Deserializer<'de>,
{
    let value = serde_yaml::Value::deserialize(deserializer)?;
    if value.is_null() || value.as_str().is_some_and(|value| value.trim().is_empty()) {
        return Ok(Some(None));
    }
    Ok(value
        .as_str()
        .and_then(|value| {
            let hex = value.trim().strip_prefix('#')?;
            (hex.len() == 6 && hex.bytes().all(|byte| byte.is_ascii_hexdigit()))
                .then(|| parse_color(value))
                .flatten()
        })
        .map(Some))
}

fn parse_color(value: &str) -> Option<RgbaColor> {
    let value = value.trim();
    if value.eq_ignore_ascii_case("transparent") || value.eq_ignore_ascii_case("clear") {
        return Some(rgba(0, 0, 0, 0));
    }
    if value.eq_ignore_ascii_case("black") {
        return Some(rgba(0, 0, 0, 255));
    }
    if value.eq_ignore_ascii_case("white") {
        return Some(rgba(255, 255, 255, 255));
    }
    let hex = value.strip_prefix('#')?;
    let raw = u32::from_str_radix(hex, 16).ok()?;
    match hex.len() {
        6 => Some(rgba(
            ((raw >> 16) & 0xff) as u8,
            ((raw >> 8) & 0xff) as u8,
            (raw & 0xff) as u8,
            255,
        )),
        8 => Some(rgba(
            ((raw >> 24) & 0xff) as u8,
            ((raw >> 16) & 0xff) as u8,
            ((raw >> 8) & 0xff) as u8,
            (raw & 0xff) as u8,
        )),
        _ => None,
    }
}

const fn rgba(red: u8, green: u8, blue: u8, alpha: u8) -> RgbaColor {
    RgbaColor {
        red,
        green,
        blue,
        alpha,
    }
}

fn assign<T>(slot: &mut T, value: Option<T>) {
    if let Some(value) = value {
        *slot = value;
    }
}

fn clamp(value: f32, min: f32, max: f32) -> f32 {
    if value.is_finite() {
        value.clamp(min, max)
    } else {
        min
    }
}

fn fnv1a_64(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &byte in bytes {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

fn path_signature(path: &Path) -> String {
    const MAX_HASHED_BYTES: u64 = 64 * 1024;
    let Ok(meta) = fs::metadata(path) else {
        return format!("{}:missing", path.display());
    };
    let mtime = meta
        .modified()
        .ok()
        .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|duration| duration.as_nanos())
        .unwrap_or_default();
    let extra = {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            format!(
                ":{}:{}:{}:{}",
                meta.dev(),
                meta.ino(),
                meta.ctime(),
                meta.ctime_nsec()
            )
        }
        #[cfg(windows)]
        {
            use std::os::windows::fs::MetadataExt;
            format!(":{}:{}", meta.creation_time(), meta.last_write_time())
        }
        #[cfg(not(any(unix, windows)))]
        {
            String::new()
        }
    };
    let content_hash = if meta.is_file() && meta.len() <= MAX_HASHED_BYTES {
        fs::read(path)
            .map(|bytes| format!(":{:016x}", fnv1a_64(&bytes)))
            .unwrap_or_default()
    } else {
        String::new()
    };
    format!(
        "{}:{mtime}:{}{extra}{content_hash}",
        path.display(),
        meta.len()
    )
}

#[derive(Clone, Copy, Debug)]
struct SystemSchemeCache {
    checked_at: Instant,
    scheme: EffectiveColorScheme,
}

fn resolver_system_effective_color_scheme() -> EffectiveColorScheme {
    #[cfg(target_os = "linux")]
    {
        static CACHE: OnceLock<Mutex<AsyncSystemSchemeCache>> = OnceLock::new();
        configured_system_effective_color_scheme().unwrap_or_else(|| {
            background_system_effective_color_scheme(
                CACHE.get_or_init(Default::default),
                detect_system_effective_color_scheme,
            )
        })
    }
    #[cfg(not(target_os = "linux"))]
    cached_system_effective_color_scheme()
}

#[cfg(any(target_os = "linux", test))]
#[derive(Default)]
struct AsyncSystemSchemeCache {
    value: Option<SystemSchemeCache>,
    refreshing: bool,
}

#[cfg(any(target_os = "linux", test))]
fn background_system_effective_color_scheme(
    cache: &'static Mutex<AsyncSystemSchemeCache>,
    probe: impl FnOnce() -> EffectiveColorScheme + Send + 'static,
) -> EffectiveColorScheme {
    let mut state = cache
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let scheme = state
        .value
        .map_or(EffectiveColorScheme::Light, |entry| entry.scheme);
    if !state.refreshing
        && !state
            .value
            .is_some_and(|entry| entry.checked_at.elapsed() < Duration::from_secs(1))
    {
        state.refreshing = true;
        let worker = std::thread::Builder::new().spawn(move || {
            let scheme = probe();
            let mut state = cache
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner);
            state.value = Some(SystemSchemeCache {
                checked_at: Instant::now(),
                scheme,
            });
            state.refreshing = false;
        });
        if worker.is_err() {
            state.refreshing = false;
        }
    }
    scheme
}

fn cached_system_effective_color_scheme() -> EffectiveColorScheme {
    static CACHE: OnceLock<Mutex<Option<SystemSchemeCache>>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(None));
    let Ok(mut cache) = cache.lock() else {
        return detect_system_effective_color_scheme();
    };
    let now = Instant::now();
    if let Some(entry) = *cache {
        if now.duration_since(entry.checked_at) < Duration::from_secs(1) {
            return entry.scheme;
        }
    }
    let scheme = detect_system_effective_color_scheme();
    *cache = Some(SystemSchemeCache {
        checked_at: now,
        scheme,
    });
    scheme
}

fn detect_system_effective_color_scheme() -> EffectiveColorScheme {
    if let Some(scheme) = configured_system_effective_color_scheme() {
        return scheme;
    }

    #[cfg(target_os = "macos")]
    {
        if let Some(scheme) = command_output_scheme(
            "defaults",
            &["read", "-g", "AppleInterfaceStyle"],
            |output| {
                if output.to_ascii_lowercase().contains("dark") {
                    Some(EffectiveColorScheme::Dark)
                } else {
                    None
                }
            },
        ) {
            return scheme;
        }
    }

    #[cfg(target_os = "windows")]
    {
        if let Some(scheme) = windows_effective_color_scheme() {
            return scheme;
        }
    }

    #[cfg(target_os = "linux")]
    {
        if let Some(scheme) = command_output_scheme(
            "gsettings",
            &["get", "org.gnome.desktop.interface", "color-scheme"],
            |output| {
                let lower = output.to_ascii_lowercase();
                if lower.contains("prefer-dark") {
                    Some(EffectiveColorScheme::Dark)
                } else if lower.contains("prefer-light") || lower.contains("default") {
                    Some(EffectiveColorScheme::Light)
                } else {
                    None
                }
            },
        ) {
            return scheme;
        }
    }

    EffectiveColorScheme::Light
}

fn configured_system_effective_color_scheme() -> Option<EffectiveColorScheme> {
    let explicit = std::env::var("KEYTAO_IME_SYSTEM_COLOR_SCHEME")
        .ok()
        .and_then(|value| parse_effective_color_scheme(&value));
    #[cfg(target_os = "linux")]
    if explicit.is_none()
        && std::env::var("GTK_THEME").is_ok_and(|value| value.to_ascii_lowercase().contains("dark"))
    {
        return Some(EffectiveColorScheme::Dark);
    }
    explicit
}

fn parse_effective_color_scheme(value: &str) -> Option<EffectiveColorScheme> {
    match value.trim().to_ascii_lowercase().as_str() {
        "dark" | "night" => Some(EffectiveColorScheme::Dark),
        "light" | "day" => Some(EffectiveColorScheme::Light),
        _ => None,
    }
}

#[cfg(target_os = "windows")]
fn windows_effective_color_scheme() -> Option<EffectiveColorScheme> {
    use windows::{
        core::w,
        Win32::{
            Foundation::ERROR_SUCCESS,
            System::Registry::{RegGetValueW, HKEY_CURRENT_USER, RRF_RT_REG_DWORD},
        },
    };

    let mut value = 1u32;
    let mut size = std::mem::size_of::<u32>() as u32;
    let status = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            w!("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
            w!("AppsUseLightTheme"),
            RRF_RT_REG_DWORD,
            None,
            Some((&mut value as *mut u32).cast()),
            Some(&mut size),
        )
    };
    if status != ERROR_SUCCESS || size != std::mem::size_of::<u32>() as u32 {
        return None;
    }
    Some(if value == 0 {
        EffectiveColorScheme::Dark
    } else {
        EffectiveColorScheme::Light
    })
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn command_output_scheme(
    command: &str,
    args: &[&str],
    parse: impl FnOnce(&str) -> Option<EffectiveColorScheme>,
) -> Option<EffectiveColorScheme> {
    let output = std::process::Command::new(command)
        .args(args)
        .output()
        .ok()?;
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    parse(&format!("{stdout}\n{stderr}"))
}

fn relative_luminance(color: RgbaColor) -> f64 {
    let linear = |channel: u8| {
        let srgb = f64::from(channel) / 255.0;
        if srgb <= 0.04045 {
            srgb / 12.92
        } else {
            ((srgb + 0.055) / 1.055).powf(2.4)
        }
    };
    0.2126 * linear(color.red) + 0.7152 * linear(color.green) + 0.0722 * linear(color.blue)
}

pub(crate) fn contrast_ratio(background: RgbaColor, foreground: RgbaColor) -> f64 {
    let foreground = mix_color(background, foreground, f32::from(foreground.alpha) / 255.0);
    let background = relative_luminance(background);
    let foreground = relative_luminance(foreground);
    (background.max(foreground) + 0.05) / (background.min(foreground) + 0.05)
}

pub(crate) fn mix_color(base: RgbaColor, accent: RgbaColor, accent_weight: f32) -> RgbaColor {
    let weight = accent_weight.clamp(0.0, 1.0);
    rgba(
        mix_channel(base.red, accent.red, weight),
        mix_channel(base.green, accent.green, weight),
        mix_channel(base.blue, accent.blue, weight),
        0xff,
    )
}

fn mix_channel(base: u8, accent: u8, accent_weight: f32) -> u8 {
    (base as f32 * (1.0 - accent_weight) + accent as f32 * accent_weight)
        .round()
        .clamp(0.0, 255.0) as u8
}

fn opaque(color: RgbaColor) -> RgbaColor {
    with_alpha(color, 0xff)
}

fn with_alpha(color: RgbaColor, alpha: u8) -> RgbaColor {
    rgba(color.red, color.green, color.blue, alpha)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preedit_caret_preserves_rgb_and_reduces_existing_alpha() {
        for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
            let theme = resolve_theme_from_paths_with_system_scheme(None, None, scheme);
            for text in [
                theme.candidate.foreground,
                theme.candidate.selected_label_color,
            ] {
                for alpha in [0, 128, 255] {
                    let text = with_alpha(text, alpha);
                    let caret = preedit_caret_color(text);
                    assert_eq!(opaque(caret), opaque(text));
                    assert_eq!(caret.alpha, (alpha as f32 * 0.35).round() as u8);
                }
            }
        }
    }

    #[test]
    fn appearance_defaults_match_existing_light_and_dark_themes() {
        for (scheme, background, foreground) in [
            (
                EffectiveColorScheme::Light,
                rgba(0xf8, 0xfa, 0xff, 0xf2),
                rgba(0x26, 0x34, 0x42, 0xff),
            ),
            (
                EffectiveColorScheme::Dark,
                rgba(0x17, 0x1a, 0x20, 0xf2),
                rgba(0xee, 0xf3, 0xf7, 0xff),
            ),
        ] {
            let theme = resolve_compiled_theme_yaml("", scheme);
            assert_eq!(theme.ui.corner_radius, None);
            assert_eq!(theme.ui.background_color, None);
            assert_eq!(theme.panel.background, background);
            assert_eq!(theme.candidate.foreground, foreground);
            assert_eq!(theme.panel.corner_radius, 13.0);
            assert_eq!(theme.candidate.corner_radius, 9.0);
            assert_eq!(theme.navigation.corner_radius, 8.0);
            assert_eq!(theme.mode_hint.corner_radius, 11.0);
        }
    }

    #[test]
    fn custom_background_uses_highest_contrast_variant_colors_without_changing_metrics() {
        let partial: PartialTheme = serde_yaml::from_str(
            "light:\n  font:\n    size: 25\n  panel:\n    background: '#FFFFFF80'\n  candidate:\n    foreground: '#102030'\n    paddingX: 7\n  modeHint:\n    foreground: '#112233'\ndark:\n  font:\n    size: 31\n  panel:\n    background: '#00000090'\n  candidate:\n    foreground: '#E0F0FF'\n    paddingX: 13\n  modeHint:\n    foreground: '#DDEEFF'\n",
        )
        .unwrap();
        for (scheme, background, text_scheme) in [
            (
                EffectiveColorScheme::Light,
                "#1C1D21",
                EffectiveColorScheme::Dark,
            ),
            (
                EffectiveColorScheme::Dark,
                "#F6F5F2",
                EffectiveColorScheme::Light,
            ),
        ] {
            let original =
                resolve_theme_with_pending_settings(None, None, scheme, Some(partial.clone()));
            let expected =
                resolve_theme_with_pending_settings(None, None, text_scheme, Some(partial.clone()));
            let mut custom = partial.clone();
            custom.ui = Some(PartialUiTheme {
                background_color: Some(parse_color(background)),
                ..Default::default()
            });
            let actual = resolve_theme_with_pending_settings(None, None, scheme, Some(custom));
            assert_eq!(actual.ui.effective_color_scheme, scheme);
            assert_eq!(
                actual.panel.background,
                with_alpha(
                    parse_color(background).unwrap(),
                    original.panel.background.alpha
                )
            );
            assert_eq!(actual.font.size, original.font.size);
            assert_eq!(actual.candidate.padding_x, original.candidate.padding_x);
            assert_eq!(actual.panel.border_color, expected.panel.border_color);
            let actual = serde_json::to_value(actual).unwrap();
            let expected = serde_json::to_value(expected).unwrap();
            for section in ["candidate", "navigation", "modeHint"] {
                for (key, color) in expected[section].as_object().unwrap() {
                    if color.get("red").is_some() {
                        assert_eq!(actual[section][key], *color, "{section}.{key}");
                    }
                }
            }
        }
    }

    #[test]
    fn custom_background_contrast_accounts_for_foreground_alpha() {
        let theme = resolve_theme_with_pending_settings(
            None,
            None,
            EffectiveColorScheme::Light,
            Some(serde_yaml::from_str(
                "ui:\n  backgroundColor: '#FFFFFF'\nlight:\n  candidate:\n    foreground: '#00000000'\ndark:\n  candidate:\n    foreground: '#555555'\n",
            ).unwrap()),
        );
        assert_eq!(theme.candidate.foreground, rgba(0x55, 0x55, 0x55, 255));
        assert_eq!(
            contrast_ratio(theme.panel.background, rgba(0, 0, 0, 0)),
            1.0
        );
    }

    #[test]
    fn preset_backgrounds_have_accessible_text_in_runtime_and_preview() {
        let options = include_str!("../../../flutter_app/lib/src/app/options.dart");
        let presets = options
            .split_once("const themeBackgrounds = {")
            .unwrap()
            .1
            .split_once("};")
            .unwrap()
            .0;
        let backgrounds: Vec<_> = presets
            .lines()
            .filter_map(|line| line.split('\'').nth(1))
            .collect();
        assert_eq!(backgrounds.len(), 8);
        assert_eq!(
            contrast_ratio(rgba(0, 0, 0, 255), rgba(255, 255, 255, 255)),
            21.0
        );
        let path = writer_test_theme_path("preset-backgrounds");
        for background in backgrounds {
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let yaml =
                    format!("ui:\n  backgroundColor: '{background}'\n  accentColor: '#3B73D9'\n");
                fs::write(&path, yaml).unwrap();
                let theme = resolve_theme_from_paths_with_system_scheme(None, Some(&path), scheme);
                let preview = resolve_candidate_panel_preview_from_paths(
                    None,
                    Some(&path),
                    scheme,
                    UiColorScheme::Auto,
                    "#3B73D9",
                    17.0,
                    None,
                    background,
                )
                .unwrap();
                let contrast = contrast_ratio(theme.panel.background, theme.candidate.foreground);
                assert!(contrast >= 4.5, "{scheme:?} {background}: {contrast}");
                assert_eq!(
                    resolved_theme_json(&theme).unwrap(),
                    resolved_theme_json(&preview).unwrap()
                );
                assert_eq!(theme.ui.accent_color, Some(rgba(0x3b, 0x73, 0xd9, 255)));
                assert_eq!(
                    theme.candidate.selected_label_color,
                    rgba(0x3b, 0x73, 0xd9, 255)
                );
                let background = theme.panel.background;
                let mobile_dark = (u32::from(background.red) * 299
                    + u32::from(background.green) * 587
                    + u32::from(background.blue) * 114)
                    / 1000
                    < 128;
                let text_scheme = if mobile_dark {
                    EffectiveColorScheme::Dark
                } else {
                    EffectiveColorScheme::Light
                };
                let expected = resolve_compiled_theme_yaml("", text_scheme);
                assert_eq!(theme.candidate.foreground, expected.candidate.foreground);
            }
        }
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn appearance_overrides_follow_variants_and_preserve_background_alpha() {
        for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
            let theme = resolve_theme_with_pending_settings(
                None,
                None,
                scheme,
                Some(serde_yaml::from_str(
                    "ui:\n  cornerRadius: 24\n  backgroundColor: '#123456'\n  accentColor: '#ABCDEF'\nlight:\n  panel:\n    background: '#FFFFFF80'\n    cornerRadius: 7\ndark:\n  panel:\n    background: '#00000090'\n    cornerRadius: 8\n",
                ).unwrap()),
            );
            assert_eq!(theme.panel.corner_radius, 24.0);
            assert_eq!(theme.candidate.corner_radius, 24.0 * 9.0 / 13.0);
            assert_eq!(theme.navigation.corner_radius, 24.0 * 8.0 / 13.0);
            assert_eq!(theme.mode_hint.corner_radius, 24.0 * 11.0 / 13.0);
            let alpha = if scheme == EffectiveColorScheme::Light {
                0x80
            } else {
                0x90
            };
            assert_eq!(theme.panel.background, rgba(0x12, 0x34, 0x56, alpha));
            // #123456 is dark, so the dark blend applies in either scheme.
            let weight = 0.42;
            assert_eq!(
                theme.candidate.selected_background,
                mix_color(theme.panel.background, rgba(0xab, 0xcd, 0xef, 255), weight)
            );
            let json = serde_json::to_value(&theme).unwrap();
            assert_eq!(json["ui"]["cornerRadius"], 24.0);
            assert_eq!(json["ui"]["backgroundColor"]["alpha"], 255);
        }
    }

    #[test]
    fn appearance_parsing_clamps_numbers_and_defaults_invalid_values() {
        for (value, expected) in [
            ("-4", Some(0.0)),
            ("99", Some(28.0)),
            ("8.5", Some(8.5)),
            (".nan", None),
            (".inf", None),
            ("'bad'", None),
            ("null", None),
            ("[]", None),
        ] {
            let theme = resolve_theme_with_pending_settings(
                None,
                None,
                EffectiveColorScheme::Light,
                Some(serde_yaml::from_str(&format!("ui:\n  cornerRadius: {value}\n")).unwrap()),
            );
            assert_eq!(theme.ui.corner_radius, expected);
            assert_eq!(theme.panel.corner_radius, expected.unwrap_or(13.0));
        }
        for value in [
            "''",
            "'#12345678'",
            "'#+12345'",
            "'bad'",
            "123",
            "null",
            "[]",
        ] {
            let theme = resolve_theme_with_pending_settings(
                None,
                None,
                EffectiveColorScheme::Light,
                Some(serde_yaml::from_str(&format!("ui:\n  backgroundColor: {value}\n")).unwrap()),
            );
            assert_eq!(theme.ui.background_color, None);
            assert_eq!(theme.panel.background, rgba(0xf8, 0xfa, 0xff, 0xf2));
        }
    }

    #[test]
    fn appearance_writer_preserves_and_clears_overrides_and_unrelated_fields() {
        let path = writer_test_theme_path("appearance");
        fs::write(
            &path,
            "ui:\n  showTrayModeIndicator: false\ncustom: preserved\n",
        )
        .unwrap();
        write_theme_appearance_to_path(
            &path,
            UiColorScheme::Light,
            None,
            Some(Some(99.0)),
            Some("#aabbcc".into()),
        )
        .unwrap();
        write_theme_ui_to_path(&path, UiColorScheme::Dark, None).unwrap();
        let theme = resolve_theme_from_paths(None, Some(&path));
        assert_eq!(theme.ui.corner_radius, Some(28.0));
        assert_eq!(theme.ui.background_color, Some(rgba(0xaa, 0xbb, 0xcc, 255)));
        assert!(!theme.ui.show_tray_mode_indicator);
        let written = fs::read_to_string(&path).unwrap();
        assert!(written.contains("custom: preserved"));
        assert!(write_theme_appearance_to_path(
            &path,
            UiColorScheme::Light,
            None,
            Some(Some(f32::NAN)),
            None
        )
        .is_err());
        assert!(write_theme_appearance_to_path(
            &path,
            UiColorScheme::Light,
            None,
            None,
            Some("#12345678".into())
        )
        .is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), written);
        write_ime_ui_settings_to_path(
            &path,
            UiColorScheme::Light,
            PanelOrientation::Horizontal,
            Some("#123456".into()),
            20.0,
            None,
            String::new(),
        )
        .unwrap();
        let default_light = resolve_theme_from_paths_with_system_scheme(
            None,
            None,
            EffectiveColorScheme::Light,
        );
        let theme = resolve_theme_from_paths(None, Some(&path));
        assert_eq!(theme.ui.corner_radius, default_light.ui.corner_radius);
        assert_eq!(theme.ui.background_color, default_light.ui.background_color);
        let changed = theme_store::current_changed_controls(&path).unwrap();
        assert!(!changed.corner_radius);
        assert!(!changed.background);
        write_theme_appearance_to_path(
            &path,
            UiColorScheme::Light,
            None,
            Some(Some(8.0)),
            Some("#123456".into()),
        )
        .unwrap();
        write_theme_appearance_to_path(
            &path,
            UiColorScheme::Light,
            None,
            Some(None),
            Some(String::new()),
        )
        .unwrap();
        let written: serde_yaml::Value =
            serde_yaml::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert!(written["ui"].get("cornerRadius").is_none());
        assert!(written["ui"].get("backgroundColor").is_none());
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn preview_can_clear_saved_appearance_without_writing_it() {
        let path = std::env::temp_dir().join(format!(
            "keytao-theme-appearance-preview-{}.yaml",
            std::process::id()
        ));
        let saved = "ui:\n  cornerRadius: 28\n  backgroundColor: '#123456'\n";
        fs::write(&path, saved).unwrap();
        let theme = resolve_candidate_panel_preview_from_paths(
            None,
            Some(&path),
            EffectiveColorScheme::Light,
            UiColorScheme::Light,
            "#3B73D9",
            17.0,
            None,
            "",
        )
        .unwrap();
        assert_eq!(theme.panel.corner_radius, 13.0);
        assert_eq!(theme.panel.background, rgba(0xf8, 0xfa, 0xff, 0xf2));
        assert_eq!(theme.ui.corner_radius, None);
        assert_eq!(theme.ui.background_color, None);
        assert_eq!(fs::read_to_string(&path).unwrap(), saved);
        fs::remove_file(path).unwrap();
    }

    #[test]
    fn mobile_theme_writer_updates_ui_and_preserves_other_settings() {
        let path = writer_test_theme_path("mobile");
        fs::write(
            &path,
            "ui:\n  showTrayModeIndicator: false\npanel:\n  orientation: vertical\nfont:\n  size: 27\ncandidate:\n  labelSuffix: ')'\n",
        )
        .unwrap();

        write_theme_ui_to_path(&path, UiColorScheme::Dark, Some("#123456".into())).unwrap();

        let theme = resolve_theme_from_paths(None, Some(&path));
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
        assert_eq!(theme.ui.color_scheme, UiColorScheme::Dark);
        assert_eq!(theme.ui.accent_color, Some(rgba(0x12, 0x34, 0x56, 0xff)));
        assert!(!theme.ui.show_tray_mode_indicator);
        assert_eq!(theme.panel.orientation, PanelOrientation::Vertical);
        assert_eq!(theme.font.size, 27.0);
        assert_eq!(theme.candidate.label_suffix, ")");
    }

    #[test]
    fn mobile_theme_writer_preserves_accent_when_it_is_omitted() {
        let path = writer_test_theme_path("preserve-accent");
        fs::write(
            &path,
            "ui:\n  colorScheme: light\n  accentColor: '#123456'\n",
        )
        .unwrap();

        write_theme_ui_to_path(&path, UiColorScheme::Dark, None).unwrap();

        let written: serde_yaml::Value =
            serde_yaml::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(written["ui"]["colorScheme"].as_str(), Some("dark"));
        assert!(written["ui"].get("accentColor").is_none());
        let source = theme_store::read_current_theme_source(&path)
            .unwrap()
            .unwrap();
        assert_eq!(
            source.value()["common"]["accentColor"].as_str(),
            Some("#123456FF")
        );
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn mobile_theme_writer_removes_accent_when_it_is_explicitly_cleared() {
        let path = writer_test_theme_path("clear-accent");
        write_theme_ui_to_path(&path, UiColorScheme::Dark, Some("#123456".into())).unwrap();
        assert_eq!(
            theme_store::get_theme_adjustments(&path)
                .unwrap()
                .accent_color
                .as_deref(),
            Some("#123456")
        );

        write_theme_ui_to_path(&path, UiColorScheme::Auto, Some(String::new())).unwrap();

        let written: serde_yaml::Value =
            serde_yaml::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(written["ui"]["colorScheme"].as_str(), Some("auto"));
        assert!(written["ui"].get("accentColor").is_none());
        assert!(theme_store::get_theme_adjustments(&path)
            .unwrap()
            .accent_color
            .is_none());
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    #[test]
    fn full_theme_writer_clamps_font_and_rejects_non_finite_values() {
        let path = writer_test_theme_path("full");
        fs::write(&path, "ui:\n  showTrayModeIndicator: false\n").unwrap();

        write_ime_ui_settings_to_path(
            &path,
            UiColorScheme::Auto,
            PanelOrientation::Horizontal,
            Some("#3B73D9".into()),
            99.0,
            None,
            String::new(),
        )
        .unwrap();
        let theme = resolve_theme_from_paths(None, Some(&path));
        assert_eq!(theme.font.size, MAX_CANDIDATE_FONT_SIZE);
        assert!(!theme.ui.show_tray_mode_indicator);
        assert!(write_ime_ui_settings_to_path(
            &path,
            UiColorScheme::Auto,
            PanelOrientation::Horizontal,
            Some("#3B73D9".into()),
            f32::NAN,
            None,
            String::new(),
        )
        .is_err());
        fs::remove_dir_all(path.parent().unwrap()).unwrap();
    }

    fn writer_test_theme_path(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "keytao-theme-writer-{label}-{}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir.join("theme.yaml")
    }

    #[test]
    fn default_theme_yaml_resolves() {
        let theme = ResolvedImeTheme::default();
        assert_eq!(theme.version, THEME_SCHEMA_VERSION);
        assert_eq!(theme.ui.color_scheme, UiColorScheme::Auto);
        assert!(theme.ui.embedded_composition);
        assert!(!theme.ui.hide_candidate_panel);
        assert!(theme.ui.show_tray_mode_indicator);
        assert!(theme.ui.effective_embedded_composition());
        assert_eq!(theme.panel.orientation, PanelOrientation::Horizontal);
        assert_eq!(theme.panel.min_width, 0.0);
        assert_eq!(theme.font.size, 17.0);
        assert_eq!(theme.candidate.label_suffix, ".");
        assert_eq!(
            theme.candidate.selected_border_color,
            rgba(0x5d, 0xa7, 0xd7, 0xff)
        );
        assert_eq!(theme.mode_hint.width, 38.0);
        assert_eq!(theme.mode_hint.height, 30.0);
    }

    #[test]
    fn tray_mode_indicator_defaults_to_visible_when_omitted() {
        let mut ui = UiTheme::default();
        assert!(ui.show_tray_mode_indicator);
        ui.apply(serde_yaml::from_str::<PartialUiTheme>("colorScheme: dark\n").unwrap());
        assert!(ui.show_tray_mode_indicator);
    }

    #[test]
    fn tray_mode_indicator_round_trips_and_preserves_explicit_false() {
        for key in ["showTrayModeIndicator", "show_tray_mode_indicator"] {
            for visible in [true, false] {
                let mut ui = UiTheme::default();
                ui.apply(
                    serde_yaml::from_str::<PartialUiTheme>(&format!("{key}: {visible}\n")).unwrap(),
                );
                ui.apply(PartialUiTheme::default());
                assert_eq!(ui.show_tray_mode_indicator, visible);
                let serialized = serde_json::to_value(&ui).unwrap();
                assert_eq!(serialized["showTrayModeIndicator"], visible);
                assert!(serialized.get("show_tray_mode_indicator").is_none());
                let mut restored = UiTheme::default();
                restored.apply(serde_json::from_value(serialized).unwrap());
                assert_eq!(restored.show_tray_mode_indicator, visible);
            }
        }
    }

    #[test]
    fn hide_candidate_panel_forces_effective_embedded_composition() {
        for hide in [false, true] {
            for embedded in [false, true] {
                let mut theme = ResolvedImeTheme::default();
                let partial = serde_yaml::from_str::<PartialTheme>(&format!(
                    "ui:\n  hideCandidatePanel: {hide}\n  embeddedComposition: {embedded}\n"
                ))
                .unwrap();
                theme.apply(partial);
                assert_eq!(theme.ui.hide_candidate_panel, hide);
                assert_eq!(theme.ui.embedded_composition, embedded);
                assert_eq!(theme.ui.effective_embedded_composition(), hide || embedded);
                let json = serde_json::to_value(&theme).unwrap();
                assert_eq!(json["ui"]["hideCandidatePanel"], hide);
                assert_eq!(json["ui"]["embeddedComposition"], embedded);
                assert_eq!(json["ui"]["effectiveEmbeddedComposition"], hide || embedded);
            }
        }
    }

    #[test]
    fn hide_candidate_panel_accepts_legacy_key_and_rejects_non_boolean() {
        let partial =
            serde_yaml::from_str::<PartialTheme>("ui:\n  hide_candidate_panel: true\n").unwrap();
        let mut theme = ResolvedImeTheme::default();
        theme.apply(partial);
        assert!(theme.ui.hide_candidate_panel);
        assert!(
            serde_yaml::from_str::<PartialTheme>("ui:\n  hideCandidatePanel: wrong\n").is_err()
        );
    }

    #[test]
    fn resolved_default_uses_builtin_theme_yaml() {
        let theme = ResolvedImeTheme::default();
        assert_eq!(theme.panel.orientation, PanelOrientation::Horizontal);
        assert_eq!(theme.candidate.min_height, 28.0);
        assert_eq!(theme.mode_hint.background, rgba(0xf8, 0xfa, 0xff, 0xf2));
        assert_eq!(theme.mode_hint.foreground, rgba(0x26, 0x34, 0x42, 0xff));
    }

    #[test]
    fn resolved_theme_json_carries_no_mobile_layout() {
        let theme = resolve_theme_from_paths(None, None);
        let json = resolved_theme_json(&theme).unwrap();
        assert!(serde_json::from_str::<serde_json::Value>(&json)
            .unwrap()
            .get("keyboard")
            .is_none());
        assert!(!json.contains("\"numberRows\""));
        assert!(!json.contains("\"symbolRows\""));
        assert!(json.contains("\"panel\""));
        assert!(json.contains("\"modeHint\""));
    }

    #[test]
    fn legacy_theme_yaml_with_keyboard_section_still_resolves() {
        let path = std::env::temp_dir().join(format!(
            "keytao-theme-legacy-keyboard-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        fs::write(
            &path,
            "panel:\n  minWidth: 200\nkeyboard:\n  height: 300\n  rows:\n    - [ { label: \"z\", value: \"z\" } ]\ndark:\n  keyboard:\n    height: 320\n",
        )
        .unwrap();

        let theme = resolve_theme_from_paths(None, Some(&path));
        let json = resolved_theme_json(&theme).unwrap();
        fs::remove_file(path).ok();

        assert_eq!(theme.panel.min_width, 200.0);
        assert!(serde_json::from_str::<serde_json::Value>(&json)
            .unwrap()
            .get("keyboard")
            .is_none());
    }

    #[test]
    fn invalid_theme_leaves_keep_other_overrides() {
        let path = writer_test_theme_path("invalid-leaves");
        let defaults = path.with_file_name("defaults.yaml");
        fs::write(
            &defaults,
            "ui:\n  cornerRadius: 19\n  backgroundColor: '#111111'\ncandidate:\n  foreground: '#123456'\n",
        )
        .unwrap();
        let overlays = "ui:\n  cornerRadius: wrong\n  backgroundColor: '#12345'\n\
                        font:\n  size: 26\npanel:\n  orientation: vertical\n\
                        candidate:\n  foreground: '#12345'\n  paddingX: 17\n\
                        dark:\n  candidate:\n    labelColor: '#abcdef'\n    inlineGap: wrong\n\
                        keyboard:\n  rows:\n    - [{ label: 1, value: 1 }]\n";
        fs::write(&path, overlays).unwrap();

        let theme = resolve_theme_from_paths_with_system_scheme(
            Some(&defaults),
            Some(&path),
            EffectiveColorScheme::Dark,
        );
        let layout = resolve_keyboard_from_paths(None, Some(&path)).unwrap();
        fs::remove_dir_all(path.parent().unwrap()).unwrap();

        assert_eq!(layout.rows[0][0].label, "1");
        assert_eq!(theme.ui.corner_radius, Some(19.0));
        assert_eq!(theme.ui.background_color, parse_color("#111111"));
        assert_eq!(theme.font.size, 26.0);
        assert_eq!(theme.panel.orientation, PanelOrientation::Vertical);
        assert_eq!(theme.candidate.foreground, rgba(0x12, 0x34, 0x56, 0xff));
        assert_eq!(theme.candidate.padding_x, 17.0);
        assert_eq!(theme.candidate.label_color, rgba(0xab, 0xcd, 0xef, 0xff));
        let default =
            resolve_compiled_theme_yaml("", EffectiveColorScheme::Dark);
        assert_eq!(theme.candidate.inline_gap, default.candidate.inline_gap);

        let compiled = resolve_compiled_theme_yaml(
            &format!(
                "themeHash: test\nresolvedUi:\n  dark:\n    cornerRadius: 24\n    backgroundColor: '#11223344'\n{overlays}"
            ),
            EffectiveColorScheme::Dark,
        );
        assert_eq!(compiled.ui.corner_radius, Some(24.0));
        assert_eq!(compiled.ui.background_color, parse_color("#11223344"));
        assert_eq!(compiled.candidate.padding_x, 17.0);
    }

    #[test]
    fn user_overlay_merges_and_clamps() {
        let mut theme = ResolvedImeTheme::default();
        let partial = serde_yaml::from_str::<PartialTheme>(
            "font:\n  size: 99\npanel:\n  orientation: vertical\ncandidate:\n  pressedBackground: '#10203040'\n  pressedForeground: '#50607080'\n  selectedBackground: '#11223344'\n",
        )
        .unwrap();
        theme.apply(partial);
        let theme = theme.sanitized();
        assert_eq!(theme.font.size, 36.0);
        assert_eq!(theme.panel.orientation, PanelOrientation::Vertical);
        assert_eq!(
            theme.candidate.pressed_background,
            rgba(0x10, 0x20, 0x30, 0x40)
        );
        assert_eq!(
            theme.candidate.pressed_foreground,
            rgba(0x50, 0x60, 0x70, 0x80)
        );
        assert_eq!(
            theme.candidate.selected_background,
            rgba(0x11, 0x22, 0x33, 0x44)
        );
    }

    #[test]
    fn dark_ui_scheme_applies_dark_variant() {
        let path = std::env::temp_dir().join(format!(
            "keytao-theme-dark-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        fs::write(
            &path,
            "ui:\n  colorScheme: dark\ndark:\n  candidate:\n    foreground: '#010203'\n",
        )
        .unwrap();

        let theme = resolve_theme_from_paths(None, Some(&path));
        fs::remove_file(path).ok();

        assert_eq!(theme.ui.color_scheme, UiColorScheme::Dark);
        assert_eq!(theme.ui.effective_color_scheme, EffectiveColorScheme::Dark);
        assert_eq!(theme.candidate.foreground, rgba(0x01, 0x02, 0x03, 0xff));
    }

    #[test]
    fn auto_ui_scheme_uses_system_variant() {
        let path = std::env::temp_dir().join(format!(
            "keytao-theme-auto-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        fs::write(
            &path,
            "ui:\n  colorScheme: auto\ndark:\n  candidate:\n    foreground: '#0A0B0C'\n",
        )
        .unwrap();

        let theme = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&path),
            EffectiveColorScheme::Dark,
        );
        fs::remove_file(path).ok();

        assert_eq!(theme.ui.color_scheme, UiColorScheme::Auto);
        assert_eq!(theme.ui.effective_color_scheme, EffectiveColorScheme::Dark);
        assert_eq!(theme.candidate.foreground, rgba(0x0a, 0x0b, 0x0c, 0xff));
    }

    #[test]
    fn resolver_does_not_wait_for_a_slow_system_scheme_probe() {
        static CACHE: OnceLock<Mutex<AsyncSystemSchemeCache>> = OnceLock::new();
        let cache = CACHE.get_or_init(Default::default);
        let (started_tx, started_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel();
        let (scheme_tx, scheme_rx) = std::sync::mpsc::channel();
        let reader = std::thread::spawn(move || {
            let resolver = ThemeResolver::new(None, None);
            let theme = resolver.current_with_system_probe(
                || {
                    assert!(resolver.cache.try_lock().is_ok());
                    background_system_effective_color_scheme(cache, move || {
                        started_tx.send(()).unwrap();
                        release_rx.recv().unwrap();
                        EffectiveColorScheme::Dark
                    })
                },
                None,
            );
            scheme_tx.send(theme.ui.effective_color_scheme).unwrap();
        });

        let timeout = Duration::from_secs(5);
        started_rx.recv_timeout(timeout).unwrap();
        let initial_scheme = scheme_rx.recv_timeout(timeout);
        release_tx.send(()).unwrap();
        reader.join().unwrap();
        assert_eq!(initial_scheme.unwrap(), EffectiveColorScheme::Light);
    }

    #[test]
    fn resolver_ignores_system_changes_until_auto_is_selected() {
        let path = std::env::temp_dir().join(format!(
            "keytao-theme-resolver-scheme-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        fs::write(&path, "ui:\n  colorScheme: light\n").unwrap();
        let mut resolver = ThemeResolver::with_system_scheme(
            None,
            Some(path.clone()),
            Some(EffectiveColorScheme::Light),
        );
        assert_eq!(
            resolver.current().ui.effective_color_scheme,
            EffectiveColorScheme::Light
        );
        let fixed_signature = resolver.cache.lock().unwrap().signature.clone();

        resolver.system_scheme = Some(EffectiveColorScheme::Dark);
        assert_eq!(
            resolver.current().ui.effective_color_scheme,
            EffectiveColorScheme::Light
        );
        assert_eq!(resolver.cache.lock().unwrap().signature, fixed_signature);

        fs::write(
            &path,
            "ui:\n  colorScheme: auto\ndark:\n  candidate:\n    foreground: '#0A0B0C'\n",
        )
        .unwrap();
        let theme = resolver.current();
        fs::remove_file(path).ok();
        assert_eq!(theme.ui.color_scheme, UiColorScheme::Auto);
        assert_eq!(theme.ui.effective_color_scheme, EffectiveColorScheme::Dark);
        assert_eq!(theme.candidate.foreground, rgba(0x0a, 0x0b, 0x0c, 0xff));
    }

    #[test]
    fn preview_pending_settings_override_saved_values_before_variant_resolution() {
        let path = std::env::temp_dir().join(format!(
            "keytao-theme-preview-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        let saved = "ui:\n  colorScheme: dark\n  accentColor: '#FFFFFF'\nfont:\n  size: 36\nlight:\n  font:\n    size: 30\n  panel:\n    background: '#102030'\n  candidate:\n    foreground: '#010203'\ndark:\n  candidate:\n    foreground: '#AABBCC'\n";
        fs::write(&path, saved).unwrap();

        let theme = resolve_candidate_panel_preview_from_paths(
            None,
            Some(&path),
            EffectiveColorScheme::Dark,
            UiColorScheme::Light,
            "123456",
            15.0,
            None,
            "",
        )
        .unwrap();

        assert_eq!(fs::read_to_string(&path).unwrap(), saved);
        fs::remove_file(path).ok();
        assert_eq!(theme.ui.color_scheme, UiColorScheme::Light);
        assert_eq!(theme.ui.effective_color_scheme, EffectiveColorScheme::Light);
        assert_eq!(theme.ui.accent_color, Some(rgba(0x12, 0x34, 0x56, 0xff)));
        assert_eq!(theme.font.size, 15.0);
        assert_eq!(theme.candidate.foreground, rgba(0x01, 0x02, 0x03, 0xff));
        assert_eq!(
            theme.candidate.selected_label_color,
            rgba(0x12, 0x34, 0x56, 0xff)
        );
        // #102030 is dark, so the accent blends with the dark weights.
        assert_eq!(theme.candidate.selected_background, rgba(17, 40, 64, 255));
    }

    #[test]
    fn preview_auto_scheme_uses_supplied_brightness() {
        let current = resolve_theme_from_paths(None, None);
        let bg = current
            .ui
            .background_color
            .map(|c| format!("#{:02X}{:02X}{:02X}", c.red, c.green, c.blue))
            .unwrap_or_default();
        let accent = current
            .ui
            .accent_color
            .map(|c| format!("#{:02X}{:02X}{:02X}", c.red, c.green, c.blue))
            .unwrap_or_else(|| "#1C1C1A".into());
        for system_scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
            let theme = resolve_candidate_panel_preview_from_paths(
                None,
                None,
                system_scheme,
                UiColorScheme::Auto,
                &accent,
                current.font.size,
                current.ui.corner_radius,
                &bg,
            )
            .unwrap();
            assert_eq!(theme.ui.color_scheme, UiColorScheme::Auto);
            assert_eq!(theme.ui.effective_color_scheme, system_scheme);
            let expected = resolve_theme_from_paths_with_system_scheme(None, None, system_scheme);
            assert_eq!(theme.panel.background, expected.panel.background);
        }
    }

    #[test]
    fn scaled_candidate_panel_scales_metrics_without_reclamping() {
        let base = ResolvedImeTheme::default();
        assert_eq!(
            resolved_theme_json(&scaled_candidate_panel(&base)).unwrap(),
            resolved_theme_json(&base).unwrap()
        );
        for font_size in [10.0, 20.0, 36.0] {
            let mut theme = base.clone();
            theme.font.size = font_size;
            let scaled = scaled_candidate_panel(&theme);
            let scale = font_size / base.font.size;
            assert_eq!(scaled.font.size, font_size);
            for (actual, original) in [
                (scaled.font.label_size, base.font.label_size),
                (scaled.font.comment_size, base.font.comment_size),
                (scaled.font.preedit_size, base.font.preedit_size),
                (scaled.panel.padding_x, base.panel.padding_x),
                (scaled.panel.padding_y, base.panel.padding_y),
                (scaled.panel.padding_top, base.panel.padding_top),
                (scaled.panel.padding_right, base.panel.padding_right),
                (scaled.panel.padding_bottom, base.panel.padding_bottom),
                (scaled.panel.padding_left, base.panel.padding_left),
                (scaled.panel.gap, base.panel.gap),
                (scaled.panel.preedit_gap, base.panel.preedit_gap),
                (scaled.candidate.padding_x, base.candidate.padding_x),
                (scaled.candidate.padding_y, base.candidate.padding_y),
                (scaled.candidate.inline_gap, base.candidate.inline_gap),
                (scaled.candidate.min_height, base.candidate.min_height),
                (scaled.navigation.button_size, base.navigation.button_size),
            ] {
                assert_eq!(actual, original * scale);
            }
            assert_eq!(theme.candidate.min_height, base.candidate.min_height);
        }
    }

    #[test]
    fn preview_scales_only_candidate_metrics_without_reclamping() {
        let base = resolve_candidate_panel_preview_from_paths(
            None,
            None,
            EffectiveColorScheme::Light,
            UiColorScheme::Light,
            "#3B73D9",
            20.0,
            None,
            "",
        )
        .unwrap();
        let small = resolve_candidate_panel_preview_from_paths(
            None,
            None,
            EffectiveColorScheme::Light,
            UiColorScheme::Light,
            "#3B73D9",
            10.0,
            None,
            "",
        )
        .unwrap();
        let scale = 10.0 / base.font.size;
        assert_eq!(small.font.size, 10.0);
        assert_eq!(small.font.label_size, base.font.label_size * scale);
        assert_eq!(small.font.comment_size, base.font.comment_size * scale);
        assert_eq!(small.font.preedit_size, base.font.preedit_size * scale);
        assert_eq!(small.panel.padding_x, base.panel.padding_x * scale);
        assert_eq!(small.panel.padding_y, base.panel.padding_y * scale);
        assert_eq!(small.panel.gap, base.panel.gap * scale);
        assert_eq!(small.panel.preedit_gap, base.panel.preedit_gap * scale);
        assert_eq!(small.candidate.padding_x, base.candidate.padding_x * scale);
        assert_eq!(small.candidate.padding_y, base.candidate.padding_y * scale);
        assert_eq!(small.candidate.inline_gap, base.candidate.inline_gap * scale);
        assert_eq!(small.candidate.min_height, base.candidate.min_height * scale);
        assert_eq!(small.navigation.button_size, base.navigation.button_size * scale);
        assert_eq!(small.panel.corner_radius, base.panel.corner_radius);
        assert_eq!(small.panel.min_width, base.panel.min_width);
        assert_eq!(small.panel.max_width, base.panel.max_width);
        assert_eq!(small.candidate.corner_radius, base.candidate.corner_radius);
        assert_eq!(small.candidate.max_width, base.candidate.max_width);
        assert_eq!(
            small.navigation.corner_radius,
            base.navigation.corner_radius
        );
        assert_eq!(small.mode_hint.font_size, base.mode_hint.font_size);
    }

    #[test]
    fn night_mode_alias_selects_dark_scheme() {
        let mut theme = ResolvedImeTheme::default();
        let partial = serde_yaml::from_str::<PartialTheme>("ui:\n  nightMode: true\n").unwrap();
        theme.apply(partial);

        assert_eq!(theme.ui.color_scheme, UiColorScheme::Dark);
    }

    #[test]
    fn accent_color_derives_highlight_colors() {
        for (scheme, background, foreground) in [
            (
                EffectiveColorScheme::Light,
                rgba(0xf8, 0xfa, 0xff, 0xf2),
                rgba(0x26, 0x34, 0x42, 0xff),
            ),
            (
                EffectiveColorScheme::Dark,
                rgba(0x2d, 0x4b, 0x63, 0xff),
                rgba(0xff, 0xff, 0xff, 0xff),
            ),
        ] {
            let mut theme = resolve_compiled_theme_yaml("", scheme);
            theme.ui.accent_color = Some(rgba(0x12, 0x34, 0x56, 0xff));
            theme.apply_accent_color(rgba(0x12, 0x34, 0x56, 0xff));

            assert_eq!(
                theme.candidate.selected_label_color,
                rgba(0x12, 0x34, 0x56, 0xff)
            );
            assert_eq!(theme.mode_hint.background, background);
            assert_eq!(theme.mode_hint.foreground, foreground);
            assert_eq!(theme.mode_hint.border_color, rgba(0x12, 0x34, 0x56, 0xff));
        }
    }

    #[test]
    fn candidate_model_uses_select_keys_and_capabilities() {
        let theme = ResolvedImeTheme::default();
        let model = theme.candidate_panel_model(
            CandidatePanelInput {
                preedit: "abc".to_string(),
                candidates: vec![ThemeCandidate {
                    text: "这".to_string(),
                    comment: Some("~a".to_string()),
                    ..ThemeCandidate::default()
                }],
                highlighted_candidate_index: 0,
                page: 1,
                is_last_page: false,
                select_keys: Some("asdf".to_string()),
            },
            &UiCapabilities::full_custom(),
        );
        assert_eq!(model.preedit.as_deref(), Some("abc"));
        assert_eq!(model.candidates[0].label, "a.");
        assert!(model.candidates[0].selected);
        assert!(model.navigation.can_go_previous);
        assert!(model.navigation.can_go_next);
    }

    #[test]
    fn navigation_hide_flags_control_each_orientation_and_embedded_combination() {
        let cases = [
            (PanelOrientation::Horizontal, false, "hideHorizontal"),
            (PanelOrientation::Horizontal, true, "hideHorizontalEmbedded"),
            (PanelOrientation::Vertical, false, "hideVertical"),
            (PanelOrientation::Vertical, true, "hideVerticalEmbedded"),
        ];
        for &(orientation, embedded, key) in &cases {
            let yaml = format!(
                "ui:\n  embeddedComposition: {embedded}\npanel:\n  orientation: {}\nnavigation:\n  {key}: true\n",
                if orientation == PanelOrientation::Vertical { "vertical" } else { "horizontal" }
            );
            let theme = resolve_compiled_theme_yaml(&yaml, EffectiveColorScheme::Light);
            for &(test_orientation, test_embedded, _) in &cases {
                let mut t = theme.clone();
                t.panel.orientation = test_orientation;
                t.ui.embedded_composition = test_embedded;
                let model = t.candidate_panel_model(
                    CandidatePanelInput {
                        preedit: if test_embedded { String::new() } else { "f".into() },
                        candidates: vec![ThemeCandidate {
                            text: "这".into(),
                            comment: None,
                            ..ThemeCandidate::default()
                        }],
                        highlighted_candidate_index: 0,
                        page: 1,
                        is_last_page: false,
                        select_keys: None,
                    },
                    &UiCapabilities::full_custom(),
                );
                let should_hide =
                    test_orientation == orientation && test_embedded == embedded;
                assert_eq!(
                    model.navigation.can_go_previous, !should_hide,
                    "key={key} test=({test_orientation:?}, {test_embedded})"
                );
                assert_eq!(
                    model.navigation.can_go_next, !should_hide,
                    "key={key} test=({test_orientation:?}, {test_embedded})"
                );
            }
        }
    }

    #[test]
    fn candidate_panel_max_width_defaults_none_clamps_and_survives_compile() {
        let default_theme = ResolvedImeTheme::default();
        assert_eq!(default_theme.ui.candidate_panel_max_width, None);

        for (yaml, expected) in [
            ("ui:\n  candidatePanelMaxWidth: 520\n", Some(520.0)),
            ("ui:\n  candidate_panel_max_width: 640\n", Some(640.0)),
            (
                "ui:\n  candidatePanelMaxWidth: 100\n",
                Some(MIN_CANDIDATE_PANEL_MAX_WIDTH),
            ),
            (
                "ui:\n  candidatePanelMaxWidth: 9999\n",
                Some(MAX_CANDIDATE_PANEL_MAX_WIDTH),
            ),
            ("ui:\n  candidatePanelMaxWidth: null\n", None),
        ] {
            let theme = resolve_compiled_theme_yaml(yaml, EffectiveColorScheme::Light);
            assert_eq!(theme.ui.candidate_panel_max_width, expected, "{yaml}");
        }

        let source = source::parse_theme_source_json(
            r#"{"version":3,"meta":{"id":"my.maxw","name":"MaxW","appearance":"both"}}"#,
        )
        .unwrap();
        let compiled =
            source::compile_theme(&source, "ui:\n  candidatePanelMaxWidth: 720\n").unwrap();
        let resolved = resolve_compiled_theme_yaml(&compiled, EffectiveColorScheme::Dark);
        assert_eq!(resolved.ui.candidate_panel_max_width, Some(720.0));
        let json: serde_json::Value =
            serde_json::from_str(&resolved_renderer_theme_json(&resolved).unwrap()).unwrap();
        assert_eq!(json["ui"]["candidatePanelMaxWidth"], 720.0);
    }

    #[test]
    fn mode_hint_outline_is_configurable_per_appearance() {
        let source = source::parse_theme_source_json(
            r##"{"version":3,"meta":{"id":"my.outline","name":"Outline"},"light":{"pc":{"panel":{"backgroundImage":"ink-mist"},"modeHint":{"foreground":"#1A2836"}}}}"##,
        ).unwrap();
        let light = source::resolve_theme_source(&source, EffectiveColorScheme::Light);
        assert_eq!(light.mode_hint.foreground, rgba(26, 40, 54, 255));
        assert_eq!(light.mode_hint_outline_color(), rgba(255, 255, 255, 255));

        let edited = editor::edit_theme_source_field(
            &source,
            "light",
            "pc.modeHint.textOutlineColor",
            Some(serde_json::json!("#AABBCC80")),
        ).unwrap();
        let compiled = source::compile_theme(&edited, "").unwrap();
        let light = resolve_compiled_theme_yaml(&compiled, EffectiveColorScheme::Light);
        let dark = resolve_compiled_theme_yaml(&compiled, EffectiveColorScheme::Dark);
        assert_eq!(light.mode_hint.foreground, rgba(26, 40, 54, 255));
        assert_eq!(light.mode_hint_outline_color(), rgba(170, 187, 204, 128));
        assert!(dark.mode_hint.text_outline_color.is_none());

        let renderer: serde_json::Value =
            serde_json::from_str(&resolved_renderer_theme_json(&light).unwrap()).unwrap();
        assert_eq!(renderer["modeHint"]["textOutlineColor"]["alpha"], 128);
        assert_eq!(renderer["modeHint"]["foreground"]["red"], 26);
    }

    #[test]
    fn retry_replace_retries_only_windows_sharing_access_lock_errors_up_to_one_second() {
        // On Windows, os error 5, 32, 33 retry and succeed once transient lock clears.
        for code in [5, 32, 33] {
            let mut attempts = 0;
            let mut sleeps = Vec::new();
            let result = retry_replace_with(
                || {
                    attempts += 1;
                    if attempts < 3 {
                        Err(std::io::Error::from_raw_os_error(code))
                    } else {
                        Ok(code)
                    }
                },
                |d| sleeps.push(d),
                true,
            );
            assert_eq!(result.unwrap(), code);
            assert_eq!(attempts, 3);
            assert_eq!(
                sleeps,
                vec![Duration::from_millis(10), Duration::from_millis(20)]
            );
        }

        // Permanent os error 32 stops after ~1s total delay.
        let mut attempts = 0;
        let mut total_sleep = Duration::ZERO;
        let err = retry_replace_with(
            || -> std::io::Result<()> {
                attempts += 1;
                Err(std::io::Error::from_raw_os_error(32))
            },
            |d| total_sleep += d,
            true,
        )
        .unwrap_err();
        assert_eq!(err.raw_os_error(), Some(32));
        assert_eq!(attempts, WINDOWS_REPLACE_DELAYS_MS.len() + 1);
        assert_eq!(total_sleep, Duration::from_millis(1000));

        // Non-matching errors on Windows never retry.
        for err in [
            std::io::Error::from_raw_os_error(2),
            std::io::Error::from_raw_os_error(183),
            std::io::Error::new(std::io::ErrorKind::PermissionDenied, "synthetic"),
            std::io::Error::other("other"),
        ] {
            let mut attempts = 0;
            let mut sleeps = 0;
            let _ = retry_replace_with(
                || -> std::io::Result<()> {
                    attempts += 1;
                    Err(std::io::Error::new(err.kind(), err.to_string()))
                },
                |_| sleeps += 1,
                true,
            );
            assert_eq!(attempts, 1);
            assert_eq!(sleeps, 0);
        }

        // On non-Windows, even os error 5/32/33 never retry.
        for code in [5, 32, 33] {
            let mut attempts = 0;
            let mut sleeps = 0;
            let err = retry_replace_with(
                || -> std::io::Result<()> {
                    attempts += 1;
                    Err(std::io::Error::from_raw_os_error(code))
                },
                |_| sleeps += 1,
                false,
            )
            .unwrap_err();
            assert_eq!(err.raw_os_error(), Some(code));
            assert_eq!(attempts, 1);
            assert_eq!(sleeps, 0);
        }
    }

    #[test]
    fn write_file_atomic_closes_temp_file_before_rename_and_retries_temp_removal() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-atomic-close-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _cleanup = Cleanup(dir.clone());

        // 1. Success path: locking the writer's open File in `on_open` proves the writer
        //    closed it before `rename` runs (probing `lock_file` inside `rename` succeeds).
        let target = dir.join("theme.yaml");
        let mut rename_saw_closed = false;
        write_file_atomic_with(
            &target,
            b"version: 2\n",
            |file| file_lock::lock_file(file, false).unwrap(),
            |tmp, dst| {
                let probe = fs::OpenOptions::new().write(true).open(tmp).unwrap();
                file_lock::lock_file(&probe, false)
                    .expect("temp file handle must be closed before rename");
                drop(probe);
                rename_saw_closed = true;
                fs::rename(tmp, dst)
            },
            |_| unreachable!("remove_temp should not run on success"),
        )
        .unwrap();
        assert!(rename_saw_closed);
        assert_eq!(fs::read_to_string(&target).unwrap(), "version: 2\n");

        // 2. Failure path: temp removal also sees the closed handle and retries Windows os error 32.
        let target2 = dir.join("failed.yaml");
        let mut remove_attempts = 0;
        let mut remove_sleeps = Vec::new();
        let err = write_file_atomic_with(
            &target2,
            b"version: 2\n",
            |file| file_lock::lock_file(file, false).unwrap(),
            |_tmp, _dst| Err(std::io::Error::from_raw_os_error(32)),
            |tmp| {
                let probe = fs::OpenOptions::new().write(true).open(tmp).unwrap();
                file_lock::lock_file(&probe, false)
                    .expect("temp file handle must be closed before removal");
                drop(probe);
                retry_replace_with(
                    || {
                        remove_attempts += 1;
                        if remove_attempts < 2 {
                            Err(std::io::Error::from_raw_os_error(32))
                        } else {
                            fs::remove_file(tmp)
                        }
                    },
                    |d| remove_sleeps.push(d),
                    true,
                )
            },
        )
        .unwrap_err();
        assert_eq!(err.raw_os_error(), Some(32));
        assert_eq!(remove_attempts, 2);
        assert_eq!(remove_sleeps, vec![Duration::from_millis(10)]);
        assert!(fs::read_dir(&dir).unwrap().count() == 1); // only target remains, no leftover .tmp
    }

    #[test]
    fn theme_resolver_cached_within_reuses_arc_and_invalidates() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-theme-resolver-cache-ttl-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let theme_path = dir.join("theme.yaml");
        theme_store::apply_theme(&theme_path, "keytao.ridge").unwrap();

        let resolver = ThemeResolver::with_system_scheme(
            None,
            Some(theme_path.clone()),
            Some(EffectiveColorScheme::Light),
        );
        let first = resolver.current_cached_within(Duration::from_secs(60));
        // Overwrite file within TTL: cached_within must reuse the exact Arc without disk I/O.
        theme_store::apply_theme(&theme_path, "keytao.sky").unwrap();
        for _ in 0..100 {
            let next = resolver.current_cached_within(Duration::from_secs(60));
            assert!(
                Arc::ptr_eq(&first, &next),
                "current_cached_within must reuse cached Arc during cooldown"
            );
        }

        // Invalidation immediately reloads the updated theme on the next call.
        resolver.invalidate();
        let reloaded = resolver.current_cached_within(Duration::from_secs(60));
        assert!(!Arc::ptr_eq(&first, &reloaded));
        assert_ne!(first.panel.background, reloaded.panel.background);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn proof_3_3_theme_resolver_notices_same_mtime_same_size_change_after_ttl() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-theme-stale-proof-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let theme_path = dir.join("theme.yaml");
        let yaml1 = "version: 2\nui:\n  colorScheme: light\n  accentColor: '#1E6BFC'\n";
        let yaml2 = "version: 2\nui:\n  colorScheme: light\n  accentColor: '#FF3B30'\n";
        assert_eq!(yaml1.len(), yaml2.len());
        fs::write(&theme_path, yaml1).unwrap();
        let orig_mtime = fs::metadata(&theme_path).unwrap().modified().unwrap();

        let resolver = ThemeResolver::with_system_scheme(
            None,
            Some(theme_path.clone()),
            Some(EffectiveColorScheme::Light),
        );
        let t1 = resolver.current_cached_within(Duration::from_millis(10));
        assert_eq!(
            t1.ui.accent_color,
            Some(RgbaColor {
                red: 0x1E,
                green: 0x6B,
                blue: 0xFC,
                alpha: 255,
            })
        );

        fs::write(&theme_path, yaml2).unwrap();
        let f = fs::OpenOptions::new().write(true).open(&theme_path).unwrap();
        f.set_modified(orig_mtime).unwrap();
        drop(f);

        std::thread::sleep(Duration::from_millis(20));
        let t2 = resolver.current_cached_within(Duration::from_millis(10));
        let _ = fs::remove_dir_all(&dir);
        assert_ne!(
            t1.ui.accent_color, t2.ui.accent_color,
            "ThemeResolver missed same-mtime same-size theme.yaml change after TTL (accent stayed {:?})",
            t2.ui.accent_color
        );
    }
}
