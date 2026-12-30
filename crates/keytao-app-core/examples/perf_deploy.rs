use keytao_app_core::{
    AppEnv, Core, CoreEvent, EventSink, Platform, deploy, ime_host::ImeHost, ime_settings,
    package_migration, packages, scheme_host::SchemeHost, user_words,
};
use keytao_core::{DeployStep, ImeRuntime, RuntimeDirs, isolated_deploy};
use std::{
    collections::BTreeMap,
    env, fs,
    io::{BufWriter, Write},
    path::{Path, PathBuf},
    process::ExitCode,
    sync::{Arc, Mutex},
    time::{Duration, Instant, UNIX_EPOCH},
};

#[cfg(target_os = "macos")]
#[repr(C)]
#[derive(Default)]
struct RusageInfoV4 {
    ri_uuid: [u8; 16],
    ri_user_time: u64,
    ri_system_time: u64,
    ri_pkg_idle_wkups: u64,
    ri_interrupt_wkups: u64,
    ri_pageins: u64,
    ri_wired_size: u64,
    ri_resident_size: u64,
    ri_phys_footprint: u64,
    ri_proc_start_abstime: u64,
    ri_proc_exit_abstime: u64,
    ri_child_user_time: u64,
    ri_child_system_time: u64,
    ri_child_pkg_idle_wkups: u64,
    ri_child_interrupt_wkups: u64,
    ri_child_pageins: u64,
    ri_child_elapsed_abstime: u64,
    ri_diskio_bytesread: u64,
    ri_diskio_byteswritten: u64,
    ri_cpu_time_qos_default: u64,
    ri_cpu_time_qos_maintenance: u64,
    ri_cpu_time_qos_background: u64,
    ri_cpu_time_qos_utility: u64,
    ri_cpu_time_qos_legacy: u64,
    ri_cpu_time_qos_user_initiated: u64,
    ri_cpu_time_qos_user_interactive: u64,
    ri_billed_system_time: u64,
    ri_serviced_system_time: u64,
    ri_logical_writes: u64,
    ri_lifetime_max_phys_footprint: u64,
    ri_instructions: u64,
    ri_cycles: u64,
    ri_billed_energy: u64,
    ri_serviced_energy: u64,
    ri_interval_max_phys_footprint: u64,
    ri_runnable_time: u64,
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn proc_pid_rusage(pid: libc::c_int, flavor: libc::c_int, buffer: *mut libc::c_void)
        -> libc::c_int;
}

#[derive(Clone, Copy, Default)]
struct ProcMetrics {
    read_bytes: u64,
    written_bytes: u64,
    logical_writes: u64,
    phys_footprint: u64,
    peak_footprint: u64,
}

#[cfg(target_os = "macos")]
fn proc_metrics() -> ProcMetrics {
    const RUSAGE_INFO_V4: libc::c_int = 4;
    let mut info = RusageInfoV4::default();
    let rc = unsafe {
        proc_pid_rusage(
            std::process::id() as libc::c_int,
            RUSAGE_INFO_V4,
            (&mut info as *mut RusageInfoV4).cast(),
        )
    };
    if rc == 0 {
        ProcMetrics {
            read_bytes: info.ri_diskio_bytesread,
            written_bytes: info.ri_diskio_byteswritten,
            logical_writes: info.ri_logical_writes,
            phys_footprint: info.ri_phys_footprint,
            peak_footprint: info.ri_lifetime_max_phys_footprint,
        }
    } else {
        ProcMetrics::default()
    }
}

#[cfg(not(target_os = "macos"))]
fn proc_metrics() -> ProcMetrics {
    ProcMetrics::default()
}

fn load_avg_string() -> String {
    #[cfg(unix)]
    {
        let mut avg = [0.0f64; 3];
        let n = unsafe { libc::getloadavg(avg.as_mut_ptr(), 3) };
        if n == 3 {
            return format!("{:.2} {:.2} {:.2}", avg[0], avg[1], avg[2]);
        }
    }
    "n/a".into()
}

#[derive(Clone, Default)]
struct StepTracker {
    events: Arc<Mutex<Vec<(Instant, DeployStep)>>>,
}

impl StepTracker {
    fn reset(&self) {
        self.events.lock().unwrap().clear();
    }

    fn record(&self, step: DeployStep) {
        self.events.lock().unwrap().push((Instant::now(), step));
    }

    fn breakdown(&self, started: Instant, ended: Instant) -> StepBreakdown {
        let events = self.events.lock().unwrap().clone();
        let mut b = StepBreakdown::default();
        if events.is_empty() {
            b.other_ms = ended.saturating_duration_since(started).as_secs_f64() * 1000.0;
            return b;
        }
        // Time before first DeployStep::Materialize event is prepare_deploy_targets (materialize/verify)
        b.prepare_ms = events[0]
            .0
            .saturating_duration_since(started)
            .as_secs_f64()
            * 1000.0;
        for i in 0..events.len() {
            let t0 = events[i].0;
            let t1 = events.get(i + 1).map_or(ended, |e| e.0);
            let ms = t1.saturating_duration_since(t0).as_secs_f64() * 1000.0;
            match events[i].1 {
                DeployStep::Materialize => b.stage_ms += ms,
                DeployStep::Compile => b.compile_ms += ms,
                DeployStep::Validate => b.validate_ms += ms,
                DeployStep::Prune => b.prune_ms += ms,
                DeployStep::Done | DeployStep::Skip | DeployStep::Failed => b.publish_ms += ms,
            }
        }
        b
    }
}

#[derive(Clone, Copy, Default)]
struct StepBreakdown {
    prepare_ms: f64,
    stage_ms: f64,
    compile_ms: f64,
    validate_ms: f64,
    prune_ms: f64,
    publish_ms: f64,
    other_ms: f64,
}

struct BenchSink {
    tracker: StepTracker,
}

impl EventSink for BenchSink {
    fn emit(&self, event: CoreEvent) {
        if let CoreEvent::DeployProgress(p) = event {
            self.tracker.record(p.step);
        }
    }
}

#[derive(Clone)]
struct BenchHost {
    root: PathBuf,
    shared: PathBuf,
    core: Arc<Core>,
}

impl ImeHost for BenchHost {
    fn user_root(&self) -> Result<PathBuf, String> {
        Ok(self.root.clone())
    }
    fn write_reload_stamp(&self, root: &Path) -> Result<Option<PathBuf>, String> {
        keytao_core::ReloadStamp::write(root).map(Some)
    }
    #[cfg(target_os = "windows")]
    fn publish_english_settings(&self, _enabled: bool) -> Result<(), String> {
        Ok(())
    }
    #[cfg(target_os = "windows")]
    fn publish_schema_switches(&self) -> Result<(), String> {
        Ok(())
    }
    #[cfg(target_os = "linux")]
    fn managed_helper(&self) -> &keytao_app_core::ime_status::linux::ManagedImeHelper {
        static HELPER: std::sync::OnceLock<keytao_app_core::ime_status::linux::ManagedImeHelper> =
            std::sync::OnceLock::new();
        HELPER.get_or_init(Default::default)
    }
    #[cfg(target_os = "linux")]
    fn suspend_for_deploy(&self, _user: String, _shared: String) -> ImeRuntime {
        ImeRuntime::new()
    }
    #[cfg(target_os = "linux")]
    fn resume_after_deploy(&self) -> Result<(), String> {
        Ok(())
    }
}

impl SchemeHost for BenchHost {
    fn user_root(&self) -> Result<PathBuf, String> {
        Ok(self.root.clone())
    }
    async fn deploy(&self) -> Result<(), String> {
        #[cfg(not(target_os = "windows"))]
        {
            deploy::deploy_isolated_in_process(&self.core, &self.root, self.shared.clone())
                .await
                .map(|_| ())
        }
        #[cfg(target_os = "windows")]
        {
            let actions = keytao_app_core::app_actions::AppActions::default();
            deploy::rime_deploy_default(&self.core, self.clone(), &actions)
                .await
                .map(|_| ())
                .map_err(|e| e.to_string())
        }
    }
    async fn deploy_package(&self, key: &str) -> Result<(), String> {
        deploy::deploy_package(&self.core, &self.root, key).await
    }
    async fn switch_package(&self, key: &str) -> Result<(), String> {
        deploy::switch_package(&self.core, &self.root, key).await
    }
    fn write_reload_stamp(&self, root: &Path) -> Result<Option<PathBuf>, String> {
        keytao_core::ReloadStamp::write(root).map(Some)
    }
    #[cfg(target_os = "windows")]
    fn publish_english_addon(&self) -> Result<(), String> {
        Ok(())
    }
    #[cfg(target_os = "windows")]
    fn remove_public_schema(&self, _id: &str, _files: &[PathBuf]) -> Result<(), String> {
        Ok(())
    }
    #[cfg(target_os = "windows")]
    fn publish_english_settings(&self, _enabled: bool) -> Result<(), String> {
        Ok(())
    }
    #[cfg(target_os = "windows")]
    fn publish_wanxiang_sources(&self, _files: &[(PathBuf, PathBuf)]) -> Result<(), String> {
        Ok(())
    }
}

#[derive(Clone, PartialEq, Eq)]
struct FileStamp {
    len: u64,
    #[cfg(unix)]
    ino: u64,
    mtime_ns: i128,
}

fn snapshot_build_files(root: &Path, key: &str) -> BTreeMap<String, FileStamp> {
    let mut out = BTreeMap::new();
    let Some(user) = RuntimeDirs::isolated_user_data_dir(root, key) else {
        return out;
    };
    let build = user.join("build");
    let Ok(entries) = fs::read_dir(&build) else {
        return out;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if !(name.ends_with(".table.bin")
            || name.ends_with(".prism.bin")
            || name.ends_with(".reverse.bin")
            || name.ends_with(".schema.yaml")
            || name == "default.yaml")
        {
            continue;
        }
        let Ok(meta) = fs::symlink_metadata(entry.path()) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let mtime_ns = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map_or(0, |d| d.as_nanos() as i128);
        #[cfg(unix)]
        let ino = {
            use std::os::unix::fs::MetadataExt;
            meta.ino()
        };
        out.insert(
            name,
            FileStamp {
                len: meta.len(),
                #[cfg(unix)]
                ino,
                mtime_ns,
            },
        );
    }
    out
}

fn count_rebuilt(
    before: &BTreeMap<String, FileStamp>,
    after: &BTreeMap<String, FileStamp>,
) -> (usize, usize, Vec<String>) {
    let mut total = 0;
    let mut rebuilt = Vec::new();
    for (name, after_stamp) in after {
        total += 1;
        if before.get(name) != Some(after_stamp) {
            rebuilt.push(name.clone());
        }
    }
    (rebuilt.len(), total, rebuilt)
}

#[derive(Clone)]
struct RunSample {
    total_ms: f64,
    steps: StepBreakdown,
    read_bytes: u64,
    written_bytes: u64,
    logical_writes: u64,
    hashed_bytes: u64,
    files_hashed: u64,
    peak_mb: f64,
    rebuilt: usize,
    total_outputs: usize,
}

fn median_and_worst(values: &[f64]) -> (f64, f64) {
    if values.is_empty() {
        return (0.0, 0.0);
    }
    let mut s = values.to_vec();
    s.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let med = if s.len() % 2 == 1 {
        s[s.len() / 2]
    } else {
        (s[s.len() / 2 - 1] + s[s.len() / 2]) / 2.0
    };
    (med, s[s.len() - 1])
}

fn print_scenario(label: &str, samples: &[RunSample]) {
    let totals: Vec<f64> = samples.iter().map(|s| s.total_ms).collect();
    let (med, worst) = median_and_worst(&totals);
    let mid = samples.len() / 2;
    let mut sorted_idx: Vec<usize> = (0..samples.len()).collect();
    sorted_idx.sort_by(|&a, &b| {
        samples[a]
            .total_ms
            .partial_cmp(&samples[b].total_ms)
            .unwrap_or(std::cmp::Ordering::Equal)
    });
    let s = &samples[sorted_idx[mid]];
    let read_mb = s.read_bytes as f64 / (1024.0 * 1024.0);
    let write_mb = s.logical_writes.max(s.written_bytes) as f64 / (1024.0 * 1024.0);
    let hash_mb = s.hashed_bytes as f64 / (1024.0 * 1024.0);
    println!(
        "{label:<34} med={med:8.1}ms worst={worst:8.1}ms | prep={:6.1} stg={:5.1} cmp={:7.1} val={:5.1} prn={:4.1} pub={:5.1} | rd={read_mb:5.1}MB wr={write_mb:5.1}MB hash={hash_mb:5.1}MB({}) | rss={:5.1}MB | rebuilt={}/{}",
        s.steps.prepare_ms,
        s.steps.stage_ms,
        s.steps.compile_ms,
        s.steps.validate_ms,
        s.steps.prune_ms,
        s.steps.publish_ms,
        s.files_hashed,
        s.peak_mb,
        s.rebuilt,
        s.total_outputs,
    );
}

fn generate_big_scheme(dir: &Path, lines: usize) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    fs::write(
        dir.join("bigscheme.schema.yaml"),
        "schema:\n  schema_id: bigscheme\n  name: BigScheme\n  version: \"1.0\"\nengine:\n  processors:\n    - speller\n    - selector\n    - navigator\n    - express_editor\n  segmentors:\n    - abc_segmentor\n    - fallback_segmentor\n  translators:\n    - table_translator\n  filters:\n    - uniquifier\nspeller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\ntranslator:\n  dictionary: bigscheme\n  enable_user_dict: false\n",
    )
    .map_err(|e| e.to_string())?;
    fs::write(
        dir.join("bigscheme.dict.yaml"),
        "---\nname: bigscheme\nversion: \"1.0\"\nsort: by_weight\nuse_preset_vocabulary: false\nimport_tables:\n  - bigscheme.part1\n  - bigscheme.part2\n...\n",
    )
    .map_err(|e| e.to_string())?;

    // Split into main (part1) and secondary (part2) so we can test 1-dict update too.
    let part1_lines = lines.saturating_sub(1000).max(1);
    let part2_lines = lines - part1_lines;
    let write_part = |name: &str, count: usize, base: usize| -> Result<(), String> {
        let mut w = BufWriter::new(
            fs::File::create(dir.join(format!("{name}.dict.yaml"))).map_err(|e| e.to_string())?,
        );
        writeln!(w, "---\nname: {name}\nversion: \"1.0\"\nsort: by_weight\n...")
            .map_err(|e| e.to_string())?;
        let chars: Vec<char> = (0x4E00u32..0x9FA0u32)
            .filter_map(char::from_u32)
            .collect();
        let clen = chars.len();
        for i in 0..count {
            let idx = base + i;
            let c1 = chars[idx % clen];
            let c2 = chars[(idx / clen + idx * 7) % clen];
            let c3 = chars[(idx / 17 + idx * 13) % clen];
            let a = (b'a' + ((idx / (26 * 26 * 26)) % 26) as u8) as char;
            let b = (b'a' + ((idx / (26 * 26)) % 26) as u8) as char;
            let c = (b'a' + ((idx / 26) % 26) as u8) as char;
            let d = (b'a' + (idx % 26) as u8) as char;
            let weight = 1000000 - (i % 100000);
            writeln!(w, "{c1}{c2}{c3}\t{a}{b}{c}{d}\t{weight}").map_err(|e| e.to_string())?;
        }
        w.flush().map_err(|e| e.to_string())?;
        Ok(())
    };
    write_part("bigscheme.part1", part1_lines, 0)?;
    write_part("bigscheme.part2", part2_lines, part1_lines)?;
    fs::write(
        dir.join("default.custom.yaml"),
        "patch:\n  schema_list:\n    - schema: bigscheme\n",
    )
    .map_err(|e| e.to_string())?;
    Ok(())
}

fn setup_bundled_rime_data(target_resource_dir: &Path, bundled_src: &Path) -> Result<PathBuf, String> {
    let dest = target_resource_dir.join("rime-data");
    fs::create_dir_all(&dest).map_err(|e| e.to_string())?;
    fn copy_dir(src: &Path, dst: &Path) -> Result<(), String> {
        fs::create_dir_all(dst).map_err(|e| e.to_string())?;
        for entry in fs::read_dir(src).map_err(|e| e.to_string())? {
            let entry = entry.map_err(|e| e.to_string())?;
            let from = entry.path();
            let to = dst.join(entry.file_name());
            let ft = entry.file_type().map_err(|e| e.to_string())?;
            if ft.is_dir() {
                copy_dir(&from, &to)?;
            } else if ft.is_file() {
                fs::hard_link(&from, &to)
                    .or_else(|_| fs::copy(&from, &to).map(|_| ()))
                    .map_err(|e| e.to_string())?;
            }
        }
        Ok(())
    }
    if bundled_src.is_dir() {
        copy_dir(bundled_src, &dest)?;
    } else {
        fs::write(
            dest.join("default.yaml"),
            "config_version: '1'\nschema_list: []\nkey_binder: {bindings: []}\npunctuator: {full_shape: {'.': '。'}, half_shape: {'.': '.'}}\nrecognizer: {patterns: {email: '^[A-Za-z]+@'}}\n",
        )
        .map_err(|e| e.to_string())?;
    }
    Ok(dest)
}

fn new_workspace(bundled_src: &Path) -> Result<(tempfile::TempDir, BenchHost, StepTracker), String> {
    let temp = tempfile::tempdir().map_err(|e| e.to_string())?;
    let root = temp.path().join("user");
    let data_dir = temp.path().join("app-data");
    let cache_dir = temp.path().join("cache");
    let resource_dir = temp.path().join("resources");
    fs::create_dir_all(&root).map_err(|e| e.to_string())?;
    fs::create_dir_all(&data_dir).map_err(|e| e.to_string())?;
    fs::create_dir_all(&cache_dir).map_err(|e| e.to_string())?;
    let shared = setup_bundled_rime_data(&resource_dir, bundled_src)?;

    let tracker = StepTracker::default();
    let core = Core::new(
        AppEnv {
            data_dir,
            cache_dir,
            resource_dir,
            app_version: "bench".into(),
            platform: Platform::MacOs,
        },
        Arc::new(BenchSink {
            tracker: tracker.clone(),
        }),
    )
    .map_err(|e| e.to_string())?;
    package_migration::start_app(&core, &root).map_err(|e| e.to_string())?;
    let host = BenchHost { root, shared, core };
    Ok((temp, host, tracker))
}

async fn measure_op<F, Fut>(
    tracker: &StepTracker,
    root: &Path,
    pkg_key: &str,
    op: F,
) -> Result<RunSample, String>
where
    F: FnOnce() -> Fut,
    Fut: std::future::Future<Output = Result<(), String>>,
{
    let before_files = snapshot_build_files(root, pkg_key);
    tracker.reset();
    isolated_deploy::reset_input_check_counters();
    let m0 = proc_metrics();
    let t0 = Instant::now();
    op().await?;
    let t1 = Instant::now();
    let m1 = proc_metrics();
    let counters = isolated_deploy::input_check_counters();
    let after_files = snapshot_build_files(root, pkg_key);
    let (rebuilt, total_outputs, _) = count_rebuilt(&before_files, &after_files);
    Ok(RunSample {
        total_ms: t1.saturating_duration_since(t0).as_secs_f64() * 1000.0,
        steps: tracker.breakdown(t0, t1),
        read_bytes: m1.read_bytes.saturating_sub(m0.read_bytes),
        written_bytes: m1.written_bytes.saturating_sub(m0.written_bytes),
        logical_writes: m1.logical_writes.saturating_sub(m0.logical_writes),
        hashed_bytes: counters.bytes_hashed,
        files_hashed: counters.files_hashed,
        peak_mb: m1.phys_footprint as f64 / (1024.0 * 1024.0),
        rebuilt,
        total_outputs,
    })
}

async fn bench_package_suite(
    name: &str,
    source_path: &Path,
    bundled_src: &Path,
    repeats: usize,
    selected_schemas: Option<&[String]>,
    enable_user_word: bool,
    switch_test: Option<(&str, &str)>,
    dict_to_edit: Option<&str>,
    lua_or_schema_to_edit: Option<&str>,
) -> Result<(), String> {
    println!("\n=== Package: {name} (repeats={repeats}, load={}) ===", load_avg_string());
    let mut s_install = Vec::new();
    let mut s_noop = Vec::new();
    let mut s_dict_edit = Vec::new();
    let mut s_schema_lua_edit = Vec::new();
    let mut s_user_word = Vec::new();
    let mut s_switch_opt = Vec::new();
    let mut s_page_size = Vec::new();
    let mut s_switch_back = Vec::new();
    let mut s_remove = Vec::new();

    for rep in 0..repeats {
        let (_temp, host, tracker) = new_workspace(bundled_src)?;

        // Also install a small second scheme so we can benchmark switching away and switching back
        let tiny_dir = _temp.path().join("tiny-peer");
        fs::create_dir_all(&tiny_dir).map_err(|e| e.to_string())?;
        fs::write(
            tiny_dir.join("tinypeer.schema.yaml"),
            "schema:\n  schema_id: tinypeer\n  name: TinyPeer\nengine:\n  translators: [table_translator]\ntranslator:\n  dictionary: tinypeer\n  enable_user_dict: false\n",
        )
        .map_err(|e| e.to_string())?;
        fs::write(
            tiny_dir.join("tinypeer.dict.yaml"),
            "---\nname: tinypeer\nversion: '1'\n...\n测\tc\t10\n",
        )
        .map_err(|e| e.to_string())?;
        let peer_key = packages::import_local_scheme(&host.core, &tiny_dir, "TinyPeer", None)
            .map_err(|e| e.to_string())?;
        deploy::deploy_package(&host.core, &host.root, &peer_key).await?;

        // 1. First installation (import + deploy)
        let key = packages::import_local_scheme_selected(
            &host.core,
            source_path,
            name,
            None,
            selected_schemas,
        )
        .map_err(|e| e.to_string())?;
        let sample = measure_op(&tracker, &host.root, &key, || async {
            deploy::deploy_package(&host.core, &host.root, &key).await?;
            deploy::switch_package(&host.core, &host.root, &key).await?;
            Ok(())
        })
        .await?;
        s_install.push(sample);

        // Wait past the 2s ctime/mtime cacheability cutoff (calling set_times would bump ctime to now!)
        // and warm one noop so steady-state stat caches are populated just like on subsequent launches.
        tokio::time::sleep(Duration::from_secs(3)).await;
        deploy::deploy_package(&host.core, &host.root, &key).await?;

        // 8. Deploying with nothing changed
        let sample = measure_op(&tracker, &host.root, &key, || async {
            deploy::deploy_package(&host.core, &host.root, &key).await
        })
        .await?;
        s_noop.push(sample);

        // 7. Switching to a scheme used before (switch to peer, then measure switch back to `key`)
        deploy::switch_package(&host.core, &host.root, &peer_key).await?;
        let sample = measure_op(&tracker, &host.root, &key, || async {
            deploy::switch_package(&host.core, &host.root, &key).await
        })
        .await?;
        s_switch_back.push(sample);

        // 5. One switch changed
        if let Some((schema_id, opt_name)) = switch_test {
            let sample = measure_op(&tracker, &host.root, &key, || async {
                ime_settings::set_schema_switch(host.clone(), schema_id, opt_name, 1)
                    .map_err(|e| e.to_string())?;
                Ok(())
            })
            .await?;
            s_switch_opt.push(sample);
        }

        // 4. One own word added (+ deploy until it can be typed)
        if enable_user_word {
            let word = format!("基准新词{rep}");
            let code = format!("jzxc");
            let sample = measure_op(&tracker, &host.root, &key, || async {
                user_words::add_user_word(&host.core, "keytao", &host.root, &word, &code, None)
                    .map_err(|e| e.to_string())?;
                deploy::deploy_package(&host.core, &host.root, &key).await
            })
            .await?;
            s_user_word.push(sample);
        }

        // 6. Page size changed (+ redeploy active package)
        let next_size = if rep % 2 == 0 { Some(7) } else { Some(8) };
        let sample = measure_op(&tracker, &host.root, &key, || async {
            ime_settings::set_candidate_page_size(&host.root, next_size)?;
            deploy::deploy_package(&host.core, &host.root, &key).await
        })
        .await?;
        s_page_size.push(sample);

        // 3. Update with only a changed schema or Lua file
        if let Some(rel) = lua_or_schema_to_edit {
            let runtime_dir = RuntimeDirs::isolated_user_data_dir(&host.root, &key).unwrap();
            let target_file = runtime_dir.join(rel);
            if target_file.is_file() {
                let mut bytes = fs::read(&target_file).map_err(|e| e.to_string())?;
                if rel.ends_with(".lua") {
                    bytes.extend_from_slice(format!("\n-- bench edit {rep}\n").as_bytes());
                } else {
                    bytes.extend_from_slice(format!("\n# bench edit {rep}\n").as_bytes());
                }
                fs::write(&target_file, bytes).map_err(|e| e.to_string())?;
                let sample = measure_op(&tracker, &host.root, &key, || async {
                    deploy::deploy_package(&host.core, &host.root, &key).await
                })
                .await?;
                s_schema_lua_edit.push(sample);
            }
        }

        // 2. Update with one changed dictionary
        if let Some(rel) = dict_to_edit {
            let runtime_dir = RuntimeDirs::isolated_user_data_dir(&host.root, &key).unwrap();
            let target_file = runtime_dir.join(rel);
            if target_file.is_file() {
                let mut bytes = fs::read(&target_file).map_err(|e| e.to_string())?;
                bytes.extend_from_slice(format!("\n基准词{rep}\tjzc\t100\n").as_bytes());
                fs::write(&target_file, bytes).map_err(|e| e.to_string())?;
                let sample = measure_op(&tracker, &host.root, &key, || async {
                    deploy::deploy_package(&host.core, &host.root, &key).await
                })
                .await?;
                s_dict_edit.push(sample);
            }
        }

        // 9. Removing a scheme
        let sample = measure_op(&tracker, &host.root, &key, || async {
            packages::remove_scheme_package(&host.core, &key, &host)
                .await
                .map_err(|e| e.to_string())?;
            Ok(())
        })
        .await?;
        s_remove.push(sample);
    }

    print_scenario("1. first_install", &s_install);
    if !s_dict_edit.is_empty() {
        print_scenario("2. update_1_dict", &s_dict_edit);
    }
    if !s_schema_lua_edit.is_empty() {
        print_scenario("3. update_schema_or_lua", &s_schema_lua_edit);
    }
    if !s_user_word.is_empty() {
        print_scenario("4. add_1_user_word", &s_user_word);
    }
    if !s_switch_opt.is_empty() {
        print_scenario("5. change_1_switch", &s_switch_opt);
    }
    print_scenario("6. change_page_size", &s_page_size);
    print_scenario("7. switch_used_before", &s_switch_back);
    print_scenario("8. deploy_nothing_changed", &s_noop);
    print_scenario("9. remove_scheme", &s_remove);
    Ok(())
}

fn run_mem_child(root: &Path, shared: &Path, name: &str) -> Result<(), String> {
    let m0 = proc_metrics();
    let runtime = ImeRuntime::with_dirs(root, shared.to_string_lossy().into_owned()).with_ime_host();
    runtime.init_without_deploy()?;
    let m_init = proc_metrics();
    let s1 = runtime.create_session()?;
    let m_s1 = proc_metrics();
    // Wait for background spare session if enabled
    std::thread::sleep(Duration::from_millis(350));
    let m_spare = proc_metrics();

    // Run ~1,400 keys across 200 words to measure key #0 init vs steady-state Lua GC spikes.
    let mut key_samples: Vec<(usize, char, f64)> = Vec::with_capacity(1400);
    let words = [
        "wo", "ni", "ta", "zhong", "guo", "shuru", "xingneng", "wanxiang", "ceshi", "youhua",
    ];
    let mut idx = 0usize;
    for i in 0..200 {
        let w = words[i % words.len()];
        for b in w.bytes() {
            let t = Instant::now();
            let _ = s1.process_key_result(b as u32, 0);
            key_samples.push((idx, b as char, t.elapsed().as_secs_f64() * 1000.0));
            idx += 1;
        }
        let t = Instant::now();
        let _ = s1.process_key_result(0x20, 0);
        key_samples.push((idx, ' ', t.elapsed().as_secs_f64() * 1000.0));
        idx += 1;
    }
    let m_typed = proc_metrics();
    let first_key_ms = key_samples.first().map_or(0.0, |s| s.2);
    let mut steady: Vec<f64> = key_samples.iter().skip(1).map(|s| s.2).collect();
    steady.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let pct = |q: f64| steady[((steady.len() - 1) as f64 * q).round() as usize];
    let mut by_slowest = key_samples.clone();
    by_slowest.sort_by(|a, b| b.2.partial_cmp(&a.2).unwrap());
    let top5: Vec<String> = by_slowest
        .iter()
        .take(5)
        .map(|(i, ch, ms)| format!("#{i}('{ch}')={ms:.2}ms"))
        .collect();
    let to_mb = |b: u64| b as f64 / (1024.0 * 1024.0);
    println!(
        "\n=== Fresh-Process Engine Memory & Lua GC ({name}, load={}) ===\n  phys_footprint: before={:.1}MB init={:.1}MB 1sess={:.1}MB +spare={:.1}MB after_typing={:.1}MB (peak={:.1}MB)\n  key latency (n={}, key0={:.2}ms): steady p50={:.3}ms p95={:.3}ms p99={:.3}ms max={:.3}ms\n  top5 slowest: {}",
        load_avg_string(),
        to_mb(m0.phys_footprint),
        to_mb(m_init.phys_footprint),
        to_mb(m_s1.phys_footprint),
        to_mb(m_spare.phys_footprint),
        to_mb(m_typed.phys_footprint),
        to_mb(m_typed.peak_footprint),
        key_samples.len(),
        first_key_ms,
        pct(0.50),
        pct(0.95),
        pct(0.99),
        steady[steady.len() - 1],
        top5.join(", "),
    );
    drop(s1);
    runtime.shutdown()?;
    Ok(())
}

async fn bench_engine_memory(
    name: &str,
    source_path: &Path,
    bundled_src: &Path,
    selected_schemas: Option<&[String]>,
) -> Result<(), String> {
    let (_temp, host, _) = new_workspace(bundled_src)?;
    let key = packages::import_local_scheme_selected(
        &host.core,
        source_path,
        name,
        None,
        selected_schemas,
    )
    .map_err(|e| e.to_string())?;
    deploy::deploy_package(&host.core, &host.root, &key).await?;
    deploy::switch_package(&host.core, &host.root, &key).await?;

    let exe = env::current_exe().map_err(|e| e.to_string())?;
    let status = std::process::Command::new(exe)
        .args([
            "--mem-child",
            &host.root.to_string_lossy(),
            &host.shared.to_string_lossy(),
            name,
        ])
        .status()
        .map_err(|e| format!("spawn mem-child: {e}"))?;
    if !status.success() {
        return Err(format!("mem-child failed with {status}"));
    }
    Ok(())
}

async fn bench_prebuilt_package(
    name: &str,
    source_path: &Path,
    bundled_src: &Path,
    selected_schemas: Option<&[String]>,
) -> Result<(), String> {
    use std::io::Cursor;

    let (_temp_src, host_src, _) = new_workspace(bundled_src)?;
    let key_src = packages::import_local_scheme_selected(
        &host_src.core,
        source_path,
        name,
        None,
        selected_schemas,
    )
    .map_err(|e| e.to_string())?;
    let t_cold = Instant::now();
    deploy::deploy_package(&host_src.core, &host_src.root, &key_src).await?;
    let cold_ms = t_cold.elapsed().as_secs_f64() * 1000.0;

    let build_dir = RuntimeDirs::isolated_user_data_dir(&host_src.root, &key_src)
        .unwrap()
        .join("build");
    let mut raw_bytes = 0u64;
    let mut prebuilt_files: Vec<(String, Vec<u8>)> = Vec::new();
    let mut sha_map = BTreeMap::new();
    for entry in fs::read_dir(&build_dir).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let fname = entry.file_name().to_string_lossy().into_owned();
        if fname.ends_with(".table.bin") || fname.ends_with(".reverse.bin") {
            let bytes = fs::read(entry.path()).map_err(|e| e.to_string())?;
            raw_bytes += bytes.len() as u64;
            let digest = <sha2::Sha256 as sha2::Digest>::digest(&bytes);
            let sha: String = digest.iter().map(|b| format!("{b:02x}")).collect();
            sha_map.insert(fname.clone(), sha);
            prebuilt_files.push((fname, bytes));
        }
    }

    // Measure deflate-compressed size of prebuilt/*.bin inside a zip.
    let mut zip_buf = zip::ZipWriter::new(Cursor::new(Vec::new()));
    let opts = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);
    for (fname, bytes) in &prebuilt_files {
        zip_buf
            .start_file(format!("prebuilt/{fname}"), opts)
            .map_err(|e| e.to_string())?;
        zip_buf.write_all(bytes).map_err(|e| e.to_string())?;
    }
    let zipped_bytes = zip_buf
        .finish()
        .map_err(|e| e.to_string())?
        .into_inner()
        .len() as u64;
    let orig_zip_bytes = fs::metadata(source_path).map_or(0, |m| m.len());

    // Build a local zip combining original sources + prebuilt/*.bin + manifest.json, and time fresh install!
    let (_temp_pre, host_pre, _) = new_workspace(bundled_src)?;
    let key_pre = packages::import_local_scheme_selected(
        &host_pre.core,
        source_path,
        name,
        None,
        selected_schemas,
    )
    .map_err(|e| e.to_string())?;
    // Materialize runtime first (excludes prebuilt/), then drop prebuilt/ into root projection
    // and measure isolated_deploy with prebuilt tables seeded!
    keytao_app_core::runtime_materialize::materialize_all_installed_packages(
        &host_pre.core,
        &host_pre.root,
        &host_pre.shared,
    )
    .map_err(|e| e.to_string())?;
    let root_prebuilt = host_pre
        .root
        .join(format!("scheme-packages/local/{key_pre}/files/prebuilt"));
    fs::create_dir_all(&root_prebuilt).map_err(|e| e.to_string())?;
    let manifest_bytes = serde_json::to_vec(&keytao_core::build_cache::PrebuiltManifest {
        version: 1,
        sha256: sha_map,
    })
    .map_err(|e| e.to_string())?;
    fs::write(root_prebuilt.join("manifest.json"), &manifest_bytes).map_err(|e| e.to_string())?;
    for (fname, bytes) in &prebuilt_files {
        fs::write(root_prebuilt.join(fname), bytes).map_err(|e| e.to_string())?;
    }
    let targets = vec![keytao_core::isolated_deploy::PackageDeployTarget {
        package_key: key_pre.clone(),
        package_name: name.to_owned(),
        materialize_error: None,
        staged_inputs: None,
    }];
    let t_deploy_pre = Instant::now();
    keytao_core::isolated_deploy::deploy_packages(
        &host_pre.root,
        &host_pre.shared,
        None,
        &targets,
        |_| {},
    )?;
    let prebuilt_deploy_ms = t_deploy_pre.elapsed().as_secs_f64() * 1000.0;

    println!(
        "=== Prebuilt Binaries ({name}) ===\n  count={} files, raw={:.2}MB, zip_deflate={:.2}MB (orig_pkg_zip={:.2}MB, +{:.0}%)\n  cold_deploy={:.1}ms -> with_prebuilt_tables={:.1}ms ({:.1}x faster)",
        prebuilt_files.len(),
        raw_bytes as f64 / (1024.0 * 1024.0),
        zipped_bytes as f64 / (1024.0 * 1024.0),
        orig_zip_bytes as f64 / (1024.0 * 1024.0),
        if orig_zip_bytes > 0 { (zipped_bytes as f64 / orig_zip_bytes as f64) * 100.0 } else { 0.0 },
        cold_ms,
        prebuilt_deploy_ms,
        cold_ms / prebuilt_deploy_ms.max(1.0),
    );
    Ok(())
}

#[tokio::main]
async fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.first().map(String::as_str) == Some("--mem-child") && args.len() == 4 {
        return match run_mem_child(Path::new(&args[1]), Path::new(&args[2]), &args[3]) {
            Ok(()) => ExitCode::SUCCESS,
            Err(e) => {
                eprintln!("mem-child failed: {e}");
                ExitCode::FAILURE
            }
        };
    }

    let mut pkg_dir: Option<PathBuf> = None;
    let mut bundled_src = PathBuf::from("vendor/librime/macos-universal/rime-data");
    let mut repeats = 3usize;
    let mut big_lines = 100_000usize; // short mode default (~1 min total)
    let mut only: Option<String> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--pkg-dir" => {
                i += 1;
                pkg_dir = Some(PathBuf::from(&args[i]));
            }
            "--bundled" => {
                i += 1;
                bundled_src = PathBuf::from(&args[i]);
            }
            "--repeats" => {
                i += 1;
                repeats = args[i].parse().unwrap_or(3);
            }
            "--big-lines" => {
                i += 1;
                big_lines = args[i].parse().unwrap_or(100_000);
            }
            "--only" => {
                i += 1;
                only = Some(args[i].clone());
            }
            other => {
                eprintln!("unknown arg: {other}");
                return ExitCode::FAILURE;
            }
        }
        i += 1;
    }

    println!(
        "perf_deploy benchmark: repeats={repeats}, big_lines={big_lines}, load={}, bundled={}",
        load_avg_string(),
        bundled_src.display()
    );

    let run = async {
        let should = |tag: &str| {
            only.as_deref()
                .is_none_or(|o| o.split(',').any(|part| part.trim() == tag))
        };

        if let Some(dir) = &pkg_dir {
            let keytao = dir.join("keytao.zip");
            if should("keytao") && keytao.is_file() {
                bench_package_suite(
                    "keytao",
                    &keytao,
                    &bundled_src,
                    repeats,
                    None,
                    true,
                    Some(("keytao", "simplification")),
                    Some("keytao.supplement.dict.yaml"),
                    Some("lua/keytao_filter.lua"),
                )
                .await?;
            }
            let frost = dir.join("rime_frost.zip");
            if should("rime_frost") && frost.is_file() {
                bench_package_suite(
                    "rime_frost",
                    &frost,
                    &bundled_src,
                    repeats,
                    Some(&["rime_frost".to_string()]),
                    false,
                    Some(("rime_frost", "traditionalization")),
                    Some("cn_dicts/others.dict.yaml"),
                    Some("rime_frost.schema.yaml"),
                )
                .await?;
            }
            let wanxiang = dir.join("wanxiang.zip");
            if should("wanxiang") && wanxiang.is_file() {
                bench_package_suite(
                    "wanxiang",
                    &wanxiang,
                    &bundled_src,
                    repeats,
                    Some(&["wanxiang".to_string()]),
                    false,
                    Some(("wanxiang", "emoji")),
                    Some("dicts/cuoyin.dict.yaml"),
                    Some("lua/wanxiang/version_display.lua"),
                )
                .await?;
            }
            if should("mem") {
                if wanxiang.is_file() {
                    bench_engine_memory(
                        "wanxiang",
                        &wanxiang,
                        &bundled_src,
                        Some(&["wanxiang".to_string()]),
                    )
                    .await?;
                }
                if keytao.is_file() {
                    bench_engine_memory("keytao", &keytao, &bundled_src, None).await?;
                }
            }
            if only
                .as_deref()
                .is_some_and(|o| o.split(',').any(|p| p.trim() == "prebuilt"))
            {
                if keytao.is_file() {
                    bench_prebuilt_package("keytao", &keytao, &bundled_src, None).await?;
                }
                if wanxiang.is_file() {
                    bench_prebuilt_package(
                        "wanxiang",
                        &wanxiang,
                        &bundled_src,
                        Some(&["wanxiang".to_string()]),
                    )
                    .await?;
                }
                if frost.is_file() {
                    bench_prebuilt_package(
                        "rime_frost",
                        &frost,
                        &bundled_src,
                        Some(&["rime_frost".to_string()]),
                    )
                    .await?;
                }
            }
        }

        if should("big") {
            let big_tmp = tempfile::tempdir().map_err(|e| e.to_string())?;
            let t_gen = Instant::now();
            generate_big_scheme(big_tmp.path(), big_lines)?;
            let size_mb = fs::metadata(big_tmp.path().join("bigscheme.part1.dict.yaml"))
                .map_or(0.0, |m| m.len() as f64 / (1024.0 * 1024.0));
            println!(
                "\nGenerated big scheme ({big_lines} lines, part1={size_mb:.1}MB) in {:.0}ms",
                t_gen.elapsed().as_secs_f64() * 1000.0
            );
            bench_package_suite(
                "bigscheme",
                big_tmp.path(),
                &bundled_src,
                repeats,
                None,
                false,
                None,
                Some("bigscheme.part2.dict.yaml"),
                Some("bigscheme.schema.yaml"),
            )
            .await?;
        }
        Ok::<(), String>(())
    };

    match run.await {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("perf_deploy failed: {error}");
            ExitCode::FAILURE
        }
    }
}
