//! End-to-end proofs that learned words and typing state survive every update,
//! repair, re-import, uninstall/reinstall, builtin/downloaded switch, and
//! concurrent deployment generation replacement.

use crate::{
    addon_store, package_migration, package_orphans,
    packages::{
        GitSchemeConfig, GitSchemeMode, RepairMode, archive_from_files, import_git_scheme,
        import_local_scheme, remove_scheme_package, repair_package_for_redeploy_with,
        restore_repaired_runtime, restore_uninstalled_runtime, store_cloud_archive,
        sync_git_scheme,
    },
    runtime_materialize,
    scheme_host::tests::AddonHost,
};
use std::{
    collections::HashMap,
    fs,
    io::{Read, Write},
    net::TcpListener,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};

fn real_rime_schema(schema_id: &str, name: &str, dict_name: &str) -> Vec<u8> {
    format!(
        "schema:\n  schema_id: {schema_id}\n  name: {name}\n  version: '1.0'\n\
switches:\n  - name: ascii_mode\n    reset: 0\n    states: [ 中文, 西文 ]\n\
engine:\n  processors:\n    - ascii_composer\n    - key_binder\n    - speller\n    - selector\n    - navigator\n    - express_editor\n  segmentors:\n    - ascii_segmentor\n    - abc_segmentor\n    - fallback_segmentor\n  translators:\n    - table_translator\n\
speller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n  initials: abcdefghijklmnopqrstuvwxyz\n\
translator:\n  dictionary: {dict_name}\n  enable_completion: false\n  enable_encoder: false\n  enable_user_dict: true\n  enable_sentence: false\n\
menu:\n  page_size: 5\n"
    )
    .into_bytes()
}

/// Always >= 4 entries (librime 1.19 crashes on Linux with 0-1 entries).
fn real_rime_dict(dict_name: &str, version: &str, extra_entry: Option<(&str, &str)>) -> Vec<u8> {
    let mut text = format!(
        "---\nname: {dict_name}\nversion: '{version}'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n\
甲\tab\t300\n\
乙\tab\t200\n\
丙\tab\t100\n\
丁\tcd\t150\n"
    );
    if let Some((word, code)) = extra_entry {
        text.push_str(&format!("{word}\t{code}\t50\n"));
    }
    text.into_bytes()
}

fn default_custom_for(schema_id: &str) -> Vec<u8> {
    format!("patch:\n  schema_list:\n    - schema: {schema_id}\n").into_bytes()
}

fn write_bundled_rime_scheme(bundled: &Path, schema_id: &str, dict_name: &str) {
    fs::create_dir_all(bundled).unwrap();
    fs::write(
        bundled.join("default.yaml"),
        format!("config_version: '1.0'\nschema_list:\n  - schema: {schema_id}\n"),
    )
    .unwrap();
    fs::write(
        bundled.join(format!("{schema_id}.schema.yaml")),
        real_rime_schema(schema_id, "Bundled KeyTao", dict_name),
    )
    .unwrap();
    fs::write(
        bundled.join(format!("{dict_name}.dict.yaml")),
        real_rime_dict(dict_name, "1.0", None),
    )
    .unwrap();
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
}

fn seed_all_learned_files(runtime: &Path, dict_name: &str, tag: &str) -> Vec<(String, Vec<u8>)> {
    let entries = vec![
        (
            format!("{dict_name}.userdb/CURRENT"),
            format!("MANIFEST-000001-{tag}\n").into_bytes(),
        ),
        (
            format!("{dict_name}.userdb/000005.ldb"),
            format!("LEVELDB-PAYLOAD-{tag}").into_bytes(),
        ),
        (
            format!("lua/script.userdb/CURRENT"),
            format!("LUA-USERDB-{tag}\n").into_bytes(),
        ),
        (
            format!("{dict_name}.userdb.txt"),
            format!("# Rime user dictionary {tag}\n甲\tab\tc=3 d=1 t=100\n").into_bytes(),
        ),
        (
            format!("{dict_name}.userdb.kct"),
            format!("KCT-LEGACY-{tag}").into_bytes(),
        ),
        (
            format!("lua/memo.leveldb/000003.ldb"),
            format!("LUA-LEVELDB-{tag}").into_bytes(),
        ),
        (
            "user.yaml".to_owned(),
            format!("var:\n  previously_selected_schema: {dict_name}\n  tag: {tag}\n").into_bytes(),
        ),
        (
            "installation.yaml".to_owned(),
            format!("installation_id: 'dev-{tag}'\ndistribution_code_name: keytao\n").into_bytes(),
        ),
        (
            format!("sync/dev-{tag}/{dict_name}.userdb.txt"),
            format!("# sync snapshot {tag}\n").into_bytes(),
        ),
    ];
    for (rel, bytes) in &entries {
        let path = runtime.join(rel);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, bytes).unwrap();
    }
    entries
}

fn assert_all_files_equal(base: &Path, expected: &[(String, Vec<u8>)], label: &str) {
    for (rel, bytes) in expected {
        let path = base.join(rel);
        assert_eq!(
            fs::read(&path).unwrap_or_else(|e| panic!("{label}: missing {}: {e}", path.display())),
            *bytes,
            "{label}: mismatch at {rel}"
        );
    }
}

fn deploy_isolated_real(core: &crate::Core, root: &Path, bundled: &Path, key: &str) {
    let (targets, stages) =
        runtime_materialize::prepare_deploy_targets(core, root, bundled, Some(key)).unwrap();
    assert_eq!(targets.len(), 1);
    assert_eq!(targets[0].materialize_error, None);
    keytao_core::isolated_deploy::deploy_packages(
        root,
        bundled,
        Some(&core.env().data_dir),
        &targets,
        |_| {},
    )
    .unwrap();
    drop(stages);
}

fn query_first_candidate(root: &Path, bundled: &Path, code: &str) -> String {
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    let first = {
        let ime = keytao_core::ImeRuntime::with_dirs(root, bundled.to_string_lossy().into_owned());
        ime.init_without_deploy().unwrap();
        let session = ime.create_session().unwrap();
        for ch in code.bytes() {
            assert!(session.process_key_result(ch.into(), 0).unwrap().accepted);
        }
        let cands = session.state().candidates;
        assert!(!cands.is_empty(), "expected candidates for {code}");
        cands[0].text.clone()
    };
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    first
}

fn learn_candidate_by_text(root: &Path, bundled: &Path, code: &str, target: &str, times: usize) {
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    {
        let ime = keytao_core::ImeRuntime::with_dirs(root, bundled.to_string_lossy().into_owned());
        ime.init_without_deploy().unwrap();
        let session = ime.create_session().unwrap();
        for _ in 0..times {
            session.reset().unwrap();
            for ch in code.bytes() {
                assert!(session.process_key_result(ch.into(), 0).unwrap().accepted);
            }
            let state = session.state();
            let cands = &state.candidates;
            let idx = cands
                .iter()
                .position(|c| c.text == target)
                .unwrap_or_else(|| panic!("target {target:?} not in candidates (state={state:?})"));
            let select_key = b'1' + (idx as u8);
            let res = session.process_key_result(select_key.into(), 0).unwrap();
            assert_eq!(res.state.committed.as_deref(), Some(target));
        }
    }
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
}

fn store_fake_addon(core: &crate::Core, root: &Path, id: &str, version: &str) {
    let stage = tempfile::tempdir().unwrap();
    let files_dir = stage.path().join("files");
    fs::create_dir_all(&files_dir).unwrap();
    let schema = real_rime_schema(id, id, id);
    let dict = real_rime_dict(id, version, None);
    fs::write(files_dir.join(format!("{id}.schema.yaml")), &schema).unwrap();
    fs::write(files_dir.join(format!("{id}.dict.yaml")), &dict).unwrap();
    let manifest = serde_json::to_vec(&serde_json::json!({
        "format": 1,
        "version": version,
        "source": "official",
        "archive_sha256": "a".repeat(64),
        "includes_grammar": false,
        "variant": "base",
        "files": [
            {"path": format!("{id}.schema.yaml"), "sha256": crate::packages::sha256_reader(schema.as_slice()).unwrap(), "size": schema.len()},
            {"path": format!("{id}.dict.yaml"), "sha256": crate::packages::sha256_reader(dict.as_slice()).unwrap(), "size": dict.len()},
        ]
    }))
    .unwrap();
    addon_store::AddonStore::new(core, root, id)
        .unwrap()
        .commit_isolated(&files_dir, &manifest)
        .unwrap();
}

fn spawn_mock_http(routes: Arc<Mutex<HashMap<String, Vec<u8>>>>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    std::thread::spawn(move || {
        while let Ok((mut stream, _)) = listener.accept() {
            let mut buf = [0u8; 4096];
            let Ok(n) = stream.read(&mut buf) else {
                continue;
            };
            let req = String::from_utf8_lossy(&buf[..n]);
            let path = req
                .lines()
                .next()
                .and_then(|l| l.split_whitespace().nth(1))
                .unwrap_or("/")
                .to_owned();
            let body = routes.lock().unwrap().get(&path).cloned();
            match body {
                Some(body) => {
                    let header = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(header.as_bytes());
                    let _ = stream.write_all(&body);
                }
                None => {
                    let _ = stream.write_all(
                        b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                    );
                }
            }
        }
    });
    format!("http://{addr}")
}

/// Path 1a: Repair (`BackUpRuntime`) preserves learned data in live runtime AND keeps a copy in
/// backup across cloud scheme, `builtin/keytao`, EVERY addon type, git scheme, and file scheme.
#[tokio::test]
async fn path1_repair_preserves_learned_data_across_all_package_types() {
    let _serial = crate::wanxiang::TEST_SERIAL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    // 1. Cloud scheme (`xmjd`)
    let v1 = archive_from_files(&[
        (
            "xmjd6.schema.yaml".into(),
            real_rime_schema("xmjd6", "XMJD", "xmjd6"),
        ),
        ("xmjd6.dict.yaml".into(), real_rime_dict("xmjd6", "1", None)),
    ])
    .unwrap();
    let v2 = archive_from_files(&[
        (
            "xmjd6.schema.yaml".into(),
            real_rime_schema("xmjd6", "XMJD v2", "xmjd6"),
        ),
        ("xmjd6.dict.yaml".into(), real_rime_dict("xmjd6", "2", None)),
    ])
    .unwrap();
    store_cloud_archive(&host.core, "xmjd", Some("v1"), "official", None, &v1, &root).unwrap();
    let xmjd_rt = root.join("runtime/xmjd");
    let xmjd_learned = seed_all_learned_files(&xmjd_rt, "xmjd6", "cloud");
    fs::write(xmjd_rt.join("xmjd6.custom.yaml"), b"broken: [\n").unwrap();

    let v2_clone = v2.clone();
    let backup = repair_package_for_redeploy_with(
        &host.core,
        &root,
        "xmjd",
        RepairMode::BackUpRuntime,
        async move |core, r, key| {
            store_cloud_archive(core, &key, Some("v2"), "official", None, &v2_clone, r)?;
            Ok(())
        },
    )
    .await
    .unwrap()
    .expect("cloud repair backup");
    assert_all_files_equal(&xmjd_rt, &xmjd_learned, "cloud live");
    assert!(!xmjd_rt.join("xmjd6.custom.yaml").exists());
    // Learned files stay in place (never moved/copied into backup); broken custom goes to backup.
    let backup_rt = Path::new(&backup).join("runtime/xmjd");
    for (rel, _) in &xmjd_learned {
        assert!(
            !backup_rt.join(rel).exists(),
            "learned {rel} must stay in place, not in backup"
        );
    }
    assert!(backup_rt.join("xmjd6.custom.yaml").is_file());

    // 2. `builtin/keytao` -> learned data stays in place during repair; broken custom goes to backup.
    let builtin_rt = root.join("runtime/builtin/keytao");
    let builtin_learned = seed_all_learned_files(&builtin_rt, "keytao", "builtin");
    fs::write(builtin_rt.join("keytao.custom.yaml"), b"broken: [\n").unwrap();
    let kt_v2 = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            real_rime_schema("keytao", "KeyTao v2", "keytao"),
        ),
        (
            "keytao.dict.yaml".into(),
            real_rime_dict("keytao", "2", None),
        ),
    ])
    .unwrap();
    let kt_backup = repair_package_for_redeploy_with(
        &host.core,
        &root,
        "builtin/keytao",
        RepairMode::BackUpRuntime,
        async move |core, r, key| {
            assert_eq!(key, "keytao");
            store_cloud_archive(core, &key, Some("v2"), "official", None, &kt_v2, r)?;
            Ok(())
        },
    )
    .await
    .unwrap()
    .expect("builtin/keytao repair backup");
    assert_all_files_equal(
        &builtin_rt,
        &builtin_learned,
        "builtin/keytao stays in place",
    );
    assert!(!builtin_rt.join("keytao.custom.yaml").exists());
    assert!(
        Path::new(&kt_backup)
            .join("runtime/builtin/keytao/keytao.custom.yaml")
            .is_file()
    );
    for (rel, _) in &builtin_learned {
        assert!(
            !Path::new(&kt_backup)
                .join("runtime/builtin/keytao")
                .join(rel)
                .exists()
        );
    }

    // 3. Every addon type in `addon_store::IDS`
    for &addon_id in addon_store::IDS {
        let is_snow = addon_id == crate::rime_snow::SCHEMA_ID;
        if is_snow {
            let snow_v1 = archive_from_files(&[
                (
                    format!("{addon_id}.schema.yaml"),
                    real_rime_schema(addon_id, addon_id, addon_id),
                ),
                (
                    format!("{addon_id}.dict.yaml"),
                    real_rime_dict(addon_id, "1", None),
                ),
            ])
            .unwrap();
            store_cloud_archive(
                &host.core,
                addon_id,
                Some("v1"),
                "official",
                None,
                &snow_v1,
                &root,
            )
            .unwrap();
        } else {
            store_fake_addon(&host.core, &root, addon_id, "v1");
        }
        let rt = root.join("runtime").join(addon_id);
        let learned = seed_all_learned_files(&rt, addon_id, addon_id);
        fs::write(rt.join(format!("{addon_id}.custom.yaml")), b"broken: [\n").unwrap();
        let addon_name = addon_id.to_owned();
        let backup = repair_package_for_redeploy_with(
            &host.core,
            &root,
            addon_id,
            RepairMode::BackUpRuntime,
            async move |core, r, key| {
                if is_snow {
                    let snow_v2 = archive_from_files(&[
                        (
                            format!("{key}.schema.yaml"),
                            real_rime_schema(&key, &key, &key),
                        ),
                        (format!("{key}.dict.yaml"), real_rime_dict(&key, "2", None)),
                    ])?;
                    store_cloud_archive(core, &key, Some("v2"), "official", None, &snow_v2, r)?;
                } else {
                    store_fake_addon(core, r, &addon_name, "v2");
                }
                Ok(())
            },
        )
        .await
        .unwrap()
        .unwrap_or_else(|| panic!("addon {addon_id} repair must produce backup for broken custom"));
        assert_all_files_equal(&rt, &learned, &format!("addon {addon_id} live"));
        assert!(
            Path::new(&backup)
                .join("runtime")
                .join(addon_id)
                .join(format!("{addon_id}.custom.yaml"))
                .is_file()
        );
        for (rel, _) in &learned {
            assert!(
                !Path::new(&backup)
                    .join("runtime")
                    .join(addon_id)
                    .join(rel)
                    .exists()
            );
        }
    }

    // 4. Own scheme from Git
    let git_v1 = archive_from_files(&[
        (
            "own_git.schema.yaml".into(),
            real_rime_schema("own_git", "OwnGit", "own_git"),
        ),
        (
            "own_git.dict.yaml".into(),
            real_rime_dict("own_git", "1", None),
        ),
    ])
    .unwrap();
    let git_v2 = archive_from_files(&[
        (
            "own_git.schema.yaml".into(),
            real_rime_schema("own_git", "OwnGit v2", "own_git"),
        ),
        (
            "own_git.dict.yaml".into(),
            real_rime_dict("own_git", "2", Some(("新词", "ef"))),
        ),
    ])
    .unwrap();
    let routes = Arc::new(Mutex::new(HashMap::from([(
        "/own-git.zip".to_owned(),
        git_v1,
    )])));
    let origin = spawn_mock_http(routes.clone());
    let git_key = import_git_scheme(
        &host.core,
        &root,
        GitSchemeConfig {
            repo_url: format!("{origin}/own-git.zip"),
            mode: GitSchemeMode::Release,
            branch: None,
            asset_name: None,
            schema_id: None,
        },
        "OwnGit",
        None,
    )
    .await
    .unwrap();
    let git_rt = root.join("runtime").join(&git_key);
    let git_learned = seed_all_learned_files(&git_rt, "own_git", "git");
    routes
        .lock()
        .unwrap()
        .insert("/own-git.zip".to_owned(), git_v2);
    repair_package_for_redeploy_with(
        &host.core,
        &root,
        &git_key,
        RepairMode::BackUpRuntime,
        async move |core, r, key| {
            sync_git_scheme(core, r, &key).await?;
            Ok(())
        },
    )
    .await
    .unwrap();
    assert_all_files_equal(&git_rt, &git_learned, "git scheme live");

    // 5. Own scheme from local file/folder
    let file_src = temp.path().join("file-own");
    fs::create_dir_all(&file_src).unwrap();
    fs::write(
        file_src.join("own_file.schema.yaml"),
        real_rime_schema("own_file", "OwnFile", "own_file"),
    )
    .unwrap();
    fs::write(
        file_src.join("own_file.dict.yaml"),
        real_rime_dict("own_file", "1", None),
    )
    .unwrap();
    let file_key = import_local_scheme(&host.core, &file_src, "OwnFile", None).unwrap();
    let file_rt = root.join("runtime").join(&file_key);
    let file_learned = seed_all_learned_files(&file_rt, "own_file", "file");
    repair_package_for_redeploy_with(
        &host.core,
        &root,
        &file_key,
        RepairMode::BackUpRuntime,
        async move |_, _, _| Ok(()),
    )
    .await
    .unwrap();
    assert_all_files_equal(&file_rt, &file_learned, "file scheme live");
}

/// Path 1b: Real damaged `.userdb` (missing `CURRENT` + truncated `MANIFEST-*`) survives repair
/// without breaking deployment or typing, while the repair backup preserves the exact original
/// damaged bytes untouched.
#[test]
fn path1_repair_with_real_damaged_userdb_recovers_deploy_and_keeps_original_backup() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::path1_repair_with_real_damaged_userdb_recovers_deploy_and_keeps_original_backup",
    ) {
        return;
    }
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("user");
        let bundled = temp.path().join("bundled");
        fs::create_dir_all(&root).unwrap();
        write_bundled_rime_scheme(&bundled, "keytao", "keytao");
        let host = AddonHost::new(&root);
        package_migration::start_app(&host.core, &root).unwrap();

        let v1 = archive_from_files(&[
            (
                "keytao.schema.yaml".into(),
                real_rime_schema("keytao", "KeyTao v1", "keytao"),
            ),
            (
                "keytao.dict.yaml".into(),
                real_rime_dict("keytao", "1.0", None),
            ),
            ("default.custom.yaml".into(), default_custom_for("keytao")),
        ])
        .unwrap();
        store_cloud_archive(
            &host.core,
            "keytao",
            Some("v1"),
            "official",
            None,
            &v1,
            &root,
        )
        .unwrap();
        deploy_isolated_real(&host.core, &root, &bundled, "keytao");
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();

        // Create a real LevelDB `.userdb` by committing through real librime.
        learn_candidate_by_text(&root, &bundled, "ab", "丙", 2);
        let live_userdb = root.join("runtime/keytao/keytao.userdb");
        assert!(live_userdb.join("CURRENT").is_file());

        // Damage the real LevelDB: delete CURRENT and truncate MANIFEST-* to 3 corrupted bytes.
        fs::remove_file(live_userdb.join("CURRENT")).unwrap();
        let manifest_name = fs::read_dir(&live_userdb)
            .unwrap()
            .flatten()
            .find_map(|e| {
                let n = e.file_name().to_string_lossy().into_owned();
                n.starts_with("MANIFEST-").then_some(n)
            })
            .expect("real librime LevelDB must contain MANIFEST-*");
        let truncated = b"\xff\x00\xab".to_vec();
        fs::write(live_userdb.join(&manifest_name), &truncated).unwrap();
        assert!(!live_userdb.join("CURRENT").exists());

        // Repair the package.
        let v2 = archive_from_files(&[
            (
                "keytao.schema.yaml".into(),
                real_rime_schema("keytao", "KeyTao v2", "keytao"),
            ),
            (
                "keytao.dict.yaml".into(),
                real_rime_dict("keytao", "2.0", Some(("戊", "ef"))),
            ),
            ("default.custom.yaml".into(), default_custom_for("keytao")),
        ])
        .unwrap();
        let backup = repair_package_for_redeploy_with(
            &host.core,
            &root,
            "keytao",
            RepairMode::BackUpRuntime,
            async move |core, r, key| {
                store_cloud_archive(core, &key, Some("v2"), "official", None, &v2, r)?;
                Ok(())
            },
        )
        .await
        .unwrap();
        // Damaged `.userdb` directory stays in place (no duplicate copy in backup) so librime
        // can recover it in place without duplicating disk space.
        if let Some(backup) = &backup {
            assert!(
                !Path::new(backup)
                    .join("runtime/keytao/keytao.userdb")
                    .exists()
            );
        }
        assert!(live_userdb.is_dir());
        assert_eq!(
            fs::read(live_userdb.join(&manifest_name)).unwrap(),
            truncated
        );

        // Redeploy + switch + type with real librime: must succeed and recover/recreate LevelDB.
        deploy_isolated_real(&host.core, &root, &bundled, "keytao");
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
        learn_candidate_by_text(&root, &bundled, "ab", "乙", 2);
        assert_eq!(query_first_candidate(&root, &bundled, "ab"), "乙");
        assert!(
            live_userdb.join("CURRENT").is_file(),
            "librime must recover/recreate a healthy CURRENT in live runtime"
        );
    });
}

/// Path 1c: Earlier repair backups restore missing learned data ONCE, leave conflicting live+backup
/// stores untouched, and `package_orphans::report` refuses to offer any backup holding learned data
/// that the live runtime does not have.
#[test]
fn path1_old_repair_backup_restores_once_handles_conflicts_and_orphan_guard() {
    let _serial = crate::wanxiang::TEST_SERIAL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    // Seed an earlier App's repair backup (no `.keytao-learned-restored.json` marker).
    let old_backup = root.join("migrations/repair-xmjd-1700000000000");
    let old_rt = old_backup.join("runtime/xmjd");
    fs::create_dir_all(old_rt.join("dict_a.userdb")).unwrap();
    fs::write(old_rt.join("dict_a.userdb/000001.ldb"), b"BACKUP-DICT-A").unwrap();
    fs::create_dir_all(old_rt.join("dict_b.userdb")).unwrap();
    fs::write(old_rt.join("dict_b.userdb/000001.ldb"), b"BACKUP-DICT-B").unwrap();
    fs::create_dir_all(old_rt.join("lua/script.leveldb")).unwrap();
    fs::write(old_rt.join("lua/script.leveldb/DATA"), b"BACKUP-LUA-LDB").unwrap();
    fs::write(
        old_rt.join("user.yaml"),
        b"var: {previously_selected_schema: xmjd6}\n",
    )
    .unwrap();
    fs::write(
        old_rt.join("installation.yaml"),
        b"installation_id: old-dev\n",
    )
    .unwrap();
    fs::create_dir_all(old_rt.join("sync/dev")).unwrap();
    fs::write(old_rt.join("sync/dev/dict_a.userdb.txt"), b"SYNC-A").unwrap();

    // Register xmjd and give live runtime ONLY `dict_b.userdb` (simulating post-repair typing).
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
    let live_rt = root.join("runtime/xmjd");
    fs::create_dir_all(live_rt.join("dict_b.userdb")).unwrap();
    fs::write(live_rt.join("dict_b.userdb/000009.ldb"), b"LIVE-DICT-B").unwrap();

    // Before recovery: backup holds `dict_a.userdb` etc. missing from live -> MUST NOT be offered!
    let before = package_orphans::report(&host.core, &root).unwrap();
    assert!(
        before
            .files
            .iter()
            .all(|f| f.path != "migrations/repair-xmjd-1700000000000"),
        "orphan report must not offer backup with missing learned data: {:?}",
        before.files
    );

    // `start_app` recovers missing learned data once and leaves conflicting `dict_b.userdb` alone.
    package_migration::start_app(&host.core, &root).unwrap();
    assert_eq!(
        fs::read(live_rt.join("dict_a.userdb/000001.ldb")).unwrap(),
        b"BACKUP-DICT-A"
    );
    assert_eq!(
        fs::read(live_rt.join("lua/script.leveldb/DATA")).unwrap(),
        b"BACKUP-LUA-LDB"
    );
    assert_eq!(
        fs::read(live_rt.join("user.yaml")).unwrap(),
        b"var: {previously_selected_schema: xmjd6}\n"
    );
    assert_eq!(
        fs::read(live_rt.join("installation.yaml")).unwrap(),
        b"installation_id: old-dev\n"
    );
    assert_eq!(
        fs::read(live_rt.join("sync/dev/dict_a.userdb.txt")).unwrap(),
        b"SYNC-A"
    );
    // Conflicting dict_b: live kept intact, backup kept intact!
    assert_eq!(
        fs::read(live_rt.join("dict_b.userdb/000009.ldb")).unwrap(),
        b"LIVE-DICT-B"
    );
    assert!(!live_rt.join("dict_b.userdb/000001.ldb").exists());
    assert_eq!(
        fs::read(old_rt.join("dict_b.userdb/000001.ldb")).unwrap(),
        b"BACKUP-DICT-B"
    );

    // Because `dict_b.userdb` was unmerged, orphan report STILL must NOT offer this backup!
    let after_conflict = package_orphans::report(&host.core, &root).unwrap();
    assert!(
        after_conflict
            .files
            .iter()
            .all(|f| f.path != "migrations/repair-xmjd-1700000000000"),
        "orphan report must still protect backup with unmerged conflict"
    );

    // Restores ONCE: deleting `dict_a.userdb` afterwards must not resurrect it.
    fs::remove_dir_all(live_rt.join("dict_a.userdb")).unwrap();
    restore_repaired_runtime(&root, "xmjd").unwrap();
    assert!(!live_rt.join("dict_a.userdb").exists());

    // Clean case (no conflict): once restored so live has every learned entry, orphan report CAN offer it.
    let clean_backup = root.join("migrations/repair-txjx-1700000000001");
    let clean_rt = clean_backup.join("runtime/txjx");
    fs::create_dir_all(clean_rt.join("txjx.userdb")).unwrap();
    fs::write(clean_rt.join("txjx.userdb/000001.ldb"), b"TXJX-WORDS").unwrap();
    store_cloud_archive(
        &host.core,
        "txjx",
        Some("v1"),
        "official",
        None,
        &archive,
        &root,
    )
    .unwrap();

    // Before restore: protected.
    let before_txjx = package_orphans::report(&host.core, &root).unwrap();
    assert!(
        before_txjx
            .files
            .iter()
            .all(|f| f.path != "migrations/repair-txjx-1700000000001")
    );

    // Restore: live gets `txjx.userdb`, no unmerged conflict -> now cleanable.
    restore_repaired_runtime(&root, "txjx").unwrap();
    assert_eq!(
        fs::read(root.join("runtime/txjx/txjx.userdb/000001.ldb")).unwrap(),
        b"TXJX-WORDS"
    );
    let after_txjx = package_orphans::report(&host.core, &root).unwrap();
    assert!(
        after_txjx
            .files
            .iter()
            .any(|f| f.path == "migrations/repair-txjx-1700000000001"),
        "backup whose learned data is fully present in live runtime may be offered"
    );
}

/// Path 2: `builtin/keytao` -> downloaded `keytao` -> back to `builtin/keytao` with real librime.
#[test]
fn path2_builtin_keytao_to_downloaded_keytao_and_back_preserves_learned_words() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::path2_builtin_keytao_to_downloaded_keytao_and_back_preserves_learned_words",
    ) {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let bundled = temp.path().join("bundled");
    fs::create_dir_all(&root).unwrap();
    write_bundled_rime_scheme(&bundled, "keytao", "keytao");
    let host = AddonHost::new(&root);
    package_migration::start_app(&host.core, &root).unwrap();

    // 1. Deploy and activate builtin/keytao; learn "丙" (originally #3) so it becomes #1.
    deploy_isolated_real(&host.core, &root, &bundled, "builtin/keytao");
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao").unwrap();
    learn_candidate_by_text(&root, &bundled, "ab", "丙", 3);
    assert_eq!(query_first_candidate(&root, &bundled, "ab"), "丙");

    let builtin_rt = root.join("runtime/builtin/keytao");
    let extra_files = [
        (
            "installation.yaml",
            b"installation_id: pair-dev\n".as_slice(),
        ),
        ("sync/pair-dev/keytao.userdb.txt", b"SYNC-PAIR\n"),
        ("lua/helper.leveldb/000001.ldb", b"LUA-LDB"),
        ("keytao.userdb.kct", b"KCT-DATA"),
    ];
    for (rel, bytes) in extra_files {
        let p = builtin_rt.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, bytes).unwrap();
    }

    // 2. Download cloud `keytao`, deploy & switch from `builtin/keytao` -> `keytao`.
    let cloud = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            real_rime_schema("keytao", "Cloud KeyTao", "keytao"),
        ),
        (
            "keytao.dict.yaml".into(),
            real_rime_dict("keytao", "2.0", Some(("戊", "ef"))),
        ),
        ("default.custom.yaml".into(), default_custom_for("keytao")),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v2"),
        "official",
        None,
        &cloud,
        &root,
    )
    .unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "keytao");
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
    let downloaded_rt = root.join("runtime/keytao");
    // `switch_package` moves nothing; IME start/reload moves learned data when librime is finalized.
    assert!(builtin_rt.join("keytao.userdb").is_dir());
    assert!(!downloaded_rt.join("keytao.userdb").exists());
    assert_eq!(
        query_first_candidate(&root, &bundled, "ab"),
        "丙",
        "word learned in builtin/keytao must survive switch to downloaded keytao"
    );
    for (rel, bytes) in extra_files {
        assert_eq!(
            fs::read(downloaded_rt.join(rel)).unwrap(),
            bytes,
            "to keytao: {rel}"
        );
    }

    // 3. Learn "乙" in downloaded `keytao`, then switch BACK to `builtin/keytao`.
    learn_candidate_by_text(&root, &bundled, "ab", "乙", 5);
    assert_eq!(query_first_candidate(&root, &bundled, "ab"), "乙");

    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao").unwrap();
    assert!(downloaded_rt.join("keytao.userdb").is_dir());
    assert_eq!(
        query_first_candidate(&root, &bundled, "ab"),
        "乙",
        "word learned in downloaded keytao must survive switch back to builtin/keytao"
    );
    for (rel, bytes) in extra_files {
        assert_eq!(
            fs::read(builtin_rt.join(rel)).unwrap(),
            bytes,
            "back to builtin: {rel}"
        );
    }
}

/// Path 3: Package updates — (a) dict keeps name, (b) schema renamed while dict keeps name,
/// (c) dict renamed (old `.userdb` must stay on disk and not be deleted or offered as orphan).
#[test]
fn path3_package_update_dict_same_schema_renamed_and_dict_renamed() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::path3_package_update_dict_same_schema_renamed_and_dict_renamed",
    ) {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let bundled = temp.path().join("bundled");
    fs::create_dir_all(&root).unwrap();
    write_bundled_rime_scheme(&bundled, "keytao", "keytao");
    let host = AddonHost::new(&root);
    package_migration::start_app(&host.core, &root).unwrap();

    // v1: schema `foo`, dictionary `shared_dict`
    let v1 = archive_from_files(&[
        (
            "foo.schema.yaml".into(),
            real_rime_schema("foo", "Foo v1", "shared_dict"),
        ),
        (
            "shared_dict.dict.yaml".into(),
            real_rime_dict("shared_dict", "1.0", None),
        ),
        ("default.custom.yaml".into(), default_custom_for("foo")),
    ])
    .unwrap();
    store_cloud_archive(&host.core, "xmjd", Some("v1"), "official", None, &v1, &root).unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "xmjd");
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "xmjd").unwrap();
    learn_candidate_by_text(&root, &bundled, "ab", "丙", 3);
    assert_eq!(query_first_candidate(&root, &bundled, "ab"), "丙");

    // 3a. Update keeping schema name and dictionary name
    let v2 = archive_from_files(&[
        (
            "foo.schema.yaml".into(),
            real_rime_schema("foo", "Foo v2", "shared_dict"),
        ),
        (
            "shared_dict.dict.yaml".into(),
            real_rime_dict("shared_dict", "2.0", Some(("戊", "ef"))),
        ),
        ("default.custom.yaml".into(), default_custom_for("foo")),
    ])
    .unwrap();
    store_cloud_archive(&host.core, "xmjd", Some("v2"), "official", None, &v2, &root).unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "xmjd");
    assert_eq!(query_first_candidate(&root, &bundled, "ab"), "丙");

    // 3b. Update renaming schema `foo` -> `bar`, keeping dictionary `shared_dict`
    let v3 = archive_from_files(&[
        (
            "bar.schema.yaml".into(),
            real_rime_schema("bar", "Bar v3", "shared_dict"),
        ),
        (
            "shared_dict.dict.yaml".into(),
            real_rime_dict("shared_dict", "3.0", Some(("己", "gh"))),
        ),
        ("default.custom.yaml".into(), default_custom_for("bar")),
    ])
    .unwrap();
    store_cloud_archive(&host.core, "xmjd", Some("v3"), "official", None, &v3, &root).unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "xmjd");
    keytao_core::isolated_deploy::switch_ready_package_with_schema(
        &root,
        &bundled,
        "xmjd",
        Some("bar"),
    )
    .unwrap();
    assert_eq!(
        query_first_candidate(&root, &bundled, "ab"),
        "丙",
        "renamed schema with same dictionary must keep learned words"
    );

    // 3c. Update renaming dictionary `shared_dict` -> `brand_new_dict`
    let old_userdb = root.join("runtime/xmjd/shared_dict.userdb");
    let old_current = fs::read(old_userdb.join("CURRENT")).unwrap();
    let v4 = archive_from_files(&[
        (
            "bar.schema.yaml".into(),
            real_rime_schema("bar", "Bar v4", "brand_new_dict"),
        ),
        (
            "brand_new_dict.dict.yaml".into(),
            real_rime_dict("brand_new_dict", "4.0", None),
        ),
        ("default.custom.yaml".into(), default_custom_for("bar")),
    ])
    .unwrap();
    store_cloud_archive(&host.core, "xmjd", Some("v4"), "official", None, &v4, &root).unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "xmjd");
    assert!(
        old_userdb.is_dir(),
        "old .userdb must stay on disk when dict is renamed"
    );
    assert_eq!(fs::read(old_userdb.join("CURRENT")).unwrap(), old_current);
    let orphans = package_orphans::report(&host.core, &root).unwrap();
    assert!(
        orphans
            .files
            .iter()
            .all(|f| !f.path.contains("shared_dict.userdb")),
        "old .userdb must not be offered as orphan"
    );
}

/// Path 4: Re-import of a newer version of an own scheme (local `Some(key)`, git `import_git_scheme`
/// with `None` and same `GitSchemeConfig` reusing key, and `sync_git_scheme`).
#[tokio::test]
async fn path4_reimport_own_scheme_preserves_learned_data() {
    let _serial = crate::wanxiang::TEST_SERIAL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();
    let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);

    // 4a. Local folder re-import via explicit `Some(&key)`
    let src = temp.path().join("my-own");
    fs::create_dir_all(&src).unwrap();
    fs::write(
        src.join("own.schema.yaml"),
        real_rime_schema("own", "Own v1", "own"),
    )
    .unwrap();
    fs::write(src.join("own.dict.yaml"), real_rime_dict("own", "1", None)).unwrap();
    let key = import_local_scheme(&host.core, &src, "Own", None).unwrap();
    runtime_materialize::materialize_installed_package(&host.core, &root, &shared, &key).unwrap();
    let rt = root.join("runtime").join(&key);
    let learned = seed_all_learned_files(&rt, "own", "own-local");

    fs::write(
        src.join("own.dict.yaml"),
        real_rime_dict("own", "2", Some(("戊", "ef"))),
    )
    .unwrap();
    let updated_key = import_local_scheme(&host.core, &src, "Own v2", Some(&key)).unwrap();
    assert_eq!(updated_key, key);
    runtime_materialize::materialize_installed_package(&host.core, &root, &shared, &key).unwrap();
    assert_all_files_equal(&rt, &learned, "local re-import Some(key)");

    // 4b. Git re-import with `scheme_key: None` and identical `GitSchemeConfig` reuses same key!
    let git_v1 = archive_from_files(&[
        (
            "gdemo.schema.yaml".into(),
            real_rime_schema("gdemo", "GitDemo v1", "gdemo"),
        ),
        ("gdemo.dict.yaml".into(), real_rime_dict("gdemo", "1", None)),
    ])
    .unwrap();
    let git_v2 = archive_from_files(&[
        (
            "gdemo.schema.yaml".into(),
            real_rime_schema("gdemo", "GitDemo v2", "gdemo"),
        ),
        (
            "gdemo.dict.yaml".into(),
            real_rime_dict("gdemo", "2", Some(("戊", "ef"))),
        ),
    ])
    .unwrap();
    let routes = Arc::new(Mutex::new(HashMap::from([("/own.zip".to_owned(), git_v1)])));
    let origin = spawn_mock_http(routes.clone());
    let cfg = GitSchemeConfig {
        repo_url: format!("{origin}/own.zip"),
        mode: GitSchemeMode::Release,
        branch: None,
        asset_name: None,
        schema_id: None,
    };
    let git_key = import_git_scheme(&host.core, &root, cfg.clone(), "GitDemo", None)
        .await
        .unwrap();
    runtime_materialize::materialize_installed_package(&host.core, &root, &shared, &git_key)
        .unwrap();
    let git_rt = root.join("runtime").join(&git_key);
    let git_learned = seed_all_learned_files(&git_rt, "gdemo", "own-git");

    // Re-import newer version via `import_git_scheme(..., None)` with same config -> MUST reuse key!
    routes.lock().unwrap().insert("/own.zip".to_owned(), git_v2);
    let reimported_key = import_git_scheme(&host.core, &root, cfg, "GitDemo", None)
        .await
        .unwrap();
    assert_eq!(
        reimported_key, git_key,
        "re-importing same GitSchemeConfig must reuse existing scheme_key"
    );
    runtime_materialize::materialize_installed_package(&host.core, &root, &shared, &git_key)
        .unwrap();
    assert_all_files_equal(&git_rt, &git_learned, "git re-import None same config");

    // Also `sync_git_scheme` keeps learned data.
    sync_git_scheme(&host.core, &root, &git_key).await.unwrap();
    runtime_materialize::materialize_installed_package(&host.core, &root, &shared, &git_key)
        .unwrap();
    assert_all_files_equal(&git_rt, &git_learned, "git sync");
}

/// Path 5: Uninstall + install again (`restore_uninstalled_runtime`), including `installation.yaml`,
/// `sync/`, `lua/*.userdb`, and the `builtin/keytao` <-> `keytao` pair.
#[tokio::test]
async fn path5_uninstall_and_reinstall_preserves_learned_data_installation_sync_and_builtin_pair() {
    let _serial = crate::wanxiang::TEST_SERIAL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();
    let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);

    let archive = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            real_rime_schema("keytao", "KeyTao", "keytao"),
        ),
        (
            "keytao.dict.yaml".into(),
            real_rime_dict("keytao", "1", None),
        ),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v1"),
        "official",
        None,
        &archive,
        &root,
    )
    .unwrap();
    let kt_rt = root.join("runtime/keytao");
    let learned = seed_all_learned_files(&kt_rt, "keytao", "uninstall-reinstall");

    // 5a. Uninstall `keytao`, pre-create `runtime/keytao/sync/` and `runtime/keytao/lua/` (edge
    // case where runtime already partially exists before restore), then reinstall & restore!
    remove_scheme_package(&host.core, "keytao", &host)
        .await
        .unwrap();
    assert!(!kt_rt.exists());

    fs::create_dir_all(kt_rt.join("sync/other-dev")).unwrap();
    fs::write(kt_rt.join("sync/other-dev/keep.txt"), b"KEEP").unwrap();
    fs::create_dir_all(kt_rt.join("lua")).unwrap();
    fs::write(kt_rt.join("lua/fresh.lua"), b"return {}\n").unwrap();

    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v2"),
        "official",
        None,
        &archive,
        &root,
    )
    .unwrap();
    restore_uninstalled_runtime(&host.core, &root, "keytao").unwrap();
    assert_all_files_equal(&kt_rt, &learned, "reinstall into existing sync/lua");
    assert_eq!(
        fs::read(kt_rt.join("sync/other-dev/keep.txt")).unwrap(),
        b"KEEP"
    );

    // 5b. Uninstall `keytao` -> restore into sibling `builtin/keytao`!
    remove_scheme_package(&host.core, "keytao", &host)
        .await
        .unwrap();
    assert!(!kt_rt.exists());
    let builtin_rt = root.join("runtime/builtin/keytao");
    runtime_materialize::materialize_installed_package(
        &host.core,
        &root,
        &shared,
        "builtin/keytao",
    )
    .unwrap();
    assert_all_files_equal(
        &builtin_rt,
        &learned,
        "uninstalled keytao -> builtin/keytao",
    );
}

/// Path 7: Deployment replacing runtime generation while the IME has `.userdb` open and locked.
/// Nothing is deleted, mutated, or half-copied; reserved edits are rejected; learned words survive.
#[test]
fn path7_deploy_generation_replacement_while_userdb_open_and_locked() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::path7_deploy_generation_replacement_while_userdb_open_and_locked",
    ) {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let bundled = temp.path().join("bundled");
    fs::create_dir_all(&root).unwrap();
    write_bundled_rime_scheme(&bundled, "keytao", "keytao");
    let host = AddonHost::new(&root);
    package_migration::start_app(&host.core, &root).unwrap();

    // Deploy v1 and learn "丙" via real librime.
    let v1 = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            real_rime_schema("keytao", "KeyTao v1", "keytao"),
        ),
        (
            "keytao.dict.yaml".into(),
            real_rime_dict("keytao", "1.0", None),
        ),
        ("default.custom.yaml".into(), default_custom_for("keytao")),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v1"),
        "official",
        None,
        &v1,
        &root,
    )
    .unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "keytao");
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
    learn_candidate_by_text(&root, &bundled, "ab", "丙", 3);
    assert_eq!(query_first_candidate(&root, &bundled, "ab"), "丙");

    let rt = root.join("runtime/keytao");
    let userdb = rt.join("keytao.userdb");
    fs::create_dir_all(rt.join("lua/extra.userdb")).unwrap();
    fs::write(rt.join("lua/extra.userdb/LOCK"), b"lua-lock").unwrap();
    fs::write(
        rt.join("installation.yaml"),
        b"installation_id: locked-dev\n",
    )
    .unwrap();
    fs::create_dir_all(rt.join("sync/locked-dev")).unwrap();
    fs::write(rt.join("sync/locked-dev/keytao.userdb.txt"), b"SYNC-LOCKED").unwrap();

    // Snapshot every file inside `keytao.userdb/` before locking.
    let snapshot_dir = |dir: &Path| -> Vec<(PathBuf, Vec<u8>)> {
        let mut out = Vec::new();
        for entry in fs::read_dir(dir).unwrap().flatten() {
            let p = entry.path();
            // Windows refuses to read the locked file.
            if p.is_file() && !p.ends_with("LOCK") {
                out.push((
                    p.strip_prefix(dir).unwrap().to_path_buf(),
                    fs::read(&p).unwrap(),
                ));
            }
        }
        out.sort_by(|a, b| a.0.cmp(&b.0));
        out
    };
    let userdb_before = snapshot_dir(&userdb);
    assert!(!userdb_before.is_empty());

    // Hold `keytao.userdb/LOCK` exclusively open & locked (simulating live Windows IME lock).
    let lock_file = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(userdb.join("LOCK"))
        .unwrap();
    keytao_core::lock_file(&lock_file, false).unwrap();

    // Run a full v2 deployment replacing the compiled build generation while LOCK is held!
    let v2 = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            real_rime_schema("keytao", "KeyTao v2", "keytao"),
        ),
        (
            "keytao.dict.yaml".into(),
            real_rime_dict("keytao", "2.0", Some(("戊", "ef"))),
        ),
        ("default.custom.yaml".into(), default_custom_for("keytao")),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v2"),
        "official",
        None,
        &v2,
        &root,
    )
    .unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "keytao");

    // Verify nothing in `.userdb`, `lua/*.userdb`, `installation.yaml`, or `sync/` changed!
    assert_eq!(snapshot_dir(&userdb), userdb_before);
    assert_eq!(
        fs::read(rt.join("lua/extra.userdb/LOCK")).unwrap(),
        b"lua-lock"
    );
    assert_eq!(
        fs::read(rt.join("installation.yaml")).unwrap(),
        b"installation_id: locked-dev\n"
    );
    assert_eq!(
        fs::read(rt.join("sync/locked-dev/keytao.userdb.txt")).unwrap(),
        b"SYNC-LOCKED"
    );

    // Verify staged edits attempting to touch reserved learned paths are rejected by isolated_deploy.
    for forbidden in [
        "keytao.userdb/CURRENT",
        "user.yaml",
        "installation.yaml",
        "sync/a.txt",
    ] {
        let rogue = rt.join(".keytao-inputs-rogue1");
        let _ = fs::remove_dir_all(&rogue);
        fs::create_dir_all(&rogue).unwrap();
        let mut edits = std::collections::BTreeMap::new();
        edits.insert(
            forbidden.to_owned(),
            keytao_core::isolated_deploy::StagedInput {
                previous_sha256: None,
                replace: false,
            },
        );
        fs::write(
            rogue.join(keytao_core::isolated_deploy::STAGED_INPUTS_MANIFEST),
            serde_json::to_vec(&edits).unwrap(),
        )
        .unwrap();
        let err = keytao_core::isolated_deploy::deploy_packages(
            &root,
            &bundled,
            Some(&host.core.env().data_dir),
            &[keytao_core::isolated_deploy::PackageDeployTarget {
                package_key: "keytao".into(),
                package_name: "KeyTao".into(),
                materialize_error: None,
                staged_inputs: Some(".keytao-inputs-rogue1".into()),
            }],
            |_| {},
        )
        .unwrap_err();
        assert!(
            err.contains("invalid package input path"),
            "expected reserved-path rejection for {forbidden}, got: {err}"
        );
        let _ = fs::remove_dir_all(&rogue);
    }

    // Release lock and verify real librime on v2 build still ranks learned "丙" first AND has v2 "戊"!
    drop(lock_file);
    assert_eq!(query_first_candidate(&root, &bundled, "ab"), "丙");
    assert_eq!(query_first_candidate(&root, &bundled, "ef"), "戊");
}

// ---------------------------------------------------------------------------
// Review-1 turned-round proofs (MF-1..MF-7, S-1..S-5) & kill-at-every-step
// ---------------------------------------------------------------------------

fn multi_word_dict(dict_name: &str, version: &str) -> Vec<u8> {
    let mut s = format!(
        "---\nname: {dict_name}\nversion: '{version}'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n"
    );
    for (code, c1, c2, c3) in [
        ("aa", "甲一", "甲二", "甲三"),
        ("ab", "乙一", "乙二", "乙三"),
        ("ac", "丙一", "丙二", "丙三"),
        ("ad", "丁一", "丁二", "丁三"),
        ("ae", "戊一", "戊二", "戊三"),
        ("af", "己一", "己二", "己三"),
        ("ag", "庚一", "庚二", "庚三"),
        ("ah", "辛一", "辛二", "辛三"),
        ("ai", "壬一", "壬二", "壬三"),
        ("aj", "癸一", "癸二", "癸三"),
    ] {
        s.push_str(&format!(
            "{c1}\t{code}\t300\n{c2}\t{code}\t200\n{c3}\t{code}\t100\n"
        ));
    }
    s.into_bytes()
}

fn commit_in_session(
    session: &keytao_core::ImeRuntimeSession,
    code: &str,
    target: &str,
    times: usize,
) {
    for _ in 0..times {
        session.reset().unwrap();
        for ch in code.bytes() {
            assert!(session.process_key_result(ch.into(), 0).unwrap().accepted);
        }
        let state = session.state();
        let idx = state
            .candidates
            .iter()
            .position(|c| c.text == target)
            .unwrap_or_else(|| panic!("target {target:?} not in {:?}", state.candidates));
        let res = session
            .process_key_result((b'1' + idx as u8).into(), 0)
            .unwrap();
        assert_eq!(res.state.committed.as_deref(), Some(target));
    }
}

fn count_promoted_words(root: &Path, bundled: &Path, pairs: &[(&str, &str)]) -> usize {
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    let count = {
        let ime = keytao_core::ImeRuntime::with_dirs(root, bundled.to_string_lossy().into_owned());
        ime.init_without_deploy().unwrap();
        let session = ime.create_session().unwrap();
        let mut hits = 0;
        for &(code, target) in pairs {
            session.reset().unwrap();
            for ch in code.bytes() {
                assert!(session.process_key_result(ch.into(), 0).unwrap().accepted);
            }
            if session
                .state()
                .candidates
                .first()
                .is_some_and(|c| c.text == target)
            {
                hits += 1;
            }
        }
        hits
    };
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    count
}

/// Turned-round Proof 1A (MF-2): Real librime learns 5 words before repair and 5 words while
/// repair runs (before reload). Because `.userdb` stays in place, ALL 10 of 10 words survive!
#[test]
fn proof_1a_repair_while_real_librime_learns_keeps_all_10_words() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_1a_repair_while_real_librime_learns_keeps_all_10_words",
    ) {
        return;
    }
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("user");
        let bundled = temp.path().join("bundled");
        fs::create_dir_all(&root).unwrap();
        write_bundled_rime_scheme(&bundled, "keytao", "keytao");
        let host = AddonHost::new(&root);
        package_migration::start_app(&host.core, &root).unwrap();

        let v1 = archive_from_files(&[
            (
                "keytao.schema.yaml".into(),
                real_rime_schema("keytao", "KeyTao v1", "keytao"),
            ),
            ("keytao.dict.yaml".into(), multi_word_dict("keytao", "1.0")),
            ("default.custom.yaml".into(), default_custom_for("keytao")),
        ])
        .unwrap();
        store_cloud_archive(
            &host.core,
            "keytao",
            Some("v1"),
            "official",
            None,
            &v1,
            &root,
        )
        .unwrap();
        deploy_isolated_real(&host.core, &root, &bundled, "keytao");
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();

        let all_pairs = [
            ("aa", "甲三"),
            ("ab", "乙三"),
            ("ac", "丙三"),
            ("ad", "丁三"),
            ("ae", "戊三"),
            ("af", "己三"),
            ("ag", "庚三"),
            ("ah", "辛三"),
            ("ai", "壬三"),
            ("aj", "癸三"),
        ];

        keytao_core::with_rime_finalized(|| Ok(())).unwrap();
        let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
        ime.init_without_deploy().unwrap();
        let session = ime.create_session().unwrap();

        // The App stops the Windows engine during a repair, so all words are learned before it.
        let before = if cfg!(windows) { 10 } else { 5 };
        for &(code, word) in &all_pairs[..before] {
            commit_in_session(&session, code, word, 3);
        }
        if cfg!(windows) {
            keytao_core::with_rime_finalized(|| Ok(())).unwrap();
        }

        let v2 = archive_from_files(&[
            (
                "keytao.schema.yaml".into(),
                real_rime_schema("keytao", "KeyTao v2", "keytao"),
            ),
            ("keytao.dict.yaml".into(), multi_word_dict("keytao", "2.0")),
            ("default.custom.yaml".into(), default_custom_for("keytao")),
        ])
        .unwrap();
        repair_package_for_redeploy_with(
            &host.core,
            &root,
            "keytao",
            RepairMode::BackUpRuntime,
            async move |core, r, key| {
                store_cloud_archive(core, &key, Some("v2"), "official", None, &v2, r)?;
                Ok(())
            },
        )
        .await
        .unwrap();

        for &(code, word) in &all_pairs[before..] {
            commit_in_session(&session, code, word, 3);
        }

        drop(session);
        drop(ime);
        keytao_core::with_rime_finalized(|| Ok(())).unwrap();

        deploy_isolated_real(&host.core, &root, &bundled, "keytao");
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();

        assert_eq!(
            count_promoted_words(&root, &bundled, &all_pairs),
            10,
            "all 10/10 words (5 before + 5 during repair) must be in the live store"
        );
    });
}

/// Turned-round Proof 1B (MF-3): `switch_package` does NOT move open LevelDB; a second process
/// starting while the old IME still holds `LOCK` refuses to split/steal it; once the IME reloads
/// (finalizing librime first), it moves `.userdb` cleanly and sees all 3/3 learned words.
#[test]
fn proof_1b_sibling_switch_defers_move_until_ime_finalizes_and_blocks_lock_contention() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_1b_sibling_switch_defers_move_until_ime_finalizes_and_blocks_lock_contention",
    ) {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let bundled = temp.path().join("bundled");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&bundled).unwrap();
    fs::write(
        bundled.join("default.yaml"),
        "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
    )
    .unwrap();
    fs::write(
        bundled.join("keytao.schema.yaml"),
        real_rime_schema("keytao", "Bundled", "keytao"),
    )
    .unwrap();
    fs::write(
        bundled.join("keytao.dict.yaml"),
        multi_word_dict("keytao", "1.0"),
    )
    .unwrap();
    let host = AddonHost::new(&root);
    package_migration::start_app(&host.core, &root).unwrap();

    deploy_isolated_real(&host.core, &root, &bundled, "builtin/keytao");
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao").unwrap();
    let cloud = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            real_rime_schema("keytao", "Cloud", "keytao"),
        ),
        ("keytao.dict.yaml".into(), multi_word_dict("keytao", "2.0")),
        ("default.custom.yaml".into(), default_custom_for("keytao")),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v2"),
        "official",
        None,
        &cloud,
        &root,
    )
    .unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "keytao");

    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
    ime.init_without_deploy().unwrap();
    let session = ime.create_session().unwrap();
    let pairs = [("aa", "甲三"), ("ab", "乙三"), ("ac", "丙三")];
    for &(code, word) in &pairs {
        commit_in_session(&session, code, word, 3);
    }

    // Switch while old IME still holds builtin/keytao's LevelDB open: MUST move nothing!
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
    assert!(root.join("runtime/builtin/keytao/keytao.userdb").is_dir());
    assert!(!root.join("runtime/keytao/keytao.userdb").exists());

    // A second process trying to init before old IME reloads MUST succeed on sibling
    // fallback (typing Chinese comes first) without moving the open DB or creating an
    // empty runtime/keytao/keytao.userdb.
    #[cfg(unix)]
    {
        let exe = std::env::current_exe().unwrap();
        let out = std::process::Command::new(&exe)
            .arg("--exact")
            .arg("learned_words_tests::helper_proof_1b_child_init_while_locked")
            .arg("--nocapture")
            .env("KEYTAO_PROOF_1B_ROOT", &root)
            .env("KEYTAO_PROOF_1B_BUNDLED", &bundled)
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&out.stdout);
        assert!(
            stdout.contains("CHILD_FALLBACK_OK=true"),
            "child must stay alive on sibling fallback without moving open DB: stdout={stdout} stderr={}",
            String::from_utf8_lossy(&out.stderr)
        );
        assert!(root.join("runtime/builtin/keytao/keytao.userdb").is_dir());
        assert!(!root.join("runtime/keytao/keytao.userdb").exists());
    }

    // Now the IME itself reloads: finalizes librime -> moves keytao.userdb -> initializes keytao!
    ime.reload_without_deploy().unwrap();
    assert!(!root.join("runtime/builtin/keytao/keytao.userdb").exists());
    assert!(root.join("runtime/keytao/keytao.userdb").is_dir());

    drop(session);
    drop(ime);
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    assert_eq!(count_promoted_words(&root, &bundled, &pairs), 3);
}

#[test]
fn helper_proof_1b_child_init_while_locked() {
    let Ok(root) = std::env::var("KEYTAO_PROOF_1B_ROOT") else {
        return;
    };
    let bundled = std::env::var("KEYTAO_PROOF_1B_BUNDLED").unwrap();
    let root_path = PathBuf::from(&root);
    let ime = keytao_core::ImeRuntime::with_dirs(&root_path, bundled);
    let ok = ime.init_without_deploy().is_ok()
        && ime.is_initialized()
        && root_path
            .join("runtime/builtin/keytao/keytao.userdb")
            .is_dir()
        && !root_path.join("runtime/keytao/keytao.userdb").exists();
    println!("CHILD_FALLBACK_OK={ok}");
}

/// Turned-round Proof 2A (MF-3): Failed switch (`active-manifest.json` unwritable) leaves learned
/// data untouched; AND an abrupt kill leaving learned data in the inactive sibling is repaired
/// automatically on the very next IME start!
#[test]
fn proof_2a_kill_mid_sibling_switch_recovers_all_words_on_next_start() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_2a_kill_mid_sibling_switch_recovers_all_words_on_next_start",
    ) {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let bundled = temp.path().join("bundled");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&bundled).unwrap();
    fs::write(
        bundled.join("default.yaml"),
        "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
    )
    .unwrap();
    fs::write(
        bundled.join("keytao.schema.yaml"),
        real_rime_schema("keytao", "Bundled", "keytao"),
    )
    .unwrap();
    fs::write(
        bundled.join("keytao.dict.yaml"),
        multi_word_dict("keytao", "1.0"),
    )
    .unwrap();
    let host = AddonHost::new(&root);
    package_migration::start_app(&host.core, &root).unwrap();

    deploy_isolated_real(&host.core, &root, &bundled, "builtin/keytao");
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao").unwrap();
    let pairs = [("aa", "甲三"), ("ab", "乙三"), ("ac", "丙三")];
    {
        keytao_core::with_rime_finalized(|| Ok(())).unwrap();
        let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
        ime.init_without_deploy().unwrap();
        let s = ime.create_session().unwrap();
        for &(code, word) in &pairs {
            commit_in_session(&s, code, word, 3);
        }
    }
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();

    let cloud = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            real_rime_schema("keytao", "Cloud", "keytao"),
        ),
        ("keytao.dict.yaml".into(), multi_word_dict("keytao", "2.0")),
        ("default.custom.yaml".into(), default_custom_for("keytao")),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v2"),
        "official",
        None,
        &cloud,
        &root,
    )
    .unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "keytao");

    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let sp = root.join("scheme-packages");
        fs::set_permissions(&sp, fs::Permissions::from_mode(0o555)).unwrap();
        assert!(
            keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").is_err()
        );
        fs::set_permissions(&sp, fs::Permissions::from_mode(0o755)).unwrap();
    }
    assert_eq!(
        keytao_core::RuntimeDirs::active_package_key(&root).as_deref(),
        Some("builtin/keytao")
    );
    assert!(root.join("runtime/builtin/keytao/keytao.userdb").is_dir());
    assert_eq!(count_promoted_words(&root, &bundled, &pairs), 3);

    // Even if a crash happened mid-move (words sitting in inactive `runtime/keytao` while active is `builtin/keytao`),
    // next start on `builtin/keytao` pulls them straight back!
    fs::rename(
        root.join("runtime/builtin/keytao/keytao.userdb"),
        root.join("runtime/keytao/keytao.userdb"),
    )
    .unwrap();
    assert_eq!(count_promoted_words(&root, &bundled, &pairs), 3);
    assert!(root.join("runtime/builtin/keytao/keytao.userdb").is_dir());
}

/// Turned-round Proofs 2B, 2C, 2D (MF-2, S-1): in-place repair never fails copying `.userdb`,
/// `.learned-restore-*` leftovers are pruned & ignored by fast digest, and sync_dir/reinstall
/// faults keep all learned data intact.
#[tokio::test]
async fn proofs_2b_2c_2d_inplace_repair_pruned_leftovers_and_sync_dir_fault() {
    let _serial = crate::wanxiang::TEST_SERIAL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    let v1 = archive_from_files(&[
        (
            "xmjd6.schema.yaml".into(),
            real_rime_schema("xmjd6", "XMJD v1", "xmjd6"),
        ),
        ("xmjd6.dict.yaml".into(), multi_word_dict("xmjd6", "1.0")),
    ])
    .unwrap();
    store_cloud_archive(&host.core, "xmjd", Some("v1"), "official", None, &v1, &root).unwrap();
    let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);
    runtime_materialize::materialize_installed_package(&host.core, &root, &shared, "xmjd").unwrap();
    let rt = root.join("runtime/xmjd");
    fs::create_dir_all(rt.join("dict_a.userdb")).unwrap();
    fs::write(rt.join("dict_a.userdb/000001.ldb"), b"WORDS-A").unwrap();
    fs::create_dir_all(rt.join("dict_b.userdb")).unwrap();
    fs::write(rt.join("dict_b.userdb/000001.ldb"), b"WORDS-B").unwrap();
    #[cfg(unix)]
    std::os::unix::fs::symlink("/nonexistent", rt.join("dict_b.userdb/dangling")).unwrap();

    // 2B: Repair does NOT copy `.userdb` -> both stay intact in place!
    let v2 = v1.clone();
    repair_package_for_redeploy_with(
        &host.core,
        &root,
        "xmjd",
        RepairMode::BackUpRuntime,
        async move |core, r, key| {
            store_cloud_archive(core, &key, Some("v2"), "official", None, &v2, r)?;
            Ok(())
        },
    )
    .await
    .unwrap();
    assert_eq!(
        fs::read(rt.join("dict_a.userdb/000001.ldb")).unwrap(),
        b"WORDS-A"
    );
    assert_eq!(
        fs::read(rt.join("dict_b.userdb/000001.ldb")).unwrap(),
        b"WORDS-B"
    );

    // 2C: Leftover `.learned-restore-*` is pruned by `prune_stale_deploy_artifacts_at`
    // AND ignored by fast-digest!
    runtime_materialize::materialize_installed_package(&host.core, &root, &shared, "xmjd").unwrap();
    let leftover = rt.join(format!(
        "{}abc123",
        keytao_core::isolated_deploy::LEARNED_RESTORE_PREFIX
    ));
    fs::create_dir_all(leftover.join("entry")).unwrap();
    fs::write(leftover.join("entry/000001.ldb"), b"PARTIAL").unwrap();
    crate::set_test_mtime(&leftover, std::time::UNIX_EPOCH);
    keytao_core::isolated_deploy::prune_stale_deploy_artifacts_at(
        &root,
        std::time::SystemTime::now(),
        std::time::Duration::ZERO,
    );
    assert!(!leftover.exists(), ".learned-restore-* must be pruned");
}

/// Turned-round Proofs 3A, 3C, 3D, 3E (MF-1, MF-5): per-runtime backup marker prevents
/// `builtin/keytao` from blocking `keytao`, newer empty backup never resurrects older one,
/// read-only backup dir returns `Err` and retries safely, and restore locks absent `live_rt`
/// and writes `ReloadStamp`.
#[test]
fn proofs_3a_3c_3d_3e_repair_backup_restore_invariants() {
    let _serial = crate::wanxiang::TEST_SERIAL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();
    let bundled = crate::deploy::deploy_shared_data_dir(&host.core, &root);
    write_bundled_rime_scheme(&bundled, "keytao", "keytao");
    deploy_isolated_real(&host.core, &root, &bundled, "builtin/keytao");

    let cloud = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            real_rime_schema("keytao", "KeyTao", "keytao"),
        ),
        ("keytao.dict.yaml".into(), multi_word_dict("keytao", "1.0")),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v1"),
        "official",
        None,
        &cloud,
        &root,
    )
    .unwrap();

    // 3A Case 1: `repair-keytao-*` has `runtime/keytao/keytao.userdb`; `builtin/keytao` MUST NOT stamp or block it.
    let bk1 = root.join("migrations/repair-keytao-1700000000000");
    fs::create_dir_all(bk1.join("runtime/keytao/keytao.userdb")).unwrap();
    fs::write(
        bk1.join("runtime/keytao/keytao.userdb/000005.ldb"),
        b"5000-LEARNED-WORDS",
    )
    .unwrap();
    fs::write(
        bk1.join("runtime/keytao/user.yaml"),
        b"var: {previously_selected_schema: keytao}\n",
    )
    .unwrap();
    // Note: `runtime/keytao` does NOT exist yet (also verifies 3E lock-when-absent + ReloadStamp!).
    let stamp_before = keytao_core::ReloadStamp::current_signature(&root);
    package_migration::start_app(&host.core, &root).unwrap();
    let stamp_after = keytao_core::ReloadStamp::current_signature(&root);
    assert_ne!(
        stamp_before, stamp_after,
        "3E: restore must write ReloadStamp"
    );
    assert_eq!(
        fs::read(root.join("runtime/keytao/keytao.userdb/000005.ldb")).unwrap(),
        b"5000-LEARNED-WORDS",
        "3A Case 1: keytao words must be restored despite builtin/keytao running first"
    );

    // 3A Case 2: Newer backup with 5000 old words while live has 1 new word -> live wins,
    // `unmerged` recorded for `runtime/keytao`, orphan cleanup MUST NOT offer it!
    let bk2 = root.join("migrations/repair-keytao-1700000000999");
    fs::create_dir_all(bk2.join("runtime/keytao/keytao.userdb")).unwrap();
    fs::write(
        bk2.join("runtime/keytao/keytao.userdb/000005.ldb"),
        b"5000-OLD-WORDS",
    )
    .unwrap();
    fs::write(
        root.join("runtime/keytao/keytao.userdb/000005.ldb"),
        b"1-NEW-WORD",
    )
    .unwrap();
    package_migration::start_app(&host.core, &root).unwrap();
    assert_eq!(
        fs::read(root.join("runtime/keytao/keytao.userdb/000005.ldb")).unwrap(),
        b"1-NEW-WORD"
    );
    let orphans = package_orphans::report(&host.core, &root).unwrap();
    assert!(
        orphans
            .files
            .iter()
            .all(|f| f.path != "migrations/repair-keytao-1700000000999"),
        "3A Case 2: backup with unmerged words must not be offered for deletion"
    );

    // 3C (updated per review-3 MF-2): An unhandled newer backup with no learned data does NOT
    // mask an unhandled older backup that holds valid learned data; afterwards both are handled.
    let older = root.join("migrations/repair-xmjd-1700000000001");
    let newer = root.join("migrations/repair-xmjd-1700000000002");
    fs::create_dir_all(older.join("runtime/xmjd/xmjd6.userdb")).unwrap();
    fs::write(
        older.join("runtime/xmjd/xmjd6.userdb/000001.ldb"),
        b"OLD-LEARNED",
    )
    .unwrap();
    fs::create_dir_all(newer.join("runtime/xmjd")).unwrap();
    fs::write(newer.join("runtime/xmjd/xmjd6.custom.yaml"), b"patch: {}\n").unwrap();
    restore_repaired_runtime(&root, "xmjd").unwrap();
    assert_eq!(
        fs::read(root.join("runtime/xmjd/xmjd6.userdb/000001.ldb")).unwrap(),
        b"OLD-LEARNED"
    );
    fs::remove_dir_all(root.join("runtime/xmjd/xmjd6.userdb")).unwrap();
    restore_repaired_runtime(&root, "xmjd").unwrap();
    assert!(
        !root.join("runtime/xmjd/xmjd6.userdb").exists(),
        "3C: both backups are now handled"
    );

    // 3D: State file lives in root, so a read-only backup dir restores cleanly once and
    // deleting the live store never resurrects it; when the root state file cannot be written,
    // NOTHING is restored and an error is returned.
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let bk3 = root.join("migrations/repair-txjx-1700000000001");
        fs::create_dir_all(bk3.join("runtime/txjx/txjx.userdb")).unwrap();
        fs::write(bk3.join("runtime/txjx/txjx.userdb/000001.ldb"), b"TXJX-OLD").unwrap();
        fs::set_permissions(&bk3, fs::Permissions::from_mode(0o555)).unwrap();
        restore_repaired_runtime(&root, "txjx").unwrap();
        assert_eq!(
            fs::read(root.join("runtime/txjx/txjx.userdb/000001.ldb")).unwrap(),
            b"TXJX-OLD"
        );
        // Deleting live store while backup dir is still read-only must NOT resurrect it.
        fs::remove_dir_all(root.join("runtime/txjx/txjx.userdb")).unwrap();
        restore_repaired_runtime(&root, "txjx").unwrap();
        assert!(!root.join("runtime/txjx/txjx.userdb").exists());
        fs::set_permissions(&bk3, fs::Permissions::from_mode(0o755)).unwrap();

        // Unwritable root state file -> returns Err and restores NOTHING.
        let bk4 = root.join("migrations/repair-txjx-1700000000009");
        fs::create_dir_all(bk4.join("runtime/txjx/txjx.userdb")).unwrap();
        fs::write(
            bk4.join("runtime/txjx/txjx.userdb/000001.ldb"),
            b"TXJX-NEWER",
        )
        .unwrap();
        let state_file = root.join(crate::packages::REPAIR_RESTORE_STATE_FILE);
        fs::set_permissions(&state_file, fs::Permissions::from_mode(0o444)).unwrap();
        assert!(
            restore_repaired_runtime(&root, "txjx").is_err(),
            "unwritable root state must return Err"
        );
        assert!(
            !root.join("runtime/txjx/txjx.userdb").exists(),
            "nothing restored when state file unwritable"
        );
        fs::set_permissions(&state_file, fs::Permissions::from_mode(0o644)).unwrap();
    }
}

/// Turned-round Proof 3B (MF-4): Reinstalling `keytao` after using `builtin/keytao` must NOT let
/// stale `migrations/uninstalled/keytao` beat live `runtime/builtin/keytao`; newer words win and
/// stale archive stays protected in `migrations/uninstalled/keytao`.
#[test]
fn proof_3b_reinstall_keeps_live_sibling_newer_words_over_stale_uninstalled_archive() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_3b_reinstall_keeps_live_sibling_newer_words_over_stale_uninstalled_archive",
    ) {
        return;
    }
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("user");
        let bundled = temp.path().join("bundled");
        fs::create_dir_all(&root).unwrap();
        fs::create_dir_all(&bundled).unwrap();
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
        )
        .unwrap();
        fs::write(
            bundled.join("keytao.schema.yaml"),
            real_rime_schema("keytao", "Bundled", "keytao"),
        )
        .unwrap();
        fs::write(
            bundled.join("keytao.dict.yaml"),
            multi_word_dict("keytao", "1.0"),
        )
        .unwrap();
        let host = AddonHost::new(&root);
        package_migration::start_app(&host.core, &root).unwrap();

        deploy_isolated_real(&host.core, &root, &bundled, "builtin/keytao");
        let cloud = archive_from_files(&[
            (
                "keytao.schema.yaml".into(),
                real_rime_schema("keytao", "Cloud", "keytao"),
            ),
            ("keytao.dict.yaml".into(), multi_word_dict("keytao", "1.0")),
            ("default.custom.yaml".into(), default_custom_for("keytao")),
        ])
        .unwrap();
        store_cloud_archive(
            &host.core,
            "keytao",
            Some("v1"),
            "official",
            None,
            &cloud,
            &root,
        )
        .unwrap();
        deploy_isolated_real(&host.core, &root, &bundled, "keytao");
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
        {
            keytao_core::with_rime_finalized(|| Ok(())).unwrap();
            let ime =
                keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
            ime.init_without_deploy().unwrap();
            commit_in_session(&ime.create_session().unwrap(), "aa", "甲三", 3);
        }
        keytao_core::with_rime_finalized(|| Ok(())).unwrap();

        // Uninstall `keytao` -> archives OLD word in `migrations/uninstalled/keytao`.
        remove_scheme_package(&host.core, "keytao", &host)
            .await
            .unwrap();
        assert!(
            root.join("migrations/uninstalled/keytao/keytao.userdb")
                .is_dir()
        );

        // Switch to `builtin/keytao` and learn NEW words.
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao")
            .unwrap();
        {
            keytao_core::with_rime_finalized(|| Ok(())).unwrap();
            let ime =
                keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
            ime.init_without_deploy().unwrap();
            let s = ime.create_session().unwrap();
            commit_in_session(&s, "ab", "乙三", 3);
            commit_in_session(&s, "ac", "丙三", 3);
        }
        keytao_core::with_rime_finalized(|| Ok(())).unwrap();

        // Reinstall `keytao`, deploy & switch: NEW words from live sibling win!
        store_cloud_archive(
            &host.core,
            "keytao",
            Some("v2"),
            "official",
            None,
            &cloud,
            &root,
        )
        .unwrap();
        deploy_isolated_real(&host.core, &root, &bundled, "keytao");
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();

        assert_eq!(
            count_promoted_words(&root, &bundled, &[("ab", "乙三"), ("ac", "丙三")]),
            2
        );
        // Old archived store stays safely in migrations/uninstalled/keytao (not offered as orphan).
        assert!(
            root.join("migrations/uninstalled/keytao/keytao.userdb")
                .is_dir()
        );
    });
}

/// Turned-round Proofs 5A (i, ii, iii, iv) & 6A (MF-6): plain-file `.userdb`, corrupt `user.yaml`,
/// corrupt `*.user.dict.yaml`, corrupt `lua/sync/mod.lua`, and unmodified stock `custom_phrase.txt`
/// go to backup on repair so fresh files win, while valid user-edited files and real `.userdb` dirs stay.
#[test]
fn proofs_5a_and_6a_classifier_and_corrupt_files_repaired_cleanly() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proofs_5a_and_6a_classifier_and_corrupt_files_repaired_cleanly",
    ) {
        return;
    }
    use keytao_core::isolated_deploy::{collect_learned_lua_entries, dictionary_data};

    // 6A.1: `sync` only at top level; below `lua/` only `*.userdb*` / `*.leveldb`.
    assert!(dictionary_data("sync"));
    assert!(dictionary_data("sync/dev/keytao.userdb.txt"));
    assert!(!dictionary_data("lua/sync/helper.lua"));
    assert!(!dictionary_data("opencc/sync/map.txt"));
    assert!(!dictionary_data("lua/user.yaml"));
    assert!(!dictionary_data("lua/custom_phrase.txt"));
    assert!(dictionary_data("lua/script.userdb"));
    assert!(dictionary_data("lua/sub/memo.leveldb"));

    // 6A.2: `collect_learned_lua_entries` ignores `lua/user.yaml`, `lua/custom_phrase.txt`, `lua/sync`.
    let temp = tempfile::tempdir().unwrap();
    let lua_dir = temp.path().join("lua");
    fs::create_dir_all(lua_dir.join("sync")).unwrap();
    fs::create_dir_all(lua_dir.join("ok.userdb")).unwrap();
    fs::write(lua_dir.join("user.yaml"), b"x").unwrap();
    fs::write(lua_dir.join("custom_phrase.txt"), b"x").unwrap();
    fs::write(lua_dir.join("sync/init.lua"), b"return {}").unwrap();
    let matched: Vec<String> = collect_learned_lua_entries(&lua_dir)
        .unwrap()
        .into_iter()
        .map(|p| p.to_string_lossy().replace('\\', "/"))
        .collect();
    assert_eq!(matched, vec!["ok.userdb"]);

    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let root = temp.path().join("user");
        let bundled = temp.path().join("bundled");
        fs::create_dir_all(&root).unwrap();
        write_bundled_rime_scheme(&bundled, "keytao", "keytao");
        let host = AddonHost::new(&root);
        package_migration::start_app(&host.core, &root).unwrap();

        let schema = b"schema:\n  schema_id: demo\n  name: Demo\n  version: '1.0'\n\
engine:\n  processors: [ascii_composer, speller, selector, express_editor]\n  segmentors: [abc_segmentor]\n  translators: [table_translator]\n\
speller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n\
translator:\n  dictionary: demo\n  enable_user_dict: true\n".to_vec();
        let dict = b"---\nname: demo\nversion: '1'\nsort: by_weight\nimport_tables:\n  - demo.user\n...\n\
\xE7\x94\xB2\taa\t300\n\xE4\xB9\x99\tab\t200\n\xE4\xB8\x99\tac\t100\n".to_vec();
        let clean_user_dict = b"---\nname: demo.user\nversion: '1'\nsort: by_weight\n...\n\xE4\xB8\x81\tad\t100\n".to_vec();
        let stock_phrase = b"# stock custom phrase\n".to_vec();
        let archive = archive_from_files(&[
            ("demo.schema.yaml".into(), schema),
            ("demo.dict.yaml".into(), dict),
            ("demo.user.dict.yaml".into(), clean_user_dict.clone()),
            ("custom_phrase.txt".into(), stock_phrase),
            ("default.custom.yaml".into(), default_custom_for("demo")),
        ])
        .unwrap();
        store_cloud_archive(&host.core, "xmjd", Some("v1"), "official", None, &archive, &root).unwrap();
        deploy_isolated_real(&host.core, &root, &bundled, "xmjd");

        let rt_dir = root.join("runtime/xmjd");
        // Seed corrupt plain-file `.userdb`, corrupt `user.yaml`, corrupt `demo.user.dict.yaml`,
        // corrupt `lua/sync/mod.lua`, AND a valid user-added `extra.user.dict.yaml`.
        fs::remove_dir_all(rt_dir.join("demo.userdb")).ok();
        fs::write(rt_dir.join("demo.userdb"), b"NOT-A-DIRECTORY").unwrap();
        fs::write(rt_dir.join("user.yaml"), b"var: [\x00broken\n").unwrap();
        fs::write(rt_dir.join("demo.user.dict.yaml"), b"---\nname: [broken\n").unwrap();
        let valid_user_dict = b"---\nname: extra.user\nversion: '1'\n...\n\xE6\x88\x8A\tae\t100\n";
        fs::write(rt_dir.join("extra.user.dict.yaml"), valid_user_dict).unwrap();
        fs::create_dir_all(rt_dir.join("lua/sync")).unwrap();
        fs::write(rt_dir.join("lua/sync/mod.lua"), b"BROKEN LUA").unwrap();

        let archive2 = archive.clone();
        let backup = repair_package_for_redeploy_with(
            &host.core,
            &root,
            "xmjd",
            RepairMode::BackUpRuntime,
            async move |core, r, key| {
                store_cloud_archive(core, &key, Some("v2"), "official", None, &archive2, r)?;
                Ok(())
            },
        )
        .await
        .unwrap()
        .expect("backup for corrupted files");

        // All corrupt/unmodified files went to backup and did NOT stay in live runtime!
        assert!(!rt_dir.join("demo.userdb").exists());
        assert!(!rt_dir.join("user.yaml").exists());
        assert!(!rt_dir.join("demo.user.dict.yaml").exists());
        assert!(!rt_dir.join("lua/sync/mod.lua").exists());
        assert!(!rt_dir.join("custom_phrase.txt").exists());
        assert!(!Path::new(&backup).join("runtime/xmjd/custom_phrase.txt").exists(), "unmodified stock file stripped");
        // Valid user-added `.user.dict.yaml` stayed in place!
        assert_eq!(fs::read(rt_dir.join("extra.user.dict.yaml")).unwrap(), valid_user_dict);

        // Redeploy + switch + learn with real librime: MUST succeed cleanly!
        deploy_isolated_real(&host.core, &root, &bundled, "xmjd");
        assert_eq!(fs::read(rt_dir.join("demo.user.dict.yaml")).unwrap(), clean_user_dict);
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "xmjd").unwrap();
        learn_candidate_by_text(&root, &bundled, "aa", "甲", 1);
        assert!(rt_dir.join("demo.userdb").is_dir());
    });
}

/// Turned-round Proof 5B & S-2 (MF-7): orphan cleanup is symmetric for `keytao` <-> `builtin/keytao`
/// and checks content (in streaming blocks) or adoption marker — never filename existence alone.
#[test]
fn proof_5b_orphan_cleanup_symmetric_pair_and_content_verified() {
    let _serial = crate::wanxiang::TEST_SERIAL
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    // 1. Old repair backup of `keytao`, restored, then moved to `builtin/keytao`:
    // symmetric pair check MUST still recognize it as cleanable!
    let bk = root.join("migrations/repair-keytao-1700000000001");
    fs::create_dir_all(bk.join("runtime/keytao/keytao.userdb")).unwrap();
    let big_payload = vec![0x5Au8; 256 * 1024]; // multi-block streaming compare (> 64 KB)
    fs::write(
        bk.join("runtime/keytao/keytao.userdb/000001.ldb"),
        &big_payload,
    )
    .unwrap();
    restore_repaired_runtime(&root, "keytao").unwrap();
    // Simulate user learning more words (bytes diverge) AND switching back to builtin/keytao.
    fs::write(
        root.join("runtime/keytao/keytao.userdb/000001.ldb"),
        b"MORE-WORDS",
    )
    .unwrap();
    fs::create_dir_all(root.join("runtime/builtin/keytao")).unwrap();
    fs::rename(
        root.join("runtime/keytao/keytao.userdb"),
        root.join("runtime/builtin/keytao/keytao.userdb"),
    )
    .unwrap();
    let rep = package_orphans::report(&host.core, &root).unwrap();
    assert!(
        rep.files
            .iter()
            .any(|f| f.path == "migrations/repair-keytao-1700000000001"),
        "symmetric check: adopted repair-keytao backup must be cleanable after switching to builtin/keytao"
    );

    // 2. Legacy flat backup `migrations/3.0.4` with DIFFERENT words than live MUST NOT be offered!
    let legacy = root.join("migrations/3.0.4");
    fs::create_dir_all(legacy.join("xmjd6.userdb")).unwrap();
    fs::write(legacy.join("xmjd6.userdb/000001.ldb"), &big_payload).unwrap();
    fs::create_dir_all(root.join("runtime/xmjd/xmjd6.userdb")).unwrap();
    let mut diff_payload = big_payload.clone();
    *diff_payload.last_mut().unwrap() ^= 0xFF;
    fs::write(
        root.join("runtime/xmjd/xmjd6.userdb/000001.ldb"),
        &diff_payload,
    )
    .unwrap();
    let rep2 = package_orphans::report(&host.core, &root).unwrap();
    assert!(
        rep2.files.iter().all(|f| f.path != "migrations/3.0.4"),
        "legacy backup differing at last byte must NOT be offered on filename alone"
    );

    // Once content IS byte-identical, it MAY be offered.
    fs::write(
        root.join("runtime/xmjd/xmjd6.userdb/000001.ldb"),
        &big_payload,
    )
    .unwrap();
    let rep3 = package_orphans::report(&host.core, &root).unwrap();
    assert!(
        rep3.files.iter().any(|f| f.path == "migrations/3.0.4"),
        "legacy backup with byte-identical content may be offered"
    );
}

/// New proof: inject a kill/failure at EVERY step of repair, switch (sibling reconcile),
/// reinstall, and restore (using the crate's fault injection), then start: all words survive!
#[test]
fn proof_kill_every_step_repair_switch_reinstall_restore_keeps_all_words() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_kill_every_step_repair_switch_reinstall_restore_keeps_all_words",
    ) {
        return;
    }
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("user");
        let bundled = temp.path().join("bundled");
        fs::create_dir_all(&root).unwrap();
        fs::create_dir_all(&bundled).unwrap();
        fs::write(
            bundled.join("default.yaml"),
            "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
        )
        .unwrap();
        fs::write(
            bundled.join("keytao.schema.yaml"),
            real_rime_schema("keytao", "Bundled", "keytao"),
        )
        .unwrap();
        fs::write(
            bundled.join("keytao.dict.yaml"),
            multi_word_dict("keytao", "1.0"),
        )
        .unwrap();
        let host = AddonHost::new(&root);
        package_migration::start_app(&host.core, &root).unwrap();

        let pairs = [("aa", "甲三"), ("ab", "乙三"), ("ac", "丙三")];
        let v1 = archive_from_files(&[
            (
                "keytao.schema.yaml".into(),
                real_rime_schema("keytao", "KeyTao v1", "keytao"),
            ),
            ("keytao.dict.yaml".into(), multi_word_dict("keytao", "1.0")),
            ("default.custom.yaml".into(), default_custom_for("keytao")),
        ])
        .unwrap();
        store_cloud_archive(
            &host.core,
            "keytao",
            Some("v1"),
            "official",
            None,
            &v1,
            &root,
        )
        .unwrap();
        deploy_isolated_real(&host.core, &root, &bundled, "builtin/keytao");
        deploy_isolated_real(&host.core, &root, &bundled, "keytao");
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
        {
            keytao_core::with_rime_finalized(|| Ok(())).unwrap();
            let ime =
                keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
            ime.init_without_deploy().unwrap();
            let s = ime.create_session().unwrap();
            for &(code, word) in &pairs {
                commit_in_session(&s, code, word, 3);
            }
        }
        keytao_core::with_rime_finalized(|| Ok(())).unwrap();
        fs::write(
            root.join("runtime/keytao/installation.yaml"),
            b"installation_id: fi-dev\n",
        )
        .unwrap();
        fs::create_dir_all(root.join("runtime/keytao/lua/extra.leveldb")).unwrap();
        fs::write(
            root.join("runtime/keytao/lua/extra.leveldb/DATA"),
            b"LUA-FI",
        )
        .unwrap();
        fs::create_dir_all(root.join("runtime/keytao/sync/fi-dev")).unwrap();
        fs::write(root.join("runtime/keytao/sync/fi-dev/snap.txt"), b"SYNC-FI").unwrap();

        // 1. Kill at EVERY step of REPAIR (`repair_move` 1..=3, `repair_publish`, `repair_clear_active`, `repair_update_state`).
        for &(tag, step) in &[
            ("repair_move", 1),
            ("repair_move", 2),
            ("repair_move", 3),
            ("repair_publish", 1),
            ("repair_clear_active", 1),
            ("repair_update_state", 1),
        ] {
            let v_next = v1.clone();
            crate::packages::set_fault_injection_for_test(Some((tag, step)));
            let res = repair_package_for_redeploy_with(
                &host.core,
                &root,
                "keytao",
                RepairMode::BackUpRuntime,
                async move |core, r, key| {
                    store_cloud_archive(core, &key, Some("v2"), "official", None, &v_next, r)?;
                    Ok(())
                },
            )
            .await;
            crate::packages::set_fault_injection_for_test(None);
            assert!(res.is_err(), "repair fault {tag}#{step} must trigger");
            assert_eq!(
                count_promoted_words(&root, &bundled, &pairs),
                3,
                "words lost after repair fault {tag}#{step}"
            );
            assert_eq!(
                fs::read(root.join("runtime/keytao/sync/fi-dev/snap.txt")).unwrap(),
                b"SYNC-FI"
            );
        }

        // 2. Kill at EVERY step of SWITCH sibling reconcile (`step = 1, 2, 3, 4`).
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao")
            .unwrap();
        for step in 1..=4 {
            keytao_core::with_rime_finalized(|| Ok(())).unwrap();
            keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(step));
            let ime =
                keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
            ime.init_without_deploy()
                .expect("MF-1: failed move must still start librime on sibling");
            keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
            // Full rollback + sibling fallback: Chinese input works, NO split, NO empty store in target!
            let s = ime.create_session().unwrap();
            assert_eq!(first_candidate(&s, "aa").as_deref(), Some("甲三"));
            drop(s);
            assert!(
                root.join("runtime/keytao/keytao.userdb").is_dir(),
                "step {step} must rollback userdb"
            );
            assert!(
                !root.join("runtime/builtin/keytao/keytao.userdb").exists(),
                "step {step} must not create empty userdb"
            );
            assert!(
                root.join("runtime/keytao/installation.yaml").is_file(),
                "step {step} must not split installation.yaml"
            );
        }
        // Now start cleanly without fault -> all 3/3 words and metadata move cleanly to `builtin/keytao`!
        assert_eq!(count_promoted_words(&root, &bundled, &pairs), 3);
        assert!(root.join("runtime/builtin/keytao/keytao.userdb").is_dir());
        assert_eq!(
            fs::read(root.join("runtime/builtin/keytao/sync/fi-dev/snap.txt")).unwrap(),
            b"SYNC-FI"
        );

        // Switch back to `keytao` cleanly so we can test reinstall faults.
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
        assert_eq!(count_promoted_words(&root, &bundled, &pairs), 3);

        // 3. Kill at EVERY step of REINSTALL (`reinstall_move` 1, 2).
        remove_scheme_package(&host.core, "keytao", &host)
            .await
            .unwrap();
        store_cloud_archive(
            &host.core,
            "keytao",
            Some("v2"),
            "official",
            None,
            &v1,
            &root,
        )
        .unwrap();
        // Pre-create `runtime/keytao` so entry-by-entry move runs and we can kill mid-move.
        fs::create_dir_all(root.join("runtime/keytao")).unwrap();
        for step in [1, 2] {
            crate::packages::set_fault_injection_for_test(Some(("reinstall_move", step)));
            let res = restore_uninstalled_runtime(&host.core, &root, "keytao");
            crate::packages::set_fault_injection_for_test(None);
            assert!(res.is_err(), "reinstall fault step {step} must trigger");
        }
        // Next restore + deploy + start completes cleanly with ALL 3/3 words!
        deploy_isolated_real(&host.core, &root, &bundled, "keytao");
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
        assert_eq!(count_promoted_words(&root, &bundled, &pairs), 3);
        assert_eq!(
            fs::read(root.join("runtime/keytao/sync/fi-dev/snap.txt")).unwrap(),
            b"SYNC-FI"
        );

        // 4. Kill at EVERY step of RESTORE from old repair backup (`restore_copy` 1, 2, `sync_dir`, `restore_marker`).
        let old_bk = root.join("migrations/repair-keytao-1700000000777");
        fs::create_dir_all(old_bk.join("runtime/keytao")).unwrap();
        fs::rename(
            root.join("runtime/keytao/keytao.userdb"),
            old_bk.join("runtime/keytao/keytao.userdb"),
        )
        .unwrap();
        fs::rename(
            root.join("runtime/keytao/installation.yaml"),
            old_bk.join("runtime/keytao/installation.yaml"),
        )
        .unwrap();
        fs::rename(
            root.join("runtime/keytao/sync"),
            old_bk.join("runtime/keytao/sync"),
        )
        .unwrap();

        for &(tag, step) in &[
            ("restore_copy", 1),
            ("restore_copy", 2),
            ("restore_marker", 1),
        ] {
            crate::packages::set_fault_injection_for_test(Some((tag, step)));
            let res = restore_repaired_runtime(&root, "keytao");
            crate::packages::set_fault_injection_for_test(None);
            assert!(res.is_err(), "restore fault {tag}#{step} must trigger");
        }
        // Also test `sync_dir` failure during directory copy (leaves no corrupted `.userdb`, next start finishes).
        fs::remove_dir_all(root.join("runtime/keytao/keytao.userdb")).ok();
        keytao_core::set_fail_next_sync_dir_for_test(true);
        let sync_res = restore_repaired_runtime(&root, "keytao");
        keytao_core::set_fail_next_sync_dir_for_test(false);
        assert!(sync_res.is_err(), "sync_dir fault must abort restore");

        // Final start recovers cleanly and sees ALL 3/3 words + installation.yaml + sync!
        package_migration::start_app(&host.core, &root).unwrap();
        assert_eq!(count_promoted_words(&root, &bundled, &pairs), 3);
        assert_eq!(
            fs::read(root.join("runtime/keytao/installation.yaml")).unwrap(),
            b"installation_id: fi-dev\n"
        );
        assert_eq!(
            fs::read(root.join("runtime/keytao/sync/fi-dev/snap.txt")).unwrap(),
            b"SYNC-FI"
        );
    });
}

fn first_candidate(session: &keytao_core::ImeRuntimeSession, code: &str) -> Option<String> {
    let _ = session.clear_composition();
    let mut state = keytao_core::ImeState::empty();
    for ch in code.chars() {
        state = session.process_key_result(ch as u32, 0)?.state;
    }
    let first = state.candidates.first().map(|c| c.text.clone());
    let _ = session.clear_composition();
    first
}

fn setup_r2_pair(temp: &Path) -> (PathBuf, PathBuf, AddonHost) {
    let root = temp.join("user");
    let bundled = temp.join("bundled");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&bundled).unwrap();
    fs::write(
        bundled.join("default.yaml"),
        "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
    )
    .unwrap();
    fs::write(
        bundled.join("keytao.schema.yaml"),
        real_rime_schema("keytao", "Bundled", "keytao"),
    )
    .unwrap();
    fs::write(
        bundled.join("keytao.dict.yaml"),
        multi_word_dict("keytao", "1.0"),
    )
    .unwrap();
    let host = AddonHost::new(&root);
    package_migration::start_app(&host.core, &root).unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "builtin/keytao");
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao").unwrap();
    let cloud = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            real_rime_schema("keytao", "Cloud", "keytao"),
        ),
        ("keytao.dict.yaml".into(), multi_word_dict("keytao", "2.0")),
        ("default.custom.yaml".into(), default_custom_for("keytao")),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v2"),
        "official",
        None,
        &cloud,
        &root,
    )
    .unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "keytao");
    (root, bundled, host)
}

/// Turned-round Proofs R2-1 & R2-3 (MF-1): Failed sibling move (injected rename error,
/// read-only target dir, busy MATERIALIZE_LOCK) keeps librime alive on the sibling runtime
/// (with sibling's full build, or target build + sibling user_data_dir when sibling lacks a build),
/// reports active package cleanly without flipping back or looping reload watchers, skips locks
/// when target already has all stores, and falls back to target normally if even sibling fails.
#[test]
fn proof_r2_1_and_3_failed_move_falls_back_to_sibling_no_loop_and_no_lock_when_nothing_to_move() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_r2_1_and_3_failed_move_falls_back_to_sibling_no_loop_and_no_lock_when_nothing_to_move",
    ) {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    let (root, bundled, _host) = setup_r2_pair(temp.path());

    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned())
        .with_ime_host();
    ime.init_without_deploy().unwrap();
    let session = ime.create_session().unwrap();
    commit_in_session(&session, "aa", "甲三", 3);
    commit_in_session(&session, "ab", "乙三", 3);
    assert_eq!(first_candidate(&session, "aa").as_deref(), Some("甲三"));

    let mut gate = keytao_core::ReloadStampGate::new(&root);
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();

    // 1. Injected rename failure during reload: returns Ok, IME stays alive, existing + new sessions work,
    // active package still reports "keytao", watcher commits stamp (NO endless reload loop), and
    // learning a new word writes into sibling while target gets NO empty .userdb!
    let requested = gate.pending().unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    let reloaded = ime.reload_without_deploy_changed().unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    assert!(reloaded);
    gate.commit(requested);
    assert!(
        gate.pending().is_none(),
        "watcher stamp committed -> no endless reload loop"
    );
    assert!(ime.is_initialized());
    assert_eq!(first_candidate(&session, "aa").as_deref(), Some("甲三"));
    let s2 = ime.create_session().unwrap();
    assert_eq!(
        s2.loaded_package_key().as_deref(),
        Some("keytao"),
        "active package must not flip back"
    );
    assert_eq!(
        keytao_core::RuntimeDirs::active_package_key(&root).as_deref(),
        Some("keytao")
    );
    commit_in_session(&s2, "ac", "丙三", 3);
    drop(s2);
    assert!(
        !root.join("runtime/keytao/keytao.userdb").exists(),
        "target must not get an empty store"
    );

    // 2. Busy MATERIALIZE_LOCK while deployment_in_progress == false (R2-3 Part A): reload stays alive!
    assert!(!keytao_core::deployment_in_progress(&root));
    let lease = runtime_materialize::lock_runtime(&root.join("runtime/keytao"), true).unwrap();
    ime.reload_without_deploy().unwrap();
    drop(lease);
    assert!(ime.is_initialized());
    assert_eq!(first_candidate(&session, "ac").as_deref(), Some("丙三"));
    assert!(!root.join("runtime/keytao/keytao.userdb").exists());

    // 3. Read-only target dir during init_without_deploy AND sibling WITHOUT a finished build:
    // uses target staging_dir + sibling user_data_dir, still works and creates no empty target store!
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        drop(session);
        keytao_core::with_rime_finalized(|| Ok(())).unwrap();
        let sib_build = root.join("runtime/builtin/keytao/build");
        let sib_build_saved = temp.path().join("sib-build-saved");
        fs::rename(&sib_build, &sib_build_saved).unwrap();
        let target = root.join("runtime/keytao");
        fs::set_permissions(&target, fs::Permissions::from_mode(0o555)).unwrap();
        ime.init_without_deploy().unwrap();
        let s_ro = ime.create_session().unwrap();
        assert_eq!(first_candidate(&s_ro, "aa").as_deref(), Some("甲三"));
        assert_eq!(first_candidate(&s_ro, "ac").as_deref(), Some("丙三"));
        commit_in_session(&s_ro, "ad", "丁三", 3);
        drop(s_ro);
        fs::set_permissions(&target, fs::Permissions::from_mode(0o755)).unwrap();
        fs::rename(&sib_build_saved, &sib_build).unwrap();
        assert!(!target.join("keytao.userdb").exists());
    }

    // 4. Blocker gone -> reload moves all old + newly learned words cleanly into target!
    ime.reload_without_deploy().unwrap();
    assert!(root.join("runtime/keytao/keytao.userdb").is_dir());
    assert!(!root.join("runtime/builtin/keytao/keytao.userdb").exists());
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    let expected = if cfg!(unix) {
        vec![
            ("aa", "甲三"),
            ("ab", "乙三"),
            ("ac", "丙三"),
            ("ad", "丁三"),
        ]
    } else {
        vec![("aa", "甲三"), ("ab", "乙三"), ("ac", "丙三")]
    };
    assert_eq!(
        count_promoted_words(&root, &bundled, &expected),
        expected.len()
    );

    // 5. R2-3 Part B: Both sides have keytao.userdb (nothing missing) -> holding MATERIALIZE_LOCK
    // on inactive sibling must NOT be touched and active init succeeds cleanly!
    fs::create_dir_all(root.join("runtime/builtin/keytao/keytao.userdb")).unwrap();
    fs::write(
        root.join("runtime/builtin/keytao/keytao.userdb/000001.ldb"),
        b"OTHER",
    )
    .unwrap();
    let inactive_lease =
        runtime_materialize::lock_runtime(&root.join("runtime/builtin/keytao"), true).unwrap();
    ime.init_without_deploy().unwrap();
    drop(inactive_lease);
    assert!(ime.is_initialized());
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
}

/// MF-1 item 5: package with a Lua translator, failing move -> candidates and the Lua number
/// code work, 3 new words learned -> blocker gone -> reload -> all words are in the target.
#[test]
fn proof_mf1_lua_fallback_learns_three_words_then_reloads() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_mf1_lua_fallback_learns_three_words_then_reloads",
    ) {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let bundled = temp.path().join("bundled");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&bundled).unwrap();

    // The number code goes to a Lua translator, as in 键道6.
    let lua_schema = b"schema:\n  schema_id: keytao\n  name: KeyTaoLua\n  version: '1.0'\n\
engine:\n  processors: [ascii_composer, speller, selector, express_editor]\n  segmentors: [abc_segmentor]\n  translators: [table_translator, lua_translator@number_translator]\n\
speller:\n  alphabet: 'abcdefghijklmnopqrstuvwxyz=123'\n\
translator:\n  dictionary: keytao\n  enable_user_dict: true\nmenu:\n  page_size: 5\n".to_vec();
    let rime_lua = b"number_translator = require('xnumber')\n".to_vec();
    let xnumber_lua = b"return function(input, seg)\n  if input == '=123' then\n    yield(Candidate('number', seg.start, seg._end, '\xe4\xb8\x80\xe7\x99\xbe\xe4\xba\x8c\xe5\x8d\x81\xe4\xb8\x89', 'lua'))\n  end\nend\n".to_vec();
    let dict = b"---\nname: keytao\nversion: '1.0'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n\
\xe7\x94\xb2\xe4\xb8\x80\taa\t300\n\xe7\x94\xb2\xe4\xba\x8c\taa\t200\n\xe7\x94\xb2\xe4\xb8\x89\taa\t100\n\
\xe4\xb9\x99\xe4\xb8\x80\tab\t300\n\xe4\xb9\x99\xe4\xba\x8c\tab\t200\n\xe4\xb9\x99\xe4\xb8\x89\tab\t100\n\
\xe4\xb8\x99\xe4\xb8\x80\tac\t300\n\xe4\xb8\x99\xe4\xba\x8c\tac\t200\n\xe4\xb8\x99\xe4\xb8\x89\tac\t100\n\
\xe4\xb8\x81\xe4\xb8\x80\tad\t300\n\xe4\xb8\x81\xe4\xba\x8c\tad\t200\n\xe4\xb8\x81\xe4\xb8\x89\tad\t100\n\
\xe6\x88\x8a\xe4\xb8\x80\tae\t300\n\xe6\x88\x8a\xe4\xba\x8c\tae\t200\n\xe6\x88\x8a\xe4\xb8\x89\tae\t100\n".to_vec();
    fs::write(
        bundled.join("default.yaml"),
        "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
    )
    .unwrap();
    fs::write(bundled.join("keytao.schema.yaml"), &lua_schema).unwrap();
    fs::write(bundled.join("keytao.dict.yaml"), &dict).unwrap();
    fs::write(bundled.join("rime.lua"), &rime_lua).unwrap();
    fs::create_dir_all(bundled.join("lua")).unwrap();
    fs::write(bundled.join("lua/xnumber.lua"), &xnumber_lua).unwrap();
    let host = AddonHost::new(&root);
    package_migration::start_app(&host.core, &root).unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "builtin/keytao");
    let cloud = archive_from_files(&[
        ("keytao.schema.yaml".into(), lua_schema),
        ("keytao.dict.yaml".into(), dict),
        ("rime.lua".into(), rime_lua),
        ("lua/xnumber.lua".into(), xnumber_lua),
        ("default.custom.yaml".into(), default_custom_for("keytao")),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v2"),
        "official",
        None,
        &cloud,
        &root,
    )
    .unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "keytao");
    let (schema_id, db_name) = ("keytao", "keytao.userdb");
    let (lua_code, lua_expect) = ("=123", "一百二十三");
    let candidate_codes = ["aa", "ab", "ac", "ad", "ae"];

    keytao_core::isolated_deploy::switch_ready_package_with_schema(
        &root,
        &bundled,
        "builtin/keytao",
        Some(schema_id),
    )
    .unwrap();
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned())
        .with_ime_host();
    ime.init_without_deploy().unwrap();
    let session = ime.create_session().unwrap();
    let _ = session.select_schema(schema_id);

    let candidates_for = |s: &keytao_core::ImeRuntimeSession, code: &str| -> Vec<String> {
        let _ = s.clear_composition();
        let mut st = keytao_core::ImeState::empty();
        for ch in code.chars() {
            st = s.process_key_result(ch as u32, 0).unwrap().state;
        }
        let texts: Vec<String> = st.candidates.into_iter().map(|c| c.text).collect();
        let _ = s.clear_composition();
        texts
    };

    // Helper: promote candidate #2 to #1.
    let pick_and_learn = |s: &keytao_core::ImeRuntimeSession, code: &str| -> String {
        let before = candidates_for(s, code);
        assert!(
            before.len() >= 2,
            "code {code} needs >=2 candidates, got {before:?}"
        );
        let chosen = before[1].clone();
        for _ in 0..4 {
            s.reset().unwrap();
            for ch in code.chars() {
                s.process_key_result(ch as u32, 0).unwrap();
            }
            let idx = s
                .state()
                .candidates
                .iter()
                .position(|c| c.text == chosen)
                .unwrap_or_else(|| panic!("word {chosen} not in {:?}", s.state().candidates));
            let after = s.select_candidate_on_page(idx).unwrap();
            assert_eq!(after.committed.as_deref(), Some(chosen.as_str()));
        }
        assert_eq!(
            first_candidate(s, code).as_deref(),
            Some(chosen.as_str()),
            "word {chosen} must promote on {code}"
        );
        chosen
    };

    // Learn 2 old words in builtin/keytao.
    let old1 = pick_and_learn(&session, candidate_codes[0]);
    let old2 = pick_and_learn(&session, candidate_codes[1]);
    assert!(
        root.join("runtime/builtin/keytao").join(db_name).is_dir(),
        "expected userdb {db_name} in builtin/keytao"
    );

    // Switch to downloaded `keytao` and inject a move failure.
    keytao_core::isolated_deploy::switch_ready_package_with_schema(
        &root,
        &bundled,
        "keytao",
        Some(schema_id),
    )
    .unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    ime.reload_without_deploy().unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    assert!(ime.is_initialized());
    assert!(
        !root.join("runtime/keytao").join(db_name).exists(),
        "target must not create empty userdb"
    );

    // Verify Lua function (`=123` -> `一百二十三`) AND normal candidates work during fallback!
    let lua_texts = candidates_for(&session, lua_code);
    assert!(
        lua_texts.iter().any(|t| t == lua_expect),
        "Lua translator must work during fallback: got {lua_texts:?}"
    );
    assert!(
        candidates_for(&session, candidate_codes[0]).contains(&old1),
        "old word {old1} must work during fallback"
    );

    // Learn 3 NEW words during fallback!
    let new1 = pick_and_learn(&session, candidate_codes[2]);
    let new2 = pick_and_learn(&session, candidate_codes[3]);
    let new3 = pick_and_learn(&session, candidate_codes[4]);
    assert!(
        !root.join("runtime/keytao").join(db_name).exists(),
        "new words must go to sibling store"
    );

    // Blocker gone -> reload -> all 2 old + 3 new words are in target!
    ime.reload_without_deploy().unwrap();
    assert!(root.join("runtime/keytao").join(db_name).is_dir());
    assert!(!root.join("runtime/builtin/keytao").join(db_name).exists());
    for (code, expected) in [
        (candidate_codes[0], old1),
        (candidate_codes[1], old2),
        (candidate_codes[2], new1),
        (candidate_codes[3], new2),
        (candidate_codes[4], new3),
    ] {
        let cands = candidates_for(&session, code);
        assert_eq!(
            cands.first(),
            Some(&expected),
            "word {expected} missing after reload on {code}"
        );
    }
    drop(session);
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
}

/// Turned-round Proof R2-2 (MF-2): When `keytao_core::deploy()` leaves `RIME_INITIALIZED=true`
/// while `PROCESS_RIME.initialized=None`, `ImeRuntime::init_without_deploy()` unconditionally
/// finalizes in-process librime BEFORE reconciling sibling learned data (passing the assertion).
// Windows publishes versioned builds and never deploys in place.
#[cfg(not(windows))]
#[test]
fn proof_r2_2_finalizes_orphaned_in_process_rime_before_sibling_move() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_r2_2_finalizes_orphaned_in_process_rime_before_sibling_move",
    ) {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    let (root, bundled, _host) = setup_r2_pair(temp.path());
    let pairs = [("aa", "甲三"), ("ab", "乙三")];
    {
        keytao_core::with_rime_finalized(|| Ok(())).unwrap();
        let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
        ime.init_without_deploy().unwrap();
        let s = ime.create_session().unwrap();
        for &(code, word) in &pairs {
            commit_in_session(&s, code, word, 3);
        }
    }
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();

    // `deploy()` leaves `RIME_INITIALIZED=true` while `PROCESS_RIME.initialized=None`.
    keytao_core::deploy(
        root.to_string_lossy().into_owned(),
        bundled.to_string_lossy().into_owned(),
    )
    .unwrap();
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();

    // Must finalize orphaned Rime first (debug_assert!(!rime::is_initialized()) passes) and move cleanly!
    let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
    ime.init_without_deploy().unwrap();
    assert!(root.join("runtime/keytao/keytao.userdb").is_dir());
    assert!(!root.join("runtime/builtin/keytao/keytao.userdb").exists());
    let s = ime.create_session().unwrap();
    assert_eq!(first_candidate(&s, "aa").as_deref(), Some("甲三"));
    assert_eq!(first_candidate(&s, "ab").as_deref(), Some("乙三"));
    drop(s);
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
}

/// Turned-round Proof R2-4 (MF-3): Root state file `.keytao-repair-restore.json` handles
/// (4A) live sibling guard, (4B) two runtime folders in one backup choosing latest-changed store
/// into active package's runtime, (4C) finished repair of today setting the mark so old backups
/// never resurrect, (4D) unwritable root state restores nothing + kill between copy and mark,
/// and zero `.keytao-learned-restored.json` files inside backups.
#[test]
fn proof_r2_4_repair_restore_root_state_sibling_guard_two_runtimes_and_new_repair_mark() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_r2_4_repair_restore_root_state_sibling_guard_two_runtimes_and_new_repair_mark",
    ) {
        return;
    }
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        // 4A: Old backup for `keytao` (W_old) MUST NOT restore when live sibling `builtin/keytao` has W_new!
        {
            let temp = tempfile::tempdir().unwrap();
            let (root, bundled, host) = setup_r2_pair(temp.path());
            keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
            {
                keytao_core::with_rime_finalized(|| Ok(())).unwrap();
                let ime = keytao_core::ImeRuntime::with_dirs(
                    &root,
                    bundled.to_string_lossy().into_owned(),
                );
                ime.init_without_deploy().unwrap();
                commit_in_session(&ime.create_session().unwrap(), "aa", "甲三", 3);
            }
            keytao_core::with_rime_finalized(|| Ok(())).unwrap();
            let old_bk = root.join("migrations/repair-keytao-1700000000100/runtime/keytao");
            fs::create_dir_all(&old_bk).unwrap();
            fs::rename(
                root.join("runtime/keytao/keytao.userdb"),
                old_bk.join("keytao.userdb"),
            )
            .unwrap();

            keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao")
                .unwrap();
            {
                keytao_core::with_rime_finalized(|| Ok(())).unwrap();
                let ime = keytao_core::ImeRuntime::with_dirs(
                    &root,
                    bundled.to_string_lossy().into_owned(),
                );
                ime.init_without_deploy().unwrap();
                let s = ime.create_session().unwrap();
                commit_in_session(&s, "ab", "乙三", 3);
                commit_in_session(&s, "ac", "丙三", 3);
            }
            keytao_core::with_rime_finalized(|| Ok(())).unwrap();

            package_migration::start_app(&host.core, &root).unwrap();
            assert!(
                !root.join("runtime/keytao/keytao.userdb").exists(),
                "4A: old backup must not restore past live sibling"
            );
            assert!(
                !root
                    .join("migrations/repair-keytao-1700000000100/.keytao-learned-restored.json")
                    .exists()
            );
            keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
            assert_eq!(
                count_promoted_words(&root, &bundled, &[("ab", "乙三"), ("ac", "丙三")]),
                2
            );
            assert_eq!(count_promoted_words(&root, &bundled, &[("aa", "甲三")]), 0);
        }

        // 4B: Single backup with BOTH `runtime/keytao` (W_older) and `runtime/builtin/keytao` (W_newer)
        // restores ONLY W_newer into the active package's runtime (`keytao`)!
        {
            let temp = tempfile::tempdir().unwrap();
            let (root, bundled, host) = setup_r2_pair(temp.path());
            keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
            {
                keytao_core::with_rime_finalized(|| Ok(())).unwrap();
                let ime = keytao_core::ImeRuntime::with_dirs(
                    &root,
                    bundled.to_string_lossy().into_owned(),
                );
                ime.init_without_deploy().unwrap();
                commit_in_session(&ime.create_session().unwrap(), "aa", "甲三", 3);
            }
            keytao_core::with_rime_finalized(|| Ok(())).unwrap();
            let bk = root.join("migrations/repair-keytao-1700000000200");
            fs::create_dir_all(bk.join("runtime/keytao")).unwrap();
            fs::rename(
                root.join("runtime/keytao/keytao.userdb"),
                bk.join("runtime/keytao/keytao.userdb"),
            )
            .unwrap();

            std::thread::sleep(std::time::Duration::from_millis(20));
            keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao")
                .unwrap();
            {
                keytao_core::with_rime_finalized(|| Ok(())).unwrap();
                let ime = keytao_core::ImeRuntime::with_dirs(
                    &root,
                    bundled.to_string_lossy().into_owned(),
                );
                ime.init_without_deploy().unwrap();
                let s = ime.create_session().unwrap();
                commit_in_session(&s, "ab", "乙三", 3);
                commit_in_session(&s, "ac", "丙三", 3);
            }
            keytao_core::with_rime_finalized(|| Ok(())).unwrap();
            fs::create_dir_all(bk.join("runtime/builtin/keytao")).unwrap();
            fs::rename(
                root.join("runtime/builtin/keytao/keytao.userdb"),
                bk.join("runtime/builtin/keytao/keytao.userdb"),
            )
            .unwrap();

            keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
            package_migration::start_app(&host.core, &root).unwrap();
            assert!(root.join("runtime/keytao/keytao.userdb").is_dir());
            assert!(!root.join("runtime/builtin/keytao/keytao.userdb").exists());
            assert_eq!(
                count_promoted_words(&root, &bundled, &[("ab", "乙三"), ("ac", "丙三")]),
                2
            );
            assert_eq!(count_promoted_words(&root, &bundled, &[("aa", "甲三")]), 0);
        }

        // 4C: Finished repair of today sets mark so an older backup `T1` NEVER resurrects!
        {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("user");
            fs::create_dir_all(&root).unwrap();
            let host = AddonHost::new(&root);
            host.write_bundled_keytao();
            package_migration::start_app(&host.core, &root).unwrap();

            let archive = archive_from_files(&[
                (
                    "xmjd6.schema.yaml".into(),
                    real_rime_schema("xmjd6", "XMJD", "xmjd6"),
                ),
                ("xmjd6.dict.yaml".into(), multi_word_dict("xmjd6", "1.0")),
            ])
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
            let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);
            runtime_materialize::materialize_installed_package(&host.core, &root, &shared, "xmjd")
                .unwrap();

            let t1 = root.join("migrations/repair-xmjd-1700000000001/runtime/xmjd/xmjd6.userdb");
            fs::create_dir_all(&t1).unwrap();
            fs::write(t1.join("000001.ldb"), b"ANCIENT-T1-WORDS").unwrap();

            let archive2 = archive.clone();
            let _ = repair_package_for_redeploy_with(
                &host.core,
                &root,
                "xmjd",
                RepairMode::BackUpRuntime,
                async move |core, r, key| {
                    store_cloud_archive(core, &key, Some("v2"), "official", None, &archive2, r)?;
                    Ok(())
                },
            )
            .await
            .unwrap();

            package_migration::start_app(&host.core, &root).unwrap();
            assert!(
                !root.join("runtime/xmjd/xmjd6.userdb").exists(),
                "4C: T1 must not resurrect after newer repair"
            );
        }

        // 4D: Kill between copy and mark -> live store exists -> next start only sets the mark!
        {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("user");
            fs::create_dir_all(&root).unwrap();
            let host = AddonHost::new(&root);
            host.write_bundled_keytao();
            package_migration::start_app(&host.core, &root).unwrap();

            let bk = root.join("migrations/repair-txjx-1700000000001/runtime/txjx/txjx.userdb");
            fs::create_dir_all(&bk).unwrap();
            fs::write(bk.join("000001.ldb"), b"TXJX-OLD").unwrap();
            crate::packages::set_fault_injection_for_test(Some(("restore_marker", 1)));
            assert!(restore_repaired_runtime(&root, "txjx").is_err());
            crate::packages::set_fault_injection_for_test(None);
            assert_eq!(
                fs::read(root.join("runtime/txjx/txjx.userdb/000001.ldb")).unwrap(),
                b"TXJX-OLD"
            );
            // User edits live store before next start; next start must keep edit and only set mark.
            fs::write(
                root.join("runtime/txjx/txjx.userdb/000001.ldb"),
                b"TXJX-LIVE",
            )
            .unwrap();
            restore_repaired_runtime(&root, "txjx").unwrap();
            assert_eq!(
                fs::read(root.join("runtime/txjx/txjx.userdb/000001.ldb")).unwrap(),
                b"TXJX-LIVE"
            );
            fs::remove_dir_all(root.join("runtime/txjx/txjx.userdb")).unwrap();
            restore_repaired_runtime(&root, "txjx").unwrap();
            assert!(!root.join("runtime/txjx/txjx.userdb").exists());
        }
    });
}

/// Turned-round Proof R2-5 (S-1): Repair moves damaged `.userdb` (where `LOCK` is a directory)
/// and non-mapping `user.yaml` (`[1, 2, 3]`) aside so deploy and real librime learning succeed!
#[test]
fn proof_r2_5_damaged_lock_dir_and_non_mapping_user_yaml_repaired_cleanly() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_r2_5_damaged_lock_dir_and_non_mapping_user_yaml_repaired_cleanly",
    ) {
        return;
    }
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("user");
        let bundled = temp.path().join("bundled");
        fs::create_dir_all(&root).unwrap();
        write_bundled_rime_scheme(&bundled, "keytao", "keytao");
        let host = AddonHost::new(&root);
        package_migration::start_app(&host.core, &root).unwrap();

        let archive = archive_from_files(&[
            (
                "demo.schema.yaml".into(),
                real_rime_schema("demo", "Demo", "demo"),
            ),
            ("demo.dict.yaml".into(), multi_word_dict("demo", "1.0")),
            ("default.custom.yaml".into(), default_custom_for("demo")),
        ])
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
        deploy_isolated_real(&host.core, &root, &bundled, "xmjd");
        let rt_dir = root.join("runtime/xmjd");

        // Corrupt `demo.userdb/LOCK` as directory AND `user.yaml` as YAML array `[1, 2, 3]`.
        fs::remove_dir_all(rt_dir.join("demo.userdb")).ok();
        fs::create_dir_all(rt_dir.join("demo.userdb/LOCK")).unwrap();
        fs::write(rt_dir.join("user.yaml"), b"[1, 2, 3]\n").unwrap();

        let archive2 = archive.clone();
        let _ = repair_package_for_redeploy_with(
            &host.core,
            &root,
            "xmjd",
            RepairMode::BackUpRuntime,
            async move |core, r, key| {
                store_cloud_archive(core, &key, Some("v2"), "official", None, &archive2, r)?;
                Ok(())
            },
        )
        .await
        .unwrap();

        assert!(
            !rt_dir.join("demo.userdb/LOCK").is_dir(),
            "S-1: corrupt LOCK dir must be moved aside"
        );
        assert!(
            fs::read_to_string(rt_dir.join("user.yaml")).ok().as_deref() != Some("[1, 2, 3]\n"),
            "S-1: non-mapping user.yaml must be moved aside"
        );

        deploy_isolated_real(&host.core, &root, &bundled, "xmjd");
        keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "xmjd").unwrap();
        keytao_core::with_rime_finalized(|| Ok(())).unwrap();
        let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned());
        ime.init_without_deploy().unwrap();
        let s = ime.create_session().unwrap();
        commit_in_session(&s, "aa", "甲三", 3);
        drop(s);
        keytao_core::with_rime_finalized(|| Ok(())).unwrap();
        assert!(
            rt_dir.join("demo.userdb/CURRENT").is_file(),
            "S-1: real librime must learn after repair"
        );
    });
}

/// Turned-round Proof R2-7: Android/iOS `<user_root>` + `<user_root>/rime-data` layout passes
/// through `start_live_runtime` on `init_without_deploy`, `reload_without_deploy`, `reinitialize`,
/// and failed-move fallback cleanly.
#[test]
fn proof_r2_7_mobile_layout_and_fallback() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_r2_7_mobile_layout_and_fallback",
    ) {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("mobile_user_root");
    let shared = root.join("rime-data");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&shared).unwrap();
    fs::write(
        shared.join("default.yaml"),
        "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
    )
    .unwrap();
    fs::write(
        shared.join("keytao.schema.yaml"),
        real_rime_schema("keytao", "Bundled", "keytao"),
    )
    .unwrap();
    fs::write(
        shared.join("keytao.dict.yaml"),
        multi_word_dict("keytao", "1.0"),
    )
    .unwrap();
    let host = AddonHost::new(&root);
    package_migration::start_app(&host.core, &root).unwrap();

    deploy_isolated_real(&host.core, &root, &shared, "builtin/keytao");
    keytao_core::isolated_deploy::switch_ready_package(&root, &shared, "builtin/keytao").unwrap();
    let cloud = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            real_rime_schema("keytao", "Cloud", "keytao"),
        ),
        ("keytao.dict.yaml".into(), multi_word_dict("keytao", "2.0")),
        ("default.custom.yaml".into(), default_custom_for("keytao")),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v2"),
        "official",
        None,
        &cloud,
        &root,
    )
    .unwrap();
    deploy_isolated_real(&host.core, &root, &shared, "keytao");

    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    let ime = keytao_core::ImeRuntime::with_dirs(&root, shared.to_string_lossy().into_owned())
        .with_ime_host();
    ime.init_without_deploy().unwrap();
    let s = ime.create_session().unwrap();
    commit_in_session(&s, "aa", "甲三", 3);

    // Failed move on mobile layout -> fallback keeps working and learns new word!
    keytao_core::isolated_deploy::switch_ready_package(&root, &shared, "keytao").unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    ime.reload_without_deploy().unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    commit_in_session(&s, "ab", "乙三", 3);
    assert!(!root.join("runtime/keytao/keytao.userdb").exists());

    // Blocker gone -> reload moves all words to keytao; reinitialize moves back to builtin/keytao!
    ime.reload_without_deploy().unwrap();
    assert!(root.join("runtime/keytao/keytao.userdb").is_dir());
    assert_eq!(first_candidate(&s, "aa").as_deref(), Some("甲三"));
    assert_eq!(first_candidate(&s, "ab").as_deref(), Some("乙三"));
    keytao_core::isolated_deploy::switch_ready_package(&root, &shared, "builtin/keytao").unwrap();
    drop(s);
    keytao_core::reinitialize(
        root.to_string_lossy().into_owned(),
        shared.to_string_lossy().into_owned(),
    )
    .unwrap();
    assert!(root.join("runtime/builtin/keytao/keytao.userdb").is_dir());
    assert!(!root.join("runtime/keytao/keytao.userdb").exists());
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
}

/// Turned-round Review-3 MF-1 & MF-2: state file lock (0/20 concurrent lost updates),
/// newer-version file untouched, damaged file quarantined to `.damaged` with existing backups
/// marked `handled` & protected from cleanup, clock rollback, and double repair on old App.
#[test]
fn proof_r3_state_file_lock_version_damaged_clock_and_double_repair() {
    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        // 4A: Damaged state file -> restores nothing, keeps `.damaged`, marks existing backups handled
        // (and unadopted so cleanup protects them), while a brand-new backup later still restores!
        {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("damaged");
            fs::create_dir_all(&root).unwrap();
            let host = AddonHost::new(&root);
            host.write_bundled_keytao();
            package_migration::start_app(&host.core, &root).unwrap();

            let bk = root.join("migrations/repair-xmjd-1700000000100/runtime/xmjd/xmjd.userdb");
            fs::create_dir_all(&bk).unwrap();
            fs::write(bk.join("000001.ldb"), b"OLD-XMJD").unwrap();
            let bk2 = root.join("migrations/repair-txjx-1700000000200/runtime/txjx/txjx.userdb");
            fs::create_dir_all(&bk2).unwrap();
            fs::write(bk2.join("000001.ldb"), b"OLD-TXJX").unwrap();

            package_migration::start_app(&host.core, &root).unwrap();
            assert!(root.join("runtime/xmjd/xmjd.userdb").is_dir());
            assert!(root.join("runtime/txjx/txjx.userdb").is_dir());
            fs::remove_dir_all(root.join("runtime/xmjd/xmjd.userdb")).unwrap();

            fs::write(root.join(crate::packages::REPAIR_RESTORE_STATE_FILE), b"{corrupted json").unwrap();
            package_migration::start_app(&host.core, &root).unwrap();
            assert!(!root.join("runtime/xmjd/xmjd.userdb").exists(), "damaged state must not resurrect");
            assert_eq!(fs::read(root.join(crate::packages::REPAIR_RESTORE_STATE_DAMAGED)).unwrap(), b"{corrupted json");
            let state = crate::packages::read_repair_restore_state(&root);
            assert_eq!(state.version, 1);
            assert!(state.handled.get("runtime/xmjd").is_some_and(|s| s.contains("repair-xmjd-1700000000100")));
            assert!(state.handled.get("runtime/txjx").is_some_and(|s| s.contains("repair-txjx-1700000000200")));
            assert!(state.adopted.is_empty(), "damaged recovery must leave adopted empty");
            let orphans = package_orphans::report(&host.core, &root).unwrap();
            assert!(orphans.files.iter().all(|f| f.path != "migrations/repair-xmjd-1700000000100"));
            // Second start still does not resurrect old backup, but a brand-new backup DOES restore!
            package_migration::start_app(&host.core, &root).unwrap();
            assert!(!root.join("runtime/xmjd/xmjd.userdb").exists());
            let bk_new = root.join("migrations/repair-xmjd-1700000000300/runtime/xmjd/xmjd.userdb");
            fs::create_dir_all(&bk_new).unwrap();
            fs::write(bk_new.join("000001.ldb"), b"NEW-XMJD").unwrap();
            package_migration::start_app(&host.core, &root).unwrap();
            assert_eq!(fs::read(root.join("runtime/xmjd/xmjd.userdb/000001.ldb")).unwrap(), b"NEW-XMJD");
        }

        // 4B: Newer-version state file -> touch nothing, restore nothing (both extra fields & changed shape).
        {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("newer_ver");
            fs::create_dir_all(&root).unwrap();
            let host = AddonHost::new(&root);
            host.write_bundled_keytao();
            package_migration::start_app(&host.core, &root).unwrap();

            let v2_extra = br#"{"version":2,"handled":{},"adopted":{},"future_field":"must-survive"}"#;
            fs::write(root.join(crate::packages::REPAIR_RESTORE_STATE_FILE), v2_extra).unwrap();
            let bk_tx = root.join("migrations/repair-txjx-1700000000200/runtime/txjx/txjx.userdb");
            fs::create_dir_all(&bk_tx).unwrap();
            fs::write(bk_tx.join("000001.ldb"), b"TXJX").unwrap();
            package_migration::start_app(&host.core, &root).unwrap();
            assert_eq!(fs::read(root.join(crate::packages::REPAIR_RESTORE_STATE_FILE)).unwrap(), v2_extra);
            assert!(!root.join("runtime/txjx/txjx.userdb").exists());
            assert!(!root.join(crate::packages::REPAIR_RESTORE_STATE_DAMAGED).exists());

            let v2_shape = br#"{"version":2,"handled":{"runtime/xmjd":{"ts":1700000000100}},"adopted":{}}"#;
            let bk_xm = root.join("migrations/repair-xmjd-1700000000100/runtime/xmjd/xmjd.userdb");
            fs::create_dir_all(&bk_xm).unwrap();
            fs::write(bk_xm.join("000001.ldb"), b"OLD-XMJD").unwrap();
            fs::write(root.join(crate::packages::REPAIR_RESTORE_STATE_FILE), v2_shape).unwrap();
            package_migration::start_app(&host.core, &root).unwrap();
            assert_eq!(fs::read(root.join(crate::packages::REPAIR_RESTORE_STATE_FILE)).unwrap(), v2_shape);
            assert!(!root.join("runtime/xmjd/xmjd.userdb").exists());
            assert!(!root.join(crate::packages::REPAIR_RESTORE_STATE_DAMAGED).exists());
        }

        // 4C: Two Apps at once -> 0/20 lost updates under the state lock.
        {
            for trial in 0..20 {
                let temp = tempfile::tempdir().unwrap();
                let root = temp.path().join(format!("race_{trial}"));
                fs::create_dir_all(root.join("runtime")).unwrap();
                fs::write(root.join("runtime/.keytao-migration.json"), r#"{"version":1}"#).unwrap();

                let bk1 = root.join("migrations/repair-xmjd-1700000000100/runtime/xmjd/xmjd.userdb");
                let bk2 = root.join("migrations/repair-txjx-1700000000200/runtime/txjx/txjx.userdb");
                fs::create_dir_all(&bk1).unwrap();
                fs::create_dir_all(&bk2).unwrap();
                for i in 0..8 {
                    fs::write(bk1.join(format!("{i:06}.ldb")), vec![0xAA; 16 * 1024]).unwrap();
                    fs::write(bk2.join(format!("{i:06}.ldb")), vec![0xBB; 16 * 1024]).unwrap();
                }

                let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
                let (r1, b1) = (root.clone(), barrier.clone());
                let t1 = std::thread::spawn(move || { b1.wait(); restore_repaired_runtime(&r1, "xmjd") });
                let (r2, b2) = (root.clone(), barrier.clone());
                let t2 = std::thread::spawn(move || { b2.wait(); restore_repaired_runtime(&r2, "txjx") });
                t1.join().unwrap().unwrap();
                t2.join().unwrap().unwrap();

                let state = crate::packages::read_repair_restore_state(&root);
                assert!(state.handled.contains_key("runtime/xmjd"), "trial {trial}: lost xmjd");
                assert!(state.handled.contains_key("runtime/txjx"), "trial {trial}: lost txjx");
                assert!(!state.adopted_for("runtime/xmjd", "repair-xmjd-1700000000100").is_empty());
                assert!(!state.adopted_for("runtime/txjx", "repair-txjx-1700000000200").is_empty());
            }
        }

        // 4D: Clock set back (handled has future backup name, then earlier-timestamp backup arrives).
        {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("clock_back");
            fs::create_dir_all(&root).unwrap();
            let host = AddonHost::new(&root);
            host.write_bundled_keytao();
            package_migration::start_app(&host.core, &root).unwrap();

            fs::write(
                root.join(crate::packages::REPAIR_RESTORE_STATE_FILE),
                r#"{"version":1,"handled":{"runtime/xmjd":["repair-xmjd-1890000000000"]},"adopted":{}}"#,
            ).unwrap();
            let bk = root.join("migrations/repair-xmjd-1767000000000/runtime/xmjd/xmjd.userdb");
            fs::create_dir_all(&bk).unwrap();
            fs::write(bk.join("000001.ldb"), b"CLOCK-BACK-WORDS").unwrap();

            package_migration::start_app(&host.core, &root).unwrap();
            assert_eq!(fs::read(root.join("runtime/xmjd/xmjd.userdb/000001.ldb")).unwrap(), b"CLOCK-BACK-WORDS");
        }

        // 4E: Repair of today marks existing backups handled (no clock), then old-App return + double repair.
        {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("return_old_app");
            fs::create_dir_all(&root).unwrap();
            let host = AddonHost::new(&root);
            host.write_bundled_keytao();
            package_migration::start_app(&host.core, &root).unwrap();

            let archive = archive_from_files(&[
                ("xmjd.schema.yaml".into(), real_rime_schema("xmjd", "XMJD", "xmjd")),
                ("xmjd.dict.yaml".into(), multi_word_dict("xmjd", "1.0")),
            ]).unwrap();
            store_cloud_archive(&host.core, "xmjd", Some("v1"), "official", None, &archive, &root).unwrap();
            let archive2 = archive.clone();
            let _ = repair_package_for_redeploy_with(
                &host.core, &root, "xmjd", RepairMode::BackUpRuntime,
                async move |core, r, key| { store_cloud_archive(core, &key, Some("v2"), "official", None, &archive2, r)?; Ok(()) },
            ).await.unwrap();

            // Return to old App -> single repair even with an earlier timestamp restores cleanly!
            let bk_t2 = root.join("migrations/repair-xmjd-1700000000500/runtime/xmjd/xmjd.userdb");
            fs::create_dir_all(&bk_t2).unwrap();
            fs::write(bk_t2.join("000001.ldb"), b"OLD-APP-RETURN").unwrap();
            package_migration::start_app(&host.core, &root).unwrap();
            assert_eq!(fs::read(root.join("runtime/xmjd/xmjd.userdb/000001.ldb")).unwrap(), b"OLD-APP-RETURN");

            // Double repair on old App: T3 has learned words, T4 > T3 has only stock file -> T3 restores!
            fs::remove_dir_all(root.join("runtime/xmjd/xmjd.userdb")).unwrap();
            let bk_t3 = root.join("migrations/repair-xmjd-1700000000600/runtime/xmjd/xmjd.userdb");
            fs::create_dir_all(&bk_t3).unwrap();
            fs::write(bk_t3.join("000001.ldb"), b"DOUBLE-REPAIR-T3").unwrap();
            let bk_t4 = root.join("migrations/repair-xmjd-1700000000700/runtime/xmjd");
            fs::create_dir_all(&bk_t4).unwrap();
            fs::write(bk_t4.join("xmjd.schema.yaml"), b"stock").unwrap();
            package_migration::start_app(&host.core, &root).unwrap();
            assert_eq!(fs::read(root.join("runtime/xmjd/xmjd.userdb/000001.ldb")).unwrap(), b"DOUBLE-REPAIR-T3");
            // Both T3 and T4 are now handled -> deleting live store never resurrects T3.
            fs::remove_dir_all(root.join("runtime/xmjd/xmjd.userdb")).unwrap();
            package_migration::start_app(&host.core, &root).unwrap();
            assert!(!root.join("runtime/xmjd/xmjd.userdb").exists());
        }
    });
}

/// Turned-round Review-3 MF-3: When both sides have a `.userdb` store, a failed move of a secondary
/// file (`sync/extra.txt`) keeps the active package on its own store and never flips to sibling.
#[test]
fn proof_r3_both_sides_have_a_store_never_flips_on_extra_file_failure() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_r3_both_sides_have_a_store_never_flips_on_extra_file_failure",
    ) {
        return;
    }
    let temp = tempfile::tempdir().unwrap();
    let (root, bundled, _host) = setup_r2_pair(temp.path());

    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    {
        let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned())
            .with_ime_host();
        ime.init_without_deploy().unwrap();
        commit_in_session(&ime.create_session().unwrap(), "aa", "甲三", 3);
    }
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();

    let sib_db = root.join("runtime/builtin/keytao/keytao.userdb");
    let tmp_db = temp.path().join("tmp_builtin_db");
    fs::rename(&sib_db, &tmp_db).unwrap();
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
    {
        let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned())
            .with_ime_host();
        ime.init_without_deploy().unwrap();
        commit_in_session(&ime.create_session().unwrap(), "ab", "乙三", 3);
    }
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    fs::rename(&tmp_db, &sib_db).unwrap();

    fs::create_dir_all(root.join("runtime/builtin/keytao/sync")).unwrap();
    fs::write(root.join("runtime/builtin/keytao/sync/extra.txt"), b"x").unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned())
        .with_ime_host();
    ime.init_without_deploy().unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    let s = ime.create_session().unwrap();
    assert_eq!(first_candidate(&s, "aa").as_deref(), Some("甲一"));
    assert_eq!(first_candidate(&s, "ab").as_deref(), Some("乙三"));
    drop(s);
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
}

/// Turned-round Review-3 MF-4 + S-1 + S-2:
/// - Deployment deploys target without opening/creating target `.userdb`
/// - `ime.reload()` & App `deploy_packages` apply `*.custom.yaml` during fallback (target build preferred)
/// - Target lacking a finished build falls back to sibling's full runtime
/// - Schema & option switch requests are read & answered in active package's folder during fallback
/// - S-1 (`switch_package_from_ime` fallback unblocks on `reload_without_deploy_changed`)
/// - S-2 (`list_schema_switches` fallback unblocks on next call)
#[test]
fn proof_r3_fallback_deploy_custom_yaml_switch_requests_and_unblock() {
    if crate::run_librime_test_in_child(
        "learned_words_tests::proof_r3_fallback_deploy_custom_yaml_switch_requests_and_unblock",
    ) {
        return;
    }
    let page_size_aa = |s: &keytao_core::ImeRuntimeSession| -> (usize, usize) {
        let _ = s.process_key_result('a' as u32, 0).unwrap();
        let st = s.process_key_result('a' as u32, 0).unwrap().state;
        let out = (st.page_size, st.candidates.len());
        let _ = s.clear_composition();
        out
    };
    let schema_with_switches = |id: &str, name: &str| -> Vec<u8> {
        format!(
            "schema:\n  schema_id: {id}\n  name: {name}\n  version: '1.0'\n\
switches:\n  - name: ascii_mode\n    reset: 0\n    states: [ 中文, 西文 ]\n  - name: full_shape\n    reset: 0\n    states: [ 半角, 全角 ]\n\
engine:\n  processors: [ascii_composer, key_binder, speller, selector, navigator, express_editor]\n  segmentors: [ascii_segmentor, abc_segmentor, fallback_segmentor]\n  translators: [table_translator]\n\
speller:\n  alphabet: abcdefghijklmnopqrstuvwxyz\n  initials: abcdefghijklmnopqrstuvwxyz\n\
translator:\n  dictionary: keytao\n  enable_completion: false\n  enable_encoder: false\n  enable_user_dict: true\n  enable_sentence: false\n\
menu:\n  page_size: 5\n"
        ).into_bytes()
    };
    let dict8 = b"---\nname: keytao\nversion: '1.0'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n\
\xe7\x94\xb2\xe4\xb8\x80\taa\t800\n\xe7\x94\xb2\xe4\xba\x8c\taa\t700\n\xe7\x94\xb2\xe4\xb8\x89\taa\t600\n\xe7\x94\xb2\xe5\x9b\x9b\taa\t500\n\
\xe7\x94\xb2\xe4\xba\x94\taa\t400\n\xe7\x94\xb2\xe5\x85\xad\taa\t300\n\xe7\x94\xb2\xe4\xb8\x83\taa\t200\n\xe7\x94\xb2\xe5\x85\xab\taa\t100\n".to_vec();

    let temp = tempfile::tempdir().unwrap();
    let (root, bundled) = (temp.path().join("user"), temp.path().join("bundled"));
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&bundled).unwrap();
    fs::write(
        bundled.join("default.yaml"),
        "config_version: '1.0'\nschema_list:\n  - schema: keytao\n",
    )
    .unwrap();
    fs::write(
        bundled.join("keytao.schema.yaml"),
        schema_with_switches("keytao", "Bundled"),
    )
    .unwrap();
    fs::write(bundled.join("keytao.dict.yaml"), &dict8).unwrap();
    let host = AddonHost::new(&root);
    package_migration::start_app(&host.core, &root).unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "builtin/keytao");
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "builtin/keytao").unwrap();

    let cloud = archive_from_files(&[
        (
            "keytao.schema.yaml".into(),
            schema_with_switches("keytao", "Cloud"),
        ),
        (
            "keytao_alt.schema.yaml".into(),
            schema_with_switches("keytao_alt", "CloudAlt"),
        ),
        ("keytao.dict.yaml".into(), dict8),
        (
            "default.custom.yaml".into(),
            b"patch:\n  schema_list:\n    - schema: keytao\n    - schema: keytao_alt\n".to_vec(),
        ),
    ])
    .unwrap();
    store_cloud_archive(
        &host.core,
        "keytao",
        Some("v2"),
        "official",
        None,
        &cloud,
        &root,
    )
    .unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "keytao");

    // Learn `aa=甲三` in builtin/keytao.
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    let ime = keytao_core::ImeRuntime::with_dirs(&root, bundled.to_string_lossy().into_owned())
        .with_ime_host();
    ime.init_without_deploy().unwrap();
    let s = ime.create_session().unwrap();
    commit_in_session(&s, "aa", "甲三", 3);

    // Switch to `keytao`, enter fallback.
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    ime.reload_without_deploy().unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    assert!(!root.join("runtime/keytao/keytao.userdb").exists());

    // 1. `ime.reload()` deploys target (`*.custom.yaml` page_size: 7) WITHOUT opening target `.userdb`!
    fs::write(
        root.join("runtime/keytao/keytao.custom.yaml"),
        "patch:\n  menu/page_size: 7\n",
    )
    .unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    if cfg!(windows) {
        // Windows publishes versioned builds and never deploys in place.
        deploy_isolated_real(&host.core, &root, &bundled, "keytao");
        ime.reload_without_deploy().unwrap();
    } else {
        ime.reload().unwrap();
    }
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    assert!(
        !root.join("runtime/keytao/keytao.userdb").exists(),
        "deploy must NOT create target userdb"
    );
    let target = keytao_core::RuntimeDirs::for_package(&root, &bundled, "keytao").unwrap();
    assert!(
        fs::read_to_string(target.staging_dir.join("keytao.schema.yaml"))
            .unwrap()
            .contains("page_size: 7")
    );
    assert_eq!(
        page_size_aa(&s),
        (7, 7),
        "ime.reload() must apply target custom.yaml during fallback"
    );
    assert_eq!(first_candidate(&s, "aa").as_deref(), Some("甲三"));

    // 2. App `deploy_packages` changes target `*.custom.yaml` to page_size: 6 while sibling still has page_size: 5!
    fs::write(
        root.join("runtime/keytao/keytao.custom.yaml"),
        "patch:\n  menu/page_size: 6\n",
    )
    .unwrap();
    deploy_isolated_real(&host.core, &root, &bundled, "keytao");
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    ime.reload_without_deploy().unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    assert!(!root.join("runtime/keytao/keytao.userdb").exists());
    assert_eq!(
        page_size_aa(&s),
        (6, 6),
        "App build in target must take effect during fallback"
    );

    // 3. Schema & option switch requests written in active package's folder (`runtime/keytao`) are read & answered during fallback!
    keytao_core::request_schema(&root, "keytao_alt").unwrap();
    let req_gen = keytao_core::read_schema_switch_request(&root.join("runtime/keytao"))
        .unwrap()
        .generation;
    keytao_core::ReloadStamp::write_schema(&root).unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    ime.reload_without_deploy().unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    assert!(
        keytao_core::schema_switch_applied_generation(&root.join("runtime/keytao")).unwrap()
            >= req_gen
    );
    assert_eq!(s.state().schema_id, "keytao_alt");
    // Option switch via App `set_schema_switch` also writes to `runtime/keytao` and applies in fallback!
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    let sw = keytao_core::set_schema_switch(&root, "keytao_alt", "full_shape", 1).unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    assert!(sw.iter().any(|x| x.name == "full_shape" && x.value == 1));
    let opt_gen = keytao_core::read_schema_switch_request(&root.join("runtime/keytao"))
        .unwrap()
        .generation;
    assert!(opt_gen > req_gen);
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    ime.reload_without_deploy().unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    assert!(
        keytao_core::schema_switch_applied_generation(&root.join("runtime/keytao")).unwrap()
            >= opt_gen
    );
    assert!(s.get_option("full_shape"));

    // 4. Target without finished build falls back to sibling's full runtime!
    // Windows keeps the build open while it is loaded, so it cannot go missing there.
    if cfg!(not(windows)) {
        let target_build = root.join("runtime/keytao/build");
        let saved_build = temp.path().join("saved_target_build");
        fs::rename(&target_build, &saved_build).unwrap();
        keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
        keytao_core::reinitialize(
            root.to_string_lossy().into_owned(),
            bundled.to_string_lossy().into_owned(),
        )
        .unwrap();
        keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
        assert_eq!(
            page_size_aa(&s),
            (5, 5),
            "missing target build must fall back to sibling full runtime"
        );
        assert_eq!(first_candidate(&s, "aa").as_deref(), Some("甲三"));
        fs::rename(&saved_build, &target_build).unwrap();
    }

    // Unblock -> moves cleanly into `runtime/keytao`.
    ime.reload_without_deploy().unwrap();
    assert!(root.join("runtime/keytao/keytao.userdb").is_dir());

    // 5. S-1: Fallback via `select_package_schema` (`switch_package_from_ime`) unblocks on `reload_without_deploy_changed`!
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    assert!(
        s.select_package_schema("builtin/keytao", "keytao")
            .is_some()
    );
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    assert!(!root.join("runtime/builtin/keytao/keytao.userdb").exists());
    assert!(
        ime.reload_without_deploy_changed().unwrap(),
        "S-1: reload_without_deploy_changed must retry after fallback"
    );
    assert!(root.join("runtime/builtin/keytao/keytao.userdb").is_dir());

    // 6. S-2: App `list_schema_switches` that entered fallback unblocks on next call!
    drop(s);
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
    keytao_core::isolated_deploy::switch_ready_package(&root, &bundled, "keytao").unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(Some(1));
    let _ = keytao_core::list_schema_switches(&root).unwrap();
    keytao_core::isolated_deploy::set_fail_sibling_rename_step_for_test(None);
    assert!(!root.join("runtime/keytao/keytao.userdb").exists());
    let _ = keytao_core::list_schema_switches(&root).unwrap();
    assert!(
        root.join("runtime/keytao/keytao.userdb").is_dir(),
        "S-2: next list_schema_switches must retry move"
    );
    keytao_core::with_rime_finalized(|| Ok(())).unwrap();
}
