use super::*;
use serde::{Deserialize, Serialize};
use std::sync::atomic::{AtomicU8, Ordering};

/// Which source produced the current prediction list (`habit`, `ai`, or `mixed`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PredictionSource {
    Habit,
    Ai,
    Mixed,
}

fn deserialize_prediction_source<'de, D>(
    deserializer: D,
) -> Result<Option<PredictionSource>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    let value = Option::<serde_json::Value>::deserialize(deserializer)?;
    Ok(match value.as_ref().and_then(serde_json::Value::as_str) {
        Some("habit") => Some(PredictionSource::Habit),
        Some("ai") => Some(PredictionSource::Ai),
        Some("mixed") => Some(PredictionSource::Mixed),
        _ => None,
    })
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ImeState {
    pub preedit: String,
    /// librime's full commit preview, including converted segments; empty
    /// when there is no candidate.
    #[serde(default)]
    pub commit_preview: String,
    /// Caret position inside `preedit`, counted in Unicode scalars.
    ///
    /// librime reports UTF-8 byte offsets; the conversion happens here so that
    /// every frontend starts from the same unit and only has to map it to its
    /// own (UTF-16 on macOS/Windows/Android, scalars on IBus).
    pub cursor: usize,
    /// Start of the selected (already converted) range inside `preedit`, in
    /// Unicode scalars. Equal to `sel_end` when nothing is selected.
    pub sel_start: usize,
    /// End of the selected range inside `preedit`, in Unicode scalars.
    pub sel_end: usize,
    pub candidates: Vec<Candidate>,
    #[serde(default)]
    pub prediction: bool,
    /// Which source produced the current prediction list (`habit`, `ai`, or
    /// `mixed`); absent when there is no prediction list.
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_prediction_source"
    )]
    pub prediction_source: Option<PredictionSource>,
    /// True while a cloud prediction request is actively in flight for the
    /// current state so frontends can display a non-blocking loading indicator.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub prediction_loading: bool,
    /// Index of the first cloud candidate appended to page zero.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cloud_start: Option<usize>,
    #[serde(default)]
    pub cloud_focused: bool,
    pub highlighted_candidate_index: usize,
    pub page_size: usize,
    pub page: usize,
    pub is_last_page: bool,
    pub committed: Option<String>,
    #[serde(default)]
    pub delete_before: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replace_original: Option<String>,
    pub select_keys: Option<String>,
    pub ascii_mode: bool,
    /// Label of a Rime switch changed by this key, absent in ordinary snapshots.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub switch_hint: Option<String>,
    #[serde(default)]
    pub chord_composer: bool,
    /// Active Rime option/schema switch bindings and switcher hotkeys.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub schema_shortcuts: Vec<SchemaShortcut>,
    /// Active desktop AI action shortcuts (Windows and Linux).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ai_shortcuts: Vec<SchemaShortcut>,
    /// Active desktop AI shortcut action bindings matching `ai_shortcuts`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ai_bindings: Vec<ai_shortcuts::ActiveAiBinding>,
    /// AI action triggered by this key press, absent in ordinary snapshots.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ai_action: Option<ai_shortcuts::AiShortcutAction>,
    /// Active desktop voice input shortcut (Windows and Linux).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_shortcut: Option<SchemaShortcut>,
    /// Voice input toggle triggered by this key press, absent in ordinary snapshots.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub voice_toggle: bool,
    /// Configured Control and Alt keysyms that may switch mode on a solo tap.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub modifier_taps: Vec<u32>,
    #[serde(default)]
    pub schema_id: String,
    pub schema_name: String,
}

/// What a frontend allows the engine to do for the current input context.
///
/// Password fields and PIN entries must not produce a composition or teach the
/// user dictionary. Private contexts may keep composition while frontends turn
/// off their own learning-related stores.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct InputContextPolicy {
    /// Whether keys may reach librime at all. With `false` every key is
    /// reported as not accepted and no preedit or candidate is produced.
    pub composing: bool,
    /// Whether the context may contribute to user learning. Core cannot enforce
    /// this while `composing` is true because librime has no per-session
    /// no-memorize switch. The shipped KeyTao schemas set
    /// `enable_user_dict: false`; frontends also use this flag for their own
    /// clipboard and commit-history stores. A third-party schema with a user
    /// dictionary can still learn while composition remains enabled.
    pub learning: bool,
    /// Allow explicit dictionary edits when automatic learning is disabled.
    #[serde(default)]
    pub allow_explicit_word_actions: bool,
}

impl Default for InputContextPolicy {
    fn default() -> Self {
        Self {
            composing: true,
            learning: true,
            allow_explicit_word_actions: false,
        }
    }
}

impl InputContextPolicy {
    /// Policy for password, PIN and other sensitive contexts.
    pub fn sensitive() -> Self {
        Self {
            composing: false,
            learning: false,
            allow_explicit_word_actions: false,
        }
    }

    /// Policy for contexts that forbid personalization but still expect normal
    /// input, such as incognito fields.
    pub fn private() -> Self {
        Self {
            composing: true,
            learning: false,
            allow_explicit_word_actions: false,
        }
    }

    pub fn allows_candidate_word_actions(self) -> bool {
        self.composing && (self.learning || self.allow_explicit_word_actions)
    }

    /// Whether AI cloud prediction and usage metrics may run in this context.
    ///
    /// Password (`sensitive`) and incognito (`private`) editors stay blocked,
    /// while ordinary editors that only set `TYPE_TEXT_FLAG_NO_SUGGESTIONS`
    /// (e.g., QQ, WeChat, browsers, custom editors) set
    /// `allow_explicit_word_actions: true` and keep AI prediction available.
    pub fn allows_ai_prediction(self) -> bool {
        self.composing && (self.learning || self.allow_explicit_word_actions)
    }
}

/// Recording a sensitive context must never wait for deployment or be lost
/// when an engine is temporarily busy. The clear bit survives later policy
/// changes until a session can safely discard its old composition.
pub(crate) struct SessionInputPolicy(AtomicU8);

impl SessionInputPolicy {
    const CLEAR: u8 = 4;
    const EXPLICIT_WORD_ACTIONS: u8 = 8;

    pub(crate) fn new(policy: InputContextPolicy) -> Self {
        Self(AtomicU8::new(Self::encode(policy)))
    }

    fn encode(policy: InputContextPolicy) -> u8 {
        u8::from(policy.composing)
            | (u8::from(policy.learning) << 1)
            | (u8::from(policy.allow_explicit_word_actions) * Self::EXPLICIT_WORD_ACTIONS)
    }

    fn decode(bits: u8) -> InputContextPolicy {
        InputContextPolicy {
            composing: bits & 1 != 0,
            learning: bits & 2 != 0,
            allow_explicit_word_actions: bits & Self::EXPLICIT_WORD_ACTIONS != 0,
        }
    }

    pub(crate) fn current(&self) -> InputContextPolicy {
        Self::decode(self.0.load(Ordering::Acquire))
    }

    pub(crate) fn set(&self, policy: InputContextPolicy) {
        let _ = self
            .0
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |previous| {
                let clear = previous & Self::CLEAR != 0 || (previous & 1 != 0 && !policy.composing);
                Some(Self::encode(policy) | if clear { Self::CLEAR } else { 0 })
            });
    }

    pub(crate) fn take_for_engine(&self) -> (InputContextPolicy, bool) {
        let bits = self.0.fetch_and(!Self::CLEAR, Ordering::AcqRel);
        (Self::decode(bits), bits & Self::CLEAR != 0)
    }
}

/// What the librime the process is linked against can do through its own
/// entry points, as opposed to through synthesized key strokes.
///
/// A user-supplied system librime can be anything (paging and highlighting
/// arrived in 1.9), so a frontend must be able to ask instead of assume: a capability that is missing degrades to a
/// fallback that depends on the schema (a select key, `-`/`=`, `Escape`) and
/// therefore silently misbehaves on schemas that bind those keys differently.
/// Frontends disable the affected UI instead of offering a control that types
/// characters into the composition.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct EngineCapabilities {
    /// `RimeSelectCandidateOnCurrentPage`. Without it, clicking a candidate
    /// sends the matching `menu/select_keys` character.
    pub candidate_selection: bool,
    /// `RimeSelectCandidate` (selection by index in the whole list).
    pub global_candidate_selection: bool,
    /// `RimeHighlightCandidateOnCurrentPage`. Without it, moving the highlight
    /// without committing is a no-op.
    pub candidate_highlight: bool,
    /// `RimeDeleteCandidateOnCurrentPage`. Without it, forgetting a learned
    /// phrase from the candidate menu is a no-op.
    pub candidate_deletion: bool,
    /// `RimeChangePage`. Without it, paging replays the `-`/`=` bindings of the
    /// default `key_binder` preset, which many schemas do not import.
    pub native_paging: bool,
    /// `RimeCommitComposition`. Without it, committing sends `Return`.
    pub commit_composition: bool,
    /// `RimeClearComposition`. Without it, discarding sends `Escape`.
    pub clear_composition: bool,
}

impl EngineCapabilities {
    /// Everything degraded — what a frontend sees when librime is not linked
    /// in at all.
    pub const fn none() -> Self {
        Self {
            candidate_selection: false,
            global_candidate_selection: false,
            candidate_highlight: false,
            candidate_deletion: false,
            native_paging: false,
            commit_composition: false,
            clear_composition: false,
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Candidate {
    pub text: String,
    pub comment: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replace: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delete_chars: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub commit_text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub replace_tail: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SchemaInfo {
    pub id: String,
    pub name: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Deserialize)]
pub struct SchemaSwitch {
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub options: Vec<String>,
    #[serde(default)]
    pub states: Vec<String>,
    #[serde(default)]
    pub reset: Option<i32>,
}

impl Serialize for SchemaSwitch {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeStruct;
        let (title, toggle) = switch_title_and_toggle(self);
        let display_states = if self.options.is_empty() {
            let ids: Vec<&str> = self
                .name
                .as_deref()
                .filter(|name| !name.is_empty())
                .into_iter()
                .collect();
            display_switch_states(&ids, &self.states, false)
        } else {
            self.states.clone()
        };
        let mut state = serializer.serialize_struct("SchemaSwitch", 6)?;
        state.serialize_field("name", &self.name)?;
        state.serialize_field("options", &self.options)?;
        state.serialize_field("states", &display_states)?;
        state.serialize_field("reset", &self.reset)?;
        state.serialize_field("title", &title)?;
        state.serialize_field("toggle", &toggle)?;
        state.end()
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SchemaSwitchSetting {
    pub schema_id: String,
    pub name: String,
    pub states: Vec<String>,
    pub value: usize,
    pub options: Vec<String>,
    pub title: String,
    pub toggle: bool,
}

/// Option IDs with fixed switch titles: `(option_id, title, always_toggle_for_two_states)`.
const KNOWN_SWITCH_TITLES: &[(&str, &str, bool)] = &[
    ("ascii_mode", "中英文", false),
    ("ascii_punct", "标点", false),
    ("full_shape", "全半角", false),
    ("simplification", "简繁", false),
    ("simplified", "简繁", false),
    ("traditionalization", "简繁", false),
    ("traditional", "简繁", false),
    ("zh_simp", "简繁", false),
    ("zh_trad", "简繁", false),
    ("zh_hant", "简繁", false),
    ("zh_hans", "简繁", false),
    ("zh_hant_hk", "简繁", false),
    ("zh_hant_tw", "简繁", false),
    ("variants_hk", "简繁", false),
    ("trad_tw", "简繁", false),
    ("s2s", "简繁", false),
    ("s2t", "简繁", false),
    ("s2hk", "简繁", false),
    ("s2tw", "简繁", false),
    ("jffh", "简繁", false),
    ("transcription", "简繁", false),
    ("extended_charset", "字集", false),
    ("charset_filter", "字集", false),
    ("char_priority", "词序", false),
    ("search_single_char", "查词顺序", false),
    ("emoji", "表情", true),
    ("emoji_suggestion", "表情", true),
    ("emoji_cn", "表情", true),
    ("emoji_cantonese_suggestion", "表情", true),
    ("english", "英文候选", true),
    ("user_predict_off", "输入预测", false),
    ("user_predict_reorder", "输入预测", false),
    ("user_predict_post", "输入预测", false),
    ("raw_input", "编码显示", false),
    ("tone_display", "编码显示", false),
    ("full_pinyin", "编码显示", false),
    ("lssp_quanpin", "编码显示", false),
    ("lssp_ddpy", "编码显示", false),
    ("lssp_zhuyin", "编码显示", false),
    ("lssp_guoluo", "编码显示", false),
    ("lssp_translator", "编码显示", false),
    ("lsspaeo_quanpin", "编码显示", false),
    ("lsspaeo_ddpy", "编码显示", false),
    ("lsspaeo_zhuyin", "编码显示", false),
    ("lsspaeo_guoluo", "编码显示", false),
    ("lsspaeo_translator", "编码显示", false),
    ("comment_off", "候选注释", false),
    ("tone_hint", "候选注释", false),
    ("toneless_hint", "候选注释", false),
    ("fuzhu_hint", "候选注释", false),
    ("hint_off", "候选注释", false),
    ("chaifen_hint", "候选注释", false),
    ("sbb_hint", "630 提示", true),
    ("wxw_hint", "630 提示", true),
    ("sbb_disable_full", "630 全码", false),
    ("charset_comment_filter", "字集注释", true),
    ("chaifen", "拆分提示", true),
    ("mars", "火星文", true),
];

const SWITCH_OFF_MARKERS: &[&str] = &["关闭", "關閉", "关", "關", "off"];
const SWITCH_ON_MARKERS: &[&str] = &["开启", "開啓", "開啟", "开", "開", "on"];

fn strip_switch_marker<'a>(state: &'a str, markers: &[&str]) -> Option<&'a str> {
    let trimmed = state.trim();
    let lower = trimmed.to_ascii_lowercase();
    for marker in markers {
        if marker.is_ascii() {
            if let Some(rest) = lower.strip_prefix(marker) {
                let tail = &trimmed[marker.len()..];
                let ok_boundary = rest.is_empty()
                    || !rest.chars().next().is_some_and(|ch| ch.is_ascii_alphanumeric());
                if ok_boundary {
                    return Some(tail.trim_start_matches([' ', '-', '_', ':', '：']));
                }
            }
            if let Some(rest) = lower.strip_suffix(marker) {
                let head = &trimmed[..trimmed.len() - marker.len()];
                let ok_boundary = rest.is_empty()
                    || !rest.chars().next_back().is_some_and(|ch| ch.is_ascii_alphanumeric());
                if ok_boundary {
                    return Some(head.trim_end_matches([' ', '-', '_', ':', '：']));
                }
            }
        } else {
            if let Some(rest) = trimmed.strip_prefix(marker) {
                return Some(rest.trim_start_matches([' ', '-', '_', ':', '：']));
            }
            if let Some(rest) = trimmed.strip_suffix(marker) {
                return Some(rest.trim_end_matches([' ', '-', '_', ':', '：']));
            }
        }
    }
    None
}

fn common_state_affix(states: &[String]) -> Option<String> {
    if states.len() < 2 {
        return None;
    }
    let chars_list: Vec<Vec<char>> = states.iter().map(|state| state.chars().collect()).collect();
    let prefix_len = (0..chars_list[0].len())
        .take_while(|&index| {
            let ch = chars_list[0][index];
            chars_list[1..].iter().all(|chars| chars.get(index) == Some(&ch))
        })
        .count();
    let prefix: String = chars_list[0][..prefix_len].iter().collect();
    let prefix = prefix.trim();
    if prefix.chars().count() >= 2 {
        return Some(prefix.to_owned());
    }
    let min_len = chars_list.iter().map(Vec::len).min().unwrap_or(0);
    let suffix_len = (0..min_len)
        .take_while(|&offset| {
            let ch = chars_list[0][chars_list[0].len() - 1 - offset];
            chars_list[1..]
                .iter()
                .all(|chars| chars[chars.len() - 1 - offset] == ch)
        })
        .count();
    let suffix: String = chars_list[0][chars_list[0].len() - suffix_len..]
        .iter()
        .collect();
    let suffix = suffix.trim();
    if suffix.chars().count() >= 2 {
        return Some(suffix.to_owned());
    }
    None
}

fn lookup_known_switch(ids: &[&str]) -> Option<(&'static str, bool)> {
    ids.iter().find_map(|id| {
        KNOWN_SWITCH_TITLES
            .iter()
            .find(|(known_id, _, _)| known_id == id)
            .map(|&(_, title, always_toggle)| (title, always_toggle))
    })
}

fn contains_cjk(text: &str) -> bool {
    text.chars().any(|ch| ('\u{4E00}'..='\u{9FFF}').contains(&ch))
}

fn display_switch_states(ids: &[&str], states: &[String], is_radio_group: bool) -> Vec<String> {
    if !is_radio_group
        && ids == ["ascii_mode"]
        && states.len() == 2
        && !states.iter().any(|state| contains_cjk(state))
    {
        return vec!["中文".to_owned(), "英文".to_owned()];
    }
    states.to_vec()
}

fn classify_switch(ids: &[&str], states: &[String], is_radio_group: bool) -> (String, bool) {
    if states.is_empty() {
        return (String::new(), !is_radio_group);
    }
    let known = lookup_known_switch(ids);
    if is_radio_group {
        if states.len() == 1 {
            return (
                known
                    .map(|(title, _)| title.to_owned())
                    .unwrap_or_else(|| states[0].clone()),
                false,
            );
        }
        let title = known
            .map(|(title, _)| title.to_owned())
            .or_else(|| common_state_affix(states))
            .unwrap_or_else(|| "其他选项".to_owned());
        return (title, false);
    }
    if states.len() == 1 {
        return (
            known
                .map(|(title, _)| title.to_owned())
                .unwrap_or_else(|| states[0].clone()),
            true,
        );
    }
    // (a) Known option that is a choice: always a choice with the known title,
    // even when states carry 开/关 or OFF/ON markers (e.g. ascii_mode [ASCII-OFF, ASCII-ON],
    // simplification [关繁, 开繁], full_shape [关全角, 全角]).
    if let Some((known_title, false)) = known {
        return (known_title.to_owned(), false);
    }
    let off = states[0].as_str();
    let on = states[1].as_str();
    let first_off = strip_switch_marker(off, SWITCH_OFF_MARKERS);
    let first_on = strip_switch_marker(off, SWITCH_ON_MARKERS);
    let second_off = strip_switch_marker(on, SWITCH_OFF_MARKERS);
    let second_on = strip_switch_marker(on, SWITCH_ON_MARKERS);

    // (c) Reversed polarity (first state explicitly ON, or second state explicitly OFF):
    // never turn into a toggle because ON would disable the feature.
    // A single-char suffix `开`/`開` on a 2-char word like `展開` is a normal word unless
    // paired with an explicit OFF marker or a known switch.
    let standalone_first_on = first_on.is_some_and(|stem| {
        !(stem.chars().count() == 1
            && (off.trim().ends_with('开') || off.trim().ends_with('開')))
    });
    let reversed = (first_on.is_some() && second_off.is_some())
        || (second_off.is_some() && first_off.is_none() && second_on.is_none())
        || (first_on.is_some()
            && first_off.is_none()
            && second_on.is_none()
            && (known.is_some()
                || first_on == Some(on.trim())
                || standalone_first_on));
    if reversed {
        let title = if let Some((known_title, _)) = known {
            known_title.to_owned()
        } else if let (Some(a), Some(b)) = (first_on, second_off) {
            if a == b && a.chars().any(char::is_alphabetic) {
                a.to_owned()
            } else if a.chars().any(char::is_alphabetic) {
                a.to_owned()
            } else if b.chars().any(char::is_alphabetic) {
                b.to_owned()
            } else {
                off.to_owned()
            }
        } else if let Some(stem) = first_on.or(second_off) {
            if stem.chars().any(char::is_alphabetic) {
                stem.to_owned()
            } else {
                off.to_owned()
            }
        } else {
            off.to_owned()
        };
        return (title, false);
    }

    // (b) Toggle only when first state is OFF and second state is ON,
    // or known option is always a toggle and neither state contradicted it.
    if let (Some(off_stem), Some(on_stem)) = (first_off, second_on) {
        if off_stem == on_stem {
            let title = if let Some((known_title, _)) = known {
                known_title.to_owned()
            } else if off_stem.chars().any(char::is_alphabetic) {
                off_stem.to_owned()
            } else {
                on.to_owned()
            };
            return (title, true);
        }
    }
    if let Some(stem) = second_on {
        if first_off.is_none() && stem == off.trim() {
            let title = if let Some((known_title, _)) = known {
                known_title.to_owned()
            } else if stem.chars().any(char::is_alphabetic) {
                stem.to_owned()
            } else {
                on.to_owned()
            };
            return (title, true);
        }
    }
    if first_off.is_some() && second_on.is_none() {
        let title = known
            .map(|(title, _)| title.to_owned())
            .unwrap_or_else(|| on.to_owned());
        return (title, true);
    }
    if let Some((known_title, true)) = known {
        return (known_title.to_owned(), true);
    }
    (on.to_owned(), true)
}

/// Computes the display `(title, toggle)` for a raw [`SchemaSwitch`].
pub fn switch_title_and_toggle(switch: &SchemaSwitch) -> (String, bool) {
    if switch.options.is_empty() {
        let Some(name) = switch.name.as_deref().filter(|name| !name.is_empty()) else {
            return (String::new(), true);
        };
        let Some(off) = switch.states.first().filter(|state| !state.is_empty()) else {
            return (String::new(), true);
        };
        let states = match switch.states.get(1).filter(|state| !state.is_empty()) {
            Some(on) => vec![off.clone(), on.clone()],
            None => vec![off.clone()],
        };
        return classify_switch(&[name], &states, false);
    }
    let labelled: Vec<String> = switch
        .options
        .iter()
        .enumerate()
        .filter_map(|(index, option_name)| {
            if option_name.is_empty() {
                return None;
            }
            switch
                .states
                .get(index)
                .filter(|state| !state.is_empty())
                .cloned()
        })
        .collect();
    if labelled.is_empty() {
        return (String::new(), false);
    }
    let raw_ids: Vec<&str> = switch
        .options
        .iter()
        .filter(|option_name| !option_name.is_empty())
        .map(String::as_str)
        .collect();
    classify_switch(&raw_ids, &labelled, true)
}

pub(crate) fn visible_switch_settings(
    schema_id: &str,
    switches: Vec<SchemaSwitch>,
    saved_option: impl FnMut(&str, bool) -> Option<bool>,
) -> Vec<SchemaSwitchSetting> {
    visible_switch_entries(schema_id, &switches, saved_option)
        .into_iter()
        .map(|(_, setting)| setting)
        .collect()
}

pub(crate) fn visible_switch_entries(
    schema_id: &str,
    switches: &[SchemaSwitch],
    mut saved_option: impl FnMut(&str, bool) -> Option<bool>,
) -> Vec<(usize, SchemaSwitchSetting)> {
    let mut used_names = std::collections::HashSet::new();
    switches
        .iter()
        .enumerate()
        .filter_map(|(raw_index, switch)| {
            let has_reset = switch.reset.is_some_and(|value| value >= 0);
            if switch.options.is_empty() {
                let name = switch.name.as_ref().filter(|name| !name.is_empty())?.clone();
                let off = switch.states.first().filter(|state| !state.is_empty())?.clone();
                let raw_states = match switch.states.get(1).filter(|state| !state.is_empty()) {
                    Some(on) => vec![off, on.clone()],
                    None => vec![off],
                };
                let reset = switch
                    .reset
                    .filter(|&value| value >= 0)
                    .map_or(0, |value| usize::from(value != 0));
                let value = saved_option(&name, has_reset)
                    .map(usize::from)
                    .unwrap_or(reset);
                used_names.insert(name.clone());
                let (title, toggle) = classify_switch(&[name.as_str()], &raw_states, false);
                let states = display_switch_states(&[name.as_str()], &raw_states, false);
                return Some((
                    raw_index,
                    SchemaSwitchSetting {
                        schema_id: schema_id.into(),
                        name,
                        states,
                        value,
                        options: Vec::new(),
                        title,
                        toggle,
                    },
                ));
            }

            let labelled: Vec<(usize, String, String)> = switch
                .options
                .iter()
                .enumerate()
                .filter_map(|(option_index, option_name)| {
                    if option_name.is_empty() {
                        return None;
                    }
                    let label = switch
                        .states
                        .get(option_index)
                        .filter(|state| !state.is_empty())?;
                    Some((option_index, option_name.clone(), label.clone()))
                })
                .collect();
            if labelled.is_empty() {
                return None;
            }
            let mut active = None;
            let mut any_known = false;
            for (visible_index, (_, option_name, _)) in labelled.iter().enumerate() {
                if let Some(enabled) = saved_option(option_name, has_reset) {
                    any_known = true;
                    if enabled && active.is_none() {
                        active = Some(visible_index);
                    }
                }
            }
            let value = active.unwrap_or_else(|| {
                if any_known {
                    0
                } else {
                    switch
                        .reset
                        .and_then(|value| usize::try_from(value).ok())
                        .and_then(|reset_index| {
                            labelled
                                .iter()
                                .position(|(option_index, _, _)| *option_index == reset_index)
                        })
                        .unwrap_or(0)
                }
            });
            let first = labelled[0].1.clone();
            let name = if used_names.insert(first.clone()) {
                first
            } else {
                let unique = format!("{first}#{raw_index}");
                used_names.insert(unique.clone());
                unique
            };
            let options = labelled.iter().map(|(_, option_name, _)| option_name.clone()).collect();
            let states: Vec<String> = labelled.into_iter().map(|(_, _, label)| label).collect();
            let raw_ids: Vec<&str> = switch
                .options
                .iter()
                .filter(|option_name| !option_name.is_empty())
                .map(String::as_str)
                .collect();
            let (title, toggle) = classify_switch(&raw_ids, &states, true);
            Some((
                raw_index,
                SchemaSwitchSetting {
                    schema_id: schema_id.into(),
                    name,
                    states,
                    value,
                    options,
                    title,
                    toggle,
                },
            ))
        })
        .collect()
}

pub const MAX_SWITCH_OPTION_UPDATES: usize = 64;

/// Parse a JSON array of `{"name": string, "enabled": bool}` switch updates.
///
/// All-or-nothing: rejects non-arrays, empty arrays, arrays larger than
/// `MAX_SWITCH_OPTION_UPDATES`, and any entry with a missing/empty `name` or
/// non-boolean `enabled`.
pub fn parse_switch_option_updates_json(raw: &str) -> Option<Vec<(String, bool)>> {
    let value: serde_json::Value = serde_json::from_str(raw).ok()?;
    let items = value.as_array()?;
    if items.is_empty() || items.len() > MAX_SWITCH_OPTION_UPDATES {
        return None;
    }
    let mut pairs = Vec::with_capacity(items.len());
    for entry in items {
        let object = entry.as_object()?;
        let name = object.get("name")?.as_str()?;
        if name.is_empty() {
            return None;
        }
        let enabled = object.get("enabled")?.as_bool()?;
        pairs.push((name.to_owned(), enabled));
    }
    Some(pairs)
}

fn radio_option_updates(raw: &SchemaSwitch, selected: &str) -> Vec<(String, bool)> {
    let mut seen = std::collections::HashSet::new();
    let mut updates: Vec<(String, bool)> = raw
        .options
        .iter()
        .filter(|name| !name.is_empty() && name.as_str() != selected && seen.insert(name.as_str()))
        .map(|name| (name.clone(), false))
        .collect();
    updates.push((selected.to_owned(), true));
    updates
}

/// Compute the `(option_name, enabled)` updates needed to select visible state
/// `value` of a switch, clearing every sibling raw option in a radio group
/// (including unlabelled ones), matching librime's `RadioGroup::SelectOption`.
pub(crate) fn switch_option_updates(
    raw: &SchemaSwitch,
    visible: &SchemaSwitchSetting,
    value: usize,
) -> Result<Vec<(String, bool)>, String> {
    if visible.options.is_empty() {
        if value > 1 {
            return Err("Rime switch value is out of range".into());
        }
        return Ok(vec![(visible.name.clone(), value != 0)]);
    }
    let Some(selected) = visible.options.get(value) else {
        return Err("Rime switch value is out of range".into());
    };
    Ok(radio_option_updates(raw, selected))
}

/// Filter panel switch updates to options belonging to the active scheme (plus
/// KeyTao's built-in `ascii_mode` and `ascii_punct`), expanding any enabled
/// radio option through [`radio_option_updates`] so unlabelled siblings are
/// cleared consistently.
pub(crate) fn normalize_panel_switch_updates(
    raw_switches: &[SchemaSwitch],
    options: &[(String, bool)],
) -> Vec<(String, bool)> {
    let mut allowed: std::collections::HashSet<&str> = raw_switches
        .iter()
        .flat_map(|switch| switch.name.iter().chain(switch.options.iter()))
        .filter(|name| !name.is_empty())
        .map(String::as_str)
        .collect();
    allowed.insert("ascii_mode");
    allowed.insert("ascii_punct");

    let plain_switches: std::collections::HashSet<&str> = raw_switches
        .iter()
        .filter(|switch| switch.options.is_empty())
        .filter_map(|switch| switch.name.as_deref().filter(|name| !name.is_empty()))
        .chain(["ascii_mode", "ascii_punct"])
        .collect();

    let mut normalized = Vec::new();
    for (name, enabled) in options {
        if !allowed.contains(name.as_str()) {
            continue;
        }
        if let Some(raw_group) = raw_switches
            .iter()
            .find(|switch| !switch.options.is_empty() && switch.options.iter().any(|opt| opt == name))
        {
            if *enabled {
                normalized.extend(radio_option_updates(raw_group, name));
                continue;
            }
            if !plain_switches.contains(name.as_str()) {
                continue;
            }
        }
        normalized.push((name.clone(), *enabled));
    }
    // Keep the last value per option name while preserving execution order
    // (siblings off before selected option on).
    let mut last_index = std::collections::HashMap::new();
    for (index, (name, _)) in normalized.iter().enumerate() {
        last_index.insert(name.clone(), index);
    }
    normalized
        .into_iter()
        .enumerate()
        .filter(|(index, (name, _))| last_index.get(name) == Some(index))
        .map(|(_, pair)| pair)
        .collect()
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct KeyProcessResult {
    pub state: ImeState,
    pub accepted: bool,
}

impl ImeState {
    /// Display mode only. Dictionary English still has `ascii_mode == false`
    /// because its letters must reach librime and produce candidates.
    pub fn is_english_mode(&self) -> bool {
        self.ascii_mode || english_mode::is_english_schema(&self.schema_id, &self.schema_name)
    }

    pub fn is_package_switcher(&self) -> bool {
        self.schema_id == switcher_model::SCHEMA_ID
    }

    /// True when a habit-only prediction list is shown passively on desktop
    /// (before the user enters it with Down).
    pub fn is_unfocused_habit_prediction(&self) -> bool {
        self.prediction
            && self.prediction_source == Some(PredictionSource::Habit)
            && !self.cloud_focused
    }

    pub fn empty() -> Self {
        Self {
            preedit: String::new(),
            commit_preview: String::new(),
            cursor: 0,
            sel_start: 0,
            sel_end: 0,
            candidates: vec![],
            prediction: false,
            prediction_source: None,
            prediction_loading: false,
            cloud_start: None,
            cloud_focused: false,
            highlighted_candidate_index: 0,
            page_size: 0,
            page: 0,
            is_last_page: true,
            committed: None,
            delete_before: 0,
            replace_original: None,
            select_keys: None,
            ascii_mode: false,
            switch_hint: None,
            chord_composer: false,
            schema_shortcuts: Vec::new(),
            ai_shortcuts: Vec::new(),
            ai_bindings: Vec::new(),
            ai_action: None,
            voice_shortcut: None,
            voice_toggle: false,
            modifier_taps: Vec::new(),
            schema_id: String::new(),
            schema_name: String::new(),
        }
    }
}

/// Convert a UTF-8 byte offset into `text` (what librime reports) to a Unicode
/// scalar offset (what [`ImeState`] exposes). An offset that lands inside a
/// character rounds up to the next boundary; one past the end clamps to the
/// end.
pub fn char_offset_from_utf8(text: &str, byte_offset: usize) -> usize {
    if byte_offset >= text.len() {
        return text.chars().count();
    }
    text.char_indices()
        .position(|(index, _)| index >= byte_offset)
        .unwrap_or_else(|| text.chars().count())
}

/// Convert a Unicode scalar offset into `text` to a UTF-16 code unit offset,
/// the unit used by IMKit, TSF and Android's `InputConnection`.
pub fn utf16_offset_from_chars(text: &str, char_offset: usize) -> usize {
    text.chars()
        .take(char_offset)
        .map(char::len_utf16)
        .sum::<usize>()
}

/// Returns whether a Windows host-provided caret extent has usable bounds.
///
/// Width may be zero: Chromium returns width-0 rectangles for a collapsed
/// composition extent, so this must never test `right > left`. Zero or negative
/// height is the unambiguous signal that the host had no bounds.
pub fn caret_extent_is_usable(left: i32, top: i32, right: i32, bottom: i32) -> bool {
    let _ = (left, right);
    bottom > top
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn caret_extent_accepts_zero_width_collapsed_rect() {
        assert!(caret_extent_is_usable(1010, 316, 1010, 336));
    }

    #[test]
    fn caret_extent_rejects_zero_height() {
        assert!(!caret_extent_is_usable(73, 59, 73, 59));
    }

    #[test]
    fn caret_extent_rejects_all_zero() {
        assert!(!caret_extent_is_usable(0, 0, 0, 0));
    }

    #[test]
    fn caret_extent_rejects_inverted() {
        assert!(!caret_extent_is_usable(10, 40, 20, 20));
    }

    #[test]
    fn input_context_policy_defaults_to_composing() {
        assert_eq!(
            InputContextPolicy::default(),
            InputContextPolicy {
                composing: true,
                learning: true,
                allow_explicit_word_actions: false,
            }
        );
        assert_eq!(
            InputContextPolicy::sensitive(),
            InputContextPolicy {
                composing: false,
                learning: false,
                allow_explicit_word_actions: false,
            }
        );
    }

    #[test]
    fn input_context_policy_private_composes_without_learning() {
        assert_eq!(
            InputContextPolicy::private(),
            InputContextPolicy {
                composing: true,
                learning: false,
                allow_explicit_word_actions: false,
            }
        );
        assert!(!InputContextPolicy::sensitive().composing);
    }

    #[test]
    fn explicit_word_actions_are_independent_of_automatic_learning() {
        let no_suggestions = InputContextPolicy {
            allow_explicit_word_actions: true,
            ..InputContextPolicy::private()
        };
        let session = crate::SessionInputPolicy::new(no_suggestions);
        let policy = session.current();
        assert!(!policy.learning);
        assert!(policy.allows_candidate_word_actions());
        session.set(InputContextPolicy::private());
        assert!(!session.current().allows_candidate_word_actions());
        session.set(InputContextPolicy::sensitive());
        assert!(!session.current().allows_candidate_word_actions());
        assert!(InputContextPolicy::default().allows_candidate_word_actions());
    }

    #[test]
    fn cursor_offsets_are_converted_to_unicode_scalars() {
        let preedit = "中文ab";
        assert_eq!(char_offset_from_utf8(preedit, 0), 0);
        assert_eq!(char_offset_from_utf8(preedit, 3), 1);
        assert_eq!(char_offset_from_utf8(preedit, 6), 2);
        // Byte offsets inside a character clamp to its boundary, out of range
        // offsets clamp to the end.
        assert_eq!(char_offset_from_utf8(preedit, 4), 2);
        assert_eq!(char_offset_from_utf8(preedit, 999), 4);
        assert_eq!(char_offset_from_utf8("", 0), 0);
    }

    #[test]
    fn char_offsets_convert_to_utf16_units() {
        assert_eq!(utf16_offset_from_chars("中文ab", 2), 2);
        assert_eq!(utf16_offset_from_chars("中文ab", 4), 4);
        // Astral characters take two UTF-16 units.
        assert_eq!(utf16_offset_from_chars("𝄞a", 1), 2);
        assert_eq!(utf16_offset_from_chars("𝄞a", 9), 3);
    }

    #[test]
    fn multiline_offsets_preserve_newlines_and_surrogate_pairs() {
        for text in [
            "甲😀尾\n乙末\n丙终",
            "甲😀尾\r\n乙末\r\n丙终",
            "甲😀尾\r乙末\r丙终",
        ] {
            let mut bytes = 0;
            let mut units = 0;
            for (chars, ch) in text.chars().enumerate() {
                assert_eq!(char_offset_from_utf8(text, bytes), chars);
                assert_eq!(utf16_offset_from_chars(text, chars), units);
                bytes += ch.len_utf8();
                units += ch.len_utf16();
            }
            assert_eq!(
                utf16_offset_from_chars(text, usize::MAX),
                text.encode_utf16().count()
            );
        }
    }

    #[test]
    fn parse_switch_option_updates_json_enforces_all_or_nothing_and_limit() {
        assert!(parse_switch_option_updates_json("").is_none());
        assert!(parse_switch_option_updates_json("[]").is_none());
        assert!(parse_switch_option_updates_json("{}").is_none());
        assert!(parse_switch_option_updates_json(r#"[{"name":"","enabled":true}]"#).is_none());
        assert!(parse_switch_option_updates_json(
            r#"[{"name":"s2s","enabled":false},{"name":"s2t","enabled":"nope"}]"#
        )
        .is_none());
        let over = serde_json::Value::Array(
            (0..=MAX_SWITCH_OPTION_UPDATES)
                .map(|_| serde_json::json!({"name": "s2t", "enabled": true}))
                .collect(),
        )
        .to_string();
        assert!(parse_switch_option_updates_json(&over).is_none());
        let exact = serde_json::Value::Array(
            (0..MAX_SWITCH_OPTION_UPDATES)
                .map(|_| serde_json::json!({"name": "s2t", "enabled": true}))
                .collect(),
        )
        .to_string();
        assert_eq!(
            parse_switch_option_updates_json(&exact).unwrap().len(),
            MAX_SWITCH_OPTION_UPDATES
        );
        assert_eq!(
            parse_switch_option_updates_json(
                r#"[{"name":"s2s","enabled":false},{"name":"s2t","enabled":true}]"#
            ),
            Some(vec![("s2s".into(), false), ("s2t".into(), true)])
        );
    }

    #[test]
    fn switch_option_updates_clears_unlabelled_siblings_and_handles_single_state_toggle() {
        let radio = SchemaSwitch {
            name: None,
            options: vec!["s2s".into(), "s2t".into(), "s2tw".into()],
            states: vec!["简体".into(), "通繁".into()],
            reset: Some(2),
        };
        let visible = visible_switch_entries("demo", std::slice::from_ref(&radio), |name, _| {
            Some(name == "s2tw")
        });
        assert_eq!(visible.len(), 1);
        assert_eq!(
            switch_option_updates(&radio, &visible[0].1, 1).unwrap(),
            vec![
                ("s2s".into(), false),
                ("s2tw".into(), false),
                ("s2t".into(), true),
            ]
        );

        let one_state = SchemaSwitch {
            name: Some("single".into()),
            options: Vec::new(),
            states: vec!["仅一态".into()],
            reset: Some(0),
        };
        let visible = visible_switch_entries("demo", std::slice::from_ref(&one_state), |_, _| None);
        assert_eq!(visible.len(), 1);
        assert_eq!(visible[0].1.states, vec!["仅一态"]);
        assert_eq!(
            switch_option_updates(&one_state, &visible[0].1, 1).unwrap(),
            vec![("single".into(), true)]
        );
        assert!(switch_option_updates(&one_state, &visible[0].1, 2).is_err());

        // Direct enabled:false on a radio-only option is ignored so the group is
        // never left with zero options enabled; plain switches still accept false.
        assert!(normalize_panel_switch_updates(
            std::slice::from_ref(&radio),
            &[("s2t".into(), false)],
        )
        .is_empty());
        assert_eq!(
            normalize_panel_switch_updates(
                std::slice::from_ref(&one_state),
                &[("single".into(), false)],
            ),
            vec![("single".into(), false)]
        );
    }

    #[test]
    fn switch_titles_cover_wanxiang_keytao_and_rules_2_to_7() {
        let plain = |name: &str, states: &[&str]| SchemaSwitch {
            name: Some(name.into()),
            options: Vec::new(),
            states: states.iter().map(|s| (*s).into()).collect(),
            reset: None,
        };
        let group = |options: &[&str], states: &[&str]| SchemaSwitch {
            name: None,
            options: options.iter().map(|s| (*s).into()).collect(),
            states: states.iter().map(|s| (*s).into()).collect(),
            reset: None,
        };

        let wanxiang = vec![
            plain("ascii_mode", &["中文", "英文"]),
            plain("ascii_punct", &["中标", "英标"]),
            plain("full_shape", &["半角", "全角"]),
            plain("emoji", &["表情关", "表情开"]),
            plain("english_chinese", &["翻译关", "英译中"]),
            group(
                &["user_predict_off", "user_predict_reorder", "user_predict_post"],
                &["关闭预测", "上下文调频", "弹出预测"],
            ),
            group(
                &["raw_input", "tone_display", "full_pinyin"],
                &["原编码", "有声调", "无声调"],
            ),
            group(&["s2s", "s2t", "s2hk", "s2tw"], &["简体", "通繁", "港繁", "臺繁"]),
            plain("abbrev", &["简码关", "简码开"]),
            group(
                &["comment_off", "tone_hint", "toneless_hint"],
                &["注释关", "有声调", "无声调"],
            ),
            plain("super_tips", &["提示关", "提示开"]),
            plain("charset_filter", &["大字集", "小字集"]),
            plain("char_priority", &["词组先", "单字先"]),
            plain("english", &["英文关", "英文开"]),
        ];
        let wanxiang_settings = visible_switch_settings("wanxiang", wanxiang.clone(), |_, _| None);
        let wanxiang_pairs: Vec<(&str, bool)> = wanxiang_settings
            .iter()
            .map(|s| (s.title.as_str(), s.toggle))
            .collect();
        assert_eq!(
            wanxiang_pairs,
            vec![
                ("中英文", false),
                ("标点", false),
                ("全半角", false),
                ("表情", true),
                ("英译中", true),
                ("输入预测", false),
                ("编码显示", false),
                ("简繁", false),
                ("简码", true),
                ("候选注释", false),
                ("提示", true),
                ("字集", false),
                ("词序", false),
                ("英文候选", true),
            ]
        );
        let wanxiang_unique: std::collections::HashSet<&str> =
            wanxiang_settings.iter().map(|s| s.title.as_str()).collect();
        assert_eq!(wanxiang_unique.len(), wanxiang_settings.len());

        let keytao = vec![
            plain("ascii_mode", &["中文", "西文"]),
            plain("full_shape", &["半角", "全角"]),
            plain("simplification", &["简体", "繁體"]),
            plain("emoji_cn", &["关表情", "开表情"]),
            plain("danzi_mode", &["词组", "单字"]),
            plain("sbb_hint", &["关₆₃₀", "开₆₃₀"]),
            plain("sbb_disable_full", &["开₆₃₀全码", "关₆₃₀全码"]),
            plain("topup_hint", &["关顶功提示", "开顶功提示"]),
        ];
        let keytao_settings = visible_switch_settings("keytao", keytao, |_, _| None);
        let keytao_pairs: Vec<(&str, bool)> = keytao_settings
            .iter()
            .map(|s| (s.title.as_str(), s.toggle))
            .collect();
        assert_eq!(
            keytao_pairs,
            vec![
                ("中英文", false),
                ("全半角", false),
                ("简繁", false),
                ("表情", true),
                ("单字", true),
                ("630 提示", true),
                ("630 全码", false),
                ("顶功提示", true),
            ]
        );
        let keytao_unique: std::collections::HashSet<&str> =
            keytao_settings.iter().map(|s| s.title.as_str()).collect();
        assert_eq!(keytao_unique.len(), keytao_settings.len());

        // Rule 2: stem + on/off (suffix, prefix, English, stem without letters).
        assert_eq!(switch_title_and_toggle(&plain("x", &["表情关", "表情开"])), ("表情".into(), true));
        assert_eq!(switch_title_and_toggle(&plain("x", &["关表情", "开表情"])), ("表情".into(), true));
        assert_eq!(switch_title_and_toggle(&plain("x", &["Emoji OFF", "Emoji ON"])), ("Emoji".into(), true));
        assert_eq!(switch_title_and_toggle(&plain("x", &["关₆₃₀", "开₆₃₀"])), ("开₆₃₀".into(), true));
        // Rule 3: only off state says 关/off.
        assert_eq!(switch_title_and_toggle(&plain("x", &["翻译关", "英译中"])), ("英译中".into(), true));
        // Rule 4: two real choices, known from table.
        assert_eq!(switch_title_and_toggle(&plain("full_shape", &["半角", "全角"])), ("全半角".into(), false));
        // Rule 5: two real choices, not in table.
        assert_eq!(switch_title_and_toggle(&plain("fold_comments", &["展開", "疊起"])), ("疊起".into(), true));
        // Rule 6: one state.
        assert_eq!(switch_title_and_toggle(&plain("one_state", &["仅一态"])), ("仅一态".into(), true));
        // Rule 7: unknown multi-option group -> common affix >= 2 chars, else 其他选项.
        assert_eq!(
            switch_title_and_toggle(&group(&["m1", "m2", "m3"], &["拼音模式", "五笔模式", "笔画模式"])),
            ("模式".into(), false)
        );
        assert_eq!(
            switch_title_and_toggle(&group(&["a", "b", "c"], &["甲", "乙", "丙"])),
            ("其他选项".into(), false)
        );

        // Mobile JSON carries `title` and `toggle` alongside raw fields.
        let json: serde_json::Value = serde_json::to_value(&wanxiang[0]).unwrap();
        assert_eq!(json["name"], "ascii_mode");
        assert_eq!(json["title"], "中英文");
        assert_eq!(json["toggle"], false);
        let toggle_json: serde_json::Value = serde_json::to_value(&wanxiang[3]).unwrap();
        assert_eq!(toggle_json["title"], "表情");
        assert_eq!(toggle_json["toggle"], true);

        // Regression (a): known choice options ALWAYS remain choices even with 开/关 or OFF/ON.
        let melt_eng_ascii = plain("ascii_mode", &["ASCII-OFF", "ASCII-ON"]);
        let melt_settings = visible_switch_settings("melt_eng", vec![melt_eng_ascii.clone()], |_, _| None);
        assert_eq!(melt_settings[0].title, "中英文");
        assert!(!melt_settings[0].toggle);
        assert_eq!(melt_settings[0].states, vec!["中文", "英文"]);
        let melt_json: serde_json::Value = serde_json::to_value(&melt_eng_ascii).unwrap();
        assert_eq!(melt_json["title"], "中英文");
        assert_eq!(melt_json["toggle"], false);
        assert_eq!(melt_json["states"], serde_json::json!(["中文", "英文"]));
        // Option write semantics to librime stay identical (0 -> false, 1 -> true).
        assert_eq!(
            switch_option_updates(&melt_eng_ascii, &melt_settings[0], 1).unwrap(),
            vec![("ascii_mode".into(), true)]
        );
        assert_eq!(
            switch_option_updates(&melt_eng_ascii, &melt_settings[0], 0).unwrap(),
            vec![("ascii_mode".into(), false)]
        );

        let en_only_ascii = plain("ascii_mode", &["CN", "EN"]);
        let en_only_settings = visible_switch_settings("demo", vec![en_only_ascii], |_, _| None);
        assert_eq!(en_only_settings[0].title, "中英文");
        assert!(!en_only_settings[0].toggle);
        assert_eq!(en_only_settings[0].states, vec!["中文", "英文"]);

        assert_eq!(
            switch_title_and_toggle(&plain("simplification", &["关繁", "开繁"])),
            ("简繁".into(), false)
        );
        assert_eq!(
            switch_title_and_toggle(&plain("full_shape", &["关全角", "全角"])),
            ("全半角".into(), false)
        );
        assert_eq!(
            switch_title_and_toggle(&plain("ascii_punct", &["关英标", "开英标"])),
            ("标点".into(), false)
        );
        assert_eq!(
            switch_title_and_toggle(&plain("extended_charset", &["关扩展", "开扩展"])),
            ("字集".into(), false)
        );

        // Regression (c): reversed ON/OFF states (first ON, second OFF, or first ON with unmarked second)
        // become choices with raw states.
        for (opt, states, expected_title) in [
            ("emoji", ["开表情", "关表情"], "表情"),
            ("emoji", ["开表情", "无表情"], "表情"),
            ("chaifen", ["拆分开", "拆分关"], "拆分提示"),
            ("chaifen", ["拆分开", "隐藏"], "拆分提示"),
            ("english", ["英文开", "英文关"], "英文候选"),
            ("custom_tip", ["开提示", "关提示"], "提示"),
            ("custom_on", ["开提示", "无"], "提示"),
            ("custom_en", ["Emoji ON", "Emoji OFF"], "Emoji"),
        ] {
            let sw = plain(opt, &states);
            let s = &visible_switch_settings("demo", vec![sw], |_, _| None)[0];
            assert_eq!(s.title, expected_title, "opt={opt} states={states:?}");
            assert!(!s.toggle, "reversed opt={opt} states={states:?} must not be toggle");
            assert_eq!(s.states, vec![states[0], states[1]]);
        }

        // Complete table of all switches across repository schemas and test fixtures.
        let repo_schemas: &[(&str, &str, Vec<(&str, &[&str], &str, bool, &[&str])>)] = &[
            (
                "wanxiang-basic",
                include_str!("../../keytao-app-core/src/wanxiang-basic.schema.yaml"),
                vec![
                    ("ascii_mode", &["中文", "英文"], "中英文", false, &["中文", "英文"]),
                    ("full_shape", &["半角", "全角"], "全半角", false, &["半角", "全角"]),
                    ("ascii_punct", &["中标", "英标"], "标点", false, &["中标", "英标"]),
                ],
            ),
            (
                "caps_lock/keytao",
                include_str!("../tests/fixtures/caps_lock/keytao.schema.yaml"),
                vec![("ascii_mode", &["Chinese", "English"], "中英文", false, &["中文", "英文"])],
            ),
            (
                "chord/keytao-bj",
                include_str!("../tests/fixtures/chord/keytao-bj.schema.yaml"),
                vec![("ascii_mode", &["Chinese", "English"], "中英文", false, &["中文", "英文"])],
            ),
            (
                "keytao_pinyin_t9",
                include_str!("../../../flutter_app/assets/keytao_pinyin_t9.schema.yaml"),
                vec![
                    ("ascii_mode", &["中文", "西文"], "中英文", false, &["中文", "西文"]),
                    ("simplification", &["繁體", "简体"], "简繁", false, &["繁體", "简体"]),
                ],
            ),
        ];
        for (schema_name, yaml_text, expected) in repo_schemas {
            let parsed: serde_yaml::Value = serde_yaml::from_str(yaml_text).unwrap();
            let raw_switches: Vec<SchemaSwitch> = parsed
                .get("switches")
                .and_then(|v| serde_yaml::from_value(v.clone()).ok())
                .unwrap_or_default();
            let actual = visible_switch_settings(schema_name, raw_switches, |_, _| None);
            assert_eq!(actual.len(), expected.len(), "schema {schema_name}");
            for (got, (exp_opt, _raw_states, exp_title, exp_toggle, exp_states)) in
                actual.iter().zip(expected.iter())
            {
                assert_eq!(got.name, *exp_opt, "schema {schema_name}");
                assert_eq!(got.title, *exp_title, "schema {schema_name}/{exp_opt}");
                assert_eq!(got.toggle, *exp_toggle, "schema {schema_name}/{exp_opt}");
                let exp_vec: Vec<String> = exp_states.iter().map(|s| (*s).to_owned()).collect();
                assert_eq!(got.states, exp_vec, "schema {schema_name}/{exp_opt}");
            }
        }
    }
}
