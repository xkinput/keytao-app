use crate::{
    Core, CoreError,
    package_fs::{self, context},
    packages::{InstalledPackageInfo, PackageMeta, excluded_from_manifest, safe_path, sha256_reader},
};
use serde::{Deserialize, Serialize};
use keytao_core::engine_choice::{PACKAGE_KEY, PackageEngine};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeSet,
    fs,
    io::{self, BufReader, Read, Seek, Write},
    path::{Path, PathBuf},
};

pub(crate) enum Staging {
    Metadata,
    ImportArchive,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct PackageFile {
    pub(crate) path: String,
    pub(crate) sha256: String,
    pub(crate) size: u64,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct StoredPackage {
    pub(crate) key: String,
    pub(crate) origin: Option<String>,
    pub(crate) installed_at: u64,
    pub(crate) files: Vec<PackageFile>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) import_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) variant: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) grammar: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) addon_manifest: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) selected_schemas: Option<Vec<String>>,
    #[serde(flatten)]
    pub(crate) meta: PackageMeta,
}

tokio::task_local! {
    pub(crate) static REPAIR_SOURCE_KEY: String;
}

pub(crate) fn source_import_id(
    key: &str,
    previous: Option<&StoredPackage>,
) -> Result<Option<String>, CoreError> {
    if REPAIR_SOURCE_KEY
        .try_with(|repair| repair == key)
        .unwrap_or(false)
    {
        return Ok(previous.and_then(|stored| stored.import_id.clone()));
    }
    let mut bytes = [0; 16];
    getrandom::fill(&mut bytes).map_err(|error| CoreError::Other(error.to_string()))?;
    Ok(Some(format!("{:032x}", u128::from_be_bytes(bytes))))
}

enum ArchiveImportId {
    NewSource,
    Keep(Option<String>),
}

pub(crate) struct PackageStage(pub(crate) PathBuf);

impl Drop for PackageStage {
    fn drop(&mut self) {
        let _ = package_fs::remove_dir_all(&self.0);
    }
}

pub(crate) struct StagingFile {
    file: tempfile::NamedTempFile,
    _stage: PackageStage,
}

impl std::ops::Deref for StagingFile {
    type Target = tempfile::NamedTempFile;
    fn deref(&self) -> &Self::Target {
        &self.file
    }
}

impl std::ops::DerefMut for StagingFile {
    fn deref_mut(&mut self) -> &mut Self::Target {
        &mut self.file
    }
}

impl Write for StagingFile {
    fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
        self.file
            .write(bytes)
            .map_err(|error| context("写入", self.file.path(), error))
    }
    fn flush(&mut self) -> std::io::Result<()> {
        self.file
            .flush()
            .map_err(|error| context("刷新", self.file.path(), error))
    }
}

impl StagingFile {
    pub(crate) fn persist(
        self,
        path: impl AsRef<Path>,
    ) -> Result<fs::File, tempfile::PersistError> {
        let path = path.as_ref();
        if let Err(error) = package_fs::clear_readonly(path) {
            return Err(tempfile::PersistError {
                error,
                file: self.file,
            });
        }
        let source =
            std::path::absolute(self.file.path()).unwrap_or_else(|_| self.file.path().to_owned());
        self.file.persist(path).map_err(|mut error| {
            error.error = context(&format!("重命名 {} →", source.display()), path, error.error);
            error
        })
    }
}

pub(crate) struct PackageStore<'a> {
    core: &'a Core,
}

impl<'a> PackageStore<'a> {
    pub(crate) fn new(core: &'a Core) -> Self {
        Self { core }
    }

    pub(crate) fn root(&self) -> PathBuf {
        keytao_core::package_store::root(&self.core.env().data_dir)
    }

    pub(crate) fn checked_root(&self) -> Result<PathBuf, CoreError> {
        let dir = self.root();
        if fs::symlink_metadata(&dir).is_ok_and(|meta| meta.file_type().is_symlink()) {
            return Err(CoreError::Other(
                "Package store must not be a symlink".into(),
            ));
        }
        Ok(dir)
    }

    pub(crate) fn package_path(&self, key: &str) -> PathBuf {
        self.root()
            .join(if crate::scheme::is_local_scheme_key(key) {
                "local"
            } else {
                "cloud"
            })
            .join(key)
    }

    pub(crate) fn metadata_path(&self, key: &str) -> PathBuf {
        self.package_path(key).join("package.json")
    }

    pub(crate) fn addon_path(&self, id: &str) -> PathBuf {
        self.root().join("addons").join(id)
    }

    pub(crate) fn checked_addon_path(&self, id: &str) -> Result<PathBuf, CoreError> {
        if !crate::addon_store::IDS.contains(&id) {
            return Err(CoreError::Other("Unknown add-on package".into()));
        }
        safe_path(&self.checked_root()?, &format!("addons/{id}")).map_err(CoreError::Other)?;
        Ok(self.addon_path(id))
    }

    #[cfg(test)]
    pub(crate) fn addon_stage(&self) -> Result<tempfile::TempDir, CoreError> {
        let root = self.staging_root()?;
        Ok(tempfile::tempdir_in(&root).map_err(|error| context("创建临时目录", &root, error))?)
    }

    pub(crate) fn recover_addon(&self, id: &str) -> Result<(), CoreError> {
        let destination = self.checked_addon_path(id)?;
        Self::recover_addon_at(&destination, id)
    }

    pub(crate) fn recover_addon_at(destination: &Path, id: &str) -> Result<(), CoreError> {
        let old = destination.with_file_name(format!(".old-{id}"));
        safe_path(destination.parent().unwrap(), &format!(".old-{id}"))
            .map_err(CoreError::Other)?;
        if !old
            .try_exists()
            .map_err(|error| context("读取文件属性", &old, error))?
        {
            return Ok(());
        }
        if destination
            .try_exists()
            .map_err(|error| context("读取文件属性", destination, error))?
            && crate::addon_store::validate_directory(&destination, id).is_ok()
        {
            package_fs::remove_dir_all(&old)?;
        } else {
            if destination
                .try_exists()
                .map_err(|error| context("读取文件属性", destination, error))?
            {
                package_fs::remove_dir_all(destination)?;
            }
            package_fs::rename(&old, destination)?;
        }
        Ok(())
    }

    pub(crate) fn publish_addon_at(
        destination: &Path,
        id: &str,
        stage: &Path,
    ) -> Result<(), CoreError> {
        Self::recover_addon_at(destination, id)?;
        crate::addon_store::validate_directory(stage, id)?;
        sync_package_directories(stage)?;
        let parent = destination.parent().unwrap();
        fs::create_dir_all(parent).map_err(|error| context("创建目录", parent, error))?;
        publish_directory(destination, stage, package_fs::rename)
    }

    pub(crate) fn checked_package_path(&self, key: &str) -> Result<PathBuf, CoreError> {
        crate::scheme::validate_scheme_key(key).map_err(CoreError::Other)?;
        self.checked_root()?;
        let namespace = if crate::scheme::is_local_scheme_key(key) {
            "local"
        } else {
            "cloud"
        };
        safe_path(&self.root(), &format!("{namespace}/{key}")).map_err(CoreError::Other)
    }

    pub(crate) fn read_metadata_bytes(&self, key: &str) -> std::io::Result<Vec<u8>> {
        let path = self
            .checked_metadata_path(key)
            .map_err(std::io::Error::other)?;
        fs::read(&path).map_err(|error| context("读取", &path, error))
    }

    pub(crate) fn checked_metadata_path(&self, key: &str) -> Result<PathBuf, CoreError> {
        safe_path(&self.checked_package_path(key)?, "package.json").map_err(CoreError::Other)
    }

    #[cfg(test)]
    pub(crate) fn active_manifest_path(&self) -> PathBuf {
        keytao_core::package_store::active_manifest(&self.core.env().data_dir)
    }

    pub(crate) fn checked_activation_path(&self) -> Result<PathBuf, CoreError> {
        safe_path(&self.checked_root()?, "activation.json").map_err(CoreError::Other)
    }

    fn staging_root(&self) -> Result<PathBuf, CoreError> {
        self.checked_root()?;
        let path = safe_path(&self.root(), ".staging").map_err(CoreError::Other)?;
        fs::create_dir_all(&path).map_err(|error| context("创建目录", &path, error))?;
        Ok(path)
    }

    pub(crate) fn staging_file(&self, staging: Staging) -> std::io::Result<StagingFile> {
        let prefix = match staging {
            Staging::Metadata => ".meta-",
            Staging::ImportArchive => ".import-",
        };
        let stage = self.stage().map_err(std::io::Error::other)?;
        let file = tempfile::Builder::new()
            .prefix(prefix)
            .tempfile_in(&stage.0)
            .map_err(|error| context("创建临时文件", &stage.0, error))?;
        Ok(StagingFile {
            file,
            _stage: stage,
        })
    }

    pub(crate) fn stage(&self) -> Result<PackageStage, CoreError> {
        let root = self.staging_root()?;
        let temporary =
            tempfile::tempdir_in(&root).map_err(|error| context("创建临时目录", &root, error))?;
        let digest = sha256_reader(temporary.path().as_os_str().as_encoded_bytes())?;
        let name = format!(
            "{}-{}-4{}-a{}-{}",
            &digest[..8],
            &digest[8..12],
            &digest[13..16],
            &digest[17..20],
            &digest[20..32]
        );
        let destination = root.join(name);
        package_fs::rename(temporary.path(), &destination)?;
        Ok(PackageStage(destination))
    }

    pub(crate) fn read_meta(&self, key: &str) -> Result<Option<PackageMeta>, CoreError> {
        let _guard = self
            .core
            .pending_package
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let path = self.checked_metadata_path(key).map_err(io::Error::other)?;
        Self::read_meta_at(&path, key)
    }

    pub(crate) fn read_meta_at(path: &Path, key: &str) -> Result<Option<PackageMeta>, CoreError> {
        let bytes = match fs::read(path) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(context("读取", path, error).into()),
        };
        let stored: StoredPackage = serde_json::from_slice(&bytes)?;
        validate_metadata(key, &stored)?;
        Ok(Some(stored.meta))
    }

    pub(crate) fn read_files_at(
        path: &Path,
        key: &str,
    ) -> Result<(Vec<(String, Vec<u8>)>, PackageMeta), CoreError> {
        Self::read_files_at_inner(path, key, false)
    }

    #[cfg(test)]
    pub(crate) fn read_lua_files_at(
        path: &Path,
        key: &str,
    ) -> Result<(Vec<(String, Vec<u8>)>, PackageMeta), CoreError> {
        Self::read_files_at_inner(path, key, true)
    }

    fn read_files_at_inner(
        path: &Path,
        key: &str,
        lua_only: bool,
    ) -> Result<(Vec<(String, Vec<u8>)>, PackageMeta), CoreError> {
        let (stored, paths) = Self::file_inventory_at(path, key, lua_only)?;
        let entries = stored
            .files
            .into_iter()
            .zip(paths)
            .map(|(file, path)| {
                let bytes = Self::read_verified_file(&path, &file)?;
                Ok((file.path, bytes))
            })
            .collect::<Result<_, CoreError>>()?;
        Ok((entries, stored.meta))
    }

    pub(crate) fn read_stored_at(path: &Path, key: &str) -> Result<StoredPackage, CoreError> {
        let metadata_path = safe_path(path, "package.json").map_err(CoreError::Other)?;
        let stored: StoredPackage = serde_json::from_slice(
            &fs::read(&metadata_path).map_err(|error| context("读取", &metadata_path, error))?,
        )?;
        validate_metadata(key, &stored)?;
        Ok(stored)
    }

    pub(crate) fn file_inventory_at(
        path: &Path,
        key: &str,
        lua_only: bool,
    ) -> Result<(StoredPackage, Vec<PathBuf>), CoreError> {
        let metadata_path = safe_path(path, "package.json").map_err(CoreError::Other)?;
        let mut stored: StoredPackage = serde_json::from_slice(
            &fs::read(&metadata_path).map_err(|error| context("读取", &metadata_path, error))?,
        )?;
        validate_metadata(key, &stored)?;
        if lua_only {
            stored.files.retain(|entry| entry.path == "rime.lua" || entry.path.starts_with("lua/"));
            if stored.files.is_empty() {
                return Ok((stored, Vec::new()));
            }
        }
        let root = safe_path(path, "files").map_err(CoreError::Other)?;
        let mut expected = BTreeSet::new();
        let mut entries = Vec::with_capacity(stored.files.len());
        let mut total = 0u64;
        for entry in &stored.files {
            if !expected.insert(entry.path.clone()) {
                return Err(CoreError::Other("Duplicate package file".into()));
            }
            let path = safe_path(&root, &entry.path).map_err(CoreError::Other)?;
            let metadata = fs::symlink_metadata(&path)
                .map_err(|error| context("读取文件属性", &path, error))?;
            total = total.saturating_add(metadata.len());
            if !metadata.is_file() || metadata.len() != entry.size || total > 512 * 1024 * 1024 {
                return Err(CoreError::Other("Package file size mismatch".into()));
            }
            entries.push(path);
        }
        let mut actual = BTreeSet::new();
        collect_files(&root, &root, &mut actual, lua_only)?;
        if actual != expected {
            return Err(CoreError::Other("Package file count mismatch".into()));
        }
        Ok((stored, entries))
    }

    pub(crate) fn read_verified_file(path: &Path, file: &PackageFile) -> Result<Vec<u8>, CoreError> {
        let mut bytes = Vec::new();
        fs::File::open(path)
            .and_then(|input| input.take(file.size.saturating_add(1)).read_to_end(&mut bytes))
            .map_err(|error| context("读取", path, error))?;
        if bytes.len() as u64 != file.size || sha256_reader(bytes.as_slice())? != file.sha256 {
            return Err(CoreError::Other("Package file checksum mismatch".into()));
        }
        Ok(bytes)
    }

    pub(crate) fn with_source_inventory<T>(
        &self,
        key: &str,
        read: impl FnOnce(StoredPackage, Vec<PathBuf>) -> Result<T, CoreError>,
    ) -> Result<T, CoreError> {
        let _guard;
        let (stored, paths) = if crate::package_schemas::is_addon_package_key(key) {
            _guard = crate::addon_store::operation();
            self.recover_addon(key)?;
            crate::addon_store::file_inventory(&self.checked_addon_path(key)?, key)?
        } else {
            _guard = self.core.pending_package.lock().unwrap_or_else(|error| error.into_inner());
            Self::file_inventory_at(&self.checked_package_path(key)?, key, false)?
        };
        read(stored, paths)
    }

    pub(crate) fn verify_file(path: &Path, file: &PackageFile) -> Result<(), CoreError> {
        let input = fs::File::open(path).map_err(|error| context("打开文件", path, error))?;
        let mut input = BufReader::new(input.take(file.size.saturating_add(1)));
        let mut digest = Sha256::new();
        let size = io::copy(&mut input, &mut digest)
            .map_err(|error| context("读取文件校验和", path, error))?;
        if size != file.size || format!("{:x}", digest.finalize()) != file.sha256 {
            return Err(CoreError::Other("Package file checksum mismatch".into()));
        }
        Ok(())
    }

    fn verify_files_at(path: &Path, key: &str) -> Result<(), CoreError> {
        let (stored, paths) = Self::file_inventory_at(path, key, false)?;
        for (file, path) in stored.files.iter().zip(paths) {
            Self::verify_file(&path, file)?;
        }
        Ok(())
    }

    pub(crate) fn read_files(
        &self,
        key: &str,
    ) -> Result<(Vec<(String, Vec<u8>)>, PackageMeta), CoreError> {
        let _guard = self
            .core
            .pending_package
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        Self::read_files_at(&self.checked_package_path(key)?, key)
    }

    #[cfg(test)]
    pub(crate) fn read_lua_files(
        &self,
        key: &str,
    ) -> Result<(Vec<(String, Vec<u8>)>, PackageMeta), CoreError> {
        let _guard = self
            .core
            .pending_package
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        Self::read_lua_files_at(&self.checked_package_path(key)?, key)
    }

    pub(crate) fn write_archive(
        &self,
        reader: impl Read + Seek,
        meta: &PackageMeta,
        origin: Option<&str>,
    ) -> Result<(), CoreError> {
        self.write_archive_with(
            reader,
            meta,
            origin,
            false,
            ArchiveImportId::NewSource,
            package_fs::rename,
        )
    }

    pub(crate) fn write_archive_with_import_id(
        &self,
        reader: impl Read + Seek,
        meta: &PackageMeta,
        origin: Option<&str>,
        import_id: Option<String>,
    ) -> Result<(), CoreError> {
        self.write_archive_with(
            reader,
            meta,
            origin,
            false,
            ArchiveImportId::Keep(import_id),
            package_fs::rename,
        )
    }

    pub(crate) fn write_downloaded_archive(
        &self,
        reader: impl Read + Seek,
        meta: &PackageMeta,
        origin: Option<&str>,
    ) -> Result<(), CoreError> {
        self.write_archive_with(
            reader,
            meta,
            origin,
            true,
            ArchiveImportId::NewSource,
            package_fs::rename,
        )
    }

    fn write_archive_with(
        &self,
        reader: impl Read + Seek,
        meta: &PackageMeta,
        origin: Option<&str>,
        downloaded: bool,
        import_id: ArchiveImportId,
        rename_new: impl FnOnce(&Path, &Path) -> std::io::Result<()>,
    ) -> Result<(), CoreError> {
        let destination = self.checked_package_path(&meta.scheme_key)?;
        let stage = self.stage()?;
        let files_root = stage.0.join("files");
        fs::create_dir(&files_root).map_err(|error| context("创建目录", &files_root, error))?;
        let mut archive =
            zip::ZipArchive::new(reader).map_err(|error| CoreError::Other(error.to_string()))?;
        if archive.len() > 10_000 {
            return Err(CoreError::Other("Package contains too many files".into()));
        }
        let mut files = Vec::new();
        let mut names = BTreeSet::new();
        let mut selected = Vec::new();
        let mut total = 0u64;
        for index in 0..archive.len() {
            let entry = archive
                .by_index(index)
                .map_err(|error| CoreError::Other(error.to_string()))?;
            let is_dir = entry.is_dir() || entry.name().ends_with('/');
            let relative = entry.name().trim_end_matches('/').to_owned();
            crate::packages::validate_relative(&relative).map_err(CoreError::Other)?;
            if entry.is_symlink()
                || entry
                    .unix_mode()
                    .is_some_and(|mode| mode & 0o170000 == 0o120000)
            {
                return Err(CoreError::Other("Package contains a symlink".into()));
            }
            if is_dir {
                continue;
            }
            if crate::generic_rime::is_excluded_path(&relative) {
                crate::generic_rime::log_skipped_file(&meta.scheme_key, &relative, "excluded");
                continue;
            }
            if !names.insert(relative.to_lowercase()) {
                return Err(CoreError::Other(format!(
                    "Package contains case-insensitive duplicate path: {relative}"
                )));
            }
            let expected_size = entry.size();
            total = total.saturating_add(expected_size);
            if total > 512 * 1024 * 1024 {
                return Err(CoreError::Other("Expanded package is too large".into()));
            }
            let target = safe_path(&files_root, &relative).map_err(CoreError::Other)?;
            selected.push((index, relative, target, expected_size));
        }
        for (index, relative, target, expected_size) in selected {
            let entry = archive
                .by_index(index)
                .map_err(|error| CoreError::Other(error.to_string()))?;
            let parent = target.parent().unwrap();
            fs::create_dir_all(parent).map_err(|error| context("创建目录", parent, error))?;
            let mut output =
                fs::File::create(&target).map_err(|error| context("创建文件", &target, error))?;
            package_fs::clear_readonly(&target)?;
            let size = std::io::copy(&mut entry.take(expected_size + 1), &mut output)
                .map_err(|error| context("解压写入", &target, error))?;
            if size != expected_size {
                return Err(CoreError::Other("Package file size mismatch".into()));
            }
            output
                .sync_all()
                .map_err(|error| context("同步文件", &target, error))?;
            files.push(PackageFile {
                path: relative,
                sha256: sha256_reader(
                    fs::File::open(&target).map_err(|error| context("打开文件", &target, error))?,
                )
                .map_err(|error| context("读取文件校验和", &target, error))?,
                size: expected_size,
            });
        }
        files.sort_by(|a, b| a.path.cmp(&b.path));
        let previous = self.read_metadata_bytes(&meta.scheme_key).ok()
            .map(|bytes| serde_json::from_slice::<StoredPackage>(&bytes))
            .transpose()?;
        let selected_schemas = previous.as_ref().and_then(|stored| stored.selected_schemas.as_ref())
            .map(|selected| {
                let incoming = files.iter()
                    .filter(|file| crate::package_schemas::is_schema_config(&file.path))
                    .map(|file| Ok((file.path.clone(), fs::read(files_root.join(&file.path))?)))
                    .collect::<Result<Vec<_>, CoreError>>()?;
                crate::package_schemas::reconcile_selection(
                    &meta.scheme_key, &incoming, selected,
                    &previous.as_ref().unwrap().files.iter().map(|file| file.path.clone()).collect::<Vec<_>>(),
                )
            }).transpose()?;
        let mut meta: PackageMeta = serde_json::from_value(serde_json::to_value(meta)?)?;
        if downloaded {
            meta.manifest = files
                .iter()
                .filter(|file| !excluded_from_manifest(&file.path))
                .map(|file| (file.path.clone(), file.sha256.clone()))
                .collect();
        }
        if let Some(previous) = previous.as_ref() {
            meta.engine = previous.meta.engine;
        }
        let stored = StoredPackage {
            key: meta.scheme_key.clone(),
            import_id: match import_id {
                ArchiveImportId::NewSource => {
                    source_import_id(&meta.scheme_key, previous.as_ref())?
                }
                ArchiveImportId::Keep(import_id) => import_id,
            },
            origin: origin.map(str::to_owned).or_else(|| previous.and_then(|stored| stored.origin)),
            installed_at: meta.installed_at_unix,
            files,
            variant: None,
            grammar: None,
            addon_manifest: None,
            selected_schemas,
            meta,
        };
        let meta = &stored.meta;
        validate_metadata(&meta.scheme_key, &stored)?;
        let metadata_path = stage.0.join("package.json");
        let mut metadata = fs::File::create(&metadata_path)
            .map_err(|error| context("创建文件", &metadata_path, error))?;
        package_fs::clear_readonly(&metadata_path)?;
        serde_json::to_writer_pretty(&mut metadata, &stored).map_err(|error| {
            CoreError::Other(format!("写入 {} 失败：{error}", metadata_path.display()))
        })?;
        metadata
            .sync_all()
            .map_err(|error| context("同步文件", &metadata_path, error))?;
        // Windows refuses to rename a directory while any file beneath it is open.
        drop(metadata);
        Self::verify_files_at(&stage.0, &meta.scheme_key)?;
        sync_package_directories(&stage.0)?;
        let parent = destination.parent().unwrap();
        fs::create_dir_all(parent).map_err(|error| context("创建目录", parent, error))?;
        sync_directory(&self.root())?;
        self.recover_old(&meta.scheme_key)?;
        crate::libjd::preserve_imported_dictionary(&self.core.env().data_dir, &meta.scheme_key)?;
        publish_directory(&destination, &stage.0, rename_new)
    }

    pub(crate) fn recover_old(&self, key: &str) -> Result<(), CoreError> {
        let destination = self.checked_package_path(key)?;
        let old = destination.with_file_name(format!(".old-{key}"));
        if !old
            .try_exists()
            .map_err(|error| context("读取文件属性", &old, error))?
        {
            return Ok(());
        }
        safe_path(
            destination.parent().unwrap(),
            old.file_name().unwrap().to_str().unwrap(),
        )
        .map_err(CoreError::Other)?;
        if destination
            .try_exists()
            .map_err(|error| context("读取文件属性", &destination, error))?
            && Self::verify_files_at(&destination, key).is_ok()
        {
            package_fs::remove_dir_all(&old)?;
        } else {
            if destination
                .try_exists()
                .map_err(|error| context("读取文件属性", &destination, error))?
            {
                package_fs::remove_dir_all(&destination)?;
            }
            package_fs::rename(&old, &destination)?;
        }
        Ok(())
    }

    pub(crate) fn remove(&self, key: &str) -> Result<(), CoreError> {
        self.remove_with(key, package_fs::remove_dir_all)
    }

    fn remove_with(
        &self,
        key: &str,
        delete: impl FnOnce(&Path) -> std::io::Result<()>,
    ) -> Result<(), CoreError> {
        let (_guard, _legacy_snow_guard) = loop {
            let guard = self.core.pending_package.lock().unwrap_or_else(|error| error.into_inner());
            if key != crate::rime_snow::SCHEMA_ID {
                break (guard, None);
            }
            if let Some(addon) = crate::addon_store::try_snow_removal_lock() {
                break (guard, Some(addon));
            }
            drop(guard);
            drop(crate::addon_store::operation());
        };
        let destination = self.checked_package_path(key)?;
        let dictionary = crate::libjd::converted_package_directory(&self.core.env().data_dir, key)
            .map_err(CoreError::Other)?;
        let tombstone = self.stage()?;
        let mut paths = vec![
            (destination.with_file_name(format!(".old-{key}")), "old"),
            (destination.clone(), "package"),
            (dictionary, "converted"),
        ];
        if key == crate::rime_snow::SCHEMA_ID {
            let addon = self.checked_addon_path(key)?;
            let old = safe_path(addon.parent().unwrap(), &format!(".old-{key}"))
                .map_err(CoreError::Other)?;
            paths.extend([(addon, "legacy-addon"), (old, "old-legacy-addon")]);
        }
        let mut moved = Vec::new();
        let unpublish = (|| -> Result<(), CoreError> {
            for (path, name) in &paths {
                let staged = tombstone.0.join(name);
                match package_fs::rename(path, &staged) {
                    Ok(()) => moved.push((path, staged)),
                    Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                    Err(error) => return Err(error.into()),
                }
            }
            sync_directory(&tombstone.0)?;
            sync_directory(tombstone.0.parent().unwrap())?;
            for (original, _) in &moved {
                sync_directory(original.parent().unwrap())?;
            }
            self.core.update_state(|state| {
                state.installed_packages.remove(key);
                if state.active_scheme.as_deref() == Some(key) {
                    state.active_scheme = None;
                }
            })
        })();
        if let Err(error) = unpublish {
            for (original, staged) in moved.into_iter().rev() {
                if let Err(restore) = package_fs::rename(&staged, original) {
                    let backup = tombstone.0.clone();
                    std::mem::forget(tombstone);
                    return Err(CoreError::Other(format!(
                        "{error}; restore package: {restore}; backup: {}", backup.display()
                    )));
                }
            }
            return Err(error);
        }
        // The removal is committed. Drop and the startup sweep retry private staging cleanup.
        crate::package_schemas::remove_word_support_cache(self.core, key);
        crate::component_versions::invalidate_external_version_cache();
        if let Err(error) = delete(&tombstone.0)
            .and_then(|()| sync_directory(tombstone.0.parent().unwrap()))
        {
            tracing::warn!(%error, package = key, "Package staging cleanup deferred");
        }
        Ok(())
    }

    #[cfg(test)]
    pub(crate) fn export_archive(
        &self,
        key: &str,
    ) -> Result<(StagingFile, PackageMeta), CoreError> {
        let (entries, meta) = self.read_files(key)?;
        let stage = self.stage()?;
        let file = tempfile::Builder::new()
            .prefix(&format!("{key}-"))
            .suffix(".zip")
            .tempfile_in(&stage.0)?;
        let mut temporary = StagingFile {
            file,
            _stage: stage,
        };
        {
            let mut archive = zip::ZipWriter::new(temporary.as_file_mut());
            for (path, bytes) in entries {
                archive
                    .start_file(path, zip::write::SimpleFileOptions::default())
                    .map_err(|error| CoreError::Other(error.to_string()))?;
                archive.write_all(&bytes)?;
            }
            archive
                .finish()
                .map_err(|error| CoreError::Other(error.to_string()))?;
        }
        temporary.as_file_mut().rewind()?;
        Ok((temporary, meta))
    }

    pub(crate) fn migrate(&self) -> Result<(), CoreError> {
        let _guard = self
            .core
            .pending_package
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        let root = self.checked_root()?;
        if !root
            .try_exists()
            .map_err(|error| context("读取文件属性", &root, error))?
        {
            return Ok(());
        }
        let staging = root.join(".staging");
        match fs::symlink_metadata(&staging) {
            Ok(metadata) if metadata.is_dir() && !metadata.file_type().is_symlink() => {
                package_fs::remove_dir_all(&staging)?;
            }
            Ok(_) => package_fs::remove_file(&staging)?,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(context("读取文件属性", &staging, error).into()),
        }
        for namespace in ["cloud", "local"] {
            let directory = safe_path(&root, namespace).map_err(CoreError::Other)?;
            if directory.exists() {
                for entry in fs::read_dir(&directory)
                    .map_err(|error| context("读取目录", &directory, error))?
                {
                    let name = entry
                        .map_err(|error| context("读取目录项", &directory, error))?
                        .file_name();
                    if let Some(key) = name.to_str().and_then(|name| name.strip_prefix(".old-")) {
                        self.recover_old(key)?;
                    }
                }
            }
        }
        for entry in fs::read_dir(&root).map_err(|error| context("读取目录", &root, error))? {
            let entry = entry.map_err(|error| context("读取目录项", &root, error))?;
            let name = entry.file_name();
            let Some(key) = name.to_str().and_then(|name| name.strip_suffix(".json")) else {
                continue;
            };
            if crate::scheme::validate_scheme_key(key).is_ok()
                && !root
                    .join(format!("{key}.zip"))
                    .try_exists()
                    .map_err(|error| {
                        context("读取文件属性", &root.join(format!("{key}.zip")), error)
                    })?
                && Self::verify_files_at(&self.checked_package_path(key)?, key).is_ok()
            {
                let path = safe_path(&root, &format!("{key}.json")).map_err(CoreError::Other)?;
                let legacy: PackageMeta = serde_json::from_slice(
                    &fs::read(&path).map_err(|error| context("读取", &path, error))?,
                )?;
                if legacy.scheme_key == key {
                    package_fs::remove_file(&path)?;
                }
            }
        }
        let marker = safe_path(&root, ".layout-v2").map_err(CoreError::Other)?;
        if marker.exists() {
            return Ok(());
        }
        let mut failed = false;
        for entry in fs::read_dir(&root).map_err(|error| context("读取目录", &root, error))? {
            let entry = entry.map_err(|error| context("读取目录项", &root, error))?;
            let name = entry.file_name();
            let Some(key) = name.to_str().and_then(|name| name.strip_suffix(".zip")) else {
                continue;
            };
            let result = (|| {
                crate::scheme::validate_scheme_key(key).map_err(CoreError::Other)?;
                let zip_path = safe_path(&root, &format!("{key}.zip")).map_err(CoreError::Other)?;
                let json_path =
                    safe_path(&root, &format!("{key}.json")).map_err(CoreError::Other)?;
                let installed = Self::verify_files_at(&self.checked_package_path(key)?, key).is_ok();
                let metadata = match fs::read(&json_path) {
                    Ok(bytes) => Some(bytes),
                    // A published directory is authoritative, including updates after migration.
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound && installed => None,
                    Err(error) => return Err(context("读取", &json_path, error).into()),
                };
                if let Some(metadata) = &metadata {
                    let meta: PackageMeta = serde_json::from_slice(metadata)?;
                    if meta.scheme_key != key
                        || sha256_reader(
                            fs::File::open(&zip_path)
                                .map_err(|error| context("打开文件", &zip_path, error))?,
                        )
                        .map_err(|error| context("读取文件校验和", &zip_path, error))?
                            != meta.zip_sha256
                    {
                        return Err(CoreError::Other("Legacy package checksum mismatch".into()));
                    }
                    if !installed {
                        let report_path = safe_path(&root, &format!("{key}.migration-error.json"))
                            .map_err(CoreError::Other)?;
                        if fs::read(report_path)
                            .ok()
                            .and_then(|bytes| {
                                serde_json::from_slice::<serde_json::Value>(&bytes).ok()
                            })
                            .is_some_and(|report| {
                                report["status"] == "rejected"
                                    && report["archive_sha256"] == meta.zip_sha256
                            })
                        {
                            return Ok(());
                        }
                        self.write_archive_with_import_id(
                            fs::File::open(&zip_path)
                                .map_err(|error| context("打开文件", &zip_path, error))?,
                            &meta,
                            None,
                            None,
                        )?;
                    }
                }
                // Keep the archive until the new directory has passed a complete read-back.
                Self::verify_files_at(&self.checked_package_path(key)?, key)?;
                match package_fs::remove_file(&json_path) {
                    Ok(()) => {}
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
                    Err(error) => return Err(error.into()),
                }
                if let Err(error) = package_fs::remove_file(&zip_path) {
                    if let Some(metadata) = metadata {
                        if let Err(restore) = fs::write(&json_path, metadata)
                            .map_err(|error| context("写入", &json_path, error))
                        {
                            tracing::warn!(%restore, "Legacy metadata cleanup will resume from published package");
                        }
                    }
                    return Err(error.into());
                }
                Ok::<_, CoreError>(())
            })();
            if let Err(error) = result {
                if matches!(&error, CoreError::Other(message) if message.starts_with("Package contains case-insensitive duplicate path:"))
                {
                    let report_path = safe_path(&root, &format!("{key}.migration-error.json"))
                        .map_err(CoreError::Other)?;
                    let mut report = self.staging_file(Staging::Metadata)?;
                    let zip_path = root.join(format!("{key}.zip"));
                    let archive_sha256 = sha256_reader(
                        fs::File::open(&zip_path)
                            .map_err(|error| context("打开文件", &zip_path, error))?,
                    )
                    .map_err(|error| context("读取文件校验和", &zip_path, error))?;
                    serde_json::to_writer_pretty(
                        &mut report,
                        &serde_json::json!({
                            "key": key,
                            "error": error.to_string(),
                            "archive": format!("{key}.zip"),
                            "archive_sha256": archive_sha256,
                            "status": "rejected",
                            "recovery": "Rename duplicate paths and import the package again. The original archive and metadata have been retained.",
                        }),
                    )?;
                    report
                        .as_file()
                        .sync_all()
                        .map_err(|error| context("同步文件", report.path(), error))?;
                    report
                        .persist(report_path)
                        .map_err(|error| CoreError::Io(error.error))?;
                    sync_directory(&root)?;
                    tracing::warn!(%key, %error, "Legacy package rejected; see migration-error.json report");
                    continue;
                }
                failed = true;
                tracing::warn!(%key, %error, "Package migration deferred; legacy archive retained");
            }
        }
        if !failed {
            let mut temporary = self.staging_file(Staging::Metadata)?;
            temporary.write_all(b"2\n")?;
            temporary
                .as_file()
                .sync_all()
                .map_err(|error| context("同步文件", temporary.path(), error))?;
            temporary
                .persist(marker)
                .map_err(|error| CoreError::Io(error.error))?;
            sync_directory(&root)?;
        }
        Ok(())
    }

    pub(crate) fn list_installed_packages(&self) -> Result<Vec<InstalledPackageInfo>, CoreError> {
        self.checked_root()?;
        let core = self.core;
        let state = core.state();
        Ok(state.installed_packages.into_iter().filter_map(|(scheme_key, package)| {
            let has_package_zip = self.checked_package_path(&scheme_key).is_ok_and(|path| path.is_dir());
            let meta = if crate::scheme::validate_scheme_key(&scheme_key).is_ok() {
                match self.read_meta(&scheme_key) {
                    Ok(meta) => meta,
                    Err(error) => {
                        tracing::warn!(%scheme_key, %error, "Skipping unreadable package metadata");
                        return None;
                    }
                }
            } else { None };
            let active = state.active_scheme.as_deref() == Some(&scheme_key);
            let git = meta.as_ref().and_then(|meta| meta.git.clone());
            Some(InstalledPackageInfo {
                logo_path: if has_package_zip {
                    crate::packages::package_logos::package_logo_path(core, &scheme_key).map(|path| path.to_string_lossy().into_owned())
                } else { None },
                active,
                in_use: active,
                supports_user_words: crate::package_schemas::supports_user_words(core, &scheme_key).unwrap_or_else(|error| {
                    tracing::warn!(%scheme_key, %error, "Cannot read user dictionary support");
                    false
                }),
                scheme_key,
                engine: PackageEngine::Rime.as_str().into(),
                version: package.version,
                has_package_zip,
                source: meta.as_ref().map(|meta| meta.source.clone()).unwrap_or_else(|| "official".into()),
                display_name: meta.and_then(|meta| meta.display_name),
                git,
            })
        }).collect())
    }
}

fn validate_metadata(key: &str, stored: &StoredPackage) -> Result<(), CoreError> {
    crate::scheme::validate_scheme_key(key).map_err(CoreError::Other)?;
    if stored.key != key
        || stored.meta.scheme_key != key
        || (key != PACKAGE_KEY && !stored.meta.engine.is_rime())
        || stored.files.len() > 10_000
        || stored.meta.zip_sha256.len() != 64
        || !stored
            .meta
            .zip_sha256
            .bytes()
            .all(|byte| byte.is_ascii_hexdigit())
        || stored.installed_at != stored.meta.installed_at_unix
    {
        return Err(CoreError::Other("Invalid package metadata".into()));
    }
    Ok(())
}

pub(crate) fn collect_files(
    root: &Path,
    directory: &Path,
    files: &mut BTreeSet<String>,
    lua_only: bool,
) -> Result<(), CoreError> {
    for entry in fs::read_dir(directory).map_err(|error| context("读取目录", directory, error))?
    {
        let entry = entry.map_err(|error| context("读取目录项", directory, error))?;
        if lua_only && directory == root
            && !matches!(entry.file_name().to_str(), Some("rime.lua" | "lua"))
        {
            continue;
        }
        let path = entry.path();
        let metadata =
            fs::symlink_metadata(&path).map_err(|error| context("读取文件属性", &path, error))?;
        if metadata.file_type().is_symlink() {
            return Err(CoreError::Other("Package contains a symlink".into()));
        }
        if metadata.is_dir() {
            collect_files(root, &entry.path(), files, lua_only)?;
        } else if metadata.is_file() {
            files.insert(
                entry
                    .path()
                    .strip_prefix(root)
                    .unwrap()
                    .components()
                    .map(|part| part.as_os_str().to_string_lossy())
                    .collect::<Vec<_>>()
                    .join("/"),
            );
        } else {
            return Err(CoreError::Other("Package contains a special file".into()));
        }
    }
    Ok(())
}

pub(crate) fn publish_directory(
    destination: &Path,
    stage: &Path,
    rename_new: impl FnOnce(&Path, &Path) -> std::io::Result<()>,
) -> Result<(), CoreError> {
    publish_directory_then(destination, stage, rename_new, || Ok(()))
}

pub(crate) fn publish_directory_then(
    destination: &Path,
    stage: &Path,
    rename_new: impl FnOnce(&Path, &Path) -> std::io::Result<()>,
    activate: impl FnOnce() -> Result<(), CoreError>,
) -> Result<(), CoreError> {
    let name = destination.file_name().unwrap().to_string_lossy();
    let old = destination.with_file_name(format!(".old-{name}"));
    let had_old = destination
        .try_exists()
        .map_err(|error| context("读取文件属性", destination, error))?;
    if had_old {
        package_fs::rename(destination, &old)?;
        if let Err(error) = sync_directory(destination.parent().unwrap()) {
            package_fs::rename(&old, destination)?;
            return Err(error.into());
        }
    }
    if let Err(error) = rename_new(stage, destination) {
        let source = std::path::absolute(stage).unwrap_or_else(|_| stage.to_owned());
        let error = context(
            &format!("重命名 {} →", source.display()),
            destination,
            error,
        );
        if had_old {
            package_fs::rename(&old, destination).map_err(|rollback| {
                CoreError::Other(format!(
                    "Package update failed: {error}; rollback failed: {rollback}"
                ))
            })?;
        }
        return Err(error.into());
    }
    if let Err(error) = sync_directory(destination.parent().unwrap())
        .map_err(CoreError::from)
        .and_then(|()| activate())
    {
        package_fs::remove_dir_all(destination)?;
        if had_old {
            package_fs::rename(&old, destination)?;
        }
        return Err(error);
    }
    if had_old {
        if let Err(error) = package_fs::remove_dir_all(&old) {
            tracing::warn!(%error, "Old package cleanup deferred until next launch");
        }
    }
    Ok(())
}

pub(crate) fn sync_directory(path: &Path) -> std::io::Result<()> {
    #[cfg(unix)]
    fs::File::open(path)
        .and_then(|directory| directory.sync_all())
        .map_err(|error| context("同步目录", path, error))?;
    #[cfg(not(unix))]
    let _ = path;
    Ok(())
}

pub(crate) fn sync_package_directories(path: &Path) -> std::io::Result<()> {
    for entry in fs::read_dir(path).map_err(|error| context("读取目录", path, error))? {
        let entry = entry.map_err(|error| context("读取目录项", path, error))?;
        if entry
            .file_type()
            .map_err(|error| context("读取文件属性", &entry.path(), error))?
            .is_dir()
        {
            sync_package_directories(&entry.path())?;
        }
    }
    sync_directory(path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::open_android_core as core;
    use std::{collections::BTreeMap, io::Cursor};

    fn archive(entries: &[(&str, &[u8])]) -> Vec<u8> {
        let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
        for (path, bytes) in entries {
            writer
                .start_file(*path, zip::write::SimpleFileOptions::default())
                .unwrap();
            writer.write_all(bytes).unwrap();
        }
        writer.finish().unwrap().into_inner()
    }

    fn metadata(key: &str, zip: &[u8]) -> PackageMeta {
        PackageMeta {
            scheme_key: key.into(),
            engine: PackageEngine::Rime,
            version: Some("v1".into()),
            installed_at_unix: 7,
            source: if key.starts_with("local-") {
                "local"
            } else {
                "official"
            }
            .into(),
            display_name: Some("Example".into()),
            selection_base_version: None,
            git: None,
            manifest: BTreeMap::new(),
            zip_sha256: sha256_reader(zip).unwrap(),
        }
    }

    fn legacy_fixture(store: &PackageStore<'_>, key: &str, bytes: &[u8]) {
        fs::create_dir_all(store.root()).unwrap();
        fs::write(store.root().join(format!("{key}.zip")), bytes).unwrap();
        fs::write(
            store.root().join(format!("{key}.json")),
            serde_json::to_vec_pretty(&metadata(key, bytes)).unwrap(),
        )
        .unwrap();
        let _ = fs::remove_file(store.root().join(".layout-v2"));
    }

    #[test]
    fn lua_reads_skip_non_lua_files_and_verify_lua_contents() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        for with_lua in [false, true] {
            let mut entries: Vec<(&str, &[u8])> = vec![("large.dict.yaml", b"dictionary")];
            if with_lua {
                entries.extend([("rime.lua", b"return 1".as_slice()), ("lua/nested/data.tsv", b"data".as_slice())]);
            }
            let bytes = archive(&entries);
            store.write_archive(Cursor::new(&bytes), &metadata("keytao", &bytes), None).unwrap();
            let root = store.package_path("keytao").join("files");
            fs::remove_file(root.join("large.dict.yaml")).unwrap();
            assert!(store.read_files("keytao").is_err());
            let files = store.read_lua_files("keytao").unwrap().0;
            assert_eq!(files.len(), if with_lua { 2 } else { 0 });
            if with_lua {
                assert!(files.contains(&("rime.lua".into(), b"return 1".to_vec())));
                assert!(files.contains(&("lua/nested/data.tsv".into(), b"data".to_vec())));
                fs::write(root.join("rime.lua"), b"return 2").unwrap();
                assert!(store.read_lua_files("keytao").err().unwrap().to_string().contains("checksum mismatch"));
                fs::write(root.join("rime.lua"), b"short").unwrap();
                assert!(store.read_lua_files("keytao").err().unwrap().to_string().contains("size mismatch"));
                fs::write(root.join("rime.lua"), b"return 1").unwrap();
                fs::write(root.join("lua/nested/extra.lua"), b"unlisted").unwrap();
                assert!(store.read_lua_files("keytao").err().unwrap().to_string().contains("count mismatch"));
            }
        }
    }

    #[test]
    #[ignore = "manual large-package timing fixture"]
    fn lua_read_large_non_lua_package_timing() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[("large.dict.yaml", b"")]);
        store.write_archive(Cursor::new(&bytes), &metadata("keytao", &bytes), None).unwrap();
        let path = store.package_path("keytao").join("files/large.dict.yaml");
        let size = 128 * 1024 * 1024;
        fs::OpenOptions::new().write(true).open(&path).unwrap().set_len(size).unwrap();
        let mut stored: StoredPackage = serde_json::from_slice(&store.read_metadata_bytes("keytao").unwrap()).unwrap();
        stored.files[0].size = size;
        stored.files[0].sha256 = sha256_reader(fs::File::open(&path).unwrap()).unwrap();
        fs::write(store.checked_metadata_path("keytao").unwrap(), serde_json::to_vec(&stored).unwrap()).unwrap();
        for lua_only in [false, true] {
            let mut elapsed = Vec::new();
            for _ in 0..5 {
                let start = std::time::Instant::now();
                let files = if lua_only { store.read_lua_files("keytao") } else { store.read_files("keytao") }.unwrap().0;
                elapsed.push(start.elapsed());
                assert_eq!(files.len(), if lua_only { 0 } else { 1 });
            }
            elapsed.sort();
            eprintln!("128 MiB non-Lua package, lua_only={lua_only}, median of 5: {:?}", elapsed[2]);
        }
    }

    #[test]
    fn directory_package_store_layout_golden() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[("example.schema.yaml", b"abc")]);
        let meta = metadata("local-example", &bytes);
        store
            .write_archive_with_import_id(Cursor::new(&bytes), &meta, Some("/import/example"), None)
            .unwrap();
        assert_eq!(store.root(), directory.path().join("scheme-packages"));
        assert_eq!(
            store.package_path("keytao"),
            store.root().join("cloud/keytao")
        );
        assert_eq!(
            store.package_path("local-example"),
            store.root().join("local/local-example")
        );
        assert_eq!(
            store.metadata_path("local-example"),
            store.package_path("local-example").join("package.json")
        );
        assert_eq!(
            store.active_manifest_path(),
            store.root().join("active-manifest.json")
        );
        let stored: serde_json::Value =
            serde_json::from_slice(&store.read_metadata_bytes("local-example").unwrap()).unwrap();
        assert_eq!(
            stored,
            serde_json::json!({
                "key": "local-example", "origin": "/import/example", "installed_at": 7,
                "files": [{"path": "example.schema.yaml", "size": 3, "sha256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}],
                "scheme_key": "local-example", "version": "v1", "installed_at_unix": 7,
                "source": "local", "display_name": "Example", "manifest": {}, "zip_sha256": meta.zip_sha256,
            })
        );
        assert_eq!(
            store.read_files("local-example").unwrap().0,
            vec![("example.schema.yaml".into(), b"abc".to_vec())]
        );
        assert!(store.read_meta("keytao").unwrap().is_none());
        assert!(!store.root().join("local-example.zip").exists());
        assert!(!store.root().join("local-example.json").exists());
        assert_eq!(
            fs::read_dir(store.root().join(".staging")).unwrap().count(),
            0
        );
        for kind in [Staging::Metadata, Staging::ImportArchive] {
            let staged = store.staging_file(kind).unwrap();
            let parent = staged.path().parent().unwrap();
            assert_eq!(parent.parent().unwrap(), store.root().join(".staging"));
            assert_eq!(parent.file_name().unwrap().to_str().unwrap().len(), 36);
        }
    }

    #[test]
    fn legacy_layout_fixture_migrates_idempotently() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[
            ("example.schema.yaml", b"schema"),
            ("lua/example.lua", b"return {}"),
        ]);
        legacy_fixture(&store, "keytao", &bytes);
        legacy_fixture(&store, "local-example", &bytes);
        fs::write(store.active_manifest_path(), b"preserved activation").unwrap();
        store.migrate().unwrap();
        let before = store.read_metadata_bytes("keytao").unwrap();
        let migrated: serde_json::Value = serde_json::from_slice(&before).unwrap();
        assert!(migrated.get("import_id").is_none());
        assert!(store.root().join(".layout-v2").is_file());
        for key in ["keytao", "local-example"] {
            assert_eq!(store.read_files(key).unwrap().0.len(), 2);
            assert!(!store.root().join(format!("{key}.zip")).exists());
            assert!(!store.root().join(format!("{key}.json")).exists());
        }
        store.migrate().unwrap();
        assert_eq!(store.read_metadata_bytes("keytao").unwrap(), before);
        assert_eq!(
            fs::read(store.active_manifest_path()).unwrap(),
            b"preserved activation"
        );
    }

    #[test]
    fn migration_failure_after_extraction_keeps_zip_and_retries() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bad = archive(&[
            ("first.schema.yaml", b"copied before failure"),
            ("../escape", b"unsafe"),
        ]);
        legacy_fixture(&store, "keytao", &bad);
        store.migrate().unwrap();
        assert_eq!(fs::read(store.root().join("keytao.zip")).unwrap(), bad);
        assert!(store.root().join("keytao.json").is_file());
        assert!(!store.root().join(".layout-v2").exists());
        assert!(!store.package_path("keytao").exists());
        assert_eq!(
            fs::read_dir(store.root().join(".staging")).unwrap().count(),
            0
        );
        let good = archive(&[("first.schema.yaml", b"retry succeeds")]);
        legacy_fixture(&store, "keytao", &good);
        store.migrate().unwrap();
        assert_eq!(
            store.read_files("keytao").unwrap().0[0].1,
            b"retry succeeds"
        );
        assert!(store.root().join(".layout-v2").is_file());
    }

    #[test]
    fn migration_checksum_failure_preserves_legacy_files() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[("example.schema.yaml", b"schema")]);
        legacy_fixture(&store, "keytao", &bytes);
        fs::write(store.root().join("keytao.zip"), b"corrupt").unwrap();
        store.migrate().unwrap();
        assert_eq!(
            fs::read(store.root().join("keytao.zip")).unwrap(),
            b"corrupt"
        );
        assert!(!store.root().join(".layout-v2").exists());
    }

    #[test]
    fn migration_reports_case_duplicates_once_and_keeps_originals() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let duplicate = archive(&[
            ("Example.schema.yaml", b"first"),
            ("example.schema.yaml", b"second"),
        ]);
        legacy_fixture(&store, "keytao", &duplicate);
        legacy_fixture(&store, "local-retry", &archive(&[("../unsafe", b"retry")]));
        store.migrate().unwrap();
        assert!(!store.root().join(".layout-v2").exists());
        assert!(!store.package_path("keytao").exists());
        assert_eq!(
            fs::read(store.root().join("keytao.zip")).unwrap(),
            duplicate
        );
        assert!(store.root().join("keytao.json").is_file());
        let report_path = store.root().join("keytao.migration-error.json");
        let mut report: serde_json::Value =
            serde_json::from_slice(&fs::read(&report_path).unwrap()).unwrap();
        assert_eq!(report["status"], "rejected");
        assert!(
            report["error"]
                .as_str()
                .unwrap()
                .contains("case-insensitive duplicate")
        );
        assert_eq!(
            report["archive_sha256"],
            sha256_reader(duplicate.as_slice()).unwrap()
        );
        report["sentinel"] = true.into();
        let report_bytes = serde_json::to_vec(&report).unwrap();
        fs::write(&report_path, &report_bytes).unwrap();
        store.migrate().unwrap();
        assert_eq!(fs::read(&report_path).unwrap(), report_bytes);
        legacy_fixture(
            &store,
            "local-retry",
            &archive(&[("valid.schema.yaml", b"valid")]),
        );
        store.migrate().unwrap();
        assert!(store.root().join(".layout-v2").is_file());
        assert_eq!(store.read_files("local-retry").unwrap().0.len(), 1);
        assert!(!store.package_path("keytao").exists());
        assert_eq!(fs::read(&report_path).unwrap(), report_bytes);
    }

    #[test]
    fn startup_sweeps_staging_and_tombstones_after_layout_marker() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[("example.schema.yaml", b"deleted")]);
        store
            .write_archive(Cursor::new(&bytes), &metadata("keytao", &bytes), None)
            .unwrap();
        store.migrate().unwrap();
        let tombstone = store.root().join(".staging/interrupted-delete");
        fs::create_dir_all(&tombstone).unwrap();
        fs::rename(store.package_path("keytao"), tombstone.join("package")).unwrap();
        fs::write(tombstone.join("partial-download"), b"stale").unwrap();
        store.migrate().unwrap();
        assert!(!tombstone.exists());
        assert!(!store.package_path("keytao").exists());
        assert!(store.root().join(".layout-v2").exists());
    }

    #[cfg(unix)]
    #[test]
    fn startup_staging_sweep_does_not_follow_symlinks() {
        let directory = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        fs::write(outside.path().join("user-file"), b"keep").unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        fs::create_dir_all(store.root().join(".staging/stale")).unwrap();
        std::os::unix::fs::symlink(outside.path(), store.root().join(".staging/stale/link"))
            .unwrap();
        store.migrate().unwrap();
        assert_eq!(fs::read(outside.path().join("user-file")).unwrap(), b"keep");
        fs::remove_dir_all(store.root().join(".staging")).unwrap();
        std::os::unix::fs::symlink(outside.path(), store.root().join(".staging")).unwrap();
        store.migrate().unwrap();
        assert!(fs::symlink_metadata(store.root().join(".staging")).is_err());
        assert_eq!(fs::read(outside.path().join("user-file")).unwrap(), b"keep");
    }

    #[test]
    fn migration_retries_crash_between_removing_metadata_and_archive() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[("example.schema.yaml", b"schema")]);
        legacy_fixture(&store, "keytao", &bytes);
        store
            .write_archive(Cursor::new(&bytes), &metadata("keytao", &bytes), None)
            .unwrap();
        fs::remove_file(store.root().join("keytao.json")).unwrap();
        store.migrate().unwrap();
        assert!(store.root().join(".layout-v2").is_file());
        assert!(!store.root().join("keytao.zip").exists());
        assert_eq!(store.read_files("keytao").unwrap().0[0].1, b"schema");
    }

    #[test]
    fn migration_does_not_overwrite_newer_published_package() {
        for legacy_metadata_present in [false, true] {
            let directory = tempfile::tempdir().unwrap();
            let core = core(directory.path());
            let store = PackageStore::new(&core);
            let old = archive(&[("example.schema.yaml", b"old")]);
            let new = archive(&[("example.schema.yaml", b"new")]);
            legacy_fixture(&store, "keytao", &old);
            store
                .write_archive(
                    Cursor::new(&new),
                    &metadata("keytao", &new),
                    Some("https://example/new"),
                )
                .unwrap();
            if !legacy_metadata_present {
                fs::remove_file(store.root().join("keytao.json")).unwrap();
            }
            store.migrate().unwrap();
            assert_eq!(store.read_files("keytao").unwrap().0[0].1, b"new");
            assert!(store.root().join(".layout-v2").is_file());
            assert!(!store.root().join("keytao.zip").exists());
            assert!(!store.root().join("keytao.json").exists());
        }
    }

    #[test]
    fn migration_cleans_orphan_legacy_metadata_after_marker() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[("example.schema.yaml", b"abc")]);
        store
            .write_archive(Cursor::new(&bytes), &metadata("keytao", &bytes), None)
            .unwrap();
        fs::write(
            store.root().join("keytao.json"),
            serde_json::to_vec(&metadata("keytao", &bytes)).unwrap(),
        )
        .unwrap();
        store.migrate().unwrap();
        assert!(!store.root().join("keytao.json").exists());
    }

    #[test]
    fn update_is_atomic_and_rolls_back_failed_rename() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let old = archive(&[("example.schema.yaml", b"old")]);
        let new = archive(&[("example.schema.yaml", b"new")]);
        store
            .write_archive(Cursor::new(&old), &metadata("keytao", &old), None)
            .unwrap();
        let result = store.write_archive_with(
            Cursor::new(&new),
            &metadata("keytao", &new),
            None,
            false,
            ArchiveImportId::NewSource,
            |source, destination| {
                assert!(source.join("package.json").is_file());
                assert!(!destination.exists());
                assert!(destination.with_file_name(".old-keytao").is_dir());
                Err(std::io::Error::other("injected publication failure"))
            },
        );
        let error = result.unwrap_err().to_string();
        assert!(error.contains("重命名"));
        assert!(error.contains(&store.package_path("keytao").display().to_string()));
        assert!(error.contains("injected publication failure"));
        assert_eq!(store.read_files("keytao").unwrap().0[0].1, b"old");
        assert!(!store.root().join("cloud/.old-keytao").exists());
        store
            .write_archive(Cursor::new(&new), &metadata("keytao", &new), None)
            .unwrap();
        assert_eq!(store.read_files("keytao").unwrap().0[0].1, b"new");
        assert!(!store.root().join("cloud/.old-keytao").exists());
    }

    #[test]
    fn readonly_archives_and_stored_files_can_be_reimported_and_removed() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let mut writer = zip::ZipWriter::new(Cursor::new(Vec::new()));
        writer
            .start_file(
                "nested/example.schema.yaml",
                zip::write::SimpleFileOptions::default().unix_permissions(0o444),
            )
            .unwrap();
        writer.write_all(b"old").unwrap();
        let old = writer.finish().unwrap().into_inner();
        store
            .write_archive(Cursor::new(&old), &metadata("local-example", &old), None)
            .unwrap();
        let destination = store.package_path("local-example");
        let payload = destination.join("files/nested/example.schema.yaml");
        assert!(!fs::metadata(&payload).unwrap().permissions().readonly());
        for path in [&payload, &destination.join("package.json")] {
            let mut permissions = fs::metadata(path).unwrap().permissions();
            permissions.set_readonly(true);
            fs::set_permissions(path, permissions).unwrap();
        }
        let new = archive(&[("example.schema.yaml", b"new")]);
        store
            .write_archive(Cursor::new(&new), &metadata("local-example", &new), None)
            .unwrap();
        let payload = destination.join("files/example.schema.yaml");
        assert!(!fs::metadata(&payload).unwrap().permissions().readonly());
        assert_eq!(fs::read(&payload).unwrap(), b"new");
        let mut permissions = fs::metadata(&payload).unwrap().permissions();
        permissions.set_readonly(true);
        fs::set_permissions(&payload, permissions).unwrap();
        store.remove("local-example").unwrap();
        assert!(!destination.exists());
        assert!(!destination.with_file_name(".old-local-example").exists());
        assert_eq!(
            fs::read_dir(store.root().join(".staging")).unwrap().count(),
            0
        );
    }

    #[test]
    fn startup_recovers_crashed_update_with_or_without_new_directory() {
        for incomplete_new in [false, true] {
            let directory = tempfile::tempdir().unwrap();
            let core = core(directory.path());
            let store = PackageStore::new(&core);
            let bytes = archive(&[("example.schema.yaml", b"recover")]);
            store
                .write_archive(Cursor::new(&bytes), &metadata("keytao", &bytes), None)
                .unwrap();
            let path = store.package_path("keytao");
            fs::rename(&path, path.with_file_name(".old-keytao")).unwrap();
            if incomplete_new {
                fs::create_dir(&path).unwrap();
                fs::write(path.join("package.json"), b"partial").unwrap();
            }
            store.migrate().unwrap();
            assert_eq!(store.read_files("keytao").unwrap().0[0].1, b"recover");
            assert!(!path.with_file_name(".old-keytao").exists());
        }
    }

    #[test]
    fn directory_reader_checks_hash_size_and_file_count() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[("example.schema.yaml", b"abc")]);
        store
            .write_archive(Cursor::new(&bytes), &metadata("keytao", &bytes), None)
            .unwrap();
        let files = store.package_path("keytao").join("files");
        fs::write(files.join("example.schema.yaml"), b"abd").unwrap();
        assert!(store.read_files("keytao").is_err());
        fs::write(files.join("example.schema.yaml"), b"abcd").unwrap();
        assert!(store.read_files("keytao").is_err());
        fs::write(files.join("example.schema.yaml"), b"abc").unwrap();
        fs::write(files.join("extra"), b"extra").unwrap();
        assert!(store.read_files("keytao").is_err());
    }

    #[test]
    fn scheme_zip_roundtrips_source_files_and_preserves_destination_on_failure() {
        use crate::packages::{export_scheme_package_zip, import_local_scheme, inspect_local_scheme};

        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[
            ("example.schema.yaml", b"schema:\n  schema_id: example\n  name: Example\n"),
            ("lua/entry.lua", b"return 1"),
        ]);
        let key = "keytao";
        store.write_archive(Cursor::new(&bytes), &metadata(key, &bytes), None).unwrap();
        let destination = directory.path().join("example.ZIP");
        export_scheme_package_zip(&core, key, &destination).unwrap();
        let valid = fs::read(&destination).unwrap();
        let zip = zip::ZipArchive::new(Cursor::new(&valid)).unwrap();
        assert_eq!(zip.len(), 2);
        assert!(zip.index_for_name("lua/entry.lua").is_some());
        let inspection = inspect_local_scheme(&core, &destination).unwrap();
        assert_eq!(inspection.groups[0].primary_schema_id, "example");
        let copy_key = import_local_scheme(&core, &destination, "Example copy", None).unwrap();
        assert_ne!(copy_key, key);
        let imported = BTreeMap::from_iter(store.read_files(&copy_key).unwrap().0);
        for (name, contents) in store.read_files(key).unwrap().0 {
            assert_eq!(imported.get(&name), Some(&contents));
        }

        fs::write(store.package_path(key).join("files/lua/entry.lua"), b"return 0").unwrap();
        assert!(export_scheme_package_zip(&core, key, &destination).is_err());
        assert_eq!(fs::read(destination).unwrap(), valid);
    }

    #[test]
    fn delete_removes_directory_and_ephemeral_archive_roundtrips() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[("example.schema.yaml", b"abc")]);
        store
            .write_archive(
                Cursor::new(&bytes),
                &metadata("local-example", &bytes),
                None,
            )
            .unwrap();
        let (temporary, _) = store.export_archive("local-example").unwrap();
        let name = temporary.path().file_name().unwrap().to_str().unwrap();
        assert!(name.starts_with("local-example-"));
        assert!(name.ends_with(".zip"));
        let mut archive = zip::ZipArchive::new(temporary.reopen().unwrap()).unwrap();
        let mut result = Vec::new();
        archive
            .by_name("example.schema.yaml")
            .unwrap()
            .read_to_end(&mut result)
            .unwrap();
        assert_eq!(result, b"abc");
        drop(archive);
        drop(temporary);
        store.remove("local-example").unwrap();
        assert!(!store.package_path("local-example").exists());
        let converted = directory.path().join("engines/libjd/dictionaries/local-example");
        fs::create_dir_all(converted.join(".old-libjd-dictionary")).unwrap();
        store.remove("local-example").unwrap();
        assert!(!converted.exists());
    }

    #[test]
    fn delete_unpublishes_package_and_old_version_before_removing_files() {
        let directory = tempfile::tempdir().unwrap();
        let core = core(directory.path());
        let store = PackageStore::new(&core);
        let bytes = archive(&[("example.schema.yaml", b"deleted")]);
        store
            .write_archive(Cursor::new(&bytes), &metadata("keytao", &bytes), None)
            .unwrap();
        let destination = store.package_path("keytao");
        let old = destination.with_file_name(".old-keytao");
        fs::create_dir(&old).unwrap();
        fs::write(old.join("partial-old-file"), b"old").unwrap();
        let result = store.remove_with("keytao", |tombstone| {
            assert!(!destination.exists());
            assert!(!old.exists());
            assert!(tombstone.join("old/partial-old-file").is_file());
            assert_eq!(
                PackageStore::read_files_at(&tombstone.join("package"), "keytao")
                    .unwrap()
                    .0[0]
                    .1,
                b"deleted"
            );
            Err(std::io::Error::other("injected cleanup failure"))
        });
        result.unwrap();
        store.migrate().unwrap();
        assert!(!destination.exists());
        assert!(!old.exists());
    }

    #[test]
    fn reinstall_after_removal_keeps_registration_and_published_sources_together() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        let core = core(root);
        let store = PackageStore::new(&core);
        let install = |version: &str| {
            let bytes = archive(&[("example.schema.yaml", version.as_bytes())]);
            crate::packages::store_cloud_archive(&core, "keytao", Some(version), "official", None, &bytes, root).unwrap();
        };
        install("v1");
        std::thread::scope(|scope| {
            let (removed, start_install) = std::sync::mpsc::channel();
            let (waiting, check_lock) = std::sync::mpsc::channel();
            let pending = &core.pending_package;
            let worker = scope.spawn(move || {
                start_install.recv().unwrap();
                assert!(pending.try_lock().is_err());
                waiting.send(()).unwrap();
                install("v2");
            });
            store.remove_with("keytao", |staged| {
                assert!(!core.state().installed_packages.contains_key("keytao"));
                assert!(!store.package_path("keytao").exists());
                removed.send(()).unwrap();
                check_lock.recv_timeout(std::time::Duration::from_secs(5)).unwrap();
                package_fs::remove_dir_all(staged)
            }).unwrap();
            worker.join().unwrap();
        });
        assert_eq!(core.state().installed_packages["keytao"].version.as_deref(), Some("v2"));
        assert_eq!(store.read_files("keytao").unwrap().0[0].1, b"v2");
    }

    #[test]
    fn failed_unregister_restores_sources_and_converted_dictionary() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        let core = core(root);
        let key = crate::rime_snow::SCHEMA_ID;
        let bytes = archive(&[("example.schema.yaml", b"original")]);
        crate::packages::store_cloud_archive(&core, key, Some("v1"), "official", None, &bytes, root).unwrap();
        let store = PackageStore::new(&core);
        let converted = crate::libjd::converted_package_directory(root, key).unwrap();
        let legacy = store.checked_addon_path(key).unwrap();
        fs::create_dir_all(&converted).unwrap();
        fs::create_dir_all(&legacy).unwrap();
        fs::write(converted.join("dictionary.bin"), b"current").unwrap();
        fs::write(legacy.join("test"), b"legacy").unwrap();
        let registry = root.join("app-state.json");
        fs::rename(&registry, root.join("original-state.json")).unwrap();
        fs::create_dir(&registry).unwrap();
        assert!(store.remove(key).is_err());
        assert_eq!(core.state().installed_packages[key].version.as_deref(), Some("v1"));
        assert_eq!(store.read_files(key).unwrap().0[0].1, b"original");
        assert_eq!(fs::read(converted.join("dictionary.bin")).unwrap(), b"current");
        assert_eq!(fs::read(legacy.join("test")).unwrap(), b"legacy");
    }

    #[test]
    #[ignore = "Requires PKGB1_MIGRATION_DATA_DIR pointing to an isolated store copy"]
    fn migrate_copy_from_environment() {
        let directory = PathBuf::from(
            std::env::var_os("PKGB1_MIGRATION_DATA_DIR")
                .expect("Explicit isolated data directory required"),
        );
        assert!(
            directory.starts_with("/private/tmp/"),
            "Only an isolated /private/tmp copy is allowed"
        );
        let core = core(&directory);
        let store = PackageStore::new(&core);
        store.migrate().unwrap();
        assert!(store.root().join(".layout-v2").is_file());
        let mut packages = 0;
        let mut files = 0;
        for namespace in ["cloud", "local"] {
            let path = store.root().join(namespace);
            if path.is_dir() {
                for entry in fs::read_dir(path).unwrap() {
                    let entry = entry.unwrap();
                    let name = entry.file_name();
                    let key = name.to_str().unwrap();
                    let (entries, _) = store.read_files(key).unwrap();
                    packages += 1;
                    files += entries.len();
                }
            }
        }
        println!("MIGRATION_COPY packages={packages} files={files}");
    }
}
