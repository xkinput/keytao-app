//! Storage lifecycle, crash-safety, upgrade, and performance proof tests.
//!
//! Includes all applicable independent-review proof tests from `c8e5370a`
//! (`review_1a`..`review_5`; `review_7` concerned JPEG theme backgrounds on another branch
//! and does not apply here), plus crash recovery, IME switching, upgrade preservation,
//! Step 6 utility tests, and repeatable lifecycle/timing measurements.

use crate::{
    Core,
    grammar_models::{self, WANXIANG_HANS_ID},
    libjd,
    package_migration,
    package_orphans,
    packages::{self, RepairMode},
    scheme_host::{SchemeHost, tests::AddonHost},
    wanxiang::{self, GrammarModel},
};
use std::{
    collections::{BTreeMap, HashSet},
    fs,
    io::Write,
    path::{Path, PathBuf},
    sync::atomic::Ordering,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

struct NoHardlinkGuard;
impl NoHardlinkGuard {
    fn enter() -> Self {
        wanxiang::FORCE_NO_HARDLINK.store(true, Ordering::SeqCst);
        Self
    }
}
impl Drop for NoHardlinkGuard {
    fn drop(&mut self) {
        wanxiang::FORCE_NO_HARDLINK.store(false, Ordering::SeqCst);
    }
}

struct ModelInUseGuard;
impl ModelInUseGuard {
    fn enter() -> Self {
        grammar_models::SIMULATE_MODEL_IN_USE.store(true, Ordering::SeqCst);
        Self
    }
}
impl Drop for ModelInUseGuard {
    fn drop(&mut self) {
        grammar_models::SIMULATE_MODEL_IN_USE.store(false, Ordering::SeqCst);
    }
}

fn make_zip(files: &[(&str, Vec<u8>)]) -> Vec<u8> {
    let mut cursor = std::io::Cursor::new(Vec::new());
    {
        let mut zip = zip::ZipWriter::new(&mut cursor);
        let options = zip::write::SimpleFileOptions::default();
        for (name, bytes) in files {
            zip.start_file(*name, options).unwrap();
            zip.write_all(bytes).unwrap();
        }
        zip.finish().unwrap();
    }
    cursor.into_inner()
}

fn fake_wanxiang_archive(version: &str) -> Vec<u8> {
    make_zip(&[
        (
            "wanxiang.schema.yaml",
            format!(
                "schema:\n  schema_id: wanxiang\n  name: 万象拼音 {version}\nengine:\n  translators:\n    - table_translator\ntranslator:\n  dictionary: wanxiang\n"
            )
            .into_bytes(),
        ),
        (
            "wanxiang.dict.yaml",
            format!("---\nname: wanxiang\nversion: \"{version}\"\nsort: by_weight\n...\n中\tzh\t100\n")
                .into_bytes(),
        ),
        ("wanxiang_algebra.yaml", b"algebra: []\n".to_vec()),
        ("default.yaml", b"schema_list:\n  - schema: wanxiang\n".to_vec()),
    ])
}

fn fake_scheme_archive(id: &str, name: &str, extra: &[(&str, &[u8])]) -> Vec<u8> {
    let mut files = vec![
        (
            format!("{id}.schema.yaml"),
            format!(
                "schema:\n  schema_id: {id}\n  name: {name}\nengine:\n  translators:\n    - table_translator\ntranslator:\n  dictionary: {id}\n"
            )
            .into_bytes(),
        ),
        (
            format!("{id}.dict.yaml"),
            format!("---\nname: {id}\nversion: \"1\"\nsort: by_weight\n...\n测\tc\t10\n")
                .into_bytes(),
        ),
    ];
    for (k, v) in extra {
        files.push(((*k).to_owned(), (*v).to_vec()));
    }
    let refs: Vec<(&str, Vec<u8>)> = files.iter().map(|(k, v)| (k.as_str(), v.clone())).collect();
    make_zip(&refs)
}

fn install_wanxiang(core: &Core, root: &Path, version: &str, archive: &[u8]) {
    let tmp = tempfile::NamedTempFile::new().unwrap();
    fs::write(tmp.path(), archive).unwrap();
    let pkg = wanxiang::RemotePackage {
        version: version.into(),
        source: "official".into(),
        file: crate::cdn::CdnFile {
            url: "https://dl.keytao.rea.ink/fixture.zip".into(),
            sha256: None,
            size: Some(archive.len() as u64),
        },
    };
    wanxiang::install_archive_into_store_for_test(core, root, tmp.path(), &pkg, "base").unwrap();
}

fn install_fake_model(root: &Path, bytes: &[u8]) -> GrammarModel {
    let gram = root.join("models/wanxiang-lts-zh-hans.gram");
    fs::create_dir_all(gram.parent().unwrap()).unwrap();
    fs::write(&gram, bytes).unwrap();
    let (sha, size) = wanxiang::fingerprint(&gram).unwrap();
    let model = GrammarModel::from_file("2026.12".into(), size, sha, &gram);
    fs::write(
        root.join(".keytao-wanxiang-grammar.json"),
        serde_json::to_vec(&model).unwrap(),
    )
    .unwrap();
    model
}

fn install_sparse_model(root: &Path, size: u64) -> GrammarModel {
    let gram = root.join("models/wanxiang-lts-zh-hans.gram");
    fs::create_dir_all(gram.parent().unwrap()).unwrap();
    let file = fs::File::create(&gram).unwrap();
    file.set_len(size).unwrap();
    drop(file);
    let sha = "a".repeat(64);
    let model = GrammarModel::from_file("2026.12".into(), size, sha, &gram);
    fs::write(
        root.join(".keytao-wanxiang-grammar.json"),
        serde_json::to_vec(&model).unwrap(),
    )
    .unwrap();
    model
}

fn compiled_grammar_language(root: &Path, pkg: &str, schema: &str) -> Option<String> {
    let path = root.join(format!("runtime/{pkg}/build/{schema}.schema.yaml"));
    let doc: serde_yaml::Value = serde_yaml::from_slice(&fs::read(path).ok()?).ok()?;
    doc["grammar"]["language"].as_str().map(str::to_owned)
}

#[derive(Default, Debug)]
struct StorageStats {
    gram_paths: usize,
    gram_inodes: usize,
    unique_bytes: u64,
    apparent_bytes: u64,
}

fn measure_tree(root: &Path) -> StorageStats {
    let mut stats = StorageStats::default();
    let mut seen_inodes = HashSet::new();
    let mut gram_inodes = HashSet::new();
    fn visit(
        dir: &Path,
        stats: &mut StorageStats,
        seen_inodes: &mut HashSet<wanxiang::FileIdentity>,
        gram_inodes: &mut HashSet<wanxiang::FileIdentity>,
    ) {
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(meta) = fs::symlink_metadata(&path) else {
                continue;
            };
            if crate::package_fs::is_link(&meta) {
                continue;
            }
            if meta.is_dir() {
                visit(&path, stats, seen_inodes, gram_inodes);
            } else if meta.is_file() {
                let len = meta.len();
                let is_gram = path
                    .extension()
                    .and_then(|e| e.to_str())
                    .is_some_and(|e| e.eq_ignore_ascii_case("gram"));
                stats.apparent_bytes += len;
                if is_gram {
                    stats.gram_paths += 1;
                }
                if let Some(id) = wanxiang::file_identity(&path) {
                    if seen_inodes.insert(id) {
                        stats.unique_bytes += len;
                    }
                    if is_gram {
                        gram_inodes.insert(id);
                    }
                } else {
                    stats.unique_bytes += len;
                    if is_gram {
                        stats.gram_inodes += 1;
                    }
                }
            }
        }
    }
    visit(root, &mut stats, &mut seen_inodes, &mut gram_inodes);
    stats.gram_inodes += gram_inodes.len();
    stats
}

fn copy_dir_recursive(src: &Path, dst: &Path) {
    fs::create_dir_all(dst).unwrap();
    for entry in fs::read_dir(src).unwrap().flatten() {
        let from = entry.path();
        let to = dst.join(entry.file_name());
        let meta = fs::symlink_metadata(&from).unwrap();
        if meta.is_dir() {
            copy_dir_recursive(&from, &to);
        } else if meta.is_file() {
            fs::copy(&from, &to).unwrap();
        }
    }
}

/// Point 1a: Two schemes share one model without hard links.
/// Switching active package via the IME (no App running) in BOTH directions keeps
/// the language model working because both schemes reference `../../models/<id>`.
#[tokio::test]
async fn review_1a_no_hardlink_ime_switch_keeps_model_both_directions() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let _no_hl = NoHardlinkGuard::enter();
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    install_wanxiang(&host.core, &root, "v1", &fake_wanxiang_archive("v1"));
    host.deploy_package("wanxiang").await.unwrap();
    packages::store_cloud_archive(
        &host.core,
        "xmjd",
        Some("v1"),
        "official",
        None,
        &fake_scheme_archive("xmjd", "星空键道", &[]),
        &root,
    )
    .unwrap();
    host.deploy_package("xmjd").await.unwrap();
    install_fake_model(&root, b"FAKE-WANXIANG-GRAM-MODEL-PAYLOAD-1A");

    grammar_models::set_schema_model(&host.core, "wanxiang", "wanxiang", Some(WANXIANG_HANS_ID), &host)
        .await
        .unwrap();
    grammar_models::set_schema_model(&host.core, "xmjd", "xmjd", Some(WANXIANG_HANS_ID), &host)
        .await
        .unwrap();

    let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);
    // Switch IME -> wanxiang -> xmjd -> wanxiang without the App.
    for target in ["wanxiang", "xmjd", "wanxiang"] {
        keytao_core::isolated_deploy::switch_ready_package(&root, &shared, target).unwrap();
        assert_eq!(
            keytao_core::RuntimeDirs::active_package_key(&root).as_deref(),
            Some(target)
        );
        assert_eq!(
            compiled_grammar_language(&root, target, target).as_deref(),
            Some("../../models/wanxiang-lts-zh-hans")
        );
        assert!(root.join("models/wanxiang-lts-zh-hans.gram").is_file());
        assert!(!root.join(format!("runtime/{target}/wanxiang-lts-zh-hans.gram")).exists());
    }
    let stats = measure_tree(&root);
    assert_eq!(stats.gram_paths, 1);
    assert_eq!(stats.gram_inodes, 1);
}

/// Point 1b: Deploying an inactive package on a no-hardlink filesystem never touches
/// or steals the active package's model.
#[tokio::test]
async fn review_1b_no_hardlink_inactive_deploy_keeps_active_model() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let _no_hl = NoHardlinkGuard::enter();
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    install_wanxiang(&host.core, &root, "v1", &fake_wanxiang_archive("v1"));
    host.deploy_package("wanxiang").await.unwrap();
    packages::store_cloud_archive(
        &host.core,
        "xmjd",
        Some("v1"),
        "official",
        None,
        &fake_scheme_archive("xmjd", "星空键道", &[]),
        &root,
    )
    .unwrap();
    host.deploy_package("xmjd").await.unwrap();
    install_fake_model(&root, b"FAKE-WANXIANG-GRAM-MODEL-PAYLOAD-1B");

    grammar_models::set_schema_model(&host.core, "xmjd", "xmjd", Some(WANXIANG_HANS_ID), &host)
        .await
        .unwrap();
    grammar_models::set_schema_model(&host.core, "wanxiang", "wanxiang", Some(WANXIANG_HANS_ID), &host)
        .await
        .unwrap();
    let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);
    keytao_core::isolated_deploy::switch_ready_package(&root, &shared, "wanxiang").unwrap();

    // Update/redeploy INACTIVE xmjd in background.
    packages::store_cloud_archive(
        &host.core,
        "xmjd",
        Some("v2"),
        "official",
        None,
        &fake_scheme_archive("xmjd", "星空键道 v2", &[]),
        &root,
    )
    .unwrap();
    host.deploy_package("xmjd").await.unwrap();

    assert_eq!(
        keytao_core::RuntimeDirs::active_package_key(&root).as_deref(),
        Some("wanxiang")
    );
    assert!(root.join("models/wanxiang-lts-zh-hans.gram").is_file());
    assert_eq!(
        compiled_grammar_language(&root, "wanxiang", "wanxiang").as_deref(),
        Some("../../models/wanxiang-lts-zh-hans")
    );
    assert_eq!(measure_tree(&root).gram_paths, 1);
}

/// Point 1c: If an older no-hardlink install left the sole copy of a managed model inside
/// `runtime/<key>/` (with `models/<file>` missing), `reclaim_pending_uninstall` rescues
/// it to `models/` BEFORE stripping the backup.
#[tokio::test]
async fn review_1c_reclaim_pending_uninstall_rescues_sole_model_copy() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let _no_hl = NoHardlinkGuard::enter();
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    install_wanxiang(&host.core, &root, "v1", &fake_wanxiang_archive("v1"));
    host.deploy_package("wanxiang").await.unwrap();
    let runtime = root.join("runtime/wanxiang");

    // Simulate legacy install where runtime/wanxiang/ holds the sole copy and models/ is empty.
    let rt_gram = runtime.join("wanxiang-lts-zh-hans.gram");
    fs::write(&rt_gram, b"FAKE-WANXIANG-GRAM-MODEL-PAYLOAD-1C").unwrap();
    let (sha, size) = wanxiang::fingerprint(&rt_gram).unwrap();
    let model = GrammarModel::from_file("2026.12".into(), size, sha, &rt_gram);
    fs::write(
        root.join(".keytao-wanxiang-grammar.json"),
        serde_json::to_vec(&model).unwrap(),
    )
    .unwrap();
    assert!(!root.join("models/wanxiang-lts-zh-hans.gram").exists());

    fs::write(runtime.join(keytao_core::RuntimeDirs::UNINSTALL_PENDING), b"").unwrap();
    assert!(packages::reclaim_pending_uninstall(&root, "wanxiang", &runtime).unwrap());

    assert!(
        grammar_models::model_path(&root, WANXIANG_HANS_ID).is_some(),
        "reclaim_pending_uninstall must rescue the sole model copy to models/"
    );
    assert_eq!(
        fs::read(root.join("models/wanxiang-lts-zh-hans.gram")).unwrap(),
        b"FAKE-WANXIANG-GRAM-MODEL-PAYLOAD-1C"
    );
    assert_eq!(measure_tree(&root).gram_paths, 1);
}

/// Point 1d: If `models/` cannot accept the rescued model, `prune_runtime_link` NEVER
/// deletes the sole copy in `runtime/<key>/`.
#[test]
fn review_1d_prune_runtime_link_keeps_sole_model_when_store_unavailable() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let runtime = root.join("runtime/wanxiang");
    fs::create_dir_all(&runtime).unwrap();

    let rt_model = runtime.join("wanxiang-lts-zh-hans.gram");
    fs::write(&rt_model, b"SOLE-MODEL-COPY-1D").unwrap();
    let (sha, size) = wanxiang::fingerprint(&rt_model).unwrap();
    let model = GrammarModel::from_file("2026.12".into(), size, sha, &rt_model);
    fs::write(
        root.join(".keytao-wanxiang-grammar.json"),
        serde_json::to_vec(&model).unwrap(),
    )
    .unwrap();
    fs::write(root.join("models"), b"blocker").unwrap();

    let spec = grammar_models::find_spec(WANXIANG_HANS_ID).unwrap();
    grammar_models::prune_runtime_link(&root, &runtime, spec, spec.file_name);

    assert!(
        rt_model.is_file(),
        "prune_runtime_link must never delete the sole model copy when models/ is unavailable"
    );
}

/// Point 2a: Failed uninstall rolls back cleanly and keeps both `models/<file>` and any
/// legacy hard-linked runtime model completely intact.
#[tokio::test]
async fn review_2a_hardlink_failed_uninstall_preserves_runtime_model() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    packages::store_cloud_archive(
        &host.core,
        "xmjd",
        Some("v1"),
        "official",
        None,
        &fake_scheme_archive("xmjd", "星空键道", &[]),
        &root,
    )
    .unwrap();
    host.deploy_package("xmjd").await.unwrap();
    install_fake_model(&root, b"FAKE-WANXIANG-GRAM-MODEL-PAYLOAD-2A");
    // Also place a legacy hard link in runtime/xmjd/ to test pre-upgrade layout rollback.
    let rt_model = root.join("runtime/xmjd/wanxiang-lts-zh-hans.gram");
    fs::hard_link(root.join("models/wanxiang-lts-zh-hans.gram"), &rt_model).unwrap();

    let err = packages::uninstall_runtime(&host.core, &root, "xmjd", || {
        Err("simulated source removal failure".into())
    })
    .unwrap_err();
    assert!(err.contains("simulated source removal failure"));

    assert!(rt_model.is_file(), "rolled-back uninstall must restore runtime model link intact");
    assert!(root.join("models/wanxiang-lts-zh-hans.gram").is_file());
}

/// Point 2b: Failed repair rolls back cleanly and keeps both `models/<file>` and any
/// legacy hard-linked runtime model completely intact.
#[tokio::test]
async fn review_2b_hardlink_failed_repair_rollback_preserves_runtime_model() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    let archive = fake_scheme_archive("xmjd", "星空键道", &[]);
    packages::store_cloud_archive(&host.core, "xmjd", Some("v1"), "official", None, &archive, &root)
        .unwrap();
    host.deploy_package("xmjd").await.unwrap();
    install_fake_model(&root, b"FAKE-WANXIANG-GRAM-MODEL-PAYLOAD-2B");
    let rt_model = root.join("runtime/xmjd/wanxiang-lts-zh-hans.gram");
    fs::hard_link(root.join("models/wanxiang-lts-zh-hans.gram"), &rt_model).unwrap();

    let state_path = host.core.env().data_dir.join("app-state.json");
    let _ = fs::remove_file(&state_path);
    fs::create_dir(&state_path).unwrap();

    let fresh = fake_scheme_archive("xmjd", "星空键道 v2", &[]);
    let err = packages::repair_package_for_redeploy_with(
        &host.core,
        &root,
        "xmjd",
        RepairMode::BackUpRuntime,
        async move |core, r, key| {
            packages::store_cloud_archive(core, &key, Some("v2"), "official", None, &fresh, r)?;
            Ok(())
        },
    )
    .await
    .unwrap_err();
    let _ = fs::remove_dir(&state_path);
    assert!(err.to_string().contains("已恢复原有方案和运行数据"), "{err}");

    assert!(rt_model.is_file(), "rolled-back repair must restore runtime model link intact");
    assert!(root.join("models/wanxiang-lts-zh-hans.gram").is_file());
}

/// Point 3: A user-customized cloud-synced package (`source = "cloud"`, `scheme_cloud_ids`)
/// keeps its `package-store/<key>` inside the repair backup so custom files are never lost.
#[tokio::test]
async fn review_3_repair_backup_preserves_user_customized_cloud_package() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    let custom_pkg = fake_scheme_archive(
        "xmjd",
        "星空键道（自改云端版）",
        &[("my_custom_rules.yaml", b"# user customized schema rules\n")],
    );
    packages::store_cloud_archive(&host.core, "xmjd", Some("custom-1"), "cloud", None, &custom_pkg, &root)
        .unwrap();
    host.core
        .update_state(|s| {
            s.scheme_cloud_ids.insert("xmjd".into(), "cloud-pkg-42".into());
        })
        .unwrap();
    host.deploy_package("xmjd").await.unwrap();
    fs::write(root.join("runtime/xmjd/xmjd.custom.yaml"), b"patch: {}\n").unwrap();

    let official_cdn = fake_scheme_archive("xmjd", "星空键道（官方版）", &[]);
    let backup = packages::repair_package_for_redeploy_with(
        &host.core,
        &root,
        "xmjd",
        RepairMode::BackUpRuntime,
        async move |core, r, key| {
            packages::store_cloud_archive(core, &key, Some("v2"), "official", None, &official_cdn, r)?;
            Ok(())
        },
    )
    .await
    .unwrap()
    .expect("repair backup dir");

    let backed_up_custom = Path::new(&backup).join("package-store/xmjd/files/my_custom_rules.yaml");
    assert!(
        backed_up_custom.is_file(),
        "repair must preserve user's cloud-customized package-store files"
    );
}

/// Point 4: Failed flat-layout migration preserves `build/` (never stripped before commit).
#[test]
fn review_4_flat_migration_failure_preserves_build_dir() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(root.join("build")).unwrap();
    fs::write(root.join("build/xmjd6.table.bin"), b"COMPILED-TABLE").unwrap();
    fs::write(root.join("xmjd6.schema.yaml"), b"schema: {schema_id: xmjd6}\n").unwrap();
    fs::write(root.join("default.custom.yaml"), b"patch: {}\n").unwrap();
    let host = AddonHost::new(&root);
    host.core
        .update_state(|s| {
            s.active_scheme = Some("xmjd6".into());
        })
        .unwrap();

    let state_path = host.core.env().data_dir.join("app-state.json");
    let _ = fs::remove_file(&state_path);
    fs::create_dir_all(&state_path).unwrap();

    let err = package_migration::migrate_if_needed(&host.core, &root, &root).unwrap_err();
    assert!(err.to_string().contains("方案目录迁移失败"), "{err}");
    assert!(keytao_core::RuntimeDirs::needs_migration(&root));

    let in_root = root.join("build/xmjd6.table.bin").is_file();
    let in_migrations = fs::read_dir(root.join("migrations"))
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .any(|e| e.path().join("build/xmjd6.table.bin").is_file());
    assert!(
        in_root || in_migrations,
        "failed flat-layout migration must preserve build/ until migration commits"
    );
}

/// Point 5: Deleting a catalog model removes `models/<file>` and exact KeyTao hard links
/// (same file identity), while strictly preserving user-imported same-content copies,
/// nested copies, and pre-migration archives.
#[tokio::test]
async fn review_5_delete_model_preserves_user_files_and_unlinks_managed_hardlinks() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    let model_bytes = b"IDENTICAL-CATALOG-GRAM-BYTES-POINT-5";
    install_fake_model(&root, model_bytes);
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");

    // (a) Locally imported scheme bundling its own copy of the same .gram (separate inode).
    let import_dir = temp.path().join("local-import-src");
    fs::create_dir_all(&import_dir).unwrap();
    fs::write(
        import_dir.join("myown.schema.yaml"),
        b"schema:\n  schema_id: myown\n  name: MyOwn\nengine:\n  translators: [table_translator]\ntranslator:\n  dictionary: myown\n",
    )
    .unwrap();
    fs::write(
        import_dir.join("myown.dict.yaml"),
        "---\nname: myown\nversion: '1'\n...\n词\tci\n".as_bytes(),
    )
    .unwrap();
    fs::write(import_dir.join("wanxiang-lts-zh-hans.gram"), model_bytes).unwrap();
    let local_key = packages::import_local_scheme(&host.core, &import_dir, "MyOwn", None).unwrap();
    host.deploy_package(&local_key).await.unwrap();
    let local_rt_gram = root.join(format!("runtime/{local_key}/wanxiang-lts-zh-hans.gram"));
    assert!(local_rt_gram.is_file());

    // (b) User nested copy inside runtime/<pkg>/user_saved/
    let nested_gram = root.join(format!("runtime/{local_key}/user_saved/wanxiang-lts-zh-hans.gram"));
    fs::create_dir_all(nested_gram.parent().unwrap()).unwrap();
    fs::write(&nested_gram, model_bytes).unwrap();

    // (c) User pre-migration archive in migrations/3.0.4/
    let mig_gram = root.join("migrations/3.0.4/wanxiang-lts-zh-hans.gram");
    fs::create_dir_all(mig_gram.parent().unwrap()).unwrap();
    fs::write(&mig_gram, model_bytes).unwrap();

    // (d) Exact KeyTao-owned hard links (same inode) in legacy uninstalled/repair backup locations
    let legacy_uninstalled = root.join("migrations/uninstalled/oldpkg/wanxiang-lts-zh-hans.gram");
    fs::create_dir_all(legacy_uninstalled.parent().unwrap()).unwrap();
    fs::hard_link(&stored, &legacy_uninstalled).unwrap();
    let legacy_repair = root.join("migrations/repair-oldpkg-123/runtime/oldpkg/wanxiang-lts-zh-hans.gram");
    fs::create_dir_all(legacy_repair.parent().unwrap()).unwrap();
    fs::hard_link(&stored, &legacy_repair).unwrap();

    grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, false, &host)
        .await
        .unwrap();

    assert!(!stored.exists(), "models/<file> must be removed");
    assert!(!legacy_uninstalled.exists(), "same-inode link in migrations/uninstalled must be removed");
    assert!(!legacy_repair.exists(), "same-inode link in migrations/repair must be removed");
    assert!(local_rt_gram.is_file(), "user-imported bundled .gram must be preserved");
    assert!(nested_gram.is_file(), "user nested copy must be preserved");
    assert!(mig_gram.is_file(), "user pre-migration archive must be preserved");
}

/// Windows in-use model deletion: returns Ok with no error, reports uninstalled,
/// remembers pending delete by file identity, and frees the file on next start_app.
#[tokio::test]
async fn deferred_model_deletion_when_file_in_use_retries_on_next_start() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    install_fake_model(&root, b"LOCKED-WINDOWS-GRAM-MODEL-PAYLOAD");
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");
    assert!(stored.is_file());

    {
        let _in_use = ModelInUseGuard::enter();
        let overview = grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, false, &host)
            .await
            .expect("in-use model delete must succeed without surfacing an error");
        let item = overview.models.iter().find(|m| m.id == WANXIANG_HANS_ID).unwrap();
        assert!(!item.installed, "deferred-delete model must report uninstalled immediately");
        assert!(stored.is_file(), "locked file remains on disk until next start");
        assert!(root.join("models/.keytao-pending-deletes.json").is_file());
        // Still locked during a restart -> stays queued.
        package_migration::start_app(&host.core, &root).unwrap();
        assert!(stored.is_file());
    }

    // Lock released -> next start_app deletes the file and cleans the pending list.
    package_migration::start_app(&host.core, &root).unwrap();
    assert!(!stored.exists(), "next start_app must reclaim the deferred model file");
    assert!(!root.join("models/.keytao-pending-deletes.json").exists());
}

/// Failed deployment on a legacy install with depth-0 runtime link must NOT remove
/// the legacy link before the new build is published; once deploy succeeds, it retires.
#[tokio::test]
async fn failed_deploy_keeps_legacy_runtime_link_and_retires_only_after_publish() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    install_wanxiang(&host.core, &root, "v1", &fake_wanxiang_archive("v1"));
    host.deploy_package("wanxiang").await.unwrap();
    install_fake_model(&root, b"LEGACY-LINK-RETIREMENT-PAYLOAD");
    grammar_models::set_schema_model(&host.core, "wanxiang", "wanxiang", Some(WANXIANG_HANS_ID), &host)
        .await
        .unwrap();

    // Place a legacy depth-0 hard link in runtime/wanxiang/.
    let legacy_link = root.join("runtime/wanxiang/wanxiang-lts-zh-hans.gram");
    fs::hard_link(root.join("models/wanxiang-lts-zh-hans.gram"), &legacy_link).unwrap();

    // Simulate a failing deployment: legacy link must NOT be deleted!
    host.fail_deploys.store(1, Ordering::SeqCst);
    assert!(host.deploy_package("wanxiang").await.is_err());
    assert!(legacy_link.is_file(), "failed deploy must not remove legacy runtime link");

    // Once deploy succeeds and publishes, the legacy link is retired cleanly.
    host.deploy_package("wanxiang").await.unwrap();
    assert!(!legacy_link.exists(), "published deploy must retire legacy depth-0 runtime link");
    assert!(root.join("models/wanxiang-lts-zh-hans.gram").is_file());
}

/// Upgrade proof: 3.0.4 flat layout and alpha.4 isolated layout (including real fixture
/// directories from `/private/tmp/claude-501/int-next/upg/data` when available + legacy
/// model links) go through start_app -> deploy -> switch -> repair while keeping user words,
/// user files, custom keyboards, and settings byte-identical.
#[tokio::test]
async fn upgrade_304_and_alpha4_preserves_user_words_files_and_settings_byte_identical() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let upg_base = Path::new("/private/tmp/claude-501/int-next/upg/data");

    // --- Part A: 3.0.4 flat layout ---
    {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("upg-304");
        fs::create_dir_all(&root).unwrap();
        let kb_src = upg_base.join("3.0.4/keytao_keytao26-copy_edited");
        let mut expected_kb_files: BTreeMap<PathBuf, Vec<u8>> = BTreeMap::new();
        if kb_src.is_dir() {
            copy_dir_recursive(&kb_src, &root);
            for rel in ["keyboard.yaml", "keyboards/my.keytao26.yaml"] {
                let p = root.join(rel);
                if p.is_file() {
                    expected_kb_files.insert(PathBuf::from(rel), fs::read(&p).unwrap());
                }
            }
        }
        // Populate 3.0.4 flat Rime files + user words + settings + compiled build/.
        fs::create_dir_all(root.join("build")).unwrap();
        fs::write(root.join("build/xmjd6.table.bin"), b"OLD-COMPILED-TABLE").unwrap();
        fs::write(root.join("default.custom.yaml"), b"patch:\n  schema_list:\n    - schema: xmjd6\n").unwrap();
        fs::write(root.join("xmjd6.schema.yaml"), b"schema: {schema_id: xmjd6}\n").unwrap();
        let user_phrase = b"keytao_word\tkt\t999\n";
        fs::write(root.join("custom_phrase.txt"), user_phrase).unwrap();
        let theme_bytes = b"theme: ridge-day\ncustom: true\n";
        fs::write(root.join("theme.yaml"), theme_bytes).unwrap();
        fs::create_dir_all(root.join("models")).unwrap();
        let gram_bytes = b"UPGRADE-304-GRAM-BYTES";
        fs::write(root.join("models/wanxiang-lts-zh-hans.gram"), gram_bytes).unwrap();

        let host = AddonHost::new(&root);
        host.write_bundled_keytao();
        package_migration::start_app(&host.core, &root).unwrap();

        // Migration committed: build/ removed from backup, user data preserved byte-identical.
        assert!(!keytao_core::RuntimeDirs::needs_migration(&root));
        assert_eq!(fs::read(root.join("theme.yaml")).unwrap(), theme_bytes);
        assert_eq!(fs::read(root.join("models/wanxiang-lts-zh-hans.gram")).unwrap(), gram_bytes);
        for (rel, bytes) in &expected_kb_files {
            assert_eq!(fs::read(root.join(rel)).unwrap(), *bytes, "3.0.4 {}", rel.display());
        }
        let mig_dir = fs::read_dir(root.join("migrations"))
            .unwrap()
            .flatten()
            .next()
            .unwrap()
            .path();
        assert!(!mig_dir.join("build").exists(), "committed migration backup must strip build/");
        assert!(
            root.join("custom_phrase.txt").is_file() || mig_dir.join("custom_phrase.txt").is_file(),
            "user custom_phrase.txt must be preserved"
        );
        let phrase_found = if root.join("custom_phrase.txt").is_file() {
            fs::read(root.join("custom_phrase.txt")).unwrap()
        } else {
            fs::read(mig_dir.join("custom_phrase.txt")).unwrap()
        };
        assert_eq!(phrase_found, user_phrase);
    }

    // --- Part B: alpha.4 isolated layout with legacy hard-linked model ---
    {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("upg-alpha4");
        fs::create_dir_all(&root).unwrap();
        let kb_src = upg_base.join("alpha.4/keytao_keytao26-copy_edited");
        let mut expected_kb_files: BTreeMap<PathBuf, Vec<u8>> = BTreeMap::new();
        if kb_src.is_dir() {
            copy_dir_recursive(&kb_src, &root);
            for rel in ["keyboard.yaml", "keyboards/my.keytao26.yaml"] {
                let p = root.join(rel);
                if p.is_file() {
                    expected_kb_files.insert(PathBuf::from(rel), fs::read(&p).unwrap());
                }
            }
        }
        let host = AddonHost::new(&root);
        host.write_bundled_keytao();
        package_migration::start_app(&host.core, &root).unwrap();

        install_wanxiang(&host.core, &root, "v1", &fake_wanxiang_archive("v1"));
        host.deploy_package("wanxiang").await.unwrap();
        packages::store_cloud_archive(
            &host.core,
            "xmjd",
            Some("v1"),
            "official",
            None,
            &fake_scheme_archive("xmjd", "星空键道", &[]),
            &root,
        )
        .unwrap();
        host.deploy_package("xmjd").await.unwrap();
        install_fake_model(&root, b"ALPHA4-GRAM-MODEL-BYTES");

        // Write alpha.4 user words, user custom file, settings, and legacy runtime hard link.
        let rt_wx = root.join("runtime/wanxiang");
        let user_phrase = b"alpha4_phrase\ta4\t888\n";
        fs::write(rt_wx.join("custom_phrase.txt"), user_phrase).unwrap();
        fs::create_dir_all(rt_wx.join("wanxiang.userdb")).unwrap();
        let userdb_bytes = b"ALPHA4-USERDB-BINARY-PAYLOAD";
        fs::write(rt_wx.join("wanxiang.userdb/000001.ldb"), userdb_bytes).unwrap();
        let user_note = b"my personal notes\n";
        fs::write(rt_wx.join("my_notes.txt"), user_note).unwrap();
        let legacy_link = rt_wx.join("wanxiang-lts-zh-hans.gram");
        fs::hard_link(root.join("models/wanxiang-lts-zh-hans.gram"), &legacy_link).unwrap();

        // Simulate alpha.4 already-deployed schema pointing to bare name `wanxiang-lts-zh-hans`.
        fs::write(
            rt_wx.join("build/wanxiang.schema.yaml"),
            "schema:\n  schema_id: wanxiang\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
        )
        .unwrap();
        let deploys_before = host.deploys.load(Ordering::SeqCst);

        // 1. start_app + status: NO forced deploy on update; legacy link keeps working!
        package_migration::start_app(&host.core, &root).unwrap();
        let ov = grammar_models::refresh_schema_model_status(&host.core, &root, &host)
            .await
            .unwrap();
        assert!(ov.migration_errors.is_empty());
        assert_eq!(host.deploys.load(Ordering::SeqCst), deploys_before, "update must not force deploy");
        assert!(legacy_link.is_file(), "legacy link must stay intact before next deploy");

        // 2. Enable model & deploy (next deploy for another reason): switches to ../../models/ and retires legacy link.
        grammar_models::set_schema_model(&host.core, "wanxiang", "wanxiang", Some(WANXIANG_HANS_ID), &host)
            .await
            .unwrap();
        assert!(!legacy_link.exists(), "legacy link must retire after published deploy");
        assert_eq!(
            compiled_grammar_language(&root, "wanxiang", "wanxiang").as_deref(),
            Some("../../models/wanxiang-lts-zh-hans")
        );

        // 3. Switch schemes via IME.
        let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);
        keytao_core::isolated_deploy::switch_ready_package(&root, &shared, "xmjd").unwrap();
        keytao_core::isolated_deploy::switch_ready_package(&root, &shared, "wanxiang").unwrap();

        // Verify user files & keyboard settings byte-identical before repair.
        assert_eq!(fs::read(rt_wx.join("custom_phrase.txt")).unwrap(), user_phrase);
        assert_eq!(fs::read(rt_wx.join("wanxiang.userdb/000001.ldb")).unwrap(), userdb_bytes);
        assert_eq!(fs::read(rt_wx.join("my_notes.txt")).unwrap(), user_note);
        for (rel, bytes) in &expected_kb_files {
            assert_eq!(fs::read(root.join(rel)).unwrap(), *bytes, "alpha.4 {}", rel.display());
        }

        // 4. Repair wanxiang -> user words & files preserved byte-identical in repair backup!
        let fresh_wx = fake_wanxiang_archive("v2");
        let backup = packages::repair_package_for_redeploy_with(
            &host.core,
            &root,
            "wanxiang",
            RepairMode::BackUpRuntime,
            async move |core, r, _key| {
                install_wanxiang(core, r, "v2", &fresh_wx);
                Ok(())
            },
        )
        .await
        .unwrap()
        .expect("repair backup");
        let b = Path::new(&backup);
        assert_eq!(fs::read(b.join("runtime/wanxiang/custom_phrase.txt")).unwrap(), user_phrase);
        assert_eq!(fs::read(b.join("runtime/wanxiang/wanxiang.userdb/000001.ldb")).unwrap(), userdb_bytes);
        assert_eq!(fs::read(b.join("runtime/wanxiang/my_notes.txt")).unwrap(), user_note);
        assert!(!b.join("runtime/wanxiang/build").exists());
        assert!(root.join("models/wanxiang-lts-zh-hans.gram").is_file());
        for (rel, bytes) in &expected_kb_files {
            assert_eq!(fs::read(root.join(rel)).unwrap(), *bytes, "alpha.4 post-repair {}", rel.display());
        }
    }
}

/// Step 6 unit test: true reclaimable sizes in package_orphans across hard links
/// (intra-backup, cross-backup, and external live link).
#[test]
fn package_orphans_counts_hardlinks_once_and_skips_externally_linked_files() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(root.join("runtime")).unwrap();
    fs::write(
        root.join(keytao_core::RuntimeDirs::MIGRATION_MARKER),
        br#"{"version":1,"backup_dir":null,"notified":true}"#,
    )
    .unwrap();
    let host = AddonHost::new(&root);

    let b1 = root.join("migrations/3.0.4");
    let b2 = root.join("migrations/3.0.5");
    fs::create_dir_all(&b1).unwrap();
    fs::create_dir_all(&b2).unwrap();

    // File 1: unique 1000 B inside b1 -> counts 1000 B.
    fs::write(b1.join("unique.bin"), vec![1u8; 1000]).unwrap();
    // File 2: 2000 B hard-linked across b1 and b2 (nlink=2, both inside report) -> counts 2000 B ONCE.
    fs::write(b1.join("shared_in_backups.bin"), vec![2u8; 2000]).unwrap();
    fs::hard_link(b1.join("shared_in_backups.bin"), b2.join("shared_in_backups.bin")).unwrap();
    // File 3: 4000 B hard-linked to live models/ (nlink=2, only 1 inside report) -> counts 0 B!
    fs::create_dir_all(root.join("models")).unwrap();
    fs::write(root.join("models/live.bin"), vec![3u8; 4000]).unwrap();
    fs::hard_link(root.join("models/live.bin"), b1.join("live_link.bin")).unwrap();

    let report = package_orphans::report(&host.core, &root).unwrap();
    let total: u64 = report.files.iter().map(|f| f.size).sum();
    assert_eq!(total, 3000, "expected 1000 unique + 2000 shared-once + 0 externally-linked, got {:?}", report.files);
}

/// Step 6 unit test: prune_legacy_engine_versions_at removes old semver dirs and preserves
/// dictionaries/, symlinks, and unknown folders.
#[test]
fn libjd_prune_legacy_engine_versions_keeps_dictionaries_and_links() {
    let temp = tempfile::tempdir().unwrap();
    let engine_root = temp.path().join("engines/libjd");
    fs::create_dir_all(engine_root.join("v0.13.0")).unwrap();
    fs::write(engine_root.join("v0.13.0/libjd.dylib"), b"old").unwrap();
    fs::create_dir_all(engine_root.join("dictionaries/keytao")).unwrap();
    fs::write(engine_root.join("dictionaries/keytao/dictionary.bin"), b"dict").unwrap();
    fs::create_dir_all(engine_root.join("custom-dir")).unwrap();

    #[cfg(unix)]
    {
        let target = temp.path().join("external");
        fs::create_dir_all(&target).unwrap();
        std::os::unix::fs::symlink(&target, engine_root.join("v0.12.0")).unwrap();
    }

    libjd::prune_legacy_engine_versions_at(&engine_root);

    assert!(!engine_root.join("v0.13.0").exists());
    assert!(engine_root.join("dictionaries/keytao/dictionary.bin").is_file());
    assert!(engine_root.join("custom-dir").is_dir());
    #[cfg(unix)]
    assert!(fs::symlink_metadata(engine_root.join("v0.12.0")).unwrap().file_type().is_symlink());
}

/// Step 6 unit test: download & deploy leftovers older than 1 day with KeyTao's own prefix
/// are pruned; fresh (<1 day) leftovers and user files are preserved.
#[test]
fn stale_leftovers_older_than_one_day_are_pruned_and_fresh_or_user_files_stay() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let rt = root.join("runtime/wanxiang");
    fs::create_dir_all(&rt).unwrap();
    fs::create_dir_all(root.join("models")).unwrap();
    fs::create_dir_all(root.join("cache")).unwrap();

    let now = SystemTime::now();
    let old_time = now - Duration::from_secs(25 * 60 * 60);
    let fresh_time = now - Duration::from_secs(60 * 60);
    let set_mtime = |p: &Path, t: SystemTime| {
        if p.is_file() {
            fs::File::options().write(true).open(p).unwrap().set_modified(t).unwrap();
        }
    };

    let old_dl = root.join("models/.keytao-wanxiang-gram-old");
    let fresh_dl = root.join("models/.keytao-wanxiang-gram-fresh");
    let user_file = root.join("models/user-notes.txt");
    fs::write(&old_dl, b"stale").unwrap();
    fs::write(&fresh_dl, b"fresh").unwrap();
    fs::write(&user_file, b"keep").unwrap();
    set_mtime(&old_dl, old_time);
    set_mtime(&fresh_dl, fresh_time);
    set_mtime(&user_file, old_time);

    let old_rt_tmp = rt.join(".keytao-link-old");
    let fresh_rt_tmp = rt.join(".keytao-link-fresh");
    let user_rt = rt.join("user.txt");
    fs::write(&old_rt_tmp, b"stale").unwrap();
    fs::write(&fresh_rt_tmp, b"fresh").unwrap();
    fs::write(&user_rt, b"keep").unwrap();
    set_mtime(&old_rt_tmp, old_time);
    set_mtime(&fresh_rt_tmp, fresh_time);
    set_mtime(&user_rt, old_time);

    wanxiang::prune_stale_download_leftovers_at(&root, now, Duration::from_secs(24 * 60 * 60));
    keytao_core::isolated_deploy::prune_stale_deploy_artifacts_at(
        &root,
        now,
        Duration::from_secs(24 * 60 * 60),
    );

    assert!(!old_dl.exists());
    assert!(fresh_dl.is_file());
    assert!(user_file.is_file());
    assert!(!old_rt_tmp.exists());
    assert!(fresh_rt_tmp.is_file());
    assert!(user_rt.is_file());
}

/// Repeatable lifecycle measurement: prints copies/inodes and bytes across the full
/// lifecycle for both hard-link ON and hard-link OFF filesystems using a 373 MB sparse model.
#[tokio::test]
#[ignore = "repeatable storage lifecycle measurement; run with --ignored --nocapture"]
async fn measure_storage_lifecycle_v2() {
    const MODEL_SIZE: u64 = 390_786_092;
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    for no_hl in [false, true] {
        wanxiang::FORCE_NO_HARDLINK.store(no_hl, Ordering::SeqCst);
        let label = if no_hl { "NO-HARDLINK" } else { "HARDLINK" };
        println!("\n=== LIFECYCLE ({label}) ===");
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("user");
        fs::create_dir_all(&root).unwrap();
        let host = AddonHost::new(&root);
        host.write_bundled_keytao();
        package_migration::start_app(&host.core, &root).unwrap();

        let report = |stage: &str| {
            let s = measure_tree(&root);
            println!(
                "{stage:<28} | paths={} | inodes={} | unique={:.2} MB | apparent={:.2} MB",
                s.gram_paths,
                s.gram_inodes,
                s.unique_bytes as f64 / (1024.0 * 1024.0),
                s.apparent_bytes as f64 / (1024.0 * 1024.0)
            );
            s
        };

        report("1. First start (keytao)");

        install_wanxiang(&host.core, &root, "v1", &fake_wanxiang_archive("v1"));
        host.deploy_package("wanxiang").await.unwrap();
        install_sparse_model(&root, MODEL_SIZE);
        grammar_models::set_schema_model(&host.core, "wanxiang", "wanxiang", Some(WANXIANG_HANS_ID), &host)
            .await
            .unwrap();
        let s = report("2. First deploy (wanxiang)");
        assert_eq!(s.gram_paths, 1);
        assert_eq!(s.gram_inodes, 1);

        // Switch schemes (+2nd scheme sharing model)
        packages::store_cloud_archive(
            &host.core,
            "xmjd",
            Some("v1"),
            "official",
            None,
            &fake_scheme_archive("xmjd", "星空键道", &[]),
            &root,
        )
        .unwrap();
        host.deploy_package("xmjd").await.unwrap();
        grammar_models::set_schema_model(&host.core, "xmjd", "xmjd", Some(WANXIANG_HANS_ID), &host)
            .await
            .unwrap();
        let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);
        keytao_core::isolated_deploy::switch_ready_package(&root, &shared, "xmjd").unwrap();
        keytao_core::isolated_deploy::switch_ready_package(&root, &shared, "wanxiang").unwrap();
        let s = report("3. After switching schemes");
        assert_eq!(s.gram_paths, 1);
        assert_eq!(s.gram_inodes, 1);

        // Two updates of wanxiang
        for v in ["v2", "v3"] {
            install_wanxiang(&host.core, &root, v, &fake_wanxiang_archive(v));
            host.deploy_package("wanxiang").await.unwrap();
        }
        let s = report("4. After two updates");
        assert_eq!(s.gram_paths, 1);
        assert_eq!(s.gram_inodes, 1);

        // Repair of wanxiang
        let fresh = fake_wanxiang_archive("v4");
        let _ = packages::repair_package_for_redeploy_with(
            &host.core,
            &root,
            "wanxiang",
            RepairMode::BackUpRuntime,
            async move |core, r, _| {
                install_wanxiang(core, r, "v4", &fresh);
                Ok(())
            },
        )
        .await
        .unwrap();
        host.deploy_package("wanxiang").await.unwrap();
        let s = report("5. After repair");
        assert_eq!(s.gram_paths, 1);
        assert_eq!(s.gram_inodes, 1);

        // Delete the model
        grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, false, &host)
            .await
            .unwrap();
        let s = report("6. After deleting model");
        assert_eq!(s.gram_paths, 0);
        assert_eq!(s.gram_inodes, 0);

        wanxiang::FORCE_NO_HARDLINK.store(false, Ordering::SeqCst);
    }
}

/// Repeatable timing benchmark: App start and refresh with a 373 MB sparse model file.
#[tokio::test]
#[ignore = "repeatable timing benchmark; run with --ignored --nocapture"]
async fn measure_startup_refresh_timing_373mb() {
    const MODEL_SIZE: u64 = 390_786_092;
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();
    install_wanxiang(&host.core, &root, "v1", &fake_wanxiang_archive("v1"));
    host.deploy_package("wanxiang").await.unwrap();
    install_sparse_model(&root, MODEL_SIZE);
    grammar_models::set_schema_model(&host.core, "wanxiang", "wanxiang", Some(WANXIANG_HANS_ID), &host)
        .await
        .unwrap();

    // Measure old SHA-256 cost on this exact sparse file for direct before/after comparison.
    let t_fp = Instant::now();
    let _ = wanxiang::fingerprint(&root.join("models/wanxiang-lts-zh-hans.gram")).unwrap();
    let fp_ms = t_fp.elapsed().as_secs_f64() * 1000.0;

    // Measure new start_app + refresh (grammar_models::status + has_pending_model_deployments).
    let t_start = Instant::now();
    package_migration::start_app(&host.core, &root).unwrap();
    let start_ms = t_start.elapsed().as_secs_f64() * 1000.0;

    let t_status = Instant::now();
    let ov = grammar_models::status(&host.core, &root).unwrap();
    let pending = grammar_models::has_pending_model_deployments(&root).unwrap();
    let status_ms = t_status.elapsed().as_secs_f64() * 1000.0;
    assert!(!pending);
    assert!(ov.models.iter().any(|m| m.id == WANXIANG_HANS_ID && m.installed));

    let t_refresh = Instant::now();
    let _ = grammar_models::refresh_schema_model_status(&host.core, &root, &host)
        .await
        .unwrap();
    let refresh_ms = t_refresh.elapsed().as_secs_f64() * 1000.0;

    println!("\n=== STARTUP / REFRESH TIMING (373 MB sparse .gram) ===");
    println!("single SHA-256 fingerprint (old cost x2): {fp_ms:.2} ms (old combined ~{:.2} ms)", fp_ms * 2.0);
    println!("new start_app:                            {start_ms:.2} ms");
    println!("new grammar_models::status + pending:     {status_ms:.2} ms");
    println!("new refresh_schema_model_status:          {refresh_ms:.2} ms");
    println!("new total start_app + refresh:            {:.2} ms", start_ms + status_ms);
    let _ = UNIX_EPOCH;
}
