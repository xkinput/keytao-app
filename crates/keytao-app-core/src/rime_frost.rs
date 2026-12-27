//! Downloadable Frost Pinyin.

use crate::{
    Core, CoreError,
    pinyin_addons::FROST,
    scheme_host::SchemeHost,
    wanxiang::Status,
};
use std::{path::Path, sync::Arc};

pub const SCHEMA_ID: &str = "rime_frost";

pub(crate) async fn reinstall_store_only(core: &Core, root: &Path) -> Result<(), String> {
    FROST.reinstall_store_only(core, root, crate::cdn::addon_package(SCHEMA_ID)).await
}

pub fn rime_frost_status(core: &Core, root: &Path) -> Result<Status, CoreError> {
    FROST.status(core, root)
}

pub async fn manage_rime_frost(
    core: &Arc<Core>,
    installed: bool,
    host: &impl SchemeHost,
) -> Result<Status, CoreError> {
    FROST
        .manage_interactive(core, installed, host, |receipt| {
            FROST.install_reporting(core.clone(), "rime-frost-download", receipt, crate::cdn::addon_package(SCHEMA_ID))
        })
        .await
}
