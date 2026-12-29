//! TinyASR offline speech recognition model and language management.

use std::path::Path;

use serde::Serialize;

use crate::{Core, CoreError};

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct TinyAsrLanguageStatus {
    pub id: String,
    pub name: String,
    pub pack: String,
    pub enabled: bool,
    pub installed: bool,
    pub size: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct TinyAsrDownload {
    pub language: String,
    pub done: u64,
    pub total: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct TinyAsrStatus {
    pub languages: Vec<TinyAsrLanguageStatus>,
    pub traditional: bool,
    pub installed_size: u64,
    pub downloading: Option<TinyAsrDownload>,
    pub model_path: Option<String>,
    pub version: Option<String>,
}

pub async fn status(
    _core: &Core,
    _user_root: Option<&Path>,
    _check_remote: bool,
) -> Result<TinyAsrStatus, CoreError> {
    Err(CoreError::Other("TinyASR 尚未实现".into()))
}

pub async fn set_language(
    _core: &Core,
    _user_root: Option<&Path>,
    _id: String,
    _enabled: bool,
) -> Result<TinyAsrStatus, CoreError> {
    Err(CoreError::Other("TinyASR 尚未实现".into()))
}

pub async fn set_traditional(
    _core: &Core,
    _user_root: Option<&Path>,
    _traditional: bool,
) -> Result<TinyAsrStatus, CoreError> {
    Err(CoreError::Other("TinyASR 尚未实现".into()))
}

pub async fn delete_pack(
    _core: &Core,
    _user_root: Option<&Path>,
    _pack: String,
) -> Result<TinyAsrStatus, CoreError> {
    Err(CoreError::Other("TinyASR 尚未实现".into()))
}
