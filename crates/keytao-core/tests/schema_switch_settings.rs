#[path = "support/smoke_fixture.rs"]
mod smoke_fixture;

use keytao_core::{
    list_schema_switches, read_schema_switch_request, schema_switch_applied_generation,
    set_schema_switch, ImeRuntime, SchemaSwitchSetting, SCHEMA_SWITCH_APPLIED_FILE,
    SCHEMA_SWITCH_REQUEST_FILE,
};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

static LIBRIME: Mutex<()> = Mutex::new(());

fn serialized() -> MutexGuard<'static, ()> {
    LIBRIME.lock().unwrap_or_else(|error| error.into_inner())
}

fn fixture(name: &str) -> (ImeRuntime, PathBuf) {
    fixture_with_mars_reset(name, true)
}

fn fixture_with_mars_reset(name: &str, reset: bool) -> (ImeRuntime, PathBuf) {
    fixture_with_config(name, reset, |_| {})
}

fn fixture_with_config(
    name: &str,
    reset: bool,
    configure: impl FnOnce(&Path),
) -> (ImeRuntime, PathBuf) {
    let dir = smoke_fixture::scratch_dir(name);
    smoke_fixture::write(&dir).unwrap();
    let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
    let schema = std::fs::read_to_string(&path).unwrap();
    std::fs::write(
        path,
        schema.replace(
            "engine:\n",
            &format!("  - name: mars\n{}    states: [普通, 火星文]\n  - name: hidden_option\n    reset: 1\nengine:\n", if reset { "    reset: 1\n" } else { "" }),
        ),
    ).unwrap();
    std::fs::write(
        dir.join("default.yaml"),
        format!("config_version: \"1\"\nschema_list:\n  - schema: {}\nswitcher:\n  hotkeys: [F4]\n  fold_options: false\n  save_options: [mars, ascii_mode, punctuation_ascii, punctuation_cjk]\n", smoke_fixture::SCHEMA_ID),
    ).unwrap();
    configure(&dir);
    let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned()).with_ime_host();
    runtime.init().unwrap();
    #[cfg(target_os = "windows")]
    keytao_core::mark_windows_rime_build_repair_complete(&dir).unwrap();
    (runtime, dir)
}

fn switch<'a>(switches: &'a [SchemaSwitchSetting], name: &str) -> &'a SchemaSwitchSetting {
    switches.iter().find(|switch| switch.name == name).unwrap()
}

fn protected_files(dir: &Path) -> Vec<Vec<u8>> {
    [
        "default.custom.yaml".to_owned(),
        format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID),
        format!("build/{}.schema.yaml", smoke_fixture::SCHEMA_ID),
    ]
    .iter()
    .map(|path| std::fs::read(dir.join(path)).unwrap())
    .collect()
}

#[test]
fn app_switch_write_does_not_touch_the_ime_user_config() {
    let _serialized = serialized();
    let (_runtime, dir) = fixture("switch-single-writer");
    let before = std::fs::read(dir.join("user.yaml")).ok();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 0).unwrap();
    assert_eq!(std::fs::read(dir.join("user.yaml")).ok(), before);
    let request = read_schema_switch_request(&dir).unwrap();
    assert_eq!(request.generation, 1);
    assert_eq!(request.options["mars"], false);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn app_runtime_sessions_and_reloads_leave_switch_requests_for_the_ime() {
    let _serialized = serialized();
    let (ime, dir) = fixture("switch-app-runtime");
    let app = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned());
    app.init_without_deploy().unwrap();
    let warmup = app.create_session().unwrap();
    drop(warmup);
    let user_config = || {
        let mut user: serde_yaml::Value =
            serde_yaml::from_slice(&std::fs::read(dir.join("user.yaml")).unwrap()).unwrap();
        // librime updates these timestamps during ordinary sessions/deployments.
        user["var"]["last_build_time"] = serde_yaml::Value::Null;
        user["var"]["schema_access_time"] = serde_yaml::Value::Null;
        user
    };
    let user = user_config();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 0).unwrap();
    let request = std::fs::read(dir.join(SCHEMA_SWITCH_REQUEST_FILE)).unwrap();
    let unchanged = || {
        assert_eq!(user_config(), user);
        assert!(!dir.join(SCHEMA_SWITCH_APPLIED_FILE).exists());
        assert_eq!(
            std::fs::read(dir.join(SCHEMA_SWITCH_REQUEST_FILE)).unwrap(),
            request
        );
    };

    let session = app.create_session().unwrap();
    unchanged();
    assert!(session.get_option("mars"));
    app.reload_without_deploy().unwrap();
    unchanged();
    assert!(session.get_option("mars"));
    app.reload().unwrap();
    unchanged();
    assert!(session.get_option("mars"));
    keytao_core::reinitialize(
        dir.to_string_lossy().into_owned(),
        dir.to_string_lossy().into_owned(),
    )
    .unwrap();
    unchanged();
    assert!(session.get_option("mars"));
    let ime_session = ime.create_session().unwrap();
    assert!(!ime_session.get_option("mars"));
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 1);
    assert!(session.get_option("mars"));
    drop(ime_session);
    drop(session);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn compiled_switches_include_boolean_and_radio_but_hide_stateless_items() {
    let _serialized = serialized();
    let (_runtime, dir) = fixture("switch-parsing");
    let switches = list_schema_switches(&dir).unwrap();
    assert_eq!(switches.len(), 3);
    assert_eq!(switch(&switches, "ascii_mode").states, ["中文", "西文"]);
    assert_eq!(switch(&switches, "ascii_mode").value, 0);
    assert!(switch(&switches, "ascii_mode").options.is_empty());
    let radio = switch(&switches, "punctuation_ascii");
    assert_eq!(radio.options, ["punctuation_ascii", "punctuation_cjk"]);
    assert_eq!(radio.states, ["西文标点", "中文标点"]);
    assert_eq!(radio.value, 1);
    assert_eq!(switch(&switches, "mars").value, 1);
    assert!(switches
        .iter()
        .all(|switch| switch.schema_id == smoke_fixture::SCHEMA_ID));
    assert!(!switches.iter().any(|switch| switch.name == "hidden_option"));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn request_round_trip_merges_boolean_and_exclusive_radio_values() {
    let _serialized = serialized();
    let (_runtime, dir) = fixture("switch-requests");
    let protected = protected_files(&dir);
    let user = std::fs::read(dir.join("user.yaml")).ok();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "ascii_mode", 1).unwrap();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 0).unwrap();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "punctuation_ascii", 0).unwrap();
    let request = read_schema_switch_request(&dir).unwrap();
    assert_eq!(request.generation, 3);
    assert_eq!(request.options["ascii_mode"], true);
    assert_eq!(request.options["mars"], false);
    assert_eq!(request.options["punctuation_ascii"], true);
    assert_eq!(request.options["punctuation_cjk"], false);
    assert_eq!(std::fs::read(dir.join("user.yaml")).ok(), user);
    assert!(set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "hidden_option", 1).is_err());
    assert!(set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "punctuation_ascii", 2).is_err());
    assert!(set_schema_switch(&dir, "missing_schema", "ascii_mode", 1).is_err());
    assert_eq!(read_schema_switch_request(&dir).unwrap(), request);
    assert_eq!(protected_files(&dir), protected);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn reload_applies_each_generation_to_all_live_sessions() {
    let _serialized = serialized();
    let (runtime, dir) = fixture("switch-broadcast");
    let other_runtime =
        ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned()).with_ime_host();
    other_runtime.init().unwrap();
    let first = runtime.create_session().unwrap();
    let second = other_runtime.create_session().unwrap();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 1).unwrap();
    runtime.reload_without_deploy().unwrap();
    assert!(first.get_option("mars"));
    assert!(second.get_option("mars"));
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 1);

    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 0).unwrap();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "ascii_mode", 1).unwrap();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "punctuation_ascii", 0).unwrap();
    runtime.reload_without_deploy().unwrap();
    // Read the second session first, after the generation has already been acknowledged.
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 4);
    for session in [&second, &first] {
        assert!(!session.get_option("mars"));
        assert!(session.get_option("ascii_mode"));
        assert!(session.get_option("punctuation_ascii"));
        assert!(!session.get_option("punctuation_cjk"));
    }
    let user: serde_yaml::Value =
        serde_yaml::from_slice(&std::fs::read(dir.join("user.yaml")).unwrap()).unwrap();
    assert_eq!(user["var"]["option"]["mars"].as_bool(), Some(false));
    drop(first);
    drop(second);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn applied_request_does_not_override_later_session_choices_on_rebuild() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_mars_reset("switch-apply-once", false);
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 0).unwrap();
    let session = runtime.create_session().unwrap();
    assert!(!session.get_option("mars"));
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 1);
    let menu = session.process_key_result(0xffc1, 0).unwrap(); // F4
    assert!(menu.accepted);
    let index = menu
        .state
        .candidates
        .iter()
        .position(|candidate| candidate.text == "普通")
        .unwrap();
    session.select_candidate_on_page(index).unwrap();
    assert!(session.get_option("mars"));
    let fresh = runtime.create_session().unwrap();
    assert!(fresh.get_option("mars"));
    runtime.reload_without_deploy().unwrap();
    assert!(session.get_option("mars"));
    assert!(fresh.get_option("mars"));
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 1);
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 0).unwrap();
    runtime.reload().unwrap();
    assert!(!session.get_option("mars"));
    assert!(!fresh.get_option("mars"));
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 2);
    drop(session);
    drop(fresh);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn reset_requests_survive_acknowledgment_in_a_new_process_and_engine() {
    const CHILD_ROOT: &str = "KEYTAO_RESET_SWITCH_CHILD_ROOT";
    let _serialized = serialized();
    if let Some(dir) = std::env::var_os(CHILD_ROOT) {
        let dir = PathBuf::from(dir);
        let runtime =
            ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned()).with_ime_host();
        runtime.init_without_deploy().unwrap();
        assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 3);
        let first = runtime.create_session().unwrap();
        assert!(!first.get_option("mars"));
        assert!(first.get_option("ascii_mode"));
        assert!(first.get_option("punctuation_ascii"));
        assert!(!first.get_option("punctuation_cjk"));
        first.set_option("mars", true);
        first.set_option("ascii_mode", false);
        first.set_option("punctuation_ascii", false);
        first.set_option("punctuation_cjk", true);
        let second = runtime.create_session().unwrap();
        assert!(second.get_option("mars"));
        assert!(!second.get_option("ascii_mode"));
        assert!(!second.get_option("punctuation_ascii"));
        assert!(second.get_option("punctuation_cjk"));
        assert!(first.get_option("mars"));
        runtime.reload_without_deploy().unwrap();
        for session in [&first, &second] {
            assert!(session.get_option("mars"));
            assert!(!session.get_option("ascii_mode"));
            assert!(!session.get_option("punctuation_ascii"));
            assert!(session.get_option("punctuation_cjk"));
        }
        runtime.reload().unwrap();
        assert!(first.get_option("mars"));
        assert!(!first.get_option("ascii_mode"));
        assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 3);
        return;
    }

    let (runtime, dir) = fixture("switch-reset-restart");
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 0).unwrap();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "ascii_mode", 1).unwrap();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "punctuation_ascii", 0).unwrap();
    let session = runtime.create_session().unwrap();
    assert!(!session.get_option("mars"));
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 3);
    drop(session);
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "reset_requests_survive_acknowledgment_in_a_new_process_and_engine",
            "--nocapture",
        ])
        .env(CHILD_ROOT, &dir)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "child process failed:\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn reset_requests_are_defaults_after_schema_and_english_mode_changes() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-reset-schema-load", true, |dir| {
        let default = std::fs::read_to_string(dir.join("default.yaml")).unwrap();
        std::fs::write(
            dir.join("default.yaml"),
            format!("{default}menu:\n  page_size: 20\n"),
        )
        .unwrap();
        let schema =
            std::fs::read_to_string(dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID)))
                .unwrap();
        std::fs::write(
            dir.join("easy_en.schema.yaml"),
            schema
                .replace(
                    &format!("schema_id: {}", smoke_fixture::SCHEMA_ID),
                    "schema_id: easy_en",
                )
                .replace("name: KeyTao Smoke", "name: Easy English"),
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            format!(
                "patch:\n  schema_list:\n    - schema: {}\n    - schema: easy_en\n",
                smoke_fixture::SCHEMA_ID
            ),
        )
        .unwrap();
        std::fs::write(dir.join("keytao-ime.json"), br#"{"englishMode":"schema"}"#).unwrap();
    });
    runtime.reload_without_deploy().unwrap();
    let initial = runtime.create_session().unwrap();
    initial.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
    drop(initial);
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 0).unwrap();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "punctuation_ascii", 0).unwrap();
    let session = runtime.create_session().unwrap();
    let menu = session.process_key_result(0xffc1, 0).unwrap(); // F4
    let index = menu
        .state
        .candidates
        .iter()
        .position(|candidate| candidate.text == "Easy English")
        .unwrap_or_else(|| panic!("schema candidates: {:?}", menu.state.candidates));
    session.select_candidate_on_page(index).unwrap();
    assert_eq!(session.current_schema().unwrap().id, "easy_en");
    assert!(!session.get_option("mars"));
    session.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
    session.set_option("mars", true);
    session.select_schema("easy_en").unwrap();
    assert!(!session.get_option("mars"));
    session.set_option("mars", true);
    session.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
    assert!(!session.get_option("mars"));
    assert!(session.get_option("punctuation_ascii"));
    assert!(!session.get_option("punctuation_cjk"));
    session.set_option("mars", true);
    session.set_english_mode(true).unwrap();
    assert_eq!(session.current_schema().unwrap().id, "easy_en");
    session.set_english_mode(false).unwrap();
    assert_eq!(
        session.current_schema().unwrap().id,
        smoke_fixture::SCHEMA_ID
    );
    // After temporary English the snapshot has the last word; apply_reset_switch_request
    // must not overwrite mars=true with the older App value.
    assert!(session.get_option("mars"));
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 2);
    drop(session);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn ui_reads_non_reset_pending_then_user_config_then_default_without_writing() {
    let _serialized = serialized();
    let (_runtime, dir) = fixture_with_mars_reset("switch-ui", false);
    assert_eq!(
        switch(&list_schema_switches(&dir).unwrap(), "mars").value,
        0
    );
    let user = b"var:\n  option:\n    mars: false\n";
    std::fs::write(dir.join("user.yaml"), user).unwrap();
    assert_eq!(
        switch(&list_schema_switches(&dir).unwrap(), "mars").value,
        0
    );
    // File reads must bypass librime's cached user configuration.
    std::fs::write(dir.join("user.yaml"), b"var:\n  option:\n    mars: true\n").unwrap();
    assert_eq!(
        switch(&list_schema_switches(&dir).unwrap(), "mars").value,
        1
    );
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 0).unwrap();
    let switches = list_schema_switches(&dir).unwrap();
    assert_eq!(switch(&switches, "mars").value, 0);
    assert_eq!(switch(&switches, "ascii_mode").value, 0);
    std::fs::write(dir.join(SCHEMA_SWITCH_APPLIED_FILE), "1").unwrap();
    assert_eq!(
        switch(&list_schema_switches(&dir).unwrap(), "mars").value,
        1
    );
    std::fs::write(dir.join("user.yaml"), user).unwrap();
    assert_eq!(
        switch(&list_schema_switches(&dir).unwrap(), "mars").value,
        0
    );
    assert_eq!(std::fs::read(dir.join("user.yaml")).unwrap(), user);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn sandbox_request_is_consumed_once_and_ignores_options_outside_the_schema() {
    let _serialized = serialized();
    let (runtime, dir) = fixture("switch-sandbox");
    let protected = protected_files(&dir);
    std::fs::write(
        dir.join("user.yaml"),
        "var:\n  private_marker: keep\n  option:\n    private_option: true\n",
    )
    .unwrap();
    let write_request = |generation, mars| {
        std::fs::write(
            dir.join(SCHEMA_SWITCH_REQUEST_FILE),
            serde_json::to_vec(&serde_json::json!({
                "generation": generation,
                "options": {"mars": mars, "punctuation_ascii": true,
                            "punctuation_cjk": false, "unknown_option": true}
            }))
            .unwrap(),
        )
        .unwrap();
    };
    write_request(7, false);
    let session = runtime.create_session().unwrap();
    assert!(!session.get_option("mars"));
    assert!(session.get_option("punctuation_ascii"));
    assert!(!session.get_option("punctuation_cjk"));
    assert!(!session.get_option("unknown_option"));
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 7);
    let user: serde_yaml::Value =
        serde_yaml::from_slice(&std::fs::read(dir.join("user.yaml")).unwrap()).unwrap();
    assert_eq!(user["var"]["private_marker"].as_str(), Some("keep"));
    assert_eq!(
        user["var"]["option"]["private_option"].as_bool(),
        Some(true)
    );
    write_request(6, true);
    let fresh = runtime.create_session().unwrap();
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 7);
    write_request(8, false);
    runtime.reload_without_deploy().unwrap();
    assert!(!fresh.get_option("mars"));
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 8);
    assert_eq!(protected_files(&dir), protected);
    let saved = std::fs::read(dir.join("user.yaml")).unwrap();
    std::fs::write(
        dir.join(SCHEMA_SWITCH_REQUEST_FILE),
        br#"{"generation":9,"options":{"mars":"invalid"}}"#,
    )
    .unwrap();
    assert!(runtime.create_session().is_err());
    assert_eq!(std::fs::read(dir.join("user.yaml")).unwrap(), saved);
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 8);
    drop(session);
    drop(fresh);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn reading_without_a_deployed_schema_returns_no_switches() {
    let dir = smoke_fixture::scratch_dir("switch-uninstalled");
    std::fs::create_dir_all(&dir).unwrap();
    assert!(list_schema_switches(&dir).unwrap().is_empty());
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn mismatched_and_sparse_radio_groups_keep_positional_labels_and_clear_unlabelled_options() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-sparse-radio", false, |dir| {
        let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let schema = std::fs::read_to_string(&path).unwrap();
        let extra = concat!(
            "  - options: [s2s, s2t, s2hk, s2tw]\n",
            "    states: [简体, 通繁, 港繁]\n",
            "  - options: [gap_a, gap_b, gap_c]\n",
            "    states: [\"\", 乙, 丙]\n",
            "  - options: [extra_a, extra_b]\n",
            "    states: [甲, 乙, 多余]\n",
            "  - options: [only_a, hidden_b]\n",
            "    states: [仅此项]\n",
            "  - options: [oor_a, oor_b, oor_c]\n",
            "    reset: 99\n",
            "    states: [项一, 项二, 项三]\n",
            "  - options: [shared_opt, branch_a]\n",
            "    states: [共享甲, 分支甲]\n",
            "  - options: [shared_opt, branch_b]\n",
            "    states: [共享乙, 分支乙]\n",
            "  - name: extra_toggle\n",
            "    reset: 2\n",
            "    states: [关, 开, 多余]\n",
            "  - name: emoji\n",
            "    reset: 1\n",
            "    states: [💀, 😄]\n",
            "engine:\n",
        );
        std::fs::write(&path, schema.replace("engine:\n", extra)).unwrap();
    });
    let switches = list_schema_switches(&dir).unwrap();

    // 4 options with 3 labels: keeps the 3 labelled options instead of dropping the group.
    let s2s = switch(&switches, "s2s");
    assert_eq!(s2s.options, ["s2s", "s2t", "s2hk"]);
    assert_eq!(s2s.states, ["简体", "通繁", "港繁"]);
    assert_eq!(s2s.value, 0);

    // Leading empty state keeps positions: gap_b -> 乙, gap_c -> 丙 (NOT shifted to gap_a!).
    let gap = switch(&switches, "gap_b");
    assert_eq!(gap.options, ["gap_b", "gap_c"]);
    assert_eq!(gap.states, ["乙", "丙"]);
    assert_eq!(gap.value, 0);

    // Extra state beyond option count is ignored.
    let extra = switch(&switches, "extra_a");
    assert_eq!(extra.options, ["extra_a", "extra_b"]);
    assert_eq!(extra.states, ["甲", "乙"]);

    // Group with one labelled option is still visible.
    let only = switch(&switches, "only_a");
    assert_eq!(only.options, ["only_a"]);
    assert_eq!(only.states, ["仅此项"]);
    assert_eq!(only.value, 0);

    // Out-of-range reset falls back to index 0 (first option), matching librime.
    let oor = switch(&switches, "oor_a");
    assert_eq!(oor.value, 0);

    // Two groups sharing options[0] both appear with distinct names.
    let shared_groups: Vec<_> = switches
        .iter()
        .filter(|s| s.options.first().map(String::as_str) == Some("shared_opt"))
        .collect();
    assert_eq!(shared_groups.len(), 2);
    assert_ne!(shared_groups[0].name, shared_groups[1].name);

    // Toggle with >2 states keeps first two states; reset: 2 means on (1).
    let extra_toggle = switch(&switches, "extra_toggle");
    assert_eq!(extra_toggle.states, ["关", "开"]);
    assert_eq!(extra_toggle.value, 1);

    // Emoji labels are preserved.
    let emoji = switch(&switches, "emoji");
    assert_eq!(emoji.states, ["💀", "😄"]);
    assert_eq!(emoji.value, 1);

    // Selecting a labelled option turns off unlabelled options too (s2tw = false).
    let session = runtime.create_session().unwrap();
    session.set_option("s2tw", true);
    assert!(session.get_option("s2tw"));
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "s2s", 1).unwrap();
    let request = read_schema_switch_request(&dir).unwrap();
    assert_eq!(request.options.get("s2s"), Some(&false));
    assert_eq!(request.options.get("s2t"), Some(&true));
    assert_eq!(request.options.get("s2hk"), Some(&false));
    assert_eq!(request.options.get("s2tw"), Some(&false));
    runtime.reload_without_deploy().unwrap();
    assert!(!session.get_option("s2s"));
    assert!(session.get_option("s2t"));
    assert!(!session.get_option("s2hk"));
    assert!(!session.get_option("s2tw"));

    // Selecting in the second shared-option group updates branch_b without touching branch_a.
    let second_shared_name = shared_groups[1].name.clone();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, &second_shared_name, 1).unwrap();
    runtime.reload_without_deploy().unwrap();
    assert!(session.get_option("branch_b"));
    assert!(!session.get_option("shared_opt"));

    drop(session);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn panel_switch_options_persist_across_restart_and_align_with_app() {
    const CHILD_ROOT: &str = "KEYTAO_PANEL_SWITCH_CHILD_ROOT";
    let _serialized = serialized();
    if let Some(dir) = std::env::var_os(CHILD_ROOT) {
        let dir = PathBuf::from(dir);
        let runtime =
            ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned()).with_ime_host();
        runtime.init_without_deploy().unwrap();
        let reopened = runtime.create_session().unwrap();
        // Saved radio group (no reset, in save_options): s2t stays selected, others off.
        assert!(!reopened.get_option("s2s"));
        assert!(reopened.get_option("s2t"));
        assert!(!reopened.get_option("s2hk"));
        assert!(!reopened.get_option("s2tw"));
        // Reset radio group (reset: 2): panel chose index 1 (tone_display), survives restart.
        assert!(!reopened.get_option("raw_input"));
        assert!(reopened.get_option("tone_display"));
        assert!(!reopened.get_option("full_pinyin"));
        // Non-saved, non-reset switch reverts to off after restart, matching librime.
        assert!(!reopened.get_option("char_priority"));
        // First key in the restarted session (last_input_state == None) publishes
        // the restarted live state so the App agrees on non-saved switches too.
        assert!(reopened.process_key_result(b'a'.into(), 0).is_some());
        reopened.reset();
        // App agrees with reopened session on every switch.
        let switches = list_schema_switches(&dir).unwrap();
        assert_eq!(switch(&switches, "s2s").value, 1);
        assert_eq!(switch(&switches, "raw_input").value, 1);
        assert_eq!(switch(&switches, "char_priority").value, 0);
        // Reverse direction: App selects s2hk (index 2), session picks it up immediately.
        set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "s2s", 2).unwrap();
        assert!(!reopened.get_option("s2s"));
        assert!(!reopened.get_option("s2t"));
        assert!(reopened.get_option("s2hk"));
        assert!(!reopened.get_option("s2tw"));
        // After a rebuild (last_input_state == None), the first key publishes live switches.
        runtime.reload_without_deploy().unwrap();
        runtime.prewarm(Some(&reopened)).unwrap();
        let live_path = dir.join(".keytao-live-switches.json");
        let _ = std::fs::remove_file(&live_path);
        assert!(!live_path.exists());
        assert!(reopened.process_key_result(b'a'.into(), 0).is_some());
        assert!(
            live_path.exists(),
            "first key after rebuild must publish .keytao-live-switches.json"
        );
        drop(reopened);
        return;
    }

    let (runtime, dir) = fixture_with_config("switch-panel-persist", false, |dir| {
        let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let schema = std::fs::read_to_string(&path).unwrap();
        let wanxiang_switches = concat!(
            "  - options: [s2s, s2t, s2hk, s2tw]\n",
            "    states: [简体, 通繁, 港繁, 臺繁]\n",
            "  - options: [raw_input, tone_display, full_pinyin]\n",
            "    reset: 2\n",
            "    states: [原编码, 有声调, 无声调]\n",
            "  - name: char_priority\n",
            "    states: [词组先, 单字先]\n",
            "engine:\n",
        );
        std::fs::write(&path, schema.replace("engine:\n", wanxiang_switches)).unwrap();
        std::fs::write(
            dir.join("default.yaml"),
            format!(
                "config_version: \"1\"\nschema_list:\n  - schema: {}\nswitcher:\n  hotkeys: [F4]\n  fold_options: false\n  save_options: [s2t, s2hk, s2tw, tone_display, full_pinyin]\n",
                smoke_fixture::SCHEMA_ID
            ),
        )
        .unwrap();
    });
    let session = runtime.create_session().unwrap();
    // Simulate stale multi-on state before panel tap: choosing s2t clears ALL siblings.
    session.set_option("s2hk", true);
    session.set_option("s2tw", true);
    session
        .set_schema_switch_options(&[
            ("s2s".into(), false),
            ("s2hk".into(), false),
            ("s2tw".into(), false),
            ("s2t".into(), true),
        ])
        .unwrap();
    assert!(!session.get_option("s2s"));
    assert!(session.get_option("s2t"));
    assert!(!session.get_option("s2hk"));
    assert!(!session.get_option("s2tw"));

    // Choose index 1 (tone_display) in the reset: 2 group and turn on non-saved char_priority.
    session
        .set_schema_switch_options(&[
            ("raw_input".into(), false),
            ("full_pinyin".into(), false),
            ("tone_display".into(), true),
        ])
        .unwrap();
    session
        .set_schema_switch_options(&[("char_priority".into(), true)])
        .unwrap();

    // App sees the live choices immediately while the session is still open.
    let switches = list_schema_switches(&dir).unwrap();
    assert_eq!(switch(&switches, "s2s").value, 1);
    assert_eq!(switch(&switches, "raw_input").value, 1);
    assert_eq!(switch(&switches, "char_priority").value, 1);

    // Close keyboard (drop session) and reopen in a fresh process.
    drop(session);
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "panel_switch_options_persist_across_restart_and_align_with_app",
            "--nocapture",
        ])
        .env(CHILD_ROOT, &dir)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "child process failed:\n{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn panel_radio_switch_updates_candidates_immediately_and_survives_english_snapshot() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-radio-candidates", false, |dir| {
        let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let schema = std::fs::read_to_string(&path).unwrap();
        let patched = schema
            .replace(
                "engine:\n",
                concat!(
                    "  - options: [full_shape, half_shape_hidden]\n",
                    "    states: [全角]\n",
                    "  - name: hidden_flag\n",
                    "    reset: 0\n",
                    "engine:\n",
                ),
            )
            .replace(
                "    - speller\n",
                "    - speller\n    - punctuator\n",
            )
            .replace(
                "    - fallback_segmentor\n",
                "    - punct_segmentor\n    - fallback_segmentor\n",
            )
            .replace(
                "    - table_translator\n",
                "    - punct_translator\n    - table_translator\n",
            )
            + "punctuator:\n  full_shape:\n    ',': [ '，', '、' ]\n  half_shape:\n    ',': [ ',', ';' ]\n";
        std::fs::write(&path, &patched).unwrap();
        std::fs::write(
            dir.join("easy_en.schema.yaml"),
            patched
                .replace(
                    &format!("schema_id: {}", smoke_fixture::SCHEMA_ID),
                    "schema_id: easy_en",
                )
                .replace("name: KeyTao Smoke", "name: Easy English"),
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            format!(
                "patch:\n  schema_list:\n    - schema: {}\n    - schema: easy_en\n",
                smoke_fixture::SCHEMA_ID
            ),
        )
        .unwrap();
        std::fs::write(dir.join("keytao-ime.json"), br#"{"englishMode":"schema"}"#).unwrap();
    });
    let session = runtime.create_session().unwrap();
    session.select_schema(smoke_fixture::SCHEMA_ID).unwrap();

    // Start composing ',' in half_shape (full_shape=false): candidate is ",".
    let before = session.process_key_result(',' as u32, 0).unwrap();
    assert_eq!(before.state.candidates.first().map(|c| c.text.as_str()), Some(","));

    // Flip radio group via panel API: full_shape=true, half_shape_hidden=false.
    // Candidates update immediately without retyping.
    let after = session
        .set_schema_switch_options(&[
            ("half_shape_hidden".into(), false),
            ("full_shape".into(), true),
        ])
        .unwrap();
    assert_eq!(after.candidates.first().map(|c| c.text.as_str()), Some("，"));
    session.reset();

    // Also turn on an unlabelled hidden flag, then round-trip through English schema.
    session.set_option("hidden_flag", true);
    session.set_english_mode(true).unwrap();
    assert_eq!(session.current_schema().unwrap().id, "easy_en");
    session.set_english_mode(false).unwrap();
    assert_eq!(session.current_schema().unwrap().id, smoke_fixture::SCHEMA_ID);
    assert!(session.get_option("full_shape"));
    assert!(!session.get_option("half_shape_hidden"));
    assert!(session.get_option("hidden_flag"));

    drop(session);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn panel_switch_never_records_ascii_mode_in_request_file() {
    let _serialized = serialized();
    let (runtime, dir) = fixture("switch-panel-no-ascii-mode");
    let session = runtime.create_session().unwrap();
    assert!(!session.is_ascii_mode());

    // 1. Tapping ascii_mode from the panel switches the engine and lets librime
    // handle switcher/save_options, without recording ascii_mode in the request file.
    session
        .set_schema_switch_options(&[("ascii_mode".into(), true)])
        .unwrap();
    assert!(session.is_ascii_mode());
    let request = read_schema_switch_request(&dir).unwrap();
    assert!(
        !request.options.contains_key("ascii_mode"),
        "panel tap must not record ascii_mode in request file: {request:?}"
    );

    // 2. Even if an earlier acknowledged request contained ascii_mode, tapping
    // another switch from the panel must not carry ascii_mode into the request file.
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "ascii_mode", 1).unwrap();
    assert!(session.is_ascii_mode());
    assert!(read_schema_switch_request(&dir)
        .unwrap()
        .options
        .contains_key("ascii_mode"));

    session
        .set_schema_switch_options(&[("mars".into(), false)])
        .unwrap();
    assert!(!session.get_option("mars"));
    assert!(session.is_ascii_mode());
    let request = read_schema_switch_request(&dir).unwrap();
    assert_eq!(request.options.get("mars"), Some(&false));
    assert!(
        !request.options.contains_key("ascii_mode"),
        "panel tap must not carry ascii_mode in request file: {request:?}"
    );

    // 3. Tapping ascii_mode together with another option switches both on the
    // engine but only writes the non-ascii_mode option to the request file.
    session
        .set_schema_switch_options(&[("ascii_mode".into(), true), ("mars".into(), true)])
        .unwrap();
    assert!(session.is_ascii_mode());
    assert!(session.get_option("mars"));
    let request = read_schema_switch_request(&dir).unwrap();
    assert_eq!(request.options.get("mars"), Some(&true));
    assert!(
        !request.options.contains_key("ascii_mode"),
        "combined panel tap must leave ascii_mode out of request file: {request:?}"
    );

    drop(session);
    runtime.shutdown().unwrap();
    let user_yaml = std::fs::read_to_string(dir.join("user.yaml")).unwrap_or_default();
    assert!(
        user_yaml.contains("ascii_mode: true"),
        "librime save_options should still record ascii_mode in user.yaml: {user_yaml}"
    );
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn panel_switch_carry_forward_preserves_other_schema_reset_options() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-carry-other-schema", false, |dir| {
        let a_path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let base = std::fs::read_to_string(&a_path).unwrap();
        let a_schema = base.replace(
            "engine:\n",
            "  - name: only_a_opt\n    reset: 0\n    states: [关A, 开A]\nengine:\n",
        );
        std::fs::write(&a_path, &a_schema).unwrap();
        let b_schema = base
            .replace(smoke_fixture::SCHEMA_ID, "schema_b")
            .replace("KeyTao Smoke", "Schema B")
            .replace(
                "engine:\n",
                "  - name: only_b_opt\n    reset: 0\n    states: [关B, 开B]\nengine:\n",
            );
        std::fs::write(dir.join("schema_b.schema.yaml"), b_schema).unwrap();
        std::fs::write(
            dir.join("schema_b.dict.yaml"),
            std::fs::read_to_string(dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID)))
                .unwrap()
                .replace(smoke_fixture::SCHEMA_ID, "schema_b"),
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            format!(
                "patch:\n  schema_list:\n    - schema: {}\n    - schema: schema_b\n",
                smoke_fixture::SCHEMA_ID
            ),
        )
        .unwrap();
    });

    // Enable only_a_opt on Scheme A via panel.
    let session = runtime.create_session().unwrap();
    session.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
    session
        .set_schema_switch_options(&[("only_a_opt".into(), true)])
        .unwrap();
    assert!(session.get_option("only_a_opt"));
    session.select_schema("schema_b").unwrap();
    drop(session);

    // Reopen keyboard (fresh session on Scheme B) and tap only_b_opt.
    let reopened = runtime.create_session().unwrap();
    assert_eq!(reopened.current_schema().unwrap().id, "schema_b");
    reopened
        .set_schema_switch_options(&[("only_b_opt".into(), true)])
        .unwrap();
    let req = read_schema_switch_request(&dir).unwrap();
    assert_eq!(
        req.options.get("only_a_opt"),
        Some(&true),
        "tapping a switch on Scheme B must not wipe Scheme A's saved option: {req:?}"
    );
    assert_eq!(req.options.get("only_b_opt"), Some(&true));

    // Returning to Scheme A preserves only_a_opt=true.
    reopened.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
    assert!(reopened.get_option("only_a_opt"));

    drop(reopened);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn shared_option_names_across_schemas_never_leave_zero_radio_options_enabled() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-shared-radio-no-zero", false, |dir| {
        let a_path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let base = std::fs::read_to_string(&a_path).unwrap();
        let a_schema = base.replace(
            "engine:\n",
            "  - options: [s2s, s2t]\n    reset: 1\n    states: [简体, 繁体]\nengine:\n",
        );
        std::fs::write(&a_path, &a_schema).unwrap();
        let b_schema = base
            .replace(smoke_fixture::SCHEMA_ID, "schema_b")
            .replace("KeyTao Smoke", "Schema B")
            .replace(
                "engine:\n",
                "  - options: [s2s, s2t, s2hk]\n    reset: 2\n    states: [简体, 繁体, 港繁]\nengine:\n",
            );
        std::fs::write(dir.join("schema_b.schema.yaml"), b_schema).unwrap();
        std::fs::write(
            dir.join("schema_b.dict.yaml"),
            std::fs::read_to_string(dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID)))
                .unwrap()
                .replace(smoke_fixture::SCHEMA_ID, "schema_b"),
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            format!(
                "patch:\n  schema_list:\n    - schema: {}\n    - schema: schema_b\n",
                smoke_fixture::SCHEMA_ID
            ),
        )
        .unwrap();
    });

    // Scheme B selects s2hk, recording {s2s: false, s2t: false, s2hk: true}.
    let session = runtime.create_session().unwrap();
    session.select_schema("schema_b").unwrap();
    session
        .set_schema_switch_options(&[
            ("s2s".into(), false),
            ("s2t".into(), false),
            ("s2hk".into(), true),
        ])
        .unwrap();

    // Switching to Scheme A (which only has [s2s, s2t], reset: 1) must NOT clear
    // both options to false; its reset value (s2t=true) must stand.
    session.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
    assert!(
        session.get_option("s2s") || session.get_option("s2t"),
        "Scheme A radio group must never have zero options enabled"
    );
    assert!(session.get_option("s2t"));
    assert!(!session.get_option("s2s"));

    drop(session);
    // App reading Scheme A with no live session must also see reset: 1 (s2t).
    let _ = std::fs::remove_file(dir.join(".keytao-live-switches.json"));
    let switches = list_schema_switches(&dir).unwrap();
    assert_eq!(switch(&switches, "s2s").value, 1);

    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn f4_choice_overrides_older_app_request_and_temp_english_keeps_snapshot() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-f4-and-temp-en", false, |dir| {
        let default = std::fs::read_to_string(dir.join("default.yaml")).unwrap();
        std::fs::write(
            dir.join("default.yaml"),
            format!("{default}menu:\n  page_size: 20\n"),
        )
        .unwrap();
        let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let base = std::fs::read_to_string(&path).unwrap();
        let patched = base.replace(
            "engine:\n",
            concat!(
                "  - options: [raw_input, tone_display, full_pinyin]\n",
                "    reset: 2\n",
                "    states: [原编码, 有声调, 无声调]\n",
                "engine:\n",
            ),
        );
        std::fs::write(&path, &patched).unwrap();
        std::fs::write(
            dir.join("easy_en.schema.yaml"),
            patched
                .replace(
                    &format!("schema_id: {}", smoke_fixture::SCHEMA_ID),
                    "schema_id: easy_en",
                )
                .replace("KeyTao Smoke", "Easy English"),
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            format!(
                "patch:\n  schema_list:\n    - schema: {}\n    - schema: easy_en\n",
                smoke_fixture::SCHEMA_ID
            ),
        )
        .unwrap();
        std::fs::write(dir.join("keytao-ime.json"), br#"{"englishMode":"schema"}"#).unwrap();
    });

    // App chooses raw_input (index 0) in reset:2 group.
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "raw_input", 0).unwrap();
    let first = runtime.create_session().unwrap();
    let second = runtime.create_session().unwrap();
    assert!(first.get_option("raw_input"));
    assert!(!first.get_option("tone_display"));

    // User chooses tone_display via native F4 menu in session 1; session 2 picks it up live.
    let menu = first.process_key_result(0xffc1, 0).unwrap();
    let idx = menu
        .state
        .candidates
        .iter()
        .position(|c| c.text.contains("有声调"))
        .unwrap_or_else(|| panic!("missing 有声调 in {:?}", menu.state.candidates));
    first.select_candidate_on_page(idx).unwrap();
    assert!(first.get_option("tone_display"));
    assert!(!first.get_option("raw_input"));
    assert!(second.get_option("tone_display"));

    // An in-session toggle (native F4 / scheme hotkey) survives temporary English!
    first.set_option("tone_display", false);
    first.set_option("full_pinyin", true);
    first.set_english_mode(true).unwrap();
    assert_eq!(first.current_schema().unwrap().id, "easy_en");
    first.set_english_mode(false).unwrap();
    assert_eq!(first.current_schema().unwrap().id, smoke_fixture::SCHEMA_ID);
    assert!(
        first.get_option("full_pinyin"),
        "temporary English return must keep snapshot instead of replaying older request"
    );
    assert!(!first.get_option("tone_display"));

    drop((first, second));
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn private_window_panel_choice_is_visible_to_app_and_survives_restart() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_mars_reset("switch-private-panel-persists", true);
    // Start with mars=false (reset: 1 overridden by panel).
    let session = runtime.create_session().unwrap();
    session
        .set_schema_switch_options(&[("mars".into(), false)])
        .unwrap();
    assert_eq!(switch(&list_schema_switches(&dir).unwrap(), "mars").value, 0);

    // Choose mars=true from the panel inside a private window (learning=false).
    session
        .set_input_policy(keytao_core::InputContextPolicy::private())
        .unwrap();
    session
        .set_schema_switch_options(&[("mars".into(), true)])
        .unwrap();
    assert!(session.get_option("mars"));
    // App sees the choice immediately even though the choice happened in a private window.
    assert_eq!(
        switch(&list_schema_switches(&dir).unwrap(), "mars").value,
        1,
        "App must see private-window panel choice at once"
    );
    assert_eq!(
        read_schema_switch_request(&dir).unwrap().options.get("mars"),
        Some(&true)
    );

    // After a restart (reload + new session), the choice is still there.
    drop(session);
    runtime.reload_without_deploy().unwrap();
    let reopened = runtime.create_session().unwrap();
    assert!(reopened.get_option("mars"));
    assert_eq!(switch(&list_schema_switches(&dir).unwrap(), "mars").value, 1);

    drop(reopened);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn panel_switches_during_temporary_english_survive_return_to_chinese() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-during-temp-en", false, |dir| {
        let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let base = std::fs::read_to_string(&path).unwrap();
        let patched = base.replace(
            "engine:\n",
            concat!(
                "  - options: [raw_input, tone_display, full_pinyin]\n",
                "    reset: 2\n",
                "    states: [原编码, 有声调, 无声调]\n",
                "  - name: full_shape\n",
                "    reset: 0\n",
                "    states: [半角, 全角]\n",
                "engine:\n",
            ),
        );
        std::fs::write(&path, &patched).unwrap();
        std::fs::write(
            dir.join("easy_en.schema.yaml"),
            patched
                .replace(
                    &format!("schema_id: {}", smoke_fixture::SCHEMA_ID),
                    "schema_id: easy_en",
                )
                .replace("KeyTao Smoke", "Easy English"),
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            format!(
                "patch:\n  schema_list:\n    - schema: {}\n    - schema: easy_en\n",
                smoke_fixture::SCHEMA_ID
            ),
        )
        .unwrap();
        std::fs::write(dir.join("keytao-ime.json"), br#"{"englishMode":"schema"}"#).unwrap();
    });

    let session = runtime.create_session().unwrap();
    assert_eq!(session.current_schema().unwrap().id, smoke_fixture::SCHEMA_ID);
    assert!(session.get_option("full_pinyin"));
    assert!(!session.get_option("tone_display"));
    assert!(!session.get_option("full_shape"));

    // Panel choice made during temporary English updates the snapshot and survives return.
    session.set_english_mode(true).unwrap();
    assert_eq!(session.current_schema().unwrap().id, "easy_en");
    session
        .set_schema_switch_options(&[
            ("raw_input".into(), false),
            ("tone_display".into(), true),
            ("full_pinyin".into(), false),
            ("full_shape".into(), true),
        ])
        .unwrap();
    session.set_english_mode(false).unwrap();
    assert_eq!(session.current_schema().unwrap().id, smoke_fixture::SCHEMA_ID);
    assert!(
        session.get_option("tone_display"),
        "panel radio choice made during temporary English must survive return"
    );
    assert!(!session.get_option("full_pinyin"));
    assert!(session.get_option("full_shape"));

    drop(session);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn unwritable_applied_file_never_bricks_typing_after_switch_request() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_mars_reset("switch-unwritable-applied", false);
    let session = runtime.create_session().unwrap();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 1).unwrap();
    assert!(session.get_option("mars"));
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 1);

    // Queue a new switch request (gen 2), then make .keytao-schema-switches.applied
    // non-replaceable (a non-empty directory) so persisting .applied fails.
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "mars", 0).unwrap();
    let applied_path = dir.join(SCHEMA_SWITCH_APPLIED_FILE);
    std::fs::remove_file(&applied_path).unwrap();
    std::fs::create_dir(&applied_path).unwrap();
    std::fs::write(applied_path.join("blocker"), b"locked").unwrap();

    // Typing must still succeed and must not brick on the failed .applied write.
    let typed = session.process_key_result(b'a'.into(), 0);
    assert!(
        typed.is_some(),
        "typing must never stop when .keytao-schema-switches.applied cannot be written"
    );
    assert!(!session.get_option("mars"));
    let second = session.process_key_result(b'a'.into(), 0);
    assert!(second.is_some());

    drop(session);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn panel_switch_ignores_unknown_options_and_shows_single_state_toggles() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-unknown-and-single-state", false, |dir| {
        let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let schema = std::fs::read_to_string(&path).unwrap();
        let extra = "  - name: one_label_toggle\n    states: [仅一态]\nengine:\n";
        std::fs::write(&path, schema.replace("engine:\n", extra)).unwrap();
    });
    let session = runtime.create_session().unwrap();

    // Single-state toggle is shown (matching librime has_state_label(option, 0))
    // and can be switched between 0 and 1 via App API.
    let switches = list_schema_switches(&dir).unwrap();
    let one = switch(&switches, "one_label_toggle");
    assert_eq!(one.states, vec!["仅一态"]);
    assert_eq!(one.value, 0);
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "one_label_toggle", 1).unwrap();
    assert!(session.get_option("one_label_toggle"));

    // Unknown/foreign option names passed to set_schema_switch_options must be
    // ignored and must never be written to .keytao-schema-switches.json.
    let huge = "x".repeat(4096);
    assert!(session
        .set_schema_switch_options(&[(huge.clone(), true)])
        .is_none());
    let req = read_schema_switch_request(&dir).unwrap();
    assert!(!req.options.contains_key(&huge));

    // Mixed valid + unknown options: unknown is ignored, valid is applied.
    session
        .set_schema_switch_options(&[(huge.clone(), true), ("mars".into(), true)])
        .unwrap();
    assert!(session.get_option("mars"));
    let req = read_schema_switch_request(&dir).unwrap();
    assert_eq!(req.options.get("mars"), Some(&true));
    assert!(!req.options.contains_key(&huge));

    drop(session);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn app_switch_during_temp_english_does_not_revert_non_reset_chinese_choices() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-r3-f1-temp-en", false, |dir| {
        let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let base = std::fs::read_to_string(&path).unwrap();
        let patched = base.replace(
            "engine:\n",
            concat!(
                "  - options: [s2s, s2t, s2hk]\n",
                "    states: [简体, 通繁, 港繁]\n",
                "  - name: char_priority\n",
                "    states: [词组先, 单字先]\n",
                "  - name: full_shape\n",
                "    states: [半角, 全角]\n",
                "engine:\n",
            ),
        );
        std::fs::write(&path, &patched).unwrap();
        std::fs::write(
            dir.join("easy_en.schema.yaml"),
            base.replace(
                &format!("schema_id: {}", smoke_fixture::SCHEMA_ID),
                "schema_id: easy_en",
            )
            .replace("KeyTao Smoke", "Easy English")
            .replace(
                "engine:\n",
                "  - name: full_shape\n    states: [半角, 全角]\nengine:\n",
            ),
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            format!(
                "patch:\n  schema_list:\n    - schema: {}\n    - schema: easy_en\n",
                smoke_fixture::SCHEMA_ID
            ),
        )
        .unwrap();
        std::fs::write(dir.join("keytao-ime.json"), br#"{"englishMode":"schema"}"#).unwrap();
    });

    // Earlier App set non-reset s2t and char_priority=true.
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "s2s", 1).unwrap();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "char_priority", 1).unwrap();
    let session = runtime.create_session().unwrap();
    assert!(session.get_option("s2t"));
    assert!(session.get_option("char_priority"));

    // User later changed them in Chinese (e.g. librime F4 / hotkey) to s2hk and char_priority=false.
    session.set_option("s2t", false);
    session.set_option("s2hk", true);
    session.set_option("char_priority", false);
    assert!(session.get_option("s2hk"));
    assert!(!session.get_option("char_priority"));

    // Enter temporary English, toggle unrelated full_shape=true in App, and return to Chinese.
    session.set_english_mode(true).unwrap();
    assert_eq!(session.current_schema().unwrap().id, "easy_en");
    set_schema_switch(&dir, "easy_en", "full_shape", 1).unwrap();
    assert!(session.get_option("full_shape"));
    session.set_english_mode(false).unwrap();
    assert_eq!(session.current_schema().unwrap().id, smoke_fixture::SCHEMA_ID);
    assert!(
        session.get_option("s2hk"),
        "non-reset radio s2hk must not revert to stale App s2t"
    );
    assert!(!session.get_option("s2t"));
    assert!(
        !session.get_option("char_priority"),
        "non-reset char_priority=false must not revert to stale App char_priority=true"
    );

    drop(session);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn cross_schema_request_during_temp_english_never_leaves_zero_radio_options_on() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-r3-f2-zero-radio", false, |dir| {
        let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let base = std::fs::read_to_string(&path).unwrap();
        let a_schema = base.replace(
            "engine:\n",
            concat!(
                "  - options: [s2s, s2t]\n",
                "    states: [简体, 繁体]\n",
                "  - name: full_shape\n",
                "    states: [半角, 全角]\n",
                "engine:\n",
            ),
        );
        std::fs::write(&path, &a_schema).unwrap();
        let b_schema = base
            .replace(
                &format!("schema_id: {}", smoke_fixture::SCHEMA_ID),
                "schema_id: schema_b",
            )
            .replace("KeyTao Smoke", "Schema B")
            .replace(
                "engine:\n",
                "  - options: [s2s, s2t, s2hk]\n    states: [简体, 繁体, 港繁]\nengine:\n",
            );
        std::fs::write(dir.join("schema_b.schema.yaml"), b_schema).unwrap();
        std::fs::write(
            dir.join("easy_en.schema.yaml"),
            base.replace(
                &format!("schema_id: {}", smoke_fixture::SCHEMA_ID),
                "schema_id: easy_en",
            )
            .replace("KeyTao Smoke", "Easy English")
            .replace(
                "engine:\n",
                "  - name: full_shape\n    states: [半角, 全角]\nengine:\n",
            ),
        )
        .unwrap();
        std::fs::write(
            dir.join("default.custom.yaml"),
            format!(
                "patch:\n  schema_list:\n    - schema: {}\n    - schema: schema_b\n    - schema: easy_en\n",
                smoke_fixture::SCHEMA_ID
            ),
        )
        .unwrap();
        std::fs::write(dir.join("keytao-ime.json"), br#"{"englishMode":"schema"}"#).unwrap();
    });

    // Scheme B wrote {s2s: false, s2t: false, s2hk: true} to .keytao-schema-switches.json.
    let session = runtime.create_session().unwrap();
    session.select_schema("schema_b").unwrap();
    set_schema_switch(&dir, "schema_b", "s2s", 2).unwrap();
    assert!(session.get_option("s2hk"));
    session.select_schema(smoke_fixture::SCHEMA_ID).unwrap();
    session.set_option("s2s", true);
    session.set_option("s2t", false);
    assert!(session.get_option("s2s"));

    // Enter temporary English, toggle unrelated full_shape=true in App, and return to Scheme A.
    session.set_english_mode(true).unwrap();
    assert_eq!(session.current_schema().unwrap().id, "easy_en");
    set_schema_switch(&dir, "easy_en", "full_shape", 1).unwrap();
    assert!(session.get_option("full_shape"));
    session.set_english_mode(false).unwrap();
    assert_eq!(session.current_schema().unwrap().id, smoke_fixture::SCHEMA_ID);
    assert!(
        session.get_option("s2s"),
        "Scheme A [s2s, s2t] must keep s2s=true instead of leaving zero options on"
    );
    assert!(!session.get_option("s2t"));

    drop(session);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn composing_private_window_switch_preserves_other_window_mars_and_updates_live_file() {
    let _serialized = serialized();
    let (runtime, dir) = fixture_with_config("switch-r3-f3-composing-private", false, |dir| {
        let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
        let base = std::fs::read_to_string(&path).unwrap();
        let patched = base.replace(
            "engine:\n",
            concat!(
                "  - options: [s2s, s2t]\n",
                "    reset: 0\n",
                "    states: [简体, 繁体]\n",
                "  - name: char_priority\n",
                "    states: [词组先, 单字先]\n",
                "engine:\n",
            ),
        );
        std::fs::write(&path, &patched).unwrap();
    });

    let normal = runtime.create_session().unwrap();
    let private = runtime.create_session().unwrap();
    private
        .set_input_policy(keytao_core::InputContextPolicy::private())
        .unwrap();

    // Private window starts composing while mars=false (so its engine lags global.version).
    assert!(private.process_key_result(b'a'.into(), 0).unwrap().accepted);
    assert!(!private.state().preedit.is_empty());

    // Other (normal) window sets mars=true via panel.
    normal
        .set_schema_switch_options(&[("mars".into(), true)])
        .unwrap();
    assert!(normal.get_option("mars"));
    assert_eq!(
        read_schema_switch_request(&dir).unwrap().options.get("mars"),
        Some(&true)
    );

    // While private window is STILL composing with stale mars=false, user picks s2t
    // and non-reset non-saved char_priority=true.
    private
        .set_schema_switch_options(&[("s2s".into(), false), ("s2t".into(), true)])
        .unwrap();
    private
        .set_schema_switch_options(&[("char_priority".into(), true)])
        .unwrap();

    // Saved request file must keep mars=true (never clobbered by composing engine's stale mars=false).
    let req = read_schema_switch_request(&dir).unwrap();
    assert_eq!(
        req.options.get("mars"),
        Some(&true),
        "composing private window must not clobber mars=true in request file: {req:?}"
    );
    assert_eq!(req.options.get("s2t"), Some(&true));

    // App reading live state must see BOTH the other window's mars=1 AND the private
    // window's s2t=1 and non-reset non-saved char_priority=1 at once.
    let switches = list_schema_switches(&dir).unwrap();
    assert_eq!(
        switch(&switches, "mars").value,
        1,
        "App must keep other window's mars=1 in live state"
    );
    assert_eq!(switch(&switches, "s2s").value, 1);
    assert_eq!(
        switch(&switches, "char_priority").value,
        1,
        "App must see private window's non-reset non-saved char_priority=1 in live state"
    );

    // Note 4: toggling ascii_mode alone in private window is also shown immediately in App.
    private
        .set_schema_switch_options(&[("ascii_mode".into(), true)])
        .unwrap();
    let switches = list_schema_switches(&dir).unwrap();
    assert_eq!(switch(&switches, "ascii_mode").value, 1);
    assert!(!read_schema_switch_request(&dir)
        .unwrap()
        .options
        .contains_key("ascii_mode"));

    // After restart, mars=true and s2t=true remain persisted.
    drop((normal, private));
    runtime.reload_without_deploy().unwrap();
    let reopened = runtime.create_session().unwrap();
    assert!(reopened.get_option("mars"));
    assert!(reopened.get_option("s2t"));

    drop(reopened);
    runtime.shutdown().unwrap();
    std::fs::remove_dir_all(dir).unwrap();
}
