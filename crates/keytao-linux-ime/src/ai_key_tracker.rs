//! Single physical-key swallowed release & repeat tracker shared across all
//! Linux frontends (IBus, GNOME IBus, Wayland, KDE Wayland, and X11 XIM).

use std::{
    sync::Mutex,
    time::{Duration, Instant},
};

/// Upper bound between consecutive presses of a held AI shortcut key.
///
/// Desktop defaults are ~400-660 ms (X11 `xset` default 660 ms, GNOME 500 ms,
/// KDE 600 ms) and typical accessibility/UI repeat-delay sliders top out around
/// 1000-1200 ms. Choosing 1500 ms stays safely above the longest usual first
/// repeat delay while still recovering promptly after a lost key release when
/// neither focus nor another key intervened.
pub(crate) const AI_KEY_REPEAT_LIMIT: Duration = Duration::from_millis(1500);

/// Physical key identity on Linux frontends (evdev/X11/IBus hardware keycode).
///
/// Matching uses `keycode` whenever non-zero so releasing Shift first (e.g.
/// `~` -> `` ` ``) or switching XKB layout mid-press still matches the same key.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct LinuxPhysicalKey {
    pub keycode: u32,
    pub fallback_sym: u32,
}

impl LinuxPhysicalKey {
    pub fn new(keycode: u32, fallback_sym: u32) -> Self {
        Self {
            keycode,
            fallback_sym,
        }
    }

    fn normalize_fallback(sym: u32) -> u32 {
        let normalized = if sym <= 0x7f && (sym as u8).is_ascii_alphabetic() {
            (sym as u8).to_ascii_lowercase() as u32
        } else {
            sym
        };
        if normalized == 0x7e {
            0x60
        } else {
            normalized
        }
    }

    fn matches(self, other: Self) -> bool {
        if self.keycode != 0 && other.keycode != 0 {
            self.keycode == other.keycode
        } else {
            Self::normalize_fallback(self.fallback_sym)
                == Self::normalize_fallback(other.fallback_sym)
        }
    }
}

#[derive(Clone, Copy, Debug)]
struct SwallowedAiKey {
    key: LinuxPhysicalKey,
    last_press: Instant,
}

#[derive(Default)]
struct SwallowedAiKeysState {
    swallowed: Vec<SwallowedAiKey>,
    /// `(keycode, x11_time)` of the last swallowed X11 key release so classic
    /// X11 synthetic `(KeyRelease(k, t), KeyPress(k, t))` auto-repeat pairs are
    /// recognized from the server's timestamp even on slow custom repeat delays.
    last_x11_release: Option<(u32, u32)>,
}

/// Single tracker shared across all Linux frontends (IBus, GNOME IBus,
/// Wayland, KDE Wayland, and X11 XIM).
#[derive(Default)]
pub(crate) struct SwallowedAiKeys(Mutex<SwallowedAiKeysState>);

impl SwallowedAiKeys {
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn clear(&self) {
        let mut state = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        state.swallowed.clear();
        state.last_x11_release = None;
    }

    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn on_press(&self, key: LinuxPhysicalKey, x11_time: Option<u32>) -> bool {
        self.on_press_at(key, x11_time, Instant::now())
    }

    /// Notify the tracker of a key press.
    ///
    /// Returns `true` when this press is a repeat of an already swallowed AI
    /// shortcut key — either via X11's classic same-timestamp `(Release, Press)`
    /// pair or because the same physical key was pressed again without an
    /// intervening release within [`AI_KEY_REPEAT_LIMIT`]. Every repeat advances
    /// `last_press` so long holds remain suppressed indefinitely. Any other key
    /// press or expired entry clears stale records immediately.
    pub fn on_press_at(&self, key: LinuxPhysicalKey, x11_time: Option<u32>, now: Instant) -> bool {
        let mut state = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(ts) = x11_time {
            if key.keycode != 0 && state.last_x11_release == Some((key.keycode, ts)) {
                state.last_x11_release = None;
                if let Some(entry) = state.swallowed.iter_mut().find(|e| e.key.matches(key)) {
                    entry.last_press = now;
                } else {
                    state.swallowed.push(SwallowedAiKey {
                        key,
                        last_press: now,
                    });
                }
                return true;
            }
        }
        state.last_x11_release = None;
        if let Some(entry) = state.swallowed.iter_mut().find(|e| e.key.matches(key)) {
            if now.saturating_duration_since(entry.last_press) <= AI_KEY_REPEAT_LIMIT {
                entry.last_press = now;
                return true;
            }
        }
        state.swallowed.clear();
        false
    }

    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn record_swallowed(&self, key: LinuxPhysicalKey) {
        self.record_swallowed_at(key, Instant::now());
    }

    pub fn record_swallowed_at(&self, key: LinuxPhysicalKey, now: Instant) {
        let mut state = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(entry) = state.swallowed.iter_mut().find(|e| e.key.matches(key)) {
            entry.last_press = now;
        } else {
            state.swallowed.push(SwallowedAiKey {
                key,
                last_press: now,
            });
        }
    }

    pub fn take_release(&self, key: LinuxPhysicalKey, x11_time: Option<u32>) -> bool {
        let mut state = self
            .0
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(index) = state
            .swallowed
            .iter()
            .position(|existing| existing.key.matches(key))
        {
            state.swallowed.swap_remove(index);
            state.last_x11_release =
                x11_time.and_then(|ts| (key.keycode != 0).then_some((key.keycode, ts)));
            true
        } else {
            state.last_x11_release = None;
            false
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Model of the shared frontend key path:
    /// - `on_press_at` returns `true` -> repeat is immediately consumed (no launch, no Rime/app).
    /// - Otherwise a matching AI shortcut launches once and calls `record_swallowed_at`.
    struct FrontendModel {
        tracker: SwallowedAiKeys,
        launches: usize,
        reached_rime_or_app: usize,
    }

    impl FrontendModel {
        fn new() -> Self {
            Self {
                tracker: SwallowedAiKeys::default(),
                launches: 0,
                reached_rime_or_app: 0,
            }
        }

        fn press(
            &mut self,
            key: LinuxPhysicalKey,
            is_ai_shortcut: bool,
            x11_time: Option<u32>,
            now: Instant,
        ) -> bool {
            if self.tracker.on_press_at(key, x11_time, now) {
                return true; // consumed repeat; never reaches Rime or app
            }
            if is_ai_shortcut {
                self.tracker.record_swallowed_at(key, now);
                self.launches += 1;
                true
            } else {
                self.reached_rime_or_app += 1;
                false
            }
        }

        fn release(&mut self, key: LinuxPhysicalKey, x11_time: Option<u32>) -> bool {
            self.tracker.take_release(key, x11_time)
        }

        fn focus_change(&mut self) {
            self.tracker.clear();
        }
    }

    #[test]
    fn held_shortcut_five_ticks_starts_once_on_ibus_wayland_and_x11_detectable_repeat() {
        let key_a = LinuxPhysicalKey::new(38, b'a' as u32);
        let t0 = Instant::now();
        let tick_offsets_ms = [0u64, 600, 630, 660, 690];

        // 1. IBus (both engines) and Wayland: no X11 timestamp, no release between repeats.
        let mut ibus = FrontendModel::new();
        for offset in tick_offsets_ms {
            assert!(ibus.press(key_a, true, None, t0 + Duration::from_millis(offset)));
        }
        assert_eq!(ibus.launches, 1, "5 held IBus/Wayland ticks must start once");
        assert_eq!(ibus.reached_rime_or_app, 0);
        assert!(ibus.release(key_a, None));
        assert!(!ibus.release(key_a, None));
        // Fresh press right after release starts again.
        assert!(ibus.press(key_a, true, None, t0 + Duration::from_millis(720)));
        assert_eq!(ibus.launches, 2);

        // 2. X11 with XkbSetDetectableAutoRepeat: consecutive KeyPress with advancing timestamps.
        let mut x11_dar = FrontendModel::new();
        for offset in tick_offsets_ms {
            let x11_ts = 10_000 + offset as u32;
            assert!(x11_dar.press(
                key_a,
                true,
                Some(x11_ts),
                t0 + Duration::from_millis(offset),
            ));
        }
        assert_eq!(
            x11_dar.launches, 1,
            "5 held X11 detectable-auto-repeat ticks must start once"
        );
        assert_eq!(x11_dar.reached_rime_or_app, 0);
        assert!(x11_dar.release(key_a, Some(10_720)));
        assert!(x11_dar.press(key_a, true, Some(10_760), t0 + Duration::from_millis(760)));
        assert_eq!(x11_dar.launches, 2);

        // 3. Classic X11 synthetic (KeyRelease(t), KeyPress(t)) repeat pairs.
        let mut x11_classic = FrontendModel::new();
        assert!(x11_classic.press(key_a, true, Some(20_000), t0));
        for offset in &tick_offsets_ms[1..] {
            let x11_ts = 20_000 + *offset as u32;
            assert!(x11_classic.release(key_a, Some(x11_ts)));
            assert!(x11_classic.press(
                key_a,
                true,
                Some(x11_ts),
                t0 + Duration::from_millis(*offset),
            ));
        }
        assert_eq!(
            x11_classic.launches, 1,
            "5 held classic X11 ticks must start once"
        );
        assert_eq!(x11_classic.reached_rime_or_app, 0);
        assert!(x11_classic.release(key_a, Some(20_720)));
        assert!(x11_classic.press(key_a, true, Some(20_760), t0 + Duration::from_millis(760)));
        assert_eq!(x11_classic.launches, 2);
    }

    #[test]
    fn long_hold_advances_timestamp_and_early_modifier_release_still_consumes_repeat() {
        let key_a = LinuxPhysicalKey::new(38, b'a' as u32);
        let t0 = Instant::now();
        let mut model = FrontendModel::new();

        // Initial press at t=0, then repeats every 200ms for 4 seconds (> AI_KEY_REPEAT_LIMIT).
        assert!(model.press(key_a, true, None, t0));
        for i in 1..=20u64 {
            // Simulate user releasing Ctrl/Alt mid-hold on the last 3 ticks:
            // is_ai_shortcut becomes false, yet the repeat must still stay consumed.
            let still_chord = i <= 17;
            assert!(
                model.press(key_a, still_chord, None, t0 + Duration::from_millis(i * 200)),
                "repeat tick {i} must stay consumed"
            );
        }
        assert_eq!(model.launches, 1);
        assert_eq!(
            model.reached_rime_or_app, 0,
            "repeat must never reach Rime or the application as a character"
        );
        assert!(model.release(key_a, None));
    }

    #[test]
    fn lost_release_recovers_after_limit_and_immediately_on_other_key_or_focus_change() {
        let key_a = LinuxPhysicalKey::new(38, b'a' as u32);
        let key_b = LinuxPhysicalKey::new(56, b'b' as u32);
        let key_ctrl = LinuxPhysicalKey::new(37, 0xffe3);
        let t0 = Instant::now();

        // 1. After the repeat limit, the shortcut works again even without release/focus/other key.
        let mut by_timeout = FrontendModel::new();
        assert!(by_timeout.press(key_a, true, None, t0));
        assert_eq!(by_timeout.launches, 1);
        // Still within limit: suppressed.
        assert!(by_timeout.press(key_a, true, None, t0 + AI_KEY_REPEAT_LIMIT));
        assert_eq!(by_timeout.launches, 1);
        // Past limit from the last press: works again.
        assert!(by_timeout.press(
            key_a,
            true,
            None,
            t0 + AI_KEY_REPEAT_LIMIT + AI_KEY_REPEAT_LIMIT + Duration::from_millis(1),
        ));
        assert_eq!(by_timeout.launches, 2);

        // 2. Pressing another key (ordinary or modifier) clears the lost release immediately.
        for other in [key_b, key_ctrl] {
            let mut by_other_key = FrontendModel::new();
            assert!(by_other_key.press(key_a, true, None, t0));
            assert_eq!(by_other_key.launches, 1);
            assert!(!by_other_key.press(other, false, None, t0 + Duration::from_millis(50)));
            assert!(by_other_key.press(key_a, true, None, t0 + Duration::from_millis(80)));
            assert_eq!(
                by_other_key.launches, 2,
                "pressing another key must recover immediately"
            );
        }

        // 3. Focus change clears the lost release immediately.
        let mut by_focus = FrontendModel::new();
        assert!(by_focus.press(key_a, true, None, t0));
        assert_eq!(by_focus.launches, 1);
        by_focus.focus_change();
        assert!(by_focus.press(key_a, true, None, t0 + Duration::from_millis(50)));
        assert_eq!(by_focus.launches, 2);
    }

    #[test]
    fn physical_keycode_swallows_shifted_grave_release_after_shift_up() {
        let tracker = SwallowedAiKeys::default();
        let t0 = Instant::now();
        let press = LinuxPhysicalKey::new(49, 0x7e);
        assert!(!tracker.on_press_at(press, None, t0));
        tracker.record_swallowed_at(press, t0);

        let release_after_shift_up = LinuxPhysicalKey::new(49, 0x60);
        assert!(tracker.take_release(release_after_shift_up, None));
        assert!(!tracker.take_release(release_after_shift_up, None));
    }
}
