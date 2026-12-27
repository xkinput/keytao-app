//! Downloadable LSSP Triple Pinyin with package-owned dictionary dependencies.

use crate::{
    Core, CoreError,
    pinyin_addons::LSSP,
    scheme_host::SchemeHost,
    wanxiang::Status,
};
use std::{path::Path, sync::Arc};

pub const SCHEMA_ID: &str = "triple_pinyin_lssp";

pub(crate) async fn reinstall_store_only(core: &Core, root: &Path) -> Result<(), String> {
    LSSP.reinstall_store_only(core, root, crate::cdn::addon_package(SCHEMA_ID)).await
}

pub fn rime_lssp_status(core: &Core, root: &Path) -> Result<Status, CoreError> {
    LSSP.status(core, root)
}

pub async fn manage_rime_lssp(
    core: &Arc<Core>,
    installed: bool,
    host: &impl SchemeHost,
) -> Result<Status, CoreError> {
    LSSP.manage_interactive(core, installed, host, |receipt| {
        LSSP.install_reporting(core.clone(), "rime-lssp-download", receipt, crate::cdn::addon_package(SCHEMA_ID))
    })
    .await
}
