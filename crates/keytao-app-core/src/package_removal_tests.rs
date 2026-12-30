use super::*;
use crate::scheme_host::{SchemeHost, tests::AddonHost};
use keytao_core::RuntimeDirs;

fn fixture() -> (tempfile::TempDir, AddonHost) {
    let directory = tempfile::tempdir().unwrap();
    let host = AddonHost::new(directory.path());
    let root = &host.root;
    let archive = archive_from_files(&[(
        "keytao.schema.yaml".into(),
        b"schema: {schema_id: keytao}\n".to_vec(),
    )])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v1"),
        "official",
        None,
        &archive,
        root,
    )
    .unwrap();
    let data = root.join("runtime/keytao/keytao.userdb");
    fs::create_dir_all(&data).unwrap();
    fs::write(data.join("words"), b"learned content").unwrap();
    fs::write(
        root.join(RuntimeDirs::MIGRATION_MARKER),
        br#"{"version":1,"runtime_package":"keytao"}"#,
    )
    .unwrap();
    assert_eq!(
        RuntimeDirs::active_package_key(root).as_deref(),
        Some("keytao")
    );
    (directory, host)
}

const SYNC_SNAPSHOT: &str = "sync/device/keytao.userdb.txt";

fn write_sync_snapshot(runtime: &Path) -> PathBuf {
    let snapshot = runtime.join(SYNC_SNAPSHOT);
    fs::create_dir_all(snapshot.parent().unwrap()).unwrap();
    fs::write(&snapshot, b"sync snapshot").unwrap();
    snapshot
}

#[test]
fn uninstall_closes_the_runtime_lease_before_moving_the_directory() {
    let (_directory, host) = fixture();
    let root = &host.root;
    let runtime = root.join("runtime/keytao");
    let store = PackageStore::new(&host.core);
    with_uninstall_lock(root, "keytao", true, || {
        uninstall_runtime_with(
            &host.core,
            root,
            "keytao",
            || store.remove("keytao").map_err(|error| error.to_string()),
            true,
            |source, destination| {
                assert!(crate::deploy::isolated_plan_lock(root).is_err());
                let lease = crate::runtime_materialize::lock_runtime(source, false)
                    .map_err(|_| std::io::Error::from_raw_os_error(5))?;
                drop(lease);
                crate::package_fs::rename(source, destination)
            },
        )
    })
    .unwrap();
    assert!(!runtime.exists());
    assert!(!store.package_path("keytao").exists());
    assert_eq!(
        fs::read(root.join("migrations/uninstalled/keytao/keytao.userdb/words")).unwrap(),
        b"learned content"
    );
}

#[test]
fn uninstall_preserves_a_locked_runtime_and_unregisters_the_scheme() {
    let (_directory, host) = fixture();
    let root = &host.root;
    let store = PackageStore::new(&host.core);
    let runtime = root.join("runtime/keytao");
    write_sync_snapshot(&runtime);
    fs::create_dir(runtime.join("build")).unwrap();
    fs::write(runtime.join("build/stale.bin"), b"stale build").unwrap();
    with_uninstall_lock(root, "keytao", true, || {
        uninstall_runtime_with(
            &host.core,
            root,
            "keytao",
            || store.remove("keytao").map_err(|error| error.to_string()),
            true,
            |_, _| Err(std::io::Error::from_raw_os_error(5)),
        )
    })
    .unwrap();
    assert!(!host.core.state().installed_packages.contains_key("keytao"));
    assert!(RuntimeDirs::active_package_key(root).is_none());
    assert!(!store.package_path("keytao").exists());
    assert_eq!(fs::read(runtime.join("keytao.userdb/words")).unwrap(), b"learned content");
    assert_eq!(fs::read(runtime.join(SYNC_SNAPSHOT)).unwrap(), b"sync snapshot");
    let backup = root.join("migrations/uninstalled/keytao");
    assert_eq!(pending_uninstall_backup(root, "keytao").unwrap(), Some(backup.clone()));
    crate::package_orphans::prune_orphan_runtime_builds(&host.core, root).unwrap();
    assert!(!runtime.exists());
    assert!(!backup.join("build").exists());
    assert!(!backup.join(RuntimeDirs::UNINSTALL_PENDING).exists());
    assert_eq!(fs::read(backup.join("keytao.userdb/words")).unwrap(), b"learned content");
    assert_eq!(fs::read(backup.join(SYNC_SNAPSHOT)).unwrap(), b"sync snapshot");
}

#[test]
fn deferred_uninstall_rolls_back_when_unregistering_fails() {
    let (_directory, host) = fixture();
    let root = &host.root;
    let result = with_uninstall_lock(root, "keytao", true, || {
        uninstall_runtime_with(
            &host.core,
            root,
            "keytao",
            || Err("unregister failed".into()),
            true,
            |_, _| Err(std::io::Error::from_raw_os_error(5)),
        )
    });
    assert_eq!(result.unwrap_err(), "unregister failed");
    assert!(pending_uninstall_backup(root, "keytao").unwrap().is_none());
    assert_eq!(RuntimeDirs::active_package_key(root).as_deref(), Some("keytao"));
    assert!(host.core.state().installed_packages.contains_key("keytao"));
    assert_eq!(fs::read(root.join("runtime/keytao/keytao.userdb/words")).unwrap(), b"learned content");
}

#[test]
fn reinstall_respects_the_origin_of_a_deferred_local_runtime() {
    let (_directory, host) = fixture();
    let root = &host.root;
    let original = root.join("first/example");
    let different = root.join("second/example");
    for source in [&original, &different] {
        fs::create_dir_all(source).unwrap();
        fs::write(source.join("example.schema.yaml"), b"schema: {schema_id: example}").unwrap();
    }
    let import = |source: &Path| local_import::import_local_scheme(&host.core, source, "Example", None).unwrap();
    let key = import(&original);
    let store = PackageStore::new(&host.core);
    let runtime = root.join("runtime").join(&key);
    let learned = runtime.join("example.userdb/words");
    fs::create_dir_all(learned.parent().unwrap()).unwrap();
    fs::write(&learned, b"original words").unwrap();
    let uninstall = || with_uninstall_lock(root, &key, false, || {
        uninstall_runtime_with(
            &host.core,
            root,
            &key,
            || store.remove(&key).map_err(|error| error.to_string()),
            true,
            |_, _| Err(std::io::Error::from_raw_os_error(32)),
        )
    }).unwrap();

    uninstall();
    assert_eq!(import(&original), key);
    assert!(RuntimeDirs::for_package_in_store(root, root, &host.core.env().data_dir, &key).is_none());
    restore_uninstalled_runtime(&host.core, root, &key).unwrap();
    assert!(RuntimeDirs::for_package_in_store(root, root, &host.core.env().data_dir, &key).is_some());
    assert_eq!(fs::read(&learned).unwrap(), b"original words");

    uninstall();
    let backup = pending_uninstall_backup(root, &key).unwrap().unwrap();
    assert_eq!(import(&different), key);
    restore_uninstalled_runtime(&host.core, root, &key).unwrap();
    assert!(!runtime.exists());
    assert_eq!(fs::read(backup.join("example.userdb/words")).unwrap(), b"original words");
}

#[tokio::test]
async fn removing_last_active_package_clears_marker_fallback_and_backs_up_learning_cleanly() {
    let (_directory, host) = fixture();
    let runtime = host.root.join("runtime/keytao");
    write_sync_snapshot(&runtime);
    let archive = archive_from_files(&[
        ("keytao.schema.yaml".into(), b"schema: {schema_id: keytao, name: Updated}\nengine: {translators: [table_translator]}\ntranslator: {dictionary: keytao}\n".to_vec()),
        ("keytao.dict.yaml".into(), "---\nname: keytao\nversion: '2'\n...\n过时\tgs\n".as_bytes().to_vec()),
    ]).unwrap();
    let edits = runtime.join(".keytao-dictionary/keytao/remove.txt");
    fs::create_dir_all(edits.parent().unwrap()).unwrap();
    fs::write(&edits, "过时\tgs\n").unwrap();
    let user_words = runtime.join("keytao.user.dict.yaml");
    let words = "---\nname: keytao.user\nversion: '1'\n...\n自造词\tzzci\n";
    fs::write(&user_words, words).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&runtime, fs::Permissions::from_mode(0o555)).unwrap();
    }
    let paths = remove_scheme_package(&host.core, "keytao", &host)
        .await
        .unwrap();
    assert!(paths.is_empty());
    assert!(!runtime.exists());
    assert!(RuntimeDirs::active_package_key(&host.root).is_none());
    assert!(RuntimeDirs::migration_complete(&host.root));
    assert!(keytao_core::ReloadStamp::path(&host.root).is_file());
    assert!(
        !PackageStore::new(&host.core)
            .package_path("keytao")
            .exists()
    );
    assert!(host.core.state().installed_packages.is_empty());
    remove_scheme_package(&host.core, "keytao", &host).await.unwrap();
    store_cloud_archive(&host.core, "keytao", Some("v2"), "official", None, &archive, &host.root).unwrap();
    materialize(&host, "keytao");
    assert_eq!(fs::read(runtime.join(SYNC_SNAPSHOT)).unwrap(), b"sync snapshot");
    assert_eq!(fs::read(runtime.join("keytao.userdb/words")).unwrap(), b"learned content");
    assert_eq!(fs::read_to_string(edits).unwrap(), "过时\tgs\n");
    assert_eq!(fs::read_to_string(user_words).unwrap(), words);
}

fn materialize(host: &AddonHost, key: &str) {
    host.write_bundled_keytao();
    let shared = crate::deploy::deploy_shared_data_dir(&host.core, &host.root);
    crate::runtime_materialize::materialize_installed_package(&host.core, &host.root, &shared, key).unwrap();
}

#[tokio::test]
async fn removing_an_active_git_scheme_when_the_replacement_fails_keeps_user_data() {
    let (_directory, host) = fixture();
    let source = host.root.join("git-source");
    fs::create_dir(&source).unwrap();
    fs::write(source.join("demo.schema.yaml"), b"schema: {schema_id: demo, name: Demo}\n").unwrap();
    let git = GitSchemeConfig {
        repo_url: "https://github.com/example/rime-demo".into(),
        mode: GitSchemeMode::Branch,
        branch: Some("main".into()),
        asset_name: None,
        schema_id: None,
    };
    let import = || {
        local_import::import_local_scheme_with(
            &host.core,
            &source,
            "Demo",
            None,
            local_import::LocalImportOptions {
                slug_hint: Some("rime-demo"),
                origin: Some(&git.repo_url),
                git: Some(git.clone()),
                ..Default::default()
            },
        )
        .unwrap()
    };
    let key = import();
    materialize(&host, &key);
    let runtime = host.root.join("runtime").join(&key);
    write_sync_snapshot(&runtime);
    fs::write(
        host.root.join(RuntimeDirs::MIGRATION_MARKER),
        serde_json::to_vec(&serde_json::json!({"version": 1, "runtime_package": key})).unwrap(),
    )
    .unwrap();
    assert_eq!(
        RuntimeDirs::active_package_key(&host.root).as_deref(),
        Some(key.as_str())
    );
    host.fail_deploys.store(1, std::sync::atomic::Ordering::SeqCst);

    remove_scheme_package(&host.core, &key, &host).await.unwrap();

    assert!(RuntimeDirs::active_package_key(&host.root).is_none());
    assert!(!host.core.state().installed_packages.contains_key(&key));
    assert!(host.core.state().installed_packages.contains_key("keytao"));
    assert!(!runtime.exists());
    assert_eq!(import(), key);
    materialize(&host, &key);
    assert_eq!(fs::read(runtime.join(SYNC_SNAPSHOT)).unwrap(), b"sync snapshot");
}

#[tokio::test]
async fn removal_rejects_a_busy_deploy_or_unwritable_state_without_deactivating_the_package() {
    let (_directory, host) = fixture();
    let check = || {
        assert_eq!(RuntimeDirs::active_package_key(&host.root).as_deref(), Some("keytao"));
        assert!(PackageStore::new(&host.core).package_path("keytao").is_dir());
        assert!(host.core.state().installed_packages.contains_key("keytao"));
        assert_eq!(fs::read(host.root.join("runtime/keytao/keytao.userdb/words")).unwrap(), b"learned content");
    };
    let plan = crate::deploy::isolated_plan_lock(&host.root).unwrap();
    assert!(remove_scheme_package(&host.core, "keytao", &host).await.is_err());
    check();
    drop(plan);
    let state = host.core.env().data_dir.join("app-state.json");
    fs::rename(&state, state.with_extension("saved")).unwrap();
    fs::create_dir(&state).unwrap();
    assert!(remove_scheme_package(&host.core, "keytao", &host).await.is_err());
    check();
}

#[cfg(unix)]
#[test]
fn runtime_archive_rolls_back_failed_removal_and_does_not_follow_links() {
    let (directory, host) = fixture();
    let runtime = host.root.join("runtime/keytao");
    let external = directory.path().join("source");
    fs::create_dir_all(&external).unwrap();
    fs::write(external.join("contents"), b"original").unwrap();
    std::os::unix::fs::symlink(&external, runtime.join("build")).unwrap();
    std::os::unix::fs::symlink(&external, runtime.join("external")).unwrap();
    assert!(uninstall_runtime(&host.core, &host.root, "keytao", || Err("failure".into())).is_err());
    assert!(runtime.join("build").is_symlink());
    assert_eq!(fs::read(runtime.join("keytao.userdb/words")).unwrap(), b"learned content");

    uninstall_runtime(&host.core, &host.root, "keytao", || Ok(())).unwrap();
    assert!(!runtime.exists());
    restore_uninstalled_runtime(&host.core, &host.root, "keytao").unwrap();
    assert!(!runtime.join("build").is_symlink());
    assert!(runtime.join("external").is_symlink());
    assert_eq!(fs::read(external.join("contents")).unwrap(), b"original");
}

#[cfg(target_os = "macos")]
#[tokio::test]
#[ignore = "requires bundled ime-jd engine"]
async fn removing_active_ime_jd_packages_skips_unconverted_fallbacks() {
    let (_directory, host) = fixture();
    let root = &host.root;
    for key in ["txjx", "xmjd"] {
        let archive = archive_from_files(&[(
            format!("{key}.schema.yaml"),
            format!("schema: {{schema_id: {key}}}\n").into_bytes(),
        )])
        .unwrap();
        store_cloud_archive(
            &host.core,
            key,
            Some("v1"),
            "official",
            None,
            &archive,
            root,
        )
        .unwrap();
    }
    let library = keytao_core::libjd::bundled_engine_library().unwrap();
    let dictionary =
        keytao_core::libjd::dictionary_directory(&host.core.env().data_dir, "xmjd").unwrap();
    fs::create_dir_all(&dictionary).unwrap();
    unsafe {
        keytao_core::jd_backend::JdBackend::build_dictionary(
            &library,
            "测试词\ta\n".as_bytes(),
            &dictionary.join("dictionary.bin"),
        )
        .unwrap();
    }
    fs::write(
        dictionary.join("schema.json"),
        br#"{"id":"xmjd","name":"Fixture"}"#,
    )
    .unwrap();
    fs::write(
        root.join(keytao_core::english_mode::SETTINGS_FILE),
        br#"{"engine":"libjd_engine","engines":{"keytao":"libjd_engine","xmjd":"libjd_engine"}}"#,
    )
    .unwrap();

    remove_scheme_package(&host.core, "keytao", &host)
        .await
        .unwrap();
    assert_eq!(
        RuntimeDirs::active_package_key(root).as_deref(),
        Some("xmjd")
    );

    remove_scheme_package(&host.core, "xmjd", &host)
        .await
        .unwrap();
    assert!(RuntimeDirs::active_package_key(root).is_none());
    assert!(host.core.state().installed_packages.contains_key("txjx"));
}

#[tokio::test]
async fn removing_local_scheme_restores_edits_only_for_its_original_import() {
    let (_directory, host) = fixture();
    let source = host.root.join("local-source");
    fs::create_dir_all(&source).unwrap();
    fs::write(
        source.join("my_local.schema.yaml"),
        "schema:\n  schema_id: my_local\n  name: 本地测试\n",
    )
    .unwrap();
    let local_key = import_local_scheme(&host.core, &source, "本地测试", None).unwrap();
    let local_runtime = host.root.join("runtime").join(&local_key);
    fs::create_dir_all(&local_runtime).unwrap();
    fs::write(local_runtime.join("my_local.custom.yaml"), b"modified: true\n").unwrap();

    let paths = remove_scheme_package(&host.core, &local_key, &host)
        .await
        .unwrap();
    assert!(paths.is_empty());
    assert!(!local_runtime.exists());
    assert!(source.join("my_local.schema.yaml").is_file());
    let other = host.root.join("other/local-source");
    fs::create_dir_all(&other).unwrap();
    fs::copy(source.join("my_local.schema.yaml"), other.join("my_local.schema.yaml")).unwrap();
    assert_eq!(import_local_scheme(&host.core, &other, "Other", None).unwrap(), local_key);
    materialize(&host, &local_key);
    assert!(!local_runtime.join("my_local.custom.yaml").exists());
    remove_scheme_package(&host.core, &local_key, &host).await.unwrap();
    assert_eq!(import_local_scheme(&host.core, &source, "Original", None).unwrap(), local_key);
    materialize(&host, &local_key);
    assert_eq!(fs::read(local_runtime.join("my_local.custom.yaml")).unwrap(), b"modified: true\n");
}

#[tokio::test]
async fn reimport_generation_after_uninstall_restores_source_and_backs_up_edit() {
    assert_reinstall_resets_shipped_edit(false).await;
}

#[tokio::test]
async fn reimport_generation_after_pending_uninstall_restores_source_and_backs_up_edit() {
    assert_reinstall_resets_shipped_edit(true).await;
}

async fn assert_reinstall_resets_shipped_edit(deferred: bool) {
    let (_directory, host) = fixture();
    let root = &host.root;
    let source = root.join("local-source");
    let schema = "example.schema.yaml";
    let original = b"schema: {schema_id: example, name: Original}\n";
    let edit = b"schema: {schema_id: example, name: Edited}\n";
    fs::create_dir(&source).unwrap();
    fs::write(source.join(schema), original).unwrap();
    let import = || import_local_scheme(&host.core, &source, "Example", None).unwrap();
    let key = import();
    materialize(&host, &key);
    let runtime = root.join("runtime").join(&key);
    fs::write(runtime.join(schema), edit).unwrap();

    if deferred {
        with_uninstall_lock(root, &key, false, || {
            uninstall_runtime_with(
                &host.core,
                root,
                &key,
                || {
                    PackageStore::new(&host.core)
                        .remove(&key)
                        .map_err(|error| error.to_string())
                },
                true,
                |_, _| Err(std::io::Error::from_raw_os_error(32)),
            )
        })
        .unwrap();
        assert!(pending_uninstall_backup(root, &key).unwrap().is_some());
        assert_eq!(fs::read(runtime.join(schema)).unwrap(), edit);
    } else {
        remove_scheme_package(&host.core, &key, &host)
            .await
            .unwrap();
        assert!(!runtime.exists());
    }
    assert_eq!(import(), key);
    materialize(&host, &key);
    assert_eq!(fs::read(runtime.join(schema)).unwrap(), original);
    assert!(pending_uninstall_backup(root, &key).unwrap().is_none());
    let backups: Vec<_> = fs::read_dir(root.join("migrations"))
        .unwrap()
        .map(|entry| entry.unwrap())
        .filter(|entry| {
            entry
                .file_name()
                .to_string_lossy()
                .starts_with(&format!("removed-{key}-"))
        })
        .collect();
    assert_eq!(backups.len(), 1);
    assert_eq!(fs::read(backups[0].path().join(schema)).unwrap(), edit);
}

#[tokio::test]
async fn mobile_picker_reinstalls_restore_edits_across_temporary_directories() {
    for (platform, zip) in [(crate::Platform::Android, false), (crate::Platform::Ios, true)] {
        let directory = tempfile::tempdir().unwrap();
        let host = AddonHost::for_platform(directory.path(), platform);
        let schema = b"schema: {schema_id: fixture, name: Fixture}\n";
        let stage = |id| {
            let parent = directory.path().join("cache").join(format!("local-scheme-{id}"));
            fs::create_dir_all(&parent).unwrap();
            if zip {
                let source = parent.join("example.zip");
                let bytes = archive_from_files(&[("fixture.schema.yaml".into(), schema.to_vec())]).unwrap();
                fs::write(&source, bytes).unwrap();
                source
            } else {
                let source = parent.join("example");
                fs::create_dir(&source).unwrap();
                fs::write(source.join("fixture.schema.yaml"), schema).unwrap();
                source
            }
        };
        let first = stage("c2e85ed3-6ae8-4399-bf7d-fd5ef7437789");
        let key = import_local_scheme(&host.core, &first, "Example", None).unwrap();
        materialize(&host, &key);
        let runtime = host.root.join("runtime").join(&key);
        let user = runtime.join("fixture.custom.yaml");
        fs::write(&user, b"modified: true\n").unwrap();
        remove_scheme_package(&host.core, &key, &host).await.unwrap();
        assert!(!runtime.exists());

        let second = stage("CB60CF37-059A-4583-8B5E-07ABDE3ACCC0");
        assert_eq!(import_local_scheme(&host.core, &second, "Example", None).unwrap(), key);
        materialize(&host, &key);
        assert_eq!(fs::read(user).unwrap(), b"modified: true\n");
    }
}

#[tokio::test]
async fn removing_local_scheme_with_malformed_installation_keeps_sync() {
    let (_directory, host) = fixture();
    let source = host.root.join("local-source");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("fixture.schema.yaml"),
        b"schema: {schema_id: fixture, name: Fixture}\n",
    )
    .unwrap();
    let key = import_local_scheme(&host.core, &source, "Fixture", None).unwrap();
    let runtime = host.root.join("runtime").join(&key);
    write_sync_snapshot(&runtime);
    fs::write(runtime.join("installation.yaml"), b"sync_dir: [\n").unwrap();
    let custom = runtime.join("fixture.custom.yaml");
    fs::write(&custom, b"modified: true\n").unwrap();

    remove_scheme_package(&host.core, &key, &host)
        .await
        .unwrap();
    assert!(!runtime.exists());
    assert!(!PackageStore::new(&host.core).package_path(&key).exists());
    assert!(!host.core.state().installed_packages.contains_key(&key));
    assert_eq!(import_local_scheme(&host.core, &source, "Fixture", None).unwrap(), key);
    materialize(&host, &key);
    assert_eq!(fs::read(runtime.join(SYNC_SNAPSHOT)).unwrap(), b"sync snapshot");
    assert_eq!(fs::read(custom).unwrap(), b"modified: true\n");
}

#[tokio::test]
async fn repair_download_failure_preserves_installed_and_active_package() {
    let (_directory, host) = fixture();
    let root = &host.root;
    let store = PackageStore::new(&host.core);
    let package = store.package_path("keytao");
    let (original_files, original_meta) = store.read_files("keytao").unwrap();
    host.core
        .update_state(|state| state.active_scheme = Some("keytao".into()))
        .unwrap();
    let original_state = host.core.state();
    let original_active = RuntimeDirs::active_package_key(root);
    let runtime_words = root.join("runtime/keytao/keytao.userdb/words");
    let projected = root.join("scheme-packages/cloud/keytao");
    fs::create_dir_all(&projected).unwrap();
    let projected_file = projected.join("last-good");
    fs::write(&projected_file, b"last projected source").unwrap();

    for publish_before_error in [false, true] {
        let error = repair_package_for_redeploy_with(
            &host.core,
            root,
            "keytao",
            RepairMode::BackUpRuntime,
            async |core, root, key| {
                if publish_before_error {
                    let archive = archive_from_files(&original_files)?;
                    store_cloud_archive(core, &key, Some("v2"), "official", None, &archive, root)?;
                }
                Err(CoreError::Other("fixture download failed".into()))
            },
        )
        .await
        .unwrap_err();

        assert!(error.to_string().contains("fixture download failed"));
        assert!(package.is_dir(), "the original package directory disappeared");
        let (files, meta) = store.read_files("keytao").unwrap();
        assert_eq!(files, original_files);
        assert_eq!(meta.zip_sha256, original_meta.zip_sha256);
        assert_eq!(meta.version, original_meta.version);
        let state = host.core.state();
        assert_eq!(state.installed_packages, original_state.installed_packages);
        assert_eq!(state.active_scheme, original_state.active_scheme);
        assert_eq!(RuntimeDirs::active_package_key(root), original_active);
        assert_eq!(fs::read(&runtime_words).unwrap(), b"learned content");
        assert_eq!(fs::read(&projected_file).unwrap(), b"last projected source");
        assert!(!root.join("migrations").exists());
    }
}

#[tokio::test]
async fn repair_package_backs_up_cloud_files() {
    let (_directory, host) = fixture();
    let runtime = host.root.join("runtime/keytao");
    let snapshot = write_sync_snapshot(&runtime);
    fs::write(runtime.join("keytao.custom.yaml"), b"corrupted: [\n").unwrap();

    let clean_archive = archive_from_files(&[(
        "keytao.schema.yaml".into(),
        b"schema: {schema_id: keytao, name: Clean}\n".to_vec(),
    )])
    .unwrap();
    let backup = repair_package_for_redeploy_with(
        &host.core,
        &host.root,
        "keytao",
        RepairMode::BackUpRuntime,
        async |core, root, key| {
            assert_eq!(key, "keytao");
            store_cloud_archive(core, &key, Some("v2"), "official", None, &clean_archive, root)?;
            Ok(())
        },
    )
    .await
    .unwrap()
    .unwrap();
    let backup = Path::new(&backup);
    assert!(backup.is_dir());
    assert_eq!(
        fs::read(backup.join("runtime/keytao/keytao.userdb/words")).unwrap(),
        b"learned content"
    );
    assert_eq!(
        fs::read(backup.join("runtime/keytao/keytao.custom.yaml")).unwrap(),
        b"corrupted: [\n"
    );
    assert!(
        !backup.join("package-store").exists(),
        "unmodified official package store must not stay in repair backup"
    );
    assert!(
        !backup.join("projected").exists(),
        "projected official package copy must not stay in repair backup"
    );
    assert_eq!(fs::read(snapshot).unwrap(), b"sync snapshot");
    assert!(!backup.join("runtime/keytao/sync").exists());
    assert!(!runtime.join("keytao.userdb").exists());
    assert_eq!(host.core.state().installed_packages["keytao"].version.as_deref(), Some("v2"));
    let (stored, meta) = PackageStore::new(&host.core).read_files("keytao").unwrap();
    assert_eq!(meta.version.as_deref(), Some("v2"));
    assert_eq!(stored.len(), 1);
}

#[tokio::test]
async fn repair_error_after_download_restores_previous_package_and_runtime() {
    assert_repair_rolls_back_after_download(true).await;
}

#[tokio::test]
async fn repair_state_save_failure_restores_previous_package_and_active_manifest() {
    assert_repair_rolls_back_after_download(false).await;
}

async fn assert_repair_rolls_back_after_download(corrupt_manifest: bool) {
    let (_directory, host) = fixture();
    let root = &host.root;
    let snapshot = write_sync_snapshot(&root.join("runtime/keytao"));
    let store = PackageStore::new(&host.core);
    let (original_files, original_meta) = store.read_files("keytao").unwrap();
    host.core
        .update_state(|state| {
            state.active_scheme = Some("keytao".into());
            state.scheme_cloud_ids.insert("keytao".into(), "fixture-id".into());
        })
        .unwrap();
    let original_state = host.core.state();
    let state_path = host.core.env().data_dir.join("app-state.json");
    let persisted_state = fs::read(&state_path).unwrap();
    let saved_state_path = state_path.with_extension("json.fixture");
    let archive = archive_from_files(&[(
        "keytao.schema.yaml".into(),
        b"schema: {schema_id: keytao, name: Fresh}\n".to_vec(),
    )])
    .unwrap();
    let projected = root.join("scheme-packages/cloud/keytao");
    fs::create_dir_all(&projected).unwrap();
    let projected_file = projected.join("last-good");
    fs::write(&projected_file, b"last projected source").unwrap();
    let active_manifest = root.join("scheme-packages/active-manifest.json");
    let (manifest_contents, expected_error): (&[u8], _) = if corrupt_manifest {
        (b"{", "EOF".into())
    } else {
        fs::rename(&state_path, &saved_state_path).unwrap();
        fs::create_dir(&state_path).unwrap();
        let error = host.core.update_state(|state| state.active_scheme = None).unwrap_err();
        (br#"{"active_package":"keytao","runtime_migration_version":1}"#, error.to_string())
    };
    fs::write(&active_manifest, manifest_contents).unwrap();

    let error = repair_package_for_redeploy_with(
        &host.core,
        root,
        "keytao",
        RepairMode::BackUpRuntime,
        async |core, root, key| {
            store_cloud_archive(core, &key, Some("v2"), "official", None, &archive, root)?;
            Ok(())
        },
    )
    .await
    .unwrap_err();
    assert!(error.to_string().contains(&expected_error), "{error}");
    assert_eq!(
        fs::read(root.join("runtime/keytao/keytao.userdb/words")).unwrap(),
        b"learned content"
    );
    assert_eq!(fs::read(snapshot).unwrap(), b"sync snapshot");
    assert_eq!(fs::read(projected_file).unwrap(), b"last projected source");
    let (files, meta) = store.read_files("keytao").unwrap();
    assert_eq!(files, original_files);
    assert_eq!(meta.zip_sha256, original_meta.zip_sha256);
    assert_eq!(meta.version, original_meta.version);
    let state = host.core.state();
    assert_eq!(state.installed_packages, original_state.installed_packages);
    assert_eq!(state.active_scheme, original_state.active_scheme);
    assert_eq!(state.scheme_cloud_ids, original_state.scheme_cloud_ids);
    if !corrupt_manifest {
        fs::remove_dir(&state_path).unwrap();
        fs::rename(saved_state_path, &state_path).unwrap();
    }
    assert_eq!(fs::read(state_path).unwrap(), persisted_state);
    assert_eq!(fs::read(active_manifest).unwrap(), manifest_contents);
    let migrations = root.join("migrations");
    assert!(!migrations.exists() || fs::read_dir(migrations).unwrap().next().is_none());
}

#[test]
fn repair_cross_filesystem_backup_keeps_original_for_rollback() {
    let directory = tempfile::tempdir().unwrap();
    let source = directory.path().join("store/keytao");
    let backup = directory.path().join("migrations/repair/package-store/keytao");
    let relative = "files/keytao.schema.yaml";
    fs::create_dir_all(source.join("files")).unwrap();
    fs::write(source.join(relative), b"original package").unwrap();

    let moved = backup_repair_path(source.clone(), &backup, |from, to| {
        assert_eq!(from, source);
        assert_eq!(to, backup);
        Err(std::io::ErrorKind::CrossesDevices.into())
    })
    .unwrap();

    assert!(!source.exists());
    assert_eq!(fs::read(backup.join(relative)).unwrap(), b"original package");
    fs::write(backup.join(relative), b"changed backup").unwrap();
    moved.restore().unwrap();
    assert_eq!(fs::read(source.join(relative)).unwrap(), b"original package");
}

#[cfg(unix)]
#[tokio::test]
async fn repair_removes_only_stale_staging_directories() {
    let (_directory, host) = fixture();
    let cache = host.root.join("cache");
    let stale = cache.join(".repair-stale");
    let recent = cache.join(".repair-recent");
    let in_use = cache.join(".repair-in-use");
    let unrelated = cache.join("unrelated");
    let symlink = cache.join(".repair-link");
    let regular = cache.join(".repair-file");
    for path in [&stale, &recent, &in_use, &unrelated] {
        fs::create_dir_all(path).unwrap();
        fs::write(path.join("contents"), b"fixture").unwrap();
    }
    fs::write(stale.join("lease"), b"").unwrap();
    let lease = fs::File::create(in_use.join("lease")).unwrap();
    keytao_core::lock_file(&lease, false).unwrap();
    fs::write(&regular, b"fixture").unwrap();
    std::os::unix::fs::symlink(&unrelated, &symlink).unwrap();
    for path in [&stale, &in_use, &unrelated, &regular] {
        fs::File::open(path)
            .unwrap()
            .set_times(fs::FileTimes::new().set_modified(std::time::UNIX_EPOCH))
            .unwrap();
    }

    let error = repair_package_for_redeploy_with(
        &host.core,
        &host.root,
        "keytao",
        RepairMode::BackUpRuntime,
        async |_, _, _| {
            assert!(!stale.exists());
            Err(CoreError::Other("fixture download failed".into()))
        },
    )
    .await
    .unwrap_err();

    assert!(error.to_string().contains("fixture download failed"));
    for path in [&recent, &in_use, &unrelated, &symlink] {
        assert_eq!(fs::read(path.join("contents")).unwrap(), b"fixture");
    }
    assert_eq!(fs::read(regular).unwrap(), b"fixture");
    drop(lease);
}

#[tokio::test]
async fn automatic_cloud_repair_leaves_active_runtime_in_place() {
    let (_directory, host) = fixture();
    let learned = host.root.join("runtime/keytao/keytao.userdb/words");
    let archive = archive_from_files(&[(
        "keytao.schema.yaml".into(),
        b"schema: {schema_id: keytao}\n".to_vec(),
    )])
    .unwrap();
    store_cloud_archive_reader(
        &host.core,
        "keytao",
        Some("v1"),
        "official",
        None,
        std::io::Cursor::new(&archive),
        &host.root,
        None,
    )
    .unwrap();
    materialize(&host, "keytao");
    let schema = host.root.join("runtime/keytao/keytao.schema.yaml");
    let edit = b"schema: {schema_id: keytao, name: User edit}\n";
    fs::write(&schema, edit).unwrap();
    let store = PackageStore::new(&host.core);
    let generation = || {
        serde_json::from_slice::<serde_json::Value>(&store.read_metadata_bytes("keytao").unwrap())
            .unwrap()["import_id"]
            .clone()
    };
    let previous_generation = generation();
    let backup = repair_package_for_redeploy_with(
        &host.core,
        &host.root,
        "keytao",
        RepairMode::SourceOnly,
        async |core, root, key| {
            assert_eq!(RuntimeDirs::active_package_key(root).as_deref(), Some("keytao"));
            assert_eq!(fs::read(&learned).unwrap(), b"learned content");
            let archive = archive_from_files(&[(
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao, name: Updated}\n".to_vec(),
            )])?;
            store_cloud_archive_reader(
                core,
                &key,
                Some("v2"),
                "official",
                None,
                std::io::Cursor::new(&archive),
                root,
                None,
            )?;
            Ok(())
        },
    )
    .await
    .unwrap();
    assert!(backup.is_none());
    assert_eq!(RuntimeDirs::active_package_key(&host.root).as_deref(), Some("keytao"));
    assert_eq!(fs::read(&learned).unwrap(), b"learned content");
    let (_, meta) = PackageStore::new(&host.core).read_files("keytao").unwrap();
    assert_eq!(meta.version.as_deref(), Some("v2"));
    assert_eq!(generation(), previous_generation);
    materialize(&host, "keytao");
    assert_eq!(fs::read(&schema).unwrap(), edit);
}

#[tokio::test]
async fn local_git_repair_preserves_live_runtime_on_download_success_and_failure() {
    for download_succeeds in [false, true] {
        let (directory, host) = fixture();
        let source = directory.path().join("git-source");
        fs::create_dir(&source).unwrap();
        let schema = source.join("fixture.schema.yaml");
        fs::write(&schema, b"schema: {schema_id: fixture, name: Original}\n").unwrap();
        let key = local_import::import_local_scheme_with(
            &host.core,
            &source,
            "Fixture",
            None,
            local_import::LocalImportOptions {
                version_override: Some("v1"),
                git: Some(GitSchemeConfig {
                    repo_url: "https://example.com/fixture.zip".into(),
                    mode: GitSchemeMode::Release,
                    branch: None,
                    asset_name: None,
                    schema_id: None,
                }),
                ..Default::default()
            },
        )
        .unwrap();
        fs::write(
            host.root.join(RuntimeDirs::MIGRATION_MARKER),
            serde_json::to_vec(&serde_json::json!({"version": 1, "runtime_package": key})).unwrap(),
        )
        .unwrap();
        let runtime = host.root.join("runtime").join(&key);
        materialize(&host, &key);
        let runtime_schema = runtime.join("fixture.schema.yaml");
        let edit = b"schema: {schema_id: fixture, name: User edit}\n";
        fs::write(&runtime_schema, edit).unwrap();
        let store = PackageStore::new(&host.core);
        let generation = || {
            serde_json::from_slice::<serde_json::Value>(&store.read_metadata_bytes(&key).unwrap())
                .unwrap()["import_id"]
                .clone()
        };
        let previous_generation = generation();
        let projected = host.root.join("scheme-packages/local").join(&key);
        let existing = [
            (runtime.join("build/default.yaml"), "last good build"),
            (runtime.join("fixture.userdb/words"), "learned content"),
            (runtime.join("fixture.user.dict.yaml"), "user words"),
            (runtime.join("custom_phrase.txt"), "user phrases"),
            (runtime.join("lua/stats.txt"), "live stats"),
            (projected.join("files/fixture.schema.yaml"), "last projected source"),
        ];
        for (path, contents) in &existing {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, contents).unwrap();
        }

        let result = repair_package_for_redeploy_with(
            &host.core,
            &host.root,
            &key,
            RepairMode::SourceOnly,
            async |core, _, key| {
                if !download_succeeds {
                    return Err(CoreError::Other("fixture download failed".into()));
                }
                fs::write(&schema, b"schema: {schema_id: fixture, name: Updated}\n")?;
                local_import::import_local_scheme_with(
                    core,
                    &source,
                    "Fixture",
                    Some(&key),
                    local_import::LocalImportOptions {
                        version_override: Some("v2"),
                        ..Default::default()
                    },
                )?;
                Ok(())
            },
        )
        .await;

        assert_eq!(result.is_ok(), download_succeeds);
        assert_eq!(RuntimeDirs::active_package_key(&host.root).as_deref(), Some(key.as_str()));
        for (path, contents) in existing {
            assert_eq!(fs::read_to_string(path).unwrap(), contents);
        }
        let (_, meta) = PackageStore::new(&host.core).read_files(&key).unwrap();
        assert_eq!(meta.version.as_deref(), Some(if download_succeeds { "v2" } else { "v1" }));
        assert_eq!(generation(), previous_generation);
        materialize(&host, &key);
        assert_eq!(fs::read(&runtime_schema).unwrap(), edit);
    }
}

#[tokio::test]
async fn failed_replacement_leaves_active_package_and_learning_available() {
    let (_directory, host) = fixture();
    let root = host.user_root().unwrap();
    let archive = archive_from_files(&[(
        "xmjd6.schema.yaml".into(),
        b"schema: {schema_id: xmjd6}\n".to_vec(),
    )])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "xmjd",
        Some("v1"),
        "official",
        None,
        &archive,
        &root,
    )
    .unwrap();

    host.fail_deploys
        .store(1, std::sync::atomic::Ordering::SeqCst);
    assert!(
        remove_scheme_package(&host.core, "keytao", &host)
            .await
            .is_err()
    );
    assert_eq!(
        RuntimeDirs::active_package_key(&root).as_deref(),
        Some("keytao")
    );
    assert!(
        PackageStore::new(&host.core)
            .package_path("keytao")
            .exists()
    );
    assert!(host.core.state().installed_packages.contains_key("keytao"));
    assert_eq!(
        fs::read(root.join("runtime/keytao/keytao.userdb/words")).unwrap(),
        b"learned content"
    );
    assert!(
        !root.join(".keytao-library-usage.json").exists(),
        "failed removal must not record library usage"
    );
}

#[tokio::test]
async fn removal_records_library_usage_entry_and_tolerates_broken_usage_file() {
    let (_directory, host) = fixture();
    let root = host.user_root().unwrap();
    let usage_path = root.join(".keytao-library-usage.json");
    let archive = archive_from_files(&[(
        "xmjd6.schema.yaml".into(),
        b"schema: {schema_id: xmjd6}\n".to_vec(),
    )])
    .unwrap();
    for key in ["xmjd-feiding", "txjx", "local-rime-wubi86"] {
        store_cloud_archive(
            &host.core,
            key,
            Some("v1"),
            "official",
            None,
            &archive,
            &root,
        )
        .unwrap();
    }
    fs::write(
        &usage_path,
        serde_json::json!({"schemes": {"txjx": 4}, "models": {}}).to_string(),
    )
    .unwrap();

    // Never-used package gets count 0; previously-used package preserves its count.
    remove_scheme_package(&host.core, "xmjd-feiding", &host)
        .await
        .unwrap();
    remove_scheme_package(&host.core, "txjx", &host)
        .await
        .unwrap();
    remove_scheme_package(&host.core, "local-rime-wubi86", &host)
        .await
        .unwrap();

    let usage: serde_json::Value =
        serde_json::from_slice(&fs::read(&usage_path).unwrap()).unwrap();
    assert_eq!(usage["schemes"]["xmjd-feiding"], serde_json::json!(0));
    assert_eq!(usage["schemes"]["txjx"], serde_json::json!(4));
    assert_eq!(usage["schemes"]["local-rime-wubi86"], serde_json::json!(0));

    // A broken usage file must never prevent removal from succeeding.
    fs::write(&usage_path, b"{not-json").unwrap();
    remove_scheme_package(&host.core, "keytao", &host)
        .await
        .unwrap();
    assert!(!host.core.state().installed_packages.contains_key("keytao"));
}
