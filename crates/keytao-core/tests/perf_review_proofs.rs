//! Review proofs for perf/ime-core.
//!
//! librime is a process-wide singleton, so every test holds [`engine`].

#![cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]

use keytao_core::{ImeRuntime, InputContextPolicy, RIME_RELEASE_MASK};
use std::fs;
use std::path::{Path, PathBuf};
#[cfg(unix)]
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const XK_BACKSPACE: u32 = 0xff08;
const XK_F4: u32 = 0xffc1;
const XK_SPACE: u32 = 0x0020;

fn scratch_dir(tag: &str) -> PathBuf {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!(
        "keytao-review-proof-{tag}-{}-{nanos}-{seq}",
        std::process::id()
    ));
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn engine() -> MutexGuard<'static, ()> {
    static ENGINE: Mutex<()> = Mutex::new(());
    ENGINE.lock().unwrap_or_else(PoisonError::into_inner)
}

struct TempDir(PathBuf);
impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn simple_schema_yaml(id: &str) -> String {
    format!(
        concat!(
            "schema:\n",
            "  schema_id: {id}\n",
            "  name: {id}\n",
            "  version: \"1\"\n",
            "switches:\n",
            "  - name: ascii_mode\n",
            "    reset: 0\n",
            "    states: [中文, 西文]\n",
            "engine:\n",
            "  processors:\n",
            "    - ascii_composer\n",
            "    - speller\n",
            "    - selector\n",
            "    - express_editor\n",
            "  segmentors:\n",
            "    - ascii_segmentor\n",
            "    - abc_segmentor\n",
            "    - fallback_segmentor\n",
            "  translators:\n",
            "    - table_translator\n",
            "speller:\n",
            "  alphabet: 'abcdefghijklmnopqrstuvwxyz'\n",
            "ascii_composer:\n",
            "  switch_key:\n",
            "    Caps_Lock: noop\n",
            "    Shift_L: noop\n",
            "    Shift_R: noop\n",
            "    Control_L: noop\n",
            "    Control_R: noop\n",
            "translator:\n",
            "  dictionary: {id}\n",
            "  enable_user_dict: false\n",
        ),
        id = id
    )
}

fn write_basic_default(dir: &Path, schemas: &[&str]) {
    let mut list = String::new();
    for s in schemas {
        list.push_str(&format!("  - schema: {s}\n"));
    }
    fs::write(
        dir.join("default.yaml"),
        format!(
            "config_version: \"1\"\nschema_list:\n{list}switcher:\n  caption: '〔方案选单〕'\n  hotkeys:\n    - F4\n  save_options:\n    - full_shape\n    - ascii_punct\nmenu:\n  page_size: 6\n"
        ),
    )
    .unwrap();
    fs::write(
        dir.join("default.custom.yaml"),
        format!("patch:\n  schema_list:\n{list}"),
    )
    .unwrap();
}

fn write_lua_state_fixture(dir: &Path) {
    write_basic_default(dir, &["keytao_lua_leak"]);
    fs::write(
        dir.join("keytao_lua_leak.schema.yaml"),
        concat!(
            "schema:\n",
            "  schema_id: keytao_lua_leak\n",
            "  name: Lua Leak Test\n",
            "  version: \"1\"\n",
            "switches:\n",
            "  - name: ascii_mode\n",
            "    reset: 0\n",
            "    states: [中文, 西文]\n",
            "engine:\n",
            "  processors:\n",
            "    - ascii_composer\n",
            "    - lua_processor@leak_proc\n",
            "    - speller\n",
            "    - selector\n",
            "    - express_editor\n",
            "  segmentors:\n",
            "    - ascii_segmentor\n",
            "    - abc_segmentor\n",
            "    - fallback_segmentor\n",
            "  translators:\n",
            "    - lua_translator@leak_trans\n",
            "    - table_translator\n",
            "speller:\n",
            "  alphabet: 'abcdefghijklmnopqrstuvwxyz'\n",
            "ascii_composer:\n",
            "  switch_key:\n",
            "    Caps_Lock: noop\n",
            "    Shift_L: noop\n",
            "    Shift_R: noop\n",
            "    Control_L: noop\n",
            "    Control_R: noop\n",
            "translator:\n",
            "  dictionary: keytao_lua_leak\n",
            "  enable_user_dict: false\n",
        ),
    )
    .unwrap();
    fs::write(
        dir.join("keytao_lua_leak.dict.yaml"),
        "---\nname: keytao_lua_leak\nversion: \"1\"\nsort: by_weight\n...\n\
         私密\tsm\t500\n\
         公开\tgk\t500\n",
    )
    .unwrap();
    fs::write(
        dir.join("rime.lua"),
        r#"
local proc = {}
function proc.init(env)
    env.calls = 0
end
function proc.func(key, env)
    if key:release() then return 2 end
    local ctx = env.engine.context
    local ch = key.keycode
    if ch == string.byte('q') then
        ctx:set_option("lua_custom_flag", true)
        ctx:set_option("_lua_transient", true)
        return 1
    end
    if ch == string.byte('w') then
        ctx:set_property("field_secret_prop", "secret_from_field_a")
        return 1
    end
    if ch == string.byte('e') then
        env.calls = (env.calls or 0) + 1
        return 1
    end
    return 2
end
leak_proc = proc

local trans = {}
function trans.init(env)
    env.seen = 0
end
function trans.func(input, seg, env)
    local ctx = env.engine.context
    if input == "zopt" then
        local a = ctx:get_option("lua_custom_flag") and "1" or "0"
        local b = ctx:get_option("_lua_transient") and "1" or "0"
        yield(Candidate("probe", seg.start, seg._end, "OPT:" .. a .. ":" .. b, ""))
    elseif input == "zprop" then
        local p = ctx:get_property("field_secret_prop") or ""
        yield(Candidate("probe", seg.start, seg._end, "PROP:" .. p, ""))
    elseif input == "zhist" then
        local last = ctx.commit_history:back()
        local txt = last and last.text or ""
        yield(Candidate("probe", seg.start, seg._end, "HIST:" .. txt, ""))
    elseif input == "zcnt" then
        env.seen = env.seen + 1
        yield(Candidate("probe", seg.start, seg._end, "ENV:" .. tostring(env.seen), ""))
    end
end
leak_trans = trans
"#,
    )
    .unwrap();
}

fn type_ascii(session: &keytao_core::ImeRuntimeSession, s: &str) -> keytao_core::ImeState {
    let mut last = session.state();
    for b in s.bytes() {
        last = session.process_key_result(b as u32, 0).unwrap().state;
    }
    last
}

#[test]
fn proof_1_1_switcher_open_across_field_switch_does_not_break_recycled_session() {
    let _engine = engine();
    let dir = TempDir(scratch_dir("switcher-leak"));
    write_basic_default(&dir.0, &["keytao_alpha", "keytao_beta"]);
    for (id, word) in [("keytao_alpha", "甲"), ("keytao_beta", "乙")] {
        fs::write(dir.0.join(format!("{id}.schema.yaml")), simple_schema_yaml(id)).unwrap();
        fs::write(
            dir.0.join(format!("{id}.dict.yaml")),
            format!("---\nname: {id}\nversion: \"1\"\nsort: by_weight\n...\n{word}\ta\t500\n"),
        )
        .unwrap();
    }

    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::clear_warm_caches_for_test();
    let runtime = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    runtime.init().expect("init");

    let s1 = runtime.create_session().expect("session 1");
    let f4 = s1.process_key_result(XK_F4, 0).expect("press F4");
    assert_eq!(f4.state.schema_id, ".default", "F4 should open switcher");
    drop(s1);

    let s2 = runtime
        .create_session()
        .expect("create_session after dropping session with switcher open");
    let st = s2.state();
    let typed = s2.process_key_result(b'a' as u32, 0).expect("type 'a' in field B");
    drop(s2);
    let _ = runtime.shutdown();

    assert_ne!(
        st.schema_id, ".default",
        "Fault 1.1: recycled session stayed stuck in switcher (.default)"
    );
    assert!(
        typed.state.candidates.iter().any(|c| c.text == "甲"),
        "Fault 1.1: recycled session did not produce normal schema candidate '甲', got: {:?}",
        typed.state
    );
}

#[test]
fn proof_1_2_lua_option_does_not_leak_across_recycled_sessions() {
    let _engine = engine();
    let dir = TempDir(scratch_dir("lua-opt-leak"));
    write_lua_state_fixture(&dir.0);

    ImeRuntime::set_warm_pool_enabled_for_test(false);
    ImeRuntime::clear_warm_caches_for_test();
    let rt_base = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt_base.init().expect("init baseline");
    let b1 = rt_base.create_session().unwrap();
    b1.process_key_result(b'q' as u32, 0).unwrap();
    drop(b1);
    let b2 = rt_base.create_session().unwrap();
    let base_out = type_ascii(&b2, "zopt");
    let base_cand = base_out.candidates.first().map(|c| c.text.clone());
    drop(b2);
    rt_base.shutdown().unwrap();
    assert_eq!(base_cand.as_deref(), Some("OPT:0:0"));

    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::clear_warm_caches_for_test();
    let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt.init().expect("init pooled");
    let s1 = rt.create_session().unwrap();
    s1.process_key_result(b'q' as u32, 0).unwrap();
    drop(s1);
    let s2 = rt.create_session().unwrap();
    let opt_out = type_ascii(&s2, "zopt");
    let pooled_cand = opt_out.candidates.first().map(|c| c.text.clone());
    drop(s2);
    rt.shutdown().unwrap();

    assert_eq!(
        pooled_cand, base_cand,
        "Fault 1.2: Lua non-switch/transient options leaked across session"
    );
}

#[test]
fn proof_1_3_lua_property_does_not_leak_across_recycled_sessions() {
    let _engine = engine();
    let dir = TempDir(scratch_dir("lua-prop-leak"));
    write_lua_state_fixture(&dir.0);

    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::clear_warm_caches_for_test();
    let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt.init().expect("init");
    let s1 = rt.create_session().unwrap();
    s1.process_key_result(b'w' as u32, 0).unwrap();
    drop(s1);
    let s2 = rt.create_session().unwrap();
    let out = type_ascii(&s2, "zprop");
    let cand = out.candidates.first().map(|c| c.text.clone());
    drop(s2);
    rt.shutdown().unwrap();

    assert_eq!(
        cand.as_deref(),
        Some("PROP:"),
        "Fault 1.3: context property leaked across session"
    );
}

#[test]
fn proof_1_4_commit_history_does_not_leak_from_private_field_to_next_field() {
    let _engine = engine();
    let dir = TempDir(scratch_dir("commit-hist-leak"));
    write_lua_state_fixture(&dir.0);

    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::clear_warm_caches_for_test();
    let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt.init().expect("init");

    let s1 = rt.create_session().unwrap();
    s1.set_input_policy(InputContextPolicy::private());
    type_ascii(&s1, "sm");
    let committed = s1.process_key_result(XK_SPACE, 0).unwrap().state.committed;
    assert_eq!(committed.as_deref(), Some("私密"));
    drop(s1);

    let s2 = rt.create_session().unwrap();
    let out = type_ascii(&s2, "zhist");
    let cand = out.candidates.first().map(|c| c.text.clone());
    drop(s2);
    rt.shutdown().unwrap();

    assert_eq!(
        cand.as_deref(),
        Some("HIST:"),
        "Fault 1.4: commit_history from previous (private) field leaked into next field"
    );
}

#[test]
fn proof_1_5_lua_env_table_does_not_leak_across_recycled_sessions() {
    let _engine = engine();
    let dir = TempDir(scratch_dir("lua-env-leak"));
    write_lua_state_fixture(&dir.0);

    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::clear_warm_caches_for_test();
    let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt.init().expect("init");

    let s1 = rt.create_session().unwrap();
    let first = type_ascii(&s1, "zcnt").candidates.first().map(|c| c.text.clone());
    assert_eq!(first.as_deref(), Some("ENV:1"));
    drop(s1);

    let s2 = rt.create_session().unwrap();
    let second = type_ascii(&s2, "zcnt").candidates.first().map(|c| c.text.clone());
    drop(s2);
    rt.shutdown().unwrap();

    assert_eq!(
        second.as_deref(),
        Some("ENV:1"),
        "Fault 1.5: Lua env table state leaked from Field A into Field B"
    );
}

#[test]
fn proof_1_6_chord_composer_state_does_not_leak_across_recycled_sessions() {
    let _engine = engine();
    let dir = TempDir(scratch_dir("chord-leak"));
    write_basic_default(&dir.0, &["keytao-bj"]);
    let fixture_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/chord");
    fs::copy(fixture_dir.join("keytao-bj.schema.yaml"), dir.0.join("keytao-bj.schema.yaml")).unwrap();
    fs::copy(fixture_dir.join("keytao-bj.dict.yaml"), dir.0.join("keytao-bj.dict.yaml")).unwrap();

    ImeRuntime::set_warm_pool_enabled_for_test(false);
    ImeRuntime::clear_warm_caches_for_test();
    let rt_base = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt_base.init().unwrap();
    let b1 = rt_base.create_session().unwrap();
    b1.process_key_result(b'd' as u32, 0).unwrap();
    drop(b1);
    let b2 = rt_base.create_session().unwrap();
    b2.process_key_result(b'k' as u32, 0).unwrap();
    let base_finished = b2.process_key_result(b'k' as u32, RIME_RELEASE_MASK).unwrap().state;
    drop(b2);
    rt_base.shutdown().unwrap();

    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::clear_warm_caches_for_test();
    let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt.init().unwrap();
    let s1 = rt.create_session().unwrap();
    s1.process_key_result(b'd' as u32, 0).unwrap();
    drop(s1);
    let s2 = rt.create_session().unwrap();
    s2.process_key_result(b'k' as u32, 0).unwrap();
    let pooled_finished = s2.process_key_result(b'k' as u32, RIME_RELEASE_MASK).unwrap().state;
    drop(s2);
    rt.shutdown().unwrap();

    assert_eq!(
        pooled_finished.preedit, base_finished.preedit,
        "Fault 1.6: ChordComposer leaked pressed key 'd' from Field A into Field B (base={:?}, pooled={:?})",
        base_finished.preedit, pooled_finished.preedit
    );
}

fn write_userdict_fixture(dir: &Path) {
    write_basic_default(dir, &["keytao_ud_test"]);
    fs::write(
        dir.join("keytao_ud_test.schema.yaml"),
        concat!(
            "schema:\n",
            "  schema_id: keytao_ud_test\n",
            "  name: UD Test\n",
            "  version: \"1\"\n",
            "switches:\n",
            "  - name: ascii_mode\n",
            "    reset: 0\n",
            "    states: [中文, 西文]\n",
            "engine:\n",
            "  processors:\n",
            "    - ascii_composer\n",
            "    - speller\n",
            "    - selector\n",
            "    - express_editor\n",
            "  segmentors:\n",
            "    - ascii_segmentor\n",
            "    - abc_segmentor\n",
            "    - fallback_segmentor\n",
            "  translators:\n",
            "    - script_translator\n",
            "speller:\n",
            "  alphabet: 'abcdefghijklmnopqrstuvwxyz'\n",
            "ascii_composer:\n",
            "  switch_key:\n",
            "    Caps_Lock: noop\n",
            "    Shift_L: noop\n",
            "    Shift_R: noop\n",
            "    Control_L: noop\n",
            "    Control_R: noop\n",
            "translator:\n",
            "  dictionary: keytao_ud_test\n",
            "  enable_user_dict: true\n",
            "  enable_sentence: true\n",
        ),
    )
    .unwrap();
    fs::write(
        dir.join("keytao_ud_test.dict.yaml"),
        "---\nname: keytao_ud_test\nversion: \"1\"\nsort: by_weight\n...\n\
         测\tce\t100\n\
         侧\tce\t200\n\
         试\tshi\t100\n\
         是\tshi\t200\n\
         侧是\tce shi\t500\n\
         测试\tce shi\t10\n",
    )
    .unwrap();
}

#[test]
fn proof_2_1a_backspace_in_next_field_does_not_revert_previous_fields_learned_word() {
    let _engine = engine();
    fn run_case(pool_enabled: bool) -> Vec<String> {
        let dir = TempDir(scratch_dir(if pool_enabled { "ud-bksp-pool" } else { "ud-bksp-base" }));
        write_userdict_fixture(&dir.0);

        ImeRuntime::set_warm_pool_enabled_for_test(pool_enabled);
        ImeRuntime::clear_warm_caches_for_test();
        let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
        rt.init().unwrap();

        let s1 = rt.create_session().unwrap();
        let st = type_ascii(&s1, "ceshi");
        let idx = st
            .candidates
            .iter()
            .position(|c| c.text == "测试")
            .expect("candidate '测试' must exist");
        let committed = s1.select_candidate_on_page(idx).unwrap().committed;
        assert_eq!(committed.as_deref(), Some("测试"));
        drop(s1);

        let s2 = rt.create_session().unwrap();
        let _ = s2.process_key_result(XK_BACKSPACE, 0).unwrap();
        let after = type_ascii(&s2, "ceshi");
        let cands: Vec<String> = after.candidates.iter().map(|c| c.text.clone()).collect();
        drop(s2);
        rt.shutdown().unwrap();
        cands
    }

    let base_cands = run_case(false);
    let pool_cands = run_case(true);
    assert_eq!(
        base_cands.first().map(String::as_str),
        Some("测试"),
        "Baseline sanity check: '测试' must be promoted to #1 (got {base_cands:?})"
    );
    assert_eq!(
        pool_cands, base_cands,
        "Fault 2.1a: Backspace in Field B reverted Field A's learned word! base={base_cands:?}, pool={pool_cands:?}"
    );
}

#[cfg(unix)]
#[test]
fn proof_2_1b_process_exit_after_leaving_field_preserves_learned_word() {
    let _engine = engine();
    if let Ok(child_dir) = std::env::var("KEYTAO_PROOF_CHILD_DIR") {
        let pool_enabled = std::env::var("KEYTAO_PROOF_CHILD_POOL").as_deref() == Ok("1");
        let dir = PathBuf::from(child_dir);
        ImeRuntime::set_warm_pool_enabled_for_test(pool_enabled);
        ImeRuntime::clear_warm_caches_for_test();
        let rt = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned()).with_ime_host();
        rt.init_without_deploy().unwrap();
        let s1 = rt.create_session().unwrap();
        let st = type_ascii(&s1, "ceshi");
        let idx = st.candidates.iter().position(|c| c.text == "测试").unwrap();
        let committed = s1.select_candidate_on_page(idx).unwrap().committed;
        assert_eq!(committed.as_deref(), Some("测试"));
        drop(s1);
        unsafe { libc::_exit(0) };
    }

    fn run_crash_case(pool_enabled: bool) -> Vec<String> {
        let dir = TempDir(scratch_dir(if pool_enabled { "ud-kill-pool" } else { "ud-kill-base" }));
        write_userdict_fixture(&dir.0);
        ImeRuntime::set_warm_pool_enabled_for_test(false);
        let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
        rt.init().unwrap();
        rt.shutdown().unwrap();

        let exe = std::env::current_exe().unwrap();
        let status = Command::new(exe)
            .arg("--exact")
            .arg("proof_2_1b_process_exit_after_leaving_field_preserves_learned_word")
            .arg("--nocapture")
            .env("KEYTAO_PROOF_CHILD_DIR", &dir.0)
            .env("KEYTAO_PROOF_CHILD_POOL", if pool_enabled { "1" } else { "0" })
            .status()
            .expect("spawn child");
        assert!(status.success(), "child exited with {status:?}");

        ImeRuntime::set_warm_pool_enabled_for_test(false);
        let rt2 = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
        rt2.init_without_deploy().unwrap();
        let s2 = rt2.create_session().unwrap();
        let after = type_ascii(&s2, "ceshi");
        let cands: Vec<String> = after.candidates.iter().map(|c| c.text.clone()).collect();
        drop(s2);
        rt2.shutdown().unwrap();
        cands
    }

    let base_cands = run_crash_case(false);
    let pool_cands = run_crash_case(true);
    assert_eq!(
        base_cands.first().map(String::as_str),
        Some("测试"),
        "Baseline sanity: unpooled session drop must persist learned word before _exit (got {base_cands:?})"
    );
    assert_eq!(
        pool_cands.first().map(String::as_str),
        Some("测试"),
        "Fault 2.1b: learned word was LOST on abrupt exit after Field A ended! base={base_cands:?}, pool={pool_cands:?}"
    );
}

#[cfg(unix)]
#[test]
fn proof_2_2_idle_process_releases_userdb_lock_after_all_sessions_dropped() {
    let _engine = engine();
    fn lock_free_from_other_process(lock_file: &Path) -> bool {
        let script = r#"
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR)
try:
    fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    sys.exit(0)
except BlockingIOError:
    sys.exit(2)
"#;
        let status = Command::new("python3")
            .arg("-c")
            .arg(script)
            .arg(lock_file)
            .status()
            .expect("run python3 lock probe");
        status.success()
    }

    fn run_lock_case(pool_enabled: bool) -> bool {
        let dir = TempDir(scratch_dir(if pool_enabled { "ud-lock-pool" } else { "ud-lock-base" }));
        write_userdict_fixture(&dir.0);

        ImeRuntime::set_warm_pool_enabled_for_test(pool_enabled);
        ImeRuntime::clear_warm_caches_for_test();
        let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
        rt.init().unwrap();

        let s1 = rt.create_session().unwrap();
        type_ascii(&s1, "ceshi");
        let _ = s1.process_key_result(XK_SPACE, 0).unwrap();
        drop(s1);

        let lock_file = dir.0.join("keytao_ud_test.userdb").join("LOCK");
        assert!(lock_file.exists(), "expected LevelDB LOCK file at {}", lock_file.display());
        let unlocked = lock_free_from_other_process(&lock_file);
        rt.shutdown().unwrap();
        unlocked
    }

    let base_unlocked = run_lock_case(false);
    let pool_unlocked = run_lock_case(true);
    assert!(
        base_unlocked,
        "Baseline sanity: unpooled runtime releases userdb LOCK when all sessions drop"
    );
    assert!(
        pool_unlocked,
        "Fault 2.2: userdb/LOCK stayed exclusively locked while idle (0 active sessions)"
    );
}

#[test]
fn proof_3_1_cached_session_config_notices_same_mtime_same_size_hotkey_edit() {
    let _engine = engine();
    let dir = TempDir(scratch_dir("cfg-stale"));
    write_basic_default(&dir.0, &["keytao_alpha"]);
    fs::write(dir.0.join("keytao_alpha.schema.yaml"), simple_schema_yaml("keytao_alpha")).unwrap();
    fs::write(
        dir.0.join("keytao_alpha.dict.yaml"),
        "---\nname: keytao_alpha\nversion: \"1\"\nsort: by_weight\n...\n甲\ta\t500\n",
    )
    .unwrap();

    let settings_path = dir.0.join("keytao-ime.json");
    let v1 = br#"{"englishSwitchKey":"shift_l"}"#;
    let v2 = br#"{"englishSwitchKey":"shift_r"}"#;
    assert_eq!(v1.len(), v2.len());
    fs::write(&settings_path, v1).unwrap();

    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::clear_warm_caches_for_test();
    let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt.init().unwrap();

    let s1 = rt.create_session().unwrap();
    let (_, _, loads_before) = rt.warm_pool_stats_for_test();
    assert_eq!(loads_before, 1);
    drop(s1);

    let meta = fs::metadata(&settings_path).unwrap();
    let orig_mtime = meta.modified().unwrap();
    fs::write(&settings_path, v2).unwrap();
    let file = fs::OpenOptions::new().write(true).open(&settings_path).unwrap();
    file.set_modified(orig_mtime).unwrap();
    drop(file);

    let s2 = rt.create_session().unwrap();
    let (_, _, loads_after) = rt.warm_pool_stats_for_test();
    drop(s2);
    rt.shutdown().unwrap();

    assert!(
        loads_after > loads_before,
        "Fault 3.1: CachedSessionConfig returned stale keytao-ime.json after same-mtime same-size edit (loads stayed {loads_after})"
    );
}

#[test]
fn proof_3_2_validated_compiled_schema_cache_detects_deleted_schema_without_finalize() {
    let _engine = engine();
    let dir = TempDir(scratch_dir("validated-schema"));
    write_basic_default(&dir.0, &["keytao_alpha"]);
    fs::write(dir.0.join("keytao_alpha.schema.yaml"), simple_schema_yaml("keytao_alpha")).unwrap();
    fs::write(
        dir.0.join("keytao_alpha.dict.yaml"),
        "---\nname: keytao_alpha\nversion: \"1\"\nsort: by_weight\n...\n甲\ta\t500\n",
    )
    .unwrap();

    ImeRuntime::set_warm_pool_enabled_for_test(false);
    let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt.init().unwrap();
    let s1 = rt.create_session().unwrap();

    let compiled = dir.0.join("build").join("keytao_alpha.schema.yaml");
    assert!(compiled.exists());
    fs::remove_file(&compiled).unwrap();

    let s2 = rt.create_session();
    drop(s1);
    let ok = s2.is_ok();
    drop(s2);
    rt.shutdown().unwrap();

    assert!(
        !ok,
        "Fault 3.2: VALIDATED_COMPILED_SCHEMAS skipped require_compiled_schema after build/keytao_alpha.schema.yaml was deleted"
    );
}

#[cfg(unix)]
#[test]
fn verify_4_1_500_field_switches_two_schemes_bounded_memory() {
    let _engine = engine();
    let dir = TempDir(scratch_dir("mem-500"));
    write_basic_default(&dir.0, &["keytao_alpha", "keytao_beta"]);
    for (id, word) in [("keytao_alpha", "甲"), ("keytao_beta", "乙")] {
        fs::write(dir.0.join(format!("{id}.schema.yaml")), simple_schema_yaml(id)).unwrap();
        fs::write(
            dir.0.join(format!("{id}.dict.yaml")),
            format!("---\nname: {id}\nversion: \"1\"\nsort: by_weight\n...\n{word}\ta\t500\n"),
        )
        .unwrap();
    }

    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::clear_warm_caches_for_test();
    let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt.init().unwrap();

    fn current_rss_kb() -> i64 {
        let mut usage: libc::rusage = unsafe { std::mem::zeroed() };
        unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut usage) };
        usage.ru_maxrss / 1024
    }

    for i in 0..10 {
        let s = rt.create_session().unwrap();
        let target = if i % 2 == 0 { "keytao_alpha" } else { "keytao_beta" };
        let _ = s.select_schema(target).unwrap();
        let _ = s.process_key_result(b'a' as u32, 0).unwrap();
        let _ = s.process_key_result(XK_SPACE, 0).unwrap();
        drop(s);
    }
    let rss_before = current_rss_kb();

    for i in 0..500 {
        let s = rt.create_session().unwrap();
        let target = if i % 2 == 0 { "keytao_alpha" } else { "keytao_beta" };
        let _ = s.select_schema(target).unwrap();
        let st = s.process_key_result(b'a' as u32, 0).unwrap().state;
        let expected = if i % 2 == 0 { "甲" } else { "乙" };
        assert_eq!(st.candidates.first().map(|c| c.text.as_str()), Some(expected));
        let _ = s.process_key_result(XK_SPACE, 0).unwrap();
        drop(s);
        let (pool_len, _, _) = rt.warm_pool_stats_for_test();
        assert!(pool_len <= 1, "spare session pool exceeded bound: {pool_len}");
    }
    let rss_after = current_rss_kb();
    let (pool_len, hits, cfg_loads) = rt.warm_pool_stats_for_test();
    rt.shutdown().unwrap();
    let delta_kb = rss_after - rss_before;
    println!(
        "500 field switches (2 schemes): rss_before={rss_before}KB rss_after={rss_after}KB delta={delta_kb}KB pool_len={pool_len} hits={hits} cfg_loads={cfg_loads}"
    );
    assert!(
        delta_kb < 32 * 1024,
        "RSS grew unexpectedly over 500 field switches: +{delta_kb} KB"
    );
}

#[cfg(unix)]
#[test]
fn proof_m4_spare_session_released_on_idle_timeout_and_sleep() {
    let _engine = engine();
    fn lock_free_from_other_process(lock_file: &Path) -> bool {
        let script = r#"
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDWR)
try:
    fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    sys.exit(0)
except BlockingIOError:
    sys.exit(2)
"#;
        Command::new("python3")
            .arg("-c")
            .arg(script)
            .arg(lock_file)
            .status()
            .expect("run python3 lock probe")
            .success()
    }

    let dir = TempDir(scratch_dir("spare-idle-sleep"));
    write_userdict_fixture(&dir.0);
    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::set_spare_fill_delay_for_test(Duration::ZERO);
    ImeRuntime::set_spare_idle_timeout_for_test(Duration::from_secs(300));
    ImeRuntime::clear_warm_caches_for_test();

    let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt.init().unwrap();

    // 1. Explicit release (sleep hook) immediately frees spare and userdb/LOCK.
    let s1 = rt.create_session().unwrap();
    type_ascii(&s1, "ceshi");
    let _ = s1.process_key_result(XK_SPACE, 0).unwrap();
    drop(s1);
    assert!(
        rt.wait_for_spare_session_for_test(Duration::from_secs(5)),
        "expected background spare session to be prepared"
    );
    let (pool_len, _, _) = rt.warm_pool_stats_for_test();
    assert_eq!(pool_len, 1);

    let lock_file = dir.0.join("keytao_ud_test.userdb").join("LOCK");
    assert!(lock_file.exists());
    rt.release_spare_session();
    let (after_sleep, _, _) = rt.warm_pool_stats_for_test();
    assert_eq!(after_sleep, 0, "release_spare_session must drop spare immediately");
    assert!(
        lock_free_from_other_process(&lock_file),
        "userdb/LOCK must be free immediately after sleep release"
    );

    // 2. Idle timeout automatically drops spare and releases userdb/LOCK.
    // Long enough that a busy machine still sees the spare before it goes.
    ImeRuntime::set_spare_idle_timeout_for_test(Duration::from_millis(1500));
    let s2 = rt.create_session().unwrap();
    drop(s2);
    assert!(
        rt.wait_for_spare_session_for_test(Duration::from_secs(5)),
        "expected background spare session after s2"
    );
    let deadline = Instant::now() + Duration::from_secs(8);
    while Instant::now() < deadline {
        let (len, _, _) = rt.warm_pool_stats_for_test();
        if len == 0 {
            break;
        }
        std::thread::sleep(Duration::from_millis(25));
    }
    let (after_idle, _, _) = rt.warm_pool_stats_for_test();
    assert_eq!(after_idle, 0, "spare session must be released after idle timeout");
    assert!(
        lock_free_from_other_process(&lock_file),
        "userdb/LOCK must be free after idle timeout drops spare session"
    );

    ImeRuntime::set_spare_idle_timeout_for_test(Duration::from_secs(300));
    ImeRuntime::set_spare_fill_delay_for_test(Duration::from_millis(120));
    rt.shutdown().unwrap();
}

#[test]
fn proof_m4_settings_change_discards_prepared_spare_session() {
    let _engine = engine();
    let dir = TempDir(scratch_dir("spare-settings-discard"));
    write_basic_default(&dir.0, &["keytao_alpha"]);
    fs::write(dir.0.join("keytao_alpha.schema.yaml"), simple_schema_yaml("keytao_alpha")).unwrap();
    fs::write(
        dir.0.join("keytao_alpha.dict.yaml"),
        "---\nname: keytao_alpha\nversion: \"1\"\nsort: by_weight\n...\n甲\ta\t500\n",
    )
    .unwrap();
    let settings_path = dir.0.join("keytao-ime.json");
    let v1 = br#"{"englishSwitchKey":"shift_l"}"#;
    let v2 = br#"{"englishSwitchKey":"shift_r"}"#;
    assert_eq!(v1.len(), v2.len());
    fs::write(&settings_path, v1).unwrap();

    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::set_spare_fill_delay_for_test(Duration::ZERO);
    ImeRuntime::clear_warm_caches_for_test();
    let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
    rt.init().unwrap();

    let s1 = rt.create_session().unwrap();
    drop(s1);
    assert!(
        rt.wait_for_spare_session_for_test(Duration::from_secs(5)),
        "spare session should be built after s1"
    );
    let (pool_before, hits_before, loads_before) = rt.warm_pool_stats_for_test();
    assert_eq!(pool_before, 1);
    assert_eq!(hits_before, 0);

    // Same-size, same-mtime edit of keytao-ime.json after spare was built.
    let orig_mtime = fs::metadata(&settings_path).unwrap().modified().unwrap();
    fs::write(&settings_path, v2).unwrap();
    let f = fs::OpenOptions::new().write(true).open(&settings_path).unwrap();
    f.set_modified(orig_mtime).unwrap();
    drop(f);

    let s2 = rt.create_session().unwrap();
    let (_, hits_after, loads_after) = rt.warm_pool_stats_for_test();
    drop(s2);
    ImeRuntime::set_spare_fill_delay_for_test(Duration::from_millis(120));
    rt.shutdown().unwrap();

    assert_eq!(
        hits_after, hits_before,
        "stale spare must be discarded when settings changed after it was made"
    );
    assert!(
        loads_after > loads_before,
        "session config must reload after settings change"
    );
}

#[test]
fn proof_m4_spare_matches_fresh_across_keytao_rime_ice_wanxiang_schemas() {
    let _engine = engine();
    #[derive(Debug, PartialEq, Eq)]
    struct StepSnap {
        accepted: bool,
        preedit: String,
        committed: Option<String>,
        candidates: Vec<(String, Option<String>)>,
        schema_id: String,
        ascii_mode: bool,
        page: usize,
    }
    let snap = |r: &keytao_core::KeyProcessResult| StepSnap {
        accepted: r.accepted,
        preedit: r.state.preedit.clone(),
        committed: r.state.committed.clone(),
        candidates: r
            .state
            .candidates
            .iter()
            .map(|c| (c.text.clone(), c.comment.clone()))
            .collect(),
        schema_id: r.state.schema_id.clone(),
        ascii_mode: r.state.ascii_mode,
        page: r.state.page,
    };

    // 1. KeyTao6-style: for_topup Lua + keytao-bj chord + options + history
    let setup_keytao = |dir: &Path| {
        let caps_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/caps_lock");
        let chord_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/chord");
        write_basic_default(dir, &["keytao-bj"]);
        fs::create_dir_all(dir.join("lua")).unwrap();
        fs::copy(caps_dir.join("for_topup.lua"), dir.join("lua/for_topup.lua")).unwrap();
        fs::copy(chord_dir.join("keytao-bj.schema.yaml"), dir.join("keytao-bj.schema.yaml")).unwrap();
        fs::copy(chord_dir.join("keytao-bj.dict.yaml"), dir.join("keytao-bj.dict.yaml")).unwrap();
        fs::write(dir.join("rime.lua"), "topup_processor = require('for_topup')\n").unwrap();
    };

    // 2. Rime-Ice-style: script_translator + enable_user_dict + sentence + Lua comment filter + history
    let setup_rime_ice = |dir: &Path| {
        write_basic_default(dir, &["keytao_rime_ice_style"]);
        fs::write(
            dir.join("keytao_rime_ice_style.schema.yaml"),
            concat!(
                "schema:\n",
                "  schema_id: keytao_rime_ice_style\n",
                "  name: Rime Ice Style\n",
                "  version: \"1\"\n",
                "switches:\n",
                "  - name: ascii_mode\n",
                "    reset: 0\n",
                "    states: [中文, 西文]\n",
                "  - name: full_shape\n",
                "    reset: 0\n",
                "    states: [半角, 全角]\n",
                "engine:\n",
                "  processors:\n",
                "    - ascii_composer\n",
                "    - speller\n",
                "    - selector\n",
                "    - express_editor\n",
                "  segmentors:\n",
                "    - ascii_segmentor\n",
                "    - abc_segmentor\n",
                "    - fallback_segmentor\n",
                "  translators:\n",
                "    - script_translator\n",
                "  filters:\n",
                "    - lua_filter@ice_comment\n",
                "speller:\n",
                "  alphabet: 'abcdefghijklmnopqrstuvwxyz'\n",
                "ascii_composer:\n",
                "  switch_key:\n",
                "    Caps_Lock: noop\n",
                "    Shift_L: noop\n",
                "    Shift_R: noop\n",
                "    Control_L: noop\n",
                "    Control_R: noop\n",
                "translator:\n",
                "  dictionary: keytao_rime_ice_style\n",
                "  enable_user_dict: true\n",
                "  enable_sentence: true\n",
            ),
        )
        .unwrap();
        fs::write(
            dir.join("keytao_rime_ice_style.dict.yaml"),
            "---\nname: keytao_rime_ice_style\nversion: \"1\"\nsort: by_weight\n...\n\
             雾\twu\t500\n凇\tsong\t500\n雾凇\twu song\t600\n无送\twu song\t100\n测试\tce shi\t400\n",
        )
        .unwrap();
        fs::write(
            dir.join("rime.lua"),
            r#"
function ice_comment(input, env)
    local last = env.engine.context.commit_history:back()
    local tag = last and last.text or "none"
    for cand in input:iter() do
        cand.comment = "h=" .. tag
        yield(cand)
    end
end
"#,
        )
        .unwrap();
    };

    // 3. Wanxiang-style: Lua processor + translator + filter + options + properties + env + history
    let setup_wanxiang = |dir: &Path| {
        write_lua_state_fixture(dir);
    };

    let run_compare = |name: &str,
                       setup: &dyn Fn(&Path),
                       field_a_keys: &[(u32, u32)],
                       field_b_keys: &[(u32, u32)]| {
        let run_one = |use_spare: bool| -> (Vec<StepSnap>, u64) {
            let dir = TempDir(scratch_dir(&format!("cmp-{name}-{}", if use_spare { "spare" } else { "fresh" })));
            setup(&dir.0);
            ImeRuntime::set_warm_pool_enabled_for_test(use_spare);
            ImeRuntime::set_spare_fill_delay_for_test(Duration::ZERO);
            ImeRuntime::clear_warm_caches_for_test();
            let rt = ImeRuntime::with_dirs(&dir.0, dir.0.to_string_lossy().into_owned()).with_ime_host();
            rt.init().unwrap();

            let s1 = rt.create_session().unwrap();
            for &(k, m) in field_a_keys {
                let _ = s1.process_key_result(k, m).unwrap();
            }
            drop(s1);

            if use_spare {
                assert!(
                    rt.wait_for_spare_session_for_test(Duration::from_secs(5)),
                    "[{name}] spare session was not created in background"
                );
            }
            let s2 = rt.create_session().unwrap();
            let mut snaps = Vec::with_capacity(field_b_keys.len());
            for &(k, m) in field_b_keys {
                let r = s2.process_key_result(k, m).unwrap();
                snaps.push(snap(&r));
            }
            drop(s2);
            let (_, hits, _) = rt.warm_pool_stats_for_test();
            rt.shutdown().unwrap();
            (snaps, hits)
        };

        let (fresh, fresh_hits) = run_one(false);
        let (spare, spare_hits) = run_one(true);
        assert_eq!(fresh_hits, 0);
        assert!(
            spare_hits >= 1,
            "[{name}] expected spare session to be taken (hits={spare_hits})"
        );
        assert_eq!(
            spare, fresh,
            "[{name}] spare session diverged from fresh session"
        );
    };

    run_compare(
        "keytao6-chord",
        &setup_keytao,
        &[(b'd' as u32, 0)], // field A drops mid-chord
        &[
            (b'k' as u32, 0),
            (b'k' as u32, RIME_RELEASE_MASK),
            (XK_SPACE, 0),
        ],
    );
    run_compare(
        "rime-ice-style",
        &setup_rime_ice,
        &[
            (b'w' as u32, 0),
            (b'u' as u32, 0),
            (b's' as u32, 0),
            (b'o' as u32, 0),
            (b'n' as u32, 0),
            (b'g' as u32, 0),
            (XK_SPACE, 0),
        ],
        &[
            (XK_BACKSPACE, 0),
            (b'w' as u32, 0),
            (b'u' as u32, 0),
            (b's' as u32, 0),
            (b'o' as u32, 0),
            (b'n' as u32, 0),
            (b'g' as u32, 0),
            (XK_SPACE, 0),
        ],
    );
    run_compare(
        "wanxiang-style",
        &setup_wanxiang,
        &[
            (b'q' as u32, 0),
            (b'w' as u32, 0),
            (b'e' as u32, 0),
            (b's' as u32, 0),
            (b'm' as u32, 0),
            (XK_SPACE, 0),
        ],
        &[
            (b'z' as u32, 0),
            (b'o' as u32, 0),
            (b'p' as u32, 0),
            (b't' as u32, 0),
            (0xff1b, 0),
            (b'z' as u32, 0),
            (b'p' as u32, 0),
            (b'r' as u32, 0),
            (b'o' as u32, 0),
            (b'p' as u32, 0),
            (0xff1b, 0),
            (b'z' as u32, 0),
            (b'h' as u32, 0),
            (b'i' as u32, 0),
            (b's' as u32, 0),
            (b't' as u32, 0),
            (0xff1b, 0),
            (b'z' as u32, 0),
            (b'c' as u32, 0),
            (b'n' as u32, 0),
            (b't' as u32, 0),
        ],
    );

    ImeRuntime::set_warm_pool_enabled_for_test(true);
    ImeRuntime::set_spare_fill_delay_for_test(Duration::from_millis(120));
}
