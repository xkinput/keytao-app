//! Permanent regression tests for the second review of Input Habits (R1–R9,
//! Small 1–3) plus alternate-input verifications (`verify2_*`).

#[path = "support/smoke_fixture.rs"]
mod smoke_fixture;

use keytao_core::input_habits::{
    is_valid_key, is_valid_value, unix_now_secs, HabitChain, HabitStore, LookupContext,
    HABITS_FILE, HABITS_LOCK_FILE,
};
use keytao_core::key_policy::{
    prediction_list_key_action, should_bypass_empty_composition, PredictionListKeyAction,
    XK_BACK_SPACE, XK_DELETE,
    XK_DOWN, XK_END, XK_ESCAPE, XK_HOME, XK_LEFT, XK_RETURN, XK_RIGHT, XK_SPACE, XK_TAB, XK_UP,
};
use keytao_core::{
    english_mode, ImeRuntime, ImeRuntimeSession, ImeState, InputContextPolicy, PredictionItem,
    PredictionKind, PredictionProvider, PredictionRequest, PredictionSource, RIME_MOD_ALT,
    RIME_MOD_CONTROL, RIME_MOD_LOCK, RIME_MOD_SHIFT, RIME_MOD_SUPER, RIME_RELEASE_MASK,
};
use std::alloc::{GlobalAlloc, Layout, System};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

struct TrackingAlloc;
static LIVE_BYTES: AtomicUsize = AtomicUsize::new(0);
static PEAK_BYTES: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for TrackingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let ptr = unsafe { System.alloc(layout) };
        if !ptr.is_null() {
            let now = LIVE_BYTES.fetch_add(layout.size(), Ordering::Relaxed) + layout.size();
            PEAK_BYTES.fetch_max(now, Ordering::Relaxed);
        }
        ptr
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        LIVE_BYTES.fetch_sub(layout.size(), Ordering::Relaxed);
        unsafe { System.dealloc(ptr, layout) }
    }
}

#[global_allocator]
static GLOBAL: TrackingAlloc = TrackingAlloc;

static LIBRIME: Mutex<()> = Mutex::new(());
const TIMEOUT: Duration = Duration::from_secs(5);

struct ScratchDir(PathBuf);

impl ScratchDir {
    fn new(label: &str) -> Self {
        static SEQ: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "keytao-review2-{label}-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        Self(path)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for ScratchDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct FakeReq {
    reply: Sender<Result<Vec<PredictionItem>, String>>,
}

struct FakeProvider(Sender<FakeReq>);

impl PredictionProvider for FakeProvider {
    fn predict(&self, _request: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
        let (reply, rx) = mpsc::channel();
        self.0.send(FakeReq { reply }).map_err(|e| e.to_string())?;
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
        let name = smoke_fixture::scratch_dir("review2-faults");
        let dir = worktree.join("target").join(name.file_name().unwrap());
        smoke_fixture::write(&dir).unwrap();
        if !extra_dict.is_empty() {
            let dict = dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID));
            let mut text = fs::read_to_string(&dict).unwrap();
            text.push_str(extra_dict);
            fs::write(&dict, text).unwrap();
        }
        if let Some(json) = settings_json {
            fs::write(dir.join(english_mode::SETTINGS_FILE), json).unwrap();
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

impl Drop for Fixture {
    fn drop(&mut self) {
        self.session.set_state_callback(None);
        let _ = self.runtime.shutdown();
        let _ = fs::remove_dir_all(&self.dir);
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

fn ctx(prev: Option<&str>, last: &str, recent: &str) -> LookupContext {
    LookupContext {
        prev_commit: prev.map(str::to_owned),
        last_commit: last.to_owned(),
        recent_text: recent.to_owned(),
    }
}

// ============================================================================
// R1–R9 & SMALL 1–3 PERMANENT REGRESSION PROOFS
// ============================================================================

/// R1: Chinese numeric-domain emails (`163.com`, `126.com`, `139.com`, `189.cn`),
/// numeric-domain links (`58.com`, `360.cn`), and parenthesized phone numbers
/// are never learned.
#[test]
fn fault2_01_numeric_domain_emails_and_links_stored() {
    let t = 1_700_000_000u64;
    let mut store = HabitStore::new();
    let mut chain = HabitChain::default();
    let (fin, _) = chain.on_commit("发给", t);
    assert!(fin.is_none());
    let (fin, _) = chain.on_commit("alice@163.com", t + 1);
    if let Some(p) = fin {
        store.learn_pending(p);
    }
    if let Some(p) = chain.finalize_and_break() {
        store.learn_pending(p);
    }

    let leaked: Vec<&str> = [
        "alice@163.com",
        "bob@126.com",
        "me@139.com",
        "me@189.cn",
        "58.com/house",
        "360.cn",
        "电话(010)123",
        "电话（010）123",
    ]
    .into_iter()
    .filter(|tok| is_valid_value(tok))
    .collect();

    assert!(
        leaked.is_empty() && store.pair_count() == 0,
        "privacy leak: numeric-domain emails/links/phone passed filters ({leaked:?}), stored pairs={}",
        store.pair_count()
    );
}

/// R2 (feature OFF): `key_left_to_application` does zero disk I/O on the key path.
#[test]
fn fault2_02_key_left_to_application_does_sync_disk_io_on_key_path() {
    let settings = r#"{"inputHabits":{"enabled":false},"cloudPrediction":{"enabled":false}}"#;
    let f = Fixture::new(Some(settings), false, "");

    let t = unix_now_secs();
    let mut big = String::with_capacity(900_000);
    big.push_str("H\t1\t7\tv1\n");
    for i in 0..20_000u32 {
        use std::fmt::Write as _;
        let _ = writeln!(big, "U\t键{i}\t词{i}\t1\t{t}");
    }
    fs::write(f.dir.join(HABITS_FILE), big.as_bytes()).unwrap();
    let lock_path = f.dir.join(HABITS_LOCK_FILE);
    let _ = fs::remove_file(&lock_path);
    assert!(!lock_path.exists());

    let started = Instant::now();
    f.session.key_left_to_application(XK_LEFT, 0);
    let elapsed = started.elapsed();

    assert!(
        !lock_path.exists(),
        "key_left_to_application(XK_LEFT, 0) did synchronous disk I/O on the key path (created {} in {:?}) with inputHabits.enabled=false!",
        HABITS_LOCK_FILE,
        elapsed
    );
}

/// R2 (feature ON): zero file access on a key press (`key_left_to_application`,
/// `should_bypass_key`, `invalidate_prediction_context`, `clear_prediction_context`,
/// `discard_prediction_after_delete`, `process_key_result`). Reading happens on
/// focus/keyboard show (`set_input_policy` / `sync_input_habits`).
#[test]
fn r2_key_press_does_zero_disk_io_when_feature_is_on() {
    let settings = r#"{"inputHabits":{"enabled":true},"cloudPrediction":{"enabled":false}}"#;
    let f = Fixture::new(Some(settings), false, "明天\tmt\n下午\txw\n");
    f.session.set_instant_habits(true);
    // Let initial background load finish.
    f.session.sync_input_habits();

    let t = unix_now_secs();
    const CJK: [char; 16] = [
        '甲', '乙', '丙', '丁', '戊', '己', '庚', '辛',
        '壬', '癸', '子', '丑', '寅', '卯', '辰', '巳',
    ];
    let encode = |mut n: u32| -> String {
        let mut s = String::with_capacity(18);
        for _ in 0..6 {
            s.push(CJK[(n & 0xf) as usize]);
            n >>= 4;
        }
        s
    };
    let mut big = String::with_capacity(1_100_000);
    big.push_str("H\t1\t9\tv1\n");
    for i in 0..20_000u32 {
        use std::fmt::Write as _;
        let _ = writeln!(big, "U\t{}\t{}\t1\t{t}", encode(i), encode(i ^ 0x5a5a));
    }
    fs::write(f.dir.join(HABITS_FILE), big.as_bytes()).unwrap();
    let lock_path = f.dir.join(HABITS_LOCK_FILE);
    let _ = fs::remove_file(&lock_path);
    assert!(!lock_path.exists());

    // Key-path operations with NO pending learn must perform zero disk I/O.
    let started = Instant::now();
    f.session.key_left_to_application(XK_LEFT, 0);
    f.session.invalidate_prediction_context();
    f.runtime.clear_prediction_context();
    f.session.discard_prediction_after_delete();
    let _ = f.session.should_bypass_key(XK_LEFT, 0);
    let _ = f.commit_code("mt", 0);
    let key_elapsed = started.elapsed();

    assert!(
        !lock_path.exists(),
        "key-path operations touched disk (created {} in {:?}) with inputHabits.enabled=true!",
        HABITS_LOCK_FILE,
        key_elapsed
    );

    // Focus / keyboard show (`set_input_policy`) DOES read from disk off the key path.
    f.session.set_input_policy(InputContextPolicy::default());
    assert!(
        lock_path.exists(),
        "set_input_policy() should sync habits from disk on focus/keyboard show"
    );
    assert_eq!(f.runtime.input_habits_count(), 20_000);
}

/// R5: Deleting a just-committed typo via `discard_prediction_after_delete()`
/// (called by Android/iOS Backspace and macOS Cmd+Backspace / Cmd+Z) discards
/// the held-back pair instead of learning it, while normal context end still
/// learns valid pairs.
#[test]
fn fault2_03_mobile_backspace_invalidate_learns_deleted_typo() {
    let f = Fixture::new(None, false, "明天\tmt\n错词\tcc\n下午\txw\n");
    f.session.set_instant_habits(true);

    // User types "明天" then typo "错词" (held in pending_learn), then hits Backspace.
    f.commit_code("mt", 0);
    f.commit_code("cc", 0);
    f.session.discard_prediction_after_delete();
    f.runtime.flush_input_habits();

    assert_eq!(
        f.runtime.input_habits_count(),
        0,
        "discard_prediction_after_delete() must discard the deleted typo (count={})!",
        f.runtime.input_habits_count()
    );

    // Normal context end (`invalidate_prediction_context`) still learns valid pairs.
    f.commit_code("mt", 0);
    f.commit_code("xw", 0);
    f.session.invalidate_prediction_context();
    f.runtime.flush_input_habits();
    assert_eq!(f.runtime.input_habits_count(), 1);
}

/// R7 & Small 3: A newer-version header > 128 bytes, a prerelease header
/// (`v2-beta`), or an unreadable header ALWAYS enters read-only mode and is
/// never appended to or overwritten. Explicit `clear_on_disk` (Small 3)
/// replaces the file in every case.
#[test]
fn fault2_04_newer_version_header_over_128_bytes_or_prerelease_overwritten() {
    let dir = ScratchDir::new("v2-long-hdr");
    let t = 1_700_000_000u64;

    // Part A: Running v1 process encounters >128-byte v2 header.
    let mut old_proc = HabitStore::new();
    old_proc.load_from_disk(dir.path(), t);
    let meta_pad = "x".repeat(140);
    let long_v2 = format!("H\t999\t1\tv2\t{meta_pad}\nU\t明天\t下午\t3\t{t}\n");
    fs::write(dir.path().join(HABITS_FILE), long_v2.as_bytes()).unwrap();

    old_proc.learn_pair(None, "旧版", "覆盖", t + 1);
    old_proc.flush_to_disk(dir.path(), t + 1);
    let after_long = fs::read_to_string(dir.path().join(HABITS_FILE)).unwrap();
    assert_eq!(
        after_long, long_v2,
        "v1 process appended to/corrupted a v2 file whose header exceeded 128 bytes!"
    );
    assert!(old_proc.is_read_only_disk());

    // Part B: Prerelease major version header `v2-beta`.
    let dir_b = ScratchDir::new("v2-beta");
    let beta_v2 = format!("H\t50\t1\tv2-beta\nU\t明天\t下午\t3\t{t}\n");
    fs::write(dir_b.path().join(HABITS_FILE), beta_v2.as_bytes()).unwrap();
    let mut beta_proc = HabitStore::new();
    beta_proc.load_from_disk(dir_b.path(), t);
    assert!(beta_proc.is_read_only_disk());
    beta_proc.learn_pair(None, "旧版", "覆盖", t + 1);
    beta_proc.flush_to_disk(dir_b.path(), t + 1);
    let after_beta = fs::read_to_string(dir_b.path().join(HABITS_FILE)).unwrap();
    assert_eq!(
        after_beta, beta_v2,
        "v1 process appended to/corrupted a v2-beta file!"
    );

    // Part C: Unreadable header (`H\tbad\tline` and non-header first line) -> read-only!
    let dir_c = ScratchDir::new("unreadable-hdr");
    let corrupt_hdr = format!("H\tnotanumber\t0\tv???\nU\t明天\t下午\t2\t{t}\n");
    fs::write(dir_c.path().join(HABITS_FILE), corrupt_hdr.as_bytes()).unwrap();
    let mut unreadable = HabitStore::new();
    unreadable.load_from_disk(dir_c.path(), t);
    assert!(unreadable.is_read_only_disk());
    unreadable.learn_pair(None, "旧版", "覆盖", t + 1);
    unreadable.flush_to_disk(dir_c.path(), t + 1);
    assert_eq!(
        fs::read_to_string(dir_c.path().join(HABITS_FILE)).unwrap(),
        corrupt_hdr
    );

    // Small 3: Explicit clear replaces the file in every case (v2 or unreadable).
    HabitStore::clear_on_disk(dir.path()).unwrap();
    assert_eq!(HabitStore::count_on_disk(dir.path(), t + 2), 0);
    let cleared = fs::read_to_string(dir.path().join(HABITS_FILE)).unwrap();
    assert!(cleared.starts_with("H\t") && cleared.ends_with("\tv1\n"));
    old_proc.sync_from_disk(dir.path(), t + 2);
    assert!(!old_proc.is_read_only_disk());
    assert_eq!(old_proc.pair_count(), 0);
}

/// R8: A backward clock jump never deletes habits, and timestamps from an
/// unsynced clock (before 2020) are never written to disk.
#[test]
fn fault2_05_backward_clock_jump_wipes_all_habits() {
    let dir = ScratchDir::new("clock-back");
    let t_real = 1_798_000_000u64; // Dec 2026
    let t_boot = 1_000u64; // 1970-01-01 before NTP sync

    let mut store = HabitStore::new();
    for i in 0..50u64 {
        store.learn_pair(None, &format!("词{i}"), &format!("后{i}"), t_real + i);
    }
    store.flush_to_disk(dir.path(), t_real + 60);
    assert_eq!(store.pair_count(), 50);

    // Case A: Running store sees clock jump backwards to 1970 during prune.
    store.prune(t_boot);
    let survived_running_prune = store.pair_count();

    // Case B: Process starts at 1970, loads, learns at unsynced clock, flushes,
    // then NTP restores real clock.
    let mut booted = HabitStore::new();
    booted.load_from_disk(dir.path(), t_boot);
    let loaded_at_boot = booted.pair_count();
    booted.learn_pair(None, "开机", "词", t_boot + 1);
    booted.flush_to_disk(dir.path(), t_boot + 2);

    // Verify no pre-2020 timestamp was written to disk!
    let disk = fs::read_to_string(dir.path().join(HABITS_FILE)).unwrap();
    for line in disk.lines().filter(|l| l.starts_with("U\t") || l.starts_with("B\t")) {
        let ts: u64 = line.split('\t').last().unwrap().parse().unwrap();
        assert!(
            ts >= 1_577_836_800,
            "unsynced pre-2020 timestamp ({ts}) was written to disk: {line}"
        );
    }

    let mut after_ntp = booted;
    after_ntp.prune(t_real + 120);
    let survived_after_ntp = after_ntp.pair_count();

    assert!(
        survived_running_prune == 50 && loaded_at_boot == 50 && survived_after_ntp >= 50,
        "backward clock jump wiped habits: survived_running_prune={survived_running_prune}, loaded_at_boot={loaded_at_boot}, survived_after_ntp={survived_after_ntp}"
    );
}

/// R9: Loading a 50 MB file reads at most the last 4 MB line by line, keeping
/// both peak heap and resident heap after loading strictly bound to `max_pairs`.
#[test]
fn fault2_06_50mb_file_startup_time_and_unbounded_heap() {
    let dir = ScratchDir::new("50mb");
    let t = 1_700_000_000u64;
    let path = dir.path().join(HABITS_FILE);

    {
        let mut f = std::io::BufWriter::new(fs::File::create(&path).unwrap());
        writeln!(f, "H\t1\t0\tv1").unwrap();
        const CJK: [char; 16] = [
            '甲', '乙', '丙', '丁', '戊', '己', '庚', '辛',
            '壬', '癸', '子', '丑', '寅', '卯', '辰', '巳',
        ];
        let encode = |mut n: u64| -> String {
            let mut s = String::with_capacity(18);
            for _ in 0..6 {
                s.push(CJK[(n & 0xf) as usize]);
                n >>= 4;
            }
            s
        };
        let mut written = 10usize;
        let mut i = 0u64;
        while written < 50 * 1024 * 1024 {
            let k = encode(i);
            let v = encode(i.wrapping_mul(2654435761) ^ 0x5a5a5a);
            let line = format!("U\t{k}\t{v}\t1\t{t}\n");
            f.write_all(line.as_bytes()).unwrap();
            written += line.len();
            i += 1;
        }
        f.flush().unwrap();
    }
    let file_mb = fs::metadata(&path).unwrap().len() as f64 / (1024.0 * 1024.0);

    let baseline = LIVE_BYTES.load(Ordering::Relaxed);
    PEAK_BYTES.store(baseline, Ordering::Relaxed);
    let started = Instant::now();
    // Simulate iOS store limit (4,000 pairs) loading a 50 MB file:
    let mut store = HabitStore::with_limit(4_000);
    store.load_from_disk(dir.path(), t);
    let load_ms = started.elapsed().as_secs_f64() * 1000.0;
    let peak_delta_mb = PEAK_BYTES.load(Ordering::Relaxed).saturating_sub(baseline) as f64
        / (1024.0 * 1024.0);
    let live_delta_mb = LIVE_BYTES.load(Ordering::Relaxed).saturating_sub(baseline) as f64
        / (1024.0 * 1024.0);

    eprintln!(
        "50MB_LOAD_MEASURE: file={file_mb:.2}MB | load_ms={load_ms:.1}ms | peak_heap_delta={peak_delta_mb:.2}MB | live_after={live_delta_mb:.2}MB | pairs={}",
        store.pair_count()
    );

    assert_eq!(store.pair_count(), 4_000);
    assert!(
        peak_delta_mb < 30.0 && live_delta_mb < 1.5,
        "50 MB file caused unbounded heap: peak_heap_delta={peak_delta_mb:.2} MB, live_after={live_delta_mb:.2} MB"
    );
    if !cfg!(debug_assertions) {
        assert!(
            load_ms < 500.0,
            "50 MB file load too slow in release: load_ms={load_ms:.1} ms"
        );
    }
}

/// R9: A FIFO (named pipe) at `.keytao-input-habits` or `.keytao-input-habits.lock`
/// never blocks `count_on_disk`, `flush_to_disk`, or `clear_on_disk`.
#[cfg(unix)]
#[test]
fn fault2_07_fifo_hangs_count_and_flush() {
    let dir = ScratchDir::new("fifo");
    let t = 1_700_000_000u64;
    let habits_fifo = dir.path().join(HABITS_FILE);
    let c_path = std::ffi::CString::new(habits_fifo.to_str().unwrap()).unwrap();
    let rc = unsafe { libc::mkfifo(c_path.as_ptr(), 0o600) };
    assert_eq!(rc, 0, "mkfifo failed");

    let (tx, rx) = mpsc::channel();
    let dir_clone = dir.path().to_path_buf();
    std::thread::spawn(move || {
        let count = HabitStore::count_on_disk(&dir_clone, t);
        let mut store = HabitStore::new();
        store.learn_pair(None, "明天", "下午", t);
        store.flush_to_disk(&dir_clone, t);
        let cleared = HabitStore::clear_on_disk(&dir_clone);
        let _ = tx.send((count, cleared.is_err()));
    });

    let finished = rx.recv_timeout(Duration::from_millis(500));
    if finished.is_err() {
        let _ = fs::OpenOptions::new().write(true).open(&habits_fifo);
    }

    let (count, clear_failed) = finished.expect("FIFO hung count/flush/clear!");
    assert_eq!(count, 0);
    assert!(clear_failed, "clear_on_disk must refuse a FIFO");
}

/// R3: On Linux X11, bypassing a prediction overlay hides the panel and
/// notifies core via `key_left_to_application` so the overlay is never stuck.
#[test]
fn fault2_08_x11_bypass_condition_hides_prediction_overlay() {
    let f = Fixture::new(None, false, "");
    f.commit_code(smoke_fixture::CODE, 0);
    f.commit_code(smoke_fixture::CODE, 1);
    f.session.invalidate_prediction_context();

    f.drain_arrivals();
    f.commit_code(smoke_fixture::CODE, 0);
    let before_state = f.wait_overlay();
    assert!(before_state.prediction && before_state.cloud_focused);

    // Exact guard in `crates/keytao-linux-ime/src/x11_backend.rs` (`should_hide_panel_on_bypass`):
    let x11_takes_bypass = should_bypass_empty_composition(XK_BACK_SPACE, 0, &before_state);
    let x11_hides_panel = before_state.preedit.is_empty()
        && (before_state.candidates.is_empty() || before_state.prediction);
    assert!(x11_takes_bypass && x11_hides_panel);

    f.session.key_left_to_application(XK_BACK_SPACE, 0);
    assert!(
        !f.session.peek_state().prediction,
        "key_left_to_application must dismiss prediction overlay in core"
    );
}

/// Small 1: Key releases (including solo-Shift / chord releases) while a
/// prediction overlay is visible fall through to Rime without desyncing core
/// vs returned state.
#[test]
fn small_1_key_release_with_active_overlay_preserves_solo_shift() {
    const XK_SHIFT_L: u32 = 0xffe1;
    let f = Fixture::new(None, false, "明天\tmt\n下午\txw\n");
    f.commit_code("mt", 0);
    f.commit_code("xw", 0);
    f.session.invalidate_prediction_context();

    f.drain_arrivals();
    f.commit_code("mt", 0);
    let ov = f.wait_overlay();
    assert!(ov.prediction && ov.cloud_focused);

    // A release-only Shift_L while the overlay is visible falls through to Rime
    // while keeping returned state and core state strictly in sync.
    let rel = f
        .session
        .process_key_result(XK_SHIFT_L, RIME_RELEASE_MASK)
        .unwrap();
    assert!(rel.state.prediction && f.session.peek_state().prediction);
    assert_eq!(rel.state.ascii_mode, f.session.peek_state().ascii_mode);

    // A solo-Shift tap while an overlay is visible reaches Rime cleanly.
    let tap = f
        .session
        .process_keys_result(&[(XK_SHIFT_L, 0), (XK_SHIFT_L, RIME_RELEASE_MASK)])
        .unwrap();
    assert_eq!(tap.state.ascii_mode, f.session.peek_state().ascii_mode);
    assert_eq!(tap.state.prediction, f.session.peek_state().prediction);
}

/// Small 2: Hardlinks (`nlink > 1`) are rejected on append on Unix so an
/// attacker-linked target file is never appended to or chmodded.
#[cfg(unix)]
#[test]
fn small_2_hardlink_rejected_on_append() {
    use std::os::unix::fs::PermissionsExt;

    let dir = ScratchDir::new("hardlink");
    let t = 1_700_000_000u64;
    let target = dir.path().join("target.txt");
    let initial = format!("H\t1\t0\tv1\nU\t原词\t原值\t1\t{t}\n");
    fs::write(&target, initial.as_bytes()).unwrap();
    fs::set_permissions(&target, fs::Permissions::from_mode(0o644)).unwrap();
    fs::hard_link(&target, dir.path().join(HABITS_FILE)).unwrap();

    let mut store = HabitStore::new();
    store.load_from_disk(dir.path(), t);
    store.learn_pair(None, "新词", "新值", t + 1);
    store.flush_to_disk(dir.path(), t + 1);

    assert_eq!(
        fs::read_to_string(&target).unwrap(),
        initial,
        "append followed hardlink and mutated linked target file!"
    );
    assert_eq!(
        fs::metadata(&target).unwrap().permissions().mode() & 0o777,
        0o644,
        "append chmodded hardlinked target file!"
    );
}

// ============================================================================
// ALTERNATE-INPUT VERIFICATION OF M1–M14 & QUESTIONS 2–5
// ============================================================================

#[test]
fn verify2_m1_m2_other_keys_modifiers_and_habits_off() {
    let off_settings = r#"{"inputHabits":{"enabled":false},"cloudPrediction":{"enabled":false}}"#;
    let f_off = Fixture::new(Some(off_settings), false, "明天\tmt\n下午\txw\n");
    f_off.commit_code("mt", 0);
    f_off.commit_code("xw", 0);
    f_off.session.invalidate_prediction_context();
    f_off.runtime.flush_input_habits();
    assert_eq!(f_off.runtime.input_habits_count(), 0);
    f_off.drain_arrivals();
    f_off.commit_code("mt", 0);
    assert!(f_off.arrivals.recv_timeout(Duration::from_millis(550)).is_err());
    assert!(!f_off.session.peek_state().prediction);
    assert!(f_off.session.should_bypass_key(XK_TAB, 0));
    assert!(f_off.session.should_bypass_key(XK_DOWN, 0));
    assert!(f_off.session.should_bypass_key(XK_ESCAPE, 0));
    assert!(f_off.session.should_bypass_key(XK_SPACE, 0));
    assert!(f_off.session.should_bypass_key(XK_RETURN, 0));
    drop(f_off);

    let f = Fixture::new(
        Some(r#"{"cloudPrediction":{"enabled":false}}"#),
        false,
        "明天\tmt\n下午\txw\n",
    );
    f.commit_code("mt", 0);
    f.commit_code("xw", 0);
    f.session.invalidate_prediction_context();

    let show_habit = || -> ImeState {
        f.drain_arrivals();
        f.commit_code("mt", 0);
        let ov = f.wait_overlay();
        assert!(ov.prediction && ov.cloud_focused);
        ov
    };

    let ov = show_habit();
    for (sym, mods) in [
        (XK_TAB, RIME_MOD_SHIFT),
        (XK_TAB, RIME_MOD_CONTROL),
        (XK_TAB, RIME_MOD_ALT),
        (XK_TAB, RIME_MOD_SUPER),
        (XK_DOWN, RIME_MOD_SHIFT),
        (XK_DOWN, RIME_MOD_ALT),
        (XK_ESCAPE, RIME_MOD_SHIFT),
        (XK_ESCAPE, RIME_MOD_CONTROL),
    ] {
        assert_eq!(prediction_list_key_action(sym, mods, &ov, false), None);
    }
    for sym in [XK_TAB, XK_LEFT, XK_RIGHT, XK_UP, XK_DOWN, XK_ESCAPE, b'1' as u32] {
        assert!(prediction_list_key_action(sym, 0, &ov, false).is_some());
        assert!(prediction_list_key_action(sym, RIME_MOD_LOCK, &ov, false).is_some());
    }
    assert_eq!(
        prediction_list_key_action(b'2' as u32, 0, &ov, false),
        None,
        "digit above count (len=1) must not belong to list"
    );
    assert_eq!(
        prediction_list_key_action(XK_DELETE, RIME_MOD_CONTROL, &ov, false),
        Some(PredictionListKeyAction::ForgetHabit)
    );
    for (sym, mods) in [
        (XK_BACK_SPACE, 0),
        (XK_DELETE, 0),
        (XK_HOME, 0),
        (XK_END, 0),
        (b'c' as u32, RIME_MOD_SUPER),
        (b'v' as u32, RIME_MOD_SUPER),
    ] {
        assert!(should_bypass_empty_composition(sym, mods, &ov));
    }
    // Digit '1' commits the single habit suggestion "下午".
    let res = f.session.process_key_result(b'1' as u32, 0).unwrap();
    assert!(res.accepted && !res.state.prediction);
    assert_eq!(res.state.committed.as_deref(), Some("下午"));
    assert!(!f.session.peek_state().prediction);

    let _ov = show_habit();
    for sym in [XK_TAB, XK_DOWN, XK_ESCAPE, b'a' as u32, XK_SPACE] {
        let rel = f
            .session
            .process_key_result(sym, RIME_RELEASE_MASK)
            .unwrap();
        assert!(
            rel.state.prediction && f.session.peek_state().prediction,
            "release of {sym:#x} hid habit overlay!"
        );
    }
    let tab = f
        .session
        .process_key_result(XK_TAB, RIME_MOD_LOCK)
        .unwrap();
    assert!(tab.accepted && tab.state.committed.as_deref() == Some("下午"));
}

#[test]
fn verify2_m4_three_sessions_and_bigram_clear() {
    let f = Fixture::new(None, false, "公司\tgs\n明天\tmt\n下午\txw\n开会\tkh\n");
    let s2 = f.runtime.create_session().unwrap();
    let s3 = f.runtime.create_session().unwrap();
    let commit = |s: &ImeRuntimeSession, code: &str| {
        let keys: Vec<_> = code.bytes().map(|b| (u32::from(b), 0)).collect();
        s.process_keys_result(&keys).unwrap();
        s.select_candidate_on_page(0).unwrap()
    };

    commit(&f.session, "gs");
    commit(&f.session, "mt");
    commit(&f.session, "xw");
    commit(&s2, "mt");
    commit(&s2, "kh");
    commit(&s3, "gs");
    commit(&s3, "mt");

    f.runtime.clear_input_habits().unwrap();
    f.session.invalidate_prediction_context();
    s2.invalidate_prediction_context();
    s3.invalidate_prediction_context();
    f.runtime.flush_input_habits();

    assert_eq!(f.runtime.input_habits_count(), 0);
    assert_eq!(HabitStore::count_on_disk(&f.dir, unix_now_secs()), 0);
}

#[cfg(unix)]
#[test]
fn verify2_m6_symlinks_directories_and_damaged_lines() {
    use std::os::unix::fs::symlink;

    let t = 1_700_000_000u64;

    let dir_f = ScratchDir::new("folder-file");
    fs::create_dir(dir_f.path().join(HABITS_FILE)).unwrap();
    let mut store = HabitStore::new();
    store.load_from_disk(dir_f.path(), t);
    store.learn_pair(None, "明天", "下午", t);
    store.flush_to_disk(dir_f.path(), t);
    assert_eq!(store.pair_count(), 1);
    assert_eq!(HabitStore::count_on_disk(dir_f.path(), t), 0);
    assert!(HabitStore::clear_on_disk(dir_f.path()).is_err());

    let dir_l = ScratchDir::new("folder-lock");
    fs::create_dir(dir_l.path().join(HABITS_LOCK_FILE)).unwrap();
    let mut store = HabitStore::new();
    store.load_from_disk(dir_l.path(), t);
    store.learn_pair(None, "明天", "下午", t);
    store.flush_to_disk(dir_l.path(), t);
    assert_eq!(store.pair_count(), 1);
    assert!(HabitStore::clear_on_disk(dir_l.path()).is_err());

    let dir_s = ScratchDir::new("rel-dangling-sym");
    symlink("nonexistent-target.txt", dir_s.path().join(HABITS_FILE)).unwrap();
    let mut store = HabitStore::new();
    store.learn_pair(None, "明天", "下午", t);
    store.flush_to_disk(dir_s.path(), t);
    assert!(!dir_s.path().join("nonexistent-target.txt").exists());
    assert!(HabitStore::clear_on_disk(dir_s.path()).is_err());

    let dir_d = ScratchDir::new("damaged");
    let mut raw = Vec::new();
    raw.extend_from_slice(b"H\t1\t0\tv1\n");
    raw.extend_from_slice(format!("U\t明天\t下午\t2\t{t}\n").as_bytes());
    raw.extend_from_slice(format!("U\t含\0空\t值\t1\t{t}\n").as_bytes());
    raw.extend_from_slice(b"U\t\xff\xfe\xfd\t\x80\x81\t1\t1700000000\n");
    raw.extend_from_slice(b"U\t");
    raw.resize(raw.len() + 200_000, b'A');
    raw.extend_from_slice(b"\tB\t1\t1700000000\n");
    raw.extend_from_slice(format!("U\t今天\t开会\t1\t{t}\r\n").as_bytes());
    raw.extend_from_slice(b"U\t\xe6\x98\x8e");
    fs::write(dir_d.path().join(HABITS_FILE), &raw).unwrap();

    let mut store = HabitStore::new();
    store.load_from_disk(dir_d.path(), t);
    assert_eq!(store.pair_count(), 2);
    assert_eq!(store.suggest(&ctx(None, "明天", "明天"), t), vec!["下午"]);
    assert_eq!(store.suggest(&ctx(None, "今天", "今天"), t), vec!["开会"]);
}

#[test]
fn verify2_m12_dedup_fullwidth_and_in_use_guard() {
    let settings = r#"{"cloudPrediction":{"enabled":true,"delayMs":80,"composing":false}}"#;
    let f = Fixture::new(Some(settings), true, "明天\tmt\n下午\txw\n开会\tkh\n");
    let requests = f.requests.as_ref().unwrap();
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

    let commit = f.commit_code("mt", 0);
    assert_eq!(commit.candidates[0].text, "下午");
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    let loading = f.wait_overlay();
    assert!(loading.prediction_loading);
    assert_eq!(loading.candidates[0].text, "下午");
    req.reply.send(Ok(items(&["  下午……", "晚上"]))).unwrap();
    let merged = f.wait_overlay();
    assert!(!merged.prediction_loading);
    let texts: Vec<&str> = merged.candidates.iter().map(|c| c.text.as_str()).collect();
    assert_eq!(texts, vec!["  下午……", "晚上"]);
    assert_eq!(merged.prediction_source, Some(PredictionSource::Ai));

    f.session.invalidate_prediction_context();
    let commit = f.commit_code("mt", 0);
    assert_eq!(commit.prediction_source, Some(PredictionSource::Habit));
    let req = requests.recv_timeout(TIMEOUT).unwrap();
    let loading = f.wait_overlay();
    assert!(loading.prediction_loading);
    f.session.mark_prediction_in_use();
    assert!(!f.session.peek_state().prediction_loading);
    req.reply.send(Ok(items(&["新词"]))).unwrap();
    std::thread::sleep(Duration::from_millis(120));
    let still_habit = f.session.peek_state();
    assert_eq!(still_habit.prediction_source, Some(PredictionSource::Habit));
    assert_eq!(still_habit.candidates[0].text, "下午");
    assert!(!still_habit.prediction_loading);
}

#[test]
fn verify2_m14_other_languages_emoji_and_word_boundaries() {
    for ok in ["❤️‍🔥", "🤦‍♂️", "👍🏽", "ありがとう", "カタカナ", "ㄅㄆㄇ"] {
        assert!(is_valid_value(ok), "expected `{ok}` to be valid");
        assert!(is_valid_key(ok), "expected `{ok}` to be valid key");
    }
    for punct in ["‧", "･", "｡", "､", "「」", "——", "……"] {
        assert!(!is_valid_value(punct), "punctuation `{punct}` must be rejected");
    }

    let mut store = HabitStore::new();
    let t = 1_700_000_000u64;
    store.learn_pair(None, "on", "click", t);
    store.learn_pair(None, "in", "time", t);
    assert!(store.suggest(&ctx(None, "button", "button"), t).is_empty());
    assert!(store.suggest(&ctx(None, "login", "login"), t).is_empty());
    assert_eq!(
        store.suggest(&ctx(None, "turn on", "turn on"), t),
        vec!["click"]
    );
}
