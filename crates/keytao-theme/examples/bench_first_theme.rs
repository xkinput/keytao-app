//! Repeatable startup benchmark for first theme resolution in a fresh process.
//!
//! Usage:
//!   cargo run --release -p keytao-theme --example bench_first_theme
//!   cargo run --release -p keytao-theme --example bench_first_theme -- --single <theme_dir>

use std::{env, fs, path::Path, process::Command, time::Instant};

#[cfg(target_os = "macos")]
fn phys_footprint_bytes() -> u64 {
    #[repr(C)]
    struct TaskVmInfo {
        virtual_size: u64,
        region_count: i32,
        page_size: i32,
        resident_size: u64,
        resident_size_peak: u64,
        device: u64,
        device_peak: u64,
        internal: u64,
        internal_peak: u64,
        external: u64,
        external_peak: u64,
        reusable: u64,
        reusable_peak: u64,
        purgeable_volatile_pmap: u64,
        purgeable_volatile_resident: u64,
        purgeable_volatile_virtual: u64,
        compressed: u64,
        compressed_peak: u64,
        compressed_lifetime: u64,
        phys_footprint: u64,
        min_address: u64,
        max_address: u64,
        ledger_phys_footprint_peak: i64,
        ledger_purgeable_nonvolatile: i64,
        ledger_purgeable_novolatile_compressed: i64,
        ledger_purgeable_volatile: i64,
        ledger_purgeable_volatile_compressed: i64,
        ledger_tag_network_nonvolatile: i64,
        ledger_tag_network_nonvolatile_compressed: i64,
        ledger_tag_network_volatile: i64,
        ledger_tag_network_volatile_compressed: i64,
        ledger_tag_media_footprint: i64,
        ledger_tag_media_footprint_compressed: i64,
        ledger_tag_media_nofootprint: i64,
        ledger_tag_media_nofootprint_compressed: i64,
        ledger_tag_graphics_footprint: i64,
        ledger_tag_graphics_footprint_compressed: i64,
        ledger_tag_graphics_nofootprint: i64,
        ledger_tag_graphics_nofootprint_compressed: i64,
        ledger_tag_neural_footprint: i64,
        ledger_tag_neural_footprint_compressed: i64,
        ledger_tag_neural_nofootprint: i64,
        ledger_tag_neural_nofootprint_compressed: i64,
        limit_bytes_remaining: u64,
        decompressions: i32,
        ledger_swapins: i64,
    }
    extern "C" {
        fn mach_task_self() -> u32;
        fn task_info(
            target_task: u32,
            flavor: u32,
            task_info_out: *mut u32,
            task_info_out_cnt: *mut u32,
        ) -> i32;
    }
    const TASK_VM_INFO: u32 = 22;
    let mut info: TaskVmInfo = unsafe { std::mem::zeroed() };
    let mut count = (std::mem::size_of::<TaskVmInfo>() / std::mem::size_of::<u32>()) as u32;
    let kr = unsafe {
        task_info(
            mach_task_self(),
            TASK_VM_INFO,
            (&mut info as *mut TaskVmInfo).cast(),
            &mut count,
        )
    };
    if kr == 0 {
        info.phys_footprint
    } else {
        0
    }
}

#[cfg(not(target_os = "macos"))]
fn phys_footprint_bytes() -> u64 {
    0
}

fn run_single(dir: &Path) {
    let theme_path = dir.join("theme.yaml");
    let scheme = keytao_theme::EffectiveColorScheme::Light;
    let fp0 = phys_footprint_bytes();
    let t0 = Instant::now();
    let r0 =
        keytao_theme::resolve_theme_from_paths_with_system_scheme(None, Some(&theme_path), scheme);
    let ms0 = t0.elapsed().as_secs_f64() * 1e3;
    let fp1 = phys_footprint_bytes();

    let t1 = Instant::now();
    let _r1 =
        keytao_theme::resolve_theme_from_paths_with_system_scheme(None, Some(&theme_path), scheme);
    let ms1 = t1.elapsed().as_secs_f64() * 1e3;

    println!(
        "{:.3}\t{:.3}\t{:.2}\t{:.2}\t{}",
        ms0,
        ms1,
        fp0 as f64 / (1024.0 * 1024.0),
        fp1 as f64 / (1024.0 * 1024.0),
        r0.font.effective_family.as_deref().unwrap_or("None"),
    );
}

fn main() {
    let args: Vec<String> = env::args().collect();
    if args.get(1).map(String::as_str) == Some("--single") {
        run_single(Path::new(&args[2]));
        return;
    }

    let exe = env::current_exe().expect("current_exe");
    let root = env::temp_dir().join(format!("keytao-bench-first-theme-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    let cases: &[(&str, Option<&str>)] = &[
        ("empty (platform default)", None),
        ("ridge (serif comma list)", Some("font:\n  family: \"Noto Serif SC, Songti SC, STSong, SimSun, serif\"\n")),
        ("phosphor (mono comma list)", Some("font:\n  family: \"Menlo, SF Mono, Cascadia Mono, Consolas, Droid Sans Mono, DejaVu Sans Mono, Noto Sans Mono, Courier New\"\n")),
        ("kaiti-zh (localized)", Some("font:\n  family: \"楷体-简\"\n")),
        ("pingfang (always-present)", Some("font:\n  family: \"PingFang SC\"\n")),
        ("unknown (fallback None)", Some("font:\n  family: \"NoSuchKeyTaoFont\"\n")),
    ];

    println!("| Case | First call (ms) | Second call (ms) | Footprint (MiB) | Effective family |");
    println!("|---|---:|---:|---:|---|");
    for (idx, (label, yaml)) in cases.iter().enumerate() {
        let case_dir = root.join(format!("case-{idx}"));
        fs::create_dir_all(&case_dir).unwrap();
        if let Some(content) = yaml {
            fs::write(case_dir.join("theme.yaml"), content).unwrap();
        }
        let mut firsts = Vec::new();
        let mut seconds = Vec::new();
        let mut fp_line = String::new();
        let mut eff = String::new();
        for _ in 0..3 {
            let out = Command::new(&exe)
                .arg("--single")
                .arg(&case_dir)
                .output()
                .expect("run child bench");
            assert!(out.status.success());
            let line = String::from_utf8(out.stdout).unwrap();
            let cols: Vec<&str> = line.trim().split('\t').collect();
            firsts.push(cols[0].parse::<f64>().unwrap());
            seconds.push(cols[1].parse::<f64>().unwrap());
            fp_line = format!("{} -> {}", cols[2], cols[3]);
            eff = cols[4].to_owned();
        }
        firsts.sort_by(f64::total_cmp);
        seconds.sort_by(f64::total_cmp);
        println!(
            "| {label} | {:.3} | {:.3} | {fp_line} | `{eff}` |",
            firsts[firsts.len() / 2],
            seconds[seconds.len() / 2],
        );
    }
    let _ = fs::remove_dir_all(&root);
}
