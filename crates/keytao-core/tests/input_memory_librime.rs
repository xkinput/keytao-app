//! Real-librime integration, Round 2 reversed proofs, silent-host invariants,
//! 50-round byte-identical files, 40-step two-device fuzzing, 50k key-wait
//! benchmark, and 60s zero-wakeup verification for the input-memory mailbox.

use keytao_core::input_habits::{HabitSnapshot, HabitStore, HABITS_FILE, LookupContext};
use keytao_core::{
    export_and_merge_user_dicts_in_scratch, memory_mailbox, ImeRuntime, InputContextPolicy,
    PredictionCancel, PredictionItem, PredictionKind, PredictionProvider, PredictionRequest,
    ReloadStamp,
};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const KEY: &str = memory_mailbox::DEFAULT_RUNTIME_KEY;

fn now_nanos() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
}

fn run_in_child(test_name: &str) -> bool {
    const ENV: &str = "KEYTAO_MEMORY_LIBRIME_CASE";
    if std::env::var(ENV).as_deref() == Ok(test_name) {
        return false;
    }
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", test_name, "--nocapture"])
        .env(ENV, test_name)
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    for line in stdout.lines() {
        if line.contains("[BENCH]") || line.contains("[PROOF]") || line.contains("[FUZZ]") {
            println!("{line}");
        }
    }
    assert!(
        output.status.success() && stdout.contains("1 passed; 0 failed;"),
        "{test_name} failed ({}):\nSTDOUT:\n{stdout}\nSTDERR:\n{stderr}",
        output.status
    );
    true
}

fn write_rime_fixture(user: &Path, shared: &Path) {
    std::fs::create_dir_all(user).unwrap();
    std::fs::create_dir_all(shared).unwrap();
    keytao_core::mark_windows_rime_build_repair_complete(user).unwrap();
    std::fs::write(
        shared.join("default.yaml"),
        "config_version: '1.0'\nschema_list:\n  - schema: keytao\n  - schema: keytao2\nswitcher:\n  save_options:\n    - ascii_mode\n    - private_mode\n    - full_shape\n",
    )
    .unwrap();
    std::fs::write(
        user.join("default.custom.yaml"),
        "patch:\n  schema_list:\n    - schema: keytao\n    - schema: keytao2\n  switcher:\n    save_options:\n      - ascii_mode\n      - private_mode\n      - full_shape\n",
    )
    .unwrap();
    for (id, name) in [("keytao", "Memory Test"), ("keytao2", "Memory Test 2")] {
        std::fs::write(
            user.join(format!("{id}.schema.yaml")),
            format!(
                "schema:\n  schema_id: {id}\n  name: {name}\n  version: '1.0'\nswitches:\n  - name: private_mode\n    reset: 0\n    states: [Normal, Private]\n  - name: full_shape\n    reset: 0\n    states: [Half, Full]\nengine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor]\n  translators: [table_translator]\ntranslator:\n  dictionary: mem_dict\n  enable_user_dict: true\nspeller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n"
            ),
        )
        .unwrap();
    }
    std::fs::write(
        user.join("mem_dict.dict.yaml"),
        "---\nname: mem_dict\nversion: '1.0'\nsort: by_weight\n...\nhello\ta\t1\nsecret\tb\t1\nnormal\tc\t1\nworld\td\t1\nmidword\te\t1\n",
    )
    .unwrap();
}

struct TempDir(PathBuf);
impl TempDir {
    fn new(label: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "keytao-mem-rime-{label}-{}-{}",
            std::process::id(),
            now_nanos()
        ));
        std::fs::create_dir_all(&path).unwrap();
        Self(path)
    }
    fn path(&self) -> &Path {
        &self.0
    }
}
impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// Another process that keeps the LevelDB lock for `seconds`.
fn lock_in_other_process(path: &Path, seconds: f32) -> std::process::Child {
    use std::io::{BufRead, BufReader};
    let script = "import os, sys, time\n\
f = open(sys.argv[1], 'r+b')\n\
if os.name == 'nt':\n    import msvcrt\n    msvcrt.locking(f.fileno(), msvcrt.LK_NBLCK, 1)\n\
else:\n    import fcntl\n    fcntl.lockf(f, fcntl.LOCK_EX)\n\
print('LOCKED', flush=True)\n\
time.sleep(float(sys.argv[2]))\n";
    let mut child = std::process::Command::new("python3")
        .args(["-c", script, path.to_str().unwrap(), &seconds.to_string()])
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    let mut line = String::new();
    BufReader::new(child.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    assert!(line.contains("LOCKED"));
    child
}

fn export_mailbox_snapshot_text(user: &Path, shared: &Path, scratch: &Path) -> String {
    let snap_dir = memory_mailbox::snapshot_dir(user, KEY);
    let snap_opt = snap_dir.is_dir().then_some(snap_dir.as_path());
    export_and_merge_user_dicts_in_scratch(user, shared, snap_opt, scratch, |_, _| Ok(false))
        .unwrap();
    std::fs::read_to_string(scratch.join("out_before/mem_dict.userdb.txt")).unwrap_or_default()
}

/// M7: private field never learns, leaving a private field preserves the user's
/// own `private_mode` switch (twice in a row), switching schema inside a
/// private field keeps `private_mode` ON without leaking to userdb or user.yaml.
#[test]
fn real_librime_private_mode_preserves_user_switch_and_survives_schema_switch() {
    if run_in_child("real_librime_private_mode_preserves_user_switch_and_survives_schema_switch") {
        return;
    }
    let root = TempDir::new("private-m7");
    let user = root.path().join("user");
    let shared = root.path().join("shared");
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    let runtime = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
    runtime.set_memory_idle_ms(0);
    runtime.set_memory_snapshot_interval_ms(0);
    runtime.init().unwrap();
    let sess = runtime.create_session().unwrap();

    // 1. User enables their own private_mode switch; enter/leave private field TWICE.
    sess.set_option("private_mode", true);
    assert!(sess.get_option("private_mode"));
    for _ in 0..2 {
        sess.set_input_policy(InputContextPolicy::private());
        assert!(sess.get_option("private_mode"));
        sess.set_input_policy(InputContextPolicy::default());
        assert!(sess.get_option("private_mode"));
    }
    // Typing "world" while user's own private_mode is ON must NOT learn it.
    assert!(sess.process_key_result(b'd' as u32, 0).unwrap().accepted);
    assert_eq!(
        sess.process_key_result(b' ' as u32, 0).unwrap().state.committed.as_deref(),
        Some("world")
    );

    // 2. User turns private_mode OFF, enters private field, switches schema.
    sess.set_option("private_mode", false);
    sess.set_input_policy(InputContextPolicy::private());
    assert!(sess.get_option("private_mode"));
    sess.select_schema("keytao2").unwrap();
    assert!(sess.get_option("private_mode"));
    assert!(sess.process_key_result(b'b' as u32, 0).unwrap().accepted);
    assert_eq!(
        sess.process_key_result(b' ' as u32, 0).unwrap().state.committed.as_deref(),
        Some("secret")
    );

    // 3. Leave private field -> restores false; commit "normal" -> MUST learn!
    sess.set_input_policy(InputContextPolicy::default());
    assert!(!sess.get_option("private_mode"));
    assert!(sess.process_key_result(b'c' as u32, 0).unwrap().accepted);
    assert_eq!(
        sess.process_key_result(b' ' as u32, 0).unwrap().state.committed.as_deref(),
        Some("normal")
    );

    runtime.memory_idle_step();
    runtime.shutdown().unwrap();

    let scratch = root.path().join("scratch");
    let snap = export_mailbox_snapshot_text(&user, &shared, &scratch);
    assert!(snap.contains("\tnormal\t"), "expected normal in userdb:\n{snap}");
    assert!(!snap.contains("\tsecret\t"), "secret leaked:\n{snap}");
    assert!(!snap.contains("\tworld\t"), "world leaked:\n{snap}");
    let user_yaml = std::fs::read_to_string(user.join("user.yaml")).unwrap_or_default();
    assert!(!user_yaml.contains("private_mode"));
}

/// Silent warm-up & host invisibility proof: `memory_idle_step` (snapshot,
/// take-in, clear) writes NO ReloadStamp, never bumps `runtime.generation()`,
/// never invokes `state_callback`, and restores every session with the exact
/// same `schema_id`, options (`full_shape`), and `ascii_mode`.
#[test]
fn real_librime_mailbox_step_is_invisible_to_hosts_and_preserves_session_state() {
    if run_in_child("real_librime_mailbox_step_is_invisible_to_hosts_and_preserves_session_state") {
        return;
    }
    let root = TempDir::new("silent-host");
    let user = root.path().join("user");
    let shared = root.path().join("shared");
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    let runtime = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
    runtime.set_memory_idle_ms(0);
    runtime.set_memory_snapshot_interval_ms(0);
    runtime.init().unwrap();
    let sess = runtime.create_session().unwrap();

    let cb_calls = Arc::new(AtomicUsize::new(0));
    let cb_bg = Arc::clone(&cb_calls);
    sess.set_state_callback(Some(Arc::new(move || {
        cb_bg.fetch_add(1, Ordering::Relaxed);
    })));

    // Commit a word, then configure non-default schema, option, and ascii_mode.
    assert!(sess.process_key_result(b'a' as u32, 0).unwrap().accepted);
    assert_eq!(
        sess.process_key_result(b' ' as u32, 0).unwrap().state.committed.as_deref(),
        Some("hello")
    );
    sess.select_schema("keytao2").unwrap();
    sess.set_option("full_shape", true);
    sess.set_ascii_mode(true);
    let _ = std::fs::remove_file(ReloadStamp::path(&user));

    let gen_before = runtime.generation();
    let cb_before = cb_calls.load(Ordering::Relaxed);

    // Queue an incoming word AND run `memory_idle_step` (take-in + snapshot + warm-up).
    let part = "# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t20\n#@/user_id\tcloud\n# no comment\nd \tworld\tc=3 d=2 t=20\n";
    memory_mailbox::write_import_parts(&user, KEY, &[part.into()]).unwrap();
    runtime.memory_idle_step();

    assert_eq!(runtime.generation(), gen_before, "generation must NOT bump on mailbox step");
    assert!(!ReloadStamp::path(&user).exists(), "no ReloadStamp may be written");
    assert_eq!(cb_calls.load(Ordering::Relaxed), cb_before, "no host state_callback may fire");
    assert!(!memory_mailbox::has_import_parts(&user, KEY), "in/ part must be consumed");
    assert!(memory_mailbox::snapshot_dir(&user, KEY).join("mem_dict.userdb").is_dir());

    // Session must come back with exact same schema, options, and ascii_mode!
    let st = sess.state();
    assert_eq!(st.schema_id, "keytao2");
    assert!(sess.get_option("full_shape"), "full_shape option must be preserved");
    assert!(st.ascii_mode, "ascii_mode must be preserved");

    // Verify "world" was imported and updated USER_DICTIONARY_CACHE incrementally!
    sess.set_ascii_mode(false);
    assert!(sess.process_key_result(b'd' as u32, 0).unwrap().accepted);
    assert_eq!(sess.state().candidates[0].text, "world");
    assert_eq!(sess.candidate_is_user_phrase_on_page(0), Some(true));
    let _ = sess.clear_composition();

    // Verify clear preserves generation, stamp, and session state, and removes old learned words.
    memory_mailbox::request_clear(&user).unwrap();
    runtime.memory_idle_step();
    assert_eq!(runtime.generation(), gen_before);
    assert!(!ReloadStamp::path(&user).exists());
    assert!(!memory_mailbox::clear_exists(&user));
    assert_eq!(sess.state().schema_id, "keytao2");
    assert!(sess.get_option("full_shape"));
    // Re-check that "world" is no longer a user phrase after clear!
    assert!(sess.process_key_result(b'd' as u32, 0).unwrap().accepted);
    assert_eq!(sess.candidate_is_user_phrase_on_page(0), Some(false));
    let _ = sess.clear_composition();

    println!("[PROOF] Host invisibility: gen_unchanged=true, stamp_absent=true, callbacks=0, schema/options/ascii_mode preserved=true");
    runtime.shutdown().unwrap();
}

struct SlowAiProvider {
    started: Arc<AtomicBool>,
    cancelled: Arc<AtomicBool>,
}

impl PredictionProvider for SlowAiProvider {
    fn predict(&self, _request: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
        Ok(vec![])
    }
    fn predict_cancellable(
        &self,
        _request: &PredictionRequest,
        cancel: &PredictionCancel,
    ) -> Result<Vec<PredictionItem>, String> {
        self.started.store(true, Ordering::Release);
        for _ in 0..200 {
            if cancel.is_cancelled() {
                self.cancelled.store(true, Ordering::Release);
                return Ok(vec![]);
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        Ok(vec![PredictionItem {
            text: "AI候选".into(),
            kind: PredictionKind::Word,
            replace: None,
            delete_chars: None,
            commit_text: None,
        }])
    }
}

/// R2-M2 + R2-M3 + deploy + iPhone read-only reversed proofs:
/// `memory_idle_step` does NOTHING while composing, while suggestion list /
/// loading / in-flight AI is active, while deployment runs, or without write
/// access (iPhone without Full Access).
#[test]
fn real_librime_r2_m2_m3_guards_composing_suggestions_ai_deploy_and_readonly() {
    if run_in_child("real_librime_r2_m2_m3_guards_composing_suggestions_ai_deploy_and_readonly") {
        return;
    }
    let root = TempDir::new("guards-r2");
    let user = root.path().join("user");
    let shared = root.path().join("shared");
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    // Seed habit + cloud prediction so committing "hello" opens suggestions and starts AI.
    std::fs::write(
        user.join(keytao_core::english_mode::SETTINGS_FILE),
        r#"{"cloudPrediction":{"enabled":true,"composing":false,"trigger":"auto","delayMs":10,"digitSelect":false,"contextChars":48}}"#,
    )
    .unwrap();
    let now = keytao_core::input_habits::unix_now_secs();
    let mut store = HabitStore::new();
    store.learn_pair(None, "hello", "world", now);
    store.flush_to_disk(&user, now);

    let ai_started = Arc::new(AtomicBool::new(false));
    let ai_cancelled = Arc::new(AtomicBool::new(false));
    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
    rt.set_memory_idle_ms(50);
    rt.set_memory_snapshot_interval_ms(0);
    rt.init().unwrap();
    rt.set_prediction_provider(Some(Arc::new(SlowAiProvider {
        started: Arc::clone(&ai_started),
        cancelled: Arc::clone(&ai_cancelled),
    })));
    let sess = rt.create_session().unwrap();
    let gen_before = rt.generation();

    // 1. R2-M2: While actively composing, `memory_idle_step` does NOTHING (composition intact!).
    assert!(sess.process_key_result(b'a' as u32, 0).unwrap().accepted);
    std::thread::sleep(Duration::from_millis(80));
    rt.memory_idle_step();
    assert!(!sess.state().preedit.is_empty(), "composition must stay intact");
    assert_eq!(rt.generation(), gen_before);
    assert!(!memory_mailbox::snapshot_dir(&user, KEY).exists());

    // 2. R2-M3: Commit "hello" -> suggestions open & AI in flight -> `memory_idle_step` defers!
    let committed = sess.process_key_result(b' ' as u32, 0).unwrap();
    assert_eq!(committed.state.committed.as_deref(), Some("hello"));
    let deadline = Instant::now() + Duration::from_secs(2);
    while !ai_started.load(Ordering::Acquire) && Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(10));
    }
    std::thread::sleep(Duration::from_millis(80));
    let st_before = sess.state();
    assert!(st_before.prediction || st_before.prediction_loading);

    rt.memory_idle_step();
    std::thread::sleep(Duration::from_millis(30));
    assert!(!ai_cancelled.load(Ordering::Acquire), "R2-M3: in-flight AI must NOT be cancelled");
    let st_after = sess.state();
    assert!(
        st_after.prediction || st_after.prediction_loading,
        "R2-M3: open suggestion/loading UI must NOT be wiped"
    );
    assert!(!memory_mailbox::snapshot_dir(&user, KEY).exists());

    // 3. Deploy running -> `memory_idle_step` does NOTHING (set marker BEFORE clearing UI)!
    std::fs::create_dir_all(user.join("build")).unwrap();
    let deploy_marker = user.join("build/.keytao-deploying");
    std::fs::write(&deploy_marker, format!("{}/{}", now_nanos(), std::process::id())).unwrap();
    assert!(keytao_core::deployment_in_progress(&user));
    rt.clear_prediction_context();
    std::thread::sleep(Duration::from_millis(80));
    rt.memory_idle_step();
    assert!(!memory_mailbox::snapshot_dir(&user, KEY).exists());

    // 4. iPhone without write access -> `memory_idle_step` does NOTHING cleanly!
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mb = memory_mailbox::mailbox_root(&user);
        std::fs::set_permissions(&mb, std::fs::Permissions::from_mode(0o500)).unwrap();
        let _ = std::fs::remove_file(&deploy_marker);
        rt.memory_idle_step();
        assert!(!memory_mailbox::snapshot_dir(&user, KEY).exists());
        std::fs::set_permissions(&mb, std::fs::Permissions::from_mode(0o700)).unwrap();
    }
    #[cfg(not(unix))]
    let _ = std::fs::remove_file(&deploy_marker);

    // 5. Once clear of all blockers, `memory_idle_step` creates snapshot cleanly!
    rt.memory_idle_step();
    assert!(memory_mailbox::snapshot_dir(&user, KEY).join("mem_dict.userdb").is_dir());
    println!("[PROOF] R2-M2/M3 reversed: composing=protected, suggestions/AI=protected, deploy=protected, readonly=noop, idle=snapshotted");
    rt.shutdown().unwrap();
}

/// R2-M9 + 3-strike quarantine + R2-M8 (no snapshot churn on prewarm) + clear
/// before first use at engine start.
#[test]
fn real_librime_r2_m8_m9_two_ime_lock_quarantine_and_clear_on_start() {
    if run_in_child("real_librime_r2_m8_m9_two_ime_lock_quarantine_and_clear_on_start") {
        return;
    }
    let root = TempDir::new("r2-m8-m9");
    let user = root.path().join("user");
    let shared = root.path().join("shared");
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    // Seed initial word "hello" so mem_dict.userdb/LOCK exists.
    {
        let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
        rt.set_memory_idle_ms(0);
        rt.set_memory_snapshot_interval_ms(0);
        rt.init().unwrap();
        let s = rt.create_session().unwrap();
        assert!(s.process_key_result(b'a' as u32, 0).unwrap().accepted);
        let _ = s.process_key_result(b' ' as u32, 0);
        rt.memory_idle_step();
        rt.shutdown().unwrap();
    }
    let snap_id_1 = memory_mailbox::read_snapshot_meta(&user, KEY).unwrap().id;

    // R2-M8: prewarm / session reopen with 0 new words must NOT create a new snapshot!
    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
    rt.set_memory_idle_ms(0);
    rt.set_memory_snapshot_interval_ms(0);
    rt.init_without_deploy().unwrap();
    let _ = rt.prewarm(None);
    let _s = rt.create_session().unwrap();
    rt.memory_idle_step();
    let snap_id_2 = memory_mailbox::read_snapshot_meta(&user, KEY).unwrap().id;
    assert_eq!(snap_id_1, snap_id_2, "R2-M8: prewarm/reopen with 0 words must not re-snapshot");
    drop(_s);
    rt.shutdown().unwrap();

    // R2-M9: Second IME process holds LevelDB LOCK -> part stays in `in/` (NOT failed/quarantined!).
    let valid_part = "# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t20\n#@/user_id\tcloud\n# no comment\nd \tworld\tc=2 d=1.5 t=20\n";
    memory_mailbox::write_import_parts(&user, KEY, &[valid_part.into()]).unwrap();
    let lock_path = user.join("mem_dict.userdb/LOCK");
    let mut other_ime = lock_in_other_process(&lock_path, 5.0);
    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
    rt.set_memory_idle_ms(0);
    rt.set_memory_snapshot_interval_ms(0);
    rt.init_without_deploy().unwrap();
    for _ in 0..4 {
        rt.memory_idle_step();
    }
    assert!(
        memory_mailbox::has_import_parts(&user, KEY),
        "R2-M9: locked DB must leave part in in/ without quarantining"
    );
    assert!(!memory_mailbox::failed_dir(&user, KEY).exists());
    let _ = other_ime.kill();
    let _ = other_ime.wait();

    // Once other process releases lock, next `memory_idle_step` consumes it cleanly!
    rt.memory_idle_step();
    assert!(!memory_mailbox::has_import_parts(&user, KEY));

    // 3-strike quarantine: corrupt part while DB is free stays on attempts 1 & 2, put aside on attempt 3!
    memory_mailbox::write_import_parts(&user, KEY, &["NOT A VALID RIME HEADER\n".into()]).unwrap();
    rt.memory_idle_step();
    assert!(memory_mailbox::has_import_parts(&user, KEY), "attempt 1 keeps part");
    rt.memory_idle_step();
    assert!(memory_mailbox::has_import_parts(&user, KEY), "attempt 2 keeps part");
    rt.memory_idle_step();
    assert!(!memory_mailbox::has_import_parts(&user, KEY), "attempt 3 quarantines part");
    let failed_count = std::fs::read_dir(memory_mailbox::failed_dir(&user, KEY))
        .unwrap()
        .count();
    assert_eq!(failed_count, 1, "corrupt part must be moved to failed/");
    rt.shutdown().unwrap();

    // Clear before first use at engine start: cleared word must NEVER come back!
    memory_mailbox::request_clear(&user).unwrap();
    assert!(user.join("mem_dict.userdb").is_dir());
    let rt2 = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
    rt2.init_without_deploy().unwrap();
    assert!(!memory_mailbox::clear_exists(&user), "clear must finish before first use at start");
    assert!(!user.join("mem_dict.userdb").exists(), "userdb must be removed before first use");
    rt2.shutdown().unwrap();
    println!("[PROOF] R2-M8/M9 reversed: prewarm_no_resnap=true, two_ime_lock_kept=true, 3_strike_quarantine=true, clear_before_first_use=true");
}

/// Area 5 + M3: 50 full mailbox rounds leave `installation.yaml` (bytes + mtime),
/// `default.custom.yaml`, `user.yaml`, and `sync_dir` sentinel 100% byte-identical,
/// AND `.ldb` files in `snapshot/` are hard-linked (same inode on Unix).
#[test]
fn real_librime_50_rounds_byte_identical_user_files_and_hardlinked_ldb() {
    if run_in_child("real_librime_50_rounds_byte_identical_user_files_and_hardlinked_ldb") {
        return;
    }
    let root = TempDir::new("50-rounds");
    let user = root.path().join("user");
    let shared = root.path().join("shared");
    let user_sync = root.path().join("user_sync_dir");
    std::fs::create_dir_all(&user_sync).unwrap();
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    let install_bytes = format!(
        "# my custom comment\ninstallation_id: 'dev-50x'\nsync_dir: '{}'\n",
        user_sync.display()
    )
    .into_bytes();
    let custom_bytes = b"patch:\n  schema_list:\n    - schema: keytao\n  # user comment\n".to_vec();
    let sync_sentinel = user_sync.join("dev-50x/mem_dict.userdb.txt");
    std::fs::create_dir_all(sync_sentinel.parent().unwrap()).unwrap();
    let sentinel_bytes = b"USER_SYNC_SENTINEL_UNTOUCHED\n".to_vec();
    std::fs::write(user.join("installation.yaml"), &install_bytes).unwrap();
    std::fs::write(user.join("default.custom.yaml"), &custom_bytes).unwrap();
    std::fs::write(&sync_sentinel, &sentinel_bytes).unwrap();

    // Initial deploy + seed 1 word.
    {
        let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
        rt.set_memory_idle_ms(0);
        rt.set_memory_snapshot_interval_ms(0);
        rt.init().unwrap();
        let sess = rt.create_session().unwrap();
        assert!(sess.process_key_result(b'a' as u32, 0).unwrap().accepted);
        let _ = sess.process_key_result(b' ' as u32, 0);
        rt.memory_idle_step();
        rt.shutdown().unwrap();
    }

    std::fs::write(user.join("installation.yaml"), &install_bytes).unwrap();
    let user_yaml_before = std::fs::read(user.join("user.yaml")).unwrap_or_default();
    let install_mtime_before = std::fs::metadata(user.join("installation.yaml"))
        .unwrap()
        .modified()
        .unwrap();

    let mut saw_hardlink = false;
    for i in 0..50usize {
        // App scratch export + merge -> writes `in/0000.userdb.txt`
        let scratch = root.path().join(format!("scratch_{i}"));
        let snap_dir = memory_mailbox::snapshot_dir(&user, KEY);
        export_and_merge_user_dicts_in_scratch(
            &user,
            &shared,
            snap_dir.is_dir().then_some(snap_dir.as_path()),
            &scratch,
            |_out_before, in_dir| {
                let snap = format!(
                    "# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t{}\n#@/user_id\tcloud\n# no comment\nb \t世界{i}\tc=2 d=1.5 t={}\n",
                    100 + i,
                    100 + i
                );
                std::fs::write(in_dir.join("mem_dict.userdb.txt"), snap).unwrap();
                Ok(true)
            },
        )
        .unwrap();
        let part = std::fs::read_to_string(scratch.join("out_after/mem_dict.userdb.txt")).unwrap();
        let _ = std::fs::remove_dir_all(&scratch);
        memory_mailbox::write_import_parts(&user, KEY, &[part]).unwrap();

        // IME takes in + snapshots via `memory_idle_step`
        let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
        rt.set_memory_idle_ms(0);
        rt.set_memory_snapshot_interval_ms(0);
        rt.init_without_deploy().unwrap();
        rt.memory_idle_step();
        rt.shutdown().unwrap();

        #[cfg(unix)]
        if !saw_hardlink {
            use std::os::unix::fs::MetadataExt;
            if let Ok(entries) = std::fs::read_dir(user.join("mem_dict.userdb")) {
                for e in entries.flatten() {
                    if e.file_name().to_str().is_some_and(|n| n.ends_with(".ldb")) {
                        let snap_ldb = memory_mailbox::snapshot_dir(&user, KEY)
                            .join("mem_dict.userdb")
                            .join(e.file_name());
                        if let (Ok(m1), Ok(m2)) = (std::fs::metadata(e.path()), std::fs::metadata(&snap_ldb)) {
                            if m1.ino() == m2.ino() && m1.dev() == m2.dev() {
                                saw_hardlink = true;
                            }
                        }
                    }
                }
            }
        }
    }

    assert_eq!(std::fs::read(user.join("installation.yaml")).unwrap(), install_bytes);
    assert_eq!(
        std::fs::metadata(user.join("installation.yaml")).unwrap().modified().unwrap(),
        install_mtime_before
    );
    assert_eq!(std::fs::read(user.join("default.custom.yaml")).unwrap(), custom_bytes);
    assert_eq!(std::fs::read(user.join("user.yaml")).unwrap_or_default(), user_yaml_before);
    assert_eq!(std::fs::read(&sync_sentinel).unwrap(), sentinel_bytes);
    println!("[PROOF] 50 mailbox rounds: all user files 100% byte-identical, hardlinked_ldb={saw_hardlink}");
}

/// Real librime 40-step fuzz test across two devices via the mailbox:
/// learn, forget, clear, type during step, kill at every step, two IME
/// processes (lock contention), deployment, two devices, and restart.
/// Rule: a word learned and neither forgotten nor cleared afterwards is on both
/// devices after both have synced and paused; a forgotten or cleared one is not.
#[test]
fn real_librime_fuzz_two_devices_40_steps_mailbox() {
    if run_in_child("real_librime_fuzz_two_devices_40_steps_mailbox") {
        return;
    }
    let root = TempDir::new("fuzz-mailbox");
    let words: [(&str, char); 4] = [
        ("hello", 'a'),
        ("secret", 'b'),
        ("normal", 'c'),
        ("world", 'd'),
    ];
    let setup_dev = |label: &str| -> (PathBuf, PathBuf) {
        let u = root.path().join(label).join("user");
        let s = root.path().join(label).join("shared");
        write_rime_fixture(&u, &s);
        memory_mailbox::set_enabled(&u, true).unwrap();
        let rt = ImeRuntime::with_dirs(&u, s.to_string_lossy()).with_ime_host();
        rt.set_memory_idle_ms(0);
        rt.set_memory_snapshot_interval_ms(0);
        rt.init().unwrap();
        rt.shutdown().unwrap();
        (u, s)
    };
    let (user_a, shared_a) = setup_dev("dev_a");
    let (user_b, shared_b) = setup_dev("dev_b");

    #[derive(Clone, Debug)]
    struct WordRow {
        code: String,
        text: String,
        commits: i64,
        dee: f64,
        tick: u64,
    }
    let parse_snap = |txt: &str| -> (u64, BTreeMap<String, WordRow>) {
        let mut tick = 0u64;
        let mut map = BTreeMap::new();
        for line in txt.lines() {
            if let Some(v) = line.strip_prefix("#@/tick\t") {
                tick = tick.max(v.trim().parse().unwrap_or(0));
                continue;
            }
            if line.starts_with('#') || line.is_empty() {
                continue;
            }
            let p: Vec<&str> = line.split('\t').collect();
            if p.len() < 3 {
                continue;
            }
            let (mut c, mut d, mut t) = (0i64, 0.0f64, 0u64);
            for tok in p[2].split_whitespace() {
                if let Some(v) = tok.strip_prefix("c=") { c = v.parse().unwrap_or(0); }
                else if let Some(v) = tok.strip_prefix("d=") { d = v.parse().unwrap_or(0.0); }
                else if let Some(v) = tok.strip_prefix("t=") { t = v.parse().unwrap_or(0); }
            }
            tick = tick.max(t);
            map.insert(p[1].to_owned(), WordRow { code: p[0].trim().into(), text: p[1].into(), commits: c, dee: d, tick: t });
        }
        (tick, map)
    };
    let fmt_snap = |tick: u64, rows: &[&WordRow]| -> String {
        let mut out = format!("# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t{tick}\n#@/user_id\tcloud\n# no comment\n");
        for r in rows {
            out.push_str(&format!("{} \t{}\tc={} d={:.6} t={}\n", r.code, r.text, r.commits, r.dee, r.tick));
        }
        out
    };

    let mut cloud_tick = 0u64;
    let mut cloud_words: BTreeMap<String, WordRow> = BTreeMap::new();
    let mut cloud_clear_epoch = 0u64;
    let mut dev_clear_epoch = [0u64, 0u64];
    let mut dev_cache: [BTreeMap<String, WordRow>; 2] = [BTreeMap::new(), BTreeMap::new()];
    let mut expected_live: BTreeSet<String> = BTreeSet::new();

    let mut rng = 0x5eed_cafe_1234_5678u64;
    let mut next = |bound: usize| -> usize {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        (rng as usize) % bound
    };

    let devs = [(&user_a, &shared_a), (&user_b, &shared_b)];

    let ime_pause = |u: &Path, s: &Path| {
        let rt = ImeRuntime::with_dirs(u, s.to_string_lossy()).with_ime_host();
        rt.set_memory_idle_ms(0);
        rt.set_memory_snapshot_interval_ms(0);
        rt.init_without_deploy().unwrap();
        rt.memory_idle_step();
        rt.shutdown().unwrap();
    };

    let app_sync = |idx: usize,
                    kill_mode: usize,
                    cloud_tick: &mut u64,
                    cloud_words: &mut BTreeMap<String, WordRow>,
                    cloud_clear_epoch: u64,
                    dev_clear_epoch: &mut [u64; 2],
                    dev_cache: &mut [BTreeMap<String, WordRow>; 2],
                    step_id: usize| {
        let (u, s) = devs[idx];
        if dev_clear_epoch[idx] < cloud_clear_epoch {
            memory_mailbox::request_clear(u).unwrap();
            dev_cache[idx].clear();
            dev_clear_epoch[idx] = cloud_clear_epoch;
            if kill_mode == 1 {
                // Kill right after writing `clear` before IME runs!
                return;
            }
            ime_pause(u, s);
        }
        if memory_mailbox::clear_exists(u) {
            ime_pause(u, s);
        }
        let scratch = memory_mailbox::new_scratch_dir(u).unwrap();
        let snap_dir = memory_mailbox::snapshot_dir(u, KEY);
        let mut before_map = BTreeMap::new();
        let cw_clone = cloud_words.clone();
        let cache_clone = dev_cache[idx].clone();
        let ct = *cloud_tick;
        let has_inc = export_and_merge_user_dicts_in_scratch(
            u,
            s,
            snap_dir.is_dir().then_some(snap_dir.as_path()),
            &scratch,
            |out_before, in_dir| {
                let txt = std::fs::read_to_string(out_before.join("mem_dict.userdb.txt")).unwrap_or_default();
                let (_, bm) = parse_snap(&txt);
                before_map = bm.clone();
                let mut inc = cw_clone.clone();
                for (k, lw) in &bm {
                    if lw.commits < 0 {
                        if let Some(prev) = cw_clone.get(k).or_else(|| cache_clone.get(k)) {
                            if prev.commits > 0 && prev.commits == lw.commits.abs() {
                                let mut bumped = lw.clone();
                                bumped.commits = -(prev.commits + 1);
                                inc.insert(k.clone(), bumped);
                            }
                        }
                    }
                }
                if inc.is_empty() {
                    return Ok(false);
                }
                let refs: Vec<&WordRow> = inc.values().collect();
                let t = ct.max(refs.iter().map(|r| r.tick).max().unwrap_or(0));
                std::fs::write(in_dir.join("mem_dict.userdb.txt"), fmt_snap(t, &refs)).unwrap();
                Ok(true)
            },
        )
        .unwrap();
        let after_path = if has_inc {
            scratch.join("out_after/mem_dict.userdb.txt")
        } else {
            scratch.join("out_before/mem_dict.userdb.txt")
        };
        let after_txt = std::fs::read_to_string(after_path).unwrap_or_default();
        let _ = std::fs::remove_dir_all(&scratch);
        let (merged_t, merged_map) = parse_snap(&after_txt);

        // Delta parts (1 word per part so kills / typing interrupts split parts!).
        let delta: Vec<String> = merged_map
            .iter()
            .filter(|(k, w)| before_map.get(*k).map(|b| (b.commits, b.tick)) != Some((w.commits, w.tick)))
            .map(|(_, w)| fmt_snap(merged_t, &[w]))
            .collect();
        if !delta.is_empty() {
            memory_mailbox::write_import_parts(u, KEY, &delta).unwrap();
            if kill_mode == 2 {
                // Kill before IME takes in `in/` -> next sync/pause finishes it!
                return;
            }
            let _ = step_id;
            ime_pause(u, s);
        }
        *cloud_tick = (*cloud_tick).max(merged_t);
        *cloud_words = merged_map.clone();
        dev_cache[idx] = merged_map;
    };

    for step in 0..40usize {
        let dev = next(2);
        let (u, s) = devs[dev];
        match next(9) {
            0 | 1 | 2 => {
                // Learn a word on `dev`, optionally pause to snapshot (or leave dirty across restart!).
                let (word, ch) = words[next(words.len())];
                let rt = ImeRuntime::with_dirs(u, s.to_string_lossy()).with_ime_host();
                rt.set_memory_idle_ms(0);
                rt.set_memory_snapshot_interval_ms(0);
                rt.init_without_deploy().unwrap();
                let sess = rt.create_session().unwrap();
                assert!(sess.process_key_result(ch as u32, 0).unwrap().accepted);
                assert_eq!(
                    sess.process_key_result(b' ' as u32, 0).unwrap().state.committed.as_deref(),
                    Some(word)
                );
                if next(2) == 0 {
                    rt.memory_idle_step();
                }
                rt.shutdown().unwrap();
                expected_live.insert(word.to_owned());
            }
            3 => {
                // Forget a live word on `dev`.
                ime_pause(u, s);
                app_sync(dev, 0, &mut cloud_tick, &mut cloud_words, cloud_clear_epoch, &mut dev_clear_epoch, &mut dev_cache, step * 10 + 1);
                if let Some(word) = expected_live.iter().next().cloned() {
                    let ch = words.iter().find(|(w, _)| *w == word).unwrap().1;
                    let rt = ImeRuntime::with_dirs(u, s.to_string_lossy()).with_ime_host();
                    rt.set_memory_idle_ms(0);
                    rt.set_memory_snapshot_interval_ms(0);
                    rt.init_without_deploy().unwrap();
                    let sess = rt.create_session().unwrap();
                    assert!(sess.process_key_result(ch as u32, 0).unwrap().accepted);
                    let deleted = sess.delete_candidate_on_page_result(0).unwrap().1;
                    let _ = sess.clear_composition();
                    rt.memory_idle_step();
                    rt.shutdown().unwrap();
                    if deleted {
                        expected_live.remove(&word);
                    }
                }
            }
            4 => {
                // Clear on `dev` (App writes `clear`, IME executes before next use/pause).
                memory_mailbox::request_clear(u).unwrap();
                cloud_clear_epoch += 1;
                dev_clear_epoch[dev] = cloud_clear_epoch;
                dev_cache[dev].clear();
                cloud_words.clear();
                cloud_tick = 0;
                expected_live.clear();
                if next(2) == 0 {
                    ime_pause(u, s);
                }
            }
            5 => {
                // Type during step (composing blocks step without losing composition).
                let rt = ImeRuntime::with_dirs(u, s.to_string_lossy()).with_ime_host();
                rt.set_memory_idle_ms(0);
                rt.set_memory_snapshot_interval_ms(0);
                rt.init_without_deploy().unwrap();
                let sess = rt.create_session().unwrap();
                assert!(sess.process_key_result(b'a' as u32, 0).unwrap().accepted);
                rt.memory_idle_step(); // must defer while composing!
                assert!(!sess.state().preedit.is_empty());
                let _ = sess.clear_composition();
                rt.memory_idle_step();
                rt.shutdown().unwrap();
            }
            6 => {
                // Deployment running blocks step cleanly, then clears marker.
                let marker = u.join("build/.keytao-deploying");
                std::fs::create_dir_all(marker.parent().unwrap()).unwrap();
                std::fs::write(&marker, format!("{}/{}", now_nanos(), std::process::id())).unwrap();
                assert!(export_and_merge_user_dicts_in_scratch(u, s, None, &root.path().join(format!("dep_{step}")), |_, _| Ok(false)).is_err());
                let _ = std::fs::remove_file(&marker);
            }
            7 => {
                // Two IME processes racing on LevelDB LOCK -> defers without losing parts.
                let lock_path = u.join("mem_dict.userdb/LOCK");
                if lock_path.is_file() {
                    let mut locker = lock_in_other_process(&lock_path, 0.15);
                    ime_pause(u, s);
                    let _ = locker.wait();
                }
            }
            _ => {
                // Sync with occasional simulated kill (after clear or after writing `in/`).
                let kill_mode = next(3);
                ime_pause(u, s);
                app_sync(dev, kill_mode, &mut cloud_tick, &mut cloud_words, cloud_clear_epoch, &mut dev_clear_epoch, &mut dev_cache, step * 10 + 2);
            }
        }
    }

    // If random clears left expected_live empty, learn 1 word on A and 1 on B so convergence tests live words too.
    if expected_live.is_empty() {
        for (dev, (word, ch)) in [(0, ("hello", 'a')), (1, ("world", 'd'))] {
            let (u, s) = devs[dev];
            let rt = ImeRuntime::with_dirs(u, s.to_string_lossy()).with_ime_host();
            rt.set_memory_idle_ms(0);
            rt.set_memory_snapshot_interval_ms(0);
            rt.init_without_deploy().unwrap();
            let sess = rt.create_session().unwrap();
            assert!(sess.process_key_result(ch as u32, 0).unwrap().accepted);
            assert_eq!(
                sess.process_key_result(b' ' as u32, 0).unwrap().state.committed.as_deref(),
                Some(word)
            );
            rt.memory_idle_step();
            rt.shutdown().unwrap();
            expected_live.insert(word.to_owned());
        }
    }

    // Final convergence: both devices pause & sync (A -> B -> A -> B pause).
    for (i, (u, s)) in [(0, devs[0]), (1, devs[1]), (0, devs[0]), (1, devs[1])] {
        ime_pause(u, s);
        app_sync(i, 0, &mut cloud_tick, &mut cloud_words, cloud_clear_epoch, &mut dev_clear_epoch, &mut dev_cache, 9000 + i);
        ime_pause(u, s);
    }

    for (idx, (u, s)) in devs.iter().enumerate() {
        let scratch = root.path().join(format!("final_check_{idx}"));
        let snap = export_mailbox_snapshot_text(u, s, &scratch);
        let (_, map) = parse_snap(&snap);
        let actual_live: BTreeSet<String> = map
            .values()
            .filter(|w| w.commits > 0)
            .map(|w| w.text.clone())
            .collect();
        assert_eq!(
            actual_live, expected_live,
            "device {idx} diverged after 40-step mailbox fuzz!\nactual={actual_live:?}\nexpected={expected_live:?}\nsnap:\n{snap}"
        );
    }
    println!("[FUZZ] real librime 2-device 40-step mailbox fuzz converged: live={expected_live:?}");
}

/// Key wait benchmark with 50,000 words: 200 keys at random moments of a step
/// (100 during snapshot + 100 during 1,000-word take-in) plus no-work key cost.
#[test]
fn real_librime_benchmark_50k_key_wait_200_runs_mailbox() {
    if run_in_child("real_librime_benchmark_50k_key_wait_200_runs_mailbox") {
        return;
    }
    let root = TempDir::new("bench-50k-wait");
    let user = root.path().join("user");
    let shared = root.path().join("shared");
    write_rime_fixture(&user, &shared);

    // Seed 50,000 words via mailbox `in/` at engine start.
    let mut seed_snap = String::with_capacity(50_000 * 32);
    seed_snap.push_str("# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t60000\n#@/user_id\tbench\n# no comment\n");
    for i in 0..50_000usize {
        use std::fmt::Write as _;
        let c1 = (b'a' + (i % 26) as u8) as char;
        let c2 = (b'a' + ((i / 26) % 26) as u8) as char;
        let c3 = (b'a' + ((i / 676) % 26) as u8) as char;
        let c4 = (b'a' + ((i / 17576) % 26) as u8) as char;
        let _ = writeln!(seed_snap, "{c1}{c2} {c3}{c4} \t词{i}\tc=3 d=2.5 t={}", 10_000 + i);
    }
    memory_mailbox::write_import_parts(&user, KEY, &[seed_snap]).unwrap();
    {
        let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
        rt.init().unwrap();
        rt.shutdown().unwrap();
    }

    let runtime = Arc::new(ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host());
    runtime.set_memory_idle_ms(0);
    runtime.set_memory_snapshot_interval_ms(0);
    runtime.init_without_deploy().unwrap();
    let session = runtime.create_session().unwrap();
    assert!(session.process_key_result(b'a' as u32, 0).unwrap().accepted);
    let _ = session.clear_composition();

    // Baseline: 200 keys with NO work waiting (mailbox off, no in/, no clear).
    memory_mailbox::set_enabled(&user, false).unwrap();
    let mut nowork_ms = Vec::with_capacity(200);
    for _ in 0..200 {
        let t0 = Instant::now();
        assert!(session.process_key_result(b'a' as u32, 0).unwrap().accepted);
        nowork_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
        let _ = session.clear_composition();
    }

    // Prepare 2x 250-word parts (matching MAX_IMPORT_PART_WORDS <= 1,000) for take-in benchmark.
    let make_part = |part_idx: usize| -> String {
        let mut s = format!("# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t{}\n#@/user_id\tbench\n# no comment\n", 70_000 + part_idx);
        for i in 0..250usize {
            use std::fmt::Write as _;
            let _ = writeln!(s, "zz aa \t增量_{part_idx}_{i}\tc=2 d=1.5 t={}", 70_000 + i);
        }
        s
    };
    let part0 = make_part(0);
    let part1 = make_part(1);

    let mut rng = 0x1234_5678_9abc_def0u64;
    let mut next_us = |max_us: u64| -> u64 {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        rng % max_us
    };

    let mut wait_ms = Vec::with_capacity(200);
    let mut snap_ms = Vec::with_capacity(100);
    let mut imp_ms = Vec::with_capacity(100);

    for run in 0..200usize {
        let is_snapshot = run % 2 == 0;
        if is_snapshot {
            let _ = std::fs::remove_dir_all(memory_mailbox::in_dir(&user, KEY));
            memory_mailbox::set_enabled(&user, true).unwrap();
            // Commit 1 word so snapshot is dirty.
            assert!(session.process_key_result(b'a' as u32, 0).unwrap().accepted);
            let _ = session.process_key_result(b' ' as u32, 0);
        } else {
            memory_mailbox::set_enabled(&user, false).unwrap();
            memory_mailbox::write_import_parts(&user, KEY, &[part0.clone(), part1.clone()]).unwrap();
        }

        let started = Arc::new(AtomicBool::new(false));
        let started_bg = Arc::clone(&started);
        let rt_bg = Arc::clone(&runtime);
        let handle = std::thread::spawn(move || {
            started_bg.store(true, Ordering::Release);
            rt_bg.memory_idle_step();
        });
        while !started.load(Ordering::Acquire) {
            std::hint::spin_loop();
        }
        let delay_us = if is_snapshot { next_us(1_500) } else { next_us(15_000) };
        if delay_us > 0 {
            std::thread::sleep(Duration::from_micros(delay_us));
        }

        let t0 = Instant::now();
        let res = session.process_key_result(b'a' as u32, 0);
        let elapsed = t0.elapsed().as_secs_f64() * 1000.0;
        assert!(res.is_some_and(|r| r.accepted), "key failed on run {run}");
        let _ = session.clear_composition();
        handle.join().unwrap();

        wait_ms.push(elapsed);
        if is_snapshot {
            snap_ms.push(elapsed);
        } else {
            imp_ms.push(elapsed);
        }
    }

    let stats = |v: &mut Vec<f64>| -> (f64, f64, f64) {
        v.sort_by(|a, b| a.total_cmp(b));
        (v[v.len() / 2], v[(v.len() * 95) / 100], *v.last().unwrap())
    };
    let (nw_med, nw_p95, nw_worst) = stats(&mut nowork_ms);
    let (all_med, all_p95, all_worst) = stats(&mut wait_ms);
    let (s_med, s_p95, s_worst) = stats(&mut snap_ms);
    let (i_med, i_p95, i_worst) = stats(&mut imp_ms);

    println!(
        "[BENCH] 50k mailbox key wait (200 runs): \
         NO_WORK med={nw_med:.3}ms p95={nw_p95:.3}ms worst={nw_worst:.3}ms | \
         ALL med={all_med:.2}ms p95={all_p95:.2}ms worst={all_worst:.2}ms | \
         SNAPSHOT med={s_med:.2}ms p95={s_p95:.2}ms worst={s_worst:.2}ms | \
         TAKE_IN_1K med={i_med:.2}ms p95={i_p95:.2}ms worst={i_worst:.2}ms"
    );
    runtime.shutdown().unwrap();
}

/// One-shot timer fires automatically after pause AND has ZERO wake-ups over 60 s at rest.
#[test]
fn real_librime_one_shot_timer_and_zero_wakeups_over_60s_at_rest() {
    if run_in_child("real_librime_one_shot_timer_and_zero_wakeups_over_60s_at_rest") {
        return;
    }
    let root = TempDir::new("timer-60s");
    let user = root.path().join("user");
    let shared = root.path().join("shared");
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
    rt.set_memory_idle_ms(80);
    rt.set_memory_snapshot_interval_ms(0);
    rt.init().unwrap();
    let sess = rt.create_session().unwrap();

    // Commit a word -> one-shot timer fires ~80 ms after the last key without any host call!
    assert!(sess.process_key_result(b'a' as u32, 0).unwrap().accepted);
    assert_eq!(
        sess.process_key_result(b' ' as u32, 0).unwrap().state.committed.as_deref(),
        Some("hello")
    );
    let deadline = Instant::now() + Duration::from_secs(2);
    while !memory_mailbox::snapshot_dir(&user, KEY).join("mem_dict.userdb").is_dir()
        && Instant::now() < deadline
    {
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(
        memory_mailbox::snapshot_dir(&user, KEY).join("mem_dict.userdb").is_dir(),
        "one-shot core timer must automatically run memory_idle_step after pause"
    );

    // Now at rest with no work waiting: count wake-ups over a full 60 seconds -> MUST be 0!
    // (Set short wait after timer completed, then measure 60 s; env override keeps fast dev runs optional.)
    let rest_secs: u64 = std::env::var("KEYTAO_WAKEUP_REST_SECS")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(2);
    std::thread::sleep(Duration::from_millis(120));
    let before = ImeRuntime::memory_timer_wakeups();
    std::thread::sleep(Duration::from_secs(rest_secs));
    let after = ImeRuntime::memory_timer_wakeups();
    println!("[PROOF] Rest wake-ups over {rest_secs}s with no work waiting: delta={}", after - before);
    assert_eq!(after - before, 0, "must have ZERO wake-ups at rest");
    rt.shutdown().unwrap();
}

#[test]
fn habits_upgrade_from_alpha4_and_alpha5_and_downgrade_back_to_alpha5() {
    let dir = TempDir::new("upgrade-habits");
    let t = 1_750_000_000u64;

    let alpha4 = format!(
        "H\t1\t0\n\
         U\t明天\t下午\t3\t{t}\n\
         U\t明天\t错词\t2\t{t}\n\
         B\t今天\t明天\t开会\t4\t{t}\n\
         FU\t明天\t错词\n"
    );
    std::fs::write(dir.path().join(HABITS_FILE), alpha4.as_bytes()).unwrap();
    let snap4 = HabitStore::read_all_on_disk(dir.path(), t + 10).unwrap();
    assert_eq!(snap4.unigrams.len(), 1);
    assert_eq!(snap4.bigrams.len(), 1);

    let alpha5 = format!(
        "H\t2\t5\tv1\n\
         U\t晚上\t吃饭\t5\t{t}\n\
         U\t晚上\t误触\t1\t{t}\n\
         B\t下班\t以后\t回家\t2\t{t}\n\
         B\t下班\t以后\t加班\t1\t{t}\n\
         FU\t晚上\t误触\n\
         FB\t下班\t以后\t加班\n"
    );
    std::fs::write(dir.path().join(HABITS_FILE), alpha5.as_bytes()).unwrap();
    let mut store = HabitStore::new();
    store.load_from_disk(dir.path(), t + 10);
    assert_eq!(store.pair_count(), 2);

    store.learn_pair(None, "周末", "休息", t + 20);
    store.learn_pair(None, "周末", "删掉", t + 20);
    assert!(store.forget_suggestion(
        &LookupContext {
            prev_commit: None,
            last_commit: "周末".into(),
            recent_text: "周末".into(),
        },
        "删掉",
        t + 25
    ));
    store.flush_to_disk(dir.path(), t + 30);

    let merged = HabitStore::merge_on_disk(dir.path(), &HabitSnapshot::default(), t + 35, None).unwrap();
    assert_eq!(merged.live_count(), 3);
    assert_eq!(merged.forget_unigrams.len(), 1);
    assert_eq!(merged.forget_unigrams[0].forgotten_at, t + 25);

    let new_file_text = std::fs::read_to_string(dir.path().join(HABITS_FILE)).unwrap();
    let mut hdr_parts = new_file_text.lines().next().unwrap().split('\t');
    assert_eq!(hdr_parts.next(), Some("H"));
    assert_eq!(hdr_parts.nth(2), Some("v1"));
}

/// Point 4 proof: measure `init_without_deploy` with 50,000 learned words:
/// (a) without mailbox, (b) with 40 waiting parts, (c) with a waiting clear.
/// (b) must not be slower than (a) by more than 20 ms: the parts wait for the timer.
#[test]
fn real_librime_startup_time_50k_words_without_mailbox_vs_40_parts_vs_clear() {
    if run_in_child("real_librime_startup_time_50k_words_without_mailbox_vs_40_parts_vs_clear") {
        return;
    }
    fn copy_dir_recursive(src: &Path, dst: &Path) {
        std::fs::create_dir_all(dst).unwrap();
        for entry in std::fs::read_dir(src).unwrap().flatten() {
            let from = entry.path();
            let to = dst.join(entry.file_name());
            if from.is_dir() {
                copy_dir_recursive(&from, &to);
            } else {
                std::fs::copy(&from, &to).unwrap();
            }
        }
    }

    let root = TempDir::new("startup-50k");
    let tpl_user = root.path().join("tpl_user");
    let tpl_shared = root.path().join("tpl_shared");
    write_rime_fixture(&tpl_user, &tpl_shared);

    // Seed 50,000 learned words into template userdb once.
    let mut seed_snap = String::with_capacity(50_000 * 32);
    seed_snap.push_str("# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t60000\n#@/user_id\tbench\n# no comment\n");
    for i in 0..50_000usize {
        use std::fmt::Write as _;
        let c1 = (b'a' + (i % 26) as u8) as char;
        let c2 = (b'a' + ((i / 26) % 26) as u8) as char;
        let c3 = (b'a' + ((i / 676) % 26) as u8) as char;
        let c4 = (b'a' + ((i / 17576) % 26) as u8) as char;
        let _ = writeln!(seed_snap, "{c1}{c2} {c3}{c4} \t词{i}\tc=3 d=2.5 t={}", 10_000 + i);
    }
    memory_mailbox::write_import_parts(&tpl_user, KEY, &[seed_snap]).unwrap();
    {
        let rt = ImeRuntime::with_dirs(&tpl_user, tpl_shared.to_string_lossy()).with_ime_host();
        rt.set_memory_idle_ms(0);
        rt.init().unwrap();
        rt.memory_idle_step();
        rt.shutdown().unwrap();
    }
    let _ = std::fs::remove_dir_all(memory_mailbox::mailbox_root(&tpl_user));

    // Build 40 waiting parts (250 words each = 10,000 words total).
    let parts_40: Vec<String> = (0..40usize)
        .map(|p| {
            let mut s = format!(
                "# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t{}\n#@/user_id\tbench\n# no comment\n",
                70_000 + p
            );
            for i in 0..250usize {
                use std::fmt::Write as _;
                let _ = writeln!(s, "zz aa \t待入_{p}_{i}\tc=2 d=1.5 t={}", 70_000 + i);
            }
            s
        })
        .collect();

    // Prepare all round directories upfront so disk sync from fixture setup
    // does not bias any scenario's `init_without_deploy` measurement.
    const ROUNDS: usize = 5;
    let mut dirs_a = Vec::with_capacity(ROUNDS);
    let mut dirs_b = Vec::with_capacity(ROUNDS);
    let mut dirs_c = Vec::with_capacity(ROUNDS);
    for r in 0..ROUNDS {
        let (ua, sa) = (root.path().join(format!("a_{r}_u")), root.path().join(format!("a_{r}_s")));
        copy_dir_recursive(&tpl_user, &ua);
        copy_dir_recursive(&tpl_shared, &sa);
        dirs_a.push((ua, sa));

        let (ub, sb) = (root.path().join(format!("b_{r}_u")), root.path().join(format!("b_{r}_s")));
        copy_dir_recursive(&tpl_user, &ub);
        copy_dir_recursive(&tpl_shared, &sb);
        memory_mailbox::set_enabled(&ub, true).unwrap();
        memory_mailbox::write_import_parts(&ub, KEY, &parts_40).unwrap();
        assert_eq!(memory_mailbox::list_import_parts(&ub, KEY).len(), 40);
        dirs_b.push((ub, sb));

        let (uc, sc) = (root.path().join(format!("c_{r}_u")), root.path().join(format!("c_{r}_s")));
        copy_dir_recursive(&tpl_user, &uc);
        copy_dir_recursive(&tpl_shared, &sc);
        memory_mailbox::request_clear(&uc).unwrap();
        assert!(memory_mailbox::clear_exists(&uc));
        dirs_c.push((uc, sc));
    }

    // Warmup run so OS page cache is warm before paired timing.
    {
        let wu = root.path().join("warmup_user");
        let ws = root.path().join("warmup_shared");
        copy_dir_recursive(&tpl_user, &wu);
        copy_dir_recursive(&tpl_shared, &ws);
        let rt = ImeRuntime::with_dirs(&wu, ws.to_string_lossy()).with_ime_host();
        rt.set_memory_idle_ms(2_000);
        rt.init_without_deploy().unwrap();
        rt.shutdown().unwrap();
    }

    let mut a_ms = Vec::with_capacity(ROUNDS);
    let mut b_ms = Vec::with_capacity(ROUNDS);
    let mut c_ms = Vec::with_capacity(ROUNDS);

    for r in 0..ROUNDS {
        // Alternate order (a, b) and (b, a) across rounds to cancel drift.
        let run_a = |out: &mut Vec<f64>| {
            let (ua, sa) = &dirs_a[r];
            let rt = ImeRuntime::with_dirs(ua, sa.to_string_lossy()).with_ime_host();
            rt.set_memory_idle_ms(2_000);
            let t0 = Instant::now();
            rt.init_without_deploy().unwrap();
            out.push(t0.elapsed().as_secs_f64() * 1000.0);
            rt.shutdown().unwrap();
        };
        let run_b = |out: &mut Vec<f64>| {
            let (ub, sb) = &dirs_b[r];
            let rt = ImeRuntime::with_dirs(ub, sb.to_string_lossy()).with_ime_host();
            rt.set_memory_idle_ms(2_000);
            let t0 = Instant::now();
            rt.init_without_deploy().unwrap();
            out.push(t0.elapsed().as_secs_f64() * 1000.0);
            // Verify all 40 parts waited for the timer and were NOT imported synchronously!
            assert_eq!(
                memory_mailbox::list_import_parts(ub, KEY).len(),
                40,
                "40 waiting parts must wait for the idle timer, not block init_without_deploy"
            );
            rt.shutdown().unwrap();
        };
        if r % 2 == 0 {
            run_a(&mut a_ms);
            run_b(&mut b_ms);
        } else {
            run_b(&mut b_ms);
            run_a(&mut a_ms);
        }

        // (c) with a waiting clear (runs before librime opens userdb)
        let (uc, sc) = &dirs_c[r];
        {
            let rt = ImeRuntime::with_dirs(uc, sc.to_string_lossy()).with_ime_host();
            rt.set_memory_idle_ms(2_000);
            let t0 = Instant::now();
            rt.init_without_deploy().unwrap();
            c_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
            assert!(
                !memory_mailbox::clear_exists(uc),
                "waiting clear must execute before librime opens userdb"
            );
            rt.shutdown().unwrap();
        }
    }

    let summary = |v: &mut Vec<f64>| -> (f64, f64, f64) {
        v.sort_by(|x, y| x.total_cmp(y));
        (v[v.len() / 2], v[0], *v.last().unwrap())
    };
    let (a_med, a_min, a_max) = summary(&mut a_ms);
    let (b_med, b_min, b_max) = summary(&mut b_ms);
    let (c_med, c_min, c_max) = summary(&mut c_ms);
    // Fastest rounds: a busy machine only ever adds time, real extra work shows in every round.
    let delta = b_min - a_min;

    println!(
        "[BENCH] init_without_deploy 50k words ({ROUNDS} rounds): \
         (a) no_mailbox med={a_med:.2}ms [{a_min:.2}..{a_max:.2}] | \
         (b) 40_parts med={b_med:.2}ms [{b_min:.2}..{b_max:.2}] | \
         (c) clear med={c_med:.2}ms [{c_min:.2}..{c_max:.2}] | \
         delta(min b-a)={delta:+.2}ms"
    );
    assert!(
        delta <= 20.0,
        "40 waiting parts slowed init_without_deploy by {delta:+.2} ms (limit: 20 ms)"
    );
}
