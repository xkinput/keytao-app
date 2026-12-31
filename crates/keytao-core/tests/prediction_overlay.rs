//! Prediction behavior through a real librime session and a controlled provider.

#[path = "support/smoke_fixture.rs"]
mod smoke_fixture;

use keytao_core::key_policy::{
    candidate_arrow_key, CandidatePanelLayout, XK_BACK_SPACE, XK_DOWN, XK_ESCAPE, XK_LEFT,
    XK_RETURN, XK_RIGHT, XK_SPACE, XK_TAB, XK_UP,
};
use keytao_core::{
    english_mode, ComposingSnapshot, ImeRuntime, ImeRuntimeSession, ImeState, InputContextPolicy,
    KeyProcessResult, PredictionItem, PredictionKind, PredictionProvider, PredictionRequest,
    RIME_MOD_CONTROL, RIME_MOD_SUPER, RIME_RELEASE_MASK,
};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

static LIBRIME: Mutex<()> = Mutex::new(());
const TIMEOUT: Duration = Duration::from_secs(5);
const QUIET: Duration = Duration::from_millis(350);
const AUTO: &str = r#"{"enabled":true,"delayMs":0,"contextChars":4,"composing":false}"#;
const SPACE: &str = r#"{"enabled":true,"trigger":"space","delayMs":0,"composing":false}"#;
const COMPOSING: &str = r#"{"enabled":true,"delayMs":150,"composing":true}"#;
const COMPOSING_SPACE: &str =
    r#"{"enabled":true,"trigger":"space","delayMs":150,"composing":true}"#;

struct Request {
    query: PredictionRequest,
    called_at: Instant,
    reply: Sender<Vec<PredictionItem>>,
}

struct FakeProvider(Sender<Request>);

impl PredictionProvider for FakeProvider {
    fn predict(&self, request: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
        let (reply, result) = mpsc::channel();
        self.0
            .send(Request {
                query: request.clone(),
                called_at: Instant::now(),
                reply,
            })
            .map_err(|error| error.to_string())?;
        result
            .recv_timeout(TIMEOUT)
            .map_err(|error| error.to_string())
    }
}

struct Fixture {
    dir: PathBuf,
    runtime: ImeRuntime,
    session: ImeRuntimeSession,
    requests: Receiver<Request>,
    arrivals: Receiver<()>,
    _librime: MutexGuard<'static, ()>,
}

impl Fixture {
    fn new(settings: Option<&str>, remove_editor: bool) -> Self {
        Self::with_files(settings, |dir| {
            if remove_editor {
                edit_schema(dir, |text| text.replace("    - express_editor\n", ""));
            }
        })
    }

    fn with_files(settings: Option<&str>, configure: impl FnOnce(&Path)) -> Self {
        let librime = LIBRIME.lock().unwrap_or_else(PoisonError::into_inner);
        let worktree = Path::new(env!("CARGO_MANIFEST_DIR"))
            .ancestors()
            .nth(2)
            .unwrap();
        let name = smoke_fixture::scratch_dir("prediction");
        let dir = worktree.join("target").join(name.file_name().unwrap());
        smoke_fixture::write(&dir).unwrap();
        configure(&dir);
        if let Some(settings) = settings {
            write_settings(&dir, settings);
        }
        let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy());
        runtime.init().unwrap();
        let session = runtime.create_session().unwrap();
        let (requests, request_rx) = mpsc::channel();
        runtime.set_prediction_provider(Some(Arc::new(FakeProvider(requests))));
        let (arrivals, arrival_rx) = mpsc::channel();
        session.set_state_callback(Some(Arc::new(move || {
            let _ = arrivals.send(());
        })));
        Self {
            dir,
            runtime,
            session,
            requests: request_rx,
            arrivals: arrival_rx,
            _librime: librime,
        }
    }

    fn key(&self, key: u32) -> KeyProcessResult {
        self.session.process_key_result(key, 0).unwrap()
    }

    fn commit_word(&self, index: usize) {
        let state = self.type_code();
        assert!(!state.prediction);
        assert_eq!(state.preedit, smoke_fixture::CODE);
        let state = self.session.select_candidate_on_page(index).unwrap();
        assert_eq!(
            state.committed.as_deref(),
            Some(smoke_fixture::WORDS[index])
        );
        assert!(state.preedit.is_empty() && state.candidates.is_empty());
    }

    fn type_code(&self) -> ImeState {
        self.session
            .process_keys_result(&[(b'a'.into(), 0); 2])
            .unwrap()
            .state
    }

    fn request(&self, context: &str) -> Request {
        self.expect_request(context, None)
    }

    fn composing_request(&self, context: &str, candidates: &[&str]) -> Request {
        self.expect_request(
            context,
            Some(ComposingSnapshot {
                input: smoke_fixture::CODE.into(),
                candidates: candidates.iter().map(|text| (*text).into()).collect(),
                preedit: None,
                selected_prefix: None,
            }),
        )
    }

    fn expect_request(&self, context: &str, composing: Option<ComposingSnapshot>) -> Request {
        let request = self
            .requests
            .recv_timeout(TIMEOUT)
            .expect("prediction request");
        assert_eq!(
            request.query,
            PredictionRequest {
                context: context.into(),
                composing,
                habits: Vec::new(),
            }
        );
        // The worker notifies the UI right before calling the provider so frontends show loading.
        self.arrivals
            .recv_timeout(TIMEOUT)
            .expect("prediction loading state callback");
        assert!(self.session.peek_state().prediction_loading);
        assert!(!self.session.peek_state().prediction);
        request
    }

    fn publish(&self, request: Request, texts: &[&str]) -> ImeState {
        let state = self.publish_state(request, texts);
        assert!(state.prediction);
        assert!(!state.prediction_loading);
        state
    }

    fn publish_state(&self, request: Request, texts: &[&str]) -> ImeState {
        request.reply.send(items(texts)).unwrap();
        self.arrivals
            .recv_timeout(TIMEOUT)
            .expect("prediction state callback");
        let state = self.session.peek_state();
        assert!(state.committed.is_none());
        assert!(!state.prediction_loading);
        state
    }

    fn expect_no_request(&self) {
        assert!(matches!(
            self.requests.recv_timeout(QUIET),
            Err(RecvTimeoutError::Timeout)
        ));
        let state = self.session.peek_state();
        assert!(!state.prediction && state.cloud_start.is_none());
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        self.session.set_state_callback(None);
        let _ = self.runtime.shutdown();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn write_settings(dir: &Path, settings: &str) {
    std::fs::write(
        dir.join(english_mode::SETTINGS_FILE),
        format!(r#"{{"cloudPrediction":{settings},"inputHabits":{{"enabled":false}}}}"#),
    )
    .unwrap();
}

fn edit_schema(dir: &Path, edit: impl FnOnce(String) -> String) {
    let schema = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
    let text = std::fs::read_to_string(&schema).unwrap();
    std::fs::write(schema, edit(text)).unwrap();
}

fn items(texts: &[&str]) -> Vec<PredictionItem> {
    texts
        .iter()
        .map(|text| PredictionItem {
            text: (*text).to_owned(),
            kind: PredictionKind::Phrase,
            replace: None,
            delete_chars: None,
            commit_text: None,
        })
        .collect()
}

#[test]
fn prediction_corrects_inline_english_with_no_native_candidates() {
    let fixture = Fixture::with_files(Some(COMPOSING_SPACE), |dir| {
        edit_schema(dir, |schema| {
            schema
                .replace("    - key_binder\n", "    - recognizer\n    - key_binder\n")
                .replace(
                    "    - abc_segmentor\n",
                    "    - matcher\n    - abc_segmentor\n",
                )
                + "\nrecognizer:\n  patterns:\n    uppercase: '[A-Z][A-Za-z]*$'\n"
        });
    });
    for (word, corrected, key, expected) in [
        ("Documetn", "Document", b'1'.into(), "Document"),
        ("Chrom", "Chrome", XK_TAB, "Chrome"),
        ("Documetn", "Document", XK_SPACE, "Documetn"),
        ("Documetn", "Document", XK_RETURN, "Documetn"),
        ("Documetn", "Document", XK_DOWN, "Document"),
        ("Documetn", "Document", XK_RIGHT, "Document"),
    ] {
        fixture.runtime.clear_prediction_context();
        let keys: Vec<_> = word.bytes().map(|byte| (u32::from(byte), 0)).collect();
        let native = fixture.session.process_keys_result(&keys).unwrap().state;
        assert_eq!(native.preedit, word);
        assert!(native.candidates.is_empty());
        let request = fixture.expect_request(
            "",
            Some(ComposingSnapshot {
                input: word.into(),
                candidates: vec![word.into()],
                preedit: None,
                selected_prefix: None,
            }),
        );
        let cloud = fixture.publish_state(request, &[corrected, "Alternative"]);
        assert_eq!(cloud.cloud_start, Some(0));
        assert_eq!(cloud.page_size, 2);
        assert_eq!(cloud.select_keys.as_deref(), Some("12"));
        assert_eq!(cloud.candidates[0].text, corrected);
        assert!(!cloud.cloud_focused);

        let result = if key == XK_RETURN {
            fixture.session.process_enter().unwrap()
        } else {
            fixture.key(key)
        };
        let committed = if matches!(key, XK_DOWN | XK_RIGHT) {
            assert!(result.state.cloud_focused);
            assert_eq!(result.state.highlighted_candidate_index, 0);
            assert_eq!(result.state.select_keys.as_deref(), Some("12"));
            fixture.session.select_candidate_on_page(0).unwrap()
        } else {
            assert!(result.accepted);
            result.state
        };
        assert_eq!(committed.committed.as_deref(), Some(expected));
        assert!(committed.preedit.is_empty());
        assert!(committed.candidates.is_empty());
        assert!(fixture.session.raw_input().is_none_or(|raw| raw.is_empty()));
    }
}

#[test]
fn tab_replaces_correction_tail_and_records_the_corrected_context() {
    let settings = r#"{"enabled":true,"delayMs":0,"contextChars":32,"composing":false}"#;
    for (original, wrong, corrected, count, commit_text, expected_context) in [
        ("我今天去吃反", "吃反", "吃饭", 2, None, "我今天去吃饭"),
        (
            "这个接口的返回格试不太对",
            "格试",
            "格式",
            5,
            Some("格式不太对"),
            "这个接口的返回格式不太对",
        ),
    ] {
        let fixture = Fixture::with_files(Some(settings), |dir| {
            let dictionary = dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID));
            let text = std::fs::read_to_string(&dictionary).unwrap();
            std::fs::write(
                dictionary,
                text.replace("甲\taa", &format!("{original}\taa")),
            )
            .unwrap();
        });
        fixture.type_code();
        let commit = fixture.session.select_candidate_on_page(0).unwrap();
        assert_eq!(commit.committed.as_deref(), Some(original));
        fixture
            .request(original)
            .reply
            .send(vec![PredictionItem {
                text: corrected.into(),
                kind: PredictionKind::Correction,
                replace: Some(wrong.into()),
                delete_chars: Some(count),
                commit_text: commit_text.map(str::to_owned),
            }])
            .unwrap();
        fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
        let overlay = fixture.session.peek_state();
        let expected_tail = if commit_text.is_some() {
            "格试不太对"
        } else {
            wrong
        };
        assert_eq!(
            overlay.candidates[0].replace_tail.as_deref(),
            Some(expected_tail)
        );
        let result = fixture
            .session
            .process_keys_result(&[(XK_TAB, 0), (XK_TAB, RIME_RELEASE_MASK)])
            .unwrap();
        assert!(result.accepted);
        assert_eq!(result.state.delete_before, count);
        assert_eq!(
            result.state.replace_original.as_deref(),
            Some(expected_tail)
        );
        assert_eq!(
            result.state.committed.as_deref(),
            Some(commit_text.unwrap_or(corrected))
        );
        fixture
            .request(expected_context)
            .reply
            .send(Vec::new())
            .unwrap();
    }
}

#[test]
fn auto_prediction_wraps_arrows_and_tab_commits_the_highlight() {
    let fixture = Fixture::new(Some(AUTO), false);
    let result = fixture
        .session
        .process_keys_result(&[(b'a'.into(), 0), (b'a'.into(), 0), (XK_SPACE, 0)])
        .unwrap();
    assert_eq!(result.state.committed.as_deref(), Some("甲"));
    let state = fixture.publish(
        fixture.request("甲"),
        &[
            "一",
            "二",
            "三",
            "四",
            "五",
            "六",
            "七",
            "接著🙂寫",
            "九",
            "十",
        ],
    );
    assert!(fixture.session.state().prediction);
    assert!(state.preedit.is_empty());
    assert_eq!(state.page, 0);
    assert!(fixture.session.candidate_word_action_global(0).is_none());
    assert!(state.is_last_page);
    assert_eq!(state.candidates.len(), 8);
    assert_eq!(state.highlighted_candidate_index, 0);
    assert!(state.cloud_focused);
    assert_eq!(state.select_keys.as_deref(), Some("12345678"));
    assert!(state
        .candidates
        .iter()
        .all(|candidate| candidate.comment.is_none()));
    assert_eq!(serde_json::to_value(&state).unwrap()["prediction"], true);
    for (key, expected) in [
        (XK_UP, 7),
        (XK_DOWN, 0),
        (XK_RIGHT, 1),
        (XK_LEFT, 0),
        (XK_LEFT, 7),
    ] {
        assert!(!fixture.session.should_bypass_key(key, 0));
        let mapped = candidate_arrow_key(
            key,
            0,
            &fixture.session.peek_state(),
            CandidatePanelLayout::Vertical,
        );
        let result = fixture.key(mapped);
        assert!(result.accepted && result.state.prediction);
        assert_eq!(result.state.highlighted_candidate_index, expected);
    }
    assert!(!fixture.session.should_bypass_key(XK_TAB, 0));
    let committed = fixture.key(XK_TAB);
    assert!(committed.accepted && !committed.state.prediction);
    assert_eq!(committed.state.committed.as_deref(), Some("接著🙂寫"));
    assert!(fixture.session.state().committed.is_none());
    fixture.request("接著🙂寫").reply.send(Vec::new()).unwrap();
}

#[test]
fn a_key_invalidates_in_flight_results_and_only_the_latest_queued_request_runs() {
    let fixture = Fixture::new(Some(AUTO), false);
    fixture.commit_word(0);
    let stale = fixture.request("甲");
    fixture.commit_word(1);
    fixture.commit_word(2);
    stale.reply.send(items(&["stale"])).unwrap();
    let latest = fixture.request("甲乙丙");
    assert!(fixture.arrivals.try_recv().is_err());
    assert!(!fixture.session.peek_state().prediction);
    let state = fixture.publish(latest, &["current"]);
    assert_eq!(state.candidates[0].text, "current");
}

#[test]
fn enter_passes_through_legacy_disabled_digits_commit_and_escape_is_consumed() {
    let fixture = Fixture::new(Some(AUTO), false);
    let native_enter = fixture.session.process_enter().unwrap();
    assert!(!keytao_core::PredictionSettings::default().digit_select);
    assert!(!native_enter.accepted && native_enter.state.committed.is_none());

    fixture.commit_word(0);
    fixture.publish(fixture.request("甲"), &["one", "two"]);
    let enter = fixture.session.process_enter().unwrap();
    assert_eq!(enter.accepted, native_enter.accepted);
    assert_eq!(
        serde_json::to_value(enter.state).unwrap(),
        serde_json::to_value(native_enter.state).unwrap()
    );

    fixture.commit_word(1);
    fixture.publish(fixture.request("甲乙"), &["one", "two"]);
    let digit = fixture.key(b'2'.into());
    assert!(digit.accepted);
    assert_eq!(digit.state.committed.as_deref(), Some("two"));
    assert!(!digit.state.cloud_focused);
    fixture.request("乙two").reply.send(Vec::new()).unwrap();

    fixture.commit_word(2);
    fixture.publish(fixture.request("two丙"), &["next"]);
    assert!(!fixture.session.should_bypass_key(XK_ESCAPE, 0));
    let escaped = fixture.key(XK_ESCAPE);
    assert!(escaped.accepted && !escaped.state.prediction && escaped.state.committed.is_none());
    assert!(!fixture.session.peek_state().prediction);
}

#[test]
fn enabled_digits_and_candidate_selection_commit_but_composition_cleanup_does_not() {
    let fixture = Fixture::new(
        Some(r#"{"enabled":true,"delayMs":0,"digitSelect":true,"composing":false}"#),
        false,
    );
    fixture.commit_word(0);
    fixture.publish(fixture.request("甲"), &["一", "二"]);
    assert!(!fixture.session.should_bypass_key(b'2'.into(), 0));
    let digit = fixture.key(b'2'.into());
    assert!(digit.accepted);
    assert_eq!(digit.state.committed.as_deref(), Some("二"));

    fixture.publish(fixture.request("甲二"), &["三", "四"]);
    let picked = fixture.session.select_candidate_on_page(0).unwrap();
    assert_eq!(picked.committed.as_deref(), Some("三"));
    fixture.publish(fixture.request("甲二三"), &["四", "五"]);
    let picked = fixture.session.select_candidate_global(1).unwrap();
    assert_eq!(picked.committed.as_deref(), Some("五"));
    fixture.publish(fixture.request("甲二三五"), &["next"]);
    let committed = fixture.session.commit_composition().unwrap();
    assert!(!committed.prediction && committed.committed.is_none());
    fixture.expect_no_request();

    fixture.commit_word(1);
    fixture.publish(fixture.request("甲二三五乙"), &["next"]);
    let cleared = fixture.session.clear_composition().unwrap();
    assert!(!cleared.prediction && cleared.committed.is_none());
    fixture.expect_no_request();
}

#[test]
fn private_commits_and_passed_through_edits_leave_no_prediction_history() {
    let fixture = Fixture::new(Some(AUTO), false);
    fixture.session.set_input_policy(InputContextPolicy::private());
    fixture.commit_word(0);
    fixture.expect_no_request();

    fixture
        .session
        .set_input_policy(InputContextPolicy::default());
    fixture.commit_word(1);
    let before_edit = fixture.request("乙");
    assert!(fixture.session.should_bypass_key(XK_BACK_SPACE, 0));
    // Clearing loading on a bypassed edit notifies the UI to dismiss the spinner.
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    assert!(!fixture.session.peek_state().prediction_loading);
    before_edit.reply.send(items(&["stale"])).unwrap();
    fixture.commit_word(2);
    let current = fixture.request("丙");
    assert!(fixture.arrivals.try_recv().is_err());
    fixture.publish(current, &["next"]);

    fixture.runtime.clear_prediction_context();
    assert!(!fixture.session.peek_state().prediction);
    fixture.commit_word(3);
    fixture.request("丁").reply.send(Vec::new()).unwrap();
}

#[test]
fn missing_settings_disable_prediction_and_reload_arms_space_only_after_a_commit() {
    let fixture = Fixture::new(None, false);
    fixture.commit_word(0);
    fixture.expect_no_request();
    write_settings(
        &fixture.dir,
        r#"{"enabled":true,"trigger":"space","delayMs":2000,"composing":false}"#,
    );
    fixture.runtime.reload_without_deploy().unwrap();
    fixture.runtime.prewarm(Some(&fixture.session)).unwrap();
    let _ = fixture.arrivals.try_recv();
    fixture.runtime.clear_prediction_context();
    assert!(fixture.session.should_bypass_key(XK_SPACE, 0));
    let unarmed = fixture.key(XK_SPACE);
    assert!(!unarmed.accepted && unarmed.state.committed.is_none());
    fixture.expect_no_request();

    fixture.commit_word(1);
    fixture.expect_no_request();
    assert!(fixture
        .session
        .should_bypass_key(XK_SPACE, RIME_RELEASE_MASK));
    fixture
        .session
        .process_key_result(b'a'.into(), RIME_RELEASE_MASK)
        .unwrap();
    assert!(!fixture.session.should_bypass_key(XK_SPACE, 0));
    let armed = fixture
        .session
        .process_keys_result(&[(b'a'.into(), RIME_RELEASE_MASK), (XK_SPACE, 0)])
        .unwrap();
    assert!(armed.accepted && armed.state.committed.is_none());
    fixture.publish(fixture.request("乙"), &["next"]);

    let visible = fixture.key(XK_SPACE);
    assert_eq!(visible.accepted, unarmed.accepted);
    assert!(!visible.state.prediction && visible.state.committed.is_none());
    fixture.expect_no_request();
}

#[test]
fn space_trigger_disarms_on_unaccepted_key_press() {
    let fixture = Fixture::new(Some(SPACE), false);
    fixture.commit_word(0);

    let passthrough = fixture
        .session
        .process_key_result(b's'.into(), RIME_MOD_CONTROL)
        .unwrap();
    assert!(!passthrough.accepted && passthrough.state.committed.is_none());
    assert!(passthrough.state.preedit.is_empty() && passthrough.state.candidates.is_empty());

    let space = fixture.key(XK_SPACE);
    assert!(!space.accepted && space.state.committed.is_none());
    fixture.expect_no_request();
}

#[test]
fn space_trigger_disarms_on_bypassed_key_press() {
    let fixture = Fixture::new(Some(SPACE), false);
    fixture.commit_word(0);
    assert!(fixture
        .session
        .should_bypass_key(b'v'.into(), RIME_MOD_SUPER));

    let space = fixture.key(XK_SPACE);
    assert!(!space.accepted && space.state.committed.is_none());
    fixture.expect_no_request();
}

#[test]
fn space_trigger_disarms_before_later_space_in_same_batch() {
    let fixture = Fixture::new(Some(SPACE), false);
    fixture.commit_word(0);

    let result = fixture
        .session
        .process_keys_result(&[(b's'.into(), RIME_MOD_CONTROL), (XK_SPACE, 0)])
        .unwrap();
    assert!(!result.accepted && result.state.committed.is_none());
    fixture.expect_no_request();
}

#[test]
fn raw_input_and_enter_fallback_never_reach_prediction_history() {
    let fixture = Fixture::new(Some(AUTO), true);
    assert_eq!(fixture.key(b'z'.into()).state.preedit, "z");
    let raw = fixture.session.commit_raw_input().unwrap();
    assert_eq!(raw.committed.as_deref(), Some("z"));
    fixture.expect_no_request();

    assert_eq!(fixture.key(b'z'.into()).state.preedit, "z");
    let entered = fixture.session.process_enter().unwrap();
    assert!(entered.accepted);
    assert_eq!(entered.state.committed.as_deref(), Some("z"));
    fixture.expect_no_request();

    fixture
        .session
        .process_keys_result(&[(b'a'.into(), 0); 2])
        .unwrap();
    let committed = fixture.session.commit_composition().unwrap();
    assert_eq!(committed.committed.as_deref(), Some("甲"));
    fixture.request("甲").reply.send(Vec::new()).unwrap();
    drop(fixture);

    let fixture = Fixture::new(Some(AUTO), false);
    fixture
        .session
        .process_keys_result(&[(b'a'.into(), 0); 2])
        .unwrap();
    let entered = fixture.session.process_enter().unwrap();
    assert!(entered.accepted);
    assert_eq!(entered.state.committed.as_deref(), Some("aa"));
    fixture.expect_no_request();
}

#[test]
fn one_character_requires_native_candidate_navigation() {
    let fixture = Fixture::with_files(Some(COMPOSING), |dir| {
        let path = dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID));
        let mut dictionary = std::fs::read_to_string(&path).unwrap();
        dictionary.push_str("一\ta\n二\ta\n");
        std::fs::write(path, dictionary).unwrap();
    });
    let first = fixture.key(b'a'.into()).state;
    assert_eq!(first.preedit, "a");
    assert_eq!(first.candidates.len(), 2);
    fixture.expect_no_request();

    let down = fixture.key(XK_DOWN).state;
    assert_eq!(down.highlighted_candidate_index, 1);
    fixture
        .session
        .process_key_result(XK_DOWN, RIME_RELEASE_MASK)
        .unwrap();
    let request = fixture.expect_request(
        "",
        Some(ComposingSnapshot {
            input: "a".into(),
            candidates: vec!["二".into(), "一".into()],
            preedit: None,
            selected_prefix: None,
        }),
    );
    request.reply.send(Vec::new()).unwrap();

    assert_eq!(fixture.key(b'a'.into()).state.preedit, "aa");
    let request = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    request.reply.send(Vec::new()).unwrap();
}

#[test]
fn rapid_typing_stretches_composing_delay_and_cancels_intermediate_requests() {
    let fixture = Fixture::new(Some(COMPOSING), false);
    fixture.type_code();
    fixture.key(XK_BACK_SPACE);
    fixture.key(b'a'.into());
    fixture.key(XK_BACK_SPACE);
    fixture.expect_no_request();

    let typed_at = Instant::now();
    fixture.key(b'a'.into());
    fixture.expect_no_request();
    let request = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    assert!(request.called_at.duration_since(typed_at) >= Duration::from_millis(420));
    request.reply.send(Vec::new()).unwrap();
}

#[test]
fn rapid_commits_wait_for_a_pause_and_a_new_prefix_cancels_the_timer() {
    let fixture = Fixture::new(Some(r#"{"enabled":true,"composing":true}"#), false);
    fixture.commit_word(0);
    fixture.key(b'a'.into());
    assert!(matches!(
        fixture.requests.recv_timeout(Duration::from_millis(500)),
        Err(RecvTimeoutError::Timeout)
    ));
    fixture.key(b'a'.into());
    fixture.session.select_candidate_on_page(1).unwrap();
    let committed_at = Instant::now();
    fixture.commit_word(0);
    let request = fixture.request("甲乙甲");
    assert!(request.called_at.duration_since(committed_at) >= Duration::from_millis(380));
    request.reply.send(Vec::new()).unwrap();
}

#[test]
fn composing_prediction_delays_raw_snapshot_and_appends_distinct_cloud_candidates() {
    let fixture = Fixture::with_files(Some(COMPOSING), |dir| {
        edit_schema(dir, |text| {
            text.replace(
                "  dictionary:",
                "  preedit_format:\n    - 'xform/^aa$/組字/'\n  dictionary:",
            )
        });
    });
    let typed_at = Instant::now();
    let native = fixture.type_code();
    assert_eq!(native.preedit, "組字");
    assert_eq!(native.cloud_start, None);
    let request = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    assert!(request.called_at.duration_since(typed_at) >= Duration::from_millis(150));

    let state = fixture.publish_state(
        request,
        &[
            "甲",
            "cloud one",
            "子",
            "cloud two",
            "cloud three",
            "cloud four",
        ],
    );
    let start = native.candidates.len();
    assert_eq!(state.cloud_start, Some(start));
    let target = fixture.session.candidate_word_action_global(0).unwrap();
    assert_eq!(target.word.as_deref(), Some(native.candidates[0].text.as_str()));
    assert_eq!(target.code.as_deref(), Some("aa"));
    assert!(fixture.session.candidate_word_action(start).is_none());
    assert!(!state.prediction);
    assert_eq!(state.preedit, native.preedit);
    assert_eq!(state.page, 0);
    assert_eq!(
        state.highlighted_candidate_index,
        native.highlighted_candidate_index
    );
    assert_eq!(
        serde_json::to_value(&state.candidates[..start]).unwrap(),
        serde_json::to_value(&native.candidates).unwrap()
    );
    assert_eq!(
        state.candidates[start..]
            .iter()
            .map(|candidate| (candidate.text.as_str(), candidate.comment.as_deref()))
            .collect::<Vec<_>>(),
        [
            ("cloud one", None),
            ("cloud two", None),
            ("cloud three", None)
        ]
    );
    let serialized = serde_json::to_value(state).unwrap();
    assert_eq!(serialized["cloud_start"], start);
    assert_eq!(
        serde_json::to_value(fixture.session.state()).unwrap(),
        serialized
    );

    assert!(!fixture.session.should_bypass_key(XK_TAB, 0));
    let tab = fixture.key(XK_TAB);
    assert!(tab.accepted);
    assert!(tab.state.cloud_focused && tab.state.committed.is_none());
    assert_eq!(tab.state.highlighted_candidate_index, start);
    let native_again = fixture.key(XK_TAB).state;
    assert!(!native_again.cloud_focused);
    assert_eq!(
        native_again.highlighted_candidate_index,
        native.highlighted_candidate_index
    );
    let entered = fixture.key(XK_UP).state;
    assert!(entered.cloud_focused);
    assert_eq!(entered.highlighted_candidate_index, start);
    let selected = fixture.key(XK_LEFT).state;
    assert!(selected.cloud_focused);
    assert_eq!(selected.highlighted_candidate_index, start + 2);
    assert_eq!(
        fixture.session.raw_input().as_deref(),
        Some(smoke_fixture::CODE)
    );
    let right = fixture.key(XK_RIGHT).state;
    assert_eq!(right.highlighted_candidate_index, start);
    assert_eq!(
        fixture.key(XK_UP).state.highlighted_candidate_index,
        start + 2
    );
    let down = fixture.key(XK_DOWN).state;
    assert!(!down.cloud_focused);
    assert_eq!(down.cloud_start, Some(start));
    assert_eq!(
        down.highlighted_candidate_index,
        native.highlighted_candidate_index
    );
    assert_eq!(fixture.key(XK_UP).state.highlighted_candidate_index, start);
    let committed = fixture.key(XK_SPACE).state;
    assert_eq!(committed.committed.as_deref(), Some("cloud one"));
    assert!(committed.preedit.is_empty() && committed.candidates.is_empty());
    assert_eq!(committed.cloud_start, None);
    assert!(fixture.session.raw_input().unwrap_or_default().is_empty());
    assert!(fixture.session.state().committed.is_none());
    fixture.request("cloud one").reply.send(Vec::new()).unwrap();
}

#[test]
fn composing_correction_surfaces_first_and_commits_full_commit_text_atomically() {
    let fixture = Fixture::new(Some(COMPOSING), false);
    let native = fixture.type_code();
    let start = native.candidates.len();
    let request = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    request
        .reply
        .send(vec![
            PredictionItem {
                text: "云联想".into(),
                kind: PredictionKind::Phrase,
                replace: None,
                delete_chars: None,
                commit_text: None,
            },
            PredictionItem {
                text: "吃饭".into(),
                kind: PredictionKind::Correction,
                replace: Some("甲".into()),
                delete_chars: None,
                commit_text: Some("我今天去吃饭".into()),
            },
        ])
        .unwrap();
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    let state = fixture.session.peek_state();
    assert_eq!(state.cloud_start, Some(start));
    assert_eq!(state.candidates[start].text, "吃饭");
    assert_eq!(state.candidates[start].replace.as_deref(), Some("甲"));
    assert_eq!(
        state.candidates[start].commit_text.as_deref(),
        Some("我今天去吃饭")
    );
    assert_eq!(state.candidates[start + 1].text, "云联想");

    let committed = fixture.key(XK_TAB);
    assert!(committed.accepted);
    assert_eq!(committed.state.committed.as_deref(), Some("我今天去吃饭"));
    assert_eq!(committed.state.delete_before, 0);
    assert!(committed.state.preedit.is_empty() && committed.state.candidates.is_empty());
    assert_eq!(committed.state.cloud_start, None);
}

#[test]
fn typing_and_paging_invalidate_in_flight_composing_results() {
    let fixture = Fixture::new(Some(COMPOSING_SPACE), false);
    fixture.type_code();
    let stale = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    fixture.key(XK_BACK_SPACE);
    assert_eq!(fixture.session.raw_input().as_deref(), Some("a"));
    stale.reply.send(items(&["stale text"])).unwrap();
    assert!(matches!(
        fixture.arrivals.recv_timeout(QUIET),
        Err(RecvTimeoutError::Timeout)
    ));
    assert_eq!(fixture.session.peek_state().cloud_start, None);

    fixture.key(b'a'.into());
    let stale = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    let next_page = fixture.session.change_page(false).unwrap();
    assert_eq!(next_page.page, 1);
    assert_eq!(
        fixture.session.raw_input().as_deref(),
        Some(smoke_fixture::CODE)
    );
    stale.reply.send(items(&["stale page"])).unwrap();
    fixture.expect_no_request();
    assert!(fixture.arrivals.try_recv().is_err());

    assert_eq!(fixture.session.change_page(true).unwrap().page, 0);
    let current = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    assert!(fixture
        .publish_state(current, &["current"])
        .cloud_start
        .is_some());
    let next_page = fixture.session.change_page(false).unwrap();
    assert_eq!(next_page.page, 1);
    assert_eq!(next_page.cloud_start, None);
    assert_eq!(fixture.session.peek_state().cloud_start, None);
}

#[test]
fn composing_cloud_selection_supports_page_global_and_conflict_free_digits() {
    let fixture = Fixture::with_files(Some(COMPOSING_SPACE), |dir| {
        edit_schema(dir, |text| {
            text.replace(
                "page_size: 12",
                "page_size: 2\n  alternative_select_keys: '!@#$%'",
            )
        });
    });
    let expected = [
        "cloud two",
        "cloud two",
        "cloud one",
        "乙",
        "cloud two",
        "cloud one",
        "甲",
        "cloud one",
    ];
    for (method, text) in expected.into_iter().enumerate() {
        fixture.runtime.clear_prediction_context();
        let native = fixture.type_code();
        assert_eq!(native.select_keys.as_deref(), Some("!@#$%"));
        assert_eq!(native.candidates.len(), 2);
        let request = fixture.composing_request("", &smoke_fixture::WORDS[..2]);
        let start = fixture
            .publish_state(request, &["cloud one", "cloud two"])
            .cloud_start
            .unwrap();
        let state = match method {
            0 => fixture.session.select_candidate_on_page(start + 1).unwrap(),
            1 => fixture.session.select_candidate_global(start + 1).unwrap(),
            2 => fixture.key(b'3'.into()).state,
            3 => fixture.key(b'2'.into()).state,
            4 => {
                fixture.key(XK_TAB);
                fixture.key(b'2'.into()).state
            }
            5 => {
                fixture.key(XK_TAB);
                fixture.session.process_enter().unwrap().state
            }
            6 => fixture.key(b'1'.into()).state,
            7 => {
                fixture.key(XK_UP);
                fixture.key(b'1'.into()).state
            }
            _ => unreachable!(),
        };
        assert_eq!(state.committed.as_deref(), Some(text));
        assert!(state.preedit.is_empty() && state.candidates.is_empty());
        assert_eq!(state.cloud_start, None);
        assert!(fixture.session.state().committed.is_none());
    }
}

#[test]
fn composing_native_navigation_repredicts_and_escape_restores_native_highlight() {
    let fixture = Fixture::new(Some(COMPOSING_SPACE), false);
    let native = fixture.type_code();
    let initial = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    let start = fixture
        .publish_state(initial, &["cloud"])
        .cloud_start
        .unwrap();
    let down = fixture.key(XK_DOWN).state;
    assert!(!down.cloud_focused);
    assert_eq!(down.highlighted_candidate_index, 1);
    let selected = fixture.composing_request("", &["乙", "甲", "丙", "丁", "戊"]);
    fixture.publish_state(selected, &["selected"]);
    let switched = fixture
        .session
        .process_keys_result(&[(XK_TAB, 0), (XK_TAB, RIME_RELEASE_MASK), (XK_TAB, 0)])
        .unwrap()
        .state;
    assert!(!switched.cloud_focused);
    assert_eq!(switched.highlighted_candidate_index, 1);
    let left = fixture.key(XK_LEFT);
    assert!(left.accepted && !left.state.cloud_focused);
    assert_eq!(left.state.highlighted_candidate_index, 0);
    assert_eq!(left.state.cursor, native.cursor);
    let restored = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    fixture.publish_state(restored, &["restored"]);
    let right = fixture.key(XK_RIGHT);
    assert!(right.accepted && !right.state.cloud_focused);
    assert_eq!(right.state.highlighted_candidate_index, 1);
    assert_eq!(right.state.cursor, native.cursor);
    let selected = fixture.composing_request("", &["乙", "甲", "丙", "丁", "戊"]);
    fixture.publish_state(selected, &["selected"]);
    assert_eq!(fixture.key(XK_UP).state.highlighted_candidate_index, start);
    let ignored = fixture
        .session
        .process_keys_result(&[(b'2'.into(), 0), (b'2'.into(), RIME_RELEASE_MASK)])
        .unwrap();
    assert!(ignored.accepted && ignored.state.cloud_focused);
    assert!(ignored.state.committed.is_none());
    assert_eq!(ignored.state.highlighted_candidate_index, start);
    assert!(fixture.session.state().cloud_focused);
    let escaped = fixture.key(XK_ESCAPE).state;
    assert!(!escaped.cloud_focused && escaped.cloud_start.is_none());
    assert_eq!(escaped.preedit, smoke_fixture::CODE);
    assert_eq!(escaped.highlighted_candidate_index, 1);
    fixture.expect_no_request();
}

#[test]
fn focused_composing_cloud_forwards_ordinary_typing_to_rime() {
    let fixture = Fixture::new(Some(COMPOSING_SPACE), false);
    fixture.type_code();
    let request = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    fixture.publish_state(request, &["cloud"]);
    assert!(fixture.key(XK_TAB).state.cloud_focused);
    let typed = fixture.key(b'z'.into());
    assert!(!typed.state.cloud_focused && typed.state.cloud_start.is_none());
    assert!(typed.accepted);
    assert!(fixture
        .session
        .raw_input()
        .unwrap_or_default()
        .contains('z'));
}

#[test]
fn ordinary_composing_keys_keep_rime_behavior_with_cloud_candidates() {
    let actions: [fn(&Fixture) -> KeyProcessResult; 3] = [
        |fixture| fixture.key(XK_SPACE),
        |fixture| fixture.session.process_enter().unwrap(),
        |fixture| fixture.key(b'z'.into()),
    ];
    for action in actions {
        let fixture = Fixture::new(Some(COMPOSING_SPACE), false);
        fixture.session.set_input_policy(InputContextPolicy::private());
        fixture.type_code();
        let native = action(&fixture);
        fixture.session.clear_composition().unwrap();
        fixture
            .session
            .set_input_policy(InputContextPolicy::default());

        fixture.type_code();
        let request = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
        assert!(fixture
            .publish_state(request, &["cloud"])
            .cloud_start
            .is_some());
        let result = action(&fixture);
        assert_eq!(result.accepted, native.accepted);
        assert_eq!(result.state.cloud_start, None);
        assert_eq!(
            serde_json::to_value(result.state).unwrap(),
            serde_json::to_value(native.state).unwrap()
        );
    }
}

#[test]
fn composing_prediction_requires_an_enabled_provider_and_learning_context() {
    let fixture = Fixture::new(Some(AUTO), false);
    assert!(!fixture.type_code().candidates.is_empty());
    fixture.expect_no_request();
    drop(fixture);

    let fixture = Fixture::new(Some(COMPOSING), false);
    fixture.session.set_input_policy(InputContextPolicy::private());
    assert!(!fixture.type_code().candidates.is_empty());
    fixture.expect_no_request();

    fixture.session.clear_composition().unwrap();
    fixture
        .session
        .set_input_policy(InputContextPolicy::default());
    fixture.runtime.set_prediction_provider(None);
    let state = fixture.type_code();
    assert!(!state.candidates.is_empty());
    assert_eq!(state.cloud_start, None);
    assert!(matches!(
        fixture.requests.try_recv(),
        Err(mpsc::TryRecvError::Disconnected)
    ));
}

#[test]
fn prediction_loading_clears_on_empty_response_context_clear_and_unauthenticated_provider() {
    let fixture = Fixture::new(Some(AUTO), false);
    fixture.commit_word(0);
    let empty_req = fixture.request("甲");
    assert!(fixture.session.peek_state().prediction_loading);
    assert!(!fixture.session.peek_state().prediction);
    empty_req.reply.send(Vec::new()).unwrap();
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    let after_empty = fixture.session.peek_state();
    assert!(!after_empty.prediction_loading);
    assert!(!after_empty.prediction);

    fixture.commit_word(1);
    let clear_req = fixture.request("甲乙");
    assert!(fixture.session.peek_state().prediction_loading);
    fixture.runtime.clear_prediction_context();
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    assert!(!fixture.session.peek_state().prediction_loading);
    let _ = clear_req.reply.send(items(&["late"]));
    assert!(fixture.arrivals.try_recv().is_err());

    struct DisabledProvider;
    impl PredictionProvider for DisabledProvider {
        fn can_predict(&self) -> bool {
            false
        }
        fn predict(&self, _request: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
            panic!("predict should never run when can_predict() is false");
        }
    }
    fixture
        .runtime
        .set_prediction_provider(Some(Arc::new(DisabledProvider)));
    fixture.commit_word(2);
    assert!(matches!(
        fixture.arrivals.recv_timeout(QUIET),
        Err(RecvTimeoutError::Timeout)
    ));
    assert!(!fixture.session.peek_state().prediction_loading);
}

#[test]
fn no_suggestions_policy_keeps_prediction_while_private_blocks_it() {
    let fixture = Fixture::new(Some(AUTO), false);
    let no_suggestions = InputContextPolicy {
        composing: true,
        learning: false,
        allow_explicit_word_actions: true,
    };
    fixture.session.set_input_policy(no_suggestions);
    fixture.commit_word(0);
    let req = fixture.request("甲");
    assert!(fixture.session.peek_state().prediction_loading);
    req.reply.send(items(&["预测词"])).unwrap();
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    let state = fixture.session.peek_state();
    assert!(state.prediction);
    assert_eq!(state.candidates[0].text, "预测词");

    fixture.session.set_input_policy(InputContextPolicy::private());
    fixture.commit_word(1);
    fixture.expect_no_request();
}

#[test]
fn input_metrics_track_space_and_tab_commits_and_ai_adoption_without_text() {
    let fixture = Fixture::new(Some(AUTO), false);
    let (req_tx, req_rx) = mpsc::channel();
    let recorded = Arc::new(Mutex::new(keytao_core::InputMetricsDelta::default()));

    struct RecordingProvider {
        tx: Sender<Request>,
        recorded: Arc<Mutex<keytao_core::InputMetricsDelta>>,
    }
    impl PredictionProvider for RecordingProvider {
        fn predict(&self, request: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
            let (reply, result) = mpsc::channel();
            self.tx
                .send(Request {
                    query: request.clone(),
                    called_at: Instant::now(),
                    reply,
                })
                .map_err(|error| error.to_string())?;
            result
                .recv_timeout(TIMEOUT)
                .map_err(|error| error.to_string())
        }

        fn record_metrics(&self, delta: keytao_core::InputMetricsDelta) {
            self.recorded
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .add_assign(delta);
        }
    }

    fixture.runtime.set_prediction_provider(Some(Arc::new(
        RecordingProvider {
            tx: req_tx,
            recorded: Arc::clone(&recorded),
        },
    )));

    // 1. Normal commit via Space ("甲")
    let commit = fixture
        .session
        .process_keys_result(&[(b'a'.into(), 0), (b'a'.into(), 0), (XK_SPACE, 0)])
        .unwrap();
    assert_eq!(commit.state.committed.as_deref(), Some("甲"));

    // 2. Publish AI suggestions (1 impression)
    let req = req_rx.recv_timeout(TIMEOUT).unwrap();
    assert_eq!(req.query.context, "甲");
    // Drain the loading arrival before sending the reply.
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    req.reply.send(items(&["继续输入", "下一个词"])).unwrap();
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();

    // 3. Accept AI suggestion via Tab
    let accepted = fixture.key(XK_TAB);
    assert_eq!(accepted.state.committed.as_deref(), Some("继续输入"));
    // Drain follow-up request cleanly
    if let Ok(follow) = req_rx.recv_timeout(Duration::from_millis(500)) {
        let _ = follow.reply.send(Vec::new());
    }

    let totals = *recorded.lock().unwrap_or_else(PoisonError::into_inner);
    assert_eq!(totals.word_commits, 2);
    assert_eq!(totals.space_word_commits, 1);
    assert_eq!(totals.tab_word_commits, 1);
    assert_eq!(totals.ai_shown_count, 1);
    assert_eq!(totals.ai_accepted_count, 1);
    assert_eq!(totals.ai_accepted_tab_count, 1);
    assert_eq!(totals.ai_accepted_space_count, 0);
    assert_eq!(totals.ai_accepted_other_count, 0);
}

#[test]
fn unchanged_input_policy_echo_preserves_queued_composing_and_post_commit_predictions() {
    let fixture = Fixture::new(Some(COMPOSING), false);

    // Wayland text-input-v3 and IBus clients echo an unchanged ContentType event
    // immediately after every preedit/commit update. Re-applying the identical
    // InputContextPolicy must not cancel queued composing predictions.
    fixture.type_code();
    fixture
        .session
        .set_input_policy(InputContextPolicy::default());
    let composing_req = fixture.composing_request("", &smoke_fixture::WORDS[..5]);
    assert!(fixture
        .publish_state(composing_req, &["云联想"])
        .cloud_start
        .is_some());

    // Re-applying the identical policy after commit must not cancel queued
    // post-commit predictions either.
    fixture.session.clear_composition().unwrap();
    fixture.commit_word(0);
    fixture
        .session
        .set_input_policy(InputContextPolicy::default());
    let post_commit_req = fixture.request("甲");
    fixture.publish(post_commit_req, &["后续词"]);
    assert!(fixture.session.peek_state().prediction);

    // Actually switching to a restricted policy must still cancel and clear.
    fixture.session.set_input_policy(InputContextPolicy::private());
    assert!(!fixture.session.peek_state().prediction);
    fixture.commit_word(1);
    fixture.expect_no_request();
}

#[test]
fn retain_inline_corrections_keeps_highlight_on_same_candidate() {
    let fixture = Fixture::with_files(Some(AUTO), |dir| {
        let dictionary = dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID));
        let text = std::fs::read_to_string(&dictionary).unwrap();
        std::fs::write(dictionary, text.replace("甲\taa", "格试文本\taa")).unwrap();
    });
    fixture.type_code();
    let commit = fixture.session.select_candidate_on_page(0).unwrap();
    assert_eq!(commit.committed.as_deref(), Some("格试文本"));
    fixture
        .request("格试文本")
        .reply
        .send(vec![
            PredictionItem {
                text: "格式".into(),
                kind: PredictionKind::Correction,
                replace: Some("格试".into()),
                delete_chars: Some(4),
                commit_text: Some("格式文本".into()),
            },
            PredictionItem {
                text: "继续".into(),
                kind: PredictionKind::Phrase,
                replace: None,
                delete_chars: None,
                commit_text: None,
            },
            PredictionItem {
                text: "然后".into(),
                kind: PredictionKind::Phrase,
                replace: None,
                delete_chars: None,
                commit_text: None,
            },
        ])
        .unwrap();
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    // Move highlight from index 0 ("格式") to index 1 ("继续").
    let moved = fixture.key(XK_DOWN);
    assert_eq!(moved.state.highlighted_candidate_index, 1);
    assert_eq!(moved.state.candidates[1].text, "继续");

    // Strip the correction at index 0: highlight must remain on "继续" (now index 0),
    // not jump to index 1 ("然后").
    assert!(fixture.session.retain_inline_corrections(|_, _| false));
    let after = fixture.session.peek_state();
    assert_eq!(
        after
            .candidates
            .iter()
            .map(|c| c.text.as_str())
            .collect::<Vec<_>>(),
        vec!["继续", "然后"]
    );
    assert_eq!(
        after.highlighted_candidate_index, 0,
        "highlight must stay on 继续 when the correction before it is removed"
    );
}

#[test]
fn key_left_to_application_handles_modifier_clear_and_plain_keys_with_in_flight_request() {
    use keytao_core::{RIME_MOD_ALT, RIME_MOD_SHIFT};

    let fixture = Fixture::new(Some(AUTO), false);

    // 1. Modifier key alone does nothing: overlay, in-flight request, and history survive.
    fixture.commit_word(0); // "甲"
    let req = fixture.request("甲");
    fixture.session.key_left_to_application(0xffe1, 0); // Shift_L
    fixture
        .session
        .key_left_to_application(0xffe3, RIME_MOD_CONTROL); // Control_L
    fixture.session.key_left_to_application(0xffe9, RIME_MOD_ALT); // Alt_L
    fixture
        .session
        .key_left_to_application(0xffeb, RIME_MOD_SUPER); // Super_L
    // Late reply after modifier keys alone MUST still publish.
    req.reply.send(items(&["后续词"])).unwrap();
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    assert!(fixture.session.peek_state().prediction);
    // Modifier key alone also leaves an active overlay intact.
    fixture
        .session
        .key_left_to_application(0xffe3, RIME_MOD_CONTROL);
    assert!(fixture.session.peek_state().prediction);

    // 2. Plain character cancels queued/in-flight request, advances generation,
    // drops overlay, and keeps history.
    fixture.session.key_left_to_application(b'x' as u32, 0);
    assert!(
        !fixture.session.peek_state().prediction,
        "plain character forwarded to app must drop active overlay"
    );
    while fixture.arrivals.try_recv().is_ok() {}
    fixture.commit_word(1); // "乙" -> history should be "甲乙" (kept "甲"!)
    let in_flight_plain = fixture.request("甲乙");
    while fixture.arrivals.try_recv().is_ok() {}
    fixture
        .session
        .key_left_to_application(b'y' as u32, RIME_MOD_SHIFT);
    // Loading end is published immediately so frontends hide the loading panel.
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    assert!(!fixture.session.peek_state().has_visible_prediction());
    // Reply arrives AFTER plain key was forwarded: nothing may appear.
    in_flight_plain.reply.send(items(&["过期联想"])).unwrap();
    assert_eq!(
        fixture.arrivals.recv_timeout(QUIET),
        Err(RecvTimeoutError::Timeout)
    );
    assert!(!fixture.session.peek_state().has_visible_prediction());

    // History ("甲乙") was preserved across the plain key: next commit appends to it.
    fixture.commit_word(2); // "丙" -> history should be "甲乙丙"
    let mut in_flight_clear = Some(fixture.request("甲乙丙"));

    // 3. Editing/navigation/chord key calls invalidate_prediction_context:
    // cancels in-flight request, drops overlay, and clears history.
    for (sym, mask) in [
        (XK_BACK_SPACE, 0),
        (XK_LEFT, 0),
        (b'a' as u32, RIME_MOD_CONTROL),
        (b'z' as u32, RIME_MOD_CONTROL),
        (b'v' as u32, RIME_MOD_CONTROL),
        (b'c' as u32, RIME_MOD_SUPER),
        (XK_LEFT, RIME_MOD_ALT),
    ] {
        // First iteration tests the live in-flight request from "甲乙丙".
        if let Some(req) = in_flight_clear.take() {
            while fixture.arrivals.try_recv().is_ok() {}
            fixture.session.key_left_to_application(sym, mask);
            fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
            assert!(!fixture.session.peek_state().has_visible_prediction());
            req.reply.send(items(&["已取消纠错"])).unwrap();
            assert_eq!(
                fixture.arrivals.recv_timeout(QUIET),
                Err(RecvTimeoutError::Timeout)
            );
            assert!(!fixture.session.peek_state().has_visible_prediction());
            // History was cleared: next commit starts fresh with only "甲", not "甲乙丙甲".
            fixture.commit_word(0);
            let fresh = fixture.request("甲");
            fixture.publish(fresh, &["新词"]);
            assert!(fixture.session.peek_state().prediction);
        } else {
            fixture.session.key_left_to_application(sym, mask);
            fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
            assert!(
                !fixture.session.peek_state().prediction,
                "key {sym:#x} (mask={mask:#x}) must drop active overlay"
            );
            // Verify history was cleared by checking the next commit only sends "甲".
            fixture.commit_word(0);
            let fresh = fixture.request("甲");
            fixture.publish(fresh, &["新词"]);
        }
    }
}

#[test]
fn default_settings_show_habit_first_send_habits_to_ai_and_reorder_without_flicker() {
    use keytao_core::PredictionSource;

    // Default settings: no inputHabits key -> inputHabits defaults to enabled=true.
    let fixture = Fixture::with_files(None, |dir| {
        std::fs::write(
            dir.join(english_mode::SETTINGS_FILE),
            r#"{"cloudPrediction":{"enabled":true,"delayMs":650,"composing":false}}"#,
        )
        .unwrap();
    });

    // Learn 甲 -> 乙 -> 甲. First commit 甲 triggers AI; drain it cleanly.
    fixture.commit_word(0); // 甲
    let first_req = fixture.requests.recv_timeout(TIMEOUT).unwrap();
    first_req.reply.send(Vec::new()).unwrap();
    while fixture.arrivals.recv_timeout(QUIET).is_ok() {}

    fixture.commit_word(1); // 乙 (pending pair: 甲 -> 乙)
    let second_req = fixture.requests.recv_timeout(TIMEOUT).unwrap();
    second_req.reply.send(Vec::new()).unwrap();
    // Loading on and loading off are two callbacks; neither may arrive after the next commit.
    while fixture.arrivals.recv_timeout(QUIET).is_ok() {}

    // Third commit 甲 finalizes 甲 -> 乙 and schedules habit at 400 ms, AI at >= 650 ms.
    let committed_at = Instant::now();
    fixture.commit_word(0); // 甲
    assert!(!fixture.session.peek_state().prediction);

    // 1. Habit ["乙"] arrives after the 400 ms desktop delay.
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    let habit_elapsed = committed_at.elapsed();
    assert!(
        habit_elapsed >= Duration::from_millis(350),
        "desktop habit should wait ~400ms, got {habit_elapsed:?}"
    );
    let habit_state = fixture.session.peek_state();
    assert!(habit_state.prediction);
    assert_eq!(habit_state.prediction_source, Some(PredictionSource::Habit));
    assert!(!habit_state.prediction_loading);
    assert!(habit_state.cloud_focused);
    assert_eq!(habit_state.select_keys.as_deref(), Some("1"));
    assert_eq!(
        habit_state
            .candidates
            .iter()
            .map(|c| c.text.as_str())
            .collect::<Vec<_>>(),
        vec!["乙"]
    );

    // 2. The AI request that follows carries habits: ["乙"] and publishes
    //    prediction_loading = true while keeping the visible habit list intact.
    let ai_req = fixture.requests.recv_timeout(TIMEOUT).unwrap();
    assert_eq!(ai_req.query.context, "甲乙甲");
    assert_eq!(ai_req.query.habits, vec!["乙"]);
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    let while_in_flight = fixture.session.peek_state();
    assert!(while_in_flight.prediction);
    assert!(while_in_flight.prediction_loading);
    assert_eq!(while_in_flight.candidates[0].text, "乙");

    // 3. AI answer reorders the list with remaining habit words appended.
    ai_req.reply.send(items(&["丙", "丁"])).unwrap();
    fixture.arrivals.recv_timeout(TIMEOUT).unwrap();
    let merged = fixture.session.peek_state();
    assert!(merged.prediction);
    assert_eq!(merged.prediction_source, Some(PredictionSource::Mixed));
    assert!(!merged.prediction_loading);
    assert!(merged.cloud_focused);
    assert_eq!(
        merged
            .candidates
            .iter()
            .map(|c| c.text.as_str())
            .collect::<Vec<_>>(),
        vec!["丙", "丁", "乙"]
    );

    // 4. A further rapid key before 400 ms cancels BOTH the habit list and the AI request.
    fixture.commit_word(0); // 甲 again -> habit scheduled at 400 ms, AI later
    std::thread::sleep(Duration::from_millis(80));
    let next_key = fixture.key(b'a'.into());
    assert!(!next_key.state.prediction);
    assert_eq!(next_key.state.prediction_source, None);
    assert!(matches!(
        fixture.requests.recv_timeout(Duration::from_millis(750)),
        Err(RecvTimeoutError::Timeout)
    ));
    assert!(fixture.arrivals.try_recv().is_err());
    assert!(!fixture.session.peek_state().prediction);
}
