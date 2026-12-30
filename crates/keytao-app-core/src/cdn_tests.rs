use super::*;
use crate::{CoreError, http_client::CONTACTED_HOSTS, scheme_host::tests::AddonHost};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    io::Write,
    sync::{Arc, Mutex as StdMutex, PoisonError},
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::TcpListener,
};

const UPSTREAM: &str = "https://github.com/upstream/must-not-be-used.zip";

type Files = Arc<StdMutex<BTreeMap<String, (u16, Vec<u8>)>>>;

/// A local CDN. It records its requests and answers 404 for a path that was not set.
pub(crate) struct TestCdn {
    pub(crate) base: String,
    files: Files,
    requests: Arc<StdMutex<Vec<String>>>,
    server: tokio::task::JoinHandle<()>,
}

impl TestCdn {
    pub(crate) async fn start() -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let files = Files::default();
        let requests = Arc::new(StdMutex::new(Vec::new()));
        let server = tokio::spawn({
            let (files, requests) = (files.clone(), requests.clone());
            async move {
                while let Ok((stream, _)) = listener.accept().await {
                    let mut stream = BufReader::new(stream);
                    let mut line = String::new();
                    if stream.read_line(&mut line).await.unwrap_or_default() == 0 {
                        continue;
                    }
                    let path = line.split(' ').nth(1).unwrap().to_owned();
                    let mut header = String::new();
                    while stream.read_line(&mut header).await.unwrap_or_default() > 2 {
                        header.clear();
                    }
                    let (status, body) = files
                        .lock()
                        .unwrap()
                        .get(&path)
                        .cloned()
                        .unwrap_or((404, Vec::new()));
                    requests.lock().unwrap().push(path);
                    let head = format!(
                        "HTTP/1.1 {status} Test\r\nLocation: {UPSTREAM}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.get_mut().write_all(head.as_bytes()).await;
                    let _ = stream.get_mut().write_all(&body).await;
                }
            }
        });
        Self {
            base,
            files,
            requests,
            server,
        }
    }

    pub(crate) fn set(&self, path: &str, status: u16, body: impl Into<Vec<u8>>) {
        self.files
            .lock()
            .unwrap()
            .insert(path.into(), (status, body.into()));
    }

    /// Stores a file and returns its manifest entry, with the upstream address that 3.0.4 reads.
    pub(crate) fn file(&self, name: &str, body: &[u8]) -> Value {
        self.set(&format!("/{name}"), 200, body);
        json!({
            "url": format!("{}/{name}", self.base),
            "fallbackUrl": UPSTREAM,
            "size": body.len(),
            "sha256": format!("{:x}", Sha256::digest(body)),
        })
    }

    pub(crate) fn manifest(&self, manifest: Value) {
        self.set(
            &format!("/{SCHEMES_MANIFEST_PATH}"),
            200,
            manifest.to_string(),
        );
    }

    pub(crate) fn release_index(&self, index: Value) {
        self.set(
            &format!("/{APP_RELEASE_INDEX_PATH}"),
            200,
            index.to_string(),
        );
    }

    pub(crate) fn requests(&self) -> Vec<String> {
        std::mem::take(&mut *self.requests.lock().unwrap())
    }
}

impl Drop for TestCdn {
    fn drop(&mut self) {
        self.server.abort();
    }
}

pub(crate) fn with(mut entry: Value, fields: Value) -> Value {
    entry
        .as_object_mut()
        .unwrap()
        .extend(fields.as_object().unwrap().clone());
    entry
}

pub(crate) fn zip(files: &[(&str, &str)]) -> Vec<u8> {
    let mut zip = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
    for (name, content) in files {
        zip.start_file(*name, zip::write::SimpleFileOptions::default())
            .unwrap();
        zip.write_all(content.as_bytes()).unwrap();
    }
    zip.finish().unwrap().into_inner()
}

/// No test of this crate may look up a host name, whichever request ran before.
#[track_caller]
pub(crate) fn assert_only_the_cdn_was_contacted() {
    let hosts = CONTACTED_HOSTS
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    assert_eq!(*hosts, Vec::<String>::new());
}

/// Only one add-on operation runs at a time, also between tests.
fn addon_operations() -> std::sync::MutexGuard<'static, ()> {
    crate::wanxiang::TEST_SERIAL
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
}

const GIT_REPOS: &[&str] = &[
    "https://github.com/rime/rime-wubi",
    "https://github.com/lotem/rime-wubi98",
    "https://github.com/CNMan/rime-data",
    "https://github.com/rime/rime-double-pinyin",
    PINYIN_SIMP,
];
const PINYIN_SIMP: &str = "https://github.com/rime/rime-pinyin-simp";
const MODELS: &[&str] = &[
    "wanxiang-lts-zh-hans",
    "wanxiang-lts-zh-hant",
    "zh-hans-t-essay-bgw",
    "zh-hant-t-essay-bgw",
    "metasequoia-4m",
    "metasequoia-25m",
];
const ADDONS: &[&str] = &[
    "easy_en",
    "wanxiang",
    "rime_ice",
    "rime_mint",
    "rime_frost",
    "triple_pinyin_lssp",
];

/// Every built-in entry, each with the file that `file` returns for its name.
fn full_manifest(file: impl Fn(&str) -> Value) -> Value {
    let entries = |keys: &[&str]| -> Value {
        keys.iter()
            .map(|key| {
                let entry = json!({"version": "2026.12.01", "source": "https://github.com/a/b"});
                (
                    key.to_string(),
                    with(file(&key.replace([':', '/'], "_")), entry),
                )
            })
            .collect::<serde_json::Map<_, _>>()
            .into()
    };
    let mut addons = entries(ADDONS);
    addons["wanxiang"] =
        json!({"version": "v18.4.2", "source": "s", "variants": {"base": file("base")}});
    json!({
        "schemaVersion": 1,
        "schemes": entries(crate::scheme::BUILTIN_SCHEMES),
        "addons": addons,
        "models": entries(MODELS),
        "git": entries(GIT_REPOS),
        "mirrors": {},
    })
}

/// Runs every download and every version check of built-in content and returns the errors.
async fn all_errors(host: &AddonHost) -> Vec<(String, String)> {
    let core = &*host.core;
    let root = host.root.join("rime");
    std::fs::create_dir_all(&root).unwrap();
    let mut errors = Vec::new();
    let mut expect = |name: String, result: Result<(), String>| {
        errors.push((name.clone(), result.expect_err(&name)));
    };
    let text = |error: CoreError| error.to_string();
    for key in crate::scheme::BUILTIN_SCHEMES.iter().chain(&[
        "local-rime-wubi86",
        "local-rime-wubi98",
        "local-rime-wubi06",
        "local-rime-flypy",
    ]) {
        let result = crate::packages::download_scheme_package(core, key, &root).await;
        expect(format!("download {key}"), result.map_err(text));
    }
    for id in ADDONS {
        let result = match *id {
            "easy_en" => crate::addon::addon_schema_install(core, id.to_string(), host)
                .await
                .map(|_| ())
                .map_err(text),
            "wanxiang" => crate::wanxiang::reinstall_store_only(core, &root, None).await,
            "rime_ice" => crate::rime_ice::reinstall_store_only(core, &root).await,
            "rime_mint" => crate::rime_mint::reinstall_store_only(core, &root).await,
            "rime_frost" => crate::rime_frost::reinstall_store_only(core, &root).await,
            _ => crate::rime_lssp::reinstall_store_only(core, &root).await,
        };
        expect(format!("install {id}"), result);
    }
    for id in MODELS {
        let spec = crate::grammar_models::downloadable_spec(id).unwrap();
        let mut cancel = core.download_cancel.subscribe();
        let result = crate::grammar_models::download_spec_model(core, &root, spec, &mut cancel);
        expect(format!("model {id}"), result.await.map(|_| ()));
    }
    errors
}

/// The version checks need only the manifest.
async fn all_check_errors(host: &AddonHost) -> Vec<(String, String)> {
    let core = &*host.core;
    let mut errors = Vec::new();
    for key in crate::scheme::BUILTIN_SCHEMES {
        let result = crate::packages::check_scheme_updates(core, Some(key)).await;
        errors.push((format!("check {key}"), result.unwrap_err().to_string()));
        let result = crate::scheme::fetch_scheme_release(key).await;
        errors.push((format!("release {key}"), result.err().unwrap().to_string()));
    }
    let result = crate::scheme::fetch_latest_release(core).await;
    errors.push(("latest release".into(), result.err().unwrap().to_string()));
    for id in ADDONS {
        let result = crate::packages::latest_addon_version(id, "").await;
        errors.push((format!("check {id}"), result.unwrap_err()));
    }
    errors
}

#[track_caller]
fn assert_all(errors: Vec<(String, String)>, expected: &str) {
    for (name, error) in errors {
        assert_eq!(error, expected, "{name}");
    }
}

#[tokio::test]
async fn a_failing_cdn_gives_a_clear_error_and_no_other_host_is_asked() {
    let _serial = addon_operations();
    const UNAVAILABLE: &str = "下载服务器暂时不可用（HTTP 502），请稍后重试";
    let dir = tempfile::tempdir().unwrap();
    let host = AddonHost::new(dir.path());
    let cdn = TestCdn::start().await;
    let index = format!("/{APP_RELEASE_INDEX_PATH}");
    let manifest = format!("/{SCHEMES_MANIFEST_PATH}");
    with_test_cdn_base(&cdn.base, async {
        // The manifest itself fails. Every call is a retry that asks the CDN again.
        cdn.set(&manifest, 502, "");
        cdn.set(&index, 502, "");
        let errors = [all_errors(&host).await, all_check_errors(&host).await].concat();
        assert_eq!(cdn.requests(), vec![manifest.clone(); errors.len()]);
        assert_all(errors, UNAVAILABLE);
        let update = crate::update::check_app_update(&host.core).await;
        assert_eq!(update.err().unwrap().to_string(), UNAVAILABLE);
        assert_eq!(cdn.requests(), std::slice::from_ref(&index));

        // The manifest has no entry.
        cdn.manifest(json!({}));
        assert_all(all_errors(&host).await, MISSING_ENTRY);
        assert_all(all_check_errors(&host).await, MISSING_ENTRY);

        // The file of an entry fails, also with a redirect to another host.
        for status in [502, 302, 404] {
            cdn.manifest(full_manifest(|name| {
                let entry = cdn.file(name, b"content");
                cdn.set(&format!("/{name}"), status, "");
                entry
            }));
            forget_manifests().await;
            let expected = format!("下载服务器暂时不可用（HTTP {status}），请稍后重试");
            cdn.requests();
            assert_all(all_errors(&host).await, &expected);
            assert!(cdn.requests().iter().any(|path| path == "/metasequoia-25m"));
        }

        // The file is not the one that the manifest describes, or the entry cannot be verified.
        let changed = |change: fn(&mut Value)| {
            full_manifest(|name| {
                let mut entry = cdn.file(name, b"content");
                change(&mut entry);
                entry
            })
        };
        cdn.manifest(changed(|entry| entry["sha256"] = json!("ab".repeat(32))));
        forget_manifests().await;
        assert_all(all_errors(&host).await, DIGEST_MISMATCH);
        for change in [
            (|entry| entry["sha256"] = Value::Null) as fn(&mut Value),
            |entry| entry["sha256"] = json!("short"),
            |entry| entry["size"] = Value::Null,
            |entry| entry["url"] = json!(UPSTREAM),
        ] {
            cdn.manifest(changed(change));
            forget_manifests().await;
            assert_all(all_errors(&host).await, crate::cdn::INVALID_FILE);
        }
    })
    .await;
    assert!(host.core.state().installed_packages.is_empty());
    assert_only_the_cdn_was_contacted();
}

#[tokio::test]
async fn a_retry_after_a_failure_installs_from_the_cdn() {
    let dir = tempfile::tempdir().unwrap();
    let host = AddonHost::new(dir.path());
    let core = &*host.core;
    let root = dir.path().join("rime");
    std::fs::create_dir_all(&root).unwrap();
    let cdn = TestCdn::start().await;
    let schema = |id: &str| format!("schema: {{schema_id: {id}, name: Fixture}}\n");
    let dict = |id: &str| format!("---\nname: {id}\nversion: '1'\n...\n词\tci\n");
    let source = |id: &str| {
        zip(&[
            (&format!("upstream-master/{id}.schema.yaml"), &schema(id)),
            (&format!("upstream-master/{id}.dict.yaml"), &dict(id)),
        ])
    };
    let keytao = zip(&[
        ("keytao.schema.yaml", &schema("keytao")),
        ("keytao.dict.yaml", &dict("keytao")),
    ]);
    let manifest = json!({
        "schemes": {"keytao": with(cdn.file("keytao.zip", &keytao), json!({"version": "v1.4.8"}))},
        "models": {"zh-hans-t-essay-bgw": with(cdn.file("model", b"model"), json!({"version": "m1"}))},
        "git": {
            "https://github.com/rime/rime-wubi":
                with(cdn.file("wubi.zip", &source("wubi86")), json!({"version": "3c3ae8426247"})),
            PINYIN_SIMP:
                with(cdn.file("simp.zip", &source("pinyin_simp")), json!({"version": "615f87326eb3"})),
        },
    });
    with_test_cdn_base(&cdn.base, async {
        let spec = crate::grammar_models::downloadable_spec("zh-hans-t-essay-bgw").unwrap();
        let mut cancel = core.download_cancel.subscribe();
        for key in ["keytao", "local-rime-wubi86"] {
            crate::packages::download_scheme_package(core, key, &root)
                .await
                .unwrap_err();
        }
        crate::grammar_models::download_spec_model(core, &root, spec, &mut cancel)
            .await
            .err()
            .unwrap();
        crate::scheme::fetch_latest_release(core)
            .await
            .err()
            .unwrap();

        cdn.manifest(manifest);
        for (key, version) in [("keytao", "v1.4.8"), ("local-rime-wubi86", "3c3ae8426247")] {
            crate::packages::download_scheme_package(core, key, &root)
                .await
                .unwrap();
            assert_eq!(
                core.state().installed_packages[key].version.as_deref(),
                Some(version)
            );
            let updates = crate::packages::check_scheme_updates(core, Some(key))
                .await
                .unwrap();
            assert!(!updates[0].has_update, "{key}");
        }
        // App 3.0.4 stored a mark of the archive when GitHub did not name the commit.
        core.update_state(|state| {
            let package = state
                .installed_packages
                .get_mut("local-rime-wubi86")
                .unwrap();
            package.version = Some("archive-0123456789ab".into());
        })
        .unwrap();
        for only in [None, Some("local-rime-wubi86")] {
            let updates = crate::packages::check_scheme_updates(core, only)
                .await
                .unwrap();
            let update = updates
                .iter()
                .find(|update| update.scheme_key == "local-rime-wubi86");
            assert!(update.is_some_and(|update| update.has_update), "{only:?}");
        }
        let (path, model) =
            crate::grammar_models::download_spec_model(core, &root, spec, &mut cancel)
                .await
                .unwrap();
        assert_eq!((model.version.as_str(), model.size), ("m1", 5));
        assert_eq!(std::fs::read(&path).unwrap(), b"model");

        // Without a connection the last release stays visible, but it cannot be installed.
        let release = crate::scheme::fetch_latest_release(core).await.unwrap();
        assert_eq!(release.version, "v1.4.8");
        forget_manifests().await;
        cdn.set(&format!("/{SCHEMES_MANIFEST_PATH}"), 502, "");
        assert_eq!(
            crate::scheme::fetch_latest_release(core)
                .await
                .unwrap()
                .version,
            "v1.4.8"
        );
        crate::packages::check_scheme_updates(core, Some("keytao"))
            .await
            .unwrap_err();
        crate::download::download_to_temp(core, release.download_url)
            .await
            .unwrap_err();
    })
    .await;
    assert_only_the_cdn_was_contacted();
}

#[tokio::test]
#[ignore = "downloads about 12 MB from the public CDN"]
async fn the_public_cdn_serves_the_built_in_content() {
    let _operations = addon_operations();
    let dir = tempfile::tempdir().unwrap();
    let host = AddonHost::new(dir.path());
    let core = &*host.core;
    let root = dir.path().join("rime");
    std::fs::create_dir_all(&root).unwrap();
    with_test_cdn_base(DEFAULT_CDN_BASE_URL, async {
        for key in crate::scheme::BUILTIN_SCHEMES {
            crate::packages::check_scheme_updates(core, Some(key))
                .await
                .unwrap_or_else(|error| panic!("{key}: {error}"));
        }
        for id in ADDONS {
            crate::packages::latest_addon_version(id, "").await.unwrap();
        }
        for key in ["keytao", "keydo", "local-rime-wubi86"] {
            crate::packages::download_scheme_package(core, key, &root)
                .await
                .unwrap_or_else(|error| panic!("{key}: {error}"));
            let updates = crate::packages::check_scheme_updates(core, Some(key));
            assert!(!updates.await.unwrap()[0].has_update, "{key}");
        }
        crate::rime_lssp::reinstall_store_only(core, &root)
            .await
            .unwrap();
        let spec = crate::grammar_models::downloadable_spec("metasequoia-4m").unwrap();
        let mut cancel = core.download_cancel.subscribe();
        crate::grammar_models::download_spec_model(core, &root, spec, &mut cancel)
            .await
            .unwrap();
        assert!(!app_release_index().await.unwrap().releases.is_empty());
        let manifest = schemes_manifest().await.unwrap();
        for lang in keytao_core::tinyasr::LANGUAGES {
            let id = format!("tinyasr-{}", lang.pack);
            assert!(extract_packed_speech_model(&manifest, &id, "tinyasr-pack-1").is_some(), "{id}");
        }
        speech_model_package("sensevoice-small", "sensevoice-small-1")
            .await
            .unwrap()
            .unwrap();
    })
    .await;
    let hosts = CONTACTED_HOSTS
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    assert!(!hosts.is_empty() && hosts.iter().all(|host| host == "dl.keytao.rea.ink"));
}

#[tokio::test]
async fn an_add_on_dependency_comes_from_the_mirrors_of_the_manifest() {
    let _serial = addon_operations();
    let dir = tempfile::tempdir().unwrap();
    let host = AddonHost::new(dir.path());
    let cdn = TestCdn::start().await;
    let mut manifest = full_manifest(|name| cdn.file(name, b"content"));
    with_test_cdn_base(&cdn.base, async {
        cdn.manifest(manifest.clone());
        let error = crate::rime_lssp::reinstall_store_only(&host.core, dir.path()).await.unwrap_err();
        assert_eq!(error, MISSING_ENTRY);
        manifest["mirrors"] = json!({
            "https://github.com/amzxyz/rime-wanxiang/releases/download/v17.0.0/rime-wanxiang-base.zip":
                cdn.file("wanxiang-17.zip", b"wanxiang"),
            "https://codeload.github.com/rime/rime-stroke/zip/refs/heads/master":
                cdn.file("stroke.zip", b"stroke"),
        });
        cdn.manifest(manifest);
        cdn.requests();
        crate::rime_lssp::reinstall_store_only(&host.core, dir.path()).await.unwrap_err();
        assert!(cdn.requests().ends_with(&["/wanxiang-17.zip".into(), "/stroke.zip".into()]));
    })
    .await;
    assert_only_the_cdn_was_contacted();
}

#[tokio::test]
async fn calls_that_wait_for_a_failed_manifest_share_the_failure() {
    let cdn = TestCdn::start().await;
    cdn.set(&format!("/{SCHEMES_MANIFEST_PATH}"), 502, "");
    with_test_cdn_base(&cdn.base, async {
        let calls = ADDONS
            .iter()
            .map(|id| crate::packages::latest_addon_version(id, ""));
        let results = futures_util::future::join_all(calls).await;
        assert!(results.iter().all(Result::is_err));
        assert_eq!(cdn.requests().len(), 1);
        cdn.manifest(full_manifest(|name| cdn.file(name, b"content")));
        assert_eq!(
            crate::packages::latest_addon_version("rime_ice", "")
                .await
                .unwrap(),
            "2026.12.01"
        );
        assert_eq!(cdn.requests().len(), 1);
    })
    .await;
}

#[tokio::test]
async fn built_in_logos_come_from_the_cdn() {
    use crate::packages::package_logos::remote_scheme_logo;
    let dir = tempfile::tempdir().unwrap();
    let host = AddonHost::new(dir.path());
    let cdn = TestCdn::start().await;
    let icon = include_bytes!("../../../packaging/icons/icon.ico");
    with_test_cdn_base(&cdn.base, async {
        cdn.manifest(json!({}));
        let repo = "https://github.com/wzxmer/rime-txjx";
        remote_scheme_logo(&host.core, "txjx", repo, None).await.unwrap_err();
        // These have no icon upstream.
        for key in ["rime_ice", "snow_jiandao", "local-rime-wubi86"] {
            assert_eq!(remote_scheme_logo(&host.core, key, repo, None).await.unwrap(), None);
        }
        cdn.manifest(json!({"mirrors": {
            "https://raw.githubusercontent.com/wzxmer/rime-txjx/HEAD/tian.ico": cdn.file("tian.ico", icon),
        }}));
        forget_manifests().await;
        let logo = remote_scheme_logo(&host.core, "txjx", repo, None).await.unwrap().unwrap();
        assert!(std::path::Path::new(&logo).is_file());
    })
    .await;
    assert_only_the_cdn_was_contacted();
}

#[test]
fn validates_cdn_hosts_and_sha256_digests() {
    assert!(is_valid_cdn_base("https://dl.keytao.rea.ink"));
    assert!(is_valid_cdn_base("http://127.0.0.1:8787"));
    assert!(!is_valid_cdn_base("http://evil.example.com"));
    assert!(!is_valid_cdn_base("https://user:pass@dl.keytao.rea.ink"));

    assert!(is_allowed_cdn_asset_url(
        "https://dl.keytao.rea.ink/releases/app/v2.4.0/app.dmg",
        "https://dl.keytao.rea.ink"
    ));
    for url in [
        "https://attacker.example.com/releases/app/v2.4.0/app.dmg",
        "https://github.com/xkinput/keytao-app/releases/download/v2.4.0/app.dmg",
        "http://dl.keytao.rea.ink/releases/app/v2.4.0/app.dmg",
        "https://user@dl.keytao.rea.ink/releases/app/v2.4.0/app.dmg",
    ] {
        assert!(
            !is_allowed_cdn_asset_url(url, "https://dl.keytao.rea.ink"),
            "{url}"
        );
    }

    assert_eq!(parse_sha256_hex(&"ab".repeat(32)), Some([0xab; 32]));
    assert_eq!(parse_sha256_hex("short"), None);
}

#[tokio::test]
async fn scheme_download_sizes_reads_schemes_addons_wanxiang_and_recommended_git() {
    let cdn = TestCdn::start().await;
    let librime = keytao_core::librime_runtime_version();
    let key = |id| addon_manifest_key(id, librime.as_deref()).unwrap();
    let (kagiroi, jaroomaji) = (key("kagiroi"), key("jaroomaji"));
    cdn.manifest(json!({
        "schemes": {
            "keytao": with(cdn.file("keytao.zip", &[1; 1700]), json!({"version": "v1"})),
            "xmjd": with(cdn.file("xmjd.zip", &[1; 12900]), json!({"version": "v1"})),
            "xmjd-feiding": with(cdn.file("xmjd-feiding.zip", &[1; 12800]), json!({"version": "v1"})),
            "txjx": with(cdn.file("txjx.zip", &[1; 27800]), json!({"version": "v1"})),
            "keydo": with(cdn.file("keydo.zip", &[1; 1000]), json!({"version": "v1"})),
            "snow_jiandao": with(cdn.file("snow.zip", &[1; 26100]), json!({"version": "v1"})),
            "empty": {"version": "v1", "url": "", "size": 0},
        },
        "addons": {
            "wanxiang": {
                "version": "v17",
                "variants": {
                    "base": cdn.file("wanxiang-base.zip", &[2; 26300]),
                    "pro": cdn.file("wanxiang-pro.zip", &[2; 99999]),
                },
            },
            "rime_ice": with(cdn.file("rime_ice.zip", &[3; 16100]), json!({"version": "2026"})),
            "rime_mint": with(cdn.file("rime_mint.zip", &[3; 24900]), json!({"version": "2026"})),
            "rime_frost": with(cdn.file("rime_frost.zip", &[3; 44300]), json!({"version": "2026"})),
            // Tables of another librime version are not what this App would download.
            "kagiroi@0.1": with(cdn.file("old.zip", &[3; 99]), json!({"version": "2025"})),
            (kagiroi): with(cdn.file("kagiroi.zip", &[3; 52000]), json!({"version": "2026"})),
            (jaroomaji): with(cdn.file("jaroomaji.zip", &[3; 27000]), json!({"version": "2026"})),
            "bopomofo": with(cdn.file("bopomofo.zip", &[3; 700]), json!({"version": "2026"})),
        },
        "git": {
            "https://github.com/rime/rime-double-pinyin": with(cdn.file("flypy.zip", &[4; 2400]), json!({"version": "abc"})),
        },
    }));
    with_test_cdn_base(&cdn.base, async {
        let sizes = scheme_download_sizes().await.unwrap();
        assert_eq!(sizes.get("keytao").copied(), Some(1700));
        assert_eq!(sizes.get("xmjd").copied(), Some(12900));
        assert_eq!(sizes.get("xmjd-feiding").copied(), Some(12800));
        assert_eq!(sizes.get("txjx").copied(), Some(27800));
        assert_eq!(sizes.get("keydo").copied(), Some(1000));
        assert_eq!(sizes.get("snow_jiandao").copied(), Some(26100));
        assert_eq!(sizes.get("wanxiang").copied(), Some(26300));
        assert_eq!(sizes.get("rime_ice").copied(), Some(16100));
        assert_eq!(sizes.get("rime_mint").copied(), Some(24900));
        assert_eq!(sizes.get("rime_frost").copied(), Some(44300));
        assert_eq!(sizes.get("kagiroi").copied(), Some(52000));
        assert_eq!(sizes.get("jaroomaji").copied(), Some(27000));
        assert_eq!(sizes.get("bopomofo").copied(), Some(700));
        assert_eq!(sizes.get("local-rime-flypy").copied(), Some(2400));
        assert!(!sizes.contains_key("empty"));
    })
    .await;
}

#[test]
fn an_unreadable_entry_does_not_take_the_manifest_with_it() {
    let manifest: SchemesManifest = serde_json::from_value(json!({
        "schemes": {"keytao": {"version": "v1"}, "bad": {"version": 1}},
        "addons": {
            "wanxiang": {"version": ["new"]},
            "bopomofo": {"version": "2", "license": "LGPL-3.0-only"},
            "bad": "text",
        },
        "models": {"tinyasr-zh": {"version": "3", "license": {"key": "LICENSE"}}, "bad": {"size": "1"}},
        "mirrors": {"https://example.test/a.zip": {"url": "u", "size": 1}, "bad": null},
    }))
    .unwrap();
    assert_eq!(manifest.schemes.keys().collect::<Vec<_>>(), ["keytao"]);
    assert!(manifest.addons.wanxiang.is_none());
    assert_eq!(manifest.addons.entries.keys().collect::<Vec<_>>(), ["bopomofo"]);
    assert_eq!(manifest.models.keys().collect::<Vec<_>>(), ["tinyasr-zh"]);
    assert_eq!(manifest.mirrors.keys().collect::<Vec<_>>(), ["https://example.test/a.zip"]);

    let index: AppReleaseIndex = serde_json::from_value(json!({
        "releases": [{"tag": "v5", "assets": "none"}, {"tag": "v4", "notes": "n"}]
    }))
    .unwrap();
    assert_eq!(index.releases.len(), 1);
    assert_eq!(index.releases[0].tag, "v4");
}
