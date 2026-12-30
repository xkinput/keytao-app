use keytao_core::{ImeRuntime, ImeState, KeyProcessResult};
use librime_sys::{rime_get_api, RimeCommit, RimeContext, RimeStatus};
use std::env;
use std::ffi::{CStr, CString};
use std::fs::File;
use std::io::{BufRead, BufReader, BufWriter, Write};
use std::path::PathBuf;
use std::process::ExitCode;
use std::time::Instant;

const XK_BACKSPACE: u32 = 0xff08;
const XK_RETURN: u32 = 0xff0d;
const XK_SPACE: u32 = 0x0020;
const XK_PAGE_UP: u32 = 0xff55;
const XK_PAGE_DOWN: u32 = 0xff56;
const XK_ESCAPE: u32 = 0xff1b;

#[derive(Clone, Copy)]
enum KeyAction {
    Key(u32, u32),
    Enter,
    NewField,
}

#[derive(Clone, Copy)]
struct Rng(u64);

impl Rng {
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.0 = x;
        x
    }

    fn gen_range(&mut self, n: usize) -> usize {
        (self.next_u64() as usize) % n
    }
}

fn generate_workload(scheme: &str, target_keys: usize, seed: u64, new_field_every: usize) -> Vec<KeyAction> {
    let mut rng = Rng(seed);
    let mut actions = Vec::with_capacity(target_keys + target_keys / new_field_every.max(1) + 16);

    // Keytao 6-key codes (real single chars, 2-char, 3-char, 4-char, 顶字 5+ keys)
    const KEYTAO_WORDS: &[&str] = &[
        "a", "e", "i", "o", "u", "v", "q", "w", "r", "t", "y", "p", "s", "d", "f", "g", "h", "j",
        "k", "l", "z", "x", "c", "b", "n", "m",
        "ai", "an", "ao", "ba", "bi", "bo", "bu", "ca", "ce", "ci", "cu", "da", "de", "di", "du",
        "fa", "fe", "fo", "fu", "ga", "ge", "gu", "ha", "he", "hu", "ji", "ju", "ka", "ke", "ku",
        "la", "le", "li", "lu", "ma", "me", "mi", "mo", "mu", "na", "ne", "ni", "nu", "pa", "pi",
        "po", "pu", "qi", "qu", "re", "ri", "ru", "sa", "se", "si", "su", "ta", "te", "ti", "tu",
        "wa", "wo", "wu", "xi", "xu", "ya", "ye", "yi", "yo", "yu", "za", "ze", "zi", "zu",
        "vgd", "bui", "xng", "yha", "jko", "cui", "jdo", "wxk", "wso", "uji", "wti", "gzo",
        "xya", "cxu", "xto", "rji", "kfa", "uij", "dmi", "fxi", "bji", "qdo", "mko", "lji",
        "vgdb", "buix", "yhak", "jkoc", "jdow", "ujia", "gzox", "cxux", "kfau", "dmif",
        "vgdbui", "xngyha", "jkocui", "jdowxk", "ujiwti", "gzoxya",
    ];

    // Pinyin syllables/phrases for Wanxiang / Rime Ice (multi-syllable, long sentences, 顶字)
    const PINYIN_WORDS: &[&str] = &[
        "wo", "ni", "ta", "de", "shi", "bu", "zai", "you", "he", "le", "ren", "zhe", "zhong",
        "guo", "shuru", "shurufa", "xingneng", "youhua", "ceshi", "jiekou", "xitong", "chengxu",
        "gongzuo", "shijian", "wenti", "fangfa", "shuju", "wenjian", "neicun", "sudu", "jiemian",
        "houxuan", "fanye", "shanchu", "huiche", "kongge", "jiandao", "wanxiang", "wusong",
        "kaifa", "sheji", "yonghu", "tiyan", "liuchang", "kadun", "diaozhen", "yanchi",
        "zhongguorenmin", "shurufaxingneng", "xingnengyouhua", "jiemianliuchang",
        "jintiantianqizhenhao", "womenxuyaoyouhuaxitong", "meiyigedouhenkuai",
    ];

    let is_keytao = scheme.contains("keytao");
    let words = if is_keytao { KEYTAO_WORDS } else { PINYIN_WORDS };

    let mut key_count = 0usize;
    let mut keys_since_field = 0usize;

    while key_count < target_keys {
        let word = words[rng.gen_range(words.len())];
        let bytes = word.as_bytes();
        let do_backspace = bytes.len() >= 2 && rng.gen_range(8) == 0;
        let do_paging = rng.gen_range(10) == 0;
        let do_dingzi = is_keytao && bytes.len() >= 4 && rng.gen_range(4) == 0;

        for (idx, &b) in bytes.iter().enumerate() {
            if key_count >= target_keys {
                break;
            }
            actions.push(KeyAction::Key(b as u32, 0));
            key_count += 1;
            keys_since_field += 1;

            if do_backspace && idx == bytes.len() / 2 && key_count + 1 < target_keys {
                actions.push(KeyAction::Key(XK_BACKSPACE, 0));
                key_count += 1;
                keys_since_field += 1;
                actions.push(KeyAction::Key(b as u32, 0));
                key_count += 1;
                keys_since_field += 1;
            }
        }

        if key_count >= target_keys {
            break;
        }

        if do_paging && key_count + 2 < target_keys {
            actions.push(KeyAction::Key(XK_PAGE_DOWN, 0));
            key_count += 1;
            keys_since_field += 1;
            if rng.gen_range(2) == 0 {
                actions.push(KeyAction::Key(XK_PAGE_UP, 0));
                key_count += 1;
                keys_since_field += 1;
            }
        }

        if do_dingzi {
            // Type next word immediately without Space to trigger 顶字上屏
            let next_word = words[rng.gen_range(words.len())];
            for &b in next_word.as_bytes() {
                if key_count >= target_keys {
                    break;
                }
                actions.push(KeyAction::Key(b as u32, 0));
                key_count += 1;
                keys_since_field += 1;
            }
        }

        if key_count < target_keys {
            match rng.gen_range(10) {
                0 => actions.push(KeyAction::Enter),
                1 => actions.push(KeyAction::Key(b'2' as u32, 0)),
                2 => actions.push(KeyAction::Key(b'3' as u32, 0)),
                3 => actions.push(KeyAction::Key(XK_ESCAPE, 0)),
                _ => actions.push(KeyAction::Key(XK_SPACE, 0)),
            }
            key_count += 1;
            keys_since_field += 1;
        }

        if new_field_every > 0 && keys_since_field >= new_field_every && key_count < target_keys {
            actions.push(KeyAction::NewField);
            keys_since_field = 0;
        }
    }
    actions
}

struct Stats {
    samples_us: Vec<f64>,
}

impl Stats {
    fn new() -> Self {
        Self {
            samples_us: Vec::new(),
        }
    }
    fn push_ns(&mut self, ns: u128) {
        self.samples_us.push(ns as f64 / 1000.0);
    }
    fn summary(&self) -> (usize, f64, f64, f64, f64, usize, usize, usize) {
        if self.samples_us.is_empty() {
            return (0, 0.0, 0.0, 0.0, 0.0, 0, 0, 0);
        }
        let mut s = self.samples_us.clone();
        s.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        let n = s.len();
        let pct = |q: f64| s[((n - 1) as f64 * q).round() as usize] / 1000.0;
        let gt4 = s.iter().filter(|&&v| v > 4_000.0).count();
        let gt8 = s.iter().filter(|&&v| v > 8_000.0).count();
        let gt16 = s.iter().filter(|&&v| v > 16_000.0).count();
        (n, pct(0.50), pct(0.95), pct(0.99), s[n - 1] / 1000.0, gt4, gt8, gt16)
    }
}

fn print_row(name: &str, stats: &Stats) {
    let (n, p50, p95, p99, max, gt4, gt8, gt16) = stats.summary();
    println!(
        "{name:<28} n={n:<5} p50={p50:7.3}ms p95={p95:7.3}ms p99={p99:7.3}ms max={max:8.3}ms  >4ms={gt4:<4} >8ms={gt8:<4} >16ms={gt16:<4}"
    );
}

#[cfg(target_os = "macos")]
#[allow(deprecated)]
fn phys_footprint_mb() -> f64 {
    use std::mem::{offset_of, size_of};
    #[repr(C)]
    #[derive(Default)]
    struct TaskVmInfoRev3 {
        rev0: [u64; 18],
        phys_footprint: u64,
        address_range: [u64; 2],
        ledger_phys_footprint_peak: i64,
        other_ledgers: [i64; 20],
    }
    const TASK_VM_INFO: libc::task_flavor_t = 22;
    const WORD_BYTES: usize = size_of::<libc::natural_t>();
    const REV3_COUNT: usize = size_of::<TaskVmInfoRev3>() / WORD_BYTES;
    const REV1_COUNT: usize = offset_of!(TaskVmInfoRev3, address_range) / WORD_BYTES;
    let mut info = TaskVmInfoRev3::default();
    let mut count = REV3_COUNT as libc::mach_msg_type_number_t;
    let rc = unsafe {
        libc::task_info(
            libc::mach_task_self_,
            TASK_VM_INFO,
            (&mut info as *mut TaskVmInfoRev3).cast(),
            &mut count,
        )
    };
    if rc == libc::KERN_SUCCESS && count as usize >= REV1_COUNT {
        info.phys_footprint as f64 / (1024.0 * 1024.0)
    } else {
        0.0
    }
}

#[cfg(not(target_os = "macos"))]
fn phys_footprint_mb() -> f64 {
    0.0
}

fn format_trace_line(idx: usize, res: Option<&KeyProcessResult>) -> String {
    match res {
        None => format!("{idx}|NONE"),
        Some(r) => {
            let s = &r.state;
            let cands: Vec<String> = s
                .candidates
                .iter()
                .map(|c| match &c.comment {
                    Some(cm) => format!("{}:{}", c.text, cm),
                    None => c.text.clone(),
                })
                .collect();
            format!(
                "{idx}|{}|{}|{}|{}:{}:{}|{}|{}|{}|{}|{}|{}|{}",
                r.accepted,
                s.preedit,
                s.commit_preview,
                s.cursor,
                s.sel_start,
                s.sel_end,
                s.highlighted_candidate_index,
                s.page,
                s.is_last_page,
                s.committed.as_deref().unwrap_or(""),
                s.ascii_mode,
                s.schema_id,
                cands.join(",")
            )
        }
    }
}

fn run_raw_librime_breakdown(actions: &[KeyAction]) -> (Stats, Stats, Stats) {
    let mut engine_stats = Stats::new();
    let mut state_stats = Stats::new();
    let mut option_stats = Stats::new();

    unsafe {
        let api = rime_get_api();
        let create_session = (*api).create_session.unwrap();
        let destroy_session = (*api).destroy_session.unwrap();
        let process_key = (*api).process_key.unwrap();
        let get_commit = (*api).get_commit.unwrap();
        let free_commit = (*api).free_commit.unwrap();
        let get_context = (*api).get_context.unwrap();
        let free_context = (*api).free_context.unwrap();
        let get_status = (*api).get_status.unwrap();
        let free_status = (*api).free_status.unwrap();
        let get_option = (*api).get_option.unwrap();

        let opt_ascii = CString::new("ascii_mode").unwrap();
        let opt_full = CString::new("full_shape").unwrap();
        let opt_punct = CString::new("ascii_punct").unwrap();
        let opt_simp = CString::new("simplification").unwrap();

        let mut sid = create_session();

        for &action in actions {
            match action {
                KeyAction::NewField => {
                    destroy_session(sid);
                    sid = create_session();
                }
                KeyAction::Key(_, _) | KeyAction::Enter => {
                    let (kc, mk) = match action {
                        KeyAction::Enter => (XK_RETURN, 0),
                        KeyAction::Key(c, m) => (c, m),
                        KeyAction::NewField => unreachable!(),
                    };

                    // 1. Engine process_key only
                    let t0 = Instant::now();
                    let _ = process_key(sid, kc as i32, mk as i32);
                    engine_stats.push_ns(t0.elapsed().as_nanos());

                    // 2. Reading state (commit + context + candidates + comments + menu + preview)
                    let t1 = Instant::now();
                    let mut commit: RimeCommit = std::mem::zeroed();
                    commit.data_size =
                        (std::mem::size_of::<RimeCommit>() - std::mem::size_of::<i32>()) as i32;
                    if get_commit(sid, &mut commit) != 0 {
                        if !commit.text.is_null() {
                            let _ = CStr::from_ptr(commit.text).to_string_lossy();
                        }
                        free_commit(&mut commit);
                    }
                    let mut ctx: RimeContext = std::mem::zeroed();
                    ctx.data_size =
                        (std::mem::size_of::<RimeContext>() - std::mem::size_of::<i32>()) as i32;
                    if get_context(sid, &mut ctx) != 0 {
                        if !ctx.composition.preedit.is_null() {
                            let _ = CStr::from_ptr(ctx.composition.preedit).to_string_lossy();
                        }
                        if !ctx.commit_text_preview.is_null() {
                            let _ = CStr::from_ptr(ctx.commit_text_preview).to_string_lossy();
                        }
                        let num = ctx.menu.num_candidates.max(0) as usize;
                        if num > 0 && !ctx.menu.candidates.is_null() {
                            let slice = std::slice::from_raw_parts(ctx.menu.candidates, num);
                            for c in slice {
                                if !c.text.is_null() {
                                    let _ = CStr::from_ptr(c.text).to_string_lossy();
                                }
                                if !c.comment.is_null() {
                                    let _ = CStr::from_ptr(c.comment).to_string_lossy();
                                }
                            }
                        }
                        free_context(&mut ctx);
                    }
                    state_stats.push_ns(t1.elapsed().as_nanos());

                    // 3. Option / status calls
                    let t2 = Instant::now();
                    let mut status: RimeStatus = std::mem::zeroed();
                    status.data_size =
                        (std::mem::size_of::<RimeStatus>() - std::mem::size_of::<i32>()) as i32;
                    if get_status(sid, &mut status) != 0 {
                        if !status.schema_id.is_null() {
                            let _ = CStr::from_ptr(status.schema_id).to_string_lossy();
                        }
                        if !status.schema_name.is_null() {
                            let _ = CStr::from_ptr(status.schema_name).to_string_lossy();
                        }
                        free_status(&mut status);
                    }
                    let _ = get_option(sid, opt_ascii.as_ptr());
                    let _ = get_option(sid, opt_full.as_ptr());
                    let _ = get_option(sid, opt_punct.as_ptr());
                    let _ = get_option(sid, opt_simp.as_ptr());
                    option_stats.push_ns(t2.elapsed().as_nanos());
                }
            }
        }
        destroy_session(sid);
    }

    (engine_stats, state_stats, option_stats)
}

fn run() -> Result<(), String> {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() < 2 {
        return Err(
            "usage: perf_key_path <user_dir> <shared_dir> [--scheme <name>] [--keys <n>] [--seed <u64>] [--new-field <n>] [--skip-deploy] [--dump-trace <file>] [--verify-trace <file>]"
                .into(),
        );
    }
    let user_dir = PathBuf::from(&args[0]);
    let shared_dir = args[1].clone();
    let mut scheme = "keytao".to_string();
    let mut num_keys = 2000usize;
    let mut seed = 0x5EED_2026_1230u64;
    let mut new_field_every = 30usize;
    let mut skip_deploy = false;
    let mut wait_spare = false;
    let mut mem_500 = false;
    let mut dump_trace: Option<PathBuf> = None;
    let mut verify_trace: Option<PathBuf> = None;

    let mut i = 2;
    while i < args.len() {
        match args[i].as_str() {
            "--scheme" => {
                i += 1;
                scheme = args[i].clone();
            }
            "--keys" => {
                i += 1;
                num_keys = args[i].parse().map_err(|e| format!("--keys: {e}"))?;
            }
            "--seed" => {
                i += 1;
                seed = args[i].parse().map_err(|e| format!("--seed: {e}"))?;
            }
            "--new-field" => {
                i += 1;
                new_field_every = args[i].parse().map_err(|e| format!("--new-field: {e}"))?;
            }
            "--skip-deploy" => {
                skip_deploy = true;
            }
            "--wait-spare" => {
                wait_spare = true;
            }
            "--mem-500" => {
                mem_500 = true;
            }
            "--dump-trace" => {
                i += 1;
                dump_trace = Some(PathBuf::from(&args[i]));
            }
            "--verify-trace" => {
                i += 1;
                verify_trace = Some(PathBuf::from(&args[i]));
            }
            other => return Err(format!("unknown arg: {other}")),
        }
        i += 1;
    }

    if wait_spare {
        ImeRuntime::set_spare_fill_delay_for_test(std::time::Duration::ZERO);
    }
    let runtime = ImeRuntime::with_dirs(&user_dir, shared_dir).with_ime_host();
    let t_init = Instant::now();
    if skip_deploy {
        runtime.init_without_deploy()?;
    } else {
        runtime.init()?;
    }
    let init_ms = t_init.elapsed().as_secs_f64() * 1000.0;

    let actions = generate_workload(&scheme, num_keys, seed, new_field_every);

    let rss_before = phys_footprint_mb();
    let mut trace_writer = match &dump_trace {
        Some(p) => Some(BufWriter::new(
            File::create(p).map_err(|e| format!("create trace: {e}"))?,
        )),
        None => None,
    };
    let trace_lines = match &verify_trace {
        Some(p) => {
            let f = File::open(p).map_err(|e| format!("open trace: {e}"))?;
            Some(
                BufReader::new(f)
                    .lines()
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(|e| format!("read trace: {e}"))?,
            )
        }
        None => None,
    };

    let mut create_stats = Stats::new();
    let mut session_key_stats = Stats::new();
    let mut first_key_stats = Stats::new();
    let mut later_key_stats = Stats::new();
    let mut serialize_stats = Stats::new();

    let t_first_session = Instant::now();
    let mut session = runtime.create_session()?;
    let first_session_ms = t_first_session.elapsed().as_secs_f64() * 1000.0;
    let mut first_key_after_start_ms: Option<f64> = None;
    let mut rss_one_field_mb: Option<f64> = None;

    let mut key_idx = 0usize;
    let mut mismatches = 0usize;
    let mut sample_states: Vec<ImeState> = Vec::new();

    for &action in &actions {
        match action {
            KeyAction::NewField => {
                if rss_one_field_mb.is_none() {
                    rss_one_field_mb = Some(phys_footprint_mb());
                }
                drop(session);
                if wait_spare {
                    let _ = runtime.wait_for_spare_session_for_test(std::time::Duration::from_secs(5));
                }
                let t = Instant::now();
                session = runtime.create_session()?;
                create_stats.push_ns(t.elapsed().as_nanos());
            }
            KeyAction::Key(code, mask) => {
                let t = Instant::now();
                let res = session.process_key_result(code, mask);
                let ns = t.elapsed().as_nanos();
                if first_key_after_start_ms.is_none() {
                    first_key_after_start_ms = Some(ns as f64 / 1_000_000.0);
                }
                session_key_stats.push_ns(ns);
                if let Some(ref r) = res {
                    let pre_chars = r.state.preedit.chars().count();
                    if (1..=3).contains(&pre_chars) {
                        first_key_stats.push_ns(ns);
                    } else {
                        later_key_stats.push_ns(ns);
                    }
                    let ts = Instant::now();
                    let json = serde_json::to_string(&r.state).unwrap();
                    let _: ImeState = serde_json::from_str(&json).unwrap();
                    serialize_stats.push_ns(ts.elapsed().as_nanos());
                    if sample_states.len() < 16 && !r.state.candidates.is_empty() {
                        sample_states.push(r.state.clone());
                    }
                }
                if let Some(w) = trace_writer.as_mut() {
                    writeln!(w, "{}", format_trace_line(key_idx, res.as_ref()))
                        .map_err(|e| e.to_string())?;
                }
                if let Some(expected) = trace_lines.as_ref() {
                    let got = format_trace_line(key_idx, res.as_ref());
                    if expected.get(key_idx).map(String::as_str) != Some(got.as_str()) {
                        if mismatches < 10 {
                            eprintln!(
                                "MISMATCH at key {key_idx}:\n  expected: {:?}\n  got:      {got:?}",
                                expected.get(key_idx)
                            );
                        }
                        mismatches += 1;
                    }
                }
                key_idx += 1;
            }
            KeyAction::Enter => {
                let t = Instant::now();
                let res = session.process_enter();
                let ns = t.elapsed().as_nanos();
                session_key_stats.push_ns(ns);
                later_key_stats.push_ns(ns);
                if let Some(ref r) = res {
                    let ts = Instant::now();
                    let json = serde_json::to_string(&r.state).unwrap();
                    let _: ImeState = serde_json::from_str(&json).unwrap();
                    serialize_stats.push_ns(ts.elapsed().as_nanos());
                }
                if let Some(w) = trace_writer.as_mut() {
                    writeln!(w, "{}", format_trace_line(key_idx, res.as_ref()))
                        .map_err(|e| e.to_string())?;
                }
                if let Some(expected) = trace_lines.as_ref() {
                    let got = format_trace_line(key_idx, res.as_ref());
                    if expected.get(key_idx).map(String::as_str) != Some(got.as_str()) {
                        if mismatches < 10 {
                            eprintln!(
                                "MISMATCH at key {key_idx}:\n  expected: {:?}\n  got:      {got:?}",
                                expected.get(key_idx)
                            );
                        }
                        mismatches += 1;
                    }
                }
                key_idx += 1;
            }
        }
    }
    if let Some(mut w) = trace_writer {
        w.flush().map_err(|e| e.to_string())?;
    }
    if rss_one_field_mb.is_none() {
        rss_one_field_mb = Some(phys_footprint_mb());
    }
    drop(session);
    let rss_after = phys_footprint_mb();
    let rss_after_500 = if mem_500 {
        for _ in 0..500 {
            if wait_spare {
                let _ = runtime.wait_for_spare_session_for_test(std::time::Duration::from_secs(5));
            }
            let s = runtime.create_session()?;
            let _ = s.process_key_result(b'a' as u32, 0);
            let _ = s.process_key_result(XK_SPACE, 0);
            drop(s);
        }
        Some(phys_footprint_mb())
    } else {
        None
    };

    // Drain any background spare before calling raw librime directly without RIME_API_LOCK.
    runtime.release_spare_session();

    // Run raw librime breakdown only when not in trace-only mode
    let (raw_engine, raw_state, raw_option) = if dump_trace.is_none() && verify_trace.is_none() {
        run_raw_librime_breakdown(&actions)
    } else {
        (Stats::new(), Stats::new(), Stats::new())
    };

    println!(
        "=== scheme={scheme} keys={key_idx} init={init_ms:.2}ms first_sess={first_session_ms:.2}ms first_key={:.3}ms rss_before={rss_before:.1}MB rss_1field={:.1}MB rss_after={rss_after:.1}MB rss_500fields={} ===",
        first_key_after_start_ms.unwrap_or(0.0),
        rss_one_field_mb.unwrap_or(rss_after),
        rss_after_500.map_or_else(|| "n/a".into(), |v| format!("{v:.1}MB")),
    );
    print_row("session_key (total)", &session_key_stats);
    print_row("  first_keys (pre 1..3)", &first_key_stats);
    print_row("  other_keys", &later_key_stats);
    print_row("create_session (new field)", &create_stats);
    if dump_trace.is_none() && verify_trace.is_none() {
        print_row("raw_engine (process_key)", &raw_engine);
        print_row("raw_state (ctx/cand/menu)", &raw_state);
        print_row("raw_option_status", &raw_option);
        let (_, sp50, sp95, sp99, _, _, _, _) = session_key_stats.summary();
        let (_, ep50, ep95, ep99, _, _, _, _) = raw_engine.summary();
        let (_, st50, st95, st99, _, _, _, _) = raw_state.summary();
        println!(
            "session_overhead (est)       p50={:+.3}ms p95={:+.3}ms p99={:+.3}ms",
            sp50 - ep50 - st50,
            sp95 - ep95 - st95,
            sp99 - ep99 - st99
        );
    }
    print_row("ipc_json (ser+de)", &serialize_stats);

    if verify_trace.is_some() {
        if mismatches > 0 {
            return Err(format!("trace verification FAILED: {mismatches} mismatches out of {key_idx} keys"));
        }
        println!("TRACE VERIFIED: {key_idx}/{key_idx} keys identical");
    }

    runtime.shutdown()?;
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("perf_key_path error: {error}");
            ExitCode::FAILURE
        }
    }
}
