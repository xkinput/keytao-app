//! Unified post-commit prediction list table tests (Ai, Mixed, Habit),
//! loading-while-habits lifecycle tests, and Enter-ends-suggestions tests.

#[path = "support/smoke_fixture.rs"]
mod smoke_fixture;

use keytao_core::key_policy::{
    prediction_list_key_action, should_bypass_empty_composition, PredictionListKeyAction,
    XK_BACK_SPACE, XK_DELETE, XK_DOWN, XK_END, XK_ESCAPE, XK_HOME, XK_KP_ENTER, XK_LEFT,
    XK_RETURN, XK_RIGHT, XK_SPACE, XK_TAB, XK_UP,
};
use keytao_core::{
    english_mode, ImeRuntime, ImeRuntimeSession, ImeState, PredictionCancel, PredictionItem,
    PredictionKind, PredictionProvider, PredictionRequest, PredictionSource, RIME_MOD_ALT,
    RIME_MOD_CONTROL, RIME_MOD_LOCK, RIME_MOD_SHIFT, RIME_MOD_SUPER, RIME_RELEASE_MASK,
    RIME_REPEAT_MASK,
};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

static LIBRIME: Mutex<()> = Mutex::new(());
const TIMEOUT: Duration = Duration::from_secs(5);

struct FakeReq {
    _query: PredictionRequest,
    reply: Sender<Result<Vec<PredictionItem>, String>>,
}

struct FakeProvider {
    requests: Sender<FakeReq>,
    call_count: Arc<AtomicUsize>,
}

impl PredictionProvider for FakeProvider {
    fn predict(&self, request: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
        self.predict_cancellable(request, &PredictionCancel::new())
    }

    fn predict_cancellable(
        &self,
        request: &PredictionRequest,
        cancel: &PredictionCancel,
    ) -> Result<Vec<PredictionItem>, String> {
        self.call_count.fetch_add(1, Ordering::SeqCst);
        let (tx, rx) = mpsc::channel();
        self.requests
            .send(FakeReq {
                _query: request.clone(),
                reply: tx,
            })
            .map_err(|_| "receiver dropped".to_string())?;
        let deadline = std::time::Instant::now() + TIMEOUT;
        while std::time::Instant::now() < deadline {
            if cancel.is_cancelled() {
                return Err("cancelled".into());
            }
            match rx.recv_timeout(Duration::from_millis(15)) {
                Ok(res) => return res,
                Err(RecvTimeoutError::Timeout) => continue,
                Err(RecvTimeoutError::Disconnected) => return Err("sender dropped".into()),
            }
        }
        Err("reply timeout".into())
    }
}

fn items(words: &[&str]) -> Vec<PredictionItem> {
    words
        .iter()
        .map(|text| PredictionItem {
            text: (*text).into(),
            kind: PredictionKind::Phrase,
            replace: None,
            delete_chars: None,
            commit_text: None,
        })
        .collect()
}

struct TestFixture {
    _lock: MutexGuard<'static, ()>,
    dir: PathBuf,
    runtime: ImeRuntime,
    session: ImeRuntimeSession,
    arrivals: Receiver<()>,
    requests: Option<Receiver<FakeReq>>,
    provider_calls: Arc<AtomicUsize>,
}

impl TestFixture {
    fn new(settings_json: Option<&str>, with_ai: bool, extra_dict: &str) -> Self {
        Self::with_schema_patch(settings_json, with_ai, extra_dict, |_| {})
    }

    fn with_schema_patch(
        settings_json: Option<&str>,
        with_ai: bool,
        extra_dict: &str,
        patch_schema: impl FnOnce(&mut String),
    ) -> Self {
        let lock = LIBRIME.lock().unwrap_or_else(PoisonError::into_inner);
        let dir = smoke_fixture::scratch_dir("pred-unified");
        smoke_fixture::write(&dir).unwrap();
        if !extra_dict.is_empty() {
            let dict_path = dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID));
            let mut content = std::fs::read_to_string(&dict_path).unwrap();
            content.push_str(extra_dict);
            std::fs::write(&dict_path, content).unwrap();
        }
        let schema_path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let mut schema = std::fs::read_to_string(&schema_path).unwrap();
        patch_schema(&mut schema);
        std::fs::write(&schema_path, schema).unwrap();
        if let Some(json) = settings_json {
            std::fs::write(dir.join(english_mode::SETTINGS_FILE), json).unwrap();
        }
        let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy()).with_ime_host();
        runtime.init().unwrap();
        let provider_calls = Arc::new(AtomicUsize::new(0));
        let requests = if with_ai {
            let (tx, rx) = mpsc::channel();
            runtime.set_prediction_provider(Some(Arc::new(FakeProvider {
                requests: tx,
                call_count: Arc::clone(&provider_calls),
            })));
            Some(rx)
        } else {
            None
        };
        let session = runtime.create_session().unwrap();
        let (arr_tx, arr_rx) = mpsc::channel();
        session.set_state_callback(Some(Arc::new(move || {
            let _ = arr_tx.send(());
        })));
        Self {
            _lock: lock,
            dir,
            runtime,
            session,
            arrivals: arr_rx,
            requests,
            provider_calls,
        }
    }

    fn drain_arrivals(&self) {
        while self.arrivals.try_recv().is_ok() {}
    }

    fn drain_requests(&self) {
        if let Some(rx) = &self.requests {
            while let Ok(req) = rx.try_recv() {
                let _ = req.reply.send(Ok(Vec::new()));
            }
        }
    }

    fn commit_code(&self, code: &str, index: usize) -> ImeState {
        let keys: Vec<_> = code.bytes().map(|b| (u32::from(b), 0)).collect();
        self.session.process_keys_result(&keys).unwrap();
        self.session.select_candidate_on_page(index).unwrap()
    }

    fn wait_overlay(&self) -> ImeState {
        self.arrivals.recv_timeout(TIMEOUT).unwrap();
        self.session.peek_state()
    }
}

impl Drop for TestFixture {
    fn drop(&mut self) {
        self.drain_requests();
        self.runtime.set_prediction_provider(None);
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// Spawn a 3-item post-commit overlay of the requested `PredictionSource`.
fn spawn_overlay(f: &TestFixture, source: PredictionSource) -> ImeState {
    f.session.invalidate_prediction_context();
    f.drain_requests();
    f.drain_arrivals();
    match source {
        PredictionSource::Habit => {
            f.session.set_instant_habits(true);
            let st = f.commit_code("mt", 0);
            assert!(st.prediction && st.prediction_source == Some(PredictionSource::Habit));
            assert_eq!(st.candidates.len(), 3);
            st
        }
        PredictionSource::Ai => {
            f.session.set_instant_habits(false);
            let _ = f.commit_code("zs", 0);
            let rx = f.requests.as_ref().unwrap();
            let req = rx.recv_timeout(TIMEOUT).unwrap();
            req.reply.send(Ok(items(&["方案", "进度", "结果"]))).unwrap();
            let mut st = f.session.peek_state();
            while !st.prediction || st.prediction_loading {
                st = f.wait_overlay();
            }
            assert_eq!(st.prediction_source, Some(PredictionSource::Ai));
            assert_eq!(st.candidates.len(), 3);
            st
        }
        PredictionSource::Mixed => {
            f.session.set_instant_habits(true);
            let _ = f.commit_code("mt", 0);
            let rx = f.requests.as_ref().unwrap();
            let req = rx.recv_timeout(TIMEOUT).unwrap();
            // Return 1 AI item matching an existing habit so merged list is 1 AI + 2 habits = 3 Mixed items.
            req.reply.send(Ok(items(&["下午"]))).unwrap();
            let mut st = f.session.peek_state();
            while st.prediction_source != Some(PredictionSource::Mixed) || st.prediction_loading {
                st = f.wait_overlay();
            }
            assert!(st.prediction);
            assert_eq!(st.candidates.len(), 3);
            st
        }
    }
}

#[test]
fn unified_key_table_across_all_three_sources() {
    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":50,"composing":false},"inputHabits":{"enabled":true}}"#;
    let dict = "明天\tmt\n下午\txw\n开会\tkh\n见\tjn\n早上\tzs\n";
    let f = TestFixture::new(Some(settings), true, dict);

    // Seed habits for 明天 -> 下午 (x2), 开会 (x1), 见 (x1). Leave 早上 with no habits (AI-only).
    for (second, repeats) in [("xw", 2), ("kh", 1), ("jn", 1)] {
        for _ in 0..repeats {
            f.commit_code("mt", 0);
            f.drain_requests();
            f.commit_code(second, 0);
            f.drain_requests();
            f.session.invalidate_prediction_context();
        }
    }

    for source in [
        PredictionSource::Ai,
        PredictionSource::Mixed,
        PredictionSource::Habit,
    ] {
        // 1. Initial state: cloud_focused = true, select_keys = "123".
        let ov = spawn_overlay(&f, source);
        assert!(ov.cloud_focused, "{source:?} must start focused");
        assert_eq!(ov.select_keys.as_deref(), Some("123"), "{source:?} select_keys");

        // 2. Tab (plain and with CapsLock) commits highlighted (index 0).
        for mods in [0, RIME_MOD_LOCK] {
            let cur = spawn_overlay(&f, source);
            let res = f.session.process_key_result(XK_TAB, mods).unwrap();
            assert!(res.accepted, "{source:?} Tab mods={mods:#x} must be accepted");
            assert_eq!(res.state.committed.as_deref(), Some(cur.candidates[0].text.as_str()));
            assert!(!f.session.peek_state().prediction);
        }

        // 3. Digits 1..=3 commit entry 0..=2 (plain and CapsLock).
        for (idx, digit) in [b'1', b'2', b'3'].into_iter().enumerate() {
            for mods in [0, RIME_MOD_LOCK] {
                let cur = spawn_overlay(&f, source);
                let res = f.session.process_key_result(u32::from(digit), mods).unwrap();
                assert!(res.accepted, "{source:?} digit {} must be accepted", digit as char);
                assert_eq!(res.state.committed.as_deref(), Some(cur.candidates[idx].text.as_str()));
                assert!(!f.session.peek_state().prediction);
            }
        }

        // 4. Digits above count ('4', '9', '0') close list and pass through in same press.
        for digit in [b'4', b'9', b'0'] {
            let _ = spawn_overlay(&f, source);
            let res = f.session.process_key_result(u32::from(digit), 0).unwrap();
            assert!(!res.accepted, "{source:?} digit {} above count must pass through", digit as char);
            assert!(res.state.committed.is_none());
            assert!(!res.state.prediction && !f.session.peek_state().prediction);
        }

        // 5. Arrows ← ↑ / → ↓ move highlight and wrap around (CapsLock ignored).
        let cur = spawn_overlay(&f, source);
        let r1 = f.session.process_key_result(XK_RIGHT, 0).unwrap();
        assert!(r1.accepted && r1.state.prediction && r1.state.highlighted_candidate_index == 1);
        let r2 = f.session.process_key_result(XK_DOWN, RIME_MOD_LOCK).unwrap();
        assert!(r2.accepted && r2.state.prediction && r2.state.highlighted_candidate_index == 2);
        let r3 = f.session.process_key_result(XK_RIGHT, 0).unwrap();
        assert!(r3.accepted && r3.state.prediction && r3.state.highlighted_candidate_index == 0);
        let r4 = f.session.process_key_result(XK_LEFT, 0).unwrap();
        assert!(r4.accepted && r4.state.prediction && r4.state.highlighted_candidate_index == 2);
        let r5 = f.session.process_key_result(XK_UP, 0).unwrap();
        assert!(r5.accepted && r5.state.prediction && r5.state.highlighted_candidate_index == 1);

        // 6. Tab after arrow move commits the moved highlight (index 1).
        let tab_moved = f.session.process_key_result(XK_TAB, 0).unwrap();
        assert!(tab_moved.accepted);
        assert_eq!(tab_moved.state.committed.as_deref(), Some(cur.candidates[1].text.as_str()));

        // 7. Esc closes list and is consumed.
        let _ = spawn_overlay(&f, source);
        let esc = f.session.process_key_result(XK_ESCAPE, 0).unwrap();
        assert!(esc.accepted && !esc.state.prediction && esc.state.committed.is_none());

        // 8. Space / Enter / KP_Enter WITHOUT moving highlight -> close list and pass through.
        let _ = spawn_overlay(&f, source);
        assert!(f.session.should_bypass_key(XK_SPACE, 0), "{source:?} unmoved Space bypasses");
        assert!(!f.session.peek_state().prediction);

        let _ = spawn_overlay(&f, source);
        let sp = f.session.process_key_result(XK_SPACE, 0).unwrap();
        assert!(!sp.accepted && sp.state.committed.is_none() && !sp.state.prediction);

        let _ = spawn_overlay(&f, source);
        assert!(f.session.should_bypass_key(XK_RETURN, 0), "{source:?} unmoved Enter bypasses");
        assert!(!f.session.peek_state().prediction);

        let _ = spawn_overlay(&f, source);
        let ent = f.session.process_enter().unwrap();
        assert!(!ent.accepted && ent.state.committed.is_none() && !ent.state.prediction);

        let _ = spawn_overlay(&f, source);
        let kp = f.session.process_key_result(XK_KP_ENTER, 0).unwrap();
        assert!(!kp.accepted && kp.state.committed.is_none() && !kp.state.prediction);

        // 9. Space / Enter / KP_Enter AFTER arrow move (`selection_explicit`) -> take highlighted entry!
        let cur = spawn_overlay(&f, source);
        f.session.process_key_result(XK_RIGHT, 0).unwrap(); // index 1
        assert!(!f.session.should_bypass_key(XK_SPACE, 0), "{source:?} moved Space must not bypass");
        let sp_moved = f.session.process_key_result(XK_SPACE, 0).unwrap();
        assert!(sp_moved.accepted && sp_moved.state.committed.as_deref() == Some(cur.candidates[1].text.as_str()));

        let cur = spawn_overlay(&f, source);
        f.session.process_key_result(XK_DOWN, 0).unwrap(); // index 1
        assert!(!f.session.should_bypass_key(XK_RETURN, 0), "{source:?} moved Enter must not bypass");
        let ent_moved = f.session.process_enter().unwrap();
        assert!(ent_moved.accepted && ent_moved.state.committed.as_deref() == Some(cur.candidates[1].text.as_str()));

        let cur = spawn_overlay(&f, source);
        f.session.process_key_result(XK_LEFT, 0).unwrap(); // wraps to index 2
        let kp_moved = f.session.process_key_result(XK_KP_ENTER, 0).unwrap();
        assert!(kp_moved.accepted && kp_moved.state.committed.as_deref() == Some(cur.candidates[2].text.as_str()));

        // 10. Non-owned nonstarter keys (Backspace, Delete, Home, End) bypass & close list on press.
        for sym in [XK_BACK_SPACE, XK_DELETE, XK_HOME, XK_END] {
            let ov = spawn_overlay(&f, source);
            assert!(
                should_bypass_empty_composition(sym, 0, &ov),
                "{source:?} key {sym:#x} must bypass"
            );
            assert!(f.session.should_bypass_key(sym, 0));
            assert!(!f.session.peek_state().prediction);
        }

        // 11. Letters and punctuation close list and reach Rime in the same press.
        let _ = spawn_overlay(&f, source);
        let letter = f.session.process_key_result(b'm'.into(), 0).unwrap();
        assert!(letter.accepted && !letter.state.prediction && letter.state.preedit == "m");
        f.session.clear_composition();

        let _ = spawn_overlay(&f, source);
        let punct = f.session.process_key_result(b','.into(), 0).unwrap();
        assert!(!punct.state.prediction && !f.session.peek_state().prediction);

        // 12. Chords (Ctrl+C, Shift+Tab, Shift+Left, Alt+Left, Super+V) close list and pass through.
        for (sym, mods) in [
            (b'c' as u32, RIME_MOD_CONTROL),
            (XK_TAB, RIME_MOD_SHIFT),
            (XK_LEFT, RIME_MOD_SHIFT),
            (XK_LEFT, RIME_MOD_ALT),
            (b'v' as u32, RIME_MOD_SUPER),
            (XK_DELETE, RIME_MOD_CONTROL | RIME_MOD_SHIFT),
        ] {
            let ov = spawn_overlay(&f, source);
            assert_eq!(prediction_list_key_action(sym, mods, &ov, false), None);
            if !f.session.should_bypass_key(sym, mods) {
                let res = f.session.process_key_result(sym, mods).unwrap();
                assert!(!res.accepted, "{source:?} chord ({sym:#x},{mods:#x}) must not be accepted");
            }
            assert!(!f.session.peek_state().prediction);
        }

        // 13. Shift/Ctrl + Delete/Backspace policy check: Habit & Mixed -> ForgetHabit, Ai -> None.
        let ov = spawn_overlay(&f, source);
        let expected_forget = matches!(source, PredictionSource::Habit | PredictionSource::Mixed)
            .then_some(PredictionListKeyAction::ForgetHabit);
        for mods in [RIME_MOD_SHIFT, RIME_MOD_CONTROL] {
            for sym in [XK_DELETE, XK_BACK_SPACE] {
                assert_eq!(
                    prediction_list_key_action(sym, mods, &ov, false),
                    expected_forget,
                    "{source:?} forget chord ({sym:#x},{mods:#x})"
                );
            }
        }

        // 14. Key releases NEVER close the list.
        let _ = spawn_overlay(&f, source);
        for sym in [XK_TAB, XK_ESCAPE, XK_SPACE, XK_RETURN, XK_BACK_SPACE, b'1' as u32, b'a' as u32] {
            let rel = f
                .session
                .process_key_result(sym, RIME_RELEASE_MASK)
                .unwrap();
            assert!(
                rel.state.prediction && f.session.peek_state().prediction,
                "{source:?} release {sym:#x} must not close list"
            );
        }
    }
}

#[test]
fn habit_list_publishes_loading_while_ai_runs_and_stops_on_every_ending() {
    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":50,"composing":false},"inputHabits":{"enabled":true}}"#;
    let dict = "明天\tmt\n下午\txw\n开会\tkh\n";
    let f = TestFixture::new(Some(settings), true, dict);
    f.session.set_instant_habits(true);

    // Learn 明天 -> 下午, 开会.
    f.commit_code("mt", 0);
    f.drain_requests();
    f.commit_code("xw", 0);
    f.drain_requests();
    f.session.invalidate_prediction_context();
    f.commit_code("mt", 0);
    f.drain_requests();
    f.commit_code("kh", 0);
    f.drain_requests();
    f.session.invalidate_prediction_context();

    let rx = f.requests.as_ref().unwrap();

    // Case A: AI finishes with empty answer -> habit list stays, loading returns to false.
    f.drain_arrivals();
    let initial = f.commit_code("mt", 0);
    assert!(initial.prediction && initial.prediction_source == Some(PredictionSource::Habit));
    let req = rx.recv_timeout(TIMEOUT).unwrap();
    let loading_state = f.wait_overlay();
    assert!(loading_state.prediction && loading_state.prediction_loading);
    assert_eq!(loading_state.candidates.len(), 2);

    req.reply.send(Ok(Vec::new())).unwrap();
    let finished = f.wait_overlay();
    assert!(finished.prediction && !finished.prediction_loading);
    assert_eq!(finished.prediction_source, Some(PredictionSource::Habit));
    assert_eq!(finished.candidates.len(), 2);

    // Case B: AI fails with error -> habit list stays, loading returns to false.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    let _ = f.commit_code("mt", 0);
    let req = rx.recv_timeout(TIMEOUT).unwrap();
    let loading_state = f.wait_overlay();
    assert!(loading_state.prediction && loading_state.prediction_loading);

    req.reply.send(Err("timeout".into())).unwrap();
    let finished = f.wait_overlay();
    assert!(finished.prediction && !finished.prediction_loading);
    assert_eq!(finished.prediction_source, Some(PredictionSource::Habit));

    // Case C: Arrow press while AI is thinking moves highlight, stops loading, and blocks AI swap.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    let _ = f.commit_code("mt", 0);
    let req = rx.recv_timeout(TIMEOUT).unwrap();
    let loading_state = f.wait_overlay();
    assert!(loading_state.prediction_loading);

    let moved = f.session.process_key_result(XK_RIGHT, 0).unwrap();
    assert!(moved.accepted && moved.state.prediction && !moved.state.prediction_loading);
    assert_eq!(moved.state.highlighted_candidate_index, 1);

    req.reply.send(Ok(items(&["不会被替换"]))).unwrap();
    assert!(matches!(
        f.arrivals.recv_timeout(Duration::from_millis(200)),
        Err(RecvTimeoutError::Timeout)
    ));
    let after = f.session.peek_state();
    assert_eq!(after.prediction_source, Some(PredictionSource::Habit));
    assert!(!after.prediction_loading);
    assert_eq!(after.highlighted_candidate_index, 1);

    // Case D: Digit '2' while AI is thinking takes visible item immediately.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    let _ = f.commit_code("mt", 0);
    let req = rx.recv_timeout(TIMEOUT).unwrap();
    let loading_state = f.wait_overlay();
    assert!(loading_state.prediction_loading);
    let second_text = loading_state.candidates[1].text.clone();
    let digit2 = f.session.process_key_result(b'2'.into(), 0).unwrap();
    assert!(digit2.accepted && digit2.state.committed.as_deref() == Some(second_text.as_str()));
    let _ = req.reply.send(Ok(items(&["晚到的结果"])));
}

#[test]
fn enter_commit_suppresses_all_suggestions_and_ai_requests() {
    let dict = "明天\tmt\n下午\txw\n开会\tkh\n";

    // Test both Auto trigger and Space trigger.
    for trigger in ["auto", "space"] {
        let settings = format!(
            r#"{{"cloudPrediction":{{"enabled":true,"delayMs":50,"composing":false,"trigger":"{trigger}"}},"inputHabits":{{"enabled":true}}}}"#
        );
        let f = TestFixture::new(Some(&settings), true, dict);
        f.session.set_instant_habits(true);
        let rx = f.requests.as_ref().unwrap();

        // Seed habit 明天 -> 下午, 开会.
        f.commit_code("mt", 0);
        f.drain_requests();
        f.commit_code("xw", 0);
        f.drain_requests();
        f.session.invalidate_prediction_context();
        f.commit_code("mt", 0);
        f.drain_requests();
        f.commit_code("kh", 0);
        f.drain_requests();
        f.session.invalidate_prediction_context();

        // 1. Raw code / English letters committed via process_enter (Return & KP_Enter route here on every platform).
        f.session.invalidate_prediction_context();
        f.drain_requests();
        f.drain_arrivals();
        f.session
            .process_keys_result(&[(b'm'.into(), 0), (b't'.into(), 0)])
            .unwrap();
        let raw_state = f.session.process_enter().unwrap().state;
        assert_eq!(raw_state.committed.as_deref(), Some("mt"), "{trigger} raw commit");
        assert!(!raw_state.prediction && !raw_state.prediction_loading);
        assert!(matches!(
            rx.recv_timeout(Duration::from_millis(200)),
            Err(RecvTimeoutError::Timeout)
        ));
        if trigger == "space" {
            let sp = f.session.process_key_result(XK_SPACE, 0).unwrap();
            assert!(!sp.accepted);
            assert!(matches!(
                rx.recv_timeout(Duration::from_millis(150)),
                Err(RecvTimeoutError::Timeout)
            ));
        }

        // 2. English letters / inline English ("hello") committed with process_enter.
        f.session.invalidate_prediction_context();
        f.drain_requests();
        f.drain_arrivals();
        for ch in "hello".bytes() {
            f.session.process_key_result(u32::from(ch), 0).unwrap();
        }
        let inline_state = f.session.process_enter().unwrap().state;
        assert_eq!(
            inline_state.committed.as_deref(),
            Some("hello"),
            "{trigger} inline English commit"
        );
        assert!(!inline_state.prediction && !inline_state.prediction_loading);
        assert!(matches!(
            rx.recv_timeout(Duration::from_millis(200)),
            Err(RecvTimeoutError::Timeout)
        ));

        // 3. Highlighted suggestion confirmed with process_enter AND XK_KP_ENTER after arrow key.
        //    Also verifies an already-running AI request from before Enter never opens a list afterwards.
        for enter_kind in ["process_enter", "kp_enter"] {
            f.session.invalidate_prediction_context();
            f.drain_requests();
            f.drain_arrivals();
            let shown = f.commit_code("mt", 0);
            assert!(shown.prediction);
            let pending_before_enter = rx.try_recv().ok();
            f.session.process_key_result(XK_RIGHT, 0).unwrap();
            let sug_enter = if enter_kind == "process_enter" {
                f.session.process_enter().unwrap().state
            } else {
                f.session.process_key_result(XK_KP_ENTER, 0).unwrap().state
            };
            assert!(
                sug_enter.committed.is_some(),
                "{trigger}/{enter_kind} suggestion commit"
            );
            assert!(!sug_enter.prediction && !sug_enter.prediction_loading);
            if let Some(old_req) = pending_before_enter {
                let _ = old_req.reply.send(Ok(items(&["旧请求不应弹出"])));
            }
            assert!(matches!(
                rx.recv_timeout(Duration::from_millis(200)),
                Err(RecvTimeoutError::Timeout)
            ));
            assert!(!f.session.peek_state().prediction);
            assert!(!f.session.peek_state().prediction_loading);
        }

        // 4. Next word committed via Space brings suggestions again as usual!
        f.session.invalidate_prediction_context();
        f.drain_requests();
        f.drain_arrivals();
        f.session.process_keys_result(&[(b'm'.into(), 0), (b't'.into(), 0)]).unwrap();
        let space_commit = f.session.process_key_result(XK_SPACE, 0).unwrap();
        assert_eq!(space_commit.state.committed.as_deref(), Some("明天"));
        assert!(
            space_commit.state.prediction,
            "{trigger}: commit via Space after Enter must restore habit suggestions"
        );
        if trigger == "auto" {
            let ai_req = rx.recv_timeout(TIMEOUT).unwrap();
            let _ = ai_req.reply.send(Ok(items(&["继续"])));
        }
    }
}

/// M1 regression proof: Linux backends send Shift_L/Shift_R presses straight to
/// `process_key_result`. A modifier-only press must preserve the open overlay,
/// loading state, and `selection_explicit` so Shift+Delete / Shift+Backspace
/// can forget habit entries and solo-Shift over an open list keeps it visible.
#[test]
fn shift_press_preserves_overlay_for_linux_forget_chord_and_solo_shift() {
    const XK_SHIFT_L: u32 = 0xffe1;
    const XK_SHIFT_R: u32 = 0xffe2;
    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":50,"composing":false},"inputHabits":{"enabled":true}}"#;
    let dict = "明天\tmt\n下午\txw\n开会\tkh\n见\tjn\n早上\tzs\n";
    let f = TestFixture::new(Some(settings), true, dict);

    let seed_habits = || {
        for (second, repeats) in [("xw", 2), ("kh", 1), ("jn", 1)] {
            for _ in 0..repeats {
                f.commit_code("mt", 0);
                f.drain_requests();
                f.commit_code(second, 0);
                f.drain_requests();
                f.session.invalidate_prediction_context();
            }
        }
    };

    for (source, shift_sym, delete_sym) in [
        (PredictionSource::Habit, XK_SHIFT_L, XK_DELETE),
        (PredictionSource::Mixed, XK_SHIFT_R, XK_BACK_SPACE),
    ] {
        f.session.invalidate_prediction_context();
        seed_habits();
        let ov = spawn_overlay(&f, source);
        assert_eq!(ov.candidates.len(), 3);
        let first_word = ov.candidates[0].text.clone();

        // Holding Shift before pressing Delete/Backspace preserves the overlay
        // so the forget chord succeeds and actually forgets the highlighted word.
        let shift_down = f.session.process_key_result(shift_sym, 0).unwrap();
        assert!(
            shift_down.state.prediction && f.session.peek_state().prediction,
            "{source:?}: Shift press must preserve prediction overlay"
        );
        let forget = f
            .session
            .process_key_result(delete_sym, RIME_MOD_SHIFT)
            .unwrap();
        assert!(
            forget.accepted,
            "{source:?}: Shift+Delete/BackSpace must be accepted after Shift press"
        );
        assert!(
            !forget.state.candidates.iter().any(|c| c.text == first_word),
            "{source:?}: forgotten word must be removed immediately"
        );

        // Break the previous chain before re-triggering "明天" so we don't learn 明天 -> 明天.
        f.session.invalidate_prediction_context();
        f.drain_requests();
        let again = f.commit_code("mt", 0);
        assert!(
            !again.candidates.iter().any(|c| c.text == first_word),
            "{source:?}: {first_word} must stay forgotten on next trigger"
        );
        f.session.invalidate_prediction_context();
        f.drain_requests();
    }

    // Solo Shift press+release keeps the overlay intact, and Shift press+release
    // after arrow movement preserves `selection_explicit` for Space/Enter.
    seed_habits();
    let ov = spawn_overlay(&f, PredictionSource::Ai);
    f.session.process_key_result(XK_RIGHT, 0).unwrap();
    let shift_down = f.session.process_key_result(XK_SHIFT_L, 0).unwrap();
    assert!(shift_down.state.prediction && shift_down.state.highlighted_candidate_index == 1);
    let shift_up = f
        .session
        .process_key_result(XK_SHIFT_L, RIME_RELEASE_MASK)
        .unwrap();
    assert!(shift_up.state.prediction && shift_up.state.highlighted_candidate_index == 1);
    let space_take = f.session.process_key_result(XK_SPACE, 0).unwrap();
    assert!(
        space_take.accepted
            && space_take.state.committed.as_deref() == Some(ov.candidates[1].text.as_str()),
        "selection_explicit must survive a Shift press+release"
    );
}

/// M2 regression proof: Linux keypad digits XK_KP_1..=XK_KP_9 with NumLock (Mod2)
/// select entries 1..=N across Ai, Mixed, and Habit; above-count, KP_0, and chords
/// dismiss and pass through.
#[test]
fn linux_keypad_digits_with_numlock_select_entries_across_all_sources() {
    const XK_KP_0: u32 = 0xffb0;
    const XK_KP_1: u32 = 0xffb1;
    const XK_KP_2: u32 = 0xffb2;
    const XK_KP_3: u32 = 0xffb3;
    const XK_KP_4: u32 = 0xffb4;
    const MOD2_NUMLOCK: u32 = 0x10;

    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":50,"composing":false},"inputHabits":{"enabled":true}}"#;
    let dict = "明天\tmt\n下午\txw\n开会\tkh\n见\tjn\n早上\tzs\n";
    let f = TestFixture::new(Some(settings), true, dict);
    for (second, repeats) in [("xw", 2), ("kh", 1), ("jn", 1)] {
        for _ in 0..repeats {
            f.commit_code("mt", 0);
            f.drain_requests();
            f.commit_code(second, 0);
            f.drain_requests();
            f.session.invalidate_prediction_context();
        }
    }

    for source in [
        PredictionSource::Ai,
        PredictionSource::Mixed,
        PredictionSource::Habit,
    ] {
        for (idx, kp) in [XK_KP_1, XK_KP_2, XK_KP_3].into_iter().enumerate() {
            for mods in [0, MOD2_NUMLOCK, MOD2_NUMLOCK | RIME_MOD_LOCK] {
                let ov = spawn_overlay(&f, source);
                assert_eq!(
                    prediction_list_key_action(kp, mods, &ov, false),
                    Some(PredictionListKeyAction::Accept(idx)),
                    "{source:?}: XK_KP digit {kp:#x} mods={mods:#x} must map to Accept({idx})"
                );
                let res = f.session.process_key_result(kp, mods).unwrap();
                assert!(
                    res.accepted && res.state.committed.as_deref() == Some(ov.candidates[idx].text.as_str()),
                    "{source:?}: XK_KP digit {kp:#x} must commit candidate {idx}"
                );
                assert!(!f.session.peek_state().prediction);
            }
        }

        for (kp, mods) in [
            (XK_KP_4, MOD2_NUMLOCK),
            (XK_KP_0, MOD2_NUMLOCK),
            (XK_KP_1, MOD2_NUMLOCK | RIME_MOD_SHIFT),
            (XK_KP_1, MOD2_NUMLOCK | RIME_MOD_CONTROL),
        ] {
            let ov = spawn_overlay(&f, source);
            assert_eq!(prediction_list_key_action(kp, mods, &ov, false), None);
            let res = f.session.process_key_result(kp, mods).unwrap();
            assert!(!res.accepted && res.state.committed.is_none() && !f.session.peek_state().prediction);
        }
    }
}

/// M3 regression proof: clearing a visible loading-only state via
/// `key_left_to_application`, `invalidate_prediction_context`, or
/// `discard_prediction_after_delete` must notify `state_callback` so frontends
/// hide the loading panel and stop their animation timers.
#[test]
fn loading_end_publishes_state_callback_on_key_left_invalidate_and_delete() {
    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":20,"composing":false},"inputHabits":{"enabled":false}}"#;
    let dict = "早上\tzs\n";
    let f = TestFixture::new(Some(settings), true, dict);
    f.session.set_instant_habits(false);
    let rx = f.requests.as_ref().unwrap();

    let enter_loading = || {
        f.drain_requests();
        f.drain_arrivals();
        let _ = f.commit_code("zs", 0);
        let req = rx.recv_timeout(TIMEOUT).unwrap();
        f.arrivals.recv_timeout(TIMEOUT).unwrap();
        let loading = f.session.peek_state();
        assert!(!loading.prediction && loading.prediction_loading);
        assert!(loading.has_visible_prediction());
        f.drain_arrivals();
        req
    };

    // 1. key_left_to_application(XK_BACK_SPACE) (delete path)
    let _req1 = enter_loading();
    f.session.key_left_to_application(XK_BACK_SPACE, 0);
    assert!(!f.session.peek_state().has_visible_prediction());
    f.arrivals
        .recv_timeout(TIMEOUT)
        .expect("key_left_to_application(BackSpace) must notify state_callback when clearing loading");

    // 2. key_left_to_application(plain char) (non-clear-context path)
    let _req2 = enter_loading();
    f.session.key_left_to_application(b'x'.into(), 0);
    assert!(!f.session.peek_state().has_visible_prediction());
    f.arrivals
        .recv_timeout(TIMEOUT)
        .expect("key_left_to_application(plain char) must notify state_callback when clearing loading");

    // 3. invalidate_prediction_context()
    let _req3 = enter_loading();
    f.session.invalidate_prediction_context();
    assert!(!f.session.peek_state().has_visible_prediction());
    f.arrivals
        .recv_timeout(TIMEOUT)
        .expect("invalidate_prediction_context must notify state_callback when clearing loading");

    // 4. discard_prediction_after_delete()
    let _req4 = enter_loading();
    f.session.discard_prediction_after_delete();
    assert!(!f.session.peek_state().has_visible_prediction());
    f.arrivals
        .recv_timeout(TIMEOUT)
        .expect("discard_prediction_after_delete must notify state_callback when clearing loading");
}

/// Reviewer Proof 4: Enter confirming a candidate (`Return: confirm` / `KP_Enter: confirm`),
/// 4th-code auto-commit (`auto_select`) followed by unmoved Enter for newline, and
/// composing AI candidate confirmed with Enter.
#[test]
fn enter_candidate_confirm_auto_commit_and_composing_ai_confirm() {
    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":40,"composing":false},"inputHabits":{"enabled":true}}"#;
    let dict = "明天\tmt\n下午\txw\n开会\tkh\n键道\tjdli\n";
    let f = TestFixture::with_schema_patch(Some(settings), true, dict, |schema| {
        schema.push_str(
            "\neditor:\n  bindings:\n    Return: confirm\n    KP_Enter: confirm\nspeller:\n  alphabet: zyxwvutsrqponmlkjihgfedcba\n  max_code_length: 4\n  auto_select: true\n",
        );
    });
    f.session.set_instant_habits(true);
    let rx = f.requests.as_ref().unwrap();

    // Seed habits: 明天 -> 下午, 键道 -> 开会.
    f.commit_code("mt", 0);
    f.drain_requests();
    f.commit_code("xw", 0);
    f.drain_requests();
    f.session.invalidate_prediction_context();
    f.commit_code("jdli", 0);
    f.drain_requests();
    f.commit_code("kh", 0);
    f.drain_requests();
    f.session.invalidate_prediction_context();

    // 4a. Return and KP_Enter confirm candidate "明天" -> no list, no loading, no AI request.
    for use_kp in [false, true] {
        f.session.invalidate_prediction_context();
        f.drain_requests();
        f.drain_arrivals();
        let calls_before = f.provider_calls.load(Ordering::SeqCst);
        f.session
            .process_keys_result(&[(b'm'.into(), 0), (b't'.into(), 0)])
            .unwrap();
        let enter_res = if use_kp {
            f.session.process_key_result(XK_KP_ENTER, 0).unwrap()
        } else {
            f.session.process_enter().unwrap()
        };
        assert!(enter_res.accepted);
        assert_eq!(enter_res.state.committed.as_deref(), Some("明天"));
        assert!(!enter_res.state.has_visible_prediction());
        assert!(matches!(
            rx.recv_timeout(Duration::from_millis(180)),
            Err(RecvTimeoutError::Timeout)
        ));
        assert_eq!(f.provider_calls.load(Ordering::SeqCst), calls_before);
    }

    // 4b. 4-code auto_select ("jdli" -> "键道") opens habit list; unmoved Enter closes list & passes through.
    f.session.invalidate_prediction_context();
    f.drain_requests();
    f.drain_arrivals();
    let mut last = None;
    for b in b"jdli" {
        last = f.session.process_key_result(u32::from(*b), 0);
    }
    let auto_state = last.unwrap().state;
    assert_eq!(auto_state.committed.as_deref(), Some("键道"));
    assert!(auto_state.prediction && auto_state.candidates[0].text == "开会");
    let newline = f.session.process_enter().unwrap();
    assert!(!newline.accepted && newline.state.committed.is_none() && !newline.state.prediction);
    assert!(!f.session.peek_state().prediction);

    // 4c. Composing AI candidate confirmed with Enter -> no follow-up list or AI request.
    let comp_settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":20,"composing":true},"inputHabits":{"enabled":true}}"#;
    drop(f);
    let f2 = TestFixture::new(Some(comp_settings), true, dict);
    f2.session.set_instant_habits(true);
    let rx2 = f2.requests.as_ref().unwrap();
    f2.commit_code("mt", 0);
    f2.drain_requests();
    f2.commit_code("xw", 0);
    f2.drain_requests();
    f2.session.invalidate_prediction_context();
    f2.drain_requests();
    f2.drain_arrivals();

    f2.session.process_key_result(b'm'.into(), 0).unwrap();
    f2.session.process_key_result(b't'.into(), 0).unwrap();
    let comp_req = rx2.recv_timeout(TIMEOUT).unwrap();
    comp_req.reply.send(Ok(items(&["明天见"]))).unwrap();
    let mut comp_state = f2.session.peek_state();
    while comp_state.cloud_start.is_none() {
        comp_state = f2.wait_overlay();
    }
    let focused = f2.session.process_key_result(XK_TAB, 0).unwrap();
    assert!(focused.accepted && focused.state.cloud_focused);
    let calls_before = f2.provider_calls.load(Ordering::SeqCst);
    let comp_enter = f2.session.process_enter().unwrap();
    assert!(comp_enter.accepted && comp_enter.state.committed.as_deref() == Some("明天见"));
    assert!(!comp_enter.state.has_visible_prediction());
    assert!(matches!(
        rx2.recv_timeout(Duration::from_millis(180)),
        Err(RecvTimeoutError::Timeout)
    ));
    assert_eq!(f2.provider_calls.load(Ordering::SeqCst), calls_before);
}

/// Reviewer Proof 5: key repeat, Shift+digit, CapsLock+NumLock on all three
/// sources, and highlight stability after AI reorders before arrow navigation.
#[test]
fn repeat_shift_digit_capslock_and_highlight_stability() {
    const MOD2_NUMLOCK: u32 = 0x10;
    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":40,"composing":false},"inputHabits":{"enabled":true}}"#;
    let dict = "明天\tmt\n下午\txw\n开会\tkh\n见\tjn\n早上\tzs\n";
    let f = TestFixture::new(Some(settings), true, dict);
    for (second, repeats) in [("xw", 2), ("kh", 1), ("jn", 1)] {
        for _ in 0..repeats {
            f.commit_code("mt", 0);
            f.drain_requests();
            f.commit_code(second, 0);
            f.drain_requests();
            f.session.invalidate_prediction_context();
        }
    }

    for source in [
        PredictionSource::Ai,
        PredictionSource::Mixed,
        PredictionSource::Habit,
    ] {
        let cur = spawn_overlay(&f, source);
        let r1 = f
            .session
            .process_key_result(XK_RIGHT, RIME_REPEAT_MASK | RIME_MOD_LOCK | MOD2_NUMLOCK)
            .unwrap();
        assert!(r1.accepted && r1.state.highlighted_candidate_index == 1);
        let r2 = f
            .session
            .process_key_result(XK_RIGHT, RIME_REPEAT_MASK)
            .unwrap();
        assert!(r2.accepted && r2.state.highlighted_candidate_index == 2);
        let take = f
            .session
            .process_key_result(XK_TAB, RIME_MOD_LOCK | MOD2_NUMLOCK)
            .unwrap();
        assert!(
            take.accepted && take.state.committed.as_deref() == Some(cur.candidates[2].text.as_str())
        );

        // Shift+1 / '!' closes list and never selects entry 0.
        for sym in [b'!' as u32, b'1' as u32] {
            let cur = spawn_overlay(&f, source);
            let res = f.session.process_key_result(sym, RIME_MOD_SHIFT).unwrap();
            assert_ne!(res.state.committed.as_deref(), Some(cur.candidates[0].text.as_str()));
            assert!(!res.state.prediction && !f.session.peek_state().prediction);
        }

        // Ctrl/Alt/Super chords close list and are not accepted.
        for (sym, mods) in [
            (b'1' as u32, RIME_MOD_CONTROL),
            (b'1' as u32, RIME_MOD_ALT),
            (b'1' as u32, RIME_MOD_SUPER),
            (XK_SPACE, RIME_MOD_CONTROL),
            (XK_RETURN, RIME_MOD_SHIFT),
            (XK_RETURN, RIME_MOD_CONTROL),
            (XK_RETURN, RIME_MOD_ALT),
        ] {
            let ov = spawn_overlay(&f, source);
            assert_eq!(prediction_list_key_action(sym, mods, &ov, true), None);
            if !f.session.should_bypass_key(sym, mods) {
                let res = f.session.process_key_result(sym, mods).unwrap();
                assert!(!res.accepted);
            }
            assert!(!f.session.peek_state().prediction);
        }
    }

    // Highlight stability: AI reorders before arrow move -> user moves to index 1 -> Enter takes index 1.
    f.session.invalidate_prediction_context();
    f.drain_requests();
    f.drain_arrivals();
    f.session.set_instant_habits(true);
    let _ = f.commit_code("mt", 0);
    let req = f.requests.as_ref().unwrap().recv_timeout(TIMEOUT).unwrap();
    req.reply.send(Ok(items(&["新词一", "下午"]))).unwrap();
    let mut merged = f.session.peek_state();
    while merged.prediction_source != Some(PredictionSource::Mixed) || merged.prediction_loading {
        merged = f.wait_overlay();
    }
    assert_eq!(merged.candidates[0].text, "新词一");
    assert_eq!(merged.candidates[1].text, "下午");
    let moved = f.session.process_key_result(XK_RIGHT, 0).unwrap();
    assert_eq!(moved.state.highlighted_candidate_index, 1);
    let enter_take = f.session.process_enter().unwrap();
    assert!(enter_take.accepted && enter_take.state.committed.as_deref() == Some("下午"));
}

/// Phones show own words with the commit itself; the AI answer then supplements them, both
/// after a typed word and after a tapped suggestion, exactly as on a PC.
#[test]
fn phone_own_words_are_followed_by_ai_after_typing_and_after_a_tap() {
    let settings =
        r#"{"cloudPrediction":{"enabled":true,"delayMs":50},"inputHabits":{"enabled":true}}"#;
    let dict = "明天\tmt\n下午\txw\n开会\tkh\n";
    let f = TestFixture::new(Some(settings), true, dict);
    f.session.set_instant_habits(true);
    for _ in 0..2 {
        for code in ["mt", "xw", "kh"] {
            f.commit_code(code, 0);
            f.drain_requests();
        }
        f.session.invalidate_prediction_context();
    }
    let rx = f.requests.as_ref().unwrap();
    let follow = |shown: ImeState, own: &str, ai: &str| -> ImeState {
        assert_eq!(shown.prediction_source, Some(PredictionSource::Habit));
        assert_eq!(shown.candidates[0].text, own);
        let req = loop {
            let req = rx.recv_timeout(TIMEOUT).unwrap();
            if req._query.composing.is_none() {
                break req;
            }
            let _ = req.reply.send(Ok(Vec::new()));
        };
        assert_eq!(req._query.habits, [own]);
        let mut st = f.session.peek_state();
        while !st.prediction_loading {
            st = f.wait_overlay();
        }
        req.reply.send(Ok(items(&[ai]))).unwrap();
        while st.prediction_source != Some(PredictionSource::Mixed) || st.prediction_loading {
            st = f.wait_overlay();
        }
        let texts: Vec<_> = st.candidates.iter().map(|c| c.text.as_str()).collect();
        assert_eq!(texts, [ai, own]);
        st
    };
    f.drain_arrivals();
    let typed = f.commit_code("mt", 0);
    follow(typed, "下午", "上午");
    f.session.mark_prediction_in_use();
    let tapped = f.session.select_candidate_on_page(1).unwrap();
    assert_eq!(tapped.committed.as_deref(), Some("下午"));
    follow(tapped, "开会", "三点");
}
