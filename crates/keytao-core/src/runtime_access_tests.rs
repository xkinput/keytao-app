//! Exercise reloads and contention with isolated native fixtures and runtime locks.

use super::*;
use serde_yaml::Value;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU8, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

#[path = "../tests/support/smoke_fixture.rs"]
mod smoke_fixture;

thread_local! {
    static ENGINE_CREATION_GATE: std::cell::RefCell<Option<(mpsc::Sender<()>, mpsc::Receiver<()>)>> = const { std::cell::RefCell::new(None) };
    static ENGINE_ACCESS_BUDGET: std::cell::RefCell<Option<(usize, usize)>> = const { std::cell::RefCell::new(None) };
}

pub(super) fn allow_engine_access() -> bool {
    ENGINE_ACCESS_BUDGET.with(|budget| {
        let mut budget = budget.borrow_mut();
        let Some((remaining, attempts)) = budget.as_mut() else {
            return true;
        };
        *attempts += 1;
        if *remaining == 0 {
            return false;
        }
        *remaining -= 1;
        true
    })
}

pub(super) fn pause_engine_creation() {
    ENGINE_CREATION_GATE.with(|gate| {
        if let Some((ready, resume)) = gate.take() {
            ready.send(()).unwrap();
            resume.recv_timeout(Duration::from_secs(10)).unwrap();
        }
    });
}

fn native_fixture(name: &str) -> Option<(ImeRuntime, PathBuf)> {
    const CASE: &str = "KEYTAO_RUNTIME_RELOAD_TEST";
    if std::env::var(CASE).as_deref() != Ok(name) {
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                &format!("runtime_access_tests::{name}"),
                "--nocapture",
            ])
            .env(CASE, name)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        return None;
    }
    let dir = smoke_fixture::scratch_dir(name);
    smoke_fixture::write(&dir).unwrap();
    let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned()).with_ime_host();
    runtime.init().unwrap();
    #[cfg(target_os = "windows")]
    mark_windows_rime_build_repair_complete(&dir).unwrap();
    Some((runtime, dir))
}

#[test]
fn disabled_runtime_releases_its_backend_and_reuses_sessions_when_enabled() {
    let Some((runtime, dir)) =
        native_fixture("disabled_runtime_releases_its_backend_and_reuses_sessions_when_enabled")
    else {
        return;
    };
    let session = runtime.create_session().unwrap();
    let schema = session.state().schema_id;
    assert!(!schema.is_empty());

    let mut reload = ReloadStampGate::new(&dir);
    engine_choice::set_enabled(&dir, false).unwrap();
    assert!(reload.pending().is_some());
    runtime.init().unwrap();
    assert!(!runtime.is_initialized());
    runtime.reload_without_deploy().unwrap();
    assert!(!runtime.is_initialized());
    assert!(session.state().schema_id.is_empty());
    assert!(!session.process_key_result(b'a'.into(), 0).is_some_and(|result| result.accepted));
    for (key, mask) in [(key_policy::XK_F4, 0), (0x60, RIME_MOD_CONTROL)] {
        assert!(session.process_key_result(key, mask).is_none());
    }
    assert!(session.should_forward_consumed_shortcut(0x60, RIME_MOD_CONTROL));
    assert!(session.list_switcher_packages().is_empty());
    runtime.init_without_deploy().unwrap();
    let paused_session = runtime.create_session().unwrap();
    assert!(paused_session.state().schema_id.is_empty());
    assert!(!runtime.prewarm(Some(&paused_session)).unwrap());
    reload.commit(reload.pending().unwrap());

    engine_choice::set_enabled(&dir, true).unwrap();
    assert!(reload.pending().is_some());
    runtime.reload_without_deploy().unwrap();
    assert_eq!(session.state().schema_id, schema);
    assert_eq!(paused_session.state().schema_id, schema);
    assert!(session.process_key_result(b'a'.into(), 0).is_some_and(|result| result.accepted));
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn package_stamp_reloads_live_sessions_and_preserves_each_schema() {
    let Some((runtime, root)) =
        native_fixture("package_stamp_reloads_live_sessions_and_preserves_each_schema")
    else {
        return;
    };
    runtime.shutdown().unwrap();
    std::fs::create_dir(root.join("runtime")).unwrap();
    std::fs::write(
        root.join(RuntimeDirs::MIGRATION_MARKER),
        br#"{"version":1,"runtime_package":"first"}"#,
    )
    .unwrap();
    let first = crate::package_store::root(&root).join("cloud/first/files");
    let addon = crate::package_store::root(&root).join("addons/rime_ice/files");
    for (shared, ids) in [
        (&first, &["keytao_a", "keytao_b"][..]),
        (&addon, &["keytao_c", "keytao_d"][..]),
    ] {
        smoke_fixture::write(shared).unwrap();
        let list = ids
            .iter()
            .map(|id| format!("  - schema: {id}\n"))
            .collect::<String>();
        let hotkeys = if shared == &addon { "[Control+Shift+grave]" } else { "[F4, Control+grave]" };
        std::fs::write(
            shared.join("default.yaml"),
            format!("config_version: '1'\nswitcher:\n  caption: Schemas\n  hotkeys: {hotkeys}\nschema_list:\n{list}"),
        )
        .unwrap();
        std::fs::remove_file(shared.join("default.custom.yaml")).unwrap();
        for extension in ["schema.yaml", "dict.yaml"] {
            let source = shared.join(format!("{}.{extension}", smoke_fixture::SCHEMA_ID));
            let content = std::fs::read_to_string(&source).unwrap();
            for id in ids {
                std::fs::write(
                    shared.join(format!("{id}.{extension}")),
                    content.replace(smoke_fixture::SCHEMA_ID, id),
                )
                .unwrap();
            }
            std::fs::remove_file(source).unwrap();
        }
        let key = shared.parent().unwrap().file_name().unwrap();
        let user = root.join("runtime").join(key);
        std::fs::create_dir_all(&user).unwrap();
        std::fs::write(
            user.join("default.custom.yaml"),
            format!("patch:\n  schema_list:\n{list}"),
        )
        .unwrap();
    }
    let target = |key: &str| isolated_deploy::PackageDeployTarget {
        package_key: key.into(),
        package_name: key.into(),
        materialize_error: None,
        staged_inputs: None,
    };
    isolated_deploy::deploy_packages(
        &root,
        &root,
        None,
        &[target("first"), target("rime_ice")],
        |_| {},
    )
    .unwrap();
    std::fs::write(
        root.join(RuntimeDirs::MIGRATION_MARKER),
        br#"{"version":1,"runtime_package":"first"}"#,
    )
    .unwrap();
    runtime.switch_package("first").unwrap();
    runtime.init_without_deploy().unwrap();
    let session = runtime.create_session().unwrap();
    session.select_schema("keytao_b").unwrap();
    let addon_dirs = RuntimeDirs::for_package(&root, &root, "rime_ice").unwrap();
    let receipt_path = addon_dirs.staging_dir.join(".keytao-desktop-inputs.json");
    let receipt = std::fs::read(&receipt_path).unwrap();
    std::fs::remove_file(&receipt_path).unwrap();
    assert!(session
        .list_switcher_packages()
        .iter()
        .any(|package| package.package_key == "rime_ice" && !package.ready));
    let first_signature = ReloadStamp::current_signature(&root);
    assert_eq!(
        runtime.switch_package("rime_ice"),
        Err("请在键道 App 部署此方案包".into())
    );
    assert_eq!(
        RuntimeDirs::active_package_key(&root).as_deref(),
        Some("first")
    );
    assert_eq!(ReloadStamp::current_signature(&root), first_signature);
    let menu = session.process_key_result(key_policy::XK_F4, 0).unwrap();
    assert!(
        menu.state
            .candidates
            .iter()
            .any(|c| c.text.ends_with(" 未部署")),
        "candidates: {:?}",
        menu.state.candidates
    );
    let unready_idx = menu
        .state
        .candidates
        .iter()
        .position(|c| c.text.ends_with(" 未部署"))
        .unwrap();
    assert_eq!(
        session.select_candidate_on_page(unready_idx).unwrap().schema_id,
        switcher_model::SCHEMA_ID
    );
    session.process_key_result(key_policy::XK_ESCAPE, 0).unwrap();

    std::fs::write(receipt_path, receipt).unwrap();
    let mut gate = ReloadStampGate::new(&root);
    let generation = runtime.generation();
    session.process_key_result(u32::from(b'a'), 0).unwrap();
    let stale = ReloadStamp::write_package(&root, "first").unwrap();
    write_file_atomic(
        &crate::package_store::active_manifest(&root),
        br#"{"active_package":"rime_ice","runtime_migration_version":1}"#,
    )
    .unwrap();
    assert_eq!(ReloadStamp::package_key(&stale).as_deref(), Some("first"));
    let pending = gate.pending().unwrap();
    assert_eq!(
        runtime.reload_without_deploy(),
        Err(PACKAGE_SWITCH_PENDING.into())
    );
    assert_eq!(gate.pending().as_deref(), Some(pending.as_str()));
    assert_eq!(generation, runtime.generation());
    assert_eq!(session.current_schema().unwrap().id, "keytao_b");

    runtime.switch_package("rime_ice").unwrap();
    assert_eq!(
        ReloadStamp::package_key(gate.path()).as_deref(),
        Some("rime_ice")
    );
    assert_eq!(RuntimeDirs::resolve(&root, &root).unwrap(), addon_dirs);
    assert_eq!(session.current_schema().unwrap().id, "keytao_b");
    assert_eq!(generation, runtime.generation());
    let pending = gate.pending().unwrap();
    runtime.reload_without_deploy().unwrap();
    gate.commit(pending);
    assert!(gate.pending().is_none());
    assert!(runtime.generation() > generation);
    assert_eq!(
        rime::initialized_user_dir().unwrap().unwrap(),
        addon_dirs.user_data_dir
    );
    assert_eq!(session.current_schema().unwrap().id, "keytao_c");
    assert!(session.state().preedit.is_empty());
    let configured_hotkey = (0x60, RIME_MOD_CONTROL | RIME_MOD_SHIFT);
    // `rime_ice` only configures `Control+Shift+grave`; bare F4 must pass through.
    let f4_closed = session.process_key_result(key_policy::XK_F4, 0).unwrap();
    assert!(!f4_closed.accepted && !f4_closed.state.is_package_switcher());
    let opened = session
        .process_key_result(configured_hotkey.0, configured_hotkey.1)
        .unwrap();
    assert!(opened.accepted && opened.state.is_package_switcher());
    assert_eq!(opened.state.highlighted_candidate_index, 0);
    assert_eq!(opened.state.candidates[1].text, "中文／中文标点");
    let next = session.process_key_result(0x7e, configured_hotkey.1).unwrap();
    assert!(next.accepted && next.state.is_package_switcher());
    assert_eq!(next.state.highlighted_candidate_index, 1);
    session.process_key_result(key_policy::XK_ESCAPE, 0).unwrap();
    runtime.switch_package("first").unwrap();
    runtime.reload_without_deploy().unwrap();
    assert_eq!(session.current_schema().unwrap().id, "keytao_b");

    use crate::key_policy::{
        candidate_arrow_key, should_bypass_empty_composition, CandidatePanelLayout, XK_DOWN, XK_F4,
        XK_RETURN, XK_UP,
    };
    let menu = session.process_key_result(XK_F4, 0).unwrap();
    assert!(menu.accepted);
    assert_eq!(menu.state.schema_id, switcher_model::SCHEMA_ID);
    assert!(menu.state.is_package_switcher());
    assert_eq!(menu.state.highlighted_candidate_index, 0);
    assert!(!should_bypass_empty_composition(XK_UP, 0, &menu.state));
    assert!(!should_bypass_empty_composition(XK_DOWN, 0, &menu.state));
    assert!(!should_bypass_empty_composition(XK_RETURN, 0, &menu.state));
    assert!(
        session
            .peek_state()
            .candidates
            .iter()
            .all(|c| !c.text.ends_with(" 未部署"))
    );
    let moved_down = session
        .process_key_result(
            candidate_arrow_key(
                XK_DOWN,
                0,
                &session.state(),
                CandidatePanelLayout::Horizontal,
            ),
            0,
        )
        .unwrap();
    assert!(moved_down.accepted);
    assert_eq!(moved_down.state.highlighted_candidate_index, 1);
    let moved_up = session
        .process_key_result(
            candidate_arrow_key(
                XK_UP,
                0,
                &session.state(),
                CandidatePanelLayout::Horizontal,
            ),
            0,
        )
        .unwrap();
    assert!(moved_up.accepted);
    assert_eq!(moved_up.state.highlighted_candidate_index, 0);
    let expanded = session.process_enter().unwrap();
    assert!(expanded.accepted && expanded.state.is_package_switcher());
    assert_eq!(expanded.state.candidates[1].text, "中文 → 西文");
    assert_eq!(expanded.state.candidates[2].text, "西文标点");
    assert_eq!(expanded.state.candidates[3].text, "中文标点 ✓");
    let selected = session.select_candidate_on_page(2).unwrap();
    assert_eq!(selected.schema_id, "keytao_b");
    assert!(session.get_option("punctuation_ascii"));
    assert!(!session.get_option("punctuation_cjk"));
    let ctrl_grave = [(0xffe3, 0), (0x60, RIME_MOD_CONTROL)];
    for highlighted in [0, 1, 2] {
        let result = session.process_keys_result(&ctrl_grave).unwrap();
        assert!(result.accepted && result.state.is_package_switcher());
        assert_eq!(result.state.candidates[1].text, "中文／西文标点");
        assert_eq!(result.state.highlighted_candidate_index, highlighted);
        session
            .process_keys_result(&[
                (0x60, RIME_MOD_CONTROL | RIME_RELEASE_MASK),
                (0xffe3, RIME_RELEASE_MASK),
            ])
            .unwrap();
    }
    session.process_key_result(key_policy::XK_ESCAPE, 0).unwrap();
    let composition = session.process_keys_result(&[(b'a'.into(), 0), (b'a'.into(), 0)]).unwrap();
    assert!(!composition.state.preedit.is_empty());
    let preview = composition.state.commit_preview;
    assert!(!preview.is_empty());
    session.process_key_result(XK_F4, 0).unwrap();
    isolated_deploy::with_isolated_package_lock(&root, || {
        let rejected = session.select_candidate_on_page(4).unwrap();
        assert_eq!(rejected.preedit, composition.state.preedit);
        assert!(rejected.committed.is_none());
        assert_eq!(RuntimeDirs::active_package_key(&root).as_deref(), Some("first"));
        Ok(())
    }).unwrap();
    session.process_key_result(XK_F4, 0).unwrap();
    let generation = runtime.generation();
    let switched = session.select_candidate_on_page(4).unwrap();
    assert_eq!(RuntimeDirs::active_package_key(&root).as_deref(), Some("rime_ice"));
    assert_eq!(switched.schema_id, "keytao_d");
    assert_eq!(switched.committed.as_deref(), Some(preview.as_str()));
    assert!(runtime.generation() > generation);
    assert!(!runtime.reload_without_deploy_changed().unwrap());
    assert_eq!(session.state().schema_id, "keytao_d");
    ReloadStamp::write_package(&root, "rime_ice").unwrap();
    assert!(runtime.reload_without_deploy_changed().unwrap());
    runtime.switch_package("first").unwrap();
    runtime.reload_without_deploy().unwrap();

    let packages = session.list_switcher_packages();
    assert!(packages
        .iter()
        .any(|package| package.package_key == "first" && package.active));
    let other = packages
        .iter()
        .find(|package| package.package_key == "rime_ice")
        .unwrap();
    assert!(other.ready && !other.active);
    assert!(other.schemas.iter().any(|schema| schema.id == "keytao_c"));
    assert_eq!(session.state().schema_id, "keytao_b");
    let pending = session
        .process_keys_result(&[(b'a'.into(), 0), (b'a'.into(), 0)])
        .unwrap();
    assert!(!pending.state.commit_preview.is_empty());
    isolated_deploy::with_isolated_package_lock(&root, || {
        let rejected = session.select_package_schema("rime_ice", "keytao_c").unwrap();
        assert!(!rejected.accepted);
        assert_eq!(rejected.state.preedit, pending.state.preedit);
        assert!(rejected.state.committed.is_none());
        Ok(())
    }).unwrap();
    let selected = session.select_package_schema("rime_ice", "keytao_c").unwrap();
    assert!(selected.accepted);
    assert_eq!(selected.state.schema_id, "keytao_c");
    assert_eq!(
        selected.state.committed.as_deref(),
        Some(pending.state.commit_preview.as_str())
    );
    assert!(session.state().committed.is_none());

    drop(session);
    runtime.shutdown().unwrap();
    let english = crate::package_store::root(&root).join("addons/easy_en/files");
    smoke_fixture::write(&english).unwrap();
    let schema = std::fs::read_to_string(
        english.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID)),
    ).unwrap();
    let schema = schema
        .replace(
            &format!("schema_id: {}", smoke_fixture::SCHEMA_ID),
            "schema_id: easy_en",
        )
        .replace("name: KeyTao Smoke", "name: Easy English");
    std::fs::write(english.join("easy_en.schema.yaml"), schema).unwrap();
    let english_runtime = root.join("runtime/easy_en");
    std::fs::create_dir_all(&english_runtime).unwrap();
    std::fs::write(
        english_runtime.join("default.custom.yaml"),
        "patch:\n  schema_list:\n    - schema: easy_en\n",
    ).unwrap();
    let bundled = root.join("rime-data");
    smoke_fixture::write(&bundled).unwrap();
    let schema_path = bundled.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
    let schema = std::fs::read_to_string(&schema_path).unwrap();
    std::fs::write(schema_path, schema.replace("KeyTao Smoke", "Bundled Chinese")).unwrap();
    let builtin_runtime = root.join("runtime/builtin/keytao");
    std::fs::create_dir_all(&builtin_runtime).unwrap();
    std::fs::copy(bundled.join("default.custom.yaml"), builtin_runtime.join("default.custom.yaml")).unwrap();
    assert!(!switcher_model::has_deployed_builtin(&root, &root));
    isolated_deploy::deploy_packages(
        &root, &root, None, &[target("easy_en"), target("builtin/keytao")], |_| {},
    ).unwrap();
    runtime.init_without_deploy().unwrap();
    let session = runtime.create_session().unwrap();
    let packages = session.list_switcher_packages();
    let english = packages.iter().find(|pkg| pkg.package_key == "easy_en").unwrap();
    assert!(english.ready && english.schemas.iter().any(|schema| schema.id == "easy_en"));
    let menu = session.process_key_result(configured_hotkey.0, configured_hotkey.1).unwrap();
    assert!(menu.state.is_package_switcher());
    let candidates = session.all_candidates_limited(20).unwrap();
    let index = candidates.iter().position(|candidate| candidate.text == "Easy English")
        .unwrap_or_else(|| panic!("missing Easy English in {candidates:?}"));
    assert_eq!(session.select_candidate_global(index).unwrap().schema_id, "easy_en");
    assert_eq!(RuntimeDirs::active_package_key(&root).as_deref(), Some("easy_en"));
    let menu = session.process_key_result(XK_F4, 0).unwrap();
    assert!(menu.state.is_package_switcher());
    let candidates = session.all_candidates_limited(20).unwrap();
    let index = candidates.iter().position(|candidate| candidate.text == "Bundled Chinese")
        .unwrap_or_else(|| panic!("missing deployed builtin in {candidates:?}"));
    assert_eq!(session.select_candidate_global(index).unwrap().schema_id, smoke_fixture::SCHEMA_ID);
    assert_eq!(RuntimeDirs::active_package_key(&root).as_deref(), Some("builtin/keytao"));

    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn key_batch_uses_one_access_and_preserves_an_earlier_commit() {
    let Some((runtime, dir)) =
        native_fixture("key_batch_uses_one_access_and_preserves_an_earlier_commit")
    else {
        return;
    };
    let session = runtime.create_session().unwrap();
    for key in smoke_fixture::CODE.bytes() {
        session.process_key_result(u32::from(key), 0).unwrap();
    }
    ENGINE_ACCESS_BUDGET.with(|budget| *budget.borrow_mut() = Some((1, 0)));
    let result = session.process_keys_result(&[(u32::from(b' '), 0), (0xffe1, RIME_RELEASE_MASK)]);
    let (_, attempts) = ENGINE_ACCESS_BUDGET.with(|budget| budget.borrow_mut().take().unwrap());
    assert_eq!(attempts, 1, "a later key must not reacquire runtime access");
    let result = result.expect("a later access failure must not lose a completed commit");
    assert_eq!(
        result.state.committed.as_deref(),
        Some(smoke_fixture::WORDS[0])
    );
    assert!(result.accepted);
    assert!(result.state.preedit.is_empty());
    drop(session);
    drop(runtime);
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn composing_prediction_publishes_while_engine_is_held_and_checks_live_state() {
    let Some((runtime, dir)) =
        native_fixture("composing_prediction_publishes_while_engine_is_held_and_checks_live_state")
    else {
        return;
    };
    struct ReplyProvider(mpsc::Sender<mpsc::Sender<Vec<PredictionItem>>>);
    impl PredictionProvider for ReplyProvider {
        fn predict(&self, _: &PredictionRequest) -> Result<Vec<PredictionItem>, String> {
            let (reply, items) = mpsc::channel();
            self.0.send(reply).map_err(|error| error.to_string())?;
            items
                .recv_timeout(Duration::from_secs(5))
                .map_err(|error| error.to_string())
        }
    }

    let session = runtime.create_session().unwrap();
    let (requests, received) = mpsc::channel();
    let (callback, arrivals) = mpsc::channel();
    runtime.set_prediction_provider(Some(Arc::new(ReplyProvider(requests))));
    session.set_state_callback(Some(Arc::new(move || {
        let _ = callback.send(());
    })));
    for key in smoke_fixture::CODE.bytes() {
        session.process_key_result(u32::from(key), 0).unwrap();
    }
    let native = session.peek_state();
    let generation = {
        let mut pending = lock_ignore_poison(&session.pending);
        pending.prediction.settings.enabled = true;
        pending.prediction.settings.composing = true;
        pending.prediction.settings.delay_ms = 0;
        pending.prediction.generation
    };
    let queue = |input: &str| {
        let pending = lock_ignore_poison(&session.pending);
        assert_eq!(pending.prediction.generation, generation);
        session.prediction.request_composing(
            &session.pending,
            &pending.prediction,
            native.clone(),
            ComposingSnapshot {
                input: input.to_owned(),
                candidates: vec![smoke_fixture::WORDS[0].to_owned()],
                preedit: None,
                selected_prefix: None,
            },
            prediction::RequestKind::Composing,
        );
    };
    let next_reply = || received.recv_timeout(Duration::from_secs(5)).unwrap();
    let cloud = || {
        vec![PredictionItem {
            text: "cloud".into(),
            kind: PredictionKind::Phrase,
            replace: None,
            delete_chars: None,
            commit_text: None,
        }]
    };

    queue("stale code");
    let stale = next_reply();
    queue(smoke_fixture::CODE);
    stale.send(cloud()).unwrap();
    let stale_page = next_reply();
    arrivals.try_recv().unwrap();
    assert_eq!(session.state().cloud_start, None);

    // Change Rime's page directly so the session generation stays the same.
    assert_eq!(
        session
            .with_engine(|engine| engine.change_page(false))
            .unwrap()
            .page,
        1,
    );
    queue(smoke_fixture::CODE);
    stale_page.send(cloud()).unwrap();
    let current = next_reply();
    arrivals.try_recv().unwrap();
    assert_eq!(session.peek_state().cloud_start, None);

    assert_eq!(
        session
            .with_engine(|engine| engine.change_page(true))
            .unwrap()
            .page,
        0,
    );
    assert_eq!(session.peek_state().cloud_start, None);
    session
        .with_engine(|_| {
            current.send(cloud()).unwrap();
            let deadline = Instant::now() + Duration::from_secs(1);
            while lock_ignore_poison(&session.pending)
                .prediction
                .composing
                .is_none()
            {
                let remaining = deadline
                    .checked_duration_since(Instant::now())
                    .expect("composing reply must publish while the foreground holds the engine");
                arrivals
                    .recv_timeout(remaining)
                    .expect("composing reply must publish while the foreground holds the engine");
            }
        })
        .unwrap();
    assert_eq!(
        session.peek_state().cloud_start,
        Some(smoke_fixture::PAGE_SIZE),
    );

    assert_eq!(
        session
            .with_engine(|engine| engine.change_page(false))
            .unwrap()
            .page,
        1,
    );
    let tab = session.process_key_result(key_policy::XK_TAB, 0).unwrap();
    assert_ne!(tab.state.committed.as_deref(), Some("cloud"));
    assert_eq!(tab.state.cloud_start, None);

    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn lua_file_regeneration_does_not_wait_for_librime() {
    let Some((_runtime, dir)) = native_fixture("lua_file_regeneration_does_not_wait_for_librime")
    else {
        return;
    };
    std::fs::write(
        dir.join(ACTIVE_SCHEME_MANIFEST),
        serde_json::json!({
            "root": dir.canonicalize().unwrap(),
            "packages": {"smoke": {
                "schemas": [smoke_fixture::SCHEMA_ID],
                "rime_lua": "file_only = true\n"
            }}
        })
        .to_string(),
    )
    .unwrap();
    let rime = rime::rime_api_lock();
    let (sent, received) = mpsc::channel();
    let root = dir.clone();
    let worker = std::thread::spawn(move || {
        let result = regenerate_active_rime_lua_for_schema(&root, smoke_fixture::SCHEMA_ID)
            .and_then(|()| regenerate_active_rime_lua(&root));
        let _ = sent.send(result);
    });
    let result = received.recv_timeout(Duration::from_secs(2));
    drop(rime);
    worker.join().unwrap();
    result
        .expect("Lua file regeneration waited for librime")
        .unwrap();
    assert_eq!(
        std::fs::read_to_string(dir.join("rime.lua")).unwrap(),
        "file_only = true\n"
    );
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn schema_lua_switches_reinitialize_before_the_next_key() {
    let Some((runtime, dir)) =
        native_fixture("schema_lua_switches_reinitialize_before_the_next_key")
    else {
        return;
    };
    let ids = [
        "keytao_smoke",
        "keytao_lua_a2",
        "keytao_lua_b",
        "keytao_lua_same",
        "keytao_lua_plain",
    ];
    let list = ids
        .iter()
        .map(|id| format!("    - schema: {id}\n"))
        .collect::<String>();
    std::fs::write(dir.join("default.yaml"), format!("config_version: '2'\nswitcher:\n  caption: Schemas\n  hotkeys: [F4]\n  save_options: []\nschema_list:\n{list}")).unwrap();
    std::fs::write(
        dir.join("default.custom.yaml"),
        format!("patch:\n  switcher/hotkeys: [F4]\n  schema_list:\n{list}"),
    )
    .unwrap();
    for id in ids {
        let global = if id.ends_with("plain") {
            ""
        } else {
            "    - lua_translator@probe_global\n"
        };
        std::fs::write(dir.join(format!("{id}.schema.yaml")), format!("schema:\n  schema_id: {id}\n  name: {id}\n  version: '1'\nswitches:\n  - name: ascii_mode\n    reset: 0\nengine:\n  processors: [ascii_composer, speller, express_editor]\n  segmentors: [ascii_segmentor, abc_segmentor, fallback_segmentor]\n  translators:\n{global}    - lua_translator@*probe\nspeller:\n  alphabet: a\n")).unwrap();
    }
    let lua = |label| {
        format!(
            "function probe_global(input, seg) yield(Candidate('probe',seg.start,seg._end,'{label}-GLOBAL','')) end\n"
        )
    };
    for (key, label) in [("a", "A"), ("b", "B"), ("same", "B"), ("plain", "PLAIN")] {
        let source = dir.join(format!(".keytao-package-lua/{key}/lua"));
        std::fs::create_dir_all(&source).unwrap();
        let source = if matches!(key, "b" | "same") {
            source.join("probe/init.lua")
        } else {
            source.join("probe.lua")
        };
        std::fs::create_dir_all(source.parent().unwrap()).unwrap();
        std::fs::write(source, format!("return function(input, seg) yield(Candidate('probe',seg.start,seg._end,'{label}-MODULE','')) end\n")).unwrap();
    }
    let package = |key: &str, schemas: &[&str], content: Option<String>| {
        let module = if matches!(key, "b" | "same") {
            "lua/probe/init.lua"
        } else {
            "lua/probe.lua"
        };
        serde_json::json!({"schemas": schemas, "rime_lua": content, "lua_files": {module: format!(".keytao-package-lua/{key}/{module}")}})
    };
    let marker = serde_json::json!({"root": dir.canonicalize().unwrap(), "packages": {
        "a": package("a", &ids[..2], Some(lua("A"))),
        "b": package("b", &ids[2..3], Some(lua("B"))),
        "same": package("same", &ids[3..4], Some(lua("B"))),
        "plain": package("plain", &ids[4..], None)
    }});
    std::fs::write(dir.join(ACTIVE_SCHEME_MANIFEST), marker.to_string()).unwrap();
    persist_selected_schema(&dir, ids[0]).unwrap();
    runtime.reload().unwrap();
    // Keep this fixture independent of librime's second-resolution source timestamps.
    let path = dir.join("build/default.yaml");
    let mut config: Value = serde_yaml::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    config["switcher"] =
        serde_yaml::from_str("caption: Schemas\nhotkeys: [F4]\nsave_options: []\n").unwrap();
    std::fs::write(path, serde_yaml::to_string(&config).unwrap()).unwrap();
    runtime.reload_without_deploy().unwrap();
    let session = runtime.create_session().unwrap();
    let peer = runtime.create_session().unwrap();
    let candidates = |session: &ImeRuntimeSession| {
        runtime.prewarm(Some(session)).unwrap();
        session.reset().unwrap();
        session
            .process_key_result(b'a' as u32, 0)
            .unwrap()
            .state
            .candidates
            .into_iter()
            .map(|candidate| candidate.text)
            .collect::<Vec<_>>()
    };
    assert_eq!(candidates(&session), ["A-GLOBAL", "A-MODULE"]);
    session.reset().unwrap();
    let generation = runtime.generation();
    session.select_schema(ids[1]).unwrap();
    assert_eq!(runtime.generation(), generation);
    let deployed = ReloadStamp::signature_at(&dir.join("build").join(DEPLOYED_FILE));
    request_schema(&dir, ids[2]).unwrap();
    ReloadStamp::write_schema(&dir).unwrap();
    runtime.reload_without_deploy().unwrap();
    assert!(runtime.generation() > generation);
    assert_eq!(session.current_schema().unwrap().id, ids[2]);
    assert_eq!(peer.current_schema().unwrap().id, ids[2]);
    assert_eq!(candidates(&session), ["B-GLOBAL", "B-MODULE"]);
    session.reset().unwrap();
    let generation = runtime.generation();
    session.select_schema(ids[3]).unwrap();
    assert_eq!(
        runtime.generation(),
        generation,
        "identical effective Lua reloaded"
    );
    session.select_schema(ids[4]).unwrap();
    assert!(runtime.generation() > generation);
    assert_eq!(session.current_schema().unwrap().id, ids[4]);
    assert_eq!(candidates(&session), ["PLAIN-MODULE"]);
    assert!(std::fs::read(dir.join("rime.lua"))
        .unwrap_or_default()
        .is_empty());
    assert_eq!(
        ReloadStamp::signature_at(&dir.join("build").join(DEPLOYED_FILE)),
        deployed
    );
    session.reset().unwrap();
    let menu = session.process_key_result(0xffc1, 0).unwrap().state;
    assert!(!menu.candidates.is_empty(), "{menu:?}");
    let index = menu
        .candidates
        .iter()
        .position(|candidate| candidate.text.contains(ids[2]))
        .unwrap();
    session
        .process_key_result(b'1' as u32 + index as u32, 0)
        .unwrap();
    assert_eq!(session.current_schema().unwrap().id, ids[2]);
    assert_eq!(candidates(&session), ["B-GLOBAL", "B-MODULE"]);
    session.reset().unwrap();
    let snapshot = dir.join(".keytao-package-lua/a/lua/probe.lua");
    let snapshot_bytes = std::fs::read(&snapshot).unwrap();
    let lua_bytes = std::fs::read(dir.join("rime.lua")).unwrap();
    std::fs::remove_file(&snapshot).unwrap();
    request_schema(&dir, ids[0]).unwrap();
    let generation = runtime.generation();
    assert_eq!(candidates(&session), ["B-GLOBAL", "B-MODULE"]);
    let deferred = lock_ignore_poison(&PROCESS_RIME.lua_retry_after).clone();
    assert!(deferred.is_some());
    assert_eq!(candidates(&session), ["B-GLOBAL", "B-MODULE"]);
    assert_eq!(*lock_ignore_poison(&PROCESS_RIME.lua_retry_after), deferred);
    assert_eq!(runtime.generation(), generation);
    assert_eq!(std::fs::read(dir.join("rime.lua")).unwrap(), lua_bytes);
    assert!(schema_switch_request::pending_for_process(&dir)
        .unwrap()
        .is_some());
    let during_failure = runtime.create_session().unwrap();
    assert_eq!(during_failure.current_schema().unwrap().id, ids[2]);
    assert_eq!(candidates(&during_failure), ["B-GLOBAL", "B-MODULE"]);
    assert!(schema_switch_request::pending_for_process(&dir)
        .unwrap()
        .is_some());
    drop(during_failure);
    std::fs::write(snapshot, snapshot_bytes).unwrap();
    *lock_ignore_poison(&PROCESS_RIME.lua_retry_after) =
        Some((dir.clone(), Instant::now() - Duration::from_secs(1)));
    assert_eq!(session.current_schema().unwrap().id, ids[0]);
    assert_eq!(candidates(&session), ["A-GLOBAL", "A-MODULE"]);
    assert!(schema_switch_request::pending_for_process(&dir)
        .unwrap()
        .is_none());
    session.reset().unwrap();
    session.select_schema(ids[2]).unwrap();
    let marker_bytes = std::fs::read(dir.join(ACTIVE_SCHEME_MANIFEST)).unwrap();
    let completed = session.with_engine_access(true, false, |_, _, _, _, _| {
        std::fs::write(dir.join(ACTIVE_SCHEME_MANIFEST), "invalid").unwrap();
        rime_lua::RELOAD_PENDING.store(true, Ordering::Release);
        "committed"
    });
    assert_eq!(
        completed,
        Some("committed"),
        "post-action reload discarded completed output"
    );
    assert!(session.process_key_result(b'a' as u32, 0).is_some());
    std::fs::write(dir.join(ACTIVE_SCHEME_MANIFEST), marker_bytes).unwrap();
    session.select_schema(ids[0]).unwrap();
    assert_eq!(candidates(&session), ["A-GLOBAL", "A-MODULE"]);
    session.reset().unwrap();
    session.select_schema(ids[2]).unwrap();
    runtime.prewarm(Some(&session)).unwrap();
    session.state();
    session.reset().unwrap();
    let user_bytes = std::fs::read(dir.join("user.yaml")).unwrap();
    let current_schema = dir.join(".keytao-current-schema");
    std::fs::remove_file(&current_schema).unwrap();
    // Linux librime must still be able to read user.yaml when rebuilding sessions.
    std::fs::create_dir(&current_schema).unwrap();
    session.select_schema(ids[0]).unwrap();
    let retry = Some((dir.clone(), ids[0].to_owned()));
    assert_eq!(*lock_ignore_poison(&rime_lua::SAVE_RETRY), retry);
    // Keep the old on-disk selection so the rebuild must honor the pending save.
    std::fs::write(dir.join("user.yaml"), &user_bytes).unwrap();
    let key = session
        .process_key_result(b'a' as u32, 0)
        .expect("selection persistence failure stopped typing");
    assert!(key.accepted);
    assert_eq!(key.state.schema_id, ids[0]);
    assert_eq!(candidates(&session), ["A-GLOBAL", "A-MODULE"]);
    assert_eq!(*lock_ignore_poison(&rime_lua::SAVE_RETRY), retry);
    std::fs::remove_dir(&current_schema).unwrap();
    *lock_ignore_poison(&PROCESS_RIME.lua_retry_after) = None;
    runtime.prewarm(Some(&session)).unwrap();
    assert!(session.try_finish_lua_reload());
    assert!(lock_ignore_poison(&rime_lua::SAVE_RETRY).is_none());
    assert_eq!(std::fs::read_to_string(&current_schema).unwrap(), ids[0]);
    let user: Value =
        serde_yaml::from_slice(&std::fs::read(dir.join("user.yaml")).unwrap()).unwrap();
    assert_eq!(
        user["var"]["previously_selected_schema"].as_str(),
        Some(ids[0])
    );
    assert_eq!(session.current_schema().unwrap().id, ids[0]);
    assert_eq!(candidates(&session), ["A-GLOBAL", "A-MODULE"]);
    session.reset().unwrap();
    session.select_schema(ids[2]).unwrap();
    drop((session, peer));
    // A fresh process must repair a stale A snapshot before initializing B.
    std::fs::write(dir.join("rime.lua"), lua("A")).unwrap();
    persist_selected_schema(&dir, ids[2]).unwrap();
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "runtime_access_tests::persisted_schema_selects_lua_before_startup",
            "--nocapture",
        ])
        .env("KEYTAO_LUA_STARTUP_ROOT", &dir)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    let stale = runtime.create_session().unwrap();
    let other_dir = smoke_fixture::scratch_dir("lua-stale-session");
    smoke_fixture::write(&other_dir).unwrap();
    let other =
        ImeRuntime::with_dirs(&other_dir, other_dir.to_string_lossy().into_owned()).with_ime_host();
    other.init().unwrap();
    rime_lua::RELOAD_PENDING.store(true, Ordering::Release);
    assert!(stale.state().schema_id.is_empty());
    assert_eq!(
        lock_ignore_poison(&PROCESS_RIME.initialized)
            .as_ref()
            .unwrap()
            .user,
        other_dir
    );
    rime_lua::RELOAD_PENDING.store(false, Ordering::Release);
    runtime.shutdown().unwrap();
    assert!(other.is_initialized());
    other.shutdown().unwrap();
    assert!(!other.is_initialized());
    drop(stale);
    std::fs::remove_dir_all(other_dir).unwrap();
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn lua_regeneration_errors_do_not_block_startup_or_reload() {
    let Some((runtime, dir)) =
        native_fixture("lua_regeneration_errors_do_not_block_startup_or_reload")
    else {
        return;
    };
    std::fs::write(dir.join("rime.lua"), "last_good = true\n").unwrap();
    std::fs::write(dir.join(ACTIVE_SCHEME_MANIFEST), "invalid").unwrap();
    // Exercise setup in a fresh process, independently from the reinitialize path.
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "runtime_access_tests::lua_regeneration_startup_child",
            "--nocapture",
        ])
        .env("KEYTAO_LUA_FAILURE_ROOT", &dir)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    reinitialize(
        dir.to_string_lossy().into_owned(),
        dir.to_string_lossy().into_owned(),
    )
    .unwrap();
    let session = runtime.create_session().unwrap();
    assert_eq!(session.current_schema().unwrap().name, "KeyTao Smoke");
    let schema_path = dir.join(format!("build/{}.schema.yaml", smoke_fixture::SCHEMA_ID));
    let mut schema: Value = serde_yaml::from_slice(&std::fs::read(&schema_path).unwrap()).unwrap();
    schema["schema"]["name"] = Value::String("Reloaded Smoke".into());
    std::fs::write(schema_path, serde_yaml::to_string(&schema).unwrap()).unwrap();
    ReloadStamp::write(&dir).unwrap();
    let generation = runtime.generation();
    runtime.reload_without_deploy().unwrap();
    assert!(
        runtime.generation() > generation,
        "deployment reload was skipped"
    );
    assert_eq!(session.current_schema().unwrap().name, "Reloaded Smoke");
    assert!(session.process_key_result(b'a' as u32, 0).is_some());
    assert_eq!(
        std::fs::read_to_string(dir.join("rime.lua")).unwrap(),
        "last_good = true\n"
    );
    drop(session);
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn lua_regeneration_startup_child() {
    let Ok(dir) = std::env::var("KEYTAO_LUA_FAILURE_ROOT") else {
        return;
    };
    let runtime = ImeRuntime::with_dirs(&dir, dir.clone()).with_ime_host();
    runtime.init_without_deploy().unwrap();
    let session = runtime.create_session().unwrap();
    assert!(session.process_key_result(b'a' as u32, 0).is_some());
}

#[test]
fn persisted_schema_selects_lua_before_startup() {
    let Ok(dir) = std::env::var("KEYTAO_LUA_STARTUP_ROOT") else {
        return;
    };
    let runtime = ImeRuntime::with_dirs(&dir, dir.clone()).with_ime_host();
    let snapshot = Path::new(&dir).join(".keytao-package-lua/b/lua/probe/init.lua");
    let bytes = std::fs::read(&snapshot).unwrap();
    std::fs::remove_file(&snapshot).unwrap();
    runtime.init_without_deploy().unwrap();
    let session = runtime.create_session().unwrap();
    assert_eq!(session.current_schema().unwrap().id, "keytao_lua_b");
    std::fs::write(snapshot, bytes).unwrap();
    *lock_ignore_poison(&PROCESS_RIME.lua_retry_after) = None;
    runtime.prewarm(Some(&session)).unwrap();
    let texts: Vec<_> = session
        .process_key_result(b'a' as u32, 0)
        .unwrap()
        .state
        .candidates
        .into_iter()
        .map(|candidate| candidate.text)
        .collect();
    assert_eq!(texts, ["B-GLOBAL", "B-MODULE"]);
}

#[test]
fn plain_reload_prewarm_rebuilds_focused_then_other_sessions() {
    let Some((runtime, dir)) =
        native_fixture("plain_reload_prewarm_rebuilds_focused_then_other_sessions")
    else {
        return;
    };
    let sessions: Vec<_> = (0..3).map(|_| runtime.create_session().unwrap()).collect();
    sessions[0].set_ascii_mode(true).unwrap();
    let previous = runtime.generation();
    runtime.reload_without_deploy().unwrap();
    assert!(runtime.generation() > previous);
    assert!(
        sessions
            .iter()
            .all(|session| lock_ignore_poison(&session.inner).engine.is_none()),
        "plain reload eagerly rebuilt a session"
    );
    let (ready, started) = mpsc::channel();
    let (resume, resumed) = mpsc::channel();
    let worker_runtime = runtime.clone();
    let focused = sessions[2].clone();
    let worker = std::thread::spawn(move || {
        ENGINE_CREATION_GATE.with(|gate| *gate.borrow_mut() = Some((ready, resumed)));
        worker_runtime.prewarm(Some(&focused)).unwrap();
    });
    started.recv_timeout(Duration::from_secs(5)).unwrap();
    assert!(
        try_lock_ignore_poison(&sessions[2].inner).is_none(),
        "focused session was not rebuilt first"
    );
    assert!(lock_ignore_poison(&sessions[0].inner).engine.is_none());
    resume.send(()).unwrap();
    worker.join().unwrap();
    // A gate on the UI thread must never be reached after the worker warmed it.
    let (ready, unexpected) = mpsc::channel();
    let (_resume, resumed) = mpsc::channel();
    ENGINE_CREATION_GATE.with(|gate| *gate.borrow_mut() = Some((ready, resumed)));
    assert!(
        sessions[0]
            .process_key_result(b'a' as u32, 0)
            .unwrap()
            .state
            .ascii_mode
    );
    ENGINE_CREATION_GATE.with(|gate| *gate.borrow_mut() = None);
    assert!(unexpected.try_recv().is_err());
    for session in &sessions {
        let inner = lock_ignore_poison(&session.inner);
        assert!(inner.engine.is_some());
        assert_eq!(inner.generation, runtime.generation());
    }
    drop(sessions);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn a_switch_reload_rebuilds_every_session_before_acknowledging() {
    let Some((runtime, dir)) =
        native_fixture("a_switch_reload_rebuilds_every_session_before_acknowledging")
    else {
        return;
    };
    let sessions: Vec<_> = (0..3).map(|_| runtime.create_session().unwrap()).collect();
    set_schema_switch(&dir, smoke_fixture::SCHEMA_ID, "ascii_mode", 1).unwrap();
    runtime.reload_without_deploy().unwrap();
    assert_eq!(schema_switch_applied_generation(&dir).unwrap(), 1);
    for session in &sessions {
        let inner = lock_ignore_poison(&session.inner);
        assert_eq!(inner.generation, runtime.generation());
        assert!(inner
            .engine
            .as_ref()
            .expect("acknowledged before rebuilding")
            .is_ascii_mode());
    }
    drop(sessions);
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn f4_schema_calls_and_creation_wait_for_another_sessions_rebuild() {
    let Some((runtime, dir)) =
        native_fixture("f4_schema_calls_and_creation_wait_for_another_sessions_rebuild")
    else {
        return;
    };
    let first = runtime.create_session().unwrap();
    let second = runtime.create_session().unwrap();
    let path = dir.join("build/default.yaml");
    let mut config: Value = serde_yaml::from_slice(&std::fs::read(&path).unwrap()).unwrap();
    config["switcher"] =
        serde_yaml::from_str("caption: Schemas\nhotkeys: [F4]\nsave_options: []\n").unwrap();
    std::fs::write(path, serde_yaml::to_string(&config).unwrap()).unwrap();
    for creating in [false, true] {
        for operation in 0..4 {
            runtime.reload_without_deploy().unwrap();
            let (ready, started) = mpsc::channel();
            let (resume, resumed) = mpsc::channel();
            let (finished, completion) = mpsc::channel();
            let worker_runtime = runtime.clone();
            let worker_session = first.clone();
            let worker = std::thread::spawn(move || {
                ENGINE_CREATION_GATE.with(|gate| *gate.borrow_mut() = Some((ready, resumed)));
                let result = if creating {
                    worker_runtime.create_session().map(Some)
                } else {
                    worker_runtime.prewarm(Some(&worker_session)).map(|_| None)
                };
                finished.send(result).unwrap();
            });
            started.recv_timeout(Duration::from_secs(5)).unwrap();
            let initialized_free = try_lock_ignore_poison(&PROCESS_RIME.initialized).is_some();
            let (sent, received) = mpsc::channel();
            let (calling, called) = mpsc::channel();
            let ui_runtime = runtime.clone();
            let ui_session = second.clone();
            let ui = std::thread::spawn(move || {
                calling.send(()).unwrap();
                let result = match operation {
                    0 => ui_session
                        .process_key_result(key_policy::XK_F4, 0)
                        .is_some_and(|result| {
                            result.accepted && result.state.schema_id == ".default"
                        }),
                    1 => ui_session.list_schemas().is_some_and(|schemas| {
                        schemas
                            .iter()
                            .any(|schema| schema.id == smoke_fixture::SCHEMA_ID)
                    }),
                    2 => ui_runtime
                        .create_session()
                        .is_ok_and(|session| lock_ignore_poison(&session.inner).engine.is_some()),
                    _ => ui_session.state().schema_id == smoke_fixture::SCHEMA_ID,
                };
                sent.send(result).unwrap();
            });
            called.recv_timeout(Duration::from_secs(1)).unwrap();
            let early = received.recv_timeout(Duration::from_millis(200));
            resume.send(()).unwrap();
            let _created = completion
                .recv_timeout(Duration::from_secs(5))
                .expect("engine build deadlocked with a waiting session")
                .unwrap();
            worker.join().unwrap();
            let waited = matches!(early, Err(mpsc::RecvTimeoutError::Timeout));
            let result = early.unwrap_or_else(|_| {
                received
                    .recv_timeout(Duration::from_secs(5))
                    .expect("session operation did not resume after rebuild")
            });
            ui.join().unwrap();
            assert!(initialized_free, "session build held the directory mutex");
            assert!(
                waited,
                "operation {operation} finished before rebuild (creating={creating})"
            );
            assert!(
                result,
                "operation {operation} failed after rebuild (creating={creating})"
            );
        }
    }
    drop((first, second));
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn key_on_another_session_waits_for_prewarm_and_gets_candidates() {
    let Some((runtime, dir)) =
        native_fixture("key_on_another_session_waits_for_prewarm_and_gets_candidates")
    else {
        return;
    };
    let focused = runtime.create_session().unwrap();
    let session = runtime.create_session().unwrap();
    runtime.reload_without_deploy().unwrap();
    let (ready, started) = mpsc::channel();
    let (resume, resumed) = mpsc::channel();
    let (finished, completion) = mpsc::channel();
    let worker_runtime = runtime.clone();
    let worker_focused = focused.clone();
    let worker = std::thread::spawn(move || {
        ENGINE_CREATION_GATE.with(|gate| *gate.borrow_mut() = Some((ready, resumed)));
        finished
            .send(worker_runtime.prewarm(Some(&worker_focused)))
            .unwrap();
    });
    started.recv_timeout(Duration::from_secs(5)).unwrap();
    let (sent, received) = mpsc::channel();
    let (calling, called) = mpsc::channel();
    let key_session = session.clone();
    let key = std::thread::spawn(move || {
        calling.send(()).unwrap();
        let first = key_session.process_key_result(b'a' as u32, 0);
        let second = key_session.process_key_result(b'a' as u32, 0);
        sent.send((first, second)).unwrap();
    });
    called.recv_timeout(Duration::from_secs(1)).unwrap();
    let early = received.recv_timeout(Duration::from_millis(200));
    resume.send(()).unwrap();
    completion
        .recv_timeout(Duration::from_secs(5))
        .expect("prewarm deadlocked with a waiting key")
        .unwrap();
    worker.join().unwrap();
    let waited = matches!(early, Err(mpsc::RecvTimeoutError::Timeout));
    let (first, second) = early.unwrap_or_else(|_| {
        received
            .recv_timeout(Duration::from_secs(5))
            .expect("key did not resume after prewarm")
    });
    key.join().unwrap();
    assert!(
        waited,
        "another session processed keys before prewarm finished"
    );
    let first = first.expect("first key was forwarded to the host");
    let second = second.expect("second key was forwarded to the host");
    assert!(first.accepted && second.accepted);
    assert!(first.state.committed.is_none() && second.state.committed.is_none());
    assert_eq!(first.state.preedit, "a");
    assert_eq!(second.state.preedit, smoke_fixture::CODE);
    assert_eq!(second.state.candidates[0].text, smoke_fixture::WORDS[0]);
    drop((focused, session));
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn failed_prewarm_key_rebuilds_engine_and_gets_candidates() {
    let Some((runtime, dir)) =
        native_fixture("failed_prewarm_key_rebuilds_engine_and_gets_candidates")
    else {
        return;
    };
    let session = runtime.create_session().unwrap();
    runtime.reload_without_deploy().unwrap();
    let compiled = dir.join(format!("build/{}.schema.yaml", smoke_fixture::SCHEMA_ID));
    let bytes = std::fs::read(&compiled).unwrap();
    std::fs::remove_file(&compiled).unwrap();
    assert!(runtime.prewarm(Some(&session)).is_err());
    assert!(lock_ignore_poison(&session.inner).engine.is_none());
    std::fs::write(&compiled, bytes).unwrap();
    let first = session.process_key_result(b'a' as u32, 0).unwrap();
    assert!(first.accepted);
    assert!(
        first.state.committed.is_none(),
        "failed prewarm committed raw input"
    );
    assert_eq!(first.state.preedit, "a");
    let second = session.process_key_result(b'a' as u32, 0).unwrap();
    assert!(second.accepted);
    assert!(second.state.committed.is_none());
    assert_eq!(second.state.preedit, smoke_fixture::CODE);
    assert_eq!(second.state.candidates[0].text, smoke_fixture::WORDS[0]);
    assert!(lock_ignore_poison(&session.inner).engine.is_some());
    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn key_during_prewarm_never_commits_raw_text() {
    let Some((runtime, dir)) = native_fixture("key_during_prewarm_never_commits_raw_text") else {
        return;
    };
    let session = runtime.create_session().unwrap();
    session.process_key_result(b'a' as u32, 0).unwrap();
    runtime.reload_without_deploy().unwrap();
    let (ready, started) = mpsc::channel();
    let (resume, resumed) = mpsc::channel();
    let (finished, completion) = mpsc::channel();
    let worker_runtime = runtime.clone();
    let focused = session.clone();
    let worker = std::thread::spawn(move || {
        ENGINE_CREATION_GATE.with(|gate| *gate.borrow_mut() = Some((ready, resumed)));
        finished
            .send(worker_runtime.prewarm(Some(&focused)))
            .unwrap();
    });
    started.recv_timeout(Duration::from_secs(5)).unwrap();
    let (sent, received) = mpsc::channel();
    let (calling, called) = mpsc::channel();
    let key_session = session.clone();
    let key = std::thread::spawn(move || {
        calling.send(()).unwrap();
        sent.send(key_session.process_key_result(b'a' as u32, 0))
            .unwrap();
    });
    called.recv_timeout(Duration::from_secs(1)).unwrap();
    let early = received.recv_timeout(Duration::from_millis(200));
    resume.send(()).unwrap();
    completion
        .recv_timeout(Duration::from_secs(5))
        .expect("prewarm deadlocked with a waiting key")
        .unwrap();
    worker.join().unwrap();
    let result = early
        .unwrap_or_else(|_| received.recv_timeout(Duration::from_secs(5)).unwrap())
        .expect("key was forwarded to the host");
    key.join().unwrap();
    assert!(result.accepted);
    assert!(
        result.state.committed.is_none(),
        "key during prewarm committed raw input: {:?}",
        result.state.committed
    );
    assert_eq!(result.state.preedit, "a");
    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn busy_policy_change_cannot_restore_sensitive_composition() {
    let Some((runtime, dir)) =
        native_fixture("busy_policy_change_cannot_restore_sensitive_composition")
    else {
        return;
    };
    let session = runtime.create_session().unwrap();
    session.process_key_result(b'a' as u32, 0).unwrap();
    let (ready, started) = mpsc::channel();
    let (resume, resumed) = mpsc::channel();
    let worker_session = session.clone();
    let worker = std::thread::spawn(move || {
        worker_session
            .with_engine(|engine| {
                ready.send(()).unwrap();
                resumed.recv_timeout(Duration::from_secs(5)).unwrap();
                engine.state()
            })
            .unwrap();
    });
    started.recv_timeout(Duration::from_secs(1)).unwrap();
    assert!(session
        .set_input_policy(InputContextPolicy::sensitive())
        .is_none());
    assert!(session
        .set_input_policy(InputContextPolicy::default())
        .is_none());
    resume.send(()).unwrap();
    worker.join().unwrap();
    let result = session.process_key_result(b'b' as u32, 0).unwrap();
    assert!(result.state.committed.is_none());
    assert_eq!(result.state.preedit, "b");
    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn prewarm_reports_only_actual_rebuilds() {
    let Some((runtime, dir)) = native_fixture("prewarm_reports_only_actual_rebuilds") else {
        return;
    };
    let session = runtime.create_session().unwrap();
    assert!(!runtime.prewarm(Some(&session)).unwrap());
    runtime.reload_without_deploy().unwrap();
    assert!(runtime.prewarm(Some(&session)).unwrap());
    assert!(!runtime.prewarm(Some(&session)).unwrap());
    std::fs::write(
        dir.join(ACTIVE_SCHEME_MANIFEST),
        serde_json::json!({"root": dir.canonicalize().unwrap(), "packages": {"smoke": {
            "schemas": [smoke_fixture::SCHEMA_ID], "rime_lua": "prewarm_reloaded = true\n"
        }}})
        .to_string(),
    )
    .unwrap();
    schema_switch_request::request_schema(&dir, smoke_fixture::SCHEMA_ID).unwrap();
    rime_lua::RELOAD_PENDING.store(true, Ordering::Release);
    assert!(runtime.prewarm(Some(&session)).unwrap());
    assert!(!runtime.prewarm(Some(&session)).unwrap());
    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

#[test]
fn deployment_keeps_new_and_rebuilt_sessions_composing() {
    let Some((runtime, dir)) =
        native_fixture("deployment_keeps_new_and_rebuilt_sessions_composing")
    else {
        return;
    };
    let dropped = runtime.create_session().unwrap();
    runtime.reload_without_deploy().unwrap();
    assert!(lock_ignore_poison(&dropped.inner).engine.is_none());
    let session = runtime.create_session().unwrap();
    let generation = runtime.generation();
    begin_deployment(&dir).unwrap();
    assert!(deployment_in_progress(&dir));
    let created = runtime
        .create_session()
        .expect("deployment rejected a new session");
    assert!(runtime.reload_without_deploy().is_err());
    assert!(runtime.prewarm(Some(&session)).is_err());
    assert_eq!(runtime.generation(), generation);
    for session in [&session, &created, &dropped] {
        let result = session
            .process_key_result(b'a' as u32, 0)
            .expect("deployment forwarded the key to the host");
        assert!(result.accepted);
        assert!(
            result.state.committed.is_none(),
            "deployment committed raw input"
        );
        assert!(!result.state.preedit.is_empty());
    }
    let mut deployment = DeploymentState::default();
    deployment.key_pressed(&dir);
    assert!(!deployment.blocks_input(&dir));
    assert_eq!(deployment.hint(&dir), None);
    {
        let _build = PROCESS_RIME.build.acquire().unwrap();
        assert!(session.process_key_result(b'a' as u32, 0).is_some());
    }
    mark_deployment_failed(&dir).unwrap();
    deployment.key_pressed(&dir);
    assert_eq!(deployment.hint(&dir), None);
    assert!(!deployment.blocks_input(&dir));
    std::fs::remove_file(dir.join("build").join(DEPLOYING_FILE)).unwrap();
    drop((session, created, dropped));
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir); // best effort: librime may still flush files
}

static SERIAL: Mutex<()> = Mutex::new(());

fn empty_runtime_session() -> (ImeRuntime, ImeRuntimeSession) {
    let runtime = ImeRuntime::with_dirs(
        std::env::temp_dir().join("keytao-no-engine-contention-test"),
        "unused-shared-directory",
    );
    let session = ImeRuntimeSession {
        dirs: runtime.data_dirs().unwrap(),
        inner: Arc::new(Mutex::new(ImeRuntimeSessionInner {
            user_data_dir: runtime.data_dirs().unwrap().user,
            ime_host: false,
            ai_shortcut_platform: ai_shortcuts::AiShortcutPlatform::current(),
            #[cfg(windows)]
            libjd_server: false,
            engine: None,
            usable: None,
            generation: PROCESS_RIME.generation.load(Ordering::SeqCst),
            carried_input_state: None,
            carried_ascii_mode: None,
            carried_english_mode: None,
            english_mode: english_mode::EnglishModeController::default(),
            applied_input_version: 0,
            last_input_state: None,
        })),
        policy: Arc::new(SessionInputPolicy::new(InputContextPolicy::default())),
        context_ascii_mode: Arc::new(AtomicU8::new(0)),
        voice_available: Arc::new(std::sync::atomic::AtomicBool::new(false)),
        pending: Arc::new(Mutex::new(PendingRuntimeInput::default())),
        prediction: runtime.0.prediction.clone(),
    };
    (runtime, session)
}

#[test]
fn ui_session_operations_do_not_wait_for_a_deployment_write_lock() {
    let _serial = lock_ignore_poison(&SERIAL);
    let (runtime, session) = empty_runtime_session();
    // Pretend setup completed without touching librime. The held write lock
    // must stop every tested entry point before an Engine could be built.
    let previous_initialized = {
        let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
        std::mem::replace(&mut *initialized, Some(runtime.data_dirs().unwrap()))
    };
    let barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
    let (sent, received) = mpsc::channel();
    let ui_session = session.clone();
    let ui = std::thread::spawn(move || {
        let creation_busy = runtime.create_session().is_err();
        let key_forwarded = ui_session.process_key_result(b'a' as u32, 0).is_none();
        let enter_forwarded = ui_session.process_enter().is_none();
        let empty = ui_session.state();
        let candidates_hidden = empty.preedit.is_empty() && empty.candidates.is_empty();
        let paging_disabled = !ui_session.capabilities().native_paging;
        let selection_disabled = !ui_session.capabilities().candidate_selection;
        let policy_deferred = ui_session
            .set_input_policy(InputContextPolicy::sensitive())
            .is_none();
        let sensitive = ui_session.input_policy() == InputContextPolicy::sensitive();
        sent.send([
            creation_busy,
            key_forwarded,
            enter_forwarded,
            candidates_hidden,
            paging_disabled,
            selection_disabled,
            policy_deferred,
            sensitive,
        ])
        .unwrap();
    });
    // On regression, release the writer before joining so the failure is
    // bounded instead of hanging the test runner forever.
    let result = received.recv_timeout(Duration::from_secs(1));
    drop(barrier);
    *lock_ignore_poison(&PROCESS_RIME.initialized) = previous_initialized;
    ui.join().unwrap();
    assert!(result
        .expect("UI waited for deployment")
        .into_iter()
        .all(|ok| ok));
    assert_eq!(session.input_policy(), InputContextPolicy::sensitive());
    // Even after deployment finishes a password key must never reach librime.
    let result = session.process_key_result(b'a' as u32, 0).unwrap();
    assert!(!result.accepted);
    assert!(result.state.preedit.is_empty());
    assert!(result.state.candidates.is_empty());
    assert!(!session.process_enter().unwrap().accepted);
    assert_eq!(
        session.policy.take_for_engine(),
        (InputContextPolicy::sensitive(), true)
    );
}

#[test]
fn initialization_and_session_mutex_contention_do_not_block_ui_or_lose_policy() {
    let _serial = lock_ignore_poison(&SERIAL);
    let (runtime, session) = empty_runtime_session();
    let initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
    let inner = lock_ignore_poison(&session.inner);
    let (sent, received) = mpsc::channel();
    let ui_session = session.clone();
    let ui = std::thread::spawn(move || {
        let creation_busy = runtime.create_session().is_err();
        let key_forwarded = ui_session.process_key_result(b'a' as u32, 0).is_none();
        let policy_deferred = ui_session
            .set_input_policy(InputContextPolicy::sensitive())
            .is_none();
        let sensitive = ui_session.input_policy() == InputContextPolicy::sensitive();
        sent.send([creation_busy, key_forwarded, policy_deferred, sensitive])
            .unwrap();
    });
    let result = received.recv_timeout(Duration::from_secs(1));
    drop(inner);
    drop(initialized);
    ui.join().unwrap();
    assert!(result
        .expect("UI waited for runtime mutexes")
        .into_iter()
        .all(|ok| ok));
    assert_eq!(session.input_policy(), InputContextPolicy::sensitive());
}

#[test]
fn a_sensitive_transition_while_busy_still_discards_the_previous_composition() {
    let policy = SessionInputPolicy::new(InputContextPolicy::default());
    policy.set(InputContextPolicy::sensitive());
    // Focus can move again before deployment releases the session. Returning
    // to a normal field must not revive the previous field's composition.
    policy.set(InputContextPolicy::private());
    assert_eq!(policy.current(), InputContextPolicy::private());
    assert_eq!(
        policy.take_for_engine(),
        (InputContextPolicy::private(), true)
    );
    assert_eq!(
        policy.take_for_engine(),
        (InputContextPolicy::private(), false)
    );
}

#[test]
fn custom_english_switch_key_overrides_schema_modifier_and_supports_shortcuts() {
    let Some((runtime, dir)) = native_fixture("custom_english_switch_key_overrides_schema") else {
        return;
    };
    let session = runtime.create_session().unwrap();
    assert!(!session.is_ascii_mode());

    // Override switch key to Left Shift only: Left Shift toggles, Right Shift does nothing.
    english_mode::write_english_switch_key(
        &dir,
        &english_mode::EnglishSwitchKey::parse("Shift_L").unwrap(),
    )
    .unwrap();
    runtime.reload_without_deploy().unwrap();

    let after_right = session
        .process_keys_result(&[(0xffe2, 0), (0xffe2, RIME_RELEASE_MASK)])
        .unwrap();
    assert!(!after_right.accepted);
    assert!(!after_right.state.ascii_mode);

    let after_left = session
        .process_keys_result(&[(0xffe1, 0), (0xffe1, RIME_RELEASE_MASK)])
        .unwrap();
    assert!(after_left.accepted);
    assert!(after_left.state.ascii_mode);

    // Override switch key to Left Control: exposes 0xffe3 in modifier_taps and toggles back.
    english_mode::write_english_switch_key(
        &dir,
        &english_mode::EnglishSwitchKey::parse("Control_L").unwrap(),
    )
    .unwrap();
    runtime.reload_without_deploy().unwrap();
    assert_eq!(session.state().modifier_taps, vec![0xffe3]);
    let after_ctrl = session
        .process_keys_result(&[(0xffe3, 0), (0xffe3, RIME_RELEASE_MASK)])
        .unwrap();
    assert!(after_ctrl.accepted);
    assert!(!after_ctrl.state.ascii_mode);

    // Override switch key to Control+space: shortcut is exposed to frontends and toggles with hint.
    english_mode::write_english_switch_key(
        &dir,
        &english_mode::EnglishSwitchKey::parse("Control+space").unwrap(),
    )
    .unwrap();
    runtime.reload_without_deploy().unwrap();
    let state = session.state();
    assert!(state.modifier_taps.is_empty());
    assert!(!key_policy::should_bypass_empty_composition(
        0x20,
        RIME_MOD_CONTROL,
        &state
    ));
    let toggled = session
        .process_key_result(0x20, RIME_MOD_CONTROL)
        .unwrap();
    assert!(toggled.accepted);
    assert!(toggled.state.ascii_mode);
    assert_eq!(toggled.state.switch_hint.as_deref(), Some("英"));

    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn custom_switcher_hotkey_disables_and_overrides_f4_without_rime_menu() {
    const CASE: &str = "KEYTAO_RUNTIME_RELOAD_TEST";
    const NAME: &str = "custom_switcher_hotkey_disables_and_overrides_f4_without_rime_menu";
    if std::env::var(CASE).as_deref() != Ok(NAME) {
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", &format!("runtime_access_tests::{NAME}"), "--nocapture"])
            .env(CASE, NAME)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        return;
    }
    let dir = smoke_fixture::scratch_dir(NAME);
    let shared = crate::package_store::root(&dir).join("cloud/first/files");
    smoke_fixture::write(&shared).unwrap();
    std::fs::write(
        shared.join("default.yaml"),
        format!(
            "config_version: '1'\nswitcher:\n  caption: Schemas\n  hotkeys: [F4, Control+grave]\nschema_list:\n  - schema: {}\n",
            smoke_fixture::SCHEMA_ID
        ),
    )
    .unwrap();
    let user = dir.join("runtime/first");
    std::fs::create_dir_all(&user).unwrap();
    std::fs::write(
        user.join("default.custom.yaml"),
        format!("patch:\n  schema_list:\n    - schema: {}\n", smoke_fixture::SCHEMA_ID),
    )
    .unwrap();
    isolated_deploy::deploy_packages(
        &dir,
        &dir,
        None,
        &[isolated_deploy::PackageDeployTarget {
            package_key: "first".into(),
            package_name: "first".into(),
            materialize_error: None,
            staged_inputs: None,
        }],
        |_| {},
    )
    .unwrap();
    let marker = dir.join(RuntimeDirs::MIGRATION_MARKER);
    std::fs::create_dir_all(marker.parent().unwrap()).unwrap();
    std::fs::write(&marker, br#"{"version":1,"runtime_package":"first"}"#).unwrap();
    let runtime = ImeRuntime::with_dirs(&dir, dir.to_string_lossy().into_owned()).with_ime_host();
    runtime.switch_package("first").unwrap();
    runtime.init_without_deploy().unwrap();
    let session = runtime.create_session().unwrap();

    // Default schema config includes F4 and opens the package switcher.
    let opened = session.process_key_result(key_policy::XK_F4, 0).unwrap();
    assert!(opened.accepted && opened.state.is_package_switcher());
    session.process_key_result(key_policy::XK_ESCAPE, 0).unwrap();

    // Disable switcher hotkey via settings: F4 must pass through without opening
    // either KeyTao's switcher or librime's built-in `.default` menu.
    switcher_model::write_switcher_hotkey(&dir, &switcher_model::SwitcherHotkey::Disabled)
        .unwrap();
    runtime.reload_without_deploy().unwrap();
    assert!(
        session
            .state()
            .schema_shortcuts
            .iter()
            .all(|shortcut| !shortcut.is_switcher())
    );
    let f4 = session.process_key_result(key_policy::XK_F4, 0).unwrap();
    assert!(!f4.accepted);
    assert!(!f4.state.is_package_switcher());
    assert_ne!(f4.state.schema_id, ".default");

    // Override switcher hotkey to Control+grave: F4 passes through, Control+grave opens menu.
    switcher_model::write_switcher_hotkey(
        &dir,
        &switcher_model::SwitcherHotkey::parse("Control+grave").unwrap(),
    )
    .unwrap();
    runtime.reload_without_deploy().unwrap();
    let f4 = session.process_key_result(key_policy::XK_F4, 0).unwrap();
    assert!(!f4.accepted);
    assert!(!f4.state.is_package_switcher());
    assert_ne!(f4.state.schema_id, ".default");

    let ctrl_grave = session.process_key_result(0x60, RIME_MOD_CONTROL).unwrap();
    assert!(ctrl_grave.accepted && ctrl_grave.state.is_package_switcher());
    let f4_while_open = session.process_key_result(key_policy::XK_F4, 0).unwrap();
    assert!(!f4_while_open.accepted);
    assert!(!session.peek_state().is_package_switcher());

    // Reset back to Schema restores F4.
    switcher_model::write_switcher_hotkey(&dir, &switcher_model::SwitcherHotkey::Schema)
        .unwrap();
    runtime.reload_without_deploy().unwrap();
    let restored = session.process_key_result(key_policy::XK_F4, 0).unwrap();
    assert!(restored.accepted && restored.state.is_package_switcher());
    session.process_key_result(key_policy::XK_ESCAPE, 0).unwrap();

    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn numpad_decimal_keeps_ascii_period_instead_of_chinese_full_stop() {
    let Some((runtime, dir)) =
        native_fixture("numpad_decimal_keeps_ascii_period_instead_of_chinese_full_stop")
    else {
        return;
    };
    let session = runtime.create_session().unwrap();
    let empty = session.state();
    assert!(!empty.ascii_mode);
    assert_eq!(key_policy::char_for_keysym(key_policy::XK_KP_DECIMAL), Some('.'));
    assert!(key_policy::should_bypass_empty_composition(
        key_policy::XK_KP_DECIMAL,
        0,
        &empty
    ));
    assert!(!key_policy::should_bypass_empty_composition(b'.'.into(), 0, &empty));

    // When not composing, KP_Decimal is declined so the host app inserts literal '.'.
    let declined = session
        .process_key_result(key_policy::XK_KP_DECIMAL, 0)
        .unwrap();
    assert!(!declined.accepted);
    assert_eq!(declined.state.committed, None);

    // While composing, KP_Decimal commits the candidate followed by literal '.' (not '。').
    let typed = session
        .process_keys_result(&[(b'a'.into(), 0), (b'a'.into(), 0)])
        .unwrap();
    assert!(typed.accepted);
    assert!(!typed.state.candidates.is_empty());
    assert!(!key_policy::should_bypass_empty_composition(
        key_policy::XK_KP_DECIMAL,
        0,
        &typed.state
    ));
    let first_candidate = typed.state.candidates[0].text.clone();
    let committed = session
        .process_key_result(key_policy::XK_KP_DECIMAL, 0)
        .unwrap();
    assert!(committed.accepted);
    assert_eq!(
        committed.state.committed.as_deref(),
        Some(format!("{first_candidate}.").as_str())
    );
    assert!(committed.state.preedit.is_empty());
    assert!(committed.state.candidates.is_empty());

    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn panel_switch_tap_preserves_pending_app_request_until_applied() {
    let Some((runtime, dir)) =
        native_fixture("panel_switch_tap_preserves_pending_app_request_until_applied")
    else {
        return;
    };
    let primary_path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
    let primary = std::fs::read_to_string(&primary_path).unwrap().replace(
        "engine:\n",
        "  - name: mars\n    reset: 1\n    states: [普通, 火星文]\n  - name: full_shape\n    reset: 0\n    states: [半角, 全角]\nengine:\n",
    );
    std::fs::write(&primary_path, &primary).unwrap();
    let other_id = "other_schema";
    std::fs::write(
        dir.join(format!("{other_id}.schema.yaml")),
        primary
            .replace(smoke_fixture::SCHEMA_ID, other_id)
            .replace("KeyTao Smoke", "Other Schema"),
    )
    .unwrap();
    std::fs::write(
        dir.join(format!("{other_id}.dict.yaml")),
        std::fs::read_to_string(dir.join(format!("{}.dict.yaml", smoke_fixture::SCHEMA_ID)))
            .unwrap()
            .replace(smoke_fixture::SCHEMA_ID, other_id),
    )
    .unwrap();
    std::fs::write(
        dir.join("default.custom.yaml"),
        format!(
            "patch:\n  schema_list:\n    - schema: {}\n    - schema: {other_id}\n",
            smoke_fixture::SCHEMA_ID
        ),
    )
    .unwrap();
    runtime.reload().unwrap();

    let session = runtime.create_session().unwrap();
    assert_eq!(
        session.current_schema().unwrap().id,
        smoke_fixture::SCHEMA_ID
    );
    assert!(session.get_option("mars"));

    // App requests switching to `other_schema` with `mars: false`.
    request_schema(&dir, other_id).unwrap();
    schema_switch_request::merge(&dir, [("mars".into(), false)]).unwrap();

    // Hold the read barrier (simulating another session busy / deferred apply)
    // so `with_engine_access_inner` skips applying the pending App request.
    let barrier = PROCESS_RIME.reload_barrier.read().unwrap();
    session
        .set_schema_switch_options(&[("full_shape".into(), true)])
        .unwrap();

    // The App's pending request must remain pending with its schema_id and
    // newer option intact, plus the panel's tapped option merged in.
    let pending = schema_switch_request::pending_for_process(&dir)
        .unwrap()
        .expect("pending App switch request must not be acknowledged by a panel tap");
    assert_eq!(pending.schema_id.as_deref(), Some(other_id));
    assert_eq!(pending.options.get("mars"), Some(&false));
    assert_eq!(pending.options.get("full_shape"), Some(&true));

    drop(barrier);
    *lock_ignore_poison(&PROCESS_RIME.lua_retry_after) = None;

    // Once the barrier is free and Lua retry window has passed, the next access
    // applies both the App's schema & option and the panel's tapped option, and
    // acknowledges the request.
    assert_eq!(session.current_schema().unwrap().id, other_id);
    assert!(!session.get_option("mars"));
    assert!(session.get_option("full_shape"));
    assert!(schema_switch_request::pending_for_process(&dir)
        .unwrap()
        .is_none());

    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn f4_package_menu_clears_unlabelled_radio_options_and_records_when_learning() {
    let Some((runtime, root)) =
        native_fixture("f4_package_menu_clears_unlabelled_radio_options_and_records_when_learning")
    else {
        return;
    };
    runtime.shutdown().unwrap();
    std::fs::create_dir_all(root.join("runtime")).unwrap();
    std::fs::write(
        root.join(RuntimeDirs::MIGRATION_MARKER),
        br#"{"version":1,"runtime_package":"first"}"#,
    )
    .unwrap();
    let shared = crate::package_store::root(&root).join("cloud/first/files");
    smoke_fixture::write(&shared).unwrap();
    std::fs::write(
        shared.join("default.yaml"),
        format!(
            "config_version: '1'\nswitcher:\n  caption: Schemas\n  hotkeys: [F4]\nmenu:\n  page_size: 20\nschema_list:\n  - schema: {}\n",
            smoke_fixture::SCHEMA_ID
        ),
    )
    .unwrap();
    let schema_path = shared.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
    let schema = std::fs::read_to_string(&schema_path).unwrap().replace(
        "engine:\n",
        concat!(
            "  - options: [s2s, s2t, s2hk, s2tw]\n",
            "    reset: 3\n",
            "    states: [简体, 通繁, 港繁]\n",
            "engine:\n",
        ),
    );
    std::fs::write(&schema_path, schema).unwrap();
    let user = root.join("runtime/first");
    std::fs::create_dir_all(&user).unwrap();
    std::fs::write(
        user.join("default.custom.yaml"),
        format!(
            "patch:\n  schema_list:\n    - schema: {}\n",
            smoke_fixture::SCHEMA_ID
        ),
    )
    .unwrap();
    isolated_deploy::deploy_packages(
        &root,
        &root,
        None,
        &[isolated_deploy::PackageDeployTarget {
            package_key: "first".into(),
            package_name: "first".into(),
            materialize_error: None,
            staged_inputs: None,
        }],
        |_| {},
    )
    .unwrap();
    runtime.switch_package("first").unwrap();
    runtime.init_without_deploy().unwrap();

    let session = runtime.create_session().unwrap();
    assert!(session.get_option("s2tw"));
    assert!(!session.get_option("s2t"));

    // Open KeyTao's F4 package menu, unfold switches, and choose 通繁 (s2t).
    let pick_unfolded = |target: &str| {
        let menu = session.process_key_result(key_policy::XK_F4, 0).unwrap();
        assert!(menu.state.is_package_switcher(), "{:?}", menu.state);
        let fold_idx = menu
            .state
            .candidates
            .iter()
            .position(|c| c.text.contains("／"))
            .expect("folded switches entry");
        let mut page = session.select_candidate_on_page(fold_idx).unwrap();
        loop {
            if let Some(idx) = page.candidates.iter().position(|c| c.text.starts_with(target)) {
                session.select_candidate_on_page(idx).unwrap();
                return;
            }
            assert!(!page.is_last_page, "missing {target} in {:?}", page.candidates);
            page = session.change_page(false).unwrap();
        }
    };
    pick_unfolded("通繁");

    // Unlabelled sibling s2tw MUST be turned off when s2t is chosen.
    assert!(session.get_option("s2t"));
    assert!(!session.get_option("s2tw"));
    assert!(!session.get_option("s2s"));
    assert!(!session.get_option("s2hk"));

    // Normal context F4 choice is recorded in schema_switch_request.
    let req = read_schema_switch_request(&root).unwrap();
    assert_eq!(req.options.get("s2t"), Some(&true));
    assert_eq!(req.options.get("s2tw"), Some(&false));

    // Private window F4 choice is also a setting: recorded, visible to the App
    // at once, and preserved after a restart.
    session
        .set_input_policy(InputContextPolicy::private())
        .unwrap();
    pick_unfolded("港繁");
    assert!(session.get_option("s2hk"));
    let req_after_private = read_schema_switch_request(&root).unwrap();
    assert_eq!(req_after_private.options.get("s2hk"), Some(&true));
    assert_eq!(req_after_private.options.get("s2t"), Some(&false));
    let app_switches = list_schema_switches(&root).unwrap();
    let radio = app_switches
        .iter()
        .find(|s| s.name == "s2s")
        .expect("radio switch visible to App");
    assert_eq!(radio.value, 2, "App must see private-window F4 choice at once");

    drop(session);
    runtime.reload_without_deploy().unwrap();
    let reopened = runtime.create_session().unwrap();
    assert!(reopened.get_option("s2hk"));
    assert!(!reopened.get_option("s2t"));

    drop(reopened);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(root);
}

#[test]
fn mobile_switch_publish_updates_live_file_for_non_reset_non_saved_switch() {
    let Some((runtime, dir)) =
        native_fixture("mobile_switch_publish_updates_live_file_for_non_reset_non_saved_switch")
    else {
        return;
    };
    let path = dir.join(format!("{}.schema.yaml", smoke_fixture::SCHEMA_ID));
    let schema = std::fs::read_to_string(&path).unwrap().replace(
        "engine:\n",
        "  - name: char_priority\n    states: [词组先, 单字先]\nengine:\n",
    );
    std::fs::write(&path, schema).unwrap();
    runtime.reload().unwrap();

    let session = runtime.create_session().unwrap();
    // Publish initial live file at generation 0 with char_priority=false.
    assert!(session.process_key_result(b'a'.into(), 0).is_some());
    session.reset();
    let before = list_schema_switches(&dir).unwrap();
    assert_eq!(
        before.iter().find(|s| s.name == "char_priority").unwrap().value,
        0
    );

    // Mobile panel path publishes InputState::read(engine) to the live file
    // immediately after recording; without that line, the live file stays at
    // generation 0 while the request is at generation 1, so App falls back to 0.
    // Use sensitive policy (composing=false) so desktop access.rs skips its own
    // publish, mirroring a mobile private field where access.rs skips publish.
    session.set_input_policy(InputContextPolicy::sensitive());
    let updated =
        session.set_schema_switch_options_with_publish(&[("char_priority".into(), true)], true);
    assert!(updated.is_some());
    let after = list_schema_switches(&dir).unwrap();
    assert_eq!(
        after.iter().find(|s| s.name == "char_priority").unwrap().value,
        1,
        "mobile publish line must update .keytao-live-switches.json for non-reset non-saved switch"
    );

    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn loaded_package_key_reads_memory_without_disk_or_waiting_for_build() {
    let Some((runtime, root)) =
        native_fixture("loaded_package_key_reads_memory_without_disk_or_waiting_for_build")
    else {
        return;
    };
    runtime.shutdown().unwrap();
    std::fs::create_dir_all(root.join("runtime")).unwrap();
    std::fs::write(
        root.join(RuntimeDirs::MIGRATION_MARKER),
        br#"{"version":1,"runtime_package":"first"}"#,
    )
    .unwrap();
    let shared = crate::package_store::root(&root).join("cloud/first/files");
    smoke_fixture::write(&shared).unwrap();
    std::fs::write(
        shared.join("default.yaml"),
        format!(
            "config_version: '1'\nschema_list:\n  - schema: {}\n",
            smoke_fixture::SCHEMA_ID
        ),
    )
    .unwrap();
    let user = root.join("runtime/first");
    std::fs::create_dir_all(&user).unwrap();
    std::fs::write(
        user.join("default.custom.yaml"),
        format!(
            "patch:\n  schema_list:\n    - schema: {}\n",
            smoke_fixture::SCHEMA_ID
        ),
    )
    .unwrap();
    isolated_deploy::deploy_packages(
        &root,
        &root,
        None,
        &[isolated_deploy::PackageDeployTarget {
            package_key: "first".into(),
            package_name: "first".into(),
            materialize_error: None,
            staged_inputs: None,
        }],
        |_| {},
    )
    .unwrap();
    runtime.switch_package("first").unwrap();
    runtime.init_without_deploy().unwrap();

    let session = runtime.create_session().unwrap();
    assert_eq!(session.loaded_package_key().as_deref(), Some("first"));

    // Pending switch file + changed migration marker on disk must not be read or applied.
    schema_switch_request::request_schema(&user, smoke_fixture::SCHEMA_ID).unwrap();
    std::fs::write(
        root.join(RuntimeDirs::MIGRATION_MARKER),
        br#"{"version":1,"runtime_package":"second"}"#,
    )
    .unwrap();
    ENGINE_ACCESS_BUDGET.with(|budget| *budget.borrow_mut() = Some((0, 0)));
    let key = session.loaded_package_key();
    let (_, attempts) = ENGINE_ACCESS_BUDGET.with(|budget| budget.borrow_mut().take().unwrap());
    assert_eq!(attempts, 0, "loaded_package_key must never enter with_engine");
    assert_eq!(key.as_deref(), Some("first"));
    assert!(
        schema_switch_request::pending_for_process(&user)
            .unwrap()
            .is_some(),
        "loaded_package_key must not acknowledge pending switch file"
    );

    // While a build is running, loaded_package_key returns None immediately without waiting.
    let build_guard = PROCESS_RIME.build.acquire().unwrap();
    let started = Instant::now();
    assert_eq!(session.loaded_package_key(), None);
    assert!(started.elapsed() < Duration::from_millis(200));
    drop(build_guard);

    // Once the build finishes, the in-memory loaded package key is available again.
    assert_eq!(session.loaded_package_key().as_deref(), Some("first"));

    drop(session);
    runtime.shutdown().unwrap();
    runtime_log::flush_blocking(Duration::from_secs(1));
    let _ = std::fs::remove_dir_all(root);
}
