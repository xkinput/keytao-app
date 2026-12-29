use crate::key_policy::{self, XK_F4};
use crate::{
    Candidate, DEFAULT_SELECT_KEYS, ImeState, RIME_MOD_ALT, RIME_MOD_CONTROL, RIME_MOD_SHIFT,
    RuntimeDirs, SchemaInfo, SchemaShortcut, SchemaSwitchSetting,
    package_build_ready, runtime_dirs::read_regular_file,
};
use serde::{Deserialize, Serialize};
use std::{borrow::Cow, collections::BTreeMap, fs, path::Path};

pub const SCHEMA_ID: &str = ".keytao_packages";
pub const OPEN_PACKAGE_MENU: u32 = 0x0200_0004;
pub const SWITCHER_HOTKEY_SETTING: &str = "switcherHotkey";
#[cfg(any(target_os = "android", target_os = "ios"))]
pub const MOBILE_PACKAGE_CATALOG: &str = "scheme-packages/.keytao-switcher-packages.json";
const DEFAULT_PAGE_SIZE: usize = 5;
const DEFAULT_HOTKEY_SPECS: [&str; 2] = ["F4", "Control+grave"];

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct CatalogEntry {
    pub display_name: String,
    #[serde(default)]
    pub schemas: Vec<SchemaInfo>,
}

pub fn default_hotkeys() -> Vec<SchemaShortcut> {
    DEFAULT_HOTKEY_SPECS
        .iter()
        .filter_map(|spec| SchemaShortcut::parse_switcher(spec))
        .collect()
}

/// User-configurable override for the desktop package/schema switcher menu hotkey.
///
/// `Schema` (default) follows the active Rime schema's `switcher/hotkeys` (or
/// `[F4, Control+grave]` when unset / on libjd). `Disabled` turns off the hotkey
/// completely so keys like `F4` pass straight through to host applications.
/// `Shortcut` overrides the schema's switcher hotkeys with a single custom chord.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum SwitcherHotkey {
    #[default]
    Schema,
    Disabled,
    Shortcut {
        spec: String,
        shortcut: SchemaShortcut,
    },
}

pub(crate) fn parse_desktop_shortcut_chord(
    value: &str,
    invalid_prefix: &str,
    requirement_message: &str,
) -> Result<(String, SchemaShortcut), String> {
    let parts: Vec<&str> = value.trim().split('+').map(str::trim).collect();
    if parts.is_empty() || parts.iter().any(|part| part.is_empty()) {
        return Err(format!("{invalid_prefix}：{value}"));
    }
    let key_token = *parts.last().unwrap();
    let mut ctrl = false;
    let mut alt = false;
    let mut shift = false;
    for &modifier in &parts[..parts.len() - 1] {
        match modifier.to_ascii_lowercase().as_str() {
            "control" | "ctrl" => ctrl = true,
            "alt" | "mod1" | "option" => alt = true,
            "shift" => shift = true,
            _ => return Err(format!("不支持的修饰键：{modifier}")),
        }
    }
    let mut canonical = String::new();
    if ctrl {
        canonical.push_str("Control+");
    }
    if alt {
        canonical.push_str("Alt+");
    }
    if shift {
        canonical.push_str("Shift+");
    }
    if let Some(num) = key_token
        .strip_prefix(['f', 'F'])
        .and_then(|rest| rest.parse::<u8>().ok())
        .filter(|n| (1..=24).contains(n))
    {
        canonical.push('F');
        canonical.push_str(&num.to_string());
    } else if key_token.len() == 1 && key_token.as_bytes()[0].is_ascii_alphabetic() {
        canonical.push(key_token.as_bytes()[0].to_ascii_lowercase() as char);
    } else {
        canonical.push_str(key_token);
    }
    let shortcut = SchemaShortcut::parse_switcher(&canonical)
        .ok_or_else(|| format!("{invalid_prefix}：{value}"))?;
    let is_function_key = (0xffbe..=0xffd5).contains(&shortcut.key);
    let has_ctrl_or_alt = shortcut.modifiers & (RIME_MOD_CONTROL | RIME_MOD_ALT) != 0;
    let is_shift_safe =
        shortcut.modifiers == RIME_MOD_SHIFT && (shortcut.key == 0x20 || is_function_key);
    if !has_ctrl_or_alt && !is_shift_safe && !is_function_key {
        return Err(requirement_message.into());
    }
    if (shortcut.modifiers == RIME_MOD_CONTROL && shortcut.key == 0x20)
        || (shortcut.modifiers == (RIME_MOD_CONTROL | RIME_MOD_SHIFT)
            && shortcut.key == key_policy::XK_ESCAPE)
        || (shortcut.modifiers == (RIME_MOD_CONTROL | RIME_MOD_ALT)
            && shortcut.key == key_policy::XK_DELETE)
        || (shortcut.modifiers & RIME_MOD_ALT != 0
            && matches!(
                shortcut.key,
                XK_F4 | key_policy::XK_TAB | key_policy::XK_ESCAPE | 0x20
            ))
    {
        return Err("不支持系统保留快捷键".into());
    }
    Ok((canonical, shortcut))
}

impl SwitcherHotkey {
    pub fn parse(value: &str) -> Result<Self, String> {
        let trimmed = value.trim();
        if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("schema") {
            return Ok(Self::Schema);
        }
        if matches!(
            trimmed.to_ascii_lowercase().as_str(),
            "disabled" | "off" | "none"
        ) {
            return Ok(Self::Disabled);
        }
        let (spec, shortcut) = parse_desktop_shortcut_chord(
            trimmed,
            "无效的方案选单快捷键设置",
            "方案选单快捷键需包含 Ctrl / Alt、Shift+空格 或功能键 F1-F24",
        )?;
        Ok(Self::Shortcut { spec, shortcut })
    }

    pub fn from_setting(value: &str) -> Self {
        Self::parse(value).unwrap_or_default()
    }

    pub fn as_setting(&self) -> Cow<'_, str> {
        match self {
            Self::Schema => Cow::Borrowed("schema"),
            Self::Disabled => Cow::Borrowed("disabled"),
            Self::Shortcut { spec, .. } => Cow::Borrowed(spec.as_str()),
        }
    }

    pub fn is_schema(&self) -> bool {
        matches!(self, Self::Schema)
    }

    pub fn effective_hotkeys(&self, schema_hotkeys: &[SchemaShortcut]) -> Vec<SchemaShortcut> {
        match self {
            Self::Schema => schema_hotkeys.to_vec(),
            Self::Disabled => Vec::new(),
            Self::Shortcut { shortcut, .. } => vec![*shortcut],
        }
    }

    pub fn apply_to_state(&self, state: &mut ImeState) {
        match self {
            Self::Schema => {}
            Self::Disabled => {
                state.schema_shortcuts.retain(|s| !s.is_switcher());
            }
            Self::Shortcut { shortcut, .. } => {
                state.schema_shortcuts.retain(|s| !s.is_switcher());
                state.schema_shortcuts.push(*shortcut);
            }
        }
    }
}

pub fn read_switcher_hotkey(root: &Path) -> SwitcherHotkey {
    read_regular_file(&root.join(crate::english_mode::SETTINGS_FILE))
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .and_then(|value| {
            value
                .get(SWITCHER_HOTKEY_SETTING)
                .and_then(|v| v.as_str())
                .map(SwitcherHotkey::from_setting)
        })
        .unwrap_or_default()
}

/// Preserve unrelated settings in `keytao-ime.json` and remove `switcherHotkey`
/// when set back to `Schema`.
pub fn write_switcher_hotkey(root: &Path, key: &SwitcherHotkey) -> Result<String, String> {
    let setting = key.as_setting().into_owned();
    crate::english_mode::update_ime_settings_json(root, "switcher hotkey settings", |object| {
        if key.is_schema() {
            object.remove(SWITCHER_HOTKEY_SETTING);
        } else {
            object.insert(SWITCHER_HOTKEY_SETTING.into(), serde_json::json!(setting));
        }
    })?;
    Ok(setting)
}

/// Check for conflicts against active AI / voice shortcuts and write
/// `switcherHotkey` under the same `keytao-ime.json` lock.
pub fn write_switcher_hotkey_checked(
    root: &Path,
    key: &SwitcherHotkey,
    platform: crate::ai_shortcuts::AiShortcutPlatform,
    voice_supported: bool,
) -> Result<String, String> {
    let setting = key.as_setting().into_owned();
    crate::english_mode::try_update_ime_settings_json(
        root,
        "switcher hotkey settings",
        |object| {
            if let SwitcherHotkey::Shortcut { shortcut, .. } = key {
                crate::ai_shortcuts::check_shortcut_conflict_in_object(
                    root,
                    object,
                    platform,
                    *shortcut,
                    voice_supported,
                )?;
            }
            if key.is_schema() {
                object.remove(SWITCHER_HOTKEY_SETTING);
            } else {
                object.insert(SWITCHER_HOTKEY_SETTING.into(), serde_json::json!(setting));
            }
            Ok(setting.clone())
        },
    )
}

fn yaml_switcher_hotkeys(doc: &serde_yaml::Value) -> Option<Vec<String>> {
    let seq = doc
        .get("switcher")
        .and_then(|v| v.get("hotkeys"))
        .and_then(serde_yaml::Value::as_sequence)
        .or_else(|| {
            doc.get("patch")
                .and_then(|v| v.get("switcher/hotkeys"))
                .and_then(serde_yaml::Value::as_sequence)
        })
        .or_else(|| {
            doc.get("patch")
                .and_then(|v| v.get("switcher"))
                .and_then(|v| v.get("hotkeys"))
                .and_then(serde_yaml::Value::as_sequence)
        })?;
    Some(
        seq.iter()
            .filter_map(|v| v.as_str().map(|s| s.trim().to_string()))
            .filter(|s| !s.is_empty())
            .collect(),
    )
}

/// Read the active schema's `switcher/hotkeys` from compiled `build/default.yaml`
/// (falling back to `default.custom.yaml`, `default.yaml`, and finally the
/// built-in default `[F4, Control+grave]`). An explicit empty `[]` returns `[]`.
pub fn read_schema_switcher_hotkeys(root: &Path) -> Vec<String> {
    if !crate::engine_choice::preferred(root).is_rime() {
        return DEFAULT_HOTKEY_SPECS.iter().map(|s| (*s).to_string()).collect();
    }
    let Ok(dirs) = RuntimeDirs::resolve(root, root) else {
        return DEFAULT_HOTKEY_SPECS.iter().map(|s| (*s).to_string()).collect();
    };
    let candidates = [
        dirs.staging_dir.join("default.yaml"),
        dirs.prebuilt_data_dir.join("default.yaml"),
        dirs.user_data_dir.join("default.custom.yaml"),
        dirs.user_data_dir.join("default.yaml"),
        dirs.shared_data_dir.join("default.yaml"),
    ];
    for path in candidates {
        let Some(bytes) = read_regular_file(&path) else {
            continue;
        };
        let Ok(doc) = serde_yaml::from_slice::<serde_yaml::Value>(&bytes) else {
            continue;
        };
        if let Some(hotkeys) = yaml_switcher_hotkeys(&doc) {
            return hotkeys;
        }
    }
    DEFAULT_HOTKEY_SPECS.iter().map(|s| (*s).to_string()).collect()
}

#[derive(Clone, Debug, Serialize)]
pub struct Package {
    pub package_key: String,
    pub display_name: String,
    pub active: bool,
    pub ready: bool,
    pub schemas: Vec<SchemaInfo>,
}

pub fn packages(
    root: &Path,
    shared: &Path,
    installed: impl IntoIterator<Item = (String, String)>,
) -> Vec<Package> {
    packages_in_store(root, shared, None, installed)
}

pub fn packages_in_store(
    root: &Path,
    shared: &Path,
    data_root: Option<&Path>,
    installed: impl IntoIterator<Item = (String, String)>,
) -> Vec<Package> {
    collect_packages(root, shared, data_root, installed, |dirs| {
        package_build_ready(root, dirs)
    })
}

pub(crate) fn mobile_packages(root: &Path, shared: &Path, libjd_active: bool) -> Vec<Package> {
    // Reading the last build is enough for display. Selection validates current inputs.
    let mut packages = collect_packages(
        root,
        shared,
        None,
        ime_packages(root, shared),
        crate::isolated_deploy::has_published_package_build,
    );
    if libjd_active {
        packages.retain(|package| crate::runtime_libjd::package_libjd_ready(root, Some(&package.package_key)));
    }
    packages
}

fn collect_packages(
    root: &Path,
    shared: &Path,
    data_root: Option<&Path>,
    installed: impl IntoIterator<Item = (String, String)>,
    build_ready: impl Fn(&RuntimeDirs) -> bool,
) -> Vec<Package> {
    if RuntimeDirs::needs_migration(root) {
        return Vec::new();
    }
    let active_key = RuntimeDirs::active_package_key(root);
    let catalog_schemas = catalog_schema_fallbacks(root);
    installed
        .into_iter()
        .map(|(package_key, display_name)| {
            let active = active_key.as_ref() == Some(&package_key);
            let dirs = data_root
                .and_then(|data| RuntimeDirs::for_package_in_store(root, shared, data, &package_key))
                .or_else(|| RuntimeDirs::for_package(root, shared, &package_key));
            let ready = crate::runtime_libjd::package_libjd_ready_in_store(root, data_root, Some(&package_key))
                || dirs.as_ref().is_some_and(&build_ready);
            let mut schemas =
                crate::package_switchable_schemas(root, shared, data_root, &package_key);
            if schemas.is_empty() {
                if let Some(fallback) = catalog_schemas.get(&package_key) {
                    schemas = fallback.clone();
                }
            }
            if !active && package_key != "easy_en" {
                schemas.retain(|schema| schema.id != "easy_en");
            }
            Package {
                active,
                package_key,
                display_name,
                ready,
                schemas,
            }
        })
        .collect()
}

fn catalog_schema_fallbacks(root: &Path) -> BTreeMap<String, Vec<SchemaInfo>> {
    #[cfg(any(target_os = "android", target_os = "ios"))]
    if let Some(bytes) = read_regular_file(&root.join(MOBILE_PACKAGE_CATALOG)) {
        if let Ok(catalog) = serde_json::from_slice::<BTreeMap<String, CatalogEntry>>(&bytes) {
            return catalog
                .into_iter()
                .map(|(key, entry)| (key, entry.schemas))
                .collect();
        }
    }
    let _ = root;
    BTreeMap::new()
}

pub fn default_package_name(key: &str) -> &str {
    match key.strip_prefix("builtin/").unwrap_or(key) {
        "keytao" => "键道6",
        "xmjd" => "星猫键道",
        "xmjd-feiding" => "星猫键道（非顶功）",
        "txjx" => "天行键",
        "keydo" => "键道·我流",
        "snow_jiandao" => "冰雪键道",
        "easy_en" => "Easy English",
        "wanxiang" => "万象拼音",
        "rime_ice" => "雾凇拼音",
        "rime_mint" => "薄荷拼音",
        "rime_frost" => "白霜拼音",
        "triple_pinyin_lssp" => "李氏三拼",
        "kagiroi" => "カギロイ",
        "jaroomaji" => "日本語ローマ字",
        "bopomofo" => "注音",
        _ => key,
    }
}

pub fn has_deployed_builtin(root: &Path, shared: &Path) -> bool {
    RuntimeDirs::for_package(root, shared, "builtin/keytao").is_some_and(|dirs| {
        dirs.shared_data_dir.join("default.yaml").is_file()
            && crate::isolated_deploy::has_published_package_build(&dirs)
    })
}

fn ime_packages(root: &Path, shared: &Path) -> BTreeMap<String, String> {
    let mut installed = installed_packages(root);
    if has_deployed_builtin(root, shared) {
        installed.entry("builtin/keytao".into())
            .or_insert_with(|| default_package_name("builtin/keytao").into());
    }
    installed
}

fn installed_packages(root: &Path) -> BTreeMap<String, String> {
    #[cfg(any(target_os = "android", target_os = "ios"))]
    if let Some(bytes) = read_regular_file(&root.join(MOBILE_PACKAGE_CATALOG)) {
        if let Ok(mut catalog) = serde_json::from_slice::<BTreeMap<String, CatalogEntry>>(&bytes) {
            catalog.retain(|key, _| RuntimeDirs::isolated_user_data_dir(root, key).is_some());
            return catalog
                .into_iter()
                .map(|(key, entry)| (key, entry.display_name))
                .collect();
        }
        if let Ok(mut catalog) = serde_json::from_slice::<BTreeMap<String, String>>(&bytes) {
            catalog.retain(|key, _| RuntimeDirs::isolated_user_data_dir(root, key).is_some());
            return catalog;
        }
    }
    let mut installed = BTreeMap::new();
    for store in RuntimeDirs::package_stores(root) {
        for namespace in ["cloud", "local", "addons"] {
            let directory = store.join(namespace);
            if !fs::symlink_metadata(&directory).is_ok_and(|meta| meta.is_dir()) {
                continue;
            }
            let Ok(entries) = fs::read_dir(directory) else {
                continue;
            };
            for entry in entries.flatten() {
                let Ok(key) = entry.file_name().into_string() else {
                    continue;
                };
                if !entry.file_type().is_ok_and(|kind| kind.is_dir())
                    || RuntimeDirs::isolated_user_data_dir(root, &key).is_none()
                {
                    continue;
                }
                let metadata = read_regular_file(&entry.path().join("package.json"));
                if metadata.is_none()
                    && !fs::symlink_metadata(entry.path().join("files"))
                        .is_ok_and(|meta| meta.is_dir())
                {
                    continue;
                }
                let name = metadata
                    .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
                    .and_then(|value| value["display_name"].as_str().map(str::to_owned))
                    .filter(|name| !name.trim().is_empty());
                if let Some(name) = name {
                    installed.insert(key, name);
                } else {
                    installed
                        .entry(key.clone())
                        .or_insert_with(|| default_package_name(&key).into());
                }
            }
        }
    }
    if let Some(active) =
        RuntimeDirs::active_package_key(root).filter(|key| key.starts_with("builtin/"))
    {
        installed
            .entry(active.clone())
            .or_insert_with(|| default_package_name(&active).into());
    }
    installed
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Decision {
    Stay,
    Close,
    SelectActiveSchema(String),
    SwitchPackage {
        package_key: String,
        schema_id: Option<String>,
    },
    ToggleSwitch {
        name: String,
        next_value: usize,
    },
    Pass,
}

#[derive(Clone, Debug)]
enum Entry {
    ActiveSchema {
        schema_id: String,
        text: String,
    },
    InactiveSchema {
        package_key: String,
        schema_id: Option<String>,
        text: String,
        ready: bool,
    },
    Switch {
        name: String,
        next_value: usize,
        text: String,
    },
    FoldedSwitches(String),
}

impl Entry {
    fn candidate(&self) -> Candidate {
        let text = match self {
            Self::ActiveSchema { text, .. }
            | Self::Switch { text, .. }
            | Self::FoldedSwitches(text) => text.clone(),
            Self::InactiveSchema { text, ready, .. } => {
                if *ready {
                    text.clone()
                } else {
                    format!("{text} 未部署")
                }
            }
        };
        Candidate {
            text,
            comment: None,
            ..Candidate::default()
        }
    }
}

pub(crate) struct Menu {
    entries: Vec<Entry>,
    folded_switches: Vec<Entry>,
    active_schema_id: String,
    highlighted: usize,
    page_size: usize,
    ascii_mode: bool,
    schema_name: String,
    hotkeys: Vec<SchemaShortcut>,
    ai_shortcuts: Vec<SchemaShortcut>,
    ai_bindings: Vec<crate::ai_shortcuts::ActiveAiBinding>,
    voice_shortcut: Option<SchemaShortcut>,
}

impl Menu {
    pub(crate) fn load(
        root: &Path,
        shared: &Path,
        state: ImeState,
        active_schemas: Vec<SchemaInfo>,
        active_switches: Vec<SchemaSwitchSetting>,
        libjd_active: bool,
    ) -> Option<Self> {
        let page_size = configured_page_size(root);
        Self::open(
            !RuntimeDirs::needs_migration(root),
            state,
            active_schemas,
            active_switches,
            page_size,
            || {
                let mut packages = packages(root, shared, ime_packages(root, shared));
                if libjd_active {
                    packages.retain(|package| crate::runtime_libjd::package_libjd_ready(root, Some(&package.package_key)));
                }
                packages
            },
        )
    }

    fn open(
        enabled: bool,
        state: ImeState,
        active_schemas: Vec<SchemaInfo>,
        active_switches: Vec<SchemaSwitchSetting>,
        page_size: usize,
        load_packages: impl FnOnce() -> Vec<Package>,
    ) -> Option<Self> {
        if !enabled || state.schema_id.is_empty() {
            return None;
        }
        let packages = load_packages();

        let active_package_name = packages
            .iter()
            .find(|pkg| pkg.active)
            .map(|pkg| pkg.display_name.clone())
            .unwrap_or_default();
        let mut effective_active_schemas = if !active_schemas.is_empty() {
            active_schemas
        } else {
            packages
                .iter()
                .find(|pkg| pkg.active)
                .map(|pkg| pkg.schemas.clone())
                .unwrap_or_default()
        };
        if let Some(index) = effective_active_schemas
            .iter()
            .position(|schema| schema.id == state.schema_id)
        {
            effective_active_schemas[..=index].rotate_right(1);
        } else {
            effective_active_schemas.insert(
                0,
                SchemaInfo {
                    id: state.schema_id.clone(),
                    name: if state.schema_name.is_empty() {
                        state.schema_id.clone()
                    } else {
                        state.schema_name.clone()
                    },
                },
            );
        }

        #[derive(Clone)]
        struct RawSchema {
            active_pkg: bool,
            package_key: String,
            package_name: String,
            schema_id: Option<String>,
            name: String,
            ready: bool,
        }

        let mut raw_schemas = Vec::new();
        // The runtime also exposes Easy English inside each Chinese package for
        // temporary language switching. An explicit menu pick activates its own package.
        let standalone_english = packages.iter().any(|pkg| {
            !pkg.active && pkg.ready && pkg.package_key == "easy_en"
        });
        for schema in effective_active_schemas {
            if standalone_english && schema.id == "easy_en" {
                continue;
            }
            raw_schemas.push(RawSchema {
                active_pkg: true,
                package_key: String::new(),
                package_name: active_package_name.clone(),
                schema_id: Some(schema.id),
                name: schema.name,
                ready: true,
            });
        }
        for pkg in packages.into_iter().filter(|pkg| !pkg.active) {
            if pkg.schemas.is_empty() {
                raw_schemas.push(RawSchema {
                    active_pkg: false,
                    package_key: pkg.package_key,
                    package_name: pkg.display_name.clone(),
                    schema_id: None,
                    name: pkg.display_name,
                    ready: pkg.ready,
                });
            } else {
                for schema in pkg.schemas {
                    raw_schemas.push(RawSchema {
                        active_pkg: false,
                        package_key: pkg.package_key.clone(),
                        package_name: pkg.display_name.clone(),
                        schema_id: Some(schema.id),
                        name: schema.name,
                        ready: pkg.ready,
                    });
                }
            }
        }

        if standalone_english && state.schema_id == "easy_en" {
            if let Some(index) = raw_schemas.iter().position(|item| item.package_key == "easy_en") {
                raw_schemas[..=index].rotate_right(1);
            }
        }
        let mut name_counts = BTreeMap::<String, usize>::new();
        for item in &raw_schemas {
            *name_counts.entry(item.name.clone()).or_default() += 1;
        }

        let mut entries = Vec::new();
        for item in raw_schemas {
            let duplicate = name_counts.get(&item.name).copied().unwrap_or(0) > 1;
            let text = if duplicate
                && !item.package_name.is_empty()
                && item.package_name != item.name
            {
                format!("{}（{}）", item.name, item.package_name)
            } else {
                item.name
            };
            if item.active_pkg {
                entries.push(Entry::ActiveSchema {
                    schema_id: item.schema_id.unwrap_or_default(),
                    text,
                });
            } else {
                entries.push(Entry::InactiveSchema {
                    package_key: item.package_key,
                    schema_id: item.schema_id,
                    text,
                    ready: item.ready,
                });
            }
        }

        let mut switches = Vec::new();
        let mut labels = Vec::new();
        for switch in active_switches {
            if switch.states.is_empty()
                || (!switch.options.is_empty() && switch.value >= switch.states.len())
            {
                continue;
            }
            if switch.options.is_empty() {
                let current_label = switch
                    .states
                    .get(switch.value)
                    .map(String::as_str)
                    .unwrap_or("");
                if !current_label.is_empty() {
                    labels.push(current_label.to_owned());
                }
                let next_value = usize::from(switch.value == 0);
                let next_label = switch
                    .states
                    .get(next_value)
                    .map(String::as_str)
                    .unwrap_or("");
                switches.push(Entry::Switch {
                    name: switch.name,
                    next_value,
                    text: format!("{current_label} → {next_label}"),
                });
            } else {
                labels.push(switch.states[switch.value].clone());
                for (next_value, label) in switch.states.into_iter().enumerate() {
                    switches.push(Entry::Switch {
                        name: switch.name.clone(),
                        next_value,
                        text: if next_value == switch.value {
                            format!("{label} ✓")
                        } else {
                            label
                        },
                    });
                }
            }
        }
        let folded_switches = if labels.len() > 1 {
            entries.insert(1, Entry::FoldedSwitches(labels.join("／")));
            switches
        } else {
            entries.splice(1..1, switches);
            Vec::new()
        };
        let page_size = page_size.clamp(1, DEFAULT_SELECT_KEYS.len());
        Some(Self {
            entries,
            folded_switches,
            active_schema_id: state.schema_id,
            highlighted: 0,
            page_size,
            ascii_mode: state.ascii_mode,
            schema_name: state.schema_name,
            hotkeys: state
                .schema_shortcuts
                .into_iter()
                .filter(|key| key.is_switcher())
                .collect(),
            ai_shortcuts: state.ai_shortcuts,
            ai_bindings: state.ai_bindings,
            voice_shortcut: state.voice_shortcut,
        })
    }

    pub(crate) fn state(&self) -> ImeState {
        let page = self.highlighted / self.page_size;
        let candidates = self.entries[page * self.page_size..]
            .iter()
            .take(self.page_size)
            .map(Entry::candidate)
            .collect();
        ImeState {
            candidates,
            highlighted_candidate_index: self.highlighted % self.page_size,
            page_size: self.page_size,
            page,
            is_last_page: (page + 1) * self.page_size >= self.entries.len(),
            select_keys: Some(DEFAULT_SELECT_KEYS[..self.page_size].into()),
            schema_id: SCHEMA_ID.into(),
            schema_name: self.schema_name.clone(),
            ascii_mode: self.ascii_mode,
            schema_shortcuts: self.hotkeys.clone(),
            ai_shortcuts: self.ai_shortcuts.clone(),
            ai_bindings: self.ai_bindings.clone(),
            voice_shortcut: self.voice_shortcut,
            ..ImeState::empty()
        }
    }

    pub(crate) fn candidates(&self, limit: usize) -> Vec<Candidate> {
        self.entries
            .iter()
            .take(limit)
            .map(Entry::candidate)
            .collect()
    }

    pub(crate) fn page_index(&self, index: usize) -> Option<usize> {
        (index < self.page_size)
            .then_some(self.highlighted / self.page_size * self.page_size + index)
            .filter(|&index| index < self.entries.len())
    }

    pub(crate) fn highlight(&mut self, index: usize) {
        if let Some(index) = self.page_index(index) {
            self.highlighted = index;
        }
    }

    pub(crate) fn change_page(&mut self, backward: bool) {
        let page = self.highlighted / self.page_size;
        if backward && page > 0 {
            self.highlighted = (page - 1) * self.page_size;
        } else if !backward && (page + 1) * self.page_size < self.entries.len() {
            self.highlighted = (page + 1) * self.page_size;
        }
    }

    pub(crate) fn select(&mut self, index: usize) -> Decision {
        if index < 2 && !self.folded_switches.is_empty() {
            self.entries.splice(1..2, self.folded_switches.drain(..));
            self.highlighted = index;
            return Decision::Stay;
        }
        match self.entries.get(index) {
            Some(Entry::ActiveSchema { schema_id, .. }) => {
                if schema_id.is_empty() || schema_id == &self.active_schema_id {
                    Decision::Close
                } else {
                    Decision::SelectActiveSchema(schema_id.clone())
                }
            }
            Some(Entry::InactiveSchema {
                package_key,
                schema_id,
                ready: true,
                ..
            }) => Decision::SwitchPackage {
                package_key: package_key.clone(),
                schema_id: schema_id.clone().filter(|id| !id.is_empty()),
            },
            Some(Entry::Switch {
                name,
                next_value,
                ..
            }) => Decision::ToggleSwitch {
                name: name.clone(),
                next_value: *next_value,
            },
            _ => Decision::Stay,
        }
    }

    pub(crate) fn key(&mut self, key: u32, mask: u32) -> Decision {
        use CandidateArrowAction::*;
        use key_policy::*;
        if (key == OPEN_PACKAGE_MENU && rime_modifier_mask(mask) == 0)
            || self.hotkeys.iter().any(|hotkey| hotkey.matches_switcher(key, mask))
        {
            self.highlighted = (self.highlighted + 1) % self.entries.len();
            return Decision::Stay;
        }
        if matches!(key, 0xffe1..=0xffe4 | 0xffe9..=0xffec) {
            return Decision::Stay;
        }
        if key == 0xffe5 {
            return Decision::Pass;
        }
        if mask & RIME_RELEASE_MASK != 0 {
            return Decision::Stay;
        }
        if rime_modifier_mask(mask) != 0 {
            return Decision::Pass;
        }
        let arrow = CandidateArrowAction::from_keycode(key).or(match key {
            XK_UP | XK_LEFT => Some(PreviousCandidate),
            XK_DOWN | XK_RIGHT => Some(NextCandidate),
            XK_PAGE_UP => Some(PreviousPage),
            XK_PAGE_DOWN => Some(NextPage),
            _ => None,
        });
        if let Some(arrow) = arrow {
            match arrow {
                PreviousCandidate => self.highlighted = self.highlighted.saturating_sub(1),
                NextCandidate => {
                    self.highlighted = (self.highlighted + 1).min(self.entries.len() - 1)
                }
                PreviousPage => self.change_page(true),
                NextPage => self.change_page(false),
            }
            return Decision::Stay;
        }
        let max_digit = 0x30 + self.page_size.min(9) as u32;
        match key {
            XK_ESCAPE | XK_BACK_SPACE => Decision::Close,
            XK_RETURN | XK_KP_ENTER | XK_SPACE => self.select(self.highlighted),
            digit if (0x31..=max_digit).contains(&digit) => self
                .page_index((digit - 0x31) as usize)
                .map_or(Decision::Stay, |index| self.select(index)),
            0x30..=0x39 => Decision::Stay,
            _ => Decision::Pass,
        }
    }
}

fn configured_page_size(root: &Path) -> usize {
    read_regular_file(&root.join(crate::english_mode::SETTINGS_FILE))
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .and_then(|settings| settings["candidatePageSize"].as_u64())
        .filter(|size| (1..=10).contains(size))
        .map(|size| size as usize)
        .unwrap_or(DEFAULT_PAGE_SIZE)
}

#[cfg(test)]
mod tests {
    use super::*;
    use key_policy::{RIME_RELEASE_MASK, XK_ESCAPE, XK_PAGE_DOWN, XK_PAGE_UP, XK_RETURN};

    #[test]
    fn current_schema_and_folded_switches_precede_other_schemas() {
        let mut menu = Menu::open(
            true,
            ImeState {
                schema_id: "xmjd6".into(),
                schema_shortcuts: default_hotkeys(),
                ..ImeState::empty()
            },
            vec![
                SchemaInfo {
                    id: "easy_en".into(),
                    name: "English".into(),
                },
                SchemaInfo {
                    id: "xmjd6".into(),
                    name: "🌟🐈".into(),
                },
            ],
            vec![
                SchemaSwitchSetting {
                    schema_id: "xmjd6".into(),
                    name: "ascii_mode".into(),
                    states: vec!["中文".into(), "西文".into()],
                    value: 0,
                    options: Vec::new(),
                    title: "中英文".into(),
                    toggle: false,
                },
                SchemaSwitchSetting {
                    schema_id: "xmjd6".into(),
                    name: "full_shape".into(),
                    states: vec!["半角".into(), "全角".into()],
                    value: 1,
                    options: Vec::new(),
                    title: "全半角".into(),
                    toggle: false,
                },
            ],
            DEFAULT_PAGE_SIZE,
            || {
                vec![
                    Package {
                        package_key: "xmjd".into(),
                        display_name: "星猫键道".into(),
                        active: true,
                        ready: true,
                        schemas: Vec::new(),
                    },
                    Package {
                        package_key: "easy_en".into(),
                        display_name: "Easy English".into(),
                        active: false,
                        ready: true,
                        schemas: vec![SchemaInfo {
                            id: "easy_en".into(),
                            name: "English".into(),
                        }],
                    },
                    Package {
                        package_key: "rime_ice".into(),
                        display_name: "雾凇拼音".into(),
                        active: false,
                        ready: false,
                        schemas: vec![SchemaInfo {
                            id: "rime_ice".into(),
                            name: "雾凇拼音".into(),
                        }],
                    },
                    Package {
                        package_key: "keytao".into(),
                        display_name: "键道6".into(),
                        active: false,
                        ready: true,
                        schemas: vec![
                            SchemaInfo {
                                id: "keytao".into(),
                                name: "键道6".into(),
                            },
                            SchemaInfo {
                                id: "keytao-dz".into(),
                                name: "键道6单字".into(),
                            },
                        ],
                    },
                ]
            },
        )
        .unwrap();

        let first = menu.state();
        assert_eq!(first.schema_id, SCHEMA_ID);
        assert_eq!(
            first
                .candidates
                .iter()
                .map(|c| c.text.as_str())
                .collect::<Vec<_>>(),
            ["🌟🐈", "中文／全角", "English", "雾凇拼音 未部署", "键道6"]
        );
        assert_eq!(first.page, 0);
        assert_eq!(first.highlighted_candidate_index, 0);
        assert!(!first.is_last_page);
        assert_eq!(menu.key(XK_F4, 0), Decision::Stay);
        assert_eq!(menu.state().highlighted_candidate_index, 1);
        assert_eq!(menu.key(b'`'.into(), RIME_MOD_CONTROL), Decision::Stay);
        assert_eq!(menu.state().highlighted_candidate_index, 2);
        assert_eq!(
            menu.key(b'3'.into(), 0),
            Decision::SwitchPackage {
                package_key: "easy_en".into(),
                schema_id: Some("easy_en".into()),
            }
        );
        assert_eq!(menu.key(b'4'.into(), 0), Decision::Stay);
        assert_eq!(menu.key(XK_PAGE_DOWN, 0), Decision::Stay);
        let second = menu.state();
        assert_eq!(second.page, 1);
        assert!(second.is_last_page);
        assert_eq!(second.candidates[0].text, "键道6单字");
        assert_eq!(
            menu.key(XK_RETURN, 0),
            Decision::SwitchPackage {
                package_key: "keytao".into(),
                schema_id: Some("keytao-dz".into()),
            }
        );
        assert_eq!(menu.key(XK_PAGE_UP, 0), Decision::Stay);
        assert_eq!(menu.key(b'2'.into(), 0), Decision::Stay);
        let unfolded = menu.state();
        assert_eq!(unfolded.highlighted_candidate_index, 1);
        assert_eq!(
            unfolded
                .candidates
                .iter()
                .map(|c| c.text.as_str())
                .collect::<Vec<_>>(),
            ["🌟🐈", "中文 → 西文", "全角 → 半角", "English", "雾凇拼音 未部署"]
        );
        assert_eq!(
            menu.key(XK_RETURN, 0),
            Decision::ToggleSwitch {
                name: "ascii_mode".into(),
                next_value: 1,
            }
        );
        assert_eq!(menu.key(XK_ESCAPE, 0), Decision::Close);
    }

    #[test]
    fn single_switch_is_directly_selectable_without_managed_packages() {
        let mut menu = Menu::open(
            true,
            ImeState {
                schema_id: "imported".into(),
                schema_name: "Imported".into(),
                ascii_mode: true,
                ..ImeState::empty()
            },
            Vec::new(),
            vec![SchemaSwitchSetting {
                schema_id: "imported".into(),
                name: "ascii_mode".into(),
                states: vec!["中文".into(), "西文".into()],
                value: 1,
                options: Vec::new(),
                title: "中英文".into(),
                toggle: false,
            }],
            DEFAULT_PAGE_SIZE,
            Vec::new,
        )
        .unwrap();
        let state = menu.state();
        assert!(state.ascii_mode);
        assert_eq!(state.candidates[0].text, "Imported");
        assert_eq!(state.candidates[1].text, "西文 → 中文");
        assert_eq!(menu.key(XK_RETURN, 0), Decision::Close);
        assert_eq!(
            menu.select(1),
            Decision::ToggleSwitch {
                name: "ascii_mode".into(),
                next_value: 0,
            }
        );
    }

    #[test]
    fn disabled_does_not_load_or_intercept_the_package_menu() {
        assert!(
            Menu::open(
                false,
                ImeState {
                    schema_id: "keytao".into(),
                    ..ImeState::empty()
                },
                Vec::new(),
                Vec::new(),
                DEFAULT_PAGE_SIZE,
                || panic!("loaded while disabled")
            )
            .is_none()
        );
    }

    #[test]
    fn modifier_keys_keep_the_package_menu_open() {
        use crate::{RIME_MOD_ALT, RIME_MOD_SHIFT, RIME_MOD_SUPER};

        let mut menu = Menu::open(
            true,
            ImeState {
                schema_id: "keytao".into(),
                ..ImeState::empty()
            },
            vec![SchemaInfo {
                id: "keytao".into(),
                name: "键道6".into(),
            }],
            Vec::new(),
            DEFAULT_PAGE_SIZE,
            || {
                vec![Package {
                    package_key: "keytao".into(),
                    display_name: "键道6".into(),
                    active: true,
                    ready: true,
                    schemas: Vec::new(),
                }]
            },
        )
        .unwrap();
        for (key, mask) in [
            (0xffe1, RIME_MOD_SHIFT),
            (0xffe2, RIME_MOD_SHIFT),
            (0xffe3, RIME_MOD_CONTROL),
            (0xffe4, RIME_MOD_CONTROL),
            (0xffe9, RIME_MOD_ALT),
            (0xffea, RIME_MOD_ALT),
            (0xffeb, RIME_MOD_SUPER),
            (0xffec, RIME_MOD_SUPER),
        ] {
            assert_eq!(menu.key(key, 0), Decision::Stay, "{key:#x} press");
            assert_eq!(menu.key(key, mask), Decision::Stay, "{key:#x} with mask");
            assert_eq!(
                menu.key(key, mask | RIME_RELEASE_MASK),
                Decision::Stay,
                "{key:#x} release"
            );
        }
    }

    #[test]
    fn switcher_hotkey_parses_canonicalizes_and_rejects_unsafe_bindings() {
        assert_eq!(SwitcherHotkey::parse("").unwrap(), SwitcherHotkey::Schema);
        assert_eq!(
            SwitcherHotkey::parse("schema").unwrap(),
            SwitcherHotkey::Schema
        );
        assert_eq!(
            SwitcherHotkey::parse("disabled").unwrap(),
            SwitcherHotkey::Disabled
        );
        assert_eq!(
            SwitcherHotkey::parse("off").unwrap(),
            SwitcherHotkey::Disabled
        );
        assert_eq!(
            SwitcherHotkey::parse("f4").unwrap().as_setting(),
            "F4"
        );
        assert_eq!(
            SwitcherHotkey::parse("ctrl+grave").unwrap().as_setting(),
            "Control+grave"
        );
        assert_eq!(
            SwitcherHotkey::parse("shift+ctrl+grave").unwrap().as_setting(),
            "Control+Shift+grave"
        );
        assert!(SwitcherHotkey::parse("Alt+F4").is_err());
        assert!(SwitcherHotkey::parse("Control+space").is_err());
        assert!(SwitcherHotkey::parse("Alt+Tab").is_err());
        assert!(SwitcherHotkey::parse("a").is_err());
    }

    #[test]
    fn switcher_hotkey_roundtrips_and_controls_menu_and_state() {
        let dir = std::env::temp_dir().join(format!(
            "keytao-switcher-hotkey-test-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("build")).unwrap();
        assert_eq!(read_switcher_hotkey(&dir), SwitcherHotkey::Schema);
        assert_eq!(
            read_schema_switcher_hotkeys(&dir),
            vec!["F4".to_string(), "Control+grave".to_string()]
        );

        fs::write(
            dir.join("build/default.yaml"),
            "switcher:\n  hotkeys:\n    - Control+grave\n",
        )
        .unwrap();
        assert_eq!(
            read_schema_switcher_hotkeys(&dir),
            vec!["Control+grave".to_string()]
        );

        fs::write(dir.join("build/default.yaml"), "switcher:\n  hotkeys: []\n").unwrap();
        assert!(read_schema_switcher_hotkeys(&dir).is_empty());

        let disabled = SwitcherHotkey::Disabled;
        assert_eq!(write_switcher_hotkey(&dir, &disabled).unwrap(), "disabled");
        assert_eq!(read_switcher_hotkey(&dir), SwitcherHotkey::Disabled);

        let mut state = ImeState {
            schema_shortcuts: default_hotkeys(),
            ..ImeState::empty()
        };
        disabled.apply_to_state(&mut state);
        assert!(state.schema_shortcuts.iter().all(|s| !s.is_switcher()));

        let custom = SwitcherHotkey::parse("Control+grave").unwrap();
        assert_eq!(
            write_switcher_hotkey(&dir, &custom).unwrap(),
            "Control+grave"
        );
        assert_eq!(read_switcher_hotkey(&dir), custom);
        custom.apply_to_state(&mut state);
        assert_eq!(state.schema_shortcuts.len(), 1);
        assert!(state.schema_shortcuts[0].matches_switcher(0x60, RIME_MOD_CONTROL));
        assert!(!state.schema_shortcuts[0].matches_switcher(XK_F4, 0));

        // Open menu with only Control+grave: F4 must NOT cycle highlight.
        let mut menu = Menu::open(
            true,
            ImeState {
                schema_id: "keytao".into(),
                schema_shortcuts: state.schema_shortcuts.clone(),
                ..ImeState::empty()
            },
            vec![
                SchemaInfo {
                    id: "keytao".into(),
                    name: "键道6".into(),
                },
                SchemaInfo {
                    id: "other".into(),
                    name: "其他".into(),
                },
            ],
            Vec::new(),
            DEFAULT_PAGE_SIZE,
            || {
                vec![Package {
                    package_key: "keytao".into(),
                    display_name: "键道6".into(),
                    active: true,
                    ready: true,
                    schemas: Vec::new(),
                }]
            },
        )
        .unwrap();
        assert_eq!(menu.key(XK_F4, 0), Decision::Pass);
        assert_eq!(menu.state().highlighted_candidate_index, 0);
        assert_eq!(menu.key(0x60, RIME_MOD_CONTROL), Decision::Stay);
        assert_eq!(menu.state().highlighted_candidate_index, 1);

        // Reset back to Schema removes the setting key cleanly.
        assert_eq!(
            write_switcher_hotkey(&dir, &SwitcherHotkey::Schema).unwrap(),
            "schema"
        );
        assert_eq!(read_switcher_hotkey(&dir), SwitcherHotkey::Schema);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn menu_preserves_voice_shortcut_and_never_replays_voice_toggle() {
        let voice = SchemaShortcut::parse("Control+Alt+r", "always").unwrap();
        let menu = Menu::open(
            true,
            ImeState {
                schema_id: "keytao".into(),
                voice_shortcut: Some(voice),
                voice_toggle: true,
                ..ImeState::empty()
            },
            vec![SchemaInfo {
                id: "keytao".into(),
                name: "键道6".into(),
            }],
            Vec::new(),
            DEFAULT_PAGE_SIZE,
            Vec::new,
        )
        .unwrap();
        let menu_state = menu.state();
        assert_eq!(menu_state.voice_shortcut, Some(voice));
        assert!(!menu_state.voice_toggle);
        assert!(crate::key_policy::is_configured_ai_shortcut(
            u32::from(b'r'),
            crate::RIME_MOD_CONTROL | crate::RIME_MOD_ALT,
            &menu_state
        ));
    }
}
