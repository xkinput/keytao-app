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

pub const VOICE_HOTKEY_SETTING: &str = "voiceHotkey";
pub const VOICE_ENGINE_SETTING: &str = "voiceEngine";
pub const DEFAULT_VOICE_HOTKEY_SPEC: &str = "Control+Alt+r";
pub const VOICE_SHORTCUT_LABEL: &str = "语音输入";

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum VoiceEngine {
    System,
    SenseVoice,
    TinyAsr,
}

impl VoiceEngine {
    pub const fn default_for_platform(platform: AiShortcutPlatform) -> Self {
        match platform {
            AiShortcutPlatform::MacOs => Self::System,
            AiShortcutPlatform::Windows
            | AiShortcutPlatform::Linux
            | AiShortcutPlatform::Unsupported => Self::SenseVoice,
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::SenseVoice => "sensevoice",
            Self::TinyAsr => "tinyasr",
        }
    }

    pub const fn offline_model_id(self) -> Option<&'static str> {
        match self {
            Self::System => None,
            Self::SenseVoice => Some(crate::speech_models::SENSEVOICE_SMALL_ID),
            Self::TinyAsr => Some(crate::speech_models::TINYASR_ID),
        }
    }

    pub const fn normalize_for_platform(self, platform: AiShortcutPlatform) -> Self {
        match (self, platform) {
            (Self::System, AiShortcutPlatform::MacOs) => Self::System,
            (Self::System, _) => Self::SenseVoice,
            (Self::SenseVoice, _) => Self::SenseVoice,
            (Self::TinyAsr, _) => Self::TinyAsr,
        }
    }

    pub fn from_setting(value: &str, platform: AiShortcutPlatform) -> Self {
        match value.trim().to_ascii_lowercase().as_str() {
            "system" if platform == AiShortcutPlatform::MacOs => Self::System,
            "sensevoice" => Self::SenseVoice,
            "tinyasr" => Self::TinyAsr,
            _ => Self::default_for_platform(platform),
        }
    }
}

pub const fn default_voice_hotkey_spec(platform: AiShortcutPlatform) -> Option<&'static str> {
    match platform {
        AiShortcutPlatform::Windows | AiShortcutPlatform::Linux | AiShortcutPlatform::MacOs => {
            Some(DEFAULT_VOICE_HOTKEY_SPEC)
        }
        AiShortcutPlatform::Unsupported => None,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DesktopShortcutMatch {
    Ai(AiShortcutAction),
    Voice,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EffectiveDesktopShortcuts {
    pub ai: Vec<(AiShortcutAction, String, SchemaShortcut)>,
    pub voice: Option<(String, SchemaShortcut)>,
}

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
    fn parse_with_messages(
        value: &str,
        invalid_prefix: &str,
        requirement_message: &str,
    ) -> Result<Self, String> {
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
        let (spec, shortcut) =
            parse_desktop_shortcut_chord(trimmed, invalid_prefix, requirement_message)?;
        Ok(Self::Shortcut { spec, shortcut })
    }

    pub fn parse(value: &str) -> Result<Self, String> {
        Self::parse_with_messages(
            value,
            "无效的 AI 快捷键设置",
            "AI 快捷键需包含 Ctrl / Alt、Shift+空格 或功能键 F1-F24",
        )
    }

    pub fn parse_voice(value: &str) -> Result<Self, String> {
        Self::parse_with_messages(
            value,
            "无效的语音快捷键设置",
            "语音快捷键需包含 Ctrl / Alt、Shift+空格 或功能键 F1-F24",
        )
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

    pub fn resolve_voice(&self, platform: AiShortcutPlatform) -> Option<(String, SchemaShortcut)> {
        if platform == AiShortcutPlatform::Unsupported {
            return None;
        }
        match self {
            Self::Disabled => None,
            Self::Default => default_voice_hotkey_spec(platform).and_then(|spec| {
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
    pub voice: AiShortcut,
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
            voice: AiShortcut::Default,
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

    pub fn voice_setting_value(&self) -> String {
        match self.voice.resolve_voice(self.platform) {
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
            .resolve_all_effective(blocked)
            .ai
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

    pub fn voice_menu_label(&self) -> String {
        self.voice_menu_label_with_blocked(&[])
    }

    pub fn voice_menu_label_with_blocked(&self, blocked: &[SchemaShortcut]) -> String {
        match self.resolve_all_effective(blocked).voice {
            Some((spec, _)) => {
                let formatted = if self.platform == AiShortcutPlatform::MacOs {
                    format_macos_shortcut(&spec)
                } else {
                    format_menu_shortcut(&spec)
                };
                format!("{VOICE_SHORTCUT_LABEL} ({formatted})")
            }
            None => VOICE_SHORTCUT_LABEL.to_owned(),
        }
    }

    /// Resolve all four desktop shortcuts (three AI actions + voice) together
    /// under one precedence order:
    /// 1. `blocked` IME hotkeys (scheme switcher and Chinese/English key)
    /// 2. explicit custom AI chords (in [`AiShortcutAction::ALL`] order)
    /// 3. explicit custom voice chord (only when `voice_available` is true)
    /// 4. default AI chords (in [`AiShortcutAction::ALL`] order)
    /// 5. default voice chord (`Control+Alt+r`, only when `voice_available` is true)
    ///
    /// The loser of any chord collision is inactive. Core key dispatch, menus,
    /// and macOS FFI all read through this function.
    pub fn resolve_all_effective(&self, blocked: &[SchemaShortcut]) -> EffectiveDesktopShortcuts {
        self.resolve_all_effective_with_voice(blocked, true)
    }

    pub fn resolve_all_effective_with_voice(
        &self,
        blocked: &[SchemaShortcut],
        voice_available: bool,
    ) -> EffectiveDesktopShortcuts {
        if self.platform == AiShortcutPlatform::Unsupported {
            return EffectiveDesktopShortcuts::default();
        }
        let mut taken: Vec<SchemaShortcut> = blocked.to_vec();
        let mut resolved_ai: [Option<(String, SchemaShortcut)>; 3] = [None, None, None];
        let mut resolved_voice: Option<(String, SchemaShortcut)> = None;

        // Pass 1: explicit custom AI bindings.
        for (index, &action) in AiShortcutAction::ALL.iter().enumerate() {
            if matches!(self.get(action), AiShortcut::Shortcut { .. }) {
                if let Some((spec, shortcut)) = self.get(action).resolve(action, self.platform) {
                    if !taken.iter().any(|existing| existing.same_chord(shortcut)) {
                        taken.push(shortcut);
                        resolved_ai[index] = Some((spec, shortcut));
                    }
                }
            }
        }
        // Pass 2: explicit custom voice binding.
        if voice_available && matches!(self.voice, AiShortcut::Shortcut { .. }) {
            if let Some((spec, shortcut)) = self.voice.resolve_voice(self.platform) {
                if !taken.iter().any(|existing| existing.same_chord(shortcut)) {
                    taken.push(shortcut);
                    resolved_voice = Some((spec, shortcut));
                }
            }
        }
        // Pass 3: default AI bindings.
        for (index, &action) in AiShortcutAction::ALL.iter().enumerate() {
            if matches!(self.get(action), AiShortcut::Default) {
                if let Some((spec, shortcut)) = self.get(action).resolve(action, self.platform) {
                    if !taken.iter().any(|existing| existing.same_chord(shortcut)) {
                        taken.push(shortcut);
                        resolved_ai[index] = Some((spec, shortcut));
                    }
                }
            }
        }
        // Pass 4: default voice binding.
        if voice_available && matches!(self.voice, AiShortcut::Default) {
            if let Some((spec, shortcut)) = self.voice.resolve_voice(self.platform) {
                if !taken.iter().any(|existing| existing.same_chord(shortcut)) {
                    taken.push(shortcut);
                    resolved_voice = Some((spec, shortcut));
                }
            }
        }

        let ai = AiShortcutAction::ALL
            .into_iter()
            .zip(resolved_ai)
            .filter_map(|(action, item)| item.map(|(spec, shortcut)| (action, spec, shortcut)))
            .collect();
        EffectiveDesktopShortcuts {
            ai,
            voice: resolved_voice,
        }
    }

    /// Active AI action bindings after unified conflict resolution.
    pub fn effective_bindings(
        &self,
        blocked: &[SchemaShortcut],
    ) -> Vec<(AiShortcutAction, String, SchemaShortcut)> {
        self.resolve_all_effective(blocked).ai
    }

    pub fn effective_bindings_with_voice(
        &self,
        blocked: &[SchemaShortcut],
        voice_available: bool,
    ) -> Vec<(AiShortcutAction, String, SchemaShortcut)> {
        self.resolve_all_effective_with_voice(blocked, voice_available)
            .ai
    }

    /// Active voice binding after unified conflict resolution.
    pub fn effective_voice_binding(
        &self,
        blocked: &[SchemaShortcut],
    ) -> Option<(String, SchemaShortcut)> {
        self.resolve_all_effective(blocked).voice
    }

    pub fn effective_voice_binding_with_voice(
        &self,
        blocked: &[SchemaShortcut],
        voice_available: bool,
    ) -> Option<(String, SchemaShortcut)> {
        self.resolve_all_effective_with_voice(blocked, voice_available)
            .voice
    }

    pub fn match_desktop_key(
        &self,
        key: u32,
        mask: u32,
        blocked: &[SchemaShortcut],
    ) -> Option<DesktopShortcutMatch> {
        self.match_desktop_key_with_voice(key, mask, blocked, true)
    }

    pub fn match_desktop_key_with_voice(
        &self,
        key: u32,
        mask: u32,
        blocked: &[SchemaShortcut],
        voice_available: bool,
    ) -> Option<DesktopShortcutMatch> {
        if !self.platform.handles_in_core() {
            return None;
        }
        let effective = self.resolve_all_effective_with_voice(blocked, voice_available);
        if let Some(action) = effective.ai.into_iter().find_map(|(action, _, shortcut)| {
            shortcut.matches_ai_key(key, mask).then_some(action)
        }) {
            return Some(DesktopShortcutMatch::Ai(action));
        }
        if effective
            .voice
            .is_some_and(|(_, shortcut)| shortcut.matches_ai_key(key, mask))
        {
            return Some(DesktopShortcutMatch::Voice);
        }
        None
    }

    pub fn match_key(
        &self,
        key: u32,
        mask: u32,
        blocked: &[SchemaShortcut],
    ) -> Option<AiShortcutAction> {
        match self.match_desktop_key(key, mask, blocked) {
            Some(DesktopShortcutMatch::Ai(action)) => Some(action),
            _ => None,
        }
    }

    pub fn apply_to_state(&self, state: &mut ImeState, blocked: &[SchemaShortcut]) {
        self.apply_to_state_with_voice(state, blocked, true);
    }

    pub fn apply_to_state_with_voice(
        &self,
        state: &mut ImeState,
        blocked: &[SchemaShortcut],
        voice_available: bool,
    ) {
        if !self.platform.handles_in_core() {
            state.ai_shortcuts.clear();
            state.ai_bindings.clear();
            state.voice_shortcut = None;
            return;
        }
        let effective = self.resolve_all_effective_with_voice(blocked, voice_available);
        state.ai_shortcuts = effective
            .ai
            .iter()
            .map(|(_, _, shortcut)| *shortcut)
            .collect();
        state.ai_bindings = effective
            .ai
            .into_iter()
            .map(|(action, _, shortcut)| ActiveAiBinding { action, shortcut })
            .collect();
        state.voice_shortcut = effective.voice.map(|(_, shortcut)| shortcut);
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
    pub voice: Option<ResolvedAiShortcut>,
}

pub fn resolve_ai_shortcuts_for_root(
    root: &Path,
    platform: AiShortcutPlatform,
) -> ResolvedAiShortcuts {
    let shortcuts = read_ai_shortcuts_for_platform(root, platform);
    let blocked = blocked_shortcuts_for_root(root);
    let effective = shortcuts.resolve_all_effective(&blocked);
    let mut resolved = ResolvedAiShortcuts::default();
    let format_display = |spec: &str| {
        if platform == AiShortcutPlatform::MacOs {
            format_macos_shortcut(spec)
        } else {
            format_menu_shortcut(spec)
        }
    };
    for (action, spec, shortcut) in effective.ai {
        let is_default = action
            .default_spec(platform)
            .and_then(|def| SchemaShortcut::parse(def, "always"))
            .is_some_and(|def| def.same_chord(shortcut));
        let display = format_display(&spec);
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
    if let Some((spec, shortcut)) = effective.voice {
        let is_default = default_voice_hotkey_spec(platform)
            .and_then(|def| SchemaShortcut::parse(def, "always"))
            .is_some_and(|def| def.same_chord(shortcut));
        let display = format_display(&spec);
        resolved.voice = Some(ResolvedAiShortcut {
            is_default,
            spec,
            display,
            key: shortcut.key,
            modifiers: shortcut.modifiers,
        });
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

pub(crate) fn ai_shortcuts_from_object(
    object: &serde_json::Map<String, serde_json::Value>,
    platform: AiShortcutPlatform,
) -> AiShortcuts {
    let mut shortcuts = AiShortcuts::for_platform(platform);
    for action in AiShortcutAction::ALL {
        if let Some(raw) = object.get(action.setting_key()).and_then(|v| v.as_str()) {
            shortcuts.set(action, AiShortcut::from_setting(raw));
        }
    }
    if let Some(raw) = object.get(VOICE_HOTKEY_SETTING).and_then(|v| v.as_str()) {
        shortcuts.voice = AiShortcut::from_setting(raw);
    }
    shortcuts
}

pub fn read_ai_shortcuts(root: &Path) -> AiShortcuts {
    read_ai_shortcuts_for_platform(root, AiShortcutPlatform::current())
}

pub fn read_ai_shortcuts_for_platform(root: &Path, platform: AiShortcutPlatform) -> AiShortcuts {
    let Some(bytes) = read_regular_file(&root.join(SETTINGS_FILE)) else {
        return AiShortcuts::for_platform(platform);
    };
    let Ok(value) = serde_json::from_slice::<serde_json::Value>(&bytes) else {
        return AiShortcuts::for_platform(platform);
    };
    let Some(object) = value.as_object() else {
        return AiShortcuts::for_platform(platform);
    };
    ai_shortcuts_from_object(object, platform)
}

pub fn read_voice_hotkey(root: &Path) -> AiShortcut {
    let Some(bytes) = read_regular_file(&root.join(SETTINGS_FILE)) else {
        return AiShortcut::Default;
    };
    let Ok(value) = serde_json::from_slice::<serde_json::Value>(&bytes) else {
        return AiShortcut::Default;
    };
    value
        .as_object()
        .and_then(|object| object.get(VOICE_HOTKEY_SETTING))
        .and_then(|v| v.as_str())
        .map(AiShortcut::from_setting)
        .unwrap_or_default()
}

pub fn read_voice_engine(root: &Path) -> VoiceEngine {
    read_voice_engine_for_platform(root, AiShortcutPlatform::current())
}

pub fn read_voice_engine_for_platform(root: &Path, platform: AiShortcutPlatform) -> VoiceEngine {
    let Some(bytes) = read_regular_file(&root.join(SETTINGS_FILE)) else {
        return VoiceEngine::default_for_platform(platform);
    };
    let Ok(value) = serde_json::from_slice::<serde_json::Value>(&bytes) else {
        return VoiceEngine::default_for_platform(platform);
    };
    value
        .as_object()
        .and_then(|object| object.get(VOICE_ENGINE_SETTING))
        .and_then(|v| v.as_str())
        .map(|raw| VoiceEngine::from_setting(raw, platform))
        .unwrap_or_else(|| VoiceEngine::default_for_platform(platform))
}

/// Preserve unrelated settings in `keytao-ime.json` while updating `voiceEngine`.
pub fn write_voice_engine(root: &Path, engine: VoiceEngine) -> Result<VoiceEngine, String> {
    write_voice_engine_for_platform(root, AiShortcutPlatform::current(), engine)
}

pub fn write_voice_engine_for_platform(
    root: &Path,
    platform: AiShortcutPlatform,
    engine: VoiceEngine,
) -> Result<VoiceEngine, String> {
    let effective = engine.normalize_for_platform(platform);
    crate::english_mode::update_ime_settings_json(root, "voice engine settings", |object| {
        object.insert(
            VOICE_ENGINE_SETTING.into(),
            serde_json::json!(effective.as_str()),
        );
    })?;
    Ok(read_voice_engine_for_platform(root, platform))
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

fn active_switcher_shortcuts_from_setting(
    root: &Path,
    hotkey: SwitcherHotkey,
) -> Vec<SchemaShortcut> {
    match hotkey {
        SwitcherHotkey::Disabled => Vec::new(),
        SwitcherHotkey::Shortcut { shortcut, .. } => vec![shortcut],
        SwitcherHotkey::Schema => read_schema_switcher_hotkeys(root)
            .into_iter()
            .filter_map(|spec| SchemaShortcut::parse_switcher(&spec))
            .collect(),
    }
}

fn active_english_switch_shortcuts_from_setting(
    root: &Path,
    switch_key: EnglishSwitchKey,
) -> Vec<SchemaShortcut> {
    match switch_key {
        EnglishSwitchKey::Shortcut { shortcut, .. } => vec![shortcut],
        EnglishSwitchKey::Schema => read_schema_english_switch_shortcuts(root),
        EnglishSwitchKey::ModifierTap(_) | EnglishSwitchKey::CapsLock => Vec::new(),
    }
}

fn switcher_hotkey_from_object(
    object: &serde_json::Map<String, serde_json::Value>,
) -> SwitcherHotkey {
    object
        .get(crate::switcher_model::SWITCHER_HOTKEY_SETTING)
        .and_then(|v| v.as_str())
        .map(SwitcherHotkey::from_setting)
        .unwrap_or_default()
}

fn english_switch_key_from_object(
    object: &serde_json::Map<String, serde_json::Value>,
) -> EnglishSwitchKey {
    object
        .get(crate::english_mode::SWITCH_KEY_SETTING)
        .and_then(|v| v.as_str())
        .map(EnglishSwitchKey::from_setting)
        .unwrap_or_default()
}

fn active_switcher_shortcuts(root: &Path) -> Vec<SchemaShortcut> {
    active_switcher_shortcuts_from_setting(root, read_switcher_hotkey(root))
}

fn active_english_switch_shortcuts(root: &Path) -> Vec<SchemaShortcut> {
    active_english_switch_shortcuts_from_setting(root, read_english_switch_key(root))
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

pub fn read_active_voice_menu_label(root: &Path, platform: AiShortcutPlatform) -> String {
    let shortcuts = read_ai_shortcuts_for_platform(root, platform);
    let blocked = blocked_shortcuts_for_root(root);
    shortcuts.voice_menu_label_with_blocked(&blocked)
}

pub(crate) fn check_shortcut_conflict_in_object(
    root: &Path,
    object: &serde_json::Map<String, serde_json::Value>,
    platform: AiShortcutPlatform,
    candidate: SchemaShortcut,
    voice_supported: bool,
) -> Result<(), String> {
    let mut blocked =
        active_switcher_shortcuts_from_setting(root, switcher_hotkey_from_object(object));
    blocked.extend(active_english_switch_shortcuts_from_setting(
        root,
        english_switch_key_from_object(object),
    ));
    let current = ai_shortcuts_from_object(object, platform);
    let effective = current.resolve_all_effective_with_voice(&blocked, voice_supported);
    for (action, _, shortcut) in effective.ai {
        if candidate.same_chord(shortcut) {
            return Err(format!("已用于「{}」", action.label()));
        }
    }
    if let Some((_, shortcut)) = effective.voice {
        if candidate.same_chord(shortcut) {
            return Err(format!("已用于「{VOICE_SHORTCUT_LABEL}」"));
        }
    }
    Ok(())
}

/// Check whether assigning an explicit shortcut (such as a custom switcher
/// hotkey) collides with an active AI action or voice shortcut.
pub fn check_shortcut_conflict_with_ai(
    root: &Path,
    platform: AiShortcutPlatform,
    candidate: SchemaShortcut,
    voice_supported: bool,
) -> Result<(), String> {
    let blocked = blocked_shortcuts_for_root(root);
    let current = read_ai_shortcuts_for_platform(root, platform);
    let effective = current.resolve_all_effective_with_voice(&blocked, voice_supported);
    for (action, _, shortcut) in effective.ai {
        if candidate.same_chord(shortcut) {
            return Err(format!("已用于「{}」", action.label()));
        }
    }
    if let Some((_, shortcut)) = effective.voice {
        if candidate.same_chord(shortcut) {
            return Err(format!("已用于「{VOICE_SHORTCUT_LABEL}」"));
        }
    }
    Ok(())
}

fn check_ai_conflict_in_object(
    root: &Path,
    object: &serde_json::Map<String, serde_json::Value>,
    platform: AiShortcutPlatform,
    target_action: AiShortcutAction,
    candidate: &AiShortcut,
    voice_supported: bool,
) -> Result<(), String> {
    let Some((_, candidate_shortcut)) = candidate.resolve(target_action, platform) else {
        return Ok(());
    };
    let active_switchers =
        active_switcher_shortcuts_from_setting(root, switcher_hotkey_from_object(object));
    if active_switchers
        .iter()
        .any(|shortcut| candidate_shortcut.same_chord(*shortcut))
    {
        return Err("已用于「方案选单快捷键」".into());
    }
    let active_english =
        active_english_switch_shortcuts_from_setting(root, english_switch_key_from_object(object));
    if active_english
        .iter()
        .any(|shortcut| candidate_shortcut.same_chord(*shortcut))
    {
        return Err("已用于「切换中英键」".into());
    }
    let mut blocked = active_switchers;
    blocked.extend(active_english);
    let current = ai_shortcuts_from_object(object, platform);
    let effective = current.resolve_all_effective_with_voice(&blocked, voice_supported);
    for (other, _, other_shortcut) in effective.ai {
        if other != target_action && candidate_shortcut.same_chord(other_shortcut) {
            return Err(format!("已用于「{}」", other.label()));
        }
    }
    if let Some((_, voice_shortcut)) = effective.voice {
        if candidate_shortcut.same_chord(voice_shortcut) {
            return Err(format!("已用于「{VOICE_SHORTCUT_LABEL}」"));
        }
    }
    Ok(())
}

/// Check whether assigning `candidate` to `target_action` collides with another
/// active AI action, the voice shortcut (when `voice_supported`), the switcher
/// hotkey, or the English switch key.
pub fn check_conflict_for_root(
    root: &Path,
    platform: AiShortcutPlatform,
    target_action: AiShortcutAction,
    candidate: &AiShortcut,
    voice_supported: bool,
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
    let effective = current.resolve_all_effective_with_voice(&blocked, voice_supported);
    for (other, _, other_shortcut) in effective.ai {
        if other != target_action && candidate_shortcut.same_chord(other_shortcut) {
            return Err(format!("已用于「{}」", other.label()));
        }
    }
    if let Some((_, voice_shortcut)) = effective.voice {
        if candidate_shortcut.same_chord(voice_shortcut) {
            return Err(format!("已用于「{VOICE_SHORTCUT_LABEL}」"));
        }
    }
    Ok(())
}

fn check_voice_conflict_in_object(
    root: &Path,
    object: &serde_json::Map<String, serde_json::Value>,
    platform: AiShortcutPlatform,
    candidate: &AiShortcut,
    voice_supported: bool,
) -> Result<(), String> {
    if !voice_supported {
        return Ok(());
    }
    let Some((_, candidate_shortcut)) = candidate.resolve_voice(platform) else {
        return Ok(());
    };
    let active_switchers =
        active_switcher_shortcuts_from_setting(root, switcher_hotkey_from_object(object));
    if active_switchers
        .iter()
        .any(|shortcut| candidate_shortcut.same_chord(*shortcut))
    {
        return Err("已用于「方案选单快捷键」".into());
    }
    let active_english =
        active_english_switch_shortcuts_from_setting(root, english_switch_key_from_object(object));
    if active_english
        .iter()
        .any(|shortcut| candidate_shortcut.same_chord(*shortcut))
    {
        return Err("已用于「切换中英键」".into());
    }
    let mut blocked = active_switchers;
    blocked.extend(active_english);
    let current = ai_shortcuts_from_object(object, platform);
    for (other, _, other_shortcut) in current.resolve_all_effective_with_voice(&blocked, true).ai {
        if candidate_shortcut.same_chord(other_shortcut) {
            return Err(format!("已用于「{}」", other.label()));
        }
    }
    Ok(())
}

/// Check whether assigning `candidate` to the voice shortcut collides with an
/// active AI action, the switcher hotkey, or the English switch key.
/// Ignored when `voice_supported` is false.
pub fn check_voice_conflict_for_root(
    root: &Path,
    platform: AiShortcutPlatform,
    candidate: &AiShortcut,
    voice_supported: bool,
) -> Result<(), String> {
    if !voice_supported {
        return Ok(());
    }
    let Some((_, candidate_shortcut)) = candidate.resolve_voice(platform) else {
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
    for (other, _, other_shortcut) in current.resolve_all_effective_with_voice(&blocked, true).ai {
        if candidate_shortcut.same_chord(other_shortcut) {
            return Err(format!("已用于「{}」", other.label()));
        }
    }
    Ok(())
}

/// Preserve unrelated settings in `keytao-ime.json` and remove `voiceHotkey`
/// when set back to the platform default.
pub fn write_voice_hotkey(
    root: &Path,
    platform: AiShortcutPlatform,
    key: &AiShortcut,
    voice_supported: bool,
) -> Result<AiShortcut, String> {
    let default_shortcut = default_voice_hotkey_spec(platform)
        .and_then(|spec| SchemaShortcut::parse(spec, "always"));
    let is_default = match key {
        AiShortcut::Default => true,
        AiShortcut::Disabled => false,
        AiShortcut::Shortcut { shortcut, .. } => {
            default_shortcut.is_some_and(|def| def.same_chord(*shortcut))
        }
    };
    crate::english_mode::try_update_ime_settings_json(
        root,
        "voice shortcut settings",
        |object| {
            check_voice_conflict_in_object(root, object, platform, key, voice_supported)?;
            if is_default {
                object.remove(VOICE_HOTKEY_SETTING);
            } else {
                let value = match key {
                    AiShortcut::Disabled => "disabled",
                    AiShortcut::Shortcut { spec, .. } => spec.as_str(),
                    AiShortcut::Default => unreachable!(),
                };
                object.insert(VOICE_HOTKEY_SETTING.into(), serde_json::json!(value));
            }
            Ok(object
                .get(VOICE_HOTKEY_SETTING)
                .and_then(|v| v.as_str())
                .map(AiShortcut::from_setting)
                .unwrap_or_default())
        },
    )
}

/// Preserve unrelated settings in `keytao-ime.json` and remove the key when set
/// back to the platform default.
pub fn write_ai_shortcut(
    root: &Path,
    platform: AiShortcutPlatform,
    action: AiShortcutAction,
    key: &AiShortcut,
    voice_supported: bool,
) -> Result<AiShortcuts, String> {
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
    crate::english_mode::try_update_ime_settings_json(root, "AI shortcut settings", |object| {
        check_ai_conflict_in_object(root, object, platform, action, key, voice_supported)?;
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
        Ok(ai_shortcuts_from_object(object, platform))
    })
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

        for bad in ["a", "Control+", "Control+UnknownKey"] {
            let err = AiShortcut::parse_voice(bad).unwrap_err();
            assert!(err.contains("语音"), "expected 语音 in error: {err}");
            assert!(!err.contains("AI"), "unexpected AI in voice error: {err}");
        }
    }
}
