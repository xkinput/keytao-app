//! Runtime-downloaded Rime Ice sources, isolated in its own Rime directory.

use crate::{
    Core, CoreError,
    downloaded_addon::Addon,
    generic_rime::{self, DEFAULT_MAX_EXPANDED_BYTES},
    scheme_host::SchemeHost,
    wanxiang::{InstallReceipt, InstalledFile, RemotePackage, Status},
};
use std::{path::Path, sync::Arc};

pub const SCHEMA_ID: &str = "rime_ice";
const MANIFEST: &str = ".keytao-rime-ice.json";
const NOTICE: &str = "rime_ice-NOTICE.txt";
const REQUIRED: &[&str] = &["rime_ice.schema.yaml"];

static ADDON: Addon = Addon {
    id: SCHEMA_ID,
    dictionary: SCHEMA_ID,
    name: "雾凇拼音",
    manifest: MANIFEST,
    required: REQUIRED,
    extra_archives: &[],
    installable,
    extract,
};

pub(crate) fn installable(name: &str) -> bool {
    generic_rime::is_installable_path(name)
}

fn extract(
    archive: &Path,
    stage: &Path,
    package: &RemotePackage,
) -> Result<Vec<InstalledFile>, String> {
    let mut files = generic_rime::extract_archive(
        archive,
        stage,
        Some(SCHEMA_ID),
        DEFAULT_MAX_EXPANDED_BYTES,
    )?;
    let version = &package.version;
    let notice = format!(
        "Rime Ice / 雾凇拼音 {version}\nCopyright: iDvel and upstream contributors\n\
         License: GPL-3.0-only\nSource: {}\n\
         License text: https://github.com/iDvel/rime-ice/blob/{version}/LICENSE\n\
         Downloaded at runtime into its own isolated Rime directory; not bundled with KeyTao.\n\
         User customizations and learned dictionaries are preserved during uninstall.\n",
        package.source,
    );
    generic_rime::append_notice(stage, &mut files, NOTICE, &notice)?;
    Ok(files)
}

pub async fn manage_rime_ice(
    core: &Arc<Core>,
    installed: bool,
    host: &impl SchemeHost,
) -> Result<Status, CoreError> {
    manage_rime_ice_with(core, installed, host, |receipt| {
        ADDON.install_reporting(core.clone(), "rime-ice-download", receipt, crate::cdn::addon_package(SCHEMA_ID))
    })
    .await
}

async fn manage_rime_ice_with<Install, InstallFuture>(
    core: &Arc<Core>,
    installed: bool,
    host: &impl SchemeHost,
    install_package: Install,
) -> Result<Status, CoreError>
where
    Install: FnOnce(InstallReceipt) -> InstallFuture,
    InstallFuture: std::future::Future<Output = Result<InstallReceipt, String>>,
{
    ADDON
        .manage_interactive(core, installed, host, install_package)
        .await
}

pub(crate) async fn reinstall_store_only(core: &Core, root: &Path) -> Result<(), String> {
    ADDON.reinstall_store_only(core, root, crate::cdn::addon_package(SCHEMA_ID)).await
}

pub fn rime_ice_status(core: &Core, root: &Path) -> Result<Status, CoreError> {
    ADDON.status(core, root)
}

#[cfg(test)]
#[path = "rime_ice_tests.rs"]
mod tests;
