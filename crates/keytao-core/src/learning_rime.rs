//! Isolated persistent `librime` session for universal-schema learning & code verification.
//!
//! Runs against a read-only snapshot of the user's deployed Rime runtime directory
//! (reusing compiled `.table.bin` / `.prism.bin` / `.reverse.bin` directly, while
//! isolating `.userdb` writes in a temporary snapshot) so practicing never mutates
//! the user's real frequency database and works for ANY installed Rime schema.

use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LearningRimeSchema {
    pub id: String,
    pub name: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LearningRuntimeInfo {
    pub active_schema_id: String,
    pub active_schema_name: String,
    pub schemas: Vec<LearningRimeSchema>,
    pub runtime_user_dir: PathBuf,
    pub shared_data_dir: PathBuf,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LearningRimeCandidate {
    pub text: String,
    pub comment: String,
    pub label: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LearningRimeState {
    pub available: bool,
    pub schema_id: String,
    pub schema_name: String,
    pub preedit: String,
    pub raw_input: String,
    pub committed: Option<String>,
    pub candidates: Vec<LearningRimeCandidate>,
    pub accepted: bool,
    pub select_keys: String,
}

impl LearningRimeState {
    pub fn unavailable(schema_id: &str) -> Self {
        Self {
            available: false,
            schema_id: schema_id.to_string(),
            schema_name: schema_id.to_string(),
            preedit: String::new(),
            raw_input: String::new(),
            committed: None,
            candidates: Vec::new(),
            accepted: false,
            select_keys: "1234567890".to_string(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LearningVerifiedCode {
    pub code: String,
    pub effective_keys: String,
    pub candidate_index: usize,
    pub auto_commit: bool,
    pub needs_space: bool,
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub(crate) fn on_before_finalize_rime() {
    crate::rime::drop_learning_session_for_finalize();
}

pub fn inspect_runtime(control_root: &Path) -> Result<LearningRuntimeInfo, String> {
    let runtime = crate::RuntimeDirs::resolve(control_root, control_root)?;
    let deployed = crate::deployed_schemas(&runtime.user_data_dir);
    let schemas: Vec<LearningRimeSchema> = deployed
        .iter()
        .map(|s| LearningRimeSchema {
            id: s.id.clone(),
            name: s.name.clone(),
        })
        .collect();
    let active_schema_id = crate::resolved_deployed_schema_id(&runtime)
        .or_else(|| schemas.first().map(|s| s.id.clone()))
        .unwrap_or_default();
    let active_schema_name = schemas
        .iter()
        .find(|s| s.id == active_schema_id)
        .map(|s| s.name.clone())
        .unwrap_or_else(|| active_schema_id.clone());
    Ok(LearningRuntimeInfo {
        active_schema_id,
        active_schema_name,
        schemas,
        runtime_user_dir: runtime.user_data_dir,
        shared_data_dir: runtime.shared_data_dir,
    })
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn verify_codes(
    control_root: &Path,
    schema_id: Option<&str>,
    requests: &[(String, Vec<String>)],
    phrase_concats: &[(String, Vec<String>)],
) -> Result<(String, String, HashMap<String, Vec<LearningVerifiedCode>>), String> {
    crate::rime::learning_verify_codes(control_root, schema_id, requests, phrase_concats)
}

#[cfg(not(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
)))]
pub fn verify_codes(
    _control_root: &Path,
    _schema_id: Option<&str>,
    _requests: &[(String, Vec<String>)],
    _phrase_concats: &[(String, Vec<String>)],
) -> Result<(String, String, HashMap<String, Vec<LearningVerifiedCode>>), String> {
    Err("librime learning verification is unavailable on this target".into())
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn process_key(
    control_root: &Path,
    schema_id: Option<&str>,
    keycode: u32,
    mask: u32,
) -> Result<LearningRimeState, String> {
    crate::rime::learning_process_key(control_root, schema_id, keycode, mask)
}

#[cfg(not(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
)))]
pub fn process_key(
    _control_root: &Path,
    schema_id: Option<&str>,
    _keycode: u32,
    _mask: u32,
) -> Result<LearningRimeState, String> {
    Ok(LearningRimeState::unavailable(schema_id.unwrap_or_default()))
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn reset_session(
    control_root: &Path,
    schema_id: Option<&str>,
) -> Result<LearningRimeState, String> {
    crate::rime::learning_reset_session(control_root, schema_id)
}

#[cfg(not(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
)))]
pub fn reset_session(
    _control_root: &Path,
    schema_id: Option<&str>,
) -> Result<LearningRimeState, String> {
    Ok(LearningRimeState::unavailable(schema_id.unwrap_or_default()))
}

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
pub fn close_session() {
    crate::rime::learning_close_session();
}

#[cfg(not(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
)))]
pub fn close_session() {}
