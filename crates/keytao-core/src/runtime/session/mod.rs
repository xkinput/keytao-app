use super::*;

mod access;
mod candidates;
mod keys;
mod prediction;
mod schema;

impl ImeRuntimeSession {
    pub fn state(&self) -> ImeState {
        self.with_package_menu(|menu| menu.state())
            .or_else(|| self.prediction_state())
            .or_else(|| {
                self.with_engine_access(false, false, |engine, policy, mode, _, _| {
                    let mut state = engine.state();
                    mode.apply_to_state(&mut state);
                    self.append_composing_prediction(engine, policy, &mut state);
                    state
                })
            })
            .unwrap_or_else(ImeState::empty)
    }
}
