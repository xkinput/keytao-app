//! Second independent review fault proofs for `perf/storage` (`4e976ef6..52bb51bd` merged with `0f27a7a5`).
//!
//! Every test in this module asserts the owner's binding rule (no silent loss of quality,
//! no deletion or alteration of user-made/modified files, crash safety, honest status)
//! and FAILS against the merged state as executable proof of a real defect.

use crate::{
    grammar_models::{self, WANXIANG_HANS_ID},
    package_migration,
    packages,
    scheme_host::{SchemeHost, tests::AddonHost},
    wanxiang::{self, GrammarModel},
};
use std::{
    fs,
    io::{Read, Write},
    path::Path,
    sync::atomic::Ordering,
    time::{Duration, SystemTime},
};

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

fn compiled_grammar_language(root: &Path, pkg: &str, schema: &str) -> Option<String> {
    let path = root.join(format!("runtime/{pkg}/build/{schema}.schema.yaml"));
    let doc: serde_yaml::Value = serde_yaml::from_slice(&fs::read(path).ok()?).ok()?;
    doc["grammar"]["language"].as_str().map(str::to_owned)
}

/// Fault Proof 1 (Point 2 / Migration of sole model copy in runtime/<key>/):
/// `runtime_materialize::prepare_runtime` filters `choices.models` by `model_path` (line 1239)
/// BEFORE calling `ensure_model_in_store` (line 1414). While `wanxiang::migrate_isolated_grammar`
/// hardcodes a rescue for `runtime/wanxiang/wanxiang-lts-zh-hans.gram` only, ANY other scheme
/// (e.g. `xmjd`, `builtin/keytao`, `rime_ice`) or ANY other model whose sole copy lives in
/// `runtime/<key>/` with `models/` empty gets stripped from `choices.models` before
/// `ensure_model_in_store` runs, so the next deploy compiles `grammar/language: ""` and
/// post-deploy cleanup then deletes the runtime copy — silently disabling the language model!
#[tokio::test]
async fn review2_1_sole_runtime_model_is_silently_disabled_on_next_deploy() {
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
    install_fake_model(&root, b"SOLE-LEGACY-RUNTIME-MODEL-BYTES-XMJD");
    grammar_models::set_schema_model(&host.core, "xmjd", "xmjd", Some(WANXIANG_HANS_ID), &host)
        .await
        .unwrap();

    // Simulate legacy install where models/<file> is absent and runtime/xmjd/ holds the sole copy.
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");
    let rt_gram = root.join("runtime/xmjd/wanxiang-lts-zh-hans.gram");
    fs::rename(&stored, &rt_gram).unwrap();
    assert!(!stored.exists() && rt_gram.is_file());

    // User triggers a normal redeploy (e.g. after updating xmjd or changing a setting).
    host.deploy_package("xmjd").await.unwrap();

    assert!(
        stored.is_file(),
        "sole runtime model must be rescued into models/"
    );
    assert_eq!(
        compiled_grammar_language(&root, "xmjd", "xmjd").as_deref(),
        Some("../../models/wanxiang-lts-zh-hans"),
        "redeploy silently cleared grammar/language to '' because prepare_runtime dropped choices.models before calling ensure_model_in_store"
    );
}

/// Fault Proof 2 (Point 3 — User's own `grammar/language` in `*.custom.yaml`):
/// `grammar_hint::ensure_grammar_model_for_schemas` still has the obsolete `uses_sibling_link`
/// check (lines 237-240). When schema `xmjd` has the user's OWN `grammar/language: wanxiang-lts-zh-hans`
/// in `xmjd.custom.yaml` (pointing to their own `runtime/xmjd/wanxiang-lts-zh-hans.gram`) and the
/// user enables KeyTao's managed `wanxiang-lts-zh-hans` on sibling schema `xmjd_2`, KeyTao injects
/// `{grammar/language: ''}` into `xmjd.custom.yaml` — silently wiping out the user's own model!
#[tokio::test]
async fn review2_2_sibling_managed_model_wipes_user_custom_grammar_language() {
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

    // User puts their OWN custom model + explicit `grammar/language` in `xmjd.custom.yaml`.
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

    // Now user enables KeyTao's managed `wanxiang-lts-zh-hans` on sibling `xmjd_2` ONLY.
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
        "enabling managed model on sibling xmjd_2 silently wiped user's own grammar/language in xmjd.custom.yaml"
    );
}

/// Fault Proof 3 (Point 5 — `models/.keytao-pending-deletes.json`):
/// `PendingDeleteEntry` records only `(path, volume, index)` without size, mtime, or sha256.
/// When a new model or restored backup overwrites `models/<file>` in place (preserving the
/// inode, as done by `cp`, `rsync --inplace`, `fs::write`, or ext4/NTFS inode reuse),
/// `status()` hides it and the next `start_app()` PERMANENTLY DELETES the new model!
#[tokio::test]
async fn review2_3_pending_delete_destroys_new_model_written_in_place() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    install_fake_model(&root, b"OLD-DELETED-MODEL-V1");
    let stored = root.join("models/wanxiang-lts-zh-hans.gram");

    {
        let _in_use = ModelInUseGuard::enter();
        grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, false, &host)
            .await
            .unwrap();
    }
    assert!(root.join("models/.keytao-pending-deletes.json").is_file());

    // Lock released; user restores or copies a NEW model in-place (preserving the inode).
    let new_bytes = b"BRAND-NEW-RESTORED-USER-MODEL-CONTENT-DIFFERENT-SIZE-AND-HASH";
    fs::write(&stored, new_bytes).unwrap();

    // Next start_app runs retry_pending_model_deletes -> checks only (volume, index)!
    package_migration::start_app(&host.core, &root).unwrap();

    assert!(
        stored.is_file() && fs::read(&stored).unwrap() == new_bytes,
        "retry_pending_model_deletes permanently deleted a brand-new model written in place because PendingDeleteEntry ignores size/mtime/sha256"
    );
}

/// Fault Proof 4 (Point 7 — Size/mtime status blindness & silent corrupt-mtime stamping):
/// (a) When a `.gram` file is truncated/corrupted to 10 bytes, `grammar_models::status()` STILL
///     reports `installed: true` (it only checks `size > 0`, not even `size == manifest.size`!),
///     while `manage_model(..., false)` refuses to delete it.
/// (b) When a `.gram` file is corrupted with the same size and a new mtime, `manage_model(..., true)`
///     computes the mismatched SHA-256, ignores the mismatch, and stamps the corrupted file's
///     mtime onto the old manifest — making `matches_stat` trust the corrupted file permanently!
#[tokio::test]
async fn review2_4_corrupted_gram_goes_unnoticed_and_reinstall_stamps_corrupt_mtime() {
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

    // (a) Truncate to 10 bytes (damaged file, size != manifest.size).
    fs::write(&stored, b"TRUNCATED!").unwrap();
    let ov = grammar_models::status(&host.core, &root).unwrap();
    let item = ov.models.iter().find(|m| m.id == WANXIANG_HANS_ID).unwrap();
    let truncated_reported_installed = item.installed;

    // (b) Corrupt in-place with SAME length and a distinct mtime, then invoke manage_model(..., true).
    let corrupted = b"CORRUPTED-GRAM-FILE-DIFFERENT-SHA256!";
    assert_eq!(corrupted.len(), original.len());
    fs::write(&stored, corrupted).unwrap();
    let bumped = SystemTime::now() + Duration::from_secs(120);
    fs::File::options()
        .write(true)
        .open(&stored)
        .unwrap()
        .set_modified(bumped)
        .unwrap();

    let reinstall_ok = grammar_models::manage_model(&host.core, WANXIANG_HANS_ID, true, &host)
        .await
        .is_ok();
    let after_manifest = grammar_models::read_model_manifest(
        &root,
        grammar_models::find_spec(WANXIANG_HANS_ID).unwrap(),
    )
    .unwrap()
    .unwrap();
    let matches_corrupted = after_manifest.matches_stat(&stored);
    let kept_old_sha = after_manifest.sha256 == orig_manifest.sha256;

    assert!(
        !truncated_reported_installed && (!reinstall_ok || !matches_corrupted),
        "corrupted .gram went unnoticed: truncated_reported_installed={truncated_reported_installed}, reinstall_accepted_corrupt={reinstall_ok}, manifest_matches_corrupt_stat={matches_corrupted}, kept_old_sha={kept_old_sha}"
    );
}

/// Fault Proof 5 (Point 6 — Leftover cleanup deletes user `.repair-*` dirs & unlocked downloads on clock jump):
/// `wanxiang::prune_stale_download_leftovers_at` scans `root`, `root/models`, and `root/cache` for
/// ANY directory starting with `.repair-` and treats a missing `lease` file as unlocked (even though
/// real KeyTao repair stages ONLY live under `root/cache/` and ALWAYS create `lease`), AND deletes
/// `.keytao-wanxiang-gram-*` / `.keytao-download-*` without any lock when the system clock jumps +25h.
#[test]
fn review2_5_prune_stale_leftovers_deletes_user_repair_dir_outside_cache() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    let user_dir = root.join(".repair-my-notes");
    fs::create_dir_all(&user_dir).unwrap();
    let user_file = user_dir.join("important.yaml");
    fs::write(&user_file, b"# user notes in root/.repair-my-notes\n").unwrap();

    let now = SystemTime::now() + Duration::from_secs(25 * 60 * 60);
    wanxiang::prune_stale_download_leftovers_at(&root, now, Duration::from_secs(24 * 60 * 60));

    assert!(
        user_file.is_file(),
        "prune_stale_download_leftovers_at deleted user directory root/.repair-my-notes/ that has no lease file and is not in cache/"
    );
}

/// Fault Proof 6 (Point 3 — Local import with same filename & content as catalog model):
/// When a locally imported scheme bundles its OWN `wanxiang-lts-zh-hans.gram` (separate inode,
/// same bytes as catalog model) and is uninstalled, `finish_runtime_archive` calls
/// `strip_managed_models_in_backup`, which matches by SHA-256 and deletes the user-imported
/// scheme's own `.gram` from `migrations/uninstalled/<local-key>/<origin>/`.
#[tokio::test]
async fn review2_6_uninstall_local_scheme_strips_bundled_same_content_gram_from_backup() {
    let _serial = wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().join("user");
    fs::create_dir_all(&root).unwrap();
    let host = AddonHost::new(&root);
    host.write_bundled_keytao();
    package_migration::start_app(&host.core, &root).unwrap();

    let model_bytes = b"IDENTICAL-CATALOG-GRAM-BYTES-LOCAL-IMPORT";
    install_fake_model(&root, model_bytes);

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

    // Uninstall the local scheme (keeps runtime user backup in migrations/uninstalled/<local_key>/<origin>/).
    packages::uninstall_runtime(&host.core, &root, &local_key, || Ok(())).unwrap();

    let uninstalled_base = root.join(format!("migrations/uninstalled/{local_key}"));
    let kept_in_backup = fs::read_dir(&uninstalled_base)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .any(|e| e.path().join("wanxiang-lts-zh-hans.gram").is_file());
    assert!(
        kept_in_backup,
        "uninstalling local imported scheme stripped its own bundled wanxiang-lts-zh-hans.gram from backup by SHA-256"
    );
}

/// Fault Proof 7 (Point 2 — Cloud upload / sync of a scheme):
/// `upload_bundle::build` reads `runtime/<pkg>/<id>.custom.yaml` verbatim WITHOUT stripping
/// `# keytao-managed:` blocks. Uploading a scheme (e.g. `builtin/keytao` at depth 3) leaks
/// `grammar/language: ../../../models/wanxiang-lts-zh-hans` (wrong depth when downloaded as
/// a cloud package at `runtime/<key>`, and invalid on alpha.4 / standard Rime) plus
/// `lua/keytao_grammar_hint.lua` into the cloud archive!
#[tokio::test]
async fn review2_7_cloud_upload_leaks_managed_relative_model_path() {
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
    let mut custom_yaml = String::new();
    if let Ok(mut entry) = archive.by_name("keytao.custom.yaml") {
        entry.read_to_string(&mut custom_yaml).unwrap();
    }

    assert!(
        !custom_yaml.contains("../../../models/") && !custom_yaml.contains("../../models/"),
        "cloud upload bundle leaked depth-dependent KeyTao-managed relative model path into keytao.custom.yaml:\n{custom_yaml}"
    );
}
