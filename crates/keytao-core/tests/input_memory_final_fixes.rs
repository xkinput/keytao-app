//! Turned-round reviewer proofs and regression tests for keytao-core
//! (M2, M3a, M3c, performance/wakeups, and Chinese paths).

use keytao_core::{
    export_and_merge_user_dicts_in_scratch, memory_mailbox, ImeRuntime, InputContextPolicy,
};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const KEY: &str = memory_mailbox::DEFAULT_RUNTIME_KEY;

fn now_nanos() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos()
}

fn run_in_child(test_name: &str) -> bool {
    const ENV: &str = "KEYTAO_FINAL_FIX_CORE_CASE";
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
        if line.contains("[PROOF]") {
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

struct TempDir(PathBuf);
impl TempDir {
    fn new(label: &str) -> Self {
        let path = std::env::temp_dir().join(format!(
            "keytao-final-core-{label}-{}-{}",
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
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fn chmod_tree(p: &Path) {
                let _ = std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o700));
                if let Ok(rd) = std::fs::read_dir(p) {
                    for e in rd.flatten() {
                        if e.file_type().is_ok_and(|t| t.is_dir()) {
                            chmod_tree(&e.path());
                        }
                    }
                }
            }
            chmod_tree(&self.0);
        }
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn write_rime_fixture(user: &Path, shared: &Path) {
    std::fs::create_dir_all(user).unwrap();
    std::fs::create_dir_all(shared).unwrap();
    keytao_core::mark_windows_rime_build_repair_complete(user).unwrap();
    std::fs::write(
        shared.join("default.yaml"),
        "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
    )
    .unwrap();
    std::fs::write(
        user.join("default.custom.yaml"),
        "patch:\n  schema_list:\n    - schema: keytao\n",
    )
    .unwrap();
    std::fs::write(
        user.join("keytao.schema.yaml"),
        "schema:\n  schema_id: keytao\n  name: Final Fix Test\n  version: '1.0'\n\
engine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor]\n  translators: [table_translator]\n\
translator:\n  dictionary: mem_dict\n  enable_user_dict: true\n\
speller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n",
    )
    .unwrap();
    std::fs::write(
        user.join("mem_dict.dict.yaml"),
        "---\nname: mem_dict\nversion: '1.0'\nsort: by_weight\n...\n\
alpha\ta\t100\n\
beta\ta\t50\n\
gamma\tb\t100\n\
delta\tb\t50\n\
omega\tc\t100\n",
    )
    .unwrap();
}

#[cfg(unix)]
fn lock_in_other_process(path: &Path, seconds: f32) -> std::process::Child {
    use std::io::{BufRead, BufReader};
    let script = "import fcntl, sys, time\n\
f = open(sys.argv[1], 'r+b')\n\
fcntl.lockf(f, fcntl.LOCK_EX)\n\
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

fn commit_candidate(session: &keytao_core::ImeRuntimeSession, code: &str, target: &str) {
    let keys: Vec<(u32, u32)> = code.bytes().map(|b| (b as u32, 0)).collect();
    let res = session.process_keys_result(&keys).expect("process keys");
    let idx = res
        .state
        .candidates
        .iter()
        .position(|c| c.text == target)
        .unwrap_or_else(|| panic!("candidate {target} not found in {:?}", res.state.candidates));
    let _ = session.select_candidate_on_page(idx).expect("select");
}

fn first_cand(session: &keytao_core::ImeRuntimeSession, code: &str) -> String {
    let keys: Vec<(u32, u32)> = code.bytes().map(|b| (b as u32, 0)).collect();
    let res = session.process_keys_result(&keys).expect("process keys");
    let first = res.state.candidates[0].text.clone();
    let _ = session.process_keys_result(&[(0xff1b, 0)]); // Escape
    first
}

/// M2 (turned-round Proof 1.1): Pre-existing learned words on a real upgrade/restart
/// (fresh process, word_mutation_seq == 0) MUST take an initial snapshot; then three
/// subsequent restarts without typing MUST NOT take endless snapshots.
#[test]
fn m2_upgrade_writes_initial_snapshot_and_three_restarts_take_none() {
    const PHASE_ENV: &str = "KEYTAO_FINAL_M2_PHASE";
    const DIR_ENV: &str = "KEYTAO_FINAL_M2_DIR";
    match std::env::var(PHASE_ENV).as_deref() {
        Ok("phase1_seed") => {
            let base = PathBuf::from(std::env::var(DIR_ENV).unwrap());
            let (user, shared) = (base.join("user"), base.join("shared"));
            write_rime_fixture(&user, &shared);
            let rt =
                ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
            rt.init().unwrap();
            let sess = rt.create_session().unwrap();
            for _ in 0..4 {
                commit_candidate(&sess, "a", "beta");
            }
            assert_eq!(first_cand(&sess, "a"), "beta");
            drop(sess);
            rt.shutdown().unwrap();
            return;
        }
        Ok("phase2_initial_snap") => {
            let base = PathBuf::from(std::env::var(DIR_ENV).unwrap());
            let (user, shared) = (base.join("user"), base.join("shared"));
            assert!(user.join("mem_dict.userdb").is_dir());
            assert!(memory_mailbox::read_snapshot_meta(&user, KEY).is_none());
            memory_mailbox::set_enabled(&user, true).unwrap();
            let rt2 =
                ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
            rt2.set_memory_idle_ms(10);
            rt2.set_memory_snapshot_interval_ms(0);
            rt2.init_without_deploy().unwrap();
            let _sess2 = rt2.create_session().unwrap();
            std::thread::sleep(Duration::from_millis(50));
            rt2.memory_idle_step();
            let snap = memory_mailbox::read_snapshot_meta(&user, KEY);
            println!("[PROOF] M2 phase2 initial_snap={snap:?}");
            assert!(
                snap.is_some(),
                "fresh IME process with existing userdb must write initial snapshot"
            );
            std::fs::write(base.join("snap_id.txt"), snap.unwrap().id).unwrap();
            drop(_sess2);
            rt2.shutdown().unwrap();
            return;
        }
        Ok(phase) if phase.starts_with("phase3_restart_") => {
            let base = PathBuf::from(std::env::var(DIR_ENV).unwrap());
            let (user, shared) = (base.join("user"), base.join("shared"));
            let expected_id = std::fs::read_to_string(base.join("snap_id.txt")).unwrap();
            // Sleep briefly so any file LevelDB touches on open has a newer mtime than snapshot.
            std::thread::sleep(Duration::from_millis(40));
            let rt =
                ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
            rt.set_memory_idle_ms(10);
            rt.set_memory_snapshot_interval_ms(0);
            rt.init_without_deploy().unwrap();
            let _sess = rt.create_session().unwrap();
            std::thread::sleep(Duration::from_millis(50));
            rt.memory_idle_step();
            let snap = memory_mailbox::read_snapshot_meta(&user, KEY).unwrap();
            println!("[PROOF] M2 {phase}: before={expected_id} after={}", snap.id);
            assert_eq!(
                snap.id, expected_id,
                "{phase}: restart without typing must NOT rewrite snapshot!"
            );
            drop(_sess);
            rt.shutdown().unwrap();
            return;
        }
        Ok("phase4_unflushed_commit") => {
            let base = PathBuf::from(std::env::var(DIR_ENV).unwrap());
            let (user, shared) = (base.join("user"), base.join("shared"));
            // Commit a new word and exit WITHOUT taking a snapshot (simulates kill inside interval).
            let rt =
                ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
            rt.set_memory_idle_ms(60_000);
            rt.set_memory_snapshot_interval_ms(600_000);
            rt.init_without_deploy().unwrap();
            let sess = rt.create_session().unwrap();
            std::thread::sleep(Duration::from_millis(40));
            for _ in 0..4 {
                commit_candidate(&sess, "b", "delta");
            }
            drop(sess);
            rt.shutdown().unwrap();
            return;
        }
        Ok("phase5_restart_picks_up_commit") => {
            let base = PathBuf::from(std::env::var(DIR_ENV).unwrap());
            let (user, shared) = (base.join("user"), base.join("shared"));
            let old_id = std::fs::read_to_string(base.join("snap_id.txt")).unwrap();
            let rt =
                ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
            rt.set_memory_idle_ms(10);
            rt.set_memory_snapshot_interval_ms(0);
            rt.init_without_deploy().unwrap();
            let _sess = rt.create_session().unwrap();
            std::thread::sleep(Duration::from_millis(50));
            rt.memory_idle_step();
            let snap = memory_mailbox::read_snapshot_meta(&user, KEY).unwrap();
            println!(
                "[PROOF] M2 phase5_restart_picks_up_commit: old={old_id} new={}",
                snap.id
            );
            assert_ne!(
                snap.id, old_id,
                "fresh process must snapshot userdb that changed before prior exit"
            );
            drop(_sess);
            rt.shutdown().unwrap();
            return;
        }
        _ => {}
    }

    let tmp = TempDir::new("m2");
    for phase in [
        "phase1_seed",
        "phase2_initial_snap",
        "phase3_restart_1",
        "phase3_restart_2",
        "phase3_restart_3",
        "phase4_unflushed_commit",
        "phase5_restart_picks_up_commit",
    ] {
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "m2_upgrade_writes_initial_snapshot_and_three_restarts_take_none",
                "--nocapture",
            ])
            .env(PHASE_ENV, phase)
            .env(DIR_ENV, tmp.path())
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&out.stdout);
        for line in stdout.lines() {
            if line.contains("[PROOF]") {
                println!("{line}");
            }
        }
        assert!(
            out.status.success(),
            "M2 {phase} failed:\nSTDOUT:\n{stdout}\nSTDERR:\n{}",
            String::from_utf8_lossy(&out.stderr)
        );
    }
}

/// M3a (turned-round Proof 1.2): Clear while IME is running & idle executes BEFORE
/// the first key after rest; old cleared words are NOT suggested again and post-clear
/// words SURVIVE idle.
#[test]
fn m3a_clear_while_ime_idle_runs_before_first_key_and_keeps_new_word() {
    if run_in_child("m3a_clear_while_ime_idle_runs_before_first_key_and_keeps_new_word") {
        return;
    }
    let tmp = TempDir::new("m3a-key");
    let user = tmp.path().join("user");
    let shared = tmp.path().join("shared");
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
    rt.set_memory_idle_ms(40);
    rt.set_memory_snapshot_interval_ms(0);
    rt.init().unwrap();
    let sess = rt.create_session().unwrap();

    for _ in 0..4 {
        commit_candidate(&sess, "a", "beta");
    }
    assert_eq!(first_cand(&sess, "a"), "beta");
    std::thread::sleep(Duration::from_millis(80));
    rt.memory_idle_step();
    assert!(memory_mailbox::read_snapshot_meta(&user, KEY).is_some());

    // User clicks "清空" in App while IME is at rest.
    memory_mailbox::request_clear(&user).unwrap();
    assert!(memory_mailbox::clear_exists(&user));

    // User returns and presses first key after rest -> clear runs BEFORE handling 'a'.
    let old_cand_after_clear = first_cand(&sess, "a");
    for _ in 0..4 {
        commit_candidate(&sess, "b", "delta");
    }
    let new_cand_before_idle = first_cand(&sess, "b");

    // Idle fires after typing -> must NOT wipe newly typed "delta".
    std::thread::sleep(Duration::from_millis(200));
    let clear_marker_left = memory_mailbox::clear_exists(&user);
    let new_cand_after_idle = first_cand(&sess, "b");

    println!(
        "[PROOF] M3a-key old_after_clear={old_cand_after_clear} new_before_idle={new_cand_before_idle} clear_marker_left={clear_marker_left} new_after_idle={new_cand_after_idle}"
    );
    assert_eq!(
        old_cand_after_clear, "alpha",
        "old word must be gone before first key"
    );
    assert_eq!(new_cand_before_idle, "delta");
    assert!(!clear_marker_left);
    assert_eq!(
        new_cand_after_idle, "delta",
        "post-clear word must survive idle"
    );
}

/// M3a focus hooks: both `sync_input_habits()` (macOS/iOS/Android/Linux X11) and
/// `set_input_policy()` (Windows/Linux IBus/Wayland) carry out a waiting clear at focus.
#[test]
fn m3a_clear_runs_on_focus_hooks_sync_input_habits_and_set_input_policy() {
    if run_in_child("m3a_clear_runs_on_focus_hooks_sync_input_habits_and_set_input_policy") {
        return;
    }
    let tmp = TempDir::new("m3a-focus");
    let user = tmp.path().join("user");
    let shared = tmp.path().join("shared");
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
    rt.set_memory_idle_ms(5_000);
    rt.init().unwrap();
    let sess = rt.create_session().unwrap();

    // Case 1: runtime.sync_input_habits() (macOS / iOS / Android)
    for _ in 0..4 {
        commit_candidate(&sess, "a", "beta");
    }
    assert_eq!(first_cand(&sess, "a"), "beta");
    memory_mailbox::request_clear(&user).unwrap();
    rt.sync_input_habits();
    assert!(
        !memory_mailbox::clear_exists(&user),
        "sync_input_habits must execute waiting clear"
    );
    assert_eq!(first_cand(&sess, "a"), "alpha");

    // Case 2: session.set_input_policy() (Windows / Linux IBus & Wayland)
    for _ in 0..4 {
        commit_candidate(&sess, "b", "delta");
    }
    assert_eq!(first_cand(&sess, "b"), "delta");
    memory_mailbox::request_clear(&user).unwrap();
    let _ = sess.set_input_policy(InputContextPolicy::default());
    assert!(
        !memory_mailbox::clear_exists(&user),
        "set_input_policy must execute waiting clear"
    );
    assert_eq!(first_cand(&sess, "b"), "gamma");
    println!(
        "[PROOF] M3a-focus both sync_input_habits and set_input_policy cleared waiting mailbox"
    );
}

/// M3c (turned-round Proof 1.3): When another runtime dir's userdb is locked, the active
/// runtime is cleared and the general `clear` marker is removed (so new words survive and
/// local_count is not hidden), while the locked folder is remembered and cleared once free.
/// Also verifies `migrations/uninstalled/**` and `migrations/repair-*` remove ONLY `*.userdb`.
#[cfg(unix)]
#[test]
fn m3c_clear_remembers_locked_other_runtime_and_cleans_migration_userdbs() {
    if run_in_child("m3c_clear_remembers_locked_other_runtime_and_cleans_migration_userdbs") {
        return;
    }
    let tmp = TempDir::new("m3c");
    let user = tmp.path().join("user");
    let shared = tmp.path().join("shared");
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    // Seed locked second package runtime dir.
    let other_dir = user.join("runtime").join("other_pkg");
    let other_userdb = other_dir.join("other.userdb");
    std::fs::create_dir_all(&other_userdb).unwrap();
    let other_lock = other_userdb.join("LOCK");
    std::fs::write(&other_lock, b"").unwrap();
    std::fs::write(other_userdb.join("CURRENT"), b"MANIFEST-000001\n").unwrap();
    let mut holder = lock_in_other_process(&other_lock, 10.0);

    // Seed migrations/uninstalled and migrations/repair-* with both userdb and non-userdb files.
    let uninst_userdb = user.join("migrations/uninstalled/old_pkg/old.userdb");
    let uninst_keep = user.join("migrations/uninstalled/old_pkg/notes.txt");
    let repair_userdb = user.join("migrations/repair-old_pkg-123/runtime/old_pkg/old.userdb");
    let repair_keep = user.join("migrations/repair-old_pkg-123/runtime/old_pkg/keep.yaml");
    std::fs::create_dir_all(&uninst_userdb).unwrap();
    std::fs::write(uninst_userdb.join("CURRENT"), b"MANIFEST-1\n").unwrap();
    std::fs::write(&uninst_keep, b"keep-me").unwrap();
    std::fs::create_dir_all(&repair_userdb).unwrap();
    std::fs::write(repair_userdb.join("CURRENT"), b"MANIFEST-2\n").unwrap();
    std::fs::write(&repair_keep, b"keep-yaml").unwrap();

    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
    rt.set_memory_idle_ms(10);
    rt.init().unwrap();
    let sess = rt.create_session().unwrap();

    memory_mailbox::request_clear(&user).unwrap();
    std::thread::sleep(Duration::from_millis(30));
    rt.memory_idle_step();

    // General `clear` marker is removed (active runtime was cleared), while locked other_pkg stays pending.
    assert!(
        !memory_mailbox::clear_exists(&user),
        "general clear marker must be removed once active runtime is cleared"
    );
    assert!(
        other_userdb.join("CURRENT").is_file(),
        "locked other userdb could not be removed yet"
    );
    assert!(
        !uninst_userdb.exists(),
        "migrations/uninstalled userdb must be removed"
    );
    assert!(
        uninst_keep.is_file(),
        "non-userdb file in migrations/uninstalled must remain"
    );
    assert!(
        !repair_userdb.exists(),
        "migrations/repair-* userdb must be removed"
    );
    assert!(
        repair_keep.is_file(),
        "non-userdb file in migrations/repair-* must remain"
    );

    // Type a new word in the active runtime while other_pkg is still locked.
    for _ in 0..4 {
        commit_candidate(&sess, "b", "delta");
    }
    assert_eq!(first_cand(&sess, "b"), "delta");

    // Release the lock on other_pkg and run idle step again -> pending folder is now cleared
    // WITHOUT wiping the new word "delta" in the active runtime!
    let _ = holder.kill();
    let _ = holder.wait();
    std::thread::sleep(Duration::from_millis(30));
    rt.memory_idle_step();

    assert!(
        !other_userdb.exists(),
        "remembered locked runtime folder must be cleared once unlocked"
    );
    assert_eq!(
        first_cand(&sess, "b"),
        "delta",
        "retrying pending locked runtime folder must NOT wipe new words in active runtime"
    );
    println!("[PROOF] M3c locked runtime retried cleanly, new active word preserved, migration userdbs wiped");
}

/// Proof 1.4: Key latency, startup time with 20 waiting parts, and 0 wakeups at rest.
#[test]
fn perf_wakeups_and_zero_rest_wakeups() {
    if run_in_child("perf_wakeups_and_zero_rest_wakeups") {
        return;
    }
    let tmp = TempDir::new("p14");
    let user = tmp.path().join("user");
    let shared = tmp.path().join("shared");
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    {
        let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
        rt.init().unwrap();
        let sess = rt.create_session().unwrap();
        commit_candidate(&sess, "a", "beta");
        drop(sess);
        rt.shutdown().unwrap();
    }

    let mut parts = Vec::new();
    for p in 0..20 {
        let mut s = String::from(
            "# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t500\n#@/user_id\tkeytao-cloud\n# no comment\n",
        );
        for i in 0..250 {
            s.push_str(&format!("a \tword_{p}_{i}\tc=2 d=1 t=500\n"));
        }
        parts.push(s);
    }
    memory_mailbox::write_import_parts(&user, KEY, &parts).unwrap();

    let start_t0 = Instant::now();
    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
    rt.set_memory_idle_ms(30);
    rt.set_memory_snapshot_interval_ms(0);
    rt.init_without_deploy().unwrap();
    let sess = rt.create_session().unwrap();
    let start_ms = start_t0.elapsed().as_secs_f64() * 1000.0;

    let parts_right_after_start = memory_mailbox::list_import_parts(&user, KEY).len();

    let rt_bg = rt.clone();
    let bg = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(45));
        rt_bg.memory_idle_step();
    });
    let mut key_latencies_ms = Vec::new();
    for _ in 0..20 {
        let t0 = Instant::now();
        let _ = sess.process_keys_result(&[(b'a' as u32, 0)]);
        let _ = sess.process_keys_result(&[(0xff1b, 0)]);
        key_latencies_ms.push(t0.elapsed().as_secs_f64() * 1000.0);
        std::thread::sleep(Duration::from_millis(5));
    }
    bg.join().unwrap();
    let max_key_ms = key_latencies_ms.iter().cloned().fold(0.0f64, f64::max);

    std::thread::sleep(Duration::from_millis(60));
    rt.memory_idle_step();
    let parts_after_idle = memory_mailbox::list_import_parts(&user, KEY).len();

    std::thread::sleep(Duration::from_millis(80));
    let w0 = ImeRuntime::memory_timer_wakeups();
    std::thread::sleep(Duration::from_millis(500));
    let w1 = ImeRuntime::memory_timer_wakeups();

    println!(
        "[PROOF] P1.4 start_ms={start_ms:.2} parts_after_start={parts_right_after_start} parts_after_idle={parts_after_idle} max_key_ms={max_key_ms:.2} wakeups_at_rest={}",
        w1 - w0
    );
    assert_eq!(parts_right_after_start, 20);
    assert_eq!(parts_after_idle, 0);
    assert_eq!(w1 - w0, 0, "zero wakeups at rest");
}

/// Proof 1.5: Chinese paths in scratch export/merge and IME import.
#[test]
fn chinese_paths_scratch_and_import() {
    if run_in_child("chinese_paths_scratch_and_import") {
        return;
    }
    let tmp = TempDir::new("中文路径");
    let user = tmp.path().join("测试用户").join("键道记忆");
    let shared = tmp.path().join("共享目录");
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    {
        let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
        rt.set_memory_idle_ms(10);
        rt.set_memory_snapshot_interval_ms(0);
        rt.init().unwrap();
        let sess = rt.create_session().unwrap();
        commit_candidate(&sess, "a", "beta");
        std::thread::sleep(Duration::from_millis(25));
        rt.memory_idle_step();
        assert!(memory_mailbox::read_snapshot_meta(&user, KEY).is_some());
        drop(sess);
        rt.shutdown().unwrap();
    }

    let scratch = memory_mailbox::new_scratch_dir(&user).unwrap();
    let snap = memory_mailbox::snapshot_dir(&user, KEY);
    let mut saw_beta = false;
    let res = export_and_merge_user_dicts_in_scratch(
        &user,
        &shared,
        Some(&snap),
        &scratch,
        |out_before, in_dir| {
            let txt = std::fs::read_to_string(out_before.join("mem_dict.userdb.txt")).unwrap();
            saw_beta = txt.contains("beta");
            std::fs::write(
                in_dir.join("mem_dict.userdb.txt"),
                "# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t20\n#@/user_id\tkeytao-cloud\n# no comment\nb \tdelta\tc=5 d=5 t=20\n",
            )
            .unwrap();
            Ok(true)
        },
    );
    let after_txt =
        std::fs::read_to_string(scratch.join("out_after/mem_dict.userdb.txt")).unwrap_or_default();
    let _ = std::fs::remove_dir_all(&scratch);
    assert!(res.is_ok() && saw_beta && after_txt.contains("delta"));

    // Also exercise IME-side `import_user_dict_part_in_ime` under the same Chinese path.
    let import_part = "# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t40\n#@/user_id\tkeytao-cloud\n# no comment\nb \tdelta\tc=10 d=10 t=40\n";
    memory_mailbox::write_import_parts(&user, KEY, &[import_part.to_owned()]).unwrap();
    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
    rt.set_memory_idle_ms(10);
    rt.set_memory_snapshot_interval_ms(0);
    rt.init_without_deploy().unwrap();
    let sess = rt.create_session().unwrap();
    std::thread::sleep(Duration::from_millis(25));
    rt.memory_idle_step();
    assert!(
        memory_mailbox::list_import_parts(&user, KEY).is_empty(),
        "IME import part under Chinese path must be consumed"
    );
    assert_eq!(first_cand(&sess, "b"), "delta");
    drop(sess);
    rt.shutdown().unwrap();
}

/// R2-M1 (turned-round Proof 1A): Clear while composing does not run mid-composition,
/// executes before the next word's first key (even within `idle_ms`), and clear between
/// words (within `idle_ms`) also executes before the next key without wiping post-clear words.
#[test]
fn r2_m1_clear_while_composing_and_between_words() {
    if run_in_child("r2_m1_clear_while_composing_and_between_words") {
        return;
    }
    let tmp = TempDir::new("r2-m1");
    let (user, shared) = (tmp.path().join("user"), tmp.path().join("shared"));
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
    rt.set_memory_idle_ms(600);
    rt.set_memory_snapshot_interval_ms(0);
    rt.init().unwrap();
    let sess = rt.create_session().unwrap();

    // Seed old word "beta" for "a".
    for _ in 0..4 {
        commit_candidate(&sess, "a", "beta");
    }
    assert_eq!(first_cand(&sess, "a"), "beta");

    // Subcase 1: Clear while composing.
    let _ = sess.process_keys_result(&[(b'c' as u32, 0)]).unwrap();
    memory_mailbox::request_clear(&user).unwrap();
    // Key inside an active composition must not run the file check / clear.
    let _ = sess.process_keys_result(&[(b'a' as u32, 0)]).unwrap();
    assert!(
        memory_mailbox::clear_exists(&user),
        "keys inside a composition must not execute clear"
    );
    // Cancel composing (Escape), then immediately start the next word within idle_ms.
    std::thread::sleep(Duration::from_millis(80));
    let _ = sess.process_keys_result(&[(0xff1b, 0)]);
    std::thread::sleep(Duration::from_millis(80));
    assert_eq!(
        first_cand(&sess, "a"),
        "alpha",
        "waiting clear must run before the first key of the next word"
    );
    assert!(!memory_mailbox::clear_exists(&user));
    for _ in 0..4 {
        commit_candidate(&sess, "b", "delta");
    }
    assert_eq!(first_cand(&sess, "b"), "delta");
    std::thread::sleep(Duration::from_millis(850));
    assert_eq!(first_cand(&sess, "a"), "alpha");
    assert_eq!(
        first_cand(&sess, "b"),
        "delta",
        "post-clear word must survive idle"
    );

    // Subcase 2: Clear between words (not composing, still within idle_ms).
    for _ in 0..4 {
        commit_candidate(&sess, "a", "beta");
    }
    assert_eq!(first_cand(&sess, "a"), "beta");
    std::thread::sleep(Duration::from_millis(80));
    memory_mailbox::request_clear(&user).unwrap();
    std::thread::sleep(Duration::from_millis(80));
    assert_eq!(first_cand(&sess, "a"), "alpha");
    for _ in 0..4 {
        commit_candidate(&sess, "b", "delta");
    }
    std::thread::sleep(Duration::from_millis(850));
    assert_eq!(first_cand(&sess, "a"), "alpha");
    assert_eq!(first_cand(&sess, "b"), "delta");

    drop(sess);
    let _ = rt.shutdown();
}

/// R2-M5 (turned-round Proof 1C): Active folder in `clear-pending` is cleared under the
/// lock and removed; missing folders leave the list; unopenable folders stay without
/// rewriting `clear-pending` or keeping the idle timer awake, and clear once accessible.
#[test]
fn r2_m5_clear_pending_active_missing_and_unopenable() {
    if run_in_child("r2_m5_clear_pending_active_missing_and_unopenable") {
        return;
    }
    let tmp = TempDir::new("r2-m5");
    let (user, shared) = (tmp.path().join("user"), tmp.path().join("shared"));
    write_rime_fixture(&user, &shared);
    memory_mailbox::set_enabled(&user, true).unwrap();

    let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy().as_ref()).with_ime_host();
    rt.set_memory_idle_ms(80);
    rt.set_memory_snapshot_interval_ms(0);
    rt.init().unwrap();
    let sess = rt.create_session().unwrap();

    // 1. Active folder + nonexistent folder in clear-pending: both cleared/removed on idle.
    for _ in 0..4 {
        commit_candidate(&sess, "a", "beta");
    }
    assert_eq!(first_cand(&sess, "a"), "beta");
    let missing_dir = user.join("runtime").join("gone_pkg");
    memory_mailbox::write_pending_clear_dirs(&user, &[user.clone(), missing_dir]).unwrap();
    std::thread::sleep(Duration::from_millis(120));
    rt.memory_idle_step();
    assert!(
        memory_mailbox::read_pending_clear_dirs(&user).is_empty(),
        "active folder and missing folder must both leave clear-pending"
    );
    assert_eq!(
        first_cand(&sess, "a"),
        "alpha",
        "active folder in clear-pending must be cleared under lock"
    );

    // 2. Unopenable secondary folder stays without rewriting the file or waking timer at rest.
    #[cfg(unix)]
    {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        let bad_dir = user.join("runtime").join("unopenable_pkg");
        std::fs::create_dir_all(&bad_dir).unwrap();
        std::fs::set_permissions(&bad_dir, std::fs::Permissions::from_mode(0o000)).unwrap();

        memory_mailbox::write_pending_clear_dirs(&user, &[bad_dir.clone()]).unwrap();
        std::thread::sleep(Duration::from_millis(120));
        rt.memory_idle_step();
        let pending_path = memory_mailbox::mailbox_root(&user).join("clear-pending");
        let meta_before = std::fs::metadata(&pending_path).unwrap();
        assert_eq!(memory_mailbox::read_pending_clear_dirs(&user).len(), 1);

        for _ in 0..4 {
            rt.memory_idle_step();
        }
        let meta_after = std::fs::metadata(&pending_path).unwrap();
        assert_eq!(
            meta_before.ino(),
            meta_after.ino(),
            "unchanged clear-pending must not be rewritten"
        );
        assert_eq!(meta_before.modified().ok(), meta_after.modified().ok());

        // Idle timer stays asleep at rest despite the pending entry.
        std::thread::sleep(Duration::from_millis(120));
        let w0 = ImeRuntime::memory_timer_wakeups();
        std::thread::sleep(Duration::from_millis(300));
        let w1 = ImeRuntime::memory_timer_wakeups();
        assert_eq!(w1 - w0, 0, "clear-pending must never keep idle timer awake");

        // Once accessible again, next idle step clears it and removes clear-pending.
        std::fs::set_permissions(&bad_dir, std::fs::Permissions::from_mode(0o700)).unwrap();
        rt.memory_idle_step();
        assert!(memory_mailbox::read_pending_clear_dirs(&user).is_empty());
        assert!(!memory_mailbox::has_pending_clear_dirs(&user));
    }

    drop(sess);
    let _ = rt.shutdown();
}
