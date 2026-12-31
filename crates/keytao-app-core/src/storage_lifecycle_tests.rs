//! Storage lifecycle, crash-safety, upgrade, and performance proof tests.
//!
//! Includes all applicable independent-review proof tests from `c8e5370a`
//! (`review_1a`..`review_5`; `review_7` concerned JPEG theme backgrounds on another branch
//! and does not apply here), plus crash recovery, IME switching, upgrade preservation,
//! Step 6 utility tests, and repeatable lifecycle/timing measurements.

use crate::{
    Core,
    grammar_models::{self, OCTAGRAM_HANS_ID, WANXIANG_HANS_ID},
    libjd,
    package_migration,
    package_orphans,
    packages::{self, RepairMode},
    scheme_host::{SchemeHost, tests::AddonHost},
    wanxiang::{self, GrammarModel},
};
use keytao_core::RuntimeDirs;
use std::{
    collections::{BTreeMap, HashSet},
    fs,
    io::{Read, Write},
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
    let payload = grammar_models::valid_test_gram_bytes(bytes);
    fs::write(&gram, &payload).unwrap();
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
    grammar_models::write_valid_sparse_test_gram(&gram, size);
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
    let build = RuntimeDirs::build_dir(&root.join(format!("runtime/{pkg}"))).ok()?;
    let path = build.join(format!("{schema}.schema.yaml"));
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
    let gram_payload = grammar_models::valid_test_gram_bytes(b"FAKE-WANXIANG-GRAM-MODEL-PAYLOAD-1C");
    fs::write(&rt_gram, &gram_payload).unwrap();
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
        gram_payload
    );
    assert_eq!(measure_tree(&root).gram_paths, 1);
}

/// Point 1d: If `models/` cannot accept the rescued model, post-deploy cleanup
/// NEVER deletes the sole copy in `runtime/<key>/`.
#[test]
fn review_1d_cleanup_keeps_sole_model_when_store_unavailable() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let runtime = root.join("runtime/wanxiang");
    fs::create_dir_all(&runtime).unwrap();
    let host = AddonHost::new(&root);

    let rt_model = runtime.join("wanxiang-lts-zh-hans.gram");
    fs::write(&rt_model, grammar_models::valid_test_gram_bytes(b"SOLE-MODEL-COPY-1D")).unwrap();
    let (sha, size) = wanxiang::fingerprint(&rt_model).unwrap();
    let model = GrammarModel::from_file("2026.12".into(), size, sha, &rt_model);
    fs::write(
        root.join(".keytao-wanxiang-grammar.json"),
        serde_json::to_vec(&model).unwrap(),
    )
    .unwrap();
    fs::write(root.join("models"), b"blocker").unwrap();

    grammar_models::cleanup_legacy_runtime_models_after_deploy(&host.core, &root, "wanxiang");

    assert!(
        rt_model.is_file(),
        "cleanup_legacy_runtime_models_after_deploy must never delete the sole model copy when models/ is unavailable"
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

/// Upgrade proof: 3.0.4 flat layout and alpha.3 / alpha.4 / alpha.5 isolated layouts (including
/// real fixture directories from `/private/tmp/claude-501/int-next/upg/data` when available + legacy
/// model links) go through start_app -> deploy -> switch -> repair while keeping learned words
/// (`*.userdb`, `lua/*.userdb`, `*.userdb.txt`, `*.userdb.kct`, `*.leveldb`, `user.yaml`,
/// `installation.yaml`, `sync/`, `*.user.dict.yaml`), input habits (`.keytao-input-habits`),
/// user files, custom keyboards, and settings byte-identical.
#[tokio::test]
async fn upgrade_304_and_alpha4_preserves_user_words_files_and_settings_byte_identical() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let upg_base = Path::new("/private/tmp/claude-501/int-next/upg/data");

    let seed_habits = |root: &Path| -> Vec<u8> {
        let now = keytao_core::input_habits::unix_now_secs();
        let mut habits = keytao_core::input_habits::HabitStore::new();
        habits.learn_pair(None, "键道", "输入法", now);
        habits.learn_pair(Some("键道"), "输入法", "保留", now);
        habits.flush_to_disk(root, now);
        fs::read(root.join(keytao_core::input_habits::HABITS_FILE)).unwrap()
    };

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
        // Populate 3.0.4 flat Rime files + learned words + habits + settings + compiled build/.
        fs::create_dir_all(root.join("build")).unwrap();
        fs::write(root.join("build/xmjd6.table.bin"), b"OLD-COMPILED-TABLE").unwrap();
        fs::write(
            root.join("default.custom.yaml"),
            b"patch:\n  schema_list:\n    - schema: xmjd6\n",
        )
        .unwrap();
        fs::write(
            root.join("xmjd6.schema.yaml"),
            b"schema: {schema_id: xmjd6}\ntranslator: {dictionary: xmjd6}\n",
        )
        .unwrap();
        let marker = serde_json::json!({
            "root": root.canonicalize().unwrap(),
            "scheme_key": "xmjd",
            "manifest": {"xmjd6.schema.yaml": "old-sha"}
        });
        fs::write(
            root.join(keytao_core::ACTIVE_SCHEME_MANIFEST),
            serde_json::to_vec(&marker).unwrap(),
        )
        .unwrap();
        let user_phrase = b"keytao_word\tkt\t999\n";
        fs::write(root.join("custom_phrase.txt"), user_phrase).unwrap();
        let user_dict_yaml = "---\nname: xmjd6.user\nversion: '1'\n...\n自造词\tzzc\n".as_bytes();
        fs::write(root.join("xmjd6.user.dict.yaml"), user_dict_yaml).unwrap();
        fs::create_dir_all(root.join("xmjd6.userdb")).unwrap();
        let userdb_bytes = b"304-USERDB-BINARY";
        fs::write(root.join("xmjd6.userdb/000001.ldb"), userdb_bytes).unwrap();
        let userdb_txt = b"# Rime user dictionary 3.0.4\n";
        fs::write(root.join("xmjd6.userdb.txt"), userdb_txt).unwrap();
        let userdb_kct = b"304-KCT-BINARY";
        fs::write(root.join("xmjd6.userdb.kct"), userdb_kct).unwrap();
        fs::create_dir_all(root.join("lua/script.leveldb")).unwrap();
        let lua_ldb_bytes = b"304-LUA-LEVELDB";
        fs::write(root.join("lua/script.leveldb/000001.ldb"), lua_ldb_bytes).unwrap();
        fs::create_dir_all(root.join("lua/extra.userdb")).unwrap();
        let lua_userdb_bytes = b"304-LUA-USERDB";
        fs::write(root.join("lua/extra.userdb/CURRENT"), lua_userdb_bytes).unwrap();
        let installation_bytes = b"installation_id: '304-dev'\nsync_dir: /tmp/sync-304\n";
        fs::write(root.join("installation.yaml"), installation_bytes).unwrap();
        fs::create_dir_all(root.join("sync/304-dev")).unwrap();
        let sync_bytes = b"304-SYNC-SNAPSHOT";
        fs::write(root.join("sync/304-dev/xmjd6.userdb.txt"), sync_bytes).unwrap();
        let habits_bytes = seed_habits(&root);
        let theme_bytes = b"theme: ridge-day\ncustom: true\n";
        fs::write(root.join("theme.yaml"), theme_bytes).unwrap();
        fs::create_dir_all(root.join("models")).unwrap();
        let gram_bytes = b"UPGRADE-304-GRAM-BYTES";
        fs::write(root.join("models/wanxiang-lts-zh-hans.gram"), gram_bytes).unwrap();

        let host = AddonHost::new(&root);
        host.write_bundled_keytao();
        package_migration::start_app(&host.core, &root).unwrap();

        // Migration committed: build/ removed from backup, learned words, habits & user data preserved byte-identical.
        assert!(!keytao_core::RuntimeDirs::needs_migration(&root));
        assert_eq!(fs::read(root.join("theme.yaml")).unwrap(), theme_bytes);
        assert_eq!(fs::read(root.join("models/wanxiang-lts-zh-hans.gram")).unwrap(), gram_bytes);
        assert_eq!(
            fs::read(root.join(keytao_core::input_habits::HABITS_FILE)).unwrap(),
            habits_bytes,
            "3.0.4 input habits must stay byte-identical"
        );
        assert_eq!(
            fs::read(root.join("xmjd6.user.dict.yaml")).unwrap(),
            user_dict_yaml
        );
        assert_eq!(
            fs::read(root.join("installation.yaml")).unwrap(),
            installation_bytes
        );
        assert_eq!(
            fs::read(root.join("sync/304-dev/xmjd6.userdb.txt")).unwrap(),
            sync_bytes
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/xmjd6.userdb/000001.ldb")).unwrap(),
            userdb_bytes
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/xmjd6.userdb.txt")).unwrap(),
            userdb_txt
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/xmjd6.userdb.kct")).unwrap(),
            userdb_kct
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/lua/script.leveldb/000001.ldb")).unwrap(),
            lua_ldb_bytes
        );
        assert_eq!(
            fs::read(root.join("runtime/xmjd/lua/extra.userdb/CURRENT")).unwrap(),
            lua_userdb_bytes
        );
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
            root.join("runtime/xmjd/custom_phrase.txt").is_file()
                || root.join("custom_phrase.txt").is_file()
                || mig_dir.join("custom_phrase.txt").is_file(),
            "user custom_phrase.txt must be preserved"
        );
        let phrase_found = if root.join("runtime/xmjd/custom_phrase.txt").is_file() {
            fs::read(root.join("runtime/xmjd/custom_phrase.txt")).unwrap()
        } else if root.join("custom_phrase.txt").is_file() {
            fs::read(root.join("custom_phrase.txt")).unwrap()
        } else {
            fs::read(mig_dir.join("custom_phrase.txt")).unwrap()
        };
        assert_eq!(phrase_found, user_phrase);
    }

    // --- Part B: alpha.3, alpha.4 (legacy hard-linked model) and alpha.5 (../../models/ layout) ---
    for (label, legacy_hardlink) in [("alpha.3", true), ("alpha.4", true), ("alpha.5", false)] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join(format!("upg-{label}"));
        fs::create_dir_all(&root).unwrap();
        let kb_src = upg_base.join(format!("{label}/keytao_keytao26-copy_edited"));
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
        install_fake_model(&root, format!("{label}-GRAM-MODEL-BYTES").as_bytes());

        // Write learned words (all forms), habits, user custom file, settings, and model state.
        let rt_wx = root.join("runtime/wanxiang");
        let habits_bytes = seed_habits(&root);
        let root_user_dict =
            format!("---\nname: keytao.user\nversion: '{label}'\n...\n自造词\tzzc\n").into_bytes();
        fs::write(root.join("keytao.user.dict.yaml"), &root_user_dict).unwrap();

        let user_phrase = format!("{label}_phrase\ta4\t888\n").into_bytes();
        let userdb_bytes = format!("{label}-USERDB-BINARY-PAYLOAD").into_bytes();
        let lua_userdb_bytes = format!("{label}-LUA-USERDB").into_bytes();
        let userdb_txt_bytes = format!("# {label} userdb.txt\n").into_bytes();
        let userdb_kct_bytes = format!("{label}-KCT-PAYLOAD").into_bytes();
        let lua_ldb_bytes = format!("{label}-LUA-LEVELDB").into_bytes();
        let user_yaml_bytes =
            format!("var:\n  previously_selected_schema: wanxiang\n  ver: {label}\n").into_bytes();
        let installation_bytes = format!("installation_id: '{label}-dev'\n").into_bytes();
        let sync_bytes = format!("{label}-SYNC-SNAPSHOT").into_bytes();

        let learned_files: Vec<(&str, &[u8])> = vec![
            ("custom_phrase.txt", &user_phrase),
            ("wanxiang.userdb/000001.ldb", &userdb_bytes),
            ("lua/custom.userdb/CURRENT", &lua_userdb_bytes),
            ("wanxiang.userdb.txt", &userdb_txt_bytes),
            ("wanxiang.userdb.kct", &userdb_kct_bytes),
            ("lua/memo.leveldb/000001.ldb", &lua_ldb_bytes),
            ("user.yaml", &user_yaml_bytes),
            ("installation.yaml", &installation_bytes),
            ("sync/dev/wanxiang.userdb.txt", &sync_bytes),
        ];
        for (rel, bytes) in &learned_files {
            let p = rt_wx.join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, bytes).unwrap();
        }
        let user_note = b"my personal notes\n";
        fs::write(rt_wx.join("my_notes.txt"), user_note).unwrap();

        let legacy_link = rt_wx.join("wanxiang-lts-zh-hans.gram");
        if legacy_hardlink {
            fs::hard_link(root.join("models/wanxiang-lts-zh-hans.gram"), &legacy_link).unwrap();
            fs::write(
                RuntimeDirs::build_dir(&rt_wx)
                    .unwrap()
                    .join("wanxiang.schema.yaml"),
                "schema:\n  schema_id: wanxiang\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
            )
            .unwrap();
        } else {
            grammar_models::set_schema_model(
                &host.core,
                "wanxiang",
                "wanxiang",
                Some(WANXIANG_HANS_ID),
                &host,
            )
            .await
            .unwrap();
        }
        let deploys_before = host.deploys.load(Ordering::SeqCst);

        // 1. start_app + status: NO forced deploy on update; legacy link keeps working!
        package_migration::start_app(&host.core, &root).unwrap();
        let ov = grammar_models::refresh_schema_model_status(&host.core, &root, &host)
            .await
            .unwrap();
        assert!(ov.migration_errors.is_empty());
        assert_eq!(
            host.deploys.load(Ordering::SeqCst),
            deploys_before,
            "{label}: update must not force deploy"
        );
        if legacy_hardlink {
            assert!(
                legacy_link.is_file(),
                "{label}: legacy link must stay intact before next deploy"
            );
        }

        // 2. Enable model & deploy: switches to ../../models/ and retires legacy link.
        grammar_models::set_schema_model(
            &host.core,
            "wanxiang",
            "wanxiang",
            Some(WANXIANG_HANS_ID),
            &host,
        )
        .await
        .unwrap();
        assert!(
            !legacy_link.exists(),
            "{label}: legacy link must retire after published deploy"
        );
        assert_eq!(
            compiled_grammar_language(&root, "wanxiang", "wanxiang").as_deref(),
            Some("../../models/wanxiang-lts-zh-hans")
        );

        // 3. Switch schemes via IME.
        let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);
        keytao_core::isolated_deploy::switch_ready_package(&root, &shared, "xmjd").unwrap();
        keytao_core::isolated_deploy::switch_ready_package(&root, &shared, "wanxiang").unwrap();

        // Verify ALL learned words, habits & keyboard settings byte-identical before repair.
        assert_eq!(
            fs::read(root.join(keytao_core::input_habits::HABITS_FILE)).unwrap(),
            habits_bytes,
            "{label} habits"
        );
        assert_eq!(
            fs::read(root.join("keytao.user.dict.yaml")).unwrap(),
            root_user_dict,
            "{label} root user dict"
        );
        for (rel, bytes) in &learned_files {
            assert_eq!(
                fs::read(rt_wx.join(rel)).unwrap(),
                *bytes,
                "{label} pre-repair {rel}"
            );
        }
        assert_eq!(fs::read(rt_wx.join("my_notes.txt")).unwrap(), user_note);
        for (rel, bytes) in &expected_kb_files {
            assert_eq!(
                fs::read(root.join(rel)).unwrap(),
                *bytes,
                "{label} {}",
                rel.display()
            );
        }

        // 4. Repair wanxiang -> learned words & habits stay in place byte-identical (not duplicated in backup)!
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
        assert_eq!(
            fs::read(root.join(keytao_core::input_habits::HABITS_FILE)).unwrap(),
            habits_bytes,
            "{label} post-repair habits"
        );
        assert_eq!(
            fs::read(root.join("keytao.user.dict.yaml")).unwrap(),
            root_user_dict,
            "{label} post-repair root user dict"
        );
        for (rel, bytes) in &learned_files {
            assert_eq!(
                fs::read(rt_wx.join(rel)).unwrap(),
                *bytes,
                "{label} post-repair live {rel}"
            );
            assert!(
                !b.join("runtime/wanxiang").join(rel).exists(),
                "{label} learned {rel} stays in place, not copied to backup"
            );
        }
        assert_eq!(fs::read(b.join("runtime/wanxiang/my_notes.txt")).unwrap(), user_note);
        assert!(!b.join("runtime/wanxiang/build").exists());
        assert!(root.join("models/wanxiang-lts-zh-hans.gram").is_file());
        for (rel, bytes) in &expected_kb_files {
            assert_eq!(
                fs::read(root.join(rel)).unwrap(),
                *bytes,
                "{label} post-repair {}",
                rel.display()
            );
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
/// in their own folder are pruned ONLY when the corresponding lease file exists and can be
/// locked; fresh (<1 day) leftovers, no-lease leftovers, and user files stay untouched.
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

    // Without lease files, even old KeyTao-prefixed files are kept.
    wanxiang::prune_stale_download_leftovers_at(&root, now, Duration::from_secs(24 * 60 * 60));
    keytao_core::isolated_deploy::prune_stale_deploy_artifacts_at(
        &root,
        now,
        Duration::from_secs(24 * 60 * 60),
    );
    assert!(old_dl.is_file(), "no models lease file: must keep");
    assert!(old_rt_tmp.is_file(), "no deploy lease file: must keep");

    // Once KeyTao's own lease files exist and are unlocked, stale leftovers are pruned.
    fs::write(root.join("models").join(wanxiang::MODELS_LOCK_FILE), b"").unwrap();
    fs::write(root.join(".keytao-package-deploy.lock"), b"").unwrap();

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

fn fake_two_schema_archive(pkg: &str, s1: &str, s2: &str) -> Vec<u8> {
    let f1 = format!("{s1}.schema.yaml");
    let f2 = format!("{s2}.schema.yaml");
    let fd = format!("{s1}.dict.yaml");
    make_zip(&[
        (
            f1.as_str(),
            format!(
                "schema:\n  schema_id: {s1}\n  name: {pkg} 主方案\nengine:\n  translators:\n    - table_translator\ntranslator:\n  dictionary: {s1}\n"
            )
            .into_bytes(),
        ),
        (
            f2.as_str(),
            format!(
                "schema:\n  schema_id: {s2}\n  name: {pkg} 副方案\nengine:\n  translators:\n    - table_translator\ntranslator:\n  dictionary: {s1}\n"
            )
            .into_bytes(),
        ),
        (
            fd.as_str(),
            format!("---\nname: {s1}\nversion: \"1\"\nsort: by_weight\n...\n测\tc\t10\n")
                .into_bytes(),
        ),
        (
            "default.yaml",
            format!("schema_list:\n  - schema: {s1}\n  - schema: {s2}\n").into_bytes(),
        ),
    ])
}

fn install_fake_catalog_model(root: &Path, model_id: &str, bytes: &[u8]) -> GrammarModel {
    let spec = grammar_models::find_spec(model_id).unwrap();
    let gram = root.join("models").join(spec.file_name);
    fs::create_dir_all(gram.parent().unwrap()).unwrap();
    fs::write(&gram, grammar_models::valid_test_gram_bytes(bytes)).unwrap();
    let (sha, size) = wanxiang::fingerprint(&gram).unwrap();
    let model = GrammarModel::from_file("2026.12".into(), size, sha, &gram);
    fs::write(root.join(spec.manifest_file), serde_json::to_vec(&model).unwrap()).unwrap();
    model
}

/// Rewritten for the no-runtime-rename rule (Faults 1 & 2): `prepare_runtime` NEVER
/// renames out of a live `runtime/<key>/` (neither own nor foreign). Killing the process
/// at any step between `prepare_runtime` and build commit leaves every scheme able to
/// find its model; after commit, cleanup retires the runtime copy. On low disk space or
/// ENOSPC during copy, deploy holds back to the bare name + runtime file without failing
/// and retries on the next deploy.
#[tokio::test]
async fn prepare_runtime_never_renames_live_runtime_and_survives_kill_and_enospc() {
    struct LowSpaceGuard;
    impl LowSpaceGuard {
        fn enter() -> Self {
            wanxiang::SIMULATE_LOW_DISK_SPACE.store(true, Ordering::SeqCst);
            Self
        }
    }
    impl Drop for LowSpaceGuard {
        fn drop(&mut self) {
            wanxiang::SIMULATE_LOW_DISK_SPACE.store(false, Ordering::SeqCst);
        }
    }
    struct EnospcGuard;
    impl EnospcGuard {
        fn enter() -> Self {
            wanxiang::SIMULATE_COPY_ENOSPC.store(true, Ordering::SeqCst);
            Self
        }
    }
    impl Drop for EnospcGuard {
        fn drop(&mut self) {
            wanxiang::SIMULATE_COPY_ENOSPC.store(false, Ordering::SeqCst);
        }
    }

    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    for no_hl in [false, true] {
        wanxiang::FORCE_NO_HARDLINK.store(no_hl, Ordering::SeqCst);
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("user");
        fs::create_dir_all(&root).unwrap();
        let host = AddonHost::new(&root);
        host.write_bundled_keytao();
        package_migration::start_app(&host.core, &root).unwrap();

        // Case A: Kill between prepare_runtime and commit (alpha.4 sole model in runtime/xmjd/).
        packages::store_cloud_archive(
            &host.core,
            "xmjd",
            Some("v1"),
            "official",
            None,
            &fake_two_schema_archive("xmjd", "xmjd", "xmjd_2"),
            &root,
        )
        .unwrap();
        host.deploy_package("xmjd").await.unwrap();
        install_fake_model(&root, b"SOLE-LEGACY-RUNTIME-MODEL-BYTES-XMJD");
        grammar_models::set_schema_model(&host.core, "xmjd", "xmjd", Some(WANXIANG_HANS_ID), &host)
            .await
            .unwrap();

        let stored = root.join("models/wanxiang-lts-zh-hans.gram");
        let rt_gram = root.join("runtime/xmjd/wanxiang-lts-zh-hans.gram");
        fs::rename(&stored, &rt_gram).unwrap();
        fs::write(
            RuntimeDirs::build_dir(&root.join("runtime/xmjd"))
                .unwrap()
                .join("xmjd.schema.yaml"),
            "schema:\n  schema_id: xmjd\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
        )
        .unwrap();
        let before_id = wanxiang::file_identity(&rt_gram).unwrap();
        assert!(!stored.exists() && rt_gram.is_file());

        // Step 1: prepare_runtime runs, then process is killed BEFORE deploy commits!
        let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);
        crate::runtime_materialize::materialize_installed_package(&host.core, &root, &shared, "xmjd")
            .expect("prepare_runtime succeeds");
        assert!(
            rt_gram.is_file(),
            "prepare_runtime must NEVER rename away live runtime/xmjd/.gram before commit (no_hl={no_hl})"
        );
        assert!(
            stored.is_file(),
            "prepare_runtime must populate models/ via hard link or copy (no_hl={no_hl})"
        );
        if !no_hl {
            assert_eq!(wanxiang::file_identity(&stored), Some(before_id));
        } else {
            assert_ne!(wanxiang::file_identity(&stored), Some(before_id));
        }
        // Restart App after kill: owning scheme still finds its bare model!
        package_migration::start_app(&host.core, &root).unwrap();
        assert_eq!(
            compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
            Some("wanxiang-lts-zh-hans")
        );
        assert!(rt_gram.is_file());

        // Step 2: Full deploy commits and post-commit cleanup retires runtime/xmjd/.gram.
        host.deploy_package("xmjd").await.unwrap();
        assert!(stored.is_file());
        assert_eq!(
            compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
            Some("../../models/wanxiang-lts-zh-hans")
        );
        assert!(!rt_gram.exists());

        // Case B: builtin/keytao with another catalog model (`zh-hans-t-essay-bgw`).
        host.deploy_package("builtin/keytao").await.unwrap();
        install_fake_catalog_model(&root, OCTAGRAM_HANS_ID, b"SOLE-OCTAGRAM-HANS-BYTES");
        grammar_models::set_schema_model(
            &host.core,
            "builtin/keytao",
            "keytao",
            Some(OCTAGRAM_HANS_ID),
            &host,
        )
        .await
        .unwrap();
        let oct_stored = root.join("models/zh-hans-t-essay-bgw.gram");
        let oct_rt = root.join("runtime/builtin/keytao/zh-hans-t-essay-bgw.gram");
        fs::rename(&oct_stored, &oct_rt).unwrap();
        fs::write(
            RuntimeDirs::build_dir(&root.join("runtime/builtin/keytao"))
                .unwrap()
                .join("keytao.schema.yaml"),
            "schema:\n  schema_id: keytao\ngrammar:\n  language: zh-hans-t-essay-bgw\n",
        )
        .unwrap();

        // Kill after prepare_runtime before commit -> runtime file stays intact!
        crate::runtime_materialize::materialize_installed_package(
            &host.core,
            &root,
            &shared,
            "builtin/keytao",
        )
        .unwrap();
        assert!(oct_rt.is_file() && oct_stored.is_file());

        // Commit -> switches to ../../../models/ and retires runtime copy.
        host.deploy_package("builtin/keytao").await.unwrap();
        assert!(oct_stored.is_file());
        assert_eq!(
            compiled_grammar_language(&root, "builtin/keytao", "keytao").as_deref(),
            Some("../../../models/zh-hans-t-essay-bgw")
        );
        assert!(!oct_rt.exists());
        wanxiang::FORCE_NO_HARDLINK.store(false, Ordering::SeqCst);
    }

    // Case C: Low free space pre-check AND ENOSPC during copy on no-hardlink filesystem ->
    // deploy keeps bare name + runtime file with NO failure, then migrates on next deploy.
    for simulate_enospc in [false, true] {
        let _no_hl = NoHardlinkGuard::enter();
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
        install_fake_model(&root, b"LOW-SPACE-HOLDBACK-MODEL-PAYLOAD");
        grammar_models::set_schema_model(&host.core, "xmjd", "xmjd", Some(WANXIANG_HANS_ID), &host)
            .await
            .unwrap();

        let stored = root.join("models/wanxiang-lts-zh-hans.gram");
        let rt_gram = root.join("runtime/xmjd/wanxiang-lts-zh-hans.gram");
        fs::rename(&stored, &rt_gram).unwrap();
        fs::write(
            RuntimeDirs::build_dir(&root.join("runtime/xmjd"))
                .unwrap()
                .join("xmjd.schema.yaml"),
            "schema:\n  schema_id: xmjd\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
        )
        .unwrap();

        {
            let _low = (!simulate_enospc).then(LowSpaceGuard::enter);
            let _enospc = simulate_enospc.then(EnospcGuard::enter);
            host.deploy_package("xmjd")
                .await
                .expect("deploy must succeed with bare hold-back when disk space is low");
            assert!(!stored.exists(), "models/ must stay empty when copy had no space");
            assert!(rt_gram.is_file(), "runtime/xmjd/.gram must stay intact");
            assert_eq!(
                compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
                Some("wanxiang-lts-zh-hans"),
                "deploy must keep bare model name while held back (enospc={simulate_enospc})"
            );
        }

        // Next deploy when space is available migrates to ../../models/ and retires runtime file.
        host.deploy_package("xmjd").await.unwrap();
        assert!(stored.is_file());
        assert!(!rt_gram.exists());
        assert_eq!(
            compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
            Some("../../models/wanxiang-lts-zh-hans")
        );
    }
}

/// Converted Review-3 Proof 2 (Fault 2): Deploying another package (`builtin/keytao`)
/// never steals or removes a live `.gram` from another runtime (`xmjd`) whose versioned
/// build (`.keytao-build-current` -> `.keytao-build-1`) still bare-references it.
#[tokio::test]
async fn deploying_other_package_never_steals_model_from_runtime_with_versioned_build() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let _no_hl = NoHardlinkGuard::enter();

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
    host.deploy_package("builtin/keytao").await.unwrap();

    install_fake_model(&root, b"VERSIONED-BUILD-OTHER-RUNTIME-MODEL");
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");
    let xmjd_rt = root.join("runtime/xmjd");
    let xmjd_gram = xmjd_rt.join("wanxiang-lts-zh-hans.gram");
    fs::rename(&stored, &xmjd_gram).unwrap();
    fs::remove_dir_all(RuntimeDirs::build_dir(&xmjd_rt).unwrap()).unwrap();
    let versioned_build = xmjd_rt.join(".keytao-build-1");
    fs::create_dir_all(&versioned_build).unwrap();
    fs::write(
        versioned_build.join("xmjd.schema.yaml"),
        "schema:\n  schema_id: xmjd\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
    )
    .unwrap();
    fs::write(xmjd_rt.join(".keytao-build-current"), ".keytao-build-1").unwrap();

    crate::runtime_materialize::update_package_grammar_model(
        &root,
        "builtin/keytao",
        Some(WANXIANG_HANS_ID),
    )
    .unwrap();
    host.deploy_package("builtin/keytao").await.unwrap();

    assert!(
        xmjd_gram.is_file(),
        "deploying builtin/keytao must copy (not rename) and leave runtime/xmjd/.gram intact"
    );
    assert!(stored.is_file());
    assert_eq!(
        compiled_grammar_language(&root, "builtin/keytao", "keytao").as_deref(),
        Some("../../../models/wanxiang-lts-zh-hans")
    );
}

/// Converted Review-3 Proof 3 (Fault 3a + 3c): Complete models whose bytes disagree with
/// the manifest or have no manifest are treated as the user's own files (installed, usable
/// by the engine, never deleted or overwritten by KeyTao), while structurally incomplete
/// files are marked damaged (not offered to the engine, deletable regardless of manifest).
#[tokio::test]
async fn complete_foreign_or_replaced_model_is_preserved_while_incomplete_file_is_damaged() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    // (a) User replaces KeyTao-installed .gram with their own structurally valid .gram of a larger size.
    install_fake_model(&root, b"OLD-KEYTAO-INSTALLED-GRAM-V1-32B");
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");
    let user_custom_model = grammar_models::valid_test_gram_bytes(
        b"USER-OWN-CUSTOM-TRAINED-OR-NEWER-CDN-GRAM-MODEL-MUCH-LARGER-PAYLOAD-BYTES",
    );
    fs::write(&stored, &user_custom_model).unwrap();

    let ov = grammar_models::status(&host.core, &root).unwrap();
    let item = ov.models.iter().find(|m| m.id == WANXIANG_HANS_ID).unwrap();
    assert!(item.installed && !item.damaged, "complete user-replaced .gram must be installed and not damaged");
    assert_eq!(grammar_models::model_path(&root, WANXIANG_HANS_ID), Some(stored.clone()));

    let del_err = grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, false, &host)
        .await
        .unwrap_err();
    assert!(del_err.to_string().contains("已保留原文件"), "{del_err}");
    assert_eq!(fs::read(&stored).unwrap(), user_custom_model);

    let inst_err = grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, true, &host)
        .await
        .unwrap_err();
    assert!(inst_err.to_string().contains("已保留原文件"), "{inst_err}");
    assert_eq!(fs::read(&stored).unwrap(), user_custom_model);

    // (b) Hand-placed complete .gram with NO manifest: installed, usable, never deleted/overwritten.
    fs::remove_file(root.join(".keytao-wanxiang-grammar.json")).unwrap();
    let ov_no_manifest = grammar_models::status(&host.core, &root).unwrap();
    let item_nm = ov_no_manifest.models.iter().find(|m| m.id == WANXIANG_HANS_ID).unwrap();
    assert!(item_nm.installed && !item_nm.damaged);
    assert_eq!(grammar_models::model_path(&root, WANXIANG_HANS_ID), Some(stored.clone()));
    assert!(grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, false, &host).await.is_err());
    assert!(grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, true, &host).await.is_err());
    assert_eq!(fs::read(&stored).unwrap(), user_custom_model);

    // (c) Structurally incomplete .gram with NO manifest: damaged, not offered to engine, deletable.
    fs::write(&stored, &user_custom_model[..user_custom_model.len() - 1]).unwrap();
    let ov_trunc = grammar_models::status(&host.core, &root).unwrap();
    let item_trunc = ov_trunc.models.iter().find(|m| m.id == WANXIANG_HANS_ID).unwrap();
    assert!(!item_trunc.installed && item_trunc.damaged);
    assert!(grammar_models::model_path(&root, WANXIANG_HANS_ID).is_none());
    let after_del = grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, false, &host)
        .await
        .expect("damaged .gram without manifest must still be deletable");
    let item_after = after_del.models.iter().find(|m| m.id == WANXIANG_HANS_ID).unwrap();
    assert!(!item_after.installed && !item_after.damaged);
    assert!(!stored.exists());

    // (d) Hand-placed valid .safetensors without manifest vs truncated .safetensors without manifest.
    let st_path = root.join("models/sentence-model.safetensors");
    let valid_st = grammar_models::valid_test_safetensors_bytes(&vec![0x42u8; 128]);
    fs::write(&st_path, &valid_st).unwrap();
    assert_eq!(grammar_models::model_path(&root, grammar_models::RERANKER_ID), Some(st_path.clone()));
    let st_del_err = grammar_models::manage_model(&host.core, grammar_models::RERANKER_ID, false, &host)
        .await
        .unwrap_err();
    assert!(st_del_err.to_string().contains("已保留原文件"), "{st_del_err}");
    assert_eq!(fs::read(&st_path).unwrap(), valid_st);

    // Truncated .safetensors without manifest -> not offered to engine, deletable.
    fs::write(&st_path, &valid_st[..valid_st.len() - 1]).unwrap();
    assert!(grammar_models::model_path(&root, grammar_models::RERANKER_ID).is_none());
    grammar_models::manage_model(&host.core, grammar_models::RERANKER_ID, false, &host)
        .await
        .expect("truncated .safetensors must be deletable");
    assert!(!st_path.exists());
}

/// Converted Review-3 Proof 4 (Fault 3b): A stale legacy `grammar` entry inside the
/// `wanxiang` addon's `package.json` never marks a hand-placed complete
/// `models/wanxiang-lts-zh-hans.gram` as damaged when `.keytao-wanxiang-grammar.json` is absent.
#[test]
fn legacy_wanxiang_addon_manifest_never_marks_hand_placed_gram_damaged() {
    let _serial = wanxiang::TEST_SERIAL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(root.join("models")).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    install_wanxiang(&host.core, &root, "v1", &fake_wanxiang_archive("v1"));
    let pkg_json_path = host
        .core
        .env()
        .data_dir
        .join("scheme-packages/addons/wanxiang/package.json");
    let mut doc: serde_json::Value =
        serde_json::from_slice(&fs::read(&pkg_json_path).unwrap()).unwrap();
    let legacy_grammar = serde_json::json!({
        "version": "2025.01",
        "size": 32,
        "sha256": "a".repeat(64)
    });
    doc["grammar"] = legacy_grammar.clone();
    doc["addon_manifest"]["grammar"] = legacy_grammar;
    fs::write(&pkg_json_path, serde_json::to_vec(&doc).unwrap()).unwrap();
    assert!(!root.join(".keytao-wanxiang-grammar.json").exists());

    fs::write(
        root.join("models/wanxiang-lts-zh-hans.gram"),
        grammar_models::valid_test_gram_bytes(
            b"USER-HAND-PLACED-WANXIANG-GRAM-WITHOUT-SHARED-MANIFEST-64-BYTES!",
        ),
    )
    .unwrap();

    let status = wanxiang::grammar_status_for(&host.core, &root).unwrap();
    assert!(
        status.installed && !status.damaged,
        "hand-placed complete .gram must be installed and never damaged by legacy addon manifest (installed={}, damaged={})",
        status.installed,
        status.damaged
    );
}

/// Repair #5: Removing obsolete `uses_sibling_link` preserves a user's own
/// `grammar/language` in `*.custom.yaml` when a sibling enables a managed model.
#[tokio::test]
async fn enabling_managed_model_on_sibling_preserves_user_custom_grammar_language() {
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
        &fake_two_schema_archive("xmjd", "xmjd", "xmjd_2"),
        &root,
    )
    .unwrap();
    host.deploy_package("xmjd").await.unwrap();
    install_fake_model(&root, b"KEYTAO-OFFICIAL-CATALOG-MODEL");

    let rt = root.join("runtime/xmjd");
    fs::write(rt.join("wanxiang-lts-zh-hans.gram"), b"MY-PERSONAL-CUSTOM-GRAM").unwrap();
    fs::write(
        rt.join("xmjd.custom.yaml"),
        "patch:\n  grammar/language: wanxiang-lts-zh-hans\n",
    )
    .unwrap();
    host.deploy_package("xmjd").await.unwrap();
    assert_eq!(
        compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
        Some("wanxiang-lts-zh-hans")
    );

    grammar_models::set_schema_model(&host.core, "xmjd", "xmjd_2", Some(WANXIANG_HANS_ID), &host)
        .await
        .unwrap();

    assert_eq!(
        compiled_grammar_language(&root, "xmjd", "xmjd_2").as_deref(),
        Some("../../models/wanxiang-lts-zh-hans")
    );
    assert_eq!(
        compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
        Some("wanxiang-lts-zh-hans"),
        "user's own grammar/language in xmjd.custom.yaml must never be overwritten"
    );
}

/// Repair #1 + Small Point #3: Pending deletes require full `(path, volume, index, size, mtime)`
/// match inside `models/`, drop mismatched entries while keeping the file, and remove a damaged list.
#[tokio::test]
async fn pending_delete_preserves_in_place_overwritten_model_and_cleans_damaged_list() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    install_fake_model(&root, b"OLD-DELETED-MODEL-V1");
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");
    let pending_file = root.join("models/.keytao-pending-deletes.json");

    {
        let _in_use = ModelInUseGuard::enter();
        grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, false, &host)
            .await
            .unwrap();
    }
    assert!(pending_file.is_file());

    // Overwrite in place (same inode, new size/mtime): must NOT be deleted and entry must drop.
    let new_bytes = b"BRAND-NEW-RESTORED-USER-MODEL-CONTENT-DIFFERENT-SIZE-AND-HASH";
    fs::write(&stored, new_bytes).unwrap();
    package_migration::start_app(&host.core, &root).unwrap();

    assert!(stored.is_file() && fs::read(&stored).unwrap() == new_bytes);
    assert!(!pending_file.exists(), "non-matching pending-delete entry must be dropped");

    // Small point 3: a damaged pending-deletes list is removed on start_app without harming files.
    fs::write(&pending_file, b"{corrupt json").unwrap();
    package_migration::start_app(&host.core, &root).unwrap();
    assert!(!pending_file.exists(), "damaged pending-deletes list must be removed");
    assert_eq!(fs::read(&stored).unwrap(), new_bytes);
}

/// Repair #7: A `.gram` whose size disagrees with its manifest reports `damaged: true, installed: false`,
/// can be deleted and re-downloaded, and `manage_model(..., true)` never stamps the mtime of an
/// uncompared or mismatched file.
#[tokio::test]
async fn damaged_gram_is_reported_deletable_and_install_never_stamps_uncompared_mtime() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    let original = b"VALID-WANXIANG-GRAM-MODEL-PAYLOAD-32B";
    let orig_manifest = install_fake_model(&root, original);
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");

    // (a) Truncate to 10 bytes (size != manifest.size): reported as damaged, not installed.
    fs::write(&stored, b"TRUNCATED!").unwrap();
    let ov = grammar_models::status(&host.core, &root).unwrap();
    let item = ov.models.iter().find(|m| m.id == WANXIANG_HANS_ID).unwrap();
    assert!(!item.installed, "truncated .gram must not report installed");
    assert!(item.damaged, "truncated .gram must report damaged");
    assert!(grammar_models::model_path(&root, WANXIANG_HANS_ID).is_none());

    // (b) Replace in-place with SAME length intact .gram (different SHA-256 and mtime):
    // treated as user's own file — manage_model(..., true) must refuse and must NOT stamp mtime.
    let corrupted = grammar_models::valid_test_gram_bytes(b"CORRUPTED-GRAM-FILE-DIFFERENT-SHA256!");
    assert_eq!(corrupted.len() as u64, orig_manifest.size);
    fs::write(&stored, &corrupted).unwrap();
    let bumped = SystemTime::now() + Duration::from_secs(120);
    fs::File::options()
        .write(true)
        .open(&stored)
        .unwrap()
        .set_modified(bumped)
        .unwrap();

    assert!(
        grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, true, &host)
            .await
            .is_err(),
        "manage_model(..., true) must reject same-size corrupted file"
    );
    let after_manifest = grammar_models::read_model_manifest(
        &root,
        grammar_models::find_spec(WANXIANG_HANS_ID).unwrap(),
    )
    .unwrap()
    .unwrap();
    assert!(
        !after_manifest.matches_stat(&stored),
        "installing must never stamp the mtime of a mismatched file"
    );
    assert_eq!(after_manifest.sha256, orig_manifest.sha256);

    // (c) Truncated/damaged .gram CAN be deleted via manage_model(..., false), clearing damaged state.
    fs::write(&stored, b"TRUNCATED!").unwrap();
    let after_del = grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, false, &host)
        .await
        .expect("damaged .gram with manifest must be deletable");
    let del_item = after_del
        .models
        .iter()
        .find(|m| m.id == WANXIANG_HANS_ID)
        .unwrap();
    assert!(!del_item.installed && !del_item.damaged);
    assert!(!stored.exists());
}

/// Repair #2: Leftover cleanup touches only KeyTao's own names in their own folders
/// and only when the lease file exists and can be locked.
#[test]
fn stale_leftover_cleanup_requires_own_folder_own_prefix_and_lockable_lease() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let user_dir = root.join(".repair-my-notes");
    fs::create_dir_all(&user_dir).unwrap();
    let user_file = user_dir.join("important.yaml");
    fs::write(&user_file, b"# user notes in root/.repair-my-notes\n").unwrap();

    let cache = root.join("cache");
    let cache_no_lease = cache.join(".repair-no-lease");
    fs::create_dir_all(&cache_no_lease).unwrap();
    let cache_no_lease_file = cache_no_lease.join("keep.txt");
    fs::write(&cache_no_lease_file, b"keep").unwrap();
    crate::set_test_mtime(&cache_no_lease, UNIX_EPOCH);

    // Active locked download in models/ survives a +25h clock jump.
    let models = root.join("models");
    fs::create_dir_all(&models).unwrap();
    let lock = crate::package_fs::file_lease(&models.join(wanxiang::MODELS_LOCK_FILE), false).unwrap();
    let active_tmp = models.join(".keytao-wanxiang-gram-active");
    fs::write(&active_tmp, b"downloading").unwrap();

    let now = SystemTime::now() + Duration::from_secs(25 * 60 * 60);
    wanxiang::prune_stale_download_leftovers_at(&root, now, Duration::from_secs(24 * 60 * 60));
    packages::prune_stale_repair_stages(&cache);

    assert!(user_file.is_file(), "root/.repair-my-notes must be kept");
    assert!(cache_no_lease_file.is_file(), "cache/.repair-* without lease must be kept");
    assert!(active_tmp.is_file(), "active locked copy must survive +25h clock jump");
    drop(lock);
}

/// Repair #3: Uninstalling a `local-*` or shared scheme never strips a file in the
/// backup by its content hash; only KeyTao's private `.keytao-shared-*` alias or
/// a hard link sharing the exact `file_identity` of `models/<file>` is removed.
#[tokio::test]
async fn uninstall_backup_never_strips_local_or_shared_model_by_content_hash() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    let model_bytes = b"IDENTICAL-CATALOG-GRAM-BYTES-LOCAL-IMPORT";
    install_fake_model(&root, model_bytes);
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");

    // (a) Local scheme with its own bundled wanxiang-lts-zh-hans.gram (same bytes, separate inode).
    let import_dir = temp.path().join("local-src");
    fs::create_dir_all(&import_dir).unwrap();
    fs::write(
        import_dir.join("myown.schema.yaml"),
        b"schema:\n  schema_id: myown\n  name: MyOwn\nengine:\n  translators: [table_translator]\ntranslator:\n  dictionary: myown\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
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
    fs::write(root.join(format!("runtime/{local_key}/custom_phrase.txt")), b"w\tc\n").unwrap();

    packages::uninstall_runtime(&host.core, &root, &local_key, || Ok(())).unwrap();

    let uninstalled_base = root.join(format!("migrations/uninstalled/{local_key}"));
    let kept_local = fs::read_dir(&uninstalled_base)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .any(|e| e.path().join("wanxiang-lts-zh-hans.gram").is_file());
    assert!(kept_local, "local scheme's bundled .gram must be kept in uninstall backup");

    // (b) Shared scheme backup: separate-inode same-content file stays; private alias and same-inode link are stripped.
    let shared_backup = root.join("migrations/uninstalled/xmjd/origin");
    fs::create_dir_all(&shared_backup).unwrap();
    let stored_bytes = fs::read(&stored).unwrap();
    let own_copy = shared_backup.join("wanxiang-lts-zh-hans.gram");
    fs::write(&own_copy, &stored_bytes).unwrap();
    let private_alias = shared_backup.join(".keytao-shared-wanxiang-lts-zh-hans.gram");
    fs::write(&private_alias, &stored_bytes).unwrap();
    let oct_bytes = b"OCTAGRAM-HARDLINK-BACKUP";
    install_fake_catalog_model(&root, OCTAGRAM_HANS_ID, oct_bytes);
    let hardlinked = shared_backup.join("zh-hans-t-essay-bgw.gram");
    fs::hard_link(root.join("models/zh-hans-t-essay-bgw.gram"), &hardlinked).unwrap();

    grammar_models::strip_managed_models_in_backup(&root, &shared_backup);

    assert!(own_copy.is_file(), "separate-inode same-content file in shared backup must stay");
    assert!(!private_alias.exists(), "KeyTao private .keytao-shared-* alias must be stripped");
    assert!(!hardlinked.exists(), "same-inode hard link to models/<file> must be stripped");
    assert!(stored.is_file());
}

/// Repair #8: Cloud upload strips KeyTao-generated blocks (`managed_custom::strip`)
/// and omits `lua/keytao_grammar_hint.lua` when nothing else refers to it; downloading
/// a scheme that already contains such blocks from an earlier upload also deploys cleanly.
#[tokio::test]
async fn cloud_upload_strips_managed_blocks_and_hint_script_and_downloads_legacy_blocks_cleanly() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    install_fake_model(&root, b"UPLOAD-BUNDLE-MODEL-LEAK-PAYLOAD");
    grammar_models::set_schema_model(
        &host.core,
        "builtin/keytao",
        "keytao",
        Some(WANXIANG_HANS_ID),
        &host,
    )
    .await
    .unwrap();

    let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);
    let bundle = crate::upload_bundle::build(&root, Some(&shared), &["keytao".into()]).unwrap();
    let mut archive = zip::ZipArchive::new(std::io::Cursor::new(&bundle.bytes)).unwrap();
    assert!(
        archive.by_name("keytao.custom.yaml").is_err(),
        "empty-after-strip custom.yaml must be omitted from upload bundle"
    );
    assert!(
        archive.by_name(crate::grammar_hint::SCRIPT_PATH).is_err(),
        "unreferenced lua/keytao_grammar_hint.lua must be omitted from upload bundle"
    );

    // If the user also has their own custom YAML, upload keeps ONLY the user's part.
    let rt_custom = root.join("runtime/builtin/keytao/keytao.custom.yaml");
    let raw_generated = fs::read_to_string(&rt_custom).unwrap();
    assert!(raw_generated.contains("../../../models/wanxiang-lts-zh-hans"));
    fs::write(
        &rt_custom,
        format!("patch:\n  speller/max_code_length: 4\n{raw_generated}"),
    )
    .unwrap();
    let bundle_with_user =
        crate::upload_bundle::build(&root, Some(&shared), &["keytao".into()]).unwrap();
    let mut archive2 = zip::ZipArchive::new(std::io::Cursor::new(&bundle_with_user.bytes)).unwrap();
    let mut custom_yaml = String::new();
    archive2
        .by_name("keytao.custom.yaml")
        .unwrap()
        .read_to_string(&mut custom_yaml)
        .unwrap();
    assert!(custom_yaml.contains("speller/max_code_length: 4"));
    assert!(!custom_yaml.contains("../../../models/"));
    assert!(!custom_yaml.contains("../../models/"));
    assert!(archive2.by_name(crate::grammar_hint::SCRIPT_PATH).is_err());

    // Downloading a legacy cloud archive that ALREADY contains `# keytao-generated`
    // (`../../../models/wanxiang-lts-zh-hans`) and `lua/keytao_grammar_hint.lua` works cleanly.
    let legacy_archive = make_zip(&[
        (
            "xmjd.schema.yaml",
            b"schema:\n  schema_id: xmjd\n  name: XMJD\nengine:\n  translators: [table_translator]\ntranslator:\n  dictionary: xmjd\n".to_vec(),
        ),
        (
            "xmjd.dict.yaml",
            "---\nname: xmjd\nversion: '1'\n...\n测\tc\t10\n".as_bytes().to_vec(),
        ),
        (
            "xmjd.custom.yaml",
            format!("patch:\n  speller/max_code_length: 4\n{raw_generated}").into_bytes(),
        ),
        (
            crate::grammar_hint::SCRIPT_PATH,
            crate::grammar_hint::SCRIPT.as_bytes().to_vec(),
        ),
    ]);
    packages::store_cloud_archive(
        &host.core,
        "xmjd",
        Some("legacy-1"),
        "cloud",
        None,
        &legacy_archive,
        &root,
    )
    .unwrap();
    host.deploy_package("xmjd").await.unwrap();

    let deployed_custom = fs::read_to_string(root.join("runtime/xmjd/xmjd.custom.yaml")).unwrap();
    assert!(deployed_custom.contains("speller/max_code_length: 4"));
    assert!(
        !deployed_custom.contains("../../../models/"),
        "stale depth-3 managed block from legacy upload must be stripped on deploy:\n{deployed_custom}"
    );
    assert!(
        !root.join("runtime/xmjd").join(crate::grammar_hint::SCRIPT_PATH).exists(),
        "stale generated hint script must not linger when no model is enabled"
    );
    assert_eq!(compiled_grammar_language(&root, "xmjd", "xmjd"), None);

    // Enabling a model on the downloaded legacy package writes the right depth (`../../models/`).
    grammar_models::set_schema_model(&host.core, "xmjd", "xmjd", Some(WANXIANG_HANS_ID), &host)
        .await
        .unwrap();
    assert_eq!(
        compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
        Some("../../models/wanxiang-lts-zh-hans")
    );
}

/// Repair #9: While an outdated Linux IME daemon is still running after a package
/// upgrade, deploy holds back `../../models/<id>` (using bare name + hard link)
/// until the old daemon exits, then switches cleanly to `../../models/<id>`.
#[tokio::test]
async fn outdated_desktop_ime_holds_back_relative_model_path_until_restarted() {
    struct OutdatedImeGuard;
    impl OutdatedImeGuard {
        fn enter() -> Self {
            grammar_models::SIMULATE_OUTDATED_DESKTOP_IME.store(true, Ordering::SeqCst);
            Self
        }
    }
    impl Drop for OutdatedImeGuard {
        fn drop(&mut self) {
            grammar_models::SIMULATE_OUTDATED_DESKTOP_IME.store(false, Ordering::SeqCst);
        }
    }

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
    install_fake_model(&root, b"OUTDATED-LINUX-IME-HOLDBACK-MODEL");

    {
        let _old_ime = OutdatedImeGuard::enter();
        let _no_hl = NoHardlinkGuard::enter();
        grammar_models::set_schema_model(&host.core, "xmjd", "xmjd", Some(WANXIANG_HANS_ID), &host)
            .await
            .unwrap();
        assert_eq!(
            compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
            Some("wanxiang-lts-zh-hans"),
            "while outdated IME is running, bare model name must be held back"
        );
        assert!(root.join("runtime/xmjd/wanxiang-lts-zh-hans.gram").is_file());
        // Small Point 3: copying into runtime/<key>/ must NOT leave .keytao-models.lock there.
        assert!(
            !root.join("runtime/xmjd").join(wanxiang::MODELS_LOCK_FILE).exists(),
            "hold-back copy into runtime must not create .keytao-models.lock inside runtime/<key>/"
        );
    }

    // Old IME process has now exited -> next deploy moves to ../../models/ and retires the link.
    host.deploy_package("xmjd").await.unwrap();
    assert_eq!(
        compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
        Some("../../models/wanxiang-lts-zh-hans")
    );
    assert!(!root.join("runtime/xmjd/wanxiang-lts-zh-hans.gram").exists());
    assert!(root.join("models/wanxiang-lts-zh-hans.gram").is_file());
}

/// Table test for Repairs #1–#3: "what a cleanup must not touch".
/// Covers: own files with similar names, files of the same size, same inode,
/// future and past clocks, symbolic links, and a second volume (simulated identity).
#[test]
fn cleanup_must_not_touch_table_for_pending_deletes_leftovers_and_backups() {
    #[derive(Clone, Copy)]
    enum Case {
        PendingSimilarNameNotInCatalog,
        PendingSameSizeDifferentMtime,
        PendingSameInodeOverwritten,
        PendingFutureClockMtime,
        PendingPastClockMtime,
        PendingSecondVolumeSimulated,
        #[cfg(unix)]
        PendingSymlinkTarget,
        LeftoverSimilarNameOwnFile,
        LeftoverWrongFolderOwnPrefix,
        LeftoverNoLeaseFile,
        LeftoverLockedFutureClockJump,
        LeftoverFutureFileMtime,
        #[cfg(unix)]
        LeftoverSymlinks,
        BackupSimilarNameOwnFile,
        BackupSameSizeSameBytesDifferentInode,
        BackupSameInodeOfUserFileNotStore,
        #[cfg(unix)]
        BackupSymlinks,
    }

    let cases: &[(&str, Case)] = &[
        ("pending: similar name outside catalog", Case::PendingSimilarNameNotInCatalog),
        ("pending: same size, different mtime", Case::PendingSameSizeDifferentMtime),
        ("pending: same inode overwritten in place", Case::PendingSameInodeOverwritten),
        ("pending: future clock mtime mismatch", Case::PendingFutureClockMtime),
        ("pending: past clock mtime mismatch", Case::PendingPastClockMtime),
        ("pending: second volume (simulated identity)", Case::PendingSecondVolumeSimulated),
        #[cfg(unix)]
        ("pending: symlink at models/<file>", Case::PendingSymlinkTarget),
        ("leftover: own files with similar names", Case::LeftoverSimilarNameOwnFile),
        ("leftover: KeyTao prefix in wrong folder", Case::LeftoverWrongFolderOwnPrefix),
        ("leftover: no lease file", Case::LeftoverNoLeaseFile),
        ("leftover: locked active temp under +25h clock jump", Case::LeftoverLockedFutureClockJump),
        ("leftover: file with future mtime", Case::LeftoverFutureFileMtime),
        #[cfg(unix)]
        ("leftover: symlinks with KeyTao prefixes", Case::LeftoverSymlinks),
        ("backup: own file with similar name", Case::BackupSimilarNameOwnFile),
        ("backup: same size & bytes, different inode", Case::BackupSameSizeSameBytesDifferentInode),
        ("backup: same inode of user file (not models/)", Case::BackupSameInodeOfUserFileNotStore),
        #[cfg(unix)]
        ("backup: symlinks for catalog and private names", Case::BackupSymlinks),
    ];

    for &(label, case) in cases {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("user");
        fs::create_dir_all(root.join("models")).unwrap();
        fs::create_dir_all(root.join("cache")).unwrap();
        fs::create_dir_all(root.join("runtime/xmjd")).unwrap();
        let pending_path = root.join("models/.keytao-pending-deletes.json");
        let now = SystemTime::now();
        let past = now - Duration::from_secs(48 * 60 * 60);
        let future = now + Duration::from_secs(2 * 60 * 60);

        match case {
            Case::PendingSimilarNameNotInCatalog => {
                let target = root.join("models/wanxiang-lts-zh-hans.gram.bak");
                fs::write(&target, b"USER-BACKUP").unwrap();
                let (id, size, (secs, nanos)) = wanxiang::file_stat_identity(&target).unwrap();
                let json = serde_json::json!([{
                    "path": "models/wanxiang-lts-zh-hans.gram.bak",
                    "volume": id.volume, "index": id.index, "size": size,
                    "mtime_secs": secs, "mtime_nanos": nanos
                }]);
                fs::write(&pending_path, serde_json::to_vec(&json).unwrap()).unwrap();
                assert!(!grammar_models::is_pending_delete(&root, &target), "{label}");
                grammar_models::retry_pending_model_deletes(&root);
                assert!(target.is_file(), "{label}");
                assert!(!pending_path.exists(), "{label}: mismatched entry must be dropped");
            }
            Case::PendingSameSizeDifferentMtime => {
                let target = root.join("models/wanxiang-lts-zh-hans.gram");
                fs::write(&target, b"EXACT-16-BYTES!!").unwrap();
                let (id, size, (secs, nanos)) = wanxiang::file_stat_identity(&target).unwrap();
                let json = serde_json::json!([{
                    "path": "models/wanxiang-lts-zh-hans.gram",
                    "volume": id.volume, "index": id.index, "size": size,
                    "mtime_secs": secs - 10, "mtime_nanos": nanos
                }]);
                fs::write(&pending_path, serde_json::to_vec(&json).unwrap()).unwrap();
                assert!(!grammar_models::is_pending_delete(&root, &target), "{label}");
                grammar_models::retry_pending_model_deletes(&root);
                assert!(target.is_file(), "{label}");
                assert!(!pending_path.exists(), "{label}");
            }
            Case::PendingSameInodeOverwritten => {
                let target = root.join("models/wanxiang-lts-zh-hans.gram");
                fs::write(&target, b"OLD").unwrap();
                let (id, size, (secs, nanos)) = wanxiang::file_stat_identity(&target).unwrap();
                let json = serde_json::json!([{
                    "path": "models/wanxiang-lts-zh-hans.gram",
                    "volume": id.volume, "index": id.index, "size": size,
                    "mtime_secs": secs, "mtime_nanos": nanos
                }]);
                fs::write(&pending_path, serde_json::to_vec(&json).unwrap()).unwrap();
                // Overwrite in place keeping the same inode.
                fs::write(&target, b"NEW-CONTENT-LONGER").unwrap();
                assert!(!grammar_models::is_pending_delete(&root, &target), "{label}");
                grammar_models::retry_pending_model_deletes(&root);
                assert_eq!(fs::read(&target).unwrap(), b"NEW-CONTENT-LONGER", "{label}");
            }
            Case::PendingFutureClockMtime => {
                let target = root.join("models/wanxiang-lts-zh-hans.gram");
                fs::write(&target, b"FUTURE-CLOCK").unwrap();
                fs::File::options().write(true).open(&target).unwrap().set_modified(future).unwrap();
                let (id, size, (secs, nanos)) = wanxiang::file_stat_identity(&target).unwrap();
                let json = serde_json::json!([{
                    "path": "models/wanxiang-lts-zh-hans.gram",
                    "volume": id.volume, "index": id.index, "size": size,
                    "mtime_secs": secs - 60, "mtime_nanos": nanos
                }]);
                fs::write(&pending_path, serde_json::to_vec(&json).unwrap()).unwrap();
                grammar_models::retry_pending_model_deletes(&root);
                assert!(target.is_file(), "{label}");
            }
            Case::PendingPastClockMtime => {
                let target = root.join("models/wanxiang-lts-zh-hans.gram");
                fs::write(&target, b"PAST-CLOCK").unwrap();
                fs::File::options().write(true).open(&target).unwrap().set_modified(past).unwrap();
                let (id, size, (secs, nanos)) = wanxiang::file_stat_identity(&target).unwrap();
                let json = serde_json::json!([{
                    "path": "models/wanxiang-lts-zh-hans.gram",
                    "volume": id.volume, "index": id.index, "size": size,
                    "mtime_secs": secs + 60, "mtime_nanos": nanos
                }]);
                fs::write(&pending_path, serde_json::to_vec(&json).unwrap()).unwrap();
                grammar_models::retry_pending_model_deletes(&root);
                assert!(target.is_file(), "{label}");
            }
            Case::PendingSecondVolumeSimulated => {
                let target = root.join("models/wanxiang-lts-zh-hans.gram");
                fs::write(&target, b"SECOND-VOLUME-FILE").unwrap();
                let (id, size, (secs, nanos)) = wanxiang::file_stat_identity(&target).unwrap();
                let json = serde_json::json!([{
                    "path": "models/wanxiang-lts-zh-hans.gram",
                    "volume": id.volume.wrapping_add(1),
                    "index": id.index, "size": size,
                    "mtime_secs": secs, "mtime_nanos": nanos
                }]);
                fs::write(&pending_path, serde_json::to_vec(&json).unwrap()).unwrap();
                assert!(!grammar_models::is_pending_delete(&root, &target), "{label}");
                grammar_models::retry_pending_model_deletes(&root);
                assert!(target.is_file(), "{label}");
                assert!(!pending_path.exists(), "{label}");
            }
            #[cfg(unix)]
            Case::PendingSymlinkTarget => {
                let real = temp.path().join("real-user-model.gram");
                fs::write(&real, b"USER-SYMLINK-TARGET").unwrap();
                let (id, size, (secs, nanos)) = wanxiang::file_stat_identity(&real).unwrap();
                let link = root.join("models/wanxiang-lts-zh-hans.gram");
                std::os::unix::fs::symlink(&real, &link).unwrap();
                let json = serde_json::json!([{
                    "path": "models/wanxiang-lts-zh-hans.gram",
                    "volume": id.volume, "index": id.index, "size": size,
                    "mtime_secs": secs, "mtime_nanos": nanos
                }]);
                fs::write(&pending_path, serde_json::to_vec(&json).unwrap()).unwrap();
                assert!(!grammar_models::is_pending_delete(&root, &link), "{label}");
                grammar_models::retry_pending_model_deletes(&root);
                assert!(fs::symlink_metadata(&link).unwrap().file_type().is_symlink(), "{label}");
                assert!(real.is_file(), "{label}");
            }
            Case::LeftoverSimilarNameOwnFile => {
                fs::write(root.join(".keytao-wanxiang-stage.lock"), b"").unwrap();
                fs::write(root.join("models").join(wanxiang::MODELS_LOCK_FILE), b"").unwrap();
                fs::write(root.join(".keytao-package-deploy.lock"), b"").unwrap();
                let keep = [
                    root.join(".keytao-download-user"),
                    root.join(".keytao-gram-user"),
                    root.join("models/.keytao-gram-user"),
                    root.join("models/.keytao-download-user"),
                    root.join("models/my.keytao-wanxiang-gram-1"),
                    root.join("runtime/xmjd/.keytao-wanxiang-gram-user"),
                    root.join("runtime/xmjd/.keytao-gram-user"),
                ];
                for p in &keep {
                    fs::write(p, b"keep").unwrap();
                    fs::File::options().write(true).open(p).unwrap().set_modified(past).unwrap();
                }
                wanxiang::prune_stale_download_leftovers_at(&root, now, Duration::from_secs(24 * 60 * 60));
                keytao_core::isolated_deploy::prune_stale_deploy_artifacts_at(&root, now, Duration::from_secs(24 * 60 * 60));
                for p in &keep {
                    assert!(p.is_file(), "{label}: {}", p.display());
                }
            }
            Case::LeftoverWrongFolderOwnPrefix => {
                fs::write(root.join(".keytao-wanxiang-stage.lock"), b"").unwrap();
                fs::write(root.join("models").join(wanxiang::MODELS_LOCK_FILE), b"").unwrap();
                let keep_files = [
                    root.join(".keytao-wanxiang-gram-wrong-dir"),
                    root.join("cache/.keytao-wanxiang-gram-wrong-dir"),
                    root.join("cache/.keytao-wanxiang-grammar-wrong-dir"),
                    root.join("models/.keytao-wanxiang-grammar-wrong-dir"),
                ];
                for p in &keep_files {
                    fs::write(p, b"keep").unwrap();
                    fs::File::options().write(true).open(p).unwrap().set_modified(past).unwrap();
                }
                let wrong_repair = root.join("models/.repair-user");
                fs::create_dir_all(&wrong_repair).unwrap();
                fs::write(wrong_repair.join("lease"), b"").unwrap();
                fs::write(wrong_repair.join("keep.txt"), b"keep").unwrap();
                wanxiang::prune_stale_download_leftovers_at(&root, now, Duration::from_secs(24 * 60 * 60));
                for p in &keep_files {
                    assert!(p.is_file(), "{label}: {}", p.display());
                }
                assert!(wrong_repair.join("keep.txt").is_file(), "{label}");
            }
            Case::LeftoverNoLeaseFile => {
                let f1 = root.join(".keytao-wanxiang-grammar-nolease");
                let f2 = root.join("models/.keytao-wanxiang-gram-nolease");
                let d1 = root.join("cache/.repair-nolease");
                let d2 = root.join("runtime/xmjd/.keytao-materialize-nolease");
                fs::create_dir_all(&d1).unwrap();
                fs::create_dir_all(&d2).unwrap();
                fs::write(&f1, b"keep").unwrap();
                fs::write(&f2, b"keep").unwrap();
                fs::write(d1.join("a"), b"keep").unwrap();
                fs::write(d2.join("a"), b"keep").unwrap();
                for p in [&f1, &f2] {
                    crate::set_test_mtime(p, past);
                }
                crate::set_test_mtime(&d1, past);
                crate::set_test_mtime(&d2, past);
                // Even if deploy lock exists, missing materialize lock keeps .keytao-materialize-*!
                fs::write(root.join(".keytao-package-deploy.lock"), b"").unwrap();
                wanxiang::prune_stale_download_leftovers_at(&root, now, Duration::from_secs(24 * 60 * 60));
                packages::prune_stale_repair_stages(&root.join("cache"));
                keytao_core::isolated_deploy::prune_stale_deploy_artifacts_at(&root, now, Duration::from_secs(24 * 60 * 60));
                assert!(f1.is_file(), "{label}: root");
                assert!(f2.is_file(), "{label}: models");
                assert!(d1.join("a").is_file(), "{label}: cache/.repair");
                assert!(d2.join("a").is_file(), "{label}: runtime/.keytao-materialize");
            }
            Case::LeftoverLockedFutureClockJump => {
                let stage_lock = crate::package_fs::file_lease(&root.join(".keytao-wanxiang-stage.lock"), false).unwrap();
                let models_lock = crate::package_fs::file_lease(&root.join("models").join(wanxiang::MODELS_LOCK_FILE), false).unwrap();
                let f1 = root.join(".keytao-wanxiang-grammar-active");
                let f2 = root.join("models/.keytao-wanxiang-gram-active");
                fs::write(&f1, b"active").unwrap();
                fs::write(&f2, b"active").unwrap();
                let jumped = now + Duration::from_secs(48 * 60 * 60);
                wanxiang::prune_stale_download_leftovers_at(&root, jumped, Duration::from_secs(24 * 60 * 60));
                assert!(f1.is_file(), "{label}: root active");
                assert!(f2.is_file(), "{label}: models active");
                drop((stage_lock, models_lock));
            }
            Case::LeftoverFutureFileMtime => {
                fs::write(root.join(".keytao-wanxiang-stage.lock"), b"").unwrap();
                fs::write(root.join("models").join(wanxiang::MODELS_LOCK_FILE), b"").unwrap();
                let f = root.join("models/.keytao-wanxiang-gram-future");
                fs::write(&f, b"future").unwrap();
                fs::File::options().write(true).open(&f).unwrap().set_modified(future).unwrap();
                wanxiang::prune_stale_download_leftovers_at(&root, now, Duration::from_secs(24 * 60 * 60));
                assert!(f.is_file(), "{label}");
            }
            #[cfg(unix)]
            Case::LeftoverSymlinks => {
                fs::write(root.join(".keytao-wanxiang-stage.lock"), b"").unwrap();
                fs::write(root.join("models").join(wanxiang::MODELS_LOCK_FILE), b"").unwrap();
                fs::write(root.join(".keytao-package-deploy.lock"), b"").unwrap();
                let ext_file = temp.path().join("external-file");
                let ext_dir = temp.path().join("external-dir");
                fs::write(&ext_file, b"keep").unwrap();
                fs::create_dir_all(&ext_dir).unwrap();
                fs::write(ext_dir.join("keep"), b"keep").unwrap();
                let l1 = root.join("models/.keytao-wanxiang-gram-sym");
                let l2 = root.join("cache/.repair-sym");
                let l3 = root.join("runtime/xmjd/.keytao-link-sym");
                std::os::unix::fs::symlink(&ext_file, &l1).unwrap();
                std::os::unix::fs::symlink(&ext_dir, &l2).unwrap();
                std::os::unix::fs::symlink(&ext_file, &l3).unwrap();
                wanxiang::prune_stale_download_leftovers_at(&root, now + Duration::from_secs(48 * 60 * 60), Duration::from_secs(24 * 60 * 60));
                packages::prune_stale_repair_stages(&root.join("cache"));
                keytao_core::isolated_deploy::prune_stale_deploy_artifacts_at(&root, now + Duration::from_secs(48 * 60 * 60), Duration::from_secs(24 * 60 * 60));
                assert!(fs::symlink_metadata(&l1).unwrap().file_type().is_symlink(), "{label}");
                assert!(fs::symlink_metadata(&l2).unwrap().file_type().is_symlink(), "{label}");
                assert!(fs::symlink_metadata(&l3).unwrap().file_type().is_symlink(), "{label}");
                assert!(ext_file.is_file() && ext_dir.join("keep").is_file(), "{label}");
            }
            Case::BackupSimilarNameOwnFile => {
                let bytes = b"MODEL-PAYLOAD-SIMILAR";
                install_fake_model(&root, bytes);
                let backup = root.join("migrations/uninstalled/xmjd/o");
                fs::create_dir_all(&backup).unwrap();
                let f = backup.join("wanxiang-lts-zh-hans.gram.bak");
                fs::write(&f, bytes).unwrap();
                grammar_models::strip_managed_models_in_backup(&root, &backup);
                assert!(f.is_file(), "{label}");
            }
            Case::BackupSameSizeSameBytesDifferentInode => {
                let bytes = b"MODEL-PAYLOAD-SAME-CONTENT";
                install_fake_model(&root, bytes);
                let backup = root.join("migrations/uninstalled/xmjd/o");
                fs::create_dir_all(&backup).unwrap();
                let f = backup.join("wanxiang-lts-zh-hans.gram");
                fs::write(&f, bytes).unwrap();
                grammar_models::strip_managed_models_in_backup(&root, &backup);
                assert!(f.is_file(), "{label}");
            }
            Case::BackupSameInodeOfUserFileNotStore => {
                let bytes = b"MODEL-PAYLOAD-USER-INODE";
                install_fake_model(&root, bytes);
                let user_copy = temp.path().join("user-own.gram");
                fs::write(&user_copy, bytes).unwrap();
                let backup = root.join("migrations/uninstalled/xmjd/o");
                fs::create_dir_all(&backup).unwrap();
                let f = backup.join("wanxiang-lts-zh-hans.gram");
                fs::hard_link(&user_copy, &f).unwrap();
                grammar_models::strip_managed_models_in_backup(&root, &backup);
                assert!(f.is_file(), "{label}");
            }
            #[cfg(unix)]
            Case::BackupSymlinks => {
                let bytes = b"MODEL-PAYLOAD-SYMLINK";
                install_fake_model(&root, bytes);
                let backup = root.join("migrations/uninstalled/xmjd/o");
                fs::create_dir_all(&backup).unwrap();
                let l1 = backup.join("wanxiang-lts-zh-hans.gram");
                let l2 = backup.join(".keytao-shared-wanxiang-lts-zh-hans.gram");
                std::os::unix::fs::symlink(root.join("models/wanxiang-lts-zh-hans.gram"), &l1).unwrap();
                std::os::unix::fs::symlink(root.join("models/wanxiang-lts-zh-hans.gram"), &l2).unwrap();
                grammar_models::strip_managed_models_in_backup(&root, &backup);
                assert!(fs::symlink_metadata(&l1).unwrap().file_type().is_symlink(), "{label}");
                assert!(fs::symlink_metadata(&l2).unwrap().file_type().is_symlink(), "{label}");
            }
        }
    }
}

/// Repeatable benchmark: first deploy after an update from alpha.4 with a 373 MB sparse `.gram`
/// (hard links ON vs OFF), reporting time, bytes copied, highest space needed for a moment, and
/// space afterwards — for both the standard alpha.4 layout (models/ + runtime/) and the
/// sole-runtime-copy layout (runtime/ only -> rescued into models/ before commit).
#[tokio::test]
#[ignore = "repeatable alpha.4 upgrade deploy benchmark; run with --ignored --nocapture"]
async fn measure_first_deploy_after_alpha4_upgrade() {
    const MODEL_SIZE: u64 = 390_786_092;
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    for (scenario, sole_runtime_only) in [
        ("ALPHA4_BOTH_COPIES", false),
        ("ALPHA4_SOLE_RUNTIME", true),
    ] {
        for no_hl in [false, true] {
            wanxiang::FORCE_NO_HARDLINK.store(no_hl, Ordering::SeqCst);
            wanxiang::MODEL_BYTES_COPIED.store(0, Ordering::SeqCst);
            let label = if no_hl { "NO-HARDLINK" } else { "HARDLINK" };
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
            install_sparse_model(&root, MODEL_SIZE);
            let stored = root.join("models/wanxiang-lts-zh-hans.gram");
            let rt_gram = root.join("runtime/xmjd/wanxiang-lts-zh-hans.gram");
            if sole_runtime_only {
                let (sha, size) = wanxiang::fingerprint(&stored).unwrap();
                fs::rename(&stored, &rt_gram).unwrap();
                let manifest = GrammarModel::from_file("2026.12".into(), size, sha, &rt_gram);
                fs::write(
                    root.join(".keytao-wanxiang-grammar.json"),
                    serde_json::to_vec(&manifest).unwrap(),
                )
                .unwrap();
            } else if no_hl {
                // Legacy alpha.4 no-hardlink layout: separate sparse file + legacy manifest without mtime.
                grammar_models::write_valid_sparse_test_gram(&rt_gram, MODEL_SIZE);
                let (sha, size) = wanxiang::fingerprint(&stored).unwrap();
                let legacy_manifest = serde_json::json!({
                    "version": "2026.12",
                    "size": size,
                    "sha256": sha,
                });
                fs::write(
                    root.join(".keytao-wanxiang-grammar.json"),
                    serde_json::to_vec(&legacy_manifest).unwrap(),
                )
                .unwrap();
            } else {
                fs::hard_link(&stored, &rt_gram).unwrap();
            }
            crate::runtime_materialize::update_package_grammar_model(
                &root,
                "xmjd",
                Some(WANXIANG_HANS_ID),
            )
            .unwrap();
            fs::write(
                RuntimeDirs::build_dir(&root.join("runtime/xmjd"))
                    .unwrap()
                    .join("xmjd.schema.yaml"),
                "schema:\n  schema_id: xmjd\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
            )
            .unwrap();

            let before = measure_tree(&root);
            let t0 = Instant::now();
            host.deploy_package("xmjd").await.unwrap();
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            let bytes_copied = wanxiang::MODEL_BYTES_COPIED.load(Ordering::Relaxed);
            let after = measure_tree(&root);
            // Peak unique bytes: before deploy + any bytes copied into models/ before post-commit cleanup.
            let peak_unique = before.unique_bytes.saturating_add(bytes_copied);
            assert_eq!(
                compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
                Some("../../models/wanxiang-lts-zh-hans")
            );
            assert!(!rt_gram.exists());
            assert!(stored.is_file());
            println!(
                "{scenario} ({label}): time={ms:.2} ms | copied={} B ({:.2} MB) | peak={:.2} MB | after={:.2} MB",
                bytes_copied,
                bytes_copied as f64 / (1024.0 * 1024.0),
                peak_unique as f64 / (1024.0 * 1024.0),
                after.unique_bytes as f64 / (1024.0 * 1024.0),
            );
            wanxiang::FORCE_NO_HARDLINK.store(false, Ordering::SeqCst);
        }
    }
}
