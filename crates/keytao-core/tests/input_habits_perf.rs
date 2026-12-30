//! Heap memory and lookup/learn latency measurements for `HabitStore` at full capacity
//! (4,000 pairs for iOS < 1.5 MB; 20,000 pairs for desktop/Android; lookup & learn < 0.1 ms).

use keytao_core::input_habits::{HabitStore, LookupContext};
use std::alloc::{GlobalAlloc, Layout, System};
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
    drop(store_4k);

    // 2. Measure full 20,000-pair desktop/Android store heap, lookup latency, and learn latency.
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
    let t_lookup = Instant::now();
    let mut found_total = 0usize;
    for i in 0..lookup_iters {
        let res = store_20k.suggest(&contexts[i % contexts.len()], now);
        found_total += res.len();
    }
    let lookup_avg_ms = t_lookup.elapsed().as_secs_f64() * 1000.0 / lookup_iters as f64;
    assert!(found_total > 0);

    // Measure learning latency at full 20,000 capacity (triggers eviction on every new pair).
    let learn_iters = 500usize;
    let t_learn = Instant::now();
    for i in 0..learn_iters {
        let a = cjk_word('新', i);
        let b = cjk_word('续', i % 50);
        store_20k.learn_pair(None, &a, &b, now + 100 + i as u64);
    }
    let learn_avg_ms = t_learn.elapsed().as_secs_f64() * 1000.0 / learn_iters as f64;
    assert_eq!(store_20k.pair_count(), 20_000);

    println!(
        "PERF_20K  | pairs={} | live_heap_bytes={} ({:.2} MB) | lookup_avg_ms={:.5} ms | learn_avg_ms={:.5} ms | release={}",
        store_20k.pair_count(),
        heap_20k,
        heap_20k as f64 / (1024.0 * 1024.0),
        lookup_avg_ms,
        learn_avg_ms,
        !cfg!(debug_assertions),
    );

    if !cfg!(debug_assertions) {
        assert!(
            lookup_avg_ms < 0.1,
            "release lookup avg {lookup_avg_ms:.5} ms must be < 0.1 ms"
        );
        assert!(
            learn_avg_ms < 0.1,
            "release learn avg {learn_avg_ms:.5} ms must be < 0.1 ms"
        );
    }
}
