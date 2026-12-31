use super::*;
use crate::{
    input_habits::{self, LookupContext, DESKTOP_HABIT_DELAY_MS},
    prediction,
};
use std::time::Instant;

impl ImeRuntimeSession {
    pub(super) fn prediction_state(&self) -> Option<ImeState> {
        let pending = lock_ignore_poison(&self.pending);
        let mut overlay = pending.prediction.overlay.clone()?;
        overlay.prediction_loading = matches!(
            pending.prediction.loading,
            Some(prediction::LoadingState::PostCommit)
        );
        Some(overlay)
    }

    /// Tell the overlay that the user is actively interacting with the current
    /// prediction list (e.g., touched/scrolled on a phone), preventing an
    /// in-flight AI reply from swapping or reordering the visible items.
    pub fn mark_prediction_in_use(&self) {
        let callback = {
            let mut pending = lock_ignore_poison(&self.pending);
            if pending.prediction.overlay.is_some() {
                pending.prediction.overlay_in_use = true;
                let was_loading = matches!(
                    pending.prediction.loading,
                    Some(prediction::LoadingState::PostCommit)
                );
                if was_loading {
                    pending.prediction.loading = None;
                    if let Some(ov) = pending.prediction.overlay.as_mut() {
                        ov.prediction_loading = false;
                    }
                    pending.state_callback.clone()
                } else {
                    None
                }
            } else {
                None
            }
        };
        if let Some(callback) = callback {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
        }
    }

    /// Remove one habit suggestion (every stored entry that would produce it
    /// for the current context) and update any visible prediction overlay.
    pub fn forget_habit_suggestion(&self, text: &str) -> Option<ImeState> {
        let (lookup, updated_state) = {
            let mut pending = lock_ignore_poison(&self.pending);
            let ctx = &mut pending.prediction;
            let lookup = ctx
                .habit_context
                .clone()
                .or_else(|| LookupContext::from_chain(&ctx.habit_chain));
            if !text.is_empty() && !ctx.forgotten_texts.iter().any(|item| item == text) {
                ctx.forgotten_texts.push(text.to_owned());
            }
            ctx.active_habits.retain(|item| item != text);
            let ai_texts = &ctx.ai_candidate_texts;
            let updated_state = if let Some(overlay) = ctx.overlay.as_mut() {
                let highlighted = overlay.highlighted_candidate_index;
                let mut new_highlighted = None;
                let mut kept = Vec::with_capacity(overlay.candidates.len());
                let mut removed = false;
                for (idx, candidate) in overlay.candidates.drain(..).enumerate() {
                    if candidate.text == text {
                        removed = true;
                    } else {
                        if idx == highlighted {
                            new_highlighted = Some(kept.len());
                        }
                        kept.push(candidate);
                    }
                }
                overlay.candidates = kept;
                if overlay.candidates.is_empty() {
                    let dismissed = Self::without_prediction(ctx.overlay.take().unwrap());
                    Some(dismissed)
                } else {
                    if removed {
                        overlay.page_size = overlay.candidates.len();
                        overlay.highlighted_candidate_index = new_highlighted.unwrap_or(0);
                        if overlay.prediction_source == Some(PredictionSource::Mixed) {
                            let has_ai = overlay
                                .candidates
                                .iter()
                                .any(|c| ai_texts.contains(&c.text));
                            let has_habit = overlay
                                .candidates
                                .iter()
                                .any(|c| !ai_texts.contains(&c.text));
                            if !has_ai && has_habit {
                                overlay.prediction_source = Some(PredictionSource::Habit);
                            } else if has_ai && !has_habit {
                                overlay.prediction_source = Some(PredictionSource::Ai);
                            }
                        }
                        overlay.select_keys =
                            Some("123456789"[..overlay.page_size.min(9)].into());
                    }
                    overlay.prediction_loading = matches!(
                        ctx.loading,
                        Some(prediction::LoadingState::PostCommit)
                    );
                    Some(overlay.clone())
                }
            } else {
                None
            };
            (lookup, updated_state)
        };
        if let Some(lookup) = lookup {
            self.prediction.forget_habit(&lookup, text);
        }
        updated_state.or_else(|| Some(self.peek_state()))
    }

    /// Compare the in-memory habit store with the file on disk (called off the
    /// key path when an input field gets focus or the keyboard is shown) and
    /// carry out any waiting learned-word clear.
    pub fn sync_input_habits(&self) {
        if self.prediction.sync_habits_now() {
            let callback = {
                let mut pending = lock_ignore_poison(&self.pending);
                let had_visible = pending.prediction.has_visible_ui();
                self.prediction.cancel_queued(&self.pending);
                pending.prediction.habit_chain.discard_and_break();
                pending.prediction.clear();
                had_visible.then(|| pending.state_callback.clone()).flatten()
            };
            if let Some(callback) = callback {
                let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
            }
        }
        PROCESS_RIME.execute_pending_clear_now(&self.dirs.user, true);
    }

    /// Control whether habit suggestions are attached synchronously with commits
    /// (phone behavior) or delayed 400 ms on the worker (desktop behavior).
    #[doc(hidden)]
    pub fn set_instant_habits(&self, instant: bool) {
        lock_ignore_poison(&self.pending).prediction.instant_habits = instant;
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
        state: impl FnOnce(&mut T) -> Option<&mut ImeState>,
    ) -> T {
        self.observe_input(None, false, action, state)
    }

    pub(super) fn observe_input<T>(
        &self,
        key_presses: Option<usize>,
        modifier_only_presses: bool,
        action: impl FnOnce(&mut PredictionCommits) -> T,
        state: impl FnOnce(&mut T) -> Option<&mut ImeState>,
    ) -> T {
        let is_release_only = key_presses == Some(0);
        let (
            generation,
            overlapping,
            composing,
            navigated_native_candidates,
            selection_explicit,
            preserve_post_commit,
        ) = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            let now = Instant::now();
            if !modifier_only_presses {
                for _ in 0..key_presses.unwrap_or(0).min(4) {
                    context.record_input(now);
                }
            }
            // Releases can arrive in a separate batch after native candidate navigation.
            let navigated_native_candidates =
                std::mem::take(&mut context.navigated_native_candidates) && is_release_only;
            let selection_explicit = context.selection_explicit;
            let preserve_post_commit = is_release_only
                || (modifier_only_presses
                    && (context.has_post_commit_ui() || context.armed.is_some()));
            context.active_entries += 1;
            let composing = context.composing.take();
            let generation = if preserve_post_commit && !navigated_native_candidates {
                context.generation
            } else {
                self.prediction.cancel_queued(&self.pending);
                context.advance()
            };
            (
                generation,
                context.active_entries > 1,
                composing,
                navigated_native_candidates,
                selection_explicit,
                preserve_post_commit,
            )
        };
        let _entry = PredictionEntry(&self.pending);
        let mut commits = PredictionCommits {
            composing: composing.map(|overlay| (generation, overlay)),
            selection_explicit,
            navigated_native_candidates,
            ..PredictionCommits::default()
        };
        let mut result = action(&mut commits);
        let Some(state) = state(&mut result) else {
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

        let habits_allowed =
            policy.composing && policy.learning && context.habits_settings.enabled;
        let ai_allowed = policy.allows_ai_prediction() && context.settings.enabled;

        let skip_composing_request = commits.skip_composing_request;
        if skip_composing_request && ai_allowed {
            context.composing = commits.composing.take().map(|(_, overlay)| overlay);
        }

        let mut finalized_pairs = Vec::new();
        let mut schedule_immediate_flush = false;

        if commits.deleted {
            context.habit_chain.discard_and_break();
            context.clear();
        } else if commits.edited_at.is_some() {
            if let Some(pair) = context.habit_chain.finalize_and_break() {
                if habits_allowed {
                    finalized_pairs.push(pair);
                    schedule_immediate_flush = true;
                }
            }
            context.clear();
        } else if commits.break_habit_chain {
            if let Some(pair) = context.habit_chain.finalize_and_break() {
                if habits_allowed {
                    finalized_pairs.push(pair);
                    schedule_immediate_flush = true;
                }
            }
        }

        let idle = state.preedit.is_empty() && state.candidates.is_empty();
        if !idle && !state.prediction {
            context.armed = None;
        }

        let mut habit_suggestable = false;
        let now_secs = input_habits::unix_now_secs();
        let clear_seq = self.prediction.clear_seq();
        if let Some(committed_text) = state.committed.as_deref() {
            if !habits_allowed {
                context.habit_chain.discard_and_break();
            } else if state.is_english_mode() {
                if let Some(pair) = context.habit_chain.finalize_and_break() {
                    finalized_pairs.push(pair);
                    schedule_immediate_flush = true;
                }
            } else if state.delete_before > 0 {
                habit_suggestable = context.habit_chain.on_inline_correction(
                    state.delete_before,
                    committed_text,
                    now_secs,
                );
                context.habit_chain.tag_pending_clear_seq(clear_seq);
            } else {
                let segments = commits.record_segments(committed_text);
                if segments.is_empty() {
                    // Raw commit (e.g. raw code fallback): do not learn, break chain.
                    if let Some(pair) = context.habit_chain.finalize_and_break() {
                        finalized_pairs.push(pair);
                    }
                } else {
                    let had_raw = !commits.raw.is_empty();
                    let mut last_end = 0usize;
                    for &(seg_start, seg_end) in &segments {
                        if had_raw && seg_start > last_end {
                            if let Some(pair) = context.habit_chain.finalize_and_break() {
                                finalized_pairs.push(pair);
                            }
                        }
                        let (finalized, suggestable) = context
                            .habit_chain
                            .on_commit(&committed_text[seg_start..seg_end], now_secs);
                        if let Some(pair) = finalized {
                            finalized_pairs.push(pair);
                        }
                        context.habit_chain.tag_pending_clear_seq(clear_seq);
                        habit_suggestable = suggestable;
                        last_end = seg_end;
                    }
                    if had_raw && last_end < committed_text.len() {
                        if let Some(pair) = context.habit_chain.finalize_and_break() {
                            finalized_pairs.push(pair);
                        }
                        habit_suggestable = false;
                    }
                }
            }
        }

        let has_provider = ai_allowed && self.prediction.has_provider();
        let recorded_ai = has_provider
            && state
                .committed
                .as_deref()
                .is_some_and(|text| commits.record(context, text));
        if (recorded_ai || habit_suggestable) && is_release_only {
            context.record_input(Instant::now());
        }

        for pair in finalized_pairs {
            self.prediction.learn_pending_habit(pair);
        }
        if schedule_immediate_flush {
            self.prediction.schedule_habit_flush(true);
        }

        if preserve_post_commit && !navigated_native_candidates && state.committed.is_none() {
            // Keep frontend state and core overlay strictly identical across
            // key releases and modifier-only presses while preserving any mode
            // toggle (e.g. solo-Shift) that Rime applied.
            if state.preedit.is_empty() && state.candidates.is_empty() {
                let loading_post_commit = matches!(
                    context.loading,
                    Some(prediction::LoadingState::PostCommit)
                );
                if let Some(overlay) = context.overlay.as_mut() {
                    overlay.ascii_mode = state.ascii_mode;
                    overlay.schema_id = state.schema_id.clone();
                    overlay.schema_name = state.schema_name.clone();
                    overlay.prediction_loading = loading_post_commit;
                    let switch_hint = state.switch_hint.take();
                    *state = overlay.clone();
                    state.switch_hint = switch_hint;
                } else if loading_post_commit {
                    state.prediction_loading = true;
                    state.is_last_page = true;
                    state.page = 0;
                }
            } else if !state.prediction {
                context.overlay = None;
            }
            drop(pending);
            if !metrics.is_empty() {
                self.prediction.record_metrics(metrics);
            }
            return result;
        }

        let space = commits.space;
        let navigated = commits.navigated_native_candidates;
        let enter_committed = commits.had_enter_press;
        if enter_committed {
            context.armed = None;
        }

        // 1. Habits source (completely independent of AI; zero disk I/O on key path).
        if !enter_committed && !overlapping && idle && habits_allowed && habit_suggestable {
            if let Some(lookup) = LookupContext::from_chain(&context.habit_chain) {
                if context.instant_habits {
                    let habits = self.prediction.suggest_habits_now(&lookup);
                    if !habits.is_empty() {
                        let overlay = prediction::build_habit_overlay(
                            prediction::base_overlay_state(state),
                            &habits,
                        );
                        state.candidates = overlay.candidates.clone();
                        state.page_size = overlay.page_size;
                        state.page = 0;
                        state.is_last_page = true;
                        state.prediction = true;
                        state.prediction_source = Some(PredictionSource::Habit);
                        state.prediction_loading = false;
                        state.cloud_focused = overlay.cloud_focused;
                        state.highlighted_candidate_index = 0;
                        state.select_keys = overlay.select_keys.clone();
                        context.ai_candidate_texts.clear();
                        context.active_habits = habits;
                        context.habit_context = Some(lookup);
                        context.overlay = Some(overlay);
                    }
                } else {
                    self.prediction.schedule_habit_overlay(
                        &self.pending,
                        context,
                        state,
                        lookup,
                        DESKTOP_HABIT_DELAY_MS,
                    );
                }
            }
        }

        // 2. AI prediction source (works alongside or without habits).
        if !ai_allowed {
            drop(pending);
            if !metrics.is_empty() {
                self.prediction.record_metrics(metrics);
            }
            return result;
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
        } else if !enter_committed && idle && space {
            // M12: With trigger = "space", send current habits to AI too.
            if habits_allowed && context.active_habits.is_empty() {
                if let Some(lookup) = LookupContext::from_chain(&context.habit_chain) {
                    let habits = self.prediction.suggest_habits_now(&lookup);
                    if !habits.is_empty() {
                        context.active_habits = habits;
                        context.habit_context = Some(lookup);
                    }
                }
            }
            self.prediction.request(&self.pending, context, state, 0);
        } else if !enter_committed && idle && recorded_ai {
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
                    let mut armed_state = state.clone();
                    armed_state.committed = None;
                    armed_state.delete_before = 0;
                    armed_state.replace_original = None;
                    armed_state.switch_hint = None;
                    armed_state.ai_action = None;
                    armed_state.voice_toggle = false;
                    armed_state.prediction = false;
                    armed_state.prediction_source = None;
                    armed_state.candidates.clear();
                    armed_state.page_size = 0;
                    armed_state.select_keys = None;
                    context.armed = Some(armed_state);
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
        pending.prediction.overlay_in_use = false;
        pending.prediction.selection_explicit = false;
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
        let ctx = &mut pending.prediction;
        let ai_texts = &ctx.ai_candidate_texts;
        let Some(overlay) = ctx.overlay.as_mut() else {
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
            ctx.overlay = None;
        } else {
            if overlay.prediction_source == Some(PredictionSource::Mixed) {
                let has_ai = overlay
                    .candidates
                    .iter()
                    .any(|c| ai_texts.contains(&c.text));
                let has_habit = overlay
                    .candidates
                    .iter()
                    .any(|c| !ai_texts.contains(&c.text));
                if !has_ai && has_habit {
                    overlay.prediction_source = Some(PredictionSource::Habit);
                } else if has_ai && !has_habit {
                    overlay.prediction_source = Some(PredictionSource::Ai);
                }
            }
            overlay.page_size = overlay.candidates.len();
            overlay.select_keys = Some("123456789"[..overlay.page_size.min(9)].into());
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
        state.prediction_source = None;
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

    pub(super) fn is_prediction_delete_key(sym: u32) -> bool {
        use key_policy::*;
        matches!(sym, XK_BACK_SPACE | XK_DELETE)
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
            if mask & RIME_RELEASE_MASK == 0 {
                if key_policy::is_enter_key(key) {
                    commits.had_enter_press = true;
                }
                if rime_modifier_mask(mask) == 0 {
                    if key == key_policy::XK_SPACE {
                        commits.had_space_press = true;
                    } else if key == key_policy::XK_TAB {
                        commits.had_tab_press = true;
                    }
                }
            }
        }
        let composing_visible = commits.composing.is_some();
        let intercept = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            // Only the first non-modifier press can use the previous commit's Space trigger.
            let first_press = context.armed.as_ref().and_then(|_| {
                keys.iter()
                    .copied()
                    .find(|&(key, mask)| {
                        mask & RIME_RELEASE_MASK == 0 && !key_policy::is_modifier_keysym(key)
                    })
            });
            let armed_space = first_press
                .is_some_and(|(key, mask)| key == key_policy::XK_SPACE && rime_modifier_mask(mask) == 0);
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

    pub(super) fn process_prediction_key(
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
        } else if key == XK_SPACE && rime_modifier_mask(mask) == 0 && self.prediction.has_provider()
        {
            let state = context.armed.take()?;
            commits.space = true;
            return Some(KeyProcessResult {
                state,
                accepted: true,
            });
        } else {
            return None;
        };

        // Key releases and modifier-only presses (e.g. Shift_L before
        // Shift+Delete on Linux, or solo-Shift over an open list) never
        // dismiss an active overlay. Consume focused arrow releases; let
        // modifier presses and other releases fall through to Rime while
        // keeping the overlay intact.
        if mask & RIME_RELEASE_MASK != 0 || key_policy::is_modifier_keysym(key) {
            let is_arrow_release = mask & RIME_RELEASE_MASK != 0
                && (rime_modifier_mask(mask) & !RIME_RELEASE_MASK) == 0
                && matches!(key, XK_UP | XK_LEFT | XK_DOWN | XK_RIGHT)
                && state.cloud_focused;
            state.prediction_loading = matches!(
                context.loading,
                Some(prediction::LoadingState::PostCommit)
            );
            context.overlay = Some(state.clone());
            if is_arrow_release {
                return Some(KeyProcessResult {
                    state,
                    accepted: true,
                });
            }
            return None;
        }

        if cfg!(target_os = "android")
            && key != XK_ESCAPE
            && !(matches!(key, XK_TAB | 0x31) && state.candidates[0].replace.is_some())
        {
            return None;
        }

        let is_habit_only = state.prediction_source == Some(PredictionSource::Habit);

        match prediction_list_key_action(key, mask, &state, commits.selection_explicit) {
            Some(PredictionListKeyAction::ForgetHabit) => {
                let target = state
                    .candidates
                    .get(state.highlighted_candidate_index)
                    .map(|c| c.text.clone());
                context.overlay_in_use = true;
                context.overlay = Some(state);
                drop(pending);
                if let Some(text) = target {
                    if let Some(updated) = self.forget_habit_suggestion(&text) {
                        return Some(KeyProcessResult {
                            state: updated,
                            accepted: true,
                        });
                    }
                }
                None
            }
            Some(PredictionListKeyAction::Move { forward }) => {
                let count = state.candidates.len();
                let index = state.highlighted_candidate_index.min(count - 1);
                state.highlighted_candidate_index =
                    (index + if forward { 1 } else { count - 1 }) % count;
                state.prediction_loading = false;
                context.overlay_in_use = true;
                context.selection_explicit = true;
                commits.selection_explicit = true;
                context.overlay = Some(state.clone());
                Some(KeyProcessResult {
                    state,
                    accepted: true,
                })
            }
            Some(PredictionListKeyAction::Dismiss) => Some(KeyProcessResult {
                state: Self::without_prediction(state),
                accepted: true,
            }),
            Some(PredictionListKeyAction::Accept(index)) => {
                let source = if key == XK_TAB {
                    AiAcceptSource::Tab
                } else if key == XK_SPACE {
                    AiAcceptSource::Space
                } else {
                    AiAcceptSource::Other
                };
                let (is_correction, is_ai) = state.candidates.get(index).map_or((false, false), |c| {
                    (
                        c.replace.is_some(),
                        !is_habit_only && context.ai_candidate_texts.contains(&c.text),
                    )
                });
                state = Self::commit_prediction(context, state, index)?;
                if state.committed.is_some() && is_ai {
                    commits.record_ai_accept(source, is_correction);
                }
                Some(KeyProcessResult {
                    state,
                    accepted: true,
                })
            }
            None => {
                if key == XK_SPACE
                    && rime_modifier_mask(mask) == 0
                    && self.prediction.has_provider()
                {
                    if let Some(armed) = context.armed.take() {
                        commits.space = true;
                        return Some(KeyProcessResult {
                            state: armed,
                            accepted: true,
                        });
                    }
                }
                None
            }
        }
    }

    pub(super) fn select_prediction_with_kind(&self, index: usize) -> Option<(ImeState, bool, bool)> {
        let mut pending = lock_ignore_poison(&self.pending);
        let state = pending.prediction.overlay.as_ref()?;
        let Some(candidate) = state.candidates.get(index) else {
            return Some((state.clone(), false, false));
        };
        let is_correction = candidate.replace.is_some();
        let is_ai = state.prediction_source != Some(PredictionSource::Habit)
            && pending.prediction.ai_candidate_texts.contains(&candidate.text);
        let state = pending.prediction.overlay.take()?;
        Self::commit_prediction(&mut pending.prediction, state, index)
            .map(|committed| (committed, is_correction, is_ai))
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
        if policy.composing
            && policy.learning
            && context.habits_settings.enabled
            && context.active_habits.is_empty()
        {
            if let Some(lookup) = LookupContext::from_chain(&context.habit_chain) {
                let habits = self.prediction.suggest_habits_now(&lookup);
                if !habits.is_empty() {
                    context.active_habits = habits;
                    context.habit_context = Some(lookup);
                }
            }
        }
        self.prediction.request(&self.pending, context, &state, 0);
        true
    }

    /// Record that the user deleted or undid what was just written in the host
    /// editor (e.g. Android/iOS Backspace with no open composition, macOS
    /// Cmd+Backspace or Cmd+Z). Discards any held-back habit pair instead of
    /// learning it, clears the prediction context, and performs zero disk I/O.
    pub fn discard_prediction_after_delete(&self) {
        let callback = {
            let mut pending = lock_ignore_poison(&self.pending);
            let had_visible = pending.prediction.has_visible_ui();
            self.prediction.cancel_queued(&self.pending);
            pending.prediction.habit_chain.discard_and_break();
            pending.prediction.clear();
            had_visible.then(|| pending.state_callback.clone()).flatten()
        };
        if let Some(callback) = callback {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
        }
    }

    pub fn invalidate_prediction_context(&self) {
        // R2: Zero disk I/O on the key path; finalized pairs are written on
        // the background worker (which observes any external clear first).
        let (finalized, callback) = {
            let mut pending = lock_ignore_poison(&self.pending);
            let had_visible = pending.prediction.has_visible_ui();
            self.prediction.cancel_queued(&self.pending);
            let pair = pending.prediction.habit_chain.finalize_and_break();
            pending.prediction.clear();
            let cb = had_visible.then(|| pending.state_callback.clone()).flatten();
            (pair, cb)
        };
        if let Some(pair) = finalized {
            self.prediction.learn_pending_habit(pair);
            self.prediction.schedule_habit_flush(true);
        }
        if let Some(callback) = callback {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
        }
    }

    /// Record that a key press was handed through to the application rather
    /// than consumed by the IME:
    /// - A modifier key alone does nothing.
    /// - Delete keys discard the held-back habit pair and clear context.
    /// - Editing/navigation/submit keys and Control/Alt/Super chords
    ///   finalize the held-back habit pair and invalidate the prediction context.
    /// - Any other key (e.g. a plain character) cancels queued and running
    ///   requests, advances the generation, drops any overlay, and breaks the
    ///   habit chain while keeping the cloud history.
    pub fn key_left_to_application(&self, keysym: u32, mask: u32) {
        if mask & RIME_RELEASE_MASK != 0 || key_policy::is_modifier_keysym(keysym) {
            return;
        }
        if Self::is_prediction_delete_key(keysym)
            && mask & (RIME_MOD_CONTROL | RIME_MOD_ALT | RIME_MOD_SUPER | RIME_MOD_HYPER | RIME_MOD_META) == 0
        {
            self.discard_prediction_after_delete();
            return;
        }
        if key_policy::clears_prediction_context_on_application_key(keysym, mask) {
            self.invalidate_prediction_context();
            return;
        }
        let (finalized, callback) = {
            let mut pending = lock_ignore_poison(&self.pending);
            let had_visible = pending.prediction.has_visible_ui();
            self.prediction.cancel_queued(&self.pending);
            let pair = pending.prediction.habit_chain.finalize_and_break();
            pending.prediction.advance();
            pending.prediction.armed = None;
            pending.prediction.overlay = None;
            let cb = had_visible.then(|| pending.state_callback.clone()).flatten();
            (pair, cb)
        };
        if let Some(pair) = finalized {
            self.prediction.learn_pending_habit(pair);
        }
        if let Some(callback) = callback {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
        }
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
