//! Pure librime engine wrapper — no D-Bus, no platform I/O.
//! Every consumer (the Flutter app via keytao-app-bridge, the C FFI and the
//! platform IMEs) links against this crate as its rime back-end.

mod build_prune;
pub use build_prune::{is_rime_compiled_output, prune_rime_build_artifacts};
#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
pub mod deploy_child;
pub mod lua_action;
mod deployment_log;
mod deployment_state;
pub use deployment_state::{
    current_deploy_progress, deployment_in_progress, deployment_progress_message,
    mark_deployment_failed, scheme_operation_progress_message, track_usable_input_session,
    DeployProgress, DeployStep, DeploymentState, SchemeConversionProgress,
};
#[cfg(test)]
mod deployment_state_tests;
pub mod english_mode;
mod file_lock;
pub use file_lock::lock_file;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub mod isolated_deploy;
pub mod library_usage;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub use isolated_deploy::{package_build_ready, switch_ready_package};
pub mod key_batch;
pub mod learning_rime;
pub mod package_store;
mod prediction;
pub use prediction::{
    ComposingSnapshot, InputMetricsDelta, PredictionCancel, PredictionItem, PredictionKind,
    PredictionProvider, PredictionRequest, PredictionSettings, PredictionTrigger,
};
mod preview;
pub use preview::{CandidatePreview, PreviewCandidate, PreviewRequest};
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "ios"
))]
mod desktop_inputs;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
mod global_input;
#[cfg(test)]
mod grammar_tests;
mod reload_stamp_cache;
mod runtime_dirs;
pub use runtime_dirs::RuntimeDirs;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub mod switcher_model;
mod schema_inputs;
#[cfg(test)]
pub(crate) use schema_inputs::record_schema_input_fingerprints;
pub use schema_inputs::schema_input_fingerprints;
mod schema_shortcuts;
pub use schema_shortcuts::SchemaShortcut;
mod rime_lua;
#[cfg(all(
    test,
    any(target_os = "windows", target_os = "macos", target_os = "linux")
))]
mod runtime_access_tests;
pub mod runtime_log;
pub use reload_stamp_cache::ReloadStampCache;
mod schema_switch_request;
pub use schema_switch_request::{
    read_schema_switch_request, request_schema, schema_switch_applied_generation,
    write_file_atomic, SchemaSwitchRequest, SCHEMA_SWITCH_APPLIED_FILE, SCHEMA_SWITCH_REQUEST_FILE,
};
mod user_data_sync;
pub use user_data_sync::{
    cancel_user_data_sync, read_user_data_sync_result, request_user_data_sync, UserDataSyncResult,
    USER_DATA_SYNC_REQUEST_FILE, USER_DATA_SYNC_RESULT_FILE,
};
mod backend;
pub(crate) use backend::ImeBackend;
mod data_dirs;
pub use data_dirs::*;
mod default_custom;
pub use default_custom::*;
mod deployment_markers;
pub use deployment_markers::*;
mod grammar;
pub use grammar::*;
pub mod key_policy;
pub use key_policy::{
    rime_modifier_mask, DEFAULT_SELECT_KEYS, RIME_MOD_ALT, RIME_MOD_CONTROL, RIME_MOD_HYPER,
    RIME_MOD_LOCK, RIME_MOD_META, RIME_MOD_SHIFT, RIME_MOD_SUPER, RIME_RELEASE_MASK,
};
mod locks;
pub use locks::*;
mod lua_files;
pub use lua_files::*;
mod reload_stamp;
pub use reload_stamp::*;
mod schemas;
pub use schemas::*;
mod state;
pub use state::*;

use runtime_log::Level;
use serde_yaml::Value;
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering},
        Arc, Mutex, PoisonError, RwLock, Weak,
    },
    time::{Duration, Instant},
};

pub mod engine_choice;
pub mod libjd;

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows", target_os = "android", target_os = "ios"))]
mod inline_ascii;

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows", target_os = "android", target_os = "ios"))]
pub mod jd_backend;

#[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows", target_os = "android", target_os = "ios"))]
mod runtime_libjd;
#[cfg(target_os = "android")]
pub use runtime_libjd::{android_libjd_enabled, android_libjd_ready, set_android_libjd_data_root};
#[cfg(target_os = "ios")]
pub use runtime_libjd::active_libjd_schema;
#[cfg(target_os = "linux")]
pub use runtime_libjd::LIBJD_DICTIONARY_MISSING;

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
mod desktop {
    use super::english_mode::EnglishBackend;
    use super::*;

    use librime_sys::{
        rime_get_api, RimeApi, RimeCandidateListIterator, RimeConfig, RimeConfigIterator,
        RimeContext, RimeLeversApi, RimeUserDictIterator,
    };
    use rime_api::{create_session, KeyEvent, KeyStatus};
    use std::cell::{Cell, RefCell};
    use std::ffi::{c_char, c_void, CStr, CString};
    use std::mem::ManuallyDrop;
    use std::sync::{LazyLock, Mutex, MutexGuard};

    /// librime makes no thread-safety promise: `Service` keeps its session map,
    /// `ConfigComponent` its config cache and `DictionaryComponent` its table and
    /// prism caches in plain unsynchronised globals. Every call into rime_api
    /// therefore runs under this process-wide lock.
    ///
    /// The lock is reentrant so that a composite operation (create session,
    /// process key + read state, deploy) can hold it across the smaller helpers
    /// that also take it. Runtime UI entry points take it without waiting,
    /// across engine rebuilding and shared input-state restoration as well.
    static RIME_API_LOCK: Mutex<()> = Mutex::new(());
    static USER_CONFIG_NEEDS_FLUSH: AtomicBool = AtomicBool::new(false);
    thread_local! {
        static RIME_API_LOCK_DEPTH: Cell<u32> = const { Cell::new(0) };
    }

    /// Whether librime is currently initialized. `reinitialize_rime` finalizes
    /// and initializes again so that a redeploy is not served from the caches
    /// above.
    static RIME_INITIALIZED: Mutex<bool> = Mutex::new(false);
    static RIME_USER_DATA_DIR: Mutex<Option<(PathBuf, Vec<u8>)>> = Mutex::new(None);
    static RIME_RUNTIME_DIRS: Mutex<Option<RuntimeDirs>> = Mutex::new(None);
    #[cfg(windows)]
    static RIME_BUILD_READER: Mutex<Option<isolated_deploy::VersionedBuildReader>> =
        Mutex::new(None);
    static RIME_DEPLOYMENT_SIGNATURE: Mutex<Option<String>> = Mutex::new(None);
    static RIME_LUA_SIGNATURE: Mutex<Option<String>> = Mutex::new(None);
    /// `RimeSetup` configures process-wide librime logging and modules. In
    /// particular, calling it again reaches glog's one-time initializer and
    /// aborts the process. Finalizing the Rime service does not undo setup, so
    /// reloads must call `initialize` without repeating `setup`.
    static RIME_SETUP_COMPLETE: Mutex<bool> = Mutex::new(false);
    /// glog keeps the first setup's directory even when librime is finalized
    /// and initialized for another user root. Older librime versions iterate
    /// this directory without catching filesystem exceptions during deployment.
    static RIME_SETUP_LOG_DIR: Mutex<Option<PathBuf>> = Mutex::new(None);
    static DEPLOY_RESULT: Mutex<Option<bool>> = Mutex::new(None);

    /// Deployments serialize against each other — they rename dictionaries
    /// around, share `DEPLOY_RESULT` and must not interleave — but they must
    /// not serialize against key handling, so the librime lock is only taken
    /// for the rime_api calls themselves and never across the path walking,
    /// YAML parsing and result validation around them.
    static DEPLOY_LOCK: Mutex<()> = Mutex::new(());

    pub(crate) struct RimeApiGuard {
        guard: Option<MutexGuard<'static, ()>>,
    }

    impl Drop for RimeApiGuard {
        fn drop(&mut self) {
            self.guard.take();
            RIME_API_LOCK_DEPTH.with(|depth| depth.set(depth.get().saturating_sub(1)));
        }
    }

    /// Serialize the current thread against every other librime caller.
    pub(crate) fn rime_api_lock() -> RimeApiGuard {
        let already_held = RIME_API_LOCK_DEPTH.with(|depth| {
            let current = depth.get();
            depth.set(current.saturating_add(1));
            current > 0
        });
        if already_held {
            return RimeApiGuard { guard: None };
        }
        RimeApiGuard {
            guard: Some(lock_ignore_poison(&RIME_API_LOCK)),
        }
    }

    /// UI callbacks must not wait for another session's native rebuild.
    pub(crate) fn try_rime_api_lock() -> Option<RimeApiGuard> {
        let guard = if RIME_API_LOCK_DEPTH.with(|depth| depth.get() > 0) {
            None
        } else {
            Some(try_lock_ignore_poison(&RIME_API_LOCK)?)
        };
        RIME_API_LOCK_DEPTH.with(|depth| depth.set(depth.get().saturating_add(1)));
        Some(RimeApiGuard { guard })
    }

    /// librime's `RIME_STRUCT_HAS_MEMBER` for `RimeApi`.
    ///
    /// The bindings are generated from the header that was on the build
    /// machine, but the library loaded at run time can be older — a system
    /// librime on Linux, a user-supplied one on Windows. Every member past
    /// `data_size` is then memory librime never wrote, so reading the function
    /// pointer at all is undefined behaviour, not just a null check.
    fn api_has_member(api: *const RimeApi, member_offset: usize) -> bool {
        if api.is_null() {
            return false;
        }
        // SAFETY: `data_size` is the first member of every rime struct, so it
        // is present in every ABI this crate can be loaded against.
        let data_size = unsafe { (*api).data_size };
        if data_size <= 0 {
            return false;
        }
        member_offset < std::mem::size_of::<std::ffi::c_int>() + data_size as usize
    }

    /// The `member` entry point of `api`, or `None` when the loaded librime is
    /// older than the member — see [`api_has_member`].
    ///
    /// Only valid inside an `unsafe` block that holds the librime lock.
    macro_rules! rime_api_member {
        ($api:expr, $member:ident) => {{
            let api: *const RimeApi = $api;
            if api_has_member(api, std::mem::offset_of!(RimeApi, $member)) {
                (*api).$member
            } else {
                None
            }
        }};
    }

    #[cfg(test)]
    mod api_member_tests {
        use super::{
            active_user_dictionary_text, api_has_member, context_commit_preview, ImeState,
        };
        use librime_sys::{RimeApi, RimeContext};
        use std::ffi::{c_int, CString};
        use std::mem::{offset_of, size_of};

        #[cfg(not(target_os = "android"))]
        #[test]
        fn deployment_validation_restores_the_intended_schema() {
            const CASE_ENV: &str = "KEYTAO_DEPLOY_SELECTION_TEST_CASE";
            const ROOT_ENV: &str = "KEYTAO_DEPLOY_SELECTION_TEST_ROOT";
            let cases: &[(&[&str], &str, &str)] = &[
                (&["wanxiang", "easy_en"], "easy_en", "wanxiang"),
                (&["rime_ice", "easy_en", "wanxiang"], "wanxiang", "rime_ice"),
                (&["keytao", "easy_en", "wanxiang"], "easy_en", "easy_en"),
                (&["keytao", "easy_en", "wanxiang"], "keytao", "keytao"),
                (&["keytao", "rime_ice"], "rime_ice", "rime_ice"),
            ];
            if let Ok(case) = std::env::var(CASE_ENV) {
                let root = std::path::PathBuf::from(std::env::var_os(ROOT_ENV).unwrap());
                let (schemas, selected, expected) = cases[case.parse::<usize>().unwrap()];
                let entries = schemas
                    .iter()
                    .map(|schema| format!("  - schema: {schema}\n"))
                    .collect::<String>();
                std::fs::write(
                    root.join("default.yaml"),
                    format!("config_version: '1.0'\nschema_list:\n{entries}"),
                )
                .unwrap();
                std::fs::write(
                    root.join("default.custom.yaml"),
                    format!(
                        "patch:\n  schema_list:\n  {}",
                        entries.replace('\n', "\n  ")
                    ),
                )
                .unwrap();
                for schema in schemas {
                    std::fs::write(
                        root.join(format!("{schema}.schema.yaml")),
                        format!("schema:\n  schema_id: {schema}\n  name: {schema}\n  version: '1.0'\nengine:\n  processors: [ascii_composer, express_editor]\n  segmentors: [ascii_segmentor]\n  translators: [echo_translator]\n"),
                    )
                    .unwrap();
                }
                std::fs::write(
                    root.join("user.yaml"),
                    format!("var:\n  previously_selected_schema: {selected}\n"),
                )
                .unwrap();
                super::deploy(
                    root.to_string_lossy().into_owned(),
                    root.to_string_lossy().into_owned(),
                )
                .unwrap();
                let _rime = super::rime_api_lock();
                unsafe {
                    (librime_sys::rime_get_api()
                        .as_ref()
                        .unwrap()
                        .finalize
                        .unwrap())()
                };
                let user: serde_yaml::Value =
                    serde_yaml::from_slice(&std::fs::read(root.join("user.yaml")).unwrap())
                        .unwrap();
                assert_eq!(
                    user["var"]["previously_selected_schema"].as_str(),
                    Some(expected)
                );
                assert_eq!(
                    crate::deployed_schema_id_from_dir(&root).as_deref(),
                    Some(expected)
                );
                return;
            }

            let suffix = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let root = std::env::temp_dir().join(format!("keytao-deploy-selection-{suffix}"));
            for index in 0..cases.len() {
                let directory = root.join(index.to_string());
                std::fs::create_dir_all(&directory).unwrap();
                let output = std::process::Command::new(std::env::current_exe().unwrap())
                    .args(["--exact", "desktop::api_member_tests::deployment_validation_restores_the_intended_schema"])
                    .env(CASE_ENV, index.to_string())
                    .env(ROOT_ENV, &directory)
                    .output()
                    .unwrap();
                assert!(
                    output.status.success()
                        && String::from_utf8_lossy(&output.stdout).contains("1 passed; 0 failed;"),
                    "case {index}: {}\n{}",
                    String::from_utf8_lossy(&output.stdout),
                    String::from_utf8_lossy(&output.stderr)
                );
            }
            std::fs::remove_dir_all(root).unwrap();
        }

        #[cfg(not(target_os = "android"))]
        #[test]
        fn deployment_file_validation_requires_all_selected_schemas() {
            let suffix = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos();
            let dir = std::env::temp_dir().join(format!("keytao-deploy-files-{suffix}"));
            std::fs::create_dir_all(dir.join("build")).unwrap();
            assert!(super::validate_deployed_schema_files(&dir).is_err());
            std::fs::write(
                dir.join("default.custom.yaml"),
                "patch:\n  schema_list:\n    - schema: first\n    - schema: second\n",
            )
            .unwrap();
            std::fs::write(dir.join("build/first.schema.yaml"), "").unwrap();
            let error = super::validate_deployed_schema_files(&dir).unwrap_err();
            assert!(error.contains("second"), "{error}");
            std::fs::write(dir.join("build/second.schema.yaml"), "").unwrap();
            assert_eq!(
                super::validate_deployed_schema_files(&dir).unwrap(),
                ["first", "second"]
            );
            std::fs::remove_dir_all(dir).unwrap();
        }

        #[test]
        fn members_past_data_size_are_reported_as_missing() {
            librime_sys::rime_struct!(api: RimeApi);
            assert!(api_has_member(&api, offset_of!(RimeApi, setup)));
            assert!(api_has_member(&api, offset_of!(RimeApi, change_page)));

            // An ABI that ends right after `setup`, the way a librime older
            // than these bindings looks.
            let after_setup = offset_of!(RimeApi, setup) + size_of::<usize>();
            api.data_size = (after_setup - size_of::<c_int>()) as c_int;
            assert!(api_has_member(&api, offset_of!(RimeApi, setup)));
            assert!(!api_has_member(&api, offset_of!(RimeApi, change_page)));

            assert!(!api_has_member(std::ptr::null(), 0));
        }

        #[test]
        fn commit_preview_preserves_converted_prefix_and_requires_a_candidate() {
            librime_sys::rime_struct!(context: RimeContext);
            let preview = CString::new("已转换之").unwrap();
            context.commit_text_preview = preview.as_ptr().cast_mut();
            context.menu.num_candidates = 3;
            context.menu.highlighted_candidate_index = 1;
            assert_eq!(unsafe { context_commit_preview(&context) }, "已转换之");

            // Rime may preview raw input even when the menu has no candidate.
            let raw = CString::new("zz").unwrap();
            context.commit_text_preview = raw.as_ptr().cast_mut();
            context.menu.num_candidates = 0;
            assert_eq!(unsafe { context_commit_preview(&context) }, "");
            assert!(ImeState::empty().commit_preview.is_empty());
        }

        #[test]
        fn user_dictionary_snapshot_excludes_deleted_tombstones() {
            assert_eq!(
                active_user_dictionary_text("你好\tni hao\t3"),
                Some("你好".to_owned())
            );
            assert_eq!(active_user_dictionary_text("你好\tni hao\t-3"), None);
            assert_eq!(
                active_user_dictionary_text("ni hao \t你好\tc=3 d=1.5 t=8"),
                Some("你好".to_owned())
            );
            assert_eq!(active_user_dictionary_text("#@/tick\t8"), None);
        }
    }

    #[cfg(any(target_os = "android", target_os = "ios"))]
    extern "C" {
        // Static/mobile librime builds keep plugin modules dormant until required.
        #[link_name = "_Z23rime_require_module_luav"]
        fn rime_require_module_lua();
        #[link_name = "_Z26rime_require_module_leversv"]
        fn rime_require_module_levers();
    }

    #[cfg(any(target_os = "android", all(target_os = "ios", keytao_ios_octagram)))]
    extern "C" {
        #[link_name = "_Z28rime_require_module_octagramv"]
        fn rime_require_module_octagram();
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[cfg_attr(target_os = "linux", link(name = "dl"))]
    extern "C" {
        fn dlopen(filename: *const c_char, flags: i32) -> *mut c_void;
        fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;
        fn dlerror() -> *const c_char;
    }

    #[cfg(target_os = "macos")]
    extern "C" {
        fn dlopen_preflight(filename: *const c_char) -> bool;
    }

    #[cfg(target_os = "windows")]
    #[link(name = "kernel32")]
    extern "system" {
        fn LoadLibraryW(lp_lib_file_name: *const u16) -> *mut c_void;
        fn GetProcAddress(h_module: *mut c_void, lp_proc_name: *const c_char) -> *mut c_void;
        fn GetModuleHandleExW(
            dw_flags: u32,
            lp_module_name: *const u16,
            ph_module: *mut *mut c_void,
        ) -> i32;
        fn GetModuleFileNameW(h_module: *mut c_void, lp_filename: *mut u16, n_size: u32) -> u32;
    }

    #[cfg(test)]
    pub fn setup_only(user_data_dir: String, shared_data_dir: String) -> Result<(), String> {
        setup_only_for_process(user_data_dir, shared_data_dir, DeployProcess::InProcess)
    }

    #[cfg(test)]
    fn setup_only_for_process(
        user_data_dir: String,
        shared_data_dir: String,
        process: DeployProcess,
    ) -> Result<(), String> {
        let control_root = Path::new(&user_data_dir);
        let dirs = RuntimeDirs::resolve(control_root, Path::new(&shared_data_dir))?;
        setup_resolved_runtime(control_root, &dirs, process)
    }

    pub(super) fn setup_resolved_runtime(
        control_root: &Path,
        dirs: &RuntimeDirs,
        process: DeployProcess,
    ) -> Result<(), String> {
        runtime_log::init_for_engine(control_root);
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        crate::rt_log!(Level::Info, "rime", "setup_start");
        let initialized_now = {
            let _rime = rime_api_lock();
            if dirs.active_package_key.is_none() {
                regenerate_rime_lua_for_ime(control_root);
            }
            let mut initialized = lock_ignore_poison(&RIME_INITIALIZED);
            if *initialized {
                false
            } else {
                initialize_rime(control_root, dirs, false)?;
                *initialized = true;
                true
            }
        };
        if initialized_now && process.needs_user_dictionary_cache() {
            initialize_user_dictionary_cache(&dirs.user_data_dir);
        }
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "setup_end",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                initialized = initialized_now,
                librime = librime_runtime_version()
            );
        }
        Ok(())
    }

    pub(crate) fn preview_deployed_candidates(
        user_dir: &Path,
        request: &PreviewRequest,
        snapshot_ready: Option<&mut dyn FnMut() -> Result<(), String>>,
    ) -> Result<CandidatePreview, String> {
        request.validate()?;
        let runtime = RuntimeDirs::resolve(user_dir, user_dir)?;
        #[cfg(windows)]
        let _build_reader = isolated_deploy::VersionedBuildReader::acquire(&runtime)?;
        let schema = resolved_deployed_schema_id(&runtime).ok_or("no active deployed schema")?;
        let directory = preview::PreviewDirectory::snapshot(&runtime)?;
        let _rime = rime_api_lock();
        if *lock_ignore_poison(&RIME_INITIALIZED) {
            return Err("candidate preview requires a fresh child process".into());
        }
        // Rime's user config and user dictionaries are writable only in this snapshot.
        // Compiled dictionaries/models remain in the original, read-only data search path.
        let dirs = RuntimeDirs::flat(directory.path(), &runtime.user_data_dir);
        #[cfg(target_os = "macos")]
        let live_data_stamp = || {
            use std::os::unix::fs::MetadataExt;

            let identity = |path: &Path| match std::fs::metadata(path) {
                Ok(meta) => Ok(Some((meta.dev(), meta.ino(), meta.ctime(), meta.ctime_nsec()))),
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
                Err(error) => Err(format!("inspect compiled preview data: {error}")),
            };
            let mut watched = vec![
                dirs.prebuilt_data_dir.clone(),
                runtime.user_data_dir.join(WANXIANG_GRAMMAR_FILE),
            ];
            watched.extend(SENTENCE_MODEL_FILES.map(|name| runtime.user_data_dir.join(name)));
            for model in deployed_grammar_model_files(&runtime.user_data_dir) {
                if !watched.contains(&model) {
                    watched.push(model);
                }
            }
            watched
                .into_iter()
                .map(|path| identity(&path))
                .collect::<Result<Vec<_>, String>>()
        };
        #[cfg(target_os = "macos")]
        let live_data_before = snapshot_ready.is_some().then(live_data_stamp).transpose()?;
        if let Some(ready) = snapshot_ready {
            ready()?;
        }
        setup_rime(
            &dirs,
            &directory.path().join("log").to_string_lossy(),
            false,
            &runtime.user_data_dir,
        );
        *lock_ignore_poison(&RIME_INITIALIZED) = true;
        let result = preview_session(&schema, request, true);
        let finalized = finalize_rime();
        let preview = result.and_then(|preview| finalized.map(|()| preview))?;
        #[cfg(target_os = "macos")]
        if let Some(before) = live_data_before {
            if live_data_stamp()? != before {
                return Err("Compiled preview data changed during candidate preview".into());
            }
        }
        Ok(preview)
    }

    pub(crate) fn preview_session(
        schema_id: &str,
        request: &PreviewRequest,
        isolated: bool,
    ) -> Result<CandidatePreview, String> {
        request.validate()?;
        let _rime = rime_api_lock();
        // Creating a raw session restores the saved schema without ApplySchema's Save().
        let session = create_session().map_err(|e| format!("create preview session: {e:?}"))?;
        let active = session
            .status()
            .map_err(|e| format!("read preview schema: {e:?}"))?;
        if active.schema_id() != schema_id {
            if !isolated {
                return Err("active preview schema differs from the saved schema".into());
            }
            select_schema_checked(&session, schema_id)?;
        }
        let clear = unsafe {
            let api = rime_get_api();
            let set =
                rime_api_member!(api, set_option).ok_or("preview options API is unavailable")?;
            set(session.session_id, c"ascii_mode".as_ptr(), 0);
            rime_api_member!(api, clear_composition).ok_or("preview clear API is unavailable")?
        };
        let mut page_size = request.page_size;
        let mut candidates = Vec::new();
        let mut preedit = None;
        for probe_key in [b'f', b'a', b'h', b'w', b'2', b'g'] {
            session.process_key(key_event(u32::from(probe_key), 0));
            let context = session.context().ok_or("read preview context failed")?;
            let configured = u8::try_from(context.menu().page_size)
                .ok()
                .filter(|size| *size > 0)
                .ok_or("invalid deployed candidate page size")?;
            let effective_page_size = request.page_size.unwrap_or(configured);
            page_size = Some(effective_page_size);
            let probed: Vec<PreviewCandidate> =
                extract_all_candidates(&session, usize::from(effective_page_size))
                    .ok_or("candidate preview iterator is unavailable")?
                    .into_iter()
                    .map(|candidate| PreviewCandidate {
                        text: candidate.text,
                        comment: candidate.comment.unwrap_or_default(),
                    })
                    .collect();
            let probed_preedit = context
                .composition()
                .preedit
                .filter(|text| !text.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| (probe_key as char).to_string());
            unsafe {
                clear(session.session_id);
            }
            if !probed.is_empty() {
                candidates = probed;
                preedit = Some(probed_preedit);
                break;
            }
            if preedit.is_none() {
                preedit = Some(probed_preedit);
            }
        }
        Ok(CandidatePreview {
            candidates,
            page_size: page_size.ok_or("invalid deployed candidate page size")?,
            preedit,
        })
    }

    static LEARNING_SESSION: Mutex<Option<LearningSessionHost>> = Mutex::new(None);

    struct LearningSessionHost {
        runtime_user_dir: PathBuf,
        reload_signature: Option<String>,
        schema_id: String,
        schema_name: String,
        session: rime_api::Session,
        _snapshot: Option<preview::PreviewDirectory>,
        owns_rime: bool,
    }

    pub(crate) fn drop_learning_session_for_finalize() {
        let _ = lock_ignore_poison(&LEARNING_SESSION).take();
    }

    pub(crate) fn learning_close_session() {
        let _rime = rime_api_lock();
        let host = lock_ignore_poison(&LEARNING_SESSION).take();
        if let Some(LearningSessionHost {
            session,
            _snapshot,
            owns_rime,
            ..
        }) = host
        {
            drop(session);
            if owns_rime {
                let _ = finalize_rime();
            }
            drop(_snapshot);
        }
    }

    fn clear_raw_session(session: &rime_api::Session) {
        unsafe {
            let api = rime_get_api();
            if let Some(clear) = rime_api_member!(api, clear_composition) {
                clear(session.session_id);
            }
        }
        let _ = session.commit();
    }

    fn raw_session_input(session: &rime_api::Session) -> String {
        unsafe {
            let api = rime_get_api();
            let Some(get_input) = rime_api_member!(api, get_input) else {
                return String::new();
            };
            let ptr = get_input(session.session_id);
            if ptr.is_null() {
                String::new()
            } else {
                CStr::from_ptr(ptr).to_string_lossy().into_owned()
            }
        }
    }

    fn ensure_learning_session_locked<'a>(
        slot: &'a mut Option<LearningSessionHost>,
        control_root: &Path,
        requested_schema_id: Option<&str>,
    ) -> Result<&'a mut LearningSessionHost, String> {
        let runtime = RuntimeDirs::resolve(control_root, control_root)?;
        let target_schema = requested_schema_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .or_else(|| resolved_deployed_schema_id(&runtime))
            .or_else(|| deployed_schemas(&runtime.user_data_dir).into_iter().next().map(|s| s.id))
            .ok_or_else(|| "no active deployed schema".to_string())?;
        let reload_signature = ReloadStamp::current_signature(control_root);

        let needs_rebuild = match slot.as_ref() {
            Some(host) => {
                host.runtime_user_dir != runtime.user_data_dir
                    || host.reload_signature != reload_signature
            }
            None => true,
        };

        if needs_rebuild {
            if let Some(old) = slot.take() {
                let owns = old.owns_rime;
                let snap = old._snapshot;
                drop(old.session);
                if owns {
                    let _ = finalize_rime();
                }
                drop(snap);
            }
            let already_init = *lock_ignore_poison(&RIME_INITIALIZED);
            let (snapshot, owns_rime) = if !already_init {
                let snap = preview::PreviewDirectory::snapshot(&runtime)?;
                let dirs = RuntimeDirs::flat(snap.path(), &runtime.user_data_dir);
                setup_rime(
                    &dirs,
                    &snap.path().join("log").to_string_lossy(),
                    false,
                    &runtime.user_data_dir,
                );
                *lock_ignore_poison(&RIME_INITIALIZED) = true;
                (Some(snap), true)
            } else {
                (None, false)
            };
            let session = create_session().map_err(|e| format!("create learning session: {e:?}"))?;
            if let Ok(active) = session.status() {
                if active.schema_id() != target_schema {
                    let _ = select_schema_checked(&session, &target_schema);
                }
            } else {
                let _ = select_schema_checked(&session, &target_schema);
            }
            unsafe {
                let api = rime_get_api();
                if let Some(set) = rime_api_member!(api, set_option) {
                    set(session.session_id, c"ascii_mode".as_ptr(), 0);
                }
            }
            clear_raw_session(&session);
            let (schema_id, schema_name) = match session.status() {
                Ok(status) => (
                    status.schema_id().to_string(),
                    status.schema_name().to_string(),
                ),
                Err(_) => (target_schema.clone(), target_schema.clone()),
            };
            *slot = Some(LearningSessionHost {
                runtime_user_dir: runtime.user_data_dir,
                reload_signature,
                schema_id,
                schema_name,
                session,
                _snapshot: snapshot,
                owns_rime,
            });
        } else if let Some(host) = slot.as_mut() {
            if host.schema_id != target_schema {
                select_schema_checked(&host.session, &target_schema)?;
                unsafe {
                    let api = rime_get_api();
                    if let Some(set) = rime_api_member!(api, set_option) {
                        set(host.session.session_id, c"ascii_mode".as_ptr(), 0);
                    }
                }
                clear_raw_session(&host.session);
                if let Ok(status) = host.session.status() {
                    host.schema_id = status.schema_id().to_string();
                    host.schema_name = status.schema_name().to_string();
                } else {
                    host.schema_id = target_schema;
                }
            }
        }
        Ok(slot.as_mut().expect("learning session initialized"))
    }

    fn read_learning_state(
        host: &LearningSessionHost,
        accepted: bool,
        committed: Option<String>,
    ) -> learning_rime::LearningRimeState {
        let select_keys = session_select_keys(&host.session)
            .unwrap_or_else(|| DEFAULT_SELECT_KEYS.to_string());
        let preedit = host
            .session
            .context()
            .and_then(|ctx| ctx.composition().preedit.map(str::to_string))
            .unwrap_or_default();
        let raw_input = raw_session_input(&host.session);
        let candidates = extract_all_candidates(&host.session, 6)
            .unwrap_or_default()
            .into_iter()
            .enumerate()
            .map(|(idx, cand)| {
                let label = select_keys
                    .chars()
                    .nth(idx)
                    .map(|c| c.to_string())
                    .unwrap_or_else(|| (idx + 1).to_string());
                learning_rime::LearningRimeCandidate {
                    text: cand.text,
                    comment: cand.comment.unwrap_or_default(),
                    label,
                }
            })
            .collect();
        learning_rime::LearningRimeState {
            available: true,
            schema_id: host.schema_id.clone(),
            schema_name: host.schema_name.clone(),
            preedit,
            raw_input,
            committed: committed.filter(|c| !c.is_empty()),
            candidates,
            accepted,
            select_keys,
        }
    }

    fn probe_single_code(
        session: &rime_api::Session,
        select_keys: &str,
        word: &str,
        code: &str,
        allow_prefix_shortcut: bool,
        out: &mut Vec<learning_rime::LearningVerifiedCode>,
    ) {
        clear_raw_session(session);
        let chars: Vec<char> = code.chars().collect();
        if chars.is_empty() {
            return;
        }
        let mut prefix = String::new();
        for (idx, &ch) in chars.iter().enumerate() {
            prefix.push(ch);
            let _ = session.process_key(key_event(u32::from(ch), 0));
            if let Some(commit) = session.commit() {
                if commit.text() == word {
                    out.push(learning_rime::LearningVerifiedCode {
                        code: prefix.clone(),
                        effective_keys: prefix,
                        candidate_index: 0,
                        auto_commit: true,
                        needs_space: false,
                    });
                    clear_raw_session(session);
                    return;
                }
                // Auto-committed something else — this code sequence does not produce `word`.
                clear_raw_session(session);
                return;
            }
            let is_last = idx + 1 == chars.len();
            if !is_last && allow_prefix_shortcut {
                if let Some(cands) = extract_all_candidates(session, 1) {
                    if cands.first().is_some_and(|c| c.text == word) {
                        out.push(learning_rime::LearningVerifiedCode {
                            code: prefix.clone(),
                            effective_keys: prefix.clone(),
                            candidate_index: 0,
                            auto_commit: false,
                            needs_space: true,
                        });
                    }
                }
            }
        }
        if let Some(cands) = extract_all_candidates(session, 9) {
            if let Some(pos) = cands.iter().position(|c| c.text == word) {
                if pos == 0 {
                    out.push(learning_rime::LearningVerifiedCode {
                        code: code.to_string(),
                        effective_keys: code.to_string(),
                        candidate_index: 0,
                        auto_commit: false,
                        needs_space: true,
                    });
                } else if let Some(sel) = select_keys.chars().nth(pos) {
                    let mut eff = code.to_string();
                    eff.push(sel);
                    out.push(learning_rime::LearningVerifiedCode {
                        code: code.to_string(),
                        effective_keys: eff,
                        candidate_index: pos,
                        auto_commit: false,
                        needs_space: false,
                    });
                }
            }
        }
        clear_raw_session(session);
    }

    pub(crate) fn learning_verify_codes(
        control_root: &Path,
        schema_id: Option<&str>,
        requests: &[(String, Vec<String>)],
        phrase_concats: &[(String, Vec<String>)],
    ) -> Result<(String, String, HashMap<String, Vec<learning_rime::LearningVerifiedCode>>), String> {
        let _rime = rime_api_lock();
        let mut slot = lock_ignore_poison(&LEARNING_SESSION);
        let host = ensure_learning_session_locked(&mut slot, control_root, schema_id)?;
        clear_raw_session(&host.session);
        let select_keys = session_select_keys(&host.session)
            .unwrap_or_else(|| DEFAULT_SELECT_KEYS.to_string());
        let mut verified: HashMap<String, Vec<learning_rime::LearningVerifiedCode>> =
            HashMap::new();

        for (word, codes) in requests {
            let mut found = Vec::new();
            for code in codes.iter().take(6) {
                probe_single_code(&host.session, &select_keys, word, code, true, &mut found);
            }
            if !found.is_empty() {
                found.sort_by(|a, b| {
                    a.effective_keys
                        .chars()
                        .count()
                        .cmp(&b.effective_keys.chars().count())
                        .then_with(|| a.candidate_index.cmp(&b.candidate_index))
                        .then_with(|| b.auto_commit.cmp(&a.auto_commit))
                        .then_with(|| a.effective_keys.cmp(&b.effective_keys))
                });
                let mut seen = std::collections::HashSet::new();
                found.retain(|item| seen.insert(item.effective_keys.clone()));
                found.truncate(6);
                verified.insert(word.clone(), found);
            }
        }

        for (phrase, codes) in phrase_concats {
            if verified.contains_key(phrase) {
                continue;
            }
            let mut found = Vec::new();
            for code in codes.iter().take(2) {
                probe_single_code(&host.session, &select_keys, phrase, code, false, &mut found);
            }
            // Only keep synthesized phrase codes that rank cleanly (top 2 candidates).
            found.retain(|item| item.candidate_index <= 1);
            if !found.is_empty() {
                found.sort_by(|a, b| {
                    a.effective_keys
                        .chars()
                        .count()
                        .cmp(&b.effective_keys.chars().count())
                        .then_with(|| a.candidate_index.cmp(&b.candidate_index))
                        .then_with(|| a.effective_keys.cmp(&b.effective_keys))
                });
                let mut seen = std::collections::HashSet::new();
                found.retain(|item| seen.insert(item.effective_keys.clone()));
                found.truncate(4);
                verified.insert(phrase.clone(), found);
            }
        }

        clear_raw_session(&host.session);
        Ok((host.schema_id.clone(), host.schema_name.clone(), verified))
    }

    pub(crate) fn learning_process_key(
        control_root: &Path,
        schema_id: Option<&str>,
        keycode: u32,
        mask: u32,
    ) -> Result<learning_rime::LearningRimeState, String> {
        let _rime = rime_api_lock();
        let mut slot = lock_ignore_poison(&LEARNING_SESSION);
        let host = ensure_learning_session_locked(&mut slot, control_root, schema_id)?;
        let status = host.session.process_key(key_event(keycode, mask));
        let committed = host.session.commit().map(|c| c.text().to_string());
        Ok(read_learning_state(
            host,
            matches!(status, KeyStatus::Accept),
            committed,
        ))
    }

    pub(crate) fn learning_reset_session(
        control_root: &Path,
        schema_id: Option<&str>,
    ) -> Result<learning_rime::LearningRimeState, String> {
        let _rime = rime_api_lock();
        let mut slot = lock_ignore_poison(&LEARNING_SESSION);
        let host = ensure_learning_session_locked(&mut slot, control_root, schema_id)?;
        clear_raw_session(&host.session);
        Ok(read_learning_state(host, true, None))
    }

    /// Tear librime down, leaving the process without an instance.
    ///
    /// Only for callers that already drained every live engine — see
    /// [`crate::reinitialize`], the entry point that does.
    pub(crate) fn finalize_rime() -> Result<(), String> {
        {
            let _rime = rime_api_lock();
            learning_rime::on_before_finalize_rime();
            let mut initialized = lock_ignore_poison(&RIME_INITIALIZED);
            if !*initialized {
                clear_user_dictionary_cache();
                return Ok(());
            }
            unsafe {
                let api = rime_get_api();
                let finalize = (*api)
                    .finalize
                    .ok_or("librime finalize API is unavailable")?;
                finalize();
            }
            *initialized = false;
            *lock_ignore_poison(&RIME_USER_DATA_DIR) = None;
            *lock_ignore_poison(&RIME_RUNTIME_DIRS) = None;
            #[cfg(windows)]
            drop(lock_ignore_poison(&RIME_BUILD_READER).take());
        }
        clear_user_dictionary_cache();
        Ok(())
    }

    /// Finalize librime and initialize it again.
    ///
    /// librime caches compiled config, tables and prisms behind `weak_ptr`s that
    /// are only re-read once the last reference is gone, so reloading after a
    /// deployment means tearing the whole engine down. Callers must have dropped
    /// every live session first, otherwise the sessions outlive their engine —
    /// which is why the crate-level [`crate::reinitialize`] is the only public
    /// way in.
    pub(crate) fn reinitialize_rime(
        user_data_dir: String,
        shared_data_dir: String,
    ) -> Result<(), String> {
        let control_root = Path::new(&user_data_dir);
        let dirs = RuntimeDirs::resolve(control_root, Path::new(&shared_data_dir))?;
        reinitialize_resolved_runtime(control_root, &dirs)
    }

    pub(super) fn reinitialize_resolved_runtime(
        control_root: &Path,
        dirs: &RuntimeDirs,
    ) -> Result<(), String> {
        {
            let _rime = rime_api_lock();
            if dirs.active_package_key.is_none() {
                regenerate_rime_lua_for_ime(control_root);
            }
            finalize_rime()?;
            let mut initialized = lock_ignore_poison(&RIME_INITIALIZED);
            initialize_rime(control_root, dirs, false)?;
            *initialized = true;
        }
        initialize_user_dictionary_cache(&dirs.user_data_dir);
        Ok(())
    }

    fn capture_deployment_log(user_dir: &Path) -> deployment_log::DeploymentLog {
        // glog keeps the first setup's directory across runtime switches.
        let directory = lock_ignore_poison(&RIME_SETUP_LOG_DIR)
            .clone()
            .unwrap_or_else(|| rime_log_dir(user_dir));
        deployment_log::DeploymentLog::capture(directory)
    }

    /// Initialize and fully deploy librime.
    /// `setup` + `initialize` run only on the first call; subsequent calls only
    /// re-run `full_deploy_and_wait` so that newly installed schemas are picked up.
    /// Android deploys one schema at a time to keep large dependency graphs from
    /// exhausting the app process while producing the same build artifacts.
    /// Blocking — run inside `tokio::task::spawn_blocking` when called from async code.
    pub fn deploy(user_data_dir: String, shared_data_dir: String) -> Result<(), String> {
        deploy_for_process(user_data_dir, shared_data_dir, DeployProcess::InProcess)
    }

    pub fn deploy_for_process(
        user_data_dir: String,
        shared_data_dir: String,
        process: DeployProcess,
    ) -> Result<(), String> {
        let control_root = Path::new(&user_data_dir);
        runtime_log::init_for_engine(control_root);
        let dirs = RuntimeDirs::resolve(control_root, Path::new(&shared_data_dir))?;
        let user_dir = dirs.user_data_dir.as_path();
        let shared_dir = dirs.shared_data_dir.as_path();
        let package_shared = dirs.package_shared();
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let schema_count = started
            .map(|_| parse_schema_list_from_dir(user_dir).len())
            .unwrap_or_default();
        crate::rt_log!(
            Level::Info,
            "rime",
            "deploy_start",
            schema_count = schema_count
        );
        let _deploy = lock_ignore_poison(&DEPLOY_LOCK);
        let result = (|| {
            let deploy_log = capture_deployment_log(control_root);
            #[cfg(not(target_os = "android"))]
            let input_snapshot = if cfg!(target_os = "ios") {
                None
            } else {
                desktop_inputs::snapshot(user_dir, shared_dir)
            };
            #[cfg(not(target_os = "android"))]
            let selective = desktop_deploy_plan(user_dir, shared_dir);
            #[cfg(not(target_os = "android"))]
            begin_desktop_deployment(user_dir, shared_dir, selective.as_deref())?;
            #[cfg(target_os = "android")]
            begin_deployment(user_dir)?;

            #[cfg(target_os = "windows")]
            patch_windows_lua_compatibility(user_dir)?;

            setup_resolved_runtime(control_root, &dirs, process)?;

            #[cfg(target_os = "android")]
            {
                deploy_android_staged(user_dir, package_shared)
                    .map_err(|error| deploy_log.failure_message(Some(&error)))?;
            }

            #[cfg(not(target_os = "android"))]
            {
                let selective_requested = selective.is_some();
                let deployed = if let Some(changed) = selective {
                    deploy_desktop_selective(user_dir, &changed, package_shared)
                } else {
                    Ok(None)
                }
                .map_err(|error| {
                    deploy_log.failure_message(Some(&format!("依赖部署失败：{error}")))
                })?;
                let deployed = if let Some(deployed) = deployed {
                    deployed
                } else {
                    if selective_requested {
                        begin_desktop_deployment(user_dir, shared_dir, None)?;
                    }
                    prepare_missing_desktop_schemas(user_dir, shared_dir)?;
                    if !full_deploy_and_wait(user_dir)
                        .map_err(|error| deploy_log.failure_message(Some(&error)))?
                    {
                        return Err(deploy_log.failure_message(None));
                    }
                    deploy_desktop_schema_dependencies(user_dir, None, package_shared)
                        .map_err(|error| {
                            deploy_log.failure_message(Some(&format!("依赖部署失败：{error}")))
                        })?
                        .ok_or("full deployment did not finish")?
                };
                patch_neutral_grammar(user_dir);
                validate_deployed_schemas(user_dir, &deployed, dirs.active_package_key.is_some())
                    .map_err(|error| {
                        deploy_log.failure_message(Some(&format!("部署验证失败：{error}")))
                    })?;
            }
            complete_resolved_deployment(user_dir, package_shared, || {
                #[cfg(not(target_os = "android"))]
                record_desktop_deployment(user_dir, shared_dir, input_snapshot.as_ref())?;
                prune_rime_build_artifacts(user_dir, Some(shared_dir)).map(|_| ())
            })?;
            Ok(())
        })();
        if result.is_err() {
            let _ = mark_deployment_failed(user_dir);
        }
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "deploy_end",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                schema_count = schema_count,
                ok = result.is_ok()
            );
        }
        result
    }

    pub(crate) fn deploy_resolved_runtime(
        control_root: &Path,
        dirs: &RuntimeDirs,
        mut progress: impl FnMut(DeployStep),
    ) -> Result<(), String> {
        let _deploy = lock_ignore_poison(&DEPLOY_LOCK);
        let user_dir = dirs.user_data_dir.as_path();
        let shared_dir = dirs.shared_data_dir.as_path();
        let package_shared = dirs.package_shared();
        let deploy_log = capture_deployment_log(control_root);
        begin_deployment_with_invalidation(user_dir, false)?;
        #[cfg(target_os = "windows")]
        patch_windows_lua_compatibility(user_dir)?;
        {
            let _rime = rime_api_lock();
            let mut initialized = lock_ignore_poison(&RIME_INITIALIZED);
            if *initialized {
                return Err("librime is already initialized in the deployment worker".into());
            }
            // Materialization already prepared this package's Lua in the staged user directory.
            initialize_rime(control_root, dirs, false)?;
            *initialized = true;
        }
        let result = (|| {
            progress(DeployStep::Compile);
            if !full_deploy_and_wait(user_dir)
                .map_err(|error| deploy_log.failure_message(Some(&error)))?
            {
                return Err(deploy_log.failure_message(None));
            }
            let deployed = deploy_desktop_schema_dependencies(user_dir, None, package_shared)
                .map_err(|error| deploy_log.failure_message(Some(&error)))?
                .ok_or("full deployment did not finish")?;
            progress(DeployStep::Validate);
            validate_deployed_schemas(user_dir, &deployed, dirs.active_package_key.is_some())
                .map_err(|error| deploy_log.failure_message(Some(&error)))?;
            complete_resolved_deployment(user_dir, package_shared, || {
                progress(DeployStep::Prune);
                prune_rime_build_artifacts(user_dir, Some(shared_dir)).map(|_| ())
            })
        })();
        result.and(finalize_rime())
    }

    #[cfg(target_os = "android")]
    struct AndroidDictionaryOverride {
        source: PathBuf,
        backup: PathBuf,
    }

    #[cfg(target_os = "android")]
    impl Drop for AndroidDictionaryOverride {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.source);
            if std::fs::rename(&self.backup, &self.source).is_err()
                && std::fs::copy(&self.backup, &self.source).is_ok()
            {
                let _ = std::fs::remove_file(&self.backup);
            }
        }
    }

    #[cfg(target_os = "android")]
    fn prepare_android_auxiliary_dictionary(
        user_dir: &Path,
        schema_id: &str,
    ) -> Result<Option<AndroidDictionaryOverride>, String> {
        // LiangFen is a character-only reverse lookup dependency in XMJD and TXJX.
        // Importing essay phrases cannot affect that lookup but exceeds low-memory devices.
        if schema_id != "liangfen" {
            return Ok(None);
        }

        let source = user_dir.join("liangfen.dict.yaml");
        let backup = user_dir.join(".liangfen.dict.yaml.keytao-backup");
        if backup.is_file() {
            let current = std::fs::read_to_string(&source).unwrap_or_default();
            if current.contains(android_auxiliary_dictionary_marker()) {
                let _ = std::fs::remove_file(&source);
                std::fs::rename(&backup, &source)
                    .map_err(|error| format!("failed to restore LiangFen dictionary: {error}"))?;
            } else {
                let _ = std::fs::remove_file(&backup);
            }
        }

        let original = std::fs::read_to_string(&source)
            .map_err(|error| format!("failed to read LiangFen dictionary: {error}"))?;
        let Some(patched) = patch_android_auxiliary_dictionary(&original) else {
            return Ok(None);
        };

        std::fs::rename(&source, &backup)
            .map_err(|error| format!("failed to stage LiangFen dictionary: {error}"))?;
        if let Err(error) = std::fs::write(&source, patched) {
            let _ = std::fs::rename(&backup, &source);
            return Err(format!(
                "failed to write Android LiangFen dictionary: {error}"
            ));
        }
        Ok(Some(AndroidDictionaryOverride { source, backup }))
    }

    fn initialize_rime(
        control_root: &Path,
        dirs: &RuntimeDirs,
        deployer_only: bool,
    ) -> Result<(), String> {
        #[cfg(windows)]
        let build_reader = isolated_deploy::VersionedBuildReader::acquire(dirs)?;
        let user_dir = dirs.user_data_dir.as_path();
        let lua_prepared = !lock_ignore_poison(&PROCESS_RIME.lua_retry_after)
            .as_ref()
            .is_some_and(|(root, _)| root == control_root);
        *lock_ignore_poison(&RIME_LUA_SIGNATURE) = lua_prepared
            .then(|| {
                rime_lua::signature_for_runtime(control_root, dirs)
                    .ok()
                    .flatten()
            })
            .flatten();
        *lock_ignore_poison(&RIME_DEPLOYMENT_SIGNATURE) =
            ReloadStamp::signature_at(&dirs.staging_dir.join(DEPLOYED_FILE));
        patch_neutral_grammar(user_dir);
        let log_dir = rime_log_dir(control_root);

        let _ = std::fs::create_dir_all(&dirs.staging_dir);
        if dirs.active_package_key.is_none() {
            let _ = std::fs::create_dir_all(&dirs.prebuilt_data_dir);
        }
        let _ = std::fs::create_dir_all(&log_dir);

        if dirs.active_package_key.as_deref().is_some_and(|key| {
            RuntimeDirs::isolated_user_data_dir(control_root, key).as_deref() == Some(user_dir)
        }) {
            ensure_installation_branding(control_root, user_dir);
        }
        setup_rime(dirs, &log_dir.to_string_lossy(), deployer_only, user_dir);
        *lock_ignore_poison(&RIME_RUNTIME_DIRS) = Some(dirs.clone());
        #[cfg(windows)]
        {
            *lock_ignore_poison(&RIME_BUILD_READER) = build_reader;
        }
        Ok(())
    }

    fn read_control_installation_id(control_root: &Path) -> Option<String> {
        let text = std::fs::read_to_string(control_root.join("installation.yaml")).ok()?;
        let value: serde_yaml::Value = serde_yaml::from_str(&text).ok()?;
        let id = value.as_mapping()?.get("installation_id")?.as_str()?.trim();
        (!id.is_empty()).then(|| id.to_owned())
    }

    fn patch_installation_id_yaml(
        text: &str,
        mapping: &serde_yaml::Mapping,
        installation_id: &str,
    ) -> Option<String> {
        let scalar = serde_json::to_string(installation_id).ok()?;
        let newline = if text.contains("\r\n") { "\r\n" } else { "\n" };
        let mut lines = Vec::new();
        let mut replaced = false;
        let mut in_replaced_value = false;
        for line in text.lines() {
            if in_replaced_value
                && line.starts_with(char::is_whitespace)
                && !line.trim_start().starts_with('#')
            {
                continue;
            }
            if !line.trim().is_empty() && !line.trim_start().starts_with('#') {
                in_replaced_value = false;
            }
            let key = line.split_once(':').map(|(key, _)| key);
            if key != Some("installation_id") {
                lines.push(line.to_owned());
                continue;
            }
            replaced = true;
            in_replaced_value = true;
            let comment = yaml_inline_comment(line);
            let suffix = if comment.is_empty() {
                String::new()
            } else {
                format!(" {comment}")
            };
            lines.push(format!("installation_id: {scalar}{suffix}"));
        }
        if !replaced {
            lines.push(format!("installation_id: {scalar}"));
        }
        let patched = format!("{}{newline}", lines.join(newline));
        if serde_yaml::from_str::<serde_yaml::Value>(&patched).ok()
            == Some(serde_yaml::Value::Mapping(mapping.clone()))
        {
            Some(patched)
        } else {
            serde_yaml::to_string(mapping).ok()
        }
    }

    fn ensure_installation_branding(control_root: &Path, user_dir: &Path) {
        let path = user_dir.join("installation.yaml");
        let inherited_id = read_control_installation_id(control_root);
        let metadata = std::fs::symlink_metadata(&path);
        let missing = metadata
            .as_ref()
            .is_err_and(|error| error.kind() == std::io::ErrorKind::NotFound);
        if missing {
            let mut branding =
                String::from("distribution_name: KeyTao\ndistribution_code_name: keytao\n");
            if let Some(id) = inherited_id.as_deref() {
                if let Ok(scalar) = serde_json::to_string(id) {
                    branding.push_str("installation_id: ");
                    branding.push_str(&scalar);
                    branding.push('\n');
                }
            }
            #[cfg(not(target_os = "android"))]
            let result = schema_switch_request::create_file_atomic(&path, branding.as_bytes());
            #[cfg(target_os = "android")]
            let result = {
                // Android shared storage can reject hard links.
                use std::io::Write;
                std::fs::File::create_new(&path)
                    .and_then(|mut file| file.write_all(branding.as_bytes()))
            };
            match result {
                Ok(()) => return,
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(error) => {
                    eprintln!("KeyTao: could not write {}: {error}", path.display());
                    return;
                }
            }
        }
        let Some(id) = inherited_id else {
            return;
        };
        if !std::fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file()) {
            return;
        }
        let Ok(text) = std::fs::read_to_string(&path) else {
            return;
        };
        let Ok(value) = serde_yaml::from_str::<serde_yaml::Value>(&text) else {
            return;
        };
        let mut mapping = match value {
            serde_yaml::Value::Null => serde_yaml::Mapping::new(),
            serde_yaml::Value::Mapping(mapping) => mapping,
            _ => return,
        };
        let has_id = match mapping.get("installation_id") {
            None | Some(serde_yaml::Value::Null) => false,
            Some(serde_yaml::Value::String(existing)) => !existing.trim().is_empty(),
            Some(_) => true,
        };
        if has_id {
            return;
        }
        mapping.insert("installation_id".into(), id.clone().into());
        let Some(updated) = patch_installation_id_yaml(&text, &mapping, &id) else {
            return;
        };
        if let Err(error) = crate::write_file_atomic(&path, updated.as_bytes()) {
            eprintln!("KeyTao: could not update {}: {error}", path.display());
        }
    }

    pub(super) fn loaded_runtime() -> Option<RuntimeDirs> {
        lock_ignore_poison(&RIME_RUNTIME_DIRS).clone()
    }

    pub(super) fn loaded_package_changed(wanted: &RuntimeDirs) -> bool {
        lock_ignore_poison(&RIME_RUNTIME_DIRS)
            .as_ref()
            .is_some_and(|loaded| loaded.active_package_key != wanted.active_package_key)
    }

    pub(super) fn loaded_schema_root(control_root: &Path) -> PathBuf {
        lock_ignore_poison(&RIME_RUNTIME_DIRS)
            .as_ref()
            .filter(|dirs| dirs.active_package_key.is_some())
            .map_or_else(
                || control_root.to_path_buf(),
                |dirs| dirs.user_data_dir.clone(),
            )
    }

    pub(super) fn loaded_deployment_is_current(dirs: &RuntimeDirs) -> bool {
        if dirs.active_package_key.is_some()
            && lock_ignore_poison(&RIME_RUNTIME_DIRS)
                .as_ref()
                .is_none_or(|loaded| loaded.staging_dir != dirs.staging_dir)
        {
            return false;
        }
        let current = ReloadStamp::signature_at(&dirs.staging_dir.join(DEPLOYED_FILE));
        current.is_some() && *lock_ignore_poison(&RIME_DEPLOYMENT_SIGNATURE) == current
    }

    pub(super) fn loaded_lua_is_current(user_dir: &Path) -> bool {
        let signature = match loaded_runtime().filter(|dirs| dirs.active_package_key.is_some()) {
            Some(dirs) => rime_lua::signature_for_runtime(user_dir, &dirs),
            None => rime_lua::signature(user_dir),
        };
        signature.is_ok_and(|signature| *lock_ignore_poison(&RIME_LUA_SIGNATURE) == signature)
    }

    fn deploy_desktop_schema_dependencies(
        user_dir: &Path,
        changed: Option<&[String]>,
        package_shared: Option<&Path>,
    ) -> Result<Option<Vec<String>>, String> {
        let initial_schemas = parse_schema_list_from_dir(user_dir);
        if initial_schemas.is_empty() {
            return Err("no schema selected in default.custom.yaml".into());
        }

        let mut visited: HashSet<String> = initial_schemas.iter().cloned().collect();
        let mut pending = std::collections::VecDeque::new();
        let mut deployed = Vec::new();
        #[cfg(not(target_os = "android"))]
        let trusted = changed.and_then(|_| desktop_inputs::recorded_schema_ids(user_dir));
        #[cfg(target_os = "android")]
        let trusted: Option<std::collections::BTreeSet<String>> = None;
        for schema_id in &initial_schemas {
            let compiled = compiled_schema_path(user_dir, schema_id)?;
            let needs_deploy = changed.is_some_and(|ids| ids.contains(schema_id))
                || !compiled.is_file()
                || cfg!(target_os = "ios");
            if needs_deploy && !deploy_listed_schema_from(user_dir, schema_id, package_shared)? {
                continue;
            }
            require_compiled_schema(&compiled, schema_id)?;
            if changed.is_none() || needs_deploy {
                deployed.push(schema_id.clone());
            }
            pending.extend(schema_dependencies_from_file(&compiled));
        }
        require_any_compiled_schema(user_dir, &initial_schemas)?;

        while let Some(schema_id) = pending.pop_front() {
            if !visited.insert(schema_id.clone()) {
                continue;
            }

            if changed.is_some() && !trusted.as_ref().is_some_and(|ids| ids.contains(&schema_id)) {
                // New dependency edges can expose stale inactive builds, even through includes.
                return Ok(None);
            }

            let source = schema_source_path(user_dir, package_shared, &schema_id);
            if !source.is_file() {
                continue;
            }
            let compiled = compiled_schema_path(user_dir, &schema_id)?;
            if !compiled.is_file() || changed.is_some_and(|ids| ids.contains(&schema_id)) {
                deploy_schema_file(&source)?;
                deployed.push(schema_id.clone());
            } else if changed.is_none() {
                deployed.push(schema_id.clone());
            }
            require_compiled_schema(&compiled, &schema_id)?;
            pending.extend(schema_dependencies_from_file(&compiled));
        }
        Ok(Some(deployed))
    }

    #[cfg(not(target_os = "android"))]
    fn desktop_deploy_signature(user_dir: &Path, shared_dir: &Path) -> Result<String, String> {
        let dirs = RuntimeDirs::resolve(user_dir, shared_dir)?;
        Ok(format!(
            "{};librime/{};shared/{}",
            deployment_fingerprint(user_dir)?,
            librime_runtime_version().ok_or("librime version is unavailable")?,
            dirs.shared_data_dir.display()
        ))
    }

    #[cfg(not(target_os = "android"))]
    fn desktop_deploy_plan(user_dir: &Path, shared_dir: &Path) -> Option<Vec<String>> {
        let build = RuntimeDirs::resolve(user_dir, user_dir).ok()?.staging_dir;
        if cfg!(target_os = "ios")
            || build.join(DEPLOYING_FILE).exists()
            || build.join(".keytao-deploy-failed").exists()
            || !build.join(DEPLOYED_FILE).is_file()
        {
            return None;
        }
        let changed = desktop_inputs::changed_schemas(
            user_dir,
            shared_dir,
            &parse_schema_list_from_dir(user_dir),
            &desktop_deploy_signature(user_dir, shared_dir).ok()?,
        )?;
        // The granular schema deployer accepts user sources; shared-only changes use maintenance.
        changed
            .iter()
            .all(|id| user_dir.join(format!("{id}.schema.yaml")).is_file())
            .then_some(changed)
    }

    #[cfg(not(target_os = "android"))]
    fn begin_desktop_deployment(
        user_dir: &Path,
        shared_dir: &Path,
        changed: Option<&[String]>,
    ) -> Result<(), String> {
        if cfg!(target_os = "ios") {
            return begin_deployment(user_dir);
        }
        let config_current =
            changed.is_some() && desktop_inputs::default_config_is_current(user_dir, shared_dir);
        let schemas = if let Some(changed) = changed {
            changed.to_vec()
        } else {
            let mut schemas = parse_schema_list_from_dir(user_dir);
            let mut index = 0;
            while index < schemas.len() {
                for dependency in
                    schema_dependencies_from_file(&compiled_schema_path(user_dir, &schemas[index])?)
                {
                    if !schemas.contains(&dependency) {
                        schemas.push(dependency);
                    }
                }
                index += 1;
            }
            let fingerprints = schema_input_fingerprints(user_dir, &schemas)?;
            let desktop_changed = desktop_inputs::changed_schema_inputs(user_dir, shared_dir);
            schemas.retain(|id| {
                fingerprints.get(id).is_none_or(Option::is_none)
                    || desktop_changed
                        .as_ref()
                        .is_some_and(|changed| changed.contains(id))
            });
            schemas
        };
        begin_deployment_with_invalidation(user_dir, changed.is_none())?;
        invalidate_rime_build_artifacts(user_dir, &schemas, &[])?;
        // ConfigFileUpdate only checks timestamps; content receipts also catch same-mtime edits.
        if !config_current {
            remove_rime_build_artifact(
                &RuntimeDirs::resolve(user_dir, user_dir)?
                    .staging_dir
                    .join("default.yaml"),
            )?;
        }
        Ok(())
    }

    #[cfg(not(target_os = "android"))]
    fn record_desktop_deployment(
        user_dir: &Path,
        shared_dir: &Path,
        snapshot: Option<&desktop_inputs::SourceSnapshot>,
    ) -> Result<(), String> {
        if cfg!(target_os = "ios") {
            return Ok(());
        }
        desktop_inputs::record(
            user_dir,
            shared_dir,
            &parse_schema_list_from_dir(user_dir),
            &desktop_deploy_signature(user_dir, shared_dir)?,
            snapshot,
        )
    }

    #[cfg(not(target_os = "android"))]
    fn prepare_missing_desktop_schemas(user_dir: &Path, shared_dir: &Path) -> Result<(), String> {
        if cfg!(target_os = "ios") {
            return Ok(());
        }
        let schemas = parse_schema_list_from_dir(user_dir);
        let mut missing = false;
        for id in &schemas {
            let name = format!("{id}.schema.yaml");
            if !user_dir.join(&name).is_file() && !shared_dir.join(&name).is_file() {
                deploy_listed_schema(user_dir, id)?;
                missing = true;
            }
        }
        if missing {
            let _rime = rime_api_lock();
            unsafe {
                let initialize = rime_api_member!(rime_get_api(), deployer_initialize)
                    .ok_or("librime deployer initialization API is unavailable")?;
                initialize(std::ptr::null_mut());
            }
            deploy_config_file("default.yaml", "config_version")?;
            write_effective_default_schema_list(
                user_dir,
                &effective_schema_list(user_dir, schemas),
            )?;
        }
        Ok(())
    }

    #[cfg(not(target_os = "android"))]
    fn deploy_desktop_selective(
        user_dir: &Path,
        changed: &[String],
        package_shared: Option<&Path>,
    ) -> Result<Option<Vec<String>>, String> {
        {
            let _rime = rime_api_lock();
            prepare_deployment_log_directory()?;
            unsafe {
                let api = rime_get_api();
                let initialize = rime_api_member!(api, deployer_initialize)
                    .ok_or("librime deployer initialization API is unavailable")?;
                let run = rime_api_member!(api, run_task)
                    .ok_or("librime deployment task API is unavailable")?;
                initialize(std::ptr::null_mut());
                run(c"clean_old_log_files".as_ptr());
                if run(c"installation_update".as_ptr()) == 0 {
                    return Err("failed to update Rime installation".into());
                }
            }
        }
        // A trusted same-version full deployment already upgraded legacy userdbs;
        // new legacy databases force full maintenance. Trash cleanup only moves old files.
        update_neutral_grammar(user_dir, false);
        let result = (|| {
            deploy_config_file("default.yaml", "config_version")?;
            let deployed =
                deploy_desktop_schema_dependencies(user_dir, Some(changed), package_shared)?;
            let _rime = rime_api_lock();
            unsafe {
                let api = rime_get_api();
                let open = rime_api_member!(api, user_config_open)
                    .ok_or("librime user config API is unavailable")?;
                let close = rime_api_member!(api, config_close)
                    .ok_or("librime config close API is unavailable")?;
                let set = rime_api_member!(api, config_set_int)
                    .ok_or("librime config setter is unavailable")?;
                let mut config: RimeConfig = std::mem::zeroed();
                if open(c"user".as_ptr(), &mut config) == 0 {
                    return Err("cannot open Rime user config".into());
                }
                let now = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_secs() as i32;
                let saved = set(&mut config, c"var/last_build_time".as_ptr(), now);
                close(&mut config);
                if saved == 0 {
                    return Err("cannot save Rime last build time".into());
                }
            }
            Ok(deployed)
        })();
        patch_neutral_grammar(user_dir);
        result
    }

    fn validate_deployed_schema_files(user_dir: &Path) -> Result<Vec<String>, String> {
        let schemas = effective_schema_list(user_dir, parse_schema_list_from_dir(user_dir));
        if schemas.is_empty() {
            return Err("no schema selected in default.custom.yaml".into());
        }
        for schema_id in &schemas {
            require_compiled_schema(&compiled_schema_path(user_dir, schema_id)?, schema_id)?;
        }
        Ok(schemas)
    }

    fn validate_deployed_schemas(
        user_dir: &Path,
        deployed: &[String],
        isolated: bool,
    ) -> Result<(), String> {
        let schemas = validate_deployed_schema_files(user_dir)?;
        // Validation selections persist in user.yaml, even when validation fails.
        let schema_to_keep = if isolated {
            deployed_schema_id_from_dir(user_dir)
                .filter(|schema| schemas.contains(schema))
                .or_else(|| preferred_isolated_schema_from_list(schemas.clone()))
        } else if schemas.iter().all(|schema| is_addon_schema(schema)) {
            schemas.first().cloned()
        } else {
            deployed_schema_id_from_dir(user_dir)
                .filter(|schema| schemas.contains(schema))
                .or_else(|| preferred_schema_from_list(schemas.clone()))
        };
        let schemas = validation_schema_list(&schemas, deployed, schema_to_keep.as_deref());
        let _rime = rime_api_lock();
        let session =
            create_session().map_err(|error| format!("create validation session: {error:?}"))?;
        let result = schemas
            .iter()
            .try_for_each(|schema_id| select_schema_checked(&session, schema_id));
        let restored = schema_to_keep
            .as_deref()
            .filter(|id| result.is_err() || schemas.last().map(String::as_str) != Some(id))
            .map_or(Ok(()), |schema_id| {
                select_schema_checked(&session, schema_id)
            });
        result.and(restored)
    }

    fn validation_schema_list(
        schemas: &[String],
        deployed: &[String],
        active: Option<&str>,
    ) -> Vec<String> {
        let mut validate: Vec<_> = schemas
            .iter()
            .filter(|id| deployed.contains(id) && Some(id.as_str()) != active)
            .cloned()
            .collect();
        if let Some(active) = active {
            validate.push(active.to_owned());
        }
        validate
    }

    #[cfg(target_os = "android")]
    fn deploy_android_staged(user_dir: &Path, package_shared: Option<&Path>) -> Result<(), String> {
        deploy_config_file("default.yaml", "config_version")?;

        let initial_schemas = parse_schema_list_from_dir(user_dir);
        if initial_schemas.is_empty() {
            return Err("no schema selected in default.custom.yaml".into());
        }

        let mut pending = initial_schemas
            .iter()
            .cloned()
            .map(|schema| (schema, true))
            .collect::<std::collections::VecDeque<_>>();
        let mut deployed = HashSet::new();
        while let Some((schema_id, required)) = pending.pop_front() {
            if !deployed.insert(schema_id.clone()) {
                continue;
            }

            if required {
                if !deploy_listed_schema_from(user_dir, &schema_id, package_shared)? {
                    continue;
                }
            } else {
                let source = schema_source_path(user_dir, package_shared, &schema_id);
                if !source.is_file() {
                    continue;
                }
                let _dictionary_override =
                    if package_shared.is_none() || user_dir.join("liangfen.dict.yaml").is_file() {
                        prepare_android_auxiliary_dictionary(user_dir, &schema_id)?
                    } else {
                        None
                    };
                deploy_schema_file(&source)?;
            }

            let compiled = compiled_schema_path(user_dir, &schema_id)?;
            for dependency in schema_dependencies_from_file(&compiled) {
                if !deployed.contains(&dependency) {
                    pending.push_back((dependency, false));
                }
            }
        }
        require_any_compiled_schema(user_dir, &initial_schemas)?;
        Ok(())
    }

    #[cfg(test)]
    mod listed_schema_tests {
        include!("listed_schema_tests.rs");
    }

    #[cfg(all(
        test,
        any(target_os = "linux", target_os = "windows", target_os = "macos")
    ))]
    mod desktop_deploy_tests {
        include!("desktop_deploy_tests.rs");
    }

    #[cfg(any(not(target_os = "android"), test))]
    fn deploy_listed_schema(user_dir: &Path, schema_id: &str) -> Result<bool, String> {
        deploy_listed_schema_from(user_dir, schema_id, None)
    }

    fn deploy_listed_schema_from(
        user_dir: &Path,
        schema_id: &str,
        package_shared: Option<&Path>,
    ) -> Result<bool, String> {
        let shared_dir = if cfg!(target_os = "android") {
            let _rime = rime_api_lock();
            unsafe {
                rime_api_member!(rime_get_api(), get_shared_data_dir)
                    .and_then(|get| cstr_to_str(get()))
                    .map(PathBuf::from)
            }
        } else {
            None
        };
        let source = schema_source_path(user_dir, package_shared, schema_id);
        deploy_listed_schema_at(user_dir, schema_id, shared_dir.as_deref(), source)
    }

    #[cfg(test)]
    fn deploy_listed_schema_with_reuse(
        user_dir: &Path,
        schema_id: &str,
        shared_dir: Option<&Path>,
    ) -> Result<bool, String> {
        let source = schema_source_path(user_dir, None, schema_id);
        deploy_listed_schema_at(user_dir, schema_id, shared_dir, source)
    }

    fn deploy_listed_schema_at(
        user_dir: &Path,
        schema_id: &str,
        shared_dir: Option<&Path>,
        source: PathBuf,
    ) -> Result<bool, String> {
        let log = capture_deployment_log(user_dir);
        let compiled = compiled_schema_path(user_dir, schema_id)?;
        // librime can leave a previous build behind when a new config fails to compile.
        if !shared_dir.is_some_and(|shared| {
            schema_inputs::schema_input_is_current(user_dir, schema_id, shared)
        }) {
            remove_rime_build_artifact(&compiled)?;
        }
        #[cfg(target_os = "android")]
        let _dictionary_override =
            if source.is_file() && user_dir.join("liangfen.dict.yaml").is_file() {
                prepare_android_auxiliary_dictionary(user_dir, schema_id)?
            } else {
                None
            };
        let result = if source.is_file() {
            deploy_schema_file(&source).and_then(|()| require_compiled_schema(&compiled, schema_id))
        } else {
            Err(format!("missing schema source: {}", source.display()))
        };
        if let Err(error) = result {
            remove_rime_build_artifact(&compiled)?;
            record_skipped_schema(user_dir, schema_id, &log, error)?;
            return Ok(false);
        }
        Ok(true)
    }

    fn record_skipped_schema(
        user_dir: &Path,
        schema_id: &str,
        log: &deployment_log::DeploymentLog,
        error: String,
    ) -> Result<(), String> {
        let detail = log.first_error().unwrap_or(error);
        let mut skipped = skipped_schemas(user_dir);
        skipped.insert(
            schema_id.to_owned(),
            format!("方案 {schema_id} 编译失败，已跳过：{detail}\n已从切换列表移除"),
        );
        let content = serde_json::to_vec(&skipped).map_err(|error| error.to_string())?;
        write_file_atomic(
            &RuntimeDirs::resolve(user_dir, user_dir)?
                .staging_dir
                .join(SKIPPED_SCHEMAS_FILE),
            &content,
        )
        .map_err(|error| format!("save skipped schemas: {error}"))
    }

    #[test]
    fn skipped_schema_reports_first_error_and_clears_after_successful_deploy() {
        assert_skipped_schema_reports_first_error_and_clears(
            "rime.keytao.log.ERROR.20261120-020000.42.log",
            "E20261120 02:00:00.000001 123 config.cc:1] old error\n",
            concat!(
                "E20261120 02:01:00.000001 123 config.cc:1] copy on write failed; incompatible node type: commit\n",
                "E20261120 02:01:01.000001 123 config.cc:2] error building config: keytao_broken.schema\n",
            ),
        );
    }

    #[test]
    fn skipped_schema_reports_first_spdlog_error_and_clears_after_successful_deploy() {
        assert_skipped_schema_reports_first_error_and_clears(
            "rime.keytao.20261120.42.ERROR.log",
            "[2026-11-20 02:00:00.000] [rime.keytao] [error] [config.cc:1] old error\n",
            concat!(
                "[2026-11-20 02:01:00.000] [rime.keytao] [error] [config.cc:1] copy on write failed; incompatible node type: commit\n",
                "[2026-11-20 02:01:01.000] [rime.keytao] [error] [config.cc:2] error building config: keytao_broken.schema\n",
            ),
        );
    }

    #[cfg(test)]
    fn assert_skipped_schema_reports_first_error_and_clears(
        log_name: &str,
        old_log: &str,
        new_log: &str,
    ) {
        use std::io::Write;

        let root = std::env::temp_dir().join(format!(
            "keytao-skipped-warning-{log_name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(root.join("build")).unwrap();
        std::fs::write(
            root.join("default.custom.yaml"),
            "patch: {schema_list: [{schema: keytao_broken}, {schema: keytao_good}]}",
        )
        .unwrap();
        for id in ["keytao_broken", "keytao_good"] {
            std::fs::write(
                root.join(format!("{id}.schema.yaml")),
                format!("schema: {{schema_id: {id}}}"),
            )
            .unwrap();
        }
        begin_deployment_with_invalidation(&root, false).unwrap();
        let log_path = root.join(log_name);
        std::fs::write(&log_path, old_log).unwrap();
        let log = deployment_log::DeploymentLog::capture(root.clone());
        std::fs::OpenOptions::new()
            .append(true)
            .open(&log_path)
            .unwrap()
            .write_all(new_log.as_bytes())
            .unwrap();
        record_skipped_schema(&root, "keytao_broken", &log, "generic failure".into()).unwrap();
        assert_eq!(
            deployment_warning(&root).as_deref(),
            Some("方案 keytao_broken 编译失败，已跳过：copy on write failed; incompatible node type: commit\n已从切换列表移除")
        );
        std::fs::copy(
            root.join("keytao_good.schema.yaml"),
            root.join("build/keytao_good.schema.yaml"),
        )
        .unwrap();
        std::fs::write(
            root.join("build/default.yaml"),
            "schema_list: [{schema: keytao_broken}, {schema: keytao_good}]",
        )
        .unwrap();
        complete_deployment(&root).unwrap();
        let state = schema_install_state(&root);
        assert!(state.deployed);
        assert_eq!(state.schemas, ["keytao_good"]);
        assert_eq!(
            parse_schema_list(&std::fs::read_to_string(root.join("build/default.yaml")).unwrap()),
            ["keytao_good"]
        );
        begin_deployment_with_invalidation(&root, false).unwrap();
        std::fs::copy(
            root.join("keytao_broken.schema.yaml"),
            root.join("build/keytao_broken.schema.yaml"),
        )
        .unwrap();
        complete_deployment(&root).unwrap();
        assert_eq!(deployment_warning(&root), None);
        assert_eq!(
            schema_install_state(&root).schemas,
            ["keytao_broken", "keytao_good"]
        );
        std::fs::remove_dir_all(root).unwrap();
    }

    fn require_any_compiled_schema(user_dir: &Path, schemas: &[String]) -> Result<(), String> {
        let build = RuntimeDirs::resolve(user_dir, user_dir)?.staging_dir;
        if effective_schema_list(user_dir, schemas.to_vec())
            .iter()
            .any(|id| build.join(format!("{id}.schema.yaml")).is_file())
        {
            Ok(())
        } else {
            Err(format!(
                "没有方案编译成功\n{}",
                deployment_warning(user_dir).unwrap_or_default()
            ))
        }
    }

    fn deploy_config_file(file_name: &str, version_key: &str) -> Result<(), String> {
        let _rime = rime_api_lock();
        let file_name = CString::new(file_name).map_err(|_| "invalid config file name")?;
        let version_key = CString::new(version_key).map_err(|_| "invalid config version key")?;
        unsafe {
            let api = rime_get_api();
            let deploy = (*api)
                .deploy_config_file
                .ok_or("librime deploy_config_file API is unavailable")?;
            if deploy(file_name.as_ptr(), version_key.as_ptr()) == 0 {
                return Err("failed to deploy default.yaml".into());
            }
        }
        Ok(())
    }

    fn deploy_schema_file(path: &Path) -> Result<(), String> {
        let _rime = rime_api_lock();
        let path_string = path.to_string_lossy();
        let path = CString::new(path_string.as_bytes()).map_err(|_| "invalid schema path")?;
        unsafe {
            let api = rime_get_api();
            let deploy = (*api)
                .deploy_schema
                .ok_or("librime deploy_schema API is unavailable")?;
            if deploy(path.as_ptr()) == 0 {
                return Err(format!("failed to deploy schema: {path_string}"));
            }
        }
        Ok(())
    }

    fn parse_schema_list_from_dir(user_dir: &Path) -> Vec<String> {
        let Ok(dirs) = RuntimeDirs::resolve(user_dir, user_dir) else {
            return Vec::new();
        };
        [
            user_dir.join("default.custom.yaml"),
            user_dir.join("default-custom.yaml"),
            user_dir.join("default.yaml"),
            dirs.staging_dir.join("default.yaml"),
        ]
        .iter()
        .filter_map(|path| std::fs::read_to_string(path).ok())
        .map(|content| parse_schema_list(&content))
        .find(|schemas| !schemas.is_empty())
        .unwrap_or_default()
    }

    fn schema_dependencies_from_file(path: &Path) -> Vec<String> {
        let Ok(content) = std::fs::read_to_string(path) else {
            return Vec::new();
        };
        parse_schema_dependencies(&content)
    }

    fn compiled_schema_path(user_dir: &Path, schema_id: &str) -> Result<PathBuf, String> {
        Ok(RuntimeDirs::resolve(user_dir, user_dir)?
            .staging_dir
            .join(format!("{schema_id}.schema.yaml")))
    }

    fn require_compiled_schema(path: &Path, schema_id: &str) -> Result<(), String> {
        if path.is_file() {
            Ok(())
        } else {
            Err(format!(
                "schema {schema_id} was not compiled to {}",
                path.display()
            ))
        }
    }

    fn setup_rime(dirs: &RuntimeDirs, log_dir: &str, deployer_only: bool, grammar_user_dir: &Path) {
        let configured_log_dir = PathBuf::from(log_dir);
        let use_octagram = !deployer_only && wanxiang_grammar_enabled(grammar_user_dir);
        let log_dir = CString::new(log_dir).expect("valid log dir");
        let distribution_name = CString::new("KeyTao").unwrap();
        let distribution_code_name = CString::new("keytao").unwrap();
        let distribution_version = CString::new("1.0.0").unwrap();
        let module_default = CString::new("default").unwrap();
        let module_lua = CString::new("lua").unwrap();
        let module_octagram = CString::new("octagram").unwrap();
        let mut modules = vec![module_default.as_ptr(), module_lua.as_ptr()];
        if use_octagram {
            modules.push(module_octagram.as_ptr());
        }
        if !deployer_only && unsafe { require_ime_lm_module() } {
            modules.push(c"ime_lm".as_ptr());
        }
        modules.push(std::ptr::null::<c_char>());

        dirs.with_rime_traits(|mut traits| {
            traits.log_dir = log_dir.as_ptr();
            traits.distribution_name = distribution_name.as_ptr();
            traits.distribution_code_name = distribution_code_name.as_ptr();
            traits.distribution_version = distribution_version.as_ptr();
            // glog retains this pointer after setup returns.
            traits.app_name = c"rime.keytao".as_ptr();
            traits.min_log_level = 1;
            traits.modules = if deployer_only {
                std::ptr::null_mut()
            } else {
                modules.as_mut_ptr()
            };

            unsafe {
                if !deployer_only {
                    require_levers_module();
                    require_lua_module();
                    #[cfg(any(not(target_os = "ios"), keytao_ios_octagram))]
                    if use_octagram {
                        require_octagram_module();
                    }
                }

                let api = rime_get_api();
                {
                    let mut setup_complete = lock_ignore_poison(&RIME_SETUP_COMPLETE);
                    if !*setup_complete {
                        if let Some(setup) = (*api).setup {
                            prune_rime_logs(&configured_log_dir);
                            setup(&mut traits);
                            *lock_ignore_poison(&RIME_SETUP_LOG_DIR) = Some(configured_log_dir);
                        }
                        *setup_complete = true;
                    }
                }
                if deployer_only {
                    if let Some(initialize) = (*api).deployer_initialize {
                        initialize(&mut traits);
                    }
                } else if let Some(initialize) = (*api).initialize {
                    initialize(&mut traits);
                }
                #[cfg(target_os = "android")]
                if let Some(deployer_initialize) = (*api).deployer_initialize {
                    traits.modules = std::ptr::null_mut();
                    deployer_initialize(&mut traits);
                }
                if let Some(set_notification_handler) = (*api).set_notification_handler {
                    set_notification_handler(Some(notification_handler), std::ptr::null_mut());
                }
                // Windows librime returns ANSI bytes here, even when the input path was UTF-8.
                *lock_ignore_poison(&RIME_USER_DATA_DIR) = rime_api_member!(api, get_user_data_dir)
                    .and_then(|get| {
                        let current = get();
                        (!current.is_null()).then(|| {
                            (
                                PathBuf::from(dirs.user_data_dir.to_string_lossy().as_ref()),
                                CStr::from_ptr(current).to_bytes().to_vec(),
                            )
                        })
                    });
            }
        });
    }

    #[cfg(any(target_os = "android", target_os = "ios"))]
    unsafe fn require_levers_module() {
        rime_require_module_levers();
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    unsafe fn require_levers_module() {}

    #[cfg(any(target_os = "android", target_os = "ios"))]
    unsafe fn require_lua_module() {
        rime_require_module_lua();
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    unsafe fn require_lua_module() {
        if lua_module_registered() {
            return;
        }
        if let Err(error) = load_unix_lua_plugin() {
            eprintln!(
                "KeyTao: failed to load {} librime-lua plugin: {error}",
                std::env::consts::OS
            );
        }
    }

    #[cfg(target_os = "windows")]
    unsafe fn require_lua_module() {
        if lua_module_registered() {
            return;
        }
        if let Err(error) = load_windows_lua_plugin() {
            eprintln!("KeyTao: failed to load Windows librime-lua plugin: {error}");
        }
    }

    #[cfg(not(any(
        target_os = "android",
        target_os = "ios",
        target_os = "macos",
        target_os = "linux",
        target_os = "windows"
    )))]
    unsafe fn require_lua_module() {}

    pub(super) unsafe fn lua_module_registered() -> bool {
        let api = rime_get_api();
        rime_api_member!(api, find_module)
            .is_some_and(|find_module| !find_module(c"lua".as_ptr()).is_null())
    }

    pub(super) unsafe fn require_ime_lm_module() -> bool {
        #[cfg(all(target_os = "ios", keytao_ios_ime_lm))]
        {
            extern "C" {
                #[link_name = "_Z26rime_require_module_ime_lmv"]
                fn rime_require_module_ime_lm();
            }
            // Retain the registration constructor when linking the static iOS SDK.
            rime_require_module_ime_lm();
        }
        let Some(find) = rime_api_member!(rime_get_api(), find_module) else {
            return false;
        };
        if !find(c"ime_lm".as_ptr()).is_null() {
            return true;
        }
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        for lua in unix_lua_plugin_candidates() {
            #[cfg(target_os = "macos")]
            let path = lua.with_file_name("librime-ime-lm.dylib");
            #[cfg(target_os = "linux")]
            let path = lua.with_file_name("librime-ime-lm.so");
            if path.is_file() {
                if let Ok(plugin) = libloading::Library::new(path) {
                    if !find(c"ime_lm".as_ptr()).is_null() {
                        // The registry holds function pointers into this library.
                        std::mem::forget(plugin);
                        return true;
                    }
                }
            }
        }
        false
    }

    #[cfg(any(not(target_os = "ios"), keytao_ios_octagram))]
    unsafe fn octagram_module_registered() -> bool {
        let api = rime_get_api();
        rime_api_member!(api, find_module)
            .is_some_and(|find_module| !find_module(c"octagram".as_ptr()).is_null())
    }

    #[cfg(target_os = "android")]
    pub(super) unsafe fn octagram_available() -> bool {
        // The Android runtime statically links octagram; requiring it would register it.
        true
    }

    #[cfg(target_os = "macos")]
    pub(super) unsafe fn octagram_available() -> bool {
        // Check architecture and dependencies without running plugin constructors.
        octagram_module_registered()
            || octagram_plugin_candidates().iter().any(|path| {
                CString::new(path.to_string_lossy().as_bytes())
                    .is_ok_and(|path| dlopen_preflight(path.as_ptr()))
            })
    }

    #[cfg(any(target_os = "linux", target_os = "windows"))]
    pub(super) unsafe fn octagram_available() -> bool {
        // Merged plugins are already registered; file presence is a fallback only.
        octagram_module_registered()
            || octagram_plugin_candidates()
                .iter()
                .any(|path| path.is_file())
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
    fn octagram_plugin_candidates() -> Vec<PathBuf> {
        #[cfg(any(target_os = "macos", target_os = "linux"))]
        let candidates = unix_lua_plugin_candidates();
        #[cfg(target_os = "windows")]
        let candidates = windows_lua_plugin_candidates();
        #[cfg(target_os = "macos")]
        let filenames = ["librime-octagram.dylib"];
        #[cfg(target_os = "linux")]
        let filenames = ["librime-octagram.so"];
        #[cfg(target_os = "windows")]
        let filenames = ["librime-octagram.dll", "rime-octagram.dll"];
        candidates
            .iter()
            .filter_map(|candidate| candidate.parent())
            .flat_map(|dir| filenames.iter().map(move |filename| dir.join(filename)))
            .collect()
    }

    #[cfg(any(target_os = "android", all(target_os = "ios", keytao_ios_octagram)))]
    pub(super) unsafe fn require_octagram_module() -> bool {
        rime_require_module_octagram();
        octagram_module_registered()
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
    pub(super) unsafe fn require_octagram_module() -> bool {
        if octagram_module_registered() {
            return true;
        }
        static LOADED_PLUGINS: LazyLock<Mutex<HashSet<PathBuf>>> =
            LazyLock::new(|| Mutex::new(HashSet::new()));
        let mut loaded = lock_ignore_poison(&LOADED_PLUGINS);
        for path in octagram_plugin_candidates() {
            if loaded.contains(&path) || !path.is_file() {
                continue;
            }
            #[cfg(any(target_os = "macos", target_os = "linux"))]
            let handle = {
                let Ok(path) = CString::new(path.to_string_lossy().as_bytes()) else {
                    continue;
                };
                #[cfg(target_os = "macos")]
                const RTLD_GLOBAL: i32 = 0x8;
                #[cfg(target_os = "linux")]
                const RTLD_GLOBAL: i32 = 0x100;
                dlopen(path.as_ptr(), 0x2 | RTLD_GLOBAL)
            };
            #[cfg(target_os = "windows")]
            let handle = LoadLibraryW(path_to_wide(&path).as_ptr());
            if handle.is_null() {
                continue;
            }
            loaded.insert(path);
            if octagram_module_registered() {
                return true;
            }
            for symbol in [
                c"_Z28rime_require_module_octagramv",
                c"?rime_require_module_octagram@@YAXXZ",
                c"rime_require_module_octagram",
            ] {
                #[cfg(any(target_os = "macos", target_os = "linux"))]
                let require = dlsym(handle, symbol.as_ptr());
                #[cfg(target_os = "windows")]
                let require = GetProcAddress(handle, symbol.as_ptr());
                if !require.is_null() {
                    let require: unsafe extern "C" fn() = std::mem::transmute(require);
                    require();
                    if octagram_module_registered() {
                        return true;
                    }
                }
            }
        }
        false
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    unsafe fn load_unix_lua_plugin() -> Result<(), String> {
        const RTLD_NOW: i32 = 0x2;
        #[cfg(target_os = "macos")]
        const RTLD_GLOBAL: i32 = 0x8;
        #[cfg(target_os = "linux")]
        const RTLD_GLOBAL: i32 = 0x100;

        let candidates = unix_lua_plugin_candidates();
        let mut attempted = Vec::new();
        for path in &candidates {
            if !path.is_file() {
                continue;
            }
            let display = path.display().to_string();
            let path = CString::new(path.to_string_lossy().as_bytes())
                .map_err(|_| "plugin path contains NUL byte".to_string())?;
            let handle = dlopen(path.as_ptr(), RTLD_NOW | RTLD_GLOBAL);
            if handle.is_null() {
                attempted.push(format!("{display}: {}", dlerror_string()));
                continue;
            }
            if lua_module_registered() {
                return Ok(());
            }
            if let Some(require) = find_unix_lua_require_symbol(handle) {
                let require: unsafe extern "C" fn() = std::mem::transmute(require);
                require();
                if lua_module_registered() {
                    return Ok(());
                }
            }
            attempted.push(format!(
                "{display}: Lua module did not register after loading"
            ));
        }
        lua_plugin_load_error(&candidates, &attempted)
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    fn find_unix_lua_require_symbol(handle: *mut c_void) -> Option<*mut c_void> {
        for symbol in lua_require_symbol_names() {
            let symbol = CString::new(*symbol).ok()?;
            let require = unsafe { dlsym(handle, symbol.as_ptr()) };
            if !require.is_null() {
                return Some(require);
            }
        }
        None
    }

    #[cfg(target_os = "windows")]
    unsafe fn load_windows_lua_plugin() -> Result<(), String> {
        let candidates = windows_lua_plugin_candidates();
        let mut attempted = Vec::new();
        for path in &candidates {
            if !path.is_file() {
                continue;
            }
            let display = path.display().to_string();
            let path = path_to_wide(path);
            let handle = LoadLibraryW(path.as_ptr());
            if handle.is_null() {
                attempted.push(format!("{display}: {}", std::io::Error::last_os_error()));
                continue;
            }
            if lua_module_registered() {
                return Ok(());
            }
            if let Some(require) = find_windows_lua_require_symbol(handle) {
                let require: unsafe extern "C" fn() = std::mem::transmute(require);
                require();
                if lua_module_registered() {
                    return Ok(());
                }
            }
            attempted.push(format!(
                "{display}: Lua module did not register after loading"
            ));
        }
        lua_plugin_load_error(&candidates, &attempted)
    }

    #[cfg(target_os = "windows")]
    fn find_windows_lua_require_symbol(handle: *mut c_void) -> Option<*mut c_void> {
        for symbol in lua_require_symbol_names() {
            let symbol = CString::new(*symbol).ok()?;
            let require = unsafe { GetProcAddress(handle, symbol.as_ptr()) };
            if !require.is_null() {
                return Some(require);
            }
        }
        None
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    fn unix_lua_plugin_candidates() -> Vec<PathBuf> {
        let mut candidates = Vec::new();
        if let Ok(plugin_dir) = std::env::var("KEYTAO_RIME_PLUGIN_DIR") {
            push_lua_plugin_files(&mut candidates, Path::new(&plugin_dir));
        }
        if let Ok(lib_dir) = std::env::var("RIME_LIB_DIR") {
            let lib_dir = PathBuf::from(lib_dir);
            push_lua_plugin_files(&mut candidates, &lib_dir.join("rime-plugins"));
            push_lua_plugin_files(&mut candidates, &lib_dir);
        }
        append_platform_lua_plugin_candidates(&mut candidates);
        dedupe_paths(candidates)
    }

    #[cfg(target_os = "macos")]
    fn append_platform_lua_plugin_candidates(candidates: &mut Vec<PathBuf>) {
        if let Ok(exe) = std::env::current_exe() {
            if let Some(contents_dir) = exe.parent().and_then(Path::parent) {
                let frameworks_dir = contents_dir.join("Frameworks");
                push_lua_plugin_files(candidates, &frameworks_dir.join("rime-plugins"));
                push_lua_plugin_files(candidates, &frameworks_dir);
            }
        }
    }

    #[cfg(target_os = "linux")]
    fn append_platform_lua_plugin_candidates(candidates: &mut Vec<PathBuf>) {
        if let Ok(exe) = std::env::current_exe() {
            if let Some(bin_dir) = exe.parent() {
                for lib_dir in [
                    bin_dir.join("runtime/lib"),
                    bin_dir.join("runtime/lib64"),
                    bin_dir.join("resources/runtime/lib"),
                    bin_dir.join("resources/runtime/lib64"),
                    bin_dir.join("../runtime/lib"),
                    bin_dir.join("../runtime/lib64"),
                    bin_dir.join("../lib"),
                    bin_dir.join("../lib/keytao-app/runtime/lib"),
                    bin_dir.join("../lib/keytao-app/runtime/lib64"),
                    bin_dir.join("../lib/keytao-app/resources/runtime/lib"),
                    bin_dir.join("../lib/keytao-app/resources/runtime/lib64"),
                ] {
                    push_lua_plugin_files(candidates, &lib_dir.join("rime-plugins"));
                    push_lua_plugin_files(candidates, &lib_dir);
                }
            }
        }

        for lib_dir in linux_system_library_dirs() {
            push_lua_plugin_files(candidates, &lib_dir.join("rime-plugins"));
            push_lua_plugin_files(candidates, &lib_dir);
        }
    }

    #[cfg(target_os = "linux")]
    fn linux_system_library_dirs() -> Vec<PathBuf> {
        let mut dirs = vec![PathBuf::from("/usr/lib"), PathBuf::from("/usr/local/lib")];
        if let Ok(entries) = std::fs::read_dir("/usr/lib") {
            for entry in entries.flatten() {
                let path = entry.path();
                let Some(name) = path.file_name().and_then(|value| value.to_str()) else {
                    continue;
                };
                if path.is_dir() && name.ends_with("-linux-gnu") {
                    dirs.push(path);
                }
            }
        }
        dirs.push(PathBuf::from("/usr/lib64"));
        dedupe_paths(dirs)
    }

    #[cfg(target_os = "windows")]
    fn windows_lua_plugin_candidates() -> Vec<PathBuf> {
        let mut candidates = Vec::new();
        if let Ok(plugin_dir) = std::env::var("KEYTAO_RIME_PLUGIN_DIR") {
            push_lua_plugin_files(&mut candidates, Path::new(&plugin_dir));
        }
        if let Ok(lib_dir) = std::env::var("RIME_LIB_DIR") {
            let lib_dir = PathBuf::from(lib_dir);
            if let Some(prefix) = lib_dir.parent() {
                push_lua_plugin_files(&mut candidates, &prefix.join("bin"));
                push_lua_plugin_files(&mut candidates, &prefix.join("bin/rime-plugins"));
            }
            push_lua_plugin_files(&mut candidates, &lib_dir);
            push_lua_plugin_files(&mut candidates, &lib_dir.join("rime-plugins"));
        }
        if let Some(module_dir) = current_windows_module_dir() {
            append_windows_runtime_lua_plugin_candidates(&mut candidates, &module_dir);
        }
        if let Ok(exe) = std::env::current_exe() {
            if let Some(dir) = exe.parent() {
                append_windows_runtime_lua_plugin_candidates(&mut candidates, dir);
            }
        }
        dedupe_paths(candidates)
    }

    #[cfg(target_os = "windows")]
    fn append_windows_runtime_lua_plugin_candidates(candidates: &mut Vec<PathBuf>, dir: &Path) {
        for plugin_dir in [
            dir.to_path_buf(),
            dir.join("rime-plugins"),
            dir.join("bin"),
            dir.join("bin/rime-plugins"),
            dir.join("lib"),
            dir.join("lib/rime-plugins"),
            dir.join("keytao-windows-ime-runtime/current"),
            dir.join("keytao-windows-ime-runtime/current/rime-plugins"),
            dir.join("resources/keytao-windows-ime-runtime/current"),
            dir.join("resources/keytao-windows-ime-runtime/current/rime-plugins"),
        ] {
            push_lua_plugin_files(candidates, &plugin_dir);
        }
    }

    #[cfg(target_os = "windows")]
    fn current_windows_module_dir() -> Option<PathBuf> {
        const GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT: u32 = 0x0000_0002;
        const GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS: u32 = 0x0000_0004;

        let mut module = std::ptr::null_mut();
        let address = current_windows_module_dir as *const () as usize as *const u16;
        let ok = unsafe {
            GetModuleHandleExW(
                GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS
                    | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                address,
                &mut module,
            )
        };
        if ok == 0 || module.is_null() {
            return None;
        }

        let mut buffer = vec![0u16; 32768];
        let len = unsafe { GetModuleFileNameW(module, buffer.as_mut_ptr(), buffer.len() as u32) }
            as usize;
        if len == 0 || len >= buffer.len() {
            return None;
        }
        buffer.truncate(len);
        PathBuf::from(String::from_utf16_lossy(&buffer))
            .parent()
            .map(Path::to_path_buf)
    }

    #[cfg(target_os = "macos")]
    fn lua_plugin_filenames() -> &'static [&'static str] {
        &["librime-lua.dylib"]
    }

    #[cfg(target_os = "linux")]
    fn lua_plugin_filenames() -> &'static [&'static str] {
        &["librime-lua.so"]
    }

    #[cfg(target_os = "windows")]
    fn lua_plugin_filenames() -> &'static [&'static str] {
        &["librime-lua.dll", "rime-lua.dll"]
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
    fn lua_require_symbol_names() -> &'static [&'static str] {
        &[
            "_Z23rime_require_module_luav",
            "?rime_require_module_lua@@YAXXZ",
            "rime_require_module_lua",
        ]
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
    fn push_lua_plugin_files(candidates: &mut Vec<PathBuf>, dir: &Path) {
        for filename in lua_plugin_filenames() {
            candidates.push(dir.join(filename));
        }
        if let Ok(entries) = std::fs::read_dir(dir) {
            for entry in entries.flatten() {
                let path = entry.path();
                let Some(name) = path.file_name().and_then(|value| value.to_str()) else {
                    continue;
                };
                if path.is_file() && is_lua_plugin_filename(name) {
                    candidates.push(path);
                }
            }
        }
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
    fn is_lua_plugin_filename(name: &str) -> bool {
        let name = name.to_ascii_lowercase();
        name.contains("rime") && name.contains("lua") && lua_plugin_extension_matches(&name)
    }

    #[cfg(target_os = "macos")]
    fn lua_plugin_extension_matches(name: &str) -> bool {
        name.ends_with(".dylib")
    }

    #[cfg(target_os = "linux")]
    fn lua_plugin_extension_matches(name: &str) -> bool {
        name.contains(".so")
    }

    #[cfg(target_os = "windows")]
    fn lua_plugin_extension_matches(name: &str) -> bool {
        name.ends_with(".dll")
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
    fn dedupe_paths(paths: Vec<PathBuf>) -> Vec<PathBuf> {
        let mut deduped = Vec::new();
        for path in paths {
            if !deduped.iter().any(|existing| existing == &path) {
                deduped.push(path);
            }
        }
        deduped
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
    fn lua_plugin_load_error(candidates: &[PathBuf], attempted: &[String]) -> Result<(), String> {
        if attempted.is_empty() {
            Err(format!(
                "{} not found; checked: {}",
                lua_plugin_filenames().join(" or "),
                format_paths(candidates)
            ))
        } else {
            Err(format!(
                "could not load Lua plugin: {}",
                attempted.join("; ")
            ))
        }
    }

    #[cfg(any(target_os = "macos", target_os = "linux", target_os = "windows"))]
    fn format_paths(paths: &[PathBuf]) -> String {
        if paths.is_empty() {
            return "(no candidate paths)".to_string();
        }
        paths
            .iter()
            .map(|path| path.display().to_string())
            .collect::<Vec<_>>()
            .join(", ")
    }

    #[cfg(target_os = "windows")]
    fn path_to_wide(path: &Path) -> Vec<u16> {
        use std::os::windows::ffi::OsStrExt;
        path.as_os_str().encode_wide().chain(Some(0)).collect()
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    unsafe fn dlerror_string() -> String {
        let error = dlerror();
        if error.is_null() {
            return "unknown error".to_string();
        }
        CStr::from_ptr(error).to_string_lossy().into_owned()
    }

    extern "C" fn notification_handler(
        _obj: *mut c_void,
        _session_id: librime_sys::RimeSessionId,
        message_type: *const c_char,
        message_value: *const c_char,
    ) {
        let Some(message_type) = cstr_to_str(message_type) else {
            return;
        };
        let Some(message_value) = cstr_to_str(message_value) else {
            return;
        };
        if message_type == "deploy" {
            let mut result = lock_ignore_poison(&DEPLOY_RESULT);
            match message_value.as_str() {
                "success" => *result = Some(true),
                "failure" => *result = Some(false),
                _ => {}
            }
        }
    }

    fn cstr_to_str(ptr: *const c_char) -> Option<String> {
        if ptr.is_null() {
            return None;
        }
        unsafe { CStr::from_ptr(ptr).to_str().ok().map(str::to_owned) }
    }

    fn prepare_deployment_log_directory() -> Result<(), String> {
        // RimeFinalize does not reset glog's process-wide log directory. A
        // previous user root may have been removed after switching runtimes;
        // librime 1.10's synchronous clean_old_log_files task would then throw
        // a C++ filesystem exception across the C API into Rust.
        if let Some(log_dir) = lock_ignore_poison(&RIME_SETUP_LOG_DIR).as_ref() {
            std::fs::create_dir_all(log_dir).map_err(|error| {
                format!(
                    "Rime deployment failed: cannot prepare process-wide librime log directory {}: {error}",
                    log_dir.display()
                )
            })?;
        }
        Ok(())
    }

    fn full_deploy_and_wait(user_dir: &Path) -> Result<bool, String> {
        let _rime = rime_api_lock();
        prepare_deployment_log_directory()?;
        {
            let mut result = lock_ignore_poison(&DEPLOY_RESULT);
            *result = None;
        }
        // Keep the runtime-only grammar block out of librime's prism checksum.
        update_neutral_grammar(user_dir, false);
        let result = (|| unsafe {
            let api = rime_get_api();
            let Some(start_maintenance) = (*api).start_maintenance else {
                return Ok(false);
            };
            if start_maintenance(1) == 0 {
                return Ok(false);
            }
            if let Some(join_maintenance_thread) = (*api).join_maintenance_thread {
                join_maintenance_thread();
            }
            Ok(*lock_ignore_poison(&DEPLOY_RESULT) == Some(true))
        })();
        patch_neutral_grammar(user_dir);
        result
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    pub(super) fn sync_user_data_and_wait(user_dir: &Path) -> Result<(), String> {
        let _deploy = lock_ignore_poison(&DEPLOY_LOCK);
        let _rime = rime_api_lock();
        *lock_ignore_poison(&DEPLOY_RESULT) = None;
        // librime 1.17.0 rime_api_impl.h:127-134 schedules installation_update,
        // backup_config_files and user_dict_sync only; no workspace deployment.
        unsafe {
            let api = rime_get_api();
            let sync = rime_api_member!(api, sync_user_data)
                .ok_or("librime sync_user_data API is unavailable")?;
            let join = rime_api_member!(api, join_maintenance_thread)
                .ok_or("librime join_maintenance_thread API is unavailable")?;
            let initialize_deployer = rime_api_member!(api, deployer_initialize)
                .ok_or("librime deployer_initialize API is unavailable")?;
            // NULL preserves the configured paths and only loads task modules.
            initialize_deployer(std::ptr::null_mut());
            if sync() == 0 {
                return Err("Rime user data sync could not start".into());
            }
            join();
        }
        initialize_user_dictionary_cache(user_dir);
        // Deployer::Run aggregates task failures into the deploy notification.
        if *lock_ignore_poison(&DEPLOY_RESULT) != Some(true) {
            return Err("Rime user data sync failed".into());
        }
        Ok(())
    }

    #[cfg(all(test, any(target_os = "macos", target_os = "linux")))]
    mod unix_lua_plugin_tests {
        use super::*;

        #[test]
        fn loads_lua_plugin_from_configured_rime_lib_dir() {
            if std::env::var("RIME_LIB_DIR").is_err() {
                return;
            }
            let _rime = rime_api_lock();
            unsafe {
                if !lua_module_registered() {
                    load_unix_lua_plugin().expect("load librime-lua plugin");
                }
            }
            assert!(crate::librime_lua_available());
        }

        #[cfg(target_os = "macos")]
        #[test]
        fn detects_octagram_plugin_from_configured_rime_lib_dir() {
            let Ok(lib_dir) = std::env::var("RIME_LIB_DIR") else {
                return;
            };
            if Path::new(&lib_dir)
                .join("rime-plugins/librime-octagram.dylib")
                .is_file()
            {
                let _rime = rime_api_lock();
                let registered = unsafe { octagram_module_registered() };
                assert!(crate::octagram_available());
                assert_eq!(unsafe { octagram_module_registered() }, registered);
            }
        }
    }

    struct UserDictionaryCache {
        user_data_dir: Option<PathBuf>,
        entries: HashMap<String, HashSet<String>>,
        source_available: bool,
    }

    static USER_DICTIONARY_CACHE: LazyLock<Mutex<UserDictionaryCache>> = LazyLock::new(|| {
        Mutex::new(UserDictionaryCache {
            user_data_dir: None,
            entries: HashMap::new(),
            source_available: false,
        })
    });

    #[derive(Default)]
    struct SchemaKeyPolicy {
        schema_id: String,
        chord_composer: bool,
        shortcuts: Vec<SchemaShortcut>,
        paging_symbol_bindings: Vec<SchemaShortcut>,
        shift_space_option_binding: Option<(OptionAction, String)>,
        speller_alphabet: String,
        modifier_taps: Vec<u32>,
        switch_names: Option<Vec<String>>,
    }

    enum OptionAction {
        Toggle,
        Set,
        Unset,
    }

    enum PagingSymbol {
        Page(bool),
        Binding { keycode: u32, mask: u32 },
    }

    /// An active rime input session.
    pub struct RimeBackend {
        session: ManuallyDrop<rime_api::Session>,
        schema_keys: RefCell<SchemaKeyPolicy>,
        switcher_hotkeys: Vec<SchemaShortcut>,
        user_data_dir: Option<PathBuf>,
        user_dictionary_source_available: bool,
    }

    // SAFETY: Session holds only a usize (session_id) and librime itself is not
    // thread-safe, so every method — including `Drop`, which destroys the
    // session — serializes on `RIME_API_LOCK` before touching rime_api or the
    // per-session chord cache.
    unsafe impl Send for RimeBackend {}
    unsafe impl Sync for RimeBackend {}

    impl Drop for RimeBackend {
        fn drop(&mut self) {
            let _rime = rime_api_lock();
            // SAFETY: `session` is initialized in `new_with_user_data_dir` and
            // dropped exactly once, here, while the librime lock is held.
            unsafe { ManuallyDrop::drop(&mut self.session) };
        }
    }

    fn key_event(keycode: u32, mask: u32) -> KeyEvent {
        KeyEvent::new(keycode as _, mask as _)
    }

    /// Which of the candidate, paging and composition entry points the linked
    /// librime actually exports.
    pub(crate) fn engine_capabilities() -> EngineCapabilities {
        let _rime = rime_api_lock();
        // SAFETY: the librime lock is held and only the function pointers of
        // the static API table are read, each one gated on `data_size`.
        unsafe {
            let api = rime_get_api();
            if api.is_null() {
                return EngineCapabilities::none();
            }

            let native_paging = rime_api_member!(api, change_page).is_some();
            let candidate_highlight =
                rime_api_member!(api, highlight_candidate_on_current_page).is_some();

            EngineCapabilities {
                candidate_selection: rime_api_member!(api, select_candidate_on_current_page)
                    .is_some(),
                global_candidate_selection: rime_api_member!(api, select_candidate).is_some(),
                candidate_highlight,
                candidate_deletion: rime_api_member!(api, delete_candidate_on_current_page)
                    .is_some(),
                native_paging,
                commit_composition: rime_api_member!(api, commit_composition).is_some(),
                clear_composition: rime_api_member!(api, clear_composition).is_some(),
            }
        }
    }

    impl RimeBackend {
        pub(crate) fn prepare_switch_request(
            root: &Path,
        ) -> Result<Option<SchemaSwitchRequest>, String> {
            let schema_root = loaded_schema_root(root);
            let request = schema_switch_request::pending_for_process(&schema_root)?;
            if let Some(requested) = request.as_ref() {
                let dirs = loaded_runtime().filter(|dirs| dirs.active_package_key.is_some());
                let schema_id = requested.schema_id.clone().or_else(|| match &dirs {
                    Some(dirs) => resolved_deployed_schema_id(dirs),
                    None => deployed_schema_id_from_dir(root),
                });
                let Some(schema_id) = schema_id else {
                    return Ok(request);
                };
                if requested.schema_id.is_some()
                    && !dirs
                        .as_ref()
                        .map_or_else(|| deployed_schemas(root), resolved_deployed_schemas)
                        .iter()
                        .any(|schema| schema.id == schema_id)
                {
                    return Err(format!("schema {schema_id} is not deployed"));
                }
                let _rime = rime_api_lock();
                persist_requested_switches_locked(&schema_id, requested)?;
                if let Some(schema_id) = requested.schema_id.as_deref() {
                    persist_selected_schema(&schema_root, schema_id)?;
                }
            }
            Ok(request)
        }

        pub(crate) fn new_with_user_data_dir(user_data_dir: &Path) -> Result<Self, String> {
            // Locating and checking the compiled schema is file I/O; the
            // librime lock is only taken once the session is actually created.
            let dirs = match loaded_runtime() {
                Some(dirs)
                    if dirs.active_package_key.is_some() || dirs.user_data_dir == user_data_dir =>
                {
                    dirs
                }
                _ => RuntimeDirs::resolve(user_data_dir, user_data_dir)?,
            };
            let preferred = resolved_deployed_schema_id(&dirs);
            if let Some(schema_id) = &preferred {
                require_compiled_schema(
                    &dirs.staging_dir.join(format!("{schema_id}.schema.yaml")),
                    schema_id,
                )?;
            }
            let user_dictionary_source_available =
                user_dictionary_cache_available_for(Some(&dirs.user_data_dir));
            let _rime = rime_api_lock();
            #[cfg(all(
                test,
                any(target_os = "linux", target_os = "windows", target_os = "macos")
            ))]
            super::runtime_access_tests::pause_engine_creation();
            let session = create_session().map_err(|e| format!("{e:?}"))?;
            if let Some(schema_id) = &preferred {
                // ascii_mode is left to the schema switches and to ascii_composer;
                // a session must not silently override the user's mode.
                if USER_CONFIG_NEEDS_FLUSH.load(Ordering::Relaxed)
                    || !session
                        .status()
                        .is_ok_and(|status| !status.is_disabled && status.schema_id() == schema_id)
                {
                    select_schema_checked(&session, schema_id)?;
                    USER_CONFIG_NEEDS_FLUSH.store(false, Ordering::Relaxed);
                }
            } else {
                validate_active_schema(&session)?;
            }
            Ok(Self {
                session: ManuallyDrop::new(session),
                schema_keys: RefCell::new(SchemaKeyPolicy::default()),
                switcher_hotkeys: switcher_hotkeys_locked(),
                user_data_dir: Some(dirs.user_data_dir),
                user_dictionary_source_available,
            })
        }

        fn user_dictionary_contains(&self, dictionaries: &[String], text: &str) -> bool {
            if !self.user_dictionary_source_available {
                return false;
            }
            let cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
            if cache.user_data_dir.as_deref() != self.user_data_dir.as_deref()
                || !cache.source_available
            {
                return false;
            }
            dictionaries.iter().any(|dictionary| {
                cache
                    .entries
                    .get(dictionary)
                    .is_some_and(|words| words.contains(text))
            })
        }

        /// Fallback for ABIs without `select_candidate_on_current_page`.
        fn send_select_key(&self, index: usize) {
            let select_keys = session_select_keys(&self.session);
            let select_keys = select_keys.as_deref().unwrap_or(DEFAULT_SELECT_KEYS);
            if let Some(key) = select_keys.chars().nth(index) {
                self.session.process_key(key_event(key as u32, 0));
            }
        }

        fn remember_committed_user_phrase(&self, state: &ImeState) {
            if !self.user_dictionary_source_available {
                return;
            }
            let Some(committed) = state.committed.as_ref().filter(|text| !text.is_empty()) else {
                return;
            };
            let Ok(status) = self.session.status() else {
                return;
            };
            let dictionaries = schema_user_dictionary_names_locked(status.schema_id());
            let mut cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
            if !cache.source_available
                || cache.user_data_dir.as_deref() != self.user_data_dir.as_deref()
            {
                return;
            }
            for dictionary in dictionaries {
                cache
                    .entries
                    .entry(dictionary)
                    .or_default()
                    .insert(committed.clone());
            }
        }

        fn clear_composition_impl(&self, consume_commit: bool) -> ImeState {
            let _rime = rime_api_lock();
            // SAFETY: the librime lock is held; a missing pointer falls back to
            // the historical synthetic key.
            let handled = unsafe {
                let api = rime_get_api();
                rime_api_member!(api, clear_composition).map(|clear| {
                    clear(self.session.session_id);
                })
            };
            if handled.is_none() {
                self.session
                    .process_key(key_event(key_policy::XK_ESCAPE, 0));
            }
            if consume_commit {
                extract_state_with_commit(self)
            } else {
                extract_state_readonly(self)
            }
        }

        fn raw_input_locked(&self) -> Option<String> {
            // SAFETY: the librime lock is held; the pointer is checked and the
            // returned buffer is owned by librime and only read here.
            unsafe {
                let api = rime_get_api();
                let get_input = rime_api_member!(api, get_input)?;
                cstr_to_str(get_input(self.session.session_id))
            }
        }

        fn change_page_native_locked(&self, backward: bool) -> bool {
            // SAFETY: Callers hold the librime lock. The entry point is optional.
            unsafe {
                let api = rime_get_api();
                rime_api_member!(api, change_page)
                    .map(|change_page| change_page(self.session.session_id, i32::from(backward)))
                    .is_some()
            }
        }

        fn paging_symbol_locked(&self, keycode: u32, mask: u32) -> Option<PagingSymbol> {
            let backward = match (keycode, mask & !RIME_MOD_LOCK) {
                (0x2d, 0) => true,
                (0x2b, 0 | RIME_MOD_SHIFT) => false,
                _ => return None,
            };
            let status = self.session.status().ok()?;
            if status.is_ascii_mode {
                return None;
            }
            let context = self.session.context()?;
            let menu = context.menu();
            if menu.candidates.is_empty() {
                return None;
            }
            let symbol = char::from_u32(keycode)?;
            let policy = self.schema_key_policy(status.schema_id());
            let bound = |key, mods| policy.paging_symbol_bindings.iter().any(|binding| {
                binding.matches_key(key, mods)
            });
            if bound(keycode, mask) {
                return None;
            }
            if symbol == '+' && mask & RIME_MOD_SHIFT != 0 {
                if bound(u32::from(b'='), mask) {
                    return Some(PagingSymbol::Binding { keycode: u32::from(b'='), mask });
                }
                let unshifted = mask & !RIME_MOD_SHIFT;
                if bound(keycode, unshifted) {
                    return Some(PagingSymbol::Binding { keycode, mask: unshifted });
                }
            }
            if menu.select_keys.is_some_and(|keys| keys.contains(symbol))
                || policy.speller_alphabet.contains(symbol)
            {
                return None;
            }
            Some(PagingSymbol::Page(backward))
        }

        fn schema_key_policy(&self, schema_id: &str) -> std::cell::RefMut<'_, SchemaKeyPolicy> {
            let mut cached = self.schema_keys.borrow_mut();
            if cached.schema_id != schema_id {
                *cached = schema_key_policy_locked(schema_id);
                cached.schema_id = schema_id.into();
                cached.shortcuts.extend_from_slice(&self.switcher_hotkeys);
            }
            cached
        }

        fn apply_shift_space_binding_locked(&self) -> bool {
            let Ok(status) = self.session.status() else {
                return false;
            };
            if status.is_composing {
                return false;
            }
            let policy = self.schema_key_policy(status.schema_id());
            let Some((action, name)) = &policy.shift_space_option_binding else {
                return false;
            };
            let enabled = match action {
                OptionAction::Toggle => !get_session_option(&self.session, name),
                OptionAction::Set => true,
                OptionAction::Unset => false,
            };
            set_session_option(&self.session, name, enabled);
            true
        }

        fn switches_before_shortcut(&self, keycode: u32, mask: u32) -> Vec<SchemaSwitchSetting> {
            if mask & RIME_RELEASE_MASK != 0 {
                return Vec::new();
            }
            let mut cached = self.schema_keys.borrow_mut();
            if cached.schema_id.is_empty() {
                if let Ok(status) = self.session.status() {
                    *cached = schema_key_policy_locked(status.schema_id());
                    cached.schema_id = status.schema_id().into();
                    cached.shortcuts.extend_from_slice(&self.switcher_hotkeys);
                }
            }
            if !cached
                .shortcuts
                .iter()
                .any(|shortcut| !shortcut.is_switcher() && shortcut.matches_key(keycode, mask))
            {
                return Vec::new();
            }
            visible_switch_settings(
                &cached.schema_id,
                read_schema_switches_locked(&cached.schema_id),
                |name, _| Some(get_session_option(&self.session, name)),
            )
            .into_iter()
            .filter(|switch| switch.name != "ascii_mode")
            .collect()
        }
    }

    impl ImeBackend for RimeBackend {
        fn input_state(&self) -> global_input::InputState {
            let _rime = rime_api_lock();
            let Ok(status) = self.session.status() else {
                return global_input::InputState::default();
            };
            let schema_id = status.schema_id();
            let mut cached = self.schema_key_policy(schema_id);
            if cached.switch_names.is_none() {
                cached.switch_names = try_read_schema_switches_locked(schema_id)
                    .map(|switches| english_mode::schema_option_names(switches).collect());
            }
            global_input::InputState {
                schema_id: schema_id.into(),
                ascii_mode: status.is_ascii_mode,
                options: cached
                    .switch_names
                    .iter()
                    .flatten()
                    .map(|name| (name.clone(), get_session_option(&self.session, name)))
                    .collect(),
            }
        }

        fn switcher_hotkeys(&self) -> &[SchemaShortcut] {
            &self.switcher_hotkeys
        }

        fn has_declared_shortcut(&self, keycode: u32, mask: u32) -> bool {
            self.schema_keys.borrow().shortcuts.iter().any(|shortcut| {
                (shortcut.key, shortcut.modifiers) == (keycode, mask)
            })
        }

        fn shift_switch_disabled(&self, schema: &str, keycode: u32) -> bool {
            let _rime = rime_api_lock();
            let path = if keycode == 0xffe1 {
                "ascii_composer/switch_key/Shift_L"
            } else {
                "ascii_composer/switch_key/Shift_R"
            };
            let Ok(schema) = CString::new(schema) else {
                return false;
            };
            read_rime_config_locked(&schema, true, |config| {
                ascii_switch_disabled_in_config(config, path)
            })
            .flatten()
            .or_else(|| {
                read_rime_config_locked(c"default", false, |config| {
                    ascii_switch_disabled_in_config(config, path)
                })
                .flatten()
            })
            .unwrap_or(false)
        }

        fn supports_native_inline_ascii(&self) -> bool {
            true
        }

        /// What this librime can do natively, see [`EngineCapabilities`].
        fn capabilities(&self) -> EngineCapabilities {
            let mut capabilities = engine_capabilities();
            capabilities.candidate_deletion &= self.user_dictionary_source_available;
            capabilities
        }

        fn process_key_result(&self, keycode: u32, mask: u32) -> KeyProcessResult {
            let started = runtime_log::enabled(Level::Info).then(Instant::now);
            let _rime = rime_api_lock();
            // The editor may commit punctuation, so test paging before sending
            // an unbound symbol through the processor chain.
            let (keycode, mask, paged) = match self.paging_symbol_locked(keycode, mask) {
                Some(PagingSymbol::Page(backward)) => {
                    (keycode, mask, self.change_page_native_locked(backward))
                }
                Some(PagingSymbol::Binding { keycode, mask }) => (keycode, mask, false),
                None => (keycode, mask, false),
            };
            let switches = if paged {
                Vec::new()
            } else {
                self.switches_before_shortcut(keycode, mask)
            };
            let mut status = if paged {
                KeyStatus::Accept
            } else {
                self.session.process_key(key_event(keycode, mask))
            };
            // ponytail: Restore only option actions; select/send and inline ASCII preedit keep
            // librime 1.18 behavior. Remove once librime restores the Shift+space clause.
            // Only plain or undeclared options qualify; indexed and grouped targets are skipped.
            if matches!(status, KeyStatus::Pass)
                && keycode == key_policy::XK_SPACE
                && mask == RIME_MOD_SHIFT
                && get_session_option(&self.session, "ascii_mode")
                && self.apply_shift_space_binding_locked()
            {
                status = KeyStatus::Accept;
            }
            let mut state = extract_state_with_commit(self);
            if matches!(status, KeyStatus::Accept) {
                state.switch_hint = switches
                    .into_iter()
                    .filter(|switch| switch.schema_id == state.schema_id)
                    .find_map(|switch| {
                        let get = |name| get_session_option(&self.session, name);
                        let value = if switch.options.is_empty() {
                            usize::from(get(switch.name.as_str()))
                        } else {
                            switch.options.iter().position(|name| get(name))?
                        };
                        (value != switch.value)
                            .then(|| &switch.states[value])
                            .filter(|label| !label.trim().is_empty())
                            .cloned()
                    });
            }
            self.remember_committed_user_phrase(&state);
            drop(_rime);
            let result = KeyProcessResult {
                state,
                accepted: matches!(status, KeyStatus::Accept),
            };
            if let Some(started) = started {
                let ms = started.elapsed().as_secs_f64() * 1000.0;
                runtime_log::record_engine_key(&result.state.schema_id, ms);
                if ms > 50.0 {
                    crate::rt_log!(
                        Level::Info,
                        "rime",
                        "slow_key",
                        dur_ms = ms,
                        accepted = result.accepted,
                        preedit_len = result.state.preedit.len(),
                        cand = result.state.candidates.len()
                    );
                }
                crate::rt_log!(
                    Level::Verbose,
                    "rime",
                    "process_key",
                    dur_ms = ms,
                    accepted = result.accepted,
                    preedit_len = result.state.preedit.len(),
                    cand = result.state.candidates.len()
                );
            }
            result
        }

        fn process_key_result_with_raw(
            &self,
            keycode: u32,
            mask: u32,
        ) -> (KeyProcessResult, Option<std::ops::Range<usize>>) {
            if !key_policy::is_enter_key(keycode) || mask & RIME_RELEASE_MASK != 0 {
                return (self.process_key_result(keycode, mask), None);
            }
            let _rime = rime_api_lock();
            let input = self.raw_input_locked().filter(|input| !input.is_empty());
            let result = self.process_key_result(keycode, mask);
            // Rime's editor can accept Enter by committing the typed code itself.
            let raw = input
                .filter(|input| result.state.committed.as_ref() == Some(input))
                .map(|input| 0..input.len());
            (result, raw)
        }

        /// Pick the `index`-th candidate of the current page through librime's
        /// own API, so that selection does not depend on `menu/select_keys`
        /// being long enough or on the schema's alphabet.
        fn select_candidate_on_page(&self, index: usize) -> ImeState {
            let started = runtime_log::enabled(Level::Info).then(Instant::now);
            let _rime = rime_api_lock();
            // SAFETY: the librime lock is held; the entry point is optional in
            // older ABIs, so a missing pointer falls back to the select key.
            let handled = unsafe {
                let api = rime_get_api();
                rime_api_member!(api, select_candidate_on_current_page)
                    .map(|select| select(self.session.session_id, index))
            };
            if handled.is_none() {
                self.send_select_key(index);
            }
            let state = extract_state_with_commit(self);
            self.remember_committed_user_phrase(&state);
            drop(_rime);
            if let Some(started) = started {
                crate::rt_log!(
                    Level::Info,
                    "rime",
                    "select_candidate",
                    dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                    index = index,
                    global = false
                );
            }
            state
        }

        /// Move the highlight without committing, for hover/arrow interactions.
        fn highlight_candidate_on_page(&self, index: usize) -> ImeState {
            let _rime = rime_api_lock();
            // SAFETY: the librime lock is held; the pointer is checked.
            unsafe {
                let api = rime_get_api();
                if let Some(highlight) = rime_api_member!(api, highlight_candidate_on_current_page)
                {
                    highlight(self.session.session_id, index);
                }
            }
            extract_state_with_commit(self)
        }

        /// Whether the `index`-th candidate on the current page is backed by an
        /// entry in one of the active schema's user dictionaries.
        fn candidate_is_user_phrase_on_page(&self, index: usize) -> bool {
            let candidate = {
                let _rime = rime_api_lock();
                let state = extract_state_readonly(self);
                let Some(candidate) = state.candidates.get(index) else {
                    return false;
                };
                let Ok(status) = self.session.status() else {
                    return false;
                };
                (
                    candidate.text.clone(),
                    schema_user_dictionary_names_locked(status.schema_id()),
                )
            };
            self.user_dictionary_contains(&candidate.1, &candidate.0)
        }

        /// Forget the `index`-th candidate of the current page, but only after
        /// the active user dictionary confirms that it is a learned phrase.
        fn delete_candidate_on_page_result(&self, index: usize) -> (ImeState, bool) {
            let (before, candidate_text, dictionaries) = {
                let _rime = rime_api_lock();
                let before = extract_state_readonly(self);
                let Some(candidate_text) = before
                    .candidates
                    .get(index)
                    .map(|candidate| candidate.text.clone())
                else {
                    return (before, false);
                };
                let Ok(status) = self.session.status() else {
                    return (extract_state_readonly(self), false);
                };
                let dictionaries = schema_user_dictionary_names_locked(status.schema_id());
                (before, candidate_text, dictionaries)
            };
            if !self.user_dictionary_contains(&dictionaries, &candidate_text) {
                return (before, false);
            }

            let _rime = rime_api_lock();
            let current = extract_state_readonly(self);
            if current
                .candidates
                .get(index)
                .map(|candidate| candidate.text.as_str())
                != Some(candidate_text.as_str())
            {
                return (current, false);
            }
            // SAFETY: the librime lock is held; the pointer is checked.
            let deleted = unsafe {
                let api = rime_get_api();
                if let Some(delete) = rime_api_member!(api, delete_candidate_on_current_page) {
                    delete(self.session.session_id, index) != 0
                } else {
                    false
                }
            };
            if deleted {
                let mut cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
                if cache.user_data_dir.as_deref() == self.user_data_dir.as_deref() {
                    for dictionary in dictionaries {
                        if let Some(words) = cache.entries.get_mut(&dictionary) {
                            words.remove(&candidate_text);
                        }
                    }
                }
            }
            (extract_state_with_commit(self), deleted)
        }

        fn select_candidate_global(&self, index: usize) -> ImeState {
            let started = runtime_log::enabled(Level::Info).then(Instant::now);
            let _rime = rime_api_lock();
            // SAFETY: the librime lock is held; the pointer is checked.
            unsafe {
                let api = rime_get_api();
                if let Some(select_candidate) = rime_api_member!(api, select_candidate) {
                    select_candidate(self.session.session_id, index);
                }
            }
            let state = extract_state_with_commit(self);
            self.remember_committed_user_phrase(&state);
            drop(_rime);
            if let Some(started) = started {
                crate::rt_log!(
                    Level::Info,
                    "rime",
                    "select_candidate",
                    dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                    index = index,
                    global = true
                );
            }
            state
        }

        fn all_candidates_limited(&self, max_count: usize) -> Vec<Candidate> {
            let _rime = rime_api_lock();
            extract_all_candidates(&self.session, max_count).unwrap_or_default()
        }

        /// Turn a candidate page through librime instead of replaying the
        /// `-`/`=` bindings, which only exist when a schema imports the default
        /// `key_binder` paging preset.
        fn change_page(&self, backward: bool) -> ImeState {
            let _rime = rime_api_lock();
            if !self.change_page_native_locked(backward) {
                let kc = if backward { b'-' as u32 } else { b'=' as u32 };
                self.session.process_key(key_event(kc, 0));
            }
            extract_state_with_commit(self)
        }

        /// Drop the composition without committing anything.
        ///
        /// Kept as the historical name of [`RimeBackend::clear_composition`].
        fn reset(&self) -> ImeState {
            self.clear_composition()
        }

        /// Discard the composition through librime, so that the outcome does
        /// not depend on how a schema bound `Escape`.
        fn clear_composition(&self) -> ImeState {
            self.clear_composition_impl(true)
        }

        /// Commit whatever librime currently holds, the way a frontend has to
        /// finish a composition when the input context goes away.
        fn commit_composition(&self) -> ImeState {
            let started = runtime_log::enabled(Level::Info).then(Instant::now);
            let _rime = rime_api_lock();
            // SAFETY: the librime lock is held; a missing pointer falls back to
            // handing Return to the schema's editor.
            let handled = unsafe {
                let api = rime_get_api();
                rime_api_member!(api, commit_composition)
                    .map(|commit| commit(self.session.session_id))
            };
            if handled.is_none() {
                self.session
                    .process_key(key_event(key_policy::XK_RETURN, 0));
            }
            let state = extract_state_with_commit(self);
            drop(_rime);
            if let Some(started) = started {
                crate::rt_log!(
                    Level::Info,
                    "rime",
                    "commit",
                    dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                    committed_len = state.committed.as_ref().map_or(0, String::len)
                );
            }
            state
        }

        /// The raw input string librime is composing from, before any editor or
        /// filter rewrote it for display.
        fn raw_input(&self) -> Option<String> {
            let _rime = rime_api_lock();
            self.raw_input_locked()
        }

        /// Commit the raw input and drop the composition.
        ///
        /// This is the documented fallback for `Return` when the schema's
        /// editor passes the key back: the typed code must reach the client
        /// instead of being thrown away with the composition.
        fn commit_raw_input(&self) -> ImeState {
            self.commit_raw_input_with_raw().0
        }

        fn commit_raw_input_with_raw(&self) -> (ImeState, Option<std::ops::Range<usize>>) {
            let _rime = rime_api_lock();
            let raw = self.raw_input_locked().unwrap_or_default();
            if raw.is_empty() {
                return (extract_state_with_commit(self), None);
            }
            let mut state = self.clear_composition();
            let raw_len = raw.len();
            let pending = state.committed.take();
            let start = pending.as_ref().map_or(0, String::len);
            state.committed = Some(match pending {
                Some(pending) => format!("{pending}{raw}"),
                None => raw,
            });
            (state, Some(start..start + raw_len))
        }

        /// `Return` handling shared by every frontend: librime decides first,
        /// and only when it passes the key while a composition exists does the
        /// raw input get committed (see [`RimeBackend::commit_raw_input`]).
        fn process_enter(&self) -> KeyProcessResult {
            self.process_enter_with_raw().0
        }

        fn process_enter_with_raw(&self) -> (KeyProcessResult, Option<std::ops::Range<usize>>) {
            let _rime = rime_api_lock();
            let composing = !extract_state_readonly(self).preedit.is_empty();
            let (result, raw) = self.process_key_result_with_raw(key_policy::XK_RETURN, 0);
            if result.accepted || !composing {
                return (result, raw);
            }
            let (mut state, mut raw_range) = self.commit_raw_input_with_raw();
            // Whatever librime had already produced still has to reach the
            // client, and it was produced before the raw input.
            if let Some(pending) = result.state.committed {
                if let Some(raw) = raw_range.as_mut() {
                    raw.start += pending.len();
                    raw.end += pending.len();
                }
                let raw = state.committed.take();
                state.committed = Some(match raw {
                    Some(raw) => format!("{pending}{raw}"),
                    None => pending,
                });
            }
            (
                KeyProcessResult {
                    state,
                    accepted: true,
                },
                raw_range,
            )
        }

        fn list_schemas(&self) -> Vec<SchemaInfo> {
            let Some(user_data_dir) = self.user_data_dir.as_deref() else {
                return Vec::new();
            };
            if let Some(dirs) = loaded_runtime().filter(|dirs| {
                dirs.active_package_key.is_some() && dirs.user_data_dir == user_data_dir
            }) {
                return resolved_deployed_schemas(&dirs);
            }
            deployed_schemas(user_data_dir)
        }

        fn active_switches(&self) -> Vec<SchemaSwitchSetting> {
            let _rime = rime_api_lock();
            let Ok(status) = self.session.status() else {
                return Vec::new();
            };
            let schema_id = status.schema_id().to_owned();
            if schema_id.is_empty() || schema_id == ".default" {
                return Vec::new();
            }
            let switches = read_schema_switches_locked(&schema_id);
            use crate::english_mode::EnglishBackend as _;
            visible_switch_settings(&schema_id, switches, |name, _| Some(self.get_option(name)))
        }

        fn persist_switch_options(&self, options: &[(String, bool)]) {
            if options.is_empty() {
                return;
            }
            let _rime = rime_api_lock();
            let Ok(status) = self.session.status() else {
                return;
            };
            let schema_id = status.schema_id().to_owned();
            if schema_id.is_empty() || schema_id == ".default" {
                return;
            }
            let request = SchemaSwitchRequest {
                generation: 0,
                schema_id: None,
                options: options.iter().cloned().collect(),
            };
            if let Err(error) = persist_requested_switches_locked(&schema_id, &request) {
                crate::rt_log!(Level::Info, "error", "persist_switch_options", msg = error);
            }
        }

        fn apply_switch_request(
            &self,
            request: &SchemaSwitchRequest,
            reset_only: bool,
        ) -> Result<(), String> {
            let _rime = rime_api_lock();
            let status = self
                .session
                .status()
                .map_err(|error| format!("read switch schema: {error:?}"))?;
            for switch in read_schema_switches_locked(status.schema_id()) {
                if reset_only && switch.reset.is_none() {
                    continue;
                }
                if !switch.options.is_empty() {
                    if let Some(selected) = switch
                        .options
                        .iter()
                        .position(|name| request.options.get(name) == Some(&true))
                    {
                        for (index, name) in switch.options.iter().enumerate() {
                            set_session_option(&self.session, name, index == selected);
                        }
                        continue;
                    }
                }
                for name in switch.name.iter().chain(switch.options.iter()) {
                    if let Some(&enabled) = request.options.get(name) {
                        set_session_option(&self.session, name, enabled);
                    }
                }
            }
            Ok(())
        }

        fn apply_reset_switch_request(&self, root: &Path) -> Result<(), String> {
            // A schema reset overrides save_options whenever librime loads it.
            self.apply_switch_request(&schema_switch_request::read_at(root)?, true)
        }

        fn is_ascii_mode(&self) -> bool {
            let _rime = rime_api_lock();
            self.session
                .status()
                .map(|s| s.is_ascii_mode)
                .unwrap_or(false)
        }

        fn is_composing(&self) -> bool {
            let _rime = rime_api_lock();
            self.session
                .status()
                .map(|s| s.is_composing)
                .unwrap_or(true)
        }
    }

    impl EnglishBackend for RimeBackend {
        /// Read-only snapshot: `RimeGetCommit` consumes the pending commit, so a
        /// query must never call it or the text would never reach the client.
        fn state(&self) -> ImeState {
            let _rime = rime_api_lock();
            extract_state_readonly(self)
        }

        /// Clear preedit without consuming a pending commit during a schema
        /// transition that can still fail and roll back.
        fn discard_composition(&self) {
            self.clear_composition_impl(false);
        }

        fn current_schema(&self) -> Option<SchemaInfo> {
            let _rime = rime_api_lock();
            self.session.status().ok().map(|status| SchemaInfo {
                id: status.schema_id().to_string(),
                name: status.schema_name().to_string(),
            })
        }

        fn schema_switches(&self) -> Vec<SchemaSwitch> {
            let _rime = rime_api_lock();
            let Ok(status) = self.session.status() else {
                return Vec::new();
            };
            read_schema_switches_locked(status.schema_id())
        }

        fn select_schema(&self, schema_id: &str) -> Result<ImeState, String> {
            let _rime = rime_api_lock();
            select_schema_checked(&self.session, schema_id)?;
            Ok(extract_state_readonly(self))
        }

        /// Set the session option without reading any state back, so that a
        /// pending commit stays pending (see [`RimeBackend::state`]).
        fn apply_ascii_mode(&self, enabled: bool) {
            let _rime = rime_api_lock();
            set_session_option(&self.session, "ascii_mode", enabled);
        }

        fn set_ascii_mode(&self, enabled: bool) -> ImeState {
            let _rime = rime_api_lock();
            set_session_option(&self.session, "ascii_mode", enabled);
            extract_state_with_commit(self)
        }

        fn get_option(&self, option_name: &str) -> bool {
            let _rime = rime_api_lock();
            get_session_option(&self.session, option_name)
        }

        fn set_option(&self, option_name: &str, enabled: bool) -> ImeState {
            let _rime = rime_api_lock();
            set_session_option(&self.session, option_name, enabled);
            extract_state_readonly(self)
        }
    }

    fn select_schema_checked(session: &rime_api::Session, schema_id: &str) -> Result<(), String> {
        session
            .select_schema(schema_id)
            .map_err(|error| format!("failed to select schema {schema_id}: {error:?}"))?;
        let status = session
            .status()
            .map_err(|error| format!("read schema {schema_id} status: {error:?}"))?;
        if status.is_disabled {
            return Err(format!("schema {schema_id} is disabled after selection"));
        }
        if status.schema_id() != schema_id {
            return Err(format!(
                "selected schema mismatch: expected {schema_id}, got {}",
                status.schema_id()
            ));
        }
        Ok(())
    }

    fn validate_active_schema(session: &rime_api::Session) -> Result<(), String> {
        let status = session
            .status()
            .map_err(|error| format!("read active schema status: {error:?}"))?;
        if status.is_disabled || status.schema_id().is_empty() {
            return Err("Rime session has no active schema".into());
        }
        Ok(())
    }

    fn set_session_option(session: &rime_api::Session, option_name: &str, enabled: bool) {
        let Ok(option) = CString::new(option_name) else {
            return;
        };
        unsafe {
            let api = rime_get_api();
            if let Some(set_option) = rime_api_member!(api, set_option) {
                set_option(session.session_id, option.as_ptr(), i32::from(enabled));
            }
        }
    }

    fn get_session_option(session: &rime_api::Session, option_name: &str) -> bool {
        let Ok(option) = CString::new(option_name) else {
            return false;
        };
        unsafe {
            let api = rime_get_api();
            rime_api_member!(api, get_option)
                .map(|get_option| get_option(session.session_id, option.as_ptr()) != 0)
                .unwrap_or(false)
        }
    }

    fn read_rime_config_locked<T>(
        id: &CStr,
        schema: bool,
        read: impl FnOnce(&mut RimeConfig) -> T,
    ) -> Option<T> {
        unsafe {
            let api = rime_get_api();
            let open = if schema {
                rime_api_member!(api, schema_open)?
            } else {
                rime_api_member!(api, config_open)?
            };
            let close = rime_api_member!(api, config_close)?;
            let mut config: RimeConfig = std::mem::zeroed();
            if open(id.as_ptr(), &mut config) == 0 {
                return None;
            }
            let value = read(&mut config);
            close(&mut config);
            Some(value)
        }
    }

    fn ascii_switch_disabled_in_config(config: &mut RimeConfig, path: &str) -> Option<bool> {
        if let Some(style) = config_string_locked(config, path) {
            return Some(!matches!(
                style.as_str(),
                "inline_ascii"
                    | "commit_code"
                    | "commit_text"
                    | "clear"
                    | "set_ascii_mode"
                    | "unset_ascii_mode"
            ));
        }
        unsafe {
            let api = rime_get_api();
            let begin = rime_api_member!(api, config_begin_map)?;
            let end = rime_api_member!(api, config_end)?;
            let mut iterator: RimeConfigIterator = std::mem::zeroed();
            if begin(&mut iterator, config, c"ascii_composer/switch_key".as_ptr()) == 0 {
                return None;
            }
            end(&mut iterator);
            // A schema switch_key map replaces the preset map in ascii_composer.
            Some(true)
        }
    }

    fn modifier_taps_in_config(config: &mut RimeConfig) -> Option<Vec<u32>> {
        let mut taps = Vec::new();
        for (key, path) in [
            (0xffe3, "ascii_composer/switch_key/Control_L"),
            (0xffe4, "ascii_composer/switch_key/Control_R"),
            (0xffe9, "ascii_composer/switch_key/Alt_L"),
            (0xffea, "ascii_composer/switch_key/Alt_R"),
        ] {
            if !ascii_switch_disabled_in_config(config, path)? {
                taps.push(key);
            }
        }
        Some(taps)
    }

    fn schema_key_policy_locked(schema_id: &str) -> SchemaKeyPolicy {
        let Ok(schema_id) = CString::new(schema_id) else {
            return SchemaKeyPolicy::default();
        };
        read_rime_config_locked(&schema_id, true, |config| {
            let processors = config_string_list_locked(config, "engine/processors");
            let has_chord = processors
                .iter()
                .any(|processor| processor.split('@').next() == Some("chord_composer"));
            let mut shift_space_option_binding = None;
            let (mut shortcuts, paging_symbol_bindings) = if processors
                .iter()
                .any(|processor| processor.split('@').next() == Some("key_binder"))
            {
                schema_binder_shortcuts_locked(config, &mut shift_space_option_binding)
            } else {
                (Vec::new(), Vec::new())
            };
            if processors
                .iter()
                .any(|processor| processor.split('@').next() == Some("lua_processor"))
            {
                // Lua candidate actions declare their keys outside key_binder.
                for path in ["pinned_candidate/hotkey", "candidate_remove/hotkey"] {
                    if let Some(key) = config_string_locked(config, path) {
                        shortcuts.extend(SchemaShortcut::parse(&key, "has_menu"));
                    }
                }
            }
            let modifier_taps = if processors
                .iter()
                .any(|processor| processor.split('@').next() == Some("ascii_composer"))
            {
                modifier_taps_in_config(config)
                    .or_else(|| {
                        read_rime_config_locked(c"default", false, modifier_taps_in_config)
                            .flatten()
                    })
                    .unwrap_or_default()
            } else {
                Vec::new()
            };
            SchemaKeyPolicy {
                chord_composer: has_chord,
                shortcuts,
                paging_symbol_bindings,
                shift_space_option_binding,
                speller_alphabet: config_string_locked(config, "speller/alphabet")
                    .unwrap_or_default(),
                modifier_taps,
                ..SchemaKeyPolicy::default()
            }
        })
        .unwrap_or_default()
    }

    fn switcher_hotkeys_locked() -> Vec<SchemaShortcut> {
        read_rime_config_locked(c"default", false, |config| {
            config_optional_string_list_locked(config, "switcher/hotkeys").map(|list| {
                list.iter()
                    .filter_map(|key| SchemaShortcut::parse_switcher(key))
                    .collect()
            })
        })
        .flatten()
        .unwrap_or_else(switcher_model::default_hotkeys)
    }

    fn schema_binder_shortcuts_locked(
        config: &mut RimeConfig,
        shift_space_option_binding: &mut Option<(OptionAction, String)>,
    ) -> (Vec<SchemaShortcut>, Vec<SchemaShortcut>) {
        let mut shortcuts = Vec::new();
        let mut paging_symbol_bindings = Vec::new();
        unsafe {
            let api = rime_get_api();
            let Some(begin) = rime_api_member!(api, config_begin_list) else {
                return (shortcuts, paging_symbol_bindings);
            };
            let Some(next) = rime_api_member!(api, config_next) else {
                return (shortcuts, paging_symbol_bindings);
            };
            let Some(end) = rime_api_member!(api, config_end) else {
                return (shortcuts, paging_symbol_bindings);
            };
            let mut iterator: RimeConfigIterator = std::mem::zeroed();
            if begin(&mut iterator, config, c"key_binder/bindings".as_ptr()) == 0 {
                return (shortcuts, paging_symbol_bindings);
            }
            while next(&mut iterator) != 0 {
                let Some(path) = cstr_to_str(iterator.path) else {
                    continue;
                };
                let actions = [
                    "send", "send_sequence", "toggle", "set_option", "unset_option", "select",
                ];
                let action = actions
                    .into_iter()
                    .find(|name| config_string_locked(config, &format!("{path}/{name}")).is_some());
                let (Some(accept), Some(when)) = (
                    config_string_locked(config, &format!("{path}/accept")),
                    config_string_locked(config, &format!("{path}/when")),
                ) else {
                    continue;
                };
                if action.is_some() {
                    paging_symbol_bindings.extend(
                        SchemaShortcut::parse(&accept, "has_menu")
                            .filter(|binding| matches!(binding.key, 0x2b | 0x2d | 0x3d)),
                    );
                }
                let shortcut = match action {
                    Some("toggle" | "set_option" | "unset_option" | "select") => {
                        SchemaShortcut::parse(&accept, &when)
                    }
                    Some("send")
                        if config_string_locked(config, &format!("{path}/send"))
                            .is_some_and(|target| {
                                matches!(target.as_str(), "Page_Up" | "Page_Down" | "Prior" | "Next")
                            }) =>
                    {
                        SchemaShortcut::parse_candidate_page(&accept, &when)
                    }
                    // Editing aliases must retain the host's normal shortcuts.
                    _ => None,
                };
                shortcuts.extend(shortcut);
                if when == "always"
                    && accept.ends_with("+space")
                    && SchemaShortcut::parse(&accept, &when).is_some_and(|binding| {
                        (binding.key, binding.modifiers) == (key_policy::XK_SPACE, RIME_MOD_SHIFT)
                    })
                {
                    // An empty send_sequence also takes precedence over an earlier option action.
                    let binding = rime_api_member!(api, config_get_cstring).and_then(|get| {
                        actions.into_iter().find_map(|action| {
                            let key = CString::new(format!("{path}/{action}")).ok()?;
                            cstr_to_str(get(config, key.as_ptr())).map(|target| (action, target))
                        })
                    });
                    if let Some((action, target)) = binding {
                        *shift_space_option_binding = match action {
                            "toggle" => Some((OptionAction::Toggle, target)),
                            "set_option" => Some((OptionAction::Set, target)),
                            "unset_option" => Some((OptionAction::Unset, target)),
                            _ => None,
                        }
                        .filter(|(_, target)| !target.is_empty() && !target.starts_with('@'));
                    }
                }
            }
            end(&mut iterator);

            if let Some((_, target)) = shift_space_option_binding.as_ref() {
                if begin(&mut iterator, config, c"switches".as_ptr()) != 0 {
                    while next(&mut iterator) != 0 {
                        let Some(path) = cstr_to_str(iterator.path) else {
                            continue;
                        };
                        let Ok(key) = CString::new(format!("{path}/options")) else {
                            continue;
                        };
                        let mut options = std::mem::zeroed();
                        if begin(&mut options, config, key.as_ptr()) == 0 {
                            continue;
                        }
                        let mut grouped = config_string_locked(config, &format!("{path}/name"))
                            .as_ref() == Some(target);
                        while !grouped && next(&mut options) != 0 {
                            grouped = cstr_to_str(options.path)
                                .and_then(|path| config_string_locked(config, &path))
                                .as_ref() == Some(target);
                        }
                        end(&mut options);
                        if grouped {
                            *shift_space_option_binding = None;
                            break;
                        }
                    }
                    end(&mut iterator);
                }
            }
        }
        (shortcuts, paging_symbol_bindings)
    }

    fn read_schema_switches_locked(schema_id: &str) -> Vec<SchemaSwitch> {
        try_read_schema_switches_locked(schema_id).unwrap_or_default()
    }

    fn try_read_schema_switches_locked(schema_id: &str) -> Option<Vec<SchemaSwitch>> {
        let schema_id = CString::new(schema_id).ok()?;
        unsafe {
            let api = rime_get_api();
            let schema_open = rime_api_member!(api, schema_open)?;
            let config_close = rime_api_member!(api, config_close)?;
            let config_begin_list = rime_api_member!(api, config_begin_list)?;
            let config_next = rime_api_member!(api, config_next)?;
            let config_end = rime_api_member!(api, config_end)?;

            let mut config: RimeConfig = std::mem::zeroed();
            if schema_open(schema_id.as_ptr(), &mut config) == 0 {
                return None;
            }

            let mut result = Vec::new();
            let switches_key = CString::new("switches").expect("static string has no NUL");
            let mut iterator: RimeConfigIterator = std::mem::zeroed();
            if config_begin_list(&mut iterator, &mut config, switches_key.as_ptr()) != 0 {
                while config_next(&mut iterator) != 0 {
                    let Some(path) = cstr_to_str(iterator.path) else {
                        continue;
                    };
                    let name = config_string_locked(&mut config, &format!("{path}/name"));
                    let options =
                        config_string_list_locked(&mut config, &format!("{path}/options"));
                    let states = config_string_list_locked(&mut config, &format!("{path}/states"));
                    let reset = config_int_locked(&mut config, &format!("{path}/reset"));
                    if name.is_some() || !options.is_empty() {
                        result.push(SchemaSwitch {
                            name,
                            options,
                            states,
                            reset,
                        });
                    }
                }
                config_end(&mut iterator);
            }
            config_close(&mut config);
            Some(result)
        }
    }

    pub(super) fn initialized_user_dir() -> Result<Option<PathBuf>, String> {
        let _rime = rime_api_lock();
        if !*lock_ignore_poison(&RIME_INITIALIZED) {
            return Ok(None);
        }
        let directory = lock_ignore_poison(&RIME_USER_DATA_DIR);
        let (path, expected) = directory
            .as_ref()
            .ok_or("librime user directory is unavailable")?;
        unsafe {
            let api = rime_get_api();
            let get_dir = rime_api_member!(api, get_user_data_dir)
                .ok_or("librime user directory API is unavailable")?;
            let current = get_dir();
            if current.is_null() {
                return Err("librime user directory is unavailable".into());
            }
            if CStr::from_ptr(current).to_bytes() != expected {
                return Err("librime is initialized for another user directory".into());
            }
        }
        Ok(Some(path.clone()))
    }

    pub(super) fn setup_switch_config(
        control_root: &Path,
        dirs: &RuntimeDirs,
    ) -> Result<(), String> {
        let _rime = rime_api_lock();
        if let Some(current) = initialized_user_dir()? {
            if current != dirs.user_data_dir {
                return Err("librime is initialized for another user directory".into());
            }
            return Ok(());
        }
        setup_resolved_runtime(control_root, dirs, DeployProcess::InProcess)
    }

    pub(super) fn list_switch_settings(
        control_root: &Path,
        dirs: &RuntimeDirs,
        schema_id: &str,
    ) -> Result<Vec<SchemaSwitchSetting>, String> {
        let _rime = rime_api_lock();
        let user_dir = &dirs.user_data_dir;
        let user: Value = match std::fs::read(user_dir.join("user.yaml")) {
            Ok(bytes) => serde_yaml::from_slice(&bytes)
                .map_err(|error| format!("read Rime user config: {error}"))?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Value::Null,
            Err(error) => return Err(format!("read Rime user config: {error}")),
        };
        let request = schema_switch_request::read_at(user_dir)?;
        let live = schema_switch_request::live_state(control_root, dirs, schema_id, request.generation);
        let pending = request.generation > schema_switch_applied_generation(user_dir)?;
        Ok(visible_switch_settings(
            schema_id,
            read_schema_switches_locked(schema_id),
            |name, has_reset| {
                if let Some(value) = live.as_ref().and_then(|state| state.option(name)) {
                    return Some(value);
                }
                if has_reset {
                    request.options.get(name).copied()
                } else {
                    pending
                        .then(|| request.options.get(name).copied())
                        .flatten()
                        .or_else(|| user.get("var")?.get("option")?.get(name)?.as_bool())
                }
            },
        ))
    }

    pub(super) fn set_switch_setting(
        control_root: &Path,
        dirs: &RuntimeDirs,
        schema_id: &str,
        switch_name: &str,
        value: usize,
    ) -> Result<Vec<SchemaSwitchSetting>, String> {
        let switches = list_switch_settings(control_root, dirs, schema_id)?;
        let switch = switches
            .iter()
            .find(|switch| switch.name == switch_name)
            .ok_or("Rime switch is unavailable")?;
        if value >= switch.states.len() {
            return Err("Rime switch value is out of range".into());
        }
        let values = if switch.options.is_empty() {
            vec![(switch.name.clone(), value != 0)]
        } else {
            switch
                .options
                .iter()
                .enumerate()
                .map(|(index, name)| (name.clone(), index == value))
                .collect()
        };
        let previous = schema_switch_request::read_at(&dirs.user_data_dir)?;
        let live = schema_switch_request::live_state(control_root, dirs, schema_id, previous.generation);
        // Do not replay an old App preference over a newer F4 change to another switch.
        let carry_forward = previous.options.into_keys().filter_map(|name| {
            let enabled = live.as_ref()?.option(&name)?;
            Some((name, enabled))
        });
        schema_switch_request::merge(&dirs.user_data_dir, carry_forward.chain(values))?;
        list_switch_settings(control_root, dirs, schema_id)
    }

    // RimeSetOption changes only the context. Update the IME's shared user
    // ConfigData before the next session's Switcher::SetActiveSchema saves it.
    fn persist_requested_switches_locked(
        schema_id: &str,
        request: &SchemaSwitchRequest,
    ) -> Result<(), String> {
        let names: HashSet<_> = read_schema_switches_locked(schema_id)
            .into_iter()
            .flat_map(|switch| switch.name.into_iter().chain(switch.options))
            .collect();
        let selected_schema = request
            .schema_id
            .as_deref()
            .map(CString::new)
            .transpose()
            .map_err(|_| "invalid Rime schema id")?;
        unsafe {
            let api = rime_get_api();
            let open =
                rime_api_member!(api, config_open).ok_or("librime config API is unavailable")?;
            let user_open = rime_api_member!(api, user_config_open)
                .ok_or("librime user config API is unavailable")?;
            let close = rime_api_member!(api, config_close)
                .ok_or("librime config close API is unavailable")?;
            let set = rime_api_member!(api, config_set_bool)
                .ok_or("librime config bool setter is unavailable")?;
            let set_string = if selected_schema.is_some() {
                Some(
                    rime_api_member!(api, config_set_string)
                        .ok_or("librime config string setter is unavailable")?,
                )
            } else {
                None
            };
            let mut config: RimeConfig = std::mem::zeroed();
            if open(c"default".as_ptr(), &mut config) == 0 {
                return Err("cannot open Rime switcher config".into());
            }
            let saved = config_string_list_locked(&mut config, "switcher/save_options");
            close(&mut config);
            let values = request
                .options
                .iter()
                .filter(|(name, _)| names.contains(*name) && saved.contains(name))
                .map(|(name, value)| {
                    CString::new(format!("var/option/{name}")).map(|key| (key, *value))
                })
                .collect::<Result<Vec<_>, _>>()
                .map_err(|_| "invalid Rime switch name")?;
            if values.is_empty() && request.schema_id.is_none() {
                return Ok(());
            }
            if user_open(c"user".as_ptr(), &mut config) == 0 {
                return Err("cannot open Rime user config".into());
            }
            // Live switchers can keep ConfigData alive after config_close.
            USER_CONFIG_NEEDS_FLUSH.store(true, Ordering::Relaxed);
            let mut result = values
                .iter()
                .all(|(key, value)| set(&mut config, key.as_ptr(), i32::from(*value)) != 0);
            if let (Some(schema_id), Some(set_string)) = (selected_schema, set_string) {
                result &= set_string(
                    &mut config,
                    c"var/previously_selected_schema".as_ptr(),
                    schema_id.as_ptr(),
                ) != 0;
            }
            let closed = close(&mut config) != 0;
            if !result || !closed {
                return Err("cannot persist IME switch request".into());
            }
        }
        Ok(())
    }

    fn config_string_locked(config: &mut RimeConfig, key: &str) -> Option<String> {
        let key = CString::new(key).ok()?;
        unsafe {
            let api = rime_get_api();
            let get = rime_api_member!(api, config_get_cstring)?;
            cstr_to_str(get(config, key.as_ptr())).filter(|value| !value.is_empty())
        }
    }

    fn config_int_locked(config: &mut RimeConfig, key: &str) -> Option<i32> {
        let key = CString::new(key).ok()?;
        unsafe {
            let api = rime_get_api();
            let get = rime_api_member!(api, config_get_int)?;
            let mut value = 0;
            (get(config, key.as_ptr(), &mut value) != 0).then_some(value)
        }
    }

    fn config_bool_locked(config: &mut RimeConfig, key: &str) -> Option<bool> {
        let key = CString::new(key).ok()?;
        unsafe {
            let api = rime_get_api();
            let get = rime_api_member!(api, config_get_bool)?;
            let mut value = 0;
            (get(config, key.as_ptr(), &mut value) != 0).then_some(value != 0)
        }
    }

    fn config_optional_string_list_locked(
        config: &mut RimeConfig,
        key: &str,
    ) -> Option<Vec<String>> {
        let Ok(key) = CString::new(key) else {
            return None;
        };
        unsafe {
            let api = rime_get_api();
            let begin = rime_api_member!(api, config_begin_list)?;
            let next = rime_api_member!(api, config_next)?;
            let end = rime_api_member!(api, config_end)?;
            let mut iterator: RimeConfigIterator = std::mem::zeroed();
            if begin(&mut iterator, config, key.as_ptr()) == 0 {
                return None;
            }
            let mut values = Vec::new();
            while next(&mut iterator) != 0 {
                if let Some(path) = cstr_to_str(iterator.path) {
                    if let Some(value) = config_string_locked(config, &path) {
                        values.push(value);
                    }
                }
            }
            end(&mut iterator);
            Some(values)
        }
    }

    fn config_string_list_locked(config: &mut RimeConfig, key: &str) -> Vec<String> {
        config_optional_string_list_locked(config, key).unwrap_or_default()
    }

    fn schema_user_dictionary_names_locked(schema_id: &str) -> Vec<String> {
        let Ok(schema_id) = CString::new(schema_id) else {
            return Vec::new();
        };
        unsafe {
            let api = rime_get_api();
            let Some(schema_open) = rime_api_member!(api, schema_open) else {
                return Vec::new();
            };
            let Some(config_close) = rime_api_member!(api, config_close) else {
                return Vec::new();
            };
            let mut config: RimeConfig = std::mem::zeroed();
            if schema_open(schema_id.as_ptr(), &mut config) == 0 {
                return Vec::new();
            }

            let mut namespaces = vec!["translator".to_owned()];
            for component in config_string_list_locked(&mut config, "engine/translators") {
                if let Some((_, namespace)) = component.split_once('@') {
                    let namespace = namespace.trim();
                    if !namespace.is_empty() {
                        namespaces.push(namespace.to_owned());
                    }
                }
            }

            let mut names = Vec::new();
            for namespace in namespaces {
                if config_bool_locked(&mut config, &format!("{namespace}/enable_user_dict"))
                    == Some(false)
                {
                    continue;
                }
                let explicit_user_dict =
                    config_string_locked(&mut config, &format!("{namespace}/user_dict"));
                let name = explicit_user_dict.or_else(|| {
                    config_string_locked(&mut config, &format!("{namespace}/dictionary"))
                        .and_then(|name| name.split('.').next().map(str::to_owned))
                });
                if let Some(name) = name.filter(|name| name != "disabled") {
                    if !names.contains(&name) {
                        names.push(name);
                    }
                }
            }
            config_close(&mut config);
            names
        }
    }

    fn user_dictionary_cache_available_for(user_data_dir: Option<&Path>) -> bool {
        let cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
        cache.source_available && cache.user_data_dir.as_deref() == user_data_dir
    }

    fn initialize_user_dictionary_cache(user_data_dir: &Path) {
        let result = if engine_capabilities().candidate_deletion {
            load_user_dictionary_entries()
        } else {
            Err("librime has no delete_candidate_on_current_page entry point".into())
        };
        let mut cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
        cache.user_data_dir = Some(user_data_dir.to_path_buf());
        match result {
            Ok(entries) => {
                cache.entries = entries;
                cache.source_available = true;
            }
            Err(error) => {
                cache.entries.clear();
                cache.source_available = false;
                log_user_dictionary_degrade(&error);
            }
        }
    }

    fn clear_user_dictionary_cache() {
        let mut cache = lock_ignore_poison(&USER_DICTIONARY_CACHE);
        cache.user_data_dir = None;
        cache.entries.clear();
        cache.source_available = false;
    }

    fn load_user_dictionary_entries() -> Result<HashMap<String, HashSet<String>>, String> {
        static EXPORT_SEQUENCE: AtomicU64 = AtomicU64::new(0);

        let dictionary_names = {
            let _rime = rime_api_lock();
            // SAFETY: the librime lock is held and the module/API pointers are
            // checked before any function pointer is called.
            let levers = unsafe { user_dictionary_api_locked()? };
            let mut iterator: RimeUserDictIterator = unsafe { std::mem::zeroed() };
            let iterator_init = unsafe { (*levers).user_dict_iterator_init.unwrap() };
            let iterator_destroy = unsafe { (*levers).user_dict_iterator_destroy.unwrap() };
            let next_user_dict = unsafe { (*levers).next_user_dict.unwrap() };
            if unsafe { iterator_init(&mut iterator) } == 0 {
                return Ok(HashMap::new());
            }
            let mut dictionary_names = Vec::new();
            loop {
                let dictionary_name = unsafe { next_user_dict(&mut iterator) };
                if dictionary_name.is_null() {
                    break;
                }
                if let Some(dictionary_name) = cstr_to_str(dictionary_name) {
                    dictionary_names.push(dictionary_name);
                }
            }
            unsafe { iterator_destroy(&mut iterator) };
            dictionary_names
        };

        let mut result = HashMap::new();
        for dictionary_name in dictionary_names {
            let sequence = EXPORT_SEQUENCE.fetch_add(1, Ordering::Relaxed);
            let export_path = std::env::temp_dir().join(format!(
                ".keytao-candidate-source-{}-{sequence}.txt",
                std::process::id()
            ));
            let export_file = UserDictionaryExportFile(export_path);
            export_user_dictionary(&dictionary_name, &export_file.0)?;
            // Export is the only librime operation. Reading and parsing the
            // potentially large text file must not monopolize RIME_API_LOCK.
            let contents = std::fs::read_to_string(&export_file.0).map_err(|error| {
                format!("could not read exported user dictionary {dictionary_name}: {error}")
            })?;
            result.insert(
                dictionary_name,
                contents
                    .lines()
                    .filter_map(active_user_dictionary_text)
                    .collect(),
            );
        }
        Ok(result)
    }

    struct UserDictionaryExportFile(PathBuf);

    impl Drop for UserDictionaryExportFile {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    fn export_user_dictionary(dictionary_name: &str, export_path: &Path) -> Result<(), String> {
        let dictionary_name = CString::new(dictionary_name)
            .map_err(|_| "user-dictionary name contains a NUL byte".to_string())?;
        let export_path = CString::new(export_path.to_string_lossy().as_bytes())
            .map_err(|_| "user-dictionary export path contains a NUL byte".to_string())?;
        let _rime = rime_api_lock();
        // SAFETY: the librime lock is held and the API was validated before use.
        let levers = unsafe { user_dictionary_api_locked()? };
        let export = unsafe { (*levers).export_user_dict.unwrap() };
        let exported = unsafe { export(dictionary_name.as_ptr(), export_path.as_ptr()) };
        if exported < 0 {
            Err(format!(
                "levers failed to export user dictionary {}",
                dictionary_name.to_string_lossy()
            ))
        } else {
            Ok(())
        }
    }

    unsafe fn user_dictionary_api_locked() -> Result<*const RimeLeversApi, String> {
        let api = rime_get_api();
        let find_module =
            rime_api_member!(api, find_module).ok_or("librime has no find_module entry point")?;
        let module_name = CString::new("levers").expect("static string has no NUL");
        let module = find_module(module_name.as_ptr());
        if module.is_null() {
            return Err("librime levers module is not registered".into());
        }
        let get_api = (*module)
            .get_api
            .ok_or("librime levers module has no get_api entry point")?;
        let levers = get_api() as *const RimeLeversApi;
        if levers.is_null() {
            return Err("librime levers module returned a null API".into());
        }
        for (available, name) in [
            (
                (*levers).user_dict_iterator_init.is_some(),
                "user_dict_iterator_init",
            ),
            (
                (*levers).user_dict_iterator_destroy.is_some(),
                "user_dict_iterator_destroy",
            ),
            ((*levers).next_user_dict.is_some(), "next_user_dict"),
            ((*levers).export_user_dict.is_some(), "export_user_dict"),
        ] {
            if !available {
                return Err(format!("librime levers module has no {name} entry point"));
            }
        }
        Ok(levers)
    }

    fn log_user_dictionary_degrade(error: &str) {
        static LOGGED: AtomicBool = AtomicBool::new(false);
        if !LOGGED.swap(true, Ordering::AcqRel) {
            eprintln!("KeyTao: user-dictionary candidate classification unavailable: {error}");
        }
    }

    fn active_user_dictionary_text(line: &str) -> Option<String> {
        if line.starts_with('#') {
            return None;
        }
        let mut fields = line.split('\t');
        let first = fields.next()?;
        let second = fields.next()?;
        let metadata = fields.next()?;
        let legacy_commits = metadata
            .split_whitespace()
            .find_map(|field| field.strip_prefix("c="));
        let (text, commits) = if let Some(commits) = legacy_commits {
            (second, commits.parse::<i64>().ok()?)
        } else {
            (first, metadata.trim().parse::<i64>().ok()?)
        };
        (commits >= 0 && !text.is_empty()).then(|| text.to_owned())
    }

    /// Snapshot after a state-changing call: takes the pending commit with it.
    fn extract_state_with_commit(engine: &RimeBackend) -> ImeState {
        let committed = engine.session.commit().map(|c| c.text().to_string());
        extract_state(engine, committed)
    }

    /// Snapshot for read-only queries: leaves the pending commit for the next
    /// key event so that no text is dropped on the floor.
    fn extract_state_readonly(engine: &RimeBackend) -> ImeState {
        extract_state(engine, None)
    }

    fn session_select_keys(session: &rime_api::Session) -> Option<String> {
        let ctx = session.context()?;
        ctx.menu().select_keys.map(|keys: &str| keys.to_string())
    }

    fn extract_state(engine: &RimeBackend, committed: Option<String>) -> ImeState {
        let session = &engine.session;
        let status = session.status().ok();
        let ascii_mode = status.as_ref().map(|s| s.is_ascii_mode).unwrap_or(false);
        let schema_id = status
            .as_ref()
            .map(|s| s.schema_id().to_string())
            .unwrap_or_default();
        let schema_name = status
            .as_ref()
            .map(|s| s.schema_name().to_string())
            .unwrap_or_default();
        let (chord_composer, schema_shortcuts, modifier_taps) = {
            let cached = engine.schema_key_policy(&schema_id);
            (
                cached.chord_composer,
                cached.shortcuts.clone(),
                cached.modifier_taps.clone(),
            )
        };
        let Some(ctx) = session.context() else {
            return ImeState {
                committed,
                delete_before: 0,
                replace_original: None,
                ascii_mode,
                chord_composer,
                schema_shortcuts,
                modifier_taps,
                schema_id,
                schema_name,
                ..ImeState::empty()
            };
        };

        let comp = ctx.composition();
        let preedit = comp.preedit.unwrap_or("").to_string();
        // librime counts in UTF-8 bytes; the contract is Unicode scalars.
        let cursor = char_offset_from_utf8(&preedit, comp.cursor_pos);
        let sel_start = char_offset_from_utf8(&preedit, comp.sel_start);
        let sel_end = char_offset_from_utf8(&preedit, comp.sel_end);

        let menu = ctx.menu();
        let candidates: Vec<Candidate> = menu
            .candidates
            .iter()
            .map(|c| Candidate {
                text: c.text.to_string(),
                comment: c.comment.map(|s: &str| s.to_string()),
                ..Candidate::default()
            })
            .collect();

        let is_last_page = candidates.is_empty() || menu.is_last_page;

        ImeState {
            preedit,
            commit_preview: unsafe { context_commit_preview(&ctx.raw()) },
            cursor,
            sel_start,
            sel_end,
            candidates,
            prediction: false,
            prediction_loading: false,
            cloud_start: None,
            cloud_focused: false,
            highlighted_candidate_index: menu.highlighted_candidate_index,
            page_size: menu.page_size,
            page: menu.page_no,
            is_last_page,
            committed,
            delete_before: 0,
            replace_original: None,
            select_keys: menu.select_keys.map(|s: &str| s.to_string()),
            ascii_mode,
            switch_hint: None,
            chord_composer,
            schema_shortcuts,
            modifier_taps,
            schema_id,
            schema_name,
        }
    }

    /// The context must still own the preview pointer returned by librime.
    unsafe fn context_commit_preview(context: &RimeContext) -> String {
        if context.menu.num_candidates > 0 {
            candidate_string(context.commit_text_preview)
        } else {
            String::new()
        }
    }

    fn extract_all_candidates(
        session: &rime_api::Session,
        max_count: usize,
    ) -> Option<Vec<Candidate>> {
        if max_count == 0 {
            return Some(Vec::new());
        }
        unsafe {
            let api = rime_get_api();
            let candidate_list_begin = rime_api_member!(api, candidate_list_begin)?;
            let candidate_list_next = rime_api_member!(api, candidate_list_next)?;
            let candidate_list_end = rime_api_member!(api, candidate_list_end)?;
            let mut iterator =
                std::mem::MaybeUninit::<RimeCandidateListIterator>::zeroed().assume_init();
            if candidate_list_begin(session.session_id, &mut iterator) == 0 {
                return None;
            }

            let mut candidates = Vec::new();
            loop {
                let text = candidate_string(iterator.candidate.text);
                let comment = candidate_optional_string(iterator.candidate.comment);
                if !text.is_empty() {
                    candidates.push(Candidate {
                        text,
                        comment,
                        ..Candidate::default()
                    });
                }
                if candidates.len() >= max_count {
                    break;
                }
                if candidate_list_next(&mut iterator) == 0 {
                    break;
                }
            }
            candidate_list_end(&mut iterator);
            Some(candidates)
        }
    }

    unsafe fn candidate_string(value: *mut std::os::raw::c_char) -> String {
        if value.is_null() {
            String::new()
        } else {
            CStr::from_ptr(value).to_string_lossy().into_owned()
        }
    }

    unsafe fn candidate_optional_string(value: *mut std::os::raw::c_char) -> Option<String> {
        if value.is_null() {
            None
        } else {
            let value = CStr::from_ptr(value).to_string_lossy().into_owned();
            (!value.is_empty()).then_some(value)
        }
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub use desktop::{deploy, deploy_for_process};

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) use desktop::RimeBackend;

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone)]
pub struct ImeRuntime(Arc<ImeRuntimeState>);

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone)]
pub struct ImeRuntimeSession {
    /// The resolved deployment this session belongs to. Another runtime may
    /// switch the process-wide librime instance to different directories.
    dirs: RimeDataDirs,
    inner: Arc<Mutex<ImeRuntimeSessionInner>>,
    policy: Arc<SessionInputPolicy>,
    context_ascii_mode: Arc<AtomicU8>,
    pending: Arc<Mutex<PendingRuntimeInput>>,
    prediction: Arc<prediction::PredictionRuntime>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Default)]
struct PendingRuntimeInput {
    state_callback: Option<Arc<dyn Fn() + Send + Sync>>,
    package_menu: Option<switcher_model::Menu>,
    armed_modifier_tap: Option<(u32, Instant)>,
    prediction: prediction::Context,
}

/// Offsets refer to the concatenated commit returned to the host.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum AiAcceptSource {
    Tab,
    Space,
    Other,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Default)]
struct PredictionCommits {
    composing: Option<(u64, prediction::ComposingOverlay)>,
    skip_composing_request: bool,
    navigated_native_candidates: bool,
    bytes: usize,
    raw: Vec<std::ops::Range<usize>>,
    edited_at: Option<usize>,
    space: bool,
    had_space_press: bool,
    had_tab_press: bool,
    ai_commit_recorded: bool,
    metrics: InputMetricsDelta,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
struct PredictionEntry<'a>(&'a Mutex<PendingRuntimeInput>);

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl Drop for PredictionEntry<'_> {
    fn drop(&mut self) {
        lock_ignore_poison(self.0).prediction.active_entries -= 1;
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl PredictionCommits {
    fn record_ai_accept(&mut self, source: AiAcceptSource, is_correction: bool) {
        self.ai_commit_recorded = true;
        self.metrics.word_commits = self.metrics.word_commits.saturating_add(1);
        self.metrics.ai_accepted_count = self.metrics.ai_accepted_count.saturating_add(1);
        match source {
            AiAcceptSource::Tab => {
                self.metrics.tab_word_commits = self.metrics.tab_word_commits.saturating_add(1);
                self.metrics.ai_accepted_tab_count =
                    self.metrics.ai_accepted_tab_count.saturating_add(1);
            }
            AiAcceptSource::Space => {
                self.metrics.space_word_commits = self.metrics.space_word_commits.saturating_add(1);
                self.metrics.ai_accepted_space_count =
                    self.metrics.ai_accepted_space_count.saturating_add(1);
            }
            AiAcceptSource::Other => {
                self.metrics.ai_accepted_other_count =
                    self.metrics.ai_accepted_other_count.saturating_add(1);
            }
        }
        if is_correction {
            self.metrics.ai_correction_accepted_count =
                self.metrics.ai_correction_accepted_count.saturating_add(1);
        }
    }

    fn composing_candidate(&self, index: usize) -> Option<&Candidate> {
        let (_, overlay) = self.composing.as_ref()?;
        if index < overlay.state.cloud_start? {
            return None;
        }
        overlay.state.candidates.get(index)
    }

    fn step(&mut self, state: &ImeState, raw: Option<std::ops::Range<usize>>) {
        if let Some(raw) = raw {
            self.raw.push(self.bytes + raw.start..self.bytes + raw.end);
        }
        self.bytes += state.committed.as_ref().map_or(0, String::len);
    }

    fn record(self, context: &mut prediction::Context, text: &str) -> bool {
        let mut start = self.edited_at.unwrap_or(0);
        let mut recorded = false;
        for raw in self.raw {
            if raw.end <= start {
                continue;
            }
            if start < raw.start {
                context.record(&text[start..raw.start]);
                recorded = true;
            }
            start = raw.end;
        }
        if start < text.len() {
            context.record(&text[start..]);
            recorded = true;
        }
        recorded
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
struct WeakRuntimeSession {
    dirs: RimeDataDirs,
    inner: Weak<Mutex<ImeRuntimeSessionInner>>,
    policy: Weak<SessionInputPolicy>,
    context_ascii_mode: Weak<AtomicU8>,
    pending: Weak<Mutex<PendingRuntimeInput>>,
    prediction: Weak<prediction::PredictionRuntime>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl WeakRuntimeSession {
    fn upgrade(&self) -> Option<ImeRuntimeSession> {
        Some(ImeRuntimeSession {
            dirs: self.dirs.clone(),
            inner: self.inner.upgrade()?,
            policy: self.policy.upgrade()?,
            context_ascii_mode: self.context_ascii_mode.upgrade()?,
            pending: self.pending.upgrade()?,
            prediction: self.prediction.upgrade()?,
        })
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone)]
struct ImeRuntimeState {
    user_data_dir: Option<PathBuf>,
    shared_data_dir: Option<String>,
    ime_host: bool,
    prediction: Arc<prediction::PredictionRuntime>,
    #[cfg(windows)]
    libjd_server: bool,
}

/// The data directories librime is running for.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
#[derive(Clone, Debug, PartialEq, Eq)]
struct RimeDataDirs {
    user: PathBuf,
    shared: String,
}

/// State of the single librime instance the process has.
///
/// librime keeps its service, its session map and its config, table and prism
/// caches in process globals, so initializing, finalizing and reloading are
/// process-wide events no matter which [`ImeRuntime`] triggers them. Keeping
/// the barrier, the generation and the session registry per runtime would let
/// one runtime finalize librime while another runtime's sessions still hold
/// live session ids.
///
/// Reloads lock `initialized` → write barrier → `sessions` → session inner →
/// global input → librime. UI paths pin a read barrier, release `initialized`,
/// and try their session/native locks before accessing shared input state.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
struct ProcessRimeState {
    /// The directories librime is initialized for, `None` while it is down.
    initialized: Mutex<Option<RimeDataDirs>>,
    libjd: Mutex<Option<runtime_libjd::ActiveJd>>,
    /// Bumped whenever librime was torn down; a session whose generation is
    /// behind rebuilds its engine before its next call.
    generation: AtomicU64,
    /// Held for reading while a session touches its engine and for writing
    /// while librime is torn down, so that no session call can race a
    /// finalize/initialize cycle.
    reload_barrier: RwLock<()>,
    /// Every session handed out in this process. A teardown must drop their
    /// engines before finalizing librime; entries die with their session.
    sessions: Mutex<Vec<WeakRuntimeSession>>,
    build: EngineBuildLock,
    prewarm_pass: EngineBuildLock,
    package_reload: Mutex<Option<(PathBuf, String, u64)>>,
    prewarm_scheduled: AtomicBool,
    lua_retry_after: Mutex<Option<(PathBuf, Instant)>>,
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    global_input: Mutex<Option<global_input::GlobalInput>>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
static PROCESS_RIME: ProcessRimeState = ProcessRimeState {
    initialized: Mutex::new(None),
    libjd: Mutex::new(None),
    generation: AtomicU64::new(0),
    reload_barrier: RwLock::new(()),
    sessions: Mutex::new(Vec::new()),
    build: EngineBuildLock::new(),
    prewarm_pass: EngineBuildLock::new(),
    package_reload: Mutex::new(None),
    prewarm_scheduled: AtomicBool::new(false),
    lua_retry_after: Mutex::new(None),
    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    global_input: Mutex::new(None),
};

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl ProcessRimeState {
    /// Drop the engine of every live session so that librime is left without a
    /// single strong reference to its cached config, tables and prisms.
    /// The ascii_mode of each engine is carried over to its replacement.
    /// Callers hold the reload barrier for writing.
    fn drop_live_engines(&self) {
        let mut sessions = lock_ignore_poison(&self.sessions);
        sessions.retain(|session| {
            if let Some(pending) = session.pending.upgrade() {
                if let Some(prediction) = session.prediction.upgrade() {
                    prediction.cancel_queued(&pending);
                }
                let mut pending = lock_ignore_poison(&pending);
                pending.package_menu = None;
                pending.armed_modifier_tap = None;
                pending.prediction.clear();
            }
            let Some(session) = session.inner.upgrade() else {
                return false;
            };
            let mut inner = lock_ignore_poison(&session);
            inner.usable = None;
            if let Some(engine) = inner.engine.take() {
                inner.carried_ascii_mode = Some(engine.is_ascii_mode());
                inner.carried_english_mode = Some(inner.english_mode.is_english(engine.as_ref()));
            }
            true
        });
    }

    fn register(&self, session: &ImeRuntimeSession) {
        let mut sessions = lock_ignore_poison(&self.sessions);
        sessions.retain(|session| session.inner.strong_count() > 0);
        sessions.push(WeakRuntimeSession {
            dirs: session.dirs.clone(),
            inner: Arc::downgrade(&session.inner),
            policy: Arc::downgrade(&session.policy),
            context_ascii_mode: Arc::downgrade(&session.context_ascii_mode),
            pending: Arc::downgrade(&session.pending),
            prediction: Arc::downgrade(&session.prediction),
        });
    }

    fn refresh_prediction_settings(&self, root: &Path) {
        let settings = PredictionSettings::read(root);
        for session in lock_ignore_poison(&self.sessions).iter() {
            if session.dirs.user == root {
                if let Some(pending_arc) = session.pending.upgrade() {
                    let mut pending = lock_ignore_poison(&pending_arc);
                    if pending.prediction.settings != settings {
                        if let Some(prediction) = session.prediction.upgrade() {
                            prediction.cancel_queued(&pending_arc);
                        }
                        pending.prediction.clear();
                        pending.prediction.settings = settings.clone();
                    }
                }
            }
        }
    }

    /// Callers hold the reload barrier; acknowledge only after every live
    /// session has been rebuilt and received the same request.
    fn apply_switch_request(
        &self,
        root: &Path,
        extra: Option<&dyn ImeBackend>,
        request: Option<&SchemaSwitchRequest>,
    ) -> Result<(), String> {
        if request.is_none() {
            return Ok(());
        }
        let active_schema = request
            .and_then(|request| request.schema_id.clone())
            .or_else(|| current_schema_id_from_dir(root));
        let schema_root = desktop::loaded_schema_root(root);
        let schema_root = schema_root.as_path();
        let sessions = lock_ignore_poison(&self.sessions);
        let apply = |engine: &dyn ImeBackend| -> Result<(), String> {
            if let Some(request) = request {
                #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
                {
                    let mut global = lock_ignore_poison(&self.global_input);
                    let global =
                        global_input::GlobalInput::get(&mut global, engine, root, schema_root);
                    if let Some(id) = request.schema_id.as_deref() {
                        global.request_schema(id);
                    }
                    if !engine.is_composing() {
                        global.apply(engine, schema_root)?;
                    }
                    let before = global_input::InputState::read(engine);
                    engine.apply_switch_request(request, false)?;
                    global.publish(&before, &global_input::InputState::read(engine));
                }
                #[cfg(any(target_os = "android", target_os = "ios"))]
                engine.apply_switch_request(request, false)?;
            }
            Ok(())
        };
        let mut applied = false;
        let mut live = None;
        for session in sessions.iter().filter_map(WeakRuntimeSession::upgrade) {
            let mut inner = lock_ignore_poison(&session.inner);
            if !inner.ime_host || inner.user_data_dir != root {
                continue;
            }
            ImeRuntimeSession::rebuild_engine(&mut inner, root, &session.pending)?;
            let ImeRuntimeSessionInner {
                engine,
                applied_input_version,
                #[cfg(any(target_os = "android", target_os = "ios"))]
                pending_schema_id,
                ..
            } = &mut *inner;
            if let Some(engine) = engine.as_deref() {
                apply(engine)?;
                #[cfg(any(target_os = "android", target_os = "ios"))]
                if let Some(id) = request.and_then(|request| request.schema_id.as_deref()) {
                    if engine.is_composing() {
                        *pending_schema_id = Some(id.to_owned());
                    } else {
                        engine.select_schema(id)?;
                        engine.apply_reset_switch_request(schema_root)?;
                        engine.apply_ascii_mode(false);
                        publish_current_schema(schema_root, id);
                    }
                }
                if session.policy.current() == InputContextPolicy::default()
                    && session.context_ascii_mode.load(Ordering::Acquire) == 0
                {
                    let state = global_input::InputState::read(engine);
                    if Some(&state.schema_id) == active_schema.as_ref() {
                        live = Some(state);
                    }
                }
                *applied_input_version = 0;
                applied = true;
            }
        }
        if let Some(engine) = extra {
            apply(engine)?;
            #[cfg(any(target_os = "android", target_os = "ios"))]
            if let Some(id) = request.and_then(|request| request.schema_id.as_deref()) {
                engine.select_schema(id)?;
                engine.apply_reset_switch_request(schema_root)?;
                publish_current_schema(schema_root, id);
            }
            let state = global_input::InputState::read(engine);
            if Some(&state.schema_id) == active_schema.as_ref() {
                live = Some(state);
            }
            applied = true;
        }
        if applied {
            if let Some(request) = request {
                schema_switch_request::acknowledge(schema_root, request.generation)?;
                if let Some(state) = live {
                    self.publish_live_switches(root, schema_root, &state);
                }
            }
        }
        Ok(())
    }

    fn apply_pending_switch_request(&self, root: &Path) -> Result<(), String> {
        let request = RimeBackend::prepare_switch_request(root)?;
        self.apply_switch_request(root, None, request.as_ref())
    }

    fn publish_live_switches(&self, root: &Path, schema_root: &Path, state: &global_input::InputState) {
        if let Some(dirs) = desktop::loaded_runtime().filter(|dirs| dirs.user_data_dir == schema_root) {
            schema_switch_request::publish_live_state(root, &dirs, state);
        }
    }

    /// Tear librime down when it is up for different directories, so that the
    /// caller can bring it back up for the ones it wants. Every live engine is
    /// dropped first, exactly like a reload.
    /// The caller holds the reload barrier for writing through initialization.
    fn shutdown_for_dir_change(
        &self,
        initialized: &mut Option<RimeDataDirs>,
        wanted: &RimeDataDirs,
        package_changed: bool,
    ) -> Result<(), String> {
        match initialized.as_ref() {
            None => return Ok(()),
            Some(current) if current == wanted && !package_changed => return Ok(()),
            Some(_) => {}
        }
        self.drop_live_engines();
        if package_changed {
            for session in lock_ignore_poison(&self.sessions)
                .iter()
                .filter_map(WeakRuntimeSession::upgrade)
            {
                let mut inner = lock_ignore_poison(&session.inner);
                inner.carried_ascii_mode = None;
                inner.carried_english_mode = None;
                inner.applied_input_version = 0;
                inner.last_input_state = None;
                #[cfg(any(target_os = "android", target_os = "ios"))]
                {
                    inner.pending_schema_id = None;
                }
            }
            *lock_ignore_poison(&self.lua_retry_after) = None;
            *lock_ignore_poison(&rime_lua::SAVE_RETRY) = None;
            rime_lua::RELOAD_PENDING.store(false, Ordering::Release);
        }
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        {
            *lock_ignore_poison(&self.global_input) = None;
        }
        *initialized = None;
        self.generation.fetch_add(1, Ordering::SeqCst);
        self.finalize_backend()
    }
}

/// Finalize librime and initialize it again for these directories.
///
/// Every engine handed out by an [`ImeRuntime`] in this process is dropped
/// first: librime only re-reads a deployment once the last session holding its
/// cached config and dictionaries is gone, and a session that survived the
/// finalize would be talking to a torn-down engine.
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn reinitialize(user_data_dir: String, shared_data_dir: String) -> Result<(), String> {
    let _build = PROCESS_RIME
        .build
        .acquire()
        .ok_or("Rime engine build timed out")?;
    let dirs = RimeDataDirs {
        user: PathBuf::from(&user_data_dir),
        shared: shared_data_dir.clone(),
    };
    let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
    let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
    if deployment_in_progress(&dirs.user) {
        return Err("Rime deployment is busy".into());
    }
    let runtime = RuntimeDirs::resolve(&dirs.user, Path::new(&dirs.shared))?;
    let changed = PROCESS_RIME.using_libjd() || desktop::loaded_package_changed(&runtime);
    if changed {
        PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, true)?;
    } else {
        PROCESS_RIME.drop_live_engines();
        PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
    }
    let result = desktop::reinitialize_resolved_runtime(&dirs.user, &runtime);
    *initialized = result.is_ok().then_some(dirs);
    result
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) fn with_rime_finalized(
    action: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    let _build = PROCESS_RIME
        .build
        .acquire()
        .ok_or("Rime engine build timed out")?;
    let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
    let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
    PROCESS_RIME.drop_live_engines();
    *initialized = None;
    PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
    PROCESS_RIME.finalize_backend()?;
    action()
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
struct ImeRuntimeSessionInner {
    user_data_dir: PathBuf,
    ime_host: bool,
    #[cfg(windows)]
    libjd_server: bool,
    /// `None` after teardown. Pending switch requests rebuild all live engines
    /// before acknowledgment; other reloads rebuild lazily on the next access.
    engine: Option<Box<dyn ImeBackend>>,
    usable: Option<Arc<()>>,
    generation: u64,
    /// ascii_mode of the engine that was dropped, restored on the rebuilt one.
    carried_ascii_mode: Option<bool>,
    carried_english_mode: Option<bool>,
    english_mode: english_mode::EnglishModeController,
    #[cfg(any(target_os = "android", target_os = "ios"))]
    pending_schema_id: Option<String>,
    applied_input_version: u64,
    last_input_state: Option<global_input::InputState>,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl ImeRuntime {
    pub fn new() -> Self {
        Self::with_optional_dirs(None, None)
    }

    pub fn with_dirs(
        user_data_dir: impl Into<PathBuf>,
        shared_data_dir: impl Into<String>,
    ) -> Self {
        Self::with_optional_dirs(Some(user_data_dir.into()), Some(shared_data_dir.into()))
    }

    fn with_optional_dirs(user_data_dir: Option<PathBuf>, shared_data_dir: Option<String>) -> Self {
        Self(Arc::new(ImeRuntimeState {
            user_data_dir,
            shared_data_dir,
            ime_host: false,
            prediction: Arc::new(prediction::PredictionRuntime::default()),
            #[cfg(windows)]
            libjd_server: false,
        }))
    }

    pub fn set_prediction_provider(&self, provider: Option<Arc<dyn PredictionProvider>>) {
        self.0.prediction.set_provider(provider);
        self.clear_prediction_context();
    }

    pub fn clear_prediction_context(&self) {
        self.0.prediction.cancel_all();
        let mut callbacks = Vec::new();
        for session in lock_ignore_poison(&PROCESS_RIME.sessions).iter() {
            if session.prediction.as_ptr() == Arc::as_ptr(&self.0.prediction) {
                if let Some(pending) = session.pending.upgrade() {
                    let mut pending = lock_ignore_poison(&pending);
                    let had_loading = pending.prediction.loading.is_some();
                    pending.prediction.clear();
                    if had_loading {
                        if let Some(callback) = pending.state_callback.clone() {
                            callbacks.push(callback);
                        }
                    }
                }
            }
        }
        for callback in callbacks {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
        }
    }

    /// Allow only an IME host process to apply and acknowledge switch requests.
    /// App previews, test input and deployment runtimes must keep the default.
    pub fn with_ime_host(mut self) -> Self {
        Arc::make_mut(&mut self.0).ime_host = true;
        self
    }

    #[cfg(windows)]
    pub fn with_libjd_server(mut self) -> Self {
        Arc::make_mut(&mut self.0).libjd_server = true;
        self
    }

    pub fn switch_package(&self, key: &str) -> Result<(), String> {
        let dirs = self.data_dirs()?;
        switch_ready_package(&dirs.user, Path::new(&dirs.shared), key)
    }

    fn switch_package_from_ime(
        &self,
        key: &str,
        schema_id: Option<&str>,
        finish_composition: impl FnOnce(),
    ) -> Result<(), String> {
        // Keep a local stamp watcher from reloading between publishing the
        // switch and bringing up the selected package's runtime.
        let mut applied = try_lock_ignore_poison(&PROCESS_RIME.package_reload)
            .ok_or("Rime package reload is busy")?;
        let dirs = self.data_dirs()?;
        if !engine_choice::is_enabled(&dirs.user) {
            return Err("The input engine is disabled".into());
        }
        if deployment_in_progress(&dirs.user) {
            return Err("Rime deployment is busy".into());
        }
        isolated_deploy::try_switch_ready_package_with_schema(
            &dirs.user,
            Path::new(&dirs.shared),
            key,
            schema_id,
            PROCESS_RIME.using_libjd(),
        )?;
        let signature = ReloadStamp::current_signature(&dirs.user);
        finish_composition();
        self.reload_without_deploy_inner()?;
        let target = RuntimeDirs::isolated_user_data_dir(&dirs.user, key);
        if !PROCESS_RIME.using_libjd()
            && target.as_deref() != Some(desktop::loaded_schema_root(&dirs.user).as_path())
        {
            return Err(PACKAGE_SWITCH_PENDING.into());
        }
        *applied = signature.map(|signature| (dirs.user, signature, self.generation()));
        Ok(())
    }

    pub fn has_applied_package_switch(&self, signature: &str) -> bool {
        lock_ignore_poison(&PROCESS_RIME.package_reload)
            .as_ref()
            .is_some_and(|(root, applied, generation)| {
                applied == signature
                    && *generation == self.generation()
                    && self.data_dirs().is_ok_and(|dirs| dirs.user == *root)
            })
    }

    fn apply_pending_switch_request(&self, root: &Path) -> Result<(), String> {
        if self.0.ime_host {
            PROCESS_RIME.apply_pending_switch_request(root)?;
        }
        Ok(())
    }

    #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
    fn apply_pending_user_data_sync(&self, root: &Path, runtime_root: &Path) -> Result<bool, String> {
        if !self.0.ime_host {
            return Ok(false);
        }
        let Some(generation) = user_data_sync::claim(runtime_root)? else {
            return Ok(false);
        };
        // RimeSyncUserData destroys all native sessions before releasing userdbs.
        PROCESS_RIME.drop_live_engines();
        let outcome = desktop::sync_user_data_and_wait(runtime_root);
        PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
        let rebuilt = PROCESS_RIME.apply_pending_switch_request(root);
        user_data_sync::finish(runtime_root, generation, outcome.and(rebuilt))?;
        Ok(true)
    }

    /// What the linked librime can do natively, see [`EngineCapabilities`].
    pub fn capabilities(&self) -> EngineCapabilities {
        engine_capabilities()
    }

    /// Whether the process-wide librime instance is running for this runtime's
    /// directories. Waits for an in-flight initialization/reload so callers
    /// deciding whether to retire handles do not mistake contention for teardown.
    pub fn is_initialized(&self) -> bool {
        let Ok(dirs) = self.data_dirs() else {
            return false;
        };
        lock_ignore_poison(&PROCESS_RIME.initialized).as_ref() == Some(&dirs)
    }

    /// Release this runtime before removing its isolated data directory.
    pub fn shutdown(&self) -> Result<(), String> {
        let dirs = self.data_dirs()?;
        let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
        if initialized.as_ref() != Some(&dirs) {
            return Ok(());
        }
        let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
        PROCESS_RIME.drop_live_engines();
        *initialized = None;
        PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
        PROCESS_RIME.finalize_backend()
    }

    fn stop_if_disabled(&self, dirs: &RimeDataDirs) -> Result<bool, String> {
        if engine_choice::is_enabled(&dirs.user) {
            return Ok(false);
        }
        self.shutdown()?;
        Ok(true)
    }

    /// Initialize and deploy. Idempotent per process: librime can only run for
    /// one pair of directories, so a second runtime asking for the ones it is
    /// already running for is a no-op instead of a second deployment.
    pub fn init(&self) -> Result<(), String> {
        let _build = PROCESS_RIME
            .build
            .acquire()
            .ok_or("Rime engine build timed out")?;
        let dirs = self.data_dirs()?;
        if self.0.ime_host && self.stop_if_disabled(&dirs)? {
            return Ok(());
        }
        if self.activate_libjd(&dirs, false)? {
            return Ok(());
        }
        if deployment_in_progress(&dirs.user)
            && !deployment_state::failed_deployment_owned_by_process(&dirs.user)
        {
            return Err("Rime deployment is busy".into());
        }
        runtime_log::init_for_engine(&dirs.user);
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let mut deployed = false;
        let result = (|| {
            let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
            let runtime = RuntimeDirs::resolve(&dirs.user, Path::new(&dirs.shared))?;
            let changed = PROCESS_RIME.using_libjd() || desktop::loaded_package_changed(&runtime);
            if initialized.as_ref() == Some(&dirs) && !changed {
                return Ok(());
            }

            let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
            if deployment_in_progress(&dirs.user)
                && !deployment_state::failed_deployment_owned_by_process(&dirs.user)
            {
                return Err("Rime deployment is busy".into());
            }
            PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, changed)?;
            deploy(
                dirs.user.to_string_lossy().into_owned(),
                dirs.shared.clone(),
            )?;
            // Deployment may have just enabled or disabled Wanxiang grammar.
            desktop::reinitialize_rime(
                dirs.user.to_string_lossy().into_owned(),
                dirs.shared.clone(),
            )?;
            deployed = true;
            *initialized = Some(dirs);
            Ok(())
        })();
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "init",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                deployed = deployed,
                ok = result.is_ok()
            );
        }
        result
    }

    pub fn init_without_deploy(&self) -> Result<(), String> {
        let _build = PROCESS_RIME
            .build
            .acquire()
            .ok_or("Rime engine build timed out")?;
        let dirs = self.data_dirs()?;
        if self.stop_if_disabled(&dirs)? {
            return Ok(());
        }
        if self.activate_libjd(&dirs, false)? {
            return Ok(());
        }
        runtime_log::init_for_engine(&dirs.user);
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let result = (|| {
            let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
            let runtime = RuntimeDirs::resolve(&dirs.user, Path::new(&dirs.shared))?;
            let changed = PROCESS_RIME.using_libjd() || desktop::loaded_package_changed(&runtime);
            if initialized.as_ref() == Some(&dirs) && !changed {
                return Ok(());
            }
            if deployment_in_progress(&dirs.user) {
                return Err("Rime deployment is busy".into());
            }

            let schema_state = resolved_schema_install_state(&runtime);
            if !schema_state.installed {
                return Err(
                    "no KeyTao scheme is installed; install one in the KeyTao app first".into(),
                );
            }
            if !schema_state.deployed {
                return Err(
                    "the installed KeyTao scheme has not been deployed in the KeyTao app".into(),
                );
            }

            #[cfg(target_os = "windows")]
            {
                if windows_rime_build_repair_required(&dirs.user) {
                    return Err(
                        "Windows RIME build repair is pending; open the KeyTao app to finish it"
                            .into(),
                    );
                }
                patch_windows_lua_compatibility(&runtime.user_data_dir)?;
            }

            let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
            PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, changed)?;
            desktop::setup_resolved_runtime(&dirs.user, &runtime, DeployProcess::InProcess)?;
            *initialized = Some(dirs);
            Ok(())
        })();
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "init",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                deployed = false,
                ok = result.is_ok()
            );
        }
        result
    }

    /// Inspect a private session in the existing mobile runtime without saving a schema.
    #[cfg(any(target_os = "android", target_os = "ios"))]
    pub fn preview_candidates(&self, page_size: Option<u8>) -> Result<CandidatePreview, String> {
        let dirs = self.data_dirs()?;
        let needs_reload = {
            let initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
            if initialized.is_none() {
                false
            } else if initialized.as_ref() != Some(&dirs) {
                true
            } else {
                let applied = lock_ignore_poison(&PROCESS_RIME.package_reload);
                applied.as_ref().is_none_or(|(root, signature, generation)| {
                    *generation != self.generation()
                        || *root != dirs.user
                        || ReloadStamp::current_signature(&dirs.user).as_deref()
                            != Some(signature.as_str())
                })
            }
        };
        if needs_reload {
            let _ = self.reload_without_deploy_changed();
        }
        let initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
        let _barrier = PROCESS_RIME
            .reload_barrier
            .read()
            .unwrap_or_else(PoisonError::into_inner);
        if initialized.is_none() {
            // An App can open settings before its keyboard/IME has started librime.
            return desktop::preview_deployed_candidates(
                &dirs.user,
                &PreviewRequest { page_size },
                None,
            );
        }
        if initialized.as_ref() != Some(&dirs) {
            return Err("candidate preview runtime is not initialized".into());
        }
        let schema = deployed_schema_id_from_dir(&dirs.user).ok_or("no active deployed schema")?;
        desktop::preview_session(&schema, &PreviewRequest { page_size }, true)
    }

    pub fn reload_without_deploy(&self) -> Result<(), String> {
        self.reload_without_deploy_changed().map(|_| ())
    }

    pub fn reload_without_deploy_changed(&self) -> Result<bool, String> {
        let applied = lock_ignore_poison(&PROCESS_RIME.package_reload);
        if applied.as_ref().is_some_and(|(root, signature, generation)| {
            *generation == self.generation()
                && self.data_dirs().is_ok_and(|dirs| dirs.user == *root)
                && ReloadStamp::current_signature(root).as_deref() == Some(signature.as_str())
        }) {
            return Ok(false);
        }
        self.reload_without_deploy_inner()
    }

    fn reload_without_deploy_inner(&self) -> Result<bool, String> {
        let _build = PROCESS_RIME
            .build
            .acquire()
            .ok_or("Rime engine build timed out")?;
        let dirs = self.data_dirs()?;
        if self.stop_if_disabled(&dirs)? {
            return Ok(true);
        }
        if self.activate_libjd(&dirs, true)? {
            PROCESS_RIME.refresh_prediction_settings(&dirs.user);
            return Ok(true);
        }
        if deployment_in_progress(&dirs.user) {
            return Err("Rime deployment is busy".into());
        }
        runtime_log::init_for_engine(&dirs.user);
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let result = (|| {
            let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
            if deployment_in_progress(&dirs.user) {
                return Err("Rime deployment is busy".into());
            }
            let runtime = RuntimeDirs::resolve(&dirs.user, Path::new(&dirs.shared))?;
            let package_changed = PROCESS_RIME.using_libjd() || desktop::loaded_package_changed(&runtime);
            if self.0.ime_host
                && runtime.active_package_key.is_some()
                && ReloadStamp::package_key(&ReloadStamp::path(&dirs.user))
                    .is_some_and(|key| runtime.active_package_key.as_deref() != Some(key.as_str()))
            {
                return Err(PACKAGE_SWITCH_PENDING.into());
            }
            let schema_state = resolved_schema_install_state(&runtime);
            if self.0.ime_host
                && !schema_state.deployed
                && initialized.as_ref() == Some(&dirs)
                && PROCESS_RIME.using_libjd()
                && engine_choice::preferred(&dirs.user) == engine_choice::PackageEngine::Rime
            {
                // An explicit mode switch must take effect even without a Rime build.
                let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
                if deployment_in_progress(&dirs.user) {
                    return Err("Rime deployment is busy".into());
                }
                PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, true)?;
                return Ok(true);
            }
            if schema_state.schemas.is_empty() {
                if runtime.active_package_key.is_some() {
                    return Err("请在键道 App 部署此方案包".into());
                }
                if initialized.as_ref() == Some(&dirs) {
                    let _barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
                    PROCESS_RIME.drop_live_engines();
                    *initialized = None;
                    PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
                    PROCESS_RIME.finalize_backend()?;
                }
                return Ok(true);
            }
            if !schema_state.deployed {
                return Err(
                    "the installed KeyTao scheme has not been deployed in the KeyTao app".into(),
                );
            }

            let barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
            if deployment_in_progress(&dirs.user) {
                return Err("Rime deployment is busy".into());
            }
            if runtime.active_package_key.is_none() {
                regenerate_rime_lua_for_ime(&dirs.user);
            }
            // A schema signal can replace a deployment signal before the IME sees it.
            if self.0.ime_host
                && initialized.as_ref() == Some(&dirs)
                && !package_changed
                && desktop::loaded_deployment_is_current(&runtime)
                && desktop::loaded_lua_is_current(&dirs.user)
            {
                #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
                if self.apply_pending_user_data_sync(&dirs.user, &runtime.user_data_dir)? {
                    return Ok(true);
                }
                let schema_root = desktop::loaded_schema_root(&dirs.user);
                let request = schema_switch_request::read_at(&schema_root)?;
                let schema_stamp = std::fs::read_to_string(ReloadStamp::path(&dirs.user))
                    .ok()
                    .is_some_and(|stamp| {
                        stamp.starts_with(&format!("schema:{}:", request.generation))
                    });
                if schema_stamp || (request.schema_id.is_some()
                    && schema_switch_request::pending_for_process(&schema_root)?.is_some()) {
                    self.apply_pending_switch_request(&dirs.user)?;
                    return Ok(request.schema_id.is_some());
                }
            }
            if package_changed {
                PROCESS_RIME.shutdown_for_dir_change(&mut initialized, &dirs, true)?;
            } else {
                PROCESS_RIME.drop_live_engines();
                PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
            }
            let result = desktop::reinitialize_resolved_runtime(&dirs.user, &runtime);
            *initialized = result.is_ok().then(|| dirs.clone());
            let result = result.and_then(|()| self.apply_pending_switch_request(&dirs.user));
            #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
            let result = result.and_then(|()| {
                self.apply_pending_user_data_sync(&dirs.user, &runtime.user_data_dir)
                    .map(|_| ())
            });
            drop(barrier);
            result.map(|()| true)
        })();
        if result.is_ok() {
            PROCESS_RIME.refresh_prediction_settings(&dirs.user);
        }
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "reload",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                deployed = false,
                ok = result.is_ok()
            );
        }
        result
    }

    pub fn generation(&self) -> u64 {
        PROCESS_RIME.generation.load(Ordering::SeqCst)
    }

    /// Rebuild the focused engine first on the caller's worker. Rime also
    /// rebuilds its peers, while ime-jd can restart idle sessions as needed.
    /// Keys can take the build gate between session rebuilds.
    /// Returns whether any session was rebuilt.
    pub fn prewarm(&self, focused: Option<&ImeRuntimeSession>) -> Result<bool, String> {
        let dirs = self.data_dirs()?;
        let pass = PROCESS_RIME
            .prewarm_pass
            .acquire()
            .ok_or("Rime engine build timed out")?;
        PROCESS_RIME
            .prewarm_scheduled
            .store(true, Ordering::Release);
        let mut changed = Vec::new();
        let result = (|| {
            let acquire = || {
                PROCESS_RIME
                    .build
                    .acquire_background()
                    .ok_or("Rime engine build timed out")
            };
            let mut worker = acquire()?;
            let initial_generation = self.generation();
            let mut generation = initial_generation;
            if self.stop_if_disabled(&dirs)? {
                return Ok(self.generation() != initial_generation);
            }
            if deployment_in_progress(&dirs.user) {
                return Err("Rime deployment is busy".into());
            }
            let libjd = PROCESS_RIME.using_libjd();
            let mut focused = focused.cloned();
            loop {
                let mut sessions: Vec<_> = lock_ignore_poison(&PROCESS_RIME.sessions)
                    .iter()
                    .filter_map(WeakRuntimeSession::upgrade)
                    .filter(|session| session.dirs == dirs)
                    .collect();
                if let Some(first) = focused.take().filter(|session| session.dirs == dirs) {
                    sessions.retain(|session| !Arc::ptr_eq(&session.inner, &first.inner));
                    sessions.insert(0, first);
                }
                if libjd {
                    // Each jd_init scans the whole dictionary even when contexts share its bytes.
                    sessions.truncate(1);
                }
                if self.generation() != generation {
                    return Err("Rime generation changed".into());
                }
                // Lua refresh may finalize librime; never do it while holding
                // the pending-input mutex needed by host callbacks.
                if let Some(session) = sessions.first() {
                    session.try_finish_lua_reload();
                    generation = self.generation();
                }
                drop(worker);
                let mut worked = false;
                for session in sessions {
                    let _worker = acquire()?;
                    if self.generation() != generation {
                        return Err("Rime generation changed".into());
                    }
                    let initialized = lock_ignore_poison(&PROCESS_RIME.initialized);
                    if initialized.as_ref() != Some(&dirs) {
                        return Err("librime is running for other data directories".into());
                    }
                    let barrier = PROCESS_RIME
                        .reload_barrier
                        .read()
                        .unwrap_or_else(PoisonError::into_inner);
                    drop(initialized);
                    let mut inner = lock_ignore_poison(&session.inner);
                    if inner.generation != generation || inner.engine.is_none() {
                        let rime = (!libjd).then(desktop::rime_api_lock);
                        if self.generation() != generation {
                            return Err("Rime generation changed".into());
                        }
                        if deployment_in_progress(&dirs.user) {
                            return Err("Rime deployment is busy".into());
                        }
                        ImeRuntimeSession::rebuild_engine(
                            &mut inner,
                            &dirs.user,
                            &session.pending,
                        )?;
                        drop(rime);
                        changed.push(session.clone());
                        worked = true;
                    }
                    drop(inner);
                    drop(barrier);
                }
                if !worked || libjd {
                    return Ok(generation != initial_generation || !changed.is_empty());
                }
                worker = acquire()?;
            }
        })();
        PROCESS_RIME
            .prewarm_scheduled
            .store(false, Ordering::Release);
        drop(pass);
        for session in changed {
            let callback = lock_ignore_poison(&session.pending).state_callback.clone();
            if let Some(callback) = callback {
                callback();
            }
        }
        result
    }

    pub fn reload(&self) -> Result<(), String> {
        let _build = PROCESS_RIME
            .build
            .acquire()
            .ok_or("Rime engine build timed out")?;
        let dirs = self.data_dirs()?;
        if self.stop_if_disabled(&dirs)? {
            return Ok(());
        }
        if self.activate_libjd(&dirs, true)? {
            return Ok(());
        }
        if deployment_in_progress(&dirs.user)
            && !deployment_state::failed_deployment_owned_by_process(&dirs.user)
        {
            return Err("Rime deployment is busy".into());
        }
        runtime_log::init_for_engine(&dirs.user);
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let mut initialized = lock_ignore_poison(&PROCESS_RIME.initialized);

        let barrier = write_ignore_poison(&PROCESS_RIME.reload_barrier);
        if deployment_in_progress(&dirs.user)
            && !deployment_state::failed_deployment_owned_by_process(&dirs.user)
        {
            return Err("Rime deployment is busy".into());
        }
        PROCESS_RIME.drop_live_engines();
        if PROCESS_RIME.clear_libjd() {
            *initialized = None;
        }
        // Deploying while an old session keeps librime's config and dictionary
        // caches alive would rebuild the artifacts but keep serving the stale
        // ones, so the engine is torn down first.
        let result = (|| {
            if initialized.is_some() {
                desktop::reinitialize_rime(
                    dirs.user.to_string_lossy().into_owned(),
                    dirs.shared.clone(),
                )?;
            }
            deploy(
                dirs.user.to_string_lossy().into_owned(),
                dirs.shared.clone(),
            )?;
            desktop::reinitialize_rime(
                dirs.user.to_string_lossy().into_owned(),
                dirs.shared.clone(),
            )
        })();
        PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
        *initialized = result.is_ok().then(|| dirs.clone());
        let result = result.and_then(|()| self.apply_pending_switch_request(&dirs.user));
        drop(barrier);
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "reload",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                deployed = result.is_ok(),
                ok = result.is_ok()
            );
        }
        result
    }

    fn data_dirs(&self) -> Result<RimeDataDirs, String> {
        let user = self
            .0
            .user_data_dir
            .clone()
            .or_else(default_user_data_dir)
            .ok_or("cannot determine keytao data directory")?;
        let shared = self
            .0
            .shared_data_dir
            .clone()
            .unwrap_or_else(default_shared_data_dir);
        Ok(RimeDataDirs { user, shared })
    }

    /// Create a session after a worker initialized this runtime. UI callers
    /// wait for an in-flight engine build, or receive an error after 20 seconds.
    pub fn create_session(&self) -> Result<ImeRuntimeSession, String> {
        self.create_session_inner(false)
    }

    pub fn try_create_spare_session(&self) -> Result<ImeRuntimeSession, String> {
        self.create_session_inner(true)
    }

    fn create_session_inner(&self, spare: bool) -> Result<ImeRuntimeSession, String> {
        let dirs = self.data_dirs()?;
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let result = (|| {
            let _build = if spare {
                PROCESS_RIME
                    .build
                    .try_acquire_background()
                    .ok_or("Rime engine build is busy")?
            } else {
                PROCESS_RIME
                    .build
                    .acquire()
                    .ok_or("Rime engine build timed out")?
            };
            let disabled = if spare {
                if !engine_choice::is_enabled(&dirs.user) || deployment_in_progress(&dirs.user) {
                    return Err("Rime is disabled or deployment is busy".into());
                }
                false
            } else {
                self.stop_if_disabled(&dirs)?
            };
            // Pin the read barrier before releasing the directory check, so
            // teardown cannot race creation or block peers behind this session.
            let initialized = try_lock_ignore_poison(&PROCESS_RIME.initialized)
                .ok_or("librime initialization or reload is busy")?;
            let has_backend = initialized.as_ref() == Some(&dirs);
            // Frontends keep a session while the engine is off or ime-jd is waiting for a scheme.
            if !has_backend
                && !disabled
                && (spare || initialized.is_some() || !self.libjd_requested(&dirs.user))
            {
                return Err("librime is running for other data directories".into());
            }
            let barrier = try_read_ignore_poison(&PROCESS_RIME.reload_barrier)
                .ok_or("librime initialization or reload is busy")?;
            drop(initialized);
            let generation = PROCESS_RIME.generation.load(Ordering::SeqCst);
            let libjd = has_backend && PROCESS_RIME.using_libjd();
            let rime = if has_backend && !libjd {
                Some(desktop::try_rime_api_lock().ok_or("librime session is busy")?)
            } else {
                None
            };
            let mut english_mode = english_mode::EnglishModeController::default();
            let engine = if has_backend {
                let schema_root = PROCESS_RIME.schema_root(&dirs.user);
                let request = if self.0.ime_host && !libjd {
                    // Schema requests need the registered session's Lua reload barrier first.
                    let pending = schema_switch_request::pending_for_process(&schema_root)?;
                    if pending
                        .as_ref()
                        .is_some_and(|request| request.schema_id.is_some())
                    {
                        None
                    } else {
                        RimeBackend::prepare_switch_request(&dirs.user)?
                    }
                } else {
                    None
                };
                let engine = PROCESS_RIME.create_backend(&dirs.user)?;
                let mode = english_mode::read_english_mode(&dirs.user);
                let switch_key = english_mode::read_english_switch_key(&dirs.user);
                let switcher_hotkey = switcher_model::read_switcher_hotkey(&dirs.user);
                let schemas = engine.list_schemas();
                if self.0.ime_host {
                    engine.apply_reset_switch_request(&schema_root)?;
                }
                #[cfg(any(target_os = "android", target_os = "ios"))]
                {
                    // Mobile keyboards own Chinese/English state via their dedicated 中/英 key;
                    // ignore upstream desktop defaults like `ascii_mode: reset: 1`.
                    engine.apply_ascii_mode(false);
                }
                #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
                if self.0.ime_host {
                    let mut global = lock_ignore_poison(&PROCESS_RIME.global_input);
                    let global = global_input::GlobalInput::get(
                        &mut global,
                        engine.as_ref(),
                        &dirs.user,
                        &schema_root,
                    );
                    global.english_mode.configure_with_keys(
                        mode,
                        switch_key.clone(),
                        switcher_hotkey.clone(),
                        schemas.clone(),
                    );
                    global.apply(engine.as_ref(), &schema_root)?;
                }
                english_mode.configure_with_keys(mode, switch_key, switcher_hotkey, schemas);
                if request.is_some() {
                    PROCESS_RIME.apply_switch_request(
                        &dirs.user,
                        Some(engine.as_ref()),
                        request.as_ref(),
                    )?;
                }
                Some(engine)
            } else {
                None
            };
            let usable = engine
                .is_some()
                .then(|| deployment_state::engine_loaded(&dirs.user));
            let inner = Arc::new(Mutex::new(ImeRuntimeSessionInner {
                user_data_dir: dirs.user.clone(),
                ime_host: self.0.ime_host,
                #[cfg(windows)]
                libjd_server: self.0.libjd_server,
                engine,
                usable,
                generation,
                carried_ascii_mode: None,
                carried_english_mode: None,
                english_mode,
                #[cfg(any(target_os = "android", target_os = "ios"))]
                pending_schema_id: None,
                applied_input_version: 0,
                last_input_state: None,
            }));
            let mut pending = PendingRuntimeInput::default();
            pending.prediction.settings = PredictionSettings::read(&dirs.user);
            let session = ImeRuntimeSession {
                dirs,
                inner,
                policy: Arc::new(SessionInputPolicy::new(InputContextPolicy::default())),
                context_ascii_mode: Arc::new(AtomicU8::new(0)),
                pending: Arc::new(Mutex::new(pending)),
                prediction: self.0.prediction.clone(),
            };
            PROCESS_RIME.register(&session);
            drop(rime);
            drop(barrier);
            Ok(session)
        })();
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "create_session",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                ok = result.is_ok()
            );
        }
        result
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl Default for ImeRuntime {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
impl ImeRuntimeSession {
    pub fn state(&self) -> ImeState {
        self.with_package_menu(|menu| menu.state())
            .or_else(|| self.prediction_state())
            .or_else(|| {
                self.with_engine_access(false, false, |engine, policy, mode, _, _| {
                    let mut state = engine.state();
                    mode.apply_to_state(&mut state);
                    self.append_composing_prediction(engine, policy, &mut state);
                    state
                })
            })
            .unwrap_or_else(ImeState::empty)
    }

    fn prediction_state(&self) -> Option<ImeState> {
        lock_ignore_poison(&self.pending).prediction.overlay.clone()
    }

    fn append_composing_prediction(
        &self,
        engine: &dyn ImeBackend,
        policy: InputContextPolicy,
        state: &mut ImeState,
    ) {
        let mut pending = lock_ignore_poison(&self.pending);
        if let Some(overlay) = &pending.prediction.composing {
            if let Some(candidates) = overlay.candidates_for(state).filter(|_| {
                policy.allows_ai_prediction()
                    && engine.raw_input().as_deref() == Some(overlay.input.as_str())
            }) {
                overlay.append_to(state, candidates);
                return;
            }
            pending.prediction.composing = None;
        }
        if !policy.allows_ai_prediction() {
            return;
        }
        match &pending.prediction.loading {
            Some(prediction::LoadingState::Composing(input))
                if state.can_request_composing()
                    && engine.raw_input().as_deref() == Some(input.as_str()) =>
            {
                state.prediction_loading = true;
            }
            Some(prediction::LoadingState::PostCommit)
                if state.preedit.is_empty() && state.candidates.is_empty() =>
            {
                state.prediction_loading = true;
                state.is_last_page = true;
                state.page = 0;
            }
            _ => {}
        }
    }

    fn observe<T>(
        &self,
        action: impl FnOnce(&mut PredictionCommits) -> T,
        state: impl FnOnce(&T) -> Option<&ImeState>,
    ) -> T {
        self.observe_input(None, action, state)
    }

    fn observe_input<T>(
        &self,
        key_presses: Option<usize>,
        action: impl FnOnce(&mut PredictionCommits) -> T,
        state: impl FnOnce(&T) -> Option<&ImeState>,
    ) -> T {
        let (generation, overlapping, composing, navigated_native_candidates) = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            let now = Instant::now();
            for _ in 0..key_presses.unwrap_or(0).min(4) {
                context.record_input(now);
            }
            // Releases can arrive in a separate batch after native candidate navigation.
            let navigated_native_candidates =
                std::mem::take(&mut context.navigated_native_candidates) && key_presses == Some(0);
            self.prediction.cancel_queued(&self.pending);
            context.active_entries += 1;
            let composing = context.composing.take();
            (
                context.advance(),
                context.active_entries > 1,
                composing,
                navigated_native_candidates,
            )
        };
        let _entry = PredictionEntry(&self.pending);
        let mut commits = PredictionCommits {
            composing: composing.map(|overlay| (generation, overlay)),
            navigated_native_candidates,
            ..PredictionCommits::default()
        };
        let result = action(&mut commits);
        let Some(state) = state(&result) else {
            return result;
        };
        let mut pending = lock_ignore_poison(&self.pending);
        let context = &mut pending.prediction;
        if context.generation != generation {
            return result;
        }
        let policy = self.input_policy();
        let mut metrics = commits.metrics;
        let committed_non_empty = state
            .committed
            .as_deref()
            .is_some_and(|text| !text.trim().is_empty());
        if policy.allows_ai_prediction() && committed_non_empty && !commits.ai_commit_recorded
        {
            metrics.word_commits = metrics.word_commits.saturating_add(1);
            if commits.had_space_press {
                metrics.space_word_commits = metrics.space_word_commits.saturating_add(1);
            } else if commits.had_tab_press {
                metrics.tab_word_commits = metrics.tab_word_commits.saturating_add(1);
            }
        }
        if !policy.allows_ai_prediction() || !context.settings.enabled {
            drop(pending);
            if !metrics.is_empty() {
                self.prediction.record_metrics(metrics);
            }
            return result;
        }
        let skip_composing_request = commits.skip_composing_request;
        if skip_composing_request {
            context.composing = commits.composing.take().map(|(_, overlay)| overlay);
        }
        if commits.edited_at.is_some() {
            context.clear();
        }
        let idle = state.preedit.is_empty() && state.candidates.is_empty();
        if !idle && !state.prediction {
            context.armed = None;
        }
        let space = commits.space;
        let navigated = commits.navigated_native_candidates;
        let has_provider = self.prediction.has_provider();
        let recorded = has_provider
            && state
                .committed
                .as_deref()
                .is_some_and(|text| commits.record(context, text));
        if recorded && key_presses.unwrap_or(0) == 0 {
            context.record_input(Instant::now());
        }
        // An earlier entry may reach the engine after this entry's snapshot.
        if overlapping {
            context.armed = None;
        } else if !skip_composing_request
            && context.settings.composing
            && has_provider
            && state.can_request_composing()
        {
            let generation = context.generation;
            context.navigated_native_candidates = navigated;
            drop(pending);
            self.request_composing_prediction(generation, navigated);
            if !metrics.is_empty() {
                self.prediction.record_metrics(metrics);
            }
            return result;
        } else if idle && space {
            self.prediction.request(&self.pending, context, state, 0);
        } else if idle && recorded {
            match context.settings.trigger {
                PredictionTrigger::Auto => {
                    self.prediction.request(
                        &self.pending,
                        context,
                        state,
                        context.delay_ms(prediction::RequestKind::PostCommit),
                    );
                }
                PredictionTrigger::Space => {
                    let mut state = state.clone();
                    state.committed = None;
                    state.delete_before = 0;
                    state.replace_original = None;
                    state.switch_hint = None;
                    context.armed = Some(state);
                }
            }
        }
        drop(pending);
        if !metrics.is_empty() {
            self.prediction.record_metrics(metrics);
        }
        result
    }

    fn request_composing_prediction(&self, generation: u64, navigated: bool) {
        let request = self
            .with_engine_access_mode(false, false, false, |engine, policy, _, _, _| {
                if !policy.allows_ai_prediction() {
                    return None;
                }
                let state = engine.state();
                if !state.can_request_composing() {
                    return None;
                }
                if PROCESS_RIME.using_libjd()
                    && !(state.candidates.is_empty()
                        && prediction::is_inline_english_composing(&state.preedit))
                {
                    return None;
                }
                let input = engine.raw_input()?;
                if !navigated && input.chars().count() < 2 {
                    return None;
                }
                let snapshot = state.composing_snapshot(input)?;
                Some((state, snapshot))
            })
            .flatten();
        if let Some((state, snapshot)) = request {
            let pending = lock_ignore_poison(&self.pending);
            let context = &pending.prediction;
            if context.generation == generation {
                let kind = if navigated {
                    prediction::RequestKind::CandidateNavigation
                } else {
                    prediction::RequestKind::Composing
                };
                self.prediction
                    .request_composing(&self.pending, context, state, snapshot, kind);
            }
        }
    }

    fn dismiss_prediction(&self) -> Option<ImeState> {
        let mut pending = lock_ignore_poison(&self.pending);
        pending.prediction.armed = None;
        pending
            .prediction
            .overlay
            .take()
            .map(Self::without_prediction)
    }

    fn without_prediction(mut state: ImeState) -> ImeState {
        state.prediction = false;
        state.prediction_loading = false;
        state.cloud_focused = false;
        state.candidates.clear();
        state.highlighted_candidate_index = 0;
        state.page_size = 0;
        state.select_keys = None;
        state
    }

    fn is_prediction_edit_key(sym: u32) -> bool {
        use key_policy::*;
        matches!(sym, XK_BACK_SPACE | XK_DELETE | XK_HOME..=XK_END)
    }

    /// Apply empty-composition bypass and invalidate predictions when the host
    /// owns the key. Use this at the point of forwarding the key to the host.
    pub fn should_bypass_key(&self, sym: u32, mods: u32) -> bool {
        if !key_policy::should_bypass_empty_composition(sym, mods, &self.state()) {
            return false;
        }
        let callback = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            if context.overlay.is_some()
                || (sym == key_policy::XK_SPACE && mods == 0 && context.armed.is_some())
            {
                return false;
            }
            let pressed = mods & RIME_RELEASE_MASK == 0;
            let had_loading = context.loading.is_some();
            if pressed {
                self.prediction.cancel_queued(&self.pending);
                context.record_input(Instant::now());
                context.navigated_native_candidates = false;
            }
            if pressed && Self::is_prediction_edit_key(sym) {
                context.clear();
            } else {
                if pressed {
                    context.armed = None;
                }
                context.advance();
            }
            (had_loading && context.loading.is_none())
                .then(|| pending.state_callback.clone())
                .flatten()
        };
        if let Some(callback) = callback {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| callback()));
        }
        true
    }

    fn with_package_menu<T>(&self, action: impl FnOnce(&mut switcher_model::Menu) -> T) -> Option<T> {
        let mut pending = lock_ignore_poison(&self.pending);
        if pending.package_menu.is_some()
            && self.input_policy().composing
            && engine_choice::is_enabled(&self.dirs.user)
        {
            pending.package_menu.as_mut().map(action)
        } else {
            pending.package_menu = None;
            None
        }
    }

    fn close_package_menu(&self) {
        lock_ignore_poison(&self.pending).package_menu = None;
    }

    fn decide_package_menu(
        &self,
        decide: impl FnOnce(&mut switcher_model::Menu) -> switcher_model::Decision,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> Option<KeyProcessResult> {
        let decision = {
            let mut pending = lock_ignore_poison(&self.pending);
            pending.package_menu.as_ref()?;
            if !self.input_policy().composing || !engine_choice::is_enabled(&self.dirs.user) {
                pending.package_menu = None;
                return None;
            }
            let decision = decide(pending.package_menu.as_mut()?);
            if decision != switcher_model::Decision::Stay {
                pending.package_menu = None;
            }
            decision
        };
        self.apply_package_decision(decision, raw_commit)
    }

    pub fn should_forward_consumed_shortcut(&self, key: u32, mask: u32) -> bool {
        let is_active_switcher = try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
            inner.engine.as_ref().is_some_and(|engine| {
                inner
                    .english_mode
                    .switcher_hotkey
                    .effective_hotkeys(engine.switcher_hotkeys())
                    .iter()
                    .any(|hotkey| hotkey.matches_switcher(key, mask))
            })
        });
        key_policy::should_forward_consumed_shortcut(key, mask)
            && !(is_active_switcher
                && engine_choice::is_enabled(&self.dirs.user)
                && !RuntimeDirs::needs_migration(&self.dirs.user))
    }

    fn has_package_hotkey(&self, keys: &[(u32, u32)]) -> bool {
        let stale = try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
            inner.ime_host
                && (inner.engine.is_none()
                    || inner.generation != PROCESS_RIME.generation.load(Ordering::SeqCst))
        });
        if stale && engine_choice::is_enabled(&self.dirs.user) {
            let _ = self.with_engine(|_| ());
        }
        try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
            inner.ime_host
                && keys.iter().any(|&(key, mask)| {
                    (key == switcher_model::OPEN_PACKAGE_MENU && rime_modifier_mask(mask) == 0)
                        || inner.engine.as_ref().is_some_and(|engine| {
                            inner
                                .english_mode
                                .switcher_hotkey
                                .effective_hotkeys(engine.switcher_hotkeys())
                                .iter()
                                .any(|hotkey| hotkey.matches_switcher(key, mask))
                        })
                })
        }) && engine_choice::is_enabled(&self.dirs.user)
    }

    /// Called on the prewarm or prediction worker, without engine locks. Frontends can post
    /// their existing reload notification to refresh candidates on the UI thread.
    pub fn set_state_callback(&self, callback: Option<Arc<dyn Fn() + Send + Sync>>) {
        lock_ignore_poison(&self.pending).state_callback = callback;
    }

    /// Inspect candidates without waiting for or rebuilding a busy engine.
    pub fn peek_state(&self) -> ImeState {
        if let Some(state) = self.with_package_menu(|menu| menu.state()) {
            return state;
        }
        if let Some(state) = self.prediction_state() {
            return state;
        }
        let state =
            self.with_engine_access_mode(false, false, false, |engine, policy, mode, _, _| {
                let mut state = engine.state();
                mode.apply_to_state(&mut state);
                self.append_composing_prediction(engine, policy, &mut state);
                state
            });
        if state.is_none() && self.runtime_can_resume() {
            self.schedule_prewarm();
        }
        state.unwrap_or_else(ImeState::empty)
    }

    pub fn process_key_result(&self, keycode: u32, mask: u32) -> Option<KeyProcessResult> {
        self.process_keys_result(&[(keycode, mask)])
    }

    /// Process one client batch under a single runtime/session access.
    pub fn process_keys_result(&self, keys: &[(u32, u32)]) -> Option<KeyProcessResult> {
        let key_presses = keys
            .iter()
            .filter(|(_, mask)| mask & RIME_RELEASE_MASK == 0)
            .count();
        self.observe_input(
            (!keys.is_empty()).then_some(key_presses),
            |commits| {
                if keys.is_empty() {
                    None
                } else if !self.input_policy().composing {
                    Some(KeyProcessResult {
                        state: ImeState::empty(),
                        accepted: false,
                    })
                } else {
                    self.process_prediction_keys(keys, commits)
                }
            },
            |result| result.as_ref().map(|result| &result.state),
        )
    }

    fn process_prediction_keys(
        &self,
        keys: &[(u32, u32)],
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        for &(key, mask) in keys {
            if mask & RIME_RELEASE_MASK == 0 && (mask & !RIME_RELEASE_MASK) == 0 {
                if key == key_policy::XK_SPACE {
                    commits.had_space_press = true;
                } else if key == key_policy::XK_TAB {
                    commits.had_tab_press = true;
                }
            }
        }
        let composing_visible = commits.composing.is_some();
        let intercept = {
            let mut pending = lock_ignore_poison(&self.pending);
            let context = &mut pending.prediction;
            // Only the first press can use the previous commit's Space trigger.
            let first_press = context.armed.as_ref().and_then(|_| {
                keys.iter()
                    .copied()
                    .find(|(_, mask)| mask & RIME_RELEASE_MASK == 0)
            });
            let armed_space = first_press == Some((key_policy::XK_SPACE, 0));
            if first_press.is_some() && !armed_space {
                context.armed = None;
            }
            context.overlay.is_some() || armed_space
        };
        if !intercept && !composing_visible {
            return self.process_keys_now(keys, commits);
        }
        if let [(key, mask)] = keys {
            return self
                .process_composing_cloud_key(*key, *mask, commits)
                .or_else(|| self.process_prediction_key(*key, *mask, commits))
                .or_else(|| self.process_keys_now(keys, commits));
        }
        key_batch::process_keys(keys, |key, mask| {
            if mask & RIME_RELEASE_MASK == 0 {
                commits.space = false;
            }
            if let Some(result) = self
                .process_composing_cloud_key(key, mask, commits)
                .or_else(|| self.process_prediction_key(key, mask, commits))
            {
                commits.step(&result.state, None);
                return result;
            }
            let result = self
                .process_keys_now(&[(key, mask)], commits)
                .unwrap_or_else(|| KeyProcessResult {
                    state: self.peek_state(),
                    accepted: false,
                });
            if commits.edited_at.is_some()
                || !result.state.preedit.is_empty()
                || !result.state.candidates.is_empty()
            {
                lock_ignore_poison(&self.pending).prediction.armed = None;
            }
            result
        })
    }

    fn process_composing_cloud_key(
        &self,
        key: u32,
        mask: u32,
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        use key_policy::*;
        let release = mask == RIME_RELEASE_MASK;
        if !release {
            commits.skip_composing_request = false;
            commits.navigated_native_candidates = false;
        }
        let (generation, mut overlay) = commits.composing.take()?;
        let start = overlay.state.cloud_start?;
        let focused = overlay.state.cloud_focused;
        let highlighted = overlay.state.highlighted_candidate_index;
        let count = overlay.state.candidates.len();
        let digit_key = (0x31..=0x39).contains(&key);
        let digit = (mask == 0 && digit_key).then(|| (key - 0x31) as usize);
        let has_first_correction = overlay
            .state
            .candidates
            .get(start)
            .and_then(|candidate| candidate.replace.as_deref())
            .is_some();
        let cloud_index = digit
            .map(|index| if focused { start + index } else { index })
            .filter(|index| (start..count).contains(index))
            .or_else(|| {
                (mask == 0 && (start == 0 || has_first_correction) && key == XK_TAB)
                    .then_some(if focused { highlighted } else { start })
            })
            .or_else(|| {
                (mask == 0 && focused && (key == XK_SPACE || is_enter_key(key)))
                    .then_some(highlighted)
            });
        if let Some(index) = cloud_index {
            let source = if mask == 0 && key == XK_TAB {
                AiAcceptSource::Tab
            } else if mask == 0 && key == XK_SPACE {
                AiAcceptSource::Space
            } else {
                AiAcceptSource::Other
            };
            commits.composing = Some((generation, overlay));
            return self
                .select_composing_prediction(index, source, commits)
                .map(|state| KeyProcessResult {
                    state,
                    accepted: true,
                });
        }

        let keep_focus = focused && digit_key && (mask == 0 || release);
        let navigation = matches!(key, XK_TAB | XK_LEFT | XK_RIGHT | XK_UP | XK_DOWN);
        let dismiss = focused && key == XK_ESCAPE;
        let native_digit = digit.filter(|index| !focused && *index < start);
        if !(keep_focus
            || navigation && (mask == 0 || release)
            || mask == 0 && (dismiss || native_digit.is_some()))
        {
            return None;
        }
        let state = self
            .with_engine_and_mode(|engine, policy, mode, _, _| {
                let mut state = engine.state();
                let pending = lock_ignore_poison(&self.pending);
                if pending.prediction.generation != generation
                    || !policy.allows_ai_prediction()
                    || engine.raw_input().as_deref() != Some(overlay.input.as_str())
                    || overlay.candidates_for(&state).is_none()
                {
                    return None;
                }

                if !release {
                    match key {
                        XK_TAB => {
                            overlay.state.cloud_focused = !focused;
                            overlay.state.highlighted_candidate_index = start;
                        }
                        XK_LEFT | XK_RIGHT | XK_UP | XK_DOWN if start == 0 => {
                            overlay.state.cloud_focused = true;
                            overlay.state.highlighted_candidate_index = if !focused {
                                0
                            } else if matches!(key, XK_RIGHT | XK_DOWN) {
                                (highlighted + 1) % count
                            } else {
                                (highlighted + count - 1) % count
                            };
                        }
                        XK_UP if !focused => {
                            overlay.state.cloud_focused = true;
                            overlay.state.highlighted_candidate_index = start;
                        }
                        XK_DOWN if focused => {
                            overlay.state.cloud_focused = false;
                        }
                        XK_LEFT | XK_RIGHT | XK_UP if focused => {
                            let len = count - start;
                            let step = if key == XK_RIGHT { 1 } else { len - 1 };
                            overlay.state.highlighted_candidate_index =
                                start + (highlighted - start + step) % len;
                        }
                        XK_LEFT | XK_RIGHT | XK_DOWN => {
                            let step = if key == XK_LEFT { start - 1 } else { 1 };
                            let index = (state.highlighted_candidate_index + step) % start;
                            drop(pending);
                            let previous = state.highlighted_candidate_index;
                            state = engine.highlight_candidate_on_page(index);
                            commits.navigated_native_candidates =
                                state.highlighted_candidate_index != previous;
                            mode.apply_to_state(&mut state);
                            return Some(state);
                        }
                        XK_ESCAPE if focused => {
                            commits.skip_composing_request = true;
                            mode.apply_to_state(&mut state);
                            return Some(state);
                        }
                        _ if keep_focus => {}
                        _ => {
                            drop(pending);
                            state = engine.select_candidate_on_page(native_digit?);
                            mode.apply_to_state(&mut state);
                            return Some(state);
                        }
                    }
                }
                mode.apply_to_state(&mut state);
                overlay.append_to(&mut state, &overlay.state.candidates[start..]);
                commits.skip_composing_request = true;
                commits.composing = Some((generation, overlay));
                Some(state)
            })
            .flatten()?;
        Some(KeyProcessResult {
            state,
            accepted: !release,
        })
    }

    fn process_prediction_key(
        &self,
        key: u32,
        mask: u32,
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        use key_policy::*;
        let mut pending = lock_ignore_poison(&self.pending);
        let context = &mut pending.prediction;
        let mut state = if let Some(state) = context.overlay.take() {
            state
        } else if key == XK_SPACE && mask == 0 && self.prediction.has_provider() {
            let state = context.armed.take()?;
            commits.space = true;
            return Some(KeyProcessResult {
                state,
                accepted: true,
            });
        } else {
            return None;
        };
        if cfg!(target_os = "android")
            && key != XK_ESCAPE
            && !(matches!(key, XK_TAB | 0x31) && state.candidates[0].replace.is_some())
        {
            return None;
        }
        let arrow = match (key, CandidateArrowAction::from_keycode(key)) {
            (XK_UP | XK_LEFT, _)
            | (
                _,
                Some(CandidateArrowAction::PreviousCandidate | CandidateArrowAction::PreviousPage),
            ) => Some(false),
            (XK_DOWN | XK_RIGHT, _)
            | (_, Some(CandidateArrowAction::NextCandidate | CandidateArrowAction::NextPage)) => {
                Some(true)
            }
            _ => None,
        };
        if let Some(forward) = arrow.filter(|_| mask & !RIME_RELEASE_MASK == 0) {
            if mask == 0 {
                let count = state.candidates.len();
                let index = state.highlighted_candidate_index;
                state.highlighted_candidate_index =
                    (index + if forward { 1 } else { count - 1 }) % count;
            }
            context.overlay = Some(state.clone());
        } else if mask == 0 {
            let (index, source) = match key {
                XK_TAB => (state.highlighted_candidate_index, AiAcceptSource::Tab),
                0x31..=0x39 => ((key - 0x31) as usize, AiAcceptSource::Other),
                XK_ESCAPE => {
                    return Some(KeyProcessResult {
                        state: Self::without_prediction(state),
                        accepted: true,
                    });
                }
                _ => return None,
            };
            let is_correction = state
                .candidates
                .get(index)
                .and_then(|c| c.replace.as_deref())
                .is_some();
            state = Self::commit_prediction(context, state, index)?;
            if state.committed.is_some() {
                commits.record_ai_accept(source, is_correction);
            }
        } else {
            return None;
        }
        Some(KeyProcessResult {
            state,
            accepted: true,
        })
    }

    fn runtime_can_resume(&self) -> bool {
        try_lock_ignore_poison(&PROCESS_RIME.initialized)
            .map(|initialized| initialized.as_ref() == Some(&self.dirs))
            .unwrap_or(true)
            || PROCESS_RIME.prewarm_scheduled.load(Ordering::Acquire)
    }

    fn schedule_prewarm(&self) {
        if self.lua_reload_deferred() {
            return;
        }
        if PROCESS_RIME.prewarm_scheduled.swap(true, Ordering::AcqRel) {
            return;
        }
        let focused = self.clone();
        std::thread::spawn(move || {
            #[cfg(target_os = "macos")]
            {
                extern "C" {
                    fn pthread_set_qos_class_self_np(class: u32, priority: i32) -> i32;
                }
                const QOS_CLASS_UTILITY: u32 = 0x11;
                unsafe { pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0) };
            }
            let runtime =
                ImeRuntime::with_dirs(focused.dirs.user.clone(), focused.dirs.shared.clone());
            if let Err(error) = runtime.prewarm(Some(&focused)) {
                crate::rt_log!(Level::Info, "error", "prewarm", msg = error);
            }
        });
    }

    fn process_keys_now(
        &self,
        keys: &[(u32, u32)],
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        if self.with_package_menu(|_| ()).is_none() && !self.has_package_hotkey(keys) {
            return self.process_native_keys(keys, commits);
        }
        if RuntimeDirs::needs_migration(&self.dirs.user) {
            self.close_package_menu();
            if keys.iter().all(|&(key, _)| key != switcher_model::OPEN_PACKAGE_MENU) {
                return self.process_native_keys(keys, commits);
            }
        }
        key_batch::process_keys(keys, |key, mask| {
            let mut raw = None;
            if let Some(result) = self.process_package_key(key, mask, &mut raw) {
                commits.step(&result.state, raw);
                return result;
            }
            self.process_native_keys(&[(key, mask)], commits)
                .unwrap_or_else(|| KeyProcessResult { state: self.peek_state(), accepted: false })
        })
    }

    fn process_package_key(
        &self,
        key: u32,
        mask: u32,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> Option<KeyProcessResult> {
        if let Some(result) = self.decide_package_menu(|menu| menu.key(key, mask), raw_commit) {
            return Some(result);
        }
        if self.has_package_hotkey(&[(key, mask)]) {
            let libjd_active = PROCESS_RIME.using_libjd();
            let opened = self.with_engine_and_mode(|engine, policy, mode, _, _| {
                let mut state = engine.state();
                if !policy.composing || state.schema_id == ".default" {
                    return None;
                }
                mode.apply_to_state(&mut state);
                let active_schemas = engine.list_schemas();
                let active_switches = engine.active_switches();
                let menu = switcher_model::Menu::load(
                    &self.dirs.user,
                    Path::new(&self.dirs.shared),
                    state,
                    active_schemas,
                    active_switches,
                    libjd_active,
                )?;
                let state = menu.state();
                lock_ignore_poison(&self.pending).package_menu = Some(menu);
                Some(KeyProcessResult {
                    state,
                    accepted: true,
                })
            });
            if let Some(result) = opened.flatten() {
                return Some(result);
            }
        }
        (key == switcher_model::OPEN_PACKAGE_MENU)
            .then(|| KeyProcessResult { state: self.peek_state(), accepted: false })
    }

    fn apply_package_decision(
        &self,
        decision: switcher_model::Decision,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> Option<KeyProcessResult> {
        use switcher_model::Decision;
        match decision {
            Decision::Pass => return None,
            Decision::SelectActiveSchema(schema_id) => {
                let committed = self
                    .with_engine_and_policy(|engine, policy| {
                        if !policy.composing || !engine.is_composing() {
                            return None;
                        }
                        let raw = engine.raw_input().filter(|raw| !raw.is_empty());
                        let committed = engine.commit_composition().committed;
                        if committed.is_none() {
                            *raw_commit = raw.as_ref().map(|raw| 0..raw.len());
                        }
                        committed.or(raw)
                    })
                    .flatten();
                let mut state = match self.select_schema_now(&schema_id) {
                    Ok(state) => state,
                    Err(error) => {
                        crate::rt_log!(Level::Info, "error", "schema_switch", msg = error);
                        self.state()
                    }
                };
                if let Some(mut text) = committed {
                    if let Some(next) = state.committed.take() {
                        text.push_str(&next);
                    }
                    state.committed = Some(text);
                }
                return Some(KeyProcessResult {
                    state,
                    accepted: true,
                });
            }
            Decision::SwitchPackage {
                package_key,
                schema_id,
            } => {
                let mut result =
                    self.switch_package_selection(&package_key, schema_id.as_deref(), raw_commit);
                // Once the desktop menu handles a key, even a rejected switch consumes it.
                result.accepted = true;
                return Some(result);
            }
            Decision::ToggleSwitch {
                name,
                options,
                next_value,
            } => {
                let state = if options.is_empty() {
                    let enabled = next_value != 0;
                    let state = if name == "ascii_mode" {
                        self.with_mode_change(|engine| engine.set_ascii_mode(enabled))
                    } else {
                        self.with_mode_change(|engine| engine.set_option(&name, enabled))
                    };
                    self.with_engine(|engine| {
                        engine.persist_switch_options(&[(name.clone(), enabled)]);
                    });
                    state
                } else {
                    let pairs: Vec<_> = options
                        .iter()
                        .enumerate()
                        .map(|(index, opt)| (opt.clone(), index == next_value))
                        .collect();
                    let mut last = None;
                    for (opt, enabled) in &pairs {
                        last = self.with_mode_change(|engine| engine.set_option(opt, *enabled));
                    }
                    self.with_engine(|engine| {
                        engine.persist_switch_options(&pairs);
                    });
                    last
                };
                return Some(KeyProcessResult {
                    state: state.unwrap_or_else(|| self.state()),
                    accepted: true,
                });
            }
            Decision::Close | Decision::Stay => {}
        }
        Some(KeyProcessResult { state: self.state(), accepted: true })
    }

    fn switch_package_selection(
        &self,
        package_key: &str,
        schema_id: Option<&str>,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> KeyProcessResult {
        let runtime = ImeRuntime::with_dirs(&self.dirs.user, &self.dirs.shared).with_ime_host();
        #[cfg(windows)]
        let runtime = if lock_ignore_poison(&self.inner).libjd_server {
            runtime.with_libjd_server()
        } else {
            runtime
        };
        let mut committed = None;
        let switched = runtime.switch_package_from_ime(package_key, schema_id, || {
            committed = self
                .with_engine_and_policy(|engine, policy| {
                    if !policy.composing {
                        return None;
                    }
                    let raw = engine.raw_input().filter(|raw| !raw.is_empty());
                    let committed = engine.commit_composition().committed;
                    if committed.is_none() {
                        *raw_commit = raw.as_ref().map(|raw| 0..raw.len());
                    }
                    committed.or(raw)
                })
                .flatten();
        });
        let accepted = switched.is_ok();
        let mut state = match switched {
            Ok(()) => match schema_id {
                Some(id)
                    if !PROCESS_RIME.using_libjd()
                        && self.current_schema().as_ref().map(|s| s.id.as_str()) != Some(id) =>
                {
                    self.select_schema_now(id).unwrap_or_else(|_| self.state())
                }
                _ => self.state(),
            },
            Err(error) => {
                crate::rt_log!(Level::Info, "error", "package_switch", msg = error);
                self.state()
            }
        };
        if let Some(mut text) = committed {
            if let Some(native) = state.committed.take() {
                text.push_str(&native);
            }
            state.committed = Some(text);
        }
        KeyProcessResult { state, accepted }
    }

    fn process_native_keys(
        &self,
        keys: &[(u32, u32)],
        commits: &mut PredictionCommits,
    ) -> Option<KeyProcessResult> {
        // Reading the policy and handling the key happen in one critical
        // section: a context that turns sensitive between the two would
        // otherwise still hand this key to librime.
        let caps = keys
            .iter()
            .any(|&(keycode, mask)| keycode == 0xffe5 && mask & RIME_RELEASE_MASK == 0);
        if caps {
            // Physical Caps Lock supersedes a host's context-only language override.
            self.context_ascii_mode.store(0, Ordering::Release);
        }
        self.with_engine_access_mode(!caps, caps, true, |engine, _, mode, ime_host, input| {
            key_batch::process_keys(keys, |keycode, mask| {
                use key_policy::{CandidateArrowAction, XK_DOWN, XK_LEFT, XK_RIGHT};
                let navigation = mask & !RIME_MOD_LOCK == 0
                    && (matches!(keycode, XK_LEFT | XK_RIGHT | XK_DOWN)
                        || matches!(
                            CandidateArrowAction::from_keycode(keycode),
                            Some(
                                CandidateArrowAction::PreviousCandidate
                                    | CandidateArrowAction::NextCandidate
                            )
                        ));
                let previous = navigation.then(|| engine.state());
                let mut raw = None;
                let result =
                    self.process_native_key(engine, mode, ime_host, input, keycode, mask, &mut raw);
                if mask & RIME_RELEASE_MASK == 0 {
                    commits.navigated_native_candidates = previous.is_some_and(|state| {
                        state.page == result.state.page
                            && state.highlighted_candidate_index
                                != result.state.highlighted_candidate_index
                    });
                }
                commits.step(&result.state, raw);
                if !result.accepted
                    && result.state.preedit.is_empty()
                    && result.state.candidates.is_empty()
                    && mask & RIME_RELEASE_MASK == 0
                    && Self::is_prediction_edit_key(keycode)
                {
                    commits.edited_at = Some(commits.bytes);
                }
                result
            })
        })
        .flatten()
    }

    fn process_native_key(
        &self,
        engine: &dyn ImeBackend,
        mode: &mut english_mode::EnglishModeController,
        ime_host: bool,
        input: Option<&global_input::InputState>,
        keycode: u32,
        mask: u32,
        raw_commit: &mut Option<std::ops::Range<usize>>,
    ) -> KeyProcessResult {
        // TSF may pass an unshifted accept name from a declared binding.
        let (keycode, mask) =
            if cfg!(windows) && mask != 0 && engine.has_declared_shortcut(keycode, mask) {
                (keycode, mask)
            } else {
                key_policy::normalize_key_for_modifiers(keycode, mask)
            };
        let mask = rime_modifier_mask(mask) | (mask & RIME_MOD_LOCK);
        let (policy, clear_composition) = self.policy.take_for_engine();
        if clear_composition {
            engine.discard_composition();
        }
        if policy.composing {
            if cfg!(not(any(target_os = "android", target_os = "ios")))
                && !mode.switch_key.is_schema()
            {
                if let Some(mut intercepted) = self.intercept_custom_english_switch_key(
                    engine, mode, keycode, mask, ime_host, input,
                ) {
                    mode.apply_to_state(&mut intercepted.state);
                    return intercepted;
                }
            }
            if cfg!(not(any(target_os = "android", target_os = "ios")))
                && !mode.switcher_hotkey.is_schema()
                && engine
                    .switcher_hotkeys()
                    .iter()
                    .any(|hotkey| hotkey.matches_switcher(keycode, mask))
            {
                // Suppress librime's built-in `.default` switcher menu when the
                // user disabled or overrode the switcher hotkey in KeyTao settings
                // without redeploying `default.custom.yaml`.
                let mut state = engine.state();
                mode.apply_to_state(&mut state);
                return KeyProcessResult {
                    state,
                    accepted: false,
                };
            }
            let desktop_dictionary = cfg!(not(any(target_os = "android", target_os = "ios")))
                && mode.mode == english_mode::EnglishMode::Schema
                && keycode != 0xffe5;
            if desktop_dictionary
                && matches!(keycode, 0xffe1 | 0xffe2)
                && rime_modifier_mask(mask) & !(RIME_MOD_SHIFT | RIME_RELEASE_MASK) == 0
                && mode.is_english(engine)
                && mode
                    .chinese_schema()
                    .is_some_and(|schema| engine.shift_switch_disabled(schema, keycode))
            {
                return KeyProcessResult {
                    state: engine.state(),
                    accepted: false,
                };
            }
            if keycode == key_policy::XK_KP_DECIMAL && mask & !(RIME_MOD_LOCK | RIME_MOD_SHIFT) == 0
            {
                let current = engine.state();
                if current.preedit.is_empty() && current.candidates.is_empty() {
                    return KeyProcessResult {
                        state: current,
                        accepted: false,
                    };
                }
                let raw = engine.raw_input().filter(|raw| !raw.is_empty());
                let mut committed_state = engine.commit_composition();
                if committed_state.committed.is_none() {
                    *raw_commit = raw.as_ref().map(|raw| 0..raw.len());
                }
                let mut text = committed_state.committed.take().or(raw).unwrap_or_default();
                text.push('.');
                committed_state.committed = Some(text);
                mode.apply_to_state(&mut committed_state);
                return KeyProcessResult {
                    state: committed_state,
                    accepted: true,
                };
            }
            let before = engine.is_ascii_mode();
            let mut result = if mask & !RIME_MOD_LOCK == 0 {
                key_policy::CandidateArrowAction::from_keycode(keycode)
                    .map(|action| {
                        use key_policy::CandidateArrowAction::*;
                        let state = engine.state();
                        let Some(index) = key_policy::highlighted_candidate_index(&state) else {
                            return KeyProcessResult {
                                state,
                                accepted: false,
                            };
                        };
                        let state = match action {
                            PreviousCandidate if index > 0 => {
                                engine.highlight_candidate_on_page(index - 1)
                            }
                            NextCandidate if index + 1 < state.candidates.len() => {
                                engine.highlight_candidate_on_page(index + 1)
                            }
                            PreviousCandidate | NextCandidate
                                if (action == PreviousCandidate && state.page > 0)
                                    || (action == NextCandidate && !state.is_last_page) =>
                            {
                                let backward = action == PreviousCandidate;
                                let page = engine.change_page(backward);
                                let target = if backward {
                                    page.candidates.len().saturating_sub(1)
                                } else {
                                    0
                                };
                                // Native paging may preserve the page-local offset.
                                if page.page != state.page
                                    && page.committed.is_none()
                                    && !page.candidates.is_empty()
                                    && page.highlighted_candidate_index != target
                                {
                                    engine.highlight_candidate_on_page(target)
                                } else {
                                    page
                                }
                            }
                            PreviousPage if state.page > 0 => engine.change_page(true),
                            NextPage if !state.is_last_page => engine.change_page(false),
                            _ => state,
                        };
                        KeyProcessResult {
                            state,
                            accepted: true,
                        }
                    })
                    .unwrap_or_else(|| {
                        let (result, raw) = engine.process_key_result_with_raw(keycode, mask);
                        *raw_commit = raw;
                        result
                    })
            } else {
                let (result, raw) = engine.process_key_result_with_raw(keycode, mask);
                *raw_commit = raw;
                result
            };
            if before != result.state.ascii_mode {
                self.context_ascii_mode.store(0, Ordering::Release);
            }
            // Mobile keyboards already select schemas themselves. Desktop
            // ascii_composer toggles become dictionary-mode switches only
            // when the user explicitly selected the schema preference.
            if desktop_dictionary {
                if let Err(error) = mode.reconcile_ascii_toggle(engine, before, &mut result) {
                    crate::rt_log!(Level::Info, "error", "english_mode_switch", msg = error);
                }
            }
            if let Err(error) =
                self.apply_reset_switch_request(engine, ime_host, input, &mut result.state)
            {
                crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
            }
            mode.apply_to_state(&mut result.state);
            result
        } else {
            // A sensitive context never reaches librime: no composition, no
            // candidates and nothing for the user dictionary to learn.
            let mut state = engine.state();
            mode.apply_to_state(&mut state);
            KeyProcessResult {
                state,
                accepted: false,
            }
        }
    }

    fn trigger_custom_english_toggle(
        &self,
        engine: &dyn ImeBackend,
        mode: &mut english_mode::EnglishModeController,
        target_english: bool,
        accepted: bool,
        show_hint: bool,
        ime_host: bool,
        input: Option<&global_input::InputState>,
    ) -> KeyProcessResult {
        self.context_ascii_mode.store(0, Ordering::Release);
        let committed = if engine.is_composing() {
            engine.commit_composition().committed
        } else {
            None
        };
        let mut state = match mode.switch(engine, target_english) {
            Ok(state) => state,
            Err(error) => {
                crate::rt_log!(Level::Info, "error", "english_mode_switch", msg = error);
                engine.set_ascii_mode(target_english)
            }
        };
        if let Some(prefix) = committed {
            state.committed = Some(format!("{prefix}{}", state.committed.unwrap_or_default()));
        }
        if let Err(error) = self.apply_reset_switch_request(engine, ime_host, input, &mut state) {
            crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
        }
        if show_hint {
            state.switch_hint = Some(if state.is_english_mode() {
                "英".into()
            } else {
                "中".into()
            });
        }
        KeyProcessResult { state, accepted }
    }

    fn intercept_custom_english_switch_key(
        &self,
        engine: &dyn ImeBackend,
        mode: &mut english_mode::EnglishModeController,
        keycode: u32,
        mask: u32,
        ime_host: bool,
        input: Option<&global_input::InputState>,
    ) -> Option<KeyProcessResult> {
        let own_modifier = match keycode {
            0xffe1 | 0xffe2 => Some(RIME_MOD_SHIFT),
            0xffe3 | 0xffe4 => Some(RIME_MOD_CONTROL),
            0xffe9 | 0xffea => Some(RIME_MOD_ALT),
            _ => None,
        };
        if let Some(own_modifier) = own_modifier {
            let other = rime_modifier_mask(mask) & !(own_modifier | RIME_RELEASE_MASK);
            let mut pending = lock_ignore_poison(&self.pending);
            if mask & RIME_RELEASE_MASK == 0 {
                pending.armed_modifier_tap = (other == 0).then_some((keycode, Instant::now()));
                return Some(KeyProcessResult {
                    state: engine.state(),
                    accepted: false,
                });
            }
            let armed = pending.armed_modifier_tap.take();
            drop(pending);
            if other == 0
                && armed.is_some_and(|(key, started)| {
                    key == keycode && started.elapsed() < Duration::from_millis(500)
                })
                && mode.switch_key.matches_modifier_tap(keycode)
            {
                let target_english = !mode.is_english(engine);
                return Some(self.trigger_custom_english_toggle(
                    engine,
                    mode,
                    target_english,
                    true,
                    false,
                    ime_host,
                    input,
                ));
            }
            return Some(KeyProcessResult {
                state: engine.state(),
                accepted: false,
            });
        }

        if keycode == 0xffe5 {
            lock_ignore_poison(&self.pending).armed_modifier_tap = None;
            if mask & RIME_RELEASE_MASK == 0 && mode.switch_key.matches_caps_lock() {
                let target_english = mask & RIME_MOD_LOCK == 0;
                return Some(self.trigger_custom_english_toggle(
                    engine,
                    mode,
                    target_english,
                    false,
                    false,
                    ime_host,
                    input,
                ));
            }
            return Some(KeyProcessResult {
                state: engine.state(),
                accepted: false,
            });
        }

        if mask & RIME_RELEASE_MASK == 0 {
            lock_ignore_poison(&self.pending).armed_modifier_tap = None;
        }
        if mode.switch_key.matches_shortcut(keycode, mask) {
            let target_english = !mode.is_english(engine);
            return Some(self.trigger_custom_english_toggle(
                engine,
                mode,
                target_english,
                true,
                true,
                ime_host,
                input,
            ));
        }
        None
    }

    /// `Return` handling shared by every frontend, see [`RimeBackend::process_enter`].
    pub fn process_enter(&self) -> Option<KeyProcessResult> {
        self.observe(
            |commits| {
                self.dismiss_prediction();
                self.process_composing_cloud_key(key_policy::XK_RETURN, 0, commits)
                    .or_else(|| self.process_enter_now(commits))
            },
            |result| result.as_ref().map(|result| &result.state),
        )
    }

    fn process_enter_now(&self, commits: &mut PredictionCommits) -> Option<KeyProcessResult> {
        if !self.input_policy().composing {
            return Some(KeyProcessResult {
                state: ImeState::empty(),
                accepted: false,
            });
        }
        let mut raw = None;
        if let Some(result) = self.process_package_key(key_policy::XK_RETURN, 0, &mut raw) {
            commits.step(&result.state, raw);
            return Some(result);
        }
        self.with_engine_access_mode(
            true,
            false,
            true,
            |engine, policy, mode, ime_host, before| {
                let mut result = if policy.composing {
                    let (mut result, raw) = engine.process_enter_with_raw();
                    if let Err(error) =
                        self.apply_reset_switch_request(engine, ime_host, before, &mut result.state)
                    {
                        crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
                    }
                    commits.step(&result.state, raw);
                    result
                } else {
                    KeyProcessResult {
                        state: engine.state(),
                        accepted: false,
                    }
                };
                mode.apply_to_state(&mut result.state);
                result
            },
        )
    }

    /// What the current input context allows.
    pub fn input_policy(&self) -> InputContextPolicy {
        self.policy.current()
    }

    /// Declare what the current input context allows, e.g. on focus change.
    ///
    /// Turning composing off discards whatever was being composed, so the
    /// returned state is the one the frontend has to apply. A busy engine
    /// defers the discard, but records the policy immediately; later keys
    /// cannot pass the sensitive-context check using an older policy.
    ///
    /// The policy is recorded even when no engine can be built, otherwise a
    /// context that turned sensitive while librime was down would come back as
    /// a composing one.
    pub fn set_input_policy(&self, policy: InputContextPolicy) -> Option<ImeState> {
        {
            let mut pending = lock_ignore_poison(&self.pending);
            if self.input_policy() != policy {
                self.prediction.cancel_queued(&self.pending);
                pending.prediction.clear();
            }
            self.policy.set(policy);
        }
        if !policy.composing {
            self.close_package_menu();
        } else if let Some(state) = self
            .with_package_menu(|menu| menu.state())
            .or_else(|| self.prediction_state())
        {
            return Some(state);
        }
        self.with_engine_access_mode(false, false, false, |engine, policy, mode, _, _| {
            let mut state = if !policy.composing {
                engine.clear_composition()
            } else {
                engine.state()
            };
            mode.apply_to_state(&mut state);
            state
        })
    }

    fn select_prediction_with_kind(&self, index: usize) -> Option<(ImeState, bool)> {
        let mut pending = lock_ignore_poison(&self.pending);
        let state = pending.prediction.overlay.as_ref()?;
        let Some(candidate) = state.candidates.get(index) else {
            return Some((state.clone(), false));
        };
        let is_correction = candidate.replace.is_some();
        let state = pending.prediction.overlay.take()?;
        Self::commit_prediction(&mut pending.prediction, state, index)
            .map(|committed| (committed, is_correction))
    }

    fn commit_prediction(
        context: &mut prediction::Context,
        mut state: ImeState,
        index: usize,
    ) -> Option<ImeState> {
        if index >= state.candidates.len() {
            return None;
        }
        let candidate = state.candidates.swap_remove(index);
        let mut state = Self::without_prediction(state);
        if let (Some(count), Some(tail), Some(commit)) = (
            candidate.delete_chars,
            candidate.replace_tail,
            candidate.commit_text,
        ) {
            if context.remove_tail(&tail, count) {
                state.delete_before = count;
                state.replace_original = Some(tail);
                state.committed = Some(commit);
            }
        } else {
            state.committed = Some(candidate.text);
        }
        Some(state)
    }

    fn select_composing_prediction(
        &self,
        index: usize,
        source: AiAcceptSource,
        commits: &mut PredictionCommits,
    ) -> Option<ImeState> {
        let (generation, overlay) = commits.composing.take()?;
        let candidate = overlay.state.candidates.get(index)?;
        let is_correction = candidate.replace.is_some();
        let state = self
            .with_engine_and_mode(|engine, policy, mode, _, _| {
                let pending = lock_ignore_poison(&self.pending);
                if pending.prediction.generation != generation
                    || !policy.allows_ai_prediction()
                    || engine.raw_input().as_deref() != Some(overlay.input.as_str())
                    || overlay.candidates_for(&engine.state()).is_none()
                {
                    return None;
                }
                let commit = candidate
                    .commit_text
                    .as_deref()
                    .unwrap_or(&candidate.text)
                    .to_owned();
                let mut state = engine.clear_composition();
                state.committed = Some(commit);
                mode.apply_to_state(&mut state);
                Some(state)
            })
            .flatten()?;
        if state.committed.is_some() {
            commits.record_ai_accept(source, is_correction);
        }
        Some(state)
    }

    pub fn select_candidate_on_page(&self, index: usize) -> Option<ImeState> {
        self.observe(
            |commits| self.select_candidate(index, false, commits),
            Option::as_ref,
        )
    }

    pub fn select_candidate_global(&self, index: usize) -> Option<ImeState> {
        self.observe(
            |commits| self.select_candidate(index, true, commits),
            Option::as_ref,
        )
    }

    fn select_candidate(
        &self,
        index: usize,
        global: bool,
        commits: &mut PredictionCommits,
    ) -> Option<ImeState> {
        // iOS uses page indices for cloud chips and global indices for expanded native candidates.
        let select_cloud = !cfg!(target_os = "ios") || !global;
        if select_cloud && commits.composing_candidate(index).is_some() {
            commits.space = cfg!(target_os = "ios");
            return self.select_composing_prediction(index, AiAcceptSource::Other, commits);
        }
        if select_cloud {
            if let Some((state, is_correction)) = self.select_prediction_with_kind(index) {
                if state.committed.is_some() {
                    commits.record_ai_accept(AiAcceptSource::Other, is_correction);
                }
                commits.space = cfg!(target_os = "ios");
                return Some(state);
            }
        }
        let mut raw = None;
        if let Some(result) = self.decide_package_menu(
            |menu| {
                if global {
                    menu.select(index)
                } else {
                    menu.page_index(index)
                        .map_or(switcher_model::Decision::Stay, |index| menu.select(index))
                }
            },
            &mut raw,
        ) {
            commits.step(&result.state, raw);
            return Some(result.state);
        }
        self.with_engine_and_mode(|engine, _, _, ime_host, before| {
            let mut state = if global {
                engine.select_candidate_global(index)
            } else {
                engine.select_candidate_on_page(index)
            };
            if let Err(error) =
                self.apply_reset_switch_request(engine, ime_host, before, &mut state)
            {
                crate::rt_log!(Level::Info, "error", "schema_switch_reset", msg = error);
            }
            state
        })
    }

    /// Expanded panels use native global indices, which can overlap cloud page indices.
    #[cfg(target_os = "android")]
    pub fn select_native_candidate_global(&self, index: usize) -> Option<ImeState> {
        self.observe(
            |commits| {
                commits.composing = None;
                self.dismiss_prediction();
                self.select_candidate(index, true, commits)
            },
            Option::as_ref,
        )
    }

    /// A soft Space key can trigger an armed prediction before falling back to editor input.
    #[cfg(target_os = "android")]
    pub fn trigger_armed_prediction(&self) -> bool {
        let mut pending = lock_ignore_poison(&self.pending);
        let policy = self.input_policy();
        let context = &mut pending.prediction;
        if !policy.allows_ai_prediction() || !self.prediction.has_provider() {
            return false;
        }
        let Some(state) = context.armed.take() else {
            return false;
        };
        self.prediction.request(&self.pending, context, &state, 0);
        true
    }

    #[cfg(target_os = "android")]
    pub fn invalidate_prediction_context(&self) {
        let mut pending = lock_ignore_poison(&self.pending);
        self.prediction.cancel_queued(&self.pending);
        pending.prediction.clear();
    }

    pub fn highlight_candidate_on_page(&self, index: usize) -> Option<ImeState> {
        self.observe(
            |_| {
                {
                    let mut pending = lock_ignore_poison(&self.pending);
                    if let Some(state) = pending.prediction.overlay.as_mut() {
                        if index < state.candidates.len() {
                            state.highlighted_candidate_index = index;
                        }
                        return Some(state.clone());
                    }
                }
                self.with_package_menu(|menu| {
                    menu.highlight(index);
                    menu.state()
                })
                .or_else(|| self.with_engine(|engine| engine.highlight_candidate_on_page(index)))
            },
            Option::as_ref,
        )
    }

    pub fn candidate_is_user_phrase_on_page(&self, index: usize) -> Option<bool> {
        if self.with_package_menu(|_| ()).is_some() || self.prediction_state().is_some() {
            return Some(false);
        }
        self.with_engine(|engine| engine.candidate_is_user_phrase_on_page(index))
    }

    pub fn delete_candidate_on_page_result(&self, index: usize) -> Option<(ImeState, bool)> {
        self.observe(
            |_| {
                self.with_package_menu(|menu| menu.state())
                    .or_else(|| self.prediction_state())
                    .map(|state| (state, false))
                    .or_else(|| {
                        self.with_engine(|engine| engine.delete_candidate_on_page_result(index))
                    })
            },
            |result| result.as_ref().map(|(state, _)| state),
        )
    }

    /// Commit whatever is being composed; the path a frontend takes when the
    /// input context ends and the composition must not be lost.
    pub fn commit_composition(&self) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction()
                    .or_else(|| self.with_input_change(|engine| engine.commit_composition()))
            },
            Option::as_ref,
        )
    }

    /// Discard whatever is being composed; the path a frontend takes when the
    /// input context ends and the composition must not reach the client.
    pub fn clear_composition(&self) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction()
                    .or_else(|| self.with_input_change(|engine| engine.clear_composition()))
            },
            Option::as_ref,
        )
    }

    pub fn commit_raw_input(&self) -> Option<ImeState> {
        self.observe(
            |commits| {
                self.dismiss_prediction().or_else(|| {
                    self.with_input_change(|engine| {
                        let (state, raw) = engine.commit_raw_input_with_raw();
                        commits.step(&state, raw);
                        state
                    })
                })
            },
            Option::as_ref,
        )
    }

    pub fn raw_input(&self) -> Option<String> {
        self.with_engine(|engine| engine.raw_input()).flatten()
    }

    /// The package backing the live candidates can differ from the next package on disk.
    pub fn loaded_package_key(&self) -> Option<String> {
        self.with_engine(|_| Self::current_engine_package()).flatten()
    }

    fn current_engine_package() -> Option<String> {
        if let Some(jd) = lock_ignore_poison(&PROCESS_RIME.libjd).as_ref() {
            jd.package_key.clone()
        } else {
            desktop::loaded_runtime()?.active_package_key
        }
    }

    /// Capture a visible candidate and its origin together before opening its editor.
    pub fn candidate_word_action(&self, index: usize) -> Option<lua_action::LuaActionRequest> {
        self.capture_candidate_word_action(index, false)
    }

    /// Capture a row from an expanded candidate list, whose indices start on page zero.
    pub fn candidate_word_action_global(&self, index: usize) -> Option<lua_action::LuaActionRequest> {
        self.capture_candidate_word_action(index, true)
    }

    fn capture_candidate_word_action(&self, index: usize, global: bool) -> Option<lua_action::LuaActionRequest> {
        if self.with_package_menu(|_| ()).is_some() || self.prediction_state().is_some() {
            return None;
        }
        self.with_engine_access_mode(false, false, false, |engine, policy, _, _, _| {
            if !policy.allows_candidate_word_actions() {
                return None;
            }
            let state = engine.state();
            if state.ascii_mode || state.schema_id.is_empty() || state.is_package_switcher() {
                return None;
            }
            let page_index = if global {
                index.checked_sub(state.page.checked_mul(state.page_size)?)
            } else {
                Some(index)
            };
            let word = match page_index.and_then(|i| state.candidates.get(i)) {
                Some(candidate) => candidate.text.clone(),
                // The mobile expanded list requests the first 96 candidates.
                None if global && index < 96 => engine.all_candidates_limited(index + 1).into_iter().nth(index)?.text,
                None => return None,
            };
            let code = engine.raw_input()?;
            if code.trim().is_empty() || code.chars().any(char::is_control) || word.is_empty() {
                return None;
            }
            Some(lua_action::LuaActionRequest {
                action: "edit_code_order".into(),
                package_key: Self::current_engine_package(),
                schema: Some(state.schema_id),
                word: Some(word),
                code: Some(code),
            })
        }).flatten()
    }

    pub fn all_candidates_limited(&self, max_count: usize) -> Option<Vec<Candidate>> {
        if let Some(candidates) = self.with_package_menu(|menu| menu.candidates(max_count)) {
            return Some(candidates);
        }
        if let Some(mut state) = self.prediction_state() {
            state.candidates.truncate(max_count);
            return Some(state.candidates);
        }
        self.with_engine(|engine| engine.all_candidates_limited(max_count))
    }

    pub fn list_schemas(&self) -> Option<Vec<SchemaInfo>> {
        self.with_engine(|engine| engine.list_schemas())
    }

    pub fn list_switcher_packages(&self) -> Vec<switcher_model::Package> {
        if !self.can_use_mobile_package_switcher() {
            return Vec::new();
        }
        switcher_model::mobile_packages(
            &self.dirs.user,
            Path::new(&self.dirs.shared),
            PROCESS_RIME.using_libjd(),
        )
    }

    pub fn select_package_schema(
        &self,
        package_key: &str,
        schema_id: &str,
    ) -> Option<KeyProcessResult> {
        self.observe(
            |commits| {
                if schema_id.is_empty() || !self.can_use_mobile_package_switcher() {
                    return None;
                }
                self.dismiss_prediction();
                self.close_package_menu();
                let mut raw = None;
                let result = self.switch_package_selection(package_key, Some(schema_id), &mut raw);
                commits.step(&result.state, raw);
                Some(result)
            },
            |result| result.as_ref().map(|result| &result.state),
        )
    }

    fn can_use_mobile_package_switcher(&self) -> bool {
        self.policy.current().composing
            && try_lock_ignore_poison(&self.inner).is_some_and(|inner| inner.ime_host)
            && engine_choice::is_enabled(&self.dirs.user)
    }

    pub fn current_schema(&self) -> Option<SchemaInfo> {
        self.with_engine(|engine| engine.current_schema()).flatten()
    }

    pub fn schema_switches(&self) -> Option<Vec<SchemaSwitch>> {
        self.with_engine(|engine| engine.schema_switches())
    }

    pub fn select_schema(&self, schema_id: &str) -> Result<ImeState, String> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.select_schema_now(schema_id)
            },
            |result| result.as_ref().ok(),
        )
    }

    fn select_schema_now(&self, schema_id: &str) -> Result<ImeState, String> {
        self.close_package_menu();
        self.context_ascii_mode.store(0, Ordering::Release);
        self.with_engine_and_mode(|engine, _, mode, ime_host, before| {
            let mut state = match engine.select_schema(schema_id) {
                Ok(state) => state,
                Err(error) => {
                    if let Some(before) = before {
                        before.restore(engine, &PROCESS_RIME.schema_root(&self.dirs.user))?;
                    }
                    return Err(error);
                }
            };
            let schema_root = PROCESS_RIME.schema_root(&self.dirs.user);
            if schema_root != self.dirs.user {
                persist_selected_schema(&schema_root, schema_id)?;
                write_current_schema(&schema_root, schema_id)?;
            }
            self.apply_reset_switch_request(engine, ime_host, before, &mut state)?;
            #[cfg(any(target_os = "android", target_os = "ios"))]
            {
                engine.apply_ascii_mode(false);
                state.ascii_mode = false;
            }
            mode.apply_to_state(&mut state);
            Ok(state)
        })
        .ok_or_else(|| "Rime session is unavailable".to_string())?
    }

    pub fn change_page(&self, backward: bool) -> Option<ImeState> {
        self.observe(
            |_| {
                self.with_package_menu(|menu| {
                    menu.change_page(backward);
                    menu.state()
                })
                .or_else(|| self.prediction_state())
                .or_else(|| self.with_input_change(|engine| engine.change_page(backward)))
            },
            Option::as_ref,
        )
    }

    pub fn reset(&self) -> Option<ImeState> {
        self.observe(
            |_| {
                lock_ignore_poison(&self.pending).armed_modifier_tap = None;
                let overlay = self.dismiss_prediction();
                self.with_input_change(|engine| engine.reset()).or(overlay)
            },
            Option::as_ref,
        )
    }

    pub fn is_ascii_mode(&self) -> bool {
        self.with_engine(|engine| engine.is_ascii_mode()).unwrap_or(false)
    }

    pub fn set_ascii_mode(&self, enabled: bool) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.with_mode_change(|engine| engine.set_ascii_mode(enabled))
            },
            Option::as_ref,
        )
    }

    /// Host conversion compartments are local to a context, until its next focus.
    pub fn set_context_ascii_mode(&self, enabled: Option<bool>) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.context_ascii_mode.store(
                    enabled.map_or(0, |enabled| 1 + u8::from(enabled)),
                    Ordering::Release,
                );
                self.with_engine(|engine| {
                    enabled.map_or_else(|| engine.state(), |enabled| engine.set_ascii_mode(enabled))
                })
            },
            Option::as_ref,
        )
    }

    /// Logical English mode, including a dictionary schema with ASCII off.
    /// Keep `is_ascii_mode` for deciding whether keys should pass through.
    pub fn is_english_mode(&self) -> bool {
        self.with_engine_access(false, false, |engine, _, mode, _, _| {
            mode.is_english(engine)
        })
        .unwrap_or(false)
    }

    /// Switch desktop input using the saved ASCII/dictionary preference.
    /// Mobile clients that manage schemas themselves keep using set_ascii_mode.
    pub fn set_english_mode(&self, enabled: bool) -> Result<ImeState, String> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.context_ascii_mode.store(0, Ordering::Release);
                self.with_engine_and_mode(|engine, _, mode, ime_host, before| {
                    let mut state = mode.switch(engine, enabled)?;
                    self.apply_reset_switch_request(engine, ime_host, before, &mut state)?;
                    mode.apply_to_state(&mut state);
                    Ok(state)
                })
                .ok_or_else(|| "Rime session is unavailable".to_string())?
            },
            |result| result.as_ref().ok(),
        )
    }

    fn apply_reset_switch_request(
        &self,
        engine: &dyn ImeBackend,
        ime_host: bool,
        before: Option<&global_input::InputState>,
        state: &mut ImeState,
    ) -> Result<(), String> {
        if ime_host
            && state.schema_id != ".default"
            && before.is_none_or(|before| before.schema_id != state.schema_id)
        {
            engine.apply_reset_switch_request(&PROCESS_RIME.schema_root(&self.dirs.user))?;
            let committed = state.committed.take();
            *state = engine.state();
            state.committed = committed;
        }
        Ok(())
    }

    pub fn get_option(&self, option_name: &str) -> bool {
        self.with_engine(|engine| engine.get_option(option_name))
            .unwrap_or(false)
    }

    pub fn set_option(&self, option_name: &str, enabled: bool) -> Option<ImeState> {
        self.observe(
            |_| {
                self.dismiss_prediction();
                self.with_mode_change(|engine| engine.set_option(option_name, enabled))
            },
            Option::as_ref,
        )
    }

    fn with_mode_change(
        &self,
        action: impl FnOnce(&dyn ImeBackend) -> ImeState,
    ) -> Option<ImeState> {
        self.context_ascii_mode.store(0, Ordering::Release);
        self.with_input_change(action)
    }

    /// What the linked librime can do natively, see [`EngineCapabilities`].
    pub fn capabilities(&self) -> EngineCapabilities {
        self.with_engine(|engine| engine.capabilities())
            .unwrap_or_else(EngineCapabilities::none)
    }

    /// Run `action` on an engine that matches the current generation,
    /// rebuilding it first when a reload invalidated the previous one.
    /// Lock order: reload barrier → session → librime.
    fn with_engine<T>(&self, action: impl FnOnce(&dyn ImeBackend) -> T) -> Option<T> {
        self.with_engine_and_policy(|engine, _| action(engine))
    }

    fn with_input_change(&self, action: impl FnOnce(&dyn ImeBackend) -> ImeState) -> Option<ImeState> {
        self.close_package_menu();
        self.with_engine_and_mode(|engine, _, mode, _, _| {
            let mut state = action(engine);
            mode.apply_to_state(&mut state);
            state
        })
    }

    /// Same as [`ImeRuntimeSession::with_engine`], but the action also sees the
    /// input context policy, so that policy checks and the librime call they
    /// guard cannot be split by another thread.
    fn with_engine_and_policy<T>(
        &self,
        action: impl FnOnce(&dyn ImeBackend, InputContextPolicy) -> T,
    ) -> Option<T> {
        self.with_engine_access(false, false, |engine, policy, _, _, _| {
            action(engine, policy)
        })
    }

    fn with_engine_and_mode<T>(
        &self,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        self.with_engine_access(true, false, action)
    }

    fn with_engine_access<T>(
        &self,
        publish: bool,
        invalidate_peers: bool,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        self.with_engine_access_mode(publish, invalidate_peers, true, action)
    }

    fn with_engine_access_mode<T>(
        &self,
        publish: bool,
        invalidate_peers: bool,
        rebuild: bool,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        #[cfg(all(
            test,
            any(target_os = "windows", target_os = "macos", target_os = "linux")
        ))]
        if !runtime_access_tests::allow_engine_access() {
            return None;
        }
        // Wait before taking any lock needed by the builder.
        // Keep the loaded schema usable while another process compiles its replacement.
        let use_loaded_schema = deployment_state::cached_deployment_in_progress(&self.dirs.user)
            && try_lock_ignore_poison(&self.inner).is_some_and(|inner| {
                inner.engine.is_some()
                    && inner.generation == PROCESS_RIME.generation.load(Ordering::SeqCst)
            });
        let _build = if rebuild && !use_loaded_schema {
            Some(PROCESS_RIME.build.acquire()?)
        } else {
            None
        };
        let ime_host = try_lock_ignore_poison(&self.inner)?.ime_host && !PROCESS_RIME.using_libjd();
        let pending_lua = !rebuild && ime_host && self.lua_reload_needed();
        let lua_ready = !ime_host
            || if rebuild {
                self.try_finish_lua_reload()
            } else {
                !deployment_state::cached_deployment_in_progress(&self.dirs.user)
                    && !self.lua_reload_deferred()
                    && (!pending_lua || self.try_finish_lua_reload_mode(false))
            };
        if pending_lua && !lua_ready {
            self.schedule_prewarm();
            return None;
        }
        let result =
            self.with_engine_access_inner(publish, invalidate_peers, lua_ready, rebuild, action);
        // F4 and mobile selection publish while holding session locks.
        if ime_host && rebuild {
            self.try_finish_lua_reload();
        }
        result
    }

    fn lua_reload_needed(&self) -> bool {
        if deployment_state::cached_deployment_in_progress(&self.dirs.user)
            || self.lua_reload_deferred()
            || desktop::loaded_schema_root(&self.dirs.user) != self.dirs.user
        {
            return false;
        }
        rime_lua::RELOAD_PENDING.load(Ordering::Acquire)
            || schema_switch_request::pending_for_process(&self.dirs.user)
                .ok()
                .flatten()
                .is_some_and(|request| request.schema_id.is_some())
            || !desktop::loaded_lua_is_current(&self.dirs.user)
    }

    fn lua_reload_deferred(&self) -> bool {
        if PROCESS_RIME.using_libjd() {
            return false;
        }
        lock_ignore_poison(&PROCESS_RIME.lua_retry_after)
            .as_ref()
            .is_some_and(|(root, after)| root == &self.dirs.user && Instant::now() < *after)
    }

    fn try_finish_lua_reload(&self) -> bool {
        self.try_finish_lua_reload_mode(true)
    }

    fn try_finish_lua_reload_mode(&self, reinitialize: bool) -> bool {
        if deployment_state::cached_deployment_in_progress(&self.dirs.user) {
            return false;
        }
        let Some(initialized) = try_lock_ignore_poison(&PROCESS_RIME.initialized) else {
            return false;
        };
        if initialized.as_ref() != Some(&self.dirs) {
            return false;
        }
        if PROCESS_RIME.using_libjd() {
            return true;
        }
        if desktop::loaded_schema_root(&self.dirs.user) != self.dirs.user {
            return true;
        }
        drop(initialized);
        if lock_ignore_poison(&PROCESS_RIME.lua_retry_after)
            .as_ref()
            .is_some_and(|(root, after)| root == &self.dirs.user && Instant::now() < *after)
        {
            return false;
        }
        let result =
            schema_switch_request::pending_for_process(&self.dirs.user).and_then(|request| {
                self.finish_lua_reload(request.and_then(|r| r.schema_id).as_deref(), reinitialize)
            });
        match result {
            Ok(()) => {
                let ready = !rime_lua::RELOAD_PENDING.load(Ordering::Acquire);
                if ready {
                    *lock_ignore_poison(&PROCESS_RIME.lua_retry_after) = None;
                }
                ready
            }
            Err(error) => {
                if reinitialize
                    && try_lock_ignore_poison(&PROCESS_RIME.initialized)
                        .is_some_and(|initialized| initialized.as_ref() == Some(&self.dirs))
                {
                    defer_rime_lua_reload(&self.dirs.user, &error);
                }
                false
            }
        }
    }

    fn finish_lua_reload(&self, requested: Option<&str>, reinitialize: bool) -> Result<(), String> {
        let mut initialized =
            try_lock_ignore_poison(&PROCESS_RIME.initialized).ok_or("Rime is busy")?;
        if initialized.as_ref() != Some(&self.dirs) {
            return Err("Rime session belongs to another user directory".into());
        }
        if requested.is_none()
            && !rime_lua::RELOAD_PENDING.load(Ordering::Acquire)
            && desktop::loaded_lua_is_current(&self.dirs.user)
        {
            return Ok(());
        }
        let _barrier = PROCESS_RIME
            .reload_barrier
            .try_write()
            .map_err(|_| "Rime is busy")?;
        if deployment_in_progress(&self.dirs.user) {
            return Err("Rime deployment is busy".into());
        }
        let retry = lock_ignore_poison(&rime_lua::SAVE_RETRY).clone();
        let retry = retry.filter(|(root, _)| root == &self.dirs.user);
        let save_error = retry.as_ref().and_then(|(root, id)| {
            match persist_selected_schema(root, id).and_then(|()| write_current_schema(root, id)) {
                Ok(()) => {
                    *lock_ignore_poison(&rime_lua::SAVE_RETRY) = None;
                    None
                }
                Err(error) => Some(error),
            }
        });
        let requested = if save_error.is_some() {
            retry.as_ref().map(|(_, id)| id.as_str())
        } else {
            requested
        };
        match requested {
            Some(id) => {
                rime_lua::select(&self.dirs.user, id)?;
            }
            None => regenerate_active_rime_lua(&self.dirs.user)?,
        }
        if !desktop::loaded_lua_is_current(&self.dirs.user) {
            if !reinitialize {
                return Err("Rime Lua reload requires background rebuilding".into());
            }
            PROCESS_RIME.drop_live_engines();
            let result = desktop::reinitialize_rime(
                self.dirs.user.to_string_lossy().into_owned(),
                self.dirs.shared.clone(),
            );
            PROCESS_RIME.generation.fetch_add(1, Ordering::SeqCst);
            *initialized = result.is_ok().then(|| self.dirs.clone());
            result?;
            if save_error.is_none() {
                PROCESS_RIME.apply_pending_switch_request(&self.dirs.user)?;
            }
        }
        // Consume under the directory lock and write barrier, excluding publishers.
        if let Some(error) = save_error {
            defer_rime_lua_reload(&self.dirs.user, &error);
        } else {
            rime_lua::RELOAD_PENDING.store(false, Ordering::Release);
        }
        Ok(())
    }

    fn with_engine_access_inner<T>(
        &self,
        publish: bool,
        invalidate_peers: bool,
        lua_ready: bool,
        rebuild: bool,
        action: impl FnOnce(
            &dyn ImeBackend,
            InputContextPolicy,
            &mut english_mode::EnglishModeController,
            bool,
            Option<&global_input::InputState>,
        ) -> T,
    ) -> Option<T> {
        // A surviving session must not rebuild against another runtime's
        // deployment. Take locks in the same order as initialization, and keep
        // the read barrier pinned before releasing the directory check.
        let initialized = try_lock_ignore_poison(&PROCESS_RIME.initialized)?;
        if initialized.as_ref() != Some(&self.dirs) {
            return None;
        }
        let libjd = PROCESS_RIME.using_libjd();
        let schema_root = PROCESS_RIME.schema_root(&self.dirs.user);
        if !libjd && lua_ready
            && self
                .inner
                .try_lock()
                .ok()
                .is_some_and(|inner| inner.ime_host)
            && schema_switch_request::pending_for_process(&schema_root)
                .ok()
                .flatten()
                .is_some()
        {
            if let Ok(_barrier) = PROCESS_RIME.reload_barrier.try_write() {
                if !rebuild {
                    let generation = PROCESS_RIME.generation.load(Ordering::SeqCst);
                    let sessions = try_lock_ignore_poison(&PROCESS_RIME.sessions)?;
                    let current = sessions
                        .iter()
                        .filter_map(|session| session.inner.upgrade())
                        .all(|session| {
                            try_lock_ignore_poison(&session).is_some_and(|inner| {
                                inner.user_data_dir != self.dirs.user
                                    || (inner.generation == generation && inner.engine.is_some())
                            })
                        });
                    if !current {
                        self.schedule_prewarm();
                        return None;
                    }
                }
                let _rime = desktop::try_rime_api_lock()?;
                PROCESS_RIME
                    .apply_pending_switch_request(&self.dirs.user)
                    .ok()?;
            }
        }
        // Builds have already been awaited without holding runtime locks.
        let _barrier = try_read_ignore_poison(&PROCESS_RIME.reload_barrier)?;
        drop(initialized);
        let mut inner = try_lock_ignore_poison(&self.inner)?;
        let _rime = if libjd { None } else { Some(desktop::try_rime_api_lock()?) };
        if !rebuild
            && (inner.engine.is_none()
                || inner.generation != PROCESS_RIME.generation.load(Ordering::SeqCst))
        {
            return None;
        }
        self.refresh_if_needed(&mut inner).ok()?;
        #[cfg(any(target_os = "android", target_os = "ios"))]
        if let Some(id) = inner.pending_schema_id.clone() {
            let engine = inner.engine.as_deref()?;
            if !engine.is_composing() {
                engine.select_schema(&id).ok()?;
                engine.apply_reset_switch_request(&schema_root).ok()?;
                publish_current_schema(&schema_root, &id);
                inner.pending_schema_id = None;
            }
        }
        let ime_host = inner.ime_host;
        let (policy, clear_composition) = self.policy.take_for_engine();
        let ImeRuntimeSessionInner {
            engine,
            english_mode,
            applied_input_version,
            last_input_state,
            #[cfg(any(target_os = "android", target_os = "ios"))]
            pending_schema_id,
            ..
        } = &mut *inner;
        let engine = engine.as_deref()?;
        let first_input = last_input_state.is_none();
        if clear_composition {
            engine.discard_composition();
        }
        let context_ascii_mode = self.context_ascii_mode.load(Ordering::Acquire);
        if context_ascii_mode != 0 {
            engine.apply_ascii_mode(context_ascii_mode == 2);
        }
        #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
        if ime_host {
            let mut global = lock_ignore_poison(&PROCESS_RIME.global_input);
            let global =
                global_input::GlobalInput::get(&mut global, engine, &self.dirs.user, &schema_root);
            if policy.composing && context_ascii_mode == 0 {
                if *applied_input_version != global.version && !engine.is_composing() {
                    global.apply(engine, &schema_root).ok()?;
                    *applied_input_version = global.version;
                }
                let before = publish
                    .then(|| global_input::InputState::read(engine))
                    .and_then(|state| {
                        if state.is_switcher() {
                            last_input_state.clone()
                        } else {
                            Some(state)
                        }
                    });
                if let Some(before) = &before {
                    *last_input_state = Some(before.clone());
                }
                let result = action(
                    engine,
                    policy,
                    &mut global.english_mode,
                    ime_host,
                    before.as_ref(),
                );
                if let Some(before) = before {
                    let after = global_input::InputState::read(engine);
                    let changed = global.publish(&before, &after);
                    if (changed || first_input) && policy.learning && !libjd {
                        PROCESS_RIME.publish_live_switches(&self.dirs.user, &schema_root, global.state());
                    }
                    if !after.is_switcher() {
                        *last_input_state = Some(after.clone());
                    }
                    if global.matches(&after) {
                        *applied_input_version = global.version;
                    }
                } else if invalidate_peers {
                    // Caps Lock's ASCII state belongs to this composer's internal toggle.
                    // Invalidate peers without turning it into a global language preference.
                    global.version += 1;
                    *applied_input_version = global.version;
                }
                return Some(result);
            }
            *applied_input_version = 0;
        }
        #[cfg(any(target_os = "android", target_os = "ios"))]
        let _ = (publish, invalidate_peers, applied_input_version);
        let before = (ime_host && publish)
            .then(|| global_input::InputState::read(engine))
            .and_then(|state| {
                if state.is_switcher() {
                    last_input_state.clone()
                } else {
                    Some(state)
                }
            });
        if let Some(before) = &before {
            *last_input_state = Some(before.clone());
        }
        let result = action(engine, policy, english_mode, ime_host, before.as_ref());
        #[cfg(any(target_os = "android", target_os = "ios"))]
        if let Some(before) = before {
            let after = global_input::InputState::read(engine);
            if !after.is_switcher() {
                if before.schema_id != after.schema_id {
                    *pending_schema_id = None;
                    publish_current_schema(&schema_root, &after.schema_id);
                }
                if policy == InputContextPolicy::default()
                    && context_ascii_mode == 0
                    && !libjd
                    && (first_input || before != after)
                {
                    PROCESS_RIME.publish_live_switches(&self.dirs.user, &schema_root, &after);
                }
                *last_input_state = Some(after);
            }
        }
        Some(result)
    }

    fn refresh_if_needed(&self, inner: &mut ImeRuntimeSessionInner) -> Result<(), String> {
        Self::rebuild_engine(inner, &self.dirs.user, &self.pending)
    }

    fn rebuild_engine(
        inner: &mut ImeRuntimeSessionInner,
        root: &Path,
        pending: &Mutex<PendingRuntimeInput>,
    ) -> Result<(), String> {
        let current = PROCESS_RIME.generation.load(Ordering::SeqCst);
        if inner.generation == current && inner.engine.is_some() {
            return Ok(());
        }
        let started = runtime_log::enabled(Level::Info).then(Instant::now);
        let result = (|| {
            // Drop the previous engine before creating the replacement: librime
            // hands a new session the cached config and dictionaries as long as any
            // other session still references them.
            inner.usable = None;
            if let Some(engine) = inner.engine.take() {
                inner.carried_ascii_mode = Some(engine.is_ascii_mode());
                inner.carried_english_mode = Some(inner.english_mode.is_english(engine.as_ref()));
            }
            let engine = PROCESS_RIME.create_backend(root)?;
            let schema_root = PROCESS_RIME.schema_root(root);
            let mode = english_mode::read_english_mode(root);
            let switch_key = english_mode::read_english_switch_key(root);
            let switcher_hotkey = switcher_model::read_switcher_hotkey(root);
            let settings = PredictionSettings::read(root);
            {
                let mut pending = lock_ignore_poison(pending);
                if pending.prediction.settings != settings {
                    pending.prediction.clear();
                    pending.prediction.settings = settings;
                }
            }
            let schemas = engine.list_schemas();
            inner.english_mode.configure_with_keys(
                mode,
                switch_key.clone(),
                switcher_hotkey.clone(),
                schemas.clone(),
            );
            #[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
            if inner.ime_host {
                let mut global = lock_ignore_poison(&PROCESS_RIME.global_input);
                let global =
                    global_input::GlobalInput::get(&mut global, engine.as_ref(), root, &schema_root);
                global.english_mode.configure_with_keys(
                    mode,
                    switch_key,
                    switcher_hotkey,
                    schemas,
                );
                global.apply(engine.as_ref(), &schema_root)?;
                inner.carried_ascii_mode = None;
                inner.carried_english_mode = None;
            }
            // Restore live language state before applying any new app request.
            let carried_ascii = inner.carried_ascii_mode.take();
            if let Some(ascii_mode) = carried_ascii {
                engine.apply_ascii_mode(ascii_mode);
            }
            if cfg!(not(any(target_os = "android", target_os = "ios"))) {
                if let Some(english) = inner.carried_english_mode.take() {
                    if let Err(error) = inner.english_mode.restore(engine.as_ref(), english) {
                        // A removed or broken optional dictionary must not
                        // prevent the rebuilt session from accepting input.
                        engine.apply_ascii_mode(english);
                        crate::rt_log!(Level::Info, "error", "english_mode_restore", msg = error);
                    }
                }
            }
            if inner.ime_host {
                engine.apply_reset_switch_request(&schema_root)?;
            }
            #[cfg(any(target_os = "android", target_os = "ios"))]
            if carried_ascii.is_none() {
                engine.apply_ascii_mode(false);
            }
            inner.engine = Some(engine);
            inner.generation = current;
            inner.applied_input_version = 0;
            inner.last_input_state = None;
            inner.usable = Some(deployment_state::engine_loaded(root));
            Ok(())
        })();
        if let Some(started) = started {
            crate::rt_log!(
                Level::Info,
                "rime",
                "engine_rebuild",
                dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                ok = result.is_ok()
            );
        }
        result
    }
}
