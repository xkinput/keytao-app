#![allow(clippy::await_holding_lock)]

use crate::{
    AppEnv, Core, CoreEvent, EventSink, Platform,
    addon_store::{file_inventory, isolated_files},
    generic_rime,
    package_store::PackageStore,
    packages::{
        GitSchemeConfig, GitSchemeMode, archive_from_files, import_git_scheme,
        import_local_scheme, remove_scheme_package, store_cloud_archive, sync_git_scheme,
    },
    rime_ice,
    runtime_materialize::materialize_installed_package,
    scheme_host::{SchemeHost, tests::AddonHost},
    wanxiang,
};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    fs,
    io::{Cursor, Write},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};
use zip::{ZipWriter, write::SimpleFileOptions};

const BLOCKED_USER_PATHS: &[&str] = &[
    "lua/data/predict.userdb.txt",
    "Lua/Data/X.UserDB.txt",
    "lua/sync/a.lua",
    "lua/data/.keytao-x",
];

const UNKNOWN_TYPE_PATH: &str = "assets/sample.unknownext";

struct NullSink;
impl EventSink for NullSink {
    fn emit(&self, _: CoreEvent) {}
}

fn open_core(dir: &Path) -> Arc<Core> {
    Core::new(
        AppEnv {
            data_dir: dir.join("state"),
            cache_dir: dir.join("cache"),
            resource_dir: dir.join("resources"),
            app_version: "test".into(),
            platform: Platform::MacOs,
        },
        Arc::new(NullSink),
    )
    .unwrap()
}

fn write_zip(path: &Path, comment: Option<&str>, entries: &[(&str, &[u8])]) {
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    if let Some(comment) = comment {
        zip.set_comment(comment);
    }
    let options = SimpleFileOptions::default();
    for (name, bytes) in entries {
        zip.start_file(*name, options).unwrap();
        zip.write_all(bytes).unwrap();
    }
    fs::write(path, zip.finish().unwrap().into_inner()).unwrap();
}

fn write_tar_gz(path: &Path, entries: &[(&str, &[u8])]) {
    let mut tar_bytes = Vec::new();
    {
        let mut builder = tar::Builder::new(&mut tar_bytes);
        for (name, bytes) in entries {
            let mut header = tar::Header::new_gnu();
            header.set_size(bytes.len() as u64);
            header.set_mode(0o644);
            header.set_cksum();
            builder.append_data(&mut header, *name, *bytes).unwrap();
        }
        builder.finish().unwrap();
    }
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
    encoder.write_all(&tar_bytes).unwrap();
    fs::write(path, encoder.finish().unwrap()).unwrap();
}

fn seed_userdb(runtime_dir: &Path, name: &str) -> (PathBuf, BTreeMap<String, Vec<u8>>) {
    let userdb = runtime_dir.join(format!("{name}.userdb"));
    fs::create_dir_all(&userdb).unwrap();
    let files = BTreeMap::from([
        ("CURRENT".to_owned(), b"MANIFEST-000001\n".to_vec()),
        ("000003.log".to_owned(), b"\x00\x01learned-word\xff\xfe".to_vec()),
        ("LOCK".to_owned(), b"".to_vec()),
    ]);
    for (rel, bytes) in &files {
        fs::write(userdb.join(rel), bytes).unwrap();
    }
    (userdb, files)
}

fn assert_userdb_identical(userdb: &Path, expected: &BTreeMap<String, Vec<u8>>) {
    assert!(userdb.is_dir(), "userdb missing at {}", userdb.display());
    let mut actual = BTreeMap::new();
    for entry in fs::read_dir(userdb).unwrap() {
        let entry = entry.unwrap();
        let name = entry.file_name().into_string().unwrap();
        actual.insert(name, fs::read(entry.path()).unwrap());
    }
    assert_eq!(&actual, expected, "userdb bytes changed at {}", userdb.display());
}

fn assert_no_blocked_files(root: &Path, manifest_paths: &[String]) {
    for blocked in BLOCKED_USER_PATHS {
        assert!(
            !root.join(blocked).exists(),
            "blocked file unexpectedly present on disk: {blocked}"
        );
        assert!(
            !manifest_paths
                .iter()
                .any(|p| p.eq_ignore_ascii_case(blocked)),
            "blocked file unexpectedly present in manifest: {blocked}"
        );
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn minimal_schema(id: &str, name: &str) -> String {
    format!(
        "schema:\n  schema_id: {id}\n  name: {name}\n  version: '1'\n\
         engine:\n  translators: [table_translator]\n\
         translator:\n  dictionary: {id}\n  enable_user_dict: false\n"
    )
}

fn minimal_dict(name: &str) -> String {
    format!("---\nname: {name}\nversion: '1'\n...\n词\tci\n")
}

fn blocked_entries() -> Vec<(&'static str, &'static [u8])> {
    vec![
        ("lua/data/predict.userdb.txt", b"poem line\n"),
        ("Lua/Data/X.UserDB.txt", b"mixed case userdb\n"),
        ("lua/sync/a.lua", b"return 'sync'\n"),
        ("lua/data/.keytao-x", b"internal marker\n"),
        (UNKNOWN_TYPE_PATH, b"opaque binary \x00\x01\x02"),
    ]
}

fn wanxiang_entries(version_tag: &str, include_extra: bool) -> Vec<(String, Vec<u8>)> {
    let mut entries = vec![
        (
            "default.yaml".into(),
            "schema_list: [{schema: wanxiang}]\npunctuator: {full_shape: {'.': '。'}, half_shape: {'.': '.'}}\n"
                .as_bytes()
                .to_vec(),
        ),
        (
            "wanxiang.schema.yaml".into(),
            minimal_schema("wanxiang", &format!("Wanxiang {version_tag}")).into_bytes(),
        ),
        ("wanxiang.dict.yaml".into(), minimal_dict("wanxiang").into_bytes()),
        ("wanxiang_algebra.yaml".into(), "base:\n  全拼: []\n".as_bytes().to_vec()),
        ("wanxiang.user.dict.yaml".into(), b"---\nname: wanxiang.user\nversion: '1'\n...\n".to_vec()),
    ];
    if include_extra {
        for (path, bytes) in blocked_entries() {
            entries.push((path.into(), bytes.to_vec()));
        }
        entries.push(("wanxiang-extra.gram".into(), b"upstream gram".to_vec()));
    }
    entries
}

#[test]
fn generic_rime_extraction_skips_all_refused_user_data_and_keeps_shipped_user_dict() {
    let temp = tempfile::tempdir().unwrap();
    let archive = temp.path().join("pkg.zip");
    let stage = temp.path().join("stage");
    let schema = minimal_schema("demo", "Demo");
    let mut entries: Vec<(&str, &[u8])> = vec![
        ("demo.schema.yaml", schema.as_bytes()),
        ("demo.user.dict.yaml", b"---\nname: demo.user\n...\n"),
        ("demo_user.txt", b"seed\tci\n"),
        ("user_dict.txt", b"seed\tci\n"),
    ];
    entries.extend(blocked_entries());
    write_zip(&archive, None, &entries);

    let extracted = generic_rime::extract_archive(
        &archive,
        &stage,
        Some("demo"),
        generic_rime::DEFAULT_MAX_EXPANDED_BYTES,
    )
    .unwrap();
    let paths: Vec<String> = extracted.iter().map(|f| f.path.clone()).collect();
    assert_no_blocked_files(&stage, &paths);
    assert!(paths.iter().any(|p| p == "demo.schema.yaml"));
    assert!(paths.iter().any(|p| p == "demo.user.dict.yaml"));
    assert!(paths.iter().any(|p| p == "demo_user.txt"));
    assert!(paths.iter().any(|p| p == "user_dict.txt"));
    assert!(paths.iter().any(|p| p == UNKNOWN_TYPE_PATH));
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn wanxiang_install_update_uninstall_skips_user_data_and_preserves_userdb() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let host = AddonHost::new(root);
    host.write_bundled_keytao();
    let runtime = root.join("runtime/wanxiang");
    let (userdb, expected_userdb) = seed_userdb(&runtime, "wanxiang");

    let cdn = crate::cdn::tests::TestCdn::start().await;
    let v1_zip = {
        let p = temp.path().join("wx-v1.zip");
        let entries = wanxiang_entries("v18.4.2", true);
        let refs: Vec<(&str, &[u8])> = entries.iter().map(|(k, v)| (k.as_str(), v.as_slice())).collect();
        write_zip(&p, None, &refs);
        fs::read(&p).unwrap()
    };
    let v1_file = cdn.file("wx-v1.zip", &v1_zip);
    cdn.manifest(serde_json::json!({
        "addons": {
            "wanxiang": {
                "version": "v18.4.2",
                "source": "https://github.com/amzxyz/rime-wanxiang/releases/tag/v18.4.2",
                "variants": { "base": v1_file }
            }
        }
    }));

    let status = crate::cdn::with_test_cdn_base(&cdn.base, async {
        wanxiang::manage_wanxiang(&host.core, true, "base".into(), &host).await
    })
    .await
    .unwrap();
    assert!(status.installed && status.deployed);
    assert_eq!(status.version, "v18.4.2");

    let store_files = isolated_files(&host.core, wanxiang::SCHEMA_ID).unwrap();
    let (stored, _) = file_inventory(store_files.parent().unwrap(), wanxiang::SCHEMA_ID).unwrap();
    let manifest_paths: Vec<String> = stored.files.iter().map(|f| f.path.clone()).collect();
    assert_no_blocked_files(&store_files, &manifest_paths);
    assert_no_blocked_files(&runtime, &manifest_paths);
    assert!(!store_files.join("wanxiang-extra.gram").exists());
    assert!(store_files.join(UNKNOWN_TYPE_PATH).is_file());
    assert!(store_files.join("wanxiang.user.dict.yaml").is_file());
    assert_userdb_identical(&userdb, &expected_userdb);

    // Update from a clean package without the extra/blocked files.
    let v2_zip = {
        let p = temp.path().join("wx-v2.zip");
        let entries = wanxiang_entries("v18.4.3", false);
        let refs: Vec<(&str, &[u8])> = entries.iter().map(|(k, v)| (k.as_str(), v.as_slice())).collect();
        write_zip(&p, None, &refs);
        fs::read(&p).unwrap()
    };
    let v2_file = cdn.file("wx-v2.zip", &v2_zip);
    cdn.manifest(serde_json::json!({
        "addons": {
            "wanxiang": {
                "version": "v18.4.3",
                "source": "https://github.com/amzxyz/rime-wanxiang/releases/tag/v18.4.3",
                "variants": { "base": v2_file }
            }
        }
    }));
    crate::cdn::with_test_cdn_base(&cdn.base, crate::cdn::forget_manifests()).await;

    let status = crate::cdn::with_test_cdn_base(&cdn.base, async {
        wanxiang::manage_wanxiang(&host.core, true, "base".into(), &host).await
    })
    .await
    .unwrap();
    assert!(status.installed && status.deployed);
    assert_eq!(status.version, "v18.4.3");
    assert_userdb_identical(&userdb, &expected_userdb);

    // Uninstall preserves learned userdb (archived to migrations/uninstalled/wanxiang).
    let status = wanxiang::manage_wanxiang(&host.core, false, "base".into(), &host)
        .await
        .unwrap();
    assert!(!status.installed);
    let archived_userdb = root.join("migrations/uninstalled/wanxiang/wanxiang.userdb");
    assert_userdb_identical(&archived_userdb, &expected_userdb);
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn older_wanxiang_stays_usable_after_failed_update_and_updates_to_new() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let host = AddonHost::new(root);
    host.write_bundled_keytao();
    let runtime = root.join("runtime/wanxiang");
    let (userdb, expected_userdb) = seed_userdb(&runtime, "wanxiang");

    let cdn = crate::cdn::tests::TestCdn::start().await;
    let old_zip = {
        let p = temp.path().join("wx-old.zip");
        let entries = wanxiang_entries("v18.4.0", false);
        let refs: Vec<(&str, &[u8])> = entries.iter().map(|(k, v)| (k.as_str(), v.as_slice())).collect();
        write_zip(&p, None, &refs);
        fs::read(&p).unwrap()
    };
    let old_file = cdn.file("wx-old.zip", &old_zip);
    cdn.manifest(serde_json::json!({
        "addons": {
            "wanxiang": {
                "version": "v18.4.0",
                "source": "https://github.com/amzxyz/rime-wanxiang/releases/tag/v18.4.0",
                "variants": { "base": old_file }
            }
        }
    }));

    let status = crate::cdn::with_test_cdn_base(&cdn.base, async {
        wanxiang::manage_wanxiang(&host.core, true, "base".into(), &host).await
    })
    .await
    .unwrap();
    assert!(status.installed && status.deployed);
    assert_eq!(status.version, "v18.4.0");

    // Attempt an update with an archive missing required wanxiang_algebra.yaml -> must fail.
    let broken_zip = {
        let p = temp.path().join("wx-broken.zip");
        write_zip(
            &p,
            None,
            &[
                ("wanxiang.schema.yaml", minimal_schema("wanxiang", "Broken").as_bytes()),
                ("wanxiang.dict.yaml", minimal_dict("wanxiang").as_bytes()),
            ],
        );
        fs::read(&p).unwrap()
    };
    let broken_file = cdn.file("wx-broken.zip", &broken_zip);
    cdn.manifest(serde_json::json!({
        "addons": {
            "wanxiang": {
                "version": "v18.4.1-broken",
                "source": "https://github.com/amzxyz/rime-wanxiang/releases/tag/v18.4.1-broken",
                "variants": { "base": broken_file }
            }
        }
    }));
    crate::cdn::with_test_cdn_base(&cdn.base, crate::cdn::forget_manifests()).await;

    let failed = crate::cdn::with_test_cdn_base(&cdn.base, async {
        wanxiang::manage_wanxiang(&host.core, true, "base".into(), &host).await
    })
    .await;
    assert!(failed.is_err());

    // Older v18.4.0 must remain installed, deployed, and usable!
    let after_fail = wanxiang::wanxiang_status(&host.core, root).unwrap();
    assert!(after_fail.installed && after_fail.deployed);
    assert_eq!(after_fail.version, "v18.4.0");
    assert!(
        fs::read_to_string(runtime.join("wanxiang.schema.yaml"))
            .unwrap()
            .contains("v18.4.0")
    );
    assert_userdb_identical(&userdb, &expected_userdb);

    // Now update cleanly to v18.4.3 (containing predict.userdb.txt etc.).
    let new_zip = {
        let p = temp.path().join("wx-new.zip");
        let entries = wanxiang_entries("v18.4.3", true);
        let refs: Vec<(&str, &[u8])> = entries.iter().map(|(k, v)| (k.as_str(), v.as_slice())).collect();
        write_zip(&p, None, &refs);
        fs::read(&p).unwrap()
    };
    let new_file = cdn.file("wx-new.zip", &new_zip);
    cdn.manifest(serde_json::json!({
        "addons": {
            "wanxiang": {
                "version": "v18.4.3",
                "source": "https://github.com/amzxyz/rime-wanxiang/releases/tag/v18.4.3",
                "variants": { "base": new_file }
            }
        }
    }));
    crate::cdn::with_test_cdn_base(&cdn.base, crate::cdn::forget_manifests()).await;

    let updated = crate::cdn::with_test_cdn_base(&cdn.base, async {
        wanxiang::manage_wanxiang(&host.core, true, "base".into(), &host).await
    })
    .await
    .unwrap();
    assert!(updated.installed && updated.deployed);
    assert_eq!(updated.version, "v18.4.3");
    assert_userdb_identical(&userdb, &expected_userdb);
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn other_addons_install_update_uninstall_skip_user_data_and_preserve_userdb() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let commit = "0123456789abcdef0123456789abcdef01234567";

    for (id, source_url, comment) in [
        ("rime_ice", "https://github.com/iDvel/rime-ice/tree/v1", None),
        (
            "rime_mint",
            "https://github.com/Mintimate/oh-my-rime/commit/0123456789abcdef0123456789abcdef01234567",
            Some(commit),
        ),
        ("rime_frost", "https://github.com/gaboolic/rime-frost/tree/v1", None),
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let runtime = root.join(format!("runtime/{id}"));
        let (userdb, expected_userdb) = seed_userdb(&runtime, id);

        let cdn = crate::cdn::tests::TestCdn::start().await;
        let schema = minimal_schema(id, id);
        let dict = minimal_dict(id);
        let make_zip = |with_extra: bool| {
            let p = temp.path().join(format!("{id}-{with_extra}.zip"));
            let schema_path = format!("{id}.schema.yaml");
            let dict_path = format!("{id}.dict.yaml");
            let mut entries: Vec<(&str, &[u8])> = vec![
                (&schema_path, schema.as_bytes()),
                (&dict_path, dict.as_bytes()),
                ("default.yaml", b"schema_list: []\n"),
            ];
            if with_extra {
                entries.extend(blocked_entries());
            }
            write_zip(&p, comment, &entries);
            fs::read(&p).unwrap()
        };

        let f1 = cdn.file(&format!("{id}-1.zip"), &make_zip(true));
        cdn.manifest(serde_json::json!({
            "addons": { id: { "version": "v1", "source": source_url, "url": f1["url"], "size": f1["size"], "sha256": f1["sha256"] } }
        }));

        let run_addon = |installed: bool| {
            let core = &host.core;
            let host = &host;
            async move {
                match id {
                    "rime_ice" => rime_ice::manage_rime_ice(core, installed, host).await,
                    "rime_mint" => crate::rime_mint::manage_rime_mint(core, installed, host).await,
                    "rime_frost" => crate::rime_frost::manage_rime_frost(core, installed, host).await,
                    _ => unreachable!(),
                }
            }
        };

        let status = crate::cdn::with_test_cdn_base(&cdn.base, run_addon(true))
            .await
            .unwrap_or_else(|e| panic!("{id} install failed: {e}"));
        assert!(status.installed && status.deployed, "{id}");

        let store_files = isolated_files(&host.core, id).unwrap();
        let (stored, _) = file_inventory(store_files.parent().unwrap(), id).unwrap();
        let manifest_paths: Vec<String> = stored.files.iter().map(|f| f.path.clone()).collect();
        assert_no_blocked_files(&store_files, &manifest_paths);
        assert_no_blocked_files(&runtime, &manifest_paths);
        assert!(store_files.join(UNKNOWN_TYPE_PATH).is_file(), "{id}");
        assert_userdb_identical(&userdb, &expected_userdb);

        // Update with clean archive
        let f2 = cdn.file(&format!("{id}-2.zip"), &make_zip(false));
        cdn.manifest(serde_json::json!({
            "addons": { id: { "version": "v2", "source": source_url, "url": f2["url"], "size": f2["size"], "sha256": f2["sha256"] } }
        }));
        crate::cdn::with_test_cdn_base(&cdn.base, crate::cdn::forget_manifests()).await;
        let status = crate::cdn::with_test_cdn_base(&cdn.base, run_addon(true))
            .await
            .unwrap();
        assert!(status.installed && status.deployed, "{id}");
        assert_eq!(status.version, "v2");
        assert_userdb_identical(&userdb, &expected_userdb);

        // Uninstall
        let status = run_addon(false).await.unwrap();
        assert!(!status.installed, "{id}");
        let archived = root.join(format!("migrations/uninstalled/{id}/{id}.userdb"));
        assert_userdb_identical(&archived, &expected_userdb);
    }
}

#[test]
fn builtin_and_cloud_archive_install_update_uninstall_skips_user_data_and_preserves_userdb() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("rime");
    fs::create_dir_all(&root).unwrap();
    let core = open_core(temp.path());
    let runtime = root.join("runtime/xmjd");
    let (userdb, expected_userdb) = seed_userdb(&runtime, "xmjd");

    let mut files = vec![
        ("xmjd.schema.yaml".to_owned(), minimal_schema("xmjd", "XMJD").into_bytes()),
        ("xmjd.dict.yaml".to_owned(), minimal_dict("xmjd").into_bytes()),
        ("xmjd.user.dict.yaml".to_owned(), b"---\nname: xmjd.user\n...\n".to_vec()),
    ];
    for (p, b) in blocked_entries() {
        files.push((p.to_owned(), b.to_vec()));
    }
    let archive_v1 = archive_from_files(&files).unwrap();
    store_cloud_archive(&core, "xmjd", Some("v1"), "official", None, &archive_v1, &root).unwrap();

    let store = PackageStore::new(&core);
    let (stored_files, meta) = store.read_files("xmjd").unwrap();
    let names: Vec<String> = stored_files.iter().map(|(p, _)| p.clone()).collect();
    assert_no_blocked_files(&store.package_path("xmjd").join("files"), &names);
    assert!(names.iter().any(|p| p == UNKNOWN_TYPE_PATH));
    assert!(names.iter().any(|p| p == "xmjd.user.dict.yaml"));
    for blocked in BLOCKED_USER_PATHS {
        assert!(!meta.manifest.contains_key(*blocked));
    }
    assert_userdb_identical(&userdb, &expected_userdb);

    // Update from clean package without blocked/unknown files.
    let clean = archive_from_files(&[
        ("xmjd.schema.yaml".to_owned(), minimal_schema("xmjd", "XMJD v2").into_bytes()),
        ("xmjd.dict.yaml".to_owned(), minimal_dict("xmjd").into_bytes()),
    ])
    .unwrap();
    store_cloud_archive(&core, "xmjd", Some("v2"), "official", None, &clean, &root).unwrap();
    assert_userdb_identical(&userdb, &expected_userdb);
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn local_import_zip_and_dir_skip_user_data_and_preserve_userdb() {
    for as_zip in [false, true] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let src_dir = temp.path().join("src-v1");
        fs::create_dir_all(&src_dir).unwrap();
        let mut all = vec![
            ("demo.schema.yaml".to_owned(), minimal_schema("demo", "Demo").into_bytes()),
            ("demo.dict.yaml".to_owned(), minimal_dict("demo").into_bytes()),
            ("demo.user.dict.yaml".to_owned(), b"---\nname: demo.user\n...\n".to_vec()),
        ];
        for (p, b) in blocked_entries() {
            all.push((p.to_owned(), b.to_vec()));
        }
        let import_path = if as_zip {
            let zip_path = temp.path().join("demo-v1.zip");
            let refs: Vec<(&str, &[u8])> = all.iter().map(|(k, v)| (k.as_str(), v.as_slice())).collect();
            write_zip(&zip_path, None, &refs);
            zip_path
        } else {
            for (rel, bytes) in &all {
                let p = src_dir.join(rel);
                fs::create_dir_all(p.parent().unwrap()).unwrap();
                fs::write(p, bytes).unwrap();
            }
            src_dir.clone()
        };

        let key = import_local_scheme(&host.core, &import_path, "Demo", None).unwrap();
        let runtime = root.join(format!("runtime/{key}"));
        let (userdb, expected_userdb) = seed_userdb(&runtime, "demo");

        let store = PackageStore::new(&host.core);
        let (stored_files, meta) = store.read_files(&key).unwrap();
        let names: Vec<String> = stored_files.iter().map(|(p, _)| p.clone()).collect();
        assert_no_blocked_files(&store.package_path(&key).join("files"), &names);
        assert!(names.iter().any(|p| p == UNKNOWN_TYPE_PATH));
        assert!(names.iter().any(|p| p == "demo.user.dict.yaml"));
        for blocked in BLOCKED_USER_PATHS {
            assert!(!meta.manifest.contains_key(*blocked));
        }

        host.switch_package(&key).await.unwrap();
        assert_no_blocked_files(&runtime, &names);
        assert_userdb_identical(&userdb, &expected_userdb);

        // Update (re-import) from clean package without blocked files.
        let clean_dir = temp.path().join("src-v2");
        fs::create_dir_all(&clean_dir).unwrap();
        fs::write(clean_dir.join("demo.schema.yaml"), minimal_schema("demo", "Demo v2")).unwrap();
        fs::write(clean_dir.join("demo.dict.yaml"), minimal_dict("demo")).unwrap();
        let clean_path = if as_zip {
            let zip_path = temp.path().join("demo-v2.zip");
            write_zip(
                &zip_path,
                None,
                &[
                    ("demo.schema.yaml", minimal_schema("demo", "Demo v2").as_bytes()),
                    ("demo.dict.yaml", minimal_dict("demo").as_bytes()),
                ],
            );
            zip_path
        } else {
            clean_dir
        };
        import_local_scheme(&host.core, &clean_path, "Demo", Some(&key)).unwrap();
        host.switch_package(&key).await.unwrap();
        assert_userdb_identical(&userdb, &expected_userdb);

        // Uninstall preserves userdb in uninstalled backup.
        remove_scheme_package(&host.core, &key, &host).await.unwrap();
        let backup_base = root.join(format!("migrations/uninstalled/{key}"));
        let archived_userdb = fs::read_dir(&backup_base)
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path()
            .join("demo.userdb");
        assert_userdb_identical(&archived_userdb, &expected_userdb);
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn git_import_zip_and_tar_gz_skip_user_data_and_preserve_userdb() {
    for as_tar in [false, true] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();

        let make_archive = |with_extra: bool| {
            let mut entries = vec![
                ("repo-main/gitdemo.schema.yaml".to_owned(), minimal_schema("gitdemo", "GitDemo").into_bytes()),
                ("repo-main/gitdemo.dict.yaml".to_owned(), minimal_dict("gitdemo").into_bytes()),
                ("repo-main/gitdemo.user.dict.yaml".to_owned(), b"---\nname: gitdemo.user\n...\n".to_vec()),
            ];
            if with_extra {
                for (p, b) in blocked_entries() {
                    entries.push((format!("repo-main/{p}"), b.to_vec()));
                }
            }
            let p = temp.path().join(if as_tar { "pkg.tar.gz" } else { "pkg.zip" });
            let refs: Vec<(&str, &[u8])> = entries.iter().map(|(k, v)| (k.as_str(), v.as_slice())).collect();
            if as_tar {
                write_tar_gz(&p, &refs);
            } else {
                write_zip(&p, None, &refs);
            }
            fs::read(&p).unwrap()
        };

        let payload = Arc::new(Mutex::new(make_archive(true)));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_payload = Arc::clone(&payload);
        let server = tokio::spawn(async move {
            for _ in 0..4 {
                let Ok((mut socket, _)) = listener.accept().await else {
                    break;
                };
                let mut buf = [0u8; 2048];
                let _ = socket.read(&mut buf).await;
                let body = server_payload.lock().unwrap().clone();
                let header = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nETag: \"{}\"\r\nConnection: close\r\n\r\n",
                    body.len(),
                    sha256_hex(&body)
                );
                let _ = socket.write_all(header.as_bytes()).await;
                let _ = socket.write_all(&body).await;
            }
        });

        let ext = if as_tar { "tar.gz" } else { "zip" };
        let config = GitSchemeConfig {
            repo_url: format!("http://{addr}/scheme.{ext}"),
            mode: GitSchemeMode::Branch,
            branch: None,
            asset_name: None,
            schema_id: None,
        };
        let key = import_git_scheme(&host.core, root, config, "GitDemo", None)
            .await
            .unwrap();
        let runtime = root.join(format!("runtime/{key}"));
        let (userdb, expected_userdb) = seed_userdb(&runtime, "gitdemo");

        let store = PackageStore::new(&host.core);
        let (stored_files, _) = store.read_files(&key).unwrap();
        let names: Vec<String> = stored_files.iter().map(|(p, _)| p.clone()).collect();
        assert_no_blocked_files(&store.package_path(&key).join("files"), &names);
        assert!(names.iter().any(|p| p == UNKNOWN_TYPE_PATH));
        assert!(names.iter().any(|p| p == "gitdemo.user.dict.yaml"));

        host.switch_package(&key).await.unwrap();
        assert_no_blocked_files(&runtime, &names);
        assert_userdb_identical(&userdb, &expected_userdb);

        // Sync update with clean package
        *payload.lock().unwrap() = make_archive(false);
        sync_git_scheme(&host.core, root, &key).await.unwrap();
        host.switch_package(&key).await.unwrap();
        assert_userdb_identical(&userdb, &expected_userdb);

        remove_scheme_package(&host.core, &key, &host).await.unwrap();
        let backup_base = root.join(format!("migrations/uninstalled/{key}"));
        let archived_userdb = fs::read_dir(&backup_base)
            .unwrap()
            .next()
            .unwrap()
            .unwrap()
            .path()
            .join("gitdemo.userdb");
        assert_userdb_identical(&archived_userdb, &expected_userdb);
        server.abort();
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn existing_installation_with_excluded_file_still_checks_materializes_and_updates() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let host = AddonHost::new(root);
    host.write_bundled_keytao();
    let bundled = crate::deploy::deploy_shared_data_dir(&host.core, root);

    // Seed an existing rime_ice installation as if an older App version had
    // extracted Lua/Data/X.UserDB.txt and recorded it in both package.json and
    // runtime/rime_ice/.keytao-materialize.json.
    let addon_dir = PackageStore::new(&host.core).addon_path("rime_ice");
    let files_dir = addon_dir.join("files");
    fs::create_dir_all(files_dir.join("Lua/Data")).unwrap();
    let schema_bytes = minimal_schema("rime_ice", "Rime Ice").into_bytes();
    let dict_bytes = minimal_dict("rime_ice").into_bytes();
    let legacy_userdb_txt = b"legacy unexpected userdb txt".to_vec();
    fs::write(files_dir.join("rime_ice.schema.yaml"), &schema_bytes).unwrap();
    fs::write(files_dir.join("rime_ice.dict.yaml"), &dict_bytes).unwrap();
    fs::write(files_dir.join("Lua/Data/X.UserDB.txt"), &legacy_userdb_txt).unwrap();

    let manifest_files = vec![
        serde_json::json!({
            "path": "rime_ice.schema.yaml",
            "sha256": sha256_hex(&schema_bytes),
            "size": schema_bytes.len(),
        }),
        serde_json::json!({
            "path": "rime_ice.dict.yaml",
            "sha256": sha256_hex(&dict_bytes),
            "size": dict_bytes.len(),
        }),
        serde_json::json!({
            "path": "Lua/Data/X.UserDB.txt",
            "sha256": sha256_hex(&legacy_userdb_txt),
            "size": legacy_userdb_txt.len(),
        }),
    ];
    let addon_manifest = serde_json::json!({
        "format": 1,
        "version": "old-v1",
        "source": "https://github.com/iDvel/rime-ice/tree/old-v1",
        "archive_sha256": "a".repeat(64),
        "files": manifest_files,
    });
    let package_json = serde_json::json!({
        "key": "rime_ice",
        "origin": "https://github.com/iDvel/rime-ice/tree/old-v1",
        "installed_at": 1,
        "files": manifest_files,
        "addon_manifest": addon_manifest,
        "scheme_key": "rime_ice",
        "version": "old-v1",
        "installed_at_unix": 1,
        "source": "https://github.com/iDvel/rime-ice/tree/old-v1",
        "manifest": {},
        "zip_sha256": "a".repeat(64),
    });
    fs::write(
        addon_dir.join("package.json"),
        serde_json::to_vec_pretty(&package_json).unwrap(),
    )
    .unwrap();
    fs::write(
        addon_dir.join("activation.json"),
        serde_json::to_vec_pretty(&serde_json::json!({
            "key": "rime_ice",
            "root": "",
            "owned": [],
            "generated": [],
            "backups": [],
            "scheme_key": "rime_ice",
            "manifest": {},
            "rime_lua": null,
        }))
        .unwrap(),
    )
    .unwrap();

    // Also seed a legacy runtime manifest referencing Lua/Data/X.UserDB.txt.
    let runtime = root.join("runtime/rime_ice");
    fs::create_dir_all(runtime.join("Lua/Data")).unwrap();
    fs::write(runtime.join("Lua/Data/X.UserDB.txt"), &legacy_userdb_txt).unwrap();
    fs::write(
        runtime.join(keytao_core::RuntimeDirs::MANIFEST_FILE),
        serde_json::to_vec_pretty(&serde_json::json!({
            "package": "rime_ice",
            "owned": {
                "rime_ice.schema.yaml": sha256_hex(&schema_bytes),
                "Lua/Data/X.UserDB.txt": sha256_hex(&legacy_userdb_txt),
            },
            "generated": {},
            "user_owned": {},
        }))
        .unwrap(),
    )
    .unwrap();

    // Checking status, reading inventory, and materializing must all succeed.
    let status = rime_ice::rime_ice_status(&host.core, root).unwrap();
    assert!(status.installed);
    assert_eq!(status.version, "old-v1");

    let (stored, _) = file_inventory(&addon_dir, "rime_ice").unwrap();
    assert!(
        !stored
            .files
            .iter()
            .any(|f| f.path.eq_ignore_ascii_case("Lua/Data/X.UserDB.txt"))
    );

    materialize_installed_package(&host.core, root, &bundled, "rime_ice").unwrap();
    assert!(runtime.join("rime_ice.schema.yaml").is_file());
    // Legacy file on disk is never deleted as an orphan because it was stripped from owned.
    assert_eq!(
        fs::read(runtime.join("Lua/Data/X.UserDB.txt")).unwrap(),
        legacy_userdb_txt
    );
}

#[test]
fn windows_public_stage_skips_excluded_and_unknown_files_without_failing() {
    let temp = tempfile::tempdir().unwrap();
    let package_dir = temp.path().join("pkg");
    let files_dir = package_dir.join("files");
    fs::create_dir_all(&files_dir).unwrap();
    fs::write(
        files_dir.join("demo.schema.yaml"),
        minimal_schema("demo", "Demo"),
    )
    .unwrap();
    fs::write(files_dir.join("demo.dict.yaml"), minimal_dict("demo")).unwrap();
    for (rel, bytes) in blocked_entries() {
        let p = files_dir.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(p, bytes).unwrap();
    }

    let published = crate::windows_public_schemas::public_activation_files_for_test(
        &files_dir,
    )
    .unwrap();
    assert!(published.contains_key(Path::new("demo.schema.yaml")));
    for blocked in BLOCKED_USER_PATHS {
        assert!(
            !published
                .keys()
                .any(|p| p.to_string_lossy().replace('\\', "/").eq_ignore_ascii_case(blocked)),
            "Windows public stage must not include {blocked}"
        );
    }
    assert!(
        !published
            .keys()
            .any(|p| p.to_string_lossy().replace('\\', "/").eq_ignore_ascii_case(UNKNOWN_TYPE_PATH)),
        "Windows public stage must skip unknown extension without error"
    );
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn snow_lssp_and_easy_en_skip_user_data_and_preserve_userdb() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let commit = "0123456789abcdef0123456789abcdef01234567";

    // 1. easy_en
    {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let runtime = root.join("runtime/easy_en");
        let (userdb, expected_userdb) = seed_userdb(&runtime, "easy_en");
        let cdn = crate::cdn::tests::TestCdn::start().await;
        let make_zip = |with_extra: bool| {
            let p = temp.path().join(format!("easy_en-{with_extra}.zip"));
            let schema = minimal_schema("easy_en", "Easy English");
            let dict = minimal_dict("easy_en");
            let mut entries: Vec<(String, Vec<u8>)> = vec![
                ("rime-easy-en-master/easy_en.schema.yaml".into(), schema.into_bytes()),
                ("rime-easy-en-master/easy_en.dict.yaml".into(), dict.into_bytes()),
                ("rime-easy-en-master/lua/easy_en.lua".into(), b"return {}\n".to_vec()),
                ("rime-easy-en-master/LICENSE".into(), b"MIT\n".to_vec()),
            ];
            if with_extra {
                for (path, bytes) in blocked_entries() {
                    entries.push((format!("rime-easy-en-master/{path}"), bytes.to_vec()));
                }
            }
            let refs: Vec<(&str, &[u8])> = entries.iter().map(|(k, v)| (k.as_str(), v.as_slice())).collect();
            write_zip(&p, None, &refs);
            fs::read(&p).unwrap()
        };
        let f1 = cdn.file("easy_en-1.zip", &make_zip(true));
        cdn.manifest(serde_json::json!({
            "addons": { "easy_en": { "version": "v1", "source": "https://github.com/BlindingDark/rime-easy-en/tree/master", "url": f1["url"], "size": f1["size"], "sha256": f1["sha256"] } }
        }));
        let status = crate::cdn::with_test_cdn_base(&cdn.base, async {
            crate::addon::addon_schema_install(&host.core, "easy_en".into(), &host).await
        })
        .await
        .unwrap();
        assert!(status.installed && status.deployed);
        let store_files = isolated_files(&host.core, "easy_en").unwrap();
        let (stored, _) = file_inventory(store_files.parent().unwrap(), "easy_en").unwrap();
        let names: Vec<String> = stored.files.iter().map(|f| f.path.clone()).collect();
        assert_no_blocked_files(&store_files, &names);
        assert_no_blocked_files(&runtime, &names);
        assert_userdb_identical(&userdb, &expected_userdb);

        let f2 = cdn.file("easy_en-2.zip", &make_zip(false));
        cdn.manifest(serde_json::json!({
            "addons": { "easy_en": { "version": "v2", "source": "https://github.com/BlindingDark/rime-easy-en/tree/master", "url": f2["url"], "size": f2["size"], "sha256": f2["sha256"] } }
        }));
        crate::cdn::with_test_cdn_base(&cdn.base, crate::cdn::forget_manifests()).await;
        let status = crate::cdn::with_test_cdn_base(&cdn.base, async {
            crate::addon::addon_schema_install(&host.core, "easy_en".into(), &host).await
        })
        .await
        .unwrap();
        assert!(status.installed && status.deployed);
        assert_userdb_identical(&userdb, &expected_userdb);
        crate::addon::addon_schema_uninstall(&host.core, "easy_en".into(), &host)
            .await
            .unwrap();
        assert_userdb_identical(
            &root.join("migrations/uninstalled/easy_en/easy_en.userdb"),
            &expected_userdb,
        );
    }

    // 2. snow_jiandao (via rime_snow::prepare_archive + store_cloud_archive)
    {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let runtime = root.join("runtime/snow_jiandao");
        let (userdb, expected_userdb) = seed_userdb(&runtime, "snow_jiandao");
        let make_raw = |with_extra: bool| {
            let p = temp.path().join(format!("snow-{with_extra}.zip"));
            let schema = minimal_schema("snow_jiandao", "Snow");
            let dict = minimal_dict("snow_jiandao");
            let mut entries: Vec<(&str, &[u8])> = vec![
                ("snow_jiandao.schema.yaml", schema.as_bytes()),
                ("snow_jiandao.dict.yaml", dict.as_bytes()),
            ];
            if with_extra {
                entries.extend(blocked_entries());
            }
            write_zip(&p, None, &entries);
            fs::read(&p).unwrap()
        };
        let prepared1 = crate::rime_snow::prepare_archive(&host.core, make_raw(true)).unwrap();
        store_cloud_archive(&host.core, "snow_jiandao", Some("v1"), "official", None, &prepared1, root)
            .unwrap();
        let store = PackageStore::new(&host.core);
        let (stored, _) = store.read_files("snow_jiandao").unwrap();
        let names: Vec<String> = stored.iter().map(|(p, _)| p.clone()).collect();
        assert_no_blocked_files(&store.package_path("snow_jiandao").join("files"), &names);
        assert!(names.iter().any(|p| p == UNKNOWN_TYPE_PATH));
        host.switch_package("snow_jiandao").await.unwrap();
        assert_userdb_identical(&userdb, &expected_userdb);

        let prepared2 = crate::rime_snow::prepare_archive(&host.core, make_raw(false)).unwrap();
        store_cloud_archive(&host.core, "snow_jiandao", Some("v2"), "official", None, &prepared2, root)
            .unwrap();
        host.switch_package("snow_jiandao").await.unwrap();
        assert_userdb_identical(&userdb, &expected_userdb);
        remove_scheme_package(&host.core, "snow_jiandao", &host).await.unwrap();
        assert_userdb_identical(
            &root.join("migrations/uninstalled/snow_jiandao/snow_jiandao.userdb"),
            &expected_userdb,
        );
    }

    // 3. triple_pinyin_lssp (extraction with blocked + unknown files)
    {
        let temp = tempfile::tempdir().unwrap();
        let work = temp.path().join("lssp-work");
        fs::create_dir_all(&work).unwrap();
        let main_zip = work.join("download.zip");
        let wx_zip = work.join("wanxiang.zip");
        let stroke_zip = work.join("stroke.zip");

        let mut main_entries: Vec<(String, Vec<u8>)> = vec![
            (
                "rime-triple-pinyin-lssp-main/triple_pinyin_lssp.schema.yaml".into(),
                "schema:\n  schema_id: triple_pinyin_lssp\n  dependencies:\n    - lssp_stroke\nengine:\n  processors: []\n  translators: []\n  filters: []\n".into(),
            ),
            ("rime-triple-pinyin-lssp-main/triple_pinyin.yaml".into(), b"menu: {}\n".to_vec()),
            (
                "rime-triple-pinyin-lssp-main/triple_pinyin.dict.yaml".into(),
                "---\nname: triple_pinyin\nimport_tables:\n  - dicts/zi\n...\n词\tci\n".into(),
            ),
            ("rime-triple-pinyin-lssp-main/triple_pinyin.additional.dict.yaml".into(), minimal_dict("triple_pinyin.additional").into_bytes()),
            ("rime-triple-pinyin-lssp-main/triple_pinyin.ddpy.dict.yaml".into(), minimal_dict("triple_pinyin.ddpy").into_bytes()),
            ("rime-triple-pinyin-lssp-main/LICENSE".into(), b"LGPL-3.0\n".to_vec()),
        ];
        for m in ["limited", "lssp_processor", "triple_pinyin_lssp", "aux_code_stroke"] {
            main_entries.push((format!("rime-triple-pinyin-lssp-main/lua/{m}.lua"), b"return {}\n".to_vec()));
        }
        for (path, bytes) in blocked_entries() {
            main_entries.push((format!("rime-triple-pinyin-lssp-main/{path}"), bytes.to_vec()));
        }
        let main_refs: Vec<(&str, &[u8])> = main_entries.iter().map(|(k, v)| (k.as_str(), v.as_slice())).collect();
        write_zip(&main_zip, Some(commit), &main_refs);

        let tables = [
            "zi", "jichu", "lianxiang", "duoyin", "shici", "diming", "yixue",
            "huaxue", "yaopin", "mingren", "yiren", "wuzhong", "renming", "fangyan",
        ];
        let mut wx_entries: Vec<(String, Vec<u8>)> = tables
            .iter()
            .map(|t| (format!("dicts/{t}.dict.yaml"), minimal_dict(t).into_bytes()))
            .collect();
        for (path, bytes) in blocked_entries() {
            wx_entries.push((path.to_owned(), bytes.to_vec()));
        }
        let wx_refs: Vec<(&str, &[u8])> = wx_entries.iter().map(|(k, v)| (k.as_str(), v.as_slice())).collect();
        write_zip(&wx_zip, None, &wx_refs);

        write_zip(
            &stroke_zip,
            None,
            &[
                ("rime-stroke-master/stroke.schema.yaml", minimal_schema("stroke", "Stroke").as_bytes()),
                ("rime-stroke-master/stroke.dict.yaml", minimal_dict("stroke").as_bytes()),
                ("rime-stroke-master/LICENSE", b"LGPL-3.0\n"),
                ("rime-stroke-master/lua/data/predict.userdb.txt", b"ignored"),
            ],
        );

        let stage = work.join("stage");
        let pkg = crate::wanxiang::RemotePackage {
            version: "v1".into(),
            source: format!("https://github.com/arsenali/rime-triple-pinyin-lssp/commit/{commit}"),
            file: Default::default(),
        };
        let files = crate::shape_addons::Package::Lssp
            .extract(&main_zip, &stage, &pkg)
            .unwrap();
        let names: Vec<String> = files.iter().map(|f| f.path.clone()).collect();
        assert_no_blocked_files(&stage, &names);
    }
}

#[tokio::test]
#[ignore = "network: downloads every package from live CDN and Wanxiang v18.4.3"]
async fn live_cdn_and_wanxiang_v18_4_3_all_packages_install_cleanly() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let manifest = crate::cdn::with_test_cdn_base(
        crate::cdn::DEFAULT_CDN_BASE_URL,
        crate::cdn::schemes_manifest(),
    )
    .await
    .expect("fetch live CDN manifest");

    let mut rows: Vec<(String, String, String, usize, String)> = Vec::new();
    let mut failures: Vec<String> = Vec::new();

    // 1. All schemes in manifest.schemes
    for (key, entry) in &manifest.schemes {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("rime");
        fs::create_dir_all(&root).unwrap();
        let core = open_core(temp.path());
        let res = crate::cdn::with_test_cdn_base(crate::cdn::DEFAULT_CDN_BASE_URL, async {
            crate::packages::download_scheme_package(&core, key, &root).await
        })
        .await;
        match res {
            Ok(()) => {
                let (files, _) = PackageStore::new(&core).read_files(key).unwrap();
                let bad: Vec<_> = files
                    .iter()
                    .filter(|(p, _)| crate::package_activation::refused_user_data(p))
                    .map(|(p, _)| p.clone())
                    .collect();
                if !bad.is_empty() {
                    failures.push(format!("scheme/{key}: leaked user data {bad:?}"));
                    rows.push(("scheme".into(), key.clone(), entry.version.clone(), files.len(), format!("LEAK:{bad:?}")));
                } else {
                    rows.push(("scheme".into(), key.clone(), entry.version.clone(), files.len(), "OK".into()));
                }
            }
            Err(err) => {
                failures.push(format!("scheme/{key}: {err}"));
                rows.push(("scheme".into(), key.clone(), entry.version.clone(), 0, format!("ERR: {err}")));
            }
        }
        drop(temp);
    }

    // 2. All non-wanxiang add-ons in manifest.addons.entries
    for (id, entry) in &manifest.addons.entries {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("rime");
        fs::create_dir_all(&root).unwrap();
        let core = open_core(temp.path());
        let res = crate::cdn::with_test_cdn_base(crate::cdn::DEFAULT_CDN_BASE_URL, async {
            match id.as_str() {
                "easy_en" => crate::addon::reinstall_store_only(&core, &root).await,
                "rime_ice" => crate::rime_ice::reinstall_store_only(&core, &root).await,
                "rime_mint" => crate::rime_mint::reinstall_store_only(&core, &root).await,
                "rime_frost" => crate::rime_frost::reinstall_store_only(&core, &root).await,
                "snow_jiandao" => {
                    crate::shape_addons::SNOW
                        .reinstall_store_only(&core, &root, crate::cdn::addon_package("snow_jiandao"))
                        .await
                }
                "triple_pinyin_lssp" => crate::rime_lssp::reinstall_store_only(&core, &root).await,
                other => Err(format!("unknown addon in manifest: {other}")),
            }
        })
        .await;
        match res {
            Ok(()) => {
                let addon_dir = PackageStore::new(&core).addon_path(id);
                let (stored, _) = file_inventory(&addon_dir, id).unwrap();
                let bad: Vec<_> = stored
                    .files
                    .iter()
                    .filter(|f| crate::package_activation::refused_user_data(&f.path))
                    .map(|f| f.path.clone())
                    .collect();
                if !bad.is_empty() {
                    failures.push(format!("addon/{id}: leaked user data {bad:?}"));
                    rows.push(("addon".into(), id.clone(), entry.version.clone(), stored.files.len(), format!("LEAK:{bad:?}")));
                } else {
                    rows.push(("addon".into(), id.clone(), entry.version.clone(), stored.files.len(), "OK".into()));
                }
            }
            Err(err) => {
                failures.push(format!("addon/{id}: {err}"));
                rows.push(("addon".into(), id.clone(), entry.version.clone(), 0, format!("ERR: {err}")));
            }
        }
        drop(temp);
    }

    // 3. All Wanxiang variants in manifest.addons.wanxiang
    if let Some(wx) = &manifest.addons.wanxiang {
        for variant in wx.variants.keys() {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("rime");
            fs::create_dir_all(&root).unwrap();
            let core = open_core(temp.path());
            let res = crate::cdn::with_test_cdn_base(crate::cdn::DEFAULT_CDN_BASE_URL, async {
                wanxiang::reinstall_store_only(&core, &root, Some(variant)).await
            })
            .await;
            match res {
                Ok(()) => {
                    let addon_dir = PackageStore::new(&core).addon_path(wanxiang::SCHEMA_ID);
                    let (stored, _) = file_inventory(&addon_dir, wanxiang::SCHEMA_ID).unwrap();
                    let bad: Vec<_> = stored
                        .files
                        .iter()
                        .filter(|f| crate::package_activation::refused_user_data(&f.path))
                        .map(|f| f.path.clone())
                        .collect();
                    if !bad.is_empty() {
                        failures.push(format!("wanxiang/{variant}: leaked user data {bad:?}"));
                        rows.push(("wanxiang".into(), variant.clone(), wx.version.clone(), stored.files.len(), format!("LEAK:{bad:?}")));
                    } else {
                        rows.push(("wanxiang".into(), variant.clone(), wx.version.clone(), stored.files.len(), "OK".into()));
                    }
                }
                Err(err) => {
                    failures.push(format!("wanxiang/{variant}: {err}"));
                    rows.push(("wanxiang".into(), variant.clone(), wx.version.clone(), 0, format!("ERR: {err}")));
                }
            }
            drop(temp);
        }
    }

    // 4. Wanxiang v18.4.3 base and flypy via plain public GET (no GitHub API)
    let client = reqwest::Client::builder()
        .user_agent("KeyTao-Test/1.0")
        .connect_timeout(std::time::Duration::from_secs(15))
        .timeout(std::time::Duration::from_secs(300))
        .build()
        .unwrap();
    for (variant, url) in [
        (
            "base",
            "https://github.com/amzxyz/rime-wanxiang/releases/download/v18.4.3/rime-wanxiang-base.zip",
        ),
        (
            "flypy",
            "https://github.com/amzxyz/rime-wanxiang/releases/download/v18.4.3/rime-wanxiang-flypy-fuzhu.zip",
        ),
    ] {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("rime");
        fs::create_dir_all(&root).unwrap();
        let core = open_core(temp.path());
        let archive_path = temp.path().join("v18.4.3.zip");
        let download_res: Result<(), String> = async {
            let resp = client
                .get(url)
                .send()
                .await
                .map_err(|e| e.to_string())?
                .error_for_status()
                .map_err(|e| e.to_string())?;
            let bytes = resp.bytes().await.map_err(|e| e.to_string())?;
            fs::write(&archive_path, &bytes).map_err(|e| e.to_string())?;
            Ok(())
        }
        .await;
        match download_res {
            Ok(()) => {
                let pkg = wanxiang::RemotePackage {
                    version: "v18.4.3".into(),
                    source: "https://github.com/amzxyz/rime-wanxiang/releases/tag/v18.4.3".into(),
                    file: Default::default(),
                };
                match wanxiang::install_archive_into_store_for_test(
                    &core,
                    &root,
                    &archive_path,
                    &pkg,
                    variant,
                ) {
                    Ok(_) => {
                        let addon_dir = PackageStore::new(&core).addon_path(wanxiang::SCHEMA_ID);
                        let (stored, _) = file_inventory(&addon_dir, wanxiang::SCHEMA_ID).unwrap();
                        let bad: Vec<_> = stored
                            .files
                            .iter()
                            .filter(|f| crate::package_activation::refused_user_data(&f.path))
                            .map(|f| f.path.clone())
                            .collect();
                        if !bad.is_empty() {
                            failures.push(format!("wanxiang-v18.4.3/{variant}: leaked {bad:?}"));
                            rows.push(("wanxiang-v18.4.3".into(), variant.into(), "v18.4.3".into(), stored.files.len(), format!("LEAK:{bad:?}")));
                        } else {
                            rows.push(("wanxiang-v18.4.3".into(), variant.into(), "v18.4.3".into(), stored.files.len(), "OK".into()));
                        }
                    }
                    Err(err) => {
                        failures.push(format!("wanxiang-v18.4.3/{variant}: {err}"));
                        rows.push(("wanxiang-v18.4.3".into(), variant.into(), "v18.4.3".into(), 0, format!("ERR: {err}")));
                    }
                }
            }
            Err(err) => {
                failures.push(format!("wanxiang-v18.4.3/{variant} download: {err}"));
                rows.push(("wanxiang-v18.4.3".into(), variant.into(), "v18.4.3".into(), 0, format!("DL_ERR: {err}")));
            }
        }
        drop(temp);
    }

    eprintln!("\n| Kind | Package | Version | Files | Result |");
    eprintln!("| --- | --- | --- | ---: | --- |");
    for (kind, name, version, count, status) in &rows {
        eprintln!("| {kind} | {name} | {version} | {count} | {status} |");
    }
    assert!(failures.is_empty(), "Live CDN/v18.4.3 failures:\n{}", failures.join("\n"));
}

#[cfg(target_os = "macos")]
#[tokio::test]
#[ignore = "network: deploys real Wanxiang base from CDN with vendored librime and verifies learning"]
async fn live_cdn_wanxiang_base_deploys_with_librime_and_keeps_learned_word() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();

    // Point resource_dir to vendored librime macos-universal so deploy uses real vendored rime-data.
    let vendored = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../vendor/librime/macos-universal");
    assert!(
        vendored.join("rime-data").is_dir(),
        "vendored rime-data missing at {}",
        vendored.display()
    );
    let core = Core::new(
        AppEnv {
            data_dir: root.join("app-state"),
            cache_dir: root.join("cache"),
            resource_dir: vendored.clone(),
            app_version: "test".into(),
            platform: Platform::MacOs,
        },
        Arc::new(NullSink),
    )
    .unwrap();
    let mut host = AddonHost::new(root);
    host.core = core;

    let status = crate::cdn::with_test_cdn_base(crate::cdn::DEFAULT_CDN_BASE_URL, async {
        wanxiang::manage_wanxiang(&host.core, true, "base".into(), &host).await
    })
    .await
    .expect("install and deploy real Wanxiang base from CDN");
    assert!(status.installed && status.deployed, "status={status:?}");
    host.switch_package(wanxiang::SCHEMA_ID)
        .await
        .expect("switch to wanxiang");

    let shared = vendored.join("rime-data").to_string_lossy().into_owned();

    // Run 1: type `nihao`, verify candidates, commit a distinctive multi-syllable phrase to learn it.
    let learned_text: String;
    {
        let runtime = keytao_core::ImeRuntime::with_dirs(root, shared.clone());
        runtime.init_without_deploy().expect("init runtime run 1");
        let session = runtime.create_session().expect("create session run 1");
        session.select_schema("wanxiang").expect("select wanxiang");
        session.set_ascii_mode(false).expect("disable ascii mode");

        let mut last_state = None;
        for b in b"nihao" {
            last_state = session.process_key_result(u32::from(*b), 0).map(|r| r.state);
        }
        let state = last_state.expect("candidates for nihao");
        let texts: Vec<String> = state.candidates.iter().map(|c| c.text.clone()).collect();
        eprintln!("Wanxiang CDN run 1 `nihao` candidates: {texts:?}");
        assert!(
            texts.iter().any(|t| t == "你好"),
            "expected 你好 in candidates, got {texts:?}"
        );
        // Clear current composition (Escape = 0xff1b)
        let _ = session.process_key_result(0xff1b, 0);

        // Compose and commit a multi-syllable sequence so Rime records it in userdb.
        // Type `ceshiwanxiang` and select candidate 1 (` ` = 0x20) until committed.
        let mut committed = String::new();
        for b in b"ceshiwanxiang" {
            let _ = session.process_key_result(u32::from(*b), 0);
        }
        for _ in 0..8 {
            if let Some(res) = session.process_key_result(u32::from(b' '), 0) {
                if let Some(text) = res.state.committed {
                    committed.push_str(&text);
                }
                if res.state.candidates.is_empty() && res.state.preedit.is_empty() {
                    break;
                }
            } else {
                break;
            }
        }
        assert!(!committed.is_empty(), "expected non-empty committed phrase");
        eprintln!("Wanxiang CDN run 1 committed learned phrase: {committed:?}");
        learned_text = committed;
        drop(session);
        runtime.shutdown().expect("shutdown runtime run 1");
    }

    // Verify a userdb directory was created under runtime/wanxiang.
    let runtime_dir = root.join("runtime/wanxiang");
    let userdb_dirs: Vec<_> = fs::read_dir(&runtime_dir)
        .unwrap()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.is_dir()
                && p.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.ends_with(".userdb"))
        })
        .collect();
    assert!(
        !userdb_dirs.is_empty(),
        "expected *.userdb folder in {}",
        runtime_dir.display()
    );
    eprintln!("Created userdb folders: {userdb_dirs:?}");

    // Re-install/update Wanxiang base from CDN (simulating a second install/update run)
    // and verify the learned word survives in Run 2!
    let status2 = crate::cdn::with_test_cdn_base(crate::cdn::DEFAULT_CDN_BASE_URL, async {
        wanxiang::manage_wanxiang(&host.core, true, "base".into(), &host).await
    })
    .await
    .expect("second Wanxiang base install/update");
    assert!(status2.installed && status2.deployed);

    {
        let runtime = keytao_core::ImeRuntime::with_dirs(root, shared);
        runtime.init_without_deploy().expect("init runtime run 2");
        let session = runtime.create_session().expect("create session run 2");
        session.select_schema("wanxiang").expect("select wanxiang run 2");
        session.set_ascii_mode(false).expect("disable ascii mode run 2");

        let mut last_state = None;
        for b in b"ceshiwanxiang" {
            last_state = session.process_key_result(u32::from(*b), 0).map(|r| r.state);
        }
        let state = last_state.expect("candidates for ceshiwanxiang run 2");
        let texts: Vec<String> = state.candidates.iter().map(|c| c.text.clone()).collect();
        eprintln!("Wanxiang CDN run 2 `ceshiwanxiang` candidates: {texts:?}");
        assert!(
            texts.iter().any(|t| t == &learned_text),
            "expected learned phrase {learned_text:?} to be kept in run 2, got {texts:?}"
        );
        drop(session);
        runtime.shutdown().expect("shutdown runtime run 2");
    }
}

#[test]
fn unsafe_paths_symlinks_missing_required_and_broken_archives_still_fail() {
    let temp = tempfile::tempdir().unwrap();

    // Missing required file
    let missing = temp.path().join("missing.zip");
    write_zip(&missing, None, &[("readme.txt", b"no schema")]);
    assert!(
        generic_rime::extract_archive(
            &missing,
            &temp.path().join("stage-missing"),
            Some("wanxiang"),
            generic_rime::DEFAULT_MAX_EXPANDED_BYTES,
        )
        .is_err()
    );

    // Traversal path
    let traversal = temp.path().join("traversal.zip");
    write_zip(
        &traversal,
        None,
        &[
            ("demo.schema.yaml", minimal_schema("demo", "Demo").as_bytes()),
            ("../escape.txt", b"bad"),
        ],
    );
    assert!(
        generic_rime::extract_archive(
            &traversal,
            &temp.path().join("stage-traversal"),
            Some("demo"),
            generic_rime::DEFAULT_MAX_EXPANDED_BYTES,
        )
        .is_err()
    );

    // Broken archive
    let broken = temp.path().join("broken.zip");
    fs::write(&broken, b"not a zip").unwrap();
    assert!(
        generic_rime::extract_archive(
            &broken,
            &temp.path().join("stage-broken"),
            Some("demo"),
            generic_rime::DEFAULT_MAX_EXPANDED_BYTES,
        )
        .is_err()
    );

    // Symlink
    let link_zip = temp.path().join("link.zip");
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    zip.start_file("demo.schema.yaml", SimpleFileOptions::default()).unwrap();
    zip.write_all(minimal_schema("demo", "Demo").as_bytes()).unwrap();
    zip.add_symlink("lua/link.lua", "../../etc/passwd", SimpleFileOptions::default())
        .unwrap();
    fs::write(&link_zip, zip.finish().unwrap().into_inner()).unwrap();
    assert!(
        generic_rime::extract_archive(
            &link_zip,
            &temp.path().join("stage-link"),
            Some("demo"),
            generic_rime::DEFAULT_MAX_EXPANDED_BYTES,
        )
        .is_err()
    );
}

#[test]
fn finding4_user_modified_user_dict_survives_case_and_unicode_variant_update() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let host = AddonHost::new(root);
    host.write_bundled_keytao();
    let bundled = root.join("bundled");

    // 1. Initial local import shipping lowercase & NFC user dictionaries.
    let v1_dir = temp.path().join("v1");
    fs::create_dir_all(&v1_dir).unwrap();
    fs::write(v1_dir.join("demo.schema.yaml"), minimal_schema("demo", "Demo")).unwrap();
    fs::write(v1_dir.join("demo.dict.yaml"), minimal_dict("demo")).unwrap();
    let init_dict = "---\nname: demo.user\nversion: \"1\"\n...\n初始词\tcs\n";
    let init_cafe = "---\nname: cafe.user\nversion: \"1\"\n...\n咖啡\tkf\n";
    fs::write(v1_dir.join("demo.user.dict.yaml"), init_dict).unwrap();
    fs::write(v1_dir.join("caf\u{00e9}.user.dict.yaml"), init_cafe).unwrap();

    let key = import_local_scheme(&host.core, &v1_dir, "DemoUserDict", None).unwrap();
    materialize_installed_package(&host.core, root, &bundled, &key).unwrap();

    // User edits both dictionaries in runtime.
    let runtime = root.join("runtime").join(&key);
    let user_edited_demo = "---\nname: demo.user\nversion: \"1\"\n...\n用户私词\tyh\n";
    let user_edited_cafe = "---\nname: cafe.user\nversion: \"1\"\n...\n用户咖啡\tyk\n";
    fs::write(runtime.join("demo.user.dict.yaml"), user_edited_demo).unwrap();
    fs::write(runtime.join("caf\u{00e9}.user.dict.yaml"), user_edited_cafe).unwrap();

    // 2. Update package shipping case-variant Demo.User.Dict.YAML and NFD cafe\u0301.user.dict.yaml.
    let v2_zip = temp.path().join("v2.zip");
    write_zip(
        &v2_zip,
        None,
        &[
            ("demo.schema.yaml", minimal_schema("demo", "Demo").as_bytes()),
            ("demo.dict.yaml", minimal_dict("demo").as_bytes()),
            ("Demo.User.Dict.YAML", b"---\nname: demo.user\nversion: \"2\"\n...\n\xe8\xa6\x86\xe7\x9b\x96\xe8\xaf\x8d\tfg\n"),
            ("cafe\u{0301}.user.dict.yaml", b"---\nname: cafe.user\nversion: \"2\"\n...\n\xe8\xa6\x86\xe7\x9b\x96\xe5\x92\x96\xe5\x95\xa1\tfk\n"),
        ],
    );
    let key2 = import_local_scheme(&host.core, &v2_zip, "DemoUserDict", Some(&key)).unwrap();
    assert_eq!(key2, key);
    materialize_installed_package(&host.core, root, &bundled, &key).unwrap();

    let actual_demo = fs::read_to_string(runtime.join("demo.user.dict.yaml")).unwrap();
    assert!(
        actual_demo.contains("用户私词"),
        "case-variant package update overwrote user-modified demo.user.dict.yaml: {actual_demo}"
    );
    let actual_cafe = fs::read_to_string(runtime.join("caf\u{00e9}.user.dict.yaml")).unwrap();
    assert!(
        actual_cafe.contains("用户咖啡"),
        "NFD-variant package update overwrote user-modified café.user.dict.yaml: {actual_cafe}"
    );
}

#[test]
fn finding5_unicode_case_and_nfc_nfd_duplicates_hard_fail_before_writing() {
    let temp = tempfile::tempdir().unwrap();
    let cases: [(&str, &str, &str); 2] = [
        ("umlaut", "Ä.txt", "ä.txt"),
        ("nfc-nfd", "caf\u{00e9}.txt", "cafe\u{0301}.txt"),
    ];
    for (label, first, second) in cases {
        let zip_path = temp.path().join(format!("{label}.zip"));
        write_zip(
            &zip_path,
            None,
            &[
                ("demo.schema.yaml", minimal_schema("demo", "Demo").as_bytes()),
                ("demo.dict.yaml", minimal_dict("demo").as_bytes()),
                (first, b"first"),
                (second, b"second"),
            ],
        );

        // 1. generic_rime::extract_archive
        let gr_stage = temp.path().join(format!("gr-{label}"));
        assert!(
            generic_rime::extract_archive(
                &zip_path,
                &gr_stage,
                Some("demo"),
                generic_rime::DEFAULT_MAX_EXPANDED_BYTES,
            )
            .is_err(),
            "generic_rime must reject {label} duplicate"
        );
        assert!(!gr_stage.exists(), "generic_rime must not leave staged files on {label}");

        // 2. wanxiang::extract_package_with_limit
        let wx_stage = temp.path().join(format!("wx-{label}"));
        fs::create_dir_all(&wx_stage).unwrap();
        assert!(
            wanxiang::extract_package_with_limit(
                &zip_path,
                &wx_stage,
                |name| Some(name.to_owned()),
                |_, _| Ok(()),
                generic_rime::DEFAULT_MAX_EXPANDED_BYTES,
            )
            .is_err(),
            "wanxiang::extract_package_with_limit must reject {label} duplicate"
        );
        assert_eq!(
            fs::read_dir(&wx_stage).unwrap().count(),
            0,
            "wanxiang::extract_package_with_limit must fail before writing any file on {label}"
        );

        // 3. store_cloud_archive (packages::checked_archive_paths + PackageStore::write_archive_with)
        let root = temp.path().join(format!("cloud-{label}"));
        fs::create_dir_all(&root).unwrap();
        let core = open_core(&root);
        let bytes = fs::read(&zip_path).unwrap();
        assert!(
            store_cloud_archive(&core, "demo", Some("v1"), "cloud", None, &bytes, &root).is_err(),
            "store_cloud_archive must reject {label} duplicate"
        );

        // 4. local_import::extract_filtered_zip
        let local_dest = temp.path().join(format!("local-{label}"));
        fs::create_dir_all(&local_dest).unwrap();
        assert!(
            crate::packages::extract_filtered_zip_for_test(
                fs::File::open(&zip_path).unwrap(),
                &local_dest,
                true,
            )
            .is_err(),
            "local_import must reject {label} duplicate"
        );
        assert_eq!(
            fs::read_dir(&local_dest).unwrap().count(),
            0,
            "local_import must fail before writing any file on {label}"
        );
    }
}

#[test]
fn finding6_symlinks_under_excluded_paths_hard_fail_in_local_archives() {
    let temp = tempfile::tempdir().unwrap();
    let core = open_core(temp.path());

    for (label, symlink_path) in [
        ("lua-sync", "lua/sync/evil.lua"),
        ("lua-userdb", "lua/data/x.userdb.txt"),
        ("macosx", "__MACOSX/evil.txt"),
    ] {
        let zip_path = temp.path().join(format!("symlink-{label}.zip"));
        let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
        let opts = SimpleFileOptions::default();
        zip.start_file("demo.schema.yaml", opts).unwrap();
        zip.write_all(minimal_schema("demo", "Demo").as_bytes()).unwrap();
        zip.start_file("demo.dict.yaml", opts).unwrap();
        zip.write_all(minimal_dict("demo").as_bytes()).unwrap();
        zip.add_symlink(symlink_path, "../../etc/passwd", opts).unwrap();
        fs::write(&zip_path, zip.finish().unwrap().into_inner()).unwrap();

        let dest = temp.path().join(format!("dest-{label}"));
        fs::create_dir_all(&dest).unwrap();
        assert!(
            crate::packages::extract_filtered_zip_for_test(
                fs::File::open(&zip_path).unwrap(),
                &dest,
                true,
            )
            .is_err(),
            "extract_filtered_zip must hard-fail on symlink under excluded path {symlink_path}"
        );
        assert!(
            import_local_scheme(&core, &zip_path, label, None).is_err(),
            "import_local_scheme must hard-fail on symlink under excluded path {symlink_path}"
        );
    }
}

#[cfg(unix)]
#[test]
fn finding7_cloud_package_skips_excluded_sync_even_when_user_sync_is_symlink() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("rime");
    let external_sync = temp.path().join("dropbox-sync");
    fs::create_dir_all(&root).unwrap();
    fs::create_dir_all(&external_sync).unwrap();
    std::os::unix::fs::symlink(&external_sync, root.join("sync")).unwrap();

    let core = open_core(temp.path());
    let zip_path = temp.path().join("cloud-with-sync.zip");
    write_zip(
        &zip_path,
        None,
        &[
            ("demo.schema.yaml", minimal_schema("demo", "Demo").as_bytes()),
            ("demo.dict.yaml", minimal_dict("demo").as_bytes()),
            ("sync/a.txt", b"ignored sync file"),
        ],
    );
    let bytes = fs::read(&zip_path).unwrap();
    store_cloud_archive(&core, "xmjd", Some("v1"), "cloud", None, &bytes, &root)
        .expect("excluded sync/* in archive must be skipped even when user_root/sync is a symlink");
    let (stored, _) = PackageStore::new(&core).read_files("xmjd").unwrap();
    assert!(!stored.iter().any(|(p, _)| p == "sync/a.txt"));

    // But a symlink inside the archive under sync/* must STILL hard-fail!
    let bad_zip = temp.path().join("cloud-sync-symlink.zip");
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    let opts = SimpleFileOptions::default();
    zip.start_file("demo.schema.yaml", opts).unwrap();
    zip.write_all(minimal_schema("demo", "Demo").as_bytes()).unwrap();
    zip.add_symlink("sync/evil.txt", "../../etc/passwd", opts).unwrap();
    fs::write(&bad_zip, zip.finish().unwrap().into_inner()).unwrap();
    let bad_bytes = fs::read(&bad_zip).unwrap();
    assert!(
        store_cloud_archive(&core, "xmjd", Some("v2"), "cloud", None, &bad_bytes, &root).is_err(),
        "archive symlink under excluded sync/* must still hard-fail"
    );
}

#[test]
fn finding8_legacy_store_excluded_files_not_copied_to_fresh_runtime_and_existing_untouched() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let host = AddonHost::new(root);
    host.write_bundled_keytao();
    let bundled = root.join("bundled");

    // Seed a legacy 3.0.4 cloud package store containing installation.yaml and weasel.custom.yaml.
    let store = PackageStore::new(&host.core);
    let pkg_dir = store.package_path("xmjd");
    let files_dir = pkg_dir.join("files");
    fs::create_dir_all(&files_dir).unwrap();
    let schema_bytes = minimal_schema("xmjd", "XMJD").into_bytes();
    let dict_bytes = minimal_dict("xmjd").into_bytes();
    let install_bytes = b"installation_id: legacy\n".to_vec();
    let weasel_bytes = b"patch: {style/color_scheme: legacy}\n".to_vec();
    fs::write(files_dir.join("xmjd.schema.yaml"), &schema_bytes).unwrap();
    fs::write(files_dir.join("xmjd.dict.yaml"), &dict_bytes).unwrap();
    fs::write(files_dir.join("installation.yaml"), &install_bytes).unwrap();
    fs::write(files_dir.join("weasel.custom.yaml"), &weasel_bytes).unwrap();
    fs::write(
        pkg_dir.join("package.json"),
        serde_json::to_vec_pretty(&serde_json::json!({
            "key": "xmjd",
            "origin": null,
            "installed_at": 1,
            "scheme_key": "xmjd",
            "version": "3.0.4",
            "installed_at_unix": 1,
            "source": "cloud",
            "display_name": "XMJD",
            "manifest": {
                "xmjd.schema.yaml": sha256_hex(&schema_bytes),
                "xmjd.dict.yaml": sha256_hex(&dict_bytes),
                "installation.yaml": sha256_hex(&install_bytes),
                "weasel.custom.yaml": sha256_hex(&weasel_bytes),
            },
            "zip_sha256": "0".repeat(64),
            "files": [
                {"path": "xmjd.schema.yaml", "sha256": sha256_hex(&schema_bytes), "size": schema_bytes.len()},
                {"path": "xmjd.dict.yaml", "sha256": sha256_hex(&dict_bytes), "size": dict_bytes.len()},
                {"path": "installation.yaml", "sha256": sha256_hex(&install_bytes), "size": install_bytes.len()},
                {"path": "weasel.custom.yaml", "sha256": sha256_hex(&weasel_bytes), "size": weasel_bytes.len()},
            ]
        }))
        .unwrap(),
    )
    .unwrap();

    host.core
        .update_state(|state| {
            state.installed_packages.insert(
                "xmjd".into(),
                crate::state::InstalledPackage {
                    version: Some("3.0.4".into()),
                },
            );
        })
        .unwrap();

    // A. Materialize into a fresh runtime -> must NOT copy installation.yaml or weasel.custom.yaml.
    materialize_installed_package(&host.core, root, &bundled, "xmjd").unwrap();
    let runtime = root.join("runtime/xmjd");
    assert!(runtime.join("xmjd.schema.yaml").is_file());
    assert!(
        !runtime.join("installation.yaml").exists(),
        "fresh runtime must not receive installation.yaml from legacy store"
    );
    assert!(
        !runtime.join("weasel.custom.yaml").exists(),
        "fresh runtime must not receive weasel.custom.yaml from legacy store"
    );

    // B. Existing runtime that already had installation.yaml and weasel.custom.yaml in disk + owned
    // must NOT delete them on disk when re-materialized.
    fs::write(runtime.join("installation.yaml"), &install_bytes).unwrap();
    fs::write(runtime.join("weasel.custom.yaml"), &weasel_bytes).unwrap();
    let manifest_path = runtime.join(keytao_core::RuntimeDirs::MANIFEST_FILE);
    let mut manifest: serde_json::Value =
        serde_json::from_slice(&fs::read(&manifest_path).unwrap()).unwrap();
    manifest["owned"]["installation.yaml"] = serde_json::json!(sha256_hex(&install_bytes));
    manifest["owned"]["weasel.custom.yaml"] = serde_json::json!(sha256_hex(&weasel_bytes));
    fs::write(&manifest_path, serde_json::to_vec_pretty(&manifest).unwrap()).unwrap();

    materialize_installed_package(&host.core, root, &bundled, "xmjd").unwrap();
    assert_eq!(
        fs::read(runtime.join("installation.yaml")).unwrap(),
        install_bytes,
        "existing runtime installation.yaml must not be deleted"
    );
    assert_eq!(
        fs::read(runtime.join("weasel.custom.yaml")).unwrap(),
        weasel_bytes,
        "existing runtime weasel.custom.yaml must not be deleted"
    );
}

#[test]
fn finding9_local_folder_import_skips_case_variant_default_custom_yaml() {
    let temp = tempfile::tempdir().unwrap();
    let core = open_core(temp.path());
    let src = temp.path().join("folder");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join("demo.schema.yaml"), minimal_schema("demo", "Demo")).unwrap();
    fs::write(src.join("demo.dict.yaml"), minimal_dict("demo")).unwrap();
    fs::write(src.join("Default.Custom.Yaml"), b"patch: {menu/page_size: 9}\n").unwrap();

    let key = import_local_scheme(&core, &src, "CaseDefault", None)
        .expect("local folder with Default.Custom.Yaml must import without duplicate error");
    let (stored, _) = PackageStore::new(&core).read_files(&key).unwrap();
    assert!(!stored.iter().any(|(p, _)| p == "Default.Custom.Yaml"));
}

#[test]
fn finding10_case_variant_build_and_macosx_excluded_in_generic_rime_and_windows_public() {
    let temp = tempfile::tempdir().unwrap();
    let zip_path = temp.path().join("capital-build.zip");
    write_zip(
        &zip_path,
        None,
        &[
            ("demo.schema.yaml", minimal_schema("demo", "Demo").as_bytes()),
            ("demo.dict.yaml", minimal_dict("demo").as_bytes()),
            ("Build/demo.table.bin", b"compiled binary"),
            ("__macosx/demo.schema.yaml", b"apple junk"),
        ],
    );
    let stage = temp.path().join("stage");
    let files = generic_rime::extract_archive(
        &zip_path,
        &stage,
        Some("demo"),
        generic_rime::DEFAULT_MAX_EXPANDED_BYTES,
    )
    .unwrap();
    assert!(
        !files.iter().any(|f| f.path.eq_ignore_ascii_case("Build/demo.table.bin")),
        "generic_rime must skip Build/demo.table.bin, got: {:?}",
        files.iter().map(|f| &f.path).collect::<Vec<_>>()
    );
    assert!(
        !files.iter().any(|f| f.path.to_ascii_lowercase().starts_with("__macosx")),
        "generic_rime must skip __macosx/*"
    );

    // Windows public copy: Build/demo.table.bin must not be published or merged.
    let pkg_files = temp.path().join("win-pkg");
    fs::create_dir_all(pkg_files.join("Build")).unwrap();
    fs::write(pkg_files.join("demo.schema.yaml"), minimal_schema("demo", "Demo")).unwrap();
    fs::write(pkg_files.join("demo.dict.yaml"), minimal_dict("demo")).unwrap();
    fs::write(pkg_files.join("Build/demo.table.bin"), b"compiled binary").unwrap();
    let published =
        crate::windows_public_schemas::public_activation_files_for_test(&pkg_files).unwrap();
    assert!(
        !published
            .keys()
            .any(|p| p.to_string_lossy().replace('\\', "/").eq_ignore_ascii_case("Build/demo.table.bin")),
        "windows_public must not publish Build/demo.table.bin"
    );

    let mut merged = BTreeMap::new();
    crate::windows_public_schemas::merge_public_files_for_test(
        &mut merged,
        &[
            (PathBuf::from("demo.schema.yaml"), minimal_schema("demo", "Demo").into_bytes()),
            (PathBuf::from("Build/demo.table.bin"), b"compiled binary".to_vec()),
        ],
    )
    .unwrap();
    assert!(
        !merged
            .keys()
            .any(|p| p.to_string_lossy().replace('\\', "/").eq_ignore_ascii_case("Build/demo.table.bin")),
        "merge_public_files must skip Build/demo.table.bin"
    );
}

#[test]
fn finding11_direct_filter_checks_in_windows_public_git_tar_and_local_zip() {
    // 1. Direct check of windows_public_schemas::is_public_asset
    for blocked in BLOCKED_USER_PATHS {
        assert!(
            !crate::windows_public_schemas::is_public_asset_for_test(Path::new(blocked)),
            "is_public_asset must directly reject {blocked}"
        );
    }

    // 2. Direct check of git_import::extract_tar (without local_import::collect masking it)
    let temp = tempfile::tempdir().unwrap();
    let tar_path = temp.path().join("direct.tar.gz");
    let schema = minimal_schema("demo", "Demo");
    let dict = minimal_dict("demo");
    let mut entries: Vec<(&str, &[u8])> = vec![
        ("repo/demo.schema.yaml", schema.as_bytes()),
        ("repo/demo.dict.yaml", dict.as_bytes()),
    ];
    let mut extra = Vec::new();
    for (p, b) in blocked_entries() {
        extra.push((format!("repo/{p}"), b.to_vec()));
    }
    for (p, b) in &extra {
        entries.push((p.as_str(), b.as_slice()));
    }
    write_tar_gz(&tar_path, &entries);
    let tar_dest = temp.path().join("tar-dest");
    fs::create_dir_all(&tar_dest).unwrap();
    let decoder = flate2::read::GzDecoder::new(fs::File::open(&tar_path).unwrap());
    crate::packages::extract_tar_for_test(decoder, &tar_dest).unwrap();
    assert!(tar_dest.join("repo/demo.schema.yaml").is_file());
    for blocked in BLOCKED_USER_PATHS {
        assert!(
            !tar_dest.join("repo").join(blocked).exists(),
            "git_import::extract_tar must directly skip {blocked} before writing to dest"
        );
    }

    // 3. Direct check of local_import::extract_filtered_zip (without local_import::collect masking it)
    let zip_path = temp.path().join("direct.zip");
    write_zip(&zip_path, None, &entries);
    let zip_dest = temp.path().join("zip-dest");
    fs::create_dir_all(&zip_dest).unwrap();
    crate::packages::extract_filtered_zip_for_test(
        fs::File::open(&zip_path).unwrap(),
        &zip_dest,
        true,
    )
    .unwrap();
    assert!(zip_dest.join("demo.schema.yaml").is_file());
    for blocked in BLOCKED_USER_PATHS {
        assert!(
            !zip_dest.join(blocked).exists(),
            "local_import::extract_filtered_zip must directly skip {blocked} before writing to dest"
        );
    }
}
