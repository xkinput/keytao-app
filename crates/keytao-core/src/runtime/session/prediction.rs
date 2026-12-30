use super::*;
use crate::prediction;
use std::time::Instant;

impl ImeRuntimeSession {
    pub(super) fn prediction_state(&self) -> Option<ImeState> {
        lock_ignore_poison(&self.pending).prediction.overlay.clone()
    }

    pub(super) fn append_composing_prediction(
        &self,
        engine: &dyn ImeBackend,
        policy: InputContextPolicy,
        state: &mut ImeState,
    ) {
        let mut pending = lock_ignore_poison(&self.pending);
        if let Some(overlay) = &pending.prediction.composing {
            if let Some(candidates) = overlay.candidates_for(state).filter(|_| {
                policy.allows_ai_prediction()
                    && engine.raw_input().as_deref() == Some(overlay.input.as_str())
            }) {
                overlay.append_to(state, candidates);
                return;
            }
            pending.prediction.composing = None;
        }
        if !policy.allows_ai_prediction() {
            return;
        }
        match &pending.prediction.loading {
            Some(prediction::LoadingState::Composing(input))
                if state.can_request_composing()
                    && engine.raw_input().as_deref() == Some(input.as_str()) =>
            {
                state.prediction_loading = true;
            }
            Some(prediction::LoadingState::PostCommit)
                if state.preedit.is_empty() && state.candidates.is_empty() =>
            {
                state.prediction_loading = true;
                state.is_last_page = true;
                state.page = 0;
            }
            _ => {}
        }
    }

    pub(super) fn observe<T>(
        &self,
        action: impl FnOnce(&mut PredictionCommits) -> T,
        state: impl FnOnce(&T) -> Option<&ImeState>,
    ) -> T {
        self.observe_input(None, action, state)
    }

    pub(super) fn observe_input<T>(
        &self,
        key_presses: Option<usize>,
        action: impl FnOnce(&mut PredictionCommits) -> T,
        state: impl FnOnce(&T) -> Option<&ImeState>,
    ) -> T {
        let (generation, overlapping, composing, navigated_native_candidates) = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            let now = Instant::now();
            for _ in 0..key_presses.unwrap_or(0).min(4) {
                context.record_input(now);
            }
            // Releases can arrive in a separate batch after native candidate navigation.
            let navigated_native_candidates =
                std::mem::take(&mut context.navigated_native_candidates) && key_presses == Some(0);
            self.prediction.cancel_queued(&self.pending);
            context.active_entries += 1;
            let composing = context.composing.take();
            (
                context.advance(),
                context.active_entries > 1,
                composing,
                navigated_native_candidates,
            )
        };
        let _entry = PredictionEntry(&self.pending);
        let mut commits = PredictionCommits {
            composing: composing.map(|overlay| (generation, overlay)),
            navigated_native_candidates,
            ..PredictionCommits::default()
        };
        let result = action(&mut commits);
        let Some(state) = state(&result) else {
            return result;
        };
        let mut pending = lock_ignore_poison(&self.pending);
        let context = &mut pending.prediction;
        if context.generation != generation {
            return result;
        }
        let policy = self.input_policy();
        let mut metrics = commits.metrics;
        let committed_non_empty = state
            .committed
            .as_deref()
            .is_some_and(|text| !text.trim().is_empty());
        if policy.allows_ai_prediction() && committed_non_empty && !commits.ai_commit_recorded {
            metrics.word_commits = metrics.word_commits.saturating_add(1);
            if commits.had_space_press {
                metrics.space_word_commits = metrics.space_word_commits.saturating_add(1);
            } else if commits.had_tab_press {
                metrics.tab_word_commits = metrics.tab_word_commits.saturating_add(1);
            }
        }
        if !policy.allows_ai_prediction() || !context.settings.enabled {
            drop(pending);
            if !metrics.is_empty() {
                self.prediction.record_metrics(metrics);
            }
            return result;
        }
        let skip_composing_request = commits.skip_composing_request;
        if skip_composing_request {
            context.composing = commits.composing.take().map(|(_, overlay)| overlay);
        }
        if commits.edited_at.is_some() {
            context.clear();
        }
        let idle = state.preedit.is_empty() && state.candidates.is_empty();
        if !idle && !state.prediction {
            context.armed = None;
        }
        let space = commits.space;
        let navigated = commits.navigated_native_candidates;
        let has_provider = self.prediction.has_provider();
        let recorded = has_provider
            && state
                .committed
                .as_deref()
                .is_some_and(|text| commits.record(context, text));
        if recorded && key_presses.unwrap_or(0) == 0 {
            context.record_input(Instant::now());
        }
        // An earlier entry may reach the engine after this entry's snapshot.
        if overlapping {
            context.armed = None;
        } else if !skip_composing_request
            && context.settings.composing
            && has_provider
            && state.can_request_composing()
        {
            let generation = context.generation;
            context.navigated_native_candidates = navigated;
            drop(pending);
            self.request_composing_prediction(generation, navigated);
            if !metrics.is_empty() {
                self.prediction.record_metrics(metrics);
            }
            return result;
        } else if idle && space {
            self.prediction.request(&self.pending, context, state, 0);
        } else if idle && recorded {
            match context.settings.trigger {
                PredictionTrigger::Auto => {
                    self.prediction.request(
                        &self.pending,
                        context,
                        state,
                        context.delay_ms(prediction::RequestKind::PostCommit),
                    );
                }
                PredictionTrigger::Space => {
                    let mut state = state.clone();
                    state.committed = None;
                    state.delete_before = 0;
                    state.replace_original = None;
                    state.switch_hint = None;
                    state.ai_action = None;
                    state.voice_toggle = false;
                    context.armed = Some(state);
                }
            }
        }
        drop(pending);
        if !metrics.is_empty() {
            self.prediction.record_metrics(metrics);
        }
        result
    }

    fn request_composing_prediction(&self, generation: u64, navigated: bool) {
        let request = self
            .with_engine_access_mode(false, false, false, |engine, policy, _, _, _| {
                if !policy.allows_ai_prediction() {
                    return None;
                }
                let state = engine.state();
                if !state.can_request_composing() {
                    return None;
                }
                if PROCESS_RIME.using_libjd()
                    && !(state.candidates.is_empty()
                        && prediction::is_inline_english_composing(&state.preedit))
                {
                    return None;
                }
                let input = engine.raw_input()?;
                if !navigated && input.chars().count() < 2 {
                    return None;
                }
                let snapshot = state.composing_snapshot(input)?;
                Some((state, snapshot))
            })
            .flatten();
        if let Some((state, snapshot)) = request {
            let pending = lock_ignore_poison(&self.pending);
            let context = &pending.prediction;
            if context.generation == generation {
                let kind = if navigated {
                    prediction::RequestKind::CandidateNavigation
                } else {
                    prediction::RequestKind::Composing
                };
                self.prediction
                    .request_composing(&self.pending, context, state, snapshot, kind);
            }
        }
    }

    pub(super) fn dismiss_prediction(&self) -> Option<ImeState> {
        let mut pending = lock_ignore_poison(&self.pending);
        pending.prediction.armed = None;
        pending
            .prediction
            .overlay
            .take()
            .map(Self::without_prediction)
    }

    /// Drop post-commit inline-replacement candidates from the active prediction
    /// overlay unless `keep_replacement(replace, replace_tail)` returns `true`.
    /// Pure suggestions that only add text are preserved. Returns `true` if the
    /// overlay changed.
    pub fn retain_inline_corrections(
        &self,
        mut keep_replacement: impl FnMut(Option<&str>, Option<&str>) -> bool,
    ) -> bool {
        let mut pending = lock_ignore_poison(&self.pending);
        let Some(overlay) = pending.prediction.overlay.as_mut() else {
            return false;
        };
        let highlighted = overlay.highlighted_candidate_index;
        let mut new_highlighted = None;
        let mut kept = Vec::with_capacity(overlay.candidates.len());
        let mut removed = false;
        for (idx, candidate) in overlay.candidates.drain(..).enumerate() {
            let is_inline_replacement = candidate.delete_chars.is_some_and(|n| n > 0)
                || candidate.replace.as_deref().is_some_and(|s| !s.is_empty())
                || candidate
                    .replace_tail
                    .as_deref()
                    .is_some_and(|s| !s.is_empty());
            let keep = !is_inline_replacement
                || keep_replacement(
                    candidate.replace.as_deref(),
                    candidate.replace_tail.as_deref(),
                );
            if keep {
                if idx == highlighted {
                    new_highlighted = Some(kept.len());
                }
                kept.push(candidate);
            } else {
                removed = true;
            }
        }
        overlay.candidates = kept;
        if !removed {
            return false;
        }
        if overlay.candidates.is_empty() {
            pending.prediction.overlay = None;
        } else {
            overlay.page_size = overlay.candidates.len();
            overlay.select_keys = Some("123456789"[..overlay.page_size].into());
            overlay.highlighted_candidate_index = new_highlighted.unwrap_or(0);
        }
        true
    }

    /// Clear all post-commit inline-replacement candidates from the active
    /// prediction overlay while preserving pure suggestions.
    pub fn clear_inline_corrections(&self) -> bool {
        self.retain_inline_corrections(|_, _| false)
    }

    fn without_prediction(mut state: ImeState) -> ImeState {
        state.prediction = false;
        state.prediction_loading = false;
        state.cloud_focused = false;
        state.candidates.clear();
        state.highlighted_candidate_index = 0;
        state.page_size = 0;
        state.select_keys = None;
        state.ai_action = None;
        state.voice_toggle = false;
        state
    }

    pub(super) fn is_prediction_edit_key(sym: u32) -> bool {
        use key_policy::*;
        matches!(sym, XK_BACK_SPACE | XK_DELETE | XK_HOME..=XK_END)
    }

    pub(super) fn process_prediction_keys(
        &self,
        keys: &[(u32, u32)],
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        for &(key, mask) in keys {
            if mask & RIME_RELEASE_MASK == 0 && (mask & !RIME_RELEASE_MASK) == 0 {
                if key == key_policy::XK_SPACE {
                    commits.had_space_press = true;
                } else if key == key_policy::XK_TAB {
                    commits.had_tab_press = true;
                }
            }
        }
        let composing_visible = commits.composing.is_some();
        let intercept = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            // Only the first press can use the previous commit's Space trigger.
            let first_press = context.armed.as_ref().and_then(|_| {
                keys.iter()
                    .copied()
                    .find(|(_, mask)| mask & RIME_RELEASE_MASK == 0)
            });
            let armed_space = first_press == Some((key_policy::XK_SPACE, 0));
            if first_press.is_some() && !armed_space {
                context.armed = None;
            }
            context.overlay.is_some() || armed_space
        };
        if !intercept && !composing_visible {
            return self.process_keys_now(keys, commits);
        }
        if let [(key, mask)] = keys {
            return self
                .process_composing_cloud_key(*key, *mask, commits)
                .or_else(|| self.process_prediction_key(*key, *mask, commits))
                .or_else(|| self.process_keys_now(keys, commits));
        }
        key_batch::process_keys(keys, |key, mask| {
            if mask & RIME_RELEASE_MASK == 0 {
                commits.space = false;
            }
            if let Some(result) = self
                .process_composing_cloud_key(key, mask, commits)
                .or_else(|| self.process_prediction_key(key, mask, commits))
            {
                commits.step(&result.state, None);
                return result;
            }
            let result = self
                .process_keys_now(&[(key, mask)], commits)
                .unwrap_or_else(|| KeyProcessResult {
                    state: self.peek_state(),
                    accepted: false,
                });
            if commits.edited_at.is_some()
                || !result.state.preedit.is_empty()
                || !result.state.candidates.is_empty()
            {
                lock_ignore_poison(&self.pending).prediction.armed = None;
            }
            result
        })
    }

    pub(super) fn process_composing_cloud_key(
        &self,
        key: u32,
        mask: u32,
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        use key_policy::*;
        let release = mask == RIME_RELEASE_MASK;
        if !release {
            commits.skip_composing_request = false;
            commits.navigated_native_candidates = false;
        }
        let (generation, mut overlay) = commits.composing.take()?;
        let start = overlay.state.cloud_start?;
        let focused = overlay.state.cloud_focused;
        let highlighted = overlay.state.highlighted_candidate_index;
        let count = overlay.state.candidates.len();
        let digit_key = (0x31..=0x39).contains(&key);
        let digit = (mask == 0 && digit_key).then(|| (key - 0x31) as usize);
        let has_first_correction = overlay
            .state
            .candidates
            .get(start)
            .and_then(|candidate| candidate.replace.as_deref())
            .is_some();
        let cloud_index = digit
            .and_then(|index| {
                composing_cloud_digit_index(
                    index,
                    start,
                    count,
                    focused,
                    !cfg!(any(target_os = "android", target_os = "ios")),
                )
            })
            .or_else(|| {
                (mask == 0 && (start == 0 || has_first_correction) && key == XK_TAB)
                    .then_some(if focused { highlighted } else { start })
            })
            .or_else(|| {
                (mask == 0 && focused && (key == XK_SPACE || is_enter_key(key)))
                    .then_some(highlighted)
            });
        if let Some(index) = cloud_index {
            let source = if mask == 0 && key == XK_TAB {
                AiAcceptSource::Tab
            } else if mask == 0 && key == XK_SPACE {
                AiAcceptSource::Space
            } else {
                AiAcceptSource::Other
            };
            commits.composing = Some((generation, overlay));
            return self
                .select_composing_prediction(index, source, commits)
                .map(|state| KeyProcessResult {
                    state,
                    accepted: true,
                });
        }

        let keep_focus = focused && digit_key && (mask == 0 || release);
        let navigation = matches!(key, XK_TAB | XK_LEFT | XK_RIGHT | XK_UP | XK_DOWN);
        let dismiss = focused && key == XK_ESCAPE;
        let native_digit = digit.filter(|index| !focused && *index < start);
        if !(keep_focus
            || navigation && (mask == 0 || release)
            || mask == 0 && (dismiss || native_digit.is_some()))
        {
            return None;
        }
        let state = self
            .with_engine_and_mode(|engine, policy, mode, _, _| {
                let mut state = engine.state();
                let pending = lock_ignore_poison(&self.pending);
                if pending.prediction.generation != generation
                    || !policy.allows_ai_prediction()
                    || engine.raw_input().as_deref() != Some(overlay.input.as_str())
                    || overlay.candidates_for(&state).is_none()
                {
                    return None;
                }

                if !release {
                    match key {
                        XK_TAB => {
                            overlay.state.cloud_focused = !focused;
                            overlay.state.highlighted_candidate_index = start;
                        }
                        XK_LEFT | XK_RIGHT | XK_UP | XK_DOWN if start == 0 => {
                            overlay.state.cloud_focused = true;
                            overlay.state.highlighted_candidate_index = if !focused {
                                0
                            } else if matches!(key, XK_RIGHT | XK_DOWN) {
                                (highlighted + 1) % count
                            } else {
                                (highlighted + count - 1) % count
                            };
                        }
                        XK_UP if !focused => {
                            overlay.state.cloud_focused = true;
                            overlay.state.highlighted_candidate_index = start;
                        }
                        XK_DOWN if focused => {
                            overlay.state.cloud_focused = false;
                        }
                        XK_LEFT | XK_RIGHT | XK_UP if focused => {
                            let len = count - start;
                            let step = if key == XK_RIGHT { 1 } else { len - 1 };
                            overlay.state.highlighted_candidate_index =
                                start + (highlighted - start + step) % len;
                        }
                        XK_LEFT | XK_RIGHT | XK_DOWN => {
                            let step = if key == XK_LEFT { start - 1 } else { 1 };
                            let index = (state.highlighted_candidate_index + step) % start;
                            drop(pending);
                            let previous = state.highlighted_candidate_index;
                            state = engine.highlight_candidate_on_page(index);
                            commits.navigated_native_candidates =
                                state.highlighted_candidate_index != previous;
                            self.apply_mode_to_state(mode, &mut state);
                            return Some(state);
                        }
                        XK_ESCAPE if focused => {
                            commits.skip_composing_request = true;
                            self.apply_mode_to_state(mode, &mut state);
                            return Some(state);
                        }
                        _ if keep_focus => {}
                        _ => {
                            drop(pending);
                            state = engine.select_candidate_on_page(native_digit?);
                            self.apply_mode_to_state(mode, &mut state);
                            return Some(state);
                        }
                    }
                }
                self.apply_mode_to_state(mode, &mut state);
                overlay.append_to(&mut state, &overlay.state.candidates[start..]);
                commits.skip_composing_request = true;
                commits.composing = Some((generation, overlay));
                Some(state)
            })
            .flatten()?;
        Some(KeyProcessResult {
            state,
            accepted: !release,
        })
    }

    fn process_prediction_key(
        &self,
        key: u32,
        mask: u32,
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        use key_policy::*;
        let mut pending = lock_ignore_poison(&self.pending);
        let context = &mut pending.prediction;
        let mut state = if let Some(state) = context.overlay.take() {
            state
        } else if key == XK_SPACE && mask == 0 && self.prediction.has_provider() {
            let state = context.armed.take()?;
            commits.space = true;
            return Some(KeyProcessResult {
                state,
                accepted: true,
            });
        } else {
            return None;
        };
        if cfg!(target_os = "android")
            && key != XK_ESCAPE
            && !(matches!(key, XK_TAB | 0x31) && state.candidates[0].replace.is_some())
        {
            return None;
        }
        let arrow = match (key, CandidateArrowAction::from_keycode(key)) {
            (XK_UP | XK_LEFT, _)
            | (
                _,
                Some(CandidateArrowAction::PreviousCandidate | CandidateArrowAction::PreviousPage),
            ) => Some(false),
            (XK_DOWN | XK_RIGHT, _)
            | (_, Some(CandidateArrowAction::NextCandidate | CandidateArrowAction::NextPage)) => {
                Some(true)
            }
            _ => None,
        };
        if let Some(forward) = arrow.filter(|_| mask & !RIME_RELEASE_MASK == 0) {
            if mask == 0 {
                let count = state.candidates.len();
                let index = state.highlighted_candidate_index;
                state.highlighted_candidate_index =
                    (index + if forward { 1 } else { count - 1 }) % count;
            }
            context.overlay = Some(state.clone());
        } else if mask == 0 {
            let (index, source) = match key {
                XK_TAB => (state.highlighted_candidate_index, AiAcceptSource::Tab),
                0x31..=0x39 => ((key - 0x31) as usize, AiAcceptSource::Other),
                XK_ESCAPE => {
                    return Some(KeyProcessResult {
                        state: Self::without_prediction(state),
                        accepted: true,
                    });
                }
                _ => return None,
            };
            let is_correction = state
                .candidates
                .get(index)
                .and_then(|c| c.replace.as_deref())
                .is_some();
            state = Self::commit_prediction(context, state, index)?;
            if state.committed.is_some() {
                commits.record_ai_accept(source, is_correction);
            }
        } else {
            return None;
        }
        Some(KeyProcessResult {
            state,
            accepted: true,
        })
    }

    pub(super) fn select_prediction_with_kind(&self, index: usize) -> Option<(ImeState, bool)> {
        let mut pending = lock_ignore_poison(&self.pending);
        let state = pending.prediction.overlay.as_ref()?;
        let Some(candidate) = state.candidates.get(index) else {
            return Some((state.clone(), false));
        };
        let is_correction = candidate.replace.is_some();
        let state = pending.prediction.overlay.take()?;
        Self::commit_prediction(&mut pending.prediction, state, index)
            .map(|committed| (committed, is_correction))
    }

    pub(crate) fn commit_prediction(
        context: &mut prediction::Context,
        mut state: ImeState,
        index: usize,
    ) -> Option<ImeState> {
        if index >= state.candidates.len() {
            return None;
        }
        let candidate = state.candidates.swap_remove(index);
        let mut state = Self::without_prediction(state);
        if let (Some(count), Some(tail), Some(commit)) = (
            candidate.delete_chars,
            candidate.replace_tail,
            candidate.commit_text,
        ) {
            if context.remove_tail(&tail, count) {
                state.delete_before = count;
                state.replace_original = Some(tail);
                state.committed = Some(commit);
            }
        } else {
            state.committed = Some(candidate.text);
        }
        Some(state)
    }

    pub(super) fn select_composing_prediction(
        &self,
        index: usize,
        source: AiAcceptSource,
        commits: &mut PredictionCommits,
    ) -> Option<ImeState> {
        let (generation, overlay) = commits.composing.take()?;
        let candidate = overlay.state.candidates.get(index)?;
        let is_correction = candidate.replace.is_some();
        let state = self
            .with_engine_and_mode(|engine, policy, mode, _, _| {
                let pending = lock_ignore_poison(&self.pending);
                if pending.prediction.generation != generation
                    || !policy.allows_ai_prediction()
                    || engine.raw_input().as_deref() != Some(overlay.input.as_str())
                    || overlay.candidates_for(&engine.state()).is_none()
                {
                    return None;
                }
                let commit = candidate
                    .commit_text
                    .as_deref()
                    .unwrap_or(&candidate.text)
                    .to_owned();
                let mut state = engine.clear_composition();
                state.committed = Some(commit);
                self.apply_mode_to_state(mode, &mut state);
                Some(state)
            })
            .flatten()?;
        if state.committed.is_some() {
            commits.record_ai_accept(source, is_correction);
        }
        Some(state)
    }

    /// A soft Space key can trigger an armed prediction before falling back to editor input.
    #[cfg(target_os = "android")]
    pub fn trigger_armed_prediction(&self) -> bool {
        let mut pending = lock_ignore_poison(&self.pending);
        let policy = self.input_policy();
        let context = &mut pending.prediction;
        if !policy.allows_ai_prediction() || !self.prediction.has_provider() {
            return false;
        }
        let Some(state) = context.armed.take() else {
            return false;
        };
        self.prediction.request(&self.pending, context, &state, 0);
        true
    }

    pub fn invalidate_prediction_context(&self) {
        let mut pending = lock_ignore_poison(&self.pending);
        self.prediction.cancel_queued(&self.pending);
        pending.prediction.clear();
    }

    /// Record that a key press was handed through to the application rather
    /// than consumed by the IME:
    /// - A modifier key alone does nothing.
    /// - Editing/navigation/submit keys and Control/Alt/Super chords
    ///   invalidate the entire prediction context (including history).
    /// - Any other key (e.g. a plain character) cancels queued and running
    ///   requests, advances the generation, and drops any overlay while
    ///   keeping the committed history.
    pub fn key_left_to_application(&self, keysym: u32, mask: u32) {
        if mask & RIME_RELEASE_MASK != 0 || key_policy::is_modifier_keysym(keysym) {
            return;
        }
        if key_policy::clears_prediction_context_on_application_key(keysym, mask) {
            self.invalidate_prediction_context();
            return;
        }
        let mut pending = lock_ignore_poison(&self.pending);
        self.prediction.cancel_queued(&self.pending);
        pending.prediction.advance();
        pending.prediction.armed = None;
        pending.prediction.overlay = None;
    }
}

/// Resolves whether a 0-based digit key (`0..=8` for keys `1..=9`) commits a
/// composing AI candidate. A digit may only commit an AI entry when the host
/// renders digit labels on AI entries (desktop); phones draw no digit labels on
/// AI chips so digits never commit them.
fn composing_cloud_digit_index(
    digit: usize,
    start: usize,
    count: usize,
    focused: bool,
    cloud_has_digit_labels: bool,
) -> Option<usize> {
    if !cloud_has_digit_labels {
        return None;
    }
    let index = if focused { start + digit } else { digit };
    (start..count).contains(&index).then_some(index)
}

#[cfg(test)]
mod composing_digit_tests {
    use super::composing_cloud_digit_index;

    #[test]
    fn digit_never_commits_unlabeled_ai_entry_while_desktop_keeps_labels() {
        // Desktop draws digit labels on AI entries: with 2 native candidates (start=2)
        // and 2 AI entries (count=4), digit '3' (0-based 2) commits AI index 2 when unfocused,
        // and digit '1' (0-based 0) commits AI index 2 when cloud-focused.
        assert_eq!(composing_cloud_digit_index(0, 2, 4, false, true), None);
        assert_eq!(composing_cloud_digit_index(1, 2, 4, false, true), None);
        assert_eq!(composing_cloud_digit_index(2, 2, 4, false, true), Some(2));
        assert_eq!(composing_cloud_digit_index(3, 2, 4, false, true), Some(3));
        assert_eq!(composing_cloud_digit_index(0, 2, 4, true, true), Some(2));
        assert_eq!(composing_cloud_digit_index(1, 2, 4, true, true), Some(3));
        assert_eq!(composing_cloud_digit_index(2, 2, 4, true, true), None);

        // Mobile draws NO digit labels on AI entries: digits must NEVER commit AI entries,
        // neither unfocused nor focused.
        assert_eq!(composing_cloud_digit_index(2, 2, 4, false, false), None);
        assert_eq!(composing_cloud_digit_index(3, 2, 4, false, false), None);
        assert_eq!(composing_cloud_digit_index(0, 2, 4, true, false), None);
        assert_eq!(composing_cloud_digit_index(1, 2, 4, true, false), None);
    }
}
