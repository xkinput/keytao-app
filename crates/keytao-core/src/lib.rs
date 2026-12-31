//! Pure librime engine wrapper — no D-Bus, no platform I/O.
//! Every consumer (the Flutter app via keytao-app-bridge, the C FFI and the
//! platform IMEs) links against this crate as its rime back-end.

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) mod build_cache;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub use build_cache::{
    flush_and_commit_note, fullsync_barrier, push_ancestor_dirs, set_fail_next_sync_dir_for_test,
    sync_dir, sync_dirs, sync_open_file,
};
mod build_prune;
pub use build_prune::{is_rime_compiled_output, prune_rime_build_artifacts};
#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
pub mod deploy_child;
mod deployment_log;
mod deployment_state;
pub mod lua_action;
pub use deployment_state::{
    current_deploy_progress, deployment_in_progress, deployment_progress_message,
    has_usable_input_session, mark_deployment_failed, scheme_operation_progress_message,
    track_usable_input_session, DeployProgress, DeployStep, DeploymentState,
    SchemeConversionProgress,
};
#[cfg(test)]
mod deployment_state_tests;
pub mod ai_shortcuts;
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
pub mod input_habits;
pub use input_habits::InputHabitsSettings;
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
mod schema_inputs;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub mod switcher_model;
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
pub mod user_words;
pub use reload_stamp_cache::ReloadStampCache;
mod schema_switch_request;
pub use schema_switch_request::{
    read_schema_switch_request, request_schema, schema_switch_applied_generation,
    write_file_atomic, SchemaSwitchRequest, SCHEMA_SWITCH_APPLIED_FILE, SCHEMA_SWITCH_REQUEST_FILE,
};
pub mod memory_mailbox;
pub mod memory_notice;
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
    RIME_REPEAT_MASK,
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

pub mod engine_choice;
pub mod libjd;
pub mod speech_models;
pub mod tinyasr;

#[cfg(any(
    target_os = "macos",
    target_os = "linux",
    target_os = "windows",
    target_os = "android",
    target_os = "ios"
))]
mod inline_ascii;

#[cfg(any(
    target_os = "macos",
    target_os = "linux",
    target_os = "windows",
    target_os = "android",
    target_os = "ios"
))]
pub mod jd_backend;

#[cfg(any(
    target_os = "macos",
    target_os = "linux",
    target_os = "windows",
    target_os = "android",
    target_os = "ios"
))]
mod runtime_libjd;
#[cfg(target_os = "ios")]
pub use runtime_libjd::active_libjd_schema;
#[cfg(target_os = "linux")]
pub use runtime_libjd::LIBJD_DICTIONARY_MISSING;
#[cfg(target_os = "android")]
pub use runtime_libjd::{
    android_libjd_data_root, android_libjd_enabled, android_libjd_ready,
    set_android_libjd_data_root,
};

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
mod rime;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub use rime::{
    active_package_user_dictionaries, deploy, deploy_for_process,
    export_and_merge_user_dicts_in_scratch, is_valid_user_dict_name,
};

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) use rime::RimeBackend;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
mod runtime;
#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub use runtime::*;
