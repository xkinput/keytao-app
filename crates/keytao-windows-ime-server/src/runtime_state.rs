use std::{sync::Arc, time::Duration};

use keytao_core::{ImeState, InputContextPolicy, KeyProcessResult};
use keytao_ime_ipc::{EngineError, Request, Response};
use parking_lot::{Mutex, MutexGuard};

use crate::voice::{strip_voice_from_response, voice_allowed_for_connection, VoiceManager};

pub(crate) const KEY_WAIT_BUDGET: Duration = Duration::from_millis(150);

pub(crate) struct Runtime<E> {
    pub(crate) engine: Option<Arc<E>>,
    pub(crate) generation: u64,
    pub(crate) ready: bool,
    pub(crate) deploying: bool,
    pub(crate) refreshing: bool,
}

impl<E> Default for Runtime<E> {
    fn default() -> Self {
        Self {
            engine: None,
            generation: 0,
            ready: false,
            deploying: false,
            refreshing: false,
        }
    }
}

impl<E> Runtime<E> {
    pub(crate) fn key_error(&self, session_generation: Option<u64>) -> Option<EngineError> {
        if self.refreshing {
            Some(EngineError::Busy)
        } else if !self.ready || session_generation != Some(self.generation) {
            Some(EngineError::NotReady)
        } else {
            None
        }
    }
}

pub(crate) fn reload_candidate<E>(
    runtime: &Mutex<Runtime<E>>,
    changed: impl FnOnce(&E) -> bool,
) -> Option<Arc<E>> {
    let (engine, ready) = {
        let runtime = runtime.lock();
        if runtime.deploying {
            return None;
        }
        (Arc::clone(runtime.engine.as_ref()?), runtime.ready)
    };
    (changed(engine.as_ref()) || !ready).then_some(engine)
}

pub(crate) fn lock_for_key<T>(runtime: &Mutex<T>) -> Option<MutexGuard<'_, T>> {
    runtime.try_lock_for(KEY_WAIT_BUDGET)
}

pub(crate) trait ServerSessionEngine {
    fn set_voice_available(&self, available: bool);
    fn process_keys(&self, keys: &[(u32, u32)]) -> Option<KeyProcessResult>;
    fn process_enter(&self) -> Option<KeyProcessResult>;
    fn select_candidate_on_page(&self, index: usize) -> Option<ImeState>;
    fn change_page(&self, backward: bool) -> Option<ImeState>;
    fn reset(&self) -> Option<ImeState>;
    fn state(&self) -> ImeState;
    fn candidate_word_action(
        &self,
        index: usize,
    ) -> Option<keytao_core::lua_action::LuaActionRequest>;
    fn set_input_policy(&self, policy: InputContextPolicy) -> Option<ImeState>;
    fn set_context_ascii_mode(&self, enabled: Option<bool>) -> Option<ImeState>;
    fn set_english_mode(&self, enabled: bool) -> Result<ImeState, String>;
    fn key_left_to_application(&self, keysym: u32, mask: u32);
    fn mark_prediction_in_use(&self);
    fn forget_habit_suggestion(&self, text: &str) -> Option<ImeState>;
}

pub(crate) struct ClientSession<E> {
    pub(crate) id: u64,
    pub(crate) token_is_appcontainer: Option<bool>,
    pub(crate) integrity_level: Option<u32>,
    pub(crate) voice_allowed: bool,
    pub(crate) engine: Option<E>,
    pub(crate) hibernated: bool,
    pub(crate) saved_policy: Option<InputContextPolicy>,
    pub(crate) saved_context_ascii_mode: Option<Option<bool>>,
    pub(crate) generation: Option<u64>,
    pub(crate) initial_generation: Option<u64>,
}

impl<E> Default for ClientSession<E> {
    fn default() -> Self {
        Self {
            id: 0,
            token_is_appcontainer: None,
            integrity_level: None,
            voice_allowed: false,
            engine: None,
            hibernated: false,
            saved_policy: None,
            saved_context_ascii_mode: None,
            generation: None,
            initial_generation: None,
        }
    }
}

impl<E> ClientSession<E> {
    pub(crate) fn new(
        id: u64,
        token_is_appcontainer: Option<bool>,
        integrity_level: Option<u32>,
        helper_exists: bool,
    ) -> Self {
        Self {
            id,
            token_is_appcontainer,
            integrity_level,
            voice_allowed: voice_allowed_for_connection(
                token_is_appcontainer,
                integrity_level,
                helper_exists,
            ),
            engine: None,
            hibernated: false,
            saved_policy: None,
            saved_context_ascii_mode: None,
            generation: None,
            initial_generation: None,
        }
    }

    pub(crate) fn has_live_engine(&self) -> bool {
        self.engine.is_some()
    }

    /// Release the per-client Rime/Lua session when the connection has been idle
    /// with no open composition, candidates, predictions, or hints. The session
    /// transparently wakes on the next request with its saved policy/ASCII state.
    pub(crate) fn hibernate_if_idle(&mut self) -> bool
    where
        E: ServerSessionEngine,
    {
        let Some(engine) = self.engine.as_ref() else {
            return false;
        };
        let state = engine.state();
        if !state.preedit.is_empty()
            || !state.candidates.is_empty()
            || state.prediction_loading
            || state.switch_hint.is_some()
        {
            return false;
        }
        self.engine = None;
        self.hibernated = true;
        true
    }

    pub(crate) fn refresh_voice_allowed(&mut self, voice: &VoiceManager)
    where
        E: ServerSessionEngine,
    {
        let helper_exists = if voice_allowed_for_connection(
            self.token_is_appcontainer,
            self.integrity_level,
            true,
        ) {
            voice.helper_exists()
        } else {
            false
        };
        let allowed = voice_allowed_for_connection(
            self.token_is_appcontainer,
            self.integrity_level,
            helper_exists,
        );
        self.voice_allowed = allowed;
        if let Some(engine) = &self.engine {
            engine.set_voice_available(allowed);
        }
    }
}

pub(crate) fn dispatch_request<E: ServerSessionEngine>(
    request: &Request,
    session: &mut ClientSession<E>,
    runtime: &Mutex<Runtime<E>>,
    voice: &Arc<VoiceManager>,
    create_engine: impl FnOnce() -> Result<(E, u64, String), EngineError>,
) -> Response {
    let mut response = match request {
        // Answered before anything that takes the runtime mutex, including during deployment.
        Request::VoiceToggle => {
            session.refresh_voice_allowed(voice);
            if !session.voice_allowed {
                let reason = if !voice_allowed_for_connection(
                    session.token_is_appcontainer,
                    session.integrity_level,
                    true,
                ) {
                    "appcontainer"
                } else if !voice.helper_exists() {
                    "helper_missing"
                } else {
                    "unsupported"
                };
                keytao_core::rt_log!(
                    keytao_core::runtime_log::Level::Info,
                    "input",
                    "voice_start_refused",
                    reason = reason
                );
                Response::Err(EngineError::Unsupported)
            } else {
                voice.toggle(session.id)
            }
        }
        Request::VoiceCancel => {
            if !session.voice_allowed {
                Response::Err(EngineError::Unsupported)
            } else {
                voice.cancel(session.id)
            }
        }
        Request::VoicePoll { ack } => {
            if !session.voice_allowed {
                Response::Err(EngineError::Unsupported)
            } else {
                voice.poll(session.id, *ack)
            }
        }
        Request::CreateSession => match create_engine() {
            Ok((engine, generation, schema_id)) => {
                session.engine = Some(engine);
                session.hibernated = false;
                session.saved_policy = None;
                session.saved_context_ascii_mode = None;
                session.refresh_voice_allowed(voice);
                session.generation = Some(generation);
                session.initial_generation = Some(generation);
                Response::Handle { schema_id }
            }
            Err(error) => Response::Err(error),
        },
        Request::Generation => {
            // Bind the client's baseline to the session, even if a deploy races its first query.
            if let Some(generation) = session.initial_generation.take() {
                return Response::Generation(generation);
            }
            let Some(runtime) = runtime.try_lock() else {
                return Response::Err(EngineError::Busy);
            };
            Response::Generation(runtime.generation)
        }
        Request::Hello { .. } => Response::HelloErr("connection is already initialized".into()),
        // Privileged requests are authorized against the authenticated process in serve.
        Request::Deploy | Request::DeployPackages { .. } => {
            Response::Deployed(Err("Deploy requires caller authorization".into()))
        }
        Request::Shutdown => Response::Err(EngineError::Failed(
            "Shutdown requires caller authorization".into(),
        )),
        Request::Unknown => Response::Err(EngineError::Unsupported),
        request => {
            if matches!(request, Request::GetState) {
                session.refresh_voice_allowed(voice);
            }
            let runtime_guard = {
                let Some(guard) = lock_for_key(runtime) else {
                    return Response::Err(EngineError::Busy);
                };
                if let Some(error) = guard.key_error(session.generation) {
                    return Response::Err(error);
                }
                if session.engine.is_none() && session.hibernated {
                    // Release runtime lock before creating a fresh session so
                    // create_engine() can acquire it without deadlocking.
                    drop(guard);
                    match create_engine() {
                        Ok((engine, generation, _)) => {
                            if Some(generation) != session.generation {
                                return Response::Err(EngineError::NotReady);
                            }
                            engine.set_voice_available(session.voice_allowed);
                            if let Some(policy) = session.saved_policy {
                                let _ = engine.set_input_policy(policy);
                            }
                            if let Some(enabled) = session.saved_context_ascii_mode {
                                let _ = engine.set_context_ascii_mode(enabled);
                            }
                            session.engine = Some(engine);
                            session.hibernated = false;
                        }
                        Err(error) => return Response::Err(error),
                    }
                    let Some(guard) = lock_for_key(runtime) else {
                        return Response::Err(EngineError::Busy);
                    };
                    if let Some(error) = guard.key_error(session.generation) {
                        return Response::Err(error);
                    }
                    guard
                } else {
                    guard
                }
            };
            let _runtime = runtime_guard;
            let Some(engine) = &session.engine else {
                return Response::Err(EngineError::NotReady);
            };
            match request {
                Request::ProcessKeys { keys } => Response::Key(engine.process_keys(keys)),
                Request::ProcessEnter => Response::Key(engine.process_enter()),
                Request::SelectCandidate { index } => {
                    Response::State(engine.select_candidate_on_page(*index))
                }
                Request::ChangePage { backward } => Response::State(engine.change_page(*backward)),
                Request::Reset => Response::State(engine.reset()),
                Request::GetState => Response::State(Some(engine.state())),
                Request::CandidateWordAction { index } => {
                    Response::CandidateWordAction(engine.candidate_word_action(*index))
                }
                Request::SetInputPolicy { policy } => {
                    session.saved_policy = Some(*policy);
                    Response::State(engine.set_input_policy(*policy))
                }
                Request::SetContextAsciiMode { enabled } => {
                    session.saved_context_ascii_mode = Some(*enabled);
                    Response::State(engine.set_context_ascii_mode(*enabled))
                }
                Request::SetEnglishMode { enabled } => {
                    let result = engine.set_english_mode(*enabled);
                    if result.is_ok() {
                        session.saved_context_ascii_mode = None;
                    }
                    Response::English(result)
                }
                Request::KeyLeftToApplication { keysym, mask } => {
                    engine.key_left_to_application(*keysym, *mask);
                    Response::Ok
                }
                Request::MarkPredictionInUse => {
                    engine.mark_prediction_in_use();
                    Response::Ok
                }
                Request::ForgetHabitSuggestion { text } => {
                    Response::State(engine.forget_habit_suggestion(text))
                }
                _ => unreachable!(),
            }
        }
    };
    if !session.voice_allowed {
        strip_voice_from_response(&mut response);
    }
    response
}

#[cfg(test)]
mod tests {
    use std::{
        sync::{
            atomic::{AtomicUsize, Ordering},
            mpsc::{self, RecvTimeoutError},
        },
        thread,
        time::Instant,
    };

    use super::*;

    #[test]
    fn slow_refresh_checks_do_not_starve_key_processing() {
        struct FakeEngine(AtomicUsize);

        let engine = Arc::new(FakeEngine(AtomicUsize::new(0)));
        let runtime = Arc::new(Mutex::new(Runtime {
            engine: Some(Arc::clone(&engine)),
            ready: true,
            ..Runtime::default()
        }));
        let (checking_tx, checking_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let (finished_tx, finished_rx) = mpsc::channel();
        let refresh_runtime = Arc::clone(&runtime);
        let refresh = thread::spawn(move || {
            let candidate = reload_candidate(&refresh_runtime, |_| {
                checking_tx.send(()).unwrap();
                release_rx.recv_timeout(Duration::from_secs(2)).unwrap();
                true
            });
            finished_tx.send(candidate).unwrap();
        });
        checking_rx.recv_timeout(Duration::from_secs(1)).unwrap();

        let started = Instant::now();
        let locked = lock_for_key(&runtime).expect("refresh checks must not hold the runtime lock");
        locked
            .engine
            .as_ref()
            .unwrap()
            .0
            .fetch_add(1, Ordering::SeqCst);
        assert!(started.elapsed() < KEY_WAIT_BUDGET);
        drop(locked);

        release_tx.send(()).unwrap();
        let candidate = finished_rx
            .recv_timeout(Duration::from_secs(1))
            .unwrap()
            .unwrap();
        refresh.join().unwrap();
        assert!(Arc::ptr_eq(&candidate, &engine));
        assert_eq!(engine.0.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn key_lock_waits_for_contention_to_clear() {
        let runtime = Arc::new(Mutex::new(0));
        let held = runtime.lock();
        let (started_tx, started_rx) = mpsc::channel();
        let (finished_tx, finished_rx) = mpsc::channel();
        let key_runtime = Arc::clone(&runtime);
        let key = thread::spawn(move || {
            started_tx.send(()).unwrap();
            let processed = lock_for_key(&key_runtime).map(|mut count| *count += 1);
            finished_tx.send(processed.is_some()).unwrap();
        });
        started_rx.recv_timeout(Duration::from_secs(1)).unwrap();
        assert_eq!(
            finished_rx.recv_timeout(Duration::from_millis(20)),
            Err(RecvTimeoutError::Timeout)
        );
        drop(held);
        assert!(finished_rx.recv_timeout(Duration::from_secs(1)).unwrap());
        key.join().unwrap();
        assert_eq!(*runtime.lock(), 1);
    }

    #[test]
    fn key_lock_returns_none_after_its_wait_budget() {
        let runtime = Mutex::new(());
        let _held = runtime.lock();
        let started = Instant::now();
        assert!(lock_for_key(&runtime).is_none());
        assert!(started.elapsed() >= KEY_WAIT_BUDGET);
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[test]
    fn deployment_skips_reload_checks() {
        let runtime = Mutex::new(Runtime {
            engine: Some(Arc::new(())),
            deploying: true,
            ..Runtime::default()
        });
        assert!(reload_candidate(&runtime, |_| panic!("deployment must skip checks")).is_none());
    }

    #[test]
    fn reload_requires_changed_inputs_or_an_unready_engine() {
        for (ready, changed, expected) in [
            (true, false, false),
            (true, true, true),
            (false, false, true),
            (false, true, true),
        ] {
            let runtime = Mutex::new(Runtime {
                engine: Some(Arc::new(())),
                ready,
                ..Runtime::default()
            });
            assert_eq!(reload_candidate(&runtime, |_| changed).is_some(), expected);
        }
        let runtime = Mutex::new(Runtime::<()>::default());
        assert_eq!(runtime.lock().generation, 0);
        assert!(reload_candidate(&runtime, |_| panic!("no engine to check")).is_none());
    }

    #[test]
    fn refreshing_is_busy_before_readiness_or_generation_checks() {
        for ready in [false, true] {
            let runtime = Runtime::<()> {
                generation: 7,
                ready,
                refreshing: true,
                ..Runtime::default()
            };
            for session_generation in [None, Some(6), Some(7)] {
                assert_eq!(
                    runtime.key_error(session_generation),
                    Some(EngineError::Busy)
                );
            }
        }
    }

    #[test]
    fn concurrent_keys_retry_refresh_and_preserve_schema_only_sessions() {
        struct FakeEngine(AtomicUsize);

        for (ready_after, generation_after, expected) in [
            (true, 7, None),
            (true, 8, Some(EngineError::NotReady)),
            (false, 7, Some(EngineError::NotReady)),
        ] {
            let engine = Arc::new(FakeEngine(AtomicUsize::new(0)));
            let runtime = Arc::new(Mutex::new(Runtime {
                engine: Some(Arc::clone(&engine)),
                generation: 7,
                ready: true,
                ..Runtime::default()
            }));
            let (refreshing_tx, refreshing_rx) = mpsc::channel();
            let (release_tx, release_rx) = mpsc::channel();
            let (finished_tx, finished_rx) = mpsc::channel();
            let refresh_runtime = Arc::clone(&runtime);
            let refresh = thread::spawn(move || {
                {
                    let mut runtime = refresh_runtime.lock();
                    runtime.refreshing = true;
                    runtime.ready = false;
                }
                refreshing_tx.send(()).unwrap();
                release_rx.recv_timeout(Duration::from_secs(2)).unwrap();
                {
                    let mut runtime = refresh_runtime.lock();
                    runtime.refreshing = false;
                    runtime.ready = ready_after;
                    runtime.generation = generation_after;
                }
                finished_tx.send(()).unwrap();
            });
            refreshing_rx.recv_timeout(Duration::from_secs(1)).unwrap();

            let started = Instant::now();
            let locked =
                lock_for_key(&runtime).expect("reload work must not hold the runtime lock");
            assert_eq!(locked.key_error(Some(7)), Some(EngineError::Busy));
            assert!(started.elapsed() < KEY_WAIT_BUDGET);
            drop(locked);

            release_tx.send(()).unwrap();
            finished_rx.recv_timeout(Duration::from_secs(1)).unwrap();
            refresh.join().unwrap();
            let locked = lock_for_key(&runtime).unwrap();
            assert_eq!(locked.key_error(Some(7)), expected);
            if expected.is_none() {
                locked
                    .engine
                    .as_ref()
                    .unwrap()
                    .0
                    .fetch_add(1, Ordering::SeqCst);
            }
            assert_eq!(
                engine.0.load(Ordering::SeqCst),
                usize::from(expected.is_none())
            );
        }
    }

    impl ServerSessionEngine for keytao_core::ImeRuntimeSession {
        fn set_voice_available(&self, available: bool) {
            keytao_core::ImeRuntimeSession::set_voice_available(self, available);
        }

        fn process_keys(&self, keys: &[(u32, u32)]) -> Option<KeyProcessResult> {
            self.process_keys_result(keys)
        }

        fn process_enter(&self) -> Option<KeyProcessResult> {
            keytao_core::ImeRuntimeSession::process_enter(self)
        }

        fn select_candidate_on_page(&self, index: usize) -> Option<ImeState> {
            keytao_core::ImeRuntimeSession::select_candidate_on_page(self, index)
        }

        fn change_page(&self, backward: bool) -> Option<ImeState> {
            keytao_core::ImeRuntimeSession::change_page(self, backward)
        }

        fn reset(&self) -> Option<ImeState> {
            keytao_core::ImeRuntimeSession::reset(self)
        }

        fn state(&self) -> ImeState {
            keytao_core::ImeRuntimeSession::state(self)
        }

        fn candidate_word_action(
            &self,
            index: usize,
        ) -> Option<keytao_core::lua_action::LuaActionRequest> {
            keytao_core::ImeRuntimeSession::candidate_word_action(self, index)
        }

        fn set_input_policy(&self, policy: InputContextPolicy) -> Option<ImeState> {
            keytao_core::ImeRuntimeSession::set_input_policy(self, policy)
        }

        fn set_context_ascii_mode(&self, enabled: Option<bool>) -> Option<ImeState> {
            keytao_core::ImeRuntimeSession::set_context_ascii_mode(self, enabled)
        }

        fn set_english_mode(&self, enabled: bool) -> Result<ImeState, String> {
            keytao_core::ImeRuntimeSession::set_english_mode(self, enabled)
        }

        fn key_left_to_application(&self, keysym: u32, mask: u32) {
            keytao_core::ImeRuntimeSession::key_left_to_application(self, keysym, mask);
        }

        fn mark_prediction_in_use(&self) {
            keytao_core::ImeRuntimeSession::mark_prediction_in_use(self);
        }

        fn forget_habit_suggestion(&self, text: &str) -> Option<ImeState> {
            keytao_core::ImeRuntimeSession::forget_habit_suggestion(self, text)
        }
    }

    fn write_minimal_rime_fixture(dir: &std::path::Path) {
        std::fs::write(
            dir.join("default.yaml"),
            "config_version: '1'\nschema_list:\n  - schema: keytao\nascii_composer:\n  good_old_caps_lock: false\n  switch_key:\n    Shift_L: commit_code\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            "patch:\n  schema_list:\n    - schema: keytao\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("keytao.schema.yaml"),
            "schema:\n  schema_id: keytao\n  name: KeyTao\n  version: '1'\nswitches:\n  - name: ascii_mode\n    reset: 0\n    states: [Chinese, English]\nengine:\n  processors:\n    - ascii_composer\n    - recognizer\n    - key_binder\n    - speller\n    - punctuator\n    - selector\n    - navigator\n    - express_editor\n  segmentors:\n    - ascii_segmentor\n    - matcher\n    - abc_segmentor\n    - punct_segmentor\n    - fallback_segmentor\n  translators:\n    - table_translator\nascii_composer:\n  __include: default:/ascii_composer\nspeller:\n  alphabet: 'abcdefghijklmnopqrstuvwxyz'\n  initials: 'abcdefghijklmnopqrstuvwxyz'\ntranslator:\n  dictionary: keytao.extended\n  enable_user_dict: false\n",
        )
        .unwrap();
        std::fs::write(
            dir.join("keytao.extended.dict.yaml"),
            "---\nname: keytao.extended\nversion: '1'\nsort: original\nuse_preset_vocabulary: false\n...\n甲\tfjv\n乙\tfjv\n",
        )
        .unwrap();
    }

    #[test]
    fn voice_shortcut_gate_follows_connection_allowance_recreation_and_helper_changes() {
        use keytao_core::{
            ai_shortcuts::AiShortcutPlatform, ImeRuntime, RIME_MOD_ALT, RIME_MOD_CONTROL,
        };
        use keytao_voice::HelperSpec;

        let dir = std::env::temp_dir().join(format!(
            "keytao-win-server-voice-gate-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        write_minimal_rime_fixture(&dir);
        let helper_path = dir.join(crate::voice::VOICE_HELPER_EXE);
        std::fs::write(&helper_path, b"stub").unwrap();

        let core_runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned())
            .with_ime_host()
            .with_ai_shortcut_platform(AiShortcutPlatform::Windows);
        core_runtime.init().unwrap();

        let voice = VoiceManager::with_config(
            Some(HelperSpec {
                program: helper_path.clone(),
                args: vec![],
                mic: true,
            }),
            crate::voice::SILENT_CLIENT_TIMEOUT,
            Arc::new(|| None),
        );
        let runtime = Mutex::new(Runtime {
            engine: Some(Arc::new(core_runtime.create_session().unwrap())),
            generation: 1,
            ready: true,
            deploying: false,
            refreshing: false,
        });
        let ctrl_alt_r = Request::ProcessKeys {
            keys: vec![(u32::from(b'r'), RIME_MOD_CONTROL | RIME_MOD_ALT)],
        };
        let make_session = || {
            let sess = core_runtime.create_session().map_err(EngineError::Failed)?;
            let schema_id = sess.state().schema_id;
            Ok((sess, 1, schema_id))
        };

        // 1. Allowed connection: Control+Alt+R gives voice_toggle, including after recreation.
        let mut allowed = ClientSession::new(
            1,
            Some(false),
            Some(crate::voice::SECURITY_MANDATORY_MEDIUM_RID),
            voice.helper_exists(),
        );
        assert!(matches!(
            dispatch_request(&Request::CreateSession, &mut allowed, &runtime, &voice, make_session),
            Response::Handle { .. }
        ));
        let Response::Key(Some(res)) = dispatch_request(
            &ctrl_alt_r,
            &mut allowed,
            &runtime,
            &voice,
            || unreachable!(),
        ) else {
            panic!("expected key response for allowed connection");
        };
        assert!(res.accepted, "allowed connection must consume Ctrl+Alt+R");
        assert!(res.state.voice_toggle, "allowed connection must emit voice_toggle");
        assert!(res.state.voice_shortcut.is_some());

        // Session created anew must also receive voice_available = true.
        assert!(matches!(
            dispatch_request(&Request::CreateSession, &mut allowed, &runtime, &voice, make_session),
            Response::Handle { .. }
        ));
        let Response::Key(Some(res_new)) = dispatch_request(
            &ctrl_alt_r,
            &mut allowed,
            &runtime,
            &voice,
            || unreachable!(),
        ) else {
            panic!("expected key response after recreating session");
        };
        assert!(res_new.accepted && res_new.state.voice_toggle);

        // 2. Helper disappears -> GetState refreshes voice_allowed and updates session gate.
        std::fs::remove_file(&helper_path).unwrap();
        let Response::State(Some(state_no_helper)) = dispatch_request(
            &Request::GetState,
            &mut allowed,
            &runtime,
            &voice,
            || unreachable!(),
        ) else {
            panic!("expected state response");
        };
        assert_eq!(state_no_helper.voice_shortcut, None);
        let Response::Key(Some(after_remove)) = dispatch_request(
            &ctrl_alt_r,
            &mut allowed,
            &runtime,
            &voice,
            || unreachable!(),
        ) else {
            panic!("expected key response after helper removal");
        };
        assert!(!after_remove.accepted);
        assert!(!after_remove.state.voice_toggle);
        assert_eq!(after_remove.state.voice_shortcut, None);

        // Helper reappears -> GetState turns the gate back on.
        std::fs::write(&helper_path, b"stub").unwrap();
        let Response::State(Some(state_reappeared)) = dispatch_request(
            &Request::GetState,
            &mut allowed,
            &runtime,
            &voice,
            || unreachable!(),
        ) else {
            panic!("expected state response");
        };
        assert!(state_reappeared.voice_shortcut.is_some());
        let Response::Key(Some(after_restore)) = dispatch_request(
            &ctrl_alt_r,
            &mut allowed,
            &runtime,
            &voice,
            || unreachable!(),
        ) else {
            panic!("expected key response after helper restore");
        };
        assert!(after_restore.accepted && after_restore.state.voice_toggle);

        let assert_same_key_result = |actual: &KeyProcessResult, expected: &KeyProcessResult| {
            assert_eq!(actual.accepted, expected.accepted);
            assert_eq!(actual.state.preedit, expected.state.preedit);
            assert_eq!(actual.state.committed, expected.state.committed);
            assert_eq!(actual.state.voice_toggle, expected.state.voice_toggle);
            assert_eq!(actual.state.voice_shortcut, expected.state.voice_shortcut);
            assert_eq!(actual.state.ai_action, expected.state.ai_action);
            assert_eq!(actual.state.ascii_mode, expected.state.ascii_mode);
            assert_eq!(actual.state.candidates.len(), expected.state.candidates.len());
        };

        // 3. Not-allowed connection (AppContainer): passes Ctrl+Alt+R to the program
        // identically to `main` (default voice_available = false), empty AND open composition.
        let baseline = core_runtime.create_session().unwrap();
        let baseline_empty = baseline
            .process_keys_result(&[(u32::from(b'r'), RIME_MOD_CONTROL | RIME_MOD_ALT)])
            .unwrap();
        assert!(!baseline_empty.accepted);
        assert!(!baseline_empty.state.voice_toggle);
        assert_eq!(baseline_empty.state.voice_shortcut, None);

        let mut disallowed = ClientSession::new(
            2,
            Some(true),
            Some(crate::voice::SECURITY_MANDATORY_MEDIUM_RID),
            voice.helper_exists(),
        );
        assert!(matches!(
            dispatch_request(&Request::CreateSession, &mut disallowed, &runtime, &voice, make_session),
            Response::Handle { .. }
        ));
        let Response::Key(Some(disallowed_empty)) = dispatch_request(
            &ctrl_alt_r,
            &mut disallowed,
            &runtime,
            &voice,
            || unreachable!(),
        ) else {
            panic!("expected key response for disallowed connection");
        };
        assert_same_key_result(&disallowed_empty, &baseline_empty);

        // Open composition on both baseline and disallowed connection.
        let baseline_open_f = baseline.process_keys_result(&[(u32::from(b'f'), 0)]).unwrap();
        assert!(!baseline_open_f.state.preedit.is_empty());
        let baseline_open_r = baseline
            .process_keys_result(&[(u32::from(b'r'), RIME_MOD_CONTROL | RIME_MOD_ALT)])
            .unwrap();

        let Response::Key(Some(disallowed_open_f)) = dispatch_request(
            &Request::ProcessKeys {
                keys: vec![(u32::from(b'f'), 0)],
            },
            &mut disallowed,
            &runtime,
            &voice,
            || unreachable!(),
        ) else {
            panic!("expected key response for opening composition");
        };
        assert_same_key_result(&disallowed_open_f, &baseline_open_f);
        let Response::Key(Some(disallowed_open_r)) = dispatch_request(
            &ctrl_alt_r,
            &mut disallowed,
            &runtime,
            &voice,
            || unreachable!(),
        ) else {
            panic!("expected key response for Ctrl+Alt+R during open composition");
        };
        assert_same_key_result(&disallowed_open_r, &baseline_open_r);
        assert!(!disallowed_open_r.accepted);
        assert!(!disallowed_open_r.state.voice_toggle);
        assert_eq!(disallowed_open_r.state.preedit, baseline_open_r.state.preedit);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn idle_session_hibernates_and_wakes_with_policy_and_generation_checks() {
        use std::sync::atomic::AtomicBool;

        struct StubEngine {
            composing: bool,
            voice_available: AtomicBool,
            policy: Mutex<Option<InputContextPolicy>>,
            context_ascii: Mutex<Option<Option<bool>>>,
        }

        impl StubEngine {
            fn new(composing: bool) -> Self {
                Self {
                    composing,
                    voice_available: AtomicBool::new(false),
                    policy: Mutex::new(None),
                    context_ascii: Mutex::new(None),
                }
            }
        }

        impl ServerSessionEngine for StubEngine {
            fn set_voice_available(&self, available: bool) {
                self.voice_available.store(available, Ordering::SeqCst);
            }
            fn process_keys(&self, _keys: &[(u32, u32)]) -> Option<KeyProcessResult> {
                None
            }
            fn process_enter(&self) -> Option<KeyProcessResult> {
                None
            }
            fn select_candidate_on_page(&self, _index: usize) -> Option<ImeState> {
                None
            }
            fn change_page(&self, _backward: bool) -> Option<ImeState> {
                None
            }
            fn reset(&self) -> Option<ImeState> {
                Some(self.state())
            }
            fn state(&self) -> ImeState {
                let mut state = ImeState::empty();
                if self.composing {
                    state.preedit = "abc".into();
                }
                state.ascii_mode = self.context_ascii.lock().flatten().unwrap_or(false);
                state
            }
            fn candidate_word_action(
                &self,
                _index: usize,
            ) -> Option<keytao_core::lua_action::LuaActionRequest> {
                None
            }
            fn set_input_policy(&self, policy: InputContextPolicy) -> Option<ImeState> {
                *self.policy.lock() = Some(policy);
                Some(self.state())
            }
            fn set_context_ascii_mode(&self, enabled: Option<bool>) -> Option<ImeState> {
                *self.context_ascii.lock() = Some(enabled);
                Some(self.state())
            }
            fn set_english_mode(&self, _enabled: bool) -> Result<ImeState, String> {
                *self.context_ascii.lock() = None;
                Ok(self.state())
            }
            fn key_left_to_application(&self, _keysym: u32, _mask: u32) {}
            fn mark_prediction_in_use(&self) {}
            fn forget_habit_suggestion(&self, _text: &str) -> Option<ImeState> {
                Some(self.state())
            }
        }

        let helper_dir = std::env::temp_dir().join(format!(
            "keytao-win-server-hibernate-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&helper_dir).unwrap();
        let helper_path = helper_dir.join(crate::voice::VOICE_HELPER_EXE);
        std::fs::write(&helper_path, b"stub").unwrap();
        let voice = VoiceManager::with_config(
            Some(keytao_voice::HelperSpec {
                program: helper_path,
                args: vec![],
                mic: true,
            }),
            crate::voice::SILENT_CLIENT_TIMEOUT,
            Arc::new(|| None),
        );
        let runtime = Mutex::new(Runtime {
            engine: Some(Arc::new(StubEngine::new(false))),
            generation: 5,
            ready: true,
            deploying: false,
            refreshing: false,
        });

        // 1. Mid-composition session refuses hibernation so user input is never lost.
        let mut busy = ClientSession {
            id: 1,
            voice_allowed: true,
            engine: Some(StubEngine::new(true)),
            generation: Some(5),
            ..ClientSession::default()
        };
        assert!(!busy.hibernate_if_idle());
        assert!(busy.has_live_engine());
        assert!(!busy.hibernated);

        // 2. Idle session hibernates, drops engine, and transparently wakes preserving
        // voice_allowed, saved_policy, and saved_context_ascii_mode.
        let mut idle = ClientSession::new(
            2,
            Some(false),
            Some(crate::voice::SECURITY_MANDATORY_MEDIUM_RID),
            voice.helper_exists(),
        );
        let wake_count = AtomicUsize::new(0);
        let create = || {
            wake_count.fetch_add(1, Ordering::SeqCst);
            Ok((StubEngine::new(false), 5, "keytao".into()))
        };
        assert!(matches!(
            dispatch_request(&Request::CreateSession, &mut idle, &runtime, &voice, create),
            Response::Handle { .. }
        ));
        let policy = InputContextPolicy {
            composing: false,
            learning: false,
            allow_explicit_word_actions: false,
        };
        assert!(matches!(
            dispatch_request(
                &Request::SetInputPolicy { policy },
                &mut idle,
                &runtime,
                &voice,
                || unreachable!()
            ),
            Response::State(Some(_))
        ));
        assert!(matches!(
            dispatch_request(
                &Request::SetContextAsciiMode {
                    enabled: Some(true)
                },
                &mut idle,
                &runtime,
                &voice,
                || unreachable!()
            ),
            Response::State(Some(_))
        ));

        assert!(idle.hibernate_if_idle());
        assert!(!idle.has_live_engine());
        assert!(idle.hibernated);

        let Response::State(Some(state)) = dispatch_request(
            &Request::Reset,
            &mut idle,
            &runtime,
            &voice,
            create,
        ) else {
            panic!("expected wake response");
        };
        assert_eq!(wake_count.load(Ordering::SeqCst), 2);
        assert!(idle.has_live_engine());
        assert!(!idle.hibernated);
        assert!(state.ascii_mode, "saved context ascii mode must be restored on wake");
        let woke = idle.engine.as_ref().unwrap();
        assert!(woke.voice_available.load(Ordering::SeqCst));
        assert_eq!(*woke.policy.lock(), Some(policy));
        assert_eq!(*woke.context_ascii.lock(), Some(Some(true)));

        // 3. Stale generation does NOT wake a hibernated session.
        assert!(idle.hibernate_if_idle());
        runtime.lock().generation = 6;
        let stale = dispatch_request(
            &Request::GetState,
            &mut idle,
            &runtime,
            &voice,
            || panic!("stale generation must not wake hibernated session"),
        );
        assert!(matches!(stale, Response::Err(EngineError::NotReady)));
        assert!(!idle.has_live_engine());
        let _ = std::fs::remove_dir_all(&helper_dir);
    }
}
