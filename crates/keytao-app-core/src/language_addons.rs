//! Downloadable Japanese (`kagiroi`, `jaroomaji`) and Bopomofo (`bopomofo`) scheme packages.

use crate::{
    Core, CoreError,
    downloaded_addon::Addon,
    generic_rime::{self, DEFAULT_MAX_EXPANDED_BYTES},
    scheme_host::SchemeHost,
    wanxiang::{InstalledFile, RemotePackage, Status},
};
use serde::Serialize;
use std::{path::Path, sync::Arc};

pub const KAGIROI_ID: &str = "kagiroi";
pub const JAROOMAJI_ID: &str = "jaroomaji";
pub const BOPOMOFO_ID: &str = "bopomofo";

const KAGIROI_REQUIRED: &[&str] = &[
    "kagiroi.schema.yaml",
    "kagiroi_flick.schema.yaml",
    "build/kagiroi.table.bin",
    "build/kagiroi_matrix.reverse.bin",
];
const JAROOMAJI_REQUIRED: &[&str] = &[
    "jaroomaji.schema.yaml",
    "jaroomaji.custom.yaml",
    "build/jaroomaji.table.bin",
];
const BOPOMOFO_REQUIRED: &[&str] = &[
    "bopomofo.schema.yaml",
    "bopomofo_tw.schema.yaml",
    "terra_pinyin.schema.yaml",
    "terra_pinyin.dict.yaml",
];

/// Shared base config files that these packages must never ship because they
/// shadow KeyTao's bundled `rime-data` and break deployment.
fn is_forbidden_shared_file(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        "default.yaml" | "key_bindings.yaml" | "punctuation.yaml" | "symbols.yaml"
    )
}

fn kagiroi_installable(name: &str) -> bool {
    if !generic_rime::is_installable_path(name) || is_forbidden_shared_file(name) {
        return false;
    }
    let lower = name.to_ascii_lowercase();
    if lower == "rime.lua" {
        return false;
    }
    if lower.starts_with("lua/") && !lower.starts_with("lua/kagiroi/") {
        return false;
    }
    if lower.starts_with("opencc/") && !lower.starts_with("opencc/kagiroi_") {
        return false;
    }
    true
}

fn standard_language_installable(name: &str) -> bool {
    generic_rime::is_installable_path(name) && !is_forbidden_shared_file(name)
}

pub(crate) static KAGIROI: Addon = Addon {
    id: KAGIROI_ID,
    dictionary: KAGIROI_ID,
    name: "カギロイ",
    manifest: ".keytao-kagiroi.json",
    required: KAGIROI_REQUIRED,
    extra_archives: &[],
    installable: kagiroi_installable,
    extract: extract_kagiroi,
};

pub(crate) static JAROOMAJI: Addon = Addon {
    id: JAROOMAJI_ID,
    dictionary: JAROOMAJI_ID,
    name: "日本語ローマ字",
    manifest: ".keytao-jaroomaji.json",
    required: JAROOMAJI_REQUIRED,
    extra_archives: &[],
    installable: standard_language_installable,
    extract: extract_jaroomaji,
};

pub(crate) static BOPOMOFO: Addon = Addon {
    id: BOPOMOFO_ID,
    dictionary: "terra_pinyin",
    name: "注音",
    manifest: ".keytao-bopomofo.json",
    required: BOPOMOFO_REQUIRED,
    extra_archives: &[],
    installable: standard_language_installable,
    extract: extract_bopomofo,
};

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AddonCatalogInfo {
    pub id: String,
    pub name: String,
    pub version: String,
    pub size: Option<u64>,
    pub source: String,
    pub license: String,
    pub license_note: String,
}

fn default_license_info(id: &str) -> Option<(&'static str, &'static str, &'static str)> {
    match id {
        KAGIROI_ID => Some((
            KAGIROI.name,
            "GPL-3.0-only",
            "GPL-3.0-only; Mozc dictionary data under BSD-3-Clause",
        )),
        JAROOMAJI_ID => Some((
            JAROOMAJI.name,
            "Apache-2.0",
            "Apache-2.0; Mozc dictionary under BSD-3-Clause; JMdict / KANJIDIC2 under CC BY-SA 4.0",
        )),
        BOPOMOFO_ID => Some((
            BOPOMOFO.name,
            "LGPL-3.0-only",
            "LGPL-3.0-only (rime-bopomofo + rime-terra-pinyin)",
        )),
        _ => None,
    }
}

pub async fn addon_catalog_info(id: &str) -> Result<AddonCatalogInfo, String> {
    let (name, fallback_license, fallback_note) =
        default_license_info(id).ok_or_else(|| format!("未知语言方案包：{id}"))?;
    let entry = crate::cdn::addon_entry(id).await?;
    Ok(AddonCatalogInfo {
        id: id.into(),
        name: name.into(),
        version: entry.version,
        size: entry.file.size,
        source: entry.source,
        license: entry
            .license
            .filter(|v| !v.trim().is_empty())
            .unwrap_or_else(|| fallback_license.into()),
        license_note: entry
            .license_note
            .filter(|v| !v.trim().is_empty())
            .unwrap_or_else(|| fallback_note.into()),
    })
}

fn retain_allowed_files(
    stage: &Path,
    files: &mut Vec<InstalledFile>,
    id: &str,
    allowed: fn(&str) -> bool,
) -> Result<(), String> {
    let mut kept = Vec::with_capacity(files.len());
    for file in std::mem::take(files) {
        if allowed(&file.path) {
            kept.push(file);
        } else {
            generic_rime::log_skipped_file(id, &file.path, "isolated_forbidden");
            let path = crate::wanxiang::safe_target(stage, &file.path)?;
            let _ = std::fs::remove_file(path);
        }
    }
    *files = kept;
    Ok(())
}

fn ensure_required(files: &[InstalledFile], required: &[&str], name: &str) -> Result<(), String> {
    for req in required {
        if !files.iter().any(|f| f.path.eq_ignore_ascii_case(req)) {
            return Err(format!("{name}发布包缺少必要文件：{req}"));
        }
    }
    Ok(())
}

fn extract_kagiroi(
    archive: &Path,
    stage: &Path,
    package: &RemotePackage,
) -> Result<Vec<InstalledFile>, String> {
    let mut files = generic_rime::extract_archive_prebuilt(
        archive,
        stage,
        Some(KAGIROI_ID),
        DEFAULT_MAX_EXPANDED_BYTES,
    )?;
    retain_allowed_files(stage, &mut files, KAGIROI_ID, kagiroi_installable)?;
    ensure_required(&files, KAGIROI_REQUIRED, KAGIROI.name)?;
    let notice = format!(
        "Kagiroi / {} {}\nLicense: GPL-3.0-only\n\
         Dictionaries: Mozc (BSD-3-Clause)\n\
         Source: {}\n\
         Upstream: https://github.com/rimeinn/rime-kagiroi\n\
         Downloaded at runtime into its own isolated Rime directory; not bundled with KeyTao.\n\
         User customizations and learned dictionaries are preserved during uninstall.\n",
        KAGIROI.name, package.version, package.source
    );
    generic_rime::append_notice(stage, &mut files, "kagiroi-NOTICE.txt", &notice)?;
    Ok(files)
}

fn extract_jaroomaji(
    archive: &Path,
    stage: &Path,
    package: &RemotePackage,
) -> Result<Vec<InstalledFile>, String> {
    let mut files = generic_rime::extract_archive_prebuilt(
        archive,
        stage,
        Some(JAROOMAJI_ID),
        DEFAULT_MAX_EXPANDED_BYTES,
    )?;
    retain_allowed_files(stage, &mut files, JAROOMAJI_ID, standard_language_installable)?;
    ensure_required(&files, JAROOMAJI_REQUIRED, JAROOMAJI.name)?;
    let notice = format!(
        "Jaroomaji / {} {}\nLicense: Apache-2.0\n\
         Dictionaries: Mozc (BSD-3-Clause); JMdict / KANJIDIC2 (CC BY-SA 4.0)\n\
         Source: {}\n\
         Upstream: https://github.com/lazyfoxchan/rime-jaroomaji\n\
         Downloaded at runtime into its own isolated Rime directory; not bundled with KeyTao.\n\
         User customizations and learned dictionaries are preserved during uninstall.\n",
        JAROOMAJI.name, package.version, package.source
    );
    generic_rime::append_notice(stage, &mut files, "jaroomaji-NOTICE.txt", &notice)?;
    Ok(files)
}

fn extract_bopomofo(
    archive: &Path,
    stage: &Path,
    package: &RemotePackage,
) -> Result<Vec<InstalledFile>, String> {
    let mut files = generic_rime::extract_archive(
        archive,
        stage,
        Some(BOPOMOFO_ID),
        DEFAULT_MAX_EXPANDED_BYTES,
    )?;
    retain_allowed_files(stage, &mut files, BOPOMOFO_ID, standard_language_installable)?;
    ensure_required(&files, BOPOMOFO_REQUIRED, BOPOMOFO.name)?;
    let notice = format!(
        "Bopomofo / {} {}\nLicense: LGPL-3.0-only\n\
         Source: {}\n\
         Upstream: https://github.com/rime/rime-bopomofo & https://github.com/rime/rime-terra-pinyin\n\
         Downloaded at runtime into its own isolated Rime directory; not bundled with KeyTao.\n\
         User customizations and learned dictionaries are preserved during uninstall.\n",
        BOPOMOFO.name, package.version, package.source
    );
    generic_rime::append_notice(stage, &mut files, "bopomofo-NOTICE.txt", &notice)?;
    Ok(files)
}

pub fn kagiroi_status(core: &Core, root: &Path) -> Result<Status, CoreError> {
    KAGIROI.status(core, root)
}

pub async fn manage_kagiroi(
    core: &Arc<Core>,
    installed: bool,
    host: &impl SchemeHost,
) -> Result<Status, CoreError> {
    KAGIROI
        .manage_interactive(core, installed, host, |receipt| {
            KAGIROI.install_reporting(
                core.clone(),
                "kagiroi-download",
                receipt,
                crate::cdn::addon_package(KAGIROI_ID),
            )
        })
        .await
}

pub(crate) async fn reinstall_kagiroi_store_only(core: &Core, root: &Path) -> Result<(), String> {
    KAGIROI
        .reinstall_store_only(core, root, crate::cdn::addon_package(KAGIROI_ID))
        .await
}

pub fn jaroomaji_status(core: &Core, root: &Path) -> Result<Status, CoreError> {
    JAROOMAJI.status(core, root)
}

pub async fn manage_jaroomaji(
    core: &Arc<Core>,
    installed: bool,
    host: &impl SchemeHost,
) -> Result<Status, CoreError> {
    JAROOMAJI
        .manage_interactive(core, installed, host, |receipt| {
            JAROOMAJI.install_reporting(
                core.clone(),
                "jaroomaji-download",
                receipt,
                crate::cdn::addon_package(JAROOMAJI_ID),
            )
        })
        .await
}

pub(crate) async fn reinstall_jaroomaji_store_only(core: &Core, root: &Path) -> Result<(), String> {
    JAROOMAJI
        .reinstall_store_only(core, root, crate::cdn::addon_package(JAROOMAJI_ID))
        .await
}

pub fn bopomofo_status(core: &Core, root: &Path) -> Result<Status, CoreError> {
    BOPOMOFO.status(core, root)
}

pub async fn manage_bopomofo(
    core: &Arc<Core>,
    installed: bool,
    host: &impl SchemeHost,
) -> Result<Status, CoreError> {
    BOPOMOFO
        .manage_interactive(core, installed, host, |receipt| {
            BOPOMOFO.install_reporting(
                core.clone(),
                "bopomofo-download",
                receipt,
                crate::cdn::addon_package(BOPOMOFO_ID),
            )
        })
        .await
}

pub(crate) async fn reinstall_bopomofo_store_only(core: &Core, root: &Path) -> Result<(), String> {
    BOPOMOFO
        .reinstall_store_only(core, root, crate::cdn::addon_package(BOPOMOFO_ID))
        .await
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        AppEnv, CoreEvent, EventSink, Platform,
        addon_store::AddonStore,
        cdn::{tests::TestCdn, with_test_cdn_base},
        events::InstallProgress,
        packages::latest_addon_version,
        scheme_host::{SchemeHost, tests::AddonHost},
        wanxiang::{self, InstallReceipt},
    };
    use std::{
        fs,
        io::{Cursor, Write},
        path::PathBuf,
        sync::{Arc, Mutex},
    };
    use zip::{ZipWriter, write::SimpleFileOptions};

    #[derive(Default)]
    struct RecordingSink {
        progress: Mutex<Vec<InstallProgress>>,
    }

    impl EventSink for RecordingSink {
        fn emit(&self, event: CoreEvent) {
            if let CoreEvent::InstallProgress(p) = event {
                self.progress.lock().unwrap().push(p);
            }
        }
    }

    struct TestHost {
        inner: AddonHost,
        core: Arc<Core>,
        root: PathBuf,
        shared: PathBuf,
    }

    impl SchemeHost for TestHost {
        fn user_root(&self) -> Result<PathBuf, String> {
            Ok(self.root.clone())
        }

        fn deploy(&self) -> impl std::future::Future<Output = Result<(), String>> + Send {
            async { Ok(()) }
        }

        fn deploy_package(
            &self,
            key: &str,
        ) -> impl std::future::Future<Output = Result<(), String>> + Send {
            let core = self.core.clone();
            let root = self.root.clone();
            let key = key.to_owned();
            async move {
                #[cfg(any(target_os = "linux", target_os = "macos", target_os = "ios"))]
                return crate::deploy::deploy_package(&core, &root, &key).await;
                #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "ios")))]
                Err(format!("No scratch-root deployment backend for {key}"))
            }
        }

        fn switch_package(
            &self,
            _key: &str,
        ) -> impl std::future::Future<Output = Result<(), String>> + Send {
            async { Ok(()) }
        }

        fn write_reload_stamp(&self, root: &Path) -> Result<Option<PathBuf>, String> {
            self.inner.write_reload_stamp(root)
        }

        #[cfg(target_os = "android")]
        fn copy_addon_assets(&self, id: &str) -> Result<(), String> {
            self.inner.copy_addon_assets(id)
        }

        #[cfg(target_os = "windows")]
        fn publish_english_addon(&self) -> Result<(), String> {
            self.inner.publish_english_addon()
        }

        #[cfg(target_os = "windows")]
        fn remove_public_schema(&self, id: &str, files: &[PathBuf]) -> Result<(), String> {
            self.inner.remove_public_schema(id, files)
        }

        #[cfg(target_os = "windows")]
        fn publish_english_settings(&self, enabled: bool) -> Result<(), String> {
            self.inner.publish_english_settings(enabled)
        }

        #[cfg(target_os = "windows")]
        fn publish_wanxiang_sources(&self, files: &[(PathBuf, PathBuf)]) -> Result<(), String> {
            self.inner.publish_wanxiang_sources(files)
        }
    }

    fn build_zip(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut cursor = Cursor::new(Vec::new());
        {
            let mut zip = ZipWriter::new(&mut cursor);
            let opts = SimpleFileOptions::default();
            for (name, content) in entries {
                zip.start_file(*name, opts).unwrap();
                zip.write_all(content).unwrap();
            }
            zip.finish().unwrap();
        }
        cursor.into_inner()
    }

    fn kagiroi_fixture_zip() -> Vec<u8> {
        let minimal_schema = |id: &str| {
            format!(
                "schema:\n  schema_id: {id}\n  name: {id}\n\
                 engine:\n  processors: [speller, selector, express_editor]\n  \
                 segmentors: [abc_segmentor, fallback_segmentor]\n  \
                 translators: [punct_translator]\n"
            )
        };
        build_zip(&[
            ("LICENSE", b"GPL-3.0-only"),
            ("SOURCE.txt", b"Upstream: https://github.com/rimeinn/rime-kagiroi/commit/2bf07dd\n"),
            ("default.yaml", b"config_version: 999\n"),
            ("key_bindings.yaml", b"key_binder: {}\n"),
            ("punctuation.yaml", b"punctuator: {}\n"),
            ("symbols.yaml", b"punctuator: {}\n"),
            ("rime.lua", b"-- must be stripped\n"),
            ("lua/stray.lua", b"-- must be stripped\n"),
            ("opencc/other.json", b"{}\n"),
            ("kagiroi.yaml", b"alphabet: {}\n"),
            ("kagiroi.schema.yaml", minimal_schema("kagiroi").as_bytes()),
            ("kagiroi.custom.yaml", b"patch:\n  menu/page_size: 5\n"),
            ("kagiroi_flick.schema.yaml", minimal_schema("kagiroi_flick").as_bytes()),
            ("kagiroi_flick.custom.yaml", b"patch:\n  recognizer/patterns/uppercase: \"\"\n"),
            ("default.custom.yaml", b"patch:\n  schema_list:\n    - schema: kagiroi\n    - schema: kagiroi_flick\n"),
            ("lua/kagiroi/kagiroi_translator.lua", b"return {}\n"),
            ("lua/kagiroi/kagiroi_flick_speller.lua", b"return {}\n"),
            ("opencc/kagiroi_h2k.json", b"{}\n"),
            ("build/kagiroi.table.bin", b"table-bin"),
            ("build/kagiroi.prism.bin", b"prism-bin"),
            ("build/kagiroi.reverse.bin", b"reverse-bin"),
            ("build/kagiroi_flick.table.bin", b"flick-table-bin"),
            ("build/kagiroi_matrix.reverse.bin", b"matrix-reverse-bin"),
            ("build/kagiroi.schema.yaml", b"must-be-skipped"),
        ])
    }

    fn jaroomaji_fixture_zip() -> Vec<u8> {
        build_zip(&[
            ("LICENSE", b"Apache-2.0"),
            ("SOURCE.txt", b"Upstream: https://github.com/lazyfoxchan/rime-jaroomaji/commit/dd225fb\n"),
            (
                "jaroomaji.schema.yaml",
                b"schema:\n  schema_id: jaroomaji\n  name: jaroomaji\n\
                  switches:\n  - name: ascii_mode\n    reset: 1\n\
                  engine:\n  processors: [speller, selector, express_editor]\n  \
                  segmentors: [abc_segmentor, fallback_segmentor]\n  \
                  translators: [punct_translator]\n",
            ),
            ("jaroomaji.custom.yaml", b"patch:\n  switches/@0/reset: 0\n"),
            ("build/jaroomaji.table.bin", b"jar-table-bin"),
            ("build/jaroomaji.prism.bin", b"jar-prism-bin"),
            ("build/jaroomaji.reverse.bin", b"jar-reverse-bin"),
        ])
    }

    fn bopomofo_fixture_zip() -> Vec<u8> {
        let schema = |id: &str| {
            format!(
                "schema:\n  schema_id: {id}\n  name: {id}\n\
                 engine:\n  processors: [speller, selector, express_editor]\n  \
                 segmentors: [abc_segmentor, fallback_segmentor]\n  \
                 translators: [table_translator]\n\
                 translator:\n  dictionary: terra_pinyin\n  enable_user_dict: false\n"
            )
        };
        build_zip(&[
            ("LICENSE", b"LGPL-3.0-only"),
            ("terra_pinyin-LICENSE", b"LGPL-3.0-only"),
            ("SOURCE.txt", b"Upstream: rime-bopomofo + rime-terra-pinyin\n"),
            ("bopomofo.schema.yaml", schema("bopomofo").as_bytes()),
            ("bopomofo_tw.schema.yaml", schema("bopomofo_tw").as_bytes()),
            ("terra_pinyin.schema.yaml", schema("terra_pinyin").as_bytes()),
            ("terra_pinyin.dict.yaml", b"---\nname: terra_pinyin\nversion: '1'\nuse_preset_vocabulary: false\n...\n\xe4\xbd\xa0\tni3\n"),
            ("zhuyin.yaml", b"zhuyin: {}\n"),
            ("default.custom.yaml", b"patch:\n  schema_list:\n    - schema: bopomofo\n    - schema: bopomofo_tw\n"),
        ])
    }

    fn setup_host(dir: &Path) -> (TestHost, Arc<RecordingSink>) {
        let sink = Arc::new(RecordingSink::default());
        let data_dir = dir.join("data");
        let root = dir.join("rime");
        let resource_dir = dir.join("res");
        #[cfg(any(target_os = "linux", target_os = "windows"))]
        let shared = resource_dir.join("runtime/rime-data");
        #[cfg(not(any(target_os = "linux", target_os = "windows")))]
        let shared = resource_dir.join("rime-data");
        fs::create_dir_all(&data_dir).unwrap();
        fs::create_dir_all(&root).unwrap();
        fs::create_dir_all(&shared).unwrap();
        fs::write(
            shared.join("default.yaml"),
            "config_version: '1'\nschema_list:\n  - schema: keytao\n\
             key_binder: {bindings: []}\n\
             punctuator: {full_shape: {'.': '。'}, half_shape: {'.': '.'}}\n\
             recognizer: {patterns: {email: '^[A-Za-z]+@'}}\n",
        )
        .unwrap();
        fs::write(shared.join("key_bindings.yaml"), "key_binder: {}\n").unwrap();
        fs::write(shared.join("punctuation.yaml"), "punctuator: {}\n").unwrap();
        fs::write(shared.join("symbols.yaml"), "punctuator: {}\n").unwrap();
        fs::write(
            shared.join("keytao.schema.yaml"),
            "schema: {schema_id: keytao, name: KeyTao}\n\
             engine: {translators: [table_translator]}\n\
             translator: {dictionary: keytao, enable_user_dict: false}\n",
        )
        .unwrap();
        fs::write(
            shared.join("keytao.dict.yaml"),
            "---\nname: keytao\nversion: '1'\nuse_preset_vocabulary: false\n...\n词\tci\n",
        )
        .unwrap();
        fs::create_dir_all(root.join("runtime")).unwrap();

        let core = Core::new(
            AppEnv {
                data_dir,
                cache_dir: dir.join("cache"),
                resource_dir,
                app_version: "4.0.0-test".into(),
                platform: Platform::MacOs,
            },
            sink.clone(),
        )
        .unwrap();
        let inner = AddonHost::new(&root);
        (TestHost { inner, core, root, shared }, sink)
    }

    #[tokio::test]
    async fn kagiroi_jaroomaji_bopomofo_install_update_remove_and_isolate_from_wanxiang_and_rime_ice() {
        let _serial = wanxiang::TEST_SERIAL
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let dir = tempfile::tempdir().unwrap();
        let (host, sink) = setup_host(dir.path());
        let cdn = TestCdn::start().await;

        let kag_bytes = kagiroi_fixture_zip();
        let jar_bytes = jaroomaji_fixture_zip();
        let bop_bytes = bopomofo_fixture_zip();

        let kag_file = cdn.file("kagiroi.zip", &kag_bytes);
        let jar_file = cdn.file("jaroomaji.zip", &jar_bytes);
        let bop_file = cdn.file("bopomofo.zip", &bop_bytes);

        let mut kag_entry = kag_file.clone();
        kag_entry["version"] = serde_json::json!("2bf07dd68159-c0063cdbe583-rime1.19.0-app1");
        kag_entry["source"] = serde_json::json!("https://github.com/rimeinn/rime-kagiroi/commit/2bf07dd681594dcc5f30cf218b80148f70f12e87");
        kag_entry["license"] = serde_json::json!("GPL-3.0-only");
        kag_entry["licenseNote"] = serde_json::json!("GPL-3.0-only; Mozc dictionary data under BSD-3-Clause");

        let mut jar_entry = jar_file.clone();
        jar_entry["version"] = serde_json::json!("dd225fbf9452-rime1.19.0-app1");
        jar_entry["source"] = serde_json::json!("https://github.com/lazyfoxchan/rime-jaroomaji/commit/dd225fbf9452f19cc6b51635388f8b563503df75");
        jar_entry["license"] = serde_json::json!("Apache-2.0");

        let mut bop_entry = bop_file.clone();
        bop_entry["version"] = serde_json::json!("03edcf12bc5b-9883eb491ee5-app1");
        bop_entry["source"] = serde_json::json!("https://github.com/rime/rime-bopomofo/commit/03edcf12bc5bcabf79a876eefc849943e8323eda");
        bop_entry["license"] = serde_json::json!("LGPL-3.0-only");

        cdn.manifest(serde_json::json!({
            "addons": {
                "kagiroi": kag_entry,
                "jaroomaji": jar_entry,
                "bopomofo": bop_entry,
            }
        }));

        // Seed existing wanxiang & rime_ice addons in the same store to verify full isolation
        for (id, lua_file, opencc_file) in [
            ("wanxiang", "lua/wanxiang_helper.lua", "opencc/wanxiang_emoji.json"),
            ("rime_ice", "lua/rime_ice_helper.lua", "opencc/ice_emoji.json"),
        ] {
            let mut receipt = InstallReceipt::new(&host.root).unwrap();
            receipt.attach_store(&host.core, id).unwrap();
            let stage = receipt.work.join("files");
            fs::create_dir_all(stage.join("lua")).unwrap();
            fs::create_dir_all(stage.join("opencc")).unwrap();
            let schema_name = format!("{id}.schema.yaml");
            let schema_path = stage.join(&schema_name);
            let default_path = stage.join("default.yaml");
            let rime_lua_path = stage.join("rime.lua");
            let lua_path = stage.join(lua_file);
            let opencc_path = stage.join(opencc_file);
            fs::write(&schema_path, format!("schema:\n  schema_id: {id}\n")).unwrap();
            fs::write(&default_path, "config_version: '1'\nschema_list: []\n").unwrap();
            fs::write(&rime_lua_path, format!("-- {id} rime.lua\n")).unwrap();
            fs::write(&lua_path, format!("return '{id}'\n")).unwrap();
            fs::write(&opencc_path, format!("{{\"id\":\"{id}\"}}\n")).unwrap();
            let mut installed_files = Vec::new();
            for (rel, path) in [
                (schema_name.as_str(), &schema_path),
                ("default.yaml", &default_path),
                ("rime.lua", &rime_lua_path),
                (lua_file, &lua_path),
                (opencc_file, &opencc_path),
            ] {
                let (sha256, size) = wanxiang::fingerprint(path).unwrap();
                installed_files.push(InstalledFile {
                    path: rel.into(),
                    sha256,
                    size,
                });
            }
            let manifest = if id == "wanxiang" {
                serde_json::json!({
                    "format": 1,
                    "version": "v1",
                    "variant": "base",
                    "source": "https://example.com",
                    "archive_sha256": "0".repeat(64),
                    "includes_grammar": false,
                    "files": installed_files,
                })
            } else {
                serde_json::json!({
                    "format": 1,
                    "version": "v1",
                    "source": "https://example.com",
                    "archive_sha256": "0".repeat(64),
                    "files": installed_files,
                })
            };
            let manifest_path = receipt.work.join("manifest.json");
            fs::write(&manifest_path, serde_json::to_vec(&manifest).unwrap()).unwrap();
            let store = AddonStore::new(&host.core, &host.root, id).unwrap();
            store.commit_isolated(&stage, &fs::read(&manifest_path).unwrap()).unwrap();
        }

        with_test_cdn_base(&cdn.base, async {
            // 1. Check catalog metadata (size, version, source, license)
            let kag_info = addon_catalog_info(KAGIROI_ID).await.unwrap();
            assert_eq!(kag_info.size, Some(kag_bytes.len() as u64));
            assert_eq!(kag_info.license, "GPL-3.0-only");
            assert!(kag_info.source.contains("rimeinn/rime-kagiroi"));

            let jar_info = addon_catalog_info(JAROOMAJI_ID).await.unwrap();
            assert_eq!(jar_info.size, Some(jar_bytes.len() as u64));
            assert_eq!(jar_info.license, "Apache-2.0");

            let bop_info = addon_catalog_info(BOPOMOFO_ID).await.unwrap();
            assert_eq!(bop_info.size, Some(bop_bytes.len() as u64));
            assert_eq!(bop_info.license, "LGPL-3.0-only");

            // 2. Install kagiroi, jaroomaji, bopomofo via CDN (with real librime deploy!)
            let kag_st = manage_kagiroi(&host.core, true, &host).await.unwrap();
            assert!(kag_st.installed && kag_st.deployed);
            assert_eq!(kag_st.version, "2bf07dd68159-c0063cdbe583-rime1.19.0-app1");

            let jar_st = manage_jaroomaji(&host.core, true, &host).await.unwrap();
            assert!(jar_st.installed && jar_st.deployed);
            assert_eq!(jar_st.version, "dd225fbf9452-rime1.19.0-app1");

            let bop_st = manage_bopomofo(&host.core, true, &host).await.unwrap();
            assert!(bop_st.installed && bop_st.deployed);
            assert_eq!(bop_st.version, "03edcf12bc5b-9883eb491ee5-app1");

            // Progress events emitted for all three
            {
                let events = sink.progress.lock().unwrap();
                assert!(events.iter().any(|e| e.stage == "kagiroi-download"));
                assert!(events.iter().any(|e| e.stage == "jaroomaji-download"));
                assert!(events.iter().any(|e| e.stage == "bopomofo-download"));
            }

            // 3. Verify prebuilt build/*.bin live in store/addons/<id>/files/build (and prebuilt_data_dir points there)
            let kag_files = crate::addon_store::isolated_files(&host.core, KAGIROI_ID).unwrap();
            assert!(kag_files.join("build/kagiroi.table.bin").is_file());
            assert!(kag_files.join("build/kagiroi_flick.table.bin").is_file());
            assert!(kag_files.join("build/kagiroi_matrix.reverse.bin").is_file());
            assert!(!kag_files.join("build/kagiroi.schema.yaml").exists());
            assert!(kag_files.join("kagiroi-NOTICE.txt").is_file());
            // Forbidden shared / unisolated files stripped!
            for forbidden in [
                "default.yaml",
                "key_bindings.yaml",
                "punctuation.yaml",
                "symbols.yaml",
                "rime.lua",
                "lua/stray.lua",
                "opencc/other.json",
            ] {
                assert!(!kag_files.join(forbidden).exists(), "kagiroi leaked {forbidden}");
            }
            assert!(kag_files.join("lua/kagiroi/kagiroi_translator.lua").is_file());
            assert!(kag_files.join("opencc/kagiroi_h2k.json").is_file());

            // RuntimeDirs points prebuilt_data_dir to the package's build/ dir, and runtime/ does NOT duplicate build/*.bin
            let kag_dirs = keytao_core::RuntimeDirs::for_package_in_store(
                &host.root,
                &host.shared,
                &host.core.env().data_dir,
                KAGIROI_ID,
            )
            .unwrap();
            assert_eq!(kag_dirs.prebuilt_data_dir, kag_files.join("build"));
            assert!(!kag_dirs.user_data_dir.join("build/kagiroi.table.bin").exists());

            // Jaroomaji files & custom.yaml & prebuilt build/
            let jar_files = crate::addon_store::isolated_files(&host.core, JAROOMAJI_ID).unwrap();
            assert!(jar_files.join("jaroomaji.custom.yaml").is_file());
            assert!(jar_files.join("build/jaroomaji.table.bin").is_file());
            assert!(jar_files.join("jaroomaji-NOTICE.txt").is_file());

            // Bopomofo files & NOTICE
            let bop_files = crate::addon_store::isolated_files(&host.core, BOPOMOFO_ID).unwrap();
            assert!(bop_files.join("bopomofo.schema.yaml").is_file());
            assert!(bop_files.join("bopomofo_tw.schema.yaml").is_file());
            assert!(bop_files.join("terra_pinyin.dict.yaml").is_file());
            assert!(bop_files.join("bopomofo-NOTICE.txt").is_file());

            // 4. Verify wanxiang & rime_ice remain 100% isolated and untouched
            let wx_files = crate::addon_store::isolated_files(&host.core, "wanxiang").unwrap();
            assert_eq!(fs::read_to_string(wx_files.join("rime.lua")).unwrap(), "-- wanxiang rime.lua\n");
            assert_eq!(fs::read_to_string(wx_files.join("lua/wanxiang_helper.lua")).unwrap(), "return 'wanxiang'\n");
            assert!(wx_files.join("opencc/wanxiang_emoji.json").is_file());
            assert!(!wx_files.join("lua/kagiroi").exists());
            assert!(!wx_files.join("opencc/kagiroi_h2k.json").exists());

            let ice_files = crate::addon_store::isolated_files(&host.core, "rime_ice").unwrap();
            assert_eq!(fs::read_to_string(ice_files.join("rime.lua")).unwrap(), "-- rime_ice rime.lua\n");
            assert_eq!(fs::read_to_string(ice_files.join("lua/rime_ice_helper.lua")).unwrap(), "return 'rime_ice'\n");
            assert!(!ice_files.join("lua/kagiroi").exists());

            // 5. Update checks (same version => unchanged; new librime/commit => update detected)
            assert_eq!(
                latest_addon_version(KAGIROI_ID, &kag_st.version).await.unwrap(),
                kag_st.version
            );
            assert_eq!(
                latest_addon_version(KAGIROI_ID, "old-rime1.18.0-app1").await.unwrap(),
                kag_st.version
            );
            assert_eq!(
                latest_addon_version(JAROOMAJI_ID, "old-rime1.18.0-app1").await.unwrap(),
                jar_st.version
            );
            assert_eq!(
                latest_addon_version(BOPOMOFO_ID, "old-app1").await.unwrap(),
                bop_st.version
            );

            // 6. Removal cleans up store and reports uninstalled
            host.deploy_package("builtin/keytao").await.unwrap();
            keytao_core::isolated_deploy::switch_ready_package_in_store(
                &host.root,
                &host.shared,
                Some(&host.core.env().data_dir),
                "builtin/keytao",
                None,
            )
            .unwrap();
            let kag_rm = manage_kagiroi(&host.core, false, &host).await.unwrap();
            assert!(!kag_rm.installed && !kag_rm.deployed);
            assert!(!kag_files.exists());

            let jar_rm = manage_jaroomaji(&host.core, false, &host).await.unwrap();
            assert!(!jar_rm.installed && !jar_rm.deployed);
            assert!(!jar_files.exists());

            let bop_rm = manage_bopomofo(&host.core, false, &host).await.unwrap();
            assert!(!bop_rm.installed && !bop_rm.deployed);
            assert!(!bop_files.exists());

            // wanxiang and rime_ice still intact after uninstalling kagiroi
            assert!(wx_files.join("rime.lua").is_file());
            assert!(ice_files.join("rime.lua").is_file());
        })
        .await;
    }

    #[test]
    fn extract_archive_default_still_skips_build_bins_when_schema_exists_while_prebuilt_keeps_them() {
        let dir = tempfile::tempdir().unwrap();
        let archive = dir.path().join("pkg.zip");
        fs::write(
            &archive,
            build_zip(&[
                ("demo.schema.yaml", b"schema:\n  schema_id: demo\n"),
                ("build/demo.table.bin", b"table"),
                ("build/demo.prism.bin", b"prism"),
                ("build/demo.schema.yaml", b"compiled-schema"),
                ("build/nested/demo.table.bin", b"nested"),
            ]),
        )
        .unwrap();

        let regular_stage = dir.path().join("regular");
        let regular = generic_rime::extract_archive(
            &archive,
            &regular_stage,
            Some("demo"),
            DEFAULT_MAX_EXPANDED_BYTES,
        )
        .unwrap();
        assert!(!regular.iter().any(|f| f.path.starts_with("build/")));

        let prebuilt_stage = dir.path().join("prebuilt");
        let prebuilt = generic_rime::extract_archive_prebuilt(
            &archive,
            &prebuilt_stage,
            Some("demo"),
            DEFAULT_MAX_EXPANDED_BYTES,
        )
        .unwrap();
        assert!(prebuilt.iter().any(|f| f.path == "build/demo.table.bin"));
        assert!(prebuilt.iter().any(|f| f.path == "build/demo.prism.bin"));
        assert!(!prebuilt.iter().any(|f| f.path == "build/demo.schema.yaml"));
        assert!(!prebuilt.iter().any(|f| f.path == "build/nested/demo.table.bin"));
    }

    #[tokio::test]
    async fn cancelling_kagiroi_download_stops_cleanly_without_installing() {
        let dir = tempfile::tempdir().unwrap();
        let (host, _) = setup_host(dir.path());
        let zip = kagiroi_fixture_zip();
        let cdn = TestCdn::start().await;
        let file = cdn.file("kagiroi.zip", &zip);
        cdn.manifest(serde_json::json!({
            "addons": {
                "kagiroi": {
                    "version": "2026.08.12",
                    "source": "https://github.com/rimeinn/rime-kagiroi",
                    "url": file["url"],
                    "size": file["size"],
                    "sha256": file["sha256"],
                },
            }
        }));
        with_test_cdn_base(&cdn.base, async {
            let core_for_cancel = host.core.clone();
            let err = KAGIROI
                .manage_interactive(&host.core, true, &host, |receipt| {
                    let core = core_for_cancel.clone();
                    let cancel_core = core.clone();
                    async move {
                        let pending = async move {
                            cancel_core.cancel_download();
                            crate::cdn::addon_package(KAGIROI_ID).await
                        };
                        KAGIROI
                            .install_reporting(core, "kagiroi-download", receipt, pending)
                            .await
                    }
                })
                .await
                .unwrap_err();
            assert_eq!(err.to_string(), crate::download::DOWNLOAD_CANCELLED);
            let status = kagiroi_status(&host.core, &host.root).unwrap();
            assert!(!status.installed && !status.deployed);
        })
        .await;
    }
}
