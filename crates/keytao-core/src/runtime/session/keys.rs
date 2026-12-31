use super::*;
use crate::runtime_log::Level;
use std::path::Path;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::{Duration, Instant};

impl ImeRuntimeSession {
    /// Apply empty-composition bypass and invalidate predictions when the host
    /// owns the key. Use this at the point of forwarding the key to the host.
    pub fn should_bypass_key(&self, sym: u32, mods: u32) -> bool {
        let state = self.state();
        let selection_explicit = lock_ignore_poison(&self.pending).prediction.selection_explicit;
        if !key_policy::should_bypass_empty_composition_with_selection(
            sym,
            mods,
            &state,
            selection_explicit,
        ) {
            return false;
        }
        let mut finalized_pair = None;
        let callback = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            if context.overlay.as_ref().is_some_and(|ov| {
                key_policy::prediction_list_key_action(sym, mods, ov, context.selection_explicit)
                    .is_some()
            }) || (sym == key_policy::XK_SPACE
                && rime_modifier_mask(mods) == 0
                && context.armed.is_some())
            {
                return false;
            }
            let pressed = mods & RIME_RELEASE_MASK == 0;
            let had_visible = pressed && context.has_visible_ui();
            if pressed {
                self.prediction.cancel_queued(&self.pending);
                context.record_input(Instant::now());
                context.navigated_native_candidates = false;
                context.overlay = None;
            }
            if pressed && Self::is_prediction_delete_key(sym) {
                context.habit_chain.discard_and_break();
                context.clear();
            } else if pressed
                && (Self::is_prediction_edit_key(sym)
                    || key_policy::is_enter_key(sym)
                    || key_policy::is_system_reserved_modifier(mods))
            {
                finalized_pair = context.habit_chain.finalize_and_break();
                if Self::is_prediction_edit_key(sym) {
                    context.clear();
                } else {
                    context.armed = None;
                    context.advance();
                }
            } else if pressed {
                // Small 2: Match `key_left_to_application` — bypassed non-modifier
                // keys (including Space) finalize and break the habit chain.
                if !key_policy::is_modifier_keysym(sym) {
                    finalized_pair = context.habit_chain.finalize_and_break();
                }
                context.armed = None;
                context.advance();
            }
            (had_visible && !context.has_visible_ui())
                .then(|| pending.state_callback.clone())
                .flatten()
        };
        if let Some(pair) = finalized_pair {
            self.prediction.learn_pending_habit(pair);
            self.prediction.schedule_habit_flush(true);
        }
        if let Some(callback) = callback {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
        }
        true
    }

    pub(super) fn with_package_menu<T>(
        &self,
        action: impl FnOnce(&mut switcher_model::Menu) -> T,
    ) -> Option<T> {
        let mut pending = lock_ignore_poison(&self.pending);
        if pending.package_menu.is_some()
            && self.input_policy().composing
            && engine_choice::is_enabled(&self.dirs.user)
        {
            pending.package_menu.as_mut().map(action)
        } else {
            pending.package_menu = None;
            None
        }
    }

    pub(super) fn close_package_menu(&self) {
        lock_ignore_poison(&self.pending).package_menu = None;
    }

    pub(super) fn decide_package_menu(
        &self,
        decide: impl FnOnce(&mut switcher_model::Menu) -> switcher_model::Decision,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> Option<KeyProcessResult> {
        let decision = {
            let mut pending = lock_ignore_poison(&self.pending);
            pending.package_menu.as_ref()?;
            if !self.input_policy().composing || !engine_choice::is_enabled(&self.dirs.user) {
                pending.package_menu = None;
                return None;
            }
            let decision = decide(pending.package_menu.as_mut()?);
            if decision != switcher_model::Decision::Stay {
                pending.package_menu = None;
            }
            decision
        };
        self.apply_package_decision(decision, raw_commit)
    }

    pub fn should_forward_consumed_shortcut(&self, key: u32, mask: u32) -> bool {
        let is_active_switcher = try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
            inner.engine.as_ref().is_some_and(|engine| {
                inner
                    .english_mode
                    .switcher_hotkey
                    .effective_hotkeys(engine.switcher_hotkeys())
                    .iter()
                    .any(|hotkey| hotkey.matches_switcher(key, mask))
            })
        });
        key_policy::should_forward_consumed_shortcut(key, mask)
            && !(is_active_switcher
                && engine_choice::is_enabled(&self.dirs.user)
                && !RuntimeDirs::needs_migration(&self.dirs.user))
    }

    fn has_package_hotkey(&self, keys: &[(u32, u32)]) -> bool {
        let stale = try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
            inner.ime_host
                && (inner.engine.is_none()
                    || inner.generation != PROCESS_RIME.generation.load(Ordering::SeqCst))
        });
        if stale && engine_choice::is_enabled(&self.dirs.user) {
            let _ = self.with_engine(|_| ());
        }
        try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
            inner.ime_host
                && keys.iter().any(|&(key, mask)| {
                    (key == switcher_model::OPEN_PACKAGE_MENU && rime_modifier_mask(mask) == 0)
                        || inner.engine.as_ref().is_some_and(|engine| {
                            inner
                                .english_mode
                                .switcher_hotkey
                                .effective_hotkeys(engine.switcher_hotkeys())
                                .iter()
                                .any(|hotkey| hotkey.matches_switcher(key, mask))
                        })
                })
        }) && engine_choice::is_enabled(&self.dirs.user)
    }

    /// Called on the prewarm or prediction worker, without engine locks. Frontends can post
    /// their existing reload notification to refresh candidates on the UI thread.
    pub fn set_state_callback(&self, callback: Option<Arc<dyn Fn() + Send + Sync>>) {
        lock_ignore_poison(&self.pending).state_callback = callback;
    }

    /// Inspect candidates without waiting for or rebuilding a busy engine.
    pub fn peek_state(&self) -> ImeState {
        if let Some(state) = self.with_package_menu(|menu| menu.state()) {
            return self.apply_voice_gate_to_cached_state(state);
        }
        if let Some(state) = self.prediction_state() {
            return self.apply_voice_gate_to_cached_state(state);
        }
        let state =
            self.with_engine_access_mode(false, false, false, |engine, policy, mode, _, _| {
                let mut state = engine.state();
                self.apply_mode_to_state(mode, &mut state);
                self.append_composing_prediction(engine, policy, &mut state);
                state
            });
        if state.is_none() && self.runtime_can_resume() {
            self.schedule_prewarm();
        }
        state.unwrap_or_else(ImeState::empty)
    }

    pub fn process_key_result(&self, keycode: u32, mask: u32) -> Option<KeyProcessResult> {
        self.process_keys_result(&[(keycode, mask)])
    }

    fn could_be_desktop_ai_shortcut(key: u32, mask: u32) -> bool {
        if mask & (RIME_RELEASE_MASK | (1 << 7)) != 0
            || key_policy::is_system_reserved_modifier(mask)
        {
            return false;
        }
        let mods = rime_modifier_mask(mask);
        let is_function_key = (0xffbe..=0xffd5).contains(&key);
        (mods & (RIME_MOD_CONTROL | RIME_MOD_ALT) != 0)
            || (mods == RIME_MOD_SHIFT && key == key_policy::XK_SPACE)
            || is_function_key
    }

    fn process_ai_shortcut_key(&self, key: u32, mask: u32) -> Option<KeyProcessResult> {
        if !Self::could_be_desktop_ai_shortcut(key, mask)
            || !engine_choice::is_enabled(&self.dirs.user)
        {
            return None;
        }
        if try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
            !inner.ime_host
                || inner.ai_shortcut_platform == ai_shortcuts::AiShortcutPlatform::Unsupported
        }) {
            return None;
        }
        let is_repeat = mask & RIME_REPEAT_MASK != 0;
        let disarm_mask = rime_modifier_mask(mask);
        let voice_available = self.voice_available();
        self.with_engine_access_mode(false, false, true, |engine, policy, mode, ime_host, _| {
            if !ime_host || !policy.composing {
                return None;
            }
            let matched = mode.match_desktop_shortcut(
                key,
                mask,
                engine.switcher_hotkeys(),
                voice_available,
            )?;
            let mut finalized_pair = None;
            {
                let mut pending = lock_ignore_poison(&self.pending);
                pending.armed_modifier_tap = None;
                if !is_repeat {
                    self.prediction.cancel_queued(&self.pending);
                    pending.prediction.overlay = None;
                    pending.prediction.armed = None;
                    if matched == ai_shortcuts::DesktopShortcutMatch::Voice {
                        pending.package_menu = None;
                        finalized_pair = pending.prediction.habit_chain.finalize_and_break();
                        pending.prediction.clear();
                    }
                }
            }
            if let Some(pair) = finalized_pair {
                self.prediction.learn_pending_habit(pair);
                self.prediction.schedule_habit_flush(true);
            }
            // Disarm any armed solo-Shift/modifier tap in librime / libjd /
            // inline_ascii without mutating composition or committing text.
            let _ = engine.process_key_result(key_policy::XK_VOID_SYMBOL, disarm_mask);
            let mut state = match matched {
                ai_shortcuts::DesktopShortcutMatch::Voice if !is_repeat && engine.is_composing() => {
                    let raw = engine.raw_input().filter(|raw| !raw.is_empty());
                    let mut committed_state = engine.commit_composition();
                    if engine.is_composing() {
                        let first = committed_state.committed.take();
                        committed_state = engine.commit_raw_input();
                        if let Some(mut text) = first {
                            if let Some(rest) = committed_state.committed.take() {
                                text.push_str(&rest);
                            }
                            committed_state.committed = Some(text);
                        }
                    }
                    if committed_state.committed.is_none() {
                        committed_state.committed = raw;
                    }
                    committed_state
                }
                _ => engine.state(),
            };
            mode.apply_to_state(&mut state, voice_available);
            if !is_repeat {
                match matched {
                    ai_shortcuts::DesktopShortcutMatch::Ai(action) => {
                        state.ai_action = Some(action);
                    }
                    ai_shortcuts::DesktopShortcutMatch::Voice => {
                        state.voice_toggle = true;
                    }
                }
            }
            Some(KeyProcessResult {
                state,
                accepted: true,
            })
        })
        .flatten()
    }

    fn is_composing_now(&self) -> bool {
        let Some(inner) = try_lock_ignore_poison(&self.inner) else {
            return true;
        };
        inner
            .engine
            .as_deref()
            .is_some_and(ImeBackend::is_composing)
    }

    /// Process one client batch under a single runtime/session access.
    pub fn process_keys_result(&self, keys: &[(u32, u32)]) -> Option<KeyProcessResult> {
        PROCESS_RIME.record_input_activity();
        if keys.is_empty() {
            return None;
        }
        if PROCESS_RIME.ime_host_active.load(Ordering::Relaxed) && !self.is_composing_now() {
            PROCESS_RIME.execute_pending_clear_now(&self.dirs.user, false);
        }
        if !self.input_policy().composing {
            return Some(KeyProcessResult {
                state: ImeState::empty(),
                accepted: false,
            });
        }
        if keys.len() == 1 {
            if let Some(result) = self.process_ai_shortcut_key(keys[0].0, keys[0].1) {
                return Some(result);
            }
        }
        let key_presses = keys
            .iter()
            .filter(|(_, mask)| mask & RIME_RELEASE_MASK == 0)
            .count();
        let modifier_only_presses = key_presses > 0
            && keys.iter().all(|&(key, mask)| {
                mask & RIME_RELEASE_MASK != 0 || key_policy::is_modifier_keysym(key)
            });
        self.observe_input(
            Some(key_presses),
            modifier_only_presses,
            |commits| {
                if !self.input_policy().composing {
                    Some(KeyProcessResult {
                        state: ImeState::empty(),
                        accepted: false,
                    })
                } else {
                    self.process_prediction_keys(keys, commits)
                }
            },
            |result| result.as_mut().map(|result| &mut result.state),
        )
    }

    fn runtime_can_resume(&self) -> bool {
        try_lock_ignore_poison(&PROCESS_RIME.initialized)
            .map(|initialized| initialized.as_ref() == Some(&self.dirs))
            .unwrap_or(true)
            || PROCESS_RIME.prewarm_scheduled.load(Ordering::Acquire)
    }

    pub(super) fn schedule_prewarm(&self) {
        if self.lua_reload_deferred() {
            return;
        }
        if PROCESS_RIME.prewarm_scheduled.swap(true, Ordering::AcqRel) {
            return;
        }
        let focused = self.clone();
        std::thread::spawn(move || {
            #[cfg(target_os = "macos")]
            {
                extern "C" {
                    fn pthread_set_qos_class_self_np(class: u32, priority: i32) -> i32;
                }
                const QOS_CLASS_UTILITY: u32 = 0x11;
                unsafe { pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0) };
            }
            let runtime =
                ImeRuntime::with_dirs(focused.dirs.user.clone(), focused.dirs.shared.clone());
            if let Err(error) = runtime.prewarm(Some(&focused)) {
                crate::rt_log!(Level::Info, "error", "prewarm", msg = error);
            }
        });
    }

    pub(super) fn process_keys_now(
        &self,
        keys: &[(u32, u32)],
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        if self.with_package_menu(|_| ()).is_none() && !self.has_package_hotkey(keys) {
            return self.process_native_keys(keys, commits);
        }
        if RuntimeDirs::needs_migration(&self.dirs.user) {
            self.close_package_menu();
            if keys
                .iter()
                .all(|&(key, _)| key != switcher_model::OPEN_PACKAGE_MENU)
            {
                return self.process_native_keys(keys, commits);
            }
        }
        key_batch::process_keys(keys, |key, mask| {
            let mut raw = None;
            if let Some(result) = self.process_package_key(key, mask, &mut raw) {
                commits.step(&result.state, raw);
                return result;
            }
            self.process_native_keys(&[(key, mask)], commits)
                .unwrap_or_else(|| KeyProcessResult {
                    state: self.peek_state(),
                    accepted: false,
                })
        })
    }

    fn process_package_key(
        &self,
        key: u32,
        mask: u32,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> Option<KeyProcessResult> {
        if let Some(result) = self.decide_package_menu(|menu| menu.key(key, mask), raw_commit) {
            return Some(result);
        }
        if self.has_package_hotkey(&[(key, mask)]) {
            let libjd_active = PROCESS_RIME.using_libjd();
            let opened = self.with_engine_and_mode(|engine, policy, mode, _, _| {
                let mut state = engine.state();
                if !policy.composing || state.schema_id == ".default" {
                    return None;
                }
                self.apply_mode_to_state(mode, &mut state);
                let active_schemas = engine.list_schemas();
                let active_switches = engine.active_switches();
                let menu = switcher_model::Menu::load(
                    &self.dirs.user,
                    Path::new(&self.dirs.shared),
                    state,
                    active_schemas,
                    active_switches,
                    libjd_active,
                )?;
                let state = menu.state();
                lock_ignore_poison(&self.pending).package_menu = Some(menu);
                Some(KeyProcessResult {
                    state,
                    accepted: true,
                })
            });
            if let Some(result) = opened.flatten() {
                return Some(result);
            }
        }
        (key == switcher_model::OPEN_PACKAGE_MENU).then(|| KeyProcessResult {
            state: self.peek_state(),
            accepted: false,
        })
    }

    fn apply_package_decision(
        &self,
        decision: switcher_model::Decision,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> Option<KeyProcessResult> {
        use switcher_model::Decision;
        match decision {
            Decision::Pass => return None,
            Decision::SelectActiveSchema(schema_id) => {
                let committed = self
                    .with_engine_and_policy(|engine, policy| {
                        if !policy.composing || !engine.is_composing() {
                            return None;
                        }
                        let raw = engine.raw_input().filter(|raw| !raw.is_empty());
                        let committed = engine.commit_composition().committed;
                        if committed.is_none() {
                            *raw_commit = raw.as_ref().map(|raw| 0..raw.len());
                        }
                        committed.or(raw)
                    })
                    .flatten();
                let mut state = match self.select_schema_now(&schema_id) {
                    Ok(state) => state,
                    Err(error) => {
                        crate::rt_log!(Level::Info, "error", "schema_switch", msg = error);
                        self.state()
                    }
                };
                if let Some(mut text) = committed {
                    if let Some(next) = state.committed.take() {
                        text.push_str(&next);
                    }
                    state.committed = Some(text);
                }
                return Some(KeyProcessResult {
                    state,
                    accepted: true,
                });
            }
            Decision::SwitchPackage {
                package_key,
                schema_id,
            } => {
                let mut result =
                    self.switch_package_selection(&package_key, schema_id.as_deref(), raw_commit);
                // Once the desktop menu handles a key, even a rejected switch consumes it.
                result.accepted = true;
                return Some(result);
            }
            Decision::ToggleSwitch { name, next_value } => {
                let state = self.select_switch_setting(&name, next_value);
                return Some(KeyProcessResult {
                    state: state.unwrap_or_else(|| self.state()),
                    accepted: true,
                });
            }
            Decision::Close | Decision::Stay => {}
        }
        Some(KeyProcessResult {
            state: self.state(),
            accepted: true,
        })
    }

    pub(super) fn switch_package_selection(
        &self,
        package_key: &str,
        schema_id: Option<&str>,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> KeyProcessResult {
        let runtime = ImeRuntime::with_dirs(&self.dirs.user, &self.dirs.shared).with_ime_host();
        #[cfg(windows)]
        let runtime = if lock_ignore_poison(&self.inner).libjd_server {
            runtime.with_libjd_server()
        } else {
            runtime
        };
        let mut committed = None;
        let switched = runtime.switch_package_from_ime(package_key, schema_id, || {
            committed = self
                .with_engine_and_policy(|engine, policy| {
                    if !policy.composing {
                        return None;
                    }
                    let raw = engine.raw_input().filter(|raw| !raw.is_empty());
                    let committed = engine.commit_composition().committed;
                    if committed.is_none() {
                        *raw_commit = raw.as_ref().map(|raw| 0..raw.len());
                    }
                    committed.or(raw)
                })
                .flatten();
        });
        let accepted = switched.is_ok();
        let mut state = match switched {
            Ok(()) => match schema_id {
                Some(id)
                    if !PROCESS_RIME.using_libjd()
                        && self.current_schema().as_ref().map(|s| s.id.as_str()) != Some(id) =>
                {
                    self.select_schema_now(id).unwrap_or_else(|_| self.state())
                }
                _ => self.state(),
            },
            Err(error) => {
                crate::rt_log!(Level::Info, "error", "package_switch", msg = error);
                self.state()
            }
        };
        if let Some(mut text) = committed {
            if let Some(native) = state.committed.take() {
                text.push_str(&native);
            }
            state.committed = Some(text);
        }
        KeyProcessResult { state, accepted }
    }

    fn process_native_keys(
        &self,
        keys: &[(u32, u32)],
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        // Reading the policy and handling the key happen in one critical
        // section: a context that turns sensitive between the two would
        // otherwise still hand this key to librime.
        let caps = keys
            .iter()
            .any(|&(keycode, mask)| keycode == 0xffe5 && mask & RIME_RELEASE_MASK == 0);
        if caps {
            // Physical Caps Lock supersedes a host's context-only language override.
            self.context_ascii_mode.store(0, Ordering::Release);
        }
        self.with_engine_access_mode(!caps, caps, true, |engine, _, mode, ime_host, input| {
            key_batch::process_keys(keys, |keycode, mask| {
                use key_policy::{CandidateArrowAction, XK_DOWN, XK_LEFT, XK_RIGHT};
                let navigation = mask & !RIME_MOD_LOCK == 0
                    && (matches!(keycode, XK_LEFT | XK_RIGHT | XK_DOWN)
                        || matches!(
                            CandidateArrowAction::from_keycode(keycode),
                            Some(
                                CandidateArrowAction::PreviousCandidate
                                    | CandidateArrowAction::NextCandidate
                            )
                        ));
                let previous = navigation.then(|| engine.state());
                let mut raw = None;
                let result =
                    self.process_native_key(engine, mode, ime_host, input, keycode, mask, &mut raw);
                if mask & RIME_RELEASE_MASK == 0 {
                    commits.navigated_native_candidates = previous.is_some_and(|state| {
                        state.page == result.state.page
                            && state.highlighted_candidate_index
                                != result.state.highlighted_candidate_index
                    });
                }
                commits.step(&result.state, raw);
                if !result.accepted
                    && result.state.preedit.is_empty()
                    && result.state.candidates.is_empty()
                    && mask & RIME_RELEASE_MASK == 0
                {
                    if Self::is_prediction_delete_key(keycode) {
                        commits.edited_at = Some(commits.bytes);
                        commits.deleted = true;
                    } else if Self::is_prediction_edit_key(keycode) {
                        commits.edited_at = Some(commits.bytes);
                    } else if key_policy::is_enter_key(keycode) {
                        commits.break_habit_chain = true;
                    }
                }
                result
            })
        })
        .flatten()
    }

    fn process_native_key(
        &self,
        engine: &dyn ImeBackend,
        mode: &mut english_mode::EnglishModeController,
        ime_host: bool,
        input: Option<&global_input::InputState>,
        keycode: u32,
        mask: u32,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> KeyProcessResult {
        // TSF may pass an unshifted accept name from a declared binding.
        let (keycode, mask) =
            if cfg!(windows) && mask != 0 && engine.has_declared_shortcut(keycode, mask) {
                (keycode, mask)
            } else {
                key_policy::normalize_key_for_modifiers(keycode, mask)
            };
        let mask = rime_modifier_mask(mask) | (mask & RIME_MOD_LOCK);
        let (policy, clear_composition) = self.policy.take_for_engine();
        if clear_composition {
            engine.discard_composition();
        }
        if policy.composing {
            if cfg!(not(any(target_os = "android", target_os = "ios")))
                && !mode.switch_key.is_schema()
            {
                if let Some(mut intercepted) = self.intercept_custom_english_switch_key(
                    engine, mode, keycode, mask, ime_host, input,
                ) {
                    self.apply_mode_to_state(mode, &mut intercepted.state);
                    return intercepted;
                }
            }
            if cfg!(not(any(target_os = "android", target_os = "ios")))
                && !mode.switcher_hotkey.is_schema()
                && engine
                    .switcher_hotkeys()
                    .iter()
                    .any(|hotkey| hotkey.matches_switcher(keycode, mask))
            {
                // Suppress librime's built-in `.default` switcher menu when the
                // user disabled or overrode the switcher hotkey in KeyTao settings
                // without redeploying `default.custom.yaml`.
                let mut state = engine.state();
                self.apply_mode_to_state(mode, &mut state);
                return KeyProcessResult {
                    state,
                    accepted: false,
                };
            }
            let desktop_dictionary = cfg!(not(any(target_os = "android", target_os = "ios")))
                && mode.mode == english_mode::EnglishMode::Schema
                && keycode != 0xffe5;
            if desktop_dictionary
                && matches!(keycode, 0xffe1 | 0xffe2)
                && rime_modifier_mask(mask) & !(RIME_MOD_SHIFT | RIME_RELEASE_MASK) == 0
                && mode.is_english(engine)
                && mode
                    .chinese_schema()
                    .is_some_and(|schema| engine.shift_switch_disabled(schema, keycode))
            {
                return KeyProcessResult {
                    state: engine.state(),
                    accepted: false,
                };
            }
            if keycode == key_policy::XK_KP_DECIMAL && mask & !(RIME_MOD_LOCK | RIME_MOD_SHIFT) == 0
            {
                let current = engine.state();
                if current.preedit.is_empty() && current.candidates.is_empty() {
                    return KeyProcessResult {
                        state: current,
                        accepted: false,
                    };
                }
                let raw = engine.raw_input().filter(|raw| !raw.is_empty());
                let mut committed_state = engine.commit_composition();
                if committed_state.committed.is_none() {
                    *raw_commit = raw.as_ref().map(|raw| 0..raw.len());
                }
                let mut text = committed_state.committed.take().or(raw).unwrap_or_default();
                text.push('.');
                committed_state.committed = Some(text);
                self.apply_mode_to_state(mode, &mut committed_state);
                return KeyProcessResult {
                    state: committed_state,
                    accepted: true,
                };
            }
            let before = input
                .map(|state| state.ascii_mode)
                .unwrap_or_else(|| engine.is_ascii_mode());
            let mut result = if mask & !RIME_MOD_LOCK == 0 {
                key_policy::CandidateArrowAction::from_keycode(keycode)
                    .map(|action| {
                        use key_policy::CandidateArrowAction::*;
                        let state = engine.state();
                        let Some(index) = key_policy::highlighted_candidate_index(&state) else {
                            return KeyProcessResult {
                                state,
                                accepted: false,
                            };
                        };
                        let state = match action {
                            PreviousCandidate if index > 0 => {
                                engine.highlight_candidate_on_page(index - 1)
                            }
                            NextCandidate if index + 1 < state.candidates.len() => {
                                engine.highlight_candidate_on_page(index + 1)
                            }
                            PreviousCandidate | NextCandidate
                                if (action == PreviousCandidate && state.page > 0)
                                    || (action == NextCandidate && !state.is_last_page) =>
                            {
                                let backward = action == PreviousCandidate;
                                let page = engine.change_page(backward);
                                let target = if backward {
                                    page.candidates.len().saturating_sub(1)
                                } else {
                                    0
                                };
                                // Native paging may preserve the page-local offset.
                                if page.page != state.page
                                    && page.committed.is_none()
                                    && !page.candidates.is_empty()
                                    && page.highlighted_candidate_index != target
                                {
                                    engine.highlight_candidate_on_page(target)
                                } else {
                                    page
                                }
                            }
                            PreviousPage if state.page > 0 => engine.change_page(true),
                            NextPage if !state.is_last_page => engine.change_page(false),
                            _ => state,
                        };
                        KeyProcessResult {
                            state,
                            accepted: true,
                        }
                    })
                    .unwrap_or_else(|| {
                        let (result, raw) = engine.process_key_result_with_raw(keycode, mask);
                        *raw_commit = raw;
                        result
                    })
            } else {
                let (result, raw) = engine.process_key_result_with_raw(keycode, mask);
                *raw_commit = raw;
                result
            };
            if before != result.state.ascii_mode {
                self.context_ascii_mode.store(0, Ordering::Release);
            }
            // Mobile keyboards already select schemas themselves. Desktop
            // ascii_composer toggles become dictionary-mode switches only
            // when the user explicitly selected the schema preference.
            if desktop_dictionary {
                if let Err(error) = mode.reconcile_ascii_toggle(engine, before, &mut result) {
                    crate::rt_log!(Level::Info, "error", "english_mode_switch", msg = error);
                }
            }
            if !mode.take_restored_snapshot() {
                if let Err(error) =
                    self.apply_reset_switch_request(engine, ime_host, input, &mut result.state)
                {
                    crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
                }
            }
            self.apply_mode_to_state(mode, &mut result.state);
            result
        } else {
            // A sensitive context never reaches librime: no composition, no
            // candidates and nothing for the user dictionary to learn.
            let mut state = engine.state();
            self.apply_mode_to_state(mode, &mut state);
            KeyProcessResult {
                state,
                accepted: false,
            }
        }
    }

    fn trigger_custom_english_toggle(
        &self,
        engine: &dyn ImeBackend,
        mode: &mut english_mode::EnglishModeController,
        target_english: bool,
        accepted: bool,
        show_hint: bool,
        ime_host: bool,
        input: Option<&global_input::InputState>,
    ) -> KeyProcessResult {
        self.context_ascii_mode.store(0, Ordering::Release);
        let committed = if engine.is_composing() {
            engine.commit_composition().committed
        } else {
            None
        };
        let mut state = match mode.switch(engine, target_english) {
            Ok(state) => state,
            Err(error) => {
                crate::rt_log!(Level::Info, "error", "english_mode_switch", msg = error);
                engine.set_ascii_mode(target_english)
            }
        };
        if let Some(prefix) = committed {
            state.committed = Some(format!("{prefix}{}", state.committed.unwrap_or_default()));
        }
        if !mode.take_restored_snapshot() {
            if let Err(error) =
                self.apply_reset_switch_request(engine, ime_host, input, &mut state)
            {
                crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
            }
        }
        if show_hint {
            state.switch_hint = Some(if state.is_english_mode() {
                "英".into()
            } else {
                "中".into()
            });
        }
        KeyProcessResult { state, accepted }
    }

    fn intercept_custom_english_switch_key(
        &self,
        engine: &dyn ImeBackend,
        mode: &mut english_mode::EnglishModeController,
        keycode: u32,
        mask: u32,
        ime_host: bool,
        input: Option<&global_input::InputState>,
    ) -> Option<KeyProcessResult> {
        let own_modifier = match keycode {
            0xffe1 | 0xffe2 => Some(RIME_MOD_SHIFT),
            0xffe3 | 0xffe4 => Some(RIME_MOD_CONTROL),
            0xffe9 | 0xffea => Some(RIME_MOD_ALT),
            _ => None,
        };
        if let Some(own_modifier) = own_modifier {
            let other = rime_modifier_mask(mask) & !(own_modifier | RIME_RELEASE_MASK);
            let mut pending = lock_ignore_poison(&self.pending);
            if mask & RIME_RELEASE_MASK == 0 {
                pending.armed_modifier_tap = (other == 0).then_some((keycode, Instant::now()));
                return Some(KeyProcessResult {
                    state: engine.state(),
                    accepted: false,
                });
            }
            let armed = pending.armed_modifier_tap.take();
            drop(pending);
            if other == 0
                && armed.is_some_and(|(key, started)| {
                    key == keycode && started.elapsed() < Duration::from_millis(500)
                })
                && mode.switch_key.matches_modifier_tap(keycode)
            {
                let target_english = !mode.is_english(engine);
                return Some(self.trigger_custom_english_toggle(
                    engine,
                    mode,
                    target_english,
                    true,
                    false,
                    ime_host,
                    input,
                ));
            }
            return Some(KeyProcessResult {
                state: engine.state(),
                accepted: false,
            });
        }

        if keycode == 0xffe5 {
            lock_ignore_poison(&self.pending).armed_modifier_tap = None;
            if mask & RIME_RELEASE_MASK == 0 && mode.switch_key.matches_caps_lock() {
                let target_english = mask & RIME_MOD_LOCK == 0;
                return Some(self.trigger_custom_english_toggle(
                    engine,
                    mode,
                    target_english,
                    false,
                    false,
                    ime_host,
                    input,
                ));
            }
            return Some(KeyProcessResult {
                state: engine.state(),
                accepted: false,
            });
        }

        if mask & RIME_RELEASE_MASK == 0 {
            lock_ignore_poison(&self.pending).armed_modifier_tap = None;
        }
        if mode.switch_key.matches_shortcut(keycode, mask) {
            let target_english = !mode.is_english(engine);
            return Some(self.trigger_custom_english_toggle(
                engine,
                mode,
                target_english,
                true,
                true,
                ime_host,
                input,
            ));
        }
        None
    }

    /// `Return` handling shared by every frontend, see [`RimeBackend::process_enter`].
    pub fn process_enter(&self) -> Option<KeyProcessResult> {
        PROCESS_RIME.record_input_activity();
        self.observe(
            |commits| {
                commits.had_enter_press = true;
                if let Some(result) = self.process_prediction_key(key_policy::XK_RETURN, 0, commits)
                {
                    return Some(result);
                }
                self.dismiss_prediction();
                let result = self
                    .process_composing_cloud_key(key_policy::XK_RETURN, 0, commits)
                    .or_else(|| self.process_enter_now(commits));
                if result.as_ref().is_some_and(|r| {
                    !r.accepted && r.state.preedit.is_empty() && r.state.candidates.is_empty()
                }) {
                    commits.break_habit_chain = true;
                }
                result
            },
            |result| result.as_mut().map(|result| &mut result.state),
        )
    }

    fn process_enter_now(&self, commits: &mut PredictionCommits) -> Option<KeyProcessResult> {
        if !self.input_policy().composing {
            return Some(KeyProcessResult {
                state: ImeState::empty(),
                accepted: false,
            });
        }
        let mut raw = None;
        if let Some(result) = self.process_package_key(key_policy::XK_RETURN, 0, &mut raw) {
            commits.step(&result.state, raw);
            return Some(result);
        }
        self.with_engine_access_mode(
            true,
            false,
            true,
            |engine, policy, mode, ime_host, before| {
                let mut result = if policy.composing {
                    let (mut result, raw) = engine.process_enter_with_raw();
                    if let Err(error) =
                        self.apply_reset_switch_request(engine, ime_host, before, &mut result.state)
                    {
                        crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
                    }
                    commits.step(&result.state, raw);
                    result
                } else {
                    KeyProcessResult {
                        state: engine.state(),
                        accepted: false,
                    }
                };
                self.apply_mode_to_state(mode, &mut result.state);
                result
            },
        )
    }

    /// What the current input context allows.
    pub fn input_policy(&self) -> InputContextPolicy {
        self.policy.current()
    }

    /// Declare what the current input context allows, e.g. on focus change.
    ///
    /// Turning composing off discards whatever was being composed, so the
    /// returned state is the one the frontend has to apply. A busy engine
    /// defers the discard, but records the policy immediately; later keys
    /// cannot pass the sensitive-context check using an older policy.
    ///
    /// The policy is recorded even when no engine can be built, otherwise a
    /// context that turned sensitive while librime was down would come back as
    /// a composing one.
    pub fn set_input_policy(&self, policy: InputContextPolicy) -> Option<ImeState> {
        // M3/M4: Compare store with file when an input field gets focus or the
        // keyboard is shown (off the key path). If another process cleared the
        // file, discard any held-back pair and clear any active overlay.
        let externally_cleared = self.prediction.sync_habits_now();
        PROCESS_RIME.execute_pending_clear_now(&self.dirs.user, false);
        let mut finalized_pair = None;
        {
            let mut pending = lock_ignore_poison(&self.pending);
            if externally_cleared {
                self.prediction.cancel_queued(&self.pending);
                pending.prediction.habit_chain.discard_and_break();
                pending.prediction.clear();
            } else if self.input_policy() != policy {
                self.prediction.cancel_queued(&self.pending);
                finalized_pair = pending.prediction.habit_chain.finalize_and_break();
                pending.prediction.clear();
            }
            self.policy.set(policy);
        }
        if let Some(pair) = finalized_pair {
            self.prediction.learn_pending_habit(pair);
            self.prediction.schedule_habit_flush(true);
        }
        if !policy.composing {
            self.close_package_menu();
        } else if let Some(state) = self
            .with_package_menu(|menu| menu.state())
            .or_else(|| self.prediction_state())
        {
            return Some(self.apply_voice_gate_to_cached_state(state));
        }
        self.with_engine_access_mode(false, false, false, |engine, policy, mode, _, _| {
            let mut state = if !policy.composing {
                engine.clear_composition()
            } else {
                engine.state()
            };
            self.apply_mode_to_state(mode, &mut state);
            state
        })
    }
}
