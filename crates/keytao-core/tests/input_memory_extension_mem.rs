//! Peak memory probe (matching `kbmem`'s CountingAlloc pattern) for the
//! keyboard extension / IME `memory_idle_step` (snapshot, 1,000-word part
//! take-in, clear) on a 50,000-word dictionary.
//! Requirement: the extension's peak memory must not grow by more than 2 MB.

use keytao_core::{memory_mailbox, ImeRuntime};
use std::alloc::{GlobalAlloc, Layout, System};
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

struct CountingAlloc;
static CUR: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

fn add(n: usize) {
    let c = CUR.fetch_add(n, Relaxed) + n;
    PEAK.fetch_max(c, Relaxed);
}

unsafe impl GlobalAlloc for CountingAlloc {
    unsafe fn alloc(&self, l: Layout) -> *mut u8 {
        add(l.size());
        System.alloc(l)
    }
    unsafe fn dealloc(&self, p: *mut u8, l: Layout) {
        CUR.fetch_sub(l.size(), Relaxed);
        System.dealloc(p, l)
    }
    unsafe fn realloc(&self, p: *mut u8, l: Layout, n: usize) -> *mut u8 {
        add(n);
        CUR.fetch_sub(l.size(), Relaxed);
        System.realloc(p, l, n)
    }
}

#[global_allocator]
static ALLOC: CountingAlloc = CountingAlloc;

fn mb(bytes: usize) -> f64 {
    bytes as f64 / (1024.0 * 1024.0)
}

#[cfg(unix)]
fn max_rss_mb() -> f64 {
    unsafe {
        let mut usage: libc::rusage = std::mem::zeroed();
        libc::getrusage(libc::RUSAGE_SELF, &mut usage);
        #[cfg(target_os = "macos")]
        {
            usage.ru_maxrss as f64 / (1024.0 * 1024.0)
        }
        #[cfg(not(target_os = "macos"))]
        {
            usage.ru_maxrss as f64 / 1024.0
        }
    }
}

#[cfg(not(unix))]
fn max_rss_mb() -> f64 {
    0.0
}

struct TempDir(PathBuf);
impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

#[test]
fn extension_mailbox_steps_stay_under_2mb_peak_growth_on_50k_dict() {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let dir = TempDir(std::env::temp_dir().join(format!(
        "keytao-ext-mem-{}-{nanos}",
        std::process::id()
    )));
    let user = dir.0.join("user");
    let shared = dir.0.join("shared");
    std::fs::create_dir_all(&user).unwrap();
    std::fs::create_dir_all(&shared).unwrap();
    keytao_core::mark_windows_rime_build_repair_complete(&user).unwrap();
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
        "schema:\n  schema_id: keytao\n  name: ExtMem50k\n  version: '1.0'\nengine:\n  processors: [speller, selector, express_editor]\n  segmentors: [abc_segmentor]\n  translators: [table_translator]\ntranslator:\n  dictionary: mem_dict\n  enable_user_dict: true\nspeller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n",
    )
    .unwrap();
    std::fs::write(
        user.join("mem_dict.dict.yaml"),
        "---\nname: mem_dict\nversion: '1.0'\nsort: by_weight\n...\nhello\ta\t1\n",
    )
    .unwrap();

    // Seed 50,000 words into live LevelDB via mailbox `in/` BEFORE measurement.
    let mut seed_snap = String::with_capacity(50_000 * 40);
    seed_snap.push_str("# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t60000\n#@/user_id\tbench\n# no comment\n");
    for i in 0..50_000usize {
        use std::fmt::Write as _;
        let c1 = (b'a' + (i % 26) as u8) as char;
        let c2 = (b'a' + ((i / 26) % 26) as u8) as char;
        let c3 = (b'a' + ((i / 676) % 26) as u8) as char;
        let c4 = (b'a' + ((i / 17576) % 26) as u8) as char;
        let _ = writeln!(seed_snap, "{c1}{c2} {c3}{c4} \t常用词条{i}\tc=3 d=2.5 t={}", 10_000 + i);
    }
    let key = memory_mailbox::DEFAULT_RUNTIME_KEY;
    memory_mailbox::write_import_parts(&user, key, &[seed_snap]).unwrap();
    {
        let rt = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
        rt.init().unwrap();
        // The start does not wait for waiting parts: they are taken in at the next pause.
        assert!(memory_mailbox::has_import_parts(&user, key));
        rt.set_memory_idle_ms(0);
        rt.memory_idle_step();
        rt.shutdown().unwrap();
    }
    assert!(!memory_mailbox::has_import_parts(&user, key));

    // Prepare a 1,000-word delta part on disk before resetting peak counters.
    let mut part_1k = String::with_capacity(1_000 * 44);
    part_1k.push_str("# Rime user dictionary\n#@/db_name\tmem_dict\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t61000\n#@/user_id\tcloud\n# no comment\n");
    for i in 0..1_000usize {
        use std::fmt::Write as _;
        let _ = writeln!(part_1k, "zz aa \t新词{i}\tc=2 d=1.5 t={}", 60_000 + i);
    }

    let runtime = ImeRuntime::with_dirs(&user, shared.to_string_lossy()).with_ime_host();
    runtime.set_memory_idle_ms(0);
    runtime.set_memory_snapshot_interval_ms(0);
    runtime.init_without_deploy().unwrap();
    let session = runtime.create_session().unwrap();
    assert!(session.process_key_result(b'a' as u32, 0).unwrap().accepted);
    let _ = session.process_key_result(b' ' as u32, 0);

    let measure = |label: &str, f: &dyn Fn()| -> (f64, f64, f64, f64) {
        let base_rust = CUR.load(Relaxed);
        let base_rss = max_rss_mb();
        PEAK.store(base_rust, Relaxed);
        let t0 = Instant::now();
        f();
        let ms = t0.elapsed().as_secs_f64() * 1000.0;
        let peak_mb = mb(PEAK.load(Relaxed).saturating_sub(base_rust));
        let kept_mb = mb(CUR.load(Relaxed).saturating_sub(base_rust));
        let rss_delta = (max_rss_mb() - base_rss).max(0.0);
        println!(
            "[BENCH] ext {label:<16} {ms:6.2}ms  rust_peak_delta={peak_mb:.3}MB  rust_kept_delta={kept_mb:.3}MB  rss_delta={rss_delta:.3}MB"
        );
        (ms, peak_mb, kept_mb, rss_delta)
    };

    // 1. Snapshot 50k LevelDB (hard-links .ldb)
    memory_mailbox::set_enabled(&user, true).unwrap();
    let (_, snap_peak, _, snap_rss) = measure("mailbox_snapshot", &|| {
        runtime.memory_idle_step();
        assert!(memory_mailbox::snapshot_dir(&user, key).join("mem_dict.userdb").is_dir());
    });

    // 2. Take in 1,000-word delta part onto 50k live LevelDB
    memory_mailbox::set_enabled(&user, false).unwrap();
    memory_mailbox::write_import_parts(&user, key, std::slice::from_ref(&part_1k)).unwrap();
    let (_, imp_peak, _, imp_rss) = measure("mailbox_take_1k", &|| {
        runtime.memory_idle_step();
        assert!(!memory_mailbox::has_import_parts(&user, key));
    });

    // 3. Clear 50k userdb (warm-up creates a fresh empty userdb, 0 learned words)
    memory_mailbox::request_clear(&user).unwrap();
    let (_, clr_peak, _, clr_rss) = measure("mailbox_clear", &|| {
        runtime.memory_idle_step();
        assert!(!memory_mailbox::clear_exists(&user));
    });
    assert!(session.process_key_result(b'a' as u32, 0).unwrap().accepted);
    assert_eq!(session.candidate_is_user_phrase_on_page(0), Some(false));
    let _ = session.clear_composition();

    assert!(snap_peak <= 2.0 && snap_rss <= 2.0, "snapshot exceeded 2 MB: peak={snap_peak:.3}MB rss={snap_rss:.3}MB");
    assert!(imp_peak <= 2.0 && imp_rss <= 2.0, "take_in exceeded 2 MB: peak={imp_peak:.3}MB rss={imp_rss:.3}MB");
    assert!(clr_peak <= 2.0 && clr_rss <= 2.0, "clear exceeded 2 MB: peak={clr_peak:.3}MB rss={clr_rss:.3}MB");
    runtime.shutdown().unwrap();
}
