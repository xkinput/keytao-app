use super::*;
use crate::runtime_log::Level;
use std::path::Path;
use std::sync::atomic::Ordering;
use std::sync::Mutex;
use std::time::Instant;

impl ImeRuntimeSession {
    /// Run `action` on an engine that matches the current generation,
    /// rebuilding it first when a reload invalidated the previous one.
    /// Lock order: reload barrier → session → librime.
    pub(crate) fn with_engine<T>(&self, action: impl FnOnce(&dyn ImeBackend) -> T) -> Option<T> {
        self.with_engine_and_policy(|engine, _| action(engine))
    }

    pub(super) fn with_input_change(
        &self,
        action: impl FnOnce(&dyn ImeBackend) -> ImeState,
    ) -> Option<ImeState> {
        self.close_package_menu();
        self.with_engine_and_mode(|engine, _, mode, _, _| {
            let mut state = action(engine);
            mode.apply_to_state(&mut state);
            state
        })
    }

    /// Same as [`ImeRuntimeSession::with_engine`], but the action also sees the
    /// input context policy, so that policy checks and the librime call they
    /// guard cannot be split by another thread.
    pub(super) fn with_engine_and_policy<T>(
        &self,
        action: impl FnOnce(&dyn ImeBackend, InputContextPolicy) -> T,
    ) -> Option<T> {
        self.with_engine_access(false, false, |engine, policy, _, _, _| {
            action(engine, policy)
        })
    }

    pub(super) fn with_engine_and_mode<T>(
        &self,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        self.with_engine_access(true, false, action)
    }

    pub(crate) fn with_engine_access<T>(
        &self,
        publish: bool,
        invalidate_peers: bool,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        self.with_engine_access_mode(publish, invalidate_peers, true, action)
    }

    pub(super) fn with_engine_access_mode<T>(
        &self,
        publish: bool,
        invalidate_peers: bool,
        rebuild: bool,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        #[cfg(all(
            test,
            any(target_os = "windows", target_os = "macos", target_os = "linux")
        ))]
        if !runtime_access_tests::allow_engine_access() {
            return None;
        }
        // Wait before taking any lock needed by the builder.
        // Keep the loaded schema usable while another process compiles its replacement.
        let use_loaded_schema = deployment_state::cached_deployment_in_progress(&self.dirs.user)
            && try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
                inner.engine.is_some()
                    && inner.generation == PROCESS_RIME.generation.load(Ordering::SeqCst)
            });
        let _build = if rebuild && !use_loaded_schema {
            Some(PROCESS_RIME.build.acquire()?)
        } else {
            None
        };
        let ime_host = try_lock_ignore_poison(&self.inner)?.ime_host && !PROCESS_RIME.using_libjd();
        let pending_lua = !rebuild && ime_host && self.lua_reload_needed();
        let lua_ready = !ime_host
            || if rebuild {
                self.try_finish_lua_reload()
            } else {
                !deployment_state::cached_deployment_in_progress(&self.dirs.user)
                    && !self.lua_reload_deferred()
                    && (!pending_lua || self.try_finish_lua_reload_mode(false))
            };
        if pending_lua && !lua_ready {
            self.schedule_prewarm();
            return None;
        }
        let result =
            self.with_engine_access_inner(publish, invalidate_peers, lua_ready, rebuild, action);
        // F4 and mobile selection publish while holding session locks.
        if ime_host && rebuild {
            self.try_finish_lua_reload();
        }
        result
    }

    fn lua_reload_needed(&self) -> bool {
        if deployment_state::cached_deployment_in_progress(&self.dirs.user)
            || self.lua_reload_deferred()
            || rime::loaded_schema_root(&self.dirs.user) != self.dirs.user
        {
            return false;
        }
        rime_lua::RELOAD_PENDING.load(Ordering::Acquire)
            || schema_switch_request::pending_for_process(&self.dirs.user)
                .ok()
                .flatten()
                .is_some_and(|request| request.schema_id.is_some())
            || !rime::loaded_lua_is_current(&self.dirs.user)
    }

    pub(super) fn lua_reload_deferred(&self) -> bool {
        if PROCESS_RIME.using_libjd() {
            return false;
        }
        lock_ignore_poison(&PROCESS_RIME.lua_retry_after)
            .as_ref()
            .is_some_and(|(root, after)| root == &self.dirs.user && Instant::now() < *after)
    }

    pub(crate) fn try_finish_lua_reload(&self) -> bool {
        self.try_finish_lua_reload_mode(true)
    }

    fn try_finish_lua_reload_mode(&self, reinitialize: bool) -> bool {
        if deployment_state::cached_deployment_in_progress(&self.dirs.user) {
            return false;
        }
        let Some(initialized) = try_lock_ignore_poison(&PROCESS_RIME.initialized) else {
            return false;
        };
        if initialized.as_ref() != Some(&self.dirs) {
            return false;
        }
        if PROCESS_RIME.using_libjd() {
            return true;
        }
        if rime::loaded_schema_root(&self.dirs.user) != self.dirs.user {
            return true;
        }
        drop(initialized);
        if lock_ignore_poison(&PROCESS_RIME.lua_retry_after)
            .as_ref()
            .is_some_and(|(root, after)| root == &self.dirs.user && Instant::now() < *after)
        {
            return false;
        }
        let result =
            schema_switch_request::pending_for_process(&self.dirs.user).and_then(|request| {
                self.finish_lua_reload(request.and_then(|r| r.schema_id).as_deref(), reinitialize)
            });
        match result {
            Ok(()) => {
                let ready = !rime_lua::RELOAD_PENDING.load(Ordering::Acquire);
                if ready {
                    *lock_ignore_poison(&PROCESS_RIME.lua_retry_after) = None;
                }
                ready
            }
            Err(error) => {
                if reinitialize
                    && try_lock_ignore_poison(&PROCESS_RIME.initialized)
                        .is_some_and(|initialized| initialized.as_ref() == Some(&self.dirs))
                {
                    defer_rime_lua_reload(&self.dirs.user, &error);
                }
                false
            }
        }
    }

    fn finish_lua_reload(&self, requested: Option<&str>, reinitialize: bool) -> Result<(), String> {
        let mut initialized =
            try_lock_ignore_poison(&PROCESS_RIME.initialized).ok_or("Rime is busy")?;
        if initialized.as_ref() != Some(&self.dirs) {
            return Err("Rime session belongs to another user directory".into());
        }
        if requested.is_none()
            && !rime_lua::RELOAD_PENDING.load(Ordering::Acquire)
            && rime::loaded_lua_is_current(&self.dirs.user)
        {
            return Ok(());
        }
        let _barrier = PROCESS_RIME
            .reload_barrier
            .try_write()
            .map_err(|_| "Rime is busy")?;
        if deployment_in_progress(&self.dirs.user) {
            return Err("Rime deployment is busy".into());
        }
        let retry = lock_ignore_poison(&rime_lua::SAVE_RETRY).clone();
        let retry = retry.filter(|(root, _)| root == &self.dirs.user);
        let save_error = retry.as_ref().and_then(|(root, id)| {
            match persist_selected_schema(root, id).and_then(|()| write_current_schema(root, id)) {
                Ok(()) => {
                    *lock_ignore_poison(&rime_lua::SAVE_RETRY) = None;
                    None
                }
                Err(error) => Some(error),
            }
        });
        let requested = if save_error.is_some() {
            retry.as_ref().map(|(_, id)| id.as_str())
        } else {
            requested
        };
        match requested {
            Some(id) => {
                rime_lua::select(&self.dirs.user, id)?;
            }
            None => regenerate_active_rime_lua(&self.dirs.user)?,
        }
        if !rime::loaded_lua_is_current(&self.dirs.user) {
            if !reinitialize {
                return Err("Rime Lua reload requires background rebuilding".into());
            }
            PROCESS_RIME.drop_live_engines();
            let result = rime::reinitialize_rime(
                self.dirs.user.to_string_lossy().into_owned(),
                self.dirs.shared.clone(),
            );
            PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
            *initialized = result.is_ok().then(|| self.dirs.clone());
            result?;
            if save_error.is_none() {
                PROCESS_RIME.apply_pending_switch_request(&self.dirs.user)?;
            }
        }
        // Consume under the directory lock and write barrier, excluding publishers.
        if let Some(error) = save_error {
            defer_rime_lua_reload(&self.dirs.user, &error);
        } else {
            rime_lua::RELOAD_PENDING.store(false, Ordering::Release);
        }
        Ok(())
    }

    fn with_engine_access_inner<T>(
        &self,
        publish: bool,
        invalidate_peers: bool,
        lua_ready: bool,
        rebuild: bool,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        // A surviving session must not rebuild against another runtime's
        // deployment. Take locks in the same order as initialization, and keep
        // the read barrier pinned before releasing the directory check.
        let initialized = try_lock_ignore_poison(&PROCESS_RIME.initialized)?;
        if initialized.as_ref() != Some(&self.dirs) {
            return None;
        }
        let libjd = PROCESS_RIME.using_libjd();
        let schema_root = PROCESS_RIME.schema_root(&self.dirs.user);
        if !libjd
            && lua_ready
            && self
                .inner
                .try_lock()
                .ok()
                .is_some_and(|inner| inner.ime_host)
            && schema_switch_request::pending_for_process(&schema_root)
                .ok()
                .flatten()
                .is_some()
        {
            if let Ok(_barrier) = PROCESS_RIME.reload_barrier.try_write() {
                if !rebuild {
                    let generation = PROCESS_RIME.generation.load(Ordering::SeqCst);
                    let sessions = try_lock_ignore_poison(&PROCESS_RIME.sessions)?;
                    let current = sessions
                        .iter()
                        .filter_map(|session| session.inner.upgrade())
                        .all(|session| {
                            try_lock_ignore_poison(&session).is_some_and(|inner| {
                                inner.user_data_dir != self.dirs.user
                                    || (inner.generation == generation && inner.engine.is_some())
                            })
                        });
                    if !current {
                        self.schedule_prewarm();
                        return None;
                    }
                }
                let _rime = rime::try_rime_api_lock()?;
                PROCESS_RIME
                    .apply_pending_switch_request(&self.dirs.user)
                    .ok()?;
            }
        }
        // Builds have already been awaited without holding runtime locks.
        let _barrier = try_read_ignore_poison(&PROCESS_RIME.reload_barrier)?;
        drop(initialized);
        let mut inner = try_lock_ignore_poison(&self.inner)?;
        let _rime = if libjd {
            None
        } else {
            Some(rime::try_rime_api_lock()?)
        };
        if !rebuild
            && (inner.engine.is_none()
                || inner.generation != PROCESS_RIME.generation.load(Ordering::SeqCst))
        {
            return None;
        }
        self.refresh_if_needed(&mut inner).ok()?;
        #[cfg(any(target_os = "android", target_os = "ios"))]
        if let Some(id) = inner.pending_schema_id.clone() {
            let engine = inner.engine.as_deref()?;
            if !engine.is_composing() {
                engine.select_schema(&id).ok()?;
                engine.apply_reset_switch_request(&schema_root).ok()?;
                publish_current_schema(&schema_root, &id);
                inner.pending_schema_id = None;
            }
        }
        let ime_host = inner.ime_host;
        let (policy, clear_composition) = self.policy.take_for_engine();
        let ImeRuntimeSessionInner {
            engine,
            english_mode,
            applied_input_version,
            last_input_state,
            #[cfg(any(target_os = "android", target_os = "ios"))]
            pending_schema_id,
            ..
        } = &mut *inner;
        let engine = engine.as_deref()?;
        let first_input = last_input_state.is_none();
        if clear_composition {
            engine.discard_composition();
        }
        let context_ascii_mode = self.context_ascii_mode.load(Ordering::Acquire);
        if context_ascii_mode != 0 {
            engine.apply_ascii_mode(context_ascii_mode == 2);
        }
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        if ime_host {
            let mut global = lock_ignore_poison(&PROCESS_RIME.global_input);
            let global =
                global_input::GlobalInput::get(&mut global, engine, &self.dirs.user, &schema_root);
            if policy.composing && context_ascii_mode == 0 {
                if *applied_input_version != global.version && !engine.is_composing() {
                    global.apply(engine, &schema_root).ok()?;
                    *applied_input_version = global.version;
                }
                let live_before = publish.then(|| global_input::InputState::read(engine));
                let was_switcher = live_before
                    .as_ref()
                    .is_some_and(global_input::InputState::is_switcher);
                let before = live_before.and_then(|state| {
                    if state.is_switcher() {
                        last_input_state.clone()
                    } else {
                        Some(state)
                    }
                });
                if let Some(before) = &before {
                    *last_input_state = Some(before.clone());
                }
                let result = action(
                    engine,
                    policy,
                    &mut global.english_mode,
                    ime_host,
                    before.as_ref(),
                );
                if let Some(before) = before {
                    let after = global_input::InputState::read(engine);
                    if was_switcher
                        && !after.is_switcher()
                        && before.schema_id == after.schema_id
                        && policy.learning
                        && !libjd
                    {
                        let changed_options: Vec<(String, bool)> = after
                            .options
                            .iter()
                            .filter(|(name, enabled)| before.options.get(*name) != Some(*enabled))
                            .map(|(name, enabled)| (name.clone(), *enabled))
                            .collect();
                        if !changed_options.is_empty() {
                            let _ = schema_switch_request::record_panel_options(
                                &schema_root,
                                &changed_options,
                                |name| after.options.get(name).copied(),
                            );
                        }
                    }
                    let changed = global.publish(&before, &after);
                    if changed {
                        global.live_publishable = policy == InputContextPolicy::default();
                    }
                    if (changed || first_input)
                        && policy == InputContextPolicy::default()
                        && global.live_publishable
                        && !libjd
                    {
                        PROCESS_RIME.publish_live_switches(
                            &self.dirs.user,
                            &schema_root,
                            global.state(),
                        );
                    }
                    if !after.is_switcher() {
                        *last_input_state = Some(after.clone());
                    }
                    if global.matches(&after) {
                        *applied_input_version = global.version;
                    }
                } else if invalidate_peers {
                    // Caps Lock's ASCII state belongs to this composer's internal toggle.
                    // Invalidate peers without turning it into a global language preference.
                    global.version += 1;
                    *applied_input_version = global.version;
                }
                return Some(result);
            }
            *applied_input_version = 0;
        }
        #[cfg(any(target_os = "android", target_os = "ios"))]
        let _ = (publish, invalidate_peers, applied_input_version);
        let before = (ime_host && publish)
            .then(|| global_input::InputState::read(engine))
            .and_then(|state| {
                if state.is_switcher() {
                    last_input_state.clone()
                } else {
                    Some(state)
                }
            });
        if let Some(before) = &before {
            *last_input_state = Some(before.clone());
        }
        let result = action(engine, policy, english_mode, ime_host, before.as_ref());
        #[cfg(any(target_os = "android", target_os = "ios"))]
        if let Some(before) = before {
            let after = global_input::InputState::read(engine);
            if !after.is_switcher() {
                if before.schema_id != after.schema_id {
                    *pending_schema_id = None;
                    publish_current_schema(&schema_root, &after.schema_id);
                }
                if policy == InputContextPolicy::default()
                    && context_ascii_mode == 0
                    && !libjd
                    && (first_input || before != after)
                {
                    PROCESS_RIME.publish_live_switches(&self.dirs.user, &schema_root, &after);
                }
                *last_input_state = Some(after);
            }
        }
        Some(result)
    }

    fn refresh_if_needed(&self, inner: &mut ImeRuntimeSessionInner) -> Result<(), String> {
        let publish_live = self.policy.current() == InputContextPolicy::default()
            && self.context_ascii_mode.load(Ordering::Acquire) == 0;
        Self::rebuild_engine(inner, &self.dirs.user, &self.pending, publish_live)
    }

    pub(crate) fn rebuild_engine(
        inner: &mut ImeRuntimeSessionInner,
        root: &Path,
        pending: &Mutex<PendingRuntimeInput>,
        publish_live: bool,
    ) -> Result<(), String> {
        let current = PROCESS_RIME.generation.load(Ordering::SeqCst);
        if inner.generation == current && inner.engine.is_some() {
            return Ok(());
        }
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let result = (|| {
            // Drop the previous engine before creating the replacement: librime
            // hands a new session the cached config and dictionaries as long as any
            // other session still references them.
            inner.usable = None;
            if let Some(engine) = inner.engine.take() {
                inner.carried_ascii_mode = Some(engine.is_ascii_mode());
                inner.carried_english_mode = Some(inner.english_mode.is_english(engine.as_ref()));
            }
            let engine = PROCESS_RIME.create_backend(root)?;
            let schema_root = PROCESS_RIME.schema_root(root);
            let mode = english_mode::read_english_mode(root);
            let switch_key = english_mode::read_english_switch_key(root);
            let switcher_hotkey = switcher_model::read_switcher_hotkey(root);
            let ai_shortcuts =
                ai_shortcuts::read_ai_shortcuts_for_platform(root, inner.ai_shortcut_platform);
            let settings = PredictionSettings::read(root);
            {
                let mut pending = lock_ignore_poison(pending);
                if pending.prediction.settings != settings {
                    pending.prediction.clear();
                    pending.prediction.settings = settings;
                }
            }
            let schema_english =
                ai_shortcuts::read_schema_english_switch_shortcuts(&schema_root);
            let schemas = engine.list_schemas();
            inner.english_mode.configure_with_keys(
                mode,
                switch_key.clone(),
                switcher_hotkey.clone(),
                ai_shortcuts.clone(),
                schema_english.clone(),
                schemas.clone(),
            );
            #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
            let can_publish_live = if inner.ime_host {
                let mut global = lock_ignore_poison(&PROCESS_RIME.global_input);
                let global = global_input::GlobalInput::get(
                    &mut global,
                    engine.as_ref(),
                    root,
                    &schema_root,
                );
                global.english_mode.configure_with_keys(
                    mode,
                    switch_key,
                    switcher_hotkey,
                    ai_shortcuts,
                    schema_english,
                    schemas,
                );
                global.apply(engine.as_ref(), &schema_root)?;
                inner.carried_ascii_mode = None;
                inner.carried_english_mode = None;
                publish_live && global.live_publishable
            } else {
                false
            };
            #[cfg(any(target_os = "android", target_os = "ios"))]
            let can_publish_live = inner.ime_host && publish_live;
            // Restore live language state before applying any new app request.
            let carried_ascii = inner.carried_ascii_mode.take();
            if let Some(ascii_mode) = carried_ascii {
                engine.apply_ascii_mode(ascii_mode);
            }
            if cfg!(not(any(target_os = "android", target_os = "ios"))) {
                if let Some(english) = inner.carried_english_mode.take() {
                    if let Err(error) = inner.english_mode.restore(engine.as_ref(), english) {
                        // A removed or broken optional dictionary must not
                        // prevent the rebuilt session from accepting input.
                        engine.apply_ascii_mode(english);
                        crate::rt_log!(Level::Info, "error", "english_mode_restore", msg = error);
                    }
                }
            }
            if inner.ime_host {
                engine.apply_reset_switch_request(&schema_root)?;
            }
            #[cfg(any(target_os = "android", target_os = "ios"))]
            if carried_ascii.is_none() {
                engine.apply_ascii_mode(false);
            }
            if can_publish_live && !PROCESS_RIME.using_libjd() {
                let live = global_input::InputState::read(engine.as_ref());
                PROCESS_RIME.publish_live_switches(root, &schema_root, &live);
            }
            inner.engine = Some(engine);
            inner.generation = current;
            inner.applied_input_version = 0;
            inner.last_input_state = None;
            inner.usable = Some(deployment_state::engine_loaded(root));
            Ok(())
        })();
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "engine_rebuild",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                ok = result.is_ok()
            );
        }
        result
    }
}
