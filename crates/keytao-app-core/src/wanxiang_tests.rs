use super::*;
use std::{
    io::{Cursor, Write},
    sync::MutexGuard as StdMutexGuard,
};
use zip::{ZipWriter, write::SimpleFileOptions};

const VERSION: &str = "fixture-version";
const SOURCE_URL: &str = "https://github.com/amzxyz/rime-wanxiang/releases/tag/fixture-version";
const DOWNLOAD_SHA256: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const ALGEBRA: &str =
    "base:\n  全拼: {__append: [derive/^a$/ab/]}\npro:\n  小鹤双拼: {__append: [derive/^a$/ab/]}\n  自然码: {__append: [derive/^a$/ab/]}\n  直接辅助:\n    __append:\n      - abbrev/^([a-z◯]+)(\\d?);([a-z])([a-z]).*$/$1$3$4/\n";

impl InstallReceipt {
    /// Copies staged sources into the Rime root like releases before isolated packages.
    pub(crate) fn install_flat(&mut self, files: &[InstalledFile]) {
        for file in files {
            if matches!(
                file.path.as_str(),
                "default.yaml" | "default.custom.yaml" | "default-custom.yaml" | "grammar.custom.yaml"
            ) {
                continue;
            }
            let source = self.work.join("files").join(&file.path);
            self.replace(&file.path, &source, file.sha256.clone()).unwrap();
        }
    }
}

fn fixture_package() -> RemotePackage {
    RemotePackage {
        version: VERSION.into(),
        source: SOURCE_URL.into(),
        download_url: "https://example.invalid/package.zip".into(),
        download_bytes: None,
    }
}

#[test]
fn extraction_retains_adapted_defaults_only_in_package_sources() {
    let root = TestRoot::new();
    let archive = root.path.join("defaults.zip");
    archive_at(&archive, &[
        ("default.yaml", "schema_list: [{schema: alpha}, {schema: beta}, {schema: omitted}]"),
        ("default.custom.yaml", "patch: {schema_list: [{schema: beta}]}"),
        ("alpha.schema.yaml", "schema: {schema_id: alpha}"),
        ("beta.schema.yaml", "schema: {schema_id: beta}"),
    ]);
    let stage = root.path.join("stage");
    let files = extract_package(&archive, &stage,
        |name| name.ends_with(".schema.yaml").then(|| name.replace("beta", "adapted_beta")),
        |_, _| Ok(()),
    ).unwrap();
    assert!(files.iter().all(|file| !file.path.starts_with("default")));
    assert!(!stage.join("default.yaml").exists());
    assert!(stage.join("default.custom.yaml").is_file());
    assert_eq!(crate::package_schemas::default_schemas(&crate::package_schemas::directory_schemas(&stage).unwrap()).unwrap(), ["adapted_beta"]);

    // Even when upstream only ships `default.yaml`, extraction must write
    // `default.custom.yaml` and never a stripped `default.yaml` that shadows
    // Rime's preset `default:/punctuator/full_shape`.
    let default_only = root.path.join("default-only.zip");
    archive_at(&default_only, &[
        ("default.yaml", "schema_list: [{schema: alpha}, {schema: omitted}]"),
        ("alpha.schema.yaml", "schema: {schema_id: alpha}"),
    ]);
    let stage_only = root.path.join("stage-only");
    extract_package(
        &default_only,
        &stage_only,
        |name| name.ends_with(".schema.yaml").then(|| name.to_owned()),
        |_, _| Ok(()),
    )
    .unwrap();
    assert!(!stage_only.join("default.yaml").exists());
    assert!(stage_only.join("default.custom.yaml").is_file());
    assert_eq!(
        crate::package_schemas::default_schemas(
            &crate::package_schemas::directory_schemas(&stage_only).unwrap()
        )
        .unwrap(),
        ["alpha"]
    );
}

fn grammar_fixture(receipt: &InstallReceipt) -> (PathBuf, RemotePackage) {
    let path = receipt.work.join("fixture.gram");
    fs::write(&path, b"tiny fake grammar fixture").unwrap();
    let package = RemotePackage {
        version: "LTS@fixture".into(),
        source: "fixture".into(),
        download_url: "fixture".into(),
        download_bytes: Some(fs::metadata(&path).unwrap().len()),
    };
    (path, package)
}

#[test]
fn grammar_release_metadata_and_disk_space_are_validated_without_network() {
    let json =
        r#"{"assets":[{"name":"wanxiang-lts-zh-hans.gram","size":25,"updated_at":"fixture"}]}"#;
    let spec = crate::grammar_models::find_spec(GRAMMAR_LANGUAGE).unwrap();
    let package = crate::grammar_models::release_asset_package(json, spec).unwrap();
    assert_eq!(package.download_bytes, Some(25));
    assert_eq!(package.version, "LTS@fixture");
    assert_eq!(package.download_url, spec.download_url);
    for json in [
        "{}",
        r#"{"assets":[{"name":"wanxiang-lts-zh-hans.gram","size":0}]}"#,
    ] {
        assert!(crate::grammar_models::release_asset_package(json, spec).is_err());
    }
    assert!(verify_disk_space(25 + 64 * 1024 * 1024, 25).is_ok());
    assert!(
        verify_disk_space(24 + 64 * 1024 * 1024, 25)
            .unwrap_err()
            .contains("磁盘空间不足")
    );
}

#[tokio::test]
async fn grammar_stream_validates_size_and_cleans_partial_files_without_network() {
    let root = TestRoot::new();
    let (_sender, mut cancel) = tokio::sync::watch::channel(0);
    let chunks: Vec<Result<Vec<u8>, String>> = vec![Ok(b"tiny".to_vec()), Ok(b" model".to_vec())];
    let path = save_grammar_stream(
        &root.path,
        futures_util::stream::iter(chunks),
        10,
        &mut cancel,
        &|_, _| {},
    )
    .await
    .unwrap();
    assert_eq!(fs::read(&path).unwrap(), b"tiny model");
    drop(path);
    for expected in [1, 11] {
        let chunks: Vec<Result<Vec<u8>, String>> = vec![Ok(b"tiny model".to_vec())];
        assert!(
            save_grammar_stream(
                &root.path,
                futures_util::stream::iter(chunks),
                expected,
                &mut cancel,
                &|_, _| {}
            )
            .await
            .is_err()
        );
        assert_eq!(fs::read_dir(&root.path).unwrap().count(), 0);
    }
}

#[tokio::test]
async fn grammar_stream_cancel_removes_partial_download_without_network() {
    let root = TestRoot::new();
    let (sender, mut cancel) = tokio::sync::watch::channel(0);
    let chunks = futures_util::stream::iter([Ok::<_, String>(b"tiny".to_vec())])
        .chain(futures_util::stream::pending());
    let result = save_grammar_stream(&root.path, chunks, 10, &mut cancel, &|_, _| {
        sender.send_modify(|value| *value += 1);
    })
    .await;
    assert_eq!(result.unwrap_err(), crate::download::DOWNLOAD_CANCELLED);
    assert_eq!(fs::read_dir(&root.path).unwrap().count(), 0);
}

#[test]
fn download_requires_complete_bounded_bytes_without_pinning_a_release_hash() {
    assert!(verify_download(42, Some(42)).is_ok());
    assert!(verify_download(42, None).is_ok());
    for size in [0, 41, 43, MAX_DOWNLOAD_BYTES + 1] {
        assert!(verify_download(size, Some(42)).is_err());
    }
    assert!(verify_download_with_limit(42, None, 42).is_ok());
    assert!(verify_download_with_limit(43, None, 42).is_err());
}

#[test]
fn latest_release_redirect_preserves_upstream_tag_and_selects_base_asset() {
    for location in [
        "https://github.com/amzxyz/rime-wanxiang/releases/tag/v99.1",
        "/amzxyz/rime-wanxiang/releases/tag/v99.1",
    ] {
        let tag = release_tag_from_location(location).unwrap();
        let package = release_package(&tag, "base").unwrap();
        assert_eq!(package.version, "v99.1");
        assert_eq!(
            package.source,
            "https://github.com/amzxyz/rime-wanxiang/releases/tag/v99.1"
        );
        assert_eq!(
            package.download_url,
            "https://github.com/amzxyz/rime-wanxiang/releases/download/v99.1/rime-wanxiang-base.zip"
        );
        assert_eq!(package.download_bytes, None);
    }
}

#[test]
fn variants_map_to_official_release_assets() {
    for (variant, asset) in [
        ("base", "rime-wanxiang-base.zip"),
        ("pure", "rime-wanxiang-pure.zip"),
        ("lite", "rime-wanxiang-lite.zip"),
        ("flypy", "rime-wanxiang-flypy-fuzhu.zip"),
        ("hanxin", "rime-wanxiang-hanxin-fuzhu.zip"),
        ("moqi", "rime-wanxiang-moqi-fuzhu.zip"),
        ("shouyou", "rime-wanxiang-shouyou-fuzhu.zip"),
        ("shyplus", "rime-wanxiang-shyplus-fuzhu.zip"),
        ("tiger", "rime-wanxiang-tiger-fuzhu.zip"),
        ("wubi", "rime-wanxiang-wubi-fuzhu.zip"),
        ("wx", "rime-wanxiang-wx-fuzhu.zip"),
        ("zrm", "rime-wanxiang-zrm-fuzhu.zip"),
    ] {
        assert_eq!(variant_asset(variant).unwrap(), asset);
        let package = release_package("v99.1", variant).unwrap();
        assert_eq!(
            package.download_url,
            format!("https://github.com/amzxyz/rime-wanxiang/releases/download/v99.1/{asset}")
        );
        let fallback = package_for_install(Err("offline".into()), variant).unwrap();
        assert_eq!(
            fallback.download_url,
            format!("{RELEASE_LATEST}/download/{asset}")
        );
    }
}

#[test]
fn unknown_variants_fail_closed_for_assets_profiles_and_fallbacks() {
    for variant in [
        "",
        "BASE",
        "base ",
        "../base",
        "base.zip",
        "flypy-fuzhu",
        "nightly",
        "基础版",
    ] {
        assert!(variant_asset(variant).is_err(), "accepted {variant}");
        assert!(variant_source(variant).is_err(), "accepted {variant}");
        assert!(release_package("v99.1", variant).is_err());
        assert!(package_for_install(Err("offline".into()), variant).is_err());
        assert!(package_for_install(Ok(fixture_package()), variant).is_err());
    }
}

#[test]
fn latest_release_redirect_rejects_missing_tags_and_unexpected_targets() {
    for location in [
        "",
        "https://github.com/amzxyz/rime-wanxiang/releases/tag/",
        "https://github.com/amzxyz/rime-wanxiang/releases/tag/v1/extra",
        "https://github.com/other/repository/releases/tag/v1",
        "https://example.invalid/amzxyz/rime-wanxiang/releases/tag/v1",
        "http://github.com/amzxyz/rime-wanxiang/releases/tag/v1",
        "https://user@github.com/amzxyz/rime-wanxiang/releases/tag/v1",
        "https://github.com/amzxyz/rime-wanxiang/releases/tag/v1?query=1",
        "https://github.com/amzxyz/rime-wanxiang/releases/tag/v1#fragment",
    ] {
        assert!(
            release_tag_from_location(location).is_err(),
            "accepted {location}"
        );
    }
}

#[test]
fn install_survives_a_failed_version_lookup() {
    let package = package_for_install(Err("version lookup unavailable".into()), "base").unwrap();
    assert!(package.version.is_empty());
    assert_eq!(package.source, RELEASE_LATEST);
    assert_eq!(
        package.download_url,
        "https://github.com/amzxyz/rime-wanxiang/releases/latest/download/rime-wanxiang-base.zip"
    );
}

struct TestRoot {
    path: PathBuf,
    cleanup: bool,
    _serial: StdMutexGuard<'static, ()>,
}

impl TestRoot {
    fn new() -> Self {
        let serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let path = std::env::temp_dir().join(format!(
            "keytao-wanxiang-test-{}-{}",
            std::process::id(),
            NEXT_TEMP.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&path).unwrap();
        Self {
            path,
            cleanup: true,
            _serial: serial,
        }
    }
}

impl Drop for TestRoot {
    fn drop(&mut self) {
        if !self.cleanup {
            return;
        }
        assert_eq!(
            self.path.parent().unwrap().canonicalize().unwrap(),
            std::env::temp_dir().canonicalize().unwrap()
        );
        fs::remove_dir_all(&self.path).unwrap();
    }
}

#[test]
fn startup_reclaims_only_unleased_abandoned_stages_without_recovery_data() {
    let root = TestRoot::new();
    let mut child = std::process::Command::new(std::env::current_exe().unwrap())
        .arg("--list")
        .stdout(std::process::Stdio::null())
        .spawn()
        .unwrap();
    let pid = child.id();
    assert!(child.wait().unwrap().success());

    let abandoned = root.path.join(format!("{STAGE_PREFIX}{pid}-0"));
    fs::create_dir_all(abandoned.join("files")).unwrap();
    for name in ["download.zip", ".keytao-wanxiang-grammar-partial"] {
        fs::write(abandoned.join(name), b"partial download").unwrap();
    }

    let preserved = [
        root.path.join(format!("{STAGE_PREFIX}{pid}-1/backup")),
        root.path.join(format!("{STAGE_PREFIX}{pid}-2/source-projection")),
        root.path.join(format!("{STAGE_PREFIX}{}-99", std::process::id())),
        root.path.join(format!("{STAGE_PREFIX}{pid}-unknown")),
        root.path.join(format!("{STAGE_PREFIX}{pid}-4/files/private.userdb")),
        root.path.join(format!("{STAGE_PREFIX}{pid}-5/private-notes")),
    ];
    for path in &preserved {
        fs::create_dir_all(path).unwrap();
        fs::write(path.join("keep"), b"recovery data").unwrap();
    }
    let legacy_grammar = root.path.join(".keytao-wanxiang-grammar-legacy");
    fs::write(&legacy_grammar, b"owner unknown").unwrap();
    #[cfg(unix)]
    let link = {
        let link = root.path.join(format!("{STAGE_PREFIX}{pid}-3"));
        std::os::unix::fs::symlink(&preserved[3], &link).unwrap();
        link
    };
    #[cfg(unix)]
    {
        let linked_root = root.path.join("linked-root");
        std::os::unix::fs::symlink(&root.path, &linked_root).unwrap();
        reclaim_abandoned_work(&linked_root);
        assert!(abandoned.is_dir());
    }

    let lease = stage_lease(&root.path).unwrap();
    reclaim_abandoned_work(&root.path);
    assert!(abandoned.is_dir());
    drop(lease);
    reclaim_abandoned_work(&root.path);

    assert!(!abandoned.exists());
    for path in &preserved {
        assert_eq!(fs::read(path.join("keep")).unwrap(), b"recovery data");
    }
    assert_eq!(fs::read(legacy_grammar).unwrap(), b"owner unknown");
    #[cfg(unix)]
    assert!(link.is_symlink());
}

#[test]
fn failed_isolated_rollback_discards_download_and_extraction_but_keeps_backups() {
    use crate::scheme_host::tests::AddonHost;

    let root = TestRoot::new();
    let host = AddonHost::new(&root.path);
    let mut receipt = InstallReceipt::new(&root.path).unwrap();
    receipt.attach_store(&host.core, SCHEMA_ID).unwrap();
    let work = receipt.work.clone();
    fs::write(root.path.join("wanxiang.dict.yaml"), b"old source").unwrap();
    receipt.move_original("wanxiang.dict.yaml").unwrap();
    fs::create_dir(work.join("files")).unwrap();
    fs::write(work.join("files/wanxiang.dict.yaml"), b"staged source").unwrap();
    fs::write(work.join("download.zip"), b"archive").unwrap();

    let store_rollback = tempfile::tempdir_in(&root.path).unwrap();
    let previous = store_rollback.path().join("previous");
    fs::create_dir(&previous).unwrap();
    fs::write(previous.join("keep"), b"rollback data").unwrap();
    receipt.store_rollback = Some(store_rollback);

    assert!(receipt.rollback().unwrap_err().contains("备份保留"));
    assert!(!work.join("download.zip").exists());
    assert!(!work.join("files").exists());
    assert_eq!(fs::read(work.join("backup/wanxiang.dict.yaml")).unwrap(), b"old source");
    assert_eq!(fs::read(previous.join("keep")).unwrap(), b"rollback data");
}

fn archive_at(path: &Path, entries: &[(&str, &str)]) {
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    for (name, text) in entries {
        zip.start_file(*name, SimpleFileOptions::default()).unwrap();
        zip.write_all(text.as_bytes()).unwrap();
    }
    fs::write(path, zip.finish().unwrap().into_inner()).unwrap();
}

/// Portable package layout written by releases before the upstream sources were installed.
fn stage_variant_fixture(receipt: &InstallReceipt, variant: &str) -> Vec<InstalledFile> {
    let source = variant_source(variant).unwrap();
    let suffix = match source {
        "wanxiang_pro" | "wanxiang_pure" => ".pro",
        "wanxiang_lite" => ".lite",
        _ => "",
    };
    let dictionary = format!(
        "---\nname: {source}\nversion: '1'\nimport_tables:\n{}...\n甲\ta\t1\n",
        DICTIONARIES
            .iter()
            .map(|name| format!("  - dicts/{name}{suffix}\n"))
            .collect::<String>()
    );
    let mut entries: Vec<(String, String)> = vec![
        ("wanxiang.schema.yaml".into(), String::new()),
        ("wanxiang.dict.yaml".into(), dictionary),
        ("wanxiang_algebra.yaml".into(), ALGEBRA.into()),
        (NOTICE.into(), "fixture notice".into()),
    ];
    entries.extend(DICTIONARIES.iter().map(|name| {
        (
            format!("wanxiang-dicts/{name}{suffix}.dict.yaml"),
            format!("---\nname: dicts/{name}{suffix}\nversion: '1'\n...\n乙\tb\t1\n"),
        )
    }));
    if variant == "flypy" {
        entries.push((FLYPY_PATCH.into(), FLYPY_CUSTOM.into()));
    }
    let stage = receipt.work.join("files");
    entries
        .into_iter()
        .map(|(name, content)| {
            let path = stage.join(&name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, content).unwrap();
            adapt_source(&name, &path, variant).unwrap();
            let (sha256, size) = fingerprint(&path).unwrap();
            InstalledFile {
                path: name,
                sha256,
                size,
            }
        })
        .collect()
}

fn install_variant_receipt(mut receipt: InstallReceipt, variant: &str) -> InstallReceipt {
    let files = stage_variant_fixture(&receipt, variant);
    commit_files(
        &mut receipt,
        files,
        &fixture_package(),
        DOWNLOAD_SHA256.into(),
        variant,
    )
    .unwrap();
    receipt
}

fn install_upstream_fixture(
    mut receipt: InstallReceipt,
    variant: &str,
    package: &RemotePackage,
) -> Result<InstallReceipt, String> {
    let source = variant_source(variant)?;
    let archive = receipt.work.join("upstream.zip");
    archive_at(
        &archive,
        &[
            (
                "default.yaml",
                &format!(
                    "schema_list: [{{schema: {source}}}, {{schema: wx_extra}}]\n\
                     punctuator: {{full_shape: {{'.': '。'}}, half_shape: {{'.': '.'}}}}\n"
                ),
            ),
            (
                &format!("{source}.schema.yaml"),
                &format!(
                    "schema: {{schema_id: {source}, name: Upstream fixture, version: '1'}}\n\
                     engine: {{translators: [table_translator]}}\n\
                     translator: {{dictionary: {source}, enable_user_dict: false}}\n"
                ),
            ),
            (
                "wx_extra.schema.yaml",
                &format!(
                    "schema: {{schema_id: wx_extra, name: Upstream extra, version: '1'}}\n\
                     engine: {{translators: [table_translator]}}\n\
                     translator: {{dictionary: {source}, enable_user_dict: false}}\n"
                ),
            ),
            (
                &format!("{source}.dict.yaml"),
                &format!("---\nname: {source}\nversion: '1'\n...\n词\tci\n"),
            ),
            ("wanxiang_algebra.yaml", ALGEBRA),
            (
                "dicts/extra.dict.yaml",
                "---\nname: extra\nversion: '1'\n...\n乙\tb\n",
            ),
            ("lua/wanxiang/fixture.lua", "return function() end\n"),
            ("custom/wx_extra.custom.yaml", "patch: {}\n"),
        ],
    );
    let files = extract_upstream(&archive, &receipt.work.join("files"), package, variant)?;
    commit_files(
        &mut receipt,
        files,
        package,
        DOWNLOAD_SHA256.into(),
        variant,
    )?;
    Ok(receipt)
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "ios"))]
#[tokio::test]
async fn isolated_portable_status_offers_update_without_losing_deployment() {
    let root = TestRoot::new();
    let host = crate::scheme_host::tests::AddonHost::new(&root.path);
    host.write_bundled_keytao();
    let status = manage_wanxiang_with(
        &host.core,
        true,
        "zrm".into(),
        &host,
        |receipt, variant| async move { Ok(install_variant_receipt(receipt, &variant)) },
    )
    .await
    .unwrap();
    assert!(status.installed && status.deployed);
    assert_eq!(status.variant, "zrm");
    assert_eq!(status.version, "");
}

#[test]
fn isolated_upstream_status_keeps_the_release_version() {
    assert_eq!(
        isolated_upstream_fixture_version(&fixture_package()),
        VERSION
    );
}

#[test]
fn isolated_upstream_status_reserves_the_empty_version_for_portable_installs() {
    let package = package_for_install(Err("version lookup unavailable".into()), "base").unwrap();
    assert!(!isolated_upstream_fixture_version(&package).is_empty());
}

fn isolated_upstream_fixture_version(package: &RemotePackage) -> String {
    let root = TestRoot::new();
    let host = crate::scheme_host::tests::AddonHost::new(&root.path);
    assert!(!RuntimeDirs::needs_migration(&root.path));
    let mut receipt = InstallReceipt::new(&root.path).unwrap();
    receipt.attach_store(&host.core, SCHEMA_ID).unwrap();
    let mut receipt = install_upstream_fixture(receipt, "base", package).unwrap();
    receipt.commit_store(true).unwrap();
    receipt.finish().unwrap();
    let status = wanxiang_status(&host.core, &root.path).unwrap();
    assert!(status.installed);
    assert!(!status.deployed);
    assert_eq!(status.variant, "base");
    status.version
}

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "ios"))]
#[tokio::test]
async fn isolated_portable_upgrade_replaces_sources_and_preserves_userdb() {
    for (variant, source) in [("base", "wanxiang"), ("zrm", "wanxiang_pro")] {
        let root = TestRoot::new();
        let host = crate::scheme_host::tests::AddonHost::new(&root.path);
        host.write_bundled_keytao();
        let previous = manage_wanxiang_with(
            &host.core,
            true,
            variant.into(),
            &host,
            |receipt, variant| async move { Ok(install_variant_receipt(receipt, &variant)) },
        )
        .await
        .unwrap();
        assert!(previous.installed && previous.deployed, "{variant}");
        let store = crate::addon_store::isolated_files(&host.core, SCHEMA_ID).unwrap();
        let runtime = root.path.join("runtime/wanxiang");
        for directory in [&store, &runtime] {
            assert!(directory.join("wanxiang-dicts").is_dir(), "{variant}");
            assert!(
                fs::read_to_string(directory.join("wanxiang.schema.yaml"))
                    .unwrap()
                    .contains("18.0.5-keytao-basic")
            );
        }
        let userdb = runtime.join("wanxiang.userdb");
        fs::create_dir(&userdb).unwrap();
        let learned = userdb.join("00001.log");
        fs::write(&learned, b"learned").unwrap();

        let status = manage_wanxiang_with(
            &host.core,
            true,
            variant.into(),
            &host,
            |receipt, variant| async move {
                install_upstream_fixture(receipt, &variant, &fixture_package())
            },
        )
        .await
        .unwrap_or_else(|error| panic!("{variant} upgrade failed: {error}"));
        assert!(status.installed && status.deployed, "{variant}");
        assert_eq!(status.variant, variant);
        assert_eq!(status.version, VERSION);
        let upstream_paths = BTreeSet::from([
            format!("{source}.schema.yaml"),
            format!("{source}.dict.yaml"),
            "wx_extra.schema.yaml".into(),
            "default.yaml".into(),
            "wanxiang_algebra.yaml".into(),
            "dicts/extra.dict.yaml".into(),
            "lua/wanxiang/fixture.lua".into(),
            "custom/wx_extra.custom.yaml".into(),
            NOTICE.into(),
        ]);
        let stored_paths = crate::addon_store::source_files(&host.core, SCHEMA_ID)
            .unwrap()
            .into_iter()
            .map(|(_, relative)| relative.to_str().unwrap().to_owned())
            .collect::<BTreeSet<_>>();
        assert_eq!(stored_paths, upstream_paths, "{variant}");
        for relative in upstream_paths {
            assert_eq!(
                fs::read(runtime.join(&relative))
                    .unwrap_or_else(|error| panic!("{variant} runtime {relative}: {error}")),
                fs::read(store.join(&relative)).unwrap(),
                "{variant} runtime {relative}"
            );
        }
        assert!(!store.join("wanxiang-dicts").exists(), "{variant}");
        match fs::read_dir(runtime.join("wanxiang-dicts")) {
            Ok(mut entries) => assert!(entries.next().is_none(), "{variant} kept old dictionaries"),
            Err(error) => assert_eq!(error.kind(), io::ErrorKind::NotFound, "{variant}"),
        }
        if source != SCHEMA_ID {
            assert!(!runtime.join("wanxiang.schema.yaml").exists(), "{variant}");
            assert!(!runtime.join("wanxiang.dict.yaml").exists(), "{variant}");
        }
        assert!(
            fs::read_to_string(runtime.join(format!("{source}.schema.yaml")))
                .unwrap()
                .contains("name: Upstream fixture")
        );
        assert_eq!(fs::read(&learned).unwrap(), b"learned", "{variant}");
        let selected = crate::package_schemas::package_schemas(&host.core, SCHEMA_ID)
            .unwrap()
            .into_iter()
            .filter(|schema| schema.selected)
            .map(|schema| schema.id)
            .collect::<BTreeSet<_>>();
        assert_eq!(selected, BTreeSet::from([source.into(), "wx_extra".into()]));
        for id in selected {
            assert!(
                runtime.join(format!("build/{id}.schema.yaml")).is_file(),
                "{variant} {id}"
            );
        }
    }
}

#[test]
fn upstream_flypy_defaults_to_xiaohe_in_schemas_and_custom_templates() {
    assert_upstream_shuangpin_defaults("flypy", "小鹤双拼");
}

#[test]
fn upstream_zrm_keeps_its_default_in_schemas_and_custom_templates() {
    assert_upstream_shuangpin_defaults("zrm", "自然码");
}

fn assert_upstream_shuangpin_defaults(variant: &str, expected: &str) {
    let root = TestRoot::new();
    let archive = root.path.join("upstream.zip");
    let yaml = |layout: &str| {
        format!(
            "#- wanxiang_algebra:/pro/自然码\r\n\
             choice: wanxiang_algebra:/pro/{layout}  # wanxiang_algebra:/pro/自然码\r\n\
             adjacent: wanxiang_algebra:/pro/{layout}#comment\r\n\
             priority: wanxiang_algebra:/自然码提权\r\n\
             longer: wanxiang_algebra:/pro/自然码提权\r\n\
             nested: wanxiang_algebra:/pro/自然码/其它\r\n\
             other_section: wanxiang_algebra:/other/{layout}"
        )
    };
    let original = yaml("自然码");
    let schema = format!("schema: {{schema_id: wanxiang_pro}}\r\n{original}");
    let other_schema = format!("schema: {{schema_id: wx_extra}}\r\n{original}");
    let mixed = "  __include: wanxiang_algebra:/mixed/全拼\r\n";
    let reverse = "  __include: wanxiang_algebra:/reverse/全拼\r\n";
    archive_at(
        &archive,
        &[
            ("default.yaml", "schema_list: [{schema: wanxiang_pro}]"),
            ("wanxiang_pro.schema.yaml", &schema),
            ("wanxiang_mixedcode.schema.yaml", mixed),
            ("wanxiang_reverse.schema.yaml", reverse),
            ("wx_extra.schema.yaml", &other_schema),
            ("wanxiang_pro.dict.yaml", "---\nname: wanxiang_pro\n...\n"),
            ("wanxiang_algebra.yaml", ALGEBRA),
            ("custom/wanxiang_pro.custom.yaml", &original),
            ("custom/wanxiang_mixedcode.custom.yaml", mixed),
            ("custom/wanxiang_reverse.custom.yaml", reverse),
            ("custom/wx_extra.custom.yaml", &original),
            ("custom/untouched.yaml", &original),
            ("wanxiang_pro.custom.yaml", &original),
        ],
    );
    let stage = root.path.join("stage");
    let files = extract_upstream(&archive, &stage, &fixture_package(), variant).unwrap();
    let auxiliary_expected = if variant == "flypy" { expected } else { "全拼" };
    let mixed_expected = mixed.replace("全拼", auxiliary_expected);
    let reverse_expected = reverse.replace("全拼", auxiliary_expected);
    let mut mismatches = Vec::new();
    for (relative, content) in [
        (
            "wanxiang_pro.schema.yaml",
            format!("schema: {{schema_id: wanxiang_pro}}\r\n{}", yaml(expected)),
        ),
        ("wanxiang_mixedcode.schema.yaml", mixed_expected.clone()),
        ("wanxiang_reverse.schema.yaml", reverse_expected.clone()),
        ("wx_extra.schema.yaml", other_schema),
        ("custom/wanxiang_pro.custom.yaml", yaml(expected)),
        ("custom/wanxiang_mixedcode.custom.yaml", mixed_expected),
        ("custom/wanxiang_reverse.custom.yaml", reverse_expected),
        ("custom/wx_extra.custom.yaml", original.clone()),
        ("custom/untouched.yaml", original.clone()),
        ("wanxiang_pro.custom.yaml", original),
    ] {
        let path = stage.join(relative);
        let actual = fs::read_to_string(&path).unwrap();
        if actual != content {
            mismatches.push(format!("{relative}: expected {content:?}, got {actual:?}"));
        }
        let file = files.iter().find(|file| file.path == relative).unwrap();
        assert_eq!(
            (file.sha256.clone(), file.size),
            fingerprint(&path).unwrap(),
            "{relative}"
        );
    }
    assert!(mismatches.is_empty(), "{}", mismatches.join("\n"));
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn isolated_wanxiang_deploys_upstream_schema_and_loads_lua() {
    use crate::scheme_host::tests::AddonHost;

    let root = TestRoot::new();
    let host = AddonHost::new(&root.path);
    host.write_bundled_keytao();
    let processor = "lua/wanxiang/super_processor.lua";
    let archive = root.path.join("upstream.zip");
    archive_at(&archive, &[
        ("default.yaml", "schema_list: [{schema: wanxiang_pro}]"),
        ("wanxiang_pro.schema.yaml", concat!(
            "schema: {schema_id: wanxiang_pro, name: Wanxiang Pro, version: '1'}\n",
            "engine:\n",
            "  processors: ['lua_processor@*wanxiang.super_processor', speller, selector, express_editor]\n",
            "  segmentors: [abc_segmentor, fallback_segmentor]\n",
            "  translators: ['lua_translator@*wanxiang.fixture', table_translator]\n",
            "speller: {alphabet: ab}\n",
            "translator: {dictionary: wanxiang_pro, enable_user_dict: false}\n",
            "grammar:\n  language: wanxiang-lts-zh-hans\n",
        )),
        ("wanxiang_pro.dict.yaml", "---\nname: wanxiang_pro\nversion: '1'\n...\n词\tb\n"),
        ("wanxiang_algebra.yaml", ALGEBRA),
        (processor, "return function() return 2 end"),
        ("lua/wanxiang/fixture.lua", concat!(
            "return function(input, segment)\n",
            "  if input == 'a' then\n",
            "    yield(Candidate('fixture', segment.start, segment._end, '上游 Lua', ''))\n",
            "  end\n",
            "end\n",
        )),
        ("lua/data/fixture.txt", "upstream data"),
        ("weasel.yaml", "style: {color_scheme: test}"),
    ]);
    let status = manage_wanxiang_with(
        &host.core,
        true,
        "flypy".into(),
        &host,
        |mut receipt, variant| async move {
            let files = extract_upstream(&archive, &receipt.work.join("files"), &fixture_package(), &variant)?;
            commit_files(&mut receipt, files, &fixture_package(), DOWNLOAD_SHA256.into(), &variant)?;
            Ok(receipt)
        },
    )
    .await
    .unwrap();
    assert!(status.installed && status.deployed);
    let runtime = root.path.join("runtime/wanxiang");
    assert!(runtime.join(processor).is_file());
    assert!(runtime.join("lua/data/fixture.txt").is_file());
    assert!(!runtime.join("weasel.yaml").exists());
    let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root.path);
    let engine = keytao_core::ImeRuntime::with_dirs(&root.path, shared.to_string_lossy().into_owned());
    engine.init().unwrap();
    let session = engine.create_session().unwrap();
    let state = session.process_key_result(u32::from(b'a'), 0).unwrap().state;
    assert_eq!(state.schema_id, "wanxiang_pro");
    assert!(state.candidates.iter().any(|candidate| candidate.text == "上游 Lua"));
}

#[tokio::test]
async fn standalone_wanxiang_installs_deploys_and_uninstalls_without_a_main_scheme() {
    use crate::scheme_host::tests::AddonHost;
    use std::sync::atomic::Ordering;
    let root = TestRoot::new();
    let host = AddonHost::new(&root.path);
    host.write_bundled_keytao();
    let status = manage_wanxiang_with(
        &host.core,
        true,
        "base".into(),
        &host,
        |receipt, variant| async move { Ok(install_variant_receipt(receipt, &variant)) },
    )
    .await
    .unwrap();
    assert!(status.installed && status.deployed);
    assert_eq!(host.deploys.load(Ordering::SeqCst), 1);
    assert_eq!(RuntimeDirs::active_package_key(&root.path).as_deref(), Some(SCHEMA_ID));
    assert!(root.path.join("runtime/wanxiang/build/wanxiang.schema.yaml").is_file());
    let userdb = root.path.join("runtime/wanxiang/wanxiang.userdb");
    fs::create_dir_all(&userdb).unwrap();
    fs::write(userdb.join("00001.log"), b"learned").unwrap();
    assert!(!root.path.join("rime.lua").exists());
    let status = manage_wanxiang(&host.core, false, "base".into(), &host)
        .await
        .unwrap();
    assert!(!status.installed && !status.deployed);
    assert_ne!(RuntimeDirs::active_package_key(&root.path).as_deref(), Some(SCHEMA_ID));
    assert!(!root.path.join("runtime/wanxiang").exists());
    let reinstalled = manage_wanxiang_with(
        &host.core, true, "base".into(), &host,
        |receipt, variant| async move { Ok(install_variant_receipt(receipt, &variant)) },
    ).await.unwrap();
    assert!(reinstalled.installed && reinstalled.deployed);
    assert_eq!(fs::read(userdb.join("00001.log")).unwrap(), b"learned");
}

#[tokio::test]
async fn main_scheme_keeps_priority_when_installing_wanxiang() {
    use crate::scheme_host::tests::AddonHost;
    let root = TestRoot::new();
    fs::write(
        root.path.join("default.custom.yaml"),
        "patch:\n  schema_list:\n    - schema: keytao\n",
    )
    .unwrap();
    let main_lua = "-- Main scheme Lua\n";
    fs::write(root.path.join("rime.lua"), main_lua).unwrap();
    let host = AddonHost::new(&root.path);
    host.write_bundled_keytao();
    manage_wanxiang_with(
        &host.core,
        true,
        "base".into(),
        &host,
        |receipt, variant| async move { Ok(install_variant_receipt(receipt, &variant)) },
    )
    .await
    .unwrap();
    assert_eq!(
        crate::scheme_files::parse_schema_list(
            &fs::read_to_string(root.path.join("migrations/test/default.custom.yaml")).unwrap()
        ),
        ["keytao"]
    );
    assert_eq!(
        fs::read_to_string(root.path.join("migrations/test/rime.lua")).unwrap(),
        main_lua
    );
    assert_eq!(
        RuntimeDirs::active_package_key(&root.path).as_deref(),
        Some("wanxiang")
    );
}

#[tokio::test]
#[cfg(any(target_os = "macos", target_os = "linux"))]
async fn downloading_shared_grammar_does_not_enable_installed_wanxiang() {
    use crate::scheme_host::tests::AddonHost;
    use std::sync::atomic::Ordering;

    let root = TestRoot::new();
    let host = AddonHost::new(&root.path);
    host.write_bundled_keytao();
    manage_wanxiang_with(
        &host.core,
        true,
        "base".into(),
        &host,
        |receipt, variant| async move { Ok(install_variant_receipt(receipt, &variant)) },
    )
    .await
    .unwrap();
    let shared = root.path.join(SHARED_GRAMMAR_FILE);
    fs::create_dir_all(shared.parent().unwrap()).unwrap();
    fs::write(&shared, b"downloaded model").unwrap();
    let deploys = host.deploys.load(Ordering::SeqCst);
    let status = manage_grammar(&host.core, true, &host).await.unwrap();
    assert!(status.installed);
    assert!(status.enabled_packages.is_empty());
    assert_eq!(host.deploys.load(Ordering::SeqCst), deploys);
    assert!(!root.path.join(ISOLATED_GRAMMAR_FILE).exists());
    let octagram = crate::grammar_models::OCTAGRAM_HANS_ID;
    fs::write(
        root.path.join(format!("models/{octagram}.gram")),
        b"second model",
    )
    .unwrap();
    for selected in [Some(GRAMMAR_LANGUAGE), Some(octagram), None] {
        let overview =
            crate::grammar_models::set_package_model(&host.core, SCHEMA_ID, selected, &host)
                .await
                .unwrap();
        assert_eq!(
            overview.package_models.get(SCHEMA_ID).map(String::as_str),
            selected
        );
        if selected == Some(octagram) {
            manage_wanxiang_with(
                &host.core,
                true,
                "flypy".into(),
                &host,
                |receipt, variant| async move { Ok(install_variant_receipt(receipt, &variant)) },
            )
            .await
            .unwrap();
        }
        let dirs =
            RuntimeDirs::for_package(&root.path, &host.core.env().resource_dir, SCHEMA_ID).unwrap();
        let compiled: serde_yaml::Value = serde_yaml::from_slice(
            &fs::read(dirs.staging_dir.join("wanxiang.schema.yaml")).unwrap(),
        )
        .unwrap();
        assert_eq!(
            compiled["grammar"]["language"].as_str(),
            Some(selected.unwrap_or(""))
        );
        for id in [GRAMMAR_LANGUAGE, octagram] {
            assert_eq!(
                dirs.user_data_dir.join(format!("{id}.gram")).exists(),
                Some(id) == selected
            );
        }
    }
    let deploys = host.deploys.load(Ordering::SeqCst);
    let private = root.path.join(ISOLATED_GRAMMAR_FILE);
    fs::write(&private, b"private model").unwrap();
    manage_grammar(&host.core, false, &host).await.unwrap();
    assert!(!shared.exists());
    assert_eq!(fs::read(private).unwrap(), b"private model");
    assert_eq!(host.deploys.load(Ordering::SeqCst), deploys);
}

#[tokio::test]
#[cfg(any(target_os = "macos", target_os = "linux"))]
async fn removing_a_legacy_default_retries_its_deployment_after_failure() {
    use crate::scheme_host::tests::AddonHost;
    use std::sync::atomic::Ordering;

    let root = TestRoot::new();
    let host = AddonHost::new(&root.path);
    host.write_bundled_keytao();
    manage_wanxiang_with(
        &host.core,
        true,
        "base".into(),
        &host,
        |receipt, variant| async move { Ok(install_variant_receipt(receipt, &variant)) },
    )
    .await
    .unwrap();
    let mut receipt = InstallReceipt::new(&root.path).unwrap();
    receipt.attach_store(&host.core, SCHEMA_ID).unwrap();
    receipt.seed_store_sources(&host.core, SCHEMA_ID).unwrap();
    let (model, package) = grammar_fixture(&receipt);
    commit_grammar(&mut receipt, Some((&model, &package)), true, true).unwrap();
    receipt.commit_store(true).unwrap();
    receipt.finish().unwrap();

    let schema_path = || {
        RuntimeDirs::for_package(&root.path, &host.core.env().resource_dir, SCHEMA_ID)
            .unwrap()
            .staging_dir
            .join("wanxiang.schema.yaml")
    };
    let read_schema = || -> serde_yaml::Value {
        serde_yaml::from_slice(&fs::read(schema_path()).unwrap()).unwrap()
    };
    let mut legacy = read_schema();
    legacy["grammar"]["language"] = GRAMMAR_LANGUAGE.into();
    fs::write(schema_path(), serde_yaml::to_string(&legacy).unwrap()).unwrap();

    host.fail_deploys.store(1, Ordering::SeqCst);
    assert!(manage_grammar(&host.core, false, &host).await.is_err());
    assert_eq!(read_schema()["grammar"]["language"], GRAMMAR_LANGUAGE);
    let status = manage_grammar(&host.core, false, &host).await.unwrap();
    assert!(!status.installed);
    assert_eq!(read_schema()["grammar"]["language"], "");
    assert!(!root.path.join(ISOLATED_GRAMMAR_FILE).exists());
}

#[tokio::test]
async fn stored_wanxiang_updates_and_rolls_back_grammar_without_copying_the_model() {
    use crate::scheme_host::tests::AddonHost;
    let root = TestRoot::new();
    let host = AddonHost::new(&root.path);
    host.write_bundled_keytao();
    for variant in ["flypy", "zrm"] {
        manage_wanxiang_with(
            &host.core,
            true,
            variant.into(),
            &host,
            |receipt, variant| async move { Ok(install_variant_receipt(receipt, &variant)) },
        )
        .await
        .unwrap();
        assert_eq!(
            wanxiang_status(&host.core, &root.path).unwrap().variant,
            variant
        );
        if variant == "flypy" {
            assert!(
                crate::addon_store::public_files(&host.core, SCHEMA_ID)
                    .unwrap()
                    .iter()
                    .any(|(_, relative)| relative == Path::new(FLYPY_PATCH))
            );
        }
        assert!(!root.path.join(MANIFEST).exists());
    }
    let store = crate::package_store::PackageStore::new(&host.core).addon_path(SCHEMA_ID);
    let model_path = root.path.join(ISOLATED_GRAMMAR_FILE);
    let mut receipt = InstallReceipt::new(&root.path).unwrap();
    receipt.attach_store(&host.core, SCHEMA_ID).unwrap();
    receipt.seed_store_sources(&host.core, SCHEMA_ID).unwrap();
    let (model, package) = grammar_fixture(&receipt);
    commit_grammar(&mut receipt, Some((&model, &package)), true, true).unwrap();
    receipt.commit_store(true).unwrap();
    receipt.finish().unwrap();
    assert_eq!(
        fs::read(&model_path).unwrap(),
        b"tiny fake grammar fixture"
    );
    assert!(!store.join("files").join(GRAMMAR_FILE).exists());
    let schema = fs::read_to_string(store.join("files/wanxiang.schema.yaml")).unwrap();
    assert!(grammar_schema(&schema, false).contains("language: \"\""));
    let stored_manifest = fs::read(store.join("package.json")).unwrap();
    {
        let mut receipt = InstallReceipt::new(&root.path).unwrap();
        receipt.attach_store(&host.core, SCHEMA_ID).unwrap();
        receipt.seed_store_sources(&host.core, SCHEMA_ID).unwrap();
        commit_grammar(&mut receipt, None, false, true).unwrap();
        assert!(!model_path.exists());
    }
    assert_eq!(
        fs::read(&model_path).unwrap(),
        b"tiny fake grammar fixture"
    );
    assert_eq!(
        fs::read(store.join("package.json")).unwrap(),
        stored_manifest
    );
    host.fail_deploys
        .store(1, std::sync::atomic::Ordering::SeqCst);
    assert!(
        manage_wanxiang_with(
            &host.core,
            true,
            "flypy".into(),
            &host,
            |receipt, variant| async move { Ok(install_variant_receipt(receipt, &variant)) },
        )
        .await
        .is_err()
    );
    assert_eq!(
        fs::read(store.join("package.json")).unwrap(),
        stored_manifest
    );
    let migrated = root.path.join(SHARED_GRAMMAR_FILE);
    assert!(!model_path.exists());
    assert_eq!(fs::read(&migrated).unwrap(), b"tiny fake grammar fixture");
    fs::hard_link(&migrated, &model_path).unwrap();
    migrate_isolated_grammar(&host.core, &root.path).unwrap();
    assert!(!model_path.exists());
    fs::write(
        root.path.join("main.schema.yaml"),
        "schema: {schema_id: main}\n",
    )
    .unwrap();
    fs::write(root.path.join("main.dict.yaml"), "name: main\n").unwrap();
    fs::create_dir_all(root.path.join("sync")).unwrap();
    fs::write(root.path.join("sync/user.txt"), b"user sync").unwrap();
    fs::write(root.path.join("wanxiang.userdb.txt"), b"user history").unwrap();
    manage_wanxiang(&host.core, false, "zrm".into(), &host)
        .await
        .unwrap();
    assert!(!store.exists());
    assert_eq!(fs::read(&migrated).unwrap(), b"tiny fake grammar fixture");
    assert!(root.path.join("main.schema.yaml").exists());
    assert!(root.path.join("main.dict.yaml").exists());
    assert_eq!(
        fs::read(root.path.join("sync/user.txt")).unwrap(),
        b"user sync"
    );
    assert_eq!(
        fs::read(root.path.join("wanxiang.userdb.txt")).unwrap(),
        b"user history"
    );
}

#[test]
fn manifest_round_trip_preserves_variant_and_old_records_default_to_base() {
    let root = TestRoot::new();
    let receipt = install_variant_receipt(InstallReceipt::new(&root.path).unwrap(), "moqi");
    let files = receipt.work.join("files");
    let bytes = receipt.manifest_bytes(MANIFEST).unwrap().unwrap();
    let manifest = parse_manifest(&bytes, false).unwrap();
    assert_eq!(manifest.variant, "moqi");
    assert_eq!(status_from_manifest(&files, Some(manifest)).variant, "moqi");
    let mut old: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    old.as_object_mut().unwrap().remove("variant");
    let manifest = parse_manifest(&serde_json::to_vec(&old).unwrap(), false).unwrap();
    assert_eq!(manifest.variant, "base");
    let status = status_from_manifest(&files, Some(manifest));
    assert!(status.installed);
    assert_eq!(status.variant, "base");
}

#[test]
fn manifest_with_unknown_variant_is_rejected() {
    let root = TestRoot::new();
    let receipt = install_variant_receipt(InstallReceipt::new(&root.path).unwrap(), "base");
    let bytes = receipt.manifest_bytes(MANIFEST).unwrap().unwrap();
    assert!(parse_manifest(&bytes, false).is_ok());
    let mut manifest: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    manifest["variant"] = "unknown".into();
    assert!(parse_manifest(&serde_json::to_vec(&manifest).unwrap(), false).is_err());
}

#[test]
fn installed_status_requires_manifest_files_and_core_files() {
    let root = TestRoot::new();
    let receipt = install_variant_receipt(InstallReceipt::new(&root.path).unwrap(), "base");
    let files = receipt.work.join("files");
    let mut manifest = receipt_manifest(&receipt).unwrap().unwrap();
    assert!(files_installed(&files, Some(&manifest)));
    manifest
        .files
        .retain(|file| file.path != "wanxiang_algebra.yaml");
    let algebra = fs::read(files.join("wanxiang_algebra.yaml")).unwrap();
    fs::remove_file(files.join("wanxiang_algebra.yaml")).unwrap();
    assert!(!files_installed(&files, Some(&manifest)));
    fs::write(files.join("wanxiang_algebra.yaml"), algebra).unwrap();
    assert!(files_installed(&files, Some(&manifest)));
    fs::remove_file(files.join(NOTICE)).unwrap();
    assert!(!files_installed(&files, Some(&manifest)));
}

#[test]
fn portable_archive_paths_reject_traversal_and_windows_aliases() {
    for name in [
        "../escape",
        "dicts/../../escape",
        "/absolute",
        "C:/escape",
        "lua\\evil",
        "lua/data/file:stream",
        "lua//file",
        "lua/./file",
        "dicts/NUL.yaml",
        "dicts/COM1.txt",
        "dicts/name.",
        "dicts/name ",
    ] {
        assert!(validate_relative(name).is_err(), "accepted {name}");
    }
    assert!(validate_relative("dicts/jichu.dict.yaml").is_ok());
}

#[test]
fn extraction_rejects_traversal_even_in_excluded_files() {
    let root = TestRoot::new();
    let archive = root.path.join("fixture.zip");
    archive_at(&archive, &[("../outside.txt", "bad")]);
    assert!(
        extract_package(&archive, &root.path.join("stage"), |_| None, |_, _| Ok(()))
            .unwrap_err()
            .contains("不安全路径")
    );
    assert!(!root.path.join("outside.txt").exists());
}

#[test]
fn extraction_rejects_case_insensitive_duplicate_files() {
    let root = TestRoot::new();
    let archive = root.path.join("fixture.zip");
    archive_at(
        &archive,
        &[("wanxiang.schema.yaml", "a"), ("WANXIANG.schema.yaml", "b")],
    );
    assert!(
        extract_package(&archive, &root.path.join("stage"), |_| None, |_, _| Ok(()))
            .unwrap_err()
            .contains("重复路径")
    );
}

#[test]
fn extraction_rejects_symlinks() {
    let root = TestRoot::new();
    let archive = root.path.join("fixture.zip");
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    zip.add_symlink(
        "lua/wanxiang/evil.lua",
        "../../outside",
        SimpleFileOptions::default(),
    )
    .unwrap();
    fs::write(&archive, zip.finish().unwrap().into_inner()).unwrap();
    assert!(
        extract_package(&archive, &root.path.join("stage"), |_| None, |_, _| Ok(()))
            .unwrap_err()
            .contains("符号链接")
    );
}

#[test]
fn dropping_receipt_rolls_back_replaced_files() {
    let root = TestRoot::new();
    let existing = root.path.join("existing.yaml");
    let added = root.path.join("dicts/added.yaml");
    fs::write(&existing, "user-owned").unwrap();
    for finish in [false, true] {
        let mut receipt = InstallReceipt::new(&root.path).unwrap();
        for name in ["existing.yaml", "dicts/added.yaml"] {
            let source = receipt.work.join("source");
            fs::write(&source, "installed").unwrap();
            let hash = fingerprint(&source).unwrap().0;
            receipt.replace(name, &source, hash).unwrap();
        }
        assert_eq!(fs::read_to_string(&existing).unwrap(), "installed");
        assert!(added.is_file());
        if finish {
            receipt.finish().unwrap();
            assert_eq!(fs::read_to_string(&existing).unwrap(), "installed");
            assert!(added.is_file());
        } else {
            drop(receipt);
            assert_eq!(fs::read_to_string(&existing).unwrap(), "user-owned");
            assert!(!added.exists());
        }
    }
}

#[test]
fn manifest_listing_files_outside_the_package_is_rejected() {
    let manifest = Manifest {
        format: 1,
        version: VERSION.into(),
        variant: "base".into(),
        source: SOURCE_URL.into(),
        archive_sha256: DOWNLOAD_SHA256.into(),
        includes_grammar: false,
        grammar: None,
        files: vec![InstalledFile {
            path: "default.custom.yaml".into(),
            sha256: "a".repeat(64),
            size: 0,
        }],
    };
    assert!(parse_manifest(&serde_json::to_vec(&manifest).unwrap(), false).is_err());
}

#[tokio::test]
#[cfg(not(target_os = "ios"))]
async fn standalone_grammar_model_and_per_package_toggle_work_without_wanxiang_installed() {
    use crate::scheme_host::tests::AddonHost;
    let root = TestRoot::new();
    let host = AddonHost::new(&root.path);
    host.write_bundled_keytao();
    // Simulate a legacy root Wanxiang grammar model without Wanxiang Pinyin installed;
    // reading status migrates it out of the Rime root into models/ automatically.
    let legacy_model = root.path.join(GRAMMAR_FILE);
    fs::write(&legacy_model, b"standalone-wanxiang-gram").unwrap();
    let (sha256, size) = fingerprint(&legacy_model).unwrap();
    write_shared_grammar_manifest(
        &root.path,
        Some(&GrammarModel {
            version: "LTS@test".into(),
            size,
            sha256,
        }),
    )
    .unwrap();

    assert!(!wanxiang_status(&host.core, &root.path).unwrap().installed);
    let status = grammar_status_for(&host.core, &root.path).unwrap();
    assert!(status.installed);
    assert_eq!(status.version, "LTS@test");
    assert!(status.enabled_packages.is_empty());
    assert!(!legacy_model.exists());
    assert!(root.path.join(SHARED_GRAMMAR_FILE).is_file());

    // Materialize builtin/keytao runtime so it's registered as an installed package.
    let runtime = RuntimeDirs::isolated_user_data_dir(&root.path, "builtin/keytao").unwrap();
    fs::create_dir_all(&runtime).unwrap();
    let updated = set_package_wanxiang_grammar(&host.core, "builtin/keytao", true, &host)
        .await
        .unwrap();
    assert_eq!(updated.enabled_packages, vec!["builtin/keytao".to_owned()]);
    assert!(runtime.join(GRAMMAR_FILE).is_file());
    assert!(runtime.join(crate::grammar_hint::SCRIPT_PATH).is_file());

    // Disable cleans up enabled_packages and linked .gram.
    let disabled = set_package_wanxiang_grammar(&host.core, "builtin/keytao", false, &host)
        .await
        .unwrap();
    assert!(disabled.enabled_packages.is_empty());
    assert!(!runtime.join(GRAMMAR_FILE).exists());
}
