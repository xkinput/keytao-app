use super::*;
use crate::{AppEnv, CoreEvent, EventSink, Platform};
use std::{
    collections::HashMap,
    io::{Cursor, Write},
    sync::{Arc, Mutex},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
};

struct NullSink;
impl EventSink for NullSink {
    fn emit(&self, _: CoreEvent) {}
}

#[test]
fn recommended_scheme_keeps_its_lookup_files_without_enabling_them() {
    let temp = tempfile::tempdir().unwrap();
    let core = open_core(temp.path());
    let upstream = temp.path().join("upstream");
    let scheme = temp.path().join("scheme");
    fs::create_dir(&upstream).unwrap();
    fs::create_dir(&scheme).unwrap();
    let entry = recommended_scheme("local-rime-wubi86").unwrap();
    for id in [entry.schema, "pinyin_simp", "unrelated"] {
        fs::write(
            upstream.join(format!("{id}.schema.yaml")),
            format!("schema: {{schema_id: {id}, name: Fixture}}\ntranslator: {{dictionary: {id}}}\n"),
        )
        .unwrap();
        fs::write(
            upstream.join(format!("{id}.dict.yaml")),
            format!("---\nname: {id}\nversion: '1'\n...\n词\tci\n"),
        )
        .unwrap();
    }
    copy_recommended_sources(&upstream, &scheme, entry.schema, true).unwrap();
    copy_recommended_sources(&upstream, &scheme, "pinyin_simp", true).unwrap();

    let key = import_local_scheme_with(
        &core,
        &scheme,
        entry.name,
        None,
        LocalImportOptions {
            git: Some(GitSchemeConfig {
                repo_url: entry.repo.into(),
                mode: GitSchemeMode::Branch,
                branch: None,
                asset_name: None,
                schema_id: Some(entry.schema.into()),
            }),
            recommended_key: Some(entry.key),
            selected_schemas: Some(&[entry.schema.into()]),
            ..Default::default()
        },
    )
    .unwrap();
    assert_eq!(key, entry.key);
    let store = crate::package_store::PackageStore::new(&core);
    let (files, _) = store.read_files(&key).unwrap();
    assert!(files.iter().any(|(name, _)| name == "pinyin_simp.dict.yaml"));
    assert!(!files.iter().any(|(name, _)| name.starts_with("unrelated")));
    let (_, config) = files.iter().find(|(name, _)| name == "default.custom.yaml").unwrap();
    assert_eq!(crate::scheme_files::parse_schema_list(std::str::from_utf8(config).unwrap()), [entry.schema]);
}

/// A repository that the user enters stays direct, also when it is a recommended one.
#[test]
fn only_a_recommended_scheme_without_changes_comes_from_the_cdn() {
    let on_cdn = |change: fn(&mut GitSchemeConfig)| {
        let mut config = GitSchemeConfig {
            repo_url: "https://github.com/rime/rime-wubi".into(),
            mode: GitSchemeMode::Branch,
            branch: None,
            asset_name: None,
            schema_id: Some("wubi86".into()),
        };
        change(&mut config);
        let (config, _) = normalize_config(config).unwrap();
        recommendation(&config).is_some_and(|entry| entry.on_cdn(&config))
    };
    assert!(on_cdn(|_| {}));
    assert!(!on_cdn(|config| config.schema_id = None));
    assert!(!on_cdn(|config| config.schema_id = Some("wubi_pinyin".into())));
    assert!(!on_cdn(|config| config.branch = Some("dev".into())));
    assert!(!on_cdn(|config| config.mode = GitSchemeMode::Release));
    assert!(!on_cdn(|config| config.repo_url = "https://github.com/me/rime-wubi".into()));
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

fn zip_bytes(entries: &[(&str, &[u8])]) -> Vec<u8> {
    let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
    for (path, content) in entries {
        writer
            .start_file(*path, zip::write::SimpleFileOptions::default())
            .unwrap();
        writer.write_all(content).unwrap();
    }
    writer.finish().unwrap().into_inner()
}

fn targz_bytes(entries: &[(&str, &[u8])]) -> Vec<u8> {
    let mut encoder = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    {
        let mut builder = tar::Builder::new(&mut encoder);
        for (path, content) in entries {
            let mut header = tar::Header::new_gnu();
            header.set_size(content.len() as u64);
            header.set_mode(0o644);
            header.set_entry_type(tar::EntryType::Regular);
            header.set_cksum();
            builder.append_data(&mut header, *path, *content).unwrap();
        }
        builder.finish().unwrap();
    }
    encoder.finish().unwrap()
}

struct MockRoute {
    status: &'static str,
    headers: &'static str,
    body: Vec<u8>,
}

async fn spawn_mock_github(routes: Arc<Mutex<HashMap<String, MockRoute>>>) -> String {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(async move {
        while let Ok((mut stream, _)) = listener.accept().await {
            let routes = routes.clone();
            tokio::spawn(async move {
                let mut req = Vec::new();
                let mut buf = [0u8; 2048];
                while !req.windows(4).any(|w| w == b"\r\n\r\n") {
                    let Ok(n) = stream.read(&mut buf).await else {
                        return;
                    };
                    if n == 0 {
                        break;
                    }
                    req.extend_from_slice(&buf[..n]);
                }
                let first_line = String::from_utf8_lossy(&req);
                let path = first_line
                    .lines()
                    .next()
                    .and_then(|line| line.split_whitespace().nth(1))
                    .unwrap_or("/");
                let route = routes.lock().unwrap().get(path).map(|r| {
                    (r.status, r.headers, r.body.clone())
                });
                let (status, headers, body) = route.unwrap_or_else(|| {
                    ("404 Not Found", "Content-Type: application/json\r\n", b"{}".to_vec())
                });
                let header = format!(
                    "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n{headers}\r\n",
                    body.len()
                );
                let _ = stream.write_all(header.as_bytes()).await;
                let _ = stream.write_all(&body).await;
            });
        }
    });
    format!("http://{addr}")
}

#[test]
fn git_release_selects_and_extracts_a_7z_scheme() {
    let release = serde_json::json!({
        "tag_name": "v1",
        "assets": [
            {"name": "demo.7z.sha256", "browser_download_url": "checksum"},
            {"name": "demo.7Z", "browser_download_url": "download"}
        ]
    });
    assert_eq!(
        pick_release_asset(&release, None, "demo", None),
        Some(("download".into(), Some("v1".into())))
    );
    let dir = tempfile::tempdir().unwrap();
    let archive = dir.path().join("download");
    let dest = dir.path().join("extracted");
    fs::create_dir(&dest).unwrap();
    fs::write(&archive, include_bytes!("local_import/fixtures/wrapped-solid.7z")).unwrap();
    extract_archive_to_dir(&archive, &dest).unwrap();
    assert!(dest.join("demo.schema.yaml").is_file());
    assert!(!dest.join("build").exists());
}

#[tokio::test]
async fn git_release_auto_picks_targz_unwraps_folder_and_detects_updates() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let user_root = dir.path().join("rime");
    fs::create_dir_all(&user_root).unwrap();

    let archive = targz_bytes(&[
        (
            "demo-release/demo.schema.yaml",
            "schema:\n  schema_id: demo\n  name: 示例方案\n".as_bytes(),
        ),
        (
            "demo-release/demo.dict.yaml",
            "---\nname: demo\nversion: \"1\"\n...\n测试\tcs\n".as_bytes(),
        ),
    ]);
    let routes = Arc::new(Mutex::new(HashMap::new()));
    let origin = spawn_mock_github(routes.clone()).await;

    routes.lock().unwrap().insert(
        "/github/api/repos/acme/rime-demo/releases/latest".into(),
        MockRoute {
            status: "200 OK",
            headers: "Content-Type: application/json\r\n",
            body: serde_json::to_vec(&serde_json::json!({
                "tag_name": "v1.2.0",
                "assets": [
                    {
                        "name": "rime-demo.tar.gz.sha256",
                        "browser_download_url": format!("{origin}/files/rime-demo.tar.gz.sha256"),
                    },
                    {
                        "name": "rime-demo.tar.gz",
                        "browser_download_url": format!("{origin}/files/rime-demo.tar.gz"),
                    }
                ]
            }))
            .unwrap(),
        },
    );
    routes.lock().unwrap().insert(
        "/files/rime-demo.tar.gz".into(),
        MockRoute {
            status: "200 OK",
            headers: "Content-Type: application/gzip\r\n",
            body: archive,
        },
    );

    let key = import_git_scheme(
        &core,
        &user_root,
        GitSchemeConfig {
            repo_url: format!("{origin}/github/acme/rime-demo.git"),
            mode: GitSchemeMode::Release,
            branch: None,
            asset_name: None,
            schema_id: None,
        },
        "",
        None,
    )
    .await
    .unwrap();

    assert_eq!(key, "local-rime-demo");
    let installed = crate::packages::list_installed_packages(&core).unwrap();
    let pkg = installed.iter().find(|p| p.scheme_key == key).unwrap();
    assert_eq!(pkg.source, "git");
    assert_eq!(pkg.display_name.as_deref(), Some("示例方案"));
    assert_eq!(pkg.version.as_deref(), Some("v1.2.0"));
    assert_eq!(
        pkg.git.as_ref().unwrap().repo_url,
        format!("{origin}/github/acme/rime-demo")
    );

    // Bump latest release to v1.3.0 and verify check_scheme_updates spots it!
    routes.lock().unwrap().insert(
        "/github/api/repos/acme/rime-demo/releases/latest".into(),
        MockRoute {
            status: "200 OK",
            headers: "Content-Type: application/json\r\n",
            body: serde_json::to_vec(&serde_json::json!({
                "tag_name": "v1.3.0",
                "assets": [{
                    "name": "rime-demo.tar.gz",
                    "browser_download_url": format!("{origin}/files/rime-demo.tar.gz"),
                }]
            }))
            .unwrap(),
        },
    );
    let updates = crate::packages::check_scheme_updates_with(&core, Some(&key), |_| async {
        panic!("Checking a Git card must not contact the built-in catalogue")
    })
    .await
    .unwrap();
    assert_eq!(updates.len(), 1);
    let update = updates.iter().find(|u| u.scheme_key == key).unwrap();
    assert!(update.has_update);
    assert_eq!(update.installed_version, "v1.2.0");
    assert_eq!(update.latest_version, "v1.3.0");
}

#[tokio::test]
async fn custom_archive_checks_http_revision_without_reimporting() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let root = dir.path().join("rime");
    fs::create_dir_all(&root).unwrap();
    let archive = zip_bytes(&[("demo.schema.yaml", b"schema:\n  schema_id: demo\n  name: Demo\n")]);
    let routes = Arc::new(Mutex::new(HashMap::from([(
        "/demo.zip".into(),
        MockRoute { status: "200 OK", headers: "ETag: \"first\"\r\n", body: archive },
    )])));
    let origin = spawn_mock_github(routes.clone()).await;
    let key = import_git_scheme(&core, &root, GitSchemeConfig {
        repo_url: format!("{origin}/demo.zip"), mode: GitSchemeMode::Release,
        branch: None, asset_name: None, schema_id: None,
    }, "Demo", None).await.unwrap();
    let check = crate::packages::check_scheme_updates(&core, Some(&key)).await.unwrap();
    assert!(!check[0].has_update);
    let initial = check[0].installed_version.clone();
    assert!(initial.starts_with("archive-"));
    routes.lock().unwrap().insert("/demo.zip".into(), MockRoute {
        status: "200 OK", headers: "ETag: \"second\"\r\n", body: Vec::new(),
    });
    let check = crate::packages::check_scheme_updates(&core, Some(&key)).await.unwrap();
    assert!(check[0].has_update);
    assert_eq!(check[0].installed_version, initial);
    routes.lock().unwrap().get_mut("/demo.zip").unwrap().headers = "";
    assert!(crate::packages::check_scheme_updates(&core, Some(&key)).await.unwrap().is_empty());
}

#[tokio::test]
async fn git_fixed_latest_asset_survives_rate_limit_and_branch_tree_url_syncs_in_place() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let user_root = dir.path().join("rime");
    fs::create_dir_all(&user_root).unwrap();

    let fixed_zip = zip_bytes(&[(
        "fixed.schema.yaml",
        "schema:\n  schema_id: fixed\n  name: 固定发布包\n".as_bytes(),
    )]);
    let branch_v1 = zip_bytes(&[(
        "my-repo-dev/branch_demo.schema.yaml",
        "schema:\n  schema_id: branch_demo\n  name: 分支方案\n".as_bytes(),
    )]);
    let branch_v2 = zip_bytes(&[
        (
            "my-repo-dev/branch_demo.schema.yaml",
            "schema:\n  schema_id: branch_demo\n  name: 分支方案\n".as_bytes(),
        ),
        (
            "my-repo-dev/lua/helper.lua",
            b"return {}\n",
        ),
    ]);

    let routes = Arc::new(Mutex::new(HashMap::new()));
    let origin = spawn_mock_github(routes.clone()).await;

    // Simulate GitHub API 403 rate limit on releases/latest while serving /releases/latest/download/full.zip!
    routes.lock().unwrap().insert(
        "/github/api/repos/acme/fixed-repo/releases/latest".into(),
        MockRoute {
            status: "403 Forbidden",
            headers: "x-ratelimit-remaining: 0\r\nContent-Type: application/json\r\n",
            body: br#"{"message":"API rate limit exceeded"}"#.to_vec(),
        },
    );
    routes.lock().unwrap().insert(
        "/github/acme/fixed-repo/releases/latest/download/full.zip".into(),
        MockRoute {
            status: "200 OK",
            headers: "Content-Type: application/zip\r\n",
            body: fixed_zip,
        },
    );

    let fixed_key = import_git_scheme(
        &core,
        &user_root,
        GitSchemeConfig {
            repo_url: format!("{origin}/github/acme/fixed-repo"),
            mode: GitSchemeMode::Release,
            branch: None,
            asset_name: Some("full.zip".into()),
            schema_id: None,
        },
        "",
        None,
    )
    .await
    .unwrap();
    assert_eq!(fixed_key, "local-fixed-repo");

    // Branch archive via pasted /tree/dev URL + in-place sync update!
    routes.lock().unwrap().insert(
        "/github/api/repos/acme/my-repo/commits/dev".into(),
        MockRoute {
            status: "200 OK",
            headers: "Content-Type: application/json\r\n",
            body: br#"{"sha":"111111122222223333333"}"#.to_vec(),
        },
    );
    routes.lock().unwrap().insert(
        "/github/codeload/acme/my-repo/zip/refs/heads/dev".into(),
        MockRoute {
            status: "200 OK",
            headers: "Content-Type: application/zip\r\n",
            body: branch_v1,
        },
    );

    let branch_key = import_git_scheme(
        &core,
        &user_root,
        GitSchemeConfig {
            repo_url: format!("{origin}/github/acme/my-repo/tree/dev"),
            mode: GitSchemeMode::Release, // Auto-switched to Branch because of /tree/dev!
            branch: None,
            asset_name: None,
            schema_id: None,
        },
        "自定义分支方案",
        None,
    )
    .await
    .unwrap();
    assert_eq!(branch_key, "local-my-repo");
    let meta = PackageStore::new(&core).read_meta(&branch_key).unwrap().unwrap();
    assert_eq!(meta.version.as_deref(), Some("111111122222"));
    assert_eq!(meta.git.as_ref().unwrap().mode, GitSchemeMode::Branch);
    assert_eq!(meta.git.as_ref().unwrap().branch.as_deref(), Some("dev"));

    // Update branch commit & archive and sync via download_scheme_package!
    routes.lock().unwrap().insert(
        "/github/api/repos/acme/my-repo/commits/dev".into(),
        MockRoute {
            status: "200 OK",
            headers: "Content-Type: application/json\r\n",
            body: br#"{"sha":"aaaaaaa99999998888888"}"#.to_vec(),
        },
    );
    routes.lock().unwrap().insert(
        "/github/codeload/acme/my-repo/zip/refs/heads/dev".into(),
        MockRoute {
            status: "200 OK",
            headers: "Content-Type: application/zip\r\n",
            body: branch_v2,
        },
    );

    let check = crate::packages::check_scheme_updates(&core, Some(&branch_key)).await.unwrap();
    assert_eq!(check.len(), 1);
    assert!(check[0].has_update);
    assert_eq!(check[0].latest_version, "aaaaaaa99999");
    crate::packages::download_scheme_package(&core, &branch_key, &user_root)
        .await
        .unwrap();
    let updated = PackageStore::new(&core).read_meta(&branch_key).unwrap().unwrap();
    assert_eq!(updated.version.as_deref(), Some("aaaaaaa99999"));
    assert_eq!(updated.display_name.as_deref(), Some("自定义分支方案"));
    assert!(updated.manifest.contains_key("lua/helper.lua"));
    let check = crate::packages::check_scheme_updates(&core, Some(&branch_key)).await.unwrap();
    assert!(!check[0].has_update);
}

#[tokio::test]
async fn engine_preference_does_not_deploy_downloads_or_discard_converted_words() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let user_root = dir.path().join("rime");
    fs::create_dir_all(&user_root).unwrap();
    crate::package_migration::ensure_before_write(&core, &user_root)
        .await
        .unwrap();

    fs::write(
        user_root.join(keytao_core::english_mode::SETTINGS_FILE),
        br#"{"engine":"libjd_engine"}"#,
    )
    .unwrap();
    let active = keytao_core::RuntimeDirs::active_package_key(&user_root);
    let routes = Arc::new(Mutex::new(HashMap::from([
        (
            "/github/api/repos/acme/other/releases/latest".into(),
            MockRoute {
                status: "403 Forbidden",
                headers: "x-ratelimit-remaining: 0\r\nContent-Type: application/json\r\n",
                body: br#"{"message":"API rate limit exceeded"}"#.to_vec(),
            },
        ),
        (
            "/github/acme/other/releases/latest/download/full.zip".into(),
            MockRoute {
                status: "200 OK",
                headers: "Content-Type: application/zip\r\n",
                body: zip_bytes(&[(
                    "other.schema.yaml",
                    b"schema:\n  schema_id: other\n  name: Other\n",
                )]),
            },
        ),
    ])));
    let origin = spawn_mock_github(routes).await;
    keytao_core::ReloadStamp::write(&user_root).unwrap();
    let stamp = keytao_core::ReloadStamp::path(&user_root);
    let before = fs::read(&stamp).unwrap();
    let other = import_git_scheme(
        &core,
        &user_root,
        GitSchemeConfig {
            repo_url: format!("{origin}/github/acme/other"),
            mode: GitSchemeMode::Release,
            branch: None,
            asset_name: Some("full.zip".into()),
            schema_id: None,
        },
        "",
        None,
    )
    .await
    .unwrap();
    assert_eq!(other, "local-other");
    assert!(PackageStore::new(&core).read_meta(&other).unwrap().is_some());
    assert_eq!(fs::read(&stamp).unwrap(), before);
    assert_eq!(
        keytao_core::RuntimeDirs::active_package_key(&user_root).as_deref(),
        active.as_deref()
    );

    let dictionary = PackageStore::new(&core).package_path(&other).join("libjd-dictionary");
    fs::create_dir(&dictionary).unwrap();
    fs::write(dictionary.join("dictionary.bin"), b"converted").unwrap();
    fs::write(
        dictionary.join("schema.json"),
        br#"{"id":"other","name":"Other"}"#,
    )
    .unwrap();
    import_git_scheme(
        &core,
        &user_root,
        GitSchemeConfig {
            repo_url: format!("{origin}/github/acme/other"),
            mode: GitSchemeMode::Release,
            branch: None,
            asset_name: Some("full.zip".into()),
            schema_id: None,
        },
        "",
        Some(&other),
    )
    .await
    .unwrap();
    let (converted, _) = keytao_core::libjd::imported_dictionary(&core.env().data_dir, &other).unwrap();
    assert_ne!(converted, dictionary.join("dictionary.bin"));
    assert_eq!(fs::read(&converted).unwrap(), b"converted");
    assert_eq!(fs::read(&stamp).unwrap(), before);
    PackageStore::new(&core).remove(&other).unwrap();
    assert!(!dictionary.exists());
    assert!(!converted.exists());
    assert!(keytao_core::libjd::imported_dictionary(&core.env().data_dir, &other).is_none());
}

#[tokio::test]
async fn git_archive_import_filters_build_directory_in_zip_and_targz() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let user_root = dir.path().join("rime");
    fs::create_dir_all(&user_root).unwrap();

    let zip_payload = zip_bytes(&[
        (
            "repo-main/demo.schema.yaml",
            b"schema:\n  schema_id: demo\n  name: ZipDemo\n",
        ),
        ("repo-main/build/demo.table.bin", b"compiled zip artifact"),
        ("repo-main/nested/build/data", b"scheme resource"),
    ]);
    let tar_payload = targz_bytes(&[
        (
            "demo.schema.yaml",
            b"schema:\n  schema_id: demo\n  name: TarDemo\n",
        ),
        ("build/demo.table.bin", b"compiled tar artifact"),
        ("nested/build/data", b"scheme resource"),
    ]);
    let routes = Arc::new(Mutex::new(HashMap::from([
        (
            "/github/api/repos/acme/build-zip/releases/latest".into(),
            MockRoute {
                status: "403 Forbidden",
                headers: "x-ratelimit-remaining: 0\r\nContent-Type: application/json\r\n",
                body: br#"{"message":"API rate limit exceeded"}"#.to_vec(),
            },
        ),
        (
            "/github/api/repos/acme/build-tar/releases/latest".into(),
            MockRoute {
                status: "403 Forbidden",
                headers: "x-ratelimit-remaining: 0\r\nContent-Type: application/json\r\n",
                body: br#"{"message":"API rate limit exceeded"}"#.to_vec(),
            },
        ),
        (
            "/github/acme/build-zip/releases/latest/download/scheme.zip".into(),
            MockRoute {
                status: "200 OK",
                headers: "Content-Type: application/zip\r\n",
                body: zip_payload,
            },
        ),
        (
            "/github/acme/build-tar/releases/latest/download/scheme.tar.gz".into(),
            MockRoute {
                status: "200 OK",
                headers: "Content-Type: application/gzip\r\n",
                body: tar_payload,
            },
        ),
    ])));
    let origin = spawn_mock_github(routes).await;

    for (repo, asset) in [("build-zip", "scheme.zip"), ("build-tar", "scheme.tar.gz")] {
        let key = import_git_scheme(
            &core,
            &user_root,
            GitSchemeConfig {
                repo_url: format!("{origin}/github/acme/{repo}"),
                mode: GitSchemeMode::Release,
                branch: None,
                asset_name: Some(asset.into()),
                schema_id: None,
            },
            "",
            None,
        )
        .await
        .unwrap();
        let (files, _) = PackageStore::new(&core).read_files(&key).unwrap();
        assert!(files.iter().any(|(path, _)| path == "nested/build/data"));
        assert!(
            files.iter().all(|(path, _)| !path.starts_with("build/")),
            "expected build/ to be filtered for {repo}, got {:?}",
            files.iter().map(|(p, _)| p).collect::<Vec<_>>()
        );
    }
}

#[tokio::test]
async fn git_import_keeps_multi_schema_archive_in_single_package_and_still_syncs_legacy_split() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path());
    let user_root = dir.path().join("rime");
    fs::create_dir_all(&user_root).unwrap();

    let payload = zip_bytes(&[
        (
            "bundle-main/one.schema.yaml",
            "schema:\n  schema_id: one\n  name: 方案一\ntranslator:\n  dictionary: one\n".as_bytes(),
        ),
        (
            "bundle-main/two.schema.yaml",
            "schema:\n  schema_id: two\n  name: 方案二\ntranslator:\n  dictionary: two\n".as_bytes(),
        ),
        ("bundle-main/one.dict.yaml", b"---\nname: one\n...\na\ta\n"),
        ("bundle-main/two.dict.yaml", b"---\nname: two\n...\nb\tb\n"),
        ("bundle-main/lua/shared.lua", b"return 1\n"),
    ]);
    let routes = Arc::new(Mutex::new(HashMap::from([
        (
            "/github/api/repos/acme/multi/releases/latest".into(),
            MockRoute {
                status: "403 Forbidden",
                headers: "x-ratelimit-remaining: 0\r\nContent-Type: application/json\r\n",
                body: br#"{"message":"API rate limit exceeded"}"#.to_vec(),
            },
        ),
        (
            "/github/acme/multi/releases/latest/download/multi.zip".into(),
            MockRoute {
                status: "200 OK",
                headers: "Content-Type: application/zip\r\n",
                body: payload,
            },
        ),
    ])));
    let origin = spawn_mock_github(routes).await;

    let key = import_git_scheme(
        &core,
        &user_root,
        GitSchemeConfig {
            repo_url: format!("{origin}/github/acme/multi"),
            mode: GitSchemeMode::Release,
            branch: None,
            asset_name: Some("multi.zip".into()),
            schema_id: None,
        },
        "",
        None,
    )
    .await
    .unwrap();
    assert_eq!(key, "local-multi");

    let store = PackageStore::new(&core);
    let (files, meta) = store.read_files(&key).unwrap();
    let names: Vec<_> = files.iter().map(|(p, _)| p.as_str()).collect();
    assert!(names.contains(&"one.schema.yaml"));
    assert!(names.contains(&"two.schema.yaml"));
    assert!(names.contains(&"one.dict.yaml"));
    assert!(names.contains(&"two.dict.yaml"));
    assert!(names.contains(&"lua/shared.lua"));
    assert_eq!(meta.git.as_ref().unwrap().schema_id, None);
    assert!(store.read_meta("local-one").unwrap().is_none());
    assert!(store.read_meta("local-two").unwrap().is_none());

    // Legacy already-split Git packages (with explicit schema_id) still sync only their own family.
    let legacy_key = import_git_scheme(
        &core,
        &user_root,
        GitSchemeConfig {
            repo_url: format!("{origin}/github/acme/multi"),
            mode: GitSchemeMode::Release,
            branch: None,
            asset_name: Some("multi.zip".into()),
            schema_id: Some("two".into()),
        },
        "方案二",
        None,
    )
    .await
    .unwrap();
    assert_eq!(legacy_key, "local-multi-2");
    sync_git_scheme(&core, &user_root, &legacy_key).await.unwrap();
    let (two_after, two_meta) = store.read_files(&legacy_key).unwrap();
    assert_eq!(two_meta.git.as_ref().unwrap().schema_id.as_deref(), Some("two"));
    assert!(two_after.iter().all(|(p, _)| p != "one.schema.yaml" && p != "one.dict.yaml"));
    assert!(two_after.iter().any(|(p, _)| p == "two.schema.yaml"));
}
