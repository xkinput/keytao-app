//! Deterministic 5,000-key equivalence and bounded-pool work-counting test.
//!
//! Compares every single `ImeState` produced across 5,000 seeded random keys
//! (including words, multi-code phrases, backspace, paging, enter/space, digit
//! selection, escape, punctuation, and field switches every 30 keys) between:
//!   - Baseline mode: warm backend pool disabled and session config cache cleared
//!     before each session creation.
//!   - Optimized mode: warm backend pool and cached session config enabled.

use keytao_core::{ImeRuntime, ImeState};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const SEED: u64 = 0x5EED_C0DE_5000_0001;
const TOTAL_KEYS: usize = 5_000;
const NEW_FIELD_INTERVAL: usize = 30;
const SCHEMA_ID: &str = "keytao_perf_equiv";

#[derive(Clone, Copy)]
enum KeyOp {
    Key(u32, u32),
    Enter,
    NewField,
}

#[derive(Debug, PartialEq, Eq)]
struct KeySnapshot {
    accepted: bool,
    committed: Option<String>,
    preedit: String,
    cursor: usize,
    candidates: Vec<(String, Option<String>)>,
    highlighted_candidate_index: usize,
    page: usize,
    is_last_page: bool,
    ascii_mode: bool,
    schema_id: String,
}

fn snapshot(accepted: bool, state: &ImeState) -> KeySnapshot {
    KeySnapshot {
        accepted,
        committed: state.committed.clone(),
        preedit: state.preedit.clone(),
        cursor: state.cursor,
        candidates: state
            .candidates
            .iter()
            .map(|c| (c.text.clone(), c.comment.clone()))
            .collect(),
        highlighted_candidate_index: state.highlighted_candidate_index,
        page: state.page,
        is_last_page: state.is_last_page,
        ascii_mode: state.ascii_mode,
        schema_id: state.schema_id.clone(),
    }
}

fn write_perf_fixture(dir: &Path) -> std::io::Result<()> {
    fs::create_dir_all(dir)?;
    fs::write(
        dir.join("default.yaml"),
        format!(
            "config_version: \"1\"\n\
             schema_list:\n  \
             - schema: {SCHEMA_ID}\n\
             menu:\n  \
               page_size: 6\n\
             key_binder:\n  \
               bindings:\n    \
               - {{ when: has_menu, accept: Page_Up, send: Page_Up }}\n    \
               - {{ when: has_menu, accept: Page_Down, send: Page_Down }}\n    \
               - {{ when: has_menu, accept: minus, send: Page_Up }}\n    \
               - {{ when: has_menu, accept: equal, send: Page_Down }}\n"
        ),
    )?;
    fs::write(
        dir.join("default.custom.yaml"),
        format!("patch:\n  schema_list:\n    - schema: {SCHEMA_ID}\n"),
    )?;
    fs::write(
        dir.join(format!("{SCHEMA_ID}.schema.yaml")),
        format!(
            "schema:\n  \
               schema_id: {SCHEMA_ID}\n  \
               name: KeyTao Perf Equiv\n  \
               version: \"1\"\n\
             switches:\n  \
             - name: ascii_mode\n    \
               reset: 0\n    \
               states: [ 中文, 西文 ]\n  \
             - options: [ punctuation_ascii, punctuation_cjk ]\n    \
               reset: 1\n    \
               states: [ 西文标点, 中文标点 ]\n\
             engine:\n  \
               processors:\n    \
               - ascii_composer\n    \
               - key_binder\n    \
               - speller\n    \
               - punctuator\n    \
               - selector\n    \
               - navigator\n    \
               - express_editor\n  \
               segmentors:\n    \
               - ascii_segmentor\n    \
               - abc_segmentor\n    \
               - punct_segmentor\n    \
               - fallback_segmentor\n  \
               translators:\n    \
               - punct_translator\n    \
               - table_translator\n\
             speller:\n  \
               alphabet: 'abcdefghijklmnopqrstuvwxyz'\n  \
               initials: 'abcdefghijklmnopqrstuvwxyz'\n  \
               max_code_length: 4\n  \
               auto_select: true\n\
             ascii_composer:\n  \
               good_old_caps_lock: false\n  \
               switch_key:\n    \
                 Caps_Lock: noop\n    \
                 Shift_L: noop\n    \
                 Shift_R: noop\n    \
                 Control_L: noop\n    \
                 Control_R: noop\n\
             translator:\n  \
               dictionary: {SCHEMA_ID}\n  \
               enable_completion: true\n  \
               enable_encoder: true\n  \
               enable_sentence: true\n  \
               enable_user_dict: true\n\
             punctuator:\n  \
               half_shape:\n    \
                 ',': '，'\n    \
                 '.': '。'\n    \
                 ';': '；'\n\
             menu:\n  \
               page_size: 6\n  \
               select_keys: '123456'\n"
        ),
    )?;

    let mut dict = format!(
        "---\n\
         name: {SCHEMA_ID}\n\
         version: \"1\"\n\
         sort: by_weight\n\
         ...\n"
    );
    // Multi-page candidate sets for paging & selection coverage.
    for (idx, word) in [
        "甲", "乙", "丙", "丁", "戊", "己", "庚", "辛", "壬", "癸", "子", "丑", "寅", "卯", "辰",
        "巳", "午", "未", "申", "酉",
    ]
    .iter()
    .enumerate()
    {
        let w = 200 - idx * 5;
        dict.push_str(&format!("{word}\ta\t{w}\n"));
        dict.push_str(&format!("{word}字\taa\t{w}\n"));
    }
    let entries = [
        ("我", "wo", 500),
        ("握", "wo", 300),
        ("窝", "wo", 200),
        ("你", "ni", 500),
        ("拟", "ni", 300),
        ("他", "ta", 500),
        ("她", "ta", 450),
        ("它", "ta", 400),
        ("的", "de", 600),
        ("得", "de", 350),
        ("地", "de", 300),
        ("是", "shi", 550),
        ("事", "shi", 400),
        ("时", "shi", 380),
        ("市", "shi", 320),
        ("使", "shi", 280),
        ("始", "shi", 240),
        ("试", "shi", 200),
        ("不", "bu", 500),
        ("步", "bu", 300),
        ("在", "zai", 480),
        ("再", "zai", 420),
        ("人", "ren", 520),
        ("任", "ren", 310),
        ("中", "vgd", 500),
        ("国", "bui", 500),
        ("键", "xng", 480),
        ("道", "yha", 480),
        ("输", "jko", 460),
        ("入", "cui", 460),
        ("法", "jdo", 460),
        ("性", "wxk", 440),
        ("能", "wso", 440),
        ("优", "uji", 440),
        ("化", "vgdb", 420),
        ("键道", "buix", 420),
        ("输入", "yhak", 420),
        ("性能", "jkoc", 420),
        ("我们", "wom", 400),
        ("你们", "nim", 400),
        ("他们", "tam", 400),
        ("中国", "vgb", 450),
        ("中文", "vgw", 430),
        ("测试", "ces", 410),
        ("系统", "xit", 410),
        ("流畅", "liu", 410),
        ("候选", "hou", 410),
    ];
    for (text, code, weight) in entries {
        dict.push_str(&format!("{text}\t{code}\t{weight}\n"));
    }
    fs::write(dir.join(format!("{SCHEMA_ID}.dict.yaml")), dict)?;
    Ok(())
}

fn build_seeded_ops(total_keys: usize) -> Vec<KeyOp> {
    let syllables = [
        "a", "aa", "vgd", "bui", "xng", "yha", "jko", "cui", "jdo", "wxk", "wso", "uji", "vgdb",
        "buix", "yhak", "jkoc", "wo", "ni", "ta", "de", "shi", "bu", "zai", "ren", "wom", "nim",
        "tam", "vgb", "vgw", "ces", "xit", "liu", "hou",
    ];
    let mut state = SEED;
    let mut next_u64 = || -> u64 {
        state = state.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = state;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    };

    let mut ops = Vec::with_capacity(total_keys + total_keys / NEW_FIELD_INTERVAL + 16);
    let mut emitted_keys = 0usize;
    let mut keys_in_field = 0usize;

    while emitted_keys < total_keys {
        let pick = (next_u64() % 100) as u32;
        if pick < 72 {
            let word = syllables[(next_u64() as usize) % syllables.len()];
            for b in word.bytes() {
                if emitted_keys >= total_keys {
                    break;
                }
                ops.push(KeyOp::Key(u32::from(b), 0));
                emitted_keys += 1;
                keys_in_field += 1;
            }
            if emitted_keys < total_keys {
                let tail = next_u64() % 10;
                if tail < 4 {
                    ops.push(KeyOp::Key(0x20, 0)); // Space
                    emitted_keys += 1;
                    keys_in_field += 1;
                } else if tail == 4 {
                    ops.push(KeyOp::Key(0xff08, 0)); // Backspace
                    emitted_keys += 1;
                    keys_in_field += 1;
                } else if tail == 5 {
                    ops.push(KeyOp::Key(0xff56, 0)); // PageDown
                    emitted_keys += 1;
                    keys_in_field += 1;
                } else if tail == 6 {
                    ops.push(KeyOp::Enter);
                    emitted_keys += 1;
                    keys_in_field += 1;
                } else if tail == 7 {
                    let digit = b'1' + (next_u64() % 6) as u8;
                    ops.push(KeyOp::Key(u32::from(digit), 0));
                    emitted_keys += 1;
                    keys_in_field += 1;
                }
                // tail 8..9: chain directly into next word (auto_select / 顶字)
            }
        } else if pick < 82 {
            ops.push(KeyOp::Key(0xff08, 0)); // Backspace
            emitted_keys += 1;
            keys_in_field += 1;
        } else if pick < 88 {
            ops.push(KeyOp::Key(0xff56, 0)); // PageDown
            emitted_keys += 1;
            keys_in_field += 1;
        } else if pick < 92 {
            ops.push(KeyOp::Key(0xff55, 0)); // PageUp
            emitted_keys += 1;
            keys_in_field += 1;
        } else if pick < 96 {
            ops.push(KeyOp::Key(0xff1b, 0)); // Escape
            emitted_keys += 1;
            keys_in_field += 1;
        } else {
            let punct = [b',', b'.', b';'][(next_u64() as usize) % 3];
            ops.push(KeyOp::Key(u32::from(punct), 0));
            emitted_keys += 1;
            keys_in_field += 1;
        }

        if keys_in_field >= NEW_FIELD_INTERVAL && emitted_keys < total_keys {
            ops.push(KeyOp::NewField);
            keys_in_field = 0;
        }
    }
    ops
}

fn scratch_dir(tag: &str) -> PathBuf {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let seq = COUNTER.fetch_add(1, Ordering::Relaxed);
    std::env::temp_dir().join(format!(
        "keytao-perf-equiv-{tag}-{}-{nanos}-{seq}",
        std::process::id()
    ))
}

fn run_replay(
    data_dir: &Path,
    ops: &[KeyOp],
    warm_pool: bool,
) -> (Vec<KeySnapshot>, (usize, u64, u64)) {
    ImeRuntime::set_warm_pool_enabled_for_test(warm_pool);
    ImeRuntime::set_spare_fill_delay_for_test(Duration::ZERO);
    ImeRuntime::clear_warm_caches_for_test();

    let runtime =
        ImeRuntime::with_dirs(data_dir, data_dir.to_string_lossy().into_owned()).with_ime_host();
    runtime.init().expect("runtime init");
    let mut session = runtime.create_session().expect("initial create_session");
    let mut out = Vec::with_capacity(TOTAL_KEYS);
    let mut max_pool_len = 0usize;

    for op in ops {
        match *op {
            KeyOp::Key(code, mask) => {
                let res = session
                    .process_key_result(code, mask)
                    .expect("process_key_result");
                out.push(snapshot(res.accepted, &res.state));
            }
            KeyOp::Enter => {
                let res = session.process_enter().expect("process_enter");
                out.push(snapshot(res.accepted, &res.state));
            }
            KeyOp::NewField => {
                drop(session);
                if !warm_pool {
                    ImeRuntime::clear_warm_caches_for_test();
                } else {
                    assert!(
                        runtime.wait_for_spare_session_for_test(Duration::from_secs(60)),
                        "background spare session should be ready before next field"
                    );
                    let (pool_len, _, _) = runtime.warm_pool_stats_for_test();
                    max_pool_len = max_pool_len.max(pool_len);
                    assert!(
                        pool_len <= 1,
                        "spare backend slot must hold at most 1 session, got {pool_len}"
                    );
                }
                session = runtime.create_session().expect("recreate session");
            }
        }
    }

    drop(session);
    let (_, hits, config_loads) = runtime.warm_pool_stats_for_test();
    runtime.shutdown().expect("shutdown");
    let (pool_after_shutdown, _, _) = runtime.warm_pool_stats_for_test();
    assert_eq!(
        pool_after_shutdown, 0,
        "shutdown must drain the spare session completely"
    );
    ImeRuntime::set_spare_fill_delay_for_test(Duration::from_millis(120));
    (out, (max_pool_len, hits, config_loads))
}

#[test]
fn five_thousand_key_random_equivalence_and_pool_bounds() {
    let baseline_dir = scratch_dir("baseline");
    let optimized_dir = scratch_dir("optimized");
    write_perf_fixture(&baseline_dir).expect("write baseline fixture");
    write_perf_fixture(&optimized_dir).expect("write optimized fixture");

    let ops = build_seeded_ops(TOTAL_KEYS);
    let field_switches = ops
        .iter()
        .filter(|op| matches!(op, KeyOp::NewField))
        .count();
    assert!(field_switches >= 150, "expected >= 150 field switches");

    let (baseline_states, _) = run_replay(&baseline_dir, &ops, false);
    let (optimized_states, (max_pool_len, pool_hits, config_loads)) =
        run_replay(&optimized_dir, &ops, true);

    // Restore default enabled state for any subsequent tests.
    ImeRuntime::set_warm_pool_enabled_for_test(true);

    let _ = fs::remove_dir_all(&baseline_dir);
    let _ = fs::remove_dir_all(&optimized_dir);

    assert_eq!(baseline_states.len(), TOTAL_KEYS);
    assert_eq!(optimized_states.len(), TOTAL_KEYS);

    let mut commits = 0usize;
    let mut non_empty_candidates = 0usize;
    for (idx, (expected, actual)) in baseline_states
        .iter()
        .zip(optimized_states.iter())
        .enumerate()
    {
        if actual.committed.is_some() {
            commits += 1;
        }
        if !actual.candidates.is_empty() {
            non_empty_candidates += 1;
        }
        assert_eq!(
            actual, expected,
            "state divergence at key {idx} (seed=0x{SEED:016x})"
        );
    }

    assert!(commits > 100, "expected meaningful commits, got {commits}");
    assert!(
        non_empty_candidates > 1000,
        "expected meaningful candidate states, got {non_empty_candidates}"
    );
    assert!(
        max_pool_len <= 1,
        "spare backend slot must stay <= 1, got {max_pool_len}"
    );
    assert!(
        pool_hits as usize >= field_switches.saturating_sub(2),
        "expected warm pool reuse across {field_switches} field switches, got {pool_hits} hits"
    );
    assert!(
        config_loads <= 2,
        "cached session config should avoid per-session disk reads across {field_switches} field switches, got {config_loads} loads"
    );
    println!(
        "5000-key equivalence passed: commits={commits}, candidate_states={non_empty_candidates}, field_switches={field_switches}, pool_hits={pool_hits}, max_pool_len={max_pool_len}, config_loads={config_loads}"
    );
}
