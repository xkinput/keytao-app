//! End-to-end integration tests for local input habits (rules 1–10, storage,
//! desktop & mobile key handling, AI cooperation, multi-process clear, and
//! Chinese replay evaluation).

#[path = "support/smoke_fixture.rs"]
mod smoke_fixture;

use keytao_core::input_habits::{
    HabitChain, HabitStore, InputHabitsSettings, LookupContext, ScoringParams, HABITS_FILE,
};
use keytao_core::key_policy::{
    enter_action, should_bypass_empty_composition, EnterAction, XK_BACK_SPACE, XK_DOWN, XK_ESCAPE,
    XK_LEFT, XK_RIGHT, XK_SPACE, XK_TAB, XK_UP,
};
use keytao_core::{
    english_mode, ImeRuntime, ImeRuntimeSession, ImeState, InputContextPolicy, PredictionItem,
    PredictionKind, PredictionProvider, PredictionRequest, PredictionSource,
};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

static LIBRIME: Mutex<()> = Mutex::new(());
const TIMEOUT: Duration = Duration::from_secs(5);
const QUIET: Duration = Duration::from_millis(550);

struct FakeReq {
    query: PredictionRequest,
    reply: Sender<Result<Vec<PredictionItem>, String>>,
}

struct FakeProvider(Sender<FakeReq>);

impl PredictionProvider for FakeProvider {
    fn predict(&self, request: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
        let (reply, rx) = mpsc::channel();
        self.0
            .send(FakeReq {
                query: request.clone(),
                reply,
            })
            .map_err(|e| e.to_string())?;
        rx.recv_timeout(TIMEOUT).map_err(|e| e.to_string())?
    }
}

struct HabitFixture {
    dir: PathBuf,
    runtime: ImeRuntime,
    session: ImeRuntimeSession,
    requests: Option<Receiver<FakeReq>>,
    arrivals: Receiver<()>,
    _librime: MutexGuard<'static, ()>,
}

impl HabitFixture {
    fn new(settings_json: Option<&str>, with_provider: bool, extra_dict: &str) -> Self {
        let librime = LIBRIME.lock().unwrap_or_else(PoisonError::into_inner);
        let worktree = Path::new(env!("CARGO_MANIFEST_DIR"))
            .ancestors()
            .nth(2)
            .unwrap();
        let name = smoke_fixture::scratch_dir("habits");
        let dir = worktree.join("target").join(name.file_name().unwrap());
        smoke_fixture::write(&dir).unwrap();
        if !extra_dict.is_empty() {
            let dict = dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID));
            let mut text = std::fs::read_to_string(&dict).unwrap();
            text.push_str(extra_dict);
            std::fs::write(&dict, text).unwrap();
        }
        if let Some(json) = settings_json {
            std::fs::write(dir.join(english_mode::SETTINGS_FILE), json).unwrap();
        }
        let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy());
        runtime.init().unwrap();
        let requests = if with_provider {
            let (tx, rx) = mpsc::channel();
            runtime.set_prediction_provider(Some(Arc::new(FakeProvider(tx))));
            Some(rx)
        } else {
            None
        };
        let session = runtime.create_session().unwrap();
        let (arrivals_tx, arrivals_rx) = mpsc::channel();
        session.set_state_callback(Some(Arc::new(move || {
            let _ = arrivals_tx.send(());
        })));
        Self {
            dir,
            runtime,
            session,
            requests,
            arrivals: arrivals_rx,
            _librime: librime,
        }
    }

    fn commit_code(&self, code: &str, index: usize) -> ImeState {
        let keys: Vec<_> = code.bytes().map(|b| (u32::from(b), 0)).collect();
        self.session.process_keys_result(&keys).unwrap();
        self.session.select_candidate_on_page(index).unwrap()
    }

    fn commit_word(&self, index: usize) -> ImeState {
        self.commit_code(smoke_fixture::CODE, index)
    }

    fn wait_overlay(&self) -> ImeState {
        self.arrivals
            .recv_timeout(TIMEOUT)
            .expect("expected habit/prediction arrival");
        self.session.peek_state()
    }

    fn drain_arrivals(&self) {
        while self.arrivals.try_recv().is_ok() {}
    }
}

impl Drop for HabitFixture {
    fn drop(&mut self) {
        self.session.set_state_callback(None);
        let _ = self.runtime.shutdown();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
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
fn works_without_ai_provider_and_enforces_desktop_key_rules() {
    // No AI provider at all, default settings (cloud off, inputHabits on).
    let extra = "第\tdd\n明天\tmt\n下午\txw\n开会\tkh\n";
    let f = HabitFixture::new(None, false, extra);

    // Learn: 第 -> 明天, 第 -> 下午, 第 -> 开会 (seen once is enough).
    f.commit_code("dd", 0); // 第
    f.commit_code("mt", 0); // 明天
    f.session.invalidate_prediction_context();
    f.commit_code("dd", 0); // 第
    f.commit_code("xw", 0); // 下午
    f.session.invalidate_prediction_context();
    f.commit_code("dd", 0); // 第
    f.commit_code("kh", 0); // 开会
    f.session.invalidate_prediction_context();

    // Typing 第 then '1' BEFORE the 400 ms list appears still types '1'.
    f.drain_arrivals();
    let commit_fast = f.commit_code("dd", 0);
    assert!(!commit_fast.prediction, "desktop must not show habits synchronously");
    let digit1_before_list = f.session.process_key_result(b'1'.into(), 0).unwrap();
    assert!(!digit1_before_list.accepted, "digit 1 before list appears must pass through");
    assert!(digit1_before_list.state.committed.is_none());
    assert!(!digit1_before_list.state.prediction);
    assert!(f.arrivals.recv_timeout(Duration::from_millis(500)).is_err());

    // Commit 第 and wait for the 400 ms desktop habit list.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    let started = Instant::now();
    let commit = f.commit_code("dd", 0);
    assert!(!commit.prediction, "desktop must not show habits synchronously");
    let overlay = f.wait_overlay();
    assert!(started.elapsed() >= Duration::from_millis(350));
    assert!(overlay.prediction);
    assert_eq!(overlay.prediction_source, Some(PredictionSource::Habit));
    assert!(overlay.cloud_focused);
    assert_eq!(overlay.select_keys.as_deref(), Some("123"));
    assert_eq!(overlay.candidates.len(), 3);

    // Unified rule: Tab, 1..=count, arrows, Esc belong to the list; Backspace bypasses.
    assert!(!should_bypass_empty_composition(XK_TAB, 0, &overlay));
    assert!(!should_bypass_empty_composition(XK_ESCAPE, 0, &overlay));
    assert!(!should_bypass_empty_composition(XK_LEFT, 0, &overlay));
    assert!(!should_bypass_empty_composition(XK_RIGHT, 0, &overlay));
    assert!(!should_bypass_empty_composition(XK_UP, 0, &overlay));
    assert!(!should_bypass_empty_composition(XK_DOWN, 0, &overlay));
    assert!(should_bypass_empty_composition(XK_BACK_SPACE, 0, &overlay));
    assert_eq!(enter_action(&overlay), EnterAction::ForwardToRime);

    // Digit above count ('4') closes list and passes through.
    let digit4 = f.session.process_key_result(b'4'.into(), 0).unwrap();
    assert!(!digit4.accepted);
    assert!(digit4.state.committed.is_none());
    assert!(!digit4.state.prediction);

    // Space / Enter before moving highlight with an arrow pass through and close the list.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    f.commit_code("dd", 0);
    f.wait_overlay();
    let space_unmoved = f.session.process_key_result(XK_SPACE, 0).unwrap();
    assert!(!space_unmoved.accepted && space_unmoved.state.committed.is_none() && !space_unmoved.state.prediction);

    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    f.commit_code("dd", 0);
    f.wait_overlay();
    let enter_unmoved = f.session.process_enter().unwrap();
    assert!(!enter_unmoved.accepted && enter_unmoved.state.committed.is_none() && !enter_unmoved.state.prediction);

    // Esc closes.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    f.commit_code("dd", 0);
    f.wait_overlay();
    let esc = f.session.process_key_result(XK_ESCAPE, 0).unwrap();
    assert!(esc.accepted && !esc.state.prediction && esc.state.committed.is_none());

    // Tab commits the first suggestion.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    f.commit_code("dd", 0);
    let ov = f.wait_overlay();
    let expected_first = ov.candidates[0].text.clone();
    let tab = f.session.process_key_result(XK_TAB, 0).unwrap();
    assert!(tab.accepted);
    assert_eq!(tab.state.committed.as_deref(), Some(expected_first.as_str()));

    // Digit '3' commits third item directly without pressing Down first.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    f.commit_code("dd", 0);
    let ov = f.wait_overlay();
    let third = ov.candidates[2].text.clone();
    let digit3 = f.session.process_key_result(b'3'.into(), 0).unwrap();
    assert!(digit3.accepted && digit3.state.committed.as_deref() == Some(third.as_str()));

    // Arrow moves to index 1, then Space commits it.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    f.commit_code("dd", 0);
    let ov_after_digit = f.wait_overlay();
    let expected_second = ov_after_digit.candidates[1].text.clone();
    let moved = f.session.process_key_result(XK_RIGHT, 0).unwrap();
    assert!(moved.accepted && moved.state.highlighted_candidate_index == 1);
    let spaced = f.session.process_key_result(XK_SPACE, 0).unwrap();
    assert!(spaced.accepted && spaced.state.committed.as_deref() == Some(expected_second.as_str()));

    // Arrow + Enter commits highlighted item.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    f.commit_code("dd", 0);
    let ov_before_enter = f.wait_overlay();
    let expected_enter = ov_before_enter.candidates[1].text.clone();
    f.session.process_key_result(XK_DOWN, 0).unwrap();
    let entered_commit = f.session.process_enter().unwrap();
    assert!(entered_commit.accepted);
    assert_eq!(entered_commit.state.committed.as_deref(), Some(expected_enter.as_str()));
}

#[test]
fn delete_after_commit_discards_held_back_pair_and_never_learns_it() {
    let f = HabitFixture::new(None, false, "");

    // Commit 甲 then 乙, then immediately press Backspace -> 甲 -> 乙 must NOT be learned.
    f.commit_word(0); // 甲
    f.commit_word(1); // 乙 (held back in pending_learn)
    assert!(f.session.should_bypass_key(XK_BACK_SPACE, 0));

    // Now commit 甲 again: no habit should appear!
    f.drain_arrivals();
    f.commit_word(0);
    assert!(matches!(
        f.arrivals.recv_timeout(QUIET),
        Err(RecvTimeoutError::Timeout)
    ));
    assert!(!f.session.peek_state().prediction);
    assert_eq!(f.runtime.input_habits_count(), 0);

    // Same via key_left_to_application(XK_BACK_SPACE, 0).
    f.commit_word(1); // 乙
    f.session.key_left_to_application(XK_BACK_SPACE, 0);
    assert_eq!(f.runtime.input_habits_count(), 0);
}

#[test]
fn private_sensitive_and_no_suggestions_policies_never_learn_or_suggest_habits() {
    let f = HabitFixture::new(None, false, "");

    // Seed one valid habit in normal context.
    f.commit_word(0); // 甲
    f.commit_word(1); // 乙
    f.session.invalidate_prediction_context();
    assert_eq!(f.runtime.input_habits_count(), 1);

    // Private context (learning == false): must neither suggest nor learn.
    f.session.set_input_policy(InputContextPolicy::private());
    f.drain_arrivals();
    f.commit_word(0); // 甲 -> should NOT suggest 乙
    assert!(matches!(
        f.arrivals.recv_timeout(QUIET),
        Err(RecvTimeoutError::Timeout)
    ));
    assert!(!f.session.peek_state().prediction);
    f.commit_word(2); // 丙 -> should NOT learn 甲 -> 丙
    f.session.invalidate_prediction_context();
    assert_eq!(f.runtime.input_habits_count(), 1);

    // NO_SUGGESTIONS context (learning == false, allow_explicit_word_actions == true):
    // must also NOT learn or suggest habits.
    f.session.set_input_policy(InputContextPolicy {
        composing: true,
        learning: false,
        allow_explicit_word_actions: true,
    });
    f.drain_arrivals();
    f.commit_word(0);
    assert!(matches!(
        f.arrivals.recv_timeout(QUIET),
        Err(RecvTimeoutError::Timeout)
    ));
    f.commit_word(3); // 丁
    f.session.invalidate_prediction_context();
    assert_eq!(f.runtime.input_habits_count(), 1);

    // Sensitive (password) context blocks composing too.
    f.session.set_input_policy(InputContextPolicy::sensitive());
    assert!(!f.session.process_key_result(b'a'.into(), 0).unwrap().accepted);
    assert_eq!(f.runtime.input_habits_count(), 1);
}

#[test]
fn ai_order_swap_error_slow_in_use_selection_and_mobile_instant_modes() {
    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":150,"composing":false}}"#;
    let f = HabitFixture::new(Some(settings), true, "明天\tmt\n下午\txw\n开会\tkh\n见\tjn\n");
    let requests = f.requests.as_ref().unwrap();

    // Enable mobile instant habits mode to test synchronous single-state-update delivery
    // and touch-in-use swap protection.
    f.session.set_instant_habits(true);

    // Learn 明天 -> 下午 (count 2) and 明天 -> 开会 (count 1).
    let drain_ai = || {
        if let Ok(req) = requests.recv_timeout(Duration::from_millis(400)) {
            let _ = req.reply.send(Ok(Vec::new()));
        }
        f.drain_arrivals();
    };
    f.commit_code("mt", 0);
    drain_ai();
    f.commit_code("xw", 0);
    drain_ai();
    f.session.invalidate_prediction_context();
    f.commit_code("mt", 0);
    drain_ai();
    f.commit_code("xw", 0);
    drain_ai();
    f.session.invalidate_prediction_context();
    f.commit_code("mt", 0);
    drain_ai();
    f.commit_code("kh", 0);
    drain_ai();
    f.session.invalidate_prediction_context();

    // 1. Mobile instant: commit 明天 immediately returns committed AND habit candidates in ONE state!
    let commit = f.commit_code("mt", 0);
    assert_eq!(commit.committed.as_deref(), Some("明天"));
    assert!(commit.prediction);
    assert_eq!(commit.prediction_source, Some(PredictionSource::Habit));
    assert_eq!(
        commit.candidates.iter().map(|c| c.text.as_str()).collect::<Vec<_>>(),
        vec!["下午", "开会"]
    );

    // AI request carries habits: ["下午", "开会"] and publishes loading=true alongside habits.
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    assert_eq!(req.query.habits, vec!["下午", "开会"]);
    let loading_state = f.wait_overlay();
    assert!(loading_state.prediction_loading);
    assert_eq!(loading_state.prediction_source, Some(PredictionSource::Habit));

    // Highlight "开会" explicitly before AI arrives; selection must stay on "开会" after swap.
    let hl = f.session.highlight_candidate_on_page(1).unwrap();
    assert_eq!(hl.candidates[hl.highlighted_candidate_index].text, "开会");

    // AI returns ["下午三点", "开会", "都可以"] -> merged ["下午三点", "开会", "都可以", "下午"] (deduped).
    req.reply
        .send(Ok(items(&["下午三点", "开会", "都可以"])))
        .unwrap();
    let merged = f.wait_overlay();
    assert_eq!(merged.prediction_source, Some(PredictionSource::Mixed));
    assert!(!merged.prediction_loading);
    assert_eq!(
        merged.candidates.iter().map(|c| c.text.as_str()).collect::<Vec<_>>(),
        vec!["下午三点", "开会", "都可以", "下午"]
    );
    assert_eq!(
        merged.candidates[merged.highlighted_candidate_index].text,
        "开会",
        "selected item must stay selected after AI swap"
    );

    // 2. Touch/in-use guard: mark_prediction_in_use prevents AI swap and stops loading!
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    let commit = f.commit_code("mt", 0);
    assert_eq!(commit.prediction_source, Some(PredictionSource::Habit));
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    f.drain_arrivals();
    f.session.mark_prediction_in_use();
    f.drain_arrivals();
    req.reply.send(Ok(items(&["替换词"]))).unwrap();
    assert!(matches!(
        f.arrivals.recv_timeout(Duration::from_millis(300)),
        Err(RecvTimeoutError::Timeout)
    ));
    let stayed = f.session.peek_state();
    assert_eq!(stayed.prediction_source, Some(PredictionSource::Habit));
    assert!(!stayed.prediction_loading);
    assert_eq!(
        stayed.candidates.iter().map(|c| c.text.as_str()).collect::<Vec<_>>(),
        vec!["下午", "开会"]
    );

    // 3. AI error -> habits stay intact.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    let commit = f.commit_code("mt", 0);
    assert_eq!(commit.prediction_source, Some(PredictionSource::Habit));
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    req.reply.send(Err("network down".into())).unwrap();
    std::thread::sleep(Duration::from_millis(120));
    let stayed = f.session.peek_state();
    assert!(stayed.prediction);
    assert_eq!(stayed.prediction_source, Some(PredictionSource::Habit));
    assert_eq!(stayed.candidates[0].text, "下午");

    // 4. AI returns empty -> habits stay intact.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    let commit = f.commit_code("mt", 0);
    assert_eq!(commit.prediction_source, Some(PredictionSource::Habit));
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    req.reply.send(Ok(Vec::new())).unwrap();
    std::thread::sleep(Duration::from_millis(120));
    let stayed = f.session.peek_state();
    assert!(stayed.prediction);
    assert_eq!(stayed.prediction_source, Some(PredictionSource::Habit));

    // 5. AI is slow (never answers before next key) -> next key cancels both.
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    let commit = f.commit_code("mt", 0);
    assert!(commit.prediction);
    let slow_req = requests.recv_timeout(TIMEOUT).unwrap();
    // Drain the loading=true notification emitted when the AI request started.
    let _ = f.wait_overlay();
    f.drain_arrivals();
    let typed = f.session.process_key_result(b'a'.into(), 0).unwrap();
    assert!(!typed.state.prediction && !typed.state.prediction_loading);
    let _ = slow_req.reply.send(Ok(items(&["太晚了"])));
    assert!(matches!(
        f.arrivals.recv_timeout(Duration::from_millis(300)),
        Err(RecvTimeoutError::Timeout)
    ));
    assert!(!f.session.peek_state().prediction);
    assert!(!f.session.peek_state().prediction_loading);
}

#[test]
fn forget_one_suggestion_on_off_and_second_process_clear_work_end_to_end() {
    let f = HabitFixture::new(None, false, "明天\tmt\n下午\txw\n开会\tkh\n");
    f.session.set_instant_habits(true);

    // Learn 明天 -> 下午 and 明天 -> 开会.
    f.commit_code("mt", 0);
    f.commit_code("xw", 0);
    f.session.invalidate_prediction_context();
    f.commit_code("mt", 0);
    f.commit_code("kh", 0);
    f.session.invalidate_prediction_context();
    f.runtime.flush_input_habits();
    assert_eq!(f.runtime.input_habits_count(), 2);

    // Forget one suggestion ("下午") for the present context.
    let commit = f.commit_code("mt", 0);
    assert_eq!(commit.candidates.len(), 2);
    let after_forget = f.session.forget_habit_suggestion("下午").unwrap();
    assert!(after_forget.prediction);
    assert_eq!(
        after_forget
            .candidates
            .iter()
            .map(|c| c.text.as_str())
            .collect::<Vec<_>>(),
        vec!["开会"]
    );
    f.runtime.flush_input_habits();
    assert_eq!(f.runtime.input_habits_count(), 1);

    // Switch off inputHabits: stops learning and suggesting, keeps stored pairs until cleared.
    InputHabitsSettings::write_enabled(&f.dir, false).unwrap();
    f.runtime.reload_without_deploy().unwrap();
    let commit_off = f.commit_code("mt", 0);
    assert!(!commit_off.prediction);
    f.commit_code("xw", 0);
    f.session.invalidate_prediction_context();
    f.runtime.flush_input_habits();
    assert_eq!(f.runtime.input_habits_count(), 1);

    // Switch back on: the previously kept pair ("明天" -> "开会") is still there!
    InputHabitsSettings::write_enabled(&f.dir, true).unwrap();
    f.runtime.reload_without_deploy().unwrap();
    let commit_on = f.commit_code("mt", 0);
    assert!(commit_on.prediction);
    assert_eq!(commit_on.candidates[0].text, "开会");

    // Second process (App) clears habits on disk while IME is running.
    f.session.set_instant_habits(false);
    f.session.invalidate_prediction_context();
    f.drain_arrivals();
    HabitStore::clear_on_disk(&f.dir).unwrap();

    // Next commit in the running IME notices the clear on the worker and shows nothing,
    // and never writes old entries back to disk.
    f.commit_code("mt", 0);
    assert!(matches!(
        f.arrivals.recv_timeout(QUIET),
        Err(RecvTimeoutError::Timeout)
    ));
    assert!(!f.session.peek_state().prediction);
    f.runtime.flush_input_habits();
    assert_eq!(
        HabitStore::count_on_disk(&f.dir, keytao_core::input_habits::unix_now_secs()),
        0
    );
}

#[cfg(unix)]
#[test]
fn unwritable_root_continues_working_in_memory_only() {
    use std::os::unix::fs::PermissionsExt;

    let dir = std::env::temp_dir().join(format!("keytao-ro-habits-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    // Make directory read-only (simulates iPhone keyboard extension without full access).
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o555)).unwrap();

    let mut store = HabitStore::new();
    let t = 1_700_000_000;
    store.load_from_disk(&dir, t);
    store.learn_pair(None, "明天", "下午", t);
    store.flush_to_disk(&dir, t); // Must not panic or drop in-memory entry.
    assert_eq!(
        store.suggest(
            &LookupContext {
                prev_commit: None,
                last_commit: "明天".into(),
                recent_text: "明天".into(),
            },
            t
        ),
        vec!["下午"]
    );
    assert!(!dir.join(HABITS_FILE).exists());

    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755)).unwrap();
    let _ = std::fs::remove_dir_all(&dir);
}

// ── Replay evaluation (20 short chats + 3 longer texts, 键道 & 拼音) ──────────

/// 20 short Chinese chat texts + 3 longer texts, each segmented both in
/// 键道 style (short words / single chars) and 拼音 style (phrases).
fn replay_corpus() -> (Vec<Vec<&'static str>>, Vec<Vec<&'static str>>) {
    // 键道-style short word/char commits (20 short chats + 3 longer paragraphs)
    let jiandao: Vec<Vec<&'static str>> = vec![
        // 20 short chats
        vec!["明天", "下午", "三点", "开会", "，", "记得", "带", "电脑", "。"],
        vec!["晚上", "一起", "去", "吃饭", "吗", "？", "我", "快", "下班", "了", "。"],
        vec!["今天", "天气", "真", "好", "，", "周末", "出去", "走走", "吧", "。"],
        vec!["这个", "方案", "我", "已经", "改", "好了", "，", "你", "看", "一下", "。"],
        vec!["麻烦", "把", "文档", "发", "我", "一份", "，", "谢谢", "。"],
        vec!["刚刚", "开会", "的时候", "忘记", "说", "了", "，", "进度", "正常", "。"],
        vec!["到了", "楼下", "给", "我", "发", "消息", "，", "我", "马上", "下去", "。"],
        vec!["好的", "没问题", "，", "下午", "两点", "见", "。"],
        vec!["项目", "上线", "前", "再", "跑", "一遍", "测试", "吧", "。"],
        vec!["今天", "有点", "堵车", "，", "可能", "晚", "十分钟", "到", "。"],
        vec!["帮", "我", "看", "一下", "这个", "报错", "是", "什么", "原因", "。"],
        vec!["已经", "提交", "代码", "了", "，", "有空", "帮", "我", "审核", "一下", "。"],
        vec!["明天", "上午", "有", "客户", "拜访", "，", "下午", "回", "公司", "。"],
        vec!["咖啡", "要", "冰美式", "还是", "拿铁", "？", "我", "顺路", "带", "过去", "。"],
        vec!["周末", "打算", "去", "爬山", "，", "要", "一起", "吗", "？"],
        vec!["会议", "纪要", "已经", "整理", "好了", "，", "放", "在", "群里", "了", "。"],
        vec!["这个", "需求", "优先", "做", "核心", "功能", "，", "界面", "后面", "再", "调", "。"],
        vec!["刚刚", "测", "了一遍", "，", "现在", "完全", "没问题", "了", "。"],
        vec!["回", "家", "路上", "记得", "买", "点", "水果", "回来", "。"],
        vec!["下周", "一", "早上", "九点", "同步", "一下", "最新", "进展", "。"],
        // 3 longer texts
        vec![
            "关于", "这次", "版本", "发布", "，", "我们", "明天", "下午", "三点", "开会", "确认",
            "最终", "清单", "。", "目前", "核心", "功能", "已经", "提交", "代码", "了", "，",
            "测试", "同学", "正在", "跑", "一遍", "测试", "。", "如果", "没有", "新的", "报错",
            "，", "就", "按", "计划", "周五", "上线", "。",
        ],
        vec![
            "今天", "上午", "和", "产品", "讨论", "了", "这个", "方案", "，", "大家", "觉得",
            "优先", "保证", "响应", "速度", "和", "本地", "隐私", "。", "文档", "我", "已经",
            "整理", "好了", "，", "麻烦", "你", "看", "一下", "有没有", "遗漏", "的", "地方",
            "，", "有", "问题", "随时", "在", "群里", "说", "。",
        ],
        vec![
            "这周", "工作", "进度", "正常", "，", "主要", "完成", "了", "数据", "存储", "和",
            "性能", "测试", "。", "明天", "上午", "继续", "跟进", "边界", "情况", "，", "下午",
            "两点", "和", "前端", "对齐", "接口", "字段", "。", "晚上", "如果", "不", "加班",
            "，", "我们", "一起", "去", "吃饭", "吧", "。",
        ],
    ];

    // 拼音-style longer phrase commits for the same 20 short chats + 3 longer texts
    let pinyin: Vec<Vec<&'static str>> = vec![
        vec!["明天下午", "三点开会", "，", "记得带电脑", "。"],
        vec!["晚上一起", "去吃饭吗", "？", "我快下班了", "。"],
        vec!["今天天气", "真好", "，", "周末出去", "走走吧", "。"],
        vec!["这个方案", "我已经改好了", "，", "你看一下", "。"],
        vec!["麻烦把文档", "发我一份", "，", "谢谢", "。"],
        vec!["刚刚开会的时候", "忘记说了", "，", "进度正常", "。"],
        vec!["到了楼下", "给我发消息", "，", "我马上下去", "。"],
        vec!["好的没问题", "，", "下午两点见", "。"],
        vec!["项目上线前", "再跑一遍", "测试吧", "。"],
        vec!["今天有点堵车", "，", "可能晚十分钟到", "。"],
        vec!["帮我看一下", "这个报错", "是什么原因", "。"],
        vec!["已经提交代码了", "，", "有空帮我", "审核一下", "。"],
        vec!["明天上午", "有客户拜访", "，", "下午回公司", "。"],
        vec!["咖啡要冰美式", "还是拿铁", "？", "我顺路带过去", "。"],
        vec!["周末打算", "去爬山", "，", "要一起吗", "？"],
        vec!["会议纪要", "已经整理好了", "，", "放在群里了", "。"],
        vec!["这个需求", "优先做核心功能", "，", "界面后面再调", "。"],
        vec!["刚刚测了一遍", "，", "现在完全", "没问题了", "。"],
        vec!["回家路上", "记得买点水果", "回来", "。"],
        vec!["下周一早上", "九点同步一下", "最新进展", "。"],
        vec![
            "关于这次版本发布", "，", "我们明天下午", "三点开会", "确认最终清单", "。",
            "目前核心功能", "已经提交代码了", "，", "测试同学正在", "再跑一遍", "测试", "。",
            "如果没有新的", "报错", "，", "就按计划", "周五上线", "。",
        ],
        vec![
            "今天上午和产品", "讨论了这个方案", "，", "大家觉得优先保证", "响应速度和本地隐私", "。",
            "文档我已经", "整理好了", "，", "麻烦你看一下", "有没有遗漏的地方", "，",
            "有问题随时", "在群里说", "。",
        ],
        vec![
            "这周工作", "进度正常", "，", "主要完成了", "数据存储和性能测试", "。",
            "明天上午", "继续跟进边界情况", "，", "下午两点", "和前端对齐接口字段", "。",
            "晚上如果不加班", "，", "我们晚上一起", "去吃饭吗", "。",
        ],
    ];

    (jiandao, pinyin)
}

fn eval_replay(pass1: &[Vec<&str>], pass2: &[Vec<&str>], scoring: ScoringParams) -> (usize, usize, usize, usize) {
    let mut store = HabitStore::new().with_scoring(scoring);
    let mut clock: u64 = 1_700_000_000;

    // Pass 1: user types all texts on day 0 (plus older competing habits 25 days earlier).
    let old_clock = clock - 25 * 86_400;
    for (prev, distractor) in [
        ("明天", "放假"),
        ("下午", "喝茶"),
        ("今天", "下雨"),
        ("这个", "问题"),
        ("已经", "结束"),
        ("明天下午", "休息"),
        ("这个方案", "取消"),
        ("晚上一起", "看电影"),
    ] {
        for _ in 0..3 {
            store.learn_pair(None, prev, distractor, old_clock);
        }
    }

    for doc in pass1 {
        let mut chain = HabitChain::default();
        for &tok in doc {
            let (finalized, _) = chain.on_commit(tok, clock);
            if let Some(p) = finalized {
                store.learn_pending(p);
            }
            clock += 2;
        }
        if let Some(p) = chain.finalize_and_break() {
            store.learn_pending(p);
        }
        clock += 60;
    }

    // Pass 2: replay with small realistic edits one day later; measure Top-1 / Top-3 / Top-5 hit rate.
    clock += 86_400;
    let mut total_predictable = 0usize;
    let mut hit1 = 0usize;
    let mut hit3 = 0usize;
    let mut hit5 = 0usize;

    for doc in pass2 {
        let mut chain = HabitChain::default();
        for &tok in doc {
            let is_word = !keytao_core::input_habits::is_pure_punctuation_or_space(tok);
            if is_word {
                if let Some(ctx) = LookupContext::from_chain(&chain) {
                    total_predictable += 1;
                    let suggestions = store.suggest(&ctx, clock);
                    if let Some(pos) = suggestions.iter().position(|s| s == tok) {
                        if pos == 0 {
                            hit1 += 1;
                        }
                        if pos < 3 {
                            hit3 += 1;
                        }
                        if pos < 5 {
                            hit5 += 1;
                        }
                    }
                }
            }
            let (finalized, _) = chain.on_commit(tok, clock);
            if let Some(p) = finalized {
                store.learn_pending(p);
            }
            clock += 2;
        }
        if let Some(p) = chain.finalize_and_break() {
            store.learn_pending(p);
        }
        clock += 60;
    }

    (total_predictable, hit1, hit3, hit5)
}

#[test]
fn replay_study_compares_scoring_formulas_for_jiandao_and_pinyin() {
    let (jiandao_1, pinyin_1) = replay_corpus();

    // Pass 2: same 20 short chats + 3 longer texts with small realistic edits
    // (synonyms, extra modifiers, slightly changed endings, and a suffix-matched long commit).
    let mut jiandao_2 = jiandao_1.clone();
    jiandao_2[0] = vec!["明天", "下午", "三点", "开会", "，", "记得", "带", "笔记本", "。"];
    jiandao_2[1] = vec!["晚上", "一起", "去", "吃饭", "吗", "？", "我", "快", "下班", "了", "。"];
    jiandao_2[3] = vec!["这个", "方案", "我", "已经", "改", "好了", "，", "你", "看", "一下", "吧", "。"];
    jiandao_2[7] = vec!["好的", "没问题", "，", "明天", "下午", "两点", "见", "。"];
    jiandao_2[10] = vec!["帮", "我", "看", "一下", "这个", "报错", "是", "什么", "情况", "。"];

    let mut pinyin_2 = pinyin_1.clone();
    pinyin_2[0] = vec!["我们明天下午", "三点开会", "，", "记得带电脑", "。"]; // suffix match "明天下午"!
    pinyin_2[3] = vec!["这个方案", "我已经改好了", "，", "你看一下", "。"];
    pinyin_2[11] = vec!["已经提交代码了", "，", "有空帮我", "审核一下", "。"];

    let formulas = [
        (
            "A: default (half_life=14d, bigram=2.4)",
            ScoringParams::default(),
        ),
        (
            "B: fast_decay (half_life=7d, bigram=2.4)",
            ScoringParams {
                half_life_days: 7.0,
                ..ScoringParams::default()
            },
        ),
        (
            "C: slow_decay (half_life=60d, bigram=2.4)",
            ScoringParams {
                half_life_days: 60.0,
                ..ScoringParams::default()
            },
        ),
        (
            "D: flat_unigram (half_life=365d, bigram=1.0)",
            ScoringParams {
                half_life_days: 365.0,
                bigram_base: 1.0,
                bigram_len_step: 0.0,
                ..ScoringParams::default()
            },
        ),
    ];

    let mut default_jd_rate = 0.0;
    let mut default_py_rate = 0.0;

    for (label, params) in formulas {
        let (jd_n, jd_1, jd_3, jd_5) = eval_replay(&jiandao_1, &jiandao_2, params);
        let (py_n, py_1, py_3, py_5) = eval_replay(&pinyin_1, &pinyin_2, params);
        let jd_r3 = 100.0 * jd_3 as f64 / jd_n as f64;
        let py_r3 = 100.0 * py_3 as f64 / py_n as f64;
        println!(
            "REPLAY | {label:<46} | 键道 Top1={jd_1}/{jd_n} ({:.1}%) Top3={jd_3}/{jd_n} ({jd_r3:.1}%) Top5={jd_5}/{jd_n} | 拼音 Top1={py_1}/{py_n} ({:.1}%) Top3={py_3}/{py_n} ({py_r3:.1}%) Top5={py_5}/{py_n}",
            100.0 * jd_1 as f64 / jd_n as f64,
            100.0 * py_1 as f64 / py_n as f64,
        );
        if label.starts_with("A:") {
            default_jd_rate = jd_r3;
            default_py_rate = py_r3;
        }
    }

    assert!(
        default_jd_rate >= 75.0,
        "expected strong Jiandao Top-3 hit rate, got {default_jd_rate:.1}%"
    );
    assert!(
        default_py_rate >= 65.0,
        "expected strong Pinyin Top-3 hit rate, got {default_py_rate:.1}%"
    );
}

#[test]
fn habit_delete_chords_forget_highlighted_suggestion_immediately() {
    use keytao_core::key_policy::{self, PredictionListKeyAction};
    let f = HabitFixture::new(None, false, "明天\tmt\n下午\txw\n开会\tkh\n见\tjn\n");
    f.session.set_instant_habits(true);

    // Learn 明天 -> 下午 (x2), 明天 -> 开会 (x1), 明天 -> 见 (x1).
    for (second, repeats) in [("xw", 2), ("kh", 1), ("jn", 1)] {
        for _ in 0..repeats {
            f.commit_code("mt", 0);
            f.commit_code(second, 0);
            f.session.invalidate_prediction_context();
        }
    }

    // 1. Habit list starts focused: Shift/Ctrl + Delete/Backspace forget immediately.
    let commit = f.commit_code("mt", 0);
    assert!(commit.prediction && commit.cloud_focused);
    assert_eq!(commit.candidates.len(), 3);
    assert_eq!(
        commit.candidates.iter().map(|c| c.text.as_str()).collect::<Vec<_>>(),
        vec!["下午", "开会", "见"]
    );
    for mods in [keytao_core::RIME_MOD_CONTROL, keytao_core::RIME_MOD_SHIFT] {
        for sym in [key_policy::XK_DELETE, key_policy::XK_BACK_SPACE] {
            assert_eq!(
                key_policy::prediction_list_key_action(sym, mods, &commit, false),
                Some(PredictionListKeyAction::ForgetHabit)
            );
        }
    }

    // 2. Move with ↓ to "开会" (index 1), press Ctrl+Delete -> forgets "开会".
    let moved = f.session.process_key_result(key_policy::XK_DOWN, 0).unwrap();
    assert!(moved.accepted && moved.state.cloud_focused);
    assert_eq!(moved.state.highlighted_candidate_index, 1);
    assert_eq!(moved.state.candidates[1].text, "开会");

    let after_ctrl_del = f
        .session
        .process_key_result(key_policy::XK_DELETE, keytao_core::RIME_MOD_CONTROL)
        .unwrap();
    assert!(after_ctrl_del.accepted);
    assert!(after_ctrl_del.state.prediction);
    assert!(after_ctrl_del.state.cloud_focused);
    assert_eq!(
        after_ctrl_del
            .state
            .candidates
            .iter()
            .map(|c| c.text.as_str())
            .collect::<Vec<_>>(),
        vec!["下午", "见"]
    );

    // 3. Shift+BackSpace (macOS Shift+Delete) forgets the highlighted "下午".
    let after_shift_bs = f
        .session
        .process_key_result(key_policy::XK_BACK_SPACE, keytao_core::RIME_MOD_SHIFT)
        .unwrap();
    assert!(after_shift_bs.accepted);
    assert_eq!(
        after_shift_bs
            .state
            .candidates
            .iter()
            .map(|c| c.text.as_str())
            .collect::<Vec<_>>(),
        vec!["见"]
    );

    // 4. Shift+Delete on the last remaining habit dismisses the overlay cleanly.
    let after_last_del = f
        .session
        .process_key_result(key_policy::XK_DELETE, keytao_core::RIME_MOD_SHIFT)
        .unwrap();
    assert!(after_last_del.accepted);
    assert!(!after_last_del.state.prediction);
    assert!(after_last_del.state.candidates.is_empty());

    // Re-committing 明天 offers no forgotten suggestions.
    f.session.invalidate_prediction_context();
    let fresh = f.commit_code("mt", 0);
    assert!(!fresh.prediction);
}
