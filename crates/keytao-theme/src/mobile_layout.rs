//! Mobile soft keyboard layout.
//!
//! The soft keyboard is an Android/iOS adapter concern: rows, layers, swipe and
//! long press commands only mean something to a platform that draws its own
//! keys. It therefore lives in its own document (`keyboard.yaml`) and its own
//! resolved model, and never becomes part of the cross-platform
//! [`ResolvedImeTheme`](crate::ResolvedImeTheme), which stays limited to
//! candidate panel and mode hint semantics.
//!
//! For backwards compatibility a legacy `theme.yaml` carrying a `keyboard:`
//! section is still accepted as a layout source: pass its path to
//! [`resolve_mobile_layout_from_paths`].

use serde::{Deserialize, Deserializer, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
};

use crate::{assign, clamp};

pub const KEYBOARD_SOURCE_VERSION: u32 = 2;
pub const KEY_RULES_VERSION: &str = "v2";
pub const DEFAULT_KEYBOARD_ID: &str = "keytao.qwerty26";
pub const DEFAULT_KEYBOARD_NAME: &str = "标准 26 键";
pub const DEFAULT_MOBILE_LAYOUT_YAML: &str = include_str!("../default-keyboard.yaml");

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MobileNumberRowMode {
    #[default]
    Auto,
    Embedded,
    Hidden,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileKeyGroupStyle {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub background: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub foreground: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hint_foreground: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub border_color: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileKeyGroup {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub light: Option<MobileKeyGroupStyle>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dark: Option<MobileKeyGroupStyle>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileKeySlots {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub top_left: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub top_center: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub top_right: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub center_left: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub center_right: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label_sub: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bottom_left: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bottom_center: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bottom_right: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub bottom_lines: Vec<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileKeyMnemonic {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub top: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub top_badge: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub bottom_lines: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tone: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    #[serde(default = "default_true")]
    pub hide_regular_slots: bool,
}

fn default_true() -> bool {
    true
}

impl MobileKeyMnemonic {
    pub fn is_non_empty(&self) -> bool {
        self.top.as_deref().is_some_and(|s| !s.is_empty())
            || self.top_badge.as_deref().is_some_and(|s| !s.is_empty())
            || self.bottom_lines.iter().any(|line| !line.is_empty())
            || self.group.as_deref().is_some_and(|s| !s.is_empty())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileToolbarButton {
    pub id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub action: Option<MobileCommand>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub long_press: Option<MobileCommand>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
    #[serde(default = "default_true")]
    pub enabled: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileKeyboardMeta {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub variant_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub recommended_schemas: Vec<String>,
}

/// Non-fatal or fallback diagnostic attached when active keyboard resolution
/// had to repair damaged fields or fall back from the active file.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct KeyboardProblem {
    pub code: String,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub requested_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub requested_variant: Option<String>,
    #[serde(default)]
    pub can_reapply: bool,
    #[serde(default)]
    pub fell_back_to_default: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MobileLayout {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub variant_id: Option<String>,
    pub name: String,
    #[serde(default)]
    pub built_in: bool,
    #[serde(default)]
    pub adaptive_height: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub key_rules: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub author: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub recommended_schemas: Vec<String>,
    pub has_mnemonics: bool,
    pub number_row: MobileNumberRowMode,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub key_groups: BTreeMap<String, MobileKeyGroup>,
    pub height: f32,
    pub candidate_bar_height: f32,
    /// Fixed cross-platform row height for clipboard-history entries.
    pub clipboard_row_height: f32,
    /// Fixed cross-platform hit width for each clipboard delete affordance.
    pub clipboard_delete_hit_width: f32,
    pub bottom_inset: f32,
    pub horizontal_gap: f32,
    pub vertical_gap: f32,
    pub outer_inset: f32,
    pub max_key_height: f32,
    pub symbol_auto_return: bool,
    /// Top hint position: left|center|right; None or unknown means left.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hint_align: Option<String>,
    /// Bottom hint position: left|center|right; None or unknown means right.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bottom_hint_align: Option<String>,
    pub phrases: Vec<String>,
    /// Custom candidate toolbar buttons (empty = platform built-in defaults).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub toolbar_buttons: Vec<MobileToolbarButton>,
    pub floating: MobileFloatingLayout,
    pub rows: Vec<Vec<MobileKey>>,
    /// English letter rows: the keyboard's own `asciiRows`, else the bundled QWERTY.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ascii_rows: Vec<Vec<MobileKey>>,
    pub number_rows: Vec<Vec<MobileKey>>,
    pub symbol_rows: Vec<Vec<MobileKey>>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub layers: BTreeMap<String, Vec<Vec<MobileKey>>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub problem: Option<KeyboardProblem>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MobileFloatingLayout {
    pub margin: f32,
    pub portrait: MobileFloatingProfile,
    pub landscape: MobileFloatingProfile,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct MobileFloatingProfile {
    pub enabled: bool,
    pub scale: f32,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileKey {
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accessibility_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub icon: Option<MobileKeyIcon>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ascii_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ascii_value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rime_value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hint: Option<String>,
    /// Display-only bottom hint; never part of any gesture fallback.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bottom_hint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weight: Option<f32>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_lossy_key_gap"
    )]
    pub gap_left: Option<f32>,
    #[serde(
        default,
        skip_serializing_if = "Option::is_none",
        deserialize_with = "deserialize_lossy_key_gap"
    )]
    pub gap_right: Option<f32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub style: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub slots: Option<Box<MobileKeySlots>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mnemonic: Option<Box<MobileKeyMnemonic>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub action: Option<Box<MobileCommand>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ascii_action: Option<Box<MobileCommand>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub swipe_up: Option<Box<MobileCommand>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub swipe_down: Option<Box<MobileCommand>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub swipe_left: Option<Box<MobileCommand>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub swipe_right: Option<Box<MobileCommand>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub long_press: Option<Box<MobileCommand>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ascii_long_press: Option<Box<MobileCommand>>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub alternates: Vec<MobileKeyAlternate>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ascii_alternates: Vec<MobileKeyAlternate>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub row_span: Option<u8>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stack_item_height: Option<f32>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub stack: Vec<MobileKeyStackItem>,
}

/// Presentation of a Shift or Backspace key without changing its action.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MobileKeyIcon {
    Filled,
    Label,
    #[serde(other)]
    Outline,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileKeyStackItem {
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ascii_label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ascii_value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rime_value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub action: Option<MobileCommand>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ascii_action: Option<MobileCommand>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileKeyAlternate {
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rime_value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub action: Option<MobileCommand>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MobileCommand {
    #[serde(rename = "type")]
    pub command_type: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fallback_value: Option<String>,
}

impl Default for MobileLayout {
    fn default() -> Self {
        Self {
            id: DEFAULT_KEYBOARD_ID.into(),
            variant_id: None,
            name: DEFAULT_KEYBOARD_NAME.into(),
            built_in: false,
            adaptive_height: false,
            key_rules: None,
            author: None,
            description: None,
            recommended_schemas: Vec::new(),
            has_mnemonics: false,
            number_row: MobileNumberRowMode::Auto,
            key_groups: BTreeMap::new(),
            height: 238.0,
            candidate_bar_height: 50.0,
            clipboard_row_height: 44.0,
            clipboard_delete_hit_width: 44.0,
            bottom_inset: 0.0,
            horizontal_gap: 4.0,
            vertical_gap: 6.0,
            outer_inset: 6.0,
            max_key_height: 54.0,
            symbol_auto_return: false,
            hint_align: None,
            bottom_hint_align: None,
            phrases: vec!["谢谢", "好的", "收到", "稍等", "我在路上"]
                .into_iter()
                .map(str::to_owned)
                .collect(),
            toolbar_buttons: Vec::new(),
            floating: MobileFloatingLayout::default(),
            rows: Vec::new(),
            ascii_rows: Vec::new(),
            number_rows: Vec::new(),
            symbol_rows: Vec::new(),
            layers: BTreeMap::new(),
            problem: None,
        }
    }
}

impl Default for MobileFloatingLayout {
    fn default() -> Self {
        Self {
            margin: 8.0,
            portrait: MobileFloatingProfile {
                enabled: false,
                scale: 0.88,
            },
            landscape: MobileFloatingProfile {
                enabled: true,
                scale: 0.62,
            },
        }
    }
}

pub fn default_mobile_layout_yaml() -> &'static str {
    DEFAULT_MOBILE_LAYOUT_YAML
}

/// Resolves the mobile keyboard layout from the builtin default plus up to two
/// overlays. Each path may be a `keyboard.yaml` document or a legacy
/// `theme.yaml` that still carries a `keyboard:` section.
///
/// A missing path is skipped, but any other read failure is returned: the
/// bundled default is not the user's layout, and the IMEs cache whatever this
/// returns under the file's stat signature until the file changes.
pub fn resolve_mobile_layout_from_paths(
    default_layout_path: Option<&Path>,
    user_layout_path: Option<&Path>,
) -> std::io::Result<MobileLayout> {
    if default_layout_path.is_none() {
        let Some(path) = user_layout_path else {
            return Ok(crate::keyboard_store::default_builtin_layout());
        };
        return crate::keyboard_store::resolve_active_keyboard_io(path).map(|r| r.layout);
    }

    let mut layout = bundled_layout(true);
    let mut loaded_any = false;
    let mut from_builtin = false;
    let mut explicit_adaptive_height = None;
    for path in [default_layout_path, user_layout_path]
        .into_iter()
        .flatten()
    {
        let content = match fs::read_to_string(path) {
            Ok(content) => content,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        loaded_any = true;
        if content == DEFAULT_MOBILE_LAYOUT_YAML {
            layout = crate::keyboard_store::default_builtin_layout();
            from_builtin = true;
            explicit_adaptive_height = Some(layout.adaptive_height);
            continue;
        }
        if let Some(builtin) =
            crate::keyboard_store::resolve_compiled_builtin_for_path(path, &content)
        {
            layout = builtin;
            from_builtin = true;
            explicit_adaptive_height = Some(layout.adaptive_height);
            continue;
        }
        from_builtin = false;
        let parsed = parse_mobile_layout_yaml_tolerant(&content);
        if !parsed.warnings.is_empty() {
            let (hint_id, _) = extract_header_hints(&content);
            log_keyboard_fallback(
                hint_id.as_deref().unwrap_or(&layout.id),
                "field_repaired",
                &parsed.warnings.join("; "),
            );
        }
        if let Some(partial) = parsed.partial {
            if partial.adaptive_height.is_some() {
                explicit_adaptive_height = partial.adaptive_height;
            }
            layout.apply(partial);
        }
    }
    if !loaded_any {
        return Ok(crate::keyboard_store::default_builtin_layout());
    }
    layout.built_in = from_builtin;
    layout.adaptive_height = explicit_adaptive_height.unwrap_or(from_builtin);
    Ok(sanitize(layout))
}

/// Resolves a mobile keyboard layout directly from a YAML or JSON document
/// overlaid onto the bundled default layout (unless `inheritsDefaultLayers` is false).
pub fn resolve_mobile_layout_from_yaml(content: &str) -> MobileLayout {
    resolve_mobile_layout_from_yaml_with_built_in(content, false)
}

pub(crate) fn resolve_mobile_layout_from_partial(
    partial: PartialMobileLayout,
    built_in: bool,
) -> MobileLayout {
    let inherits_default = partial.inherits_default_layers.unwrap_or(true);
    let explicit_adaptive = partial.adaptive_height;
    let mut layout = bundled_layout(inherits_default);
    layout.apply(partial);
    layout.built_in = built_in;
    layout.adaptive_height = explicit_adaptive.unwrap_or(built_in);
    sanitize(layout)
}

pub(crate) fn resolve_mobile_layout_from_yaml_with_built_in(
    content: &str,
    built_in: bool,
) -> MobileLayout {
    let parsed = parse_mobile_layout_yaml_tolerant(content);
    if !parsed.warnings.is_empty() {
        let (hint_id, _) = extract_header_hints(content);
        log_keyboard_fallback(
            hint_id.as_deref().unwrap_or(DEFAULT_KEYBOARD_ID),
            "field_repaired",
            &parsed.warnings.join("; "),
        );
    }
    match parsed.partial {
        Some(partial) => resolve_mobile_layout_from_partial(partial, built_in),
        None => {
            let mut layout = bundled_layout(true);
            layout.built_in = built_in;
            layout.adaptive_height = built_in;
            sanitize(layout)
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct PreviewLayout<'a> {
    id: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    variant_id: Option<&'a str>,
    name: &'a str,
    built_in: bool,
    adaptive_height: bool,
    has_mnemonics: bool,
    number_row: MobileNumberRowMode,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    key_groups: &'a BTreeMap<String, MobileKeyGroup>,
    height: f32,
    candidate_bar_height: f32,
    horizontal_gap: f32,
    vertical_gap: f32,
    outer_inset: f32,
    max_key_height: f32,
    #[serde(skip_serializing_if = "Option::is_none")]
    hint_align: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    bottom_hint_align: Option<&'a str>,
    rows: &'a [Vec<MobileKey>],
}

/// Compact JSON containing only the fields needed for keyboard card previews
/// (omitting symbolRows/numberRows/layers to keep library responses fast and tiny).
pub fn mobile_layout_preview_json(layout: &MobileLayout) -> Result<String, serde_json::Error> {
    serde_json::to_string(&PreviewLayout {
        id: &layout.id,
        variant_id: layout.variant_id.as_deref(),
        name: &layout.name,
        built_in: layout.built_in,
        adaptive_height: layout.adaptive_height,
        has_mnemonics: layout.has_mnemonics,
        number_row: layout.number_row,
        key_groups: &layout.key_groups,
        height: layout.height,
        candidate_bar_height: layout.candidate_bar_height,
        horizontal_gap: layout.horizontal_gap,
        vertical_gap: layout.vertical_gap,
        outer_inset: layout.outer_inset,
        max_key_height: layout.max_key_height,
        hint_align: layout.hint_align.as_deref(),
        bottom_hint_align: layout.bottom_hint_align.as_deref(),
        rows: &layout.rows,
    })
}

pub(crate) struct MobileLayoutPreviewData {
    pub id: String,
    pub variant_id: Option<String>,
    pub name: String,
    pub description: Option<String>,
    pub built_in: bool,
    pub adaptive_height: bool,
    pub has_mnemonics: bool,
    pub recommended_schemas: Vec<String>,
    pub number_row: MobileNumberRowMode,
    pub key_groups: BTreeMap<String, MobileKeyGroup>,
    pub height: f32,
    pub candidate_bar_height: f32,
    pub horizontal_gap: f32,
    pub vertical_gap: f32,
    pub outer_inset: f32,
    pub max_key_height: f32,
    pub hint_align: Option<String>,
    pub bottom_hint_align: Option<String>,
    pub rows: Vec<Vec<MobileKey>>,
}

impl MobileLayoutPreviewData {
    pub(crate) fn to_preview_json(&self) -> Result<String, serde_json::Error> {
        serde_json::to_string(&PreviewLayout {
            id: &self.id,
            variant_id: self.variant_id.as_deref(),
            name: &self.name,
            built_in: self.built_in,
            adaptive_height: self.adaptive_height,
            has_mnemonics: self.has_mnemonics,
            number_row: self.number_row,
            key_groups: &self.key_groups,
            height: self.height,
            candidate_bar_height: self.candidate_bar_height,
            horizontal_gap: self.horizontal_gap,
            vertical_gap: self.vertical_gap,
            outer_inset: self.outer_inset,
            max_key_height: self.max_key_height,
            hint_align: self.hint_align.as_deref(),
            bottom_hint_align: self.bottom_hint_align.as_deref(),
            rows: &self.rows,
        })
    }
}

/// Resolves only the fields needed by keyboard list cards and previews without
/// parsing or cloning the inherited emoji/symbol layers from `default-keyboard.yaml`.
pub(crate) fn resolve_mobile_layout_preview_from_partial(
    partial: PartialMobileLayout,
    built_in: bool,
    default_rows_cache: &mut Option<Vec<Vec<MobileKey>>>,
) -> MobileLayoutPreviewData {
    let inherits_default = partial.inherits_default_layers.unwrap_or(true);
    let adaptive_height = partial.adaptive_height.unwrap_or(built_in);
    let mut id = DEFAULT_KEYBOARD_ID.to_string();
    let mut variant_id = None;
    let mut name = DEFAULT_KEYBOARD_NAME.to_string();
    let mut description = None;
    let mut recommended_schemas = Vec::new();
    if let Some(meta) = partial.meta {
        if let Some(mid) = meta.id.filter(|s| !s.trim().is_empty()) {
            id = mid;
        }
        if let Some(mname) = meta.name.filter(|s| !s.trim().is_empty()) {
            name = mname;
        }
        if meta.description.is_some() {
            description = meta.description;
        }
        if !meta.recommended_schemas.is_empty() {
            recommended_schemas = meta.recommended_schemas;
        }
    }
    if let Some(kid) = partial.keyboard_id.filter(|s| !s.trim().is_empty()) {
        id = kid;
    }
    if let Some(kvar) = partial.keyboard_variant.filter(|s| !s.trim().is_empty()) {
        variant_id = Some(kvar);
    }
    if let Some(kname) = partial.keyboard_name.filter(|s| !s.trim().is_empty()) {
        name = kname;
    }
    if id.trim().is_empty() {
        id = DEFAULT_KEYBOARD_ID.to_string();
    }
    if name.trim().is_empty() {
        name = DEFAULT_KEYBOARD_NAME.to_string();
    }

    let mut rows = partial
        .rows
        .filter(|rows| rows.iter().any(|row| !row.is_empty()))
        .unwrap_or_default();
    if rows.is_empty() && inherits_default {
        let cached = default_rows_cache
            .get_or_insert_with(|| default_rows_and_scalars().rows.unwrap_or_default());
        rows = cached.clone();
    }
    for key in rows.iter_mut().flatten() {
        sanitize_key(key);
    }

    let has_row_mnemonics = rows.iter().flatten().any(|key| {
        key.mnemonic
            .as_deref()
            .is_some_and(MobileKeyMnemonic::is_non_empty)
    });
    let has_layer_mnemonics = !has_row_mnemonics
        && partial.layers.as_ref().is_some_and(|layers| {
            layers.iter().any(|(lname, lrows)| {
                !lname.trim().is_empty()
                    && lname != "letters"
                    && lname != "numbers"
                    && lname != "symbols"
                    && lrows.as_ref().is_some_and(|lrows| {
                        !lrows.is_empty()
                            && lrows.iter().flatten().any(|key| {
                                key.mnemonic
                                    .as_deref()
                                    .is_some_and(MobileKeyMnemonic::is_non_empty)
                            })
                    })
            })
        });

    let hint_align = partial
        .hint_align
        .filter(|a| matches!(a.as_str(), "left" | "center" | "right"));
    let bottom_hint_align = partial
        .bottom_hint_align
        .filter(|a| matches!(a.as_str(), "left" | "center" | "right"));

    MobileLayoutPreviewData {
        id,
        variant_id,
        name,
        description,
        built_in,
        adaptive_height,
        has_mnemonics: has_row_mnemonics || has_layer_mnemonics,
        recommended_schemas,
        number_row: partial.number_row.unwrap_or(MobileNumberRowMode::Auto),
        key_groups: partial.key_groups.unwrap_or_default(),
        height: clamp(partial.height.unwrap_or(238.0), 160.0, 420.0),
        candidate_bar_height: clamp(partial.candidate_bar_height.unwrap_or(50.0), 36.0, 96.0),
        horizontal_gap: clamp(partial.horizontal_gap.unwrap_or(4.0), 0.0, 24.0),
        vertical_gap: clamp(partial.vertical_gap.unwrap_or(6.0), 0.0, 24.0),
        outer_inset: clamp(partial.outer_inset.unwrap_or(6.0), 0.0, 32.0),
        max_key_height: clamp(partial.max_key_height.unwrap_or(54.0), 36.0, 84.0),
        hint_align,
        bottom_hint_align,
        rows,
    }
}

/// Resolves only `ascii_rows` for a partial layout without parsing the bundled
/// emoji/symbol layers.
pub(crate) fn resolve_ascii_rows_from_partial(
    partial: PartialMobileLayout,
) -> Vec<Vec<MobileKey>> {
    let inherits_default = partial.inherits_default_layers.unwrap_or(true);
    let mut ascii_rows = default_rows_and_scalars().rows.unwrap_or_default();
    let mut rows = partial
        .rows
        .filter(|rows| rows.iter().any(|row| !row.is_empty()))
        .unwrap_or_else(|| {
            if inherits_default {
                ascii_rows.clone()
            } else {
                Vec::new()
            }
        });
    if let Some(custom_ascii) = partial
        .ascii_rows
        .filter(|rows| rows.iter().any(|row| !row.is_empty()))
    {
        ascii_rows = custom_ascii;
    }
    for key in rows.iter_mut().chain(&mut ascii_rows).flatten() {
        sanitize_key(key);
    }
    propagate_ascii_function_key_icons(&rows, &mut ascii_rows);
    ascii_rows
}

pub fn mobile_layout_json(layout: &MobileLayout) -> Result<String, serde_json::Error> {
    serde_json::to_string(layout)
}

pub(crate) fn default_rows_and_scalars() -> PartialMobileLayout {
    if let Some((head, _)) = DEFAULT_MOBILE_LAYOUT_YAML.split_once("\nnumberRows:") {
        if let Some(partial) = parse_mobile_layout_yaml(head) {
            if partial.rows.as_ref().is_some_and(|r| !r.is_empty()) {
                return partial;
            }
        }
    }
    parse_mobile_layout_yaml(DEFAULT_MOBILE_LAYOUT_YAML).unwrap_or_default()
}

pub(crate) fn default_layer_names() -> BTreeSet<String> {
    #[derive(Deserialize)]
    struct DefaultLayerNamesOnly {
        #[serde(default)]
        layers: BTreeMap<String, serde::de::IgnoredAny>,
    }
    serde_yaml::from_str::<DefaultLayerNamesOnly>(DEFAULT_MOBILE_LAYOUT_YAML)
        .map(|doc| {
            doc.layers
                .into_keys()
                .filter(|name| {
                    !name.trim().is_empty()
                        && name != "letters"
                        && name != "numbers"
                        && name != "symbols"
                })
                .collect()
        })
        .unwrap_or_default()
}

pub(crate) fn log_keyboard_fallback(id: &str, stage: &str, reason: &str) {
    let clean_id = if id.trim().is_empty() { "unknown" } else { id.trim() };
    let clean_reason = reason.replace(['\n', '\r'], " ");
    eprintln!("[keytao-keyboard-fallback] id={clean_id} stage={stage} reason={clean_reason}");
}

/// Best-effort extraction of `(id, variant)` from header lines even when the
/// rest of `keyboard.yaml` has broken YAML syntax.
pub(crate) fn extract_header_hints(content: &str) -> (Option<String>, Option<String>) {
    let filled = |value: String| {
        let trimmed = value.trim().trim_matches(|c| c == '"' || c == '\'').trim();
        (!trimmed.is_empty()).then(|| trimmed.to_string())
    };
    if let Ok(val) = serde_yaml::from_str::<serde_yaml::Value>(content) {
        let map = val
            .as_mapping()
            .and_then(|m| {
                m.get(serde_yaml::Value::String("keyboard".into()))
                    .and_then(serde_yaml::Value::as_mapping)
                    .or(Some(m))
            });
        if let Some(map) = map {
            let get_str = |m: &serde_yaml::Mapping, key: &str| {
                m.get(serde_yaml::Value::String(key.into()))
                    .and_then(serde_yaml::Value::as_str)
                    .and_then(|s| filled(s.to_string()))
            };
            let id = get_str(map, "keyboardId").or_else(|| {
                map.get(serde_yaml::Value::String("meta".into()))
                    .and_then(serde_yaml::Value::as_mapping)
                    .and_then(|meta| get_str(meta, "id"))
            });
            let variant = get_str(map, "keyboardVariant");
            if id.is_some() || variant.is_some() {
                return (id, variant);
            }
        }
    }
    // Line scan fallback for truncated / syntactically broken YAML or JSON.
    let mut keyboard_id = None;
    let mut meta_id = None;
    let mut keyboard_variant = None;
    let mut in_meta = false;
    for raw_line in content.lines() {
        let line = raw_line.trim_end();
        if line.is_empty() || line.trim_start().starts_with('#') {
            continue;
        }
        let indent = line.len() - line.trim_start().len();
        let trimmed = line.trim();
        if indent == 0 {
            in_meta = trimmed == "meta:" || trimmed.starts_with("meta: {");
            if let Some(rest) = trimmed.strip_prefix("keyboardId:") {
                keyboard_id = filled(rest.split('#').next().unwrap_or("").to_string());
            } else if let Some(rest) = trimmed.strip_prefix("keyboardVariant:") {
                keyboard_variant = filled(rest.split('#').next().unwrap_or("").to_string());
            } else if let Some(rest) = trimmed.strip_prefix("\"keyboardId\":") {
                keyboard_id = filled(rest.trim_end_matches(',').to_string());
            } else if let Some(rest) = trimmed.strip_prefix("\"keyboardVariant\":") {
                keyboard_variant = filled(rest.trim_end_matches(',').to_string());
            }
            if in_meta && trimmed.contains("id:") {
                if let Some(after) = trimmed.split("id:").nth(1) {
                    let cand = after.split([',', '}', '#']).next().unwrap_or("");
                    if meta_id.is_none() {
                        meta_id = filled(cand.to_string());
                    }
                }
            }
        } else if in_meta {
            if let Some(rest) = trimmed.strip_prefix("id:") {
                if meta_id.is_none() {
                    meta_id = filled(rest.split('#').next().unwrap_or("").to_string());
                }
            }
        }
    }
    (keyboard_id.or(meta_id), keyboard_variant)
}

/// The `(id, variant_id)` the IME shows for `content`; a file it cannot read counts as
/// the default keyboard, as in [`resolve_mobile_layout_from_paths`].
pub(crate) fn extract_layout_id_and_variant(content: &str) -> (String, Option<String>) {
    let filled = |value: &String| !value.trim().is_empty();
    let partial = parse_mobile_layout_yaml_tolerant(content).partial.unwrap_or_default();
    let id = partial
        .keyboard_id
        .filter(filled)
        .or_else(|| partial.meta.and_then(|meta| meta.id).filter(filled))
        .unwrap_or_else(|| DEFAULT_KEYBOARD_ID.to_string());
    (id, partial.keyboard_variant.filter(filled))
}

pub(crate) struct TolerantParseResult {
    pub partial: Option<PartialMobileLayout>,
    pub warnings: Vec<String>,
    pub rows_damaged: bool,
    pub syntax_error: Option<String>,
}

fn yaml_get<'a>(
    map: &'a serde_yaml::Mapping,
    names: &[&'static str],
) -> Option<(&'static str, &'a serde_yaml::Value)> {
    for &name in names {
        if let Some(val) = map.get(serde_yaml::Value::String(name.into())) {
            return Some((name, val));
        }
    }
    None
}

fn parse_field_tolerant<T: for<'de> Deserialize<'de>>(
    map: &serde_yaml::Mapping,
    names: &[&'static str],
    path_prefix: &str,
    warnings: &mut Vec<String>,
) -> Option<T> {
    let (name, val) = yaml_get(map, names)?;
    if val.is_null() {
        return None;
    }
    match T::deserialize(val) {
        Ok(parsed) => Some(parsed),
        Err(err) => {
            let field = if path_prefix.is_empty() {
                name.to_string()
            } else {
                format!("{path_prefix}.{name}")
            };
            warnings.push(format!("{field}: {err}"));
            None
        }
    }
}

fn parse_string_list_tolerant(
    val: &serde_yaml::Value,
    path: &str,
    warnings: &mut Vec<String>,
) -> Option<Vec<String>> {
    if val.is_null() {
        return None;
    }
    let Some(seq) = val.as_sequence() else {
        warnings.push(format!("{path}: expected sequence"));
        return None;
    };
    let mut out = Vec::with_capacity(seq.len());
    for (i, item) in seq.iter().enumerate() {
        match String::deserialize(item) {
            Ok(s) => out.push(s),
            Err(err) => warnings.push(format!("{path}[{i}]: {err}")),
        }
    }
    Some(out)
}

fn parse_command_tolerant(
    map: &serde_yaml::Mapping,
    name: &'static str,
    path_prefix: &str,
    warnings: &mut Vec<String>,
) -> Option<MobileCommand> {
    let (_, val) = yaml_get(map, &[name])?;
    if val.is_null() {
        return None;
    }
    if let Ok(cmd) = MobileCommand::deserialize(val) {
        return Some(cmd);
    }
    let path = format!("{path_prefix}.{name}");
    let Some(cmd_map) = val.as_mapping() else {
        warnings.push(format!("{path}: expected command object"));
        return None;
    };
    let Some(command_type) = parse_field_tolerant::<String>(cmd_map, &["type"], &path, warnings) else {
        warnings.push(format!("{path}: missing command type"));
        return None;
    };
    Some(MobileCommand {
        command_type,
        value: parse_field_tolerant(cmd_map, &["value"], &path, warnings),
        fallback_value: parse_field_tolerant(cmd_map, &["fallbackValue"], &path, warnings),
    })
}

fn parse_alternates_tolerant(
    map: &serde_yaml::Mapping,
    name: &'static str,
    path_prefix: &str,
    warnings: &mut Vec<String>,
) -> Vec<MobileKeyAlternate> {
    let Some((_, val)) = yaml_get(map, &[name]) else {
        return Vec::new();
    };
    if val.is_null() {
        return Vec::new();
    }
    let path = format!("{path_prefix}.{name}");
    let Some(seq) = val.as_sequence() else {
        warnings.push(format!("{path}: expected sequence"));
        return Vec::new();
    };
    let mut out = Vec::new();
    for (i, item) in seq.iter().enumerate() {
        if let Ok(alt) = MobileKeyAlternate::deserialize(item) {
            out.push(alt);
            continue;
        }
        let item_path = format!("{path}[{i}]");
        let Some(m) = item.as_mapping() else {
            warnings.push(format!("{item_path}: expected object"));
            continue;
        };
        let Some(label) = parse_field_tolerant::<String>(m, &["label"], &item_path, warnings) else {
            warnings.push(format!("{item_path}: missing label"));
            continue;
        };
        out.push(MobileKeyAlternate {
            label,
            value: parse_field_tolerant(m, &["value"], &item_path, warnings),
            rime_value: parse_field_tolerant(m, &["rimeValue"], &item_path, warnings),
            action: parse_command_tolerant(m, "action", &item_path, warnings),
        });
    }
    out
}

fn parse_stack_tolerant(
    map: &serde_yaml::Mapping,
    path_prefix: &str,
    warnings: &mut Vec<String>,
) -> Vec<MobileKeyStackItem> {
    let Some((_, val)) = yaml_get(map, &["stack"]) else {
        return Vec::new();
    };
    if val.is_null() {
        return Vec::new();
    }
    let path = format!("{path_prefix}.stack");
    let Some(seq) = val.as_sequence() else {
        warnings.push(format!("{path}: expected sequence"));
        return Vec::new();
    };
    let mut out = Vec::new();
    for (i, item) in seq.iter().enumerate() {
        if let Ok(stack_item) = MobileKeyStackItem::deserialize(item) {
            out.push(stack_item);
            continue;
        }
        let item_path = format!("{path}[{i}]");
        let Some(m) = item.as_mapping() else {
            warnings.push(format!("{item_path}: expected object"));
            continue;
        };
        let Some(label) = parse_field_tolerant::<String>(m, &["label"], &item_path, warnings) else {
            warnings.push(format!("{item_path}: missing label"));
            continue;
        };
        out.push(MobileKeyStackItem {
            label,
            value: parse_field_tolerant(m, &["value"], &item_path, warnings),
            ascii_label: parse_field_tolerant(m, &["asciiLabel"], &item_path, warnings),
            ascii_value: parse_field_tolerant(m, &["asciiValue"], &item_path, warnings),
            rime_value: parse_field_tolerant(m, &["rimeValue"], &item_path, warnings),
            action: parse_command_tolerant(m, "action", &item_path, warnings),
            ascii_action: parse_command_tolerant(m, "asciiAction", &item_path, warnings),
        });
    }
    out
}

fn parse_slots_tolerant(
    map: &serde_yaml::Mapping,
    path_prefix: &str,
    warnings: &mut Vec<String>,
) -> Option<Box<MobileKeySlots>> {
    let (_, val) = yaml_get(map, &["slots"])?;
    if val.is_null() {
        return None;
    }
    if let Ok(slots) = MobileKeySlots::deserialize(val) {
        return Some(Box::new(slots));
    }
    let path = format!("{path_prefix}.slots");
    let Some(m) = val.as_mapping() else {
        warnings.push(format!("{path}: expected object"));
        return None;
    };
    let bottom_lines = yaml_get(m, &["bottomLines"])
        .and_then(|(_, v)| parse_string_list_tolerant(v, &format!("{path}.bottomLines"), warnings))
        .unwrap_or_default();
    Some(Box::new(MobileKeySlots {
        top_left: parse_field_tolerant(m, &["topLeft"], &path, warnings),
        top_center: parse_field_tolerant(m, &["topCenter"], &path, warnings),
        top_right: parse_field_tolerant(m, &["topRight"], &path, warnings),
        center_left: parse_field_tolerant(m, &["centerLeft"], &path, warnings),
        center_right: parse_field_tolerant(m, &["centerRight"], &path, warnings),
        label_sub: parse_field_tolerant(m, &["labelSub"], &path, warnings),
        bottom_left: parse_field_tolerant(m, &["bottomLeft"], &path, warnings),
        bottom_center: parse_field_tolerant(m, &["bottomCenter"], &path, warnings),
        bottom_right: parse_field_tolerant(m, &["bottomRight"], &path, warnings),
        bottom_lines,
    }))
}

fn parse_mnemonic_tolerant(
    map: &serde_yaml::Mapping,
    path_prefix: &str,
    warnings: &mut Vec<String>,
) -> Option<Box<MobileKeyMnemonic>> {
    let (_, val) = yaml_get(map, &["mnemonic"])?;
    if val.is_null() {
        return None;
    }
    if let Ok(mnemonic) = MobileKeyMnemonic::deserialize(val) {
        return Some(Box::new(mnemonic));
    }
    let path = format!("{path_prefix}.mnemonic");
    let Some(m) = val.as_mapping() else {
        warnings.push(format!("{path}: expected object"));
        return None;
    };
    let bottom_lines = yaml_get(m, &["bottomLines"])
        .and_then(|(_, v)| parse_string_list_tolerant(v, &format!("{path}.bottomLines"), warnings))
        .unwrap_or_default();
    Some(Box::new(MobileKeyMnemonic {
        top: parse_field_tolerant(m, &["top"], &path, warnings),
        top_badge: parse_field_tolerant(m, &["topBadge"], &path, warnings),
        bottom_lines,
        tone: parse_field_tolerant(m, &["tone"], &path, warnings),
        group: parse_field_tolerant(m, &["group"], &path, warnings),
        hide_regular_slots: parse_field_tolerant(m, &["hideRegularSlots"], &path, warnings)
            .unwrap_or(true),
    }))
}

fn parse_key_tolerant(
    val: &serde_yaml::Value,
    path: &str,
    warnings: &mut Vec<String>,
) -> Option<MobileKey> {
    if let Ok(key) = MobileKey::deserialize(val) {
        return Some(key);
    }
    let Some(m) = val.as_mapping() else {
        warnings.push(format!("{path}: expected key object"));
        return None;
    };
    let Some(label) = parse_field_tolerant::<String>(m, &["label"], path, warnings) else {
        warnings.push(format!("{path}: missing valid label, key skipped"));
        return None;
    };
    let parse_gap = |name: &'static str| {
        yaml_get(m, &[name]).and_then(|(_, v)| deserialize_lossy_key_gap(v).ok().flatten())
    };
    Some(MobileKey {
        label,
        accessibility_label: parse_field_tolerant(m, &["accessibilityLabel"], path, warnings),
        icon: parse_field_tolerant(m, &["icon"], path, warnings),
        value: parse_field_tolerant(m, &["value"], path, warnings),
        ascii_label: parse_field_tolerant(m, &["asciiLabel"], path, warnings),
        ascii_value: parse_field_tolerant(m, &["asciiValue"], path, warnings),
        rime_value: parse_field_tolerant(m, &["rimeValue"], path, warnings),
        hint: parse_field_tolerant(m, &["hint"], path, warnings),
        bottom_hint: parse_field_tolerant(m, &["bottomHint"], path, warnings),
        weight: parse_field_tolerant(m, &["weight"], path, warnings),
        gap_left: parse_gap("gapLeft"),
        gap_right: parse_gap("gapRight"),
        style: parse_field_tolerant(m, &["style"], path, warnings),
        group: parse_field_tolerant(m, &["group"], path, warnings),
        slots: parse_slots_tolerant(m, path, warnings),
        mnemonic: parse_mnemonic_tolerant(m, path, warnings),
        action: parse_command_tolerant(m, "action", path, warnings).map(Box::new),
        ascii_action: parse_command_tolerant(m, "asciiAction", path, warnings).map(Box::new),
        swipe_up: parse_command_tolerant(m, "swipeUp", path, warnings).map(Box::new),
        swipe_down: parse_command_tolerant(m, "swipeDown", path, warnings).map(Box::new),
        swipe_left: parse_command_tolerant(m, "swipeLeft", path, warnings).map(Box::new),
        swipe_right: parse_command_tolerant(m, "swipeRight", path, warnings).map(Box::new),
        long_press: parse_command_tolerant(m, "longPress", path, warnings).map(Box::new),
        ascii_long_press: parse_command_tolerant(m, "asciiLongPress", path, warnings).map(Box::new),
        alternates: parse_alternates_tolerant(m, "alternates", path, warnings),
        ascii_alternates: parse_alternates_tolerant(m, "asciiAlternates", path, warnings),
        row_span: parse_field_tolerant(m, &["rowSpan"], path, warnings),
        stack_item_height: parse_field_tolerant(m, &["stackItemHeight"], path, warnings),
        stack: parse_stack_tolerant(m, path, warnings),
    })
}

fn parse_rows_tolerant(
    val: &serde_yaml::Value,
    path: &str,
    warnings: &mut Vec<String>,
) -> Option<Vec<Vec<MobileKey>>> {
    if val.is_null() {
        return None;
    }
    if let Ok(rows) = Vec::<Vec<MobileKey>>::deserialize(val) {
        return Some(rows);
    }
    let Some(seq) = val.as_sequence() else {
        warnings.push(format!("{path}: expected rows sequence"));
        return None;
    };
    let mut rows = Vec::with_capacity(seq.len());
    for (r, row_val) in seq.iter().enumerate() {
        let row_path = format!("{path}[{r}]");
        let Some(row_seq) = row_val.as_sequence() else {
            warnings.push(format!("{row_path}: expected key row sequence"));
            continue;
        };
        let mut keys = Vec::with_capacity(row_seq.len());
        for (k, key_val) in row_seq.iter().enumerate() {
            if let Some(key) = parse_key_tolerant(key_val, &format!("{row_path}[{k}]"), warnings) {
                keys.push(key);
            }
        }
        if !keys.is_empty() {
            rows.push(keys);
        }
    }
    Some(rows)
}

fn parse_meta_tolerant(
    map: &serde_yaml::Mapping,
    warnings: &mut Vec<String>,
) -> Option<MobileKeyboardMeta> {
    let (_, val) = yaml_get(map, &["meta"])?;
    if val.is_null() {
        return None;
    }
    if let Ok(meta) = MobileKeyboardMeta::deserialize(val) {
        return Some(meta);
    }
    let Some(m) = val.as_mapping() else {
        warnings.push("meta: expected object".into());
        return None;
    };
    let recommended_schemas = yaml_get(m, &["recommendedSchemas"])
        .and_then(|(_, v)| parse_string_list_tolerant(v, "meta.recommendedSchemas", warnings))
        .unwrap_or_default();
    Some(MobileKeyboardMeta {
        id: parse_field_tolerant(m, &["id"], "meta", warnings),
        name: parse_field_tolerant(m, &["name"], "meta", warnings),
        variant_name: parse_field_tolerant(m, &["variantName"], "meta", warnings),
        author: parse_field_tolerant(m, &["author"], "meta", warnings),
        description: parse_field_tolerant(m, &["description"], "meta", warnings),
        recommended_schemas,
    })
}

fn parse_floating_tolerant(
    map: &serde_yaml::Mapping,
    warnings: &mut Vec<String>,
) -> Option<PartialMobileFloatingLayout> {
    let (_, val) = yaml_get(map, &["floating"])?;
    if val.is_null() {
        return None;
    }
    if let Ok(floating) = PartialMobileFloatingLayout::deserialize(val) {
        return Some(floating);
    }
    let Some(m) = val.as_mapping() else {
        warnings.push("floating: expected object".into());
        return None;
    };
    let parse_profile = |name: &'static str, warnings: &mut Vec<String>| -> Option<PartialMobileFloatingProfile> {
        let (_, v) = yaml_get(m, &[name])?;
        if v.is_null() {
            return None;
        }
        let path = format!("floating.{name}");
        let Some(pm) = v.as_mapping() else {
            warnings.push(format!("{path}: expected object"));
            return None;
        };
        Some(PartialMobileFloatingProfile {
            enabled: parse_field_tolerant(pm, &["enabled"], &path, warnings),
            scale: parse_field_tolerant(pm, &["scale"], &path, warnings),
        })
    };
    Some(PartialMobileFloatingLayout {
        margin: parse_field_tolerant(m, &["margin", "marginDp"], "floating", warnings),
        portrait: parse_profile("portrait", warnings),
        landscape: parse_profile("landscape", warnings),
    })
}

fn parse_key_groups_tolerant(
    map: &serde_yaml::Mapping,
    warnings: &mut Vec<String>,
) -> Option<BTreeMap<String, MobileKeyGroup>> {
    let (_, val) = yaml_get(map, &["keyGroups"])?;
    if val.is_null() {
        return None;
    }
    if let Ok(groups) = BTreeMap::<String, MobileKeyGroup>::deserialize(val) {
        return Some(groups);
    }
    let Some(m) = val.as_mapping() else {
        warnings.push("keyGroups: expected object".into());
        return None;
    };
    let mut out = BTreeMap::new();
    for (k, v) in m {
        let Some(name) = k.as_str() else { continue };
        let path = format!("keyGroups.{name}");
        if let Ok(group) = MobileKeyGroup::deserialize(v) {
            out.insert(name.to_string(), group);
            continue;
        }
        let Some(gm) = v.as_mapping() else {
            warnings.push(format!("{path}: expected object"));
            continue;
        };
        let parse_style = |mode: &'static str, warnings: &mut Vec<String>| -> Option<MobileKeyGroupStyle> {
            let (_, sv) = yaml_get(gm, &[mode])?;
            if sv.is_null() {
                return None;
            }
            let spath = format!("{path}.{mode}");
            if let Ok(style) = MobileKeyGroupStyle::deserialize(sv) {
                return Some(style);
            }
            let Some(sm) = sv.as_mapping() else {
                warnings.push(format!("{spath}: expected object"));
                return None;
            };
            Some(MobileKeyGroupStyle {
                background: parse_field_tolerant(sm, &["background"], &spath, warnings),
                foreground: parse_field_tolerant(sm, &["foreground"], &spath, warnings),
                hint_foreground: parse_field_tolerant(sm, &["hintForeground"], &spath, warnings),
                border_color: parse_field_tolerant(sm, &["borderColor"], &spath, warnings),
            })
        };
        out.insert(
            name.to_string(),
            MobileKeyGroup {
                light: parse_style("light", warnings),
                dark: parse_style("dark", warnings),
            },
        );
    }
    Some(out)
}

fn parse_toolbar_buttons_tolerant(
    map: &serde_yaml::Mapping,
    warnings: &mut Vec<String>,
) -> Option<Vec<MobileToolbarButton>> {
    let (_, val) = yaml_get(map, &["toolbarButtons"])?;
    if val.is_null() {
        return None;
    }
    if let Ok(buttons) = Vec::<MobileToolbarButton>::deserialize(val) {
        return Some(buttons);
    }
    let Some(seq) = val.as_sequence() else {
        warnings.push("toolbarButtons: expected sequence".into());
        return None;
    };
    let mut out = Vec::new();
    for (i, item) in seq.iter().enumerate() {
        if let Ok(btn) = MobileToolbarButton::deserialize(item) {
            out.push(btn);
            continue;
        }
        let path = format!("toolbarButtons[{i}]");
        let Some(m) = item.as_mapping() else {
            warnings.push(format!("{path}: expected object"));
            continue;
        };
        let Some(id) = parse_field_tolerant::<String>(m, &["id"], &path, warnings) else {
            warnings.push(format!("{path}: missing id"));
            continue;
        };
        out.push(MobileToolbarButton {
            id,
            label: parse_field_tolerant(m, &["label"], &path, warnings).unwrap_or_default(),
            action: parse_command_tolerant(m, "action", &path, warnings),
            long_press: parse_command_tolerant(m, "longPress", &path, warnings),
            icon: parse_field_tolerant(m, &["icon"], &path, warnings),
            enabled: parse_field_tolerant(m, &["enabled"], &path, warnings).unwrap_or(true),
        });
    }
    Some(out)
}

fn parse_layers_tolerant(
    map: &serde_yaml::Mapping,
    warnings: &mut Vec<String>,
) -> Option<BTreeMap<String, Option<Vec<Vec<MobileKey>>>>> {
    let (field_name, val) = yaml_get(map, &["layers", "pages", "keyboards"])?;
    if val.is_null() {
        return None;
    }
    let Some(m) = val.as_mapping() else {
        warnings.push(format!("{field_name}: expected object"));
        return None;
    };
    let mut out = BTreeMap::new();
    for (k, v) in m {
        let Some(name) = k.as_str() else { continue };
        if v.is_null() {
            out.insert(name.to_string(), None);
            continue;
        }
        let layer_path = format!("{field_name}.{name}");
        let rows_val = if let Some(lm) = v.as_mapping() {
            match yaml_get(lm, &["rows"]) {
                Some((_, r)) => r,
                None => {
                    warnings.push(format!("{layer_path}: missing rows"));
                    continue;
                }
            }
        } else {
            v
        };
        if let Some(rows) = parse_rows_tolerant(rows_val, &layer_path, warnings) {
            if !rows.is_empty() {
                out.insert(name.to_string(), Some(rows));
            }
        }
    }
    Some(out)
}

pub(crate) fn parse_mobile_layout_yaml_tolerant(content: &str) -> TolerantParseResult {
    // Fast path for clean files: zero extra allocations.
    if let Ok(file) = serde_yaml::from_str::<PartialMobileLayout>(content) {
        return TolerantParseResult {
            partial: file.into_layout(),
            warnings: Vec::new(),
            rows_damaged: false,
            syntax_error: None,
        };
    }
    #[derive(Deserialize)]
    struct LegacyThemeLayout {
        keyboard: Option<PartialMobileLayout>,
    }
    if let Ok(theme) = serde_yaml::from_str::<LegacyThemeLayout>(content) {
        if let Some(kb) = theme.keyboard {
            return TolerantParseResult {
                partial: kb.into_layout(),
                warnings: Vec::new(),
                rows_damaged: false,
                syntax_error: None,
            };
        }
    }

    let root = match serde_yaml::from_str::<serde_yaml::Value>(content) {
        Ok(val) => val,
        Err(err) => {
            return TolerantParseResult {
                partial: None,
                warnings: vec![format!("yaml syntax error: {err}")],
                rows_damaged: false,
                syntax_error: Some(err.to_string()),
            };
        }
    };
    let Some(root_map) = root.as_mapping() else {
        return TolerantParseResult {
            partial: None,
            warnings: vec!["root is not a mapping".into()],
            rows_damaged: false,
            syntax_error: Some("root is not a mapping".into()),
        };
    };
    let map = match yaml_get(root_map, &["keyboard"]) {
        Some((_, kb_val)) => match kb_val.as_mapping() {
            Some(kb_map) => kb_map,
            None => {
                return TolerantParseResult {
                    partial: None,
                    warnings: vec!["keyboard section is not a mapping".into()],
                    rows_damaged: false,
                    syntax_error: Some("keyboard section is not a mapping".into()),
                };
            }
        },
        None => root_map,
    };

    let mut warnings = Vec::new();
    let had_non_null_rows = yaml_get(map, &["rows"]).is_some_and(|(_, v)| !v.is_null());
    let rows = yaml_get(map, &["rows"])
        .and_then(|(_, v)| parse_rows_tolerant(v, "rows", &mut warnings));
    let rows_damaged = had_non_null_rows
        && !rows
            .as_ref()
            .is_some_and(|r| r.iter().any(|row| !row.is_empty()));

    let partial = PartialMobileLayout {
        keyboard: None,
        version: parse_field_tolerant(map, &["version"], "", &mut warnings),
        meta: parse_meta_tolerant(map, &mut warnings),
        keyboard_id: parse_field_tolerant(map, &["keyboardId"], "", &mut warnings),
        keyboard_variant: parse_field_tolerant(map, &["keyboardVariant"], "", &mut warnings),
        keyboard_name: parse_field_tolerant(map, &["keyboardName"], "", &mut warnings),
        adaptive_height: parse_field_tolerant(map, &["adaptiveHeight"], "", &mut warnings),
        key_rules: parse_field_tolerant(map, &["keyRules"], "", &mut warnings),
        inherits_default_layers: parse_field_tolerant(
            map,
            &["inheritsDefaultLayers"],
            "",
            &mut warnings,
        ),
        number_row: parse_field_tolerant(map, &["numberRow"], "", &mut warnings),
        key_groups: parse_key_groups_tolerant(map, &mut warnings),
        height: parse_field_tolerant(map, &["height", "keyboardHeightDp"], "", &mut warnings),
        candidate_bar_height: parse_field_tolerant(
            map,
            &["candidateBarHeight", "candidateBarHeightDp"],
            "",
            &mut warnings,
        ),
        bottom_inset: parse_field_tolerant(
            map,
            &["bottomInset", "keyboardBottomInsetDp"],
            "",
            &mut warnings,
        ),
        horizontal_gap: parse_field_tolerant(
            map,
            &["horizontalGap", "horizontalGapDp"],
            "",
            &mut warnings,
        ),
        vertical_gap: parse_field_tolerant(
            map,
            &["verticalGap", "verticalGapDp"],
            "",
            &mut warnings,
        ),
        outer_inset: parse_field_tolerant(map, &["outerInset", "outerInsetDp"], "", &mut warnings),
        max_key_height: parse_field_tolerant(
            map,
            &["maxKeyHeight", "maxKeyHeightDp"],
            "",
            &mut warnings,
        ),
        symbol_auto_return: parse_field_tolerant(map, &["symbolAutoReturn"], "", &mut warnings),
        hint_align: parse_field_tolerant(map, &["hintAlign"], "", &mut warnings),
        bottom_hint_align: parse_field_tolerant(map, &["bottomHintAlign"], "", &mut warnings),
        phrases: yaml_get(map, &["phrases"])
            .and_then(|(_, v)| parse_string_list_tolerant(v, "phrases", &mut warnings)),
        toolbar_buttons: parse_toolbar_buttons_tolerant(map, &mut warnings),
        floating: parse_floating_tolerant(map, &mut warnings),
        rows,
        ascii_rows: yaml_get(map, &["asciiRows"])
            .and_then(|(_, v)| parse_rows_tolerant(v, "asciiRows", &mut warnings)),
        number_rows: yaml_get(map, &["numberRows"])
            .and_then(|(_, v)| parse_rows_tolerant(v, "numberRows", &mut warnings)),
        symbol_rows: yaml_get(map, &["symbolRows"])
            .and_then(|(_, v)| parse_rows_tolerant(v, "symbolRows", &mut warnings)),
        layers: parse_layers_tolerant(map, &mut warnings),
    };

    TolerantParseResult {
        partial: partial.into_layout(),
        warnings,
        rows_damaged,
        syntax_error: None,
    }
}

fn bundled_layout(inherit_layers: bool) -> MobileLayout {
    let mut layout = MobileLayout::default();
    if inherit_layers {
        if let Some(base) = parse_mobile_layout_yaml(DEFAULT_MOBILE_LAYOUT_YAML) {
            layout.apply(base);
            layout.ascii_rows = layout.rows.clone();
        }
    } else {
        let base = default_rows_and_scalars();
        layout.ascii_rows = base.rows.unwrap_or_default();
    }
    layout
}

pub(crate) fn parse_mobile_layout_value_strict(
    value: &serde_json::Value,
) -> Result<PartialMobileLayout, String> {
    PartialMobileLayout::deserialize(value)
        .map_err(|e| format!("键盘配置字段解析失败：{e}"))?
        .into_layout()
        .ok_or_else(|| "键盘配置缺少有效字段".to_string())
}

fn parse_mobile_layout_yaml(content: &str) -> Option<PartialMobileLayout> {
    parse_mobile_layout_yaml_tolerant(content).partial
}

fn sanitize_key(key: &mut MobileKey) {
    key.accessibility_label = key
        .accessibility_label
        .take()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    key.weight = key.weight.map(|w| {
        if w.is_finite() {
            w.clamp(0.25, 8.0)
        } else {
            1.0
        }
    });
    key.row_span = key.row_span.map(|span| span.clamp(1, 8));
    key.stack_item_height = key
        .stack_item_height
        .filter(|height| height.is_finite())
        .map(|height| height.clamp(24.0, 96.0));
    key.gap_left = sanitize_key_gap(key.gap_left);
    key.gap_right = sanitize_key_gap(key.gap_right);
}

fn is_default_shift_or_backspace_label(action: &str, label: &str) -> bool {
    let cleaned: String = label
        .trim()
        .chars()
        .filter(|&c| c != '\u{FE0E}' && c != '\u{FE0F}')
        .collect();
    match action {
        "shift" => cleaned.is_empty() || matches!(cleaned.as_str(), "⇧" | "⇪"),
        "backspace" => cleaned.is_empty() || cleaned == "⌫",
        _ => false,
    }
}

fn propagate_ascii_function_key_icons(
    rows: &[Vec<MobileKey>],
    ascii_rows: &mut [Vec<MobileKey>],
) {
    // The English layout has its own letters; inherit Chinese Shift/Backspace
    // icons only while resolving and only when the English key has none of its own.
    for key in ascii_rows.iter_mut().flatten() {
        if key.icon.is_some() {
            continue;
        }
        let Some(action @ ("shift" | "backspace")) =
            key.action.as_deref().map(|action| action.command_type.as_str())
        else {
            continue;
        };
        if !is_default_shift_or_backspace_label(action, &key.label) {
            continue;
        }
        if let Some(source) = rows.iter().flatten().find(|source| {
            source.icon.is_some()
                && source
                    .ascii_action
                    .as_deref()
                    .or(source.action.as_deref())
                    .is_some_and(|candidate| candidate.command_type == action)
        }) {
            key.icon = source.icon;
            if source.icon == Some(MobileKeyIcon::Label) {
                key.label.clone_from(&source.label);
                key.ascii_label.clone_from(&source.ascii_label);
            }
        }
    }
}

fn is_backspace_key(key: &MobileKey) -> bool {
    key.action
        .as_deref()
        .is_some_and(|action| action.command_type == "backspace")
        || key
            .ascii_action
            .as_deref()
            .is_some_and(|action| action.command_type == "backspace")
}

pub(crate) fn is_legacy_backspace_clear_all(cmd: &MobileCommand) -> bool {
    cmd.command_type == "edit" && cmd.value.as_deref() == Some("clearAll")
}

fn strip_legacy_backspace_long_press_on_keys<'a>(keys: impl Iterator<Item = &'a mut MobileKey>) {
    for key in keys {
        if !is_backspace_key(key) {
            continue;
        }
        if !key
            .swipe_up
            .as_deref()
            .is_some_and(is_legacy_backspace_clear_all)
        {
            continue;
        }
        if key
            .long_press
            .as_deref()
            .is_some_and(is_legacy_backspace_clear_all)
        {
            key.long_press = None;
        }
        if key
            .ascii_long_press
            .as_deref()
            .is_some_and(is_legacy_backspace_clear_all)
        {
            key.ascii_long_press = None;
        }
    }
}

/// Strip the historical `edit: clearAll` longPress leftover from backspace keys on
/// documents saved before `keyRules` was introduced, so holding ⌫ keeps
/// repeating on old copies while newly saved documents may choose it on purpose
/// and non-clearAll longPress commands are never discarded.
pub(crate) fn strip_legacy_backspace_long_press_on_layout(layout: &mut MobileLayout) {
    if layout
        .key_rules
        .as_deref()
        .is_some_and(|v| !v.trim().is_empty())
    {
        return;
    }
    strip_legacy_backspace_long_press_on_keys(
        layout
            .rows
            .iter_mut()
            .chain(&mut layout.ascii_rows)
            .chain(&mut layout.number_rows)
            .chain(&mut layout.symbol_rows)
            .chain(layout.layers.values_mut().flatten())
            .flatten(),
    );
}

fn strip_legacy_backspace_long_press_on_partial(partial: &mut PartialMobileLayout) {
    if partial
        .key_rules
        .as_deref()
        .is_some_and(|v| !v.trim().is_empty())
    {
        return;
    }
    let layer_keys = partial
        .layers
        .iter_mut()
        .flat_map(|map| map.values_mut())
        .flatten()
        .flatten()
        .flatten();
    let matrix_keys = partial
        .rows
        .iter_mut()
        .chain(partial.ascii_rows.iter_mut())
        .chain(partial.number_rows.iter_mut())
        .chain(partial.symbol_rows.iter_mut())
        .flatten()
        .flatten();
    strip_legacy_backspace_long_press_on_keys(matrix_keys.chain(layer_keys));
}

fn is_single_hint_scalar(hint: &str) -> bool {
    if hint.trim().is_empty() {
        return false;
    }
    let mut count = 0usize;
    for ch in hint.chars() {
        if ch != '\u{FE0E}' && ch != '\u{FE0F}' {
            count += 1;
            if count > 1 {
                return false;
            }
        }
    }
    count == 1
}

pub(crate) fn is_text_command_type(command_type: &str) -> bool {
    matches!(command_type, "input" | "directInput" | "rimeInput")
}

/// R2 partner table: equal strings, full-width U+FF01–FF5E against ASCII, and
/// the Chinese punctuation pairs shipped in built-in layouts.
pub fn is_ascii_partner(value: &str, ascii: &str) -> bool {
    if value == ascii {
        return true;
    }
    let mut vc = value.chars();
    let mut ac = ascii.chars();
    if let (Some(v), None, Some(a), None) = (vc.next(), vc.next(), ac.next(), ac.next()) {
        let vu = v as u32;
        if (0xFF01..=0xFF5E).contains(&vu) && vu - 0xFEE0 == a as u32 {
            return true;
        }
    }
    matches!(
        (value, ascii),
        ("。", ".")
            | ("、", "/" | "\\" | ",")
            | ("…", "..." | "^")
            | ("……", "^" | "...")
            | ("—" | "——", "_" | "-")
            | ("·", "`" | ".")
            | ("￥" | "¥", "$")
            | ("“" | "”", "\"")
            | ("‘" | "’", "'")
            | ("《" | "〈", "<")
            | ("》" | "〉", ">")
            | ("「" | "『" | "【", "[" | "{")
            | ("」" | "』" | "】", "]" | "}")
    )
}

pub fn are_text_partners(a: &str, b: &str) -> bool {
    a == b || is_ascii_partner(a, b) || is_ascii_partner(b, a)
}

fn is_explicit_action(action: &MobileCommand, key_value: &str) -> bool {
    if !is_text_command_type(&action.command_type) {
        return true;
    }
    action
        .value
        .as_deref()
        .is_some_and(|v| !v.is_empty() && v != key_value)
}

pub(crate) fn effective_tap_command_type(key: &MobileKey, ascii_mode: bool) -> &str {
    let key_value = key.value.as_deref().unwrap_or(&key.label);
    if ascii_mode {
        if let Some(action) = key.ascii_action.as_deref() {
            return &action.command_type;
        }
        if key.ascii_value.as_deref().is_some_and(|s| !s.is_empty()) {
            return "input";
        }
        return key
            .action
            .as_deref()
            .map(|action| action.command_type.as_str())
            .unwrap_or("input");
    }
    if let Some(action) = key.action.as_deref() {
        if is_explicit_action(action, key_value) {
            return &action.command_type;
        }
    }
    if key.rime_value.as_deref().is_some_and(|s| !s.is_empty()) {
        return "rimeInput";
    }
    if key
        .ascii_value
        .as_deref()
        .is_some_and(|s| !s.is_empty() && s != key_value && is_ascii_partner(key_value, s))
    {
        return "rimeInput";
    }
    if let Some(action) = key.action.as_deref() {
        if action.value.as_deref().is_some_and(|v| !v.is_empty()) {
            return &action.command_type;
        }
    }
    "input"
}

pub fn resolve_tap_command(
    key: &MobileKey,
    ascii_mode: bool,
    is_symbol_layer: bool,
) -> MobileCommand {
    let key_value = key.value.as_deref().unwrap_or(&key.label);
    if ascii_mode {
        if let Some(action) = key.ascii_action.as_deref() {
            return action.clone();
        }
        if let Some(value) = key.ascii_value.as_deref().filter(|s| !s.is_empty()) {
            return MobileCommand {
                command_type: if is_symbol_layer { "directInput" } else { "input" }.into(),
                value: Some(value.to_string()),
                fallback_value: None,
            };
        }
        if is_symbol_layer {
            if let Some(action) = key.action.as_deref() {
                if !is_text_command_type(&action.command_type)
                    || is_explicit_action(action, key_value)
                {
                    return action.clone();
                }
            }
            return MobileCommand {
                command_type: "directInput".into(),
                value: Some(key_value.to_string()),
                fallback_value: None,
            };
        }
        if let Some(action) = key.action.as_deref() {
            return action.clone();
        }
        return MobileCommand {
            command_type: "input".into(),
            value: Some(key_value.to_string()),
            fallback_value: None,
        };
    }
    let is_text_key = key
        .action
        .as_deref()
        .is_none_or(|action| is_text_command_type(&action.command_type));
    if is_symbol_layer && is_text_key {
        if let Some(action) = key.action.as_deref() {
            if is_explicit_action(action, key_value) {
                return action.clone();
            }
        }
        return MobileCommand {
            command_type: "directInput".into(),
            value: Some(key_value.to_string()),
            fallback_value: None,
        };
    }
    if let Some(action) = key.action.as_deref() {
        if is_explicit_action(action, key_value) {
            return action.clone();
        }
    }
    if let Some(rime_value) = key.rime_value.as_deref().filter(|s| !s.is_empty()) {
        return MobileCommand {
            command_type: "rimeInput".into(),
            value: Some(rime_value.to_string()),
            fallback_value: Some(key_value.to_string()),
        };
    }
    if let Some(ascii_value) = key
        .ascii_value
        .as_deref()
        .filter(|s| !s.is_empty() && *s != key_value && is_ascii_partner(key_value, s))
    {
        return MobileCommand {
            command_type: "rimeInput".into(),
            value: Some(ascii_value.to_string()),
            fallback_value: Some(key_value.to_string()),
        };
    }
    if let Some(action) = key.action.as_deref() {
        if action.value.as_deref().is_some_and(|v| !v.is_empty()) {
            return action.clone();
        }
    }
    MobileCommand {
        command_type: "input".into(),
        value: Some(key_value.to_string()),
        fallback_value: None,
    }
}

pub fn resolve_stack_item_command(
    item: &MobileKeyStackItem,
    ascii_mode: bool,
    is_symbol_layer: bool,
) -> MobileCommand {
    let item_value = item.value.as_deref().unwrap_or(&item.label);
    if ascii_mode {
        if let Some(action) = item.ascii_action.as_ref() {
            return action.clone();
        }
        if let Some(value) = item.ascii_value.as_deref().filter(|s| !s.is_empty()) {
            return MobileCommand {
                command_type: if is_symbol_layer { "directInput" } else { "input" }.into(),
                value: Some(value.to_string()),
                fallback_value: None,
            };
        }
        if is_symbol_layer {
            if let Some(action) = item.action.as_ref() {
                if !is_text_command_type(&action.command_type)
                    || is_explicit_action(action, item_value)
                {
                    return action.clone();
                }
            }
            return MobileCommand {
                command_type: "directInput".into(),
                value: Some(item_value.to_string()),
                fallback_value: None,
            };
        }
        if let Some(action) = item.action.as_ref() {
            return action.clone();
        }
        return MobileCommand {
            command_type: "input".into(),
            value: Some(item_value.to_string()),
            fallback_value: None,
        };
    }
    let is_text_item = item
        .action
        .as_ref()
        .is_none_or(|action| is_text_command_type(&action.command_type));
    if is_symbol_layer && is_text_item {
        if let Some(action) = item.action.as_ref() {
            if is_explicit_action(action, item_value) {
                return action.clone();
            }
        }
        return MobileCommand {
            command_type: "directInput".into(),
            value: Some(item_value.to_string()),
            fallback_value: None,
        };
    }
    if let Some(action) = item.action.as_ref() {
        if is_explicit_action(action, item_value) {
            return action.clone();
        }
    }
    if let Some(rime_value) = item.rime_value.as_deref().filter(|s| !s.is_empty()) {
        return MobileCommand {
            command_type: "rimeInput".into(),
            value: Some(rime_value.to_string()),
            fallback_value: Some(item_value.to_string()),
        };
    }
    if let Some(ascii_value) = item
        .ascii_value
        .as_deref()
        .filter(|s| !s.is_empty() && *s != item_value && is_ascii_partner(item_value, s))
    {
        return MobileCommand {
            command_type: "rimeInput".into(),
            value: Some(ascii_value.to_string()),
            fallback_value: Some(item_value.to_string()),
        };
    }
    if let Some(action) = item.action.as_ref() {
        if action.value.as_deref().is_some_and(|v| !v.is_empty()) {
            return action.clone();
        }
    }
    MobileCommand {
        command_type: "input".into(),
        value: Some(item_value.to_string()),
        fallback_value: None,
    }
}

pub fn commands_match_for_alternate(a: &MobileCommand, b: &MobileCommand) -> bool {
    if is_text_command_type(&a.command_type) && is_text_command_type(&b.command_type) {
        let ta = a.value.as_deref().unwrap_or("");
        let tb = b.value.as_deref().unwrap_or("");
        return are_text_partners(ta, tb);
    }
    a.command_type == b.command_type && a.value == b.value
}

pub fn resolve_explicit_alternates(
    key: &MobileKey,
    ascii_mode: bool,
    is_symbol_layer: bool,
) -> Vec<(String, MobileCommand)> {
    let source = if ascii_mode && !key.ascii_alternates.is_empty() {
        &key.ascii_alternates
    } else {
        &key.alternates
    };
    let configured_lp = if ascii_mode {
        key.ascii_long_press.as_deref().or(key.long_press.as_deref())
    } else {
        key.long_press.as_deref()
    };
    let mode_action = resolve_tap_command(key, ascii_mode, is_symbol_layer);
    if source.is_empty() {
        let is_backspace = mode_action.command_type == "backspace";
        let has_legacy_lp = configured_lp.is_some()
            || (!is_backspace && key.hint.as_deref().is_some_and(|h| !h.trim().is_empty()));
        if !has_legacy_lp {
            return Vec::new();
        }
        let command = configured_lp.cloned().unwrap_or_else(|| {
            if let Some(h) = key.hint.as_deref().filter(|h| is_single_hint_scalar(h)) {
                MobileCommand {
                    command_type: "input".into(),
                    value: Some(h.to_string()),
                    fallback_value: None,
                }
            } else {
                mode_action
            }
        });
        let label = command
            .value
            .clone()
            .filter(|v| !v.is_empty())
            .or_else(|| key.hint.clone())
            .unwrap_or_else(|| key.label.clone());
        return vec![(label, command)];
    }
    let mut options: Vec<(String, MobileCommand)> = source
        .iter()
        .map(|alt| {
            let command = if let Some(action) = alt.action.as_ref() {
                action.clone()
            } else if !ascii_mode {
                if let Some(rv) = alt.rime_value.as_deref().filter(|s| !s.is_empty()) {
                    MobileCommand {
                        command_type: "rimeInput".into(),
                        value: Some(rv.to_string()),
                        fallback_value: Some(alt.value.clone().unwrap_or_else(|| alt.label.clone())),
                    }
                } else {
                    let text = alt
                        .value
                        .as_deref()
                        .or(alt.rime_value.as_deref())
                        .unwrap_or(&alt.label);
                    MobileCommand {
                        command_type: if is_symbol_layer {
                            "directInput".into()
                        } else {
                            "input".into()
                        },
                        value: Some(text.to_string()),
                        fallback_value: None,
                    }
                }
            } else {
                let text = alt
                    .value
                    .as_deref()
                    .or(alt.rime_value.as_deref())
                    .unwrap_or(&alt.label);
                MobileCommand {
                    command_type: if is_symbol_layer {
                        "directInput".into()
                    } else {
                        "input".into()
                    },
                    value: Some(text.to_string()),
                    fallback_value: None,
                }
            };
            (alt.label.clone(), command)
        })
        .collect();
    if let Some(lp) = configured_lp {
        if !options
            .iter()
            .any(|(_, cmd)| commands_match_for_alternate(cmd, lp))
        {
            let label = lp
                .value
                .clone()
                .filter(|v| !v.is_empty())
                .or_else(|| key.hint.clone())
                .unwrap_or_else(|| key.label.clone());
            options.insert(0, (label, lp.clone()));
        }
    }
    options
}

pub(crate) fn sanitize_fields(mut layout: MobileLayout) -> MobileLayout {
    if layout.id.trim().is_empty() {
        layout.id = DEFAULT_KEYBOARD_ID.into();
    }
    if layout.name.trim().is_empty() {
        layout.name = DEFAULT_KEYBOARD_NAME.into();
    }
    layout.height = clamp(layout.height, 160.0, 420.0);
    layout.candidate_bar_height = clamp(layout.candidate_bar_height, 36.0, 96.0);
    layout.bottom_inset = clamp(layout.bottom_inset, 0.0, 80.0);
    layout.horizontal_gap = clamp(layout.horizontal_gap, 0.0, 24.0);
    layout.vertical_gap = clamp(layout.vertical_gap, 0.0, 24.0);
    layout.outer_inset = clamp(layout.outer_inset, 0.0, 32.0);
    layout.max_key_height = clamp(layout.max_key_height, 36.0, 84.0);
    for align in [&mut layout.hint_align, &mut layout.bottom_hint_align] {
        if !matches!(align.as_deref(), Some("left" | "center" | "right")) {
            *align = None;
        }
    }
    for key in layout.rows.iter_mut()
        .chain(&mut layout.ascii_rows)
        .chain(&mut layout.number_rows)
        .chain(&mut layout.symbol_rows)
        .chain(layout.layers.values_mut().flatten())
        .flatten()
    {
        sanitize_key(key);
    }
    layout.floating.margin = clamp(layout.floating.margin, 0.0, 24.0);
    layout.floating.portrait.scale = clamp(layout.floating.portrait.scale, 0.70, 1.0);
    layout.floating.landscape.scale = clamp(layout.floating.landscape.scale, 0.45, 1.0);
    sanitize_toolbar_buttons(&mut layout.toolbar_buttons);
    layout.layers.retain(|name, rows| {
        !name.trim().is_empty()
            && name != "letters"
            && name != "numbers"
            && name != "symbols"
            && !rows.is_empty()
    });
    layout.has_mnemonics = layout.rows.iter().flatten().any(|key| {
        key.mnemonic
            .as_deref()
            .is_some_and(MobileKeyMnemonic::is_non_empty)
    }) || layout.layers.values().flatten().flatten().any(|key| {
        key.mnemonic
            .as_deref()
            .is_some_and(MobileKeyMnemonic::is_non_empty)
    });
    strip_legacy_backspace_long_press_on_layout(&mut layout);
    layout
}

pub(crate) fn sanitize(layout: MobileLayout) -> MobileLayout {
    let mut layout = sanitize_fields(layout);
    propagate_ascii_function_key_icons(&layout.rows, &mut layout.ascii_rows);
    layout
}

fn sanitize_key_gap(gap: Option<f32>) -> Option<f32> {
    gap.filter(|v| v.is_finite() && *v > 0.0 && *v <= 3.0)
}

fn deserialize_lossy_key_gap<'de, D>(deserializer: D) -> Result<Option<f32>, D::Error>
where
    D: serde::Deserializer<'de>,
{
    struct LossyGapVisitor;

    impl<'de> serde::de::Visitor<'de> for LossyGapVisitor {
        type Value = Option<f32>;

        fn expecting(&self, formatter: &mut std::fmt::Formatter) -> std::fmt::Result {
            formatter.write_str("an optional finite number between 0 and 3")
        }

        fn visit_i64<E>(self, value: i64) -> Result<Self::Value, E> {
            Ok(sanitize_key_gap(Some(value as f32)))
        }

        fn visit_u64<E>(self, value: u64) -> Result<Self::Value, E> {
            Ok(sanitize_key_gap(Some(value as f32)))
        }

        fn visit_f64<E>(self, value: f64) -> Result<Self::Value, E> {
            Ok(sanitize_key_gap(Some(value as f32)))
        }

        fn visit_none<E>(self) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_unit<E>(self) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_some<D2>(self, deserializer: D2) -> Result<Self::Value, D2::Error>
        where
            D2: serde::Deserializer<'de>,
        {
            deserializer.deserialize_any(self)
        }

        fn visit_bool<E>(self, _value: bool) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_str<E>(self, _value: &str) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_bytes<E>(self, _value: &[u8]) -> Result<Self::Value, E> {
            Ok(None)
        }

        fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
        where
            A: serde::de::SeqAccess<'de>,
        {
            while seq.next_element::<serde::de::IgnoredAny>()?.is_some() {}
            Ok(None)
        }

        fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
        where
            A: serde::de::MapAccess<'de>,
        {
            while map
                .next_entry::<serde::de::IgnoredAny, serde::de::IgnoredAny>()?
                .is_some()
            {}
            Ok(None)
        }
    }

    deserializer.deserialize_any(LossyGapVisitor)
}

pub fn sanitize_toolbar_buttons(buttons: &mut Vec<MobileToolbarButton>) {
    let mut seen_toolbar_ids = std::collections::HashSet::new();
    buttons.retain_mut(|button| {
        button.id = button.id.trim().to_string();
        button.label = button.label.trim().to_string();
        if button.id.is_empty() || !seen_toolbar_ids.insert(button.id.clone()) {
            return false;
        }
        let is_builtin = matches!(
            button.id.as_str(),
            "rime" | "language" | "ai" | "editor" | "clipboard" | "emoji" | "layout" | "phrases"
        );
        is_builtin || button.action.is_some()
    });
    buttons.truncate(24);
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct PartialMobileLayout {
    #[serde(default)]
    keyboard: Option<Box<PartialMobileLayout>>,
    version: Option<u32>,
    meta: Option<MobileKeyboardMeta>,
    keyboard_id: Option<String>,
    keyboard_variant: Option<String>,
    keyboard_name: Option<String>,
    adaptive_height: Option<bool>,
    key_rules: Option<String>,
    inherits_default_layers: Option<bool>,
    number_row: Option<MobileNumberRowMode>,
    key_groups: Option<BTreeMap<String, MobileKeyGroup>>,
    #[serde(alias = "keyboardHeightDp")]
    height: Option<f32>,
    #[serde(alias = "candidateBarHeightDp")]
    candidate_bar_height: Option<f32>,
    #[serde(alias = "keyboardBottomInsetDp")]
    bottom_inset: Option<f32>,
    #[serde(alias = "horizontalGapDp")]
    horizontal_gap: Option<f32>,
    #[serde(alias = "verticalGapDp")]
    vertical_gap: Option<f32>,
    #[serde(alias = "outerInsetDp")]
    outer_inset: Option<f32>,
    #[serde(alias = "maxKeyHeightDp")]
    max_key_height: Option<f32>,
    symbol_auto_return: Option<bool>,
    hint_align: Option<String>,
    bottom_hint_align: Option<String>,
    phrases: Option<Vec<String>>,
    toolbar_buttons: Option<Vec<MobileToolbarButton>>,
    floating: Option<PartialMobileFloatingLayout>,
    rows: Option<Vec<Vec<MobileKey>>>,
    ascii_rows: Option<Vec<Vec<MobileKey>>>,
    number_rows: Option<Vec<Vec<MobileKey>>>,
    symbol_rows: Option<Vec<Vec<MobileKey>>>,
    #[serde(
        default,
        alias = "pages",
        alias = "keyboards",
        deserialize_with = "optional_layers"
    )]
    layers: Option<BTreeMap<String, Option<Vec<Vec<MobileKey>>>>>,
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialMobileFloatingLayout {
    #[serde(alias = "marginDp")]
    margin: Option<f32>,
    portrait: Option<PartialMobileFloatingProfile>,
    landscape: Option<PartialMobileFloatingProfile>,
}

#[derive(Default, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PartialMobileFloatingProfile {
    enabled: Option<bool>,
    scale: Option<f32>,
}

#[derive(Clone, Deserialize)]
#[serde(untagged)]
enum PartialLayerRows {
    Rows(Vec<Vec<MobileKey>>),
    Object { rows: Vec<Vec<MobileKey>> },
}

impl PartialLayerRows {
    fn into_rows(self) -> Vec<Vec<MobileKey>> {
        match self {
            Self::Rows(rows) | Self::Object { rows } => rows,
        }
    }
}

fn optional_layers<'de, D>(
    deserializer: D,
) -> Result<Option<BTreeMap<String, Option<Vec<Vec<MobileKey>>>>>, D::Error>
where
    D: Deserializer<'de>,
{
    let raw = Option::<BTreeMap<String, Option<PartialLayerRows>>>::deserialize(deserializer)?;
    Ok(raw.map(|layers| {
        layers
            .into_iter()
            .filter_map(|(name, rows)| match rows {
                Some(rows) => {
                    let rows = rows.into_rows();
                    (!rows.is_empty()).then_some((name, Some(rows)))
                }
                None => Some((name, None)),
            })
            .collect()
    }))
}

fn command_produces_text(cmd: &MobileCommand) -> bool {
    if cmd.command_type == "handwriting" {
        return true;
    }
    matches!(
        cmd.command_type.as_str(),
        "input" | "directInput" | "rimeInput"
    ) && cmd.value.as_deref().is_some_and(|v| !v.is_empty())
}

fn stack_item_produces_text(item: &MobileKeyStackItem) -> bool {
    if let Some(action) = item.action.as_ref() {
        if command_produces_text(action) {
            return true;
        }
        return item
            .ascii_action
            .as_ref()
            .is_some_and(command_produces_text);
    }
    if item
        .ascii_action
        .as_ref()
        .is_some_and(command_produces_text)
    {
        return true;
    }
    item.value.as_deref().is_some_and(|v| !v.is_empty())
        || item.rime_value.as_deref().is_some_and(|v| !v.is_empty())
        || item.ascii_value.as_deref().is_some_and(|v| !v.is_empty())
        || !item.label.trim().is_empty()
}

pub(crate) fn key_produces_text(key: &MobileKey) -> bool {
    if key.stack.iter().any(stack_item_produces_text) {
        return true;
    }
    if let Some(action) = key.action.as_deref() {
        if command_produces_text(action) {
            return true;
        }
        return key
            .ascii_action
            .as_deref()
            .is_some_and(command_produces_text);
    }
    if key
        .ascii_action
        .as_deref()
        .is_some_and(command_produces_text)
    {
        return true;
    }
    key.value.as_deref().is_some_and(|v| !v.is_empty())
        || key.rime_value.as_deref().is_some_and(|v| !v.is_empty())
        || key.ascii_value.as_deref().is_some_and(|v| !v.is_empty())
        || !key.label.trim().is_empty()
}

pub(crate) fn rows_have_text_key(rows: &[Vec<MobileKey>]) -> bool {
    rows.iter().any(|row| row.iter().any(key_produces_text))
}

impl PartialMobileLayout {
    fn into_layout(mut self) -> Option<PartialMobileLayout> {
        let mut out = if let Some(keyboard) = self.keyboard.take() {
            *keyboard
        } else if self.has_any_value() {
            self
        } else {
            return None;
        };
        strip_legacy_backspace_long_press_on_partial(&mut out);
        Some(out)
    }

    pub(crate) fn has_rows(&self) -> bool {
        self.rows.is_some()
    }

    pub(crate) fn has_version(&self) -> bool {
        self.version.is_some()
    }

    pub(crate) fn header_and_meta_ids(&self) -> (Option<&str>, Option<&str>) {
        (
            self.keyboard_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty()),
            self.meta
                .as_ref()
                .and_then(|m| m.id.as_deref())
                .map(str::trim)
                .filter(|s| !s.is_empty()),
        )
    }

    pub(crate) fn has_valid_rows(&self) -> bool {
        match self.rows.as_ref() {
            Some(rows) => !rows.is_empty() && rows.iter().all(|row| !row.is_empty()),
            None => self.inherits_default_layers == Some(true) && self.has_layout_or_meta_value(),
        }
    }

    /// Whether an active `keyboard.yaml` carries an actual layout (either `rows`
    /// with at least one text-producing key, `inheritsDefaultLayers: true` with
    /// metadata/settings on a non-truncated file, or anonymous partial overlay
    /// settings rather than a header-only stub or an own keyboard whose rows
    /// were truncated or wiped out).
    pub(crate) fn has_usable_active_layout(&self) -> bool {
        let has_explicit_id = self
            .keyboard_id
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty())
            || self
                .meta
                .as_ref()
                .and_then(|m| m.id.as_deref())
                .is_some_and(|s| !s.trim().is_empty());
        if let Some(rows) = self.rows.as_ref() {
            if rows.iter().any(|row| !row.is_empty()) {
                return rows_have_text_key(rows);
            }
            // Explicit empty rows on a named keyboard is unusable; on an anonymous
            // partial overlay (`rows: []`) it inherits default rows.
            return !has_explicit_id;
        }
        // Files saved with `keyRules` always carry explicit `rows`; missing `rows`
        // indicates truncation before `rows:`.
        if self.key_rules.is_some() {
            return false;
        }
        if has_explicit_id {
            return self.inherits_default_layers == Some(true) && self.has_layout_or_meta_value();
        }
        if self.inherits_default_layers == Some(true) {
            return self.has_layout_or_meta_value();
        }
        self.number_row.is_some()
            || self
                .key_groups
                .as_ref()
                .is_some_and(|groups| !groups.is_empty())
            || self.height.is_some()
            || self.candidate_bar_height.is_some()
            || self.bottom_inset.is_some()
            || self.horizontal_gap.is_some()
            || self.vertical_gap.is_some()
            || self.outer_inset.is_some()
            || self.max_key_height.is_some()
            || self.symbol_auto_return.is_some()
            || self.hint_align.is_some()
            || self.bottom_hint_align.is_some()
            || self.phrases.is_some()
            || self.toolbar_buttons.is_some()
            || self.floating.is_some()
            || self
                .ascii_rows
                .as_ref()
                .is_some_and(|rows| rows.iter().any(|row| !row.is_empty()))
            || self.number_rows.is_some()
            || self.symbol_rows.is_some()
            || self
                .layers
                .as_ref()
                .is_some_and(|layers| !layers.is_empty())
    }

    fn has_layout_or_meta_value(&self) -> bool {
        let has_meta = self.meta.as_ref().is_some_and(|meta| {
            meta.id.as_deref().is_some_and(|s| !s.trim().is_empty())
                || meta.name.as_deref().is_some_and(|s| !s.trim().is_empty())
                || meta.author.as_deref().is_some_and(|s| !s.trim().is_empty())
                || meta
                    .description
                    .as_deref()
                    .is_some_and(|s| !s.trim().is_empty())
                || !meta.recommended_schemas.is_empty()
        });
        has_meta
            || self.keyboard_id.is_some()
            || self.keyboard_variant.is_some()
            || self.keyboard_name.is_some()
            || self.adaptive_height.is_some()
            || self.number_row.is_some()
            || self
                .key_groups
                .as_ref()
                .is_some_and(|groups| !groups.is_empty())
            || self.height.is_some()
            || self.candidate_bar_height.is_some()
            || self.bottom_inset.is_some()
            || self.horizontal_gap.is_some()
            || self.vertical_gap.is_some()
            || self.outer_inset.is_some()
            || self.max_key_height.is_some()
            || self.symbol_auto_return.is_some()
            || self.hint_align.is_some()
            || self.bottom_hint_align.is_some()
            || self.phrases.is_some()
            || self.toolbar_buttons.is_some()
            || self.floating.is_some()
            || self.rows.is_some()
            || self
                .ascii_rows
                .as_ref()
                .is_some_and(|rows| rows.iter().any(|row| !row.is_empty()))
            || self.number_rows.is_some()
            || self.symbol_rows.is_some()
            || self
                .layers
                .as_ref()
                .is_some_and(|layers| !layers.is_empty())
    }

    fn has_any_value(&self) -> bool {
        self.version.is_some()
            || self.meta.is_some()
            || self.inherits_default_layers.is_some()
            || self.has_layout_or_meta_value()
    }
}

impl MobileLayout {
    fn apply(&mut self, partial: PartialMobileLayout) {
        if let Some(meta) = partial.meta {
            if let Some(id) = meta.id.filter(|s| !s.trim().is_empty()) {
                self.id = id;
            }
            if let Some(name) = meta.name.filter(|s| !s.trim().is_empty()) {
                self.name = name;
            }
            if meta.author.is_some() {
                self.author = meta.author;
            }
            if meta.description.is_some() {
                self.description = meta.description;
            }
            if !meta.recommended_schemas.is_empty() {
                self.recommended_schemas = meta.recommended_schemas;
            }
        }
        if let Some(id) = partial.keyboard_id.filter(|s| !s.trim().is_empty()) {
            self.id = id;
        }
        if let Some(variant) = partial.keyboard_variant.filter(|s| !s.trim().is_empty()) {
            self.variant_id = Some(variant);
        }
        if let Some(name) = partial.keyboard_name.filter(|s| !s.trim().is_empty()) {
            self.name = name;
        }
        assign(&mut self.adaptive_height, partial.adaptive_height);
        if let Some(rules) = partial.key_rules.filter(|s| !s.trim().is_empty()) {
            self.key_rules = Some(rules);
        }
        assign(&mut self.number_row, partial.number_row);
        if let Some(groups) = partial.key_groups {
            self.key_groups.extend(groups);
        }
        assign(&mut self.height, partial.height);
        assign(&mut self.candidate_bar_height, partial.candidate_bar_height);
        assign(&mut self.bottom_inset, partial.bottom_inset);
        assign(&mut self.horizontal_gap, partial.horizontal_gap);
        assign(&mut self.vertical_gap, partial.vertical_gap);
        assign(&mut self.outer_inset, partial.outer_inset);
        assign(&mut self.max_key_height, partial.max_key_height);
        assign(&mut self.symbol_auto_return, partial.symbol_auto_return);
        assign(&mut self.hint_align, partial.hint_align.map(Some));
        assign(
            &mut self.bottom_hint_align,
            partial.bottom_hint_align.map(Some),
        );
        assign(&mut self.phrases, partial.phrases);
        assign(&mut self.toolbar_buttons, partial.toolbar_buttons);
        if let Some(floating) = partial.floating {
            self.floating.apply(floating);
        }
        let non_empty_rows = |rows: Option<Vec<Vec<MobileKey>>>| {
            rows.filter(|rows| rows.iter().any(|row| !row.is_empty()))
        };
        // Empty or all-empty-rows matrices never replace inherited layers.
        assign(&mut self.rows, non_empty_rows(partial.rows));
        assign(&mut self.ascii_rows, non_empty_rows(partial.ascii_rows));
        assign(&mut self.number_rows, non_empty_rows(partial.number_rows));
        assign(&mut self.symbol_rows, non_empty_rows(partial.symbol_rows));
        if let Some(layers) = partial.layers {
            for (name, rows) in layers {
                match rows {
                    Some(rows) => {
                        self.layers.insert(name, rows);
                    }
                    None => {
                        self.layers.remove(&name);
                    }
                }
            }
        }
    }
}

impl MobileFloatingLayout {
    fn apply(&mut self, partial: PartialMobileFloatingLayout) {
        assign(&mut self.margin, partial.margin);
        if let Some(portrait) = partial.portrait {
            self.portrait.apply(portrait);
        }
        if let Some(landscape) = partial.landscape {
            self.landscape.apply(landscape);
        }
    }
}

impl MobileFloatingProfile {
    fn apply(&mut self, partial: PartialMobileFloatingProfile) {
        assign(&mut self.enabled, partial.enabled);
        assign(&mut self.scale, partial.scale);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scheme_layouts_keep_their_own_rows_and_share_english_qwerty() {
        let standard = resolve_mobile_layout_from_yaml(DEFAULT_MOBILE_LAYOUT_YAML);
        let expected: serde_json::Value =
            serde_json::from_str(&serde_json::to_string(&standard.rows).unwrap()).unwrap();
        let letters: String = standard
            .ascii_rows
            .iter()
            .flatten()
            .filter_map(|key| key.value.as_deref())
            .filter(|value| value.len() == 1 && value.as_bytes()[0].is_ascii_lowercase())
            .collect();
        assert_eq!(letters, "qwertyuiopasdfghjklzxcvbnm");
        let bottom = standard.ascii_rows.last().unwrap();
        for (chinese, english) in [("，", ","), ("。", ".")] {
            assert!(bottom
                .iter()
                .any(|key| key.label == chinese && key.ascii_value.as_deref() == Some(english)));
        }
        assert!(!bottom.iter().any(|key| key
            .action
            .as_ref()
            .is_some_and(
                |action| action.command_type == "mode" && action.value.as_deref() == Some("toggle")
            )));
        for source in [
            include_str!("../keyboards/lssp_3x5.yaml"),
            include_str!("../keyboards/keydo30.yaml"),
            include_str!("../keyboards/bopomofo.yaml"),
            include_str!("../keyboards/stroke.yaml"),
            include_str!("../keyboards/handwriting.yaml"),
            include_str!("../keyboards/japanese.yaml"),
            "inheritsDefaultLayers: false\nrows: [[{label: 自, value: z}]]",
        ] {
            let layout = resolve_mobile_layout_from_yaml(source);
            let json: serde_json::Value =
                serde_json::from_str(&mobile_layout_json(&layout).unwrap()).unwrap();
            assert_ne!(json["rows"], expected);
            assert_eq!(json["asciiRows"], expected);
        }
    }

    /// Resolves `source` through the library/editor path and the IME path.
    fn resolve_both_paths(source: &str) -> [serde_json::Value; 2] {
        use std::sync::atomic::{AtomicUsize, Ordering};
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let path = std::env::temp_dir().join(format!(
            "keytao-keyboard-both-{}-{}.yaml",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::write(&path, source).unwrap();
        let from_paths = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        fs::remove_file(path).ok();
        [resolve_mobile_layout_from_yaml(source), from_paths]
            .map(|layout| serde_json::from_str(&mobile_layout_json(&layout).unwrap()).unwrap())
    }

    fn default_rows_json() -> serde_json::Value {
        let layout = resolve_mobile_layout_from_yaml(DEFAULT_MOBILE_LAYOUT_YAML);
        serde_json::from_str::<serde_json::Value>(&mobile_layout_json(&layout).unwrap()).unwrap()
            ["rows"]
            .take()
    }

    #[test]
    fn file_ascii_rows_replace_bundled_qwerty_on_both_resolve_paths() {
        let english = serde_json::json!([[
            {"label": "A", "value": "a", "hint": "1", "swipeLeft": {"type": "input", "value": "1"}}
        ]]);
        for json in resolve_both_paths(
            "rows: [[{label: 自, value: z}]]\nasciiRows: [[{label: A, value: a, hint: '1', swipeLeft: {type: input, value: '1'}}]]",
        ) {
            assert_eq!(json["asciiRows"], english);
            assert_eq!(json["rows"][0][0]["label"], "自");
        }
        for json in resolve_both_paths("rows: [[{label: 自, value: z}]]\nasciiRows: []") {
            assert_eq!(json["asciiRows"], default_rows_json());
        }
    }

    #[test]
    fn file_with_only_ascii_rows_is_applied() {
        for json in resolve_both_paths("asciiRows: [[{label: A, value: a}]]") {
            assert_eq!(
                json["asciiRows"],
                serde_json::json!([[{"label": "A", "value": "a"}]])
            );
            assert_eq!(json["rows"], default_rows_json());
        }
    }

    #[test]
    fn new_hint_fields_parse_and_unknown_align_means_default() {
        for json in resolve_both_paths(
            "meta: {id: my.hints, name: Hints}\nhintAlign: diagonal\nbottomHintAlign: center\nrows: [[{label: 自, value: z, bottomHint: Z}]]",
        ) {
            assert_eq!(json["id"], "my.hints");
            assert_eq!(json["rows"][0][0]["bottomHint"], "Z");
            assert_eq!(json["hintAlign"], serde_json::Value::Null);
            assert_eq!(json["bottomHintAlign"], "center");
        }
        for json in resolve_both_paths("hintAlign: right") {
            assert_eq!(json["hintAlign"], "right");
            assert_eq!(json["rows"], default_rows_json());
        }
    }

    #[test]
    fn key_gaps_round_trip_and_drop_invalid_values_without_dropping_keys() {
        let source = r#"
meta:
  id: my.custom_gaps
  name: Custom Gaps
rows:
  - - { label: mycustom, value: a, gapLeft: 0.5, gapRight: 4.5 }
    - { label: b, value: b, gapLeft: 0, gapRight: -1 }
    - { label: c, value: c, gapLeft: .nan, gapRight: .inf }
    - { label: d, value: d, gapLeft: "abc", gapRight: "0.5" }
    - { label: e, value: e, gapLeft: true, gapRight: [1, 2] }
    - { label: f, value: f, gapLeft: { nested: 1 }, gapRight: 3.0 }
asciiRows:
  - - { label: A, value: a, gapRight: 1.25 }
numberRows:
  - - { label: "1", value: "1", gapLeft: 0.75 }
symbolRows:
  - - { label: "+", value: "+", gapRight: 0.25 }
layers:
  extra:
    - - { label: x, value: x, gapLeft: 2.0, gapRight: 0.0 }
"#;
        for json in resolve_both_paths(source) {
            assert_eq!(json["id"], "my.custom_gaps");
            assert_eq!(json["rows"][0][0]["label"], "mycustom");
            assert_eq!(json["rows"][0][0]["gapLeft"], 0.5);
            assert!(json["rows"][0][0].get("gapRight").is_none());
            assert!(json["rows"][0][1].get("gapLeft").is_none());
            assert!(json["rows"][0][1].get("gapRight").is_none());
            assert!(json["rows"][0][2].get("gapLeft").is_none());
            assert!(json["rows"][0][2].get("gapRight").is_none());
            assert_eq!(json["rows"][0][3]["label"], "d");
            assert!(json["rows"][0][3].get("gapLeft").is_none());
            assert!(json["rows"][0][3].get("gapRight").is_none());
            assert_eq!(json["rows"][0][4]["label"], "e");
            assert!(json["rows"][0][4].get("gapLeft").is_none());
            assert!(json["rows"][0][4].get("gapRight").is_none());
            assert_eq!(json["rows"][0][5]["label"], "f");
            assert!(json["rows"][0][5].get("gapLeft").is_none());
            assert_eq!(json["rows"][0][5]["gapRight"], 3.0);
            assert_eq!(json["asciiRows"][0][0]["gapRight"], 1.25);
            assert_eq!(json["numberRows"][0][0]["gapLeft"], 0.75);
            assert_eq!(json["symbolRows"][0][0]["gapRight"], 0.25);
            assert_eq!(json["layers"]["extra"][0][0]["gapLeft"], 2.0);
            assert!(json["layers"]["extra"][0][0].get("gapRight").is_none());
        }
        let layout = resolve_mobile_layout_from_yaml(source);
        let preview: serde_json::Value =
            serde_json::from_str(&mobile_layout_preview_json(&layout).unwrap()).unwrap();
        assert_eq!(preview["rows"][0][0]["gapLeft"], 0.5);
        assert!(preview["rows"][0][0].get("gapRight").is_none());
        assert_eq!(preview["rows"][0][5]["gapRight"], 3.0);
        assert!(preview["rows"][0][1].get("gapLeft").is_none());
    }

    #[test]
    fn symbol_strip_height_round_trips_and_clamps_on_custom_layers() {
        let layout = resolve_mobile_layout_from_yaml(
            "rows: [[{label: symbols, rowSpan: 3, stackItemHeight: 40, stack: [{label: '+', value: '+'}]}]]\nlayers: {extra: [[{label: math, stackItemHeight: 120}]]}",
        );
        let json: serde_json::Value = serde_json::from_str(&mobile_layout_json(&layout).unwrap()).unwrap();
        assert_eq!(json["rows"][0][0]["stackItemHeight"], 40.0);
        assert_eq!(json["rows"][0][0]["rowSpan"], 3);
        assert_eq!(json["rows"][0][0]["stack"][0]["value"], "+");
        assert_eq!(json["layers"]["extra"][0][0]["stackItemHeight"], 96.0);
    }

    #[test]
    fn default_layout_yaml_resolves() {
        let layout = resolve_mobile_layout_from_paths(None, None).unwrap();
        assert_eq!(layout.height + layout.candidate_bar_height, 288.0);
        assert_eq!(layout.clipboard_row_height, 44.0);
        assert_eq!(layout.clipboard_delete_hit_width, 44.0);
        assert_eq!(layout.rows.len(), 4);
        assert_eq!(layout.rows[0][0].label, "q");
        assert_eq!(layout.number_rows[0][0].label, "+");
        assert_eq!(layout.symbol_rows[0][0].label, "中文");
        assert_eq!(layout.symbol_rows[1][0].label, "【");
        assert!(!layout.floating.portrait.enabled);
        assert_eq!(layout.floating.portrait.scale, 0.88);
        assert!(layout.floating.landscape.enabled);
        assert_eq!(layout.floating.landscape.scale, 0.62);
        let json = mobile_layout_json(&layout).unwrap();
        assert!(json.contains("\"numberRows\""));
        assert!(json.contains("\"symbols_marks\""));
        assert!(json.contains("\"floating\""));
        assert!(json.contains("\"clipboardRowHeight\":44.0"));
        assert!(json.contains("\"clipboardDeleteHitWidth\":44.0"));
    }

    #[test]
    fn layout_preserves_navigation_commands_and_keyboard_settings() {
        let partial = parse_mobile_layout_yaml(
            r#"
symbolAutoReturn: true
phrases: ["自定义", "收到"]
rows:
  - [
      { label: "返回", action: { type: keyboardMode, value: back } },
      { label: "符号", action: { type: keyboardMode, value: "symbols:last" } },
      { label: "Emoji", action: { type: keyboardMode, value: "emoji:last" } },
      { label: "短语", action: { type: panel, value: phrases } },
      { label: "未知", action: { type: keyboardMode, value: future } }
    ]
"#,
        )
        .unwrap();
        let mut layout = MobileLayout::default();
        assert!(!layout.symbol_auto_return);
        assert_eq!(layout.phrases, ["谢谢", "好的", "收到", "稍等", "我在路上"]);
        layout.apply(partial);
        let values: Vec<_> = layout.rows[0]
            .iter()
            .map(|key| key.action.as_ref().unwrap().value.as_deref().unwrap())
            .collect();
        assert_eq!(
            values,
            ["back", "symbols:last", "emoji:last", "phrases", "future"]
        );
        let json: serde_json::Value =
            serde_json::from_str(&mobile_layout_json(&layout).unwrap()).unwrap();
        assert_eq!(json["symbolAutoReturn"], true);
        assert_eq!(json["phrases"], serde_json::json!(["自定义", "收到"]));
        layout.apply(parse_mobile_layout_yaml("phrases: []").unwrap());
        assert!(layout.phrases.is_empty());
    }

    #[test]
    fn shipped_default_layout_has_valid_layer_references() {
        use std::collections::BTreeSet;

        const KNOWN_EDIT_VERBS: &[&str] = &[
            "clearAll",
            "copy",
            "cursorDown",
            "cursorLeft",
            "cursorRight",
            "cursorUp",
            "cut",
            "forwardDelete",
            "lineEnd",
            "lineStart",
            "paste",
            "pasteText",
            "redo",
            "repeatCommit",
            "selectAll",
            "selectLeft",
            "selectRight",
            "tab",
            "toggleSelection",
            "undo",
        ];
        const KNOWN_PANELS: &[&str] =
            &["clipboard", "close", "home", "phrases", "rime", "selection"];

        fn collect_command_references(key: &MobileKey, references: &mut BTreeSet<String>) {
            fn collect(command: Option<&MobileCommand>, references: &mut BTreeSet<String>) {
                let Some(command) = command else {
                    return;
                };
                let value = || {
                    command
                        .value
                        .as_deref()
                        .filter(|value| !value.trim().is_empty())
                        .unwrap_or_else(|| {
                            panic!("{} command must name a value", command.command_type)
                        })
                };
                match command.command_type.as_str() {
                    "keyboardMode" => {
                        references.insert(value().to_owned());
                    }
                    "edit" => assert!(
                        KNOWN_EDIT_VERBS.contains(&value()),
                        "unknown edit verb {}",
                        value()
                    ),
                    "panel" => {
                        assert!(KNOWN_PANELS.contains(&value()), "unknown panel {}", value())
                    }
                    _ => {}
                }
            }

            for command in [
                key.action.as_deref(),
                key.ascii_action.as_deref(),
                key.swipe_up.as_deref(),
                key.swipe_down.as_deref(),
                key.long_press.as_deref(),
                key.ascii_long_press.as_deref(),
            ] {
                collect(command, references);
            }
            for item in &key.stack {
                collect(item.action.as_ref(), references);
                collect(item.ascii_action.as_ref(), references);
            }
            for item in key.alternates.iter().chain(&key.ascii_alternates) {
                collect(item.action.as_ref(), references);
            }
        }

        let partial = parse_mobile_layout_yaml(DEFAULT_MOBILE_LAYOUT_YAML)
            .expect("shipped default keyboard YAML must parse");
        let rows = partial.rows.as_ref().expect("letters layer must exist");
        let number_rows = partial
            .number_rows
            .as_ref()
            .expect("numbers layer must exist");
        let symbol_rows = partial
            .symbol_rows
            .as_ref()
            .expect("symbols layer must exist");
        let layers = partial.layers.as_ref().expect("custom layers must exist");

        for (name, rows) in [
            ("letters", rows),
            ("numbers", number_rows),
            ("symbols", symbol_rows),
        ] {
            assert!(!rows.is_empty(), "built-in layer {name} must not be empty");
            assert!(
                rows.iter().all(|row| !row.is_empty()),
                "built-in layer {name} must not contain an empty row"
            );
        }

        let reserved = [
            "letters",
            "numbers",
            "symbols",
            "back",
            "symbols:last",
            "emoji:last",
        ];
        assert!(
            !layers.is_empty(),
            "shipped default must define custom layers"
        );
        for (name, rows) in layers {
            let rows = rows.as_ref().expect("default custom layer must not be null");
            assert!(
                !reserved.contains(&name.as_str()),
                "custom layer {name} uses a reserved name"
            );
            assert!(!rows.is_empty(), "custom layer {name} must not be empty");
            assert!(
                rows.iter().all(|row| !row.is_empty()),
                "custom layer {name} must not contain an empty row"
            );
        }

        let mut references = BTreeSet::new();
        for row in rows.iter().chain(number_rows).chain(symbol_rows) {
            for key in row {
                collect_command_references(key, &mut references);
            }
        }
        for rows in layers.values().flatten() {
            for key in rows.iter().flatten() {
                collect_command_references(key, &mut references);
            }
        }

        for reference in references {
            assert!(
                reserved.contains(&reference.as_str()) || layers.contains_key(&reference),
                "keyboardMode references missing layer {reference}"
            );
        }
    }

    #[test]
    fn layout_yaml_merges_and_clamps_floating_profiles() {
        let path = std::env::temp_dir().join(format!(
            "keytao-keyboard-floating-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        fs::write(
            &path,
            "floating:\n  margin: 40\n  portrait:\n    enabled: true\n    scale: 0.42\n  landscape:\n    enabled: false\n    scale: 0.42\n",
        )
        .unwrap();

        let layout = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        fs::remove_file(path).ok();

        assert_eq!(layout.floating.margin, 24.0);
        assert!(layout.floating.portrait.enabled);
        assert_eq!(layout.floating.portrait.scale, 0.70);
        assert!(!layout.floating.landscape.enabled);
        assert_eq!(layout.floating.landscape.scale, 0.45);
    }

    #[test]
    fn layout_yaml_accepts_custom_layers() {
        let path = std::env::temp_dir().join(format!(
            "keytao-keyboard-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        fs::write(
            &path,
            "height: 300\nlayers:\n  emoji:\n    - [ { label: \"🙂\", value: \"🙂\" } ]\n",
        )
        .unwrap();

        let layout = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        fs::remove_file(path).ok();

        assert_eq!(layout.height, 300.0);
        assert_eq!(layout.layers["emoji"][0][0].label, "🙂");
    }

    #[test]
    fn layout_yaml_preserves_more_key_alternates() {
        let path = std::env::temp_dir().join(format!(
            "keytao-keyboard-alternates-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        fs::write(
            &path,
            "rows:\n  - [ { label: \"，\", value: \"，\", alternates: [ { label: \"！\", value: \"！\" }, { label: \"？\", action: { type: directInput, value: \"？\" } } ] } ]\n",
        )
        .unwrap();

        let layout = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        fs::remove_file(path).ok();

        let alternates = &layout.rows[0][0].alternates;
        assert_eq!(alternates.len(), 2);
        assert_eq!(alternates[0].label, "！");
        assert_eq!(
            alternates[1].action.as_ref().unwrap().command_type,
            "directInput"
        );
    }

    #[test]
    fn layout_yaml_accepts_object_layer_rows() {
        let path = std::env::temp_dir().join(format!(
            "keytao-keyboard-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        fs::write(
            &path,
            "layers:\n  emoji:\n    rows:\n      - [ { label: \"🙂\", value: \"🙂\" } ]\n",
        )
        .unwrap();

        let layout = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        fs::remove_file(path).ok();

        assert_eq!(layout.layers["emoji"][0][0].label, "🙂");
    }

    #[test]
    fn empty_layers_do_not_clear_default_layers() {
        let path = std::env::temp_dir().join(format!(
            "keytao-keyboard-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        fs::write(&path, "layers: {}\n").unwrap();

        let layout = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        fs::remove_file(path).ok();

        assert!(layout.layers.contains_key("symbols_en"));
        assert!(layout.layers.contains_key("symbols_math"));
    }

    #[test]
    fn legacy_theme_yaml_keyboard_section_is_still_a_layout_source() {
        let path = std::env::temp_dir().join(format!(
            "keytao-legacy-theme-{}-{}.yaml",
            std::process::id(),
            line!()
        ));
        fs::write(
            &path,
            "version: 2\npanel:\n  orientation: horizontal\nkeyboard:\n  height: 300\n  rows:\n    - [ { label: \"z\", value: \"z\" } ]\n",
        )
        .unwrap();

        let layout = resolve_mobile_layout_from_paths(None, Some(&path)).unwrap();
        fs::remove_file(path).ok();

        assert_eq!(layout.height, 300.0);
        assert_eq!(layout.rows.len(), 1);
        assert_eq!(layout.rows[0][0].label, "z");
    }

    #[test]
    fn all_empty_ascii_rows_keeps_inherited_english_rows() {
        let layout = resolve_mobile_layout_from_yaml(
            "id: custom.empty_ascii\nasciiRows:\n  - []\n  - []\n",
        );
        assert!(
            layout.ascii_rows.iter().any(|row| !row.is_empty()),
            "all-empty asciiRows should fall back to default English rows"
        );
        assert_eq!(
            serde_json::to_value(&layout.ascii_rows).unwrap(),
            serde_json::to_value(&resolve_mobile_layout_from_yaml("").ascii_rows).unwrap()
        );
    }

    #[test]
    fn preview_json_includes_hint_aligns_when_set_and_omits_when_unset() {
        let default_preview: serde_json::Value = serde_json::from_str(
            &mobile_layout_preview_json(&resolve_mobile_layout_from_yaml("")).unwrap(),
        )
        .unwrap();
        assert!(default_preview.get("hintAlign").is_none());
        assert!(default_preview.get("bottomHintAlign").is_none());

        let custom = resolve_mobile_layout_from_yaml(
            "hintAlign: center\nbottomHintAlign: left\n",
        );
        let custom_preview: serde_json::Value =
            serde_json::from_str(&mobile_layout_preview_json(&custom).unwrap()).unwrap();
        assert_eq!(custom_preview["hintAlign"], "center");
        assert_eq!(custom_preview["bottomHintAlign"], "left");
    }

    #[test]
    fn toolbar_buttons_round_trip_and_sanitize() {
        let default_json: serde_json::Value =
            serde_json::from_str(&mobile_layout_json(&resolve_mobile_layout_from_yaml("")).unwrap())
                .unwrap();
        assert!(default_json.get("toolbarButtons").is_none());

        let layout = resolve_mobile_layout_from_yaml(
            r#"
toolbarButtons:
  - id: ai
  - id: undo
    label: 撤销
    action: { type: edit, value: undo }
  - id: undo
    label: 重复项应去重
    action: { type: edit, value: undo }
  - id: invalid_without_action
    label: 无效项
  - id: paste
    label: 粘贴
    action: { type: edit, value: paste }
    longPress: { type: panel, value: clipboard }
    enabled: false
"#,
        );
        assert_eq!(layout.toolbar_buttons.len(), 3);
        assert_eq!(layout.toolbar_buttons[0].id, "ai");
        assert!(layout.toolbar_buttons[0].enabled);
        assert_eq!(layout.toolbar_buttons[1].id, "undo");
        assert_eq!(layout.toolbar_buttons[1].label, "撤销");
        assert_eq!(
            layout.toolbar_buttons[1]
                .action
                .as_ref()
                .map(|c| (c.command_type.as_str(), c.value.as_deref())),
            Some(("edit", Some("undo")))
        );
        assert_eq!(layout.toolbar_buttons[2].id, "paste");
        assert!(!layout.toolbar_buttons[2].enabled);
        assert_eq!(
            layout.toolbar_buttons[2]
                .long_press
                .as_ref()
                .map(|c| (c.command_type.as_str(), c.value.as_deref())),
            Some(("panel", Some("clipboard")))
        );
    }

    #[test]
    fn empty_rows_number_rows_and_symbol_rows_keep_inherited_rows() {
        let defaults: serde_json::Value = serde_json::from_str(
            &mobile_layout_json(&resolve_mobile_layout_from_yaml(DEFAULT_MOBILE_LAYOUT_YAML))
                .unwrap(),
        )
        .unwrap();
        let default_rows = &defaults["rows"];
        let default_numbers = &defaults["numberRows"];
        let default_symbols = &defaults["symbolRows"];

        for source in [
            "rows: []\n",
            "rows:\n  - []\n  - []\n",
            "numberRows: []\nsymbolRows: []\n",
            "numberRows:\n  - []\nsymbolRows:\n  - []\n",
        ] {
            for json in resolve_both_paths(source) {
                assert_eq!(&json["rows"], default_rows, "rows replaced by {source:?}");
                assert_eq!(
                    &json["numberRows"], default_numbers,
                    "numberRows replaced by {source:?}"
                );
                assert_eq!(
                    &json["symbolRows"], default_symbols,
                    "symbolRows replaced by {source:?}"
                );
            }
        }
    }

    #[test]
    fn sanitize_clamps_key_weight_and_row_span() {
        let source = r#"
rows:
  - - { label: zero_w, weight: 0.0, rowSpan: 0 }
    - { label: neg_w, weight: -5.0, rowSpan: 20 }
    - { label: big_w, weight: 12.0, rowSpan: 3 }
    - { label: nan_w, weight: .nan }
    - { label: ok_w, weight: 1.5 }
layers:
  extra:
    - - { label: layer_k, weight: -1.0, rowSpan: 0 }
"#;
        for json in resolve_both_paths(source) {
            assert_eq!(json["rows"][0][0]["weight"], 0.25);
            assert_eq!(json["rows"][0][0]["rowSpan"], 1);
            assert_eq!(json["rows"][0][1]["weight"], 0.25);
            assert_eq!(json["rows"][0][1]["rowSpan"], 8);
            assert_eq!(json["rows"][0][2]["weight"], 8.0);
            assert_eq!(json["rows"][0][2]["rowSpan"], 3);
            assert_eq!(json["rows"][0][3]["weight"], 1.0);
            assert_eq!(json["rows"][0][4]["weight"], 1.5);
            assert_eq!(json["layers"]["extra"][0][0]["weight"], 0.25);
            assert_eq!(json["layers"]["extra"][0][0]["rowSpan"], 1);
        }
    }

    #[test]
    fn fast_default_extractors_and_preview_match_full_resolution() {
        let full_default = resolve_mobile_layout_from_yaml(DEFAULT_MOBILE_LAYOUT_YAML);
        assert!(
            !full_default.has_mnemonics,
            "default-keyboard.yaml must have no mnemonics for preview shortcut to hold"
        );
        let fast_rows = default_rows_and_scalars().rows.unwrap_or_default();
        assert_eq!(
            serde_json::to_value(&fast_rows).unwrap(),
            serde_json::to_value(&full_default.rows).unwrap()
        );
        let fast_layers = default_layer_names();
        let full_layers: BTreeSet<String> = full_default.layers.keys().cloned().collect();
        assert_eq!(fast_layers, full_layers);

        let mut cache = None;
        for sample in [
            "version: 2\nmeta:\n  id: my.inherit_only\n  name: Inherit\ninheritsDefaultLayers: true\n",
            "version: 2\nmeta:\n  id: my.mnem\n  name: Mnem\n  description: Desc\n  recommendedSchemas: [s1]\nhintAlign: right\nbottomHintAlign: center\nrows: [[{label: a, value: a, gapLeft: 0.5, weight: 99}]]\nlayers:\n  custom: [[{label: b, mnemonic: {top: B}}]]\n",
        ] {
            let full = resolve_mobile_layout_from_yaml(sample);
            let partial = parse_mobile_layout_yaml(sample).unwrap();
            let preview = resolve_mobile_layout_preview_from_partial(partial, false, &mut cache);
            assert_eq!(preview.has_mnemonics, full.has_mnemonics);
            assert_eq!(preview.name, full.name);
            assert_eq!(preview.description, full.description);
            assert_eq!(preview.recommended_schemas, full.recommended_schemas);
            assert_eq!(
                preview.to_preview_json().unwrap(),
                mobile_layout_preview_json(&full).unwrap()
            );
            assert_eq!(extract_layout_id_and_variant(sample), (full.id, full.variant_id));
        }
    }

    #[test]
    fn shared_key_actions_fixture_matches_rust_rules() {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Fixture {
            tap_cases: Vec<TapCase>,
            stack_cases: Vec<StackCase>,
            alternate_cases: Vec<AlternateCase>,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct TapCase {
            name: String,
            key: MobileKey,
            language: String,
            layer: String,
            expected: MobileCommand,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct StackCase {
            name: String,
            item: MobileKeyStackItem,
            language: String,
            layer: String,
            expected: MobileCommand,
        }
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct AlternateCase {
            name: String,
            key: MobileKey,
            language: String,
            layer: String,
            expected_first: Option<MobileCommand>,
            expected_count: usize,
        }

        let fixture: Fixture =
            serde_json::from_str(include_str!("../fixtures/key_actions.json")).unwrap();
        assert!(!fixture.tap_cases.is_empty());
        assert!(!fixture.stack_cases.is_empty());
        assert!(!fixture.alternate_cases.is_empty());

        for case in &fixture.tap_cases {
            let ascii_mode = case.language == "en";
            let is_symbol = case.layer == "symbols" || case.layer.starts_with("symbols_");
            let actual = resolve_tap_command(&case.key, ascii_mode, is_symbol);
            assert_eq!(actual, case.expected, "tapCase {}", case.name);
            if !is_symbol {
                assert_eq!(
                    effective_tap_command_type(&case.key, ascii_mode),
                    case.expected.command_type.as_str(),
                    "effective_tap_command_type for {}",
                    case.name
                );
            }
        }
        for case in &fixture.stack_cases {
            let ascii_mode = case.language == "en";
            let is_symbol = case.layer == "symbols" || case.layer.starts_with("symbols_");
            let actual = resolve_stack_item_command(&case.item, ascii_mode, is_symbol);
            assert_eq!(actual, case.expected, "stackCase {}", case.name);
        }
        for case in &fixture.alternate_cases {
            let ascii_mode = case.language == "en";
            let is_symbol = case.layer == "symbols" || case.layer.starts_with("symbols_");
            let actual = resolve_explicit_alternates(&case.key, ascii_mode, is_symbol);
            assert_eq!(
                actual.len(),
                case.expected_count,
                "alternateCase count {}",
                case.name
            );
            assert_eq!(
                actual.first().map(|(_, cmd)| cmd),
                case.expected_first.as_ref(),
                "alternateCase first {}",
                case.name
            );
        }
    }

    #[test]
    fn all_built_in_keyboards_and_variants_match_old_tap_rule() {
        // Legacy rule kept strictly inside this equivalence test to prove zero
        // regression across every built-in keyboard, variant, layer, and language.
        fn old_resolve_tap(
            key: &MobileKey,
            ascii_mode: bool,
            is_symbol_layer: bool,
        ) -> MobileCommand {
            let key_value = key.value.as_deref().unwrap_or(&key.label);
            let is_text = key
                .action
                .as_deref()
                .is_none_or(|a| is_text_command_type(&a.command_type));
            if is_symbol_layer && is_text {
                let v = if ascii_mode {
                    key.ascii_value.as_deref().unwrap_or(key_value)
                } else {
                    key_value
                };
                return MobileCommand {
                    command_type: "directInput".into(),
                    value: Some(v.to_string()),
                    fallback_value: None,
                };
            }
            if ascii_mode {
                if let Some(action) = key.ascii_action.as_deref() {
                    return action.clone();
                }
                if let Some(v) = key.ascii_value.as_deref() {
                    return MobileCommand {
                        command_type: "input".into(),
                        value: Some(v.to_string()),
                        fallback_value: None,
                    };
                }
            } else {
                if let Some(rv) = key.rime_value.as_deref() {
                    return MobileCommand {
                        command_type: "rimeInput".into(),
                        value: Some(rv.to_string()),
                        fallback_value: Some(key_value.to_string()),
                    };
                }
                if let Some(av) = key.ascii_value.as_deref().filter(|s| *s != key_value) {
                    return MobileCommand {
                        command_type: "rimeInput".into(),
                        value: Some(av.to_string()),
                        fallback_value: Some(key_value.to_string()),
                    };
                }
            }
            key.action.as_deref().cloned().unwrap_or(MobileCommand {
                command_type: "input".into(),
                value: Some(key_value.to_string()),
                fallback_value: None,
            })
        }

        fn old_resolve_stack(
            item: &MobileKeyStackItem,
            ascii_mode: bool,
            is_symbol_layer: bool,
        ) -> MobileCommand {
            let item_value = item.value.as_deref().unwrap_or(&item.label);
            let is_text = item
                .action
                .as_ref()
                .is_none_or(|a| is_text_command_type(&a.command_type));
            if is_symbol_layer && is_text {
                let v = if ascii_mode {
                    item.ascii_value.as_deref().unwrap_or(item_value)
                } else {
                    item_value
                };
                return MobileCommand {
                    command_type: "directInput".into(),
                    value: Some(v.to_string()),
                    fallback_value: None,
                };
            }
            if ascii_mode {
                if let Some(action) = item.ascii_action.as_ref() {
                    return action.clone();
                }
                if let Some(v) = item.ascii_value.as_deref() {
                    return MobileCommand {
                        command_type: "input".into(),
                        value: Some(v.to_string()),
                        fallback_value: None,
                    };
                }
            } else {
                if let Some(rv) = item.rime_value.as_deref() {
                    return MobileCommand {
                        command_type: "rimeInput".into(),
                        value: Some(rv.to_string()),
                        fallback_value: Some(item_value.to_string()),
                    };
                }
                if let Some(av) = item.ascii_value.as_deref().filter(|s| *s != item_value) {
                    return MobileCommand {
                        command_type: "rimeInput".into(),
                        value: Some(av.to_string()),
                        fallback_value: Some(item_value.to_string()),
                    };
                }
            }
            item.action.clone().unwrap_or(MobileCommand {
                command_type: "input".into(),
                value: Some(item_value.to_string()),
                fallback_value: None,
            })
        }

        let dir = std::env::temp_dir().join(format!(
            "keytao-all-builtins-equiv-{}",
            std::process::id()
        ));
        let _ = fs::create_dir_all(&dir);
        let kb_path = dir.join("keyboard.yaml");
        let list = crate::keyboard_store::list_keyboards(&kb_path).unwrap();
        let mut checked_keys = 0usize;
        let mut checked_stack_items = 0usize;

        for summary in &list {
            let refs: Vec<String> = if summary.variants.is_empty() {
                vec![summary.id.clone()]
            } else {
                summary.variants.iter().map(|v| v.id.clone()).collect()
            };
            for kb_ref in refs {
                let doc = crate::keyboard_store::get_keyboard_document(&kb_path, &kb_ref).unwrap();
                let layout: MobileLayout = serde_json::from_str(&doc.layout_json).unwrap();
                let mut layers: Vec<(String, &Vec<Vec<MobileKey>>, bool)> = vec![
                    ("rows".into(), &layout.rows, false),
                    ("asciiRows".into(), &layout.ascii_rows, false),
                    ("numberRows".into(), &layout.number_rows, false),
                    ("symbolRows".into(), &layout.symbol_rows, true),
                ];
                for (name, rows) in &layout.layers {
                    let is_sym = name == "symbols" || name.starts_with("symbols_");
                    layers.push((name.clone(), rows, is_sym));
                }
                for (layer_name, rows, is_sym) in layers {
                    for (r_idx, row) in rows.iter().enumerate() {
                        for (c_idx, key) in row.iter().enumerate() {
                            for ascii_mode in [false, true] {
                                let new_cmd = resolve_tap_command(key, ascii_mode, is_sym);
                                let old_cmd = old_resolve_tap(key, ascii_mode, is_sym);
                                assert_eq!(
                                    new_cmd, old_cmd,
                                    "{kb_ref} {layer_name}[{r_idx}][{c_idx}] ({:?}) ascii={ascii_mode}",
                                    key.label
                                );
                                checked_keys += 1;
                                for (s_idx, item) in key.stack.iter().enumerate() {
                                    let new_s = resolve_stack_item_command(item, ascii_mode, is_sym);
                                    let old_s = old_resolve_stack(item, ascii_mode, is_sym);
                                    assert_eq!(
                                        new_s, old_s,
                                        "{kb_ref} {layer_name}[{r_idx}][{c_idx}].stack[{s_idx}] ({:?}) ascii={ascii_mode}",
                                        item.label
                                    );
                                    checked_stack_items += 1;
                                }
                            }
                        }
                    }
                }
            }
        }
        let _ = fs::remove_dir_all(&dir);
        assert!(checked_keys > 2000, "expected thousands of keys, got {checked_keys}");
        assert!(checked_stack_items > 100, "expected stack items, got {checked_stack_items}");
    }

    #[test]
    fn legacy_backspace_long_press_equal_to_swipe_up_is_stripped_unless_marked() {
        let legacy_yaml = r#"
version: 2
meta: { id: my.old_copy, name: Old Copy }
rows:
  - - { label: "⌫", action: { type: backspace }, swipeUp: { type: edit, value: clearAll }, longPress: { type: edit, value: clearAll } }
    - { label: "⌫", action: { type: backspace }, swipeUp: { type: edit, value: clearAll }, longPress: { type: edit, value: paste } }
"#;
        let legacy = resolve_mobile_layout_from_yaml(legacy_yaml);
        assert_eq!(
            legacy.rows[0][0].long_press, None,
            "legacy copy with longPress == swipeUp must strip unused longPress"
        );
        assert_eq!(
            legacy.rows[0][0].swipe_up.as_deref().and_then(|c| c.value.as_deref()),
            Some("clearAll"),
            "swipeUp must stay intact"
        );
        assert_eq!(
            legacy.rows[0][1].long_press.as_deref().and_then(|c| c.value.as_deref()),
            Some("paste"),
            "different longPress on legacy copy stays"
        );

        let marked_yaml = format!("keyRules: {KEY_RULES_VERSION}\n{legacy_yaml}");
        let marked = resolve_mobile_layout_from_yaml(&marked_yaml);
        assert_eq!(
            marked.rows[0][0].long_press.as_deref().and_then(|c| c.value.as_deref()),
            Some("clearAll"),
            "newly saved document with keyRules marker keeps intentional longPress == swipeUp"
        );
    }

    #[test]
    fn repair_m4_m5_m6_m9_regression_tests() {
        // M4: Backspace hint only -> no alternates; space-only hint -> none;
        // single scalar after stripping U+FE0E/U+FE0F -> input(hint).
        let bs_hint: MobileKey = serde_json::from_value(serde_json::json!({
            "label": "⌫",
            "hint": "行",
            "action": { "type": "backspace" },
            "swipeUp": { "type": "edit", "value": "clearAll" }
        }))
        .unwrap();
        assert!(
            resolve_explicit_alternates(&bs_hint, false, false).is_empty(),
            "M4: Backspace must never get long-press from hint"
        );
        let space_hint: MobileKey = serde_json::from_value(serde_json::json!({
            "label": "a",
            "value": "a",
            "hint": "   "
        }))
        .unwrap();
        assert!(
            resolve_explicit_alternates(&space_hint, false, false).is_empty(),
            "M4: space-only hint counts as none"
        );
        let vs16_hint: MobileKey = serde_json::from_value(serde_json::json!({
            "label": "a",
            "value": "a",
            "hint": "❤️"
        }))
        .unwrap();
        let vs16_alts = resolve_explicit_alternates(&vs16_hint, false, false);
        assert_eq!(vs16_alts.len(), 1);
        assert_eq!(
            vs16_alts[0].1.value.as_deref(),
            Some("❤️"),
            "M4: single scalar + U+FE0F counts as one character"
        );

        // M5: English on symbol layer: asciiAction -> non-empty asciiValue -> Chinese fields.
        let sym_key: MobileKey = serde_json::from_value(serde_json::json!({
            "label": "，",
            "value": "，",
            "asciiValue": ",",
            "action": { "type": "directInput", "value": "！" }
        }))
        .unwrap();
        assert_eq!(
            resolve_tap_command(&sym_key, true, true),
            MobileCommand {
                command_type: "directInput".into(),
                value: Some(",".into()),
                fallback_value: None,
            },
            "M5: English symbol key must prefer asciiValue over Chinese action"
        );
        let sym_stack: MobileKeyStackItem = serde_json::from_value(serde_json::json!({
            "label": "，",
            "value": "，",
            "asciiValue": ",",
            "action": { "type": "directInput", "value": "！" }
        }))
        .unwrap();
        assert_eq!(
            resolve_stack_item_command(&sym_stack, true, true),
            MobileCommand {
                command_type: "directInput".into(),
                value: Some(",".into()),
                fallback_value: None,
            },
            "M5: English symbol stack item must prefer asciiValue over Chinese action"
        );

        // M6: English Shift/Backspace keep their own icon & label when Chinese icon is set.
        let m6_yaml = r#"
version: 2
meta: { id: my.m6, name: M6 }
rows:
  - - { label: "⇧", action: { type: shift }, icon: filled }
    - { label: "删", action: { type: backspace }, icon: label }
asciiRows:
  - - { label: "⇧", action: { type: shift } }
    - { label: "Del", action: { type: backspace }, icon: outline }
"#;
        let m6 = resolve_mobile_layout_from_yaml(m6_yaml);
        assert_eq!(
            m6.ascii_rows[0][0].icon,
            Some(MobileKeyIcon::Filled),
            "M6: English shift without own icon inherits Chinese icon on resolve"
        );
        assert_eq!(
            m6.ascii_rows[0][1].icon,
            Some(MobileKeyIcon::Outline),
            "M6: English backspace with own icon must not be overwritten"
        );
        assert_eq!(
            m6.ascii_rows[0][1].label, "Del",
            "M6: English backspace label must not be overwritten"
        );

        // M9: Non-clearAll Backspace longPress == swipeUp without keyRules must NOT be stripped.
        let paste_yaml = r#"
version: 2
meta: { id: my.m9_paste, name: M9 Paste }
rows:
  - - { label: "⌫", action: { type: backspace }, swipeUp: { type: edit, value: paste }, longPress: { type: edit, value: paste } }
"#;
        let paste_layout = resolve_mobile_layout_from_yaml(paste_yaml);
        assert_eq!(
            paste_layout.rows[0][0]
                .long_press
                .as_deref()
                .and_then(|c| c.value.as_deref()),
            Some("paste"),
            "M9: non-clearAll Backspace longPress must never be stripped"
        );

        // M9: default file with keyRules: v2 must NOT disable stripping on unmarked user file.
        let dir = std::env::temp_dir().join(format!("keytao-m9-paths-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let def_path = dir.join("default.yaml");
        let usr_path = dir.join("user.yaml");
        fs::write(
            &def_path,
            "version: 2\nkeyRules: v2\nrows:\n  - - { label: \"a\", value: \"a\" }\n",
        )
        .unwrap();
        fs::write(
            &usr_path,
            "version: 2\nrows:\n  - - { label: \"⌫\", action: { type: backspace }, swipeUp: { type: edit, value: clearAll }, longPress: { type: edit, value: clearAll } }\n",
        )
        .unwrap();
        let merged = resolve_mobile_layout_from_paths(Some(&def_path), Some(&usr_path)).unwrap();
        let _ = fs::remove_dir_all(&dir);
        assert_eq!(
            merged.rows[0][0].long_press, None,
            "M9: unmarked user file must still strip legacy clearAll even if default has keyRules: v2"
        );
    }
}
