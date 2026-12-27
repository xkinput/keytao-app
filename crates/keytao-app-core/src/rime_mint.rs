//! Downloadable Mint Pinyin from the upstream main-branch archive.

use crate::{
    Core, CoreError,
    pinyin_addons::MINT,
    scheme_host::SchemeHost,
    wanxiang::Status,
};
use std::{path::Path, sync::Arc};

pub const SCHEMA_ID: &str = "rime_mint";

pub(crate) async fn reinstall_store_only(core: &Core, root: &Path) -> Result<(), String> {
    MINT.reinstall_store_only(core, root, crate::cdn::addon_package(SCHEMA_ID)).await
}

pub fn rime_mint_status(core: &Core, root: &Path) -> Result<Status, CoreError> {
    MINT.status(core, root)
}

pub async fn manage_rime_mint(
    core: &Arc<Core>,
    installed: bool,
    host: &impl SchemeHost,
) -> Result<Status, CoreError> {
    MINT.manage_interactive(core, installed, host, |receipt| {
        MINT.install_reporting(core.clone(), "rime-mint-download", receipt, crate::cdn::addon_package(SCHEMA_ID))
    })
    .await
}
