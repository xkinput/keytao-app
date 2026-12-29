use crate::{Core, CoreError};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

const PROFILE_LIMIT: usize = 256 * 1024;

#[derive(Serialize, Deserialize)]
struct ProfilePackage {
    scheme_key: String,
    version: Option<String>,
    source: String,
}

#[derive(Serialize, Deserialize)]
struct SchemeProfile {
    version: u8,
    active_scheme: Option<String>,
    packages: Vec<ProfilePackage>,
    settings: Value,
}

#[cfg(test)]
#[path = "scheme_sync_tests.rs"]
mod tests;

pub fn export_profile(core: &Core) -> Result<Value, CoreError> {
    let state = core.state();
    export_profile_from_state(core, &state)
}

fn export_profile_from_state(core: &Core, state: &crate::AppState) -> Result<Value, CoreError> {
    let packages = state
        .installed_packages
        .iter()
        .map(|(scheme_key, package)| {
            crate::scheme::validate_scheme_key(scheme_key).map_err(CoreError::Other)?;
            let source = if let Some(id) = state.scheme_cloud_ids.get(scheme_key) {
                format!("cloud:{id}")
            } else if let Some(meta) =
                crate::package_store::PackageStore::new(core).read_meta(scheme_key)?
                && meta.source == "cloud"
            {
                format!("cloud-sha256:{}", meta.zip_sha256)
            } else if crate::scheme::is_local_scheme_key(scheme_key) {
                "local".into()
            } else {
                "official".into()
            };
            Ok(ProfilePackage {
                scheme_key: scheme_key.clone(),
                version: package.version.clone(),
                source,
            })
        })
        .collect::<Result<Vec<_>, CoreError>>()?;
    Ok(serde_json::to_value(SchemeProfile {
        version: 1,
        active_scheme: state.active_scheme.clone(),
        packages,
        settings: fill_foreign_settings(
            core.env().platform,
            sanitize_profile_settings(&state.scheme_sync_settings),
            state.last_cloud_profile.as_ref(),
        ),
    })?)
}

pub(crate) fn fill_foreign_settings(
    platform: crate::Platform,
    mut local_settings: Value,
    seen_cloud_profile: Option<&Value>,
) -> Value {
    let Some(seen_raw) = seen_cloud_profile.and_then(|profile| profile.get("settings")) else {
        return local_settings;
    };
    let seen = sanitize_profile_settings(seen_raw);
    let Some(seen_obj) = seen.as_object() else {
        return local_settings;
    };
    if !local_settings.is_object() {
        local_settings = json!({});
    }
    let out = local_settings.as_object_mut().unwrap();
    let seen_ui = seen_obj.get("ime_ui").and_then(Value::as_object);
    let copy_ui_keys = |out: &mut serde_json::Map<String, Value>, keys: &[&str]| {
        let Some(seen_ui) = seen_ui else { return };
        let mut to_copy = Vec::new();
        for &key in keys {
            if let Some(value) = seen_ui.get(key) {
                to_copy.push((key, value.clone()));
            }
        }
        if to_copy.is_empty() {
            return;
        }
        let ui = out
            .entry("ime_ui")
            .or_insert_with(|| json!({}));
        if !ui.is_object() {
            *ui = json!({});
        }
        let ui_obj = ui.as_object_mut().unwrap();
        for (key, value) in to_copy {
            ui_obj.insert(key.to_owned(), value);
        }
    };
    match platform {
        crate::Platform::Windows => {
            if let Some(android) = seen_obj.get("android").filter(|v| v.is_object()) {
                out.insert("android".into(), android.clone());
            }
        }
        crate::Platform::MacOs | crate::Platform::Linux => {
            if let Some(android) = seen_obj.get("android").filter(|v| v.is_object()) {
                out.insert("android".into(), android.clone());
            }
            copy_ui_keys(out, &["show_tray_mode_indicator"]);
        }
        crate::Platform::Android | crate::Platform::Ios => {
            for key in [
                "desktop_english_mode",
                "desktop_english_switch_key",
                "desktop_switcher_hotkey",
            ] {
                if let Some(value) = seen_obj.get(key) {
                    out.insert(key.to_owned(), value.clone());
                }
            }
            copy_ui_keys(
                out,
                &[
                    "embedded_composition",
                    "hide_candidate_panel",
                    "candidate_panel_max_width",
                    "show_tray_mode_indicator",
                ],
            );
        }
    }
    local_settings
}

fn sanitize_settings(input: &Value) -> Value {
    let mut output = json!({});
    if let Some(entries) = input["custom_git_schemes"].as_array() {
        let mut remembered = BTreeMap::new();
        for entry in entries.iter().take(256) {
            let Some(key) = entry["scheme_key"].as_str().map(str::trim) else {
                continue;
            };
            if !crate::scheme::is_local_scheme_key(key)
                || crate::scheme::validate_scheme_key(key).is_err()
            {
                continue;
            }
            let Some(repo_url) = entry["repo_url"]
                .as_str()
                .map(str::trim)
                .filter(|url| !url.is_empty() && url.len() <= 2048)
            else {
                continue;
            };
            let Ok(url) = reqwest::Url::parse(repo_url) else {
                continue;
            };
            if !matches!(url.scheme(), "http" | "https")
                || url.host_str().is_none()
                || !url.username().is_empty()
                || url.password().is_some()
            {
                continue;
            }
            let Some(mode) = entry["mode"]
                .as_str()
                .filter(|mode| matches!(*mode, "branch" | "release"))
            else {
                continue;
            };
            let branch = entry["branch"]
                .as_str()
                .map(str::trim)
                .filter(|value| !value.is_empty() && value.len() <= 256);
            if entry["branch"].as_str().is_some_and(|value| value.trim().len() > 256) {
                continue;
            }
            let asset_name = entry["asset_name"]
                .as_str()
                .map(str::trim)
                .filter(|value| !value.is_empty() && value.len() <= 256);
            let display_name = entry["display_name"]
                .as_str()
                .map(str::trim)
                .filter(|value| !value.is_empty() && value.len() <= 256);
            remembered.insert(
                key.to_owned(),
                json!({
                    "scheme_key": key,
                    "repo_url": repo_url,
                    "mode": mode,
                    "branch": branch,
                    "asset_name": asset_name,
                    "display_name": display_name,
                }),
            );
        }
        output["custom_git_schemes"] = json!(remembered.into_values().collect::<Vec<_>>());
    }
    if let Some(keys) = input["hidden_schemes"].as_array() {
        let hidden: BTreeSet<_> = keys
            .iter()
            .filter_map(Value::as_str)
            .map(|key| key.strip_prefix("builtin/").unwrap_or(key))
            .map(|key| if key == "xmjd-feiding" { "xmjd" } else { key })
            .filter(|key| {
                *key != "keytao"
                    && (crate::scheme::validate_scheme_key(key).is_ok()
                        || crate::addon_store::IDS.contains(key))
            })
            .collect();
        output["hidden_schemes"] = json!(hidden);
    }
    for key in ["tags", "order"] {
        if let Some(values) = input["scheme_library"][key].as_array() {
            let mut seen = BTreeSet::new();
            let tags: Vec<_> = values
                .iter()
                .filter_map(Value::as_str)
                .filter(|tag| {
                    ["mine", "jiandao", "pinyin", "wubi", "flypy", "builtin"].contains(tag)
                        && seen.insert(*tag)
                })
                .collect();
            output["scheme_library"][key] = json!(tags);
        }
    }
    for (key, choices) in [
        // Older App versions in the same account still choose and send a source.
        ("download_source", &["github", "gitee"][..]),
        (
            "selected_scheme",
            &[
                "keytao",
                "xmjd",
                "xmjd-feiding",
                "txjx",
                "keydo",
                "snow_jiandao",
            ][..],
        ),
        ("desktop_english_mode", &["ascii", "schema"][..]),
    ] {
        if input[key].as_str().is_some_and(|v| choices.contains(&v)) {
            output[key] = input[key].clone();
        }
    }
    if let Some(switch_key) = input["desktop_english_switch_key"]
        .as_str()
        .and_then(|value| keytao_core::english_mode::EnglishSwitchKey::parse(value).ok())
    {
        output["desktop_english_switch_key"] = serde_json::json!(switch_key.as_setting());
    }
    if let Some(hotkey) = input["desktop_switcher_hotkey"]
        .as_str()
        .filter(|value| !value.trim().is_empty())
        .and_then(|value| keytao_core::switcher_model::SwitcherHotkey::parse(value).ok())
    {
        output["desktop_switcher_hotkey"] = serde_json::json!(hotkey.as_setting());
    }
    for (group, booleans, numbers, choices) in [
        (
            "android",
            &[
                "haptics_enabled",
                "key_preview_enabled",
                "key_sound_enabled",
                "key_hint_visible",
                "mnemonic_hints_enabled",
                "flick_keys_enabled",
                "number_row_enabled",
                "double_space_period_enabled",
                "symbol_auto_return",
                "floating_portrait_enabled",
                "floating_landscape_enabled",
            ][..],
            &[
                ("haptic_intensity", 1.0, 100.0),
                ("long_press_delay_ms", 100.0, 700.0),
                ("keyboard_height_scale", 85.0, 130.0),
                ("keyboard_height_dp", 160.0, 420.0),
                ("candidate_bar_height_dp", 36.0, 96.0),
                ("swipe_threshold_dp", 12.0, 96.0),
                ("key_sound_volume", 0.0, 100.0),
                ("candidate_font_scale", 0.8, 1.4),
                ("floating_portrait_scale", 70.0, 100.0),
                ("floating_landscape_scale", 45.0, 100.0),
            ][..],
            &[
                ("enter_key_behavior", &["newline", "system"][..]),
                ("delete_speed", &["slow", "standard", "fast"][..]),
                ("english_mode", &["ascii", "schema"][..]),
                (
                    "backspace_gesture_mode",
                    &["selectThenDelete", "immediate"][..],
                ),
                (
                    "key_sound_profile",
                    &[
                        "system",
                        "mechanical_blue",
                        "mechanical_brown",
                        "mahjong_thock",
                        "typewriter",
                        "waterdrop",
                        "custom",
                    ][..],
                ),
            ][..],
        ),
        (
            "ime_ui",
            &[
                "embedded_composition",
                "hide_candidate_panel",
                "show_tray_mode_indicator",
                "style_choices_only",
            ][..],
            &[
                ("font_size", 10.0, 36.0),
                ("corner_radius", 0.0, 28.0),
                ("candidate_panel_max_width", 240.0, 1200.0),
            ][..],
            &[
                ("color_scheme", &["auto", "light", "dark"][..]),
                ("orientation", &["horizontal", "vertical"][..]),
            ][..],
        ),
    ] {
        if !input[group].is_object() {
            continue;
        }
        let mut settings = json!({});
        for key in booleans {
            if input[group][key].is_boolean() {
                settings[key] = input[group][key].clone();
            }
        }
        for (key, min, max) in numbers {
            if input[group][key]
                .as_f64()
                .is_some_and(|v| v.is_finite() && (*min..=*max).contains(&v))
            {
                settings[key] = input[group][key].clone();
            }
        }
        for (key, allowed) in choices {
            if input[group][key]
                .as_str()
                .is_some_and(|v| allowed.contains(&v))
            {
                settings[key] = input[group][key].clone();
            }
        }
        if group == "ime_ui" {
            if input[group]
                .get("corner_radius")
                .is_some_and(Value::is_null)
            {
                settings["corner_radius"] = Value::Null;
            }
            if input[group]
                .get("candidate_panel_max_width")
                .is_some_and(Value::is_null)
            {
                settings["candidate_panel_max_width"] = Value::Null;
            }
            if let Some(theme_id) = input[group]["theme_id"]
                .as_str()
                .map(str::trim)
                .filter(|id| {
                    !id.is_empty()
                        && id.len() <= 128
                        && !id.contains("..")
                        && id
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
                })
            {
                settings["theme_id"] = json!(theme_id);
            }
            for key in ["accent_color", "background_color"] {
                if input[group][key].as_str().is_some_and(|v| {
                    (key == "background_color" && v.is_empty())
                        || (v.len() == 7
                            && v.starts_with('#')
                            && v[1..].bytes().all(|b| b.is_ascii_hexdigit()))
                }) {
                    settings[key] = input[group][key].clone();
                }
            }
            if let Some(adjustments) = input[group]
                .get("theme_adjustments")
                .and_then(keytao_theme::theme_store::sanitize_theme_adjustments_value)
            {
                settings["theme_adjustments"] = adjustments;
            }
        }
        if group == "android"
            && input[group]["phrases"]
                .as_array()
                .is_some_and(|values| values.iter().all(Value::is_string))
        {
            settings["phrases"] = input[group]["phrases"].clone();
        }
        if group == "android" {
            for key in [
                "clipboard_history_enabled",
                "clipboard_suggestion_enabled",
                "clipboard_return_after_paste",
                "clipboard_hide_sensitive",
            ] {
                if let Some(value) = input[group].get(key) {
                    settings[key] = json!(value.as_bool().unwrap_or(true));
                }
            }
            for (key, default, min, max) in [
                ("clipboard_history_limit", 50.0, 10.0, 200.0),
                ("clipboard_suggestion_timeout_sec", 30.0, 5.0, 120.0),
            ] {
                if let Some(value) = input[group].get(key) {
                    let value = value
                        .as_f64()
                        .filter(|value| value.is_finite() && value.fract() == 0.0)
                        .unwrap_or(default);
                    settings[key] = json!(value.clamp(min, max) as u16);
                }
            }
        }
        output[group] = settings;
    }
    output
}

pub(crate) fn sanitize_profile_settings(input: &Value) -> Value {
    let mut settings = sanitize_settings(input);
    if let Some(settings) = settings.as_object_mut() {
        settings.remove("custom_git_schemes");
        settings.remove("scheme_library");
    }
    // The id that an earlier version gave to an untouched default is nobody's choice. Another
    // device would show the old default for it.
    if let Some(ui) = settings.get_mut("ime_ui").and_then(Value::as_object_mut) {
        let own = |key: &str| ui.get(key).is_some_and(|value| !value.is_null() && value != "");
        let has_adjustments = ui
            .get("theme_adjustments")
            .and_then(Value::as_object)
            .is_some_and(|map| !map.is_empty());
        if ui.get("theme_id").is_some_and(|id| id == keytao_theme::theme_store::CURRENT_THEME_ID)
            && !has_adjustments
            && !["accent_color", "corner_radius", "background_color"]
                .into_iter()
                .any(own)
        {
            ui.remove("theme_id");
        }
        // Legacy look fields are neither sent nor applied; quick adjustments travel solely
        // in `theme_adjustments`.
        for key in [
            "accent_color",
            "corner_radius",
            "background_color",
            "orientation",
            "font_size",
            "style_choices_only",
        ] {
            ui.remove(key);
        }
        // Retired built-in themes from older App versions do not exist here; strip both
        // theme_id and theme_adjustments so they never leak onto the receiver's theme.
        if let Some(id) = ui.get("theme_id").and_then(Value::as_str).map(str::to_owned)
            && keytao_theme::theme_store::is_retired_built_in_theme(&id)
        {
            ui.remove("theme_id");
            ui.remove("theme_adjustments");
        }
    }
    settings
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct AckOutcome {
    dirty: bool,
    account_changed: bool,
}

fn acknowledge_in_state(
    state: &mut crate::AppState,
    expected_revision: u64,
    expected_account: Option<i64>,
    sync_at: Option<&str>,
    seen_profile: Option<&Value>,
) -> AckOutcome {
    if expected_account.is_none() || state.authenticated_account_id() != expected_account {
        return AckOutcome {
            dirty: state.scheme_profile_dirty,
            account_changed: true,
        };
    }
    if let Some(ts) = sync_at.map(str::trim).filter(|v| !v.is_empty() && v.len() <= 64) {
        state.last_scheme_sync_at = Some(ts.to_owned());
        if let Some(profile) = seen_profile {
            state.last_cloud_profile = Some(profile.clone());
        }
    }
    if state.scheme_profile_revision.get() == expected_revision {
        state.scheme_profile_dirty = false;
    }
    AckOutcome {
        dirty: state.scheme_profile_dirty,
        account_changed: false,
    }
}

fn acknowledge(
    core: &Core,
    expected_revision: u64,
    expected_account: Option<i64>,
    sync_at: Option<&str>,
    seen_profile: Option<&Value>,
) -> Result<AckOutcome, CoreError> {
    let mut outcome = AckOutcome {
        dirty: false,
        account_changed: false,
    };
    core.update_state(|state| {
        outcome = acknowledge_in_state(
            state,
            expected_revision,
            expected_account,
            sync_at,
            seen_profile,
        );
    })?;
    Ok(outcome)
}

fn sync_state_from(state: &crate::AppState) -> Value {
    json!({
        "settings": sanitize_settings(&state.scheme_sync_settings),
        "follow_account_sync": state.follow_account_sync,
        "synced_schemes": state.synced_schemes,
        "last_sync_at": state.last_scheme_sync_at,
        "last_cloud_profile": state.last_cloud_profile,
        "profile_dirty": state.scheme_profile_dirty,
        "revision": state.scheme_profile_revision.get(),
    })
}

pub fn sync_state(core: &Core) -> Value {
    sync_state_from(&core.state())
}

pub fn set_preferences(
    core: &Core,
    follow: Option<bool>,
    scheme_key: Option<&str>,
    sync: Option<bool>,
    mut settings: Option<Value>,
) -> Result<Value, CoreError> {
    if let Some(key) = scheme_key {
        crate::scheme::validate_scheme_key(key).map_err(CoreError::Other)?;
    }
    let ack_profile = match settings
        .as_mut()
        .and_then(|value| value.as_object_mut())
        .and_then(|map| map.remove("_ack_profile"))
    {
        Some(value) if !value.is_null() => Some(serde_json::to_value(checked_profile(value)?)?),
        _ => None,
    };
    let mut was_dirty = false;
    let snapshot = core.update_state_and_snapshot(|state| {
        was_dirty = state.scheme_profile_dirty;
        if let Some(follow) = follow {
            state.follow_account_sync = follow;
        }
        if let (Some(key), Some(sync)) = (scheme_key, sync) {
            if sync {
                state.synced_schemes.insert(key.into());
            } else {
                state.synced_schemes.remove(key);
            }
        }
        if let Some(mut settings) = settings {
            let mark_dirty = settings.get("_sync_dirty").and_then(Value::as_bool) == Some(true);
            let ack_sync_at = settings
                .get("_ack_sync_at")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|v| !v.is_empty() && v.len() <= 64)
                .map(str::to_owned);
            let ack_revision = settings.get("_ack_revision").and_then(Value::as_u64);
            let ack_account = settings
                .get("_ack_account")
                .and_then(Value::as_i64)
                .filter(|id| *id > 0);
            let meta_only = settings
                .get("_meta_only")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if let Some(map) = settings.as_object_mut() {
                map.remove("_sync_dirty");
                map.remove("_ack_sync_at");
                map.remove("_ack_revision");
                map.remove("_ack_account");
                map.remove("_meta_only");
            }
            if meta_only {
                if let Some(rev) = ack_revision {
                    acknowledge_in_state(
                        state,
                        rev,
                        ack_account,
                        ack_sync_at.as_deref(),
                        ack_profile.as_ref(),
                    );
                } else {
                    if let Some(expected) = ack_account
                        && state.authenticated_account_id() != Some(expected)
                    {
                        return;
                    }
                    if let Some(ts) = ack_sync_at
                        && ack_account.is_some()
                    {
                        state.last_scheme_sync_at = Some(ts);
                        if let Some(profile) = ack_profile {
                            state.last_cloud_profile = Some(profile);
                        }
                    }
                    if mark_dirty {
                        state.scheme_profile_dirty = true;
                        state.scheme_profile_revision.bump();
                    }
                }
            } else {
                if let Some(ts) = ack_sync_at
                    && ack_account.is_some_and(|id| state.authenticated_account_id() == Some(id))
                {
                    state.last_scheme_sync_at = Some(ts);
                    if let Some(profile) = ack_profile {
                        state.last_cloud_profile = Some(profile);
                    }
                }
                state.scheme_sync_settings = sanitize_settings(&settings);
                if mark_dirty {
                    state.scheme_profile_dirty = true;
                    state.scheme_profile_revision.bump();
                }
            }
        }
    })?;
    let mut output = sync_state_from(&snapshot);
    output["was_dirty"] = json!(was_dirty);
    Ok(output)
}

fn checked_profile(profile: Value) -> Result<SchemeProfile, CoreError> {
    if serde_json::to_vec(&profile)?.len() > PROFILE_LIMIT {
        return Err(CoreError::Other("云端配置过大".into()));
    }
    let mut profile: SchemeProfile = serde_json::from_value(profile)?;
    if profile.version != 1 {
        return Err(CoreError::Other("不支持的配置版本".into()));
    }
    let mut keys = BTreeSet::new();
    for package in &profile.packages {
        crate::scheme::validate_scheme_key(&package.scheme_key).map_err(CoreError::Other)?;
        let cloud_id_valid = package.source.strip_prefix("cloud:").is_some_and(|id| {
            id.bytes().all(|b| b.is_ascii_digit()) && id.parse::<i32>().is_ok_and(|id| id > 0)
        });
        let cloud_sha_valid = package
            .source
            .strip_prefix("cloud-sha256:")
            .is_some_and(|sha| sha.len() == 64 && sha.bytes().all(|byte| byte.is_ascii_hexdigit()));
        if !keys.insert(&package.scheme_key)
            || (!cloud_id_valid
                && !cloud_sha_valid
                && !(package.source == "local"
                    && crate::scheme::is_local_scheme_key(&package.scheme_key))
                && !matches!(package.source.as_str(), "official" | "github" | "gitee"))
        {
            return Err(CoreError::Other("云端方案来源无效".into()));
        }
    }
    if let Some(key) = &profile.active_scheme {
        crate::scheme::validate_scheme_key(key).map_err(CoreError::Other)?;
        if !keys.contains(key) {
            return Err(CoreError::Other("云端启用方案不在配置中".into()));
        }
    }
    profile.settings = sanitize_profile_settings(&profile.settings);
    Ok(profile)
}

pub async fn apply_profile_at(
    core: &Core,
    mut profile: Value,
    user_root: &Path,
    api_base: &str,
) -> Result<Value, CoreError> {
    let cloud_update_at = profile
        .as_object_mut()
        .and_then(|map| map.remove("_cloud_update_at"))
        .and_then(|value| value.as_str().map(str::trim).map(str::to_owned))
        .filter(|value| !value.is_empty() && value.len() <= 64);
    let base_revision = profile
        .as_object_mut()
        .and_then(|map| map.remove("_base_revision"))
        .and_then(|value| value.as_u64());
    let profile = checked_profile(profile)?;
    let applied_cloud_profile = serde_json::to_value(&profile)?;
    let (after_settings, settings_delta) = core.update_state_with_revision_delta(|state| {
        let mut settings = profile.settings.clone();
        for key in ["custom_git_schemes", "scheme_library"] {
            if let Some(local) = state.scheme_sync_settings.get(key) {
                settings[key] = local.clone();
            }
        }
        state.scheme_sync_settings = settings;
    })?;
    let account = after_settings.authenticated_account_id();
    let mut expected_revision = match base_revision {
        Some(base) => base.wrapping_add(settings_delta),
        None => after_settings.scheme_profile_revision.get(),
    };
    let mut skipped = Vec::new();
    let mut cloud_packages = None;
    for package in profile.packages {
        let current = core.state();
        if current.authenticated_account_id() != account {
            break;
        }
        if current.installed_packages.contains_key(&package.scheme_key) {
            continue;
        }
        if package.source.starts_with("cloud:") || package.source.starts_with("cloud-sha256:") {
            if cloud_packages.is_none() {
                cloud_packages = Some(crate::cloud_packages::list_at(core, api_base).await?);
            }
            let cloud = cloud_packages
                .as_ref()
                .unwrap()
                .iter()
                .find(|cloud| {
                    cloud.scheme_key == package.scheme_key
                        && (package
                            .source
                            .strip_prefix("cloud:")
                            .is_some_and(|id| cloud.id == id)
                            || package
                                .source
                                .strip_prefix("cloud-sha256:")
                                .is_some_and(|sha| cloud.sha256.eq_ignore_ascii_case(sha)))
                })
                .ok_or_else(|| CoreError::Other("云端方案来源不匹配，请先上传方案包".into()))?;
            let delta =
                crate::cloud_packages::download_at_tracked(core, &cloud.id, user_root, api_base)
                    .await?;
            expected_revision = expected_revision.wrapping_add(delta);
        } else if crate::scheme::is_local_scheme_key(&package.scheme_key) {
            tracing::warn!(scheme_key = %package.scheme_key, "Skipping local package that has not been uploaded");
            skipped.push(package.scheme_key);
        } else {
            let delta =
                crate::packages::download_scheme_package_tracked(core, &package.scheme_key, user_root)
                    .await?;
            expected_revision = expected_revision.wrapping_add(delta);
        }
    }
    let ack = acknowledge(
        core,
        expected_revision,
        account,
        cloud_update_at.as_deref(),
        Some(&applied_cloud_profile),
    )?;
    Ok(json!({
        "active_scheme": profile.active_scheme,
        "settings": profile.settings,
        "skipped": skipped,
        "dirty": ack.dirty,
        "account_changed": ack.account_changed,
    }))
}

pub async fn upload_profile(core: &Core) -> Result<Value, CoreError> {
    upload_profile_at(core, crate::account::API_BASE).await
}

pub async fn fetch_profile(core: &Core) -> Result<Value, CoreError> {
    fetch_profile_at(core, crate::account::API_BASE).await
}

pub async fn apply_profile(
    core: &Core,
    profile: Value,
    user_root: &Path,
) -> Result<Value, CoreError> {
    apply_profile_at(core, profile, user_root, crate::account::API_BASE).await
}

pub(crate) async fn upload_profile_at(core: &Core, api_base: &str) -> Result<Value, CoreError> {
    let (exported, revision, account) = {
        let state = core.state();
        let exported = export_profile_from_state(core, &state)?;
        (
            exported,
            state.scheme_profile_revision.get(),
            state.authenticated_account_id(),
        )
    };
    let body = json!({"data": exported});
    if serde_json::to_vec(&body)?.len() > PROFILE_LIMIT {
        return Err(CoreError::Other("配置不能超过 256 KiB".into()));
    }
    let Some(account_id) = account else {
        return Err(CoreError::Permission("请先登录 KeyTao 账号".into()));
    };
    let response = crate::account::ApiClient::for_account(core, api_base, account_id)
        .request_allow_account_change_after_send(
            reqwest::Method::PUT,
            "/api/user/scheme-profile",
            Some(body),
        )
        .await?;
    let (profile, updated_at) = parse_profile_response(response)?;
    let ack = acknowledge(
        core,
        revision,
        Some(account_id),
        updated_at.as_deref(),
        Some(&exported),
    )?;
    Ok(json!({
        "profile": profile,
        "updateAt": updated_at,
        "dirty": ack.dirty,
        "account_changed": ack.account_changed,
    }))
}

pub(crate) async fn fetch_profile_at(core: &Core, api_base: &str) -> Result<Value, CoreError> {
    let response = crate::account::ApiClient::new(core, api_base)
        .request(reqwest::Method::GET, "/api/user/scheme-profile", None)
        .await?;
    let (profile, updated_at) = parse_profile_response(response)?;
    Ok(json!({"profile": profile, "updateAt": updated_at}))
}

fn parse_profile_response(response: Value) -> Result<(Value, Option<String>), CoreError> {
    let profile = if response["profile"].is_null() {
        Value::Null
    } else {
        serde_json::to_value(checked_profile(response["profile"].clone())?)?
    };
    let updated_at = response["updateAt"].as_str().map(str::to_owned);
    Ok((profile, updated_at))
}
