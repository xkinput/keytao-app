use super::*;
use std::{
    fs,
    io::{Cursor, Write},
    path::PathBuf,
    sync::MutexGuard,
};
use zip::{ZipWriter, write::SimpleFileOptions};

#[cfg(target_os = "macos")]
#[path = "../../keytao-core/tests/support/smoke_fixture.rs"]
mod smoke_fixture;

struct TestRoot {
    dir: tempfile::TempDir,
    _serial: MutexGuard<'static, ()>,
}

impl TestRoot {
    fn new() -> Self {
        let serial = crate::wanxiang::TEST_SERIAL
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        Self {
            dir: tempfile::tempdir().unwrap(),
            _serial: serial,
        }
    }
    fn path(&self) -> &Path {
        self.dir.path()
    }
}

fn package(version: &str) -> RemotePackage {
    RemotePackage {
        version: version.into(),
        source: format!("https://github.com/iDvel/rime-ice/tree/{version}"),
        file: Default::default(),
    }
}

fn archive_at(path: &Path, extra: &[(&str, &str)]) {
    let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
    let entries = [
        (
            "rime_ice.schema.yaml",
            "schema:\n  schema_id: rime_ice\nengine:\n  processors:\n    - lua_processor@*select_character\n  translators:\n    - lua_translator@*date_translator\n  filters:\n    - lua_filter@*reduce_english_filter\n    - lua_filter@*search@radical_pinyin\nemoji:\n  opencc_config: emoji.json\ncustom_phrase:\n  user_dict: custom_phrase\ncn_en:\n  user_dict: en_dicts/cn_en\npunctuator:\n  full_shape:\n    __include: default:/punctuator/full_shape\n",
        ),
        (
            "rime_ice.dict.yaml",
            "---\nname: rime_ice\nimport_tables:\n  - cn_dicts/base\n  - cn_dicts/tencent # optional\n  # - cn_dicts/41448\n...\n",
        ),
        ("melt_eng.schema.yaml", "schema:\n  schema_id: melt_eng\n"),
        (
            "melt_eng.dict.yaml",
            "---\nname: melt_eng\nimport_tables:\n  - en_dicts/en\n...\n",
        ),
        (
            "radical_pinyin.schema.yaml",
            "schema:\n  schema_id: radical_pinyin\n",
        ),
        (
            "radical_pinyin.dict.yaml",
            "---\nname: radical_pinyin\n...\n",
        ),
        ("symbols_v.yaml", "symbols: {}\n"),
        ("custom_phrase.txt", "fixture\tfix\t1\n"),
        (
            "opencc/emoji.json",
            "{\"dict\": {\"file\": \"emoji.txt\"}, \"others\": {\"file\": \"others.txt\"}}",
        ),
        ("opencc/emoji.txt", "fixture emoji"),
        ("opencc/others.txt", "fixture others"),
        ("LICENSE", "GPL-3.0-only fixture"),
        (
            "lua/date_translator.lua",
            "local _ = require(\"convert_ar_num_to_zh\")\nreturn function() end",
        ),
        ("lua/convert_ar_num_to_zh.lua", "return {}"),
        ("lua/select_character.lua", "return function() return 2 end"),
        ("lua/reduce_english_filter.lua", "return function(input) for cand in input:iter() do yield(cand) end end"),
        ("lua/search.lua", "return function(input) for cand in input:iter() do yield(cand) end end"),
        ("lua/lunar.lua", "return ReverseDb('lua/lunar.db')"),
        ("lua/lunar.db", "fixture database"),
        (
            "lua/cold_word_drop/processor.lua",
            "require(\"cold_word_drop.string\")\nlocal ok, words = pcall(require, \"cold_word_drop/drop_words\")\nreturn 'lua/cold_word_drop/drop_words.lua'",
        ),
        ("lua/cold_word_drop/string.lua", "return {}"),
        ("lua/cold_word_drop/drop_words.lua", "return {}"),
        ("cn_dicts/base.dict.yaml", "base dictionary"),
        ("cn_dicts/tencent.dict.yaml", "large optional dictionary"),
        ("cn_dicts/41448.dict.yaml", "optional dictionary"),
        ("en_dicts/en.dict.yaml", "english dictionary"),
        ("en_dicts/cn_en.txt", "fixture\tfix\t1\n"),
        (
            "default.yaml",
            "schema_list:\n  - schema: rime_ice\n  - schema: double_pinyin_flypy\nmenu:\n  page_size: 9\n",
        ),
        ("squirrel.yaml", "forbidden host settings"),
        ("weasel.yaml", "forbidden host settings"),
        (
            "double_pinyin_flypy.schema.yaml",
            "schema:\n  schema_id: double_pinyin_flypy\n  name: 小鹤双拼\n",
        ),
    ];
    for (name, content) in entries.into_iter().chain(extra.iter().copied()) {
        zip.start_file(name, SimpleFileOptions::default()).unwrap();
        zip.write_all(content.as_bytes()).unwrap();
    }
    fs::write(path, zip.finish().unwrap().into_inner()).unwrap();
}

fn stage(receipt: &InstallReceipt, package: &RemotePackage) -> Vec<InstalledFile> {
    let archive = receipt.work.join("fixture.zip");
    archive_at(&archive, &[]);
    extract(&archive, &receipt.work.join("files"), package).unwrap()
}

#[test]
fn staged_sources_keep_generic_rime_layout_and_skip_host_files() {
    let root = TestRoot::new();
    let receipt = InstallReceipt::new(root.path()).unwrap();
    stage(&receipt, &package("2026.06.30"));
    let files = receipt.work.join("files");
    let schema = fs::read_to_string(files.join("rime_ice.schema.yaml")).unwrap();
    for expected in [
        "lua_translator@*date_translator",
        "lua_processor@*select_character",
        "lua_filter@*reduce_english_filter",
        "lua_filter@*search@radical_pinyin",
        "opencc_config: emoji.json",
        "user_dict: custom_phrase",
        "en_dicts/cn_en",
    ] {
        assert!(schema.contains(expected), "{expected}");
    }
    assert!(
        fs::read_to_string(files.join("rime_ice.dict.yaml"))
            .unwrap()
            .contains("  - cn_dicts/base")
    );
    assert!(files.join("double_pinyin_flypy.schema.yaml").is_file());
    assert!(files.join("cn_dicts/tencent.dict.yaml").is_file());
    assert!(files.join("cn_dicts/41448.dict.yaml").is_file());
    for excluded in ["squirrel.yaml", "weasel.yaml"] {
        assert!(!files.join(excluded).exists(), "{excluded}");
    }
    for (name, expected) in [
        (
            "lua/date_translator.lua",
            "require(\"convert_ar_num_to_zh\")",
        ),
        ("lua/lunar.lua", "lua/lunar.db"),
        (
            "lua/cold_word_drop/processor.lua",
            "cold_word_drop.string",
        ),
        (
            "lua/cold_word_drop/processor.lua",
            "cold_word_drop/drop_words",
        ),
        ("opencc/emoji.json", "emoji.txt"),
        (NOTICE, "GPL-3.0-only"),
    ] {
        assert!(
            fs::read_to_string(files.join(name))
                .unwrap()
                .contains(expected),
            "{name}: {expected}"
        );
    }
}

#[cfg(target_os = "macos")]
#[tokio::test]
async fn standalone_rime_ice_installs_deploys_and_uninstalls_without_a_main_scheme() {
    use crate::scheme_host::tests::AddonHost;
    use std::sync::atomic::Ordering;
    let root = TestRoot::new();
    let host = AddonHost::new(root.path());
    smoke_fixture::write(&host.core.env().resource_dir.join("rime-data")).unwrap();
    fs::write(
        host.core.env().resource_dir.join("rime-data/default.yaml"),
        include_str!("addon-default.yaml"),
    )
    .unwrap();
    let runtime = root.path().join("runtime").join(SCHEMA_ID);
    let status = manage_rime_ice_with(&host.core, true, &host, |mut receipt| async move {
        let package = package("2026.06.30");
        let files = stage(&receipt, &package);
        ADDON.commit_files(&mut receipt, files, &package, "a".repeat(64))?;
        Ok(receipt)
    })
    .await
    .unwrap();
    assert!(status.installed && !status.deployed);
    assert_eq!(host.deploys.load(Ordering::SeqCst), 0);
    crate::package_schemas::set_package_schemas(
        &host.core,
        SCHEMA_ID,
        &[SCHEMA_ID.into(), "double_pinyin_flypy".into()],
    )
    .unwrap();
    host.deploy_package(SCHEMA_ID).await.unwrap();
    keytao_core::isolated_deploy::switch_ready_package_in_store(
        root.path(),
        &host.core.env().resource_dir.join("rime-data"),
        Some(&host.core.env().data_dir),
        SCHEMA_ID,
        None,
    )
    .unwrap();
    let status = rime_ice_status(&host.core, root.path()).unwrap();
    assert!(status.installed && status.deployed);
    let uses = || {
        let bytes = fs::read(root.path().join(".keytao-library-usage.json")).unwrap();
        serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()["schemes"][SCHEMA_ID].as_u64().unwrap()
    };
    assert_eq!(uses(), 1);
    keytao_core::write_current_schema(&runtime, SCHEMA_ID).unwrap();
    assert_eq!(uses(), 1);
    keytao_core::write_current_schema(&runtime, "double_pinyin_flypy").unwrap();
    assert_eq!(uses(), 2);
    keytao_core::write_current_schema(root.path(), SCHEMA_ID).unwrap();
    assert_eq!(uses(), 3);
    assert_eq!(host.deploys.load(Ordering::SeqCst), 1);
    assert_eq!(
        crate::scheme_files::parse_schema_list(
            &fs::read_to_string(runtime.join("default.custom.yaml")).unwrap()
        ),
        [SCHEMA_ID, "double_pinyin_flypy"]
    );
    assert_eq!(
        keytao_core::deployed_schema_id_from_dir(root.path()).as_deref(),
        Some(SCHEMA_ID)
    );
    assert!(!root.path().join("default.custom.yaml").exists());
    assert!(!root.path().join(MANIFEST).exists());
    let status = manage_rime_ice_with(&host.core, true, &host, |mut receipt| async move {
        let package = package("2026.07.01");
        let files = stage(&receipt, &package);
        ADDON.commit_files(&mut receipt, files, &package, "a".repeat(64))?;
        Ok(receipt)
    })
    .await
    .unwrap();
    assert_eq!(status.version, "2026.07.01");
    assert!(!status.deployed);
    assert_eq!(host.deploys.load(Ordering::SeqCst), 1);
    crate::package_schemas::set_package_schemas(
        &host.core,
        SCHEMA_ID,
        &[SCHEMA_ID.into(), "double_pinyin_flypy".into()],
    )
    .unwrap();
    host.deploy_package(SCHEMA_ID).await.unwrap();
    assert!(rime_ice_status(&host.core, root.path()).unwrap().deployed);
    fs::write(runtime.join("rime_ice.user.dict.yaml"), "private dictionary").unwrap();
    fs::write(runtime.join("rime_ice.userdb"), "learned").unwrap();
    let status = manage_rime_ice(&host.core, false, &host).await.unwrap();
    assert!(!status.installed && !status.deployed);
    assert_eq!(host.deploys.load(Ordering::SeqCst), 3);
    assert!(!runtime.exists());
    let archive = root.path().join("migrations/uninstalled/rime_ice");
    assert_eq!(
        fs::read_to_string(archive.join("rime_ice.user.dict.yaml")).unwrap(),
        "private dictionary"
    );
    assert_eq!(
        fs::read_to_string(archive.join("rime_ice.userdb")).unwrap(),
        "learned"
    );
    assert!(crate::addon_store::public_files(&host.core, SCHEMA_ID).is_err());
    assert!(keytao_core::ReloadStamp::path(root.path()).is_file());
    assert_eq!(keytao_core::RuntimeDirs::active_package_key(root.path()).as_deref(), Some("builtin/keytao"));
    assert!(!root.path().join("default.yaml").exists());
}

#[test]
fn unsafe_archive_paths_and_expansion_limit_leave_live_sources_untouched() {
    let root = TestRoot::new();
    for unsafe_name in [
        "../escape.txt",
        "lua/../escape.lua",
        "lua/CON.lua",
        "lua/evil.lua:stream",
    ] {
        let archive = root.path().join("invalid.zip");
        archive_at(&archive, &[(unsafe_name, "unsafe")]);
        assert!(extract(&archive, &root.path().join("stage"), &package("2026.06.30")).is_err());
    }
    let archive = root.path().join("limit.zip");
    archive_at(&archive, &[]);
    assert!(
        crate::generic_rime::extract_archive(
            &archive,
            &root.path().join("small"),
            Some(SCHEMA_ID),
            1
        )
        .is_err()
    );
    assert!(!root.path().join("rime_ice.schema.yaml").exists());
}

#[test]
#[ignore = "requires the official local archive and a local librime SDK"]
fn official_package_deploys_and_inputs_with_namespaced_lua() {
    let archive = PathBuf::from(std::env::var("KEYTAO_RIME_ICE_SMOKE_ARCHIVE").unwrap());
    let shared = std::env::var("KEYTAO_RIME_ICE_SMOKE_SHARED").unwrap();
    let root = TestRoot::new();
    let mut receipt = InstallReceipt::new(root.path()).unwrap();
    let package = package("2026.06.30");
    let files = extract(&archive, &receipt.work.join("files"), &package).unwrap();
    receipt.install_flat(&files);
    receipt.finish().unwrap();
    fs::write(
        root.path().join("default.custom.yaml"),
        "patch:\n  schema_list:\n    - schema: rime_ice\n",
    )
    .unwrap();
    fs::write(
        root.path().join(keytao_core::ACTIVE_SCHEME_MANIFEST),
        serde_json::to_vec(
            &serde_json::json!({"root":root.path().canonicalize().unwrap(),
            "scheme_key":"local-rime-ice-smoke", "manifest":{"rime_ice.schema.yaml":
                crate::wanxiang::fingerprint(&root.path().join("rime_ice.schema.yaml")).unwrap().0}}),
        )
        .unwrap(),
    )
    .unwrap();
    fs::write(
        root.path().join("rime_ice.custom.yaml"),
        "patch:\n  date_translator/date: keytaodate\n",
    )
    .unwrap();
    let runtime = keytao_core::ImeRuntime::with_dirs(root.path(), shared);
    runtime.init().unwrap();
    let session = runtime.create_session().unwrap();
    session.select_schema(SCHEMA_ID).unwrap();
    for (input, expected) in [("nihao", "你好"), ("zhongguo", "中国"), ("wanan", "晚安")] {
        session.clear_composition();
        let mut state = session.state();
        for key in input.chars() {
            state = session.process_key_result(key as u32, 0).unwrap().state;
        }
        assert!(
            state
                .candidates
                .iter()
                .any(|candidate| candidate.text == expected),
            "{input}: {:?}",
            state.candidates
        );
    }
    session.clear_composition();
    let mut state = session.state();
    for key in "keytaodate".chars() {
        state = session.process_key_result(key as u32, 0).unwrap().state;
    }
    assert!(
        state.candidates.iter().any(|candidate| {
            let bytes = candidate.text.as_bytes();
            bytes.len() == 10
                && bytes[4] == b'-'
                && bytes[7] == b'-'
                && bytes
                    .iter()
                    .enumerate()
                    .all(|(index, byte)| matches!(index, 4 | 7) || byte.is_ascii_digit())
        }),
        "custom date trigger must retain its namespace: {:?}",
        state.candidates
    );
    session.clear_composition();
    let mut state = session.state();
    for key in "uuid".chars() {
        state = session.process_key_result(key as u32, 0).unwrap().state;
    }
    assert!(state.candidates.iter().any(|candidate| candidate.text.len() == 36
        && candidate.text.matches('-').count() == 4), "UUID Lua translator: {:?}", state.candidates);
    assert!(root.path().join("build/rime_ice.table.bin").is_file());
    if let Ok(logs) = fs::read_dir(root.path().join("log")) {
        for log in logs {
            let path = log.unwrap().path();
            if let Ok(content) = fs::read_to_string(&path) {
                assert!(
                    !content.contains("lua_gears.cc"),
                    "Lua runtime error in {}: {content}",
                    path.display()
                );
            }
        }
    }
    println!("rime_ice_smoke_root={}", root.dir.keep().display());
}
