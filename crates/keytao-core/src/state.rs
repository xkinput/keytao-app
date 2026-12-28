use super::*;
use serde::{Deserialize, Serialize};
use std::sync::atomic::{AtomicU8, Ordering};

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

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SchemaSwitch {
    pub name: Option<String>,
    pub options: Vec<String>,
    pub states: Vec<String>,
    pub reset: Option<i32>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SchemaSwitchSetting {
    pub schema_id: String,
    pub name: String,
    pub states: Vec<String>,
    pub value: usize,
    pub options: Vec<String>,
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
                let states = match switch.states.get(1).filter(|state| !state.is_empty()) {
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
                return Some((
                    raw_index,
                    SchemaSwitchSetting {
                        schema_id: schema_id.into(),
                        name,
                        states,
                        value,
                        options: Vec::new(),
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
            let states = labelled.into_iter().map(|(_, _, label)| label).collect();
            Some((
                raw_index,
                SchemaSwitchSetting {
                    schema_id: schema_id.into(),
                    name,
                    states,
                    value,
                    options,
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

    pub fn empty() -> Self {
        Self {
            preedit: String::new(),
            commit_preview: String::new(),
            cursor: 0,
            sel_start: 0,
            sel_end: 0,
            candidates: vec![],
            prediction: false,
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
}
