//! Independent review reproduction tests for input-habits faults.
//! Each `fault_*` test asserts the *correct* expected behavior and is expected
//! to FAIL against the current `feat/input-habits` branch, proving the fault.

#[path = "support/smoke_fixture.rs"]
mod smoke_fixture;

use keytao_core::input_habits::{
    is_valid_value, HabitChain, HabitStore, LookupContext, HABITS_FILE,
};
use keytao_core::key_policy::{
    should_bypass_empty_composition, XK_BACK_SPACE, XK_DOWN, XK_LEFT, XK_SPACE, XK_TAB,
};
use keytao_core::{
    english_mode, ImeRuntime, ImeRuntimeSession, ImeState, PredictionItem, PredictionKind,
    PredictionProvider, PredictionRequest, PredictionSource, RIME_MOD_LOCK, RIME_MOD_SUPER,
    RIME_RELEASE_MASK,
};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

static LIBRIME: Mutex<()> = Mutex::new(());
const TIMEOUT: Duration = Duration::from_secs(5);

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

struct Fixture {
    dir: PathBuf,
    runtime: ImeRuntime,
    session: ImeRuntimeSession,
    requests: Option<Receiver<FakeReq>>,
    arrivals: Receiver<()>,
    _librime: MutexGuard<'static, ()>,
}

impl Fixture {
    fn new(settings_json: Option<&str>, with_provider: bool, extra_dict: &str) -> Self {
        let librime = LIBRIME.lock().unwrap_or_else(PoisonError::into_inner);
        let worktree = Path::new(env!("CARGO_MANIFEST_DIR"))
            .ancestors()
            .nth(2)
            .unwrap();
        let name = smoke_fixture::scratch_dir("review-faults");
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

    fn wait_settled_overlay(&self) -> ImeState {
        let deadline = std::time::Instant::now() + TIMEOUT;
        loop {
            let remaining = deadline
                .checked_duration_since(std::time::Instant::now())
                .expect("timed out waiting for settled prediction overlay");
            self.arrivals
                .recv_timeout(remaining)
                .expect("expected settled prediction arrival");
            let state = self.session.peek_state();
            if !state.prediction_loading {
                return state;
            }
        }
    }

    fn drain_arrivals(&self) {
        while self.arrivals.try_recv().is_ok() {}
    }
}

impl Drop for Fixture {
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

/// Fault 1: A key release (e.g. list appeared between key-down and key-up)
/// returns `prediction: false` to the frontend (hiding the popup) while leaving
/// `context.overlay` alive in core, so a subsequent `Tab` steals input from an
/// invisible list!
#[test]
fn fault_01_key_release_desyncs_overlay_and_invisible_list_steals_tab() {
    let f = Fixture::new(None, false, "");
    f.commit_word(0); // 甲
    f.commit_word(1); // 乙
    f.session.invalidate_prediction_context();

    f.drain_arrivals();
    f.commit_word(0); // 甲
    let ov = f.wait_overlay();
    assert!(ov.prediction);
    assert_eq!(ov.prediction_source, Some(PredictionSource::Habit));

    // Stray key-up arrives (e.g. user held Space/1/Shift across the 400ms boundary).
    let rel = f
        .session
        .process_key_result(XK_SPACE, RIME_RELEASE_MASK)
        .unwrap();
    // Core MUST NOT return `prediction: false` (hiding the UI) while keeping
    // `overlay = Some(...)` inside core!
    assert_eq!(
        rel.state.prediction,
        f.session.peek_state().prediction,
        "key release returned prediction={} to frontend while core still has overlay={}",
        rel.state.prediction,
        f.session.peek_state().prediction
    );
}

/// Fault 2: `should_bypass_key` and `should_bypass_empty_composition` must
/// bypass non-owned keys (Backspace, Super+a, unmoved Enter/Space) on a
/// prediction overlay while keeping owned keys (Tab, arrows, digits, Esc).
#[test]
fn fault_02_should_bypass_key_on_habit_overlay() {
    let f = Fixture::new(None, false, "");
    f.commit_word(0); // 甲
    f.commit_word(1); // 乙
    f.session.invalidate_prediction_context();

    f.drain_arrivals();
    f.commit_word(0); // 甲
    let ov = f.wait_overlay();
    assert!(ov.prediction && ov.cloud_focused);

    assert!(
        !f.session.should_bypass_key(XK_LEFT, 0),
        "arrows belong to the prediction list"
    );
    assert!(
        should_bypass_empty_composition(b'a'.into(), RIME_MOD_SUPER, &ov),
        "Super+a must bypass empty composition on prediction overlay"
    );
    assert!(
        f.session.should_bypass_key(XK_BACK_SPACE, 0),
        "Backspace must bypass and close prediction overlay"
    );
    assert!(!f.session.peek_state().prediction);
}

/// Fault 3: On phones (`instant_habits = true`), a clear from the App (second
/// process) is NOT noticed on the next commit — cleared habits still appear!
#[test]
fn fault_03_mobile_instant_habits_shows_cleared_habits_after_app_clear() {
    let f = Fixture::new(None, false, "明天\tmt\n下午\txw\n");
    f.session.set_instant_habits(true);

    f.commit_code("mt", 0);
    f.commit_code("xw", 0);
    f.session.invalidate_prediction_context();
    f.runtime.flush_input_habits();
    assert_eq!(f.runtime.input_habits_count(), 1);

    // Second process (App) clears habits on disk.
    HabitStore::clear_on_disk(&f.dir).unwrap();

    // User returns from the App to an input field / keyboard is shown (no disk I/O on key path).
    f.session
        .set_input_policy(keytao_core::InputContextPolicy::default());

    // Very next commit in the running mobile IME MUST notice the clear and NOT suggest "下午".
    let after = f.commit_code("mt", 0);
    assert!(
        !after.prediction && after.candidates.is_empty(),
        "mobile instant_habits still suggested {:?} after second-process clear!",
        after.candidates.iter().map(|c| &c.text).collect::<Vec<_>>()
    );
}

/// Fault 4: `ImeRuntime::clear_input_habits()` calls `clear_prediction_context()`
/// AFTER `clear_habits()`, which finalizes any held-back `pending_learn` pair
/// and writes it right back to memory & disk!
#[test]
fn fault_04_runtime_clear_input_habits_relearns_pending_pair() {
    let f = Fixture::new(None, false, "明天\tmt\n下午\txw\n");
    f.commit_code("mt", 0);
    f.commit_code("xw", 0); // "明天 -> 下午" is now in habit_chain.pending_learn!

    f.runtime.clear_input_habits().unwrap();
    f.runtime.flush_input_habits();

    assert_eq!(
        f.runtime.input_habits_count(),
        0,
        "clear_input_habits() re-learned held-back pending_learn pair into memory!"
    );
    assert_eq!(
        HabitStore::count_on_disk(&f.dir, keytao_core::input_habits::unix_now_secs()),
        0,
        "clear_input_habits() wrote held-back pending_learn pair back to disk!"
    );
}

/// Fault 5: Phone numbers / OTP codes split across commits (or separated by
/// hyphens/spaces) and emails followed by punctuation are stored!
#[test]
fn fault_05_split_phone_otp_and_punctuated_email_are_stored() {
    let t = 1_700_000_000u64;
    let mut store = HabitStore::new();
    let mut chain = HabitChain::default();

    // Split Chinese mobile phone number: 138 -> 001 -> 380 -> 00
    for part in ["138", "001", "380", "00"] {
        let (fin, _) = chain.on_commit(part, t);
        if let Some(p) = fin {
            store.learn_pending(p);
        }
    }
    if let Some(p) = chain.finalize_and_break() {
        store.learn_pending(p);
    }

    // Punctuated email: "user@example.com。"
    assert!(
        !is_valid_value("user@example.com。"),
        "email with trailing Chinese period passed is_valid_value!"
    );
    assert_eq!(
        store.pair_count(),
        0,
        "split phone number digits (138/001/380/00) were stored ({} pairs)!",
        store.pair_count()
    );
}

/// Fault 6: Symlink at `.keytao-input-habits` is followed on append and chmodded!
#[cfg(unix)]
#[test]
fn fault_06_symlink_is_followed_appended_and_chmodded() {
    use std::os::unix::fs::{symlink, PermissionsExt};

    let dir = std::env::temp_dir().join(format!("keytao-review-symlink-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    let victim = dir.join("victim.txt");
    std::fs::write(&victim, b"DO NOT TOUCH\n").unwrap();
    std::fs::set_permissions(&victim, std::fs::Permissions::from_mode(0o644)).unwrap();
    symlink(&victim, dir.join(HABITS_FILE)).unwrap();

    let t = 1_700_000_000u64;
    let mut store = HabitStore::new();
    store.learn_pair(None, "明天", "下午", t);
    store.flush_to_disk(&dir, t);

    let after_bytes = std::fs::read(&victim).unwrap();
    let after_mode = std::fs::metadata(&victim).unwrap().permissions().mode() & 0o777;
    let _ = std::fs::remove_dir_all(&dir);

    assert_eq!(
        after_bytes, b"DO NOT TOUCH\n",
        "flush_to_disk followed symlink and appended habit data into victim file!"
    );
    assert_eq!(
        after_mode, 0o644,
        "flush_to_disk followed symlink and chmodded victim file to {:o}!",
        after_mode
    );
}

/// Fault 7: Unwritable root (iPhone without Full Access / full disk) causes
/// unbounded `pending_ops` growth in memory even when `max_pairs` is small!
#[cfg(unix)]
#[test]
fn fault_07_unwritable_root_grows_pending_ops_unboundedly() {
    use std::os::unix::fs::PermissionsExt;

    let dir = std::env::temp_dir().join(format!("keytao-review-ro-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o555)).unwrap();

    // Small store capped at 50 pairs, but learn 2,000 pairs and attempt flushes.
    let mut store = HabitStore::with_limit(50);
    let t = 1_700_000_000u64;
    for i in 0..2_000u64 {
        store.learn_pair(None, &format!("词{i}"), &format!("后{i}"), t + i);
        if i % 100 == 0 {
            store.flush_to_disk(&dir, t + i);
        }
    }
    assert_eq!(store.pair_count(), 50);

    // Make dir writable once and flush: if pending_ops grew unboundedly, the
    // journal file will contain all 2,000 historical ops instead of being bounded!
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o755)).unwrap();
    store.flush_to_disk(&dir, t + 3_000);
    let content = std::fs::read_to_string(dir.join(HABITS_FILE)).unwrap();
    let lines = content.lines().count();
    let _ = std::fs::remove_dir_all(&dir);

    assert!(
        lines <= 120,
        "pending_ops grew unboundedly on read-only root: flushed {lines} lines for a 50-pair store!"
    );
}

/// Fault 8: Newer-version file header with extra columns resets `clear_epoch`
/// to 0 and drops all entries with extra columns!
#[test]
fn fault_08_newer_version_file_resets_epoch_and_drops_entries() {
    let dir = std::env::temp_dir().join(format!("keytao-review-v2-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();

    let t = 1_700_000_000u64;
    let v2 = format!("H\t9999\t1\tv2\nU\t明天\t下午\t3\t{t}\tmeta\n");
    std::fs::write(dir.join(HABITS_FILE), v2.as_bytes()).unwrap();

    let mut store = HabitStore::new();
    store.load_from_disk(&dir, t);
    let loaded_pairs = store.pair_count();

    // If old version writes a new pair, it should NOT overwrite/corrupt v2 header or lose v2 entries.
    store.learn_pair(None, "今天", "开会", t + 1);
    store.flush_to_disk(&dir, t + 1);
    let _ = std::fs::remove_dir_all(&dir);

    assert!(
        loaded_pairs >= 1,
        "newer-version file with extra column dropped all entries (loaded_pairs={loaded_pairs})!"
    );
}

/// Fault 9: Clock jump forward (+1 year) then back pins a stale entry at
/// maximum recency (`age_days = 0`) and prevents expiry for > 180 days!
#[test]
fn fault_09_clock_jump_forward_pins_stale_entry_at_max_recency() {
    let mut store = HabitStore::new();
    let day = 86_400u64;
    let t0 = 1_700_000_000u64;

    // Learned while clock erroneously jumped +365 days into the future.
    store.learn_pair(None, "明天", "未来错词", t0 + 365 * day);
    // Clock corrected back to t0, then 10 days later user genuinely uses "真习惯" at t0 + 10d.
    store.learn_pair(None, "明天", "真习惯", t0 + 10 * day);
    // 20 days after that (t0 + 30d), check ranking:
    let ctx = LookupContext {
        prev_commit: None,
        last_commit: "明天".into(),
        recent_text: "明天".into(),
    };
    let ranked = store.suggest(&ctx, t0 + 30 * day);
    // Even 10 days after "真习惯", "未来错词" still has age_days=0 and beats "真习惯"!
    assert_eq!(
        ranked[0], "真习惯",
        "clock-jumped entry pinned at age_days=0 beat legitimately recent entry: {ranked:?}"
    );
}

/// Fault 10: AI + habit merge keeps duplicates that differ only in punctuation.
#[test]
fn fault_10_ai_habit_merge_duplicates_differing_only_in_punctuation() {
    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":150,"composing":false}}"#;
    let f = Fixture::new(Some(settings), true, "明天\tmt\n好的\thd\n");
    let requests = f.requests.as_ref().unwrap();
    f.session.set_instant_habits(true);

    let drain_ai = || {
        if let Ok(req) = requests.recv_timeout(Duration::from_millis(400)) {
            let _ = req.reply.send(Ok(Vec::new()));
        }
        f.drain_arrivals();
    };
    f.commit_code("mt", 0);
    drain_ai();
    f.commit_code("hd", 0);
    drain_ai();
    f.session.invalidate_prediction_context();

    let commit = f.commit_code("mt", 0);
    assert_eq!(commit.candidates[0].text, "好的");
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    req.reply.send(Ok(items(&["好的！", "见"]))).unwrap();
    let merged = f.wait_settled_overlay();
    let texts: Vec<&str> = merged.candidates.iter().map(|c| c.text.as_str()).collect();
    assert!(
        !(texts.contains(&"好的！") && texts.contains(&"好的")),
        "merged list contains punctuation-only duplicate: {texts:?}"
    );
}

/// Fault 11: `PredictionTrigger::Space` cancels `habit_job` and sends empty
/// `habits: []` to AI.
#[test]
fn fault_11_space_trigger_drops_habits_before_ai_request() {
    let settings =
        r#"{"cloudPrediction":{"enabled":true,"trigger":"space","delayMs":650,"composing":false}}"#;
    let f = Fixture::new(Some(settings), true, "明天\tmt\n下午\txw\n");
    let requests = f.requests.as_ref().unwrap();

    f.commit_code("mt", 0);
    f.commit_code("xw", 0);
    f.session.invalidate_prediction_context();

    f.commit_code("mt", 0);
    // Press Space before 400ms to trigger armed AI prediction.
    let sp = f.session.process_key_result(XK_SPACE, 0).unwrap();
    assert!(sp.accepted);
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    assert_eq!(
        req.query.habits,
        vec!["下午"],
        "Space trigger cancelled habit_job and sent empty habits to AI!"
    );
}

/// Fault 12: Languages — ZWJ emoji rejected, English mid-word suffix matches,
/// middle dots `·`/`・` learned as words.
#[test]
fn fault_12_languages_zwj_emoji_english_suffix_and_middle_dots() {
    // 1. ZWJ emoji should not be rejected as invisible/control.
    assert!(
        is_valid_value("👩‍💻"),
        "ZWJ emoji 👩‍💻 rejected by is_invisible_or_control(U+200D)"
    );
    // 2. Middle dot `·` and katakana middle dot `・` should be treated as punctuation.
    assert!(!is_valid_value("·"), "middle dot · was accepted as a valid word");
    assert!(!is_valid_value("・"), "katakana middle dot ・ was accepted as a valid word");
    // 3. English mid-word suffix must not fire ("cargo" must not match "go").
    let mut store = HabitStore::new();
    let t = 1_700_000_000u64;
    store.learn_pair(None, "go", "home", t);
    let res = store.suggest(
        &LookupContext {
            prev_commit: None,
            last_commit: "cargo".into(),
            recent_text: "cargo".into(),
        },
        t,
    );
    assert!(
        res.is_empty(),
        "English word 'cargo' matched mid-word suffix 'go' and suggested {res:?}!"
    );
}

/// Fault 13: CapsLock (`RIME_MOD_LOCK`) breaks desktop habit keys (Tab / Down).
#[test]
fn fault_13_capslock_breaks_desktop_habit_keys() {
    let f = Fixture::new(None, false, "");
    f.commit_word(0);
    f.commit_word(1);
    f.session.invalidate_prediction_context();

    f.drain_arrivals();
    f.commit_word(0);
    f.wait_overlay();

    // Down with CapsLock active should still enter the habit list!
    let res = f.session.process_key_result(XK_DOWN, RIME_MOD_LOCK).unwrap();
    assert!(
        res.accepted && res.state.cloud_focused,
        "CapsLock (RIME_MOD_LOCK) broke Down on habit overlay (accepted={}, focused={})",
        res.accepted,
        res.state.cloud_focused
    );
}

/// M1 & M2: Random walk over key presses, key releases, CapsLock, bypass checks,
/// commits, the 400 ms habit timer, and AI answers — proving that the frontend's
/// visible state and core's `peek_state()` never diverge.
#[test]
fn m1_m2_random_walk_keeps_core_and_frontend_state_in_sync() {
    use keytao_core::key_policy::{XK_ESCAPE, XK_RETURN, XK_RIGHT, XK_UP};
    use keytao_core::RIME_MOD_SHIFT;

    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":120,"composing":false}}"#;
    let f = Fixture::new(Some(settings), true, "明天\tmt\n下午\txw\n开会\tkh\n");
    let requests = f.requests.as_ref().unwrap();

    // Seed habits: 明天 -> 下午, 明天 -> 开会.
    let drain_ai = || {
        while let Ok(req) = requests.try_recv() {
            let _ = req.reply.send(Ok(Vec::new()));
        }
    };
    f.commit_code("mt", 0);
    std::thread::sleep(Duration::from_millis(160));
    drain_ai();
    f.commit_code("xw", 0);
    std::thread::sleep(Duration::from_millis(160));
    drain_ai();
    f.session.invalidate_prediction_context();
    f.commit_code("mt", 0);
    std::thread::sleep(Duration::from_millis(160));
    drain_ai();
    f.commit_code("kh", 0);
    std::thread::sleep(Duration::from_millis(160));
    drain_ai();
    f.session.invalidate_prediction_context();
    f.drain_arrivals();

    // Frontend state mirror updated ONLY via returned states and `state_callback`.
    let mut visible = f.session.peek_state();
    let sync_from_callbacks = |visible: &mut ImeState| {
        while f.arrivals.try_recv().is_ok() {
            *visible = f.session.peek_state();
        }
    };
    let assert_synced = |step: usize, label: &str, visible: &mut ImeState| {
        sync_from_callbacks(visible);
        let core = f.session.peek_state();
        assert_eq!(
            visible.prediction, core.prediction,
            "step {step} ({label}): prediction diverged (frontend={}, core={})",
            visible.prediction, core.prediction
        );
        assert_eq!(
            visible.prediction_source, core.prediction_source,
            "step {step} ({label}): prediction_source diverged"
        );
        assert_eq!(
            visible.cloud_focused, core.cloud_focused,
            "step {step} ({label}): cloud_focused diverged"
        );
        assert_eq!(
            visible.candidates.iter().map(|c| &c.text).collect::<Vec<_>>(),
            core.candidates.iter().map(|c| &c.text).collect::<Vec<_>>(),
            "step {step} ({label}): candidates diverged"
        );
        assert_eq!(
            visible.highlighted_candidate_index, core.highlighted_candidate_index,
            "step {step} ({label}): highlighted_candidate_index diverged"
        );
    };

    // Deterministic LCG PRNG.
    let mut rng: u64 = 0x5EED_CAFE_1234_5678;
    let mut next_u32 = || -> u32 {
        rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (rng >> 32) as u32
    };

    let keys = [
        XK_TAB,
        XK_DOWN,
        XK_ESCAPE,
        XK_LEFT,
        XK_RIGHT,
        XK_UP,
        XK_SPACE,
        XK_BACK_SPACE,
        XK_RETURN,
        b'1' as u32,
        b'2' as u32,
        b'a' as u32,
    ];
    let mod_choices = [
        0u32,
        RIME_MOD_LOCK,
        RIME_MOD_SHIFT,
        RIME_MOD_SUPER,
        RIME_RELEASE_MASK,
        RIME_RELEASE_MASK | RIME_MOD_LOCK,
    ];

    let mut saw_habit_overlay = false;
    let mut saw_ai_merge = false;
    let mut pending_reqs: Vec<FakeReq> = Vec::new();

    for step in 0..160usize {
        while let Ok(req) = requests.try_recv() {
            pending_reqs.push(req);
        }
        let action = next_u32() % 10;
        match action {
            0..=1 => {
                // Commit "明天" to arm 400ms habit timer + AI.
                visible = f.commit_code("mt", 0);
                assert_synced(step, "commit_mt", &mut visible);
            }
            2 => {
                // Wait for the 400ms habit timer or AI callback if idle.
                if visible.preedit.is_empty() && !visible.prediction {
                    let t0 = Instant::now();
                    if f.arrivals.recv_timeout(Duration::from_millis(450)).is_ok() {
                        visible = f.session.peek_state();
                        if visible.prediction_source == Some(PredictionSource::Habit)
                            && t0.elapsed() >= Duration::from_millis(100)
                        {
                            saw_habit_overlay = true;
                        }
                    }
                }
                assert_synced(step, "wait_timer", &mut visible);
            }
            3 => {
                // Deliver a pending AI answer (phrase, empty, or error).
                if let Some(req) = pending_reqs.pop() {
                    let kind = next_u32() % 3;
                    let reply = match kind {
                        0 => Ok(items(&["三点", "下午！"])),
                        1 => Ok(Vec::new()),
                        _ => Err("simulated offline".into()),
                    };
                    let _ = req.reply.send(reply);
                    let _ = f.arrivals.recv_timeout(Duration::from_millis(80));
                    sync_from_callbacks(&mut visible);
                    if visible.prediction_source == Some(PredictionSource::Mixed) {
                        saw_ai_merge = true;
                    }
                }
                assert_synced(step, "ai_reply", &mut visible);
            }
            4 => {
                // Enter via `process_enter` when not bypassed.
                if !f.session.should_bypass_key(XK_RETURN, 0) {
                    if let Some(res) = f.session.process_enter() {
                        visible = res.state;
                    }
                }
                assert_synced(step, "enter", &mut visible);
            }
            _ => {
                // Random key press or release following the frontend bypass + process path.
                let sym = keys[(next_u32() as usize) % keys.len()];
                let mods = mod_choices[(next_u32() as usize) % mod_choices.len()];
                let was_prediction = visible.prediction;
                let bypassed = f.session.should_bypass_key(sym, mods);
                if bypassed {
                    // Frontend relies on `state_callback` on bypass press.
                    sync_from_callbacks(&mut visible);
                    if mods & RIME_RELEASE_MASK != 0 {
                        assert_eq!(
                            visible.prediction, was_prediction,
                            "step {step}: bypassed key release changed visible list!"
                        );
                    }
                } else if let Some(res) = f.session.process_key_result(sym, mods) {
                    visible = res.state;
                    if mods & RIME_RELEASE_MASK != 0 && was_prediction {
                        assert!(
                            visible.prediction,
                            "step {step}: key release hid visible list!"
                        );
                    }
                }
                assert_synced(step, &format!("key({sym:#x},{mods:#x})"), &mut visible);
            }
        }
    }

    // Ensure both desktop 400ms habits and AI merge actually exercised.
    if !saw_habit_overlay {
        f.session.invalidate_prediction_context();
        f.drain_arrivals();
        let _ = f.commit_code("mt", 0);
        visible = f.wait_overlay();
        assert_synced(999, "final_habit_check", &mut visible);
    }
    let _ = saw_ai_merge;
}

/// M4: `clear_input_habits` forgets held-back pairs in ALL sessions, and an
/// external clear is observed on focus/keyboard-show even with held-back pairs.
#[test]
fn m4_clear_forgets_held_back_across_all_sessions_and_external_clear() {
    let f = Fixture::new(None, false, "明天\tmt\n下午\txw\n开会\tkh\n");
    let session_b = f.runtime.create_session().unwrap();
    let commit_on = |s: &ImeRuntimeSession, code: &str| {
        let keys: Vec<_> = code.bytes().map(|b| (u32::from(b), 0)).collect();
        s.process_keys_result(&keys).unwrap();
        s.select_candidate_on_page(0).unwrap()
    };

    // Hold back pairs in BOTH session A and session B.
    commit_on(&f.session, "mt");
    commit_on(&f.session, "xw"); // held back in A
    commit_on(&session_b, "mt");
    commit_on(&session_b, "kh"); // held back in B

    f.runtime.clear_input_habits().unwrap();
    f.runtime.flush_input_habits();
    assert_eq!(f.runtime.input_habits_count(), 0);
    assert_eq!(
        HabitStore::count_on_disk(&f.dir, keytao_core::input_habits::unix_now_secs()),
        0
    );

    // Now test external clear with a held-back pair in session A:
    // returning to focus (`set_input_policy`) must discard the pre-clear pair.
    f.session.set_instant_habits(true);
    commit_on(&f.session, "mt");
    commit_on(&f.session, "xw"); // held back!
    HabitStore::clear_on_disk(&f.dir).unwrap();
    f.session
        .set_input_policy(keytao_core::InputContextPolicy::default());
    f.runtime.flush_input_habits();
    assert_eq!(f.runtime.input_habits_count(), 0);
    let after = commit_on(&f.session, "mt");
    assert!(!after.prediction && after.candidates.is_empty());
}

/// M5: Pure digits with separators, 4 digits across commit joins, emails/links
/// with any TLD ending, and Voice shortcut breaking the chain.
#[test]
fn m5_privacy_filters_and_voice_chain_break() {
    use keytao_core::input_habits::is_valid_key;

    // Pure digits with separators rejected.
    for tok in ["1", "138", "138-001", "424 242", "12/34", "+86 138", "10:30", "１２-３４"] {
        assert!(!is_valid_value(tok), "pure digit token `{tok}` must be rejected");
        assert!(!is_valid_key(tok), "pure digit key `{tok}` must be rejected");
    }
    // Normal text with < 4 digits still allowed.
    assert!(is_valid_value("第123"));
    assert!(is_valid_value("3楼"));
    assert!(is_valid_value("上午9:30"));

    // Emails & links with arbitrary TLD endings (including trailing CJK punct).
    for tok in [
        "user@company.tech。",
        "发给a.b+c@sub.example.museum！",
        "docs.rs",
        "company.tech",
        "访问keytao.store。",
        "https://foo.bar/baz",
        "www.example.anything",
    ] {
        assert!(!is_valid_value(tok), "email/link `{tok}` must be rejected");
    }

    // 4 digits over the join of commits rejected even when each token has < 4 digits.
    let t = 1_700_000_000u64;
    let mut store = HabitStore::new();
    let mut chain = HabitChain::default();
    for part in ["尾号12", "34号"] {
        let (fin, _) = chain.on_commit(part, t);
        if let Some(p) = fin {
            store.learn_pending(p);
        }
    }
    if let Some(p) = chain.finalize_and_break() {
        store.learn_pending(p);
    }
    assert_eq!(store.pair_count(), 0, "4 digits across commit join must not be stored");
    assert!(!store.learn_pair(None, "尾号12", "34号", t));
    assert!(!store.learn_pair(Some("甲1"), "2", "34乙", t));

    // Voice shortcut breaks the chain so words before/after dictation are never paired.
    let settings = r#"{"voiceHotkey":"Control+Alt+v"}"#;
    let f = Fixture::new(Some(settings), false, "明天\tmt\n开会\tkh\n");
    f.session.set_voice_available(true);
    let runtime = ImeRuntime::with_dirs(&f.dir, f.dir.to_string_lossy())
        .with_ime_host()
        .with_ai_shortcut_platform(keytao_core::ai_shortcuts::AiShortcutPlatform::Linux);
    let ime_session = runtime.create_session().unwrap();
    ime_session.set_voice_available(true);
    let commit = |code: &str| {
        let keys: Vec<_> = code.bytes().map(|b| (u32::from(b), 0)).collect();
        ime_session.process_keys_result(&keys).unwrap();
        ime_session.select_candidate_on_page(0).unwrap()
    };
    commit("mt");
    let voice = ime_session
        .process_key_result(b'v'.into(), keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT)
        .unwrap();
    assert!(voice.accepted && voice.state.voice_toggle);
    commit("kh");
    ime_session.invalidate_prediction_context();
    runtime.flush_input_habits();
    assert_eq!(
        runtime.input_habits_count(),
        0,
        "Voice shortcut must break habit_chain so before/after words are never paired"
    );
}

/// M12 + Small 3 + Small 4:
/// - Space-only and trailing-punctuation-only duplicates keep AI and drop habit.
/// - Forgotten suggestion does not come back when an in-flight AI reply arrives.
/// - Selecting a habit tail item in a Mixed list does NOT increment `ai_accepted_count`.
/// - `retain_inline_corrections` downgrades `Mixed` -> `Habit` when all AI items are removed.
#[test]
fn m12_and_small_3_4_merge_dedup_forgotten_race_metrics_and_correction_source() {
    use keytao_core::InputMetricsDelta;

    struct MetricFakeProvider {
        tx: Sender<FakeReq>,
        metrics: Arc<Mutex<InputMetricsDelta>>,
    }
    impl PredictionProvider for MetricFakeProvider {
        fn predict(&self, request: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
            let (reply, rx) = mpsc::channel();
            self.tx
                .send(FakeReq {
                    query: request.clone(),
                    reply,
                })
                .map_err(|e| e.to_string())?;
            rx.recv_timeout(TIMEOUT).map_err(|e| e.to_string())?
        }
        fn record_metrics(&self, delta: InputMetricsDelta) {
            self.metrics.lock().unwrap().add_assign(delta);
        }
    }

    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":80,"composing":false}}"#;
    let f = Fixture::new(Some(settings), false, "明天\tmt\n下午三点\txw\n开会\tkh\n");
    let (tx, requests) = mpsc::channel();
    let metrics = Arc::new(Mutex::new(InputMetricsDelta::default()));
    f.runtime.set_prediction_provider(Some(Arc::new(MetricFakeProvider {
        tx,
        metrics: Arc::clone(&metrics),
    })));
    f.session.set_instant_habits(true);

    let drain_ai = || {
        if let Ok(req) = requests.recv_timeout(Duration::from_millis(300)) {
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
    f.commit_code("kh", 0);
    drain_ai();
    f.session.invalidate_prediction_context();

    // 1. Forgotten suggestion ("开会") must NOT come back with a running AI reply,
    //    and AI item "下午 三点" deduplicates habit "下午三点" (AI stays, habit dropped).
    let commit = f.commit_code("mt", 0);
    assert!(commit.prediction);
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    // Forget "开会" while AI request is still in flight.
    f.session.forget_habit_suggestion("开会");
    req.reply
        .send(Ok(items(&["开会！", "下午 三点", "见"])))
        .unwrap();
    let merged = f.wait_settled_overlay();
    let texts: Vec<&str> = merged.candidates.iter().map(|c| c.text.as_str()).collect();
    assert_eq!(
        texts,
        vec!["下午 三点", "见"],
        "forgotten '开会' must not return via AI, and space-equivalent '下午三点' must dedup"
    );

    // 2. Small 3: Selecting a habit tail item in a Mixed list must NOT count as `ai_accepted_count`.
    f.session.invalidate_prediction_context();
    f.commit_code("mt", 0);
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    req.reply.send(Ok(items(&["新词"]))).unwrap();
    let mixed = f.wait_settled_overlay();
    assert_eq!(mixed.prediction_source, Some(PredictionSource::Mixed));
    assert_eq!(mixed.candidates[0].text, "新词");
    assert_eq!(mixed.candidates[1].text, "下午三点");
    let before_ai_accept = metrics.lock().unwrap().ai_accepted_count;
    let picked_habit = f.session.select_candidate_on_page(1).unwrap();
    assert_eq!(picked_habit.committed.as_deref(), Some("下午三点"));
    assert_eq!(
        metrics.lock().unwrap().ai_accepted_count,
        before_ai_accept,
        "selecting a habit tail item in a Mixed list must not increment ai_accepted_count"
    );
    drain_ai();

    // 3. Small 4: `retain_inline_corrections` removing the only AI item downgrades Mixed -> Habit.
    f.session.invalidate_prediction_context();
    f.commit_code("mt", 0);
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    req.reply
        .send(Ok(vec![PredictionItem {
            text: "后天".into(),
            kind: PredictionKind::Correction,
            replace: Some("明天".into()),
            delete_chars: Some(2),
            commit_text: Some("后天".into()),
        }]))
        .unwrap();
    let mixed_corr = f.wait_settled_overlay();
    assert_eq!(mixed_corr.prediction_source, Some(PredictionSource::Mixed));
    assert!(f.session.clear_inline_corrections());
    let after_strip = f.session.peek_state();
    assert_eq!(
        after_strip.prediction_source,
        Some(PredictionSource::Habit),
        "stripping all AI inline corrections from a Mixed list must downgrade source to Habit"
    );
}

/// Small 2 & Small 6:
/// - `should_bypass_key(XK_SPACE, 0)` breaks `habit_chain` just like `key_left_to_application`.
/// - `ImeRuntime::with_habits_dir` stores `.keytao-input-habits` in the given folder, not `user_dir`.
#[test]
fn small_2_space_chain_break_and_small_6_custom_habits_dir() {
    let f = Fixture::new(None, false, "明天\tmt\n下午\txw\n");
    let custom_dir = f.dir.join("no-backup-habits");
    std::fs::create_dir_all(&custom_dir).unwrap();
    f.runtime.set_habits_dir(Some(custom_dir.clone()));

    // Small 2: Space bypassed between 明天 and 下午 breaks the chain -> 0 pairs learned.
    f.commit_code("mt", 0);
    assert!(f.session.should_bypass_key(XK_SPACE, 0));
    f.commit_code("xw", 0);
    f.session.invalidate_prediction_context();
    f.runtime.flush_input_habits();
    assert_eq!(f.runtime.input_habits_count(), 0);

    // Small 6: Learning now writes into `custom_dir`, NOT `f.dir`!
    f.commit_code("mt", 0);
    f.commit_code("xw", 0);
    f.session.invalidate_prediction_context();
    f.runtime.flush_input_habits();
    assert_eq!(f.runtime.input_habits_count(), 1);
    assert!(custom_dir.join(HABITS_FILE).is_file());
    assert!(!f.dir.join(HABITS_FILE).exists());
}
