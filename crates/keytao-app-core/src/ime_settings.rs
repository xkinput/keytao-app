#[cfg(any(target_os = "android", target_os = "ios"))]
use crate::addon::android_ime_config_path;
#[cfg(not(any(target_os = "android", target_os = "ios")))]
use crate::scheme_files::yaml_child_mapping;
use crate::{
    CoreError, ime_host::ImeHost, ime_paths::*,
    scheme_files::write_file_atomic,
};
use keytao_core::{InputHabitsSettings, PredictionSettings, english_mode::SETTINGS_FILE};
use serde::{Deserialize, Serialize};
use std::path::Path;
use std::path::PathBuf;

pub fn read_candidate_page_size(root: &Path) -> Option<u8> {
    let config: serde_json::Value =
        std::fs::read(root.join(SETTINGS_FILE))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())?;
    config["candidatePageSize"]
        .as_u64()
        .filter(|size| (1..=10).contains(size))
        .map(|size| size as u8)
}

pub fn set_candidate_page_size(root: &Path, size: Option<u8>) -> Result<Option<u8>, String> {
    if size.is_some_and(|size| !(1..=10).contains(&size)) {
        return Err("Candidate page size must be between 1 and 10".into());
    }
    update_ime_settings(root, "candidatePageSize", size.map(Into::into))?;
    Ok(size)
}

fn update_ime_settings(
    root: &Path,
    key: &str,
    value: Option<serde_json::Value>,
) -> Result<(), String> {
    let _ = crate::packages::safe_path(root, SETTINGS_FILE)?;
    keytao_core::english_mode::update_ime_settings_json(root, "IME settings", |object| {
        if let Some(value) = value {
            object.insert(key.into(), value);
        } else {
            object.remove(key);
        }
    })
}

const CLOUD_PREDICTION_SETTING: &str = "cloudPrediction";

fn normalize_cloud_prediction_settings(mut settings: PredictionSettings) -> PredictionSettings {
    settings.delay_ms = settings.delay_ms.clamp(200, 2_000);
    settings.context_chars = settings.context_chars.clamp(4, 64);
    settings
}

fn read_cloud_prediction_settings(root: &Path) -> PredictionSettings {
    let path = root.join(SETTINGS_FILE);
    let settings = std::fs::symlink_metadata(&path)
        .ok()
        .filter(std::fs::Metadata::is_file)
        .and_then(|_| std::fs::read(path).ok())
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .and_then(|mut config| {
            let value = config.get_mut(CLOUD_PREDICTION_SETTING)?;
            value.is_object().then_some(())?;
            serde_json::from_value(value.take()).ok()
        });
    normalize_cloud_prediction_settings(settings.unwrap_or_default())
}

pub fn get_cloud_prediction_settings(host: impl ImeHost) -> Result<PredictionSettings, String> {
    Ok(read_cloud_prediction_settings(&host.user_root()?))
}

pub fn set_cloud_prediction_settings(
    host: impl ImeHost,
    settings: PredictionSettings,
) -> Result<PredictionSettings, String> {
    let root = host.user_root()?;
    let settings = normalize_cloud_prediction_settings(settings);
    let value = serde_json::to_value(&settings).map_err(|error| error.to_string())?;
    update_ime_settings(&root, CLOUD_PREDICTION_SETTING, Some(value))?;
    host.write_reload_stamp(&root)?;
    Ok(settings)
}

pub(crate) fn set_input_habits_settings(
    host: impl ImeHost,
    settings: InputHabitsSettings,
) -> Result<InputHabitsSettings, String> {
    let root = host.user_root()?;
    let _ = crate::packages::safe_path(&root, SETTINGS_FILE)?;
    let updated = InputHabitsSettings::write_enabled(&root, settings.enabled)?;
    let _ = keytao_core::memory_mailbox::set_enabled(&root, updated.enabled);
    #[cfg(target_os = "windows")]
    host.publish_english_settings(
        keytao_core::english_mode::read_english_mode(&root)
            == keytao_core::english_mode::EnglishMode::Schema,
    )?;
    host.write_reload_stamp(&root)?;
    Ok(updated)
}

pub(crate) fn clear_input_habits(host: impl ImeHost) -> Result<(), String> {
    let root = host.user_root()?;
    let habits_dir = host.input_habits_dir()?;
    keytao_core::input_habits::HabitStore::clear_on_disk(&habits_dir)?;
    keytao_core::notify_input_habits_cleared(&habits_dir);
    host.write_reload_stamp(&root)?;
    Ok(())
}

#[derive(Serialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct ImeUiSettings {
    pub color_scheme: keytao_theme::UiColorScheme,
    pub effective_color_scheme: keytao_theme::EffectiveColorScheme,
    pub orientation: keytao_theme::PanelOrientation,
    pub embedded_composition: bool,
    pub hide_candidate_panel: bool,
    pub show_tray_mode_indicator: bool,
    pub candidate_panel_max_width: Option<f32>,
    pub effective_embedded_composition: bool,
    pub accent_color: String,
    pub accent_color_override: Option<String>,
    pub font_size: f32,
    pub corner_radius: Option<f32>,
    pub background_color: String,
    pub theme_path: Option<String>,
    pub theme_exists: bool,
    pub reload_stamp_path: Option<String>,
    pub reload_stamp_signature: Option<String>,
    pub message: String,
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn ime_theme_path() -> Result<PathBuf, String> {
    #[cfg(test)]
    if let Some(root) = TEST_IME_DATA_ROOT.with(|root| root.borrow().clone()) {
        return Ok(root.join("theme.yaml"));
    }
    keytao_theme::default_user_theme_path().ok_or("Cannot determine keytao data directory".into())
}

fn ime_ui_settings_from_paths(
    theme_path: PathBuf,
    reload_stamp_path: Option<PathBuf>,
    message: String,
) -> Result<ImeUiSettings, String> {
    if (theme_path.is_file() || keytao_theme::theme_store::has_adjustments_file(&theme_path))
        && let Err(error) = keytao_theme::theme_store::refresh_current_theme(&theme_path)
    {
        tracing::warn!(%error, "Failed to refresh theme; reading with resolver defaults");
    }
    let theme = keytao_theme::ThemeResolver::new(None, Some(theme_path.clone())).current();
    if cfg!(any(target_os = "android", target_os = "ios"))
        || [
            theme.panel.background_image.as_deref(),
            theme.mobile["keyboard"]["backgroundImage"].as_str(),
        ]
        .into_iter()
        .flatten()
        .any(crate::theme_library::is_bundled_background)
    {
        if let Err(error) = crate::theme_library::install_theme_backgrounds(&theme_path) {
            tracing::warn!(%error, "Could not install theme backgrounds");
        }
    }
    let (reload_stamp_path, reload_stamp_signature) = reload_stamp_path
        .map(|path| {
            let signature = file_signature(&path);
            (Some(path_string(path)), Some(signature))
        })
        .unwrap_or((None, None));
    let accent_color = theme
        .ui
        .accent_color
        .unwrap_or(theme.candidate.selected_label_color);
    let accent_color_override = theme
        .ui
        .accent_color
        .filter(|_| {
            !keytao_theme::theme_store::accent_comes_with_theme(&theme_path, &theme.ui)
        })
        .map(color_to_hex);
    Ok(ImeUiSettings {
        color_scheme: theme.ui.color_scheme,
        effective_color_scheme: theme.ui.effective_color_scheme,
        orientation: theme.panel.orientation,
        embedded_composition: theme.ui.embedded_composition,
        hide_candidate_panel: theme.ui.hide_candidate_panel,
        show_tray_mode_indicator: theme.ui.show_tray_mode_indicator,
        candidate_panel_max_width: theme.ui.candidate_panel_max_width,
        effective_embedded_composition: theme.ui.effective_embedded_composition(),
        accent_color: color_to_hex(accent_color),
        accent_color_override,
        font_size: theme.font.size,
        corner_radius: theme.ui.corner_radius,
        background_color: theme
            .ui
            .background_color
            .map(color_to_hex)
            .unwrap_or_default(),
        theme_exists: theme_path.is_file(),
        theme_path: Some(path_string(theme_path)),
        reload_stamp_path,
        reload_stamp_signature,
        message,
    })
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn ime_ui_settings_with_message(message: String) -> Result<ImeUiSettings, String> {
    let theme_path = ime_theme_path()?;
    let reload_stamp_path = reload_stamp_path();
    ime_ui_settings_from_paths(theme_path, reload_stamp_path, message)
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn write_ime_ui_settings(
    color_scheme: keytao_theme::UiColorScheme,
    orientation: keytao_theme::PanelOrientation,
    accent_color: Option<String>,
    font_size: f32,
    corner_radius: Option<f32>,
    background_color: String,
    changed_fields: Option<u8>,
) -> Result<(), String> {
    let theme_path = ime_theme_path()?;
    keytao_theme::write_ime_ui_settings_to_path_with_changes(
        &theme_path,
        color_scheme,
        orientation,
        accent_color,
        font_size,
        corner_radius,
        background_color,
        changed_fields,
    )
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn write_ime_embedded_composition(embedded: bool) -> Result<(), String> {
    let theme_path = ime_theme_path()?;
    write_ime_embedded_composition_to_path(theme_path, embedded)
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn write_ime_embedded_composition_to_path(
    theme_path: PathBuf,
    embedded: bool,
) -> Result<(), String> {
    write_ime_ui_value_to_path(
        theme_path,
        "embeddedComposition",
        "embedded_composition",
        Some(embedded.into()),
    )
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn write_ime_hide_candidate_panel_to_path(theme_path: PathBuf, hide: bool) -> Result<(), String> {
    write_ime_ui_value_to_path(
        theme_path,
        "hideCandidatePanel",
        "hide_candidate_panel",
        Some(hide.into()),
    )
}

/// Set `ui.<key>`, or remove it when `value` is `None`.
#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn write_ime_ui_value_to_path(
    theme_path: PathBuf,
    key: &str,
    legacy_key: &str,
    value: Option<serde_yaml::Value>,
) -> Result<(), String> {
    if let Some(parent) = theme_path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("创建主题目录失败: {e}"))?;
    }
    let mut root = keytao_theme::theme_store::read_theme_for_update(&theme_path)?;
    let mapping = root
        .as_mapping_mut()
        .ok_or("主题配置根节点必须是 YAML mapping")?;
    mapping
        .entry(serde_yaml::Value::String("version".into()))
        .or_insert_with(|| {
            serde_yaml::Value::Number(serde_yaml::Number::from(keytao_theme::THEME_SCHEMA_VERSION))
        });
    let ui_mapping = yaml_child_mapping(mapping, "ui", "主题 UI 配置必须是 YAML mapping")?;
    ui_mapping.remove(&serde_yaml::Value::String(legacy_key.into()));
    let key = serde_yaml::Value::String(key.into());
    if let Some(value) = value {
        ui_mapping.insert(key, value);
    } else {
        ui_mapping.remove(&key);
    }
    let content = serde_yaml::to_string(&root).map_err(|e| format!("序列化主题配置失败: {e}"))?;
    write_file_atomic(&theme_path, content.as_bytes())
        .map_err(|e| format!("写入主题配置失败 {}: {e}", theme_path.display()))
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
fn write_ime_candidate_panel_max_width_to_path(
    theme_path: PathBuf,
    max_width: Option<f32>,
) -> Result<(), String> {
    let normalized = max_width
        .map(keytao_theme::normalize_candidate_panel_max_width)
        .transpose()?;
    write_ime_ui_value_to_path(
        theme_path,
        "candidatePanelMaxWidth",
        "candidate_panel_max_width",
        normalized.map(|value| f64::from(value).into()),
    )
}

fn color_to_hex(color: keytao_theme::RgbaColor) -> String {
    format!("#{:02X}{:02X}{:02X}", color.red, color.green, color.blue)
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct AndroidImeInputSettings {
    pub haptics_enabled: bool,
    pub haptic_intensity: u8,
    pub enter_key_behavior: String,
    pub key_preview_enabled: bool,
    pub long_press_delay_ms: u16,
    pub keyboard_height_scale: u8,
    pub delete_speed: String,
    pub english_mode: String,
    pub backspace_gesture_mode: String,
    pub keyboard_height_dp: u16,
    pub candidate_bar_height_dp: u8,
    pub swipe_threshold_dp: f32,
    pub key_sound_enabled: bool,
    pub key_sound_volume: u8,
    pub key_hint_visible: bool,
    pub mnemonic_hints_enabled: bool,
    pub flick_keys_enabled: bool,
    pub number_row_enabled: bool,
    pub candidate_font_scale: f32,
    pub double_space_period_enabled: bool,
    pub embedded_composition: bool,
    pub symbol_auto_return: bool,
    pub phrases: Vec<String>,
    pub clipboard_history_enabled: bool,
    pub clipboard_history_limit: u16,
    pub clipboard_suggestion_enabled: bool,
    pub clipboard_suggestion_timeout_sec: u16,
    pub clipboard_return_after_paste: bool,
    pub clipboard_hide_sensitive: bool,
    pub floating_portrait_enabled: bool,
    pub floating_portrait_scale: u8,
    pub floating_landscape_enabled: bool,
    pub floating_landscape_scale: u8,
    pub keyboard_layout_json: Option<String>,
    pub config_path: Option<String>,
    pub reload_stamp_path: Option<String>,
    pub message: String,
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn mobile_embedded_composition(config: &serde_json::Map<String, serde_json::Value>) -> bool {
    config
        .get("embeddedComposition")
        .and_then(|value| value.as_bool())
        .unwrap_or(false)
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn read_mobile_embedded_composition(path: &Path) -> bool {
    let config = read_json_object(path);
    mobile_embedded_composition(&config)
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn write_mobile_embedded_composition(
    config: &mut serde_json::Map<String, serde_json::Value>,
    embedded_composition: bool,
) {
    config.insert(
        "embeddedComposition".into(),
        serde_json::Value::Bool(embedded_composition),
    );
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn mobile_keyboard_preferences(
    config: &serde_json::Map<String, serde_json::Value>,
    keyboard: &keytao_theme::KeyboardTheme,
) -> (bool, Vec<String>) {
    let symbol_auto_return = config
        .get("symbolAutoReturn")
        .and_then(|value| value.as_bool())
        .unwrap_or(keyboard.symbol_auto_return);
    let phrases = config
        .get("phrases")
        .and_then(|value| serde_json::from_value::<Vec<String>>(value.clone()).ok())
        .unwrap_or_else(|| keyboard.phrases.clone());
    (symbol_auto_return, phrases)
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn write_mobile_keyboard_preferences(
    config: &mut serde_json::Map<String, serde_json::Value>,
    symbol_auto_return: bool,
    phrases: Vec<String>,
) {
    config.insert("symbolAutoReturn".into(), symbol_auto_return.into());
    config.insert("phrases".into(), phrases.into());
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
#[derive(Debug, PartialEq)]
struct ClipboardPreferences {
    history_enabled: bool,
    history_limit: u16,
    suggestion_enabled: bool,
    suggestion_timeout_sec: u16,
    return_after_paste: bool,
    hide_sensitive: bool,
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn clipboard_preferences(
    config: &serde_json::Map<String, serde_json::Value>,
) -> ClipboardPreferences {
    let flag = |key| {
        config
            .get(key)
            .and_then(serde_json::Value::as_bool)
            .unwrap_or(true)
    };
    let integer = |key, default, min, max| {
        config
            .get(key)
            .and_then(serde_json::Value::as_f64)
            .filter(|value| value.is_finite() && value.fract() == 0.0)
            .unwrap_or(default)
            .clamp(min, max) as u16
    };
    ClipboardPreferences {
        history_enabled: flag("clipboardHistoryEnabled"),
        history_limit: integer("clipboardHistoryLimit", 50.0, 10.0, 200.0),
        suggestion_enabled: flag("clipboardSuggestionEnabled"),
        suggestion_timeout_sec: integer("clipboardSuggestionTimeoutSec", 30.0, 5.0, 120.0),
        return_after_paste: flag("clipboardReturnAfterPaste"),
        hide_sensitive: flag("clipboardHideSensitive"),
    }
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn write_clipboard_preferences(
    config: &mut serde_json::Map<String, serde_json::Value>,
    clipboard: ClipboardPreferences,
) {
    for (key, value) in [
        ("clipboardHistoryEnabled", clipboard.history_enabled.into()),
        (
            "clipboardHistoryLimit",
            clipboard.history_limit.clamp(10, 200).into(),
        ),
        (
            "clipboardSuggestionEnabled",
            clipboard.suggestion_enabled.into(),
        ),
        (
            "clipboardSuggestionTimeoutSec",
            clipboard.suggestion_timeout_sec.clamp(5, 120).into(),
        ),
        (
            "clipboardReturnAfterPaste",
            clipboard.return_after_paste.into(),
        ),
        ("clipboardHideSensitive", clipboard.hide_sensitive.into()),
    ] {
        config.insert(key.into(), value);
    }
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn normalize_enter_key_behavior(value: Option<&str>) -> String {
    match value
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase()
        .as_str()
    {
        "newline" | "linebreak" | "line_break" => "newline".into(),
        _ => "system".into(),
    }
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn normalize_mobile_ime_delete_speed(value: Option<&str>) -> String {
    match value
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase()
        .as_str()
    {
        "slow" => "slow".into(),
        "fast" => "fast".into(),
        _ => "standard".into(),
    }
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn normalize_mobile_ime_english_mode(value: Option<&str>) -> String {
    if value.is_none_or(|value| value.trim().eq_ignore_ascii_case("schema")) {
        "schema".into()
    } else {
        "ascii".into()
    }
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn normalize_mobile_ime_backspace_gesture_mode(value: Option<&str>) -> String {
    if value.is_some_and(|value| value.eq_ignore_ascii_case("selectThenDelete")) {
        "selectThenDelete".into()
    } else {
        "immediate".into()
    }
}

/// The height set on the phone keyboard itself, which wins over the one in keyboard.yaml.
///
/// Older versions stored 238, the standard height, along with every other setting, so 238 says
/// nothing; the keyboards store 239 for it.
#[cfg(any(target_os = "android", target_os = "ios", test))]
fn stored_keyboard_height(config: &serde_json::Map<String, serde_json::Value>) -> Option<u64> {
    config
        .get("keyboardHeightDp")
        .and_then(|value| value.as_u64())
        .filter(|height| *height != 238)
}

/// Stores a size only where it differs from the keyboard's own, so that later edits of the
/// keyboard still show.
#[cfg(any(target_os = "android", target_os = "ios", test))]
fn store_size(
    config: &mut serde_json::Map<String, serde_json::Value>,
    key: &str,
    value: u64,
    of_keyboard: f32,
) {
    if value == of_keyboard.round() as u64 {
        config.remove(key);
    } else {
        config.insert(key.into(), value.into());
    }
}

/// Forgets the height set on the phone keyboard, or only [height] if one is given.
#[cfg(any(target_os = "android", target_os = "ios", test))]
pub(crate) fn forget_stored_keyboard_height(
    path: &Path,
    height: Option<f64>,
) -> Result<(), String> {
    let mut config = read_json_object(path);
    let stored = config
        .get("keyboardHeightDp")
        .and_then(|value| value.as_f64());
    if stored.is_none() || height.is_some_and(|height| stored != Some(height.round())) {
        return Ok(());
    }
    config.remove("keyboardHeightDp");
    let content = serde_json::to_string_pretty(&serde_json::Value::Object(config))
        .map_err(|e| format!("序列化移动端输入法配置失败: {e}"))?;
    write_file_atomic(path, format!("{content}\n").as_bytes())
        .map_err(|e| format!("写入移动端输入法配置失败 {}: {e}", path.display()))
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn normalize_mobile_ime_keyboard_height_scale(value: Option<u64>) -> u8 {
    match value {
        Some(value) if (85..=130).contains(&value) && value % 5 == 0 => value as u8,
        _ => 100,
    }
}

#[cfg(any(target_os = "android", target_os = "ios"))]
fn android_ime_haptics_settings_from_config(
    root: &Path,
    message: String,
) -> AndroidImeInputSettings {
    let path = android_ime_config_path(root);
    let config = read_json_object(&path);
    let haptics = config.get("haptics").and_then(|value| value.as_object());
    let haptics_enabled = haptics
        .and_then(|value| value.get("enabled"))
        .and_then(|value| value.as_bool())
        .or_else(|| {
            config
                .get("hapticsEnabled")
                .and_then(|value| value.as_bool())
        })
        .unwrap_or(true);
    let haptic_intensity = haptics
        .and_then(|value| value.get("intensity"))
        .and_then(|value| value.as_u64())
        .or_else(|| {
            config
                .get("hapticIntensity")
                .and_then(|value| value.as_u64())
        })
        // 42 stands for "not chosen": the keyboards use 60 on iPhone and 20 on Android for it.
        .unwrap_or(42)
        .clamp(1, 100) as u8;
    let enter_key_behavior = normalize_enter_key_behavior(
        config
            .get("enterKeyBehavior")
            .and_then(|value| value.as_str()),
    );
    let key_preview_enabled = config
        .get("keyPreviewEnabled")
        .and_then(|value| value.as_bool())
        .unwrap_or(true);
    let long_press_delay_ms = config
        .get("longPressDelayMs")
        .and_then(|value| value.as_u64())
        .unwrap_or(300)
        .clamp(100, 700) as u16;
    let keyboard_height_scale = normalize_mobile_ime_keyboard_height_scale(
        config.get("keyboardHeightScale").and_then(|value| {
            value.as_u64().or_else(|| {
                value
                    .as_f64()
                    .filter(|value| value.fract() == 0.0)
                    .map(|value| value as u64)
            })
        }),
    );
    let delete_speed = normalize_mobile_ime_delete_speed(
        config.get("deleteSpeed").and_then(|value| value.as_str()),
    );
    let english_mode = normalize_mobile_ime_english_mode(
        config.get("englishMode").and_then(|value| value.as_str()),
    );
    let backspace_gesture_mode = normalize_mobile_ime_backspace_gesture_mode(
        config
            .get("backspaceGestureMode")
            .and_then(|value| value.as_str()),
    );
    let keyboard_path = root.join("keyboard.yaml");
    let resolved = keytao_theme::resolve_keyboard_from_paths(
        None,
        keyboard_path.is_file().then_some(keyboard_path.as_path()),
    );
    // An unreadable keyboard.yaml gets no preview rather than the default shown as the user's.
    let keyboard_layout_json = resolved
        .as_ref()
        .ok()
        .and_then(|keyboard| keytao_theme::resolved_keyboard_json(keyboard).ok());
    let keyboard = resolved
        .or_else(|_| keytao_theme::resolve_keyboard_from_paths(None, None))
        .unwrap_or_default();
    let keyboard_height_dp = stored_keyboard_height(&config)
        .unwrap_or(keyboard.height.round() as u64)
        .clamp(160, 420) as u16;
    let candidate_bar_height_dp = config
        .get("candidateBarHeightDp")
        .and_then(|value| value.as_u64())
        .unwrap_or(keyboard.candidate_bar_height.round() as u64)
        .clamp(36, 96) as u8;
    let swipe_threshold_dp = config
        .get("swipeThresholdDp")
        .and_then(|value| value.as_f64())
        .unwrap_or(34.0)
        .clamp(12.0, 96.0) as f32;
    let key_sound_enabled = config
        .get("keySoundEnabled")
        .and_then(|value| value.as_bool())
        .unwrap_or(false);
    let key_sound_volume = config
        .get("keySoundVolume")
        .and_then(|value| value.as_u64())
        .unwrap_or(100)
        .clamp(0, 100) as u8;
    let key_hint_visible = config
        .get("keyHintVisible")
        .and_then(|value| value.as_bool())
        .unwrap_or(true);
    let mnemonic_hints_enabled = config
        .get("mnemonicHintsEnabled")
        .and_then(|value| value.as_bool())
        .unwrap_or(false);
    let flick_keys_enabled = config
        .get("flickKeysEnabled")
        .and_then(|value| value.as_bool())
        .unwrap_or(true);
    let number_row_enabled = config
        .get("numberRowEnabled")
        .and_then(|value| value.as_bool())
        .unwrap_or(false);
    let candidate_font_scale = config
        .get("candidateFontScale")
        .and_then(|value| value.as_f64())
        .unwrap_or(1.0)
        .clamp(0.8, 1.4) as f32;
    let double_space_period_enabled = config
        .get("doubleSpacePeriodEnabled")
        .and_then(|value| value.as_bool())
        .unwrap_or(true);
    let embedded_composition = mobile_embedded_composition(&config);
    let (symbol_auto_return, phrases) = mobile_keyboard_preferences(&config, &keyboard);
    let clipboard = clipboard_preferences(&config);
    let floating = config.get("floating").and_then(|value| value.as_object());
    let portrait = floating
        .and_then(|value| value.get("portrait"))
        .and_then(|value| value.as_object());
    let landscape = floating
        .and_then(|value| value.get("landscape"))
        .and_then(|value| value.as_object());
    let floating_portrait_enabled = portrait
        .and_then(|value| value.get("enabled"))
        .and_then(|value| value.as_bool())
        .unwrap_or(keyboard.floating.portrait.enabled);
    let floating_portrait_scale = floating_scale_percent(
        portrait
            .and_then(|value| value.get("scale"))
            .and_then(|value| value.as_f64()),
        keyboard.floating.portrait.scale,
        0.70,
    );
    let floating_landscape_enabled = landscape
        .and_then(|value| value.get("enabled"))
        .and_then(|value| value.as_bool())
        .unwrap_or(keyboard.floating.landscape.enabled);
    let floating_landscape_scale = floating_scale_percent(
        landscape
            .and_then(|value| value.get("scale"))
            .and_then(|value| value.as_f64()),
        keyboard.floating.landscape.scale,
        0.45,
    );

    AndroidImeInputSettings {
        haptics_enabled,
        haptic_intensity,
        enter_key_behavior,
        key_preview_enabled,
        long_press_delay_ms,
        keyboard_height_scale,
        delete_speed,
        english_mode,
        backspace_gesture_mode,
        keyboard_height_dp,
        candidate_bar_height_dp,
        swipe_threshold_dp,
        key_sound_enabled,
        key_sound_volume,
        key_hint_visible,
        mnemonic_hints_enabled,
        flick_keys_enabled,
        number_row_enabled,
        candidate_font_scale,
        double_space_period_enabled,
        embedded_composition,
        symbol_auto_return,
        phrases,
        clipboard_history_enabled: clipboard.history_enabled,
        clipboard_history_limit: clipboard.history_limit,
        clipboard_suggestion_enabled: clipboard.suggestion_enabled,
        clipboard_suggestion_timeout_sec: clipboard.suggestion_timeout_sec,
        clipboard_return_after_paste: clipboard.return_after_paste,
        clipboard_hide_sensitive: clipboard.hide_sensitive,
        floating_portrait_enabled,
        floating_portrait_scale,
        floating_landscape_enabled,
        floating_landscape_scale,
        keyboard_layout_json,
        config_path: Some(path_string(path)),
        reload_stamp_path: Some(path_string({
            #[cfg(target_os = "ios")]
            {
                ios_reload_stamp_path(root)
            }
            #[cfg(target_os = "android")]
            {
                android_reload_stamp_path(root)
            }
        })),
        message,
    }
}

#[cfg(any(target_os = "android", target_os = "ios"))]
fn floating_scale_percent(value: Option<f64>, default_scale: f32, minimum_scale: f64) -> u8 {
    let value = value.unwrap_or(default_scale as f64);
    let ratio = if value > 1.5 { value / 100.0 } else { value };
    (ratio.clamp(minimum_scale, 1.0) * 100.0).round() as u8
}

pub async fn get_android_ime_input_settings(
    host: impl ImeHost,
) -> Result<AndroidImeInputSettings, CoreError> {
    let result: Result<_, String> = async {
        #[cfg(target_os = "android")]
        {
            let root = host.user_root()?;
            Ok(android_ime_haptics_settings_from_config(
                &root,
                "已读取 Android 输入反馈配置".into(),
            ))
        }
        #[cfg(target_os = "ios")]
        {
            let root = host.user_root()?;
            Ok(android_ime_haptics_settings_from_config(
                &root,
                "已读取 iOS 输入反馈配置".into(),
            ))
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        {
            let _ = host;
            Err("Mobile IME input settings are only available on Android and iOS".into())
        }
    }
    .await;
    result.map_err(CoreError::Other)
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
#[allow(clippy::too_many_arguments)]
fn save_mobile_ime_input_settings_file(
    path: &Path,
    haptics_enabled: bool,
    haptic_intensity: u8,
    enter_key_behavior: &str,
    key_preview_enabled: bool,
    long_press_delay_ms: u16,
    keyboard_height_scale: u8,
    delete_speed: &str,
    english_mode: &str,
    backspace_gesture_mode: &str,
    keyboard_height_dp: u16,
    candidate_bar_height_dp: u8,
    swipe_threshold_dp: f32,
    key_sound_enabled: bool,
    key_sound_volume: u8,
    key_hint_visible: bool,
    mnemonic_hints_enabled: bool,
    flick_keys_enabled: bool,
    number_row_enabled: bool,
    candidate_font_scale: f32,
    double_space_period_enabled: bool,
    embedded_composition: bool,
    symbol_auto_return: bool,
    phrases: Vec<String>,
    clipboard_history_enabled: bool,
    clipboard_history_limit: u16,
    clipboard_suggestion_enabled: bool,
    clipboard_suggestion_timeout_sec: u16,
    clipboard_return_after_paste: bool,
    clipboard_hide_sensitive: bool,
    floating_portrait_enabled: bool,
    floating_portrait_scale: u8,
    floating_landscape_enabled: bool,
    floating_landscape_scale: u8,
) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("创建移动端输入法配置目录失败: {e}"))?;
    }
    let mut config = read_json_object_for_write(path)?;
    let mut haptics = config
        .get("haptics")
        .and_then(|value| value.as_object())
        .cloned()
        .unwrap_or_default();
    haptics.insert("enabled".into(), serde_json::Value::Bool(haptics_enabled));
    haptics.insert(
        "intensity".into(),
        serde_json::Value::from(haptic_intensity.clamp(1, 100)),
    );
    config.insert("haptics".into(), serde_json::Value::Object(haptics));
    config.insert(
        "enterKeyBehavior".into(),
        serde_json::Value::String(normalize_enter_key_behavior(Some(enter_key_behavior))),
    );
    config.insert(
        "keyPreviewEnabled".into(),
        serde_json::Value::Bool(key_preview_enabled),
    );
    config.insert(
        "longPressDelayMs".into(),
        serde_json::Value::from(long_press_delay_ms.clamp(100, 700)),
    );
    config.insert(
        "keyboardHeightScale".into(),
        serde_json::Value::from(normalize_mobile_ime_keyboard_height_scale(Some(
            keyboard_height_scale.into(),
        ))),
    );
    config.insert(
        "deleteSpeed".into(),
        serde_json::Value::String(normalize_mobile_ime_delete_speed(Some(delete_speed))),
    );
    config.insert(
        "englishMode".into(),
        serde_json::Value::String(normalize_mobile_ime_english_mode(Some(english_mode))),
    );
    config.insert(
        "backspaceGestureMode".into(),
        serde_json::Value::String(normalize_mobile_ime_backspace_gesture_mode(Some(
            backspace_gesture_mode,
        ))),
    );
    let keyboard_path = path.with_file_name("keyboard.yaml");
    let keyboard = keytao_theme::resolve_keyboard_from_paths(
        None,
        keyboard_path.is_file().then_some(keyboard_path.as_path()),
    )
    .unwrap_or_default();
    store_size(
        &mut config,
        "keyboardHeightDp",
        keyboard_height_dp.clamp(160, 420).into(),
        keyboard.height,
    );
    store_size(
        &mut config,
        "candidateBarHeightDp",
        candidate_bar_height_dp.clamp(36, 96).into(),
        keyboard.candidate_bar_height,
    );
    config.insert(
        "swipeThresholdDp".into(),
        serde_json::Value::from(swipe_threshold_dp.clamp(12.0, 96.0)),
    );
    config.insert(
        "keySoundEnabled".into(),
        serde_json::Value::Bool(key_sound_enabled),
    );
    config.insert(
        "keySoundVolume".into(),
        serde_json::Value::from(key_sound_volume.clamp(0, 100)),
    );
    config.insert(
        "keyHintVisible".into(),
        serde_json::Value::Bool(key_hint_visible),
    );
    config.insert(
        "mnemonicHintsEnabled".into(),
        serde_json::Value::Bool(mnemonic_hints_enabled),
    );
    config.insert(
        "flickKeysEnabled".into(),
        serde_json::Value::Bool(flick_keys_enabled),
    );
    config.insert(
        "numberRowEnabled".into(),
        serde_json::Value::Bool(number_row_enabled),
    );
    config.insert(
        "candidateFontScale".into(),
        serde_json::Value::from(candidate_font_scale.clamp(0.8, 1.4)),
    );
    config.insert(
        "doubleSpacePeriodEnabled".into(),
        serde_json::Value::Bool(double_space_period_enabled),
    );
    write_mobile_embedded_composition(&mut config, embedded_composition);
    write_mobile_keyboard_preferences(&mut config, symbol_auto_return, phrases);
    write_clipboard_preferences(
        &mut config,
        ClipboardPreferences {
            history_enabled: clipboard_history_enabled,
            history_limit: clipboard_history_limit,
            suggestion_enabled: clipboard_suggestion_enabled,
            suggestion_timeout_sec: clipboard_suggestion_timeout_sec,
            return_after_paste: clipboard_return_after_paste,
            hide_sensitive: clipboard_hide_sensitive,
        },
    );
    let mut floating = config
        .get("floating")
        .and_then(|value| value.as_object())
        .cloned()
        .unwrap_or_default();
    let mut portrait = floating
        .get("portrait")
        .and_then(|value| value.as_object())
        .cloned()
        .unwrap_or_default();
    portrait.insert(
        "enabled".into(),
        serde_json::Value::Bool(floating_portrait_enabled),
    );
    portrait.insert(
        "scale".into(),
        serde_json::Value::from(floating_portrait_scale.clamp(70, 100) as f64 / 100.0),
    );
    floating.insert("portrait".into(), serde_json::Value::Object(portrait));
    let mut landscape = floating
        .get("landscape")
        .and_then(|value| value.as_object())
        .cloned()
        .unwrap_or_default();
    landscape.insert(
        "enabled".into(),
        serde_json::Value::Bool(floating_landscape_enabled),
    );
    landscape.insert(
        "scale".into(),
        serde_json::Value::from(floating_landscape_scale.clamp(45, 100) as f64 / 100.0),
    );
    floating.insert("landscape".into(), serde_json::Value::Object(landscape));
    config.insert("floating".into(), serde_json::Value::Object(floating));

    let content = serde_json::to_string_pretty(&serde_json::Value::Object(config))
        .map_err(|e| format!("序列化移动端输入法配置失败: {e}"))?;
    write_file_atomic(path, format!("{content}\n").as_bytes())
        .map_err(|e| format!("写入移动端输入法配置失败 {}: {e}", path.display()))
}

#[cfg_attr(
    not(any(target_os = "android", target_os = "ios")),
    allow(unused_variables)
)]
pub async fn set_android_ime_input_settings(
    host: impl ImeHost,
    haptics_enabled: bool,
    haptic_intensity: u8,
    enter_key_behavior: String,
    key_preview_enabled: bool,
    long_press_delay_ms: u16,
    keyboard_height_scale: u8,
    delete_speed: String,
    english_mode: String,
    backspace_gesture_mode: String,
    keyboard_height_dp: u16,
    candidate_bar_height_dp: u8,
    swipe_threshold_dp: f32,
    key_sound_enabled: bool,
    key_sound_volume: u8,
    key_hint_visible: bool,
    mnemonic_hints_enabled: bool,
    flick_keys_enabled: bool,
    number_row_enabled: bool,
    candidate_font_scale: f32,
    double_space_period_enabled: bool,
    embedded_composition: bool,
    symbol_auto_return: bool,
    phrases: Vec<String>,
    clipboard_history_enabled: bool,
    clipboard_history_limit: u16,
    clipboard_suggestion_enabled: bool,
    clipboard_suggestion_timeout_sec: u16,
    clipboard_return_after_paste: bool,
    clipboard_hide_sensitive: bool,
    floating_portrait_enabled: bool,
    floating_portrait_scale: u8,
    floating_landscape_enabled: bool,
    floating_landscape_scale: u8,
) -> Result<AndroidImeInputSettings, CoreError> {
    let result: Result<_, String> = async {
        #[cfg(any(target_os = "android", target_os = "ios"))]
        {
            let root = host.user_root()?;
            let path = android_ime_config_path(&root);
            save_mobile_ime_input_settings_file(
                &path,
                haptics_enabled,
                haptic_intensity,
                &enter_key_behavior,
                key_preview_enabled,
                long_press_delay_ms,
                keyboard_height_scale,
                &delete_speed,
                &english_mode,
                &backspace_gesture_mode,
                keyboard_height_dp,
                candidate_bar_height_dp,
                swipe_threshold_dp,
                key_sound_enabled,
                key_sound_volume,
                key_hint_visible,
                mnemonic_hints_enabled,
                flick_keys_enabled,
                number_row_enabled,
                candidate_font_scale,
                double_space_period_enabled,
                embedded_composition,
                symbol_auto_return,
                phrases,
                clipboard_history_enabled,
                clipboard_history_limit,
                clipboard_suggestion_enabled,
                clipboard_suggestion_timeout_sec,
                clipboard_return_after_paste,
                clipboard_hide_sensitive,
                floating_portrait_enabled,
                floating_portrait_scale,
                floating_landscape_enabled,
                floating_landscape_scale,
            )?;
            let platform = {
                #[cfg(target_os = "android")]
                {
                    "Android"
                }
                #[cfg(target_os = "ios")]
                {
                    "iOS"
                }
            };
            // Mobile interface settings live in android_ime.json / ios_ime.json and are
            // picked up directly by the IME's file watcher; never touch keytao-ime.reload,
            // which would reload librime and wipe any open composition.
            let message = format!("已保存 {platform} 输入反馈配置");
            Ok(android_ime_haptics_settings_from_config(&root, message))
        }
        #[cfg(not(any(target_os = "android", target_os = "ios")))]
        {
            let _ = host;
            let _ = haptics_enabled;
            let _ = haptic_intensity;
            let _ = enter_key_behavior;
            let _ = key_preview_enabled;
            let _ = long_press_delay_ms;
            let _ = keyboard_height_scale;
            let _ = delete_speed;
            let _ = english_mode;
            let _ = key_hint_visible;
            let _ = mnemonic_hints_enabled;
            let _ = flick_keys_enabled;
            let _ = embedded_composition;
            let _ = floating_portrait_enabled;
            let _ = floating_portrait_scale;
            let _ = floating_landscape_enabled;
            let _ = floating_landscape_scale;
            Err("Mobile IME input settings are only available on Android and iOS".into())
        }
    }
    .await;
    result.map_err(CoreError::Other)
}
pub fn get_desktop_english_mode(
    host: impl ImeHost,
) -> Result<keytao_core::english_mode::EnglishMode, CoreError> {
    let result: Result<_, String> = (|| {
        let root = host.user_root()?;
        Ok(keytao_core::english_mode::read_english_mode(&root))
    })();
    result.map_err(CoreError::Other)
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DesktopEnglishSwitchKey {
    pub key: String,
    pub schema_keys: Vec<String>,
}

pub fn get_desktop_english_switch_key(
    host: impl ImeHost,
) -> Result<DesktopEnglishSwitchKey, CoreError> {
    let result: Result<_, String> = (|| {
        let root = host.user_root()?;
        Ok(DesktopEnglishSwitchKey {
            key: keytao_core::english_mode::read_english_switch_key(&root)
                .as_setting()
                .into_owned(),
            schema_keys: keytao_core::english_mode::read_schema_english_switch_keys(&root),
        })
    })();
    result.map_err(CoreError::Other)
}

pub async fn set_desktop_english_switch_key(
    host: impl ImeHost,
    key: String,
) -> Result<DesktopEnglishSwitchKey, CoreError> {
    let result: Result<_, String> = async {
        tokio::task::spawn_blocking(move || {
            use keytao_core::english_mode::{
                EnglishSwitchKey, read_schema_english_switch_keys, write_english_switch_key,
            };
            #[cfg(target_os = "windows")]
            use keytao_core::english_mode::{EnglishMode, read_english_mode};
            let root = host.user_root()?;
            let parsed = EnglishSwitchKey::parse(&key)?;
            let saved = write_english_switch_key(&root, &parsed)?;
            #[cfg(target_os = "windows")]
            host.publish_english_settings(read_english_mode(&root) == EnglishMode::Schema)?;
            host.write_reload_stamp(&root)?;
            Ok(DesktopEnglishSwitchKey {
                key: saved,
                schema_keys: read_schema_english_switch_keys(&root),
            })
        })
        .await
        .map_err(|e| format!("保存切换中英键失败：{e}"))?
    }
    .await;
    result.map_err(CoreError::Other)
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DesktopSwitcherHotkey {
    pub key: String,
    pub schema_keys: Vec<String>,
}

pub fn get_desktop_switcher_hotkey(
    host: impl ImeHost,
) -> Result<DesktopSwitcherHotkey, CoreError> {
    let result: Result<_, String> = (|| {
        let root = host.user_root()?;
        Ok(DesktopSwitcherHotkey {
            key: keytao_core::switcher_model::read_switcher_hotkey(&root)
                .as_setting()
                .into_owned(),
            schema_keys: keytao_core::switcher_model::read_schema_switcher_hotkeys(&root),
        })
    })();
    result.map_err(CoreError::Other)
}

fn desktop_voice_supported_for_platform(
    platform: keytao_core::ai_shortcuts::AiShortcutPlatform,
) -> bool {
    match platform {
        keytao_core::ai_shortcuts::AiShortcutPlatform::Windows => {
            #[cfg(target_os = "windows")]
            {
                crate::ime_status::windows::supports_voice_helper()
            }
            #[cfg(not(target_os = "windows"))]
            {
                true
            }
        }
        keytao_core::ai_shortcuts::AiShortcutPlatform::Linux
        | keytao_core::ai_shortcuts::AiShortcutPlatform::MacOs => true,
        keytao_core::ai_shortcuts::AiShortcutPlatform::Unsupported => false,
    }
}

fn current_desktop_voice_supported() -> bool {
    desktop_voice_supported_for_platform(keytao_core::ai_shortcuts::AiShortcutPlatform::current())
}

pub async fn set_desktop_switcher_hotkey(
    host: impl ImeHost,
    key: String,
) -> Result<DesktopSwitcherHotkey, CoreError> {
    let result: Result<_, String> = async {
        tokio::task::spawn_blocking(move || {
            use keytao_core::switcher_model::{
                SwitcherHotkey, read_schema_switcher_hotkeys, write_switcher_hotkey_checked,
            };
            #[cfg(target_os = "windows")]
            use keytao_core::english_mode::{EnglishMode, read_english_mode};
            let root = host.user_root()?;
            let parsed = SwitcherHotkey::parse(&key)?;
            let saved = write_switcher_hotkey_checked(
                &root,
                &parsed,
                keytao_core::ai_shortcuts::AiShortcutPlatform::current(),
                current_desktop_voice_supported(),
            )?;
            #[cfg(target_os = "windows")]
            host.publish_english_settings(read_english_mode(&root) == EnglishMode::Schema)?;
            host.write_reload_stamp(&root)?;
            Ok(DesktopSwitcherHotkey {
                key: saved,
                schema_keys: read_schema_switcher_hotkeys(&root),
            })
        })
        .await
        .map_err(|e| format!("保存方案选单快捷键失败：{e}"))?
    }
    .await;
    result.map_err(CoreError::Other)
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DesktopAiShortcuts {
    pub assistant: String,
    pub live_translate: String,
    pub live_polish: String,
}

impl DesktopAiShortcuts {
    fn from_effective(
        shortcuts: &keytao_core::ai_shortcuts::AiShortcuts,
        blocked: &[keytao_core::SchemaShortcut],
        voice_supported: bool,
    ) -> Self {
        use keytao_core::ai_shortcuts::AiShortcutAction;
        let bindings = shortcuts.effective_bindings_with_voice(blocked, voice_supported);
        let value_for = |action| {
            bindings
                .iter()
                .find(|(candidate, _, _)| *candidate == action)
                .map(|(_, spec, _)| spec.clone())
                .unwrap_or_else(|| "disabled".into())
        };
        Self {
            assistant: value_for(AiShortcutAction::Assistant),
            live_translate: value_for(AiShortcutAction::LiveTranslate),
            live_polish: value_for(AiShortcutAction::LivePolish),
        }
    }
}

pub fn get_desktop_ai_shortcuts(host: impl ImeHost) -> Result<DesktopAiShortcuts, CoreError> {
    let result: Result<_, String> = (|| {
        let root = host.user_root()?;
        let shortcuts = keytao_core::ai_shortcuts::read_ai_shortcuts(&root);
        let blocked = keytao_core::ai_shortcuts::blocked_shortcuts_for_root(&root);
        Ok(DesktopAiShortcuts::from_effective(
            &shortcuts,
            &blocked,
            current_desktop_voice_supported(),
        ))
    })();
    result.map_err(CoreError::Other)
}

pub async fn set_desktop_ai_shortcut(
    host: impl ImeHost,
    action: String,
    key: String,
) -> Result<DesktopAiShortcuts, CoreError> {
    let result: Result<_, String> = async {
        tokio::task::spawn_blocking(move || {
            use keytao_core::ai_shortcuts::{
                AiShortcut, AiShortcutAction, AiShortcutPlatform, blocked_shortcuts_for_root,
                write_ai_shortcut,
            };
            #[cfg(target_os = "windows")]
            use keytao_core::english_mode::{EnglishMode, read_english_mode};
            let root = host.user_root()?;
            let action = AiShortcutAction::from_id(&action)?;
            let parsed = AiShortcut::parse(&key)?;
            let voice_supported = current_desktop_voice_supported();
            let saved = write_ai_shortcut(
                &root,
                AiShortcutPlatform::current(),
                action,
                &parsed,
                voice_supported,
            )?;
            #[cfg(target_os = "windows")]
            host.publish_english_settings(read_english_mode(&root) == EnglishMode::Schema)?;
            host.write_reload_stamp(&root)?;
            let blocked = blocked_shortcuts_for_root(&root);
            Ok(DesktopAiShortcuts::from_effective(
                &saved,
                &blocked,
                voice_supported,
            ))
        })
        .await
        .map_err(|e| format!("保存 AI 快捷键失败：{e}"))?
    }
    .await;
    result.map_err(CoreError::Other)
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct DesktopVoiceSettings {
    pub hotkey: String,
    pub engine: String,
}

fn parse_voice_engine(value: &str) -> Result<keytao_core::ai_shortcuts::VoiceEngine, String> {
    use keytao_core::ai_shortcuts::VoiceEngine;
    match value.trim().to_ascii_lowercase().as_str() {
        "system" => Ok(VoiceEngine::System),
        "sensevoice" => Ok(VoiceEngine::SenseVoice),
        "tinyasr" => Ok(VoiceEngine::TinyAsr),
        other => Err(format!("未知的语音引擎：{other}")),
    }
}

fn read_desktop_voice_settings_for_platform(
    root: &Path,
    platform: keytao_core::ai_shortcuts::AiShortcutPlatform,
) -> DesktopVoiceSettings {
    use keytao_core::ai_shortcuts::{
        blocked_shortcuts_for_root, read_ai_shortcuts_for_platform,
        read_voice_engine_for_platform, read_voice_hotkey,
    };
    let mut shortcuts = read_ai_shortcuts_for_platform(root, platform);
    shortcuts.voice = read_voice_hotkey(root);
    let blocked = blocked_shortcuts_for_root(root);
    let hotkey = shortcuts
        .effective_voice_binding_with_voice(&blocked, desktop_voice_supported_for_platform(platform))
        .map(|(spec, _)| spec)
        .unwrap_or_else(|| "disabled".into());
    let engine = read_voice_engine_for_platform(root, platform)
        .as_str()
        .to_owned();
    DesktopVoiceSettings { hotkey, engine }
}

pub fn get_desktop_voice_settings_for_platform(
    host: impl ImeHost,
    platform: keytao_core::ai_shortcuts::AiShortcutPlatform,
) -> Result<DesktopVoiceSettings, CoreError> {
    let result: Result<_, String> = (|| {
        let root = host.user_root()?;
        Ok(read_desktop_voice_settings_for_platform(&root, platform))
    })();
    result.map_err(CoreError::Other)
}

pub fn get_desktop_voice_settings(host: impl ImeHost) -> Result<DesktopVoiceSettings, CoreError> {
    get_desktop_voice_settings_for_platform(
        host,
        keytao_core::ai_shortcuts::AiShortcutPlatform::current(),
    )
}

pub async fn set_desktop_voice_hotkey_for_platform(
    host: impl ImeHost,
    platform: keytao_core::ai_shortcuts::AiShortcutPlatform,
    key: String,
) -> Result<DesktopVoiceSettings, CoreError> {
    let result: Result<_, String> = async {
        tokio::task::spawn_blocking(move || {
            use keytao_core::ai_shortcuts::{AiShortcut, write_voice_hotkey};
            #[cfg(target_os = "windows")]
            use keytao_core::english_mode::{EnglishMode, read_english_mode};
            let root = host.user_root()?;
            let parsed = AiShortcut::parse_voice(&key)?;
            write_voice_hotkey(
                &root,
                platform,
                &parsed,
                desktop_voice_supported_for_platform(platform),
            )?;
            #[cfg(target_os = "windows")]
            host.publish_english_settings(read_english_mode(&root) == EnglishMode::Schema)?;
            host.write_reload_stamp(&root)?;
            Ok(read_desktop_voice_settings_for_platform(&root, platform))
        })
        .await
        .map_err(|e| format!("保存语音快捷键失败：{e}"))?
    }
    .await;
    result.map_err(CoreError::Other)
}

pub async fn set_desktop_voice_hotkey(
    host: impl ImeHost,
    key: String,
) -> Result<DesktopVoiceSettings, CoreError> {
    set_desktop_voice_hotkey_for_platform(
        host,
        keytao_core::ai_shortcuts::AiShortcutPlatform::current(),
        key,
    )
    .await
}

pub async fn set_desktop_voice_engine_for_platform(
    host: impl ImeHost,
    platform: keytao_core::ai_shortcuts::AiShortcutPlatform,
    engine: String,
) -> Result<DesktopVoiceSettings, CoreError> {
    let result: Result<_, String> = async {
        tokio::task::spawn_blocking(move || {
            use keytao_core::ai_shortcuts::write_voice_engine_for_platform;
            #[cfg(target_os = "windows")]
            use keytao_core::english_mode::{EnglishMode, read_english_mode};
            let root = host.user_root()?;
            let parsed = parse_voice_engine(&engine)?;
            write_voice_engine_for_platform(&root, platform, parsed)?;
            #[cfg(target_os = "windows")]
            host.publish_english_settings(read_english_mode(&root) == EnglishMode::Schema)?;
            host.write_reload_stamp(&root)?;
            Ok(read_desktop_voice_settings_for_platform(&root, platform))
        })
        .await
        .map_err(|e| format!("保存语音引擎失败：{e}"))?
    }
    .await;
    result.map_err(CoreError::Other)
}

pub async fn set_desktop_voice_engine(
    host: impl ImeHost,
    engine: String,
) -> Result<DesktopVoiceSettings, CoreError> {
    set_desktop_voice_engine_for_platform(
        host,
        keytao_core::ai_shortcuts::AiShortcutPlatform::current(),
        engine,
    )
    .await
}

pub fn get_voice_engine_for_platform(
    host: impl ImeHost,
    platform: keytao_core::ai_shortcuts::AiShortcutPlatform,
) -> Result<String, CoreError> {
    let result: Result<_, String> = (|| {
        let root = host.user_root()?;
        Ok(keytao_core::ai_shortcuts::read_voice_engine_for_platform(&root, platform)
            .as_str()
            .to_owned())
    })();
    result.map_err(CoreError::Other)
}

pub fn get_voice_engine(host: impl ImeHost) -> Result<String, CoreError> {
    get_voice_engine_for_platform(
        host,
        keytao_core::ai_shortcuts::AiShortcutPlatform::current(),
    )
}

pub async fn set_voice_engine_for_platform(
    host: impl ImeHost,
    platform: keytao_core::ai_shortcuts::AiShortcutPlatform,
    engine: String,
) -> Result<String, CoreError> {
    let result: Result<_, String> = async {
        tokio::task::spawn_blocking(move || {
            use keytao_core::ai_shortcuts::write_voice_engine_for_platform;
            #[cfg(target_os = "windows")]
            use keytao_core::english_mode::{EnglishMode, read_english_mode};
            let root = host.user_root()?;
            let parsed = parse_voice_engine(&engine)?;
            let effective = write_voice_engine_for_platform(&root, platform, parsed)?;
            #[cfg(target_os = "windows")]
            host.publish_english_settings(read_english_mode(&root) == EnglishMode::Schema)?;
            host.write_reload_stamp(&root)?;
            Ok(effective.as_str().to_owned())
        })
        .await
        .map_err(|e| format!("保存语音引擎失败：{e}"))?
    }
    .await;
    result.map_err(CoreError::Other)
}

pub async fn set_voice_engine(host: impl ImeHost, engine: String) -> Result<String, CoreError> {
    set_voice_engine_for_platform(
        host,
        keytao_core::ai_shortcuts::AiShortcutPlatform::current(),
        engine,
    )
    .await
}

#[derive(Serialize)]
pub struct SchemaList {
    pub current: Option<String>,
    pub schemas: Vec<keytao_core::SchemaInfo>,
}

pub fn get_schemas(host: impl ImeHost) -> Result<SchemaList, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    Ok(SchemaList {
        current: keytao_core::current_schema_id_from_dir(&root),
        schemas: keytao_core::deployed_schemas(&root),
    })
}

pub fn select_schema(host: impl ImeHost, schema_id: &str) -> Result<(), CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    keytao_core::isolated_deploy::with_isolated_package_lock(&root, || {
        keytao_core::request_schema(&root, schema_id)?;
        keytao_core::write_current_schema(&root, schema_id)?;
        #[cfg(target_os = "windows")]
        host.publish_schema_switches()?;
        keytao_core::ReloadStamp::write_schema(&root)?;
        Ok(())
    })
    .map_err(CoreError::Other)
}

pub fn get_schema_switches(
    host: impl ImeHost,
) -> Result<Vec<keytao_core::SchemaSwitchSetting>, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    let _engine_selection = crate::libjd::lock_engine_selection();
    if !crate::libjd::input_engine(&root).is_rime() {
        return Ok(Vec::new());
    }
    keytao_core::list_schema_switches(&root).map_err(CoreError::Other)
}

#[cfg(any(target_os = "windows", test))]
pub(crate) fn schema_switch_settings_file(
    root: &std::path::Path,
) -> Result<(PathBuf, Vec<u8>), String> {
    let request = keytao_core::read_schema_switch_request(root)?;
    Ok((
        keytao_core::SCHEMA_SWITCH_REQUEST_FILE.into(),
        serde_json::to_vec(&request).map_err(|error| error.to_string())?,
    ))
}

pub fn set_schema_switch(
    host: impl ImeHost,
    schema_id: &str,
    name: &str,
    value: usize,
) -> Result<Vec<keytao_core::SchemaSwitchSetting>, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    let _engine_selection = crate::libjd::lock_engine_selection();
    if !crate::libjd::input_engine(&root).is_rime() {
        return Err(CoreError::Other("请在 Rime 引擎下修改方案开关".into()));
    }
    keytao_core::isolated_deploy::with_isolated_package_lock(&root, || {
        let switches = keytao_core::set_schema_switch(&root, schema_id, name, value)?;
        #[cfg(target_os = "windows")]
        host.publish_schema_switches()?;
        keytao_core::ReloadStamp::write_schema(&root)?;
        Ok(switches)
    })
    .map_err(CoreError::Other)
}

pub async fn set_desktop_english_mode(
    host: impl ImeHost,
    mode: keytao_core::english_mode::EnglishMode,
) -> Result<keytao_core::english_mode::EnglishMode, CoreError> {
    let result: Result<_, String> = async {
        tokio::task::spawn_blocking(move || {
            use keytao_core::english_mode::write_english_mode;
            let root = host.user_root()?;
            #[cfg(target_os = "windows")]
            host.publish_english_settings(mode == keytao_core::english_mode::EnglishMode::Schema)?;
            write_english_mode(&root, mode)?;
            host.write_reload_stamp(&root)?;
            Ok(mode)
        })
        .await
        .map_err(|e| format!("保存英文模式失败：{e}"))?
    }
    .await;
    result.map_err(CoreError::Other)
}
#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn get_ime_ui_settings() -> Result<ImeUiSettings, CoreError> {
    let result: Result<_, String> =
        (|| ime_ui_settings_with_message("已读取输入法 UI 配置".into()))();
    result.map_err(CoreError::Other)
}

#[cfg(target_os = "android")]
pub fn get_ime_ui_settings(host: impl ImeHost) -> Result<ImeUiSettings, CoreError> {
    let result: Result<_, String> = (|| {
        let root = host.user_root()?;
        ime_ui_settings_from_paths(
            root.join("theme.yaml"),
            Some(android_reload_stamp_path(&root)),
            "已读取 Android 输入法 UI 配置".into(),
        )
    })();
    result.map_err(CoreError::Other)
}

#[cfg(target_os = "ios")]
pub fn get_ime_ui_settings(host: impl ImeHost) -> Result<ImeUiSettings, CoreError> {
    let result: Result<_, String> = (|| {
        let root = host.user_root()?;
        ime_ui_settings_from_paths(
            root.join("theme.yaml"),
            Some(ios_reload_stamp_path(&root)),
            "已读取 iOS 输入法 UI 配置".into(),
        )
    })();
    result.map_err(CoreError::Other)
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn set_ime_embedded_composition(embedded: bool) -> Result<ImeUiSettings, CoreError> {
    let result: Result<_, String> = (|| {
        write_ime_embedded_composition(embedded)?;
        ime_ui_settings_with_message("已保存嵌入模式设置".into())
    })();
    result.map_err(CoreError::Other)
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn set_ime_hide_candidate_panel(hide: bool) -> Result<ImeUiSettings, CoreError> {
    let result: Result<_, String> = (|| {
        write_ime_hide_candidate_panel_to_path(ime_theme_path()?, hide)?;
        ime_ui_settings_with_message("已保存无候选框模式设置".into())
    })();
    result.map_err(CoreError::Other)
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn set_ime_show_tray_mode_indicator(show: bool) -> Result<ImeUiSettings, CoreError> {
    let result: Result<_, String> = (|| {
        write_ime_ui_value_to_path(
            ime_theme_path()?,
            "showTrayModeIndicator",
            "show_tray_mode_indicator",
            Some(show.into()),
        )?;
        ime_ui_settings_with_message("已保存输入法 UI 配置".into())
    })();
    result.map_err(CoreError::Other)
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn set_ime_candidate_panel_max_width(
    max_width: Option<f32>,
) -> Result<ImeUiSettings, CoreError> {
    let result: Result<_, String> = (|| {
        write_ime_candidate_panel_max_width_to_path(ime_theme_path()?, max_width)?;
        ime_ui_settings_with_message("已保存候选条最大宽度设置".into())
    })();
    result.map_err(CoreError::Other)
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn set_ime_ui_settings(
    color_scheme: keytao_theme::UiColorScheme,
    orientation: keytao_theme::PanelOrientation,
    accent_color: Option<String>,
    font_size: f32,
    corner_radius: Option<f32>,
    background_color: String,
    changed_fields: Option<u8>,
) -> Result<ImeUiSettings, CoreError> {
    let result: Result<_, String> = (|| {
        write_ime_ui_settings(
            color_scheme,
            orientation,
            accent_color,
            font_size,
            corner_radius,
            background_color,
            changed_fields,
        )?;
        ime_ui_settings_with_message("已保存输入法 UI 配置".into())
    })();
    result.map_err(CoreError::Other)
}

#[cfg(target_os = "android")]
pub fn set_ime_ui_settings(
    host: impl ImeHost,
    color_scheme: keytao_theme::UiColorScheme,
    orientation: keytao_theme::PanelOrientation,
    accent_color: Option<String>,
    font_size: f32,
    corner_radius: Option<f32>,
    background_color: String,
    changed_fields: Option<u8>,
) -> Result<ImeUiSettings, CoreError> {
    let result: Result<_, String> = (|| {
        let root = host.user_root()?;
        let theme_path = root.join("theme.yaml");
        keytao_theme::write_ime_ui_settings_to_path_with_changes(
            &theme_path,
            color_scheme,
            orientation,
            accent_color,
            font_size,
            corner_radius,
            background_color,
            changed_fields,
        )?;
        let reload_message = match write_android_reload_stamp(&root) {
            Ok(path) => format!(
                "已保存 Android 输入法 UI 配置并通知输入法重载：{}",
                path.display()
            ),
            Err(e) => format!("已保存 Android 输入法 UI 配置，但输入法重载通知失败：{e}"),
        };
        ime_ui_settings_from_paths(
            theme_path,
            Some(android_reload_stamp_path(&root)),
            reload_message,
        )
    })();
    result.map_err(CoreError::Other)
}

#[cfg(target_os = "ios")]
pub fn set_ime_ui_settings(
    host: impl ImeHost,
    color_scheme: keytao_theme::UiColorScheme,
    orientation: keytao_theme::PanelOrientation,
    accent_color: Option<String>,
    font_size: f32,
    corner_radius: Option<f32>,
    background_color: String,
    changed_fields: Option<u8>,
) -> Result<ImeUiSettings, CoreError> {
    let result: Result<_, String> = (|| {
        let root = host.user_root()?;
        let theme_path = root.join("theme.yaml");
        keytao_theme::write_ime_ui_settings_to_path_with_changes(
            &theme_path,
            color_scheme,
            orientation,
            accent_color,
            font_size,
            corner_radius,
            background_color,
            changed_fields,
        )?;
        let reload_message = match write_ios_reload_stamp(&root) {
            Ok(path) => format!(
                "已保存 iOS 输入法 UI 配置并通知输入法重载：{}",
                path.display()
            ),
            Err(e) => format!("已保存 iOS 输入法 UI 配置，但输入法重载通知失败：{e}"),
        };
        ime_ui_settings_from_paths(
            theme_path,
            Some(ios_reload_stamp_path(&root)),
            reload_message,
        )
    })();
    result.map_err(CoreError::Other)
}

// =========================================================================
// Mobile Keyboard Keypress Sound Effects & Custom Audio Import (Android/iOS/Desktop)
// =========================================================================

const MAX_KEY_SOUND_BYTES: usize = 2 * 1024 * 1024;
const KEY_SOUND_SLOTS: [&str; 4] = ["standard", "delete", "space", "return"];
pub const BUILTIN_KEY_SOUND_PROFILES: [&str; 5] = [
    "mechanical_blue",
    "mechanical_brown",
    "mahjong_thock",
    "typewriter",
    "waterdrop",
];

pub fn is_builtin_key_sound_profile(profile: &str) -> bool {
    BUILTIN_KEY_SOUND_PROFILES.contains(&profile.trim())
}

pub fn is_synthesizable_key_sound_profile(profile: &str) -> bool {
    let trimmed = profile.trim();
    trimmed == "system" || is_builtin_key_sound_profile(trimmed)
}

const BUILTIN_KEY_SOUND_SYNTH_VERSION: &str = "v3";

pub fn builtin_key_sound_filename(profile: &str, slot: &str) -> String {
    format!("builtin-{}-{}.wav", profile.trim(), slot.trim())
}

pub fn key_sound_profile_display_name(profile: &str) -> &'static str {
    match profile.trim() {
        "mechanical_blue" => "机械青轴",
        "mechanical_brown" => "机械茶轴",
        "mahjong_thock" => "麻将石子音",
        "typewriter" => "复古打字机",
        "waterdrop" => "清脆水滴",
        "custom" => "自定义音频",
        _ => "系统默认",
    }
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct KeySoundLibraryItem {
    pub filename: String,
    pub name: String,
    pub size_bytes: u64,
}

#[derive(Serialize, Deserialize, Clone, Debug, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct MobileKeySoundSettings {
    pub enabled: bool,
    pub volume: u8,
    pub profile: String,
    pub custom_standard: Option<String>,
    pub custom_delete: Option<String>,
    pub custom_space: Option<String>,
    pub custom_return: Option<String>,
    pub library: Vec<KeySoundLibraryItem>,
    pub sounds_dir: String,
    pub message: String,
}

pub fn mobile_key_sounds_dir(root: &Path) -> PathBuf {
    root.join("key-sounds")
}

fn mobile_key_sound_config_path(root: &Path) -> PathBuf {
    #[cfg(target_os = "ios")]
    {
        root.join("ios_ime.json")
    }
    #[cfg(target_os = "android")]
    {
        root.join("android_ime.json")
    }
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        let ios = root.join("ios_ime.json");
        if ios.is_file() {
            ios
        } else {
            root.join("android_ime.json")
        }
    }
}

fn read_json_object(path: &Path) -> serde_json::Map<String, serde_json::Value> {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|content| serde_json::from_str::<serde_json::Value>(&content).ok())
        .and_then(|value| value.as_object().cloned())
        .unwrap_or_default()
}

#[cfg(any(target_os = "android", target_os = "ios", test))]
fn read_json_object_for_write(
    path: &Path,
) -> Result<serde_json::Map<String, serde_json::Value>, String> {
    let content = match std::fs::read_to_string(path) {
        Ok(content) => content,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok(serde_json::Map::new());
        }
        Err(err) => return Err(format!("读取移动端输入法配置失败 {}: {err}", path.display())),
    };
    if content.trim().is_empty() {
        return Ok(serde_json::Map::new());
    }
    let value: serde_json::Value = serde_json::from_str(&content)
        .map_err(|err| format!("解析移动端输入法配置失败 {}: {err}", path.display()))?;
    value
        .as_object()
        .cloned()
        .ok_or_else(|| format!("移动端输入法配置根节点必须是对象: {}", path.display()))
}

fn normalize_key_sound_profile(raw: Option<&str>) -> String {
    match raw.map(str::trim).unwrap_or("system") {
        "custom" => "custom".into(),
        "mechanical_blue" => "mechanical_blue".into(),
        "mechanical_brown" => "mechanical_brown".into(),
        "mahjong_thock" => "mahjong_thock".into(),
        "typewriter" => "typewriter".into(),
        "waterdrop" => "waterdrop".into(),
        _ => "system".into(),
    }
}

/// Deterministic xorshift32 noise generator so synthesized clicks are crisp and reproducible.
fn synth_noise(state: &mut u32) -> f32 {
    let mut x = *state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    *state = x;
    ((x as f32) / (u32::MAX as f32)) * 2.0 - 1.0
}

fn encode_pcm16_wav(samples: &[f32], sample_rate: u32) -> Vec<u8> {
    // Append a brief 35 ms zero tail so OS audio players (afplay / SoundPlayer / SoundPool)
    // never truncate the resonance tail during output teardown.
    let tail_samples = ((sample_rate as usize) * 35) / 1000;
    let total_samples = samples.len() + tail_samples;
    let data_bytes = (total_samples * 2) as u32;
    let riff_size = 36u32.saturating_add(data_bytes);
    let mut out = Vec::with_capacity(44 + total_samples * 2);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&riff_size.to_le_bytes());
    out.extend_from_slice(b"WAVE");
    out.extend_from_slice(b"fmt ");
    out.extend_from_slice(&16u32.to_le_bytes()); // PCM chunk size
    out.extend_from_slice(&1u16.to_le_bytes()); // AudioFormat = PCM
    out.extend_from_slice(&1u16.to_le_bytes()); // Channels = 1 (mono)
    out.extend_from_slice(&sample_rate.to_le_bytes());
    out.extend_from_slice(&(sample_rate * 2).to_le_bytes()); // ByteRate
    out.extend_from_slice(&2u16.to_le_bytes()); // BlockAlign
    out.extend_from_slice(&16u16.to_le_bytes()); // BitsPerSample
    out.extend_from_slice(b"data");
    out.extend_from_slice(&data_bytes.to_le_bytes());
    // Soft-limit then peak-normalize so every profile is crisp and clearly audible
    // on both phone speakers and desktop speakers without harsh digital clipping.
    let mut peak = 0.0f32;
    let mut shaped = Vec::with_capacity(samples.len());
    for &s in samples {
        let soft = (s * 1.15).tanh();
        peak = peak.max(soft.abs());
        shaped.push(soft);
    }
    let norm = if peak > 1e-4 { 0.94 / peak } else { 1.0 };
    for s in shaped {
        let clamped = (s * norm).clamp(-1.0, 1.0);
        let pcm = (clamped * 32000.0).round() as i16;
        out.extend_from_slice(&pcm.to_le_bytes());
    }
    out.resize(out.len() + tail_samples * 2, 0);
    out
}

/// Pure-Rust synthesizer producing crisp, normalized 44.1 kHz mono WAV clips for
/// `"system"` plus the 5 built-in keypress profiles across all 4 slots
/// (`standard`, `delete`, `space`, `return`).
pub fn synthesize_builtin_key_sound_wav(profile: &str, slot: &str) -> Option<Vec<u8>> {
    use std::f32::consts::TAU;
    if !is_synthesizable_key_sound_profile(profile) || !KEY_SOUND_SLOTS.contains(&slot) {
        return None;
    }
    const SR: u32 = 48_000;
    let duration_ms: f32 = match (profile, slot) {
        ("typewriter", "return") => 185.0,
        ("waterdrop", "return") => 135.0,
        ("waterdrop", _) => 105.0,
        ("mahjong_thock", "space") => 108.0,
        ("mahjong_thock", _) => 92.0,
        ("mechanical_blue", "return") => 98.0,
        ("mechanical_blue", _) => 82.0,
        ("mechanical_brown", _) => 78.0,
        ("typewriter", _) => 96.0,
        ("system", "return") => 84.0,
        ("system", _) => 72.0,
        _ => 80.0,
    };
    let total = ((SR as f32) * (duration_ms / 1000.0)).round() as usize;
    let mut samples = vec![0.0f32; total];
    let mut rng: u32 = match (profile, slot) {
        ("system", _) => 0x3A91_7E4D,
        ("mechanical_blue", _) => 0x51A7_9B31,
        ("mechanical_brown", _) => 0x2F41_C813,
        ("mahjong_thock", _) => 0x9E37_79B9,
        ("typewriter", _) => 0x7C2A_55E1,
        _ => 0x4D88_13F7,
    } ^ (slot.len() as u32 * 0x0101_0101);

    let slot_pitch: f32 = match slot {
        "space" => 0.74,
        "return" => 0.88,
        "delete" => 1.18,
        _ => 1.0,
    };

    let mut lp_state = 0.0f32;
    let mut hp_prev_in = 0.0f32;
    let mut hp_prev_out = 0.0f32;
    let mut phase_a = 0.0f32;
    let mut phase_b = 0.0f32;

    for (i, sample) in samples.iter_mut().enumerate() {
        let t = (i as f32) / (SR as f32);
        let raw_noise = synth_noise(&mut rng);
        // Simple 1-pole low-pass and high-pass helpers for realistic transient shaping.
        lp_state += 0.24 * (raw_noise - lp_state);
        let hp = 0.78 * (hp_prev_out + raw_noise - hp_prev_in);
        hp_prev_in = raw_noise;
        hp_prev_out = hp;

        let mut v = match profile {
            "system" => {
                // Clean, modern smartphone key-tap (Tock-like soft wooden/glass click)
                let f_tap = (1180.0 * (-t * 90.0).exp() + 520.0) * slot_pitch;
                phase_a += TAU * f_tap / (SR as f32);
                let body = phase_a.sin() * (-t * 68.0).exp() * 0.78
                    + (t * 1950.0 * slot_pitch * TAU).sin() * (-t * 140.0).exp() * 0.38
                    + lp_state * (-t * 150.0).exp() * 0.36
                    + hp * (-t * 260.0).exp() * 0.22;
                let tail = if slot == "return" && t >= 0.012 {
                    let rt = t - 0.012;
                    (rt * 1340.0 * TAU).sin() * (-rt * 78.0).exp() * 0.42
                } else {
                    0.0
                };
                body + tail
            }
            "mechanical_blue" => {
                // Sharp metallic click-jacket snap + crisp PBT bottom-out + second click
                let click = (t * 2850.0 * slot_pitch * TAU).sin() * (-t * 145.0).exp() * 0.65
                    + hp * (-t * 210.0).exp() * 0.72;
                let housing = (t * 680.0 * slot_pitch * TAU).sin() * (-t * 68.0).exp() * 0.58
                    + (t * 1420.0 * slot_pitch * TAU).sin() * (-t * 100.0).exp() * 0.38;
                let second_t = (t - 0.013).max(0.0);
                let second_snap = if t >= 0.013 {
                    let gain = if slot == "return" { 0.76 } else { 0.42 };
                    ((second_t * 3350.0 * slot_pitch * TAU).sin() * (-second_t * 160.0).exp()
                        + hp * (-second_t * 195.0).exp() * 0.55)
                        * gain
                } else {
                    0.0
                };
                click + housing + second_snap
            }
            "mechanical_brown" => {
                // Balanced warm tactile bump without piercing click-jacket highs
                let bump = (t * 620.0 * slot_pitch * TAU).sin() * (-t * 72.0).exp() * 0.72
                    + (t * 1160.0 * slot_pitch * TAU).sin() * (-t * 110.0).exp() * 0.42;
                let tap = lp_state * (-t * 135.0).exp() * 0.62
                    + hp * (-t * 260.0).exp() * 0.24;
                let bottom_t = (t - 0.010).max(0.0);
                let bottom = if t >= 0.010 {
                    (bottom_t * 440.0 * slot_pitch * TAU).sin() * (-bottom_t * 82.0).exp() * 0.52
                } else {
                    0.0
                };
                bump + tap + bottom
            }
            "mahjong_thock" => {
                // Deep lubed POM/FR4 creamy thock with resonant woody pitch drop
                let f_body = (460.0 * (-t * 58.0).exp() + 210.0) * slot_pitch;
                phase_a += TAU * f_body / (SR as f32);
                let f_wood = (920.0 * (-t * 84.0).exp() + 360.0) * slot_pitch;
                phase_b += TAU * f_wood / (SR as f32);
                let thock = phase_a.sin() * (-t * 52.0).exp() * 0.90
                    + phase_b.sin() * (-t * 92.0).exp() * 0.46
                    + lp_state * (-t * 130.0).exp() * 0.48;
                thock
            }
            "typewriter" => {
                // Vintage steel hammer strike + carriage bell ring on Return
                let strike = hp * (-t * 170.0).exp() * 0.78
                    + (t * 1540.0 * slot_pitch * TAU).sin() * (-t * 88.0).exp() * 0.54
                    + (t * 2980.0 * slot_pitch * TAU).sin() * (-t * 125.0).exp() * 0.42
                    + (t * 450.0 * slot_pitch * TAU).sin() * (-t * 62.0).exp() * 0.46;
                let bell = if slot == "return" && t >= 0.016 {
                    let bt = t - 0.016;
                    ((bt * 2240.0 * TAU).sin() * 0.54 + (bt * 4490.0 * TAU).sin() * 0.24)
                        * (-bt * 18.0).exp()
                } else {
                    0.0
                };
                strike + bell
            }
            "waterdrop" => {
                // Melodic resonant droplet pitch sweep
                let f_drop = match slot {
                    "delete" => 840.0 - 380.0 * (1.0 - (-t * 36.0).exp()),
                    "space" => 330.0 + 380.0 * (1.0 - (-t * 42.0).exp()),
                    "return" => 580.0 + 640.0 * (1.0 - (-t * 40.0).exp()),
                    _ => 530.0 + 560.0 * (1.0 - (-t * 44.0).exp()),
                };
                phase_a += TAU * f_drop / (SR as f32);
                let attack = (t / 0.0025).min(1.0);
                let drop = phase_a.sin() * attack * (-t * 38.0).exp() * 0.88;
                let chord = if slot == "return" && t >= 0.024 {
                    let ct = t - 0.024;
                    phase_b += TAU * (f_drop * 1.498) / (SR as f32);
                    phase_b.sin() * (ct / 0.003).min(1.0) * (-ct * 30.0).exp() * 0.56
                } else {
                    0.0
                };
                drop + chord
            }
            _ => 0.0,
        };

        // Soft 0.5 ms fade-in & 4 ms fade-out to avoid DC clicks.
        let fade_in = (i as f32 / 24.0).min(1.0);
        let remain = total.saturating_sub(1 + i) as f32;
        let fade_out = (remain / 192.0).min(1.0);
        v *= fade_in * fade_out;
        *sample = v;
    }

    Some(encode_pcm16_wav(&samples, SR))
}

/// Ensures the 4 synthesized WAV clips for `"system"` or a built-in sound profile exist
/// under `<userRoot>/key-sounds/` and stay upgraded to the latest synthesis version.
pub fn ensure_builtin_key_sounds_materialized(root: &Path, profile: &str) -> Result<(), String> {
    if !is_synthesizable_key_sound_profile(profile) {
        return Ok(());
    }
    let sounds_dir = mobile_key_sounds_dir(root);
    std::fs::create_dir_all(&sounds_dir)
        .map_err(|e| format!("创建内置按键音效目录失败: {e}"))?;
    let stamp_path = sounds_dir.join(".builtin-synth-version");
    let stamp_matches = std::fs::read_to_string(&stamp_path)
        .map(|s| s.trim() == BUILTIN_KEY_SOUND_SYNTH_VERSION)
        .unwrap_or(false);
    if !stamp_matches {
        // Purge stale synthesized clips from older versions so every profile regenerates cleanly.
        if let Ok(rd) = std::fs::read_dir(&sounds_dir) {
            for entry in rd.flatten() {
                let path = entry.path();
                if path.is_file()
                    && path
                        .file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(|n| n.starts_with("builtin-") && n.ends_with(".wav"))
                {
                    let _ = std::fs::remove_file(&path);
                }
            }
        }
        let _ = write_file_atomic(&stamp_path, BUILTIN_KEY_SOUND_SYNTH_VERSION.as_bytes());
    }
    for slot in KEY_SOUND_SLOTS {
        let target = sounds_dir.join(builtin_key_sound_filename(profile, slot));
        if stamp_matches && target.is_file() && std::fs::metadata(&target).is_ok_and(|m| m.len() >= 44) {
            continue;
        }
        if let Some(wav) = synthesize_builtin_key_sound_wav(profile, slot) {
            write_file_atomic(&target, &wav)
                .map_err(|e| format!("写入内置按键音效 {profile}/{slot} 失败: {e}"))?;
        }
    }
    Ok(())
}

fn key_sound_library_index_path(root: &Path) -> PathBuf {
    mobile_key_sounds_dir(root).join("library.json")
}

#[derive(Serialize, Deserialize, Clone, Debug, Default)]
#[serde(rename_all = "camelCase")]
struct KeySoundLibraryIndex {
    #[serde(default)]
    items: Vec<KeySoundLibraryIndexEntry>,
}

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(rename_all = "camelCase")]
struct KeySoundLibraryIndexEntry {
    filename: String,
    name: String,
}

fn read_key_sound_library_index(root: &Path) -> KeySoundLibraryIndex {
    let path = key_sound_library_index_path(root);
    std::fs::read_to_string(path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

fn write_key_sound_library_index(root: &Path, index: &KeySoundLibraryIndex) -> Result<(), String> {
    let sounds_dir = mobile_key_sounds_dir(root);
    std::fs::create_dir_all(&sounds_dir)
        .map_err(|e| format!("创建按键音效目录失败: {e}"))?;
    let content = serde_json::to_string_pretty(index)
        .map_err(|e| format!("序列化音频库索引失败: {e}"))?;
    write_file_atomic(&key_sound_library_index_path(root), format!("{content}\n").as_bytes())
        .map_err(|e| format!("写入音频库索引失败: {e}"))
}

fn is_supported_sound_ext(ext: &str) -> bool {
    matches!(ext, "wav" | "mp3" | "m4a" | "caf" | "ogg")
}

fn list_key_sound_library(root: &Path) -> Vec<KeySoundLibraryItem> {
    let sounds_dir = mobile_key_sounds_dir(root);
    let index = read_key_sound_library_index(root);
    let mut name_by_file: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    let mut order: Vec<String> = Vec::new();
    for entry in index.items {
        if let Some(clean) = sanitize_sound_filename(Some(&entry.filename)) {
            if !clean.starts_with("builtin-") && sounds_dir.join(&clean).is_file() {
                if !name_by_file.contains_key(&clean) {
                    order.push(clean.clone());
                }
                let display = entry.name.trim();
                name_by_file.insert(
                    clean.clone(),
                    if display.is_empty() { clean } else { display.to_owned() },
                );
            }
        }
    }
    if let Ok(rd) = std::fs::read_dir(&sounds_dir) {
        let mut discovered: Vec<String> = rd
            .flatten()
            .filter_map(|e| {
                let path = e.path();
                if !path.is_file() {
                    return None;
                }
                let name = path.file_name()?.to_str()?.to_owned();
                if name.starts_with("builtin-") || name == "library.json" {
                    return None;
                }
                let ext = path.extension()?.to_str()?.to_ascii_lowercase();
                if !is_supported_sound_ext(&ext) {
                    return None;
                }
                sanitize_sound_filename(Some(&name))
            })
            .collect();
        discovered.sort();
        for fname in discovered {
            if !name_by_file.contains_key(&fname) {
                order.push(fname.clone());
                name_by_file.insert(fname.clone(), fname);
            }
        }
    }
    order
        .into_iter()
        .filter_map(|filename| {
            let meta = std::fs::metadata(sounds_dir.join(&filename)).ok()?;
            let name = name_by_file.remove(&filename).unwrap_or_else(|| filename.clone());
            Some(KeySoundLibraryItem {
                filename,
                name,
                size_bytes: meta.len(),
            })
        })
        .collect()
}

/// Validates a per-key slot selection value:
/// - `"system"`
/// - `"builtin:<profile>"` or `"builtin:<profile>:<slot>"`
/// - `<filename>` (a custom file under `key-sounds/`)
pub fn sanitize_sound_selection(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed == "system" {
        return Some("system".into());
    }
    if let Some(rest) = trimmed.strip_prefix("builtin:") {
        let mut parts = rest.split(':');
        let profile = parts.next()?.trim();
        if !is_builtin_key_sound_profile(profile) {
            return None;
        }
        return match (parts.next(), parts.next()) {
            (None, None) => Some(format!("builtin:{profile}")),
            (Some(slot), None) if KEY_SOUND_SLOTS.contains(&slot.trim()) => {
                Some(format!("builtin:{profile}:{}", slot.trim()))
            }
            _ => None,
        };
    }
    sanitize_sound_filename(Some(trimmed))
}

fn resolve_selection_to_file(
    root: &Path,
    selection: &str,
    fallback_slot: &str,
) -> Result<Option<PathBuf>, String> {
    if selection == "system" {
        ensure_builtin_key_sounds_materialized(root, "system")?;
        return Ok(Some(
            mobile_key_sounds_dir(root).join(builtin_key_sound_filename("system", fallback_slot)),
        ));
    }
    if let Some(rest) = selection.strip_prefix("builtin:") {
        let mut parts = rest.split(':');
        if let Some(prof) = parts.next() {
            if is_synthesizable_key_sound_profile(prof) {
                let target_slot = parts
                    .next()
                    .filter(|s| KEY_SOUND_SLOTS.contains(s))
                    .unwrap_or(fallback_slot);
                ensure_builtin_key_sounds_materialized(root, prof)?;
                return Ok(Some(
                    mobile_key_sounds_dir(root).join(builtin_key_sound_filename(prof, target_slot)),
                ));
            }
        }
        return Ok(None);
    }
    if let Some(fname) = sanitize_sound_filename(Some(selection)) {
        let path = mobile_key_sounds_dir(root).join(&fname);
        if path.is_file() {
            return Ok(Some(path));
        }
    }
    Ok(None)
}

/// Resolves the on-disk audio file path for preview playback (system, built-in, library item, or slot).
pub fn resolve_key_sound_preview_file(
    root: &Path,
    source: &str,
    slot: &str,
) -> Result<Option<PathBuf>, String> {
    let norm_slot = if KEY_SOUND_SLOTS.contains(&slot.trim()) {
        slot.trim()
    } else {
        "standard"
    };
    let trimmed = source.trim();
    if trimmed.is_empty() || trimmed == "system" {
        ensure_builtin_key_sounds_materialized(root, "system")?;
        return Ok(Some(
            mobile_key_sounds_dir(root).join(builtin_key_sound_filename("system", norm_slot)),
        ));
    }
    if trimmed.starts_with("builtin:") {
        return resolve_selection_to_file(root, trimmed, norm_slot);
    }
    if let Some(target_slot) = trimmed.strip_prefix("slot:") {
        let s = if KEY_SOUND_SLOTS.contains(&target_slot) {
            target_slot
        } else {
            norm_slot
        };
        let settings = read_mobile_key_sound_settings_from_root(root, String::new());
        let slot_val = match s {
            "delete" => settings.custom_delete.as_deref(),
            "space" => settings.custom_space.as_deref(),
            "return" => settings.custom_return.as_deref(),
            _ => settings.custom_standard.as_deref(),
        };
        if let Some(sel) = slot_val {
            return resolve_selection_to_file(root, sel, s);
        }
        if settings.profile == "custom" {
            if let Some(std_sel) = settings.custom_standard.as_deref() {
                return resolve_selection_to_file(root, std_sel, s);
            }
            ensure_builtin_key_sounds_materialized(root, "system")?;
            return Ok(Some(
                mobile_key_sounds_dir(root).join(builtin_key_sound_filename("system", s)),
            ));
        }
        if is_synthesizable_key_sound_profile(&settings.profile) {
            ensure_builtin_key_sounds_materialized(root, &settings.profile)?;
            return Ok(Some(
                mobile_key_sounds_dir(root).join(builtin_key_sound_filename(&settings.profile, s)),
            ));
        }
        return Ok(None);
    }
    if is_synthesizable_key_sound_profile(trimmed) {
        ensure_builtin_key_sounds_materialized(root, trimmed)?;
        return Ok(Some(
            mobile_key_sounds_dir(root).join(builtin_key_sound_filename(trimmed, norm_slot)),
        ));
    }
    if trimmed == "custom" {
        let settings = read_mobile_key_sound_settings_from_root(root, String::new());
        let picked = match norm_slot {
            "delete" => settings.custom_delete.or(settings.custom_standard),
            "space" => settings.custom_space.or(settings.custom_standard),
            "return" => settings.custom_return.or(settings.custom_standard),
            _ => settings.custom_standard,
        };
        if let Some(sel) = picked {
            return resolve_selection_to_file(root, &sel, norm_slot);
        }
        return Ok(None);
    }
    // Direct library filename preview
    resolve_selection_to_file(root, trimmed, norm_slot)
}

fn key_sound_slot_json_key(slot: &str) -> Option<&'static str> {
    match slot.trim() {
        "standard" => Some("keySoundCustomStandard"),
        "delete" => Some("keySoundCustomDelete"),
        "space" => Some("keySoundCustomSpace"),
        "return" => Some("keySoundCustomReturn"),
        _ => None,
    }
}

fn sanitize_sound_filename(raw: Option<&str>) -> Option<String> {
    let name = raw?.trim();
    if name.is_empty()
        || name.len() > 128
        || name.contains('/')
        || name.contains('\\')
        || name.contains("..")
        || name.starts_with('.')
    {
        return None;
    }
    Some(name.to_owned())
}

fn validate_key_sound_audio(ext: &str, bytes: &[u8]) -> Result<(), String> {
    if bytes.len() < 12 {
        return Err("音频文件过小或已损坏".into());
    }
    if bytes.len() > MAX_KEY_SOUND_BYTES {
        return Err("音频文件不能超过 2 MB，请选择简短清脆的按键音效".into());
    }
    let valid = match ext {
        "wav" => &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WAVE",
        "caf" => &bytes[0..4] == b"caff",
        "ogg" => &bytes[0..4] == b"OggS",
        "m4a" => &bytes[4..8] == b"ftyp",
        "mp3" => &bytes[0..3] == b"ID3" || (bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0),
        _ => false,
    };
    if !valid {
        return Err(format!("音频文件内容与 .{ext} 格式不匹配或不受支持"));
    }
    Ok(())
}

fn write_mobile_reload_stamp(root: &Path) {
    #[cfg(target_os = "android")]
    {
        let _ = write_android_reload_stamp(root);
    }
    #[cfg(target_os = "ios")]
    {
        let _ = write_ios_reload_stamp(root);
    }
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        let stamp = root.join("keytao-ime.reload");
        let ts = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis())
            .unwrap_or(0);
        let _ = write_file_atomic(&stamp, format!("{ts}\n").as_bytes());
    }
}

pub fn read_mobile_key_sound_settings_from_root(
    root: &Path,
    message: String,
) -> MobileKeySoundSettings {
    let path = mobile_key_sound_config_path(root);
    let config = read_json_object(&path);
    let sounds_dir = mobile_key_sounds_dir(root);
    let library = list_key_sound_library(root);
    let slot_selection = |key: &str| {
        sanitize_sound_selection(config.get(key).and_then(|v| v.as_str())).filter(|sel| {
            sel == "system"
                || sel.starts_with("builtin:")
                || sounds_dir.join(sel).is_file()
        })
    };
    let custom_standard = slot_selection("keySoundCustomStandard");
    let custom_delete = slot_selection("keySoundCustomDelete");
    let custom_space = slot_selection("keySoundCustomSpace");
    let custom_return = slot_selection("keySoundCustomReturn");
    let has_any_custom = custom_standard.is_some()
        || custom_delete.is_some()
        || custom_space.is_some()
        || custom_return.is_some()
        || !library.is_empty();
    let mut profile = normalize_key_sound_profile(
        config.get("keySoundProfile").and_then(|v| v.as_str()),
    );
    if profile == "custom" && !has_any_custom {
        profile = "system".into();
    }
    MobileKeySoundSettings {
        enabled: config
            .get("keySoundEnabled")
            .and_then(|v| v.as_bool())
            .unwrap_or(false),
        volume: config
            .get("keySoundVolume")
            .and_then(|v| v.as_u64())
            .unwrap_or(100)
            .clamp(0, 100) as u8,
        profile,
        custom_standard,
        custom_delete,
        custom_space,
        custom_return,
        library,
        sounds_dir: sounds_dir.to_string_lossy().into_owned(),
        message,
    }
}

pub fn save_mobile_key_sound_settings_at(
    root: &Path,
    enabled: bool,
    volume: u8,
    profile: &str,
) -> Result<MobileKeySoundSettings, String> {
    let path = mobile_key_sound_config_path(root);
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("创建按键音效配置目录失败: {e}"))?;
    }
    let mut config = read_json_object(&path);
    let normalized_profile = normalize_key_sound_profile(Some(profile));
    if is_synthesizable_key_sound_profile(&normalized_profile) {
        ensure_builtin_key_sounds_materialized(root, &normalized_profile)?;
    }
    config.insert("keySoundEnabled".into(), serde_json::Value::Bool(enabled));
    config.insert(
        "keySoundVolume".into(),
        serde_json::Value::from(volume.clamp(0, 100)),
    );
    config.insert(
        "keySoundProfile".into(),
        serde_json::Value::String(normalized_profile.clone()),
    );
    let content = serde_json::to_string_pretty(&serde_json::Value::Object(config))
        .map_err(|e| format!("序列化按键音效配置失败: {e}"))?;
    write_file_atomic(&path, format!("{content}\n").as_bytes())
        .map_err(|e| format!("写入按键音效配置失败: {e}"))?;
    write_mobile_reload_stamp(root);
    Ok(read_mobile_key_sound_settings_from_root(
        root,
        format!("已切换按键音效：{}", key_sound_profile_display_name(&normalized_profile)),
    ))
}

fn remove_unreferenced_sound(
    sounds_dir: &Path,
    config: &serde_json::Map<String, serde_json::Value>,
    old_name: &str,
) {
    let still_used = KEY_SOUND_SLOTS.iter().any(|slot| {
        key_sound_slot_json_key(slot)
            .and_then(|k| config.get(k))
            .and_then(|v| v.as_str())
            == Some(old_name)
    });
    if !still_used {
        let _ = std::fs::remove_file(sounds_dir.join(old_name));
    }
}

/// Validate and store an audio file under `<prefix>-<content hash>.<ext>`, returning its file name.
fn store_custom_sound(root: &Path, source_path: &Path, prefix: &str) -> Result<String, String> {
    if !source_path.is_file() {
        return Err(format!("找不到音频文件：{}", source_path.display()));
    }
    let ext = source_path
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.trim().to_ascii_lowercase())
        .filter(|e| is_supported_sound_ext(e))
        .ok_or("仅支持导入 .wav / .mp3 / .m4a / .caf / .ogg 按键音效文件")?;
    let meta = std::fs::metadata(source_path)
        .map_err(|e| format!("读取音频文件信息失败: {e}"))?;
    if meta.len() as usize > MAX_KEY_SOUND_BYTES {
        return Err("音频文件不能超过 2 MB，请选择简短清脆的按键音效".into());
    }
    let bytes = std::fs::read(source_path)
        .map_err(|e| format!("读取音频文件失败: {e}"))?;
    validate_key_sound_audio(&ext, &bytes)?;

    use sha2::{Digest, Sha256};
    let hash = Sha256::digest(&bytes);
    let hash_hex = format!(
        "{:02x}{:02x}{:02x}{:02x}",
        hash[0], hash[1], hash[2], hash[3]
    );
    let filename = format!("{prefix}-{hash_hex}.{ext}");
    let sounds_dir = mobile_key_sounds_dir(root);
    std::fs::create_dir_all(&sounds_dir)
        .map_err(|e| format!("创建按键音效目录失败: {e}"))?;
    write_file_atomic(&sounds_dir.join(&filename), &bytes)
        .map_err(|e| format!("保存自定义按键音效失败: {e}"))?;
    Ok(filename)
}

pub fn import_custom_key_sound_at(
    root: &Path,
    slot: &str,
    source_path: &Path,
) -> Result<MobileKeySoundSettings, String> {
    let json_key = key_sound_slot_json_key(slot)
        .ok_or_else(|| format!("不支持的按键音效槽位：{slot}"))?;
    let filename = store_custom_sound(root, source_path, slot.trim())?;

    let path = mobile_key_sound_config_path(root);
    let mut config = read_json_object(&path);
    let previous = sanitize_sound_filename(config.get(json_key).and_then(|v| v.as_str()));
    config.insert(json_key.into(), serde_json::Value::String(filename.clone()));
    config.insert(
        "keySoundProfile".into(),
        serde_json::Value::String("custom".into()),
    );
    config.insert("keySoundEnabled".into(), serde_json::Value::Bool(true));
    if let Some(old_name) = previous.filter(|old| old != &filename) {
        remove_unreferenced_sound(&mobile_key_sounds_dir(root), &config, &old_name);
    }

    let content = serde_json::to_string_pretty(&serde_json::Value::Object(config))
        .map_err(|e| format!("序列化按键音效配置失败: {e}"))?;
    write_file_atomic(&path, format!("{content}\n").as_bytes())
        .map_err(|e| format!("写入按键音效配置失败: {e}"))?;
    write_mobile_reload_stamp(root);

    Ok(read_mobile_key_sound_settings_from_root(
        root,
        format!("已导入自定义按键音效：{filename}"),
    ))
}

pub fn clear_custom_key_sound_at(
    root: &Path,
    slot: &str,
) -> Result<MobileKeySoundSettings, String> {
    let sounds_dir = mobile_key_sounds_dir(root);
    let path = mobile_key_sound_config_path(root);
    let mut config = read_json_object(&path);
    let mut removed_files = Vec::new();
    if slot.trim() == "all" {
        for s in KEY_SOUND_SLOTS {
            if let Some(key) = key_sound_slot_json_key(s) {
                if let Some(old) = sanitize_sound_filename(config.remove(key).as_ref().and_then(|v| v.as_str())) {
                    removed_files.push(old);
                }
            }
        }
        config.insert(
            "keySoundProfile".into(),
            serde_json::Value::String("system".into()),
        );
    } else {
        let json_key = key_sound_slot_json_key(slot)
            .ok_or_else(|| format!("不支持的按键音效槽位：{slot}"))?;
        if let Some(old) = sanitize_sound_filename(config.remove(json_key).as_ref().and_then(|v| v.as_str())) {
            removed_files.push(old);
        }
        let still_has_any = KEY_SOUND_SLOTS.iter().any(|s| {
            key_sound_slot_json_key(s)
                .and_then(|k| config.get(k))
                .and_then(|v| v.as_str())
                .and_then(|n| sanitize_sound_filename(Some(n)))
                .is_some()
        });
        if !still_has_any {
            config.insert(
                "keySoundProfile".into(),
                serde_json::Value::String("system".into()),
            );
        }
    }
    for old_name in removed_files {
        remove_unreferenced_sound(&sounds_dir, &config, &old_name);
    }
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("创建按键音效配置目录失败: {e}"))?;
    }
    let content = serde_json::to_string_pretty(&serde_json::Value::Object(config))
        .map_err(|e| format!("序列化按键音效配置失败: {e}"))?;
    write_file_atomic(&path, format!("{content}\n").as_bytes())
        .map_err(|e| format!("写入按键音效配置失败: {e}"))?;
    write_mobile_reload_stamp(root);

    Ok(read_mobile_key_sound_settings_from_root(
        root,
        "已清除自定义按键音效".into(),
    ))
}

fn register_sound_in_library(root: &Path, filename: &str, display_name: &str) -> Result<(), String> {
    let mut index = read_key_sound_library_index(root);
    let clean_name = display_name.trim();
    let final_name = if clean_name.is_empty() {
        filename.to_owned()
    } else {
        clean_name.chars().take(64).collect()
    };
    if let Some(existing) = index.items.iter_mut().find(|item| item.filename == filename) {
        existing.name = final_name;
    } else {
        index.items.push(KeySoundLibraryIndexEntry {
            filename: filename.to_owned(),
            name: final_name,
        });
    }
    write_key_sound_library_index(root, &index)
}

pub fn add_custom_key_sound_to_library_at(
    root: &Path,
    source_path: &Path,
    display_name: Option<&str>,
) -> Result<MobileKeySoundSettings, String> {
    let filename = store_custom_sound(root, source_path, "custom")?;

    let fallback_name = source_path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(&filename);
    let label = display_name
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(fallback_name);
    register_sound_in_library(root, &filename, label)?;

    Ok(read_mobile_key_sound_settings_from_root(
        root,
        format!("已上传音频「{label}」到音频库，可在下方为各按键单独选择"),
    ))
}

pub fn delete_custom_key_sound_from_library_at(
    root: &Path,
    filename: &str,
) -> Result<MobileKeySoundSettings, String> {
    let clean = sanitize_sound_filename(Some(filename))
        .filter(|name| !name.starts_with("builtin-"))
        .ok_or_else(|| format!("无效的自定义音频文件名：{filename}"))?;
    let sounds_dir = mobile_key_sounds_dir(root);
    let _ = std::fs::remove_file(sounds_dir.join(&clean));

    let mut index = read_key_sound_library_index(root);
    index.items.retain(|entry| entry.filename != clean);
    let _ = write_key_sound_library_index(root, &index);

    let path = mobile_key_sound_config_path(root);
    let mut config = read_json_object(&path);
    let mut changed = false;
    for slot in KEY_SOUND_SLOTS {
        if let Some(key) = key_sound_slot_json_key(slot) {
            if config.get(key).and_then(|v| v.as_str()) == Some(clean.as_str()) {
                config.remove(key);
                changed = true;
            }
        }
    }
    if changed {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("创建按键音效配置目录失败: {e}"))?;
        }
        let content = serde_json::to_string_pretty(&serde_json::Value::Object(config))
            .map_err(|e| format!("序列化按键音效配置失败: {e}"))?;
        write_file_atomic(&path, format!("{content}\n").as_bytes())
            .map_err(|e| format!("写入按键音效配置失败: {e}"))?;
        write_mobile_reload_stamp(root);
    }

    Ok(read_mobile_key_sound_settings_from_root(
        root,
        format!("已从音频库删除：{clean}"),
    ))
}

pub fn set_mobile_key_sound_slot_at(
    root: &Path,
    slot: &str,
    selection: &str,
) -> Result<MobileKeySoundSettings, String> {
    let sounds_dir = mobile_key_sounds_dir(root);
    let path = mobile_key_sound_config_path(root);
    let mut config = read_json_object(&path);
    let trimmed_slot = slot.trim();
    let trimmed_sel = selection.trim();

    if trimmed_slot == "all" && (trimmed_sel.is_empty() || trimmed_sel == "follow") {
        for s in KEY_SOUND_SLOTS {
            if let Some(key) = key_sound_slot_json_key(s) {
                config.remove(key);
            }
        }
    } else {
        let json_key = key_sound_slot_json_key(trimmed_slot)
            .ok_or_else(|| format!("不支持的按键音效槽位：{slot}"))?;
        if trimmed_sel.is_empty() || trimmed_sel == "follow" {
            config.remove(json_key);
        } else {
            let clean = sanitize_sound_selection(Some(trimmed_sel))
                .ok_or_else(|| format!("无效的按键音效选择：{selection}"))?;
            if let Some(rest) = clean.strip_prefix("builtin:") {
                if let Some(prof) = rest.split(':').next() {
                    ensure_builtin_key_sounds_materialized(root, prof)?;
                }
            } else if clean == "system" {
                ensure_builtin_key_sounds_materialized(root, "system")?;
            } else if !sounds_dir.join(&clean).is_file() {
                return Err(format!("音频库中不存在文件：{clean}"));
            }
            config.insert(json_key.into(), serde_json::Value::String(clean));
            config.insert("keySoundEnabled".into(), serde_json::Value::Bool(true));
        }
    }

    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)
            .map_err(|e| format!("创建按键音效配置目录失败: {e}"))?;
    }
    let content = serde_json::to_string_pretty(&serde_json::Value::Object(config))
        .map_err(|e| format!("序列化按键音效配置失败: {e}"))?;
    write_file_atomic(&path, format!("{content}\n").as_bytes())
        .map_err(|e| format!("写入按键音效配置失败: {e}"))?;
    write_mobile_reload_stamp(root);

    Ok(read_mobile_key_sound_settings_from_root(
        root,
        "已更新单键音效配置并通知输入法重载".into(),
    ))
}

pub async fn add_custom_key_sound_to_library(
    host: impl ImeHost,
    source_path: String,
    display_name: Option<String>,
) -> Result<MobileKeySoundSettings, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    add_custom_key_sound_to_library_at(&root, Path::new(&source_path), display_name.as_deref())
        .map_err(CoreError::Other)
}

pub async fn delete_custom_key_sound_from_library(
    host: impl ImeHost,
    filename: String,
) -> Result<MobileKeySoundSettings, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    delete_custom_key_sound_from_library_at(&root, &filename).map_err(CoreError::Other)
}

pub async fn set_mobile_key_sound_slot(
    host: impl ImeHost,
    slot: String,
    selection: String,
) -> Result<MobileKeySoundSettings, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    set_mobile_key_sound_slot_at(&root, &slot, &selection).map_err(CoreError::Other)
}

pub async fn resolve_mobile_key_sound_preview_path(
    host: impl ImeHost,
    source: String,
    slot: String,
) -> Result<Option<String>, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    resolve_key_sound_preview_file(&root, &source, &slot)
        .map(|opt| opt.map(|p| p.to_string_lossy().into_owned()))
        .map_err(CoreError::Other)
}

pub async fn get_mobile_key_sound_settings(
    host: impl ImeHost,
) -> Result<MobileKeySoundSettings, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    let settings = read_mobile_key_sound_settings_from_root(&root, "已读取按键音效配置".into());
    if root.is_dir() {
        let _ = ensure_builtin_key_sounds_materialized(&root, "system");
        if is_synthesizable_key_sound_profile(&settings.profile) {
            let _ = ensure_builtin_key_sounds_materialized(&root, &settings.profile);
        }
    }
    Ok(settings)
}

pub async fn set_mobile_key_sound_settings(
    host: impl ImeHost,
    enabled: bool,
    volume: u8,
    profile: String,
) -> Result<MobileKeySoundSettings, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    save_mobile_key_sound_settings_at(&root, enabled, volume, &profile).map_err(CoreError::Other)
}

pub async fn import_custom_key_sound(
    host: impl ImeHost,
    slot: String,
    source_path: String,
) -> Result<MobileKeySoundSettings, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    import_custom_key_sound_at(&root, &slot, Path::new(&source_path)).map_err(CoreError::Other)
}

pub fn read_mobile_toolbar_buttons_at(
    root: &Path,
) -> Vec<keytao_theme::mobile_layout::MobileToolbarButton> {
    let path = mobile_key_sound_config_path(root);
    let config = read_json_object(&path);
    let mut buttons: Vec<keytao_theme::mobile_layout::MobileToolbarButton> = config
        .get("toolbarButtons")
        .and_then(|value| serde_json::from_value(value.clone()).ok())
        .unwrap_or_default();
    keytao_theme::mobile_layout::sanitize_toolbar_buttons(&mut buttons);
    buttons
}

pub fn save_mobile_toolbar_buttons_at(
    root: &Path,
    mut buttons: Vec<keytao_theme::mobile_layout::MobileToolbarButton>,
) -> Result<Vec<keytao_theme::mobile_layout::MobileToolbarButton>, String> {
    keytao_theme::mobile_layout::sanitize_toolbar_buttons(&mut buttons);
    let path = mobile_key_sound_config_path(root);
    let mut config = read_json_object(&path);
    if buttons.is_empty() {
        config.remove("toolbarButtons");
    } else {
        let value = serde_json::to_value(&buttons)
            .map_err(|e| format!("序列化候选工具栏配置失败: {e}"))?;
        config.insert("toolbarButtons".into(), value);
    }
    let content = serde_json::to_string_pretty(&serde_json::Value::Object(config))
        .map_err(|e| format!("序列化移动端配置失败: {e}"))?;
    write_file_atomic(&path, format!("{content}\n").as_bytes())
        .map_err(|e| format!("写入候选工具栏配置失败: {e}"))?;
    write_mobile_reload_stamp(root);
    Ok(buttons)
}

pub async fn get_mobile_toolbar_buttons(host: impl ImeHost) -> Result<String, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    let buttons = read_mobile_toolbar_buttons_at(&root);
    serde_json::to_string(&buttons)
        .map_err(|e| CoreError::Other(format!("序列化候选工具栏配置失败: {e}")))
}

pub async fn set_mobile_toolbar_buttons(
    host: impl ImeHost,
    buttons_json: String,
) -> Result<String, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    let trimmed = buttons_json.trim();
    let buttons: Vec<keytao_theme::mobile_layout::MobileToolbarButton> = if trimmed.is_empty() {
        Vec::new()
    } else {
        serde_json::from_str(trimmed)
            .map_err(|e| CoreError::Other(format!("解析候选工具栏配置失败: {e}")))?
    };
    let saved = save_mobile_toolbar_buttons_at(&root, buttons).map_err(CoreError::Other)?;
    serde_json::to_string(&saved)
        .map_err(|e| CoreError::Other(format!("序列化候选工具栏配置失败: {e}")))
}

pub async fn clear_custom_key_sound(
    host: impl ImeHost,
    slot: String,
) -> Result<MobileKeySoundSettings, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    clear_custom_key_sound_at(&root, &slot).map_err(CoreError::Other)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    fn assert_manual_theme_backup(dir: &Path, original: &str) {
        let backups: Vec<_> = std::fs::read_dir(dir)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .filter(|path| path.file_name().unwrap() != "theme.yaml")
            .collect();
        assert_eq!(backups.len(), 1);
        let name = backups[0].file_name().unwrap().to_str().unwrap();
        assert!(
            name.strip_prefix("theme.yaml.manual-")
                .and_then(|suffix| suffix.strip_suffix(".bak"))
                .and_then(|timestamp| timestamp.parse::<u64>().ok())
                .is_some()
        );
        assert_eq!(std::fs::read_to_string(&backups[0]).unwrap(), original);
    }

    #[test]
    fn malformed_theme_read_falls_back_to_defaults_without_rewriting() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("theme.yaml");
        let defaults = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
        for yaml in ["ui: [", "- not-a-mapping"] {
            std::fs::write(&path, yaml).unwrap();
            let settings = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
            assert_eq!(settings.font_size, defaults.font_size);
            assert_eq!(settings.accent_color, defaults.accent_color);
            assert_eq!(settings.hide_candidate_panel, defaults.hide_candidate_panel);
            assert_eq!(std::fs::read_to_string(&path).unwrap(), yaml);
        }
    }

    #[test]
    fn startup_recovers_only_bundled_images_for_existing_custom_themes() {
        use keytao_theme::theme_store;
        for name in ["ridge", "sky", "leaves", "personal"] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("theme.yaml");
            let bundled = name != "personal";
            let base = if bundled { name } else { "ridge" };
            let source = theme_store::export_theme(&path, &format!("keytao.{base}")).unwrap();
            let mut recipe: serde_json::Value = serde_json::from_str(&source.json).unwrap();
            recipe["meta"]["id"] = format!("preview.{name}").into();
            if !bundled {
                let id = format!("custom-{}", "a".repeat(64));
                recipe["light"]["pc"]["panel"]["backgroundImage"] = id.clone().into();
                recipe["light"]["mobile"]["keyboard"]["backgroundImage"] = id.clone().into();
                recipe["dark"]["pc"]["panel"]["backgroundImage"] = id.clone().into();
                recipe["dark"]["mobile"]["keyboard"]["backgroundImage"] = id.into();
            }
            let id = recipe["light"]["pc"]["panel"]["backgroundImage"]
                .as_str()
                .unwrap()
                .to_owned();
            let imported = theme_store::import_theme(&path, &recipe.to_string(), false).unwrap();
            theme_store::apply_theme(&path, &imported.id).unwrap();
            let images = dir.path().join("theme-backgrounds");
            assert!(!images.exists());
            ime_ui_settings_from_paths(path, None, String::new()).unwrap();
            assert_eq!(images.is_dir(), bundled, "{name}");
            assert_eq!(
                images.join(format!("{id}.jpg")).is_file(),
                bundled,
                "{name}"
            );
        }
    }

    #[test]
    fn invalid_mapping_sections_read_preserves_valid_settings_without_rewriting() {
        for invalid in ["[]", "false"] {
            for section in ["ui", "panel"] {
                let dir = tempfile::tempdir().unwrap();
                let path = dir.path().join("theme.yaml");
                let original = if section == "ui" {
                    format!("ui: {invalid}\nfont:\n  size: 23\ncandidate:\n  labelSuffix: ')'\n")
                } else {
                    format!(
                        "ui:\n  colorScheme: dark\n  embeddedComposition: true\n  hideCandidatePanel: true\n  showTrayModeIndicator: false\npanel: {invalid}\nfont:\n  size: 23\ncandidate:\n  labelSuffix: ')'\n"
                    )
                };
                std::fs::write(&path, &original).unwrap();
                let settings =
                    ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
                assert_eq!(settings.font_size, 23.0);
                if section == "panel" {
                    assert_eq!(settings.color_scheme, keytao_theme::UiColorScheme::Dark);
                    assert!(settings.embedded_composition);
                    assert!(settings.hide_candidate_panel);
                    assert!(!settings.show_tray_mode_indicator);
                }
                assert_eq!(std::fs::read_to_string(&path).unwrap(), original);
                assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
            }
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn desktop_ui_saves_leave_reload_stamp_unchanged() {
        let dir = tempfile::tempdir().unwrap();
        TEST_IME_DATA_ROOT.with(|root| *root.borrow_mut() = Some(dir.path().to_path_buf()));
        let theme_path = ime_theme_path().unwrap();
        let stamp = reload_stamp_path().unwrap();
        assert!(theme_path.starts_with(dir.path()));
        assert!(stamp.starts_with(dir.path()));
        let resolver = keytao_theme::ThemeResolver::new(None, Some(theme_path));
        let _ = resolver.current();
        let mut stamped = Vec::new();
        for save_case in ["theme", "embedded", "hide", "tray"] {
            std::fs::write(&stamp, "unchanged reload stamp").unwrap();
            let signature = file_signature(&stamp);
            let settings = match save_case {
                "theme" => set_ime_ui_settings(
                    keytao_theme::UiColorScheme::Dark,
                    keytao_theme::PanelOrientation::Vertical,
                    Some("#123456".into()),
                    27.0,
                    Some(9.0),
                    "#112233".into(),
                    None,
                ),
                "embedded" => set_ime_embedded_composition(true),
                "hide" => set_ime_hide_candidate_panel(true),
                "tray" => set_ime_show_tray_mode_indicator(false),
                _ => panic!("unknown desktop UI save case"),
            }
            .unwrap();
            if file_signature(&stamp) != signature {
                stamped.push(save_case);
            }
            assert_eq!(
                settings.reload_stamp_signature,
                Some(file_signature(&stamp))
            );
            let theme = resolver.current();
            match save_case {
                "theme" => {
                    assert_eq!(theme.ui.color_scheme, keytao_theme::UiColorScheme::Dark);
                    assert_eq!(
                        theme.panel.orientation,
                        keytao_theme::PanelOrientation::Vertical
                    );
                    assert_eq!(theme.font.size, 27.0);
                    assert_eq!(theme.panel.corner_radius, 9.0);
                    assert_eq!(color_to_hex(theme.panel.background), "#112233");
                    assert_eq!(
                        theme.ui.accent_color.map(color_to_hex).as_deref(),
                        Some("#123456")
                    );
                }
                "embedded" => assert!(theme.ui.effective_embedded_composition()),
                "hide" => {
                    assert!(theme.ui.hide_candidate_panel);
                    assert!(theme.ui.effective_embedded_composition());
                }
                "tray" => assert!(!theme.ui.show_tray_mode_indicator),
                _ => unreachable!(),
            }
        }
        TEST_IME_DATA_ROOT.with(|root| *root.borrow_mut() = None);
        assert!(
            stamped.is_empty(),
            "desktop UI saves rewrote reload stamp: {stamped:?}"
        );
    }

    #[test]
    fn select_schema_updates_current_schema_without_an_ime() {
        struct Host(PathBuf);
        impl ImeHost for Host {
            fn user_root(&self) -> Result<PathBuf, String> {
                Ok(self.0.clone())
            }
            fn write_reload_stamp(&self, _: &Path) -> Result<Option<PathBuf>, String> {
                unreachable!()
            }
            #[cfg(target_os = "windows")]
            fn publish_english_settings(&self, _: bool) -> Result<(), String> {
                unreachable!()
            }
            #[cfg(target_os = "windows")]
            fn publish_schema_switches(&self) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "android")]
            fn deploy_ime_data(&self) -> Result<serde_json::Value, String> {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn suspend_for_deploy(&self, _: String, _: String) -> keytao_core::ImeRuntime {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn resume_after_deploy(&self) -> Result<(), String> {
                unreachable!()
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::create_dir(root.join("build")).unwrap();
        std::fs::write(
            root.join("build/default.yaml"),
            "schema_list:\n  - schema: first\n  - schema: second\n",
        )
        .unwrap();
        for id in ["first", "second"] {
            std::fs::write(
                root.join(format!("build/{id}.schema.yaml")),
                format!("schema:\n  schema_id: {id}\n  name: {id}\n"),
            )
            .unwrap();
        }
        std::fs::write(
            root.join("user.yaml"),
            "var:\n  previously_selected_schema: first\n",
        )
        .unwrap();
        keytao_core::write_current_schema(root, "first").unwrap();
        assert_eq!(
            get_schemas(Host(root.into())).unwrap().current.as_deref(),
            Some("first")
        );

        select_schema(Host(root.into()), "second").unwrap();

        assert_eq!(
            get_schemas(Host(root.into())).unwrap().current.as_deref(),
            Some("second")
        );
    }

    #[test]
    fn clipboard_preferences_default_and_round_trip_without_overwriting_explicit_values() {
        let mut config = serde_json::json!({"unrelated": {"keep": true}})
            .as_object()
            .unwrap()
            .clone();
        assert_eq!(
            clipboard_preferences(&config),
            ClipboardPreferences {
                history_enabled: true,
                history_limit: 50,
                suggestion_enabled: true,
                suggestion_timeout_sec: 30,
                return_after_paste: true,
                hide_sensitive: true,
            }
        );
        for enabled in [false, true] {
            let preferences = ClipboardPreferences {
                history_enabled: enabled,
                history_limit: 75,
                suggestion_enabled: enabled,
                suggestion_timeout_sec: 45,
                return_after_paste: enabled,
                hide_sensitive: enabled,
            };
            write_clipboard_preferences(&mut config, preferences);
            let restored = serde_json::from_slice(&serde_json::to_vec(&config).unwrap()).unwrap();
            let actual = clipboard_preferences(&restored);
            assert_eq!(
                actual,
                ClipboardPreferences {
                    history_enabled: enabled,
                    history_limit: 75,
                    suggestion_enabled: enabled,
                    suggestion_timeout_sec: 45,
                    return_after_paste: enabled,
                    hide_sensitive: enabled,
                }
            );
            assert_eq!(restored["unrelated"]["keep"], true);
        }
    }

    #[test]
    fn clipboard_preferences_invalid_types_default_and_numbers_clamp() {
        for value in [
            serde_json::Value::Null,
            serde_json::json!("false"),
            serde_json::json!([]),
            serde_json::json!({}),
            serde_json::json!(1.5),
        ] {
            let config = serde_json::json!({
                "clipboardHistoryEnabled": value, "clipboardHistoryLimit": value,
                "clipboardSuggestionEnabled": value, "clipboardSuggestionTimeoutSec": value,
                "clipboardReturnAfterPaste": value, "clipboardHideSensitive": value,
            });
            assert_eq!(
                clipboard_preferences(config.as_object().unwrap()),
                clipboard_preferences(&serde_json::Map::new())
            );
        }
        for (value, limit, timeout) in [(-1000.0, 10, 5), (1000.0, 200, 120), (60.0, 60, 60)] {
            let mut config = serde_json::json!({
                "clipboardHistoryLimit": value, "clipboardSuggestionTimeoutSec": value,
            })
            .as_object()
            .unwrap()
            .clone();
            let mut preferences = clipboard_preferences(&config);
            assert_eq!(preferences.history_limit, limit);
            assert_eq!(preferences.suggestion_timeout_sec, timeout);
            preferences.history_limit = if value < 0.0 { 0 } else { u16::MAX };
            preferences.suggestion_timeout_sec = preferences.history_limit;
            write_clipboard_preferences(&mut config, preferences);
            assert_eq!(
                config["clipboardHistoryLimit"],
                if value < 0.0 { 10 } else { 200 }
            );
            assert_eq!(
                config["clipboardSuggestionTimeoutSec"],
                if value < 0.0 { 5 } else { 120 }
            );
        }
    }

    #[test]
    fn mobile_keyboard_preferences_round_trip_and_preserve_empty_phrases() {
        let keyboard = keytao_theme::resolve_keyboard_from_paths(None, None).unwrap();
        let mut config = serde_json::json!({"unrelated": {"keep": true}})
            .as_object()
            .unwrap()
            .clone();
        assert_eq!(
            mobile_keyboard_preferences(&config, &keyboard),
            (
                false,
                vec!["谢谢", "好的", "收到", "稍等", "我在路上"]
                    .into_iter()
                    .map(String::from)
                    .collect()
            )
        );
        config.insert("phrases".into(), serde_json::json!([42]));
        config.insert("symbolAutoReturn".into(), serde_json::json!("invalid"));
        assert_eq!(
            mobile_keyboard_preferences(&config, &keyboard),
            (keyboard.symbol_auto_return, keyboard.phrases.clone())
        );
        for (enabled, phrases) in [(true, vec!["Custom phrase".into()]), (false, vec![])] {
            write_mobile_keyboard_preferences(&mut config, enabled, phrases.clone());
            let serialized = serde_json::to_vec(&config).unwrap();
            let restored = serde_json::from_slice(&serialized).unwrap();
            assert_eq!(
                mobile_keyboard_preferences(&restored, &keyboard),
                (enabled, phrases)
            );
            assert_eq!(restored["unrelated"]["keep"], true);
        }
    }

    #[test]
    fn mobile_embedded_composition_defaults_off_ignores_theme_yaml_and_preserves_unknown() {
        let dir = tempfile::tempdir().unwrap();
        // Theme trap: desktop or upgraded theme.yaml carries embeddedComposition: true.
        std::fs::write(
            dir.path().join("theme.yaml"),
            "version: 2\nui:\n  embeddedComposition: true\n",
        )
        .unwrap();
        let phone_path = dir.path().join("android_ime.json");
        assert!(!read_mobile_embedded_composition(&phone_path));

        // Missing key and unreadable values all default to false.
        for raw in [
            "{}",
            "{not valid json",
            r#"{"embeddedComposition": null}"#,
            r#"{"embeddedComposition": "true"}"#,
            r#"{"embeddedComposition": 1}"#,
            r#"{"embeddedComposition": []}"#,
            r#"{"embeddedComposition": {}}"#,
        ] {
            std::fs::write(&phone_path, raw).unwrap();
            assert!(!read_mobile_embedded_composition(&phone_path), "{raw}");
        }

        // Round-trip preserves unknown fields and never alters theme.yaml.
        std::fs::write(&phone_path, r#"{"unknownKeep": {"a": 1}}"#).unwrap();
        let mut config = read_json_object(&phone_path);
        assert!(!mobile_embedded_composition(&config));
        for enabled in [true, false] {
            write_mobile_embedded_composition(&mut config, enabled);
            let serialized = serde_json::to_vec(&config).unwrap();
            std::fs::write(&phone_path, &serialized).unwrap();
            assert_eq!(read_mobile_embedded_composition(&phone_path), enabled);
            let restored = read_json_object(&phone_path);
            assert_eq!(restored["unknownKeep"]["a"], 1);
        }
        assert_eq!(
            std::fs::read_to_string(dir.path().join("theme.yaml")).unwrap(),
            "version: 2\nui:\n  embeddedComposition: true\n"
        );
    }

    #[test]
    fn mobile_interface_settings_save_leaves_reload_stamp_unchanged() {
        let dir = tempfile::tempdir().unwrap();
        let stamp = dir.path().join("keytao-ime.reload");
        std::fs::write(&stamp, "unchanged").unwrap();
        let initial_sig = file_signature(&stamp);

        for filename in ["android_ime.json", "ios_ime.json"] {
            let path = dir.path().join(filename);
            std::fs::write(&path, r#"{"unknownKeep": 42}"#).unwrap();
            for enabled in [true, false] {
                save_mobile_ime_input_settings_file(
                    &path,
                    true,
                    50,
                    "system",
                    true,
                    300,
                    100,
                    "standard",
                    "schema",
                    "immediate",
                    240,
                    50,
                    28.0,
                    false,
                    50,
                    true,
                    false,
                    true,
                    false,
                    1.0,
                    true,
                    enabled,
                    false,
                    vec![],
                    true,
                    50,
                    true,
                    30,
                    true,
                    true,
                    false,
                    85,
                    false,
                    70,
                )
                .unwrap();
                assert_eq!(read_mobile_embedded_composition(&path), enabled);
                assert_eq!(read_json_object(&path)["unknownKeep"], 42);
                assert_eq!(file_signature(&stamp), initial_sig);
                assert_eq!(std::fs::read_to_string(&stamp).unwrap(), "unchanged");
            }
        }
    }

    #[test]
    fn candidate_page_size_defaults_and_preserves_other_settings() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join(keytao_core::english_mode::SETTINGS_FILE);
        assert_eq!(read_candidate_page_size(dir.path()), None);
        for value in ["null", "0", "11", "-1", "6.5", "\"6\"", "\"unknown\""] {
            std::fs::write(&path, format!("{{\"candidatePageSize\":{value}}}")).unwrap();
            assert_eq!(read_candidate_page_size(dir.path()), None, "{value}");
        }
        std::fs::write(&path, r#"{"englishMode":"schema","extra":{"keep":true}}"#).unwrap();
        for size in [Some(1), Some(10), None] {
            assert_eq!(set_candidate_page_size(dir.path(), size).unwrap(), size);
            assert_eq!(read_candidate_page_size(dir.path()), size);
            let saved: serde_json::Value =
                serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
            assert_eq!(saved["englishMode"], "schema");
            assert_eq!(saved["extra"]["keep"], true);
            assert_eq!(saved.get("candidatePageSize").is_some(), size.is_some());
        }
        for invalid in ["[", "[]"] {
            std::fs::write(&path, invalid).unwrap();
            assert!(set_candidate_page_size(dir.path(), Some(6)).is_err());
            assert_eq!(std::fs::read_to_string(&path).unwrap(), invalid);
        }
        assert!(set_candidate_page_size(dir.path(), Some(0)).is_err());
        assert!(set_candidate_page_size(dir.path(), Some(11)).is_err());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn cloud_prediction_settings_preserve_unrelated_data_and_signal_reload() {
        struct Host(PathBuf);

        impl ImeHost for Host {
            fn user_root(&self) -> Result<PathBuf, String> {
                Ok(self.0.clone())
            }

            fn write_reload_stamp(&self, root: &Path) -> Result<Option<PathBuf>, String> {
                keytao_core::ReloadStamp::write(root).map(Some)
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let host = || Host(root.to_path_buf());
        assert_eq!(
            get_cloud_prediction_settings(host()).unwrap(),
            PredictionSettings::default()
        );
        assert!(PredictionSettings::default().composing);
        assert_eq!(get_cloud_prediction_settings(host()).unwrap().delay_ms, 650);
        let path = root.join(SETTINGS_FILE);
        std::fs::write(&path, br#"{"candidatePageSize":8,"cloudPrediction":[]}"#).unwrap();
        assert!(!get_cloud_prediction_settings(host()).unwrap().enabled);
        std::fs::write(
            &path,
            br#"{"candidatePageSize":8,"cloudPrediction":{"enabled":true,"digitSelect":false}}"#,
        )
        .unwrap();
        let legacy = get_cloud_prediction_settings(host()).unwrap();
        assert!(legacy.enabled && legacy.composing);
        assert!(!legacy.digit_select);

        let clamped = set_cloud_prediction_settings(
            host(),
            PredictionSettings {
                enabled: true,
                delay_ms: 0,
                ..PredictionSettings::default()
            },
        )
        .unwrap();
        assert_eq!(clamped.delay_ms, 200);

        let settings = PredictionSettings {
            enabled: true,
            composing: false,
            trigger: keytao_core::PredictionTrigger::Space,
            delay_ms: 300,
            digit_select: true,
            context_chars: 30,
        };
        assert_eq!(
            set_cloud_prediction_settings(host(), settings.clone()).unwrap(),
            settings
        );
        assert_eq!(get_cloud_prediction_settings(host()).unwrap(), settings);
        assert_eq!(read_candidate_page_size(root), Some(8));
        assert!(keytao_core::ReloadStamp::path(root).is_file());
    }

    #[test]
    fn published_switches_include_only_the_request_and_its_generation() {
        let dir = tempfile::tempdir().unwrap();
        let (name, bytes) = schema_switch_settings_file(dir.path()).unwrap();
        assert_eq!(name, PathBuf::from(keytao_core::SCHEMA_SWITCH_REQUEST_FILE));
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&bytes).unwrap(),
            serde_json::json!({"generation": 0, "options": {}})
        );
        let user = "installation_id: private\nvar:\n  previously_selected_schema: private_schema\n  option:\n    mars: true\n    punctuation_ascii: false\n    punctuation_cjk: true\n    private_text: secret\n    42: true\n";
        std::fs::write(dir.path().join("user.yaml"), user).unwrap();
        let request = br#"{"generation":42,"options":{"mars":false,"punctuation_ascii":true,"punctuation_cjk":false}}"#;
        std::fs::write(
            dir.path().join(keytao_core::SCHEMA_SWITCH_REQUEST_FILE),
            request,
        )
        .unwrap();
        let (_, bytes) = schema_switch_settings_file(dir.path()).unwrap();
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&bytes).unwrap(),
            serde_json::from_slice::<serde_json::Value>(request).unwrap()
        );
        assert_eq!(
            std::fs::read_to_string(dir.path().join("user.yaml")).unwrap(),
            user
        );
        std::fs::write(dir.path().join("user.yaml"), "var: [").unwrap();
        assert!(schema_switch_settings_file(dir.path()).is_ok());
        std::fs::write(
            dir.path().join(keytao_core::SCHEMA_SWITCH_REQUEST_FILE),
            "{",
        )
        .unwrap();
        assert!(schema_switch_settings_file(dir.path()).is_err());
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn embedded_composition_preserves_unrelated_settings_and_replaces_legacy_key() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("theme.yaml");
        std::fs::write(&path, "version: 7\nui:\n  embedded_composition: false\n  accentColor: '#123456'\ncandidate:\n  labelSuffix: ')'\n").unwrap();
        write_ime_embedded_composition_to_path(path.clone(), true).unwrap();
        let content = std::fs::read_to_string(&path).unwrap();
        let root: serde_yaml::Value = serde_yaml::from_str(&content).unwrap();
        assert_eq!(root["version"].as_u64(), Some(7));
        assert_eq!(root["ui"]["embeddedComposition"].as_bool(), Some(true));
        assert!(
            root["ui"]
                .as_mapping()
                .unwrap()
                .get("embedded_composition")
                .is_none()
        );
        assert_eq!(root["ui"]["accentColor"].as_str(), Some("#123456"));
        assert_eq!(root["candidate"]["labelSuffix"].as_str(), Some(")"));
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn embedded_composition_preserves_unknown_nonfinite_yaml_values_without_backup() {
        for nonfinite in [".inf", ".nan"] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("theme.yaml");
            let original = format!("ui:\n  embeddedComposition: false\nfuture: {nonfinite}\n");
            let original_root: serde_yaml::Value = serde_yaml::from_str(&original).unwrap();
            std::fs::write(&path, &original).unwrap();
            write_ime_embedded_composition_to_path(path.clone(), true).unwrap();
            let written: serde_yaml::Value =
                serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
            assert_eq!(written["future"], original_root["future"]);
            assert_eq!(written["ui"]["embeddedComposition"].as_bool(), Some(true));
            assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn embedded_composition_recovers_invalid_yaml_with_backup() {
        for original in [
            "ui: [",
            "ui:\n  embeddedComposition: [true",
            "- not-a-mapping",
        ] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("theme.yaml");
            std::fs::write(&path, original).unwrap();
            write_ime_embedded_composition_to_path(path.clone(), true).unwrap();
            let root: serde_yaml::Value =
                serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
            assert_eq!(root["ui"]["embeddedComposition"].as_bool(), Some(true));
            assert_manual_theme_backup(dir.path(), original);
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn embedded_composition_replaces_only_invalid_ui_section_with_backup() {
        for invalid_ui in ["[]", "false"] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("theme.yaml");
            let original = format!(
                "version: 7\nui: {invalid_ui}\nfont:\n  size: 23\ncandidate:\n  labelSuffix: ')'\ncustomSetting: keep\n"
            );
            std::fs::write(&path, &original).unwrap();
            write_ime_embedded_composition_to_path(path.clone(), true).unwrap();
            let root: serde_yaml::Value =
                serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
            assert_eq!(root["version"].as_u64(), Some(7));
            assert_eq!(root["ui"]["embeddedComposition"].as_bool(), Some(true));
            assert_eq!(root["font"]["size"].as_u64(), Some(23));
            assert_eq!(root["candidate"]["labelSuffix"].as_str(), Some(")"));
            assert_eq!(root["customSetting"].as_str(), Some("keep"));
            assert_manual_theme_backup(dir.path(), &original);
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn embedded_composition_creates_missing_parent_and_theme() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("nested/theme.yaml");
        write_ime_embedded_composition_to_path(path.clone(), false).unwrap();
        let root: serde_yaml::Value =
            serde_yaml::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        assert_eq!(
            root["version"].as_u64(),
            Some(keytao_theme::THEME_SCHEMA_VERSION.into())
        );
        assert_eq!(root["ui"]["embeddedComposition"].as_bool(), Some(false));
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn hide_candidate_panel_round_trip_preserves_embedded_and_unrelated_settings() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("theme.yaml");
        std::fs::write(&path, "version: 7\nui:\n  embeddedComposition: false\n  hide_candidate_panel: false\n  accentColor: '#123456'\ncandidate:\n  labelSuffix: ')'\n").unwrap();

        for hide in [true, false] {
            write_ime_hide_candidate_panel_to_path(path.clone(), hide).unwrap();
            keytao_theme::write_ime_ui_settings_to_path(
                &path,
                keytao_theme::UiColorScheme::Dark,
                keytao_theme::PanelOrientation::Horizontal,
                Some("#123456".into()),
                24.0,
                None,
                String::new(),
            )
            .unwrap();
            let root: serde_yaml::Value =
                serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
            assert_eq!(root["version"].as_u64(), Some(2));
            assert_eq!(root["ui"]["hideCandidatePanel"].as_bool(), Some(hide));
            assert!(root["ui"].get("hide_candidate_panel").is_none());
            assert_eq!(root["ui"]["embeddedComposition"].as_bool(), Some(false));
            assert!(root["ui"].get("accentColor").is_none());
            let source = keytao_theme::theme_store::read_current_theme_source(&path)
                .unwrap()
                .unwrap();
            assert_eq!(
                source.value()["common"]["accentColor"].as_str(),
                Some("#123456FF")
            );
            assert_eq!(root["candidate"]["labelSuffix"].as_str(), Some(")"));
            let settings = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
            assert_eq!(settings.hide_candidate_panel, hide);
            assert!(!settings.embedded_composition);
            assert_eq!(settings.effective_embedded_composition, hide);
        }
        let entries: Vec<_> = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .filter(|name| name != ".theme-store.lock")
            .collect();
        assert_eq!(entries.len(), 2, "unexpected entries: {entries:?}");
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn hide_candidate_panel_recovers_invalid_yaml_with_backup() {
        for original in ["ui: [", "ui:\n  hideCandidatePanel: [true"] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("theme.yaml");
            std::fs::write(&path, original).unwrap();
            write_ime_hide_candidate_panel_to_path(path.clone(), true).unwrap();
            let root: serde_yaml::Value =
                serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
            assert_eq!(root["ui"]["hideCandidatePanel"].as_bool(), Some(true));
            assert_manual_theme_backup(dir.path(), original);
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn hide_candidate_panel_preserves_ui_and_unrelated_valid_sections_with_backup() {
        for invalid_panel in ["[]", "false"] {
            let dir = tempfile::tempdir().unwrap();
            let path = dir.path().join("theme.yaml");
            let original = format!(
                "version: 7\nui:\n  embeddedComposition: false\n  showTrayModeIndicator: false\npanel: {invalid_panel}\nfont:\n  size: 23\ncandidate:\n  labelSuffix: ')'\ncustomSetting: keep\n"
            );
            std::fs::write(&path, &original).unwrap();
            write_ime_hide_candidate_panel_to_path(path.clone(), true).unwrap();
            let root: serde_yaml::Value =
                serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
            assert_eq!(root["version"].as_u64(), Some(7));
            assert_eq!(root["ui"]["hideCandidatePanel"].as_bool(), Some(true));
            assert_eq!(root["ui"]["embeddedComposition"].as_bool(), Some(false));
            assert_eq!(root["ui"]["showTrayModeIndicator"].as_bool(), Some(false));
            assert!(root.get("panel").is_none());
            assert_eq!(root["font"]["size"].as_u64(), Some(23));
            assert_eq!(root["candidate"]["labelSuffix"].as_str(), Some(")"));
            assert_eq!(root["customSetting"].as_str(), Some("keep"));
            assert_manual_theme_backup(dir.path(), &original);
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn hide_candidate_panel_defaults_off_and_creates_missing_parent_and_theme() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("nested/theme.yaml");
        let settings = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
        assert!(!settings.hide_candidate_panel);
        assert!(settings.embedded_composition);
        assert!(settings.effective_embedded_composition);

        write_ime_hide_candidate_panel_to_path(path.clone(), true).unwrap();
        let root: serde_yaml::Value =
            serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(
            root["version"].as_u64(),
            Some(keytao_theme::THEME_SCHEMA_VERSION.into())
        );
        assert_eq!(root["ui"]["hideCandidatePanel"].as_bool(), Some(true));
        let settings = ime_ui_settings_from_paths(path, None, String::new()).unwrap();
        assert!(settings.hide_candidate_panel);
        assert!(settings.embedded_composition);
        assert!(settings.effective_embedded_composition);
    }

    #[test]
    fn appearance_edits_preserve_unset_and_explicit_accents() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("theme.yaml");
        for accent in [None, Some("#123456".to_string())] {
            keytao_theme::write_theme_ui_to_path(
                &path,
                keytao_theme::UiColorScheme::Auto,
                accent.clone(),
            )
            .unwrap();
            keytao_theme::write_ime_ui_settings_to_path(
                &path,
                keytao_theme::UiColorScheme::Auto,
                keytao_theme::PanelOrientation::Horizontal,
                None,
                20.0,
                Some(24.0),
                "#654321".into(),
            )
            .unwrap();
            let settings = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
            assert_eq!(settings.accent_color_override, accent);
            assert_eq!(settings.corner_radius, Some(24.0));
            assert_eq!(settings.background_color, "#654321");
            let written: serde_yaml::Value =
                serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
            assert!(written["ui"].get("accentColor").is_none());
            let record = keytao_theme::theme_store::get_theme_adjustments(&path).unwrap();
            assert_eq!(record.accent_color, accent);
            assert_eq!(record.corner_radius, Some(24.0));
            assert_eq!(record.background_color.as_deref(), Some("#654321"));
        }
    }

    /// Only a picked accent travels with a profile, whatever its color.
    #[test]
    fn a_picked_accent_is_an_override_and_the_one_of_the_default_look_is_not() {
        use keytao_theme::theme_store::{self, DEFAULT_ACCENT, DEFAULT_THEME_ID};

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("theme.yaml");
        let own = || {
            let settings = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
            settings.accent_color_override
        };
        let pick = |accent: Option<&str>, radius: Option<f32>| {
            keytao_theme::write_ime_ui_settings_to_path_with_changes(
                &path,
                keytao_theme::UiColorScheme::Light,
                keytao_theme::PanelOrientation::Horizontal,
                accent.map(str::to_owned),
                17.0,
                radius,
                String::new(),
                Some(u8::from(radius.is_some())),
            )
            .unwrap();
        };
        assert_eq!(own(), None);
        for id in [
            "keytao.peach",
            "keytao.flow",
            "keytao.liquid-glass",
            "keytao.macos",
            "keytao.windows",
            "keytao.gnome",
            DEFAULT_THEME_ID,
        ] {
            theme_store::apply_theme(&path, id).unwrap();
            assert_eq!(own(), None, "{id}");
            if id != "keytao.peach" {
                pick(None, Some(4.0));
                assert_eq!(own(), None, "{id} after radius");
            }
            for accent in ["#D87A32", DEFAULT_ACCENT] {
                pick(Some(accent), None);
                assert_eq!(own().as_deref(), Some(accent), "{id}");
            }
        }
        // The full theme editor bakes its edit into a copy with no quick adjustment record.
        theme_store::apply_theme(&path, DEFAULT_THEME_ID).unwrap();
        let platform = keytao_theme::editor::EditorPlatform::Macos;
        theme_store::update_theme_editor(
            &path,
            platform,
            "light",
            "common.accentColor",
            Some(serde_json::json!("#D87A32")),
        )
        .unwrap();
        assert_eq!(own(), None);
    }

    #[test]
    fn system_palette_accent_is_displayed_without_an_override() {
        use keytao_theme::{material_you::SYSTEM_THEME_ID, theme_store};

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("theme.yaml");
        std::fs::write(&path, "ui:\n  colorScheme: light\n").unwrap();
        let palette = r##"{
            "accent1_0": "#FFFFFF", "accent1_100": "#D9E2FF", "accent1_200": "#B0C6FF",
            "accent1_300": "#94AAE4", "accent1_600": "#475D92", "accent1_700": "#2F4578",
            "accent1_800": "#152E60", "accent2_100": "#DCE2F9", "accent2_700": "#404659",
            "neutral1_10": "#FEFBFF", "neutral1_50": "#F1F0F7", "neutral1_100": "#E2E2E9",
            "neutral1_700": "#45464C", "neutral1_800": "#2F3036", "neutral1_900": "#1A1B20",
            "neutral2_200": "#C5C6D0", "neutral2_700": "#44464F"
        }"##;
        assert!(theme_store::set_system_palette(&path, Some(palette)).unwrap());
        theme_store::apply_theme(&path, SYSTEM_THEME_ID).unwrap();

        let settings = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
        assert_eq!(settings.accent_color, "#475D92");
        assert_eq!(settings.accent_color_override, None);

        let copy_id = theme_store::duplicate_theme(&path, SYSTEM_THEME_ID).unwrap();
        theme_store::apply_theme(&path, &copy_id).unwrap();
        let settings = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
        // Untouched copy of Material You still matches its origin accent -> no override yet.
        assert_eq!(settings.accent_color, "#475D92");
        assert_eq!(settings.accent_color_override, None);

        // Once the user picks a different accent on the copy, it counts as an override.
        keytao_theme::write_ime_ui_settings_to_path_with_changes(
            &path,
            keytao_theme::UiColorScheme::Light,
            settings.orientation,
            Some("#D87A32".into()),
            settings.font_size,
            settings.corner_radius,
            settings.background_color,
            Some(0),
        )
        .unwrap();
        let settings = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
        assert_eq!(settings.accent_color_override.as_deref(), Some("#D87A32"));
    }

    #[test]
    fn a_phone_setting_never_freezes_the_height_of_the_keyboard() {
        let mut config = serde_json::Map::new();
        config.insert("keyboardHeightDp".into(), 238.into());
        assert_eq!(stored_keyboard_height(&config), None);
        // Saved unchanged, the size of the keyboard is not stored; a set one is.
        store_size(&mut config, "keyboardHeightDp", 300, 300.0);
        assert!(!config.contains_key("keyboardHeightDp"));
        store_size(&mut config, "keyboardHeightDp", 260, 300.0);
        assert_eq!(stored_keyboard_height(&config), Some(260));

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("android_ime.json");
        let write = |height: u64| {
            std::fs::write(&path, format!(r#"{{"keyboardHeightDp":{height},"x":1}}"#)).unwrap()
        };
        write(260);
        forget_stored_keyboard_height(&path, Some(300.0)).unwrap();
        assert_eq!(stored_keyboard_height(&read_json_object(&path)), Some(260));
        forget_stored_keyboard_height(&path, None).unwrap();
        let left = read_json_object(&path);
        assert!(!left.contains_key("keyboardHeightDp") && left["x"] == 1);
        write(300);
        forget_stored_keyboard_height(&path, Some(300.0)).unwrap();
        assert_eq!(stored_keyboard_height(&read_json_object(&path)), None);
    }

    #[test]
    fn saving_shown_settings_keeps_the_default_theme() {
        use keytao_theme::{theme_store, UiColorScheme};

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("theme.yaml");
        std::fs::write(&path, "ui:\n  colorScheme: light\n").unwrap();
        theme_store::apply_theme(&path, theme_store::DEFAULT_THEME_ID).unwrap();

        // The App writes back what it reads: with no change flag from the skin page, with no
        // flags at all after a scheme profile was fetched.
        for (scheme, changed) in [(UiColorScheme::Dark, Some(0)), (UiColorScheme::Auto, None)] {
            let shown = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
            keytao_theme::write_ime_ui_settings_to_path_with_changes(
                &path,
                scheme,
                shown.orientation,
                shown.accent_color_override,
                shown.font_size,
                shown.corner_radius,
                shown.background_color,
                changed,
            )
            .unwrap();
            let saved: serde_yaml::Value =
                serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
            assert_eq!(saved["themeId"], theme_store::DEFAULT_THEME_ID);
            assert_eq!(saved["ui"]["colorScheme"], serde_yaml::to_value(scheme).unwrap());
        }
    }

    #[test]
    fn test_write_ime_ui_settings_persists_candidate_font_size() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-ime-ui-settings-test-{}",
            std::process::id()
        ));
        let theme_path = dir.join("theme.yaml");
        std::fs::create_dir_all(&dir).expect("create theme dir");
        std::fs::write(&theme_path, "candidate:\n  labelSuffix: ')'\n")
            .expect("write existing theme");

        keytao_theme::write_ime_ui_settings_to_path(
            &theme_path,
            keytao_theme::UiColorScheme::Dark,
            keytao_theme::PanelOrientation::Horizontal,
            Some("#123456".into()),
            27.0,
            Some(24.0),
            "#654321".into(),
        )
        .expect("write IME UI settings");

        let theme = keytao_theme::ThemeResolver::new(None, Some(theme_path.clone())).current();
        assert_eq!(theme.font.size, 27.0);
        assert_eq!(
            theme.panel.orientation,
            keytao_theme::PanelOrientation::Horizontal
        );
        assert_eq!(theme.candidate.label_suffix, ")");

        let settings = ime_ui_settings_from_paths(theme_path, None, String::new())
            .expect("read IME UI settings");
        assert_eq!(settings.font_size, 27.0);
        assert_eq!(settings.accent_color, "#123456");
        assert_eq!(settings.accent_color_override.as_deref(), Some("#123456"));
        assert_eq!(settings.corner_radius, Some(24.0));
        assert_eq!(settings.background_color, "#654321");

        std::fs::remove_dir_all(dir).ok();
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    #[test]
    fn candidate_panel_max_width_round_trip_and_reset() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-ime-max-width-test-{}",
            std::process::id()
        ));
        let path = dir.join("theme.yaml");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            &path,
            "version: 2\nui:\n  embeddedComposition: false\n  candidate_panel_max_width: 480\ncandidate:\n  labelSuffix: ')'\n",
        )
        .unwrap();

        write_ime_candidate_panel_max_width_to_path(path.clone(), Some(680.4)).unwrap();
        let written: serde_yaml::Value =
            serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert_eq!(written["ui"]["candidatePanelMaxWidth"].as_f64(), Some(680.0));
        assert!(written["ui"].get("candidate_panel_max_width").is_none());
        let settings = ime_ui_settings_from_paths(path.clone(), None, String::new()).unwrap();
        assert_eq!(settings.candidate_panel_max_width, Some(680.0));
        assert!(!settings.embedded_composition);

        write_ime_candidate_panel_max_width_to_path(path.clone(), None).unwrap();
        let written: serde_yaml::Value =
            serde_yaml::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        assert!(written["ui"].get("candidatePanelMaxWidth").is_none());
        let settings = ime_ui_settings_from_paths(path, None, String::new()).unwrap();
        assert_eq!(settings.candidate_panel_max_width, None);

        std::fs::remove_dir_all(dir).ok();
    }

    #[test]
    fn mobile_key_sound_import_save_and_clear_round_trip() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();

        // Default settings when no config file exists yet: keypress sound defaults to OFF.
        let initial = read_mobile_key_sound_settings_from_root(root, String::new());
        assert!(!initial.enabled);
        assert_eq!(initial.volume, 100);
        assert_eq!(initial.profile, "system");
        assert!(initial.custom_standard.is_none());

        // Persisting explicit enable/disable must be remembered across reads.
        let turned_on = save_mobile_key_sound_settings_at(root, true, 75, "system").unwrap();
        assert!(turned_on.enabled);
        assert!(read_mobile_key_sound_settings_from_root(root, String::new()).enabled);
        let turned_off = save_mobile_key_sound_settings_at(root, false, 75, "system").unwrap();
        assert!(!turned_off.enabled);
        assert!(!read_mobile_key_sound_settings_from_root(root, String::new()).enabled);

        // Create a valid minimal WAV file (RIFF....WAVE).
        let wav_path = root.join("click.wav");
        let mut wav_bytes = b"RIFF\x24\x00\x00\x00WAVEfmt \x10\x00\x00\x00".to_vec();
        wav_bytes.extend_from_slice(&[0u8; 32]);
        std::fs::write(&wav_path, &wav_bytes).unwrap();

        let imported = import_custom_key_sound_at(root, "standard", &wav_path).unwrap();
        assert!(imported.enabled);
        assert_eq!(imported.profile, "custom");
        let standard_name = imported.custom_standard.clone().expect("standard slot populated");
        assert!(standard_name.starts_with("standard-"));
        assert!(standard_name.ends_with(".wav"));
        assert!(mobile_key_sounds_dir(root).join(&standard_name).is_file());
        assert!(root.join("keytao-ime.reload").is_file());

        // Update volume and toggle profile back to system while preserving custom files.
        let saved = save_mobile_key_sound_settings_at(root, true, 65, "system").unwrap();
        assert!(saved.enabled);
        assert_eq!(saved.volume, 65);
        assert_eq!(saved.profile, "system");
        assert_eq!(saved.custom_standard.as_deref(), Some(standard_name.as_str()));

        // Reject invalid magic header and oversized files.
        let bad_wav = root.join("fake.wav");
        std::fs::write(&bad_wav, b"NOT_A_WAV_FILE_123456").unwrap();
        assert!(import_custom_key_sound_at(root, "delete", &bad_wav).is_err());

        let big_wav = root.join("huge.wav");
        let mut big_bytes = b"RIFF\x24\x00\x00\x00WAVE".to_vec();
        big_bytes.resize(MAX_KEY_SOUND_BYTES + 1, 0);
        std::fs::write(&big_wav, &big_bytes).unwrap();
        assert!(import_custom_key_sound_at(root, "space", &big_wav).is_err());

        // Clear the slot removes the unreferenced file and resets profile to system.
        let cleared = clear_custom_key_sound_at(root, "standard").unwrap();
        assert!(cleared.custom_standard.is_none());
        assert_eq!(cleared.profile, "system");
        assert!(!mobile_key_sounds_dir(root).join(&standard_name).exists());

        // Built-in presets + system default materialize valid non-silent normalized WAVs.
        for profile in ["system"]
            .into_iter()
            .chain(BUILTIN_KEY_SOUND_PROFILES.into_iter())
        {
            let preset_saved = save_mobile_key_sound_settings_at(root, true, 85, profile).unwrap();
            assert_eq!(preset_saved.profile, profile);
            for slot in KEY_SOUND_SLOTS {
                let wav_file = mobile_key_sounds_dir(root).join(builtin_key_sound_filename(profile, slot));
                assert!(wav_file.is_file(), "missing {profile}/{slot}");
                let bytes = std::fs::read(&wav_file).unwrap();
                assert!(validate_key_sound_audio("wav", &bytes).is_ok(), "invalid wav {profile}/{slot}");
                assert!(bytes.len() > 6000, "too short wav {profile}/{slot}: {}", bytes.len());
                // Verify peak PCM amplitude is clearly audible (> 25000 / 32767)
                let peak = bytes[44..]
                    .chunks_exact(2)
                    .map(|c| i16::from_le_bytes([c[0], c[1]]).unsigned_abs())
                    .max()
                    .unwrap_or(0);
                assert!(peak > 25_000, "wav too quiet {profile}/{slot}: peak={peak}");
            }
        }

        // Unified audio library upload + independent per-key selection (mix built-in + custom + system).
        let lib_added = add_custom_key_sound_to_library_at(root, &wav_path, Some("自定义脆响.wav")).unwrap();
        assert_eq!(lib_added.library.len(), 1);
        assert_eq!(lib_added.library[0].name, "自定义脆响.wav");
        let lib_file = lib_added.library[0].filename.clone();
        // Uploading to library does not force-overwrite existing slots.
        assert!(lib_added.custom_standard.is_none());

        let assigned_return = set_mobile_key_sound_slot_at(root, "return", &lib_file).unwrap();
        assert_eq!(assigned_return.custom_return.as_deref(), Some(lib_file.as_str()));
        let assigned_space = set_mobile_key_sound_slot_at(root, "space", "builtin:typewriter:return").unwrap();
        assert_eq!(assigned_space.custom_space.as_deref(), Some("builtin:typewriter:return"));
        let assigned_delete = set_mobile_key_sound_slot_at(root, "delete", "system").unwrap();
        assert_eq!(assigned_delete.custom_delete.as_deref(), Some("system"));

        // Preview resolves slot override, library item, and built-in syntax accurately.
        let p_return = resolve_key_sound_preview_file(root, "slot:return", "return").unwrap();
        assert_eq!(p_return.as_deref(), Some(mobile_key_sounds_dir(root).join(&lib_file).as_path()));
        let p_space = resolve_key_sound_preview_file(root, "slot:space", "space").unwrap();
        assert_eq!(
            p_space.as_deref(),
            Some(mobile_key_sounds_dir(root).join("builtin-typewriter-return.wav").as_path())
        );
        let p_delete = resolve_key_sound_preview_file(root, "slot:delete", "delete").unwrap();
        assert_eq!(
            p_delete.as_deref(),
            Some(mobile_key_sounds_dir(root).join("builtin-system-delete.wav").as_path())
        );
        let p_system = resolve_key_sound_preview_file(root, "system", "standard").unwrap();
        assert_eq!(
            p_system.as_deref(),
            Some(mobile_key_sounds_dir(root).join("builtin-system-standard.wav").as_path())
        );

        // Deleting from library removes file and clears slots referencing it.
        let deleted = delete_custom_key_sound_from_library_at(root, &lib_file).unwrap();
        assert!(deleted.library.is_empty());
        assert!(deleted.custom_return.is_none());
        assert_eq!(deleted.custom_space.as_deref(), Some("builtin:typewriter:return"));
    }

    #[test]
    fn mobile_toolbar_buttons_round_trip_globally_and_preserve_other_settings() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let config_path = mobile_key_sound_config_path(root);
        std::fs::write(&config_path, r#"{"keySoundVolume": 80}"#).unwrap();

        assert!(read_mobile_toolbar_buttons_at(root).is_empty());

        let saved = save_mobile_toolbar_buttons_at(
            root,
            vec![
                keytao_theme::mobile_layout::MobileToolbarButton {
                    id: "rime".into(),
                    label: String::new(),
                    action: None,
                    long_press: None,
                    icon: None,
                    enabled: true,
                },
                keytao_theme::mobile_layout::MobileToolbarButton {
                    id: "undo".into(),
                    label: "撤销".into(),
                    action: Some(keytao_theme::mobile_layout::MobileCommand {
                        command_type: "edit".into(),
                        value: Some("undo".into()),
                        fallback_value: None,
                    }),
                    long_press: None,
                    icon: None,
                    enabled: true,
                },
            ],
        )
        .unwrap();
        assert_eq!(saved.len(), 2);
        assert_eq!(read_mobile_toolbar_buttons_at(root), saved);

        let raw: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&config_path).unwrap()).unwrap();
        assert_eq!(raw["keySoundVolume"], 80);
        assert_eq!(raw["toolbarButtons"].as_array().unwrap().len(), 2);

        // Saving empty list restores defaults by removing the key.
        assert!(save_mobile_toolbar_buttons_at(root, Vec::new()).unwrap().is_empty());
        let cleared: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&config_path).unwrap()).unwrap();
        assert_eq!(cleared["keySoundVolume"], 80);
        assert!(cleared.get("toolbarButtons").is_none());
    }

    #[tokio::test]
    async fn desktop_ai_shortcuts_reflect_effective_bindings_and_restore_after_conflict() {
        #[derive(Clone)]
        struct Host(PathBuf);
        impl ImeHost for Host {
            fn user_root(&self) -> Result<PathBuf, String> {
                Ok(self.0.clone())
            }
            fn write_reload_stamp(&self, _: &Path) -> Result<Option<PathBuf>, String> {
                Ok(None)
            }
            #[cfg(target_os = "windows")]
            fn publish_english_settings(&self, _: bool) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "windows")]
            fn publish_schema_switches(&self) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "android")]
            fn deploy_ime_data(&self) -> Result<serde_json::Value, String> {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn suspend_for_deploy(&self, _: String, _: String) -> keytao_core::ImeRuntime {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn resume_after_deploy(&self) -> Result<(), String> {
                unreachable!()
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::create_dir_all(root.join("build")).unwrap();
        std::fs::write(
            root.join("build/default.yaml"),
            "switcher:\n  hotkeys:\n    - F4\n    - Control+grave\n",
        )
        .unwrap();
        std::fs::write(
            root.join("build/conflict.schema.yaml"),
            "schema:\n  schema_id: conflict\n  name: Conflict\nkey_binder:\n  bindings:\n    - { when: always, accept: Control+Alt+a, toggle: ascii_mode }\n",
        )
        .unwrap();
        std::fs::write(
            root.join("build/clean.schema.yaml"),
            "schema:\n  schema_id: clean\n  name: Clean\nascii_composer:\n  switch_key:\n    Shift_L: commit_code\n",
        )
        .unwrap();
        let host = Host(root.to_path_buf());

        // Scenario A: disable switcher, assign F4 to AI assistant, then switch switcher to 跟随方案 (schema default F4).
        set_desktop_switcher_hotkey(host.clone(), "disabled".into())
            .await
            .unwrap();
        let saved_f4 = set_desktop_ai_shortcut(host.clone(), "assistant".into(), "F4".into())
            .await
            .unwrap();
        assert_eq!(saved_f4.assistant, "F4");

        set_desktop_switcher_hotkey(host.clone(), "schema".into())
            .await
            .unwrap();
        let shadowed = get_desktop_ai_shortcuts(host.clone()).unwrap();
        assert_eq!(shadowed.assistant, "disabled");

        // Saved value remains in keytao-ime.json while shadowed.
        let json: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(root.join("keytao-ime.json")).unwrap())
                .unwrap();
        assert_eq!(json["aiAssistantHotkey"], "F4");

        // set_desktop_ai_shortcut response also applies effective_bindings for unrelated shadowed actions.
        let after_other_edit =
            set_desktop_ai_shortcut(host.clone(), "live_polish".into(), "F9".into())
                .await
                .unwrap();
        assert_eq!(after_other_edit.live_polish, "F9");
        assert_eq!(after_other_edit.assistant, "disabled");

        // Removing switcher conflict restores F4 automatically from file.
        set_desktop_switcher_hotkey(host.clone(), "disabled".into())
            .await
            .unwrap();
        let restored = get_desktop_ai_shortcuts(host.clone()).unwrap();
        assert_eq!(restored.assistant, "F4");

        // English switch key collision hides default AI assistant and restores when changed.
        set_desktop_ai_shortcut(host.clone(), "assistant".into(), "default".into())
            .await
            .unwrap();
        set_desktop_english_switch_key(host.clone(), "Control+Alt+a".into())
            .await
            .unwrap();
        assert_eq!(
            get_desktop_ai_shortcuts(host.clone()).unwrap().assistant,
            "disabled"
        );
        set_desktop_english_switch_key(host.clone(), "Shift_L".into())
            .await
            .unwrap();
        assert_eq!(
            get_desktop_ai_shortcuts(host.clone()).unwrap().assistant,
            "Control+Alt+a"
        );

        // Scenario B: active schema binding Control+Alt+a hides default AI assistant; switching schema restores it.
        set_desktop_english_switch_key(host.clone(), "schema".into())
            .await
            .unwrap();
        keytao_core::write_current_schema(root, "conflict").unwrap();
        assert_eq!(
            get_desktop_ai_shortcuts(host.clone()).unwrap().assistant,
            "disabled"
        );
        keytao_core::write_current_schema(root, "clean").unwrap();
        assert_eq!(
            get_desktop_ai_shortcuts(host.clone()).unwrap().assistant,
            "Control+Alt+a"
        );
    }

    #[tokio::test]
    async fn set_desktop_switcher_hotkey_refuses_explicit_ai_collision_but_allows_schema() {
        #[derive(Clone)]
        struct Host(PathBuf);
        impl ImeHost for Host {
            fn user_root(&self) -> Result<PathBuf, String> {
                Ok(self.0.clone())
            }
            fn write_reload_stamp(&self, _: &Path) -> Result<Option<PathBuf>, String> {
                Ok(None)
            }
            #[cfg(target_os = "windows")]
            fn publish_english_settings(&self, _: bool) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "windows")]
            fn publish_schema_switches(&self) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "android")]
            fn deploy_ime_data(&self) -> Result<serde_json::Value, String> {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn suspend_for_deploy(&self, _: String, _: String) -> keytao_core::ImeRuntime {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn resume_after_deploy(&self) -> Result<(), String> {
                unreachable!()
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::create_dir_all(root.join("build")).unwrap();
        std::fs::write(
            root.join("build/default.yaml"),
            "switcher:\n  hotkeys:\n    - F4\n    - Control+grave\n",
        )
        .unwrap();
        let host = Host(root.to_path_buf());

        set_desktop_switcher_hotkey(host.clone(), "disabled".into())
            .await
            .unwrap();
        set_desktop_ai_shortcut(host.clone(), "assistant".into(), "F4".into())
            .await
            .unwrap();

        let err_custom = set_desktop_switcher_hotkey(host.clone(), "F4".into())
            .await
            .unwrap_err()
            .to_string();
        assert!(
            err_custom.contains("已用于「AI 润色与翻译」"),
            "expected AI conflict message, got: {err_custom}"
        );
        assert_eq!(get_desktop_switcher_hotkey(host.clone()).unwrap().key, "disabled");

        let err_default = set_desktop_switcher_hotkey(host.clone(), "Control+Alt+p".into())
            .await
            .unwrap_err()
            .to_string();
        assert!(
            err_default.contains("已用于「边输边润色」"),
            "expected AI default conflict message, got: {err_default}"
        );

        // 跟随方案 is allowed even though schema default includes F4; point 1 shadows the AI shortcut.
        let schema_saved = set_desktop_switcher_hotkey(host.clone(), "schema".into())
            .await
            .unwrap();
        assert_eq!(schema_saved.key, "schema");
        assert_eq!(
            get_desktop_ai_shortcuts(host.clone()).unwrap().assistant,
            "disabled"
        );
    }

    #[tokio::test]
    async fn desktop_voice_settings_round_trip_conflicts_precedence_and_reload_stamp() {
        use keytao_core::ai_shortcuts::AiShortcutPlatform;
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };

        #[derive(Clone)]
        struct Host {
            root: PathBuf,
            stamps: Arc<AtomicUsize>,
        }
        impl ImeHost for Host {
            fn user_root(&self) -> Result<PathBuf, String> {
                Ok(self.root.clone())
            }
            fn write_reload_stamp(&self, _: &Path) -> Result<Option<PathBuf>, String> {
                self.stamps.fetch_add(1, Ordering::SeqCst);
                Ok(None)
            }
            #[cfg(target_os = "windows")]
            fn publish_english_settings(&self, _: bool) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "windows")]
            fn publish_schema_switches(&self) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "android")]
            fn deploy_ime_data(&self) -> Result<serde_json::Value, String> {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn suspend_for_deploy(&self, _: String, _: String) -> keytao_core::ImeRuntime {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn resume_after_deploy(&self) -> Result<(), String> {
                unreachable!()
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::create_dir_all(root.join("build")).unwrap();
        std::fs::write(
            root.join("build/default.yaml"),
            "switcher:\n  hotkeys:\n    - F4\n    - Control+grave\n",
        )
        .unwrap();
        let stamps = Arc::new(AtomicUsize::new(0));
        let host = Host {
            root: root.to_path_buf(),
            stamps: stamps.clone(),
        };

        // Platform defaults: Mac defaults to system, Windows/Linux default to sensevoice.
        let mac_default =
            get_desktop_voice_settings_for_platform(host.clone(), AiShortcutPlatform::MacOs)
                .unwrap();
        assert_eq!(mac_default.hotkey, "Control+Alt+r");
        assert_eq!(mac_default.engine, "system");
        for platform in [AiShortcutPlatform::Windows, AiShortcutPlatform::Linux] {
            let defaults = get_desktop_voice_settings_for_platform(host.clone(), platform).unwrap();
            assert_eq!(defaults.hotkey, "Control+Alt+r");
            assert_eq!(defaults.engine, "sensevoice");
        }

        // Engine switching on Mac persists both values and writes reload stamp.
        let sv = set_desktop_voice_engine_for_platform(
            host.clone(),
            AiShortcutPlatform::MacOs,
            "sensevoice".into(),
        )
        .await
        .unwrap();
        assert_eq!(sv.engine, "sensevoice");
        assert_eq!(stamps.load(Ordering::SeqCst), 1);

        let sys = set_desktop_voice_engine_for_platform(
            host.clone(),
            AiShortcutPlatform::MacOs,
            "system".into(),
        )
        .await
        .unwrap();
        assert_eq!(sys.engine, "system");
        assert_eq!(stamps.load(Ordering::SeqCst), 2);

        // Windows and Linux normalize system -> sensevoice; invalid engine fails.
        for platform in [AiShortcutPlatform::Windows, AiShortcutPlatform::Linux] {
            let normalized =
                set_desktop_voice_engine_for_platform(host.clone(), platform, "system".into())
                    .await
                    .unwrap();
            assert_eq!(normalized.engine, "sensevoice");
        }
        assert!(
            set_desktop_voice_engine_for_platform(
                host.clone(),
                AiShortcutPlatform::MacOs,
                "unknown".into(),
            )
            .await
            .is_err()
        );

        // Voice hotkey parse errors mention 语音 instead of AI.
        let parse_err = set_desktop_voice_hotkey_for_platform(
            host.clone(),
            AiShortcutPlatform::MacOs,
            "a".into(),
        )
        .await
        .unwrap_err()
        .to_string();
        assert!(parse_err.contains("语音"), "{parse_err}");
        assert!(!parse_err.contains("AI"), "{parse_err}");

        // Voice hotkey conflicts with active AI default and switcher are rejected.
        let stamps_before = stamps.load(Ordering::SeqCst);
        let ai_err = set_desktop_voice_hotkey_for_platform(
            host.clone(),
            AiShortcutPlatform::MacOs,
            "Control+Alt+a".into(),
        )
        .await
        .unwrap_err()
        .to_string();
        assert!(ai_err.contains("已用于「AI 润色与翻译」"), "{ai_err}");
        let switcher_err = set_desktop_voice_hotkey_for_platform(
            host.clone(),
            AiShortcutPlatform::MacOs,
            "F4".into(),
        )
        .await
        .unwrap_err()
        .to_string();
        assert!(switcher_err.contains("已用于「方案选单快捷键」"), "{switcher_err}");
        assert_eq!(stamps.load(Ordering::SeqCst), stamps_before);

        // Custom hotkey, disabled, and default restore (removes voiceHotkey from JSON).
        let custom = set_desktop_voice_hotkey_for_platform(
            host.clone(),
            AiShortcutPlatform::MacOs,
            "Control+Alt+v".into(),
        )
        .await
        .unwrap();
        assert_eq!(custom.hotkey, "Control+Alt+v");
        assert_eq!(stamps.load(Ordering::SeqCst), stamps_before + 1);

        let disabled = set_desktop_voice_hotkey_for_platform(
            host.clone(),
            AiShortcutPlatform::MacOs,
            "disabled".into(),
        )
        .await
        .unwrap();
        assert_eq!(disabled.hotkey, "disabled");

        let restored_default = set_desktop_voice_hotkey_for_platform(
            host.clone(),
            AiShortcutPlatform::MacOs,
            "Control+Alt+r".into(),
        )
        .await
        .unwrap();
        assert_eq!(restored_default.hotkey, "Control+Alt+r");
        let json: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(root.join("keytao-ime.json")).unwrap())
                .unwrap();
        assert!(json.get("voiceHotkey").is_none());

        // Precedence: disabling switcher, assigning F4 to voice, then restoring switcher=schema
        // shadows voice to "disabled" while preserving F4 in keytao-ime.json.
        set_desktop_switcher_hotkey(host.clone(), "disabled".into())
            .await
            .unwrap();
        let f4 = set_desktop_voice_hotkey_for_platform(
            host.clone(),
            AiShortcutPlatform::MacOs,
            "F4".into(),
        )
        .await
        .unwrap();
        assert_eq!(f4.hotkey, "F4");

        set_desktop_switcher_hotkey(host.clone(), "schema".into())
            .await
            .unwrap();
        let shadowed =
            get_desktop_voice_settings_for_platform(host.clone(), AiShortcutPlatform::MacOs)
                .unwrap();
        assert_eq!(shadowed.hotkey, "disabled");
        let json: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(root.join("keytao-ime.json")).unwrap())
                .unwrap();
        assert_eq!(json["voiceHotkey"], "F4");

        set_desktop_switcher_hotkey(host.clone(), "disabled".into())
            .await
            .unwrap();
        let unshadowed =
            get_desktop_voice_settings_for_platform(host.clone(), AiShortcutPlatform::MacOs)
                .unwrap();
        assert_eq!(unshadowed.hotkey, "F4");
    }

    #[tokio::test]
    async fn voice_engine_get_set_supports_tinyasr_on_desktop_and_ios() {
        use keytao_core::ai_shortcuts::AiShortcutPlatform;
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };

        #[derive(Clone)]
        struct Host {
            root: PathBuf,
            stamps: Arc<AtomicUsize>,
        }

        impl ImeHost for Host {
            fn user_root(&self) -> Result<PathBuf, String> {
                Ok(self.root.clone())
            }
            fn write_reload_stamp(&self, _: &Path) -> Result<Option<PathBuf>, String> {
                self.stamps.fetch_add(1, Ordering::SeqCst);
                Ok(None)
            }
            #[cfg(target_os = "windows")]
            fn publish_english_settings(&self, _: bool) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "windows")]
            fn publish_schema_switches(&self) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "android")]
            fn deploy_ime_data(&self) -> Result<serde_json::Value, String> {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn suspend_for_deploy(&self, _: String, _: String) -> keytao_core::ImeRuntime {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn resume_after_deploy(&self) -> Result<(), String> {
                unreachable!()
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let stamps = Arc::new(AtomicUsize::new(0));
        let host = Host {
            root: dir.path().to_path_buf(),
            stamps: stamps.clone(),
        };

        // iOS (Unsupported desktop shortcut platform) defaults to sensevoice.
        assert_eq!(
            get_voice_engine_for_platform(host.clone(), AiShortcutPlatform::Unsupported).unwrap(),
            "sensevoice"
        );
        // Switching to tinyasr works on iOS and all desktop platforms.
        for platform in [
            AiShortcutPlatform::Unsupported,
            AiShortcutPlatform::MacOs,
            AiShortcutPlatform::Windows,
            AiShortcutPlatform::Linux,
        ] {
            let saved = set_voice_engine_for_platform(host.clone(), platform, "tinyasr".into())
                .await
                .unwrap();
            assert_eq!(saved, "tinyasr");
            assert_eq!(
                get_voice_engine_for_platform(host.clone(), platform).unwrap(),
                "tinyasr"
            );
            let desktop = get_desktop_voice_settings_for_platform(host.clone(), platform).unwrap();
            assert_eq!(desktop.engine, "tinyasr");
        }
        assert_eq!(stamps.load(Ordering::SeqCst), 4);

        // Desktop set_desktop_voice_engine also persists tinyasr.
        let desktop = set_desktop_voice_engine_for_platform(
            host.clone(),
            AiShortcutPlatform::MacOs,
            "tinyasr".into(),
        )
        .await
        .unwrap();
        assert_eq!(desktop.engine, "tinyasr");

        // iOS normalizes system -> sensevoice and rejects unknown engines.
        let ios_sys = set_voice_engine_for_platform(
            host.clone(),
            AiShortcutPlatform::Unsupported,
            "system".into(),
        )
        .await
        .unwrap();
        assert_eq!(ios_sys, "sensevoice");
        assert!(
            set_voice_engine_for_platform(
                host.clone(),
                AiShortcutPlatform::Unsupported,
                "invalid".into(),
            )
            .await
            .is_err()
        );
    }

    #[test]
    fn input_habits_settings_count_clear_and_unknown_keys() {
        use std::sync::{
            Arc,
            atomic::{AtomicUsize, Ordering},
        };

        #[derive(Clone)]
        struct Host {
            root: PathBuf,
            stamps: Arc<AtomicUsize>,
        }
        impl ImeHost for Host {
            fn user_root(&self) -> Result<PathBuf, String> {
                Ok(self.root.clone())
            }
            fn write_reload_stamp(&self, _: &Path) -> Result<Option<PathBuf>, String> {
                self.stamps.fetch_add(1, Ordering::SeqCst);
                Ok(None)
            }
            #[cfg(target_os = "windows")]
            fn publish_english_settings(&self, _: bool) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "windows")]
            fn publish_schema_switches(&self) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "android")]
            fn deploy_ime_data(&self) -> Result<serde_json::Value, String> {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn suspend_for_deploy(&self, _: String, _: String) -> keytao_core::ImeRuntime {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn resume_after_deploy(&self) -> Result<(), String> {
                unreachable!()
            }
        }

        let dir = tempfile::tempdir().unwrap();
        let host = Host {
            root: dir.path().to_path_buf(),
            stamps: Arc::new(AtomicUsize::new(0)),
        };

        // Defaults to enabled = true and count = 0.
        let now = keytao_core::input_habits::unix_now_secs();
        assert!(InputHabitsSettings::read(dir.path()).enabled);
        assert_eq!(
            keytao_core::input_habits::HabitStore::count_on_disk(dir.path(), now),
            0
        );

        // Preserve unrelated top-level keys and unknown future keys inside inputHabits.
        std::fs::write(
            dir.path().join(SETTINGS_FILE),
            br#"{"cloudPrediction":{"enabled":true},"inputHabits":{"enabled":true,"futureKey":7}}"#,
        )
        .unwrap();
        let saved = set_input_habits_settings(host.clone(), InputHabitsSettings { enabled: false })
            .unwrap();
        assert!(!saved.enabled);
        assert!(!InputHabitsSettings::read(dir.path()).enabled);
        assert_eq!(host.stamps.load(Ordering::SeqCst), 1);

        let raw: serde_json::Value = serde_json::from_slice(
            &std::fs::read(dir.path().join(SETTINGS_FILE)).unwrap(),
        )
        .unwrap();
        assert_eq!(raw["cloudPrediction"]["enabled"], true);
        assert_eq!(raw["inputHabits"]["enabled"], false);
        assert_eq!(raw["inputHabits"]["futureKey"], 7);

        // Seed habits on disk, verify count, then clear.
        let mut store = keytao_core::input_habits::HabitStore::new();
        store.learn_pair(None, "明天", "下午", now);
        store.learn_pair(Some("明天"), "下午", "开会", now);
        store.flush_to_disk(dir.path(), now);
        assert_eq!(
            keytao_core::input_habits::HabitStore::count_on_disk(dir.path(), now),
            3
        );

        clear_input_habits(host.clone()).unwrap();
        assert_eq!(
            keytao_core::input_habits::HabitStore::count_on_disk(dir.path(), now),
            0
        );
        assert_eq!(host.stamps.load(Ordering::SeqCst), 2);

        // Small 6: Custom `input_habits_dir` overrides storage folder independently of `user_root`.
        #[derive(Clone)]
        struct SeparateHabitsHost {
            root: PathBuf,
            habits_dir: PathBuf,
        }
        impl ImeHost for SeparateHabitsHost {
            fn user_root(&self) -> Result<PathBuf, String> {
                Ok(self.root.clone())
            }
            fn input_habits_dir(&self) -> Result<PathBuf, String> {
                Ok(self.habits_dir.clone())
            }
            fn write_reload_stamp(&self, _: &Path) -> Result<Option<PathBuf>, String> {
                Ok(None)
            }
            #[cfg(target_os = "windows")]
            fn publish_english_settings(&self, _: bool) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "windows")]
            fn publish_schema_switches(&self) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "android")]
            fn deploy_ime_data(&self) -> Result<serde_json::Value, String> {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn suspend_for_deploy(&self, _: String, _: String) -> keytao_core::ImeRuntime {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn resume_after_deploy(&self) -> Result<(), String> {
                Ok(())
            }
        }
        let custom_dir = dir.path().join("no-backup-dir");
        std::fs::create_dir_all(&custom_dir).unwrap();
        let separate = SeparateHabitsHost {
            root: dir.path().to_path_buf(),
            habits_dir: custom_dir.clone(),
        };
        let mut custom_store = keytao_core::input_habits::HabitStore::new();
        custom_store.learn_pair(None, "自定义", "目录", now);
        custom_store.flush_to_disk(&custom_dir, now);
        assert_eq!(
            keytao_core::input_habits::HabitStore::count_on_disk(&custom_dir, now),
            1
        );
        assert_eq!(
            keytao_core::input_habits::HabitStore::count_on_disk(dir.path(), now),
            0
        );
        clear_input_habits(separate.clone()).unwrap();
        assert_eq!(
            keytao_core::input_habits::HabitStore::count_on_disk(&custom_dir, now),
            0
        );
    }

    #[tokio::test]
    async fn input_habits_file_excluded_from_upload_export_sync_orphans_and_logs() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("user");
        let data_dir = dir.path().join("app-data");
        let cache_dir = dir.path().join("app-cache");
        let resource_dir = dir.path().join("resources");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(&data_dir).unwrap();
        std::fs::create_dir_all(&cache_dir).unwrap();
        std::fs::create_dir_all(&resource_dir).unwrap();

        let now = keytao_core::input_habits::unix_now_secs();
        let mut store = keytao_core::input_habits::HabitStore::new();
        store.learn_pair(None, "机密词甲", "机密词乙", now);
        store.flush_to_disk(&root, now);
        assert!(root.join(keytao_core::input_habits::HABITS_FILE).is_file());

        // 1. upload_bundle / market share / package activation refuse habits & lock files.
        assert!(crate::package_activation::refused_user_data(
            keytao_core::input_habits::HABITS_FILE
        ));
        assert!(crate::package_activation::refused_user_data(
            keytao_core::input_habits::HABITS_LOCK_FILE
        ));
        assert!(crate::package_activation::user_file(
            keytao_core::input_habits::HABITS_FILE
        ));

        // Build a minimal valid Rime schema in `root` and run upload_bundle::build.
        std::fs::write(
            root.join("demo.schema.yaml"),
            "schema:\n  schema_id: demo\n  name: Demo\nengine:\n  translators:\n    - table_translator\ntranslator:\n  dictionary: demo\n",
        )
        .unwrap();
        std::fs::write(
            root.join("demo.dict.yaml"),
            "---\nname: demo\nversion: '1'\n...\n甲\taa\n",
        )
        .unwrap();
        let bundle = crate::upload_bundle::build(&root, None, &["demo".into()]).unwrap();
        assert!(
            !bundle.files.iter().any(|name| name.contains("input-habits")),
            "upload_bundle must never include habits file: {:?}",
            bundle.files
        );

        // 2. Scheme export ZIP never includes habits file.
        struct NoopSink;
        impl crate::EventSink for NoopSink {
            fn emit(&self, _: crate::CoreEvent) {}
        }
        let core = crate::Core::new(
            crate::AppEnv {
                data_dir: data_dir.clone(),
                cache_dir: cache_dir.clone(),
                resource_dir: resource_dir.clone(),
                app_version: "4.0.0-test".into(),
                platform: crate::Platform::MacOs,
            },
            std::sync::Arc::new(NoopSink),
        )
        .unwrap();
        let import_zip = dir.path().join("import-src.zip");
        {
            use std::io::Write;
            let file = std::fs::File::create(&import_zip).unwrap();
            let mut zip = zip::ZipWriter::new(file);
            let opts = zip::write::SimpleFileOptions::default();
            zip.start_file("demo.schema.yaml", opts).unwrap();
            zip.write_all(
                b"schema:\n  schema_id: demo\n  name: Demo\nengine:\n  translators:\n    - table_translator\ntranslator:\n  dictionary: demo\n",
            )
            .unwrap();
            zip.start_file("demo.dict.yaml", opts).unwrap();
            zip.write_all(b"---\nname: demo\nversion: '1'\n...\n\xe7\x94\xb2\taa\n")
                .unwrap();
            zip.finish().unwrap();
        }
        let key =
            crate::packages::import_local_scheme(&core, &import_zip, "Demo", None).unwrap();
        let export_zip = dir.path().join("exported.zip");
        crate::packages::export_scheme_package_zip(&core, &key, &export_zip).unwrap();
        let archive = zip::ZipArchive::new(std::fs::File::open(&export_zip).unwrap()).unwrap();
        for name in archive.file_names() {
            assert!(
                !name.contains("input-habits"),
                "exported scheme zip must never include habits: {name}"
            );
        }

        // 3. Account sync profile never includes habits file or habit text.
        let profile = crate::scheme_sync::export_profile(&core).unwrap();
        let profile_text = profile.to_string();
        assert!(!profile_text.contains("inputHabits"));
        assert!(!profile_text.contains("input-habits"));
        assert!(!profile_text.contains("机密词"));

        // 4. package_migration recognizes habits & lock as control-root entries,
        //    and package_orphans never reports them as orphans.
        assert!(crate::package_migration::control_entry(
            keytao_core::input_habits::HABITS_FILE
        ));
        assert!(crate::package_migration::control_entry(
            keytao_core::input_habits::HABITS_LOCK_FILE
        ));
        let orphans = crate::package_orphans::report(&core, &root).unwrap();
        assert!(
            !orphans.files.iter().any(|f| f.path.contains("input-habits")),
            "habits file must never appear in package_orphans"
        );

        // 5. Diagnostic runtime logs never include habits file or habit text.
        #[derive(Clone)]
        struct LogHost(PathBuf);
        impl ImeHost for LogHost {
            fn user_root(&self) -> Result<PathBuf, String> {
                Ok(self.0.clone())
            }
            fn write_reload_stamp(&self, _: &Path) -> Result<Option<PathBuf>, String> {
                Ok(None)
            }
            #[cfg(target_os = "windows")]
            fn publish_english_settings(&self, _: bool) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "windows")]
            fn publish_schema_switches(&self) -> Result<(), String> {
                Ok(())
            }
            #[cfg(target_os = "android")]
            fn deploy_ime_data(&self) -> Result<serde_json::Value, String> {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn managed_helper(&self) -> &crate::ime_status::linux::ManagedImeHelper {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn suspend_for_deploy(&self, _: String, _: String) -> keytao_core::ImeRuntime {
                unreachable!()
            }
            #[cfg(target_os = "linux")]
            fn resume_after_deploy(&self) -> Result<(), String> {
                unreachable!()
            }
        }
        let log_host = LogHost(root.clone());
        let log_settings = crate::logs::get_runtime_log_settings(&core, &log_host)
            .await
            .unwrap();
        let log_json = serde_json::to_string(&log_settings).unwrap();
        assert!(!log_json.contains("input-habits"));
        let runtime_logs = crate::logs::read_runtime_log(&core, &log_host, None)
            .await
            .unwrap();
        assert!(
            !runtime_logs
                .lines
                .iter()
                .any(|line| line.contains("机密词") || line.contains("input-habits"))
        );
    }
}
