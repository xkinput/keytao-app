//! Shared ownership and deployment transactions for downloaded Rime schemes.

use crate::{
    Core, CoreError, CoreEvent,
    events::InstallProgress,
    scheme_host::SchemeHost,
    wanxiang::{self, InstallReceipt, InstalledFile, RemotePackage, Status},
};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeSet,
    fs,
    path::Path,
    sync::Arc,
};

pub(crate) struct Addon {
    pub id: &'static str,
    pub dictionary: &'static str,
    pub name: &'static str,
    pub manifest: &'static str,
    pub required: &'static [&'static str],
    /// Archive names and the upstream addresses that name them in the manifest's `mirrors`.
    pub extra_archives: &'static [(&'static str, &'static str)],
    pub installable: fn(&str) -> bool,
    pub extract: fn(&Path, &Path, &RemotePackage) -> Result<Vec<InstalledFile>, String>,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Manifest {
    format: u32,
    pub version: String,
    source: String,
    archive_sha256: String,
    files: Vec<InstalledFile>,
}

impl Addon {
    fn parse_manifest(&self, root: &Path, bytes: &[u8]) -> Result<Manifest, String> {
        if bytes.len() > 1024 * 1024 {
            return Err(format!("{}安装记录过大", self.name));
        }
        let mut manifest: Manifest = serde_json::from_slice(bytes)
            .map_err(|e| format!("{}安装记录损坏：{e}", self.name))?;
        let mut seen = BTreeSet::new();
        if manifest.format != 1
            || manifest.files.len() > 4096
            || manifest.archive_sha256.len() != 64
            || !manifest
                .archive_sha256
                .bytes()
                .all(|b| b.is_ascii_hexdigit())
        {
            return Err(format!("{}安装记录无效", self.name));
        }
        let mut kept = Vec::with_capacity(manifest.files.len());
        for file in std::mem::take(&mut manifest.files) {
            wanxiang::safe_target(root, &file.path)?;
            if !seen.insert(file.path.to_ascii_lowercase())
                || file.sha256.len() != 64
                || !file.sha256.bytes().all(|b| b.is_ascii_hexdigit())
            {
                return Err(format!("{}安装记录含无效文件", self.name));
            }
            if !(self.installable)(&file.path) {
                crate::generic_rime::log_skipped_file(self.id, &file.path, "legacy_excluded");
                continue;
            }
            kept.push(file);
        }
        manifest.files = kept;
        Ok(manifest)
    }

    pub(crate) fn status(&self, core: &Core, root: &Path) -> Result<Status, CoreError> {
        let isolated = !keytao_core::RuntimeDirs::needs_migration(root);
        let source = if isolated {
            crate::addon_store::isolated_files(core, self.id).map_err(CoreError::Other)?
        } else {
            root.to_path_buf()
        };
        let manifest = crate::addon_store::manifest(core, root, self.id)
            .and_then(|bytes| {
                bytes
                    .map(|bytes| self.parse_manifest(&source, &bytes))
                    .transpose()
            })
            .map_err(CoreError::Other)?;
        if isolated {
            let installed = self.files_installed(&source, manifest.as_ref());
            return Ok(Status {
                installed,
                deployed: installed && crate::addon_store::isolated_ready(core, root, self.id),
                version: manifest.map_or_else(String::new, |manifest| manifest.version),
                variant: String::new(),
            });
        }
        Ok(self.status_with_manifest(root, manifest))
    }

    fn files_installed(&self, root: &Path, manifest: Option<&Manifest>) -> bool {
        manifest.is_some_and(|manifest| {
            manifest
                .files
                .iter()
                .map(|file| file.path.as_str())
                .chain(self.required.iter().copied())
                .all(|name| wanxiang::safe_target(root, name).is_ok_and(|path| path.is_file()))
        })
    }

    fn status_with_manifest(&self, root: &Path, manifest: Option<Manifest>) -> Status {
        let dirs = keytao_core::RuntimeDirs::resolve(root, root);
        let configured = crate::addon::addon_default_custom(root).ok().map(|(_, content)| keytao_core::parse_schema_list(&content)).unwrap_or_default();
        let selected: Vec<_> = manifest.as_ref().into_iter().flat_map(|manifest| &manifest.files)
            .filter_map(|file| file.path.strip_suffix(".schema.yaml"))
            .filter(|id| configured.iter().any(|selected| selected == id)).collect();
        let installed = self.files_installed(root, manifest.as_ref());
        Status {
            installed,
            deployed: installed
                && !selected.is_empty()
                && dirs.is_ok_and(|dirs| {
                    selected.iter().all(|id| {
                        dirs.staging_dir.join(format!("{id}.schema.yaml")).is_file()
                    }) && (!selected.contains(&self.id)
                        || dirs.staging_dir.join(format!("{}.table.bin", self.dictionary)).is_file()
                        || dirs.prebuilt_data_dir.join(format!("{}.table.bin", self.dictionary)).is_file())
                }),
            version: manifest.map_or_else(String::new, |manifest| manifest.version),
            variant: String::new(),
        }
    }

    pub(crate) fn commit_files(
        &self,
        receipt: &mut InstallReceipt,
        files: Vec<InstalledFile>,
        package: &RemotePackage,
        archive_sha256: String,
    ) -> Result<(), String> {
        let manifest = Manifest {
            format: 1,
            version: package.version.clone(),
            source: package.source.clone(),
            archive_sha256,
            files,
        };
        let source = receipt.work.join("manifest.json");
        fs::write(
            &source,
            serde_json::to_vec_pretty(&manifest).map_err(|e| e.to_string())?,
        )
        .map_err(|e| e.to_string())?;
        receipt.replace_manifest(self.manifest, &source)
    }

    /// Installs like `install_receipt`, reporting progress as `stage` events.
    pub(crate) async fn install_reporting(
        &'static self,
        core: Arc<Core>,
        stage: &'static str,
        receipt: InstallReceipt,
        package: impl std::future::Future<Output = Result<RemotePackage, String>>,
    ) -> Result<InstallReceipt, String> {
        let emitter = core.clone();
        self.install_receipt(&core, receipt, package, move |percent, message| {
            emitter.emit(CoreEvent::InstallProgress(InstallProgress {
                stage: stage.into(),
                percent: u32::from(percent),
                message: message.into(),
            }))
        })
        .await
    }

    async fn install_receipt(
        &'static self,
        core: &Core,
        receipt: InstallReceipt,
        package: impl std::future::Future<Output = Result<RemotePackage, String>>,
        progress: impl Fn(u8, &str) + Send + Sync + 'static,
    ) -> Result<InstallReceipt, String> {
        let scope = keytao_core::runtime_log::AppOperation::scope("install_rime_addon");
        let result: Result<InstallReceipt, String> = async {
            let mut cancel = core.download_cancel.subscribe();
            cancel.borrow_and_update();
            if let Some(bytes) = receipt.manifest_bytes(self.manifest)? {
                self.parse_manifest(&receipt.source_dir()?, &bytes)?;
            }
            let package = tokio::select! {
                biased;
                _ = cancel.changed() => return Err(crate::download::DOWNLOAD_CANCELLED.into()),
                package = package => package?,
            };
            progress(5, &format!("正在下载{}…", self.name));
            let archive = receipt.work.join("download.zip");
            wanxiang::download_cancellable(
                &package.file,
                &archive,
                &mut cancel,
                &progress,
                128 * 1024 * 1024,
            )
            .await?;
            for (name, url) in self.extra_archives {
                progress(45, &format!("正在下载{}依赖词库…", self.name));
                let mirror = tokio::select! {
                    biased;
                    _ = cancel.changed() => return Err(crate::download::DOWNLOAD_CANCELLED.into()),
                    mirror = crate::cdn::mirror(url) => mirror?,
                };
                wanxiang::download_cancellable(
                    &mirror,
                    &receipt.work.join(name),
                    &mut cancel,
                    &progress,
                    64 * 1024 * 1024,
                )
                .await?;
            }
            progress(52, &format!("正在校验并解压{}…", self.name));
            tokio::task::spawn_blocking(move || {
                let mut receipt = receipt;
                let files = (self.extract)(&archive, &receipt.work.join("files"), &package)?;
                progress(60, &format!("正在安装{}…", self.name));
                self.commit_files(
                    &mut receipt,
                    files,
                    &package,
                    wanxiang::fingerprint(&archive)?.0,
                )?;
                Ok(receipt)
            })
            .await
            .map_err(|e| format!("{}安装任务失败：{e}", self.name))?
        }
        .await;
        scope.finish(result)
    }

    #[cfg(test)]
    pub(crate) async fn manage<Install, InstallFuture>(
        &self,
        core: &Core,
        installed: bool,
        host: &impl SchemeHost,
        install_package: Install,
    ) -> Result<Status, CoreError>
    where
        Install: FnOnce(InstallReceipt) -> InstallFuture,
        InstallFuture: std::future::Future<Output = Result<InstallReceipt, String>>,
    {
        self.manage_inner(core, installed, false, host, install_package)
            .await
    }

    pub(crate) async fn manage_interactive<Install, InstallFuture>(
        &self,
        core: &Core,
        installed: bool,
        host: &impl SchemeHost,
        install_package: Install,
    ) -> Result<Status, CoreError>
    where
        Install: FnOnce(InstallReceipt) -> InstallFuture,
        InstallFuture: std::future::Future<Output = Result<InstallReceipt, String>>,
    {
        self.manage_inner(core, installed, true, host, install_package)
            .await
    }

    async fn manage_inner<Install, InstallFuture>(
        &self,
        core: &Core,
        installed: bool,
        defer_multi_schema: bool,
        host: &impl SchemeHost,
        install_package: Install,
    ) -> Result<Status, CoreError>
    where
        Install: FnOnce(InstallReceipt) -> InstallFuture,
        InstallFuture: std::future::Future<Output = Result<InstallReceipt, String>>,
    {
        let result: Result<_, String> = async {
            let root = host.user_root()?;
            crate::package_migration::ensure_before_write(core, &root).await.map_err(|error| error.to_string())?;
            let mut receipt = InstallReceipt::new(&root)?;
            receipt.attach_store(core, self.id)?;
            if installed {
                let receipt = install_package(receipt).await?;
                if !receipt
                    .deploy_downloaded_package(core, self.id, self.name, defer_multi_schema, host)
                    .await?
                {
                    let mut status = self.status(core, &root).map_err(|error| error.to_string())?;
                    status.deployed = false;
                    return Ok(status);
                }
            } else {
                receipt.uninstall_isolated(core, self.id, host).await?;
                receipt.finish()?;
            }
            self.emit_completed(core, installed);
            self.status(core, &root).map_err(|error| error.to_string())
        }
        .await;
        result.map_err(CoreError::Other)
    }

    pub(crate) async fn reinstall_store_only(
        &'static self,
        core: &Core,
        root: &Path,
        package: impl std::future::Future<Output = Result<RemotePackage, String>>,
    ) -> Result<(), String> {
        let mut receipt = InstallReceipt::new(root)?;
        receipt.attach_store(core, self.id)?;
        let mut receipt = self.install_receipt(core, receipt, package, |_, _| {}).await?;
        receipt.commit_store(true)?;
        receipt.finish()
    }

    fn emit_completed(&self, core: &Core, installed: bool) {
        core.emit(CoreEvent::InstallProgress(InstallProgress {
            stage: "done".into(),
            percent: 100,
            message: if installed {
                format!("{}已安装并部署", self.name)
            } else {
                format!("{}已卸载，保留用户自定义和学习记录", self.name)
            },
        }));
    }
}
