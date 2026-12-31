use crate::{Core, CoreError, profile_parts};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

const PROFILE_LIMIT: usize = 256 * 1024;

#[derive(Clone, Serialize, Deserialize)]
struct ProfilePackage {
    scheme_key: String,
    version: Option<String>,
    source: String,
}

#[derive(Clone, Serialize, Deserialize)]
struct SchemeProfile {
    version: u8,
    active_scheme: Option<String>,
    packages: Vec<ProfilePackage>,
    settings: Value,
}

#[cfg(test)]
#[path = "scheme_sync_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "scheme_sync_devices_tests.rs"]
mod devices_tests;

pub fn export_profile(core: &Core) -> Result<Value, CoreError> {
    let state = core.state();
    export_profile_from_state(core, &state)
}

/// Raw local export without foreign-setting filling. Does not lock `Core::state`
/// or `Core::pending_package`, so it is safe to call inside a locked state write.
pub(crate) fn export_raw_local_profile_from_state(
    core: &Core,
    state: &crate::AppState,
) -> Result<Value, CoreError> {
    let store = crate::package_store::PackageStore::new(core);
    let packages = state
        .installed_packages
        .iter()
        .map(|(scheme_key, package)| {
            crate::scheme::validate_scheme_key(scheme_key).map_err(CoreError::Other)?;
            let source = if let Some(id) = state.scheme_cloud_ids.get(scheme_key) {
                format!("cloud:{id}")
            } else if let Some(meta) = crate::package_store::PackageStore::read_meta_at(
                &store.checked_metadata_path(scheme_key)?,
                scheme_key,
            )? && meta.source == "cloud"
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
    let aliases =
        crate::cloud_items::move_aliases_for_account(core, state.authenticated_account_id());
    Ok(serde_json::to_value(SchemeProfile {
        version: 1,
        active_scheme: state.active_scheme.clone(),
        packages,
        settings: canonical_profile_settings_with_aliases(
            &state.scheme_sync_settings,
            state,
            &aliases,
        ),
    })?)
}

fn keyboard_base_id(raw: &str) -> &str {
    raw.split('#').next().unwrap_or(raw)
}

fn split_keyboard_ref(raw: &str) -> (&str, Option<&str>) {
    match raw.split_once('#') {
        Some((base, variant)) if !variant.is_empty() => (base, Some(variant)),
        Some((base, _)) => (base, None),
        None => (raw, None),
    }
}

/// Returns whether `scheme_sync_settings` currently points to `id` for `kind`.
pub(crate) fn active_setting_matches(core: &Core, kind: &str, id: &str) -> bool {
    let state = core.state();
    match kind {
        "theme" => {
            state
                .scheme_sync_settings
                .pointer("/ime_ui/theme_id")
                .and_then(Value::as_str)
                == Some(id)
        }
        "keyboard" => state
            .scheme_sync_settings
            .pointer("/android/active_keyboard")
            .and_then(Value::as_str)
            .is_some_and(|kb| keyboard_base_id(kb) == id),
        _ => false,
    }
}

/// Repoint `scheme_sync_settings` in-place from `old_id` to `new_id` after the
/// active item was conflict-moved (call after persisting the move alias in
/// `cloud-items-state.json` so `scheme_profile_dirty` stays false).
pub(crate) fn repoint_active_setting_if_matches(
    core: &Core,
    kind: &str,
    old_id: &str,
    new_id: &str,
) -> Result<(), CoreError> {
    core.update_state(|state| {
        if kind == "theme"
            && state
                .scheme_sync_settings
                .pointer("/ime_ui/theme_id")
                .and_then(Value::as_str)
                == Some(old_id)
            && let Some(ui) = state
                .scheme_sync_settings
                .get_mut("ime_ui")
                .and_then(Value::as_object_mut)
        {
            ui.insert("theme_id".into(), json!(new_id));
        } else if kind == "keyboard"
            && let Some(current_kb) = state
                .scheme_sync_settings
                .pointer("/android/active_keyboard")
                .and_then(Value::as_str)
                .map(str::to_owned)
            && keyboard_base_id(&current_kb) == old_id
            && let Some(android) = state
                .scheme_sync_settings
                .get_mut("android")
                .and_then(Value::as_object_mut)
        {
            let next_ref = match split_keyboard_ref(&current_kb).1 {
                Some(variant) => format!("{new_id}#{variant}"),
                None => new_id.to_owned(),
            };
            android.insert("active_keyboard".into(), json!(next_ref));
        }
    })
}

/// Sanitize profile settings while translating any conflict-moved active item ID
/// back to its pre-move cloud ID so a conflict move never uploads the moved ID
/// as a new user choice and never attaches quick adjustments to another theme ID.
pub(crate) fn canonical_profile_settings_with_aliases(
    raw_settings: &Value,
    state: &crate::AppState,
    aliases: &BTreeMap<String, String>,
) -> Value {
    let mut settings = sanitize_profile_settings(raw_settings);
    if aliases.is_empty() {
        return settings;
    }
    let ref_profile = state
        .last_cloud_profile
        .as_ref()
        .or(state.last_local_profile.as_ref());
    if let Some(ui) = settings.get_mut("ime_ui").and_then(Value::as_object_mut)
        && let Some(tid) = ui
            .get("theme_id")
            .and_then(Value::as_str)
            .map(str::to_owned)
        && let Some(old_id) = aliases.get(&format!("theme:{tid}"))
    {
        ui.insert("theme_id".into(), json!(old_id));
        if let Some(ref_ui) = ref_profile
            .and_then(|p| p.pointer("/settings/ime_ui"))
            .and_then(Value::as_object)
            && ref_ui.get("theme_id").and_then(Value::as_str) == Some(old_id.as_str())
        {
            match ref_ui.get("theme_adjustments") {
                Some(adj) => {
                    ui.insert("theme_adjustments".into(), adj.clone());
                }
                None => {
                    ui.remove("theme_adjustments");
                }
            }
        } else {
            ui.remove("theme_adjustments");
        }
    }
    if let Some(android) = settings.get_mut("android").and_then(Value::as_object_mut)
        && let Some(kb_ref) = android
            .get("active_keyboard")
            .and_then(Value::as_str)
            .map(str::to_owned)
        && let Some(old_id) = aliases.get(&format!("keyboard:{}", keyboard_base_id(&kb_ref)))
    {
        let mapped = match split_keyboard_ref(&kb_ref).1 {
            Some(variant) => format!("{old_id}#{variant}"),
            None => old_id.clone(),
        };
        android.insert("active_keyboard".into(), json!(mapped));
    }
    settings
}

/// Adjust an incoming profile offer against this device's conflict-move notes:
/// - Only applies while the item currently in use is STILL the exact moved item.
/// - For keyboards, compares main ID and treats a different `#variant` in the
///   cloud as a real user choice: rewrites it onto the moved keyboard when that
///   moved keyboard has the variant, otherwise leaves `old_id#variant` intact.
fn adjust_aliased_offer_items(
    offer: &mut Value,
    local_settings: &Value,
    aliases: &BTreeMap<String, String>,
    keyboard_path: Option<&Path>,
) {
    if aliases.is_empty() {
        return;
    }
    let Some(settings) = offer.get_mut("settings").and_then(Value::as_object_mut) else {
        return;
    };
    if let Some(local_tid) = local_settings
        .pointer("/ime_ui/theme_id")
        .and_then(Value::as_str)
        && let Some(aliased_old_id) = aliases.get(&format!("theme:{local_tid}"))
    {
        let mut remove_ui = false;
        if let Some(ui) = settings.get_mut("ime_ui").and_then(Value::as_object_mut)
            && ui.get("theme_id").and_then(Value::as_str) == Some(aliased_old_id.as_str())
        {
            ui.remove("theme_id");
            ui.remove("theme_adjustments");
            remove_ui = ui.is_empty();
        }
        if remove_ui {
            settings.remove("ime_ui");
        }
    }
    if let Some(local_kb) = local_settings
        .pointer("/android/active_keyboard")
        .and_then(Value::as_str)
    {
        let (local_base, local_variant) = split_keyboard_ref(local_kb);
        if let Some(aliased_old_id) = aliases.get(&format!("keyboard:{local_base}")) {
            let mut remove_android = false;
            if let Some(android) = settings.get_mut("android").and_then(Value::as_object_mut)
                && let Some(offer_kb) = android
                    .get("active_keyboard")
                    .and_then(Value::as_str)
                    .map(str::to_owned)
            {
                let (offer_base, offer_variant) = split_keyboard_ref(&offer_kb);
                if offer_base == aliased_old_id.as_str() {
                    if offer_variant == local_variant {
                        android.remove("active_keyboard");
                        remove_android = android.is_empty();
                    } else {
                        let candidate = match offer_variant {
                            Some(variant) => format!("{local_base}#{variant}"),
                            None => local_base.to_owned(),
                        };
                        if keyboard_path.is_some_and(|kp| {
                            keytao_theme::keyboard_store::is_own_keyboard_installed(kp, &candidate)
                        }) {
                            android.insert("active_keyboard".into(), json!(candidate));
                        }
                    }
                }
            }
            if remove_android {
                settings.remove("android");
            }
        }
    }
}

fn export_profile_from_state(core: &Core, state: &crate::AppState) -> Result<Value, CoreError> {
    let mut profile = export_raw_local_profile_from_state(core, state)?;
    let settings = profile
        .as_object_mut()
        .and_then(|obj| obj.get_mut("settings"))
        .map(Value::take)
        .unwrap_or_else(|| json!({}));
    profile["settings"] = fill_foreign_settings(
        core.env().platform,
        settings,
        state.last_cloud_profile.as_ref(),
    );
    Ok(profile)
}

// Sync state table (seen & base always exist together: "-" = both None, "S/B" = both Some).
// Every row corresponds to a case in `fixtures/profile_sync_state_cases.json`.
//
// event                              | seen/base | sync | dirty | whole | pend | -> seen'/base' | dirty' | whole' | pend'
// -----------------------------------+-----------+------+-------+-------+------+----------------+--------+--------+------
// own change (pkg/active, or pend=-) | any       | any  | any   | w     | p    | same           | true   | w      | p
// settings write, pend=Some, no own  | - / S/B   | any  | d     | w     | Some | - / S/(B+hit)  | d      | w      | None
// settings write, pend=Some, +own    | - / S/B   | any  | any   | w     | Some | - / S/(B+hit)  | true   | w      | None
// sync pkg install (from_sync)       | - / S/B   | any  | d     | w     | p    | - / S/(B+pkg)  | d      | w      | p
// manual upload flag (_upload_whole) | any       | any  | any   | any   | p    | same           | true   | true   | p
// step a finish (_packages_only)     | any       | any  | d     | w     | any  | same           | d      | w      | Some
// settings write, device not read    | any       | any  | any   | w     | p    | same           | own?   | w      | p
// switch sync off                    | any       | any  | d     | w     | any  | same           | d      | w      | None
// account change / logout            | any       | any  | any   | any   | any  | - (sync=None)  | false  | false  | None
// upload ok (rev match / in-flight)  | any       | any  | any   | any   | any  | M/L            | !match | false* | None
// first contact: accept/refuse (ok)  | -         | any  | any   | false | any  | C/filter(L,C)  | false  | false  | None
// first contact: accept/ref (w|!rev) | -         | any  | any   | w     | any  | C/filter(L,C)  | true   | w      | None
// first contact: silent, sync=None   | -         | None | any   | false | any  | C/filter(L,C)  | false  | false  | None
// first contact: silent, moved|clean | -         | Some | d     | false | any  | C/filter(L,C)  | false  | false  | None
// first contact: silent, same&dirty  | -         | Some | true  | w     | any  | C/cloud(L,C)   | true   | w      | None
// ack accept (clean, rev, !whole)    | S/B       | Some | false | false | any  | C/filter(L,C,B)| false  | false  | None
// ack accept (dirty|whole, rev)      | S/B       | Some | d     | w     | any  | C/upd(B,L,O)   | true   | w      | None
// ack accept (!rev, concurrent)      | S/B       | Some | any   | w     | any  | C/B            | true   | w      | None
// ack refuse/silent (clean, !whole)  | S/B       | Some | false | false | any  | C/filter(L,C,B)| false  | false  | None
// ack refuse/silent (dirty|whole)    | S/B       | Some | d     | w     | any  | C/B            | true   | w      | None
// revision ack only (no profile,rev) | - / S/B   | any  | any   | false | p    | - / S/filter   | false  | false  | p
// wrong account / export fails       | any       | any  | d     | w     | p    | same (or Err)  | d      | w      | p
// (*upload clears whole only when the finished PUT itself was started with whole=true)

pub(crate) fn merge(
    platform: crate::Platform,
    raw_local: &Value,
    base: Option<&Value>,
    seen: Option<&Value>,
    upload_whole_profile: bool,
) -> Value {
    let mut out = if upload_whole_profile {
        raw_local.clone()
    } else {
        match (base, seen) {
            (Some(base), Some(seen)) => profile_parts::merge_profiles(raw_local, base, seen),
            (None, None) => raw_local.clone(),
            // Invariant 2 prevents seen without base; never send the whole device without the flag.
            (None, Some(seen)) => seen.clone(),
            (Some(_), None) => raw_local.clone(),
        }
    };
    let settings = out
        .as_object_mut()
        .and_then(|obj| obj.get_mut("settings"))
        .map(Value::take)
        .unwrap_or_else(|| json!({}));
    out["settings"] = fill_foreign_settings(platform, settings, seen);
    out
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum AckKind {
    Accept,
    Refusal,
    Silent,
}

fn cloud_is_newer(cloud_at: &str, synced_at: &str) -> bool {
    if cloud_at == synced_at {
        return false;
    }
    match (
        time::OffsetDateTime::parse(cloud_at, &time::format_description::well_known::Rfc3339),
        time::OffsetDateTime::parse(synced_at, &time::format_description::well_known::Rfc3339),
    ) {
        (Ok(cloud), Ok(synced)) => cloud > synced,
        _ => true,
    }
}

fn first_contact(
    core: &Core,
    before: &crate::AppState,
    next: &mut crate::AppState,
    cloud: &Value,
    cloud_at: &str,
    kind: AckKind,
    rev_matches: bool,
) -> Result<(), CoreError> {
    let raw_local = export_raw_local_profile_from_state(core, next)?;
    let cloud_not_moved = before
        .last_scheme_sync_at
        .as_deref()
        .is_some_and(|prev| !cloud_is_newer(cloud_at, prev));
    let upgrade_silent_dirty =
        kind == AckKind::Silent && cloud_not_moved && next.scheme_profile_dirty;
    next.last_scheme_sync_at = Some(cloud_at.to_owned());
    next.last_cloud_profile = Some(cloud.clone());
    next.pending_apply = None;
    if upgrade_silent_dirty {
        next.last_local_profile = Some(profile_parts::cloud_base_for_local(&raw_local, cloud));
        next.scheme_profile_dirty = true;
    } else {
        next.last_local_profile = Some(profile_parts::filter_base(&raw_local, Some(cloud), None));
        next.scheme_profile_dirty = next.upload_whole_profile || !rev_matches;
    }
    Ok(())
}

fn acknowledge(
    core: &Core,
    before: &crate::AppState,
    next: &mut crate::AppState,
    cloud: Option<(&Value, &str)>,
    offer: Option<&Value>,
    kind: AckKind,
    rev_matches: bool,
) -> Result<(), CoreError> {
    if let Some((cloud, cloud_at)) = cloud {
        if before.last_cloud_profile.is_none() {
            return first_contact(core, before, next, cloud, cloud_at, kind, rev_matches);
        }
        next.last_scheme_sync_at = Some(cloud_at.to_owned());
        next.last_cloud_profile = Some(cloud.clone());
        next.pending_apply = None;
        match kind {
            AckKind::Accept => {
                if !before.scheme_profile_dirty && rev_matches && !next.upload_whole_profile {
                    next.scheme_profile_dirty = false;
                    let raw_local = export_raw_local_profile_from_state(core, next)?;
                    next.last_local_profile = Some(profile_parts::filter_base(
                        &raw_local,
                        Some(cloud),
                        before.last_local_profile.as_ref(),
                    ));
                } else {
                    next.scheme_profile_dirty = true;
                    if rev_matches {
                        let raw_local = export_raw_local_profile_from_state(core, next)?;
                        let eff_offer = offer.unwrap_or(cloud);
                        next.last_local_profile = profile_parts::update_base_with_offer(
                            before.last_local_profile.as_ref(),
                            &raw_local,
                            eff_offer,
                        );
                    }
                }
            }
            AckKind::Refusal | AckKind::Silent => {
                if next.upload_whole_profile {
                    next.scheme_profile_dirty = true;
                }
                if !next.scheme_profile_dirty {
                    let raw_local = export_raw_local_profile_from_state(core, next)?;
                    next.last_local_profile = Some(profile_parts::filter_base(
                        &raw_local,
                        Some(cloud),
                        before.last_local_profile.as_ref(),
                    ));
                }
            }
        }
        return Ok(());
    }
    if kind == AckKind::Accept {
        next.pending_apply = None;
        if !before.scheme_profile_dirty && rev_matches && !next.upload_whole_profile {
            next.scheme_profile_dirty = false;
        }
    } else if rev_matches && !next.upload_whole_profile {
        next.scheme_profile_dirty = false;
    }
    if !next.scheme_profile_dirty && next.last_cloud_profile.is_some() {
        let raw_local = export_raw_local_profile_from_state(core, next)?;
        next.last_local_profile = Some(profile_parts::filter_base(
            &raw_local,
            next.last_cloud_profile.as_ref(),
            before.last_local_profile.as_ref(),
        ));
    }
    Ok(())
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
                    [
                        "mine",
                        "jiandao",
                        "pinyin",
                        "wubi",
                        "flypy",
                        "builtin",
                        "japanese",
                    ]
                    .contains(tag)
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
            if let Some(active_kb) = input[group]["active_keyboard"]
                .as_str()
                .map(str::trim)
                .filter(|id| {
                    !id.is_empty()
                        && id.len() <= 128
                        && !id.contains("..")
                        && id.matches('#').count() <= 1
                        && id.bytes().all(|b| {
                            b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'#')
                        })
                })
            {
                settings["active_keyboard"] = json!(active_kb);
            }
            if settings
                .get("keyboard_height_scale")
                .and_then(Value::as_f64)
                .is_some_and(|v| v.fract() != 0.0 || (v as i64) % 5 != 0)
            {
                settings["keyboard_height_scale"] = json!(100);
            }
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

fn merge_applied_local_settings(local_settings: &Value, overlaid: &Value) -> Value {
    let mut out = sanitize_settings(local_settings);
    if !out.is_object() {
        out = json!({});
    }
    if let (Some(dst), Some(src)) = (out.as_object_mut(), overlaid.as_object()) {
        for key in ["hidden_schemes", "custom_git_schemes", "scheme_library"] {
            if let Some(val) = src.get(key) {
                dst.insert(key.to_owned(), val.clone());
            } else if key == "hidden_schemes" {
                dst.remove(key);
            }
        }
    }
    out
}

fn sync_state_from(state: &crate::AppState) -> Value {
    json!({
        "settings": sanitize_settings(&state.scheme_sync_settings),
        "follow_account_sync": state.follow_account_sync,
        "synced_schemes": state.synced_schemes,
        "last_sync_at": state.last_scheme_sync_at,
        "last_cloud_profile": state.last_cloud_profile,
        "pending_apply": state.pending_apply,
        "profile_dirty": state.scheme_profile_dirty,
        "revision": state.scheme_profile_revision.get(),
    })
}

pub fn sync_state(core: &Core) -> Value {
    sync_state_from(&core.state())
}

enum PrefsPost {
    None,
    Ack {
        cloud: Option<(Value, String)>,
        kind: AckKind,
        rev_matches: bool,
    },
    UpdateBaseWithOffer(Value),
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
    let base_offer = match settings
        .as_mut()
        .and_then(|value| value.as_object_mut())
        .and_then(|map| map.remove("_base_offer"))
    {
        Some(value) if !value.is_null() => Some(serde_json::to_value(checked_offer(value)?)?),
        _ => None,
    };
    let mut was_dirty = false;
    let mut updated_settings_non_meta = false;
    let (snapshot, _) = core.update_state_with_post(
        |state| {
            was_dirty = state.scheme_profile_dirty;
            let ack_account = settings
                .as_ref()
                .and_then(|s| s.get("_ack_account"))
                .and_then(Value::as_i64)
                .filter(|id| *id > 0);
            if let Some(expected) = ack_account
                && state.authenticated_account_id() != Some(expected)
            {
                return (false, false, PrefsPost::None);
            }
            if let Some(follow) = follow {
                state.follow_account_sync = follow;
                if !follow {
                    state.pending_apply = None;
                }
            }
            if let (Some(key), Some(sync)) = (scheme_key, sync) {
                if sync {
                    state.synced_schemes.insert(key.into());
                } else {
                    state.synced_schemes.remove(key);
                }
            }
            let Some(mut settings) = settings else {
                return (false, false, PrefsPost::None);
            };
            let mark_dirty =
                settings.get("_sync_dirty").and_then(Value::as_bool) == Some(true);
            let upload_whole =
                settings.get("_upload_whole").and_then(Value::as_bool) == Some(true);
            // Settings that do not come from the device cannot settle a cut-off accept.
            let device_unread =
                settings.get("_device_unread").and_then(Value::as_bool) == Some(true);
            let ack_sync_at = settings
                .get("_ack_sync_at")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|v| !v.is_empty() && v.len() <= 64)
                .map(str::to_owned);
            let ack_revision = settings.get("_ack_revision").and_then(Value::as_u64);
            let ack_kind = match settings.get("_ack_kind").and_then(Value::as_str) {
                Some("refusal") => AckKind::Refusal,
                Some("silent") => AckKind::Silent,
                _ => {
                    if ack_revision.is_some() {
                        AckKind::Refusal
                    } else {
                        AckKind::Silent
                    }
                }
            };
            let meta_only = settings
                .get("_meta_only")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if let Some(map) = settings.as_object_mut() {
                for key in [
                    "_sync_dirty",
                    "_upload_whole",
                    "_device_unread",
                    "_ack_sync_at",
                    "_ack_revision",
                    "_ack_account",
                    "_ack_kind",
                    "_meta_only",
                ] {
                    map.remove(key);
                }
            }
            let account_ok = ack_account
                .is_some_and(|id| state.authenticated_account_id() == Some(id));
            let before_rev = state.scheme_profile_revision.get();
            let reconcile_pending = !meta_only
                && !device_unread
                && state.pending_apply.is_some()
                && state.authenticated_account_id().is_some();
            if !meta_only {
                if reconcile_pending {
                    state.pending_apply = None;
                }
                state.scheme_sync_settings = sanitize_settings(&settings);
                updated_settings_non_meta = true;
            }
            if upload_whole && account_ok {
                state.upload_whole_profile = true;
                state.scheme_profile_dirty = true;
                state.scheme_profile_revision.bump();
            }
            if mark_dirty {
                state.scheme_profile_dirty = true;
                state.scheme_profile_revision.bump();
            }
            let force_dirty = mark_dirty || (upload_whole && account_ok);
            let action = if let Some(offer) = base_offer
                && account_ok
            {
                PrefsPost::UpdateBaseWithOffer(offer)
            } else if !account_ok {
                PrefsPost::None
            } else if let (Some(ts), Some(profile)) = (ack_sync_at.as_ref(), ack_profile) {
                let rev_matches = ack_revision.is_none_or(|rev| before_rev == rev);
                PrefsPost::Ack {
                    cloud: Some((profile, ts.clone())),
                    kind: ack_kind,
                    rev_matches,
                }
            } else if let Some(rev) = ack_revision {
                if let Some(ts) = ack_sync_at {
                    state.last_scheme_sync_at = Some(ts);
                }
                let rev_matches = before_rev == rev && (meta_only || !was_dirty);
                PrefsPost::Ack {
                    cloud: None,
                    kind: ack_kind,
                    rev_matches,
                }
            } else {
                if let Some(ts) = ack_sync_at {
                    state.last_scheme_sync_at = Some(ts);
                }
                PrefsPost::None
            };
            (reconcile_pending, force_dirty, action)
        },
        |before, next, (reconcile_pending, force_dirty, action)| {
            if reconcile_pending && let Some(pending) = before.pending_apply.as_ref() {
                let own = profile_parts::reconcile_pending_settings(
                    &before.scheme_sync_settings,
                    &next.scheme_sync_settings,
                    &pending.offer,
                    &mut next.last_local_profile,
                );
                if !own && !force_dirty {
                    next.scheme_profile_dirty = before.scheme_profile_dirty;
                    next.scheme_profile_revision = before.scheme_profile_revision;
                } else {
                    next.scheme_profile_dirty = true;
                    if next.scheme_profile_revision.get() == before.scheme_profile_revision.get() {
                        next.scheme_profile_revision.bump();
                    }
                }
            }
            match action {
                PrefsPost::None => Ok(()),
                PrefsPost::UpdateBaseWithOffer(offer) => {
                    if before.last_local_profile.is_some() {
                        let raw_local = export_raw_local_profile_from_state(core, next)?;
                        next.last_local_profile = profile_parts::update_base_with_offer(
                            before.last_local_profile.as_ref(),
                            &raw_local,
                            &offer,
                        );
                    }
                    Ok(())
                }
                PrefsPost::Ack {
                    cloud,
                    kind,
                    rev_matches,
                } => acknowledge(
                    core,
                    before,
                    next,
                    cloud.as_ref().map(|(p, ts)| (p, ts.as_str())),
                    None,
                    kind,
                    rev_matches,
                ),
            }
        },
    )?;
    if let Some(follow) = follow {
        crate::input_memory::on_follow_account_sync_changed(core, follow);
    }
    if updated_settings_non_meta {
        crate::cloud_items::prune_move_aliases_for_settings(
            core,
            snapshot.authenticated_account_id(),
            &snapshot.scheme_sync_settings,
        );
    }
    let mut output = sync_state_from(&snapshot);
    output["was_dirty"] = json!(was_dirty);
    Ok(output)
}

fn validate_profile_common(
    profile: Value,
    require_active_in_packages: bool,
) -> Result<SchemeProfile, CoreError> {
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
        if require_active_in_packages && !keys.contains(key) {
            return Err(CoreError::Other("云端启用方案不在配置中".into()));
        }
    }
    profile.settings = sanitize_profile_settings(&profile.settings);
    Ok(profile)
}

fn checked_profile(profile: Value) -> Result<SchemeProfile, CoreError> {
    validate_profile_common(profile, true)
}

fn checked_offer(offer: Value) -> Result<SchemeProfile, CoreError> {
    validate_profile_common(offer, false)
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
    let raw_offer = profile
        .as_object_mut()
        .and_then(|map| map.remove("_offer"));
    let local_settings = profile
        .as_object_mut()
        .and_then(|map| map.remove("_local_settings"))
        .filter(|value| value.is_object());
    let packages_only = profile
        .as_object_mut()
        .and_then(|map| map.remove("_packages_only"))
        .and_then(|value| value.as_bool())
        .unwrap_or(false);
    let full_profile = checked_profile(profile)?;
    let applied_cloud_profile = serde_json::to_value(&full_profile)?;
    let offer = match raw_offer {
        Some(value) if !value.is_null() => checked_offer(value)?,
        _ => full_profile.clone(),
    };
    let mut offer_value = serde_json::to_value(&offer)?;
    let initial = core.state();
    let account = initial.authenticated_account_id();
    let was_dirty = initial.scheme_profile_dirty;
    let mut expected_revision =
        base_revision.unwrap_or_else(|| initial.scheme_profile_revision.get());
    let mut skipped = Vec::new();
    let mut cloud_packages = None;
    let mut keyboard_path_opt = None;
    if account.is_some() {
        let (theme_path, keyboard_path) = {
            #[cfg(any(test, target_os = "android", target_os = "ios"))]
            {
                (
                    user_root.join("theme.yaml"),
                    user_root.join("keyboard.yaml"),
                )
            }
            #[cfg(not(any(test, target_os = "android", target_os = "ios")))]
            {
                let tp = keytao_theme::default_user_theme_path()
                    .unwrap_or_else(|| user_root.join("theme.yaml"));
                let kp = tp
                    .parent()
                    .map(|p| p.join("keyboard.yaml"))
                    .unwrap_or_else(|| user_root.join("keyboard.yaml"));
                (tp, kp)
            }
        };
        crate::cloud_items::remember_keyboard_path(core, &keyboard_path);
        let initial_aliases = crate::cloud_items::move_aliases_for_account(core, account);
        adjust_aliased_offer_items(
            &mut offer_value,
            &initial.scheme_sync_settings,
            &initial_aliases,
            Some(&keyboard_path),
        );
        let prefetch_settings = offer_value
            .get("settings")
            .cloned()
            .unwrap_or_else(|| json!({}));
        crate::cloud_items::download_missing_profile_items_at(
            core,
            &prefetch_settings,
            &theme_path,
            &keyboard_path,
            api_base,
        )
        .await;
        keyboard_path_opt = Some(keyboard_path);
        for package in &offer.packages {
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
                let Some(cloud) = cloud_packages.as_ref().unwrap().iter().find(|cloud| {
                    cloud.scheme_key == package.scheme_key
                        && (package
                            .source
                            .strip_prefix("cloud:")
                            .is_some_and(|id| cloud.id == id)
                            || package
                                .source
                                .strip_prefix("cloud-sha256:")
                                .is_some_and(|sha| cloud.sha256.eq_ignore_ascii_case(sha)))
                }) else {
                    return Err(CoreError::Other(
                        "云端方案来源不匹配，请先上传方案包".into(),
                    ));
                };
                let delta = crate::cloud_packages::download_at_tracked(
                    core,
                    &cloud.id,
                    user_root,
                    api_base,
                    true,
                )
                .await?;
                expected_revision = expected_revision.wrapping_add(delta);
            } else if crate::scheme::is_local_scheme_key(&package.scheme_key) {
                tracing::warn!(scheme_key = %package.scheme_key, "Skipping local package that has not been uploaded");
                skipped.push(package.scheme_key.clone());
            } else {
                let delta = crate::packages::download_scheme_package_tracked(
                    core,
                    &package.scheme_key,
                    user_root,
                    true,
                )
                .await?;
                expected_revision = expected_revision.wrapping_add(delta);
            }
        }
    }
    let post_state = core.state();
    let aliases_after_prefetch =
        crate::cloud_items::move_aliases_for_account(core, post_state.authenticated_account_id());
    adjust_aliased_offer_items(
        &mut offer_value,
        &post_state.scheme_sync_settings,
        &aliases_after_prefetch,
        keyboard_path_opt.as_deref(),
    );
    let effective_offer_settings = offer_value
        .get("settings")
        .cloned()
        .unwrap_or_else(|| json!({}));
    if packages_only {
        let mut account_changed = false;
        let mut concurrent_change = false;
        let (final_state, _) = core.update_state_with_revision_delta(|state| {
            if account.is_none() || state.authenticated_account_id() != account {
                account_changed = true;
                return;
            }
            concurrent_change = state.scheme_profile_revision.get() != expected_revision;
            state.pending_apply = Some(crate::state::PendingApply {
                profile: applied_cloud_profile.clone(),
                offer: offer_value.clone(),
                update_at: cloud_update_at.clone(),
            });
        })?;
        return Ok(json!({
            "skipped": skipped,
            "dirty": final_state.scheme_profile_dirty,
            "was_dirty": was_dirty,
            "revision": expected_revision,
            "concurrent_change": concurrent_change,
            "account_changed": account_changed,
        }));
    }
    let mut account_changed = false;
    let mut concurrent_change = false;
    let (final_state, _) = core.update_state_with_post(
        |state| {
            if account.is_none() || state.authenticated_account_id() != account {
                account_changed = true;
                return (true, false);
            }
            let rev_matches = state.scheme_profile_revision.get() == expected_revision;
            concurrent_change = !rev_matches;
            let overlaid =
                profile_parts::overlay_offer_settings(&state.scheme_sync_settings, &offer_value);
            state.scheme_sync_settings = if rev_matches
                && let Some(local_settings) = local_settings.as_ref()
            {
                merge_applied_local_settings(local_settings, &overlaid)
            } else {
                overlaid
            };
            state.pending_apply = None;
            (false, rev_matches)
        },
        |before, next, (changed, rev_matches)| {
            if changed {
                return Ok(());
            }
            acknowledge(
                core,
                before,
                next,
                cloud_update_at
                    .as_deref()
                    .map(|ts| (&applied_cloud_profile, ts)),
                Some(&offer_value),
                AckKind::Accept,
                rev_matches,
            )
        },
    )?;
    if !account_changed {
        crate::cloud_items::prune_move_aliases_for_settings(
            core,
            final_state.authenticated_account_id(),
            &final_state.scheme_sync_settings,
        );
    }
    let active_scheme = (!account_changed)
        .then_some(offer.active_scheme.as_deref())
        .flatten()
        .filter(|key| final_state.installed_packages.contains_key(*key));
    Ok(json!({
        "active_scheme": active_scheme,
        "settings": effective_offer_settings,
        "skipped": skipped,
        "dirty": final_state.scheme_profile_dirty,
        "was_dirty": was_dirty,
        "revision": final_state.scheme_profile_revision.get(),
        "concurrent_change": concurrent_change,
        "account_changed": account_changed,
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
    let (raw_local, merged, revision, account, was_whole) = {
        let state = core.state();
        let raw_local = export_raw_local_profile_from_state(core, &state)?;
        let merged = merge(
            core.env().platform,
            &raw_local,
            state.last_local_profile.as_ref(),
            state.last_cloud_profile.as_ref(),
            state.upload_whole_profile,
        );
        (
            raw_local,
            merged,
            state.scheme_profile_revision.get(),
            state.authenticated_account_id(),
            state.upload_whole_profile,
        )
    };
    let body = json!({"data": merged});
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
    let mut outcome = AckOutcome {
        dirty: false,
        account_changed: false,
    };
    core.update_state(|state| {
        if state.authenticated_account_id() != Some(account_id) {
            outcome = AckOutcome {
                dirty: state.scheme_profile_dirty,
                account_changed: true,
            };
            return;
        }
        if was_whole {
            state.upload_whole_profile = false;
        }
        state.pending_apply = None;
        if let Some(ts) = updated_at
            .as_deref()
            .map(str::trim)
            .filter(|v| !v.is_empty() && v.len() <= 64)
        {
            state.last_scheme_sync_at = Some(ts.to_owned());
            state.last_cloud_profile = Some(merged.clone());
            state.last_local_profile = Some(raw_local.clone());
        }
        if state.scheme_profile_revision.get() == revision {
            state.scheme_profile_dirty = false;
        }
        outcome = AckOutcome {
            dirty: state.scheme_profile_dirty,
            account_changed: false,
        };
    })?;
    Ok(json!({
        "profile": profile,
        "updateAt": updated_at,
        "dirty": outcome.dirty,
        "account_changed": outcome.account_changed,
    }))
}

pub(crate) async fn fetch_profile_at(core: &Core, api_base: &str) -> Result<Value, CoreError> {
    let response = crate::account::ApiClient::new(core, api_base)
        .request(reqwest::Method::GET, "/api/user/scheme-profile", None)
        .await?;
    let (profile, updated_at) = parse_profile_response(response)?;
    let offer = if profile.is_null() {
        Value::Null
    } else {
        let state = core.state();
        let aliases =
            crate::cloud_items::move_aliases_for_account(core, state.authenticated_account_id());
        let kb_path = crate::cloud_items::known_keyboard_path(core);
        let mut offer = profile_parts::compute_offer(&profile, state.last_cloud_profile.as_ref());
        adjust_aliased_offer_items(
            &mut offer,
            &state.scheme_sync_settings,
            &aliases,
            kb_path.as_deref(),
        );
        offer
    };
    Ok(json!({"profile": profile, "offer": offer, "updateAt": updated_at}))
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
