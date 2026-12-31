use super::*;
use crate::runtime_log::Level;
use std::sync::atomic::Ordering;

impl ImeRuntimeSession {
    pub fn select_candidate_on_page(&self, index: usize) -> Option<ImeState> {
        PROCESS_RIME.record_input_activity();
        self.observe(
            |commits| self.select_candidate(index, false, commits),
            Option::as_mut,
        )
    }

    pub fn select_candidate_global(&self, index: usize) -> Option<ImeState> {
        PROCESS_RIME.record_input_activity();
        self.observe(
            |commits| self.select_candidate(index, true, commits),
            Option::as_mut,
        )
    }

    fn select_candidate(
        &self,
        index: usize,
        global: bool,
        commits: &mut PredictionCommits,
    ) -> Option<ImeState> {
        // iOS uses page indices for cloud chips and global indices for expanded native candidates.
        let select_cloud = !cfg!(target_os = "ios") || !global;
        if select_cloud && commits.composing_candidate(index).is_some() {
            commits.space = cfg!(target_os = "ios");
            return self.select_composing_prediction(index, AiAcceptSource::Other, commits);
        }
        if select_cloud {
            if let Some((state, is_correction, is_ai)) = self.select_prediction_with_kind(index) {
                if state.committed.is_some() && is_ai {
                    commits.record_ai_accept(AiAcceptSource::Other, is_correction);
                }
                commits.space = cfg!(target_os = "ios");
                return Some(state);
            }
        }
        let mut raw = None;
        if let Some(result) = self.decide_package_menu(
            |menu| {
                if global {
                    menu.select(index)
                } else {
                    menu.page_index(index)
                        .map_or(switcher_model::Decision::Stay, |index| menu.select(index))
                }
            },
            &mut raw,
        ) {
            commits.step(&result.state, raw);
            return Some(result.state);
        }
        self.with_engine_and_mode(|engine, _, _, ime_host, before| {
            let mut state = if global {
                engine.select_candidate_global(index)
            } else {
                engine.select_candidate_on_page(index)
            };
            if let Err(error) =
                self.apply_reset_switch_request(engine, ime_host, before, &mut state)
            {
                crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
            }
            state
        })
    }

    /// Expanded panels use native global indices, which can overlap cloud page indices.
    #[cfg(target_os = "android")]
    pub fn select_native_candidate_global(&self, index: usize) -> Option<ImeState> {
        self.observe(
            |commits| {
                commits.composing = None;
                self.dismiss_prediction();
                self.select_candidate(index, true, commits)
            },
            Option::as_mut,
        )
    }

    pub fn highlight_candidate_on_page(&self, index: usize) -> Option<ImeState> {
        {
            let mut pending = lock_ignore_poison(&self.pending);
            let prediction = &mut pending.prediction;
            if let Some(state) = prediction.overlay.as_mut() {
                if index < state.candidates.len() {
                    state.highlighted_candidate_index = index;
                    prediction.selection_explicit = true;
                }
                return Some(state.clone());
            }
        }
        self.observe(
            |_| {
                self.with_package_menu(|menu| {
                    menu.highlight(index);
                    menu.state()
                })
                .or_else(|| {
                    self.with_engine_state(|engine| engine.highlight_candidate_on_page(index))
                })
            },
            Option::as_mut,
        )
    }

    pub fn candidate_is_user_phrase_on_page(&self, index: usize) -> Option<bool> {
        if self.with_package_menu(|_| ()).is_some() || self.prediction_state().is_some() {
            return Some(false);
        }
        self.with_engine(|engine| engine.candidate_is_user_phrase_on_page(index))
    }

    pub fn delete_candidate_on_page_result(&self, index: usize) -> Option<(ImeState, bool)> {
        PROCESS_RIME.record_input_activity();
        self.observe(
            |_| {
                self.with_package_menu(|menu| menu.state())
                    .or_else(|| self.prediction_state())
                    .map(|state| (state, false))
                    .or_else(|| {
                        self.with_engine_access(false, false, |engine, _, mode, _, _| {
                            let (mut state, deleted) =
                                engine.delete_candidate_on_page_result(index);
                            self.apply_mode_to_state(mode, &mut state);
                            (state, deleted)
                        })
                    })
            },
            |result| result.as_mut().map(|(state, _)| state),
        )
    }

    /// Commit whatever is being composed; the path a frontend takes when the
    /// input context ends and the composition must not be lost.
    pub fn commit_composition(&self) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction()
                    .or_else(|| self.with_input_change(|engine| engine.commit_composition()))
            },
            Option::as_mut,
        )
    }

    /// Discard whatever is being composed; the path a frontend takes when the
    /// input context ends and the composition must not reach the client.
    pub fn clear_composition(&self) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction()
                    .or_else(|| self.with_input_change(|engine| engine.clear_composition()))
            },
            Option::as_mut,
        )
    }

    pub fn commit_raw_input(&self) -> Option<ImeState> {
        self.observe(
            |commits| {
                self.dismiss_prediction().or_else(|| {
                    self.with_input_change(|engine| {
                        let (state, raw) = engine.commit_raw_input_with_raw();
                        commits.step(&state, raw);
                        state
                    })
                })
            },
            Option::as_mut,
        )
    }

    pub fn raw_input(&self) -> Option<String> {
        self.with_engine(|engine| engine.raw_input()).flatten()
    }

    /// Reads the package key backing this session's currently loaded engine in memory.
    /// Does no disk I/O, never rebuilds, and never waits for locks or builds.
    pub fn loaded_package_key(&self) -> Option<String> {
        let _build = PROCESS_RIME.build.try_acquire_background()?;
        let initialized = try_lock_ignore_poison(&PROCESS_RIME.initialized)?;
        if initialized.as_ref() != Some(&self.dirs) {
            return None;
        }
        let _barrier = try_read_ignore_poison(&PROCESS_RIME.reload_barrier)?;
        drop(initialized);
        let inner = try_lock_ignore_poison(&self.inner)?;
        if inner.engine.is_none()
            || inner.generation != PROCESS_RIME.generation.load(Ordering::SeqCst)
        {
            return None;
        }
        drop(inner);
        if let Some(jd) = try_lock_ignore_poison(&PROCESS_RIME.libjd)?.as_ref() {
            return jd.package_key.clone();
        }
        rime::try_loaded_runtime()?.active_package_key
    }

    fn current_engine_package() -> Option<String> {
        if let Some(jd) = lock_ignore_poison(&PROCESS_RIME.libjd).as_ref() {
            jd.package_key.clone()
        } else {
            rime::loaded_runtime()?.active_package_key
        }
    }

    /// Capture a visible candidate and its origin together before opening its editor.
    pub fn candidate_word_action(&self, index: usize) -> Option<lua_action::LuaActionRequest> {
        self.capture_candidate_word_action(index, false)
    }

    /// Capture a row from an expanded candidate list, whose indices start on page zero.
    pub fn candidate_word_action_global(
        &self,
        index: usize,
    ) -> Option<lua_action::LuaActionRequest> {
        self.capture_candidate_word_action(index, true)
    }

    fn capture_candidate_word_action(
        &self,
        index: usize,
        global: bool,
    ) -> Option<lua_action::LuaActionRequest> {
        if self.with_package_menu(|_| ()).is_some() || self.prediction_state().is_some() {
            return None;
        }
        self.with_engine_access_mode(false, false, false, |engine, policy, _, _, _| {
            if !policy.allows_candidate_word_actions() {
                return None;
            }
            let state = engine.state();
            if state.ascii_mode || state.schema_id.is_empty() || state.is_package_switcher() {
                return None;
            }
            let page_index = if global {
                index.checked_sub(state.page.checked_mul(state.page_size)?)
            } else {
                Some(index)
            };
            let word = match page_index.and_then(|i| state.candidates.get(i)) {
                Some(candidate) => candidate.text.clone(),
                // The mobile expanded list requests the first 96 candidates.
                None if global && index < 96 => {
                    engine
                        .all_candidates_limited(index + 1)
                        .into_iter()
                        .nth(index)?
                        .text
                }
                None => return None,
            };
            let code = engine.raw_input()?;
            if code.trim().is_empty() || code.chars().any(char::is_control) || word.is_empty() {
                return None;
            }
            Some(lua_action::LuaActionRequest {
                action: "edit_code_order".into(),
                package_key: Self::current_engine_package(),
                schema: Some(state.schema_id),
                word: Some(word),
                code: Some(code),
            })
        })
        .flatten()
    }

    pub fn all_candidates_limited(&self, max_count: usize) -> Option<Vec<Candidate>> {
        if let Some(candidates) = self.with_package_menu(|menu| menu.candidates(max_count)) {
            return Some(candidates);
        }
        if let Some(mut state) = self.prediction_state() {
            state.candidates.truncate(max_count);
            return Some(state.candidates);
        }
        self.with_engine(|engine| engine.all_candidates_limited(max_count))
    }
}
