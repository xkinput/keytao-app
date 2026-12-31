#[path = "support/smoke_fixture.rs"]
mod smoke_fixture;

use keytao_core::ImeRuntime;
use std::path::{Path, PathBuf};

fn read_all_logs(dir: &Path) -> String {
    std::fs::read_dir(dir)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|entry| {
            let path = entry.path();
            std::fs::read_to_string(&path)
                .ok()
                .map(|content| format!("=== {} ===\n{}", path.display(), content))
        })
        .collect::<Vec<_>>()
        .join("\n")
}

#[test]
fn ime_lm_filter_loads_on_cold_start_without_root_sentence_model_files() {
    if !keytao_core::ime_lm_available() {
        return;
    }

    const COLD_START_ROOT: &str = "KEYTAO_IME_LM_COLD_START_ROOT";
    if let Some(root) = std::env::var_os(COLD_START_ROOT) {
        let root = PathBuf::from(root);
        let runtime =
            ImeRuntime::with_dirs(&root, root.to_string_lossy().into_owned()).with_ime_host();
        runtime.init_without_deploy().unwrap();
        let session = runtime.create_session().unwrap();
        for key in smoke_fixture::CODE.chars() {
            session.process_key_result(key as u32, 0).unwrap();
        }
        let state = session.state();
        assert_eq!(state.schema_id, smoke_fixture::SCHEMA_ID);
        assert!(
            state.candidates.iter().any(|c| c.text == "甲"),
            "cold-start schema with ime_lm_filter must produce candidates: {:?}",
            state.candidates
        );
        drop(session);
        keytao_core::runtime_log::flush_blocking(std::time::Duration::from_secs(1));
        return;
    }

    let root = smoke_fixture::scratch_dir("ime-lm-cold-start");
    smoke_fixture::write(&root).unwrap();

    // Add `ime_lm_filter` to the schema without placing any sentence-model
    // file in the user data root (e.g., native schema or custom model path).
    let schema_path = root.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
    let schema = std::fs::read_to_string(&schema_path).unwrap();
    let updated = schema.replace(
        "  translators:\n    - table_translator\n",
        "  translators:\n    - table_translator\n  filters:\n    - ime_lm_filter\n",
    );
    assert_ne!(schema, updated);
    std::fs::write(&schema_path, updated).unwrap();

    keytao_core::deploy(
        root.to_string_lossy().into_owned(),
        root.to_string_lossy().into_owned(),
    )
    .unwrap();
    #[cfg(target_os = "windows")]
    keytao_core::mark_windows_rime_build_repair_complete(&root).unwrap();
    let compiled_schema = std::fs::read_to_string(
        root.join("build")
            .join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID)),
    )
    .unwrap();
    assert!(
        compiled_schema.contains("ime_lm_filter"),
        "compiled schema missing ime_lm_filter:\n{compiled_schema}"
    );

    // Clear deploy logs so only the cold-start `init_without_deploy` process logs are checked.
    let log_dir = root.join("log");
    let _ = std::fs::remove_dir_all(&log_dir);

    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "ime_lm_filter_loads_on_cold_start_without_root_sentence_model_files",
            "--nocapture",
        ])
        .env(COLD_START_ROOT, &root)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "cold-start child failed:\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );

    let all_logs = read_all_logs(&log_dir);
    assert!(
        !all_logs.contains("error creating filter: 'ime_lm_filter'"),
        "librime failed to instantiate ime_lm_filter on cold start:\n{all_logs}"
    );

    std::fs::remove_dir_all(root).unwrap();
}
