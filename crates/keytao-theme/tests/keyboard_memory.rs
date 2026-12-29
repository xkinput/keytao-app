use std::alloc::{GlobalAlloc, Layout, System};
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering::Relaxed};
use std::time::{SystemTime, UNIX_EPOCH};

use keytao_theme::{
    keyboard_store as k,
    mobile_layout::resolve_mobile_layout_from_paths as resolve_layout,
};

struct CountingAlloc;

static CUR: AtomicUsize = AtomicUsize::new(0);
static PEAK: AtomicUsize = AtomicUsize::new(0);

fn record_alloc(n: usize) {
    let cur = CUR.fetch_add(n, Relaxed) + n;
    PEAK.fetch_max(cur, Relaxed);
}

unsafe impl GlobalAlloc for CountingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        record_alloc(layout.size());
        System.alloc(layout)
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        CUR.fetch_sub(layout.size(), Relaxed);
        System.dealloc(ptr, layout)
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        record_alloc(new_size);
        CUR.fetch_sub(layout.size(), Relaxed);
        System.realloc(ptr, layout, new_size)
    }
}

#[global_allocator]
static ALLOC: CountingAlloc = CountingAlloc;

const MB: usize = 1024 * 1024;
const MAX_KEPT_BYTES: usize = MB; // 1 MB headroom over 0.5 MB release goal
const MAX_PEAK_0_BYTES: usize = 12 * MB; // 12 MB headroom over 8 MB release goal
const MAX_GROWTH_PER_USER_KB_BYTES: usize = 600 * 1024; // ~0.6 MB headroom over 0.3 MB release goal

struct Stats {
    peak_delta: usize,
    kept_after: usize,
}

fn measure<T>(baseline: usize, f: impl FnOnce() -> T) -> Stats {
    let before = CUR.load(Relaxed);
    PEAK.store(before, Relaxed);
    let result = f();
    // Keep result alive until after peak is observed (matches kbmem, including returned Vec/layout).
    let peak = PEAK.load(Relaxed).saturating_sub(before);
    drop(result);
    let kept_after = CUR.load(Relaxed).saturating_sub(baseline);
    Stats {
        peak_delta: peak,
        kept_after,
    }
}

fn temp_dir(tag: &str) -> PathBuf {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!(
        "keytao-kb-mem-{tag}-{}-{nonce}",
        std::process::id()
    ));
    fs::create_dir_all(dir.join("keyboards")).unwrap();
    dir
}

fn mb(bytes: usize) -> f64 {
    bytes as f64 / MB as f64
}

#[test]
fn keyboard_operations_stay_within_memory_budget() {
    // Establish baseline after test harness initialization.
    let baseline = CUR.load(Relaxed);

    // Phase 1: 0 user keyboards.
    let dir0 = temp_dir("zero");
    let path0 = dir0.join("keyboard.yaml");

    let s_resolve_empty_0 = measure(baseline, || resolve_layout(None, Some(&path0)).unwrap());
    let s_apply_builtin_0 = measure(baseline, || {
        k::apply_keyboard(&path0, "keytao.pinyin9").unwrap()
    });
    let s_resolve_builtin_0 = measure(baseline, || resolve_layout(None, Some(&path0)).unwrap());
    let s_list_0 = measure(baseline, || k::list_keyboards(&path0).unwrap());
    let s_rec_0 = measure(baseline, || {
        k::recommended_keyboard_for_schema(&path0, "pinyin").unwrap()
    });
    let s_export_0 = measure(baseline, || {
        k::export_keyboard(&path0, "keytao.pinyin9").unwrap()
    });
    let s_doc_0 = measure(baseline, || {
        k::get_keyboard_document(&path0, "keytao.pinyin9").unwrap()
    });
    let exported = k::export_keyboard(&path0, "keytao.pinyin9").unwrap();
    let s_preview_import_0 = measure(baseline, || {
        k::preview_keyboard_import(&path0, &exported.share_string).unwrap()
    });
    let s_import_0 = measure(baseline, || {
        k::import_keyboard(&path0, &exported.share_string, false).unwrap()
    });
    let s_dup_0 = measure(baseline, || {
        k::duplicate_keyboard(&path0, "keytao.pinyin9", Some("Dup0")).unwrap()
    });
    let imported_id = k::list_keyboards(&path0)
        .unwrap()
        .into_iter()
        .find(|kb| !kb.built_in)
        .unwrap()
        .id;
    let s_rename_0 = measure(baseline, || {
        k::rename_keyboard(&path0, &imported_id, "Renamed0").unwrap()
    });
    let doc_json = k::get_keyboard_document(&path0, &imported_id)
        .unwrap()
        .layout_json;
    let s_save_0 = measure(baseline, || {
        k::save_keyboard_document(&path0, &imported_id, &doc_json, true).unwrap()
    });
    let s_apply_user_0 = measure(baseline, || {
        k::apply_keyboard(&path0, &imported_id).unwrap()
    });
    let s_resolve_user_0 = measure(baseline, || resolve_layout(None, Some(&path0)).unwrap());
    let s_delete_0 = measure(baseline, || {
        k::delete_keyboard(&path0, &imported_id).unwrap()
    });
    drop(doc_json);
    drop(exported);

    for (name, stats) in [
        ("resolve(empty, 0)", &s_resolve_empty_0),
        ("apply(built-in, 0)", &s_apply_builtin_0),
        ("resolve(built-in, 0)", &s_resolve_builtin_0),
        ("list(0)", &s_list_0),
        ("recommended(0)", &s_rec_0),
        ("export(0)", &s_export_0),
        ("get_document(0)", &s_doc_0),
        ("preview_import(0)", &s_preview_import_0),
        ("import(0)", &s_import_0),
        ("duplicate(0)", &s_dup_0),
        ("rename(0)", &s_rename_0),
        ("save(0)", &s_save_0),
        ("apply(user, 0)", &s_apply_user_0),
        ("resolve(user, 0)", &s_resolve_user_0),
        ("delete(0)", &s_delete_0),
    ] {
        assert!(
            stats.kept_after <= MAX_KEPT_BYTES,
            "{name} kept {:.2} MB > {:.2} MB",
            mb(stats.kept_after),
            mb(MAX_KEPT_BYTES)
        );
        assert!(
            stats.peak_delta <= MAX_PEAK_0_BYTES,
            "{name} peak {:.2} MB > {:.2} MB",
            mb(stats.peak_delta),
            mb(MAX_PEAK_0_BYTES)
        );
    }

    let _ = fs::remove_dir_all(&dir0);

    // Phase 2: 10 user keyboards.
    let dir10 = temp_dir("ten");
    let path10 = dir10.join("keyboard.yaml");
    let mut user_ids = Vec::new();
    for i in 0..10 {
        let created = k::duplicate_keyboard(&path10, "keytao.pinyin9", Some(&format!("N{i}")))
            .unwrap();
        user_ids.push(created.id);
    }

    let s_resolve_empty_10 = measure(baseline, || resolve_layout(None, Some(&path10)).unwrap());
    let s_apply_builtin_10 = measure(baseline, || {
        k::apply_keyboard(&path10, "keytao.pinyin9").unwrap()
    });
    let s_resolve_builtin_10 = measure(baseline, || resolve_layout(None, Some(&path10)).unwrap());
    let s_list_10 = measure(baseline, || k::list_keyboards(&path10).unwrap());
    let s_apply_user_10 = measure(baseline, || {
        k::apply_keyboard(&path10, &user_ids[0]).unwrap()
    });
    let s_resolve_user_10 = measure(baseline, || resolve_layout(None, Some(&path10)).unwrap());

    let max_peak_10 = MAX_PEAK_0_BYTES + 10 * MAX_GROWTH_PER_USER_KB_BYTES;
    for (name, stats, peak_0) in [
        ("resolve(empty, 10)", &s_resolve_empty_10, s_resolve_empty_0.peak_delta),
        ("apply(built-in, 10)", &s_apply_builtin_10, s_apply_builtin_0.peak_delta),
        ("resolve(built-in, 10)", &s_resolve_builtin_10, s_resolve_builtin_0.peak_delta),
        ("list(10)", &s_list_10, s_list_0.peak_delta),
        ("apply(user, 10)", &s_apply_user_10, s_apply_user_0.peak_delta),
        ("resolve(user, 10)", &s_resolve_user_10, s_resolve_user_0.peak_delta),
    ] {
        assert!(
            stats.kept_after <= MAX_KEPT_BYTES,
            "{name} kept {:.2} MB > {:.2} MB",
            mb(stats.kept_after),
            mb(MAX_KEPT_BYTES)
        );
        assert!(
            stats.peak_delta <= max_peak_10,
            "{name} peak {:.2} MB > {:.2} MB",
            mb(stats.peak_delta),
            mb(max_peak_10)
        );
        let growth = stats.peak_delta.saturating_sub(peak_0);
        assert!(
            growth <= 10 * MAX_GROWTH_PER_USER_KB_BYTES,
            "{name} grew by {:.2} MB for 10 user keyboards (limit {:.2} MB)",
            mb(growth),
            mb(10 * MAX_GROWTH_PER_USER_KB_BYTES)
        );
    }

    let _ = fs::remove_dir_all(&dir10);
}
