use super::*;
use std::sync::atomic::Ordering;

mod access;
mod candidates;
mod keys;
mod prediction;
mod schema;

impl ImeRuntimeSession {
    /// Enable or disable desktop voice shortcut handling for this session.
    /// Defaults to `false`; cheap to toggle at any time without reloading or
    /// redeploying, and survives engine rebuilds.
    pub fn set_voice_available(&self, available: bool) {
        self.voice_available.store(available, Ordering::Release);
    }

    pub fn voice_available(&self) -> bool {
        self.voice_available.load(Ordering::Acquire)
    }

    pub(super) fn apply_mode_to_state(
        &self,
        mode: &english_mode::EnglishModeController,
        state: &mut ImeState,
    ) {
        mode.apply_to_state(state, self.voice_available());
    }

    pub(super) fn apply_voice_gate_to_cached_state(&self, mut state: ImeState) -> ImeState {
        if !self.voice_available() {
            state.voice_shortcut = None;
            state.voice_toggle = false;
        }
        state
    }

    pub fn state(&self) -> ImeState {
        self.with_package_menu(|menu| menu.state())
            .or_else(|| self.prediction_state())
            .map(|state| self.apply_voice_gate_to_cached_state(state))
            .or_else(|| {
                self.with_engine_access(false, false, |engine, policy, mode, _, _| {
                    let mut state = engine.state();
                    self.apply_mode_to_state(mode, &mut state);
                    self.append_composing_prediction(engine, policy, &mut state);
                    state
                })
            })
            .unwrap_or_else(ImeState::empty)
    }
}
