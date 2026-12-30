//! Pure policy for refreshing a cleared `ime_state` before matching a Ctrl/Alt chord.

#![allow(dead_code)]

pub const MOD_CONTROL: u32 = 1 << 2;
pub const MOD_ALT: u32 = 1 << 3;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ChordStateFetch {
    None,
    ResetThenStateIfNeeded,
    StateOnly,
}

pub fn decide_missing_state_fetch_for_chord(
    has_ime_state: bool,
    engine_ready: bool,
    session_reset_pending: bool,
    mods: u32,
    input_blocked: bool,
) -> ChordStateFetch {
    if has_ime_state
        || !engine_ready
        || (mods & (MOD_CONTROL | MOD_ALT)) == 0
        || input_blocked
    {
        return ChordStateFetch::None;
    }
    if session_reset_pending {
        ChordStateFetch::ResetThenStateIfNeeded
    } else {
        ChordStateFetch::StateOnly
    }
}

/// Runs the refresh decision against caller-provided reset and state callbacks.
/// Returns `true` if a state was fetched.
pub fn refresh_missing_state_for_chord_with<S>(
    ime_state: &mut Option<S>,
    engine_ready: bool,
    session_reset_pending: &mut bool,
    mods: u32,
    check_blocked: impl FnOnce() -> bool,
    reset: impl FnOnce() -> Option<S>,
    fetch_state: impl FnOnce() -> Option<S>,
) -> bool {
    if ime_state.is_some() || !engine_ready || (mods & (MOD_CONTROL | MOD_ALT)) == 0 {
        return false;
    }
    let decision = decide_missing_state_fetch_for_chord(
        false,
        engine_ready,
        *session_reset_pending,
        mods,
        check_blocked(),
    );
    match decision {
        ChordStateFetch::None => false,
        ChordStateFetch::ResetThenStateIfNeeded => {
            *session_reset_pending = false;
            match reset() {
                Some(state) => {
                    *ime_state = Some(state);
                    true
                }
                None => {
                    // Busy pipe: keep reset pending and do not issue a second RPC.
                    *session_reset_pending = true;
                    false
                }
            }
        }
        ChordStateFetch::StateOnly => match fetch_state() {
            Some(state) => {
                *ime_state = Some(state);
                true
            }
            None => false,
        },
    }
}
