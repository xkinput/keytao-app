use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, BTreeSet};

pub(crate) const ACTIVE_SCHEME_KEY: &str = "active_scheme";
pub(crate) const LOOK_KEY: &str = "look";
pub(crate) const HIDDEN_SCHEMES_KEY: &str = "setting:hidden_schemes";
const PACKAGE_PREFIX: &str = "package:";
const SETTING_PREFIX: &str = "setting:";
const ANDROID_PREFIX: &str = "android:";
const IME_UI_PREFIX: &str = "ime_ui:";

pub(crate) fn values_equal(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Number(x), Value::Number(y)) => x.as_f64() == y.as_f64(),
        (Value::Array(x), Value::Array(y)) => {
            x.len() == y.len() && x.iter().zip(y.iter()).all(|(l, r)| values_equal(l, r))
        }
        (Value::Object(x), Value::Object(y)) => {
            x.len() == y.len()
                && x.iter()
                    .all(|(k, v)| y.get(k).is_some_and(|yv| values_equal(v, yv)))
        }
        _ => a == b,
    }
}

pub(crate) fn option_values_equal(a: Option<&Value>, b: Option<&Value>) -> bool {
    match (a, b) {
        (None, None) => true,
        (Some(x), Some(y)) => values_equal(x, y),
        _ => false,
    }
}

fn canonical_hidden_schemes(value: &Value) -> Option<Value> {
    let arr = value.as_array()?;
    let items: BTreeSet<&str> = arr
        .iter()
        .filter_map(Value::as_str)
        .filter(|s| !s.is_empty())
        .collect();
    if items.is_empty() {
        None
    } else {
        Some(json!(items.into_iter().collect::<Vec<_>>()))
    }
}

fn insert_settings_parts(settings: &Map<String, Value>, out: &mut BTreeMap<String, Value>) {
    for (key, value) in settings {
        match key.as_str() {
            "android" => {
                if let Some(android) = value.as_object() {
                    for (leaf, leaf_val) in android {
                        out.insert(format!("{ANDROID_PREFIX}{leaf}"), leaf_val.clone());
                    }
                }
            }
            "ime_ui" => {
                if let Some(ui) = value.as_object() {
                    let mut look = Map::new();
                    for (leaf, leaf_val) in ui {
                        if leaf == "theme_id" || leaf == "theme_adjustments" {
                            look.insert(leaf.clone(), leaf_val.clone());
                        } else {
                            out.insert(format!("{IME_UI_PREFIX}{leaf}"), leaf_val.clone());
                        }
                    }
                    if !look.is_empty() {
                        out.insert(LOOK_KEY.into(), Value::Object(look));
                    }
                }
            }
            "hidden_schemes" => {
                if let Some(hidden) = canonical_hidden_schemes(value) {
                    out.insert(HIDDEN_SCHEMES_KEY.into(), hidden);
                }
            }
            _ => {
                out.insert(format!("{SETTING_PREFIX}{key}"), value.clone());
            }
        }
    }
}

pub(crate) fn parts(profile: &Value) -> BTreeMap<String, Value> {
    let mut out = BTreeMap::new();
    let Some(obj) = profile.as_object() else {
        return out;
    };
    if let Some(active) = obj
        .get("active_scheme")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        out.insert(ACTIVE_SCHEME_KEY.into(), Value::String(active.to_owned()));
    }
    if let Some(packages) = obj.get("packages").and_then(Value::as_array) {
        for pkg in packages {
            if let Some(key) = pkg
                .get("scheme_key")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            {
                out.insert(format!("{PACKAGE_PREFIX}{key}"), pkg.clone());
            }
        }
    }
    if let Some(settings) = obj.get("settings").and_then(Value::as_object) {
        insert_settings_parts(settings, &mut out);
    }
    out
}

pub(crate) fn from_parts(map: &BTreeMap<String, Value>) -> Value {
    let active_scheme = map
        .get(ACTIVE_SCHEME_KEY)
        .and_then(Value::as_str)
        .map(str::to_owned);
    let mut packages = Vec::new();
    let mut settings = Map::new();
    let mut android = Map::new();
    let mut ime_ui = Map::new();

    for (key, value) in map {
        if key == ACTIVE_SCHEME_KEY {
            continue;
        } else if key.starts_with(PACKAGE_PREFIX) {
            packages.push(value.clone());
        } else if key == LOOK_KEY {
            if let Some(look) = value.as_object() {
                for (lk, lv) in look {
                    ime_ui.insert(lk.clone(), lv.clone());
                }
            }
        } else if let Some(leaf) = key.strip_prefix(ANDROID_PREFIX) {
            android.insert(leaf.to_owned(), value.clone());
        } else if let Some(leaf) = key.strip_prefix(IME_UI_PREFIX) {
            ime_ui.insert(leaf.to_owned(), value.clone());
        } else if let Some(setting_key) = key.strip_prefix(SETTING_PREFIX) {
            settings.insert(setting_key.to_owned(), value.clone());
        }
    }
    if !android.is_empty() {
        settings.insert("android".into(), Value::Object(android));
    }
    if !ime_ui.is_empty() {
        settings.insert("ime_ui".into(), Value::Object(ime_ui));
    }
    json!({
        "version": 1,
        "active_scheme": active_scheme,
        "packages": packages,
        "settings": Value::Object(settings),
    })
}

/// Keys present in an offer, including `setting:hidden_schemes` when the offer
/// carries an explicit empty `hidden_schemes: []`.
pub(crate) fn offer_part_keys(offer: &Value) -> BTreeSet<String> {
    let mut keys: BTreeSet<String> = parts(offer).into_keys().collect();
    if offer
        .get("settings")
        .and_then(Value::as_object)
        .is_some_and(|s| s.contains_key("hidden_schemes"))
    {
        keys.insert(HIDDEN_SCHEMES_KEY.into());
    }
    keys
}

/// Three-way merge for upload: for every part across local, base and seen:
/// if local == base (absent counts as a value) -> take seen; else -> take local.
/// Guarantees that the merged active scheme's package is present in packages
/// (from local, else from seen); if neither has it, falls back to local's active scheme.
pub(crate) fn merge_profiles(local: &Value, base: &Value, seen: &Value) -> Value {
    let local_parts = parts(local);
    let base_parts = parts(base);
    let seen_parts = parts(seen);

    let mut all_keys = BTreeSet::new();
    all_keys.extend(local_parts.keys().cloned());
    all_keys.extend(base_parts.keys().cloned());
    all_keys.extend(seen_parts.keys().cloned());

    let mut merged = BTreeMap::new();
    for key in all_keys {
        let l = local_parts.get(&key);
        let b = base_parts.get(&key);
        let chosen = if option_values_equal(l, b) {
            seen_parts.get(&key)
        } else {
            l
        };
        if let Some(value) = chosen {
            merged.insert(key, value.clone());
        }
    }

    if let Some(active) = merged
        .get(ACTIVE_SCHEME_KEY)
        .and_then(Value::as_str)
        .map(str::to_owned)
    {
        let pkg_key = format!("{PACKAGE_PREFIX}{active}");
        if !merged.contains_key(&pkg_key) {
            if let Some(pkg) = local_parts.get(&pkg_key).or_else(|| seen_parts.get(&pkg_key)) {
                merged.insert(pkg_key, pkg.clone());
            } else {
                match local_parts.get(ACTIVE_SCHEME_KEY) {
                    Some(local_active) => {
                        merged.insert(ACTIVE_SCHEME_KEY.into(), local_active.clone());
                        if let Some(la) = local_active.as_str() {
                            let la_pkg = format!("{PACKAGE_PREFIX}{la}");
                            if !merged.contains_key(&la_pkg)
                                && let Some(pkg) =
                                    local_parts.get(&la_pkg).or_else(|| seen_parts.get(&la_pkg))
                            {
                                merged.insert(la_pkg, pkg.clone());
                            }
                        }
                    }
                    None => {
                        merged.remove(ACTIVE_SCHEME_KEY);
                    }
                }
            }
        }
    }

    from_parts(&merged)
}

/// Parts of `cloud` that differ from `seen` (without `seen`: all parts of `cloud`).
/// An emptied `hidden_schemes` appears as `[]`; other parts that vanished do not appear.
pub(crate) fn compute_offer(cloud: &Value, seen: Option<&Value>) -> Value {
    let cloud_parts = parts(cloud);
    let Some(seen) = seen else {
        return from_parts(&cloud_parts);
    };
    let seen_parts = parts(seen);
    let mut offer_parts = BTreeMap::new();
    for (key, value) in &cloud_parts {
        if !option_values_equal(Some(value), seen_parts.get(key)) {
            offer_parts.insert(key.clone(), value.clone());
        }
    }
    if !cloud_parts.contains_key(HIDDEN_SCHEMES_KEY) && seen_parts.contains_key(HIDDEN_SCHEMES_KEY) {
        offer_parts.insert(HIDDEN_SCHEMES_KEY.into(), json!([]));
    }
    from_parts(&offer_parts)
}

/// Base at a clean acknowledgement: raw local export without parts that are
/// neither in the new `seen` nor in the old `base`.
pub(crate) fn filter_base(
    raw_local: &Value,
    new_seen: Option<&Value>,
    old_base: Option<&Value>,
) -> Value {
    let local_parts = parts(raw_local);
    let seen_parts = new_seen.map(parts).unwrap_or_default();
    let old_base_parts = old_base.map(parts).unwrap_or_default();
    let filtered: BTreeMap<String, Value> = local_parts
        .into_iter()
        .filter(|(k, _)| seen_parts.contains_key(k) || old_base_parts.contains_key(k))
        .collect();
    from_parts(&filtered)
}

/// Base on silent first contact after an upgrade from an older App when the
/// cloud has not moved and local state is dirty: the cloud's values for the
/// parts this device has.
pub(crate) fn cloud_base_for_local(raw_local: &Value, cloud: &Value) -> Value {
    let local_parts = parts(raw_local);
    let cloud_parts = parts(cloud);
    let filtered: BTreeMap<String, Value> = cloud_parts
        .into_iter()
        .filter(|(k, _)| local_parts.contains_key(k))
        .collect();
    from_parts(&filtered)
}

/// Add or update one part in `base` from `raw_local`, if `base` exists.
pub(crate) fn put_part_in_base(base: &mut Option<Value>, raw_local: &Value, part_key: &str) {
    let Some(existing) = base.as_ref() else {
        return;
    };
    let mut base_parts = parts(existing);
    let local_parts = parts(raw_local);
    if let Some(value) = local_parts.get(part_key) {
        base_parts.insert(part_key.to_owned(), value.clone());
    }
    *base = Some(from_parts(&base_parts));
}

/// Base update when accepting an offer while an own change is waiting:
/// keep `old_base` for all parts outside the offer, and set only the offer's
/// parts to what the device currently has in `raw_local`.
/// When `old_base` is `None` (whole device must go up), `None` stays `None`.
pub(crate) fn update_base_with_offer(
    old_base: Option<&Value>,
    raw_local: &Value,
    offer: &Value,
) -> Option<Value> {
    let mut base_parts = parts(old_base?);
    let local_parts = parts(raw_local);
    for key in offer_part_keys(offer) {
        if let Some(value) = local_parts.get(&key) {
            base_parts.insert(key, value.clone());
        } else {
            base_parts.remove(&key);
        }
    }
    Some(from_parts(&base_parts))
}

fn settings_parts(raw: &Value) -> BTreeMap<String, Value> {
    let mut map = BTreeMap::new();
    if let Some(obj) = crate::scheme_sync::sanitize_profile_settings(raw).as_object() {
        insert_settings_parts(obj, &mut map);
    }
    map
}

/// Lay the offer's settings over the device's local settings, leaving untouched
/// every part absent from the offer and preserving local-only keys.
pub(crate) fn overlay_offer_settings(local_settings: &Value, offer: &Value) -> Value {
    let mut merged = settings_parts(local_settings);
    let offer_settings = offer.get("settings").unwrap_or(&Value::Null);
    let offer_parts = settings_parts(offer_settings);
    let clear_hidden =
        offer_settings.get("hidden_schemes").is_some() && !offer_parts.contains_key(HIDDEN_SCHEMES_KEY);
    merged.extend(offer_parts);
    if clear_hidden {
        merged.insert(HIDDEN_SCHEMES_KEY.into(), json!([]));
    }
    let mut out = from_parts(&merged)["settings"].clone();
    if !out.is_object() {
        out = json!({});
    }
    if let Some(local_obj) = local_settings.as_object() {
        for key in ["custom_git_schemes", "scheme_library"] {
            if let Some(val) = local_obj.get(key) {
                out[key] = val.clone();
            }
        }
    }
    out
}

/// Reconcile device settings against saved settings using an interrupted accept's offer.
pub(crate) fn reconcile_pending_settings(
    saved: &Value,
    device: &Value,
    offer: &Value,
    base: &mut Option<Value>,
) -> bool {
    let (saved_parts, device_parts) = (settings_parts(saved), settings_parts(device));
    let offer_settings = offer.get("settings").unwrap_or(&Value::Null);
    let offer_parts = settings_parts(offer_settings);
    let offer_has_hidden = offer_settings.get("hidden_schemes").is_some();
    let mut base_parts = base.as_ref().map(parts);
    let (mut base_changed, mut has_own) = (false, false);
    for key in saved_parts.keys().chain(device_parts.keys()).cloned().collect::<BTreeSet<_>>() {
        let (s, d) = (saved_parts.get(&key), device_parts.get(&key));
        if option_values_equal(d, s) {
            continue;
        }
        let offered = offer_parts.contains_key(&key) || (key == HIDDEN_SCHEMES_KEY && offer_has_hidden);
        let o = offer_parts.get(&key);
        let matches_old_look = key == LOOK_KEY
            && matches!((d, o), (Some(Value::Object(dm)), Some(Value::Object(om)))
                if !om.contains_key("theme_adjustments")
                    && option_values_equal(dm.get("theme_id"), om.get("theme_id"))
                    && dm.get("theme_adjustments").and_then(Value::as_object).is_none_or(Map::is_empty));
        if offered && (option_values_equal(d, o) || matches_old_look) {
            if let Some(bp) = base_parts.as_mut() {
                match d {
                    Some(v) => { bp.insert(key, v.clone()); }
                    None => { bp.remove(&key); }
                }
                base_changed = true;
            }
        } else {
            has_own = true;
        }
    }
    if base_changed && let Some(bp) = base_parts {
        *base = Some(from_parts(&bp));
    }
    has_own
}
