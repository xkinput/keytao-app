use keytao_app_core::{
    AppEnv, Core, CoreEvent, EventSink, Platform, deploy, ime_host::ImeHost, ime_settings,
    package_migration, packages, scheme_host::SchemeHost, user_words,
};
use keytao_core::{RuntimeDirs, isolated_deploy};
use std::{
    collections::BTreeMap,
    env, fs,
    io::{BufWriter, Write},
    path::{Path, PathBuf},
    process::ExitCode,
    sync::Arc,
    time::{Duration, Instant, UNIX_EPOCH},
};

fn load_avg_string() -> String {
    #[cfg(unix)]
    {
        let mut avg = [0.0f64; 3];
        if unsafe { libc::getloadavg(avg.as_mut_ptr(), 3) } == 3 {
            return format!("{:.2} {:.2} {:.2}", avg[0], avg[1], avg[2]);
        }
    }
    "n/a".into()
}

struct NullSink;
impl EventSink for NullSink {
    fn emit(&self, _event: CoreEvent) {}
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
    fn suspend_for_deploy(&self, _user: String, _shared: String) -> keytao_core::ImeRuntime {
        keytao_core::ImeRuntime::new()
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

fn snapshot_build_files(root: &Path, key: &str) -> BTreeMap<String, (u64, i128)> {
    let mut out = BTreeMap::new();
    let Some(user) = RuntimeDirs::isolated_user_data_dir(root, key) else {
        return out;
    };
    let Ok(entries) = fs::read_dir(user.join("build")) else {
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
        if let Ok(meta) = fs::symlink_metadata(entry.path())
            && meta.is_file()
        {
            let mtime = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map_or(0, |d| d.as_nanos() as i128);
            out.insert(name, (meta.len(), mtime));
        }
    }
    out
}

#[derive(Clone)]
struct RunSample {
    total_ms: f64,
    hashed_bytes: u64,
    files_hashed: u64,
    sync_ms: f64,
    sync_files: u64,
    rebuilt: usize,
    total_outputs: usize,
}

fn print_scenario(label: &str, samples: &[RunSample]) {
    if samples.is_empty() {
        return;
    }
    let mut idx: Vec<usize> = (0..samples.len()).collect();
    idx.sort_by(|&a, &b| samples[a].total_ms.total_cmp(&samples[b].total_ms));
    let med_s = &samples[idx[idx.len() / 2]];
    let worst = samples[idx[idx.len() - 1]].total_ms;
    let med = if idx.len() % 2 == 1 {
        med_s.total_ms
    } else {
        (samples[idx[idx.len() / 2 - 1]].total_ms + med_s.total_ms) / 2.0
    };
    let hash_mb = med_s.hashed_bytes as f64 / (1024.0 * 1024.0);
    println!(
        "{label:<28} worst={worst:8.1}ms med={med:8.1}ms | sync={:6.1}ms({:3}) | hash={hash_mb:5.1}MB({:3}) | rebuilt={}/{}",
        med_s.sync_ms, med_s.sync_files, med_s.files_hashed, med_s.rebuilt, med_s.total_outputs
    );
}

fn generate_big_scheme(dir: &Path, lines: usize) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    fs::write(
        dir.join("bigscheme.schema.yaml"),
        "schema:\n  schema_id: bigscheme\n  name: BigScheme\n  version: \"1.0\"\nengine:\n  processors: [speller, selector, navigator, express_editor]\n  segmentors: [abc_segmentor, fallback_segmentor]\n  translators: [table_translator]\n  filters: [uniquifier]\nspeller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\ntranslator:\n  dictionary: bigscheme\n  enable_user_dict: false\n",
    )
    .map_err(|e| e.to_string())?;
    fs::write(
        dir.join("bigscheme.dict.yaml"),
        "---\nname: bigscheme\nversion: \"1.0\"\nsort: by_weight\nuse_preset_vocabulary: false\nimport_tables:\n  - bigscheme.part1\n  - bigscheme.part2\n...\n",
    )
    .map_err(|e| e.to_string())?;
    let part1 = lines.saturating_sub(1000).max(1);
    let chars: Vec<char> = (0x4E00u32..0x9FA0u32).filter_map(char::from_u32).collect();
    for (name, count, base) in [("bigscheme.part1", part1, 0), ("bigscheme.part2", lines - part1, part1)] {
        let mut w = BufWriter::new(
            fs::File::create(dir.join(format!("{name}.dict.yaml"))).map_err(|e| e.to_string())?,
        );
        writeln!(w, "---\nname: {name}\nversion: \"1.0\"\nsort: by_weight\n...")
            .map_err(|e| e.to_string())?;
        for i in 0..count {
            let k = base + i;
            let (c1, c2, c3) = (
                chars[k % chars.len()],
                chars[(k / chars.len() + k * 7) % chars.len()],
                chars[(k / 17 + k * 13) % chars.len()],
            );
            let a = (b'a' + ((k / (26 * 26 * 26)) % 26) as u8) as char;
            let b = (b'a' + ((k / (26 * 26)) % 26) as u8) as char;
            let c = (b'a' + ((k / 26) % 26) as u8) as char;
            let d = (b'a' + (k % 26) as u8) as char;
            writeln!(w, "{c1}{c2}{c3}\t{a}{b}{c}{d}\t{}", 1_000_000 - (i % 100_000))
                .map_err(|e| e.to_string())?;
        }
        w.flush().map_err(|e| e.to_string())?;
    }
    fs::write(dir.join("default.custom.yaml"), "patch:\n  schema_list:\n    - schema: bigscheme\n")
        .map_err(|e| e.to_string())
}

fn copy_dir(src: &Path, dst: &Path) -> Result<(), String> {
    fs::create_dir_all(dst).map_err(|e| e.to_string())?;
    for entry in fs::read_dir(src).map_err(|e| e.to_string())? {
        let entry = entry.map_err(|e| e.to_string())?;
        let (from, to) = (entry.path(), dst.join(entry.file_name()));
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

fn new_workspace(bundled_src: &Path) -> Result<(tempfile::TempDir, BenchHost), String> {
    let temp = tempfile::tempdir().map_err(|e| e.to_string())?;
    let (root, data_dir, cache_dir, resource_dir) = (
        temp.path().join("user"),
        temp.path().join("app-data"),
        temp.path().join("cache"),
        temp.path().join("resources"),
    );
    for d in [&root, &data_dir, &cache_dir] {
        fs::create_dir_all(d).map_err(|e| e.to_string())?;
    }
    let shared = resource_dir.join("rime-data");
    if bundled_src.is_dir() {
        copy_dir(bundled_src, &shared)?;
    } else {
        fs::create_dir_all(&shared).map_err(|e| e.to_string())?;
        fs::write(shared.join("default.yaml"), "config_version: '1'\nschema_list: []\n")
            .map_err(|e| e.to_string())?;
    }
    let core = Core::new(
        AppEnv {
            data_dir,
            cache_dir,
            resource_dir,
            app_version: "bench".into(),
            platform: Platform::MacOs,
        },
        Arc::new(NullSink),
    )
    .map_err(|e| e.to_string())?;
    package_migration::start_app(&core, &root).map_err(|e| e.to_string())?;
    Ok((temp, BenchHost { root, shared, core }))
}

async fn measure_op<F, Fut>(root: &Path, key: &str, op: F) -> Result<RunSample, String>
where
    F: FnOnce() -> Fut,
    Fut: std::future::Future<Output = Result<(), String>>,
{
    let before = snapshot_build_files(root, key);
    isolated_deploy::reset_input_check_counters();
    let t0 = Instant::now();
    op().await?;
    let total_ms = t0.elapsed().as_secs_f64() * 1000.0;
    let c = isolated_deploy::input_check_counters();
    let after = snapshot_build_files(root, key);
    let rebuilt = after.iter().filter(|(k, v)| before.get(*k) != Some(*v)).count();
    Ok(RunSample {
        total_ms,
        hashed_bytes: c.bytes_hashed,
        files_hashed: c.files_hashed,
        sync_ms: c.sync_barrier_ns as f64 / 1_000_000.0,
        sync_files: c.sync_barrier_files,
        rebuilt,
        total_outputs: after.len(),
    })
}

#[allow(clippy::too_many_arguments)]
async fn bench_package_suite(
    name: &str,
    source_path: &Path,
    bundled_src: &Path,
    repeats: usize,
    selected: Option<&[String]>,
    user_word: bool,
    switch_test: Option<(&str, &str)>,
    dict_edit: Option<&str>,
    lua_or_schema_edit: Option<&str>,
) -> Result<(), String> {
    println!("\n=== Package: {name} (repeats={repeats}, load={}) ===", load_avg_string());
    let mut rows: [Vec<RunSample>; 9] = Default::default();
    for rep in 0..repeats {
        let (temp, host) = new_workspace(bundled_src)?;
        let peer_dir = temp.path().join("tiny-peer");
        fs::create_dir_all(&peer_dir).map_err(|e| e.to_string())?;
        fs::write(
            peer_dir.join("tinypeer.schema.yaml"),
            "schema:\n  schema_id: tinypeer\n  name: TinyPeer\nengine:\n  translators: [table_translator]\ntranslator:\n  dictionary: tinypeer\n  enable_user_dict: false\n",
        )
        .map_err(|e| e.to_string())?;
        fs::write(peer_dir.join("tinypeer.dict.yaml"), "---\nname: tinypeer\nversion: '1'\n...\n测\tc\t10\n")
            .map_err(|e| e.to_string())?;
        let peer = packages::import_local_scheme(&host.core, &peer_dir, "TinyPeer", None)
            .map_err(|e| e.to_string())?;
        deploy::deploy_package(&host.core, &host.root, &peer).await?;

        let key = packages::import_local_scheme_selected(&host.core, source_path, name, None, selected)
            .map_err(|e| e.to_string())?;
        rows[0].push(
            measure_op(&host.root, &key, || async {
                deploy::deploy_package(&host.core, &host.root, &key).await?;
                deploy::switch_package(&host.core, &host.root, &key).await
            })
            .await?,
        );
        tokio::time::sleep(Duration::from_secs(3)).await;
        deploy::deploy_package(&host.core, &host.root, &key).await?;
        rows[7].push(measure_op(&host.root, &key, || deploy::deploy_package(&host.core, &host.root, &key)).await?);

        deploy::switch_package(&host.core, &host.root, &peer).await?;
        rows[6].push(measure_op(&host.root, &key, || deploy::switch_package(&host.core, &host.root, &key)).await?);

        if let Some((schema, opt)) = switch_test {
            rows[4].push(
                measure_op(&host.root, &key, || async {
                    ime_settings::set_schema_switch(host.clone(), schema, opt, 1).map_err(|e| e.to_string())
                })
                .await?,
            );
        }
        if user_word {
            let word = format!("基准新词{rep}");
            rows[3].push(
                measure_op(&host.root, &key, || async {
                    user_words::add_user_word(&host.core, "keytao", &host.root, &word, "jzxc", None)
                        .map_err(|e| e.to_string())?;
                    deploy::deploy_package(&host.core, &host.root, &key).await
                })
                .await?,
            );
        }
        let next_size = Some(if rep % 2 == 0 { 7 } else { 8 });
        rows[5].push(
            measure_op(&host.root, &key, || async {
                ime_settings::set_candidate_page_size(&host.root, next_size)?;
                deploy::deploy_package(&host.core, &host.root, &key).await
            })
            .await?,
        );
        let rt = RuntimeDirs::isolated_user_data_dir(&host.root, &key).unwrap();
        if let Some(rel) = lua_or_schema_edit
            && rt.join(rel).is_file()
        {
            let mut b = fs::read(rt.join(rel)).map_err(|e| e.to_string())?;
            let line = if rel.ends_with(".lua") { format!("\n-- bench {rep}\n") } else { format!("\n# bench {rep}\n") };
            b.extend_from_slice(line.as_bytes());
            fs::write(rt.join(rel), b).map_err(|e| e.to_string())?;
            rows[2].push(measure_op(&host.root, &key, || deploy::deploy_package(&host.core, &host.root, &key)).await?);
        }
        if let Some(rel) = dict_edit
            && rt.join(rel).is_file()
        {
            let mut b = fs::read(rt.join(rel)).map_err(|e| e.to_string())?;
            b.extend_from_slice(format!("\n基准词{rep}\tjzc\t100\n").as_bytes());
            fs::write(rt.join(rel), b).map_err(|e| e.to_string())?;
            rows[1].push(measure_op(&host.root, &key, || deploy::deploy_package(&host.core, &host.root, &key)).await?);
        }
        rows[8].push(
            measure_op(&host.root, &key, || async {
                packages::remove_scheme_package(&host.core, &key, &host).await.map_err(|e| e.to_string())
            })
            .await?,
        );
    }
    let labels = [
        "1. first_install",
        "2. update_1_dict",
        "3. update_schema_or_lua",
        "4. add_1_user_word",
        "5. change_1_switch",
        "6. change_page_size",
        "7. switch_used_before",
        "8. deploy_nothing_changed",
        "9. remove_scheme",
    ];
    for (label, samples) in labels.iter().zip(&rows) {
        print_scenario(label, samples);
    }
    Ok(())
}

#[tokio::main]
async fn main() -> ExitCode {
    let args: Vec<String> = env::args().skip(1).collect();
    let (mut pkg_dir, mut bundled, mut repeats, mut big_lines, mut only) = (
        None::<PathBuf>,
        PathBuf::from("vendor/librime/macos-universal/rime-data"),
        3usize,
        100_000usize,
        None::<String>,
    );
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--pkg-dir" => { i += 1; pkg_dir = Some(PathBuf::from(&args[i])); }
            "--bundled" => { i += 1; bundled = PathBuf::from(&args[i]); }
            "--repeats" => { i += 1; repeats = args[i].parse().unwrap_or(3); }
            "--big-lines" => { i += 1; big_lines = args[i].parse().unwrap_or(100_000); }
            "--only" => { i += 1; only = Some(args[i].clone()); }
            other => { eprintln!("unknown arg: {other}"); return ExitCode::FAILURE; }
        }
        i += 1;
    }
    println!("perf_deploy: repeats={repeats} big_lines={big_lines} load={}", load_avg_string());
    let should = |tag: &str| only.as_deref().is_none_or(|o| o.split(',').any(|p| p.trim() == tag));
    let run = async {
        if let Some(dir) = &pkg_dir {
            for (tag, zip, sel, uw, sw, dict, lua) in [
                ("keytao", "keytao.zip", None, true, Some(("keytao", "simplification")), Some("keytao.supplement.dict.yaml"), Some("lua/keytao_filter.lua")),
                ("rime_frost", "rime_frost.zip", Some(vec!["rime_frost".into()]), false, Some(("rime_frost", "traditionalization")), Some("cn_dicts/others.dict.yaml"), Some("rime_frost.schema.yaml")),
                ("wanxiang", "wanxiang.zip", Some(vec!["wanxiang".into()]), false, Some(("wanxiang", "emoji")), Some("dicts/cuoyin.dict.yaml"), Some("lua/wanxiang/version_display.lua")),
            ] {
                let p = dir.join(zip);
                if should(tag) && p.is_file() {
                    bench_package_suite(tag, &p, &bundled, repeats, sel.as_deref(), uw, sw, dict, lua).await?;
                }
            }
        }
        if should("big") {
            let tmp = tempfile::tempdir().map_err(|e| e.to_string())?;
            generate_big_scheme(tmp.path(), big_lines)?;
            bench_package_suite("bigscheme", tmp.path(), &bundled, repeats, None, false, None, Some("bigscheme.part2.dict.yaml"), Some("bigscheme.schema.yaml")).await?;
        }
        Ok::<(), String>(())
    };
    match run.await {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => { eprintln!("perf_deploy failed: {e}"); ExitCode::FAILURE }
    }
}
