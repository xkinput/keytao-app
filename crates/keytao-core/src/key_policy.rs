use super::*;

// Rime modifier bits, mirroring librime's `RimeModifier` in key_table.h.
pub const RIME_MOD_SHIFT: u32 = 1 << 0;
/// CapsLock. The ASCII composer needs this bit as well as the folded keysym.
pub const RIME_MOD_LOCK: u32 = 1 << 1;
pub const RIME_MOD_CONTROL: u32 = 1 << 2;
pub const RIME_MOD_ALT: u32 = 1 << 3;
pub const RIME_MOD_SUPER: u32 = 1 << 26;
pub const RIME_MOD_HYPER: u32 = 1 << 27;
pub const RIME_MOD_META: u32 = 1 << 28;
/// Host-supplied repeat marker: stripped by `rime_modifier_mask`, honored by
/// core AI shortcut matching so held keys never launch twice.
pub const RIME_REPEAT_MASK: u32 = 1 << 29;
pub const RIME_RELEASE_MASK: u32 = 1 << 30;

/// Candidate label fallback when a schema publishes no `menu/select_keys`.
///
/// Labels only: intercepting these characters as selection keys would steal
/// digits from schemas that spell codes with them.
pub const DEFAULT_SELECT_KEYS: &str = "1234567890";

pub const XK_SPACE: u32 = 0x0020;
pub const XK_BACK_SPACE: u32 = 0xff08;
pub const XK_TAB: u32 = 0xff09;
pub const XK_RETURN: u32 = 0xff0d;
pub const XK_ESCAPE: u32 = 0xff1b;
pub const XK_HOME: u32 = 0xff50;
pub const XK_LEFT: u32 = 0xff51;
pub const XK_UP: u32 = 0xff52;
pub const XK_RIGHT: u32 = 0xff53;
pub const XK_DOWN: u32 = 0xff54;
pub const XK_PAGE_UP: u32 = 0xff55;
pub const XK_PAGE_DOWN: u32 = 0xff56;
pub const XK_END: u32 = 0xff57;
pub const XK_BEGIN: u32 = 0xff58;
pub const XK_DELETE: u32 = 0xffff;
pub const XK_KP_ENTER: u32 = 0xff8d;
pub const XK_KP_DECIMAL: u32 = 0xffae;
pub const XK_F4: u32 = 0xffc1;
/// Neutral keysym sent through the backend to disarm an armed solo-Shift tap
/// in `ascii_composer` when a Shift-bearing shortcut is swallowed.
pub const XK_VOID_SYMBOL: u32 = 0x00ff_ffff;

/// X11 encodes a keysym for an arbitrary Unicode scalar as
/// `0x01000000 | codepoint`.
pub const XK_UNICODE_BASE: u32 = 0x0100_0000;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CandidatePanelLayout {
    Hidden,
    Horizontal,
    Vertical,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CandidateArrowAction {
    PreviousCandidate,
    NextCandidate,
    PreviousPage,
    NextPage,
}

impl CandidateArrowAction {
    // Private keycodes outside X11's Unicode range also travel through
    // the Windows engine pipe without changing its key-event protocol.
    fn keycode(self) -> u32 {
        0x0200_0000 + self as u32
    }

    pub(super) fn from_keycode(keycode: u32) -> Option<Self> {
        match keycode {
            0x0200_0000 => Some(Self::PreviousCandidate),
            0x0200_0001 => Some(Self::NextCandidate),
            0x0200_0002 => Some(Self::PreviousPage),
            0x0200_0003 => Some(Self::NextPage),
            _ => None,
        }
    }
}

pub fn candidate_arrow_action(
    sym: u32,
    mods: u32,
    state: &ImeState,
    panel: CandidatePanelLayout,
) -> Option<CandidateArrowAction> {
    use CandidateArrowAction::*;
    use CandidatePanelLayout::*;
    if state.candidates.is_empty()
        || super::rime_modifier_mask(mods) != 0
        || is_configured_schema_shortcut(sym, mods, state)
    {
        return None;
    }
    if state.is_package_switcher() && panel != Hidden {
        return match sym {
            XK_UP | XK_LEFT => Some(PreviousCandidate),
            XK_DOWN | XK_RIGHT => Some(NextCandidate),
            _ => None,
        };
    }
    match (panel, sym) {
        (Vertical, XK_UP) | (Horizontal, XK_LEFT) => Some(PreviousCandidate),
        (Vertical, XK_DOWN) | (Horizontal, XK_RIGHT) => Some(NextCandidate),
        (Vertical, XK_LEFT) | (Horizontal, XK_UP) => Some(PreviousPage),
        (Vertical, XK_RIGHT) | (Horizontal, XK_DOWN) => Some(NextPage),
        _ => None,
    }
}

/// Map visible-panel arrows to core navigation, independently of the
/// schema's selector bindings and preedit caret position.
pub fn candidate_arrow_key(
    sym: u32,
    mods: u32,
    state: &ImeState,
    panel: CandidatePanelLayout,
) -> u32 {
    if state.prediction || state.cloud_start.is_some() {
        return sym;
    }
    candidate_arrow_action(sym, mods, state, panel).map_or(sym, CandidateArrowAction::keycode)
}

/// What a frontend should do with `Return`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EnterAction {
    /// Nothing is being composed: the host application owns the key.
    Bypass,
    /// Hand `XK_Return` to librime; if the schema's editor passes it back,
    /// commit the raw input instead of dropping the composition.
    ForwardToRime,
}

pub fn is_enter_key(sym: u32) -> bool {
    matches!(sym, XK_RETURN | XK_KP_ENTER)
}

pub fn is_space_key(sym: u32) -> bool {
    sym == XK_SPACE
}

pub fn is_nonstarter_key(sym: u32) -> bool {
    matches!(
        sym,
        XK_SPACE | XK_BACK_SPACE | XK_DELETE | XK_TAB | XK_RETURN | XK_ESCAPE | XK_HOME
            ..=XK_BEGIN | XK_KP_ENTER | XK_KP_DECIMAL
    )
}

/// Modifier and lock keysyms that do not by themselves edit document text or
/// move the caret.
pub fn is_modifier_keysym(sym: u32) -> bool {
    matches!(sym, 0xffe1..=0xffee | 0xfe03 | 0xff7e | 0xff7f | 0xff14)
}

/// Keys handed to the application that change or leave the committed text tail
/// (matching macOS `clearsPredictionContextOnBypass`, plus every chord with
/// Control, Alt, or Super/Hyper/Meta). A modifier key alone returns `false`.
pub fn clears_prediction_context_on_application_key(sym: u32, mods: u32) -> bool {
    if is_modifier_keysym(sym) {
        return false;
    }
    if mods & (RIME_MOD_CONTROL | RIME_MOD_ALT) != 0 || is_system_reserved_modifier(mods) {
        return true;
    }
    matches!(
        sym,
        XK_RETURN
            | XK_KP_ENTER
            | XK_BACK_SPACE
            | XK_TAB
            | XK_ESCAPE
            | XK_DELETE
            | XK_HOME..=XK_END
    )
}

/// `Return` is never handled by the frontend on its own: librime decides,
/// because only the schema's editor knows whether `Return` confirms the
/// highlighted candidate or commits the raw code.
pub fn enter_action(state: &ImeState) -> EnterAction {
    if state.preedit.is_empty() && state.candidates.is_empty() {
        EnterAction::Bypass
    } else {
        EnterAction::ForwardToRime
    }
}

/// How a post-commit prediction list (`state.prediction && !state.candidates.is_empty()`)
/// handles a key press.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PredictionListKeyAction {
    /// Commit the 0-based candidate index (`Tab`, `1..=count`, or `Space`/`Enter`
    /// after an arrow key moved the highlight).
    Accept(usize),
    /// Move the highlight forward (`true`) or backward (`false`), wrapping around.
    Move { forward: bool },
    /// Close the list and consume the key (`Esc`).
    Dismiss,
    /// Forget the highlighted habit entry (`Shift`/`Ctrl` + `Delete`/`Backspace`
    /// when `prediction_source` is `Habit` or `Mixed`).
    ForgetHabit,
}

/// Single rule for every post-commit prediction list (`Ai`, `Mixed`, `Habit`),
/// shared by core and every desktop frontend.
///
/// CapsLock (`RIME_MOD_LOCK`) is ignored by `rime_modifier_mask`. Key releases
/// return `None` (releases never own or dismiss a prediction list).
///
/// `selection_explicit` is `true` only after the user moved the highlight with
/// an arrow key. Frontends without that flag pass `true` so `Space` and `Enter`
/// reach core, which passes them back unaccepted when `selection_explicit` is `false`.
pub fn prediction_list_key_action(
    sym: u32,
    mods: u32,
    state: &ImeState,
    selection_explicit: bool,
) -> Option<PredictionListKeyAction> {
    if !state.prediction || state.candidates.is_empty() {
        return None;
    }
    let effective = rime_modifier_mask(mods);
    if effective & RIME_RELEASE_MASK != 0 {
        return None;
    }
    if matches!(effective, RIME_MOD_SHIFT | RIME_MOD_CONTROL)
        && matches!(sym, XK_DELETE | XK_BACK_SPACE)
        && matches!(
            state.prediction_source,
            Some(PredictionSource::Habit | PredictionSource::Mixed)
        )
    {
        return Some(PredictionListKeyAction::ForgetHabit);
    }
    if effective != 0 {
        return None;
    }
    let count = state.candidates.len();
    let highlighted = state.highlighted_candidate_index.min(count - 1);
    match (sym, CandidateArrowAction::from_keycode(sym)) {
        (XK_TAB, _) => Some(PredictionListKeyAction::Accept(highlighted)),
        (0x31..=0x39, _) => {
            let idx = (sym - 0x31) as usize;
            (idx < count).then_some(PredictionListKeyAction::Accept(idx))
        }
        (0xffb1..=0xffb9, _) => {
            let idx = (sym - 0xffb1) as usize;
            (idx < count).then_some(PredictionListKeyAction::Accept(idx))
        }
        (XK_UP | XK_LEFT, _)
        | (
            _,
            Some(CandidateArrowAction::PreviousCandidate | CandidateArrowAction::PreviousPage),
        ) => Some(PredictionListKeyAction::Move { forward: false }),
        (XK_DOWN | XK_RIGHT, _)
        | (_, Some(CandidateArrowAction::NextCandidate | CandidateArrowAction::NextPage)) => {
            Some(PredictionListKeyAction::Move { forward: true })
        }
        (XK_ESCAPE, _) => Some(PredictionListKeyAction::Dismiss),
        (XK_SPACE, _) | (XK_RETURN | XK_KP_ENTER, _) if selection_explicit => {
            Some(PredictionListKeyAction::Accept(highlighted))
        }
        _ => None,
    }
}

/// Modifiers the window system reserves for itself (Command on macOS, the
/// Windows/Super key elsewhere). Everything else — including Control and
/// Alt — is offered to librime first, because Rime's switcher hotkeys and
/// the schemas' `key_binder` bindings live there.
pub fn is_system_reserved_modifier(mods: u32) -> bool {
    mods & (RIME_MOD_SUPER | RIME_MOD_HYPER | RIME_MOD_META) != 0
}

/// Whether a key must be passed straight to the application.
///
/// `ascii_mode` is deliberately not part of this decision: in English mode
/// librime's `ascii_composer` still has to see the keys to run `Shift`
/// switching, punctuation and the schema's bindings, and it reports the
/// key as not accepted when the application should get it.
pub fn should_bypass_empty_composition(sym: u32, mods: u32, state: &ImeState) -> bool {
    should_bypass_empty_composition_with_selection(sym, mods, state, true)
}

/// Like [`should_bypass_empty_composition`], using the caller's exact
/// `selection_explicit` flag for `Space` and `Enter` on a prediction list.
pub fn should_bypass_empty_composition_with_selection(
    sym: u32,
    mods: u32,
    state: &ImeState,
    selection_explicit: bool,
) -> bool {
    if prediction_list_key_action(sym, mods, state, selection_explicit).is_some() {
        return false;
    }
    should_bypass_empty_composition_key(is_nonstarter_key(sym), mods, state)
        && !(mods & (RIME_MOD_CONTROL | RIME_MOD_ALT) == 0
            && !is_system_reserved_modifier(mods)
            && should_forward_chord_release(sym, mods, state))
        && !is_configured_schema_shortcut(sym, mods, state)
        && !is_configured_ai_shortcut(sym, mods, state)
}

pub fn is_configured_schema_shortcut(sym: u32, mods: u32, state: &ImeState) -> bool {
    !is_system_reserved_modifier(mods)
        && state
            .schema_shortcuts
            .iter()
            .any(|shortcut| shortcut.applies(state) && shortcut.matches_key(sym, mods))
}

pub fn is_configured_voice_shortcut(sym: u32, mods: u32, state: &ImeState) -> bool {
    !is_system_reserved_modifier(mods)
        && state
            .voice_shortcut
            .is_some_and(|shortcut| shortcut.matches_ai_key(sym, mods))
}

pub fn is_configured_ai_shortcut(sym: u32, mods: u32, state: &ImeState) -> bool {
    !is_system_reserved_modifier(mods)
        && (state
            .ai_shortcuts
            .iter()
            .any(|shortcut| shortcut.matches_ai_key(sym, mods))
            || is_configured_voice_shortcut(sym, mods, state))
}

pub fn is_configured_modifier_tap(sym: u32, state: &ImeState) -> bool {
    state.modifier_taps.contains(&sym)
}

/// Chord composers must see releases even if modifiers changed after the press.
pub fn should_forward_chord_release(sym: u32, _mods: u32, state: &ImeState) -> bool {
    state.chord_composer && !state.ascii_mode && (0x20..=0x7e).contains(&sym)
}

pub fn should_bypass_empty_composition_key(
    is_nonstarter: bool,
    mods: u32,
    state: &ImeState,
) -> bool {
    if !state.preedit.is_empty() || (!state.candidates.is_empty() && !state.prediction) {
        return false;
    }
    if is_system_reserved_modifier(mods) {
        return true;
    }
    is_nonstarter
}

pub fn highlighted_candidate_index(state: &ImeState) -> Option<usize> {
    if state.candidates.is_empty() {
        None
    } else {
        Some(
            state
                .highlighted_candidate_index
                .min(state.candidates.len().saturating_sub(1)),
        )
    }
}

/// The X11 keysym for a character, or `None` for characters that cannot be
/// typed (control codes).
///
/// Latin-1 maps onto itself, everything else uses the Unicode encoding.
/// Sending a raw code point instead would land in the function key block:
/// `（` (U+FF08) would arrive as `XK_BackSpace`.
pub fn keysym_for_char(ch: char) -> Option<u32> {
    if ch.is_control() {
        return None;
    }
    let codepoint = ch as u32;
    if codepoint <= 0x00ff {
        Some(codepoint)
    } else {
        Some(XK_UNICODE_BASE | codepoint)
    }
}

/// The character a keysym stands for, inverse of [`keysym_for_char`].
pub fn char_for_keysym(sym: u32) -> Option<char> {
    if sym == XK_KP_DECIMAL {
        return Some('.');
    }
    let codepoint = if sym & 0xff00_0000 == XK_UNICODE_BASE {
        sym & 0x00ff_ffff
    } else if sym <= 0x00ff {
        sym
    } else {
        return None;
    };
    char::from_u32(codepoint).filter(|ch| !ch.is_control())
}

/// The keysym for a piece of text a soft keyboard produced, or `None` when
/// the text is not a single typable character and has to be committed
/// directly instead.
pub fn keysym_for_text(text: &str) -> Option<u32> {
    let mut chars = text.chars();
    let first = chars.next()?;
    if chars.next().is_some() {
        return None;
    }
    keysym_for_char(first)
}

/// Fold an active `Shift`/`CapsLock` into the keysym, preserving modifiers.
///
/// Rime expects the keysym to carry the character that was actually typed
/// and the Lock bit lets ascii_composer bypass the speller. With neither
/// modifier, preserve the supplied character:
/// soft keyboards and text-to-keysym callers already encode its case.
pub fn normalize_key_for_modifiers(sym: u32, mods: u32) -> (u32, u32) {
    if mods & (RIME_MOD_LOCK | RIME_MOD_SHIFT) == 0 {
        return (sym, mods);
    }
    let uppercase = (mods & RIME_MOD_LOCK != 0) != (mods & RIME_MOD_SHIFT != 0);
    let Some(ch) = char_for_keysym(sym) else {
        return (sym, mods);
    };
    if !ch.is_ascii_alphabetic() {
        return (sym, mods);
    }
    let folded = if uppercase {
        ch.to_ascii_uppercase()
    } else {
        ch.to_ascii_lowercase()
    };
    (folded as u32, mods)
}

pub fn should_forward_consumed_shortcut(sym: u32, mods: u32) -> bool {
    let ctrl_held = mods & RIME_MOD_CONTROL != 0;
    ctrl_held && matches!(sym, 0x0060 | 0x007e)
}

/// Drop everything librime has no name for (NumLock, mouse buttons, XKB
/// groups) and keep the modifiers Rime's `key_binder` can bind, including
/// Super/Hyper/Meta so that a frontend can express Command/Windows chords.
/// CapsLock is ignored for shortcut/navigation decisions; the runtime restores
/// it when dispatching to librime's ASCII composer.
pub fn rime_modifier_mask(mask: u32) -> u32 {
    mask & (RIME_MOD_SHIFT
        | RIME_MOD_CONTROL
        | RIME_MOD_ALT
        | RIME_MOD_SUPER
        | RIME_MOD_HYPER
        | RIME_MOD_META
        | RIME_RELEASE_MASK)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn state_with_candidates(select_keys: Option<&str>) -> ImeState {
        let mut state = ImeState::empty();
        state.preedit = "ab".to_owned();
        state.candidates = vec![
            Candidate {
                text: "first".to_owned(),
                comment: None,
                ..Candidate::default()
            },
            Candidate {
                text: "second".to_owned(),
                comment: None,
                ..Candidate::default()
            },
        ];
        state.select_keys = select_keys.map(str::to_owned);
        state
    }

    #[test]
    fn chord_releases_require_a_chord_schema_and_preserve_ascii_mode() {
        let mut state = ImeState::empty();
        assert!(!key_policy::should_forward_chord_release(
            b'a' as u32,
            0,
            &state
        ));
        state.chord_composer = true;
        for key in [b'a', b'Z', b'1', b';', b' '] {
            for mods in [0, RIME_MOD_SHIFT, RIME_MOD_LOCK, RIME_RELEASE_MASK] {
                assert!(key_policy::should_forward_chord_release(
                    key as u32, mods, &state
                ));
                assert!(!key_policy::should_bypass_empty_composition(
                    key as u32, mods, &state
                ));
            }
        }
        for mods in [
            RIME_MOD_CONTROL,
            RIME_MOD_ALT,
            RIME_MOD_SUPER,
            RIME_MOD_META,
        ] {
            for key in [b'a', b'Z', b'1', b';', b' '] {
                assert!(key_policy::should_forward_chord_release(
                    key as u32,
                    mods | RIME_RELEASE_MASK,
                    &state
                ));
            }
        }
        for key in [
            key_policy::XK_RETURN,
            key_policy::XK_BACK_SPACE,
            0xffe1,
            0x7f,
        ] {
            assert!(!key_policy::should_forward_chord_release(key, 0, &state));
        }
        state.ascii_mode = true;
        assert!(!key_policy::should_forward_chord_release(
            b'a' as u32,
            0,
            &state
        ));
        assert!(key_policy::should_bypass_empty_composition(
            key_policy::XK_SPACE,
            0,
            &state
        ));
        let mut legacy = serde_json::to_value(state).unwrap();
        legacy.as_object_mut().unwrap().remove("chord_composer");
        let legacy: ImeState = serde_json::from_value(legacy).unwrap();
        assert!(!legacy.chord_composer);
    }

    #[test]
    fn chord_release_forwarding_preserves_shortcut_press_bypass() {
        let mut state = ImeState::empty();
        state.chord_composer = true;
        for mods in [RIME_MOD_SUPER, RIME_MOD_META] {
            assert!(key_policy::should_bypass_empty_composition(
                b'a' as u32,
                mods,
                &state
            ));
        }
        for mods in [RIME_MOD_CONTROL, RIME_MOD_ALT] {
            assert!(key_policy::should_bypass_empty_composition(
                key_policy::XK_SPACE,
                mods,
                &state
            ));
        }
    }

    #[test]
    fn candidate_arrows_follow_the_visible_panel_orientation() {
        use key_policy::{CandidateArrowAction::*, CandidatePanelLayout::*, *};
        let state = state_with_candidates(None);
        for (panel, keys) in [
            (Vertical, [XK_UP, XK_DOWN, XK_LEFT, XK_RIGHT]),
            (Horizontal, [XK_LEFT, XK_RIGHT, XK_UP, XK_DOWN]),
        ] {
            for (key, action) in
                keys.into_iter()
                    .zip([PreviousCandidate, NextCandidate, PreviousPage, NextPage])
            {
                assert_eq!(candidate_arrow_action(key, 0, &state, panel), Some(action));
                assert_eq!(
                    CandidateArrowAction::from_keycode(candidate_arrow_key(key, 0, &state, panel)),
                    Some(action)
                );
            }
        }
    }

    #[test]
    fn package_switcher_arrows_navigate_items_in_both_panel_orientations() {
        use key_policy::{CandidateArrowAction::*, CandidatePanelLayout::*, *};
        let mut state = state_with_candidates(Some("12345"));
        state.preedit.clear();
        state.schema_id = super::switcher_model::SCHEMA_ID.to_owned();
        for panel in [Horizontal, Vertical] {
            for (key, action) in [
                (XK_UP, PreviousCandidate),
                (XK_LEFT, PreviousCandidate),
                (XK_DOWN, NextCandidate),
                (XK_RIGHT, NextCandidate),
            ] {
                assert_eq!(candidate_arrow_action(key, 0, &state, panel), Some(action));
                assert_eq!(
                    CandidateArrowAction::from_keycode(candidate_arrow_key(key, 0, &state, panel)),
                    Some(action)
                );
            }
        }
        for key in [XK_LEFT, XK_RIGHT, XK_UP, XK_DOWN] {
            assert_eq!(candidate_arrow_key(key, 0, &state, Hidden), key);
        }
    }

    #[test]
    fn candidate_arrows_preserve_hidden_empty_and_modified_keys() {
        use key_policy::{CandidatePanelLayout::*, *};
        let state = state_with_candidates(None);
        let mut no_candidates = state.clone();
        no_candidates.candidates.clear();
        for key in [XK_LEFT, XK_RIGHT, XK_UP, XK_DOWN] {
            for panel in [Horizontal, Vertical, Hidden] {
                for empty in [ImeState::empty(), no_candidates.clone()] {
                    assert_eq!(candidate_arrow_key(key, 0, &empty, panel), key);
                }
                for mods in [
                    RIME_MOD_SHIFT,
                    RIME_MOD_CONTROL,
                    RIME_MOD_ALT,
                    RIME_MOD_SUPER,
                    RIME_MOD_META,
                    RIME_RELEASE_MASK,
                ] {
                    assert_eq!(candidate_arrow_key(key, mods, &state, panel), key);
                }
            }
            assert_eq!(candidate_arrow_key(key, 0, &state, Hidden), key);
            assert_ne!(
                candidate_arrow_key(key, RIME_MOD_LOCK, &state, Vertical),
                key
            );
        }
        for key in [b'a' as u32, XK_SPACE, XK_RETURN, XK_PAGE_UP, XK_PAGE_DOWN] {
            assert_eq!(candidate_arrow_key(key, 0, &state, Vertical), key);
        }
    }

    #[test]
    fn rime_modifier_mask_ignores_lock_and_pointer_bits_for_navigation() {
        assert_eq!(rime_modifier_mask(0x10), 0);
        assert_eq!(
            rime_modifier_mask(0x10 | RIME_MOD_SHIFT | RIME_MOD_CONTROL),
            RIME_MOD_SHIFT | RIME_MOD_CONTROL
        );
        assert_eq!(
            rime_modifier_mask(RIME_RELEASE_MASK | 0x10),
            RIME_RELEASE_MASK
        );
        assert_eq!(rime_modifier_mask(RIME_MOD_LOCK), 0);
        assert_eq!(
            rime_modifier_mask(RIME_MOD_LOCK | RIME_MOD_SHIFT),
            RIME_MOD_SHIFT
        );
    }

    #[test]
    fn rime_modifier_mask_keeps_super_and_meta() {
        assert_eq!(
            rime_modifier_mask(RIME_MOD_SUPER | RIME_MOD_META),
            RIME_MOD_SUPER | RIME_MOD_META
        );
    }

    #[test]
    fn key_policy_bypasses_only_empty_composition_nonstarters() {
        let empty = ImeState::empty();
        assert!(key_policy::should_bypass_empty_composition(
            key_policy::XK_BACK_SPACE,
            0,
            &empty
        ));

        let mut composing = ImeState::empty();
        composing.preedit = "abc".to_owned();
        assert!(!key_policy::should_bypass_empty_composition(
            key_policy::XK_SPACE,
            0,
            &composing
        ));
    }

    #[test]
    fn key_policy_offers_control_and_alt_chords_to_rime() {
        let empty = ImeState::empty();
        // Rime's switcher hotkey and every schema binding lives here, so the
        // key must reach librime and only be forwarded when it is not accepted.
        assert!(!key_policy::should_bypass_empty_composition(
            b'`' as u32,
            RIME_MOD_CONTROL,
            &empty
        ));
        assert!(!key_policy::should_bypass_empty_composition(
            b'a' as u32,
            RIME_MOD_ALT,
            &empty
        ));
    }

    #[test]
    fn key_policy_bypasses_system_reserved_chords() {
        let empty = ImeState::empty();
        assert!(key_policy::should_bypass_empty_composition(
            b'a' as u32,
            RIME_MOD_SUPER,
            &empty
        ));
        assert!(key_policy::is_system_reserved_modifier(RIME_MOD_META));
        assert!(!key_policy::is_system_reserved_modifier(RIME_MOD_CONTROL));
    }

    #[test]
    fn key_policy_ignores_ascii_mode() {
        let mut english = ImeState::empty();
        english.ascii_mode = true;
        assert!(!key_policy::should_bypass_empty_composition(
            b'a' as u32,
            0,
            &english
        ));
    }

    #[test]
    fn key_policy_enter_is_decided_by_rime_while_composing() {
        assert_eq!(
            key_policy::enter_action(&ImeState::empty()),
            key_policy::EnterAction::Bypass
        );
        assert_eq!(
            key_policy::enter_action(&state_with_candidates(None)),
            key_policy::EnterAction::ForwardToRime
        );
    }

    #[test]
    fn keysym_for_char_never_lands_in_the_function_key_block() {
        assert_eq!(key_policy::keysym_for_char('a'), Some(0x61));
        assert_eq!(key_policy::keysym_for_char('¥'), Some(0xa5));
        // U+FF08 must not become XK_BackSpace (0xff08).
        assert_eq!(
            key_policy::keysym_for_char('（'),
            Some(key_policy::XK_UNICODE_BASE | 0xff08)
        );
        assert_eq!(key_policy::keysym_for_char('\u{7f}'), None);
        assert_eq!(key_policy::keysym_for_char('\n'), None);
    }

    #[test]
    fn keysym_for_text_accepts_single_characters_only() {
        assert_eq!(key_policy::keysym_for_text("a"), Some(0x61));
        assert_eq!(key_policy::keysym_for_text("ab"), None);
        assert_eq!(key_policy::keysym_for_text(""), None);
        assert_eq!(
            key_policy::keysym_for_text("，"),
            Some(key_policy::XK_UNICODE_BASE | 0xff0c)
        );
    }

    #[test]
    fn char_for_keysym_is_the_inverse_of_keysym_for_char() {
        for ch in ['a', 'Z', '9', '-', '¥', '（', '中'] {
            let sym = key_policy::keysym_for_char(ch).expect("typable");
            assert_eq!(key_policy::char_for_keysym(sym), Some(ch));
        }
        assert_eq!(key_policy::char_for_keysym(key_policy::XK_BACK_SPACE), None);
        assert_eq!(key_policy::char_for_keysym(key_policy::XK_RETURN), None);
    }

    #[test]
    fn text_keys_keep_their_explicit_case_without_case_modifiers() {
        for text in ["A", "Z", "a", "z", "É", "（"] {
            let sym = key_policy::keysym_for_text(text).unwrap();
            for mods in [0, RIME_MOD_CONTROL, RIME_MOD_ALT, RIME_MOD_SUPER] {
                assert_eq!(
                    key_policy::normalize_key_for_modifiers(sym, mods),
                    (sym, mods)
                );
            }
        }
    }

    #[test]
    fn normalize_key_for_modifiers_folds_case_and_preserves_caps_lock() {
        assert_eq!(
            key_policy::normalize_key_for_modifiers(b'a' as u32, RIME_MOD_LOCK),
            (b'A' as u32, RIME_MOD_LOCK)
        );
        assert_eq!(
            key_policy::normalize_key_for_modifiers(b'a' as u32, RIME_MOD_LOCK | RIME_MOD_SHIFT),
            (b'a' as u32, RIME_MOD_LOCK | RIME_MOD_SHIFT)
        );
        assert_eq!(
            key_policy::normalize_key_for_modifiers(b'a' as u32, RIME_MOD_SHIFT),
            (b'A' as u32, RIME_MOD_SHIFT)
        );
        // Non-letters keep both their keysym and Lock bit.
        assert_eq!(
            key_policy::normalize_key_for_modifiers(b'1' as u32, RIME_MOD_LOCK),
            (b'1' as u32, RIME_MOD_LOCK)
        );
        assert_eq!(
            key_policy::normalize_key_for_modifiers(
                key_policy::XK_BACK_SPACE,
                RIME_MOD_LOCK | RIME_MOD_CONTROL
            ),
            (key_policy::XK_BACK_SPACE, RIME_MOD_LOCK | RIME_MOD_CONTROL)
        );
    }

    #[test]
    fn key_policy_forward_consumed_ctrl_grave() {
        assert!(key_policy::should_forward_consumed_shortcut(
            b'`' as u32,
            RIME_MOD_CONTROL
        ));
        assert!(key_policy::should_forward_consumed_shortcut(
            b'~' as u32,
            RIME_MOD_CONTROL
        ));
        assert!(!key_policy::should_forward_consumed_shortcut(
            b'a' as u32,
            RIME_MOD_CONTROL
        ));
    }

    #[test]
    fn key_policy_does_not_bypass_rime_menu_key() {
        assert!(!key_policy::should_bypass_empty_composition(
            key_policy::XK_F4,
            0,
            &ImeState::empty()
        ));
    }

    #[test]
    fn application_key_prediction_clear_set_matches_macos_and_chords() {
        for sym in [
            key_policy::XK_RETURN,
            key_policy::XK_KP_ENTER,
            key_policy::XK_BACK_SPACE,
            key_policy::XK_TAB,
            key_policy::XK_ESCAPE,
            key_policy::XK_DELETE,
            key_policy::XK_HOME,
            key_policy::XK_LEFT,
            key_policy::XK_UP,
            key_policy::XK_RIGHT,
            key_policy::XK_DOWN,
            key_policy::XK_PAGE_UP,
            key_policy::XK_PAGE_DOWN,
            key_policy::XK_END,
        ] {
            assert!(
                key_policy::clears_prediction_context_on_application_key(sym, 0),
                "expected {sym:#x} to clear prediction context"
            );
        }

        // Control, Alt, and Super chords always clear prediction context.
        for mods in [RIME_MOD_CONTROL, RIME_MOD_ALT, RIME_MOD_SUPER] {
            for sym in [b'a' as u32, b'z' as u32, b'v' as u32, b'x' as u32, key_policy::XK_LEFT] {
                assert!(
                    key_policy::clears_prediction_context_on_application_key(sym, mods),
                    "expected {sym:#x} with mods {mods:#x} to clear prediction context"
                );
            }
        }

        // Modifier keys alone never clear prediction context, even if their own
        // modifier bit is already set in `mods`.
        for (sym, mods) in [
            (0xffe1, 0),
            (0xffe1, RIME_MOD_SHIFT),
            (0xffe2, RIME_MOD_SHIFT),
            (0xffe3, 0),
            (0xffe3, RIME_MOD_CONTROL),
            (0xffe4, RIME_MOD_CONTROL),
            (0xffe5, RIME_MOD_LOCK),
            (0xffe9, RIME_MOD_ALT),
            (0xffea, RIME_MOD_ALT),
            (0xffeb, RIME_MOD_SUPER),
            (0xffec, RIME_MOD_SUPER),
            (0xfe03, 0),
        ] {
            assert!(key_policy::is_modifier_keysym(sym));
            assert!(!key_policy::clears_prediction_context_on_application_key(
                sym, mods
            ));
        }

        // Plain characters (with or without Shift) do not clear history.
        for sym in [b'a' as u32, b'1' as u32, b' ' as u32, b'.' as u32] {
            assert!(!key_policy::clears_prediction_context_on_application_key(
                sym, 0
            ));
            assert!(!key_policy::clears_prediction_context_on_application_key(
                sym,
                RIME_MOD_SHIFT
            ));
        }
    }
}
