//! Third independent review failing fault proofs for `perf/storage` (`15c5a616..HEAD`).
//!
//! Each `review3_*` test demonstrates a concrete defect without changing product code.

use crate::{
    grammar_models::{self, WANXIANG_HANS_ID},
    package_migration,
    packages,
    scheme_host::{SchemeHost, tests::AddonHost},
    wanxiang::{self, GrammarModel},
};
use std::{
    fs,
    io::Write,
    path::Path,
    sync::atomic::Ordering,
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

fn fake_scheme_archive(id: &str, name: &str) -> Vec<u8> {
    make_zip(&[
        (
            format!("{id}.schema.yaml").as_str(),
            format!(
                "schema:\n  schema_id: {id}\n  name: {name}\nengine:\n  translators:\n    - table_translator\ntranslator:\n  dictionary: {id}\n"
            )
            .into_bytes(),
        ),
        (
            format!("{id}.dict.yaml").as_str(),
            format!("---\nname: {id}\nversion: \"1\"\nsort: by_weight\n...\n测\tc\t10\n")
                .into_bytes(),
        ),
        (
            "default.yaml",
            format!("schema_list:\n  - schema: {id}\n").into_bytes(),
        ),
    ])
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

fn compiled_grammar_language(root: &Path, key: &str, schema_id: &str) -> Option<String> {
    let runtime = root.join("runtime").join(key);
    let build_dir = match fs::read_to_string(runtime.join(".keytao-build-current")) {
        Ok(gen_name) => runtime.join(gen_name.trim()),
        Err(_) => runtime.join("build"),
    };
    let bytes = fs::read(build_dir.join(format!("{schema_id}.schema.yaml"))).ok()?;
    let doc: serde_yaml::Value = serde_yaml::from_slice(&bytes).ok()?;
    doc["grammar"]["language"]
        .as_str()
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

/// Proof 1 (Point 2): On a no-hardlink filesystem (Android `/sdcard`), `prepare_runtime`
/// renames the sole runtime `.gram` out of `runtime/<key>/` into `models/` BEFORE deploy
/// commits the new `build/`. If the deploy fails after `prepare_runtime` or the App is
/// killed between the rename and build commit, the owning scheme's live `build/` still
/// references the bare model name whose file is now gone, and restarting the App (`start_app`)
/// does NOT recover or redeploy it — leaving the scheme without its language model.
#[tokio::test]
async fn review3_1_kill_between_prepare_runtime_rename_and_commit_breaks_owning_scheme() {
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
        &fake_scheme_archive("xmjd", "星空键道"),
        &root,
    )
    .unwrap();
    host.deploy_package("xmjd").await.unwrap();
    install_fake_model(&root, b"ALPHA4-ANDROID-SOLE-MODEL-PAYLOAD");
    // Fully deployed in alpha.4 (no pending model deployment):
    grammar_models::set_schema_model(&host.core, "xmjd", "xmjd", Some(WANXIANG_HANS_ID), &host)
        .await
        .unwrap();
    assert!(!grammar_models::has_pending_model_deployments(&root).unwrap());

    // Simulate an alpha.4 no-hardlink layout: sole model copy in runtime/xmjd/,
    // models/ empty, and live build/xmjd.schema.yaml referencing bare `wanxiang-lts-zh-hans`.
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");
    let rt_gram = root.join("runtime/xmjd/wanxiang-lts-zh-hans.gram");
    fs::rename(&stored, &rt_gram).unwrap();
    fs::write(
        root.join("runtime/xmjd/build/xmjd.schema.yaml"),
        "schema:\n  schema_id: xmjd\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
    )
    .unwrap();
    assert!(!stored.exists() && rt_gram.is_file());

    // Step 1 of deploy (`materialize_installed_package` -> `prepare_runtime`, identical to
    // Android `prepare_android_deploy_plan` and desktop `prepare_isolated_targets`), then
    // simulate process kill / deploy failure BEFORE `deploy_packages` commits the new build.
    let shared = crate::deploy::deploy_shared_data_dir(&host.core, &root);
    crate::runtime_materialize::materialize_installed_package(&host.core, &root, &shared, "xmjd")
        .expect("prepare_runtime succeeds before deploy commit");

    // Process is killed before `deploy_packages` commits, then the App starts again.
    package_migration::start_app(&host.core, &root).unwrap();

    let live_lang = compiled_grammar_language(&root, "xmjd", "xmjd");
    let pending = grammar_models::has_pending_model_deployments(&root).unwrap();
    let live_model_resolvable = match live_lang.as_deref() {
        Some("wanxiang-lts-zh-hans") => rt_gram.is_file(),
        Some("../../models/wanxiang-lts-zh-hans") => stored.is_file(),
        _ => false,
    };

    assert!(
        live_model_resolvable || pending,
        "after kill/failure between prepare_runtime rename and build commit + start_app, \
         the owning scheme must still resolve its model or be marked for automatic recovery \
         (live_lang={live_lang:?}, rt_gram_exists={}, stored_exists={}, pending={pending})",
        rt_gram.exists(),
        stored.exists(),
    );
}

/// Proof 2 (Point 2): `ensure_model_in_store_inner` checks `compiled_bare_model_references(&dir.join("build"))`
/// instead of resolving versioned builds (`.keytao-build-current` / `previous-build`).
/// When another runtime (`xmjd`) uses a versioned build that still bare-references its sole `.gram`,
/// deploying a different package (`builtin/keytao`) steals (`fs::rename`) `xmjd`'s model out from under it!
#[tokio::test]
async fn review3_2_ensure_model_in_store_steals_model_from_other_runtime_with_versioned_build() {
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
        &fake_scheme_archive("xmjd", "星空键道"),
        &root,
    )
    .unwrap();
    host.deploy_package("xmjd").await.unwrap();
    host.deploy_package("builtin/keytao").await.unwrap();

    // Put sole model copy in runtime/xmjd/ with a versioned build (`.keytao-build-1`)
    // that still references bare `grammar/language: wanxiang-lts-zh-hans`.
    install_fake_model(&root, b"VERSIONED-BUILD-OTHER-RUNTIME-MODEL");
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");
    let xmjd_rt = root.join("runtime/xmjd");
    let xmjd_gram = xmjd_rt.join("wanxiang-lts-zh-hans.gram");
    fs::rename(&stored, &xmjd_gram).unwrap();
    fs::remove_dir_all(xmjd_rt.join("build")).unwrap();
    let versioned_build = xmjd_rt.join(".keytao-build-1");
    fs::create_dir_all(&versioned_build).unwrap();
    fs::write(
        versioned_build.join("xmjd.schema.yaml"),
        "schema:\n  schema_id: xmjd\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
    )
    .unwrap();
    fs::write(xmjd_rt.join(".keytao-build-current"), ".keytao-build-1").unwrap();

    // Deploy builtin/keytao with WANXIANG_HANS_ID enabled: must NOT steal xmjd's live model via rename!
    crate::runtime_materialize::update_package_grammar_model(
        &root,
        "builtin/keytao",
        Some(WANXIANG_HANS_ID),
    )
    .unwrap();
    host.deploy_package("builtin/keytao").await.unwrap();

    assert!(
        xmjd_gram.is_file(),
        "deploying builtin/keytao must not rename away runtime/xmjd/wanxiang-lts-zh-hans.gram \
         while xmjd's active versioned build (.keytao-build-1) still bare-references it"
    );
}

/// Proof 3 (Point 3): When a user replaces a previously KeyTao-installed `models/<file>`
/// with their own model file (or a newer CDN model placed by hand) whose size differs from
/// the old manifest, `manage_model(..., false)` deletes the user's file instead of preserving it.
#[tokio::test]
async fn review3_3_manage_model_deletes_user_replaced_model_of_different_size() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    install_fake_model(&root, b"OLD-KEYTAO-INSTALLED-GRAM-V1-32B");
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");

    // User manually replaces models/wanxiang-lts-zh-hans.gram with their own larger custom model.
    let user_custom_model =
        b"USER-OWN-CUSTOM-TRAINED-OR-NEWER-CDN-GRAM-MODEL-MUCH-LARGER-PAYLOAD-BYTES";
    fs::write(&stored, user_custom_model).unwrap();

    let result = grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, false, &host).await;
    assert!(
        result.is_err() && stored.is_file() && fs::read(&stored).unwrap() == user_custom_model,
        "manage_model(..., false) must never delete a user-replaced model file just because its size differs from an old manifest (exists={})",
        stored.exists()
    );
}

/// Proof 4 (Point 3): A hand-placed `models/wanxiang-lts-zh-hans.gram` with NO shared
/// manifest (`.keytao-wanxiang-grammar.json`) is falsely marked `damaged: true` when an
/// older `wanxiang` addon manifest still has a stale `grammar` field from a past install.
#[test]
fn review3_4_hand_placed_wanxiang_gram_without_shared_manifest_marked_damaged_by_legacy_addon_manifest() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(root.join("models")).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    // Install wanxiang addon via normal path, then inject a legacy `grammar` entry into its
    // stored manifest (as left by older installs) with NO `.keytao-wanxiang-grammar.json`.
    let archive = fake_wanxiang_archive("v1");
    let tmp = tempfile::NamedTempFile::new().unwrap();
    fs::write(tmp.path(), &archive).unwrap();
    let pkg = wanxiang::RemotePackage {
        version: "v1".into(),
        source: "official".into(),
        file: crate::cdn::CdnFile {
            url: "https://dl.keytao.rea.ink/fixture.zip".into(),
            sha256: None,
            size: Some(archive.len() as u64),
        },
    };
    wanxiang::install_archive_into_store_for_test(&host.core, &root, tmp.path(), &pkg, "base")
        .unwrap();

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

    // User places their own model in models/wanxiang-lts-zh-hans.gram without a shared manifest.
    fs::write(
        root.join("models/wanxiang-lts-zh-hans.gram"),
        b"USER-HAND-PLACED-WANXIANG-GRAM-WITHOUT-SHARED-MANIFEST-64-BYTES!",
    )
    .unwrap();

    let status = wanxiang::grammar_status_for(&host.core, &root).unwrap();
    assert!(
        !status.damaged,
        "hand-placed models/wanxiang-lts-zh-hans.gram without .keytao-wanxiang-grammar.json \
         must not be marked damaged by a stale legacy addon manifest (installed={}, damaged={})",
        status.installed,
        status.damaged
    );
}
