use keytao_app_core::{
    AppEnv, Core, CoreEvent, EventSink, Platform,
    ime_host::ImeHost,
    scheme_host::SchemeHost,
};
use keytao_core::RuntimeDirs;
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs, io,
    path::{Path, PathBuf},
    sync::Arc,
    time::Instant,
};

#[repr(C)]
#[derive(Default, Clone, Copy)]
struct ProbeCounters {
    opens: u64,
    bytes_read: u64,
    yaml_opens: u64,
    dict_opens: u64,
    dict_bytes: u64,
    stats: u64,
}

#[cfg(unix)]
struct Probe {
    reset: Option<unsafe extern "C" fn()>,
    snapshot: Option<unsafe extern "C" fn(*mut ProbeCounters)>,
}

#[cfg(unix)]
impl Probe {
    fn load() -> Self {
        unsafe {
            let reset = libc::dlsym(libc::RTLD_DEFAULT, c"keytao_probe_reset".as_ptr());
            let snapshot = libc::dlsym(libc::RTLD_DEFAULT, c"keytao_probe_snapshot".as_ptr());
            Self {
                reset: if reset.is_null() {
                    None
                } else {
                    Some(std::mem::transmute::<*mut libc::c_void, unsafe extern "C" fn()>(reset))
                },
                snapshot: if snapshot.is_null() {
                    None
                } else {
                    Some(std::mem::transmute::<
                        *mut libc::c_void,
                        unsafe extern "C" fn(*mut ProbeCounters),
                    >(snapshot))
                },
            }
        }
    }

    fn reset(&self) {
        if let Some(f) = self.reset {
            unsafe { f() };
        }
    }

    fn snapshot(&self) -> ProbeCounters {
        let mut c = ProbeCounters::default();
        if let Some(f) = self.snapshot {
            unsafe { f(&mut c) };
        }
        c
    }
}

struct NullSink;
impl EventSink for NullSink {
    fn emit(&self, _: CoreEvent) {}
}

#[derive(Clone)]
struct BenchHost {
    root: PathBuf,
}

impl ImeHost for BenchHost {
    fn user_root(&self) -> Result<PathBuf, String> {
        Ok(self.root.clone())
    }
    fn write_reload_stamp(&self, root: &Path) -> Result<Option<PathBuf>, String> {
        keytao_core::ReloadStamp::write(root).map(Some)
    }
}

impl SchemeHost for BenchHost {
    fn user_root(&self) -> Result<PathBuf, String> {
        Ok(self.root.clone())
    }
    async fn deploy(&self) -> Result<(), String> {
        Ok(())
    }
    async fn deploy_package(&self, _key: &str) -> Result<(), String> {
        Ok(())
    }
    async fn switch_package(&self, _key: &str) -> Result<(), String> {
        Ok(())
    }
    fn write_reload_stamp(&self, root: &Path) -> Result<Option<PathBuf>, String> {
        keytao_core::ReloadStamp::write(root).map(Some)
    }
}

fn new_core(user_root: &Path, cache_dir: &Path) -> Arc<Core> {
    Core::new(
        AppEnv {
            data_dir: user_root.to_path_buf(),
            cache_dir: cache_dir.to_path_buf(),
            resource_dir: user_root.to_path_buf(),
            app_version: "4.0.0-alpha.4".into(),
            platform: Platform::Android,
        },
        Arc::new(NullSink),
    )
    .expect("Core::new")
}

// Compute the exact same package input signature as keytao_core::isolated_deploy so the
// synthetic fixture has genuine matching receipts (.keytao-desktop-inputs.json).
fn sha256_file(path: &Path) -> io::Result<[u8; 32]> {
    let mut hash = Sha256::new();
    io::copy(&mut io::BufReader::new(fs::File::open(path)?), &mut hash)?;
    Ok(hash.finalize().into())
}

fn excluded_input(name: &str, shared: bool, top_level: bool) -> bool {
    let lower = name.to_ascii_lowercase();
    let shared_source = shared
        && top_level
        && matches!(
            lower.as_str(),
            "build" | "scheme-packages" | "rime-data" | "shared"
        );
    (!shared_source && keytao_core::isolated_deploy::reserved_package_input_component(name, top_level))
        || matches!(
            lower.as_str(),
            "user.yaml"
                | "installation.yaml"
                | "app-state.json"
                | "auth-tokens.json"
                | "keytao-ime.json.lock"
        )
        || name == "previous-build"
}

fn walk_files(root: &Path, shared: bool, out: &mut BTreeMap<PathBuf, [u8; 32]>) -> io::Result<()> {
    fn visit(
        root: &Path,
        dir: &Path,
        shared: bool,
        out: &mut BTreeMap<PathBuf, [u8; 32]>,
    ) -> io::Result<()> {
        for entry in fs::read_dir(dir)? {
            let entry = entry?;
            let path = entry.path();
            let relative = path.strip_prefix(root).unwrap();
            let name = entry.file_name();
            let name = name.to_string_lossy();
            if excluded_input(&name, shared, root == dir) {
                continue;
            }
            let kind = entry.file_type()?;
            if kind.is_dir() {
                visit(root, &path, shared, out)?;
            } else if kind.is_file() {
                if shared
                    || !keytao_core::isolated_deploy::LUA_RUNTIME_STATE
                        .iter()
                        .any(|n| relative == Path::new(n))
                {
                    out.insert(relative.to_path_buf(), sha256_file(&path)?);
                }
            }
        }
        Ok(())
    }
    visit(root, root, shared, out)
}

fn compute_package_inputs(control_root: &Path, dirs: &RuntimeDirs) -> [u8; 32] {
    let mut hash = Sha256::new();
    hash.update(b"keytao-package-inputs/v1\0");
    let bundled = fs::read_to_string(control_root.join("rime-data/.bundled-version"))
        .unwrap_or_default();
    let fp = format!("keytao-core/0.1.0;bundled/{bundled}");
    hash.update(fp);
    hash.update([0]);
    let rime_ver = keytao_core::librime_runtime_version().expect("librime version");
    hash.update(rime_ver);

    let mut shared = BTreeMap::new();
    walk_files(&dirs.shared_data_dir, true, &mut shared).unwrap();
    let mut user = BTreeMap::new();
    walk_files(&dirs.user_data_dir, false, &mut user).unwrap();
    for name in keytao_core::isolated_deploy::LUA_RUNTIME_STATE {
        if let Some((p, t)) = shared.get_key_value(Path::new(name)) {
            user.insert(p.clone(), *t);
        }
    }
    let prebuilt = (dirs.prebuilt_data_dir != dirs.shared_data_dir.join("build")
        && dirs.prebuilt_data_dir.is_dir())
    .then(|| {
        let mut p = BTreeMap::new();
        walk_files(&dirs.prebuilt_data_dir, true, &mut p).unwrap();
        p
    });
    for (index, files) in [user, shared].into_iter().chain(prebuilt).enumerate() {
        hash.update([index as u8]);
        hash.update(serde_json::to_vec(&files).unwrap());
    }
    hash.finalize().into()
}

fn prepare_fixture(user_root: &Path, cache_dir: &Path) {
    let core = new_core(user_root, cache_dir);
    let shared = keytao_app_core::deploy::deploy_shared_data_dir(&core, user_root);
    fs::create_dir_all(&shared).ok();

    keytao_app_core::runtime_materialize::materialize_all_installed_packages(
        &core, user_root, &shared,
    )
    .expect("materialize_all_installed_packages");

    let keys = [
        ("local-xkjd-xy", "xkjd_xy"),
        ("keytao", "keytao"),
        ("xmjd", "xmjd6"),
        ("wanxiang", "wanxiang"),
        ("rime_frost", "rime_frost"),
        ("rime_ice", "rime_ice"),
        ("easy_en", "easy_en"),
    ];
    for (key, default_schema) in keys {
        let dirs = RuntimeDirs::for_package_in_store(user_root, &shared, user_root, key)
            .or_else(|| RuntimeDirs::for_package(user_root, &shared, key))
            .unwrap_or_else(|| panic!("RuntimeDirs for {key}"));
        let build = &dirs.staging_dir;
        fs::create_dir_all(build).unwrap();

        // Determine actual schema list from default.custom.yaml or fallback
        let schema_ids = ["default.custom.yaml", "default-custom.yaml", "default.yaml"]
            .into_iter()
            .find_map(|n| fs::read_to_string(dirs.user_data_dir.join(n)).ok())
            .map(|c| keytao_core::parse_schema_list(&c))
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| vec![default_schema.to_string()]);

        let mut default_yaml = String::from("schema_list:\n");
        for id in &schema_ids {
            default_yaml.push_str(&format!("  - schema: {id}\n"));
            let src = dirs.user_data_dir.join(format!("{id}.schema.yaml"));
            let shared_src = dirs.shared_data_dir.join(format!("{id}.schema.yaml"));
            let dst = build.join(format!("{id}.schema.yaml"));
            if src.is_file() {
                fs::copy(&src, &dst).unwrap();
            } else if shared_src.is_file() {
                fs::copy(&shared_src, &dst).unwrap();
            } else {
                fs::write(&dst, format!("schema:\n  schema_id: {id}\n  name: {id}\n")).unwrap();
            }
        }
        // If easy_en is installed and this is not easy_en, ensure easy_en is present in build
        // so ensure_easy_english_deployed sees it deployed and does not trigger a deploy!
        if key != "easy_en" {
            default_yaml.push_str("  - schema: easy_en\n");
            fs::write(
                build.join("easy_en.schema.yaml"),
                "schema:\n  schema_id: easy_en\n  name: Easy English\n",
            )
            .unwrap();
        }
        fs::write(build.join("default.yaml"), default_yaml).unwrap();

        // Write .keytao-deployed
        let fp = "keytao-core/0.1.0;bundled/";
        let deployed = serde_json::json!({
            "fingerprint": fp,
            "schemas": schema_ids,
        });
        fs::write(
            build.join(".keytao-deployed"),
            serde_json::to_vec(&deployed).unwrap(),
        )
        .unwrap();

        // Write .keytao-schema-inputs.json
        let schema_receipt_path = build.join(".keytao-schema-inputs.json");
        fs::write(&schema_receipt_path, b"{}").unwrap();

        // Write .keytao-desktop-inputs.json
        let package_inputs = compute_package_inputs(user_root, &dirs);
        let schema_receipt = sha256_file(&schema_receipt_path).unwrap();
        let mut outputs = BTreeMap::<PathBuf, u64>::new();
        for entry in fs::read_dir(build).unwrap() {
            let entry = entry.unwrap();
            let name = entry.file_name();
            if name == ".keytao-desktop-inputs.json" || name == ".keytao-schema-inputs.json" {
                continue;
            }
            let meta = fs::symlink_metadata(entry.path()).unwrap();
            if meta.is_file() {
                outputs.insert(name.into(), meta.len());
            }
        }
        let receipt = serde_json::json!({
            "package_inputs": package_inputs,
            "schema_receipt": schema_receipt,
            "outputs": outputs,
        });
        fs::write(
            build.join(".keytao-desktop-inputs.json"),
            serde_json::to_vec(&receipt).unwrap(),
        )
        .unwrap();
        // Remove any input cache so cold-no-cache pass starts clean
        let _ = fs::remove_file(dirs.user_data_dir.join(".keytao-package-input-cache.json"));
    }

    // Create 3 own keyboards
    let kb_path = user_root.join("keyboard.yaml");
    let builtins = keytao_theme::keyboard_store::list_keyboards(&kb_path).expect("list_keyboards");
    let base_kb_id = builtins[0].id.clone();
    for i in 1..=3 {
        keytao_theme::keyboard_store::duplicate_keyboard(
            &kb_path,
            &base_kb_id,
            Some(&format!("我的键盘 {i}")),
        )
        .expect("duplicate_keyboard");
    }

    // Create 2 own themes
    let theme_path = user_root.join("theme.yaml");
    let themes = keytao_theme::theme_store::list_themes(&theme_path).expect("list_themes");
    let base_theme_id = themes[0].id.clone();
    for _ in 1..=2 {
        keytao_theme::theme_store::duplicate_theme(&theme_path, &base_theme_id).expect("duplicate_theme");
    }

    // Wait 3s so every file's ctime/mtime passes the 2s cacheable_input_stat cutoff
    eprintln!("Waiting 3s for file ctime cutoff...");
    std::thread::sleep(std::time::Duration::from_secs(3));

    // Verify all packages report installed=true, deployed=true
    let local = keytao_app_core::scheme::check_local_schema(&core, Some(user_root.to_path_buf()))
        .expect("check_local_schema");
    eprintln!(
        "Verified local: installed={} deployed={} build_available={} schemas={:?}",
        local.installed, local.deployed, local.build_available, local.schemas
    );
    let wx = keytao_app_core::wanxiang::wanxiang_status(&core, user_root).expect("wanxiang");
    let rf = keytao_app_core::rime_frost::rime_frost_status(&core, user_root).expect("rime_frost");
    let ri = keytao_app_core::rime_ice::rime_ice_status(&core, user_root).expect("rime_ice");
    let ee = keytao_app_core::addon::addon_schema_status(
        &core,
        || Ok(user_root.to_path_buf()),
        "easy_en".to_string(),
    )
    .expect("easy_en");
    eprintln!(
        "Verified addons: wanxiang=({},{}) rime_frost=({},{}) rime_ice=({},{}) easy_en=({},{})",
        wx.installed, wx.deployed, rf.installed, rf.deployed, ri.installed, ri.deployed, ee.installed, ee.deployed
    );
}

fn clear_input_caches(user_root: &Path) {
    let runtime = user_root.join("runtime");
    if let Ok(entries) = fs::read_dir(&runtime) {
        for entry in entries.flatten() {
            let _ = fs::remove_file(entry.path().join(".keytao-package-input-cache.json"));
            let _ = fs::remove_file(entry.path().join(".keytao-package-input-files.json"));
        }
    }
}

struct Row {
    name: &'static str,
    ms: f64,
    c: ProbeCounters,
    hashes: u64,
    hash_bytes: u64,
}

fn run_pass(
    label: &str,
    user_root: &Path,
    cache_dir: &Path,
    existing_core: Option<Arc<Core>>,
    rt: &tokio::runtime::Runtime,
    probe: &Probe,
) -> Arc<Core> {
    let host = BenchHost {
        root: user_root.to_path_buf(),
    };
    let mut rows: Vec<Row> = Vec::new();

    macro_rules! measure {
        ($name:expr, $body:expr) => {{
            probe.reset();
            keytao_core::isolated_deploy::reset_input_check_counters();
            let t0 = Instant::now();
            let res = $body;
            let elapsed = t0.elapsed().as_secs_f64() * 1000.0;
            let c = probe.snapshot();
            let ic = keytao_core::isolated_deploy::input_check_counters();
            rows.push(Row {
                name: $name,
                ms: elapsed,
                c,
                hashes: ic.files_hashed,
                hash_bytes: ic.bytes_hashed,
            });
            res
        }};
    }

    let core = match existing_core {
        Some(c) => c,
        None => measure!("init_core (Core::new + cleanup_trashed_fonts)", {
            let c = new_core(user_root, cache_dir);
            keytao_app_core::user_fonts::cleanup_trashed_fonts_for_host(&host);
            c
        }),
    };

    if label != "RESUME" {
        measure!("get_scheme_sync_state", {
            let _ = keytao_app_core::scheme_sync::sync_state(&core);
        });
        measure!("onboarding", {
            let _ = core.onboarding();
        });
        measure!("package_migration_pending", {
            let _ = RuntimeDirs::needs_migration(user_root);
        });
        measure!("migrate_to_isolated (start_app + ensure_easy_en)", {
            keytao_app_core::package_migration::start_app(&core, user_root).unwrap();
            let _ = rt.block_on(keytao_app_core::addon::ensure_easy_english_deployed(&core, &host));
        });
        measure!("pending_migration_backup_dir", {
            let _ = keytao_app_core::package_migration::pending_backup_notice(user_root);
        });
    }

    // Platform / speech local checks
    if label != "RESUME" {
        measure!("speech_model_status(false)", {
            let _ = rt.block_on(keytao_app_core::speech_models::status(&core, Some(user_root), false));
        });
        measure!("tiny_asr_status(false)", {
            let _ = rt.block_on(keytao_app_core::tinyasr::status(&core, Some(user_root), false));
        });
    }

    // _readLocal group
    measure!("input_engine + input_engine_enabled", {
        let _ = keytao_app_core::libjd::input_engine(user_root);
        let _ = keytao_core::engine_choice::is_enabled(user_root);
    });
    measure!("check_local_schema", {
        let r = keytao_app_core::scheme::check_local_schema(&core, Some(user_root.to_path_buf())).unwrap();
        assert!(r.deployed, "expected active package deployed");
    });
    measure!("addon_schema_status(easy_en)", {
        let _ = keytao_app_core::addon::addon_schema_status(
            &core,
            || Ok(user_root.to_path_buf()),
            "easy_en".to_string(),
        );
    });
    measure!("rime_ice_status", {
        let _ = keytao_app_core::rime_ice::rime_ice_status(&core, user_root);
    });
    measure!("isolated_packages", {
        let _ = keytao_app_core::runtime_materialize::isolated_packages(&core, user_root);
    });
    measure!("get_schemas", {
        let _ = keytao_app_core::ime_settings::get_schemas(host.clone());
    });
    measure!("get_schema_switches", {
        let _ = keytao_app_core::ime_settings::get_schema_switches(host.clone());
    });
    measure!("active_schema_logo_path", {
        let _ = keytao_app_core::deploy::active_schema_logo_path(user_root);
    });

    // _readInstalledPackages group
    measure!("list_installed_packages (+ cache_sizes)", {
        let pkgs = keytao_app_core::packages::list_installed_packages(&core).unwrap();
        for p in &pkgs {
            let _ = keytao_app_core::package_cache::cache_sizes(&core, user_root, &p.scheme_key);
        }
    });
    measure!("libjd_status", {
        let _ = keytao_app_core::libjd::libjd_status();
    });

    // Addon & grammar statuses
    measure!("wanxiang_status", {
        let _ = keytao_app_core::wanxiang::wanxiang_status(&core, user_root);
    });
    measure!("wanxiang_grammar_status", {
        let _ = keytao_app_core::wanxiang::grammar_status_for(&core, user_root);
    });
    measure!("grammar_models_status", {
        let _ = keytao_app_core::grammar_models::status(&core, user_root);
    });
    measure!("rime_frost_status", {
        let _ = keytao_app_core::rime_frost::rime_frost_status(&core, user_root);
    });
    measure!("other_addons (mint/lssp/kagiroi/jaroomaji/bopomofo)", {
        let _ = keytao_app_core::rime_mint::rime_mint_status(&core, user_root);
        let _ = keytao_app_core::rime_lssp::rime_lssp_status(&core, user_root);
        let _ = keytao_app_core::language_addons::kagiroi_status(&core, user_root);
        let _ = keytao_app_core::language_addons::jaroomaji_status(&core, user_root);
        let _ = keytao_app_core::language_addons::bopomofo_status(&core, user_root);
    });

    // Versions & settings
    measure!("get_component_versions", {
        let _ = keytao_app_core::component_versions::get_component_versions(&core, &host, None, None);
    });
    measure!("candidate_page_size + cloud_prediction", {
        let _ = keytao_app_core::ime_settings::read_candidate_page_size(user_root);
        let _ = keytao_app_core::ime_settings::get_cloud_prediction_settings(host.clone());
    });
    measure!("get_android_ime_input_settings", {
        let _ = rt.block_on(keytao_app_core::ime_settings::get_android_ime_input_settings(host.clone()));
    });
    measure!("mobile_key_sounds + toolbar_buttons", {
        let _ = keytao_app_core::ime_settings::read_mobile_key_sound_settings_from_root(
            user_root,
            String::new(),
        );
        let _ = keytao_app_core::ime_settings::read_mobile_toolbar_buttons_at(user_root);
    });

    // Theme + preview (using user_root/theme.yaml directly so we never touch ~/Library)
    let theme_path = user_root.join("theme.yaml");
    measure!("get_theme_library (_refreshActiveThemeId)", {
        let _ = keytao_theme::theme_store::list_themes(&theme_path);
    });
    measure!("get_theme_adjustments", {
        let _ = keytao_theme::theme_store::get_theme_adjustments(&theme_path);
    });
    measure!("resolve_candidate_panel_preview (SYNC!)", {
        let _ = keytao_theme::resolve_candidate_panel_preview_from_paths(
            keytao_theme::default_bundled_theme_path().as_deref(),
            Some(&theme_path),
            keytao_theme::EffectiveColorScheme::Light,
            keytao_theme::UiColorScheme::Auto,
            "#2563eb",
            18.0,
            None,
            "",
        );
    });

    // Keyboard library
    let kb_path = user_root.join("keyboard.yaml");
    measure!("get_keyboard_library", {
        let _ = keytao_theme::keyboard_store::list_keyboards(&kb_path);
    });
    measure!("get_recommended_keyboard_for_schema", {
        let _ = keytao_theme::keyboard_store::recommended_keyboard_for_schema(&kb_path, "xkjd_xy");
    });

    println!("\n=== {label} ===");
    println!(
        "{:<54} {:>8} {:>7} {:>10} {:>6} {:>6} {:>10} {:>7} {:>6} {:>10}",
        "Call", "ms", "opens", "bytes", "yaml", "dict", "dict_B", "stats", "hash#", "hash_B"
    );
    println!("{}", "-".repeat(133));
    let mut tot_ms = 0.0;
    let mut tot_opens = 0u64;
    let mut tot_bytes = 0u64;
    let mut tot_yaml = 0u64;
    let mut tot_dict = 0u64;
    let mut tot_dict_b = 0u64;
    let mut tot_stats = 0u64;
    let mut tot_hashes = 0u64;
    let mut tot_hash_b = 0u64;
    for r in &rows {
        tot_ms += r.ms;
        tot_opens += r.c.opens;
        tot_bytes += r.c.bytes_read;
        tot_yaml += r.c.yaml_opens;
        tot_dict += r.c.dict_opens;
        tot_dict_b += r.c.dict_bytes;
        tot_stats += r.c.stats;
        tot_hashes += r.hashes;
        tot_hash_b += r.hash_bytes;
        println!(
            "{:<54} {:>8.2} {:>7} {:>10} {:>6} {:>6} {:>10} {:>7} {:>6} {:>10}",
            r.name, r.ms, r.c.opens, r.c.bytes_read, r.c.yaml_opens, r.c.dict_opens, r.c.dict_bytes, r.c.stats, r.hashes, r.hash_bytes
        );
    }
    println!("{}", "-".repeat(133));
    println!(
        "{:<54} {:>8.2} {:>7} {:>10} {:>6} {:>6} {:>10} {:>7} {:>6} {:>10}",
        "TOTAL (sequential sum)", tot_ms, tot_opens, tot_bytes, tot_yaml, tot_dict, tot_dict_b, tot_stats, tot_hashes, tot_hash_b
    );
    core
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let mode = args.get(1).map(String::as_str).unwrap_or("--bench");
    let root = PathBuf::from(
        args.get(2)
            .map(String::as_str)
            .unwrap_or("/private/tmp/keytao-perf-app-start/phone"),
    );
    let user_root = root.join("user_root");
    let cache_dir = root.join("cache");
    let rt = tokio::runtime::Runtime::new().unwrap();

    if mode == "--prepare" {
        prepare_fixture(&user_root, &cache_dir);
        return;
    }

    let probe = Probe::load();
    clear_input_caches(&user_root);
    let _c1 = run_pass("COLD START (no input-stat cache)", &user_root, &cache_dir, None, &rt, &probe);
    let c2 = run_pass("COLD START (warm input-stat cache, fresh Core)", &user_root, &cache_dir, None, &rt, &probe);
    let c3 = run_pass("RESUME (same Core)", &user_root, &cache_dir, Some(c2), &rt, &probe);

    // Verify incremental hashing when 1 small file changes in the 1.5M-line active package:
    let custom = user_root.join("runtime/local-xkjd-xy/default.custom.yaml");
    let orig = fs::read(&custom).unwrap();
    fs::write(&custom, format!("{}\n# edited\n", String::from_utf8_lossy(&orig))).unwrap();
    probe.reset();
    keytao_core::isolated_deploy::reset_input_check_counters();
    let t0 = Instant::now();
    let r = keytao_app_core::scheme::check_local_schema(&c3, Some(user_root.clone())).unwrap();
    let ms = t0.elapsed().as_secs_f64() * 1000.0;
    let pc = probe.snapshot();
    let ic = keytao_core::isolated_deploy::input_check_counters();
    fs::write(&custom, orig).unwrap();
    println!(
        "\n=== INCREMENTAL CHECK (1 small file modified in 1.5M-line package) ===\n\
         deployed={} ms={:.2} opens={} bytes={} dict_opens={} dict_B={} hash#={} hash_B={} dict_hashed={}",
        r.deployed, ms, pc.opens, pc.bytes_read, pc.dict_opens, pc.dict_bytes, ic.files_hashed, ic.bytes_hashed, ic.dict_files_hashed
    );
}
