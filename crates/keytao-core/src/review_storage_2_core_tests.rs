//! Second independent review fault proofs for `perf/storage` (core layer).
//!
//! Each test asserts a binding invariant and FAILS against the merged branch
//! as executable proof of a defect.

use std::{
    fs,
    io::Write,
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

fn scratch_dir(label: &str) -> std::path::PathBuf {
    let suffix = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("keytao-review2-{label}-{suffix}"));
    fs::create_dir_all(&dir).unwrap();
    dir
}

/// Fault Proof (Point 2 / Point 3):
/// `isolated_deploy::walk_files` skips `!shared && is_runtime_model_file(relative)` for BOTH
/// input hashing AND staging (`deploy_package`). When a scheme uses a user's own `.gram` file
/// in `runtime/<key>/` (e.g. via `*.custom.yaml` or a user-supplied file) alongside a sibling
/// schema without a grammar model, staged deployment never stages the `.gram` into
/// `.keytao-deploy-stage`, so `patch_neutral_grammar` sees NO grammar model and skips patching
/// `build/sibling.schema.yaml`! At runtime, the IME sees `runtime/<key>/<own>.gram`, loads
/// `librime-octagram` globally, and silently degrades the unpatched sibling schema.
#[cfg(target_os = "macos")]
#[test]
fn review2_core_1_staged_deploy_skips_user_own_gram_and_leaves_sibling_unpatched() {
    const CHILD_ENV: &str = "KEYTAO_REVIEW2_OWN_GRAM_CHILD";
    if std::env::var_os(CHILD_ENV).is_some() {
        let base = scratch_dir("own-gram");
        let root = base.join("user");
        let runtime_dir = root.join("runtime/local-own");
        let store_files = root.join("scheme-packages/local/local-own/files");
        fs::create_dir_all(&runtime_dir).unwrap();
        fs::create_dir_all(&store_files).unwrap();
        fs::write(
            root.join("runtime/.keytao-migration.json"),
            br#"{"version":1,"runtime_package":"local-own"}"#,
        )
        .unwrap();
        fs::write(
            root.join("scheme-packages/active-manifest.json"),
            br#"{"active_package":"local-own","runtime_migration_version":1}"#,
        )
        .unwrap();

        // User's own .gram placed in runtime/local-own/ (e.g. user wrote grammar/language: my-own in demo.custom.yaml).
        fs::write(runtime_dir.join("my-own.gram"), b"USER-OWN-GRAM-BYTES").unwrap();
        let write_common = |dir: &Path| {
            fs::write(
                dir.join("default.yaml"),
                "config_version: '1'\nschema_list:\n  - schema: demo\n  - schema: sibling\n",
            )
            .unwrap();
            fs::write(
                dir.join("default.custom.yaml"),
                "patch:\n  schema_list:\n    - schema: demo\n    - schema: sibling\n",
            )
            .unwrap();
            fs::write(
                dir.join("demo.schema.yaml"),
                "schema:\n  schema_id: demo\n  name: Demo\n  version: '1'\n\
engine:\n  processors: [speller, selector, express_editor]\n  \
segmentors: [abc_segmentor, fallback_segmentor]\n  translators: [script_translator]\n\
speller:\n  alphabet: ab\n\
translator:\n  dictionary: demo\n  prism: demo\n  enable_user_dict: false\n",
            )
            .unwrap();
            fs::write(
                dir.join("sibling.schema.yaml"),
                "schema:\n  schema_id: sibling\n  name: Sibling\n  version: '1'\n\
engine:\n  processors: [speller, selector, express_editor]\n  \
segmentors: [abc_segmentor, fallback_segmentor]\n  translators: [table_translator]\n\
speller:\n  alphabet: ab\n\
translator:\n  dictionary: demo\n  enable_user_dict: false\n",
            )
            .unwrap();
            fs::write(
                dir.join("demo.dict.yaml"),
                "---\nname: demo\nversion: '1'\nsort: by_weight\nuse_preset_vocabulary: false\n...\n甲\ta\t100\n乙\tb\t100\n",
            )
            .unwrap();
        };
        write_common(&store_files);
        write_common(&runtime_dir);
        fs::write(
            runtime_dir.join("demo.custom.yaml"),
            "patch:\n  grammar/language: my-own\n",
        )
        .unwrap();

        let target = crate::isolated_deploy::PackageDeployTarget {
            package_key: "local-own".into(),
            package_name: "LocalOwn".into(),
            materialize_error: None,
            staged_inputs: None,
        };
        crate::isolated_deploy::deploy_packages(&root, &root, None, &[target], |_| {})
            .expect("staged deploy_packages");

        // At runtime, the IME resolves runtime/local-own/my-own.gram and enables octagram!
        assert!(
            crate::grammar::wanxiang_grammar_enabled(&root),
            "IME will enable octagram for runtime/local-own/my-own.gram"
        );
        // Therefore, sibling.schema.yaml MUST have received neutral grammar penalty during deploy!
        let sibling_compiled: serde_yaml::Value = serde_yaml::from_slice(
            &fs::read(runtime_dir.join("build/sibling.schema.yaml")).unwrap(),
        )
        .unwrap();
        let penalty = sibling_compiled["grammar"]["non_collocation_penalty"].as_f64();
        let _ = fs::remove_dir_all(&base);
        assert_eq!(
            penalty,
            Some(crate::grammar::NEUTRAL_GRAMMAR_PENALTY),
            "staged deploy skipped runtime/local-own/my-own.gram and failed to patch neutral grammar on sibling schema"
        );
        return;
    }

    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "review_storage_2_core_tests::review2_core_1_staged_deploy_skips_user_own_gram_and_leaves_sibling_unpatched",
            "--nocapture",
        ])
        .env(CHILD_ENV, "1")
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "child failed:\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

/// Fault Proof (Point 6):
/// `shorten_log_file_in_place` rewrites and truncates the newest Rime log file in-place while
/// a running IME process holds an open non-`O_APPEND` write handle (glog `ofstream`). The next
/// log write lands at the old file offset (~4.1 MiB), creating a ~2 MiB NUL-byte sparse hole
/// and jumping the file's apparent size straight back past the 4 MiB limit.
#[test]
fn review2_core_2_shorten_log_in_place_creates_nul_hole_for_open_writer() {
    let dir = scratch_dir("log-open-writer");
    let log_dir = dir.join("log");
    fs::create_dir_all(&log_dir).unwrap();
    let newest = log_dir.join("rime.keytao.20261230.active.INFO.log");

    let mut active_writer = fs::File::create(&newest).unwrap();
    let line = b"I20261230 12:00:00.000000 keytao log entry 0123456789abcdef\n";
    let mut written = 0usize;
    while written < 4 * 1024 * 1024 + 64 * 1024 {
        active_writer.write_all(line).unwrap();
        written += line.len();
    }
    active_writer.flush().unwrap();

    // App startup prunes/shortens logs while the IME process still holds `active_writer` open.
    crate::prune_rime_logs_for_root(&dir);

    // Live IME writes the next log line through its existing non-O_APPEND descriptor.
    active_writer.write_all(b"I20261230 12:00:01.000000 after prune\n").unwrap();
    active_writer.flush().unwrap();
    drop(active_writer);

    let bytes = fs::read(&newest).unwrap();
    let has_nul_hole = bytes.contains(&0u8);
    let final_len = bytes.len();
    let _ = fs::remove_dir_all(&dir);
    assert!(
        !has_nul_hole && final_len <= 4 * 1024 * 1024,
        "in-place log truncation corrupted open writer's log with NUL-byte hole: has_nul={has_nul_hole}, len={final_len}"
    );
}
