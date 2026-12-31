use super::*;
use serde_json::json;
use std::{fs, io::Read, path::Path};

pub(crate) struct NullSink;

impl EventSink for NullSink {
    fn emit(&self, _event: CoreEvent) {}
}

pub(crate) fn open_core(data_dir: &Path) -> Result<Arc<Core>, CoreError> {
    Core::new(
        AppEnv {
            data_dir: data_dir.to_owned(),
            cache_dir: data_dir.join("cache"),
            resource_dir: data_dir.join("resources"),
            app_version: "test".into(),
            platform: Platform::MacOs,
        },
        Arc::new(NullSink),
    )
}

pub(crate) fn open_android_core(data_dir: &Path) -> Arc<Core> {
    Core::new(
        AppEnv {
            data_dir: data_dir.to_owned(),
            cache_dir: data_dir.join("cache"),
            resource_dir: data_dir.join("resources"),
            app_version: "test".into(),
            platform: Platform::Android,
        },
        Arc::new(NullSink),
    )
    .unwrap()
}

pub(crate) fn archive_contents(bytes: &[u8]) -> BTreeMap<String, Vec<u8>> {
    let mut archive = zip::ZipArchive::new(std::io::Cursor::new(bytes)).unwrap();
    (0..archive.len())
        .filter_map(|index| {
            let mut file = archive.by_index(index).unwrap();
            if file.is_dir() {
                return None;
            }
            let mut bytes = Vec::new();
            file.read_to_end(&mut bytes).unwrap();
            Some((file.name().into(), bytes))
        })
        .collect()
}

#[test]
fn state_round_trip() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path()).unwrap();
    let mut expected = AppState {
        auth_token: Some("test-token".into()),
        user: Some(json!({"id": 7, "name": "test"})),
        onboarding_completed: true,
        onboarding_initialized: true,
        legacy_imported: true,
        installed_packages: Default::default(),
        active_scheme: None,
        dismissed_scheme_updates: Default::default(),
        website_origin: Some("https://keytao.vercel.app".into()),
        website_hidden: true,
        ..Default::default()
    };
    core.update_state(|state| *state = expected.clone())
        .unwrap();
    expected.account_generation = core.state().account_generation;
    assert!(core.state() == expected);
    assert!(open_core(dir.path()).unwrap().state() == expected);
    let mut snapshot = core.state();
    snapshot.auth_token = None;
    assert!(core.state() == expected);
}

#[tokio::test]
async fn app_update_channel_defaults_to_installed_version_and_retains_override() {
    for (version, include_prereleases) in [("1.2.17", false), ("1.2.18-alpha.1", true)] {
        let dir = tempfile::tempdir().unwrap();
        let env = AppEnv {
            data_dir: dir.path().to_owned(),
            cache_dir: dir.path().join("cache"),
            resource_dir: dir.path().join("resources"),
            app_version: version.into(),
            platform: Platform::MacOs,
        };
        let core = Core::new(env.clone(), Arc::new(NullSink)).unwrap();
        assert_eq!(update::includes_prereleases(&core), include_prereleases);
        update::set_app_update_prereleases(&core, !include_prereleases)
            .await
            .unwrap();
        let reopened = Core::new(env, Arc::new(NullSink)).unwrap();
        assert_eq!(update::includes_prereleases(&reopened), !include_prereleases);
    }
}

#[test]
fn missing_file_returns_default_without_writing() {
    let dir = tempfile::tempdir().unwrap();
    let data_dir = dir.path().join("missing");
    let core = open_core(&data_dir).unwrap();
    assert!(core.state() == AppState::default());
    assert!(!data_dir.exists());
}

#[test]
fn corrupt_file_returns_parse_error_and_is_untouched() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("app-state.json");
    for bytes in [b"{invalid".as_slice(), b"{}", b"null"] {
        fs::write(&path, bytes).unwrap();
        assert!(matches!(
            AppState::load(dir.path()),
            Err(CoreError::Parse(_))
        ));
        assert_eq!(fs::read(&path).unwrap(), bytes);
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    }
}

fn quarantined_state(data_dir: &Path) -> PathBuf {
    fs::read_dir(data_dir)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .find(|path| {
            path.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("app-state.json.corrupt-")
        })
        .unwrap()
}

#[test]
fn core_recovers_corrupt_state_and_can_save_again() {
    for bytes in [b"{invalid".as_slice(), b"{}", b"null", b""] {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("app-state.json");
        fs::write(&path, bytes).unwrap();

        let core = open_core(dir.path()).unwrap();
        assert!(core.state() == AppState::default());
        assert!(!path.exists());
        let recovered = quarantined_state(dir.path());
        assert!(
            recovered
                .file_name()
                .unwrap()
                .to_str()
                .unwrap()
                .strip_prefix("app-state.json.corrupt-")
                .unwrap()
                .parse::<u128>()
                .is_ok()
        );
        assert_eq!(fs::read(&recovered).unwrap(), bytes);

        core.update_state(|state| state.onboarding_completed = true)
            .unwrap();
        let saved: AppState = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        assert!(saved == core.state());
        assert!(saved.onboarding_completed);
        let reopened = open_core(dir.path()).unwrap();
        assert!(reopened.state() == saved);
        assert_eq!(fs::read(&recovered).unwrap(), bytes);
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 2);
    }
}

#[test]
fn core_load_io_error_is_not_recovered() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("app-state.json");
    fs::create_dir(&path).unwrap();
    assert!(matches!(open_core(dir.path()), Err(CoreError::Io(_))));
    assert!(path.is_dir());
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
}

#[test]
fn atomic_replacement_leaves_no_temp_files() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path()).unwrap();
    for value in [true, false, true] {
        core.update_state(|state| state.onboarding_completed = value)
            .unwrap();
        let paths: Vec<_> = fs::read_dir(dir.path())
            .unwrap()
            .map(|entry| entry.unwrap().file_name())
            .collect();
        assert_eq!(paths, ["app-state.json"]);
        assert_eq!(
            open_core(dir.path()).unwrap().state().onboarding_completed,
            value
        );
    }
}

#[test]
fn legacy_import_is_idempotent_across_restart() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path()).unwrap();
    core.import_legacy_state(Some("legacy-token".into()), Some(json!({"id": 7})), true)
        .unwrap();
    assert!(core.state().legacy_imported);
    assert_eq!(core.state().auth_token.as_deref(), Some("legacy-token"));
    assert_eq!(core.state().user, Some(json!({"id": 7})));
    assert!(core.state().onboarding_completed);
    // Later core updates must never be overwritten by a repeated legacy import.
    core.update_state(|state| state.auth_token = Some("new-token".into()))
        .unwrap();
    let persisted = fs::read(dir.path().join("app-state.json")).unwrap();
    let reopened = open_core(dir.path()).unwrap();
    reopened.import_legacy_state(None, None, false).unwrap();
    assert!(reopened.state() == core.state());
    assert_eq!(
        fs::read(dir.path().join("app-state.json")).unwrap(),
        persisted
    );
}

#[test]
fn fresh_onboarding_initialization_persists_false_without_shared_state() {
    for isolated in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let data_dir = dir.path().join("private");
        let ime = dir.path().join("ime");
        if isolated {
            fs::create_dir(&ime).unwrap();
        }
        let core = open_core(&data_dir).unwrap();
        core.initialize_onboarding(Some(ime.clone())).unwrap();
        assert!(data_dir.join("app-state.json").is_file());
        assert!(!open_core(&data_dir).unwrap().onboarding().completed);
        assert!(!ime.join("app-state.json").exists());
    }
}

fn installed_schema(dir: &Path) -> PathBuf {
    let root = dir.join("ime");
    fs::create_dir(&root).unwrap();
    fs::write(
        root.join("default.custom.yaml"),
        "patch:\n  schema_list:\n    - schema: keytao\n",
    ).unwrap();
    fs::write(
        root.join("keytao.schema.yaml"),
        "schema:\n  schema_id: keytao\n",
    ).unwrap();
    root
}

#[test]
fn android_shared_schema_does_not_complete_first_run_setup() {
    let dir = tempfile::tempdir().unwrap();
    let schema_dir = installed_schema(dir.path());
    let env = AppEnv {
        data_dir: dir.path().join("private"),
        cache_dir: dir.path().join("cache"),
        resource_dir: dir.path().join("resources"),
        app_version: "test".into(),
        platform: Platform::Android,
    };
    let core = Core::new(env.clone(), Arc::new(NullSink)).unwrap();
    assert!(scheme::check_local_schema(&core, Some(schema_dir.clone())).unwrap().installed);
    core.initialize_onboarding(Some(schema_dir.clone())).unwrap();
    assert!(!core.onboarding().completed);
    core.complete_onboarding().unwrap();
    let reopened = Core::new(env, Arc::new(NullSink)).unwrap();
    reopened.initialize_onboarding(Some(schema_dir)).unwrap();
    assert!(reopened.onboarding().completed);
}

#[test]
fn recovered_state_reapplies_old_user_onboarding_rule() {
    let dir = tempfile::tempdir().unwrap();
    let schema_dir = installed_schema(dir.path());
    let path = dir.path().join("app-state.json");
    fs::write(&path, "{invalid").unwrap();
    let core = open_core(dir.path()).unwrap();
    let quarantine = quarantined_state(dir.path());
    core.initialize_onboarding(Some(schema_dir)).unwrap();
    assert!(core.onboarding().completed);
    assert!(open_core(dir.path()).unwrap().onboarding().completed);
    assert_eq!(fs::read_to_string(quarantine).unwrap(), "{invalid");
}

#[test]
fn unresolved_onboarding_root_is_not_persisted_and_can_retry() {
    let dir = tempfile::tempdir().unwrap();
    let schema_dir = installed_schema(dir.path());
    let data_dir = dir.path().join("private");
    let core = open_core(&data_dir).unwrap();
    core.initialize_onboarding(None).unwrap();
    assert!(!data_dir.exists());
    assert!(!core.onboarding().completed);
    core.initialize_onboarding(Some(schema_dir)).unwrap();
    assert!(core.onboarding().completed);
    assert!(open_core(&data_dir).unwrap().onboarding().completed);
}

#[test]
fn unresolved_onboarding_survives_legacy_import_clear_and_restart() {
    let dir = tempfile::tempdir().unwrap();
    let schema_dir = installed_schema(dir.path());
    let data_dir = dir.path().join("private");
    let core = open_core(&data_dir).unwrap();
    core.initialize_onboarding(None).unwrap();
    core.import_legacy_state(None, None, false).unwrap();
    core.clear_auth().unwrap();
    let reopened = open_core(&data_dir).unwrap();
    reopened.initialize_onboarding(None).unwrap();
    assert!(!reopened.onboarding().completed);
    reopened.initialize_onboarding(Some(schema_dir)).unwrap();
    assert!(open_core(&data_dir).unwrap().onboarding().completed);
}

#[test]
fn onboarding_storage_failure_preserves_state_and_can_retry() {
    let dir = tempfile::tempdir().unwrap();
    let schema_dir = installed_schema(dir.path());
    let core = open_core(dir.path()).unwrap();
    let before = core.state();
    let path = dir.path().join("app-state.json");
    fs::create_dir(&path).unwrap();
    assert!(core.initialize_onboarding(Some(schema_dir.clone())).is_err());
    assert!(core.state() == before);
    fs::remove_dir(&path).unwrap();
    core.initialize_onboarding(Some(schema_dir)).unwrap();
    assert!(open_core(dir.path()).unwrap().onboarding().completed);
}

#[test]
fn existing_state_without_onboarding_marker_keeps_its_decision() {
    for completed in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let schema_dir = installed_schema(dir.path());
        fs::write(
            dir.path().join("app-state.json"),
            json!({
                "auth_token": null, "user": null,
                "onboarding_completed": completed, "legacy_imported": true,
            }).to_string(),
        ).unwrap();
        let core = open_core(dir.path()).unwrap();
        core.initialize_onboarding(Some(schema_dir)).unwrap();
        assert_eq!(core.onboarding().completed, completed);
    }
}

#[test]
fn legacy_import_treats_blank_tokens_and_their_users_as_absent() {
    for token in [Some(""), Some(" \t\n"), Some("\u{2003}"), None] {
        let dir = tempfile::tempdir().unwrap();
        let core = open_core(dir.path()).unwrap();
        core.import_legacy_state(token.map(str::to_owned), Some(json!({"id":7})), true)
            .unwrap();
        let state = open_core(dir.path()).unwrap().state();
        assert!(state.auth_token.is_none());
        assert!(state.user.is_none());
        assert!(state.onboarding_completed);
        assert!(state.legacy_imported);
    }
}

#[test]
fn onboarding_initialization_only_classifies_the_first_run() {
    for installed in [false, true] {
        let dir = tempfile::tempdir().unwrap();
        let schema_dir = dir.path().join("ime");
        fs::create_dir(&schema_dir).unwrap();
        if installed {
            fs::write(schema_dir.join("default.custom.yaml"), "patch:\n  schema_list:\n    - schema: keytao\n").unwrap();
            fs::write(schema_dir.join("keytao.schema.yaml"), "schema:\n  schema_id: keytao\n").unwrap();
        }
        let data_dir = dir.path().join("private");
        let core = open_core(&data_dir).unwrap();
        // Startup's schema lookup can finish after the WebView import.
        core.import_legacy_state(None, None, false).unwrap();
        core.initialize_onboarding(Some(schema_dir.clone())).unwrap();
        assert_eq!(core.onboarding().completed, installed);
        assert_eq!(open_core(&data_dir).unwrap().onboarding().completed, installed);
        // Neither a later startup nor another initialization reclassifies users.
        fs::write(schema_dir.join("default.custom.yaml"), "patch:\n  schema_list:\n    - schema: keytao\n").unwrap();
        fs::write(schema_dir.join("keytao.schema.yaml"), "schema:\n  schema_id: keytao\n").unwrap();
        core.initialize_onboarding(Some(schema_dir.clone())).unwrap();
        let reopened = open_core(&data_dir).unwrap();
        reopened.initialize_onboarding(Some(schema_dir)).unwrap();
        assert_eq!(reopened.onboarding().completed, installed);
        core.complete_onboarding().unwrap();
        assert!(open_core(&data_dir).unwrap().onboarding().completed);
        assert_eq!(serde_json::to_value(core.onboarding()).unwrap(), json!({"completed":true}));
    }
}

#[test]
fn clear_auth_persists_and_blocks_delayed_legacy_import() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path()).unwrap();
    core.update_state(|state| {
        state.auth_token = Some("new-token".into());
        state.user = Some(json!({"id": 9}));
        state.onboarding_completed = true;
    }).unwrap();
    core.clear_auth().unwrap();
    core.import_legacy_state(Some("old-token".into()), Some(json!({"id": 7})), false).unwrap();
    let state = open_core(dir.path()).unwrap().state();
    assert!(state.auth_token.is_none());
    assert!(state.user.is_none());
    assert!(state.onboarding_completed);
    assert!(state.legacy_imported);
}

#[test]
fn legacy_import_preserves_newer_login_and_completed_onboarding() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path()).unwrap();
    core.update_state(|state| {
        state.auth_token = Some("new-token".into());
        state.user = Some(json!({"id": 9}));
        state.onboarding_completed = true;
    }).unwrap();
    core.import_legacy_state(Some("old-token".into()), Some(json!({"id": 7})), false)
        .unwrap();
    let state = open_core(dir.path()).unwrap().state();
    assert_eq!(state.auth_token.as_deref(), Some("new-token"));
    assert_eq!(state.user, Some(json!({"id": 9})));
    assert!(state.onboarding_completed);
    assert!(state.legacy_imported);
}

#[test]
fn failed_write_preserves_snapshot_and_cleans_temp_file() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path()).unwrap();
    let path = dir.path().join("app-state.json");
    // A directory at the destination forces rename to fail after writing/fsync.
    fs::create_dir(&path).unwrap();
    assert!(matches!(
        core.import_legacy_state(Some("test-token".into()), None, true),
        Err(CoreError::Io(_))
    ));
    assert!(core.state() == AppState::default());
    assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    fs::remove_dir(&path).unwrap();
    core.import_legacy_state(None, None, true).unwrap();
    assert!(open_core(dir.path()).unwrap().state().legacy_imported);
}

#[test]
fn concurrent_updates_do_not_lose_changes() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path()).unwrap();
    std::thread::scope(|scope| {
        for _ in 0..8 {
            scope.spawn(|| {
                for _ in 0..4 {
                    core.update_state(|state| {
                        let count = state
                            .user
                            .as_ref()
                            .and_then(|value| value.as_u64())
                            .unwrap_or(0);
                        state.user = Some(json!(count + 1));
                    })
                    .unwrap();
                }
            });
        }
    });
    assert_eq!(core.state().user, Some(json!(32)));
    assert!(open_core(dir.path()).unwrap().state() == core.state());
}

#[test]
fn panicking_update_does_not_publish_partial_state() {
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path()).unwrap();
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let _ = core.update_state(|state| {
            state.auth_token = Some("partial-token".into());
            panic!("interrupted update");
        });
    }));
    assert!(result.is_err());
    assert!(core.state() == AppState::default());
    assert!(!dir.path().join("app-state.json").exists());
    core.update_state(|state| state.onboarding_completed = true)
        .unwrap();
    assert!(open_core(dir.path()).unwrap().state() == core.state());
}

#[cfg(unix)]
#[test]
fn persisted_credentials_are_private() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let core = open_core(dir.path()).unwrap();
    core.import_legacy_state(Some("test-token".into()), None, false)
        .unwrap();
    let permissions = fs::metadata(dir.path().join("app-state.json"))
        .unwrap()
        .permissions();
    assert_eq!(permissions.mode() & 0o777, 0o600);
    // Replacements must remain private even if the old file was made public.
    fs::set_permissions(dir.path().join("app-state.json"), fs::Permissions::from_mode(0o644)).unwrap();
    core.complete_onboarding().unwrap();
    core.clear_auth().unwrap();
    assert_eq!(fs::metadata(dir.path().join("app-state.json")).unwrap().permissions().mode() & 0o777, 0o600);
}

fn open_platform_core(data_dir: &Path, platform: Platform) -> Result<Arc<Core>, CoreError> {
    Core::new(
        AppEnv {
            data_dir: data_dir.to_owned(),
            cache_dir: data_dir.join("cache"),
            resource_dir: data_dir.join("resources"),
            app_version: "4.0.0".into(),
            platform,
        },
        Arc::new(NullSink),
    )
}

#[test]
fn windows_and_linux_onboarding_uses_state_file_and_persists_started() {
    let v304_state = json!({
        "auth_token": null,
        "user": null,
        "account_generation": 0,
        "onboarding_completed": false,
        "onboarding_initialized": true,
        "legacy_imported": false,
        "installed_packages": {},
        "active_scheme": null,
        "website_hidden": false,
        "reduce_motion": false,
        "dismissed_scheme_updates": {},
        "scheme_sync_settings": null,
        "follow_account_sync": false,
        "synced_schemes": [],
        "last_scheme_sync_at": null,
        "scheme_profile_dirty": false,
        "scheme_cloud_ids": {},
        "last_deploy": null
    });
    let v400_alpha3_state = json!({
        "auth_token": "tok",
        "user": {"id": 42},
        "account_generation": 1,
        "onboarding_completed": false,
        "onboarding_initialized": true,
        "legacy_imported": false,
        "installed_packages": {},
        "active_scheme": null,
        "website_hidden": false,
        "reduce_motion": false,
        "dismissed_scheme_updates": {},
        "scheme_sync_settings": {},
        "follow_account_sync": true,
        "synced_schemes": [],
        "last_scheme_sync_at": null,
        "scheme_profile_dirty": false,
        "upload_whole_profile": false,
        "scheme_cloud_ids": {},
        "last_deploy": null
    });

    for platform in [Platform::Windows, Platform::Linux] {
        // 1. Existing 3.0.4 and 4.0.0-alpha.3 state files without onboarding_started -> completed silently.
        for fixture in [&v304_state, &v400_alpha3_state] {
            let dir = tempfile::tempdir().unwrap();
            fs::write(
                dir.path().join("app-state.json"),
                serde_json::to_vec(fixture).unwrap(),
            )
            .unwrap();
            let core = open_platform_core(dir.path(), platform).unwrap();
            core.initialize_onboarding(Some(dir.path().join("ime")))
                .unwrap();
            assert!(
                core.onboarding().completed,
                "{platform:?}: existing state file without onboarding_started must count as completed"
            );
            let reopened = open_platform_core(dir.path(), platform).unwrap();
            reopened
                .initialize_onboarding(Some(dir.path().join("ime")))
                .unwrap();
            assert!(reopened.onboarding().completed);
        }

        // 2. No state file -> brand-new user; guide starts, persisted at once, survives restart until completed.
        let fresh = tempfile::tempdir().unwrap();
        let data_dir = fresh.path().join("data");
        let ime_dir = fresh.path().join("ime");
        let core = open_platform_core(&data_dir, platform).unwrap();
        core.initialize_onboarding(Some(ime_dir.clone())).unwrap();
        assert!(!core.onboarding().completed);
        let persisted: serde_json::Value =
            serde_json::from_slice(&fs::read(data_dir.join("app-state.json")).unwrap()).unwrap();
        assert_eq!(persisted["onboarding_started"], json!(true));
        assert_eq!(persisted["onboarding_completed"], json!(false));

        // Settings sync export must never carry onboarding_started to another device.
        let exported = scheme_sync::export_profile(&core).unwrap();
        assert!(
            !exported.to_string().contains("onboarding_started"),
            "sync profile must not include onboarding_started: {exported}"
        );

        // Interrupted guide comes back after restart.
        let restarted = open_platform_core(&data_dir, platform).unwrap();
        restarted
            .initialize_onboarding(Some(ime_dir.clone()))
            .unwrap();
        assert!(!restarted.onboarding().completed);

        // Completing onboarding persists across restart.
        restarted.complete_onboarding().unwrap();
        let done = open_platform_core(&data_dir, platform).unwrap();
        done.initialize_onboarding(Some(ime_dir)).unwrap();
        assert!(done.onboarding().completed);

        // 3. Corrupt state file -> quarantined, never leads into the guide (even after restart).
        let corrupt = tempfile::tempdir().unwrap();
        fs::write(corrupt.path().join("app-state.json"), b"{broken").unwrap();
        let recovered = open_platform_core(corrupt.path(), platform).unwrap();
        recovered
            .initialize_onboarding(Some(corrupt.path().join("ime")))
            .unwrap();
        assert!(recovered.onboarding().completed);
        let after_restart = open_platform_core(corrupt.path(), platform).unwrap();
        after_restart
            .initialize_onboarding(Some(corrupt.path().join("ime")))
            .unwrap();
        assert!(after_restart.onboarding().completed);

        // 4. Unreadable state file (I/O error) -> Core::new fails, never leads into the guide.
        let unreadable = tempfile::tempdir().unwrap();
        fs::create_dir(unreadable.path().join("app-state.json")).unwrap();
        assert!(matches!(
            open_platform_core(unreadable.path(), platform),
            Err(CoreError::Io(_))
        ));
    }
}

#[test]
fn fresh_install_isolated_packages_returns_inactive_unready_builtin_keytao() {
    let dir = tempfile::tempdir().unwrap();
    let data_dir = dir.path().join("data");
    let resource_dir = dir.path().join("resources");
    // Linux and Windows keep the bundled data one level deeper than macOS.
    let shared = resource_dir.join(if cfg!(any(target_os = "linux", target_os = "windows")) {
        "runtime/rime-data"
    } else {
        "rime-data"
    });
    fs::create_dir_all(&shared).unwrap();
    fs::write(shared.join("default.yaml"), "schema_list:\n  - schema: keytao\n").unwrap();
    let root = dir.path().join("ime");
    fs::create_dir_all(&root).unwrap();

    let core = Core::new(
        AppEnv {
            data_dir,
            cache_dir: dir.path().join("cache"),
            resource_dir,
            app_version: "4.0.0".into(),
            platform: Platform::MacOs,
        },
        Arc::new(NullSink),
    )
    .unwrap();

    let local = scheme::check_local_schema(&core, Some(root.clone())).unwrap();
    assert!(!local.installed);
    assert!(!local.deployed);
    assert!(!local.build_available);

    let packages = runtime_materialize::isolated_packages(&core, &root).unwrap();
    assert_eq!(packages.len(), 1);
    assert_eq!(packages[0].package_key, "builtin/keytao");
    assert!(!packages[0].active);
    assert!(!packages[0].ready);
}
