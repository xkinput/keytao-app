//! Configurable desktop AI action shortcuts (Windows, Linux, and macOS).
//!
//! Storage lives in `keytao-ime.json` beside `switcherHotkey` and reuses the
//! desktop shortcut chord parser in `switcher_model`.

use crate::{
    ImeState, SchemaShortcut,
    english_mode::{
        EnglishSwitchKey, SETTINGS_FILE, read_english_switch_key,
        read_schema_english_switch_keys_with_caps,
    },
    runtime_dirs::read_regular_file,
    switcher_model::{
        SwitcherHotkey, parse_desktop_shortcut_chord, read_schema_switcher_hotkeys,
        read_switcher_hotkey,
    },
};
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AiShortcutAction {
    Assistant,
    LiveTranslate,
    LivePolish,
}

impl AiShortcutAction {
    pub const ALL: [Self; 3] = [Self::Assistant, Self::LiveTranslate, Self::LivePolish];

    pub const fn id(self) -> &'static str {
        match self {
            Self::Assistant => "assistant",
            Self::LiveTranslate => "live_translate",
            Self::LivePolish => "live_polish",
        }
    }

    pub fn from_id(value: &str) -> Result<Self, String> {
        match value.trim() {
            "assistant" => Ok(Self::Assistant),
            "live_translate" => Ok(Self::LiveTranslate),
            "live_polish" => Ok(Self::LivePolish),
            other => Err(format!("未知的 AI 功能：{other}")),
        }
    }

    pub const fn setting_key(self) -> &'static str {
        match self {
            Self::Assistant => "aiAssistantHotkey",
            Self::LiveTranslate => "aiLiveTranslateHotkey",
            Self::LivePolish => "aiLivePolishHotkey",
        }
    }

    pub const fn label(self) -> &'static str {
        match self {
            Self::Assistant => "AI 润色与翻译",
            Self::LiveTranslate => "边输边译",
            Self::LivePolish => "边输边润色",
        }
    }

    pub const fn uri(self) -> &'static str {
        match self {
            Self::Assistant => "keytao://ime/ai-assistant",
            Self::LiveTranslate => "keytao://ime/ai-assistant?mode=translate&live=1",
            Self::LivePolish => "keytao://ime/ai-assistant?mode=polish&live=1",
        }
    }

    pub const fn default_spec(self, platform: AiShortcutPlatform) -> Option<&'static str> {
        match (self, platform) {
            (
                Self::Assistant,
                AiShortcutPlatform::Windows | AiShortcutPlatform::Linux | AiShortcutPlatform::MacOs,
            ) => Some("Control+Alt+a"),
            (Self::LiveTranslate, AiShortcutPlatform::Windows | AiShortcutPlatform::MacOs) => {
                Some("Control+Alt+t")
            }
            (Self::LiveTranslate, AiShortcutPlatform::Linux) => Some("Control+Alt+y"),
            (
                Self::LivePolish,
                AiShortcutPlatform::Windows | AiShortcutPlatform::Linux | AiShortcutPlatform::MacOs,
            ) => Some("Control+Alt+p"),
            (_, AiShortcutPlatform::Unsupported) => None,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActiveAiBinding {
    pub action: AiShortcutAction,
    pub shortcut: SchemaShortcut,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AiShortcutPlatform {
    Windows,
    Linux,
    MacOs,
    Unsupported,
}

impl AiShortcutPlatform {
    pub const fn current() -> Self {
        #[cfg(target_os = "windows")]
        {
            Self::Windows
        }
        #[cfg(target_os = "linux")]
        {
            Self::Linux
        }
        #[cfg(target_os = "macos")]
        {
            Self::MacOs
        }
        #[cfg(not(any(target_os = "windows", target_os = "linux", target_os = "macos")))]
        {
            Self::Unsupported
        }
    }

    /// Windows and Linux dispatch AI shortcuts through `runtime/session/keys.rs`;
    /// macOS evaluates them directly in IMKit (`AiAssistantPanel` / `AiLiveBarPanel`).
    pub const fn handles_in_core(self) -> bool {
        matches!(self, Self::Windows | Self::Linux)
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum AiShortcut {
    #[default]
    Default,
    Disabled,
    Shortcut {
        spec: String,
        shortcut: SchemaShortcut,
    },
}

impl AiShortcut {
    pub fn parse(value: &str) -> Result<Self, String> {
        let trimmed = value.trim();
        if trimmed.is_empty() || trimmed.eq_ignore_ascii_case("default") {
            return Ok(Self::Default);
        }
        if matches!(
            trimmed.to_ascii_lowercase().as_str(),
            "disabled" | "off" | "none"
        ) {
            return Ok(Self::Disabled);
        }
        let (spec, shortcut) = parse_desktop_shortcut_chord(
            trimmed,
            "无效的 AI 快捷键设置",
            "AI 快捷键需包含 Ctrl / Alt、Shift+空格 或功能键 F1-F24",
        )?;
        Ok(Self::Shortcut { spec, shortcut })
    }

    pub fn from_setting(value: &str) -> Self {
        Self::parse(value).unwrap_or_default()
    }

    pub fn resolve(
        &self,
        action: AiShortcutAction,
        platform: AiShortcutPlatform,
    ) -> Option<(String, SchemaShortcut)> {
        if platform == AiShortcutPlatform::Unsupported {
            return None;
        }
        match self {
            Self::Disabled => None,
            Self::Default => action.default_spec(platform).and_then(|spec| {
                Some((spec.to_owned(), SchemaShortcut::parse(spec, "always")?))
            }),
            Self::Shortcut { spec, shortcut } => Some((spec.clone(), *shortcut)),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AiShortcuts {
    pub platform: AiShortcutPlatform,
    pub assistant: AiShortcut,
    pub live_translate: AiShortcut,
    pub live_polish: AiShortcut,
}

impl Default for AiShortcuts {
    fn default() -> Self {
        Self::for_platform(AiShortcutPlatform::current())
    }
}

impl AiShortcuts {
    pub const fn for_platform(platform: AiShortcutPlatform) -> Self {
        Self {
            platform,
            assistant: AiShortcut::Default,
            live_translate: AiShortcut::Default,
            live_polish: AiShortcut::Default,
        }
    }

    pub fn get(&self, action: AiShortcutAction) -> &AiShortcut {
        match action {
            AiShortcutAction::Assistant => &self.assistant,
            AiShortcutAction::LiveTranslate => &self.live_translate,
            AiShortcutAction::LivePolish => &self.live_polish,
        }
    }

    pub fn set(&mut self, action: AiShortcutAction, shortcut: AiShortcut) {
        match action {
            AiShortcutAction::Assistant => self.assistant = shortcut,
            AiShortcutAction::LiveTranslate => self.live_translate = shortcut,
            AiShortcutAction::LivePolish => self.live_polish = shortcut,
        }
    }

    pub fn setting_value(&self, action: AiShortcutAction) -> String {
        match self.get(action).resolve(action, self.platform) {
            Some((spec, _)) => spec,
            None => "disabled".into(),
        }
    }

    pub fn menu_label(&self, action: AiShortcutAction) -> String {
        self.menu_label_with_blocked(action, &[])
    }

    pub fn menu_label_with_blocked(
        &self,
        action: AiShortcutAction,
        blocked: &[SchemaShortcut],
    ) -> String {
        match self
            .effective_bindings(blocked)
            .into_iter()
            .find(|(candidate, _, _)| *candidate == action)
        {
            Some((_, spec, _)) => {
                let formatted = if self.platform == AiShortcutPlatform::MacOs {
                    format_macos_shortcut(&spec)
                } else {
                    format_menu_shortcut(&spec)
                };
                format!("{} ({formatted})", action.label())
            }
            None => action.label().to_owned(),
        }
    }

    /// Resolve active bindings while honoring conflict precedence:
    /// `blocked` IME hotkeys (switcher / English switch key) always win;
    /// explicit AI overrides beat another action's default; ties keep the
    /// earlier action in [`AiShortcutAction::ALL`].
    pub fn effective_bindings(
        &self,
        blocked: &[SchemaShortcut],
    ) -> Vec<(AiShortcutAction, String, SchemaShortcut)> {
        if self.platform == AiShortcutPlatform::Unsupported {
            return Vec::new();
        }
        let mut taken: Vec<SchemaShortcut> = blocked.to_vec();
        let mut resolved: [Option<(String, SchemaShortcut)>; 3] = [None, None, None];

        // Pass 1: explicit custom bindings first.
        for (index, &action) in AiShortcutAction::ALL.iter().enumerate() {
            if matches!(self.get(action), AiShortcut::Shortcut { .. }) {
                if let Some((spec, shortcut)) = self.get(action).resolve(action, self.platform) {
                    if !taken.iter().any(|existing| existing.same_chord(shortcut)) {
                        taken.push(shortcut);
                        resolved[index] = Some((spec, shortcut));
                    }
                }
            }
        }
        // Pass 2: defaults that do not collide with blocked or custom bindings.
        for (index, &action) in AiShortcutAction::ALL.iter().enumerate() {
            if matches!(self.get(action), AiShortcut::Default) {
                if let Some((spec, shortcut)) = self.get(action).resolve(action, self.platform) {
                    if !taken.iter().any(|existing| existing.same_chord(shortcut)) {
                        taken.push(shortcut);
                        resolved[index] = Some((spec, shortcut));
                    }
                }
            }
        }

        AiShortcutAction::ALL
            .into_iter()
            .zip(resolved)
            .filter_map(|(action, item)| item.map(|(spec, shortcut)| (action, spec, shortcut)))
            .collect()
    }

    pub fn match_key(
        &self,
        key: u32,
        mask: u32,
        blocked: &[SchemaShortcut],
    ) -> Option<AiShortcutAction> {
        if !self.platform.handles_in_core() {
            return None;
        }
        self.effective_bindings(blocked)
            .into_iter()
            .find_map(|(action, _, shortcut)| shortcut.matches_ai_key(key, mask).then_some(action))
    }

    pub fn apply_to_state(&self, state: &mut ImeState, blocked: &[SchemaShortcut]) {
        if !self.platform.handles_in_core() {
            state.ai_shortcuts.clear();
            state.ai_bindings.clear();
            return;
        }
        let bindings = self.effective_bindings(blocked);
        state.ai_shortcuts = bindings.iter().map(|(_, _, shortcut)| *shortcut).collect();
        state.ai_bindings = bindings
            .into_iter()
            .map(|(action, _, shortcut)| ActiveAiBinding { action, shortcut })
            .collect();
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedAiShortcut {
    pub is_default: bool,
    pub spec: String,
    pub display: String,
    pub key: u32,
    pub modifiers: u32,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ResolvedAiShortcuts {
    pub assistant: Option<ResolvedAiShortcut>,
    pub live_translate: Option<ResolvedAiShortcut>,
    pub live_polish: Option<ResolvedAiShortcut>,
}

pub fn resolve_ai_shortcuts_for_root(
    root: &Path,
    platform: AiShortcutPlatform,
) -> ResolvedAiShortcuts {
    let shortcuts = read_ai_shortcuts_for_platform(root, platform);
    let blocked = blocked_shortcuts_for_root(root);
    let mut resolved = ResolvedAiShortcuts::default();
    for (action, spec, shortcut) in shortcuts.effective_bindings(&blocked) {
        let is_default = action
            .default_spec(platform)
            .and_then(|def| SchemaShortcut::parse(def, "always"))
            .is_some_and(|def| def.same_chord(shortcut));
        let display = if platform == AiShortcutPlatform::MacOs {
            format_macos_shortcut(&spec)
        } else {
            format_menu_shortcut(&spec)
        };
        let binding = ResolvedAiShortcut {
            is_default,
            spec,
            display,
            key: shortcut.key,
            modifiers: shortcut.modifiers,
        };
        match action {
            AiShortcutAction::Assistant => resolved.assistant = Some(binding),
            AiShortcutAction::LiveTranslate => resolved.live_translate = Some(binding),
            AiShortcutAction::LivePolish => resolved.live_polish = Some(binding),
        }
    }
    resolved
}

pub fn format_macos_shortcut(spec: &str) -> String {
    spec.split('+')
        .map(|part| match part {
            "Control" => "⌃".to_owned(),
            "Alt" => "⌥".to_owned(),
            "Shift" => "⇧".to_owned(),
            "space" => "Space".to_owned(),
            "grave" => "`".to_owned(),
            "minus" => "-".to_owned(),
            "equal" => "=".to_owned(),
            "bracketleft" => "[".to_owned(),
            "bracketright" => "]".to_owned(),
            "backslash" => "\\".to_owned(),
            "semicolon" => ";".to_owned(),
            "apostrophe" => "'".to_owned(),
            "comma" => ",".to_owned(),
            "period" => ".".to_owned(),
            "slash" => "/".to_owned(),
            "BackSpace" => "⌫".to_owned(),
            "Return" => "↩".to_owned(),
            "Escape" => "⎋".to_owned(),
            "Tab" => "⇥".to_owned(),
            "Delete" => "⌦".to_owned(),
            "Page_Up" => "PageUp".to_owned(),
            "Page_Down" => "PageDown".to_owned(),
            other if other.len() == 1 && other.as_bytes()[0].is_ascii_alphabetic() => {
                other.to_ascii_uppercase()
            }
            other => other.to_owned(),
        })
        .collect()
}

pub fn format_menu_shortcut(spec: &str) -> String {
    spec.split('+')
        .map(|part| match part {
            "Control" => "Ctrl",
            "Alt" => "Alt",
            "Shift" => "Shift",
            "space" => "Space",
            "grave" => "`",
            "minus" => "-",
            "equal" => "=",
            "bracketleft" => "[",
            "bracketright" => "]",
            "backslash" => "\\",
            "semicolon" => ";",
            "apostrophe" => "'",
            "comma" => ",",
            "period" => ".",
            "slash" => "/",
            "BackSpace" => "Backspace",
            "Return" => "Enter",
            "Escape" => "Esc",
            "Tab" => "Tab",
            "Page_Up" => "PageUp",
            "Page_Down" => "PageDown",
            other if other.len() == 1 && other.as_bytes()[0].is_ascii_alphabetic() => {
                // Handled below so we can allocate uppercase cleanly.
                other
            }
            other => other,
        })
        .map(|part| {
            if part.len() == 1 && part.as_bytes()[0].is_ascii_alphabetic() {
                part.to_ascii_uppercase()
            } else {
                part.to_owned()
            }
        })
        .collect::<Vec<_>>()
        .join("+")
}

pub fn read_ai_shortcuts(root: &Path) -> AiShortcuts {
    read_ai_shortcuts_for_platform(root, AiShortcutPlatform::current())
}

pub fn read_ai_shortcuts_for_platform(root: &Path, platform: AiShortcutPlatform) -> AiShortcuts {
    let mut shortcuts = AiShortcuts::for_platform(platform);
    let Some(bytes) = read_regular_file(&root.join(SETTINGS_FILE)) else {
        return shortcuts;
    };
    let Ok(value) = serde_json::from_slice::<serde_json::Value>(&bytes) else {
        return shortcuts;
    };
    let Some(object) = value.as_object() else {
        return shortcuts;
    };
    for action in AiShortcutAction::ALL {
        if let Some(raw) = object.get(action.setting_key()).and_then(|v| v.as_str()) {
            shortcuts.set(action, AiShortcut::from_setting(raw));
        }
    }
    shortcuts
}

/// Collect every IME hotkey that blocks an AI shortcut: active switcher hotkeys
/// and active Chinese/English switch chords (both custom and schema-defined).
pub fn collect_blocked_shortcuts(
    switcher_hotkey: &SwitcherHotkey,
    switch_key: &EnglishSwitchKey,
    schema_switcher_hotkeys: &[SchemaShortcut],
    schema_english_shortcuts: &[SchemaShortcut],
) -> Vec<SchemaShortcut> {
    let mut blocked = switcher_hotkey.effective_hotkeys(schema_switcher_hotkeys);
    match switch_key {
        EnglishSwitchKey::Shortcut { shortcut, .. } => blocked.push(*shortcut),
        EnglishSwitchKey::Schema => blocked.extend_from_slice(schema_english_shortcuts),
        EnglishSwitchKey::ModifierTap(_) | EnglishSwitchKey::CapsLock => {}
    }
    blocked
}

pub fn read_schema_english_switch_shortcuts(root: &Path) -> Vec<SchemaShortcut> {
    read_schema_english_switch_keys_with_caps(root, true)
        .into_iter()
        .filter_map(|spec| match EnglishSwitchKey::parse(&spec) {
            Ok(EnglishSwitchKey::Shortcut { shortcut, .. }) => Some(shortcut),
            _ => None,
        })
        .collect()
}

fn active_switcher_shortcuts(root: &Path) -> Vec<SchemaShortcut> {
    match read_switcher_hotkey(root) {
        SwitcherHotkey::Disabled => Vec::new(),
        SwitcherHotkey::Shortcut { shortcut, .. } => vec![shortcut],
        SwitcherHotkey::Schema => read_schema_switcher_hotkeys(root)
            .into_iter()
            .filter_map(|spec| SchemaShortcut::parse_switcher(&spec))
            .collect(),
    }
}

fn active_english_switch_shortcuts(root: &Path) -> Vec<SchemaShortcut> {
    match read_english_switch_key(root) {
        EnglishSwitchKey::Shortcut { shortcut, .. } => vec![shortcut],
        EnglishSwitchKey::Schema => read_schema_english_switch_shortcuts(root),
        EnglishSwitchKey::ModifierTap(_) | EnglishSwitchKey::CapsLock => Vec::new(),
    }
}

pub fn blocked_shortcuts_for_root(root: &Path) -> Vec<SchemaShortcut> {
    let switcher_hotkey = read_switcher_hotkey(root);
    let switch_key = read_english_switch_key(root);
    let schema_switchers = if switcher_hotkey.is_schema() {
        read_schema_switcher_hotkeys(root)
            .into_iter()
            .filter_map(|spec| SchemaShortcut::parse_switcher(&spec))
            .collect()
    } else {
        Vec::new()
    };
    let schema_english = if switch_key.is_schema() {
        read_schema_english_switch_shortcuts(root)
    } else {
        Vec::new()
    };
    collect_blocked_shortcuts(
        &switcher_hotkey,
        &switch_key,
        &schema_switchers,
        &schema_english,
    )
}

pub fn read_active_menu_labels(root: &Path, platform: AiShortcutPlatform) -> [String; 3] {
    let shortcuts = read_ai_shortcuts_for_platform(root, platform);
    let blocked = blocked_shortcuts_for_root(root);
    [
        shortcuts.menu_label_with_blocked(AiShortcutAction::Assistant, &blocked),
        shortcuts.menu_label_with_blocked(AiShortcutAction::LiveTranslate, &blocked),
        shortcuts.menu_label_with_blocked(AiShortcutAction::LivePolish, &blocked),
    ]
}

/// Check whether assigning an explicit shortcut (such as a custom switcher
/// hotkey) collides with an active AI action shortcut.
pub fn check_shortcut_conflict_with_ai(
    root: &Path,
    platform: AiShortcutPlatform,
    candidate: SchemaShortcut,
) -> Result<(), String> {
    let blocked = blocked_shortcuts_for_root(root);
    let current = read_ai_shortcuts_for_platform(root, platform);
    for (action, _, shortcut) in current.effective_bindings(&blocked) {
        if candidate.same_chord(shortcut) {
            return Err(format!("已用于「{}」", action.label()));
        }
    }
    Ok(())
}

/// Check whether assigning `candidate` to `target_action` collides with another
/// active AI action, the switcher hotkey, or the English switch key.
pub fn check_conflict_for_root(
    root: &Path,
    platform: AiShortcutPlatform,
    target_action: AiShortcutAction,
    candidate: &AiShortcut,
) -> Result<(), String> {
    let Some((_, candidate_shortcut)) = candidate.resolve(target_action, platform) else {
        return Ok(());
    };
    let active_switchers = active_switcher_shortcuts(root);
    if active_switchers
        .iter()
        .any(|shortcut| candidate_shortcut.same_chord(*shortcut))
    {
        return Err("已用于「方案选单快捷键」".into());
    }
    let active_english = active_english_switch_shortcuts(root);
    if active_english
        .iter()
        .any(|shortcut| candidate_shortcut.same_chord(*shortcut))
    {
        return Err("已用于「切换中英键」".into());
    }
    let mut blocked = active_switchers;
    blocked.extend(active_english);
    let current = read_ai_shortcuts_for_platform(root, platform);
    for (other, _, other_shortcut) in current.effective_bindings(&blocked) {
        if other != target_action && candidate_shortcut.same_chord(other_shortcut) {
            return Err(format!("已用于「{}」", other.label()));
        }
    }
    Ok(())
}

/// Preserve unrelated settings in `keytao-ime.json` and remove the key when set
/// back to the platform default.
pub fn write_ai_shortcut(
    root: &Path,
    platform: AiShortcutPlatform,
    action: AiShortcutAction,
    key: &AiShortcut,
) -> Result<AiShortcuts, String> {
    check_conflict_for_root(root, platform, action, key)?;
    let default_shortcut = action
        .default_spec(platform)
        .and_then(|spec| SchemaShortcut::parse(spec, "always"));
    let is_default = match key {
        AiShortcut::Default => true,
        AiShortcut::Disabled => false,
        AiShortcut::Shortcut { shortcut, .. } => {
            default_shortcut.is_some_and(|def| def.same_chord(*shortcut))
        }
    };
    crate::english_mode::update_ime_settings_json(root, "AI shortcut settings", |object| {
        if is_default {
            object.remove(action.setting_key());
        } else {
            let value = match key {
                AiShortcut::Disabled => "disabled",
                AiShortcut::Shortcut { spec, .. } => spec.as_str(),
                AiShortcut::Default => unreachable!(),
            };
            object.insert(action.setting_key().into(), serde_json::json!(value));
        }
    })?;
    Ok(read_ai_shortcuts_for_platform(root, platform))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn menu_labels_match_defaults_custom_and_disabled() {
        let win = AiShortcuts::for_platform(AiShortcutPlatform::Windows);
        assert_eq!(
            win.menu_label(AiShortcutAction::Assistant),
            "AI 润色与翻译 (Ctrl+Alt+A)"
        );
        assert_eq!(
            win.menu_label(AiShortcutAction::LiveTranslate),
            "边输边译 (Ctrl+Alt+T)"
        );
        assert_eq!(
            win.menu_label(AiShortcutAction::LivePolish),
            "边输边润色 (Ctrl+Alt+P)"
        );

        let mut linux = AiShortcuts::for_platform(AiShortcutPlatform::Linux);
        assert_eq!(
            linux.menu_label(AiShortcutAction::LiveTranslate),
            "边输边译 (Ctrl+Alt+Y)"
        );
        linux.set(
            AiShortcutAction::Assistant,
            AiShortcut::parse("ctrl+shift+k").unwrap(),
        );
        linux.set(AiShortcutAction::LivePolish, AiShortcut::Disabled);
        assert_eq!(
            linux.menu_label(AiShortcutAction::Assistant),
            "AI 润色与翻译 (Ctrl+Shift+K)"
        );
        assert_eq!(linux.menu_label(AiShortcutAction::LivePolish), "边输边润色");

        let mut mac = AiShortcuts::for_platform(AiShortcutPlatform::MacOs);
        assert_eq!(
            mac.menu_label(AiShortcutAction::Assistant),
            "AI 润色与翻译 (⌃⌥A)"
        );
        assert_eq!(
            mac.menu_label(AiShortcutAction::LiveTranslate),
            "边输边译 (⌃⌥T)"
        );
        assert_eq!(
            mac.menu_label(AiShortcutAction::LivePolish),
            "边输边润色 (⌃⌥P)"
        );
        mac.set(
            AiShortcutAction::Assistant,
            AiShortcut::parse("ctrl+shift+k").unwrap(),
        );
        mac.set(AiShortcutAction::LivePolish, AiShortcut::Disabled);
        assert_eq!(
            mac.menu_label(AiShortcutAction::Assistant),
            "AI 润色与翻译 (⌃⇧K)"
        );
        assert_eq!(mac.menu_label(AiShortcutAction::LivePolish), "边输边润色");
    }

    #[test]
    fn parser_reuses_desktop_chord_rules_and_normalizes_letters() {
        assert_eq!(
            AiShortcut::parse("ctrl+alt+A").unwrap().resolve(
                AiShortcutAction::Assistant,
                AiShortcutPlatform::Windows
            ).unwrap().0,
            "Control+Alt+a"
        );
        assert_eq!(AiShortcut::parse("off").unwrap(), AiShortcut::Disabled);
        assert_eq!(AiShortcut::parse("default").unwrap(), AiShortcut::Default);
        assert!(AiShortcut::parse("a").is_err());
        assert!(AiShortcut::parse("Alt+F4").is_err());
        assert!(AiShortcut::parse("Control+space").is_err());
        assert!(AiShortcut::parse("Control+Alt+Delete").is_err());
    }
}
