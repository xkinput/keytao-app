use super::*;
use librime_sys::{rime_get_api, RimeApi, RimeConfig, RimeConfigIterator};
use serde_yaml::Value;
use std::collections::HashSet;
use std::ffi::{CStr, CString};
use std::path::{Path, PathBuf};
use std::sync::atomic::Ordering;

pub(super) fn read_rime_config_locked<T>(
    id: &CStr,
    schema: bool,
    read: impl FnOnce(&mut RimeConfig) -> T,
) -> Option<T> {
    unsafe {
        let api = rime_get_api();
        let open = if schema {
            rime_api_member!(api, schema_open)?
        } else {
            rime_api_member!(api, config_open)?
        };
        let close = rime_api_member!(api, config_close)?;
        let mut config: RimeConfig = std::mem::zeroed();
        if open(id.as_ptr(), &mut config) == 0 {
            return None;
        }
        let value = read(&mut config);
        close(&mut config);
        Some(value)
    }
}

pub(super) fn ascii_switch_disabled_in_config(config: &mut RimeConfig, path: &str) -> Option<bool> {
    if let Some(style) = config_string_locked(config, path) {
        return Some(!matches!(
            style.as_str(),
            "inline_ascii"
                | "commit_code"
                | "commit_text"
                | "clear"
                | "set_ascii_mode"
                | "unset_ascii_mode"
        ));
    }
    unsafe {
        let api = rime_get_api();
        let begin = rime_api_member!(api, config_begin_map)?;
        let end = rime_api_member!(api, config_end)?;
        let mut iterator: RimeConfigIterator = std::mem::zeroed();
        if begin(&mut iterator, config, c"ascii_composer/switch_key".as_ptr()) == 0 {
            return None;
        }
        end(&mut iterator);
        // A schema switch_key map replaces the preset map in ascii_composer.
        Some(true)
    }
}

fn modifier_taps_in_config(config: &mut RimeConfig) -> Option<Vec<u32>> {
    let mut taps = Vec::new();
    for (key, path) in [
        (0xffe3, "ascii_composer/switch_key/Control_L"),
        (0xffe4, "ascii_composer/switch_key/Control_R"),
        (0xffe9, "ascii_composer/switch_key/Alt_L"),
        (0xffea, "ascii_composer/switch_key/Alt_R"),
    ] {
        if !ascii_switch_disabled_in_config(config, path)? {
            taps.push(key);
        }
    }
    Some(taps)
}

pub(super) fn schema_key_policy_locked(schema_id: &str) -> SchemaKeyPolicy {
    let Ok(schema_id) = CString::new(schema_id) else {
        return SchemaKeyPolicy::default();
    };
    read_rime_config_locked(&schema_id, true, |config| {
        let processors = config_string_list_locked(config, "engine/processors");
        let has_chord = processors
            .iter()
            .any(|processor| processor.split('@').next() == Some("chord_composer"));
        let mut shift_space_option_binding = None;
        let (mut shortcuts, paging_symbol_bindings) = if processors
            .iter()
            .any(|processor| processor.split('@').next() == Some("key_binder"))
        {
            schema_binder_shortcuts_locked(config, &mut shift_space_option_binding)
        } else {
            (Vec::new(), Vec::new())
        };
        if processors
            .iter()
            .any(|processor| processor.split('@').next() == Some("lua_processor"))
        {
            // Lua candidate actions declare their keys outside key_binder.
            for path in ["pinned_candidate/hotkey", "candidate_remove/hotkey"] {
                if let Some(key) = config_string_locked(config, path) {
                    shortcuts.extend(SchemaShortcut::parse(&key, "has_menu"));
                }
            }
        }
        let modifier_taps = if processors
            .iter()
            .any(|processor| processor.split('@').next() == Some("ascii_composer"))
        {
            modifier_taps_in_config(config)
                .or_else(|| {
                    read_rime_config_locked(c"default", false, modifier_taps_in_config).flatten()
                })
                .unwrap_or_default()
        } else {
            Vec::new()
        };
        SchemaKeyPolicy {
            chord_composer: has_chord,
            shortcuts,
            paging_symbol_bindings,
            shift_space_option_binding,
            speller_alphabet: config_string_locked(config, "speller/alphabet").unwrap_or_default(),
            modifier_taps,
            ..SchemaKeyPolicy::default()
        }
    })
    .unwrap_or_default()
}

pub(super) fn switcher_hotkeys_locked() -> Vec<SchemaShortcut> {
    read_rime_config_locked(c"default", false, |config| {
        config_optional_string_list_locked(config, "switcher/hotkeys").map(|list| {
            list.iter()
                .filter_map(|key| SchemaShortcut::parse_switcher(key))
                .collect()
        })
    })
    .flatten()
    .unwrap_or_else(switcher_model::default_hotkeys)
}

fn schema_binder_shortcuts_locked(
    config: &mut RimeConfig,
    shift_space_option_binding: &mut Option<(OptionAction, String)>,
) -> (Vec<SchemaShortcut>, Vec<SchemaShortcut>) {
    let mut shortcuts = Vec::new();
    let mut paging_symbol_bindings = Vec::new();
    unsafe {
        let api = rime_get_api();
        let Some(begin) = rime_api_member!(api, config_begin_list) else {
            return (shortcuts, paging_symbol_bindings);
        };
        let Some(next) = rime_api_member!(api, config_next) else {
            return (shortcuts, paging_symbol_bindings);
        };
        let Some(end) = rime_api_member!(api, config_end) else {
            return (shortcuts, paging_symbol_bindings);
        };
        let mut iterator: RimeConfigIterator = std::mem::zeroed();
        if begin(&mut iterator, config, c"key_binder/bindings".as_ptr()) == 0 {
            return (shortcuts, paging_symbol_bindings);
        }
        while next(&mut iterator) != 0 {
            let Some(path) = cstr_to_str(iterator.path) else {
                continue;
            };
            let actions = [
                "send",
                "send_sequence",
                "toggle",
                "set_option",
                "unset_option",
                "select",
            ];
            let action = actions
                .into_iter()
                .find(|name| config_string_locked(config, &format!("{path}/{name}")).is_some());
            let (Some(accept), Some(when)) = (
                config_string_locked(config, &format!("{path}/accept")),
                config_string_locked(config, &format!("{path}/when")),
            ) else {
                continue;
            };
            if action.is_some() {
                paging_symbol_bindings.extend(
                    SchemaShortcut::parse(&accept, "has_menu")
                        .filter(|binding| matches!(binding.key, 0x2b | 0x2d | 0x3d)),
                );
            }
            let shortcut = match action {
                Some("toggle" | "set_option" | "unset_option" | "select") => {
                    SchemaShortcut::parse(&accept, &when)
                }
                Some("send")
                    if config_string_locked(config, &format!("{path}/send")).is_some_and(
                        |target| {
                            matches!(target.as_str(), "Page_Up" | "Page_Down" | "Prior" | "Next")
                        },
                    ) =>
                {
                    SchemaShortcut::parse_candidate_page(&accept, &when)
                }
                // Editing aliases must retain the host's normal shortcuts.
                _ => None,
            };
            shortcuts.extend(shortcut);
            if when == "always"
                && accept.ends_with("+space")
                && SchemaShortcut::parse(&accept, &when).is_some_and(|binding| {
                    (binding.key, binding.modifiers) == (key_policy::XK_SPACE, RIME_MOD_SHIFT)
                })
            {
                // An empty send_sequence also takes precedence over an earlier option action.
                let binding = rime_api_member!(api, config_get_cstring).and_then(|get| {
                    actions.into_iter().find_map(|action| {
                        let key = CString::new(format!("{path}/{action}")).ok()?;
                        cstr_to_str(get(config, key.as_ptr())).map(|target| (action, target))
                    })
                });
                if let Some((action, target)) = binding {
                    *shift_space_option_binding = match action {
                        "toggle" => Some((OptionAction::Toggle, target)),
                        "set_option" => Some((OptionAction::Set, target)),
                        "unset_option" => Some((OptionAction::Unset, target)),
                        _ => None,
                    }
                    .filter(|(_, target)| !target.is_empty() && !target.starts_with('@'));
                }
            }
        }
        end(&mut iterator);

        if let Some((_, target)) = shift_space_option_binding.as_ref() {
            if begin(&mut iterator, config, c"switches".as_ptr()) != 0 {
                while next(&mut iterator) != 0 {
                    let Some(path) = cstr_to_str(iterator.path) else {
                        continue;
                    };
                    let Ok(key) = CString::new(format!("{path}/options")) else {
                        continue;
                    };
                    let mut options = std::mem::zeroed();
                    if begin(&mut options, config, key.as_ptr()) == 0 {
                        continue;
                    }
                    let mut grouped = config_string_locked(config, &format!("{path}/name"))
                        .as_ref()
                        == Some(target);
                    while !grouped && next(&mut options) != 0 {
                        grouped = cstr_to_str(options.path)
                            .and_then(|path| config_string_locked(config, &path))
                            .as_ref()
                            == Some(target);
                    }
                    end(&mut options);
                    if grouped {
                        *shift_space_option_binding = None;
                        break;
                    }
                }
                end(&mut iterator);
            }
        }
    }
    (shortcuts, paging_symbol_bindings)
}

pub(super) fn read_schema_switches_locked(schema_id: &str) -> Vec<SchemaSwitch> {
    try_read_schema_switches_locked(schema_id).unwrap_or_default()
}

pub(super) fn try_read_schema_switches_locked(schema_id: &str) -> Option<Vec<SchemaSwitch>> {
    let schema_id = CString::new(schema_id).ok()?;
    unsafe {
        let api = rime_get_api();
        let schema_open = rime_api_member!(api, schema_open)?;
        let config_close = rime_api_member!(api, config_close)?;
        let config_begin_list = rime_api_member!(api, config_begin_list)?;
        let config_next = rime_api_member!(api, config_next)?;
        let config_end = rime_api_member!(api, config_end)?;

        let mut config: RimeConfig = std::mem::zeroed();
        if schema_open(schema_id.as_ptr(), &mut config) == 0 {
            return None;
        }

        let mut result = Vec::new();
        let switches_key = CString::new("switches").expect("static string has no NUL");
        let mut iterator: RimeConfigIterator = std::mem::zeroed();
        if config_begin_list(&mut iterator, &mut config, switches_key.as_ptr()) != 0 {
            while config_next(&mut iterator) != 0 {
                let Some(path) = cstr_to_str(iterator.path) else {
                    continue;
                };
                let name = config_string_locked(&mut config, &format!("{path}/name"));
                let options = if name.is_some() {
                    Vec::new()
                } else {
                    config_positional_string_list_locked(&mut config, &format!("{path}/options"))
                };
                let states =
                    config_positional_string_list_locked(&mut config, &format!("{path}/states"));
                let reset = config_int_locked(&mut config, &format!("{path}/reset"));
                if name.is_some() || options.iter().any(|option| !option.is_empty()) {
                    result.push(SchemaSwitch {
                        name,
                        options,
                        states,
                        reset,
                    });
                }
            }
            config_end(&mut iterator);
        }
        config_close(&mut config);
        Some(result)
    }
}

pub(crate) fn initialized_user_dir() -> Result<Option<PathBuf>, String> {
    let _rime = rime_api_lock();
    if !*lock_ignore_poison(&RIME_INITIALIZED) {
        return Ok(None);
    }
    let directory = lock_ignore_poison(&RIME_USER_DATA_DIR);
    let (path, expected) = directory
        .as_ref()
        .ok_or("librime user directory is unavailable")?;
    unsafe {
        let api = rime_get_api();
        let get_dir = rime_api_member!(api, get_user_data_dir)
            .ok_or("librime user directory API is unavailable")?;
        let current = get_dir();
        if current.is_null() {
            return Err("librime user directory is unavailable".into());
        }
        if CStr::from_ptr(current).to_bytes() != *expected {
            return Err("librime is initialized for another user directory".into());
        }
    }
    Ok(Some(path.clone()))
}

pub(crate) fn setup_switch_config(control_root: &Path, dirs: &RuntimeDirs) -> Result<(), String> {
    let _rime = rime_api_lock();
    if let Some(current) = initialized_user_dir()? {
        if current != dirs.user_data_dir {
            return Err("librime is initialized for another user directory".into());
        }
        return Ok(());
    }
    setup_resolved_runtime(control_root, dirs, DeployProcess::InProcess)
}

fn switch_request_option(
    switches: &[SchemaSwitch],
    request: &SchemaSwitchRequest,
    name: &str,
) -> Option<bool> {
    let radio_group = switches
        .iter()
        .find(|switch| !switch.options.is_empty() && switch.options.iter().any(|opt| opt == name));
    if let Some(group) = radio_group {
        let has_selected = group
            .options
            .iter()
            .any(|opt| !opt.is_empty() && request.options.get(opt) == Some(&true));
        if !has_selected {
            return None;
        }
    }
    request.options.get(name).copied()
}

pub(crate) fn list_switch_settings(
    control_root: &Path,
    dirs: &RuntimeDirs,
    schema_id: &str,
) -> Result<Vec<SchemaSwitchSetting>, String> {
    let _rime = rime_api_lock();
    let user_dir = &dirs.user_data_dir;
    let user: Value = match std::fs::read(user_dir.join("user.yaml")) {
        Ok(bytes) => serde_yaml::from_slice(&bytes)
            .map_err(|error| format!("read Rime user config: {error}"))?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Value::Null,
        Err(error) => return Err(format!("read Rime user config: {error}")),
    };
    let request_dir = super::schema_root_for(control_root, dirs);
    let request = schema_switch_request::read_at(&request_dir)?;
    let live = schema_switch_request::live_state(control_root, dirs, schema_id, request.generation);
    let pending = request.generation > schema_switch_applied_generation(&request_dir)?;
    let raw_switches = read_schema_switches_locked(schema_id);
    Ok(visible_switch_entries(
        schema_id,
        &raw_switches,
        |name, has_reset| {
            if let Some(value) = live.as_ref().and_then(|state| state.option(name)) {
                return Some(value);
            }
            if has_reset {
                switch_request_option(&raw_switches, &request, name)
            } else {
                pending
                    .then(|| switch_request_option(&raw_switches, &request, name))
                    .flatten()
                    .or_else(|| user.get("var")?.get("option")?.get(name)?.as_bool())
            }
        },
    )
    .into_iter()
    .map(|(_, setting)| setting)
    .collect())
}

pub(crate) fn set_switch_setting(
    control_root: &Path,
    dirs: &RuntimeDirs,
    schema_id: &str,
    switch_name: &str,
    value: usize,
) -> Result<Vec<SchemaSwitchSetting>, String> {
    let raw_switches = {
        let _rime = rime_api_lock();
        read_schema_switches_locked(schema_id)
    };
    let request_dir = super::schema_root_for(control_root, dirs);
    let previous = schema_switch_request::read_at(&request_dir)?;
    let live =
        schema_switch_request::live_state(control_root, dirs, schema_id, previous.generation);
    let user: Value = match std::fs::read(dirs.user_data_dir.join("user.yaml")) {
        Ok(bytes) => serde_yaml::from_slice(&bytes)
            .map_err(|error| format!("read Rime user config: {error}"))?,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Value::Null,
        Err(error) => return Err(format!("read Rime user config: {error}")),
    };
    let pending = previous.generation > schema_switch_applied_generation(&request_dir)?;
    let visible = visible_switch_entries(schema_id, &raw_switches, |name, has_reset| {
        if let Some(value) = live.as_ref().and_then(|state| state.option(name)) {
            return Some(value);
        }
        if has_reset {
            switch_request_option(&raw_switches, &previous, name)
        } else {
            pending
                .then(|| switch_request_option(&raw_switches, &previous, name))
                .flatten()
                .or_else(|| user.get("var")?.get("option")?.get(name)?.as_bool())
        }
    });
    let (raw_index, switch) = visible
        .iter()
        .find(|(_, switch)| switch.name == switch_name)
        .ok_or("Rime switch is unavailable")?;
    let values = crate::switch_option_updates(&raw_switches[*raw_index], switch, value)?;
    // Do not replay an old App preference over a newer F4 change to another switch.
    let carry_forward = previous
        .options
        .into_keys()
        .filter(|name| !name.is_empty())
        .filter_map(|name| {
            let enabled = live.as_ref()?.option(&name)?;
            Some((name, enabled))
        });
    let _ = schema_switch_request::merge(&request_dir, carry_forward.chain(values))?;
    list_switch_settings(control_root, dirs, schema_id)
}

// RimeSetOption changes only the context. Update the IME's shared user
// ConfigData before the next session's Switcher::SetActiveSchema saves it.
pub(super) fn persist_requested_switches_locked(
    schema_id: &str,
    request: &SchemaSwitchRequest,
) -> Result<(), String> {
    let names: HashSet<_> = read_schema_switches_locked(schema_id)
        .into_iter()
        .flat_map(|switch| switch.name.into_iter().chain(switch.options))
        .filter(|name| !name.is_empty())
        .collect();
    let selected_schema = request
        .schema_id
        .as_deref()
        .map(CString::new)
        .transpose()
        .map_err(|_| "invalid Rime schema id")?;
    unsafe {
        let api = rime_get_api();
        let open = rime_api_member!(api, config_open).ok_or("librime config API is unavailable")?;
        let user_open = rime_api_member!(api, user_config_open)
            .ok_or("librime user config API is unavailable")?;
        let close =
            rime_api_member!(api, config_close).ok_or("librime config close API is unavailable")?;
        let set = rime_api_member!(api, config_set_bool)
            .ok_or("librime config bool setter is unavailable")?;
        let set_string = if selected_schema.is_some() {
            Some(
                rime_api_member!(api, config_set_string)
                    .ok_or("librime config string setter is unavailable")?,
            )
        } else {
            None
        };
        let mut config: RimeConfig = std::mem::zeroed();
        if open(c"default".as_ptr(), &mut config) == 0 {
            return Err("cannot open Rime switcher config".into());
        }
        let saved = config_string_list_locked(&mut config, "switcher/save_options");
        close(&mut config);
        let values = request
            .options
            .iter()
            .filter(|(name, _)| names.contains(*name) && saved.contains(name))
            .map(|(name, value)| {
                CString::new(format!("var/option/{name}")).map(|key| (key, *value))
            })
            .collect::<Result<Vec<_>, _>>()
            .map_err(|_| "invalid Rime switch name")?;
        if values.is_empty() && request.schema_id.is_none() {
            return Ok(());
        }
        if user_open(c"user".as_ptr(), &mut config) == 0 {
            return Err("cannot open Rime user config".into());
        }
        // Live switchers can keep ConfigData alive after config_close.
        USER_CONFIG_NEEDS_FLUSH.store(true, Ordering::Relaxed);
        let mut result = values
            .iter()
            .all(|(key, value)| set(&mut config, key.as_ptr(), i32::from(*value)) != 0);
        if let (Some(schema_id), Some(set_string)) = (selected_schema, set_string) {
            result &= set_string(
                &mut config,
                c"var/previously_selected_schema".as_ptr(),
                schema_id.as_ptr(),
            ) != 0;
        }
        let closed = close(&mut config) != 0;
        if !result || !closed {
            return Err("cannot persist IME switch request".into());
        }
    }
    Ok(())
}

pub(super) fn config_string_locked(config: &mut RimeConfig, key: &str) -> Option<String> {
    let key = CString::new(key).ok()?;
    unsafe {
        let api = rime_get_api();
        let get = rime_api_member!(api, config_get_cstring)?;
        cstr_to_str(get(config, key.as_ptr())).filter(|value| !value.is_empty())
    }
}

fn config_int_locked(config: &mut RimeConfig, key: &str) -> Option<i32> {
    let key = CString::new(key).ok()?;
    unsafe {
        let api = rime_get_api();
        let get = rime_api_member!(api, config_get_int)?;
        let mut value = 0;
        (get(config, key.as_ptr(), &mut value) != 0).then_some(value)
    }
}

pub(super) fn config_bool_locked(config: &mut RimeConfig, key: &str) -> Option<bool> {
    let key = CString::new(key).ok()?;
    unsafe {
        let api = rime_get_api();
        let get = rime_api_member!(api, config_get_bool)?;
        let mut value = 0;
        (get(config, key.as_ptr(), &mut value) != 0).then_some(value != 0)
    }
}

fn config_optional_string_list_locked(config: &mut RimeConfig, key: &str) -> Option<Vec<String>> {
    let Ok(key) = CString::new(key) else {
        return None;
    };
    unsafe {
        let api = rime_get_api();
        let begin = rime_api_member!(api, config_begin_list)?;
        let next = rime_api_member!(api, config_next)?;
        let end = rime_api_member!(api, config_end)?;
        let mut iterator: RimeConfigIterator = std::mem::zeroed();
        if begin(&mut iterator, config, key.as_ptr()) == 0 {
            return None;
        }
        let mut values = Vec::new();
        while next(&mut iterator) != 0 {
            if let Some(path) = cstr_to_str(iterator.path) {
                if let Some(value) = config_string_locked(config, &path) {
                    values.push(value);
                }
            }
        }
        end(&mut iterator);
        Some(values)
    }
}

pub(super) fn config_string_list_locked(config: &mut RimeConfig, key: &str) -> Vec<String> {
    config_optional_string_list_locked(config, key).unwrap_or_default()
}

fn config_positional_string_list_locked(config: &mut RimeConfig, key: &str) -> Vec<String> {
    let Ok(key) = CString::new(key) else {
        return Vec::new();
    };
    unsafe {
        let api = rime_get_api();
        let Some(begin) = rime_api_member!(api, config_begin_list) else {
            return Vec::new();
        };
        let Some(next) = rime_api_member!(api, config_next) else {
            return Vec::new();
        };
        let Some(end) = rime_api_member!(api, config_end) else {
            return Vec::new();
        };
        let get = rime_api_member!(api, config_get_cstring);
        let mut iterator: RimeConfigIterator = std::mem::zeroed();
        if begin(&mut iterator, config, key.as_ptr()) == 0 {
            return Vec::new();
        }
        let mut values = Vec::new();
        while next(&mut iterator) != 0 {
            let value = cstr_to_str(iterator.path)
                .and_then(|path| CString::new(path).ok())
                .and_then(|path| get.and_then(|get| cstr_to_str(get(config, path.as_ptr()))))
                .unwrap_or_default();
            values.push(value);
        }
        end(&mut iterator);
        values
    }
}
