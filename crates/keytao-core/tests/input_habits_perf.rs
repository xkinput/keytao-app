//! Heap memory and lookup/learn/load/key-path latency measurements for
//! `HabitStore` and `ImeRuntimeSession` at full capacity (4,000 pairs for iOS
//! < 1.5 MB; 20,000 pairs for desktop/Android; lookup & learn < 0.1 ms).

#[path = "support/smoke_fixture.rs"]
mod smoke_fixture;

use keytao_core::input_habits::{HabitStore, LookupContext};
use keytao_core::key_policy::XK_LEFT;
use keytao_core::{english_mode, ImeRuntime};
use std::alloc::{GlobalAlloc, Layout, System};
use std::fs;
use std::path::Path;
use std::sync::atomic::{AtomicIsize, Ordering};
use std::time::Instant;

struct CountingAlloc;

static LIVE_BYTES: AtomicIsize = AtomicIsize::new(0);

unsafe impl GlobalAlloc for CountingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let ptr = unsafe { System.alloc(layout) };
        if !ptr.is_null() {
            LIVE_BYTES.fetch_add(layout.size() as isize, Ordering::Relaxed);
        }
        ptr
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) };
        LIVE_BYTES.fetch_sub(layout.size() as isize, Ordering::Relaxed);
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        let new_ptr = unsafe { System.realloc(ptr, layout, new_size) };
        if !new_ptr.is_null() {
            let delta = new_size as isize - layout.size() as isize;
            LIVE_BYTES.fetch_add(delta, Ordering::Relaxed);
        }
        new_ptr
    }
}

#[global_allocator]
static ALLOC: CountingAlloc = CountingAlloc;

const CJK_CHARS: &[char] = &[
    '明', '天', '下', '午', '开', '会', '晚', '上', '吃', '饭', '回', '家', '路', '过', '超', '市',
    '买', '水', '果', '顺', '便', '拿', '快', '递', '周', '末', '一', '起', '去', '公', '园', '散',
    '步', '休', '息', '工', '作', '项', '目', '进', '度', '今', '日', '报', '告', '文', '档', '发',
    '给', '同', '事', '确', '认', '时', '间', '地', '点', '安', '排', '计', '划', '方', '案', '细',
    '节', '问', '题', '解', '决', '办', '法', '思', '路', '建', '议', '反', '馈', '版', '本', '更',
    '新', '测', '试', '通', '知', '消', '息', '记', '录', '资', '料', '数', '据', '表', '格', '图',
    '片', '视', '频', '音', '乐', '书', '籍', '咖', '啡', '茶', '饮', '天', '气', '晴', '朗', '雨',
    '风', '暖', '凉', '春', '夏', '秋', '冬', '早', '晨', '夜', '晚', '星', '期', '月', '份', '年',
];

fn cjk_word(prefix: char, id: usize) -> String {
    let n = CJK_CHARS.len();
    let c1 = CJK_CHARS[id % n];
    let c2 = CJK_CHARS[(id / n) % n];
    let c3 = CJK_CHARS[(id / (n * n)) % n];
    let mut s = String::with_capacity(12);
    s.push(prefix);
    s.push(c1);
    s.push(c2);
    if id >= n * n {
        s.push(c3);
    }
    s
}

fn populate_store(limit: usize, now: u64) -> HabitStore {
    let mut store = HabitStore::with_limit(limit);
    let mut i = 0usize;
    while store.pair_count() < limit {
        let a = cjk_word('词', i / 3);
        let b = cjk_word('后', i % 12);
        let prev = if i % 4 == 0 {
            Some(cjk_word('前', i / 5))
        } else {
            None
        };
        store.learn_pair(prev.as_deref(), &a, &b, now - (i as u64 % 30) * 86_400);
        i += 1;
    }
    store
}

#[test]
fn measure_ios_4000_store_heap_below_1_5_mb_and_20000_latency_below_0_1_ms() {
    let now = 1_700_000_000u64;

    // 1. Measure exact heap bytes for a full 4,000-pair iPhone store.
    let before_4k = LIVE_BYTES.load(Ordering::SeqCst);
    let store_4k = populate_store(4_000, now);
    let after_4k = LIVE_BYTES.load(Ordering::SeqCst);
    let heap_4k = (after_4k - before_4k).max(0) as usize;
    let est_4k = store_4k.estimated_heap_bytes();
    println!(
        "MEMORY_4K | pairs={} | live_heap_bytes={} ({:.2} KB) | estimated_bytes={} ({:.2} KB)",
        store_4k.pair_count(),
        heap_4k,
        heap_4k as f64 / 1024.0,
        est_4k,
        est_4k as f64 / 1024.0,
    );
    assert_eq!(store_4k.pair_count(), 4_000);
    assert!(
        heap_4k < 1_500_000,
        "4,000-pair iPhone store heap {heap_4k} bytes must stay below 1.5 MB"
    );
    // Small 8: `estimated_heap_bytes()` should track actual live heap closely (within 25%).
    let ratio = est_4k as f64 / heap_4k.max(1) as f64;
    assert!(
        (0.75..=1.25).contains(&ratio),
        "estimated_heap_bytes ({est_4k}) drifted too far from live_heap_bytes ({heap_4k}), ratio={ratio:.2}"
    );
    drop(store_4k);

    // 2. Measure full 20,000-pair desktop/Android store heap, lookup latency (avg & max),
    //    hot 1k-follower lookup, and learn latency (avg & max) at the limit edge.
    let before_20k = LIVE_BYTES.load(Ordering::SeqCst);
    let mut store_20k = populate_store(20_000, now);
    let after_20k = LIVE_BYTES.load(Ordering::SeqCst);
    let heap_20k = (after_20k - before_20k).max(0) as usize;
    assert_eq!(store_20k.pair_count(), 20_000);

    // Prepare 1,000 lookup contexts (mix of hits, bigrams, and long-commit suffix lookups).
    let contexts: Vec<LookupContext> = (0..1_000)
        .map(|i| {
            let key = cjk_word('词', i % 500);
            if i % 3 == 0 {
                LookupContext {
                    prev_commit: None,
                    last_commit: format!("今天我们来说一下{key}"),
                    recent_text: format!("今天我们来说一下{key}"),
                }
            } else {
                let prev = cjk_word('前', i % 400);
                LookupContext {
                    prev_commit: Some(prev.clone()),
                    last_commit: key.clone(),
                    recent_text: format!("{prev}{key}"),
                }
            }
        })
        .collect();

    let lookup_iters = 2_000usize;
    let mut lookup_samples_us = Vec::with_capacity(lookup_iters);
    let mut found_total = 0usize;
    for i in 0..lookup_iters {
        let t0 = Instant::now();
        let res = store_20k.suggest(&contexts[i % contexts.len()], now);
        lookup_samples_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
        found_total += res.len();
    }
    assert!(found_total > 0);
    lookup_samples_us.sort_by(f64::total_cmp);
    let lookup_avg_us: f64 = lookup_samples_us.iter().sum::<f64>() / lookup_iters as f64;
    let lookup_p99_us = lookup_samples_us[(lookup_iters * 99) / 100];
    let lookup_max_us = *lookup_samples_us.last().unwrap();

    // Hot key with 1,000 followers.
    let mut hot_store = populate_store(19_000, now);
    for i in 0..1_000usize {
        hot_store.learn_pair(None, "热词", &cjk_word('热', i), now - (i as u64 % 30) * 86_400);
    }
    let hot_ctx = LookupContext {
        prev_commit: None,
        last_commit: "热词".into(),
        recent_text: "热词".into(),
    };
    let t_hot = Instant::now();
    let hot_res = hot_store.suggest(&hot_ctx, now);
    let hot_1k_us = t_hot.elapsed().as_secs_f64() * 1_000_000.0;
    assert_eq!(hot_res.len(), 5);
    drop(hot_store);

    // Measure learning latency at full 20,000 capacity (every insert forces O(log N) eviction).
    let learn_iters = 500usize;
    let mut learn_samples_us = Vec::with_capacity(learn_iters);
    for i in 0..learn_iters {
        let a = cjk_word('新', i);
        let b = cjk_word('续', i % 50);
        let t0 = Instant::now();
        store_20k.learn_pair(None, &a, &b, now + 100 + i as u64);
        learn_samples_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);
    }
    assert_eq!(store_20k.pair_count(), 20_000);
    learn_samples_us.sort_by(f64::total_cmp);
    let learn_avg_us: f64 = learn_samples_us.iter().sum::<f64>() / learn_iters as f64;
    let learn_p99_us = learn_samples_us[(learn_iters * 99) / 100];
    let learn_max_us = *learn_samples_us.last().unwrap();

    println!(
        "PERF_20K  | pairs={} | live_heap_bytes={} ({:.2} MB) | lookup_avg={:.2}us p99={:.2}us max={:.2}us | hot_1k={:.2}us | learn_avg={:.2}us p99={:.2}us max={:.2}us | release={}",
        store_20k.pair_count(),
        heap_20k,
        heap_20k as f64 / (1024.0 * 1024.0),
        lookup_avg_us,
        lookup_p99_us,
        lookup_max_us,
        hot_1k_us,
        learn_avg_us,
        learn_p99_us,
        learn_max_us,
        !cfg!(debug_assertions),
    );

    if !cfg!(debug_assertions) {
        assert!(
            lookup_max_us < 100.0,
            "release lookup max {lookup_max_us:.2} us must be < 100 us (0.1 ms)"
        );
        assert!(
            hot_1k_us < 100.0,
            "release hot 1k lookup {hot_1k_us:.2} us must be < 100 us (0.1 ms)"
        );
        assert!(
            learn_max_us < 100.0,
            "release learn max {learn_max_us:.2} us must be < 100 us (0.1 ms)"
        );
    }

    // 3. Measure full disk load of 20,000 entries.
    let load_dir = std::env::temp_dir().join(format!("keytao-perf-load20k-{}", std::process::id()));
    let _ = fs::remove_dir_all(&load_dir);
    fs::create_dir_all(&load_dir).unwrap();
    store_20k.flush_to_disk(&load_dir, now + 1_000);
    drop(store_20k);

    let before_load = LIVE_BYTES.load(Ordering::SeqCst);
    let t_load = Instant::now();
    let mut reloaded = HabitStore::with_limit(20_000);
    reloaded.load_from_disk(&load_dir, now + 1_000);
    let load_20k_ms = t_load.elapsed().as_secs_f64() * 1000.0;
    let after_load = LIVE_BYTES.load(Ordering::SeqCst);
    let load_20k_heap = (after_load - before_load).max(0) as usize;
    assert_eq!(reloaded.pair_count(), 20_000);
    println!(
        "LOAD_20K  | pairs={} | load_ms={:.2}ms | live_heap_bytes={} ({:.2} MB) | release={}",
        reloaded.pair_count(),
        load_20k_ms,
        load_20k_heap,
        load_20k_heap as f64 / (1024.0 * 1024.0),
        !cfg!(debug_assertions),
    );
    drop(reloaded);
    let _ = fs::remove_dir_all(&load_dir);

    // 4. Measure key path with inputHabits ON vs OFF (release timing, zero disk I/O).
    for enabled in [false, true] {
        let worktree = Path::new(env!("CARGO_MANIFEST_DIR"))
            .ancestors()
            .nth(2)
            .unwrap();
        let scratch = smoke_fixture::scratch_dir(if enabled { "perf-key-on" } else { "perf-key-off" });
        let dir = worktree.join("target").join(scratch.file_name().unwrap());
        smoke_fixture::write(&dir).unwrap();
        fs::write(
            dir.join(english_mode::SETTINGS_FILE),
            format!(
                r#"{{"inputHabits":{{"enabled":{enabled}}},"cloudPrediction":{{"enabled":false}}}}"#
            ),
        )
        .unwrap();
        let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy());
        runtime.init().unwrap();
        let session = runtime.create_session().unwrap();
        session.set_instant_habits(true);
        if enabled {
            // Seed a full 20,000-entry store on disk and load on focus.
            let mut seed = populate_store(20_000, keytao_core::input_habits::unix_now_secs());
            seed.flush_to_disk(&dir, keytao_core::input_habits::unix_now_secs());
            session.sync_input_habits();
        }

        let iters = 200usize;
        let mut key_left_us = Vec::with_capacity(iters);
        let mut bypass_us = Vec::with_capacity(iters);
        for _ in 0..iters {
            let t0 = Instant::now();
            session.key_left_to_application(XK_LEFT, 0);
            key_left_us.push(t0.elapsed().as_secs_f64() * 1_000_000.0);

            let t1 = Instant::now();
            let _ = session.should_bypass_key(XK_LEFT, 0);
            bypass_us.push(t1.elapsed().as_secs_f64() * 1_000_000.0);
        }
        key_left_us.sort_by(f64::total_cmp);
        bypass_us.sort_by(f64::total_cmp);
        let kl_avg = key_left_us.iter().sum::<f64>() / iters as f64;
        let kl_p99 = key_left_us[(iters * 99) / 100];
        let bp_avg = bypass_us.iter().sum::<f64>() / iters as f64;
        let bp_p99 = bypass_us[(iters * 99) / 100];
        println!(
            "KEY_PATH  | enabled={enabled:<5} | key_left_avg={kl_avg:.2}us p99={kl_p99:.2}us | bypass_avg={bp_avg:.2}us p99={bp_p99:.2}us | release={}",
            !cfg!(debug_assertions),
        );
        let _ = runtime.shutdown();
        let _ = fs::remove_dir_all(&dir);
    }
}
