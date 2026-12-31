use super::*;
use std::path::Path;
use std::sync::atomic::Ordering;

impl ImeRuntimeSession {
    pub fn list_schemas(&self) -> Option<Vec<SchemaInfo>> {
        self.with_engine(|engine| engine.list_schemas())
    }

    pub fn list_switcher_packages(&self) -> Vec<switcher_model::Package> {
        if !self.can_use_mobile_package_switcher() {
            return Vec::new();
        }
        switcher_model::mobile_packages(
            &self.dirs.user,
            Path::new(&self.dirs.shared),
            PROCESS_RIME.using_libjd(),
        )
    }

    pub fn select_package_schema(
        &self,
        package_key: &str,
        schema_id: &str,
    ) -> Option<KeyProcessResult> {
        self.observe(
            |commits| {
                if schema_id.is_empty() || !self.can_use_mobile_package_switcher() {
                    return None;
                }
                self.dismiss_prediction();
                self.close_package_menu();
                let mut raw = None;
                let result = self.switch_package_selection(package_key, Some(schema_id), &mut raw);
                commits.step(&result.state, raw);
                Some(result)
            },
            |result| result.as_mut().map(|result| &mut result.state),
        )
    }

    fn can_use_mobile_package_switcher(&self) -> bool {
        self.policy.current().composing
            && try_lock_ignore_poison(&self.inner).is_some_and(|inner| inner.ime_host)
            && engine_choice::is_enabled(&self.dirs.user)
    }

    pub fn current_schema(&self) -> Option<SchemaInfo> {
        self.with_engine(|engine| engine.current_schema()).flatten()
    }

    pub fn schema_switches(&self) -> Option<Vec<SchemaSwitch>> {
        self.with_engine(|engine| engine.schema_switches())
    }

    pub fn select_schema(&self, schema_id: &str) -> Result<ImeState, String> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.select_schema_now(schema_id)
            },
            |result| result.as_mut().ok(),
        )
    }

    pub(super) fn select_schema_now(&self, schema_id: &str) -> Result<ImeState, String> {
        self.close_package_menu();
        self.context_ascii_mode.store(0, Ordering::Release);
        self.with_engine_and_mode(|engine, _, mode, ime_host, before| {
            let mut state = match engine.select_schema(schema_id) {
                Ok(state) => state,
                Err(error) => {
                    if let Some(before) = before {
                        before.restore(engine, &PROCESS_RIME.schema_root(&self.dirs.user))?;
                    }
                    return Err(error);
                }
            };
            let schema_root = PROCESS_RIME.schema_root(&self.dirs.user);
            if schema_root != self.dirs.user {
                persist_selected_schema(&schema_root, schema_id)?;
                write_current_schema(&schema_root, schema_id)?;
            }
            self.apply_reset_switch_request(engine, ime_host, before, &mut state)?;
            #[cfg(any(target_os = "android", target_os = "ios"))]
            {
                engine.apply_ascii_mode(false);
                state.ascii_mode = false;
            }
            mode.set_schema_english_shortcuts(
                ai_shortcuts::read_schema_english_switch_shortcuts(&schema_root),
            );
            self.apply_mode_to_state(mode, &mut state);
            Ok(state)
        })
        .ok_or_else(|| "Rime session is unavailable".to_string())?
    }

    pub fn change_page(&self, backward: bool) -> Option<ImeState> {
        PROCESS_RIME.record_input_activity();
        self.observe(
            |_| {
                self.with_package_menu(|menu| {
                    menu.change_page(backward);
                    menu.state()
                })
                .or_else(|| self.prediction_state())
                .or_else(|| self.with_input_change(|engine| engine.change_page(backward)))
            },
            Option::as_mut,
        )
    }

    pub fn reset(&self) -> Option<ImeState> {
        self.observe(
            |_| {
                let mut pending = lock_ignore_poison(&self.pending);
                pending.armed_modifier_tap = None;
                if let Some(pair) = pending.prediction.habit_chain.finalize_and_break() {
                    self.prediction.learn_pending_habit(pair);
                    self.prediction.schedule_habit_flush(true);
                }
                drop(pending);
                let overlay = self.dismiss_prediction();
                self.with_input_change(|engine| engine.reset()).or(overlay)
            },
            Option::as_mut,
        )
    }

    pub fn is_ascii_mode(&self) -> bool {
        self.with_engine(|engine| engine.is_ascii_mode())
            .unwrap_or(false)
    }

    pub fn set_ascii_mode(&self, enabled: bool) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.with_mode_change(|engine| engine.set_ascii_mode(enabled))
            },
            Option::as_mut,
        )
    }

    /// Host conversion compartments are local to a context, until its next focus.
    pub fn set_context_ascii_mode(&self, enabled: Option<bool>) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.context_ascii_mode.store(
                    enabled.map_or(0, |enabled| 1 + u8::from(enabled)),
                    Ordering::Release,
                );
                self.with_engine_state(|engine| {
                    enabled.map_or_else(|| engine.state(), |enabled| engine.set_ascii_mode(enabled))
                })
            },
            Option::as_mut,
        )
    }

    /// Logical English mode, including a dictionary schema with ASCII off.
    /// Keep `is_ascii_mode` for deciding whether keys should pass through.
    pub fn is_english_mode(&self) -> bool {
        self.with_engine_access(false, false, |engine, _, mode, _, _| {
            mode.is_english(engine)
        })
        .unwrap_or(false)
    }

    /// Switch desktop input using the saved ASCII/dictionary preference.
    /// Mobile clients that manage schemas themselves keep using set_ascii_mode.
    pub fn set_english_mode(&self, enabled: bool) -> Result<ImeState, String> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.context_ascii_mode.store(0, Ordering::Release);
                self.with_engine_and_mode(|engine, _, mode, ime_host, before| {
                    let mut state = mode.switch(engine, enabled)?;
                    if !mode.take_restored_snapshot() {
                        self.apply_reset_switch_request(engine, ime_host, before, &mut state)?;
                    }
                    self.apply_mode_to_state(mode, &mut state);
                    Ok(state)
                })
                .ok_or_else(|| "Rime session is unavailable".to_string())?
            },
            |result| result.as_mut().ok(),
        )
    }

    pub(super) fn apply_reset_switch_request(
        &self,
        engine: &dyn ImeBackend,
        ime_host: bool,
        before: Option<&global_input::InputState>,
        state: &mut ImeState,
    ) -> Result<(), String> {
        if ime_host
            && state.schema_id != ".default"
            && before.is_none_or(|before| before.schema_id != state.schema_id)
        {
            engine.apply_reset_switch_request(&PROCESS_RIME.schema_root(&self.dirs.user))?;
            let committed = state.committed.take();
            *state = engine.state();
            state.committed = committed;
        }
        Ok(())
    }

    pub fn get_option(&self, option_name: &str) -> bool {
        self.with_engine(|engine| engine.get_option(option_name))
            .unwrap_or(false)
    }

    pub fn set_option(&self, option_name: &str, enabled: bool) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.with_mode_change(|engine| engine.set_option(option_name, enabled))
            },
            Option::as_mut,
        )
    }

    fn apply_switch_updates_locked(
        &self,
        engine: &dyn ImeBackend,
        mode: &mut english_mode::EnglishModeController,
        ime_host: bool,
        applied: &[(String, bool)],
        publish_engine_live: bool,
    ) -> ImeState {
        let mut state = None;
        for (name, enabled) in applied {
            state = Some(if name == "ascii_mode" {
                engine.set_ascii_mode(*enabled)
            } else {
                engine.set_option(name, *enabled)
            });
        }
        mode.update_chinese_snapshot_options(applied.iter().map(|(k, v)| (k.as_str(), *v)));
        if ime_host && !PROCESS_RIME.using_libjd() {
            engine.persist_switch_options(applied);
            let schema_root = PROCESS_RIME.schema_root(&self.dirs.user);
            let recorded = matches!(
                schema_switch_request::record_panel_options(&schema_root, applied),
                Ok(true)
            );
            if publish_engine_live && recorded {
                let live = global_input::InputState::read(engine);
                PROCESS_RIME.publish_live_switches(&self.dirs.user, &schema_root, &live);
            }
        }
        let mut state = state.unwrap_or_else(|| engine.state());
        self.apply_mode_to_state(mode, &mut state);
        state
    }

    pub(super) fn select_switch_setting(
        &self,
        switch_name: &str,
        next_value: usize,
    ) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.context_ascii_mode.store(0, Ordering::Release);
                self.with_engine_and_mode(|engine, _, mode, ime_host, _| {
                    let schema_id = engine
                        .current_schema()
                        .map(|schema| schema.id)
                        .unwrap_or_default();
                    let raw_switches = engine.schema_switches();
                    let visible = visible_switch_entries(&schema_id, &raw_switches, |name, _| {
                        Some(engine.get_option(name))
                    });
                    let (raw_index, setting) = visible
                        .iter()
                        .find(|(_, setting)| setting.name == switch_name)?;
                    let updates =
                        switch_option_updates(&raw_switches[*raw_index], setting, next_value)
                            .ok()?;
                    Some(self.apply_switch_updates_locked(
                        engine,
                        mode,
                        ime_host,
                        &updates,
                        cfg!(any(target_os = "android", target_os = "ios")),
                    ))
                })
                .flatten()
            },
            Option::as_mut,
        )
    }

    /// Apply one switch change from a mobile panel (a toggle or a full radio
    /// group update), persisting `switcher/save_options` to librime's user
    /// config and recording the choice in `schema_switch_request` so `reset:`
    /// switches survive keyboard restart and stay aligned with the App.
    pub fn set_schema_switch_options(&self, options: &[(String, bool)]) -> Option<ImeState> {
        self.set_schema_switch_options_with_publish(
            options,
            cfg!(any(target_os = "android", target_os = "ios")),
        )
    }

    pub(crate) fn set_schema_switch_options_with_publish(
        &self,
        options: &[(String, bool)],
        publish_engine_live: bool,
    ) -> Option<ImeState> {
        if options.is_empty() {
            return None;
        }
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.context_ascii_mode.store(0, Ordering::Release);
                self.close_package_menu();
                self.with_engine_and_mode(|engine, _, mode, ime_host, _| {
                    let raw_switches = engine.schema_switches();
                    let applied = normalize_panel_switch_updates(&raw_switches, options);
                    if applied.is_empty() {
                        return None;
                    }
                    Some(self.apply_switch_updates_locked(
                        engine,
                        mode,
                        ime_host,
                        &applied,
                        publish_engine_live,
                    ))
                })
                .flatten()
            },
            Option::as_mut,
        )
    }

    pub(super) fn with_mode_change(
        &self,
        action: impl FnOnce(&dyn ImeBackend) -> ImeState,
    ) -> Option<ImeState> {
        self.context_ascii_mode.store(0, Ordering::Release);
        self.with_input_change(action)
    }

    /// What the linked librime can do natively, see [`EngineCapabilities`].
    pub fn capabilities(&self) -> EngineCapabilities {
        self.with_engine(|engine| engine.capabilities())
            .unwrap_or_else(EngineCapabilities::none)
    }
}
