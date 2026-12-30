#[allow(dead_code)]
#[path = "../src/chord_state_refresh.rs"]
mod chord_state_refresh;

use chord_state_refresh::{
    decide_missing_state_fetch_for_chord, refresh_missing_state_for_chord_with, ChordStateFetch,
    MOD_ALT, MOD_CONTROL,
};

#[test]
fn chord_after_reset_fetches_full_state_once_without_touching_ordinary_or_blocked_keys() {
    // 1. After OnCompositionTerminated / OnPopContext: ime_state is None and
    // session_reset_pending is true. Next Ctrl+Alt chord runs reset() and gets full state.
    let mut state: Option<&'static str> = None;
    let mut reset_pending = true;
    let mut reset_calls = 0;
    let mut state_calls = 0;
    let fetched = refresh_missing_state_for_chord_with(
        &mut state,
        true,
        &mut reset_pending,
        MOD_CONTROL | MOD_ALT,
        || false,
        || {
            reset_calls += 1;
            Some("full_state_with_shortcuts")
        },
        || {
            state_calls += 1;
            Some("fallback")
        },
    );
    assert!(fetched);
    assert_eq!(state, Some("full_state_with_shortcuts"));
    assert!(!reset_pending);
    assert_eq!(reset_calls, 1);
    assert_eq!(state_calls, 0);

    // 2. Subsequent chord with ime_state already present makes ZERO pipe calls.
    let fetched_again = refresh_missing_state_for_chord_with(
        &mut state,
        true,
        &mut reset_pending,
        MOD_CONTROL | MOD_ALT,
        || panic!("must not even check blocked when state is cached"),
        || panic!("must not call reset when state is cached"),
        || panic!("must not call state when state is cached"),
    );
    assert!(!fetched_again);

    // 3. ime_state is None without session_reset_pending (e.g. failed edit session):
    // Ctrl or Alt chord fetches state() once.
    let mut state2: Option<&'static str> = None;
    let mut reset_pending2 = false;
    let mut state_calls2 = 0;
    assert!(refresh_missing_state_for_chord_with(
        &mut state2,
        true,
        &mut reset_pending2,
        MOD_ALT,
        || false,
        || panic!("must not call reset when not pending"),
        || {
            state_calls2 += 1;
            Some("fetched_state")
        },
    ));
    assert_eq!(state2, Some("fetched_state"));
    assert_eq!(state_calls2, 1);

    // 4. Ordinary keys (no Ctrl, no Alt) NEVER issue an extra pipe round trip.
    let mut state3: Option<&'static str> = None;
    let mut reset_pending3 = true;
    assert!(!refresh_missing_state_for_chord_with(
        &mut state3,
        true,
        &mut reset_pending3,
        0,
        || panic!("ordinary key must not probe blocked or pipe"),
        || panic!("ordinary key must not call reset"),
        || panic!("ordinary key must not call state"),
    ));
    assert!(reset_pending3);

    // 5. Blocked/password field NEVER calls reset() or state().
    let mut state4: Option<&'static str> = None;
    let mut reset_pending4 = true;
    assert!(!refresh_missing_state_for_chord_with(
        &mut state4,
        true,
        &mut reset_pending4,
        MOD_CONTROL | MOD_ALT,
        || true,
        || panic!("blocked field must not call reset"),
        || panic!("blocked field must not call state"),
    ));

    // 6. Busy pipe on reset() preserves session_reset_pending and does not call state().
    let mut state5: Option<&'static str> = None;
    let mut reset_pending5 = true;
    assert!(!refresh_missing_state_for_chord_with(
        &mut state5,
        true,
        &mut reset_pending5,
        MOD_CONTROL,
        || false,
        || None,
        || panic!("busy reset must not fall through to second RPC"),
    ));
    assert!(reset_pending5);
    assert_eq!(state5, None);

    // 7. Pure decision table checks.
    assert_eq!(
        decide_missing_state_fetch_for_chord(false, false, true, MOD_CONTROL | MOD_ALT, false),
        ChordStateFetch::None
    );
    assert_eq!(
        decide_missing_state_fetch_for_chord(false, true, true, MOD_CONTROL | MOD_ALT, false),
        ChordStateFetch::ResetThenStateIfNeeded
    );
    assert_eq!(
        decide_missing_state_fetch_for_chord(false, true, false, MOD_CONTROL, false),
        ChordStateFetch::StateOnly
    );
}
