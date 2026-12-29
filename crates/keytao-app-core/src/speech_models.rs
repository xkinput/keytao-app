//! Offline speech recognition model management (SenseVoiceSmall).
//!
//! Uses the shared CDN manifest (`models["sensevoice-small"]`) and the existing
//! CDN downloader (`download::download_with_progress`), which verifies size and
//! SHA-256 while streaming. The existing downloader does not support HTTP Range
//! resume; an interrupted download starts fresh while keeping any installed
//! version intact.

use std::{
    collections::HashSet,
    fs::{self, OpenOptions, TryLockError},
    io,
    path::{Path, PathBuf},
    sync::{
        Arc, Condvar, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
};

use keytao_core::{
    runtime_log::AppOperation,
    speech_models::{
        self as core_speech, INSTALLED_MANIFEST_FILE, InstalledSpeechModel,
        InstalledSpeechModelManifest, SENSEVOICE_SMALL_FILE, SENSEVOICE_SMALL_FORMAT,
        SENSEVOICE_SMALL_ID,
    },
};
use serde::Serialize;

use crate::{
    Core, CoreError, CoreEvent, Platform,
    cdn::SpeechModelPackage,
    download::{DOWNLOAD_CANCELLED, download_with_progress},
    events::InstallProgress,
    wanxiang,
};

pub const DOWNLOAD_STAGE: &str = "speech-model-download";
pub const DONE_STAGE: &str = "speech-model-done";

pub(crate) const MAX_SPEECH_MODEL_BYTES: u64 = 1024 * 1024 * 1024;
const DISK_HEADROOM_BYTES: u64 = 64 * 1024 * 1024;
const MODEL_LOCK_FILE: &str = ".lock";
pub(crate) const TINYASR_TX_LOCK_FILE: &str = ".tx.lock";
const STAGING_PREFIX: &str = ".staging-";

static NEXT_STAGING_ID: AtomicU64 = AtomicU64::new(0);
static MODEL_DIR_LOCKS: OnceLock<InProcessLocks> = OnceLock::new();
static STAGING_DIR_LOCKS: OnceLock<Mutex<HashSet<PathBuf>>> = OnceLock::new();

pub(crate) type DirRemover = Arc<dyn Fn(&Path) -> io::Result<()> + Send + Sync>;

pub(crate) fn default_dir_remover() -> DirRemover {
    Arc::new(|path: &Path| fs::remove_dir_all(path))
}

fn model_dir_locks() -> &'static InProcessLocks {
    MODEL_DIR_LOCKS.get_or_init(InProcessLocks::default)
}

fn staging_dir_locks() -> &'static Mutex<HashSet<PathBuf>> {
    STAGING_DIR_LOCKS.get_or_init(|| Mutex::new(HashSet::new()))
}

fn normalize_lock_key(path: &Path) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf())
}

#[derive(Default)]
struct InProcessLocks {
    held: Mutex<HashSet<PathBuf>>,
    cv: Condvar,
}

impl InProcessLocks {
    fn lock(&'static self, key: PathBuf) -> InProcessLockGuard {
        let mut held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        while !held.insert(key.clone()) {
            held = self.cv.wait(held).unwrap_or_else(|e| e.into_inner());
        }
        InProcessLockGuard { locks: self, key }
    }

    fn try_lock(&'static self, key: PathBuf) -> Option<InProcessLockGuard> {
        let mut held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        held.insert(key.clone())
            .then_some(InProcessLockGuard { locks: self, key })
    }
}

struct InProcessLockGuard {
    locks: &'static InProcessLocks,
    key: PathBuf,
}

impl Drop for InProcessLockGuard {
    fn drop(&mut self) {
        let mut held = self.locks.held.lock().unwrap_or_else(|e| e.into_inner());
        held.remove(&self.key);
        self.locks.cv.notify_all();
    }
}

fn classify_lock_result(result: io::Result<()>) -> io::Result<bool> {
    match result {
        Ok(()) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::Unsupported => Ok(false),
        Err(error) => Err(error),
    }
}

fn classify_try_lock_result(result: Result<(), TryLockError>) -> io::Result<Option<bool>> {
    match result {
        Ok(()) => Ok(Some(true)),
        Err(TryLockError::WouldBlock) => Ok(None),
        Err(TryLockError::Error(error)) if error.kind() == io::ErrorKind::Unsupported => {
            Ok(Some(false))
        }
        Err(TryLockError::Error(error)) => Err(error),
    }
}

pub(crate) struct ModelDirLock {
    file: Option<fs::File>,
    _in_process: InProcessLockGuard,
}

impl ModelDirLock {
    pub(crate) fn lock(model_dir: &Path) -> Result<Self, String> {
        Self::lock_named(model_dir, MODEL_LOCK_FILE)
    }

    pub(crate) fn lock_named(model_dir: &Path, lock_name: &str) -> Result<Self, String> {
        fs::create_dir_all(model_dir)
            .map_err(|_| "无法创建语音模型目录，请检查存储权限".to_owned())?;
        let key = normalize_lock_key(model_dir).join(lock_name);
        let in_process = model_dir_locks().lock(key);
        let lock_path = model_dir.join(lock_name);
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&lock_path)
            .map_err(|_| "无法锁定语音模型目录，请重试".to_owned())?;
        let locked_os = classify_lock_result(file.lock())
            .map_err(|_| "无法锁定语音模型目录，请重试".to_owned())?;
        Ok(Self {
            file: locked_os.then_some(file),
            _in_process: in_process,
        })
    }

    pub(crate) fn try_lock(model_dir: &Path) -> Option<Self> {
        Self::try_lock_named(model_dir, MODEL_LOCK_FILE)
    }

    pub(crate) fn try_lock_named(model_dir: &Path, lock_name: &str) -> Option<Self> {
        if !model_dir.is_dir() {
            return None;
        }
        let key = normalize_lock_key(model_dir).join(lock_name);
        let in_process = model_dir_locks().try_lock(key)?;
        let lock_path = model_dir.join(lock_name);
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&lock_path)
            .ok()?;
        let locked_os = classify_try_lock_result(file.try_lock()).ok()??;
        Some(Self {
            file: locked_os.then_some(file),
            _in_process: in_process,
        })
    }
}

impl Drop for ModelDirLock {
    fn drop(&mut self) {
        if let Some(file) = self.file.take() {
            let _ = file.unlock();
            drop(file);
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SpeechModelState {
    None,
    Downloading { done: u64, total: u64 },
    Ready { version: String, size: u64 },
    Update { version: String, size: u64 },
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct SpeechModelStatus {
    pub id: String,
    pub state: SpeechModelState,
    pub installed: bool,
    pub installed_version: Option<String>,
    pub installed_size: Option<u64>,
    pub available_version: Option<String>,
    pub available_size: Option<u64>,
    pub model_path: Option<String>,
}

/// Resolves the speech-models root directory for `core` using `keytao-core`.
pub fn models_root(core: &Core, user_root: Option<&Path>) -> PathBuf {
    match core.env().platform {
        Platform::Android => core_speech::android_models_dir(&core.env().data_dir),
        Platform::Ios => user_root
            .map(core_speech::ios_models_dir)
            .unwrap_or_else(|| core_speech::models_dir(&core.env().data_dir)),
        Platform::MacOs | Platform::Windows | Platform::Linux => {
            core_speech::models_dir(&core.env().data_dir)
        }
    }
}

/// Removes leftover staging folders and old version directories that could not
/// be deleted earlier (for example, while still memory-mapped on Windows).
/// Never blocks startup: skips if the model folder lock is currently held.
pub fn prune_stale_files(core: &Core, user_root: Option<&Path>) {
    let root = models_root(core, user_root);
    prune_stale_files_in(&root, SENSEVOICE_SMALL_ID);
    crate::tinyasr::prune_stale_files_in(&root);
}

pub(crate) fn prune_stale_files_in(models_root: &Path, model_id: &str) {
    prune_stale_files_in_with(models_root, model_id, &|path: &Path| fs::remove_dir_all(path));
}

pub(crate) fn prune_stale_files_in_with<R>(models_root: &Path, model_id: &str, remove_dir: &R)
where
    R: Fn(&Path) -> io::Result<()> + ?Sized,
{
    prune_stale_files_in_for_table_with(
        models_root,
        model_id,
        keytao_core::tinyasr::LANGUAGES,
        remove_dir,
    );
}

pub(crate) fn prune_stale_files_in_for_table_with<R>(
    models_root: &Path,
    model_id: &str,
    table: &[keytao_core::tinyasr::TinyAsrLanguage],
    remove_dir: &R,
) where
    R: Fn(&Path) -> io::Result<()> + ?Sized,
{
    let Some(model_dir) = core_speech::model_dir(models_root, model_id) else {
        return;
    };
    let Some(_lock) = ModelDirLock::try_lock(&model_dir) else {
        return;
    };
    prune_stale_files_locked_for(models_root, model_id, &model_dir, table, remove_dir);
}

fn is_staging_dir_live(path: &Path) -> bool {
    let key = normalize_lock_key(path);
    if staging_dir_locks()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .contains(&key)
    {
        return true;
    }
    let lock_path = path.join(MODEL_LOCK_FILE);
    let file = match OpenOptions::new().read(true).write(true).open(&lock_path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return false,
        Err(_) => return true,
    };
    match classify_try_lock_result(file.try_lock()) {
        Ok(Some(true)) => {
            let _ = file.unlock();
            drop(file);
            false
        }
        Ok(Some(false)) => false,
        Ok(None) | Err(_) => true,
    }
}

pub(crate) fn prune_stale_files_locked_for<R>(
    models_root: &Path,
    model_id: &str,
    model_dir: &Path,
    table: &[keytao_core::tinyasr::TinyAsrLanguage],
    remove_dir: &R,
) where
    R: Fn(&Path) -> io::Result<()> + ?Sized,
{
    let Ok(entries) = fs::read_dir(model_dir) else {
        return;
    };
    let active_dir = core_speech::read_installed_for(models_root, model_id, table).map(|m| m.dir);
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str == INSTALLED_MANIFEST_FILE
            || name_str == MODEL_LOCK_FILE
            || name_str == TINYASR_TX_LOCK_FILE
            || (model_id == core_speech::TINYASR_ID
                && name_str == keytao_core::tinyasr::TINYASR_LAST_LANGUAGE_FILE)
            || active_dir.as_deref() == Some(name_str)
        {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.is_dir() && name_str.starts_with(STAGING_PREFIX) && is_staging_dir_live(&path) {
            continue;
        }
        let result = if meta.is_dir() {
            remove_dir(&path)
        } else {
            fs::remove_file(&path)
        };
        if let Err(error) = result
            && error.kind() != io::ErrorKind::NotFound
        {
            tracing::debug!(path = %path.display(), %error, "Deferred speech model cleanup will retry at next startup");
        }
    }
}

fn build_status(
    installed: Option<InstalledSpeechModel>,
    active_download: Option<(u64, u64)>,
    remote: Option<&SpeechModelPackage>,
) -> SpeechModelStatus {
    let available_version = remote.map(|pkg| pkg.version.clone());
    let available_size = remote.and_then(|pkg| pkg.file.size);
    let state = if let Some((done, total)) = active_download {
        SpeechModelState::Downloading { done, total }
    } else if let Some(ref current) = installed {
        let has_update = remote.is_some_and(|pkg| {
            pkg.version != current.version
                || pkg
                    .file
                    .sha256
                    .as_deref()
                    .is_some_and(|sha| !sha.eq_ignore_ascii_case(&current.sha256))
        });
        if has_update {
            let pkg = remote.unwrap();
            SpeechModelState::Update {
                version: pkg.version.clone(),
                size: pkg.file.size.unwrap_or(current.size),
            }
        } else {
            SpeechModelState::Ready {
                version: current.version.clone(),
                size: current.size,
            }
        }
    } else {
        SpeechModelState::None
    };

    SpeechModelStatus {
        id: SENSEVOICE_SMALL_ID.into(),
        state,
        installed: installed.is_some(),
        installed_version: installed.as_ref().map(|m| m.version.clone()),
        installed_size: installed.as_ref().map(|m| m.size),
        available_version,
        available_size,
        model_path: installed.map(|m| m.model_path.to_string_lossy().into_owned()),
    }
}

/// Returns the current SenseVoice status. When `check_remote` is true, reads
/// the CDN manifest to discover size and available updates; network errors are
/// ignored so offline status checks still succeed.
pub async fn status(
    core: &Core,
    user_root: Option<&Path>,
    check_remote: bool,
) -> Result<SpeechModelStatus, CoreError> {
    let root = models_root(core, user_root);
    let installed = core_speech::read_installed(&root, SENSEVOICE_SMALL_ID);
    let active = core.speech_download_progress();
    let remote = if check_remote {
        crate::cdn::speech_model_package(SENSEVOICE_SMALL_ID, SENSEVOICE_SMALL_FORMAT)
            .await
            .ok()
            .flatten()
    } else {
        None
    };
    Ok(build_status(installed, active, remote.as_ref()))
}

/// Cancels an active SenseVoice model download, if any.
pub fn cancel(core: &Core) {
    core.cancel_speech_download();
}

/// Downloads or updates SenseVoiceSmall from our CDN.
pub async fn download(
    core: &Core,
    user_root: Option<&Path>,
) -> Result<SpeechModelStatus, CoreError> {
    download_with_hooks(core, user_root, available_space_for_path, default_dir_remover()).await
}

async fn download_with_hooks<F>(
    core: &Core,
    user_root: Option<&Path>,
    free_space: F,
    remove_dir: DirRemover,
) -> Result<SpeechModelStatus, CoreError>
where
    F: Fn(&Path) -> Result<u64, String>,
{
    let _guard = core.speech_model_lock.lock().await;
    let root = models_root(core, user_root);
    let result: Result<SpeechModelStatus, String> = AppOperation::run_async(
        "download_speech_model",
        download_inner(core, &root, &free_space, remove_dir),
    )
    .await;
    result.map_err(CoreError::Other)
}

struct ActiveDownloadGuard<'a>(&'a Core);

impl Drop for ActiveDownloadGuard<'_> {
    fn drop(&mut self) {
        self.0.set_speech_download_progress(None);
    }
}

async fn download_inner<F>(
    core: &Core,
    models_root: &Path,
    free_space: &F,
    remove_dir: DirRemover,
) -> Result<SpeechModelStatus, String>
where
    F: Fn(&Path) -> Result<u64, String>,
{
    let mut cancel = core.subscribe_speech_download_cancel();

    let package = tokio::select! {
        biased;
        _ = cancel.changed() => return Err(DOWNLOAD_CANCELLED.into()),
        lookup = crate::cdn::speech_model_package(SENSEVOICE_SMALL_ID, SENSEVOICE_SMALL_FORMAT) => lookup?,
    }
    .ok_or_else(|| "当前没有可用的语音模型版本，请稍后重试".to_owned())?;

    let expected_size = package.file.size.ok_or(crate::cdn::INVALID_FILE)?;
    let expected_sha256 = package
        .file
        .sha256
        .clone()
        .ok_or(crate::cdn::INVALID_FILE)?;
    let request = package.file.request()?;

    let model_dir = core_speech::model_dir(models_root, SENSEVOICE_SMALL_ID)
        .ok_or_else(|| "语音模型目录无效".to_owned())?;
    verify_free_space(&model_dir, expected_size, free_space)?;
    verify_free_space(&core.env().cache_dir, expected_size, free_space)?;

    core.set_speech_download_progress(Some((0, expected_size)));
    let _active = ActiveDownloadGuard(core);
    emit_download_progress(core, 0, expected_size);

    let mut last_percent = 0u32;
    let mut last_mb = 0u64;
    let temp = match download_with_progress(
        core,
        request,
        &mut cancel,
        Some(&package.file),
        Some(MAX_SPEECH_MODEL_BYTES),
        |done, total| {
            let total = if total > 0 { total } else { expected_size };
            core.set_speech_download_progress(Some((done, total)));
            let percent = progress_percent(done, total);
            let done_mb = done / 1_000_000;
            if done == total || percent != last_percent || done_mb != last_mb {
                last_percent = percent;
                last_mb = done_mb;
                emit_download_progress(core, done, total);
            }
        },
    )
    .await
    {
        Ok((temp, _)) => temp,
        Err(error) => {
            if error != DOWNLOAD_CANCELLED {
                crate::cdn::forget_manifests().await;
            }
            return Err(short_chinese_error(error));
        }
    };

    if cancel.has_changed().unwrap_or(false) {
        return Err(DOWNLOAD_CANCELLED.into());
    }

    let file_name = if core_speech::is_safe_segment(&package.file_name)
        && !is_reserved_version_name(&package.file_name)
    {
        package.file_name.clone()
    } else {
        SENSEVOICE_SMALL_FILE.to_owned()
    };

    let commit_root = models_root.to_path_buf();
    let commit_model_dir = model_dir.clone();
    let commit_version = package.version.clone();
    let commit_format = package.format.clone();
    tokio::task::spawn_blocking(move || {
        stage_and_commit_downloaded_model(
            &commit_root,
            &commit_model_dir,
            temp,
            &commit_version,
            &file_name,
            expected_size,
            &expected_sha256,
            &commit_format,
            &*remove_dir,
        )
    })
    .await
    .map_err(|_| "保存语音模型失败，请重试".to_owned())??;

    drop(_active);
    core.emit(CoreEvent::InstallProgress(InstallProgress {
        stage: DONE_STAGE.into(),
        percent: 100,
        message: "SenseVoice 模型已就绪".into(),
    }));

    let installed = core_speech::read_installed(models_root, SENSEVOICE_SMALL_ID);
    Ok(build_status(installed, None, Some(&package)))
}

#[allow(clippy::too_many_arguments)]
fn stage_and_commit_downloaded_model<R>(
    models_root: &Path,
    model_dir: &Path,
    temp: tempfile::NamedTempFile,
    version: &str,
    file_name: &str,
    expected_size: u64,
    expected_sha256: &str,
    format: &str,
    remove_dir: &R,
) -> Result<String, String>
where
    R: Fn(&Path) -> io::Result<()> + ?Sized,
{
    let mut stage_guard = create_staging_dir(model_dir)?;
    let staged_file = stage_guard.path().join(file_name);
    persist_or_copy(temp, &staged_file)?;
    commit_staging_dir(
        models_root,
        model_dir,
        &mut stage_guard,
        version,
        file_name,
        expected_size,
        expected_sha256,
        format,
        remove_dir,
    )
}

#[allow(clippy::too_many_arguments)]
fn commit_staging_dir<R>(
    models_root: &Path,
    model_dir: &Path,
    stage_guard: &mut StagingDirGuard,
    version: &str,
    file_name: &str,
    expected_size: u64,
    expected_sha256: &str,
    format: &str,
    remove_dir: &R,
) -> Result<String, String>
where
    R: Fn(&Path) -> io::Result<()> + ?Sized,
{
    commit_staging_dir_for(
        models_root,
        SENSEVOICE_SMALL_ID,
        model_dir,
        stage_guard,
        version,
        file_name,
        expected_size,
        expected_sha256,
        format,
        keytao_core::tinyasr::LANGUAGES,
        remove_dir,
        &|_| Ok(()),
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn commit_staging_dir_for<R, W>(
    models_root: &Path,
    model_id: &str,
    model_dir: &Path,
    stage_guard: &mut StagingDirGuard,
    version: &str,
    file_name: &str,
    expected_size: u64,
    expected_sha256: &str,
    format: &str,
    table: &[keytao_core::tinyasr::TinyAsrLanguage],
    remove_dir: &R,
    before_write: &W,
) -> Result<String, String>
where
    R: Fn(&Path) -> io::Result<()> + ?Sized,
    W: Fn(&str) -> Result<(), String> + ?Sized,
{
    let _dir_lock = ModelDirLock::lock(model_dir)?;
    before_write("rename_staging")?;
    let staging_path = stage_guard.prepare_for_rename()?;
    let dir_name = choose_available_version_dir(model_dir, version, expected_sha256)?;
    let target_dir = model_dir.join(&dir_name);
    fs::rename(&staging_path, &target_dir)
        .map_err(|_| "保存语音模型失败，请检查存储空间后重试".to_owned())?;
    stage_guard.disarm();

    before_write("write_manifest")?;
    let manifest = InstalledSpeechModelManifest {
        version: version.to_owned(),
        dir: dir_name.clone(),
        file_name: file_name.to_owned(),
        size: expected_size,
        sha256: expected_sha256.to_ascii_lowercase(),
        format: format.to_owned(),
    };
    let manifest_bytes =
        serde_json::to_vec_pretty(&manifest).map_err(|_| "保存语音模型记录失败".to_owned())?;
    let manifest_file = core_speech::manifest_path(models_root, model_id)
        .ok_or_else(|| "语音模型记录路径无效".to_owned())?;
    if let Err(error) = keytao_core::write_file_atomic(&manifest_file, &manifest_bytes) {
        let _ = remove_dir(&target_dir);
        tracing::warn!(%error, "Failed to write speech model manifest");
        return Err("保存语音模型记录失败，请重试".into());
    }

    before_write("prune_after_commit")?;
    // Best-effort removal of superseded versions and unlocked staging folders;
    // on Windows an open/mapped old file is left for startup cleanup.
    prune_stale_files_locked_for(models_root, model_id, model_dir, table, remove_dir);
    Ok(dir_name)
}

pub(crate) fn delete_model_dir_with<R, W>(
    models_root: &Path,
    model_id: &str,
    table: &[keytao_core::tinyasr::TinyAsrLanguage],
    remove_dir: &R,
    before_write: &W,
) -> Result<(), String>
where
    R: Fn(&Path) -> io::Result<()> + ?Sized,
    W: Fn(&str) -> Result<(), String> + ?Sized,
{
    let model_dir = core_speech::model_dir(models_root, model_id)
        .ok_or_else(|| "语音模型目录无效".to_owned())?;
    if !model_dir.is_dir() {
        return Ok(());
    }
    let _dir_lock = ModelDirLock::lock(&model_dir)?;
    before_write("remove_manifest")?;
    let manifest_file = core_speech::manifest_path(models_root, model_id)
        .ok_or_else(|| "语音模型记录路径无效".to_owned())?;
    match fs::remove_file(&manifest_file) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(_) => return Err("删除语音模型失败，请重试".into()),
    }
    before_write("prune_after_delete")?;
    prune_stale_files_locked_for(models_root, model_id, &model_dir, table, remove_dir);
    Ok(())
}

/// Streams a gzip file into `dest_path`, never writing more than `expected_size`
/// unpacked bytes, then verifies exact unpacked size and SHA-256.
pub(crate) fn unpack_gzip_verified(
    packed: &mut fs::File,
    dest_path: &Path,
    expected_size: u64,
    expected_sha256: &str,
) -> Result<(), String> {
    use flate2::read::MultiGzDecoder;
    use io::{BufReader, Read, Seek, Write};
    use sha2::{Digest, Sha256};

    if expected_size == 0 || expected_size > MAX_SPEECH_MODEL_BYTES {
        return Err(crate::cdn::INVALID_FILE.into());
    }
    let expected_digest = crate::cdn::parse_sha256_hex(expected_sha256)
        .ok_or_else(|| crate::cdn::INVALID_FILE.to_owned())?;
    packed
        .seek(io::SeekFrom::Start(0))
        .map_err(|_| "读取下载临时文件失败，请重试".to_owned())?;

    let mut decoder = MultiGzDecoder::new(BufReader::new(packed));
    let mut dest = fs::File::create(dest_path)
        .map_err(|_| "保存语音模型失败，请检查存储空间后重试".to_owned())?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    let mut written = 0u64;

    loop {
        let remaining = expected_size - written;
        if remaining == 0 {
            let extra = decoder
                .read(&mut buf[..1])
                .map_err(|_| "下载文件解压失败，请重试".to_owned())?;
            if extra > 0 {
                return Err("下载文件超过预期大小，已中止".into());
            }
            break;
        }
        let max_read = remaining.min(buf.len() as u64) as usize;
        let n = decoder
            .read(&mut buf[..max_read])
            .map_err(|_| "下载文件解压失败，请重试".to_owned())?;
        if n == 0 {
            break;
        }
        written += n as u64;
        hasher.update(&buf[..n]);
        dest.write_all(&buf[..n])
            .map_err(|_| "保存语音模型失败，请检查存储空间后重试".to_owned())?;
    }

    if written != expected_size {
        return Err("下载文件解压大小与发布记录不符，请重试".into());
    }
    if hasher.finalize().as_slice() != expected_digest.as_slice() {
        return Err(crate::cdn::DIGEST_MISMATCH.into());
    }
    dest.sync_all()
        .map_err(|_| "保存语音模型失败，请检查存储空间后重试".to_owned())?;
    Ok(())
}

/// Deletes the installed SenseVoice model.
pub async fn delete(
    core: &Core,
    user_root: Option<&Path>,
) -> Result<SpeechModelStatus, CoreError> {
    delete_with_remover(core, user_root, default_dir_remover()).await
}

async fn delete_with_remover(
    core: &Core,
    user_root: Option<&Path>,
    remove_dir: DirRemover,
) -> Result<SpeechModelStatus, CoreError> {
    let _guard = core.speech_model_lock.lock().await;
    let root = models_root(core, user_root);
    let result: Result<(), String> = tokio::task::spawn_blocking(move || {
        delete_model_dir_with(
            &root,
            SENSEVOICE_SMALL_ID,
            keytao_core::tinyasr::LANGUAGES,
            &*remove_dir,
            &|_| Ok(()),
        )
    })
    .await
    .map_err(|_| CoreError::Other("删除语音模型失败，请重试".into()))?;
    result.map_err(CoreError::Other)?;
    status(core, user_root, true).await
}

pub(crate) fn available_space_for_path(path: &Path) -> Result<u64, String> {
    let mut probe = path;
    while !probe.exists() {
        let Some(parent) = probe.parent() else {
            break;
        };
        if parent == probe {
            break;
        }
        probe = parent;
    }
    wanxiang::available_disk_space(probe)
}

pub(crate) fn verify_free_space<F>(path: &Path, expected_size: u64, free_space: &F) -> Result<(), String>
where
    F: Fn(&Path) -> Result<u64, String>,
{
    let available = free_space(path).map_err(|_| "无法检查磁盘空间，请重试".to_owned())?;
    let required = expected_size.saturating_add(DISK_HEADROOM_BYTES);
    if available < required {
        return Err(format!(
            "磁盘空间不足，至少需要 {} MB",
            required.div_ceil(1_000_000)
        ));
    }
    Ok(())
}

pub(crate) fn progress_percent(done: u64, total: u64) -> u32 {
    done.saturating_mul(100)
        .checked_div(total)
        .unwrap_or(0)
        .min(100) as u32
}

pub(crate) fn emit_download_progress(core: &Core, done: u64, total: u64) {
    let total_mb = total.div_ceil(1_000_000).max(1);
    let done_mb = ((done as f64) / 1_000_000.0).round() as u64;
    let done_mb = done_mb.min(total_mb);
    core.emit(CoreEvent::InstallProgress(InstallProgress {
        stage: DOWNLOAD_STAGE.into(),
        percent: progress_percent(done, total),
        message: format!("正在下载 {done_mb} / {total_mb} MB"),
    }));
}

pub(crate) fn short_chinese_error(error: String) -> String {
    if error == DOWNLOAD_CANCELLED {
        return error;
    }
    if error.contains("校验失败") {
        return crate::cdn::DIGEST_MISMATCH.into();
    }
    if error.contains("HTTP 404") {
        return "语音模型文件不存在，请稍后重试".into();
    }
    if error.contains("无法连接") {
        return "无法连接下载服务器，请检查网络后重试".into();
    }
    if error.contains("超时") {
        return "下载超时，请检查网络后重试".into();
    }
    if error.contains("下载中断") || error.contains("大小与发布记录不符") {
        return "下载中断，请检查网络后重试".into();
    }
    if error.contains("磁盘空间不足") || error.contains("No space left") {
        return "磁盘空间不足，请清理空间后重试".into();
    }
    error
}

fn is_reserved_version_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    if lower.is_empty()
        || lower == INSTALLED_MANIFEST_FILE
        || lower == MODEL_LOCK_FILE
        || lower.starts_with(STAGING_PREFIX)
        || lower.starts_with('.')
    {
        return true;
    }
    let stem = lower.split('.').next().unwrap_or("");
    matches!(
        stem,
        "con"
            | "prn"
            | "aux"
            | "nul"
            | "com0"
            | "com1"
            | "com2"
            | "com3"
            | "com4"
            | "com5"
            | "com6"
            | "com7"
            | "com8"
            | "com9"
            | "lpt0"
            | "lpt1"
            | "lpt2"
            | "lpt3"
            | "lpt4"
            | "lpt5"
            | "lpt6"
            | "lpt7"
            | "lpt8"
            | "lpt9"
    )
}

fn choose_version_dir_base(version: &str, sha256: &str) -> String {
    let short_hash = &sha256[..sha256.len().min(8)].to_ascii_lowercase();
    let trimmed_raw = version.trim();
    if is_reserved_version_name(trimmed_raw) {
        return format!("v-{short_hash}");
    }
    let sanitized: String = version
        .chars()
        .map(|ch| {
            if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.') {
                ch
            } else {
                '-'
            }
        })
        .collect();
    let base = sanitized.trim_matches('.').trim_matches('-');
    if base.is_empty()
        || is_reserved_version_name(base)
        || !core_speech::is_safe_segment(base)
    {
        format!("v-{short_hash}")
    } else if base.len() > 80 {
        let prefix = base[..64].trim_end_matches(['.', '-']);
        if prefix.is_empty() || is_reserved_version_name(prefix) {
            format!("v-{short_hash}")
        } else {
            format!("{prefix}-{short_hash}")
        }
    } else {
        base.to_owned()
    }
}

fn path_missing(path: &Path) -> bool {
    matches!(
        fs::symlink_metadata(path),
        Err(error) if error.kind() == io::ErrorKind::NotFound
    )
}

fn choose_available_version_dir(
    model_dir: &Path,
    version: &str,
    sha256: &str,
) -> Result<String, String> {
    let base = choose_version_dir_base(version, sha256);
    if path_missing(&model_dir.join(&base)) {
        return Ok(base);
    }
    for suffix in 2u32..=10_000 {
        let candidate = format!("{base}-{suffix}");
        if core_speech::is_safe_segment(&candidate) && path_missing(&model_dir.join(&candidate)) {
            return Ok(candidate);
        }
    }
    Err("保存语音模型失败，请检查存储空间后重试".to_owned())
}

pub(crate) fn create_staging_dir(model_dir: &Path) -> Result<StagingDirGuard, String> {
    let _dir_lock = ModelDirLock::lock(model_dir)?;
    let pid = std::process::id();
    for _ in 0..32 {
        let seq = NEXT_STAGING_ID.fetch_add(1, Ordering::Relaxed);
        let candidate = model_dir.join(format!("{STAGING_PREFIX}{pid}-{seq}"));
        match fs::create_dir(&candidate) {
            Ok(()) => {
                let lock_key = normalize_lock_key(&candidate);
                staging_dir_locks()
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .insert(lock_key.clone());
                let lock_path = candidate.join(MODEL_LOCK_FILE);
                let lock_file = OpenOptions::new()
                    .read(true)
                    .write(true)
                    .create(true)
                    .truncate(false)
                    .open(&lock_path)
                    .and_then(|file| {
                        let locked_os = classify_lock_result(file.lock())?;
                        Ok(locked_os.then_some(file))
                    });
                match lock_file {
                    Ok(lock_file) => {
                        return Ok(StagingDirGuard {
                            path: Some(candidate),
                            lock_key: Some(lock_key),
                            lock_file,
                        });
                    }
                    Err(_) => {
                        let _ = fs::remove_dir_all(&candidate);
                        staging_dir_locks()
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .remove(&lock_key);
                        return Err("无法创建临时下载目录，请重试".into());
                    }
                }
            }
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(_) => return Err("无法创建临时下载目录，请重试".into()),
        }
    }
    Err("无法创建临时下载目录，请重试".into())
}

fn persist_or_copy(mut temp: tempfile::NamedTempFile, destination: &Path) -> Result<(), String> {
    temp.as_file_mut()
        .sync_all()
        .map_err(|_| "保存语音模型失败，请检查存储空间后重试".to_owned())?;
    match temp.persist(destination) {
        Ok(_) => Ok(()),
        Err(persist_err) => {
            // Cross-device rename (e.g. separate cache/data filesystems): copy into staging dir.
            fs::copy(persist_err.file.path(), destination)
                .map_err(|_| "保存语音模型失败，请检查存储空间后重试".to_owned())?;
            let file = fs::File::open(destination)
                .map_err(|_| "保存语音模型失败，请重试".to_owned())?;
            let _ = file.sync_all();
            Ok(())
        }
    }
}

pub(crate) struct StagingDirGuard {
    path: Option<PathBuf>,
    lock_key: Option<PathBuf>,
    lock_file: Option<fs::File>,
}

impl StagingDirGuard {
    pub(crate) fn path(&self) -> &Path {
        self.path.as_deref().expect("staging dir already disarmed")
    }

    fn prepare_for_rename(&mut self) -> Result<PathBuf, String> {
        let path = self.path().to_path_buf();
        if let Some(file) = self.lock_file.take() {
            let _ = file.unlock();
            drop(file);
        }
        match fs::remove_file(path.join(MODEL_LOCK_FILE)) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(_) => return Err("保存语音模型失败，请重试".to_owned()),
        }
        Ok(path)
    }

    fn disarm(&mut self) {
        self.path = None;
        if let Some(file) = self.lock_file.take() {
            let _ = file.unlock();
            drop(file);
        }
        if let Some(key) = self.lock_key.take() {
            staging_dir_locks()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&key);
        }
    }
}

impl Drop for StagingDirGuard {
    fn drop(&mut self) {
        if let Some(file) = self.lock_file.take() {
            let _ = file.unlock();
            drop(file);
        }
        if let Some(path) = self.path.take() {
            let _ = fs::remove_dir_all(path);
        }
        if let Some(key) = self.lock_key.take() {
            staging_dir_locks()
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&key);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        AppEnv, EventSink,
        cdn::{
            tests::{TestCdn, assert_only_the_cdn_was_contacted, with},
            with_test_cdn_base,
        },
    };
    use serde_json::{Value, json};
    use std::sync::{Arc, Mutex};
    use tokio::{
        io::{AsyncReadExt, AsyncWriteExt},
        net::TcpListener,
    };

    struct CollectSink(Mutex<Vec<InstallProgress>>);

    impl CollectSink {
        fn new() -> Arc<Self> {
            Arc::new(Self(Mutex::new(Vec::new())))
        }

        fn events(&self) -> Vec<InstallProgress> {
            self.0.lock().unwrap().clone()
        }
    }

    impl EventSink for CollectSink {
        fn emit(&self, event: CoreEvent) {
            if let CoreEvent::InstallProgress(progress) = event {
                self.0.lock().unwrap().push(progress);
            }
        }
    }

    fn open_core(dir: &Path, platform: Platform) -> (Arc<Core>, Arc<CollectSink>) {
        let sink = CollectSink::new();
        let core = Core::new(
            AppEnv {
                data_dir: dir.join("data"),
                cache_dir: dir.join("cache"),
                resource_dir: dir.join("resources"),
                app_version: "4.0.0-test".into(),
                platform,
            },
            sink.clone(),
        )
        .unwrap();
        (core, sink)
    }

    fn model_entry(cdn: &TestCdn, name: &str, body: &[u8], version: &str) -> Value {
        with(
            cdn.file(name, body),
            json!({
                "version": version,
                "fileName": SENSEVOICE_SMALL_FILE,
                "source": "https://huggingface.co/FunAudioLLM/SenseVoiceSmall-GGUF",
                "format": SENSEVOICE_SMALL_FORMAT,
                "credit": "SenseVoiceSmall by FunAudioLLM / FunASR, Alibaba Group",
            }),
        )
    }

    async fn set_manifest(cdn: &TestCdn, manifest: Value) {
        cdn.manifest(manifest);
        with_test_cdn_base(&cdn.base, crate::cdn::forget_manifests()).await;
    }

    #[tokio::test]
    async fn foreign_or_missing_format_counts_as_no_usable_version() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);
        let cdn = TestCdn::start().await;

        for format_patch in [json!({"format": "sensevoice-small-2"}), json!({})] {
            let mut entry = with(
                cdn.file("sv.gguf", b"model-v1"),
                json!({
                    "version": "2026-06-21-aaaa1111",
                    "fileName": SENSEVOICE_SMALL_FILE,
                }),
            );
            entry.as_object_mut().unwrap().remove("format");
            entry = with(entry, format_patch);
            set_manifest(&cdn, json!({"models": {SENSEVOICE_SMALL_ID: entry}})).await;

            let st = with_test_cdn_base(&cdn.base, status(&core, None, true))
                .await
                .unwrap();
            assert_eq!(st.state, SpeechModelState::None);
            assert_eq!(st.available_version, None);
            assert_eq!(st.available_size, None);

            let err = with_test_cdn_base(&cdn.base, download(&core, None))
                .await
                .unwrap_err();
            assert!(err.to_string().contains("没有可用"), "{err}");
        }
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn fallback_url_is_never_used_even_when_only_fallback_is_reachable() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);
        let cdn = TestCdn::start().await;

        // Spin up a real reachable server representing Hugging Face fallbackUrl.
        let fallback_hits = Arc::new(AtomicU64::new(0));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let fallback_url = format!("http://{}/sensevoice-small-q8.gguf", listener.local_addr().unwrap());
        let fallback_task = tokio::spawn({
            let hits = fallback_hits.clone();
            async move {
                while let Ok((mut stream, _)) = listener.accept().await {
                    hits.fetch_add(1, Ordering::SeqCst);
                    let mut buf = [0u8; 512];
                    let _ = stream.read(&mut buf).await;
                    let _ = stream
                        .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nbody")
                        .await;
                }
            }
        });

        // Case A: CDN URL returns 404 while fallbackUrl is reachable.
        let body = b"model-bytes-404";
        let entry = with(
            model_entry(&cdn, "missing.gguf", body, "2026-06-21-11112222"),
            json!({
                "url": format!("{}/does-not-exist.gguf", cdn.base),
                "fallbackUrl": fallback_url,
            }),
        );
        set_manifest(&cdn, json!({"models": {SENSEVOICE_SMALL_ID: entry}})).await;

        let err = with_test_cdn_base(&cdn.base, download(&core, None))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("不存在") || err.to_string().contains("404"), "{err}");
        assert_eq!(fallback_hits.load(Ordering::SeqCst), 0);

        // Case B: manifest URL points directly to fallbackUrl (outside CDN).
        let entry_outside = with(
            model_entry(&cdn, "outside.gguf", body, "2026-06-21-11112222"),
            json!({
                "url": fallback_url,
                "fallbackUrl": fallback_url,
            }),
        );
        set_manifest(&cdn, json!({"models": {SENSEVOICE_SMALL_ID: entry_outside}})).await;

        let err = with_test_cdn_base(&cdn.base, download(&core, None))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("没有可用"), "{err}");
        assert_eq!(fallback_hits.load(Ordering::SeqCst), 0);

        fallback_task.abort();
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn download_update_and_delete_preserve_old_state_on_failures() {
        let dir = tempfile::tempdir().unwrap();
        let (core, sink) = open_core(dir.path(), Platform::MacOs);
        let cdn = TestCdn::start().await;

        // 1. Fresh download v1
        let v1_bytes = b"sensevoice-version-1-payload";
        set_manifest(
            &cdn,
            json!({
                "models": {
                    SENSEVOICE_SMALL_ID: model_entry(&cdn, "sv-v1.gguf", v1_bytes, "2026-06-21-11111111")
                }
            }),
        )
        .await;

        let before = with_test_cdn_base(&cdn.base, status(&core, None, true))
            .await
            .unwrap();
        assert_eq!(before.state, SpeechModelState::None);
        assert_eq!(before.available_size, Some(v1_bytes.len() as u64));

        let installed = with_test_cdn_base(&cdn.base, download(&core, None))
            .await
            .unwrap();
        assert_eq!(
            installed.state,
            SpeechModelState::Ready {
                version: "2026-06-21-11111111".into(),
                size: v1_bytes.len() as u64,
            }
        );
        assert!(installed.installed);
        let v1_path = PathBuf::from(installed.model_path.clone().unwrap());
        assert_eq!(fs::read(&v1_path).unwrap(), v1_bytes);
        assert!(sink.events().iter().any(|e| e.stage == DOWNLOAD_STAGE));
        assert!(sink.events().iter().any(|e| e.stage == DONE_STAGE));

        // 2. Wrong hash during update preserves v1 intact
        let v2_bytes = b"sensevoice-version-2-payload-longer";
        let bad_hash = with(
            model_entry(&cdn, "sv-v2.gguf", v2_bytes, "2026-07-01-22222222"),
            json!({"sha256": "ff".repeat(32)}),
        );
        set_manifest(&cdn, json!({"models": {SENSEVOICE_SMALL_ID: bad_hash}})).await;

        let err = with_test_cdn_base(&cdn.base, download(&core, None))
            .await
            .unwrap_err();
        assert_eq!(err.to_string(), crate::cdn::DIGEST_MISMATCH);
        assert_eq!(fs::read(&v1_path).unwrap(), v1_bytes);
        assert_eq!(
            core_speech::read_installed(&models_root(&core, None), SENSEVOICE_SMALL_ID)
                .unwrap()
                .version,
            "2026-06-21-11111111"
        );

        // 3. Full disk check rejects before starting and preserves v1
        set_manifest(
            &cdn,
            json!({
                "models": {
                    SENSEVOICE_SMALL_ID: model_entry(&cdn, "sv-v2.gguf", v2_bytes, "2026-07-01-22222222")
                }
            }),
        )
        .await;
        let _ = cdn.requests();
        let disk_err = with_test_cdn_base(
            &cdn.base,
            download_with_hooks(&core, None, |_| Ok(1024), default_dir_remover()),
        )
        .await
        .unwrap_err();
        assert!(disk_err.to_string().contains("磁盘空间不足"), "{disk_err}");
        // Only the manifest was fetched, never the model blob.
        assert!(!cdn.requests().iter().any(|p| p.contains("sv-v2.gguf")));
        assert_eq!(fs::read(&v1_path).unwrap(), v1_bytes);

        // 4. No network (unreachable endpoint) returns short Chinese error and preserves v1
        let closed = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let closed_base = format!("http://{}", closed.local_addr().unwrap());
        drop(closed);
        let net_err = with_test_cdn_base(&closed_base, download(&core, None))
            .await
            .unwrap_err();
        assert!(net_err.to_string().contains("无法连接"), "{net_err}");
        assert_eq!(fs::read(&v1_path).unwrap(), v1_bytes);

        // 5. Status detects available update
        let pending_update = with_test_cdn_base(&cdn.base, status(&core, None, true))
            .await
            .unwrap();
        assert_eq!(
            pending_update.state,
            SpeechModelState::Update {
                version: "2026-07-01-22222222".into(),
                size: v2_bytes.len() as u64,
            }
        );

        // 5. Update downloads v2 beside v1, replaces installed.json, and removes old v1 folder
        let updated = with_test_cdn_base(&cdn.base, download(&core, None))
            .await
            .unwrap();
        assert_eq!(
            updated.state,
            SpeechModelState::Ready {
                version: "2026-07-01-22222222".into(),
                size: v2_bytes.len() as u64,
            }
        );
        let v2_path = PathBuf::from(updated.model_path.clone().unwrap());
        assert_ne!(v1_path.parent(), v2_path.parent());
        assert_eq!(fs::read(&v2_path).unwrap(), v2_bytes);
        assert!(!v1_path.exists());

        // 6. Simulate a leftover old version folder (locked on Windows) and stale staging dir;
        //    next startup cleanup removes both while keeping v2 intact.
        let model_dir = core_speech::model_dir(&models_root(&core, None), SENSEVOICE_SMALL_ID).unwrap();
        let locked_old = model_dir.join("2026-06-21-11111111");
        let stale_stage = model_dir.join(".staging-999-0");
        fs::create_dir_all(&locked_old).unwrap();
        fs::write(locked_old.join(SENSEVOICE_SMALL_FILE), b"old-locked").unwrap();
        fs::create_dir_all(&stale_stage).unwrap();
        fs::write(stale_stage.join(SENSEVOICE_SMALL_FILE), b"half").unwrap();

        prune_stale_files(&core, None);
        assert!(!locked_old.exists());
        assert!(!stale_stage.exists());
        assert!(v2_path.is_file());

        // 7. Delete removes installed.json and version directory
        let deleted = with_test_cdn_base(&cdn.base, delete(&core, None))
            .await
            .unwrap();
        assert_eq!(deleted.state, SpeechModelState::None);
        assert!(!deleted.installed);
        assert!(!v2_path.exists());
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn half_download_and_cancel_leave_old_state_intact() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);

        // Truncated HTTP stream (half download)
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let expected_body = b"0123456789abcdef";
        let manifest_body = json!({
            "models": {
                SENSEVOICE_SMALL_ID: {
                    "version": "2026-06-21-half",
                    "fileName": SENSEVOICE_SMALL_FILE,
                    "format": SENSEVOICE_SMALL_FORMAT,
                    "url": format!("{base}/half.gguf"),
                    "size": expected_body.len(),
                    "sha256": format!("{:x}", <sha2::Sha256 as sha2::Digest>::digest(expected_body)),
                }
            }
        })
        .to_string();

        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut req = Vec::new();
                let mut buf = [0u8; 512];
                while !req.ends_with(b"\r\n\r\n") {
                    let n = stream.read(&mut buf).await.unwrap();
                    if n == 0 {
                        break;
                    }
                    req.extend_from_slice(&buf[..n]);
                }
                let head_line = String::from_utf8_lossy(&req);
                if head_line.contains("manifest.json") {
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        manifest_body.len(),
                        manifest_body
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                } else {
                    // Send only 5 of 16 bytes and close connection.
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n01234",
                        expected_body.len()
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                }
            }
        });

        crate::cdn::forget_manifests().await;
        let err = with_test_cdn_base(&base, download(&core, None))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("下载中断"), "{err}");
        assert_eq!(
            core_speech::read_installed(&models_root(&core, None), SENSEVOICE_SMALL_ID),
            None
        );
        server.await.unwrap();

        // Cancel during a stalled download
        let stall_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let stall_base = format!("http://{}", stall_listener.local_addr().unwrap());
        let task = tokio::spawn({
            let core = core.clone();
            let stall_base = stall_base.clone();
            async move { with_test_cdn_base(&stall_base, download(&core, None)).await }
        });
        let (_conn, _) = tokio::time::timeout(
            std::time::Duration::from_secs(5),
            stall_listener.accept(),
        )
        .await
        .expect("server never accepted connection")
        .unwrap();

        cancel(&core);
        let err = tokio::time::timeout(std::time::Duration::from_secs(2), task)
            .await
            .expect("cancel timed out")
            .unwrap()
            .unwrap_err();
        assert_eq!(err.to_string(), DOWNLOAD_CANCELLED);
        assert_eq!(
            core_speech::read_installed(&models_root(&core, None), SENSEVOICE_SMALL_ID),
            None
        );
    }

    #[tokio::test]
    async fn cleanup_sync_and_backup_do_not_see_speech_model_folder() {
        let dir = tempfile::tempdir().unwrap();
        let user_root = dir.path().join("rime");
        fs::create_dir_all(&user_root).unwrap();
        let (core, _) = open_core(dir.path(), Platform::Android);
        let cdn = TestCdn::start().await;
        let payload = b"sensevoice-model-bytes";
        set_manifest(
            &cdn,
            json!({
                "models": {
                    SENSEVOICE_SMALL_ID: model_entry(&cdn, "sv.gguf", payload, "2026-06-21-33333333")
                }
            }),
        )
        .await;

        let installed = with_test_cdn_base(&cdn.base, download(&core, Some(&user_root)))
            .await
            .unwrap();
        assert!(installed.installed);
        let model_path = PathBuf::from(installed.model_path.unwrap());
        assert!(
            model_path.starts_with(core.env().data_dir.join("no_backup").join("speech-models")),
            "Android model must live in no_backup/speech-models: {}",
            model_path.display()
        );
        assert!(!model_path.starts_with(&user_root));

        // 1. Orphan cleanup (`清理残留文件`) must not see speech models,
        //    neither in app data nor even if a co-located root has `speech-models`.
        let orphans = crate::package_orphans::report(&core, &user_root).unwrap();
        assert!(
            orphans
                .files
                .iter()
                .all(|f| !f.path.contains("speech-models") && !f.path.contains("sensevoice")),
            "unexpected orphan: {:?}",
            orphans.files
        );
        let colocated_speech = user_root.join(core_speech::SPEECH_MODELS_DIR).join("probe.gguf");
        fs::create_dir_all(colocated_speech.parent().unwrap()).unwrap();
        fs::write(&colocated_speech, b"probe").unwrap();
        let orphans_colocated = crate::package_orphans::report(&core, &user_root).unwrap();
        assert!(
            orphans_colocated
                .files
                .iter()
                .all(|f| !f.path.contains("speech-models")),
            "co-located speech-models leaked into orphan cleanup: {:?}",
            orphans_colocated.files
        );
        fs::remove_dir_all(user_root.join(core_speech::SPEECH_MODELS_DIR)).unwrap();

        // 2. Legacy migration backup must not move or archive the speech model.
        fs::write(user_root.join("default.yaml"), "schema_list: []\n").unwrap();
        assert!(crate::package_migration::migrate_if_needed(&core, &user_root, &user_root).unwrap());
        assert!(model_path.is_file(), "migration must leave speech model untouched");
        let migrations_dir = user_root.join("migrations");
        if migrations_dir.is_dir() {
            let mut stack = vec![migrations_dir];
            while let Some(next) = stack.pop() {
                for entry in fs::read_dir(next).unwrap().flatten() {
                    let path = entry.path();
                    assert!(
                        !path.to_string_lossy().contains("sensevoice"),
                        "speech model leaked into backup: {}",
                        path.display()
                    );
                    if path.is_dir() {
                        stack.push(path);
                    }
                }
            }
        }

        // 3. Scheme profile sync export must not include speech models.
        let profile = crate::scheme_sync::export_profile(&core).unwrap();
        let profile_text = serde_json::to_string(&profile).unwrap();
        assert!(!profile_text.contains("sensevoice"));
        assert!(!profile_text.contains("speech-models"));

        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn windows_locked_dir_delete_and_immediate_redownload_uses_fresh_suffix_and_cleans_later() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::Windows);
        let cdn = TestCdn::start().await;
        let payload = b"sensevoice-windows-payload";
        let version = "2026-06-21-win";
        set_manifest(
            &cdn,
            json!({
                "models": {
                    SENSEVOICE_SMALL_ID: model_entry(&cdn, "sv-win.gguf", payload, version)
                }
            }),
        )
        .await;

        let locked_dirs = Arc::new(Mutex::new(HashSet::<PathBuf>::new()));
        let make_remover = |locked: Arc<Mutex<HashSet<PathBuf>>>| -> DirRemover {
            Arc::new(move |path: &Path| {
                if locked.lock().unwrap().contains(path) {
                    return Err(io::Error::new(
                        io::ErrorKind::PermissionDenied,
                        "simulated Windows sharing violation",
                    ));
                }
                fs::remove_dir_all(path)
            })
        };

        // 1. Install v1 -> directory `<version>`
        let first = with_test_cdn_base(
            &cdn.base,
            download_with_hooks(
                &core,
                None,
                available_space_for_path,
                make_remover(locked_dirs.clone()),
            ),
        )
        .await
        .unwrap();
        let first_dir = PathBuf::from(first.model_path.as_deref().unwrap())
            .parent()
            .unwrap()
            .to_path_buf();
        assert_eq!(first_dir.file_name().unwrap(), version);

        // 2. Simulate keytao-voice.exe keeping the GGUF mapped while user clicks Delete.
        locked_dirs.lock().unwrap().insert(first_dir.clone());
        let deleted = with_test_cdn_base(
            &cdn.base,
            delete_with_remover(&core, None, make_remover(locked_dirs.clone())),
        )
        .await
        .unwrap();
        assert!(!deleted.installed);
        assert!(first_dir.is_dir(), "locked folder stays on disk until helper exits");

        // 3. Immediately re-download the exact same version -> picks `<version>-2`.
        let second = with_test_cdn_base(
            &cdn.base,
            download_with_hooks(
                &core,
                None,
                available_space_for_path,
                make_remover(locked_dirs.clone()),
            ),
        )
        .await
        .unwrap();
        assert!(second.installed);
        let second_dir = PathBuf::from(second.model_path.as_deref().unwrap())
            .parent()
            .unwrap()
            .to_path_buf();
        assert_eq!(
            second_dir.file_name().unwrap().to_str().unwrap(),
            format!("{version}-2")
        );
        assert!(first_dir.is_dir());
        assert_eq!(fs::read(second.model_path.as_deref().unwrap()).unwrap(), payload);

        // 4. Lock `<version>-2` too, delete and re-download -> picks `<version>-3`.
        locked_dirs.lock().unwrap().insert(second_dir.clone());
        with_test_cdn_base(
            &cdn.base,
            delete_with_remover(&core, None, make_remover(locked_dirs.clone())),
        )
        .await
        .unwrap();
        let third = with_test_cdn_base(
            &cdn.base,
            download_with_hooks(
                &core,
                None,
                available_space_for_path,
                make_remover(locked_dirs.clone()),
            ),
        )
        .await
        .unwrap();
        let third_dir = PathBuf::from(third.model_path.as_deref().unwrap())
            .parent()
            .unwrap()
            .to_path_buf();
        assert_eq!(
            third_dir.file_name().unwrap().to_str().unwrap(),
            format!("{version}-3")
        );

        // 5. Helper exits (locks released) -> startup cleanup removes old dirs, keeps active + manifest + .lock.
        locked_dirs.lock().unwrap().clear();
        prune_stale_files(&core, None);
        assert!(!first_dir.exists());
        assert!(!second_dir.exists());
        assert!(third_dir.is_dir());
        let model_dir = core_speech::model_dir(&models_root(&core, None), SENSEVOICE_SMALL_ID).unwrap();
        assert!(model_dir.join(INSTALLED_MANIFEST_FILE).is_file());
        assert!(model_dir.join(MODEL_LOCK_FILE).is_file());
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn cross_process_locks_protect_staging_and_skip_startup_when_busy() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);
        let root = models_root(&core, None);
        let model_dir = core_speech::model_dir(&root, SENSEVOICE_SMALL_ID).unwrap();
        fs::create_dir_all(&model_dir).unwrap();

        // 1. Live staging dir held by create_staging_dir survives a second App's Core::new startup cleanup.
        let live_stage = create_staging_dir(&model_dir).unwrap();
        let live_path = live_stage.path().to_path_buf();
        fs::write(live_path.join(SENSEVOICE_SMALL_FILE), b"in-progress").unwrap();

        // Simulate a separate process holding a staging dir via OS file lock only (not in STAGING_DIR_LOCKS).
        let ext_stage = model_dir.join(".staging-external-1");
        fs::create_dir_all(&ext_stage).unwrap();
        fs::write(ext_stage.join(SENSEVOICE_SMALL_FILE), b"ext-progress").unwrap();
        let ext_lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(ext_stage.join(MODEL_LOCK_FILE))
            .unwrap();
        ext_lock.lock().unwrap();

        // Dead staging dir (lock free) and legacy staging dir (no lock file) should be pruned.
        let dead_stage = model_dir.join(".staging-dead-2");
        fs::create_dir_all(&dead_stage).unwrap();
        fs::write(dead_stage.join(MODEL_LOCK_FILE), b"").unwrap();
        fs::write(dead_stage.join(SENSEVOICE_SMALL_FILE), b"dead").unwrap();
        let legacy_stage = model_dir.join(".staging-legacy-3");
        fs::create_dir_all(&legacy_stage).unwrap();

        // Second App starts up -> Core::new runs prune_stale_files.
        let (_second_core, _) = open_core(dir.path(), Platform::MacOs);
        assert!(live_path.is_dir(), "in-process live staging dir must survive");
        assert!(ext_stage.is_dir(), "external-process live staging dir must survive");
        assert!(!dead_stage.exists(), "unlocked dead staging dir must be pruned");
        assert!(!legacy_stage.exists(), "legacy dead staging dir must be pruned");
        assert!(model_dir.join(MODEL_LOCK_FILE).is_file(), ".lock must not be deleted");

        // Release external lock -> next startup prunes it.
        ext_lock.unlock().unwrap();
        drop(ext_lock);
        prune_stale_files(&core, None);
        assert!(!ext_stage.exists());
        assert!(live_path.is_dir());
        drop(live_stage);

        // 2. Startup cleanup must NOT block when .lock is held externally; it skips immediately.
        let stale_old = model_dir.join("old-version-leftover");
        fs::create_dir_all(&stale_old).unwrap();
        let external_dir_lock = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(model_dir.join(MODEL_LOCK_FILE))
            .unwrap();
        external_dir_lock.lock().unwrap();

        let started = std::time::Instant::now();
        prune_stale_files(&core, None);
        assert!(started.elapsed() < std::time::Duration::from_secs(1));
        assert!(stale_old.is_dir(), "startup cleanup must skip when .lock is held");

        external_dir_lock.unlock().unwrap();
        drop(external_dir_lock);
        prune_stale_files(&core, None);
        assert!(!stale_old.exists());

        // 3. Unsupported lock platform errors fall back to in-process lock alone.
        assert!(
            !classify_lock_result(Err(io::Error::new(io::ErrorKind::Unsupported, "no flock")))
                .unwrap()
        );
        assert_eq!(
            classify_try_lock_result(Err(TryLockError::Error(io::Error::new(
                io::ErrorKind::Unsupported,
                "no flock"
            ))))
            .unwrap(),
            Some(false)
        );
        assert_eq!(
            classify_try_lock_result(Err(TryLockError::WouldBlock)).unwrap(),
            None
        );
    }

    #[tokio::test]
    async fn network_download_does_not_hold_model_dir_lock() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);
        let root = models_root(&core, None);
        let model_dir = core_speech::model_dir(&root, SENSEVOICE_SMALL_ID).unwrap();
        fs::create_dir_all(&model_dir).unwrap();

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let expected_body = b"0123456789abcdef";
        let manifest_body = json!({
            "models": {
                SENSEVOICE_SMALL_ID: {
                    "version": "2026-06-21-locktest",
                    "fileName": SENSEVOICE_SMALL_FILE,
                    "format": SENSEVOICE_SMALL_FORMAT,
                    "url": format!("{base}/slow.gguf"),
                    "size": expected_body.len(),
                    "sha256": format!("{:x}", <sha2::Sha256 as sha2::Digest>::digest(expected_body)),
                }
            }
        })
        .to_string();

        let (blob_started_tx, blob_started_rx) = tokio::sync::oneshot::channel();
        let (release_blob_tx, release_blob_rx) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            let mut blob_started_tx = Some(blob_started_tx);
            let mut release_blob_rx = Some(release_blob_rx);
            for _ in 0..2 {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut req = Vec::new();
                let mut buf = [0u8; 512];
                while !req.ends_with(b"\r\n\r\n") {
                    let n = stream.read(&mut buf).await.unwrap();
                    if n == 0 {
                        break;
                    }
                    req.extend_from_slice(&buf[..n]);
                }
                let head_line = String::from_utf8_lossy(&req);
                if head_line.contains("manifest.json") {
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        manifest_body.len(),
                        manifest_body
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                } else {
                    if let Some(tx) = blob_started_tx.take() {
                        let _ = tx.send(());
                    }
                    if let Some(rx) = release_blob_rx.take() {
                        let _ = rx.await;
                    }
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        expected_body.len()
                    );
                    let _ = stream.write_all(resp.as_bytes()).await;
                    let _ = stream.write_all(expected_body).await;
                }
            }
        });

        crate::cdn::forget_manifests().await;
        let task = tokio::spawn({
            let core = core.clone();
            async move { with_test_cdn_base(&base, download(&core, None)).await }
        });

        blob_started_rx.await.unwrap();
        // While network transfer is paused mid-download, .lock MUST be free.
        let lock = ModelDirLock::try_lock(&model_dir);
        assert!(lock.is_some(), ".lock must not be held during network download");
        drop(lock);

        release_blob_tx.send(()).unwrap();
        let installed = task.await.unwrap().unwrap();
        assert!(installed.installed);
        server.await.unwrap();
    }

    #[test]
    fn two_finished_downloads_keep_manifest_complete_and_later_wins() {
        let dir = tempfile::tempdir().unwrap();
        let models_root = core_speech::models_dir(&dir.path().join("data"));
        let model_dir = core_speech::model_dir(&models_root, SENSEVOICE_SMALL_ID).unwrap();
        fs::create_dir_all(&model_dir).unwrap();

        let payload_a = b"model-payload-A";
        let payload_b = b"model-payload-BBBB";
        let sha_a = format!("{:x}", <sha2::Sha256 as sha2::Digest>::digest(payload_a));
        let sha_b = format!("{:x}", <sha2::Sha256 as sha2::Digest>::digest(payload_b));

        // Both downloads have already staged their files before either commits.
        let mut stage_a = create_staging_dir(&model_dir).unwrap();
        fs::write(stage_a.path().join(SENSEVOICE_SMALL_FILE), payload_a).unwrap();
        let mut stage_b = create_staging_dir(&model_dir).unwrap();
        fs::write(stage_b.path().join(SENSEVOICE_SMALL_FILE), payload_b).unwrap();

        // Commit A first; B's live staging dir must survive A's post-commit cleanup.
        let dir_a = commit_staging_dir(
            &models_root,
            &model_dir,
            &mut stage_a,
            "2026-06-21-same",
            SENSEVOICE_SMALL_FILE,
            payload_a.len() as u64,
            &sha_a,
            SENSEVOICE_SMALL_FORMAT,
            &|path: &Path| fs::remove_dir_all(path),
        )
        .unwrap();
        assert_eq!(dir_a, "2026-06-21-same");
        assert!(stage_b.path().is_dir(), "live staging dir B must survive A's commit cleanup");

        // Concurrent reader polls read_installed while B commits and later commits run:
        // installed.json must NEVER point to a missing or incomplete folder.
        let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let reader = std::thread::spawn({
            let stop = stop.clone();
            let models_root = models_root.clone();
            move || {
                while !stop.load(Ordering::Relaxed) {
                    let installed = core_speech::read_installed(&models_root, SENSEVOICE_SMALL_ID)
                        .expect("installed.json must always point to a complete folder");
                    match fs::read(&installed.model_path) {
                        Ok(bytes) => assert_eq!(bytes.len() as u64, installed.size),
                        // Only a replaced version may go away after it was looked up.
                        Err(_) => assert_ne!(
                            core_speech::read_installed(&models_root, SENSEVOICE_SMALL_ID)
                                .unwrap()
                                .dir,
                            installed.dir
                        ),
                    }
                }
            }
        });

        let dir_b = commit_staging_dir(
            &models_root,
            &model_dir,
            &mut stage_b,
            "2026-06-21-same",
            SENSEVOICE_SMALL_FILE,
            payload_b.len() as u64,
            &sha_b,
            SENSEVOICE_SMALL_FORMAT,
            &|path: &Path| fs::remove_dir_all(path),
        )
        .unwrap();
        stop.store(true, Ordering::Relaxed);
        reader.join().unwrap();

        assert_eq!(dir_b, "2026-06-21-same-2");
        let current = core_speech::read_installed(&models_root, SENSEVOICE_SMALL_ID).unwrap();
        assert_eq!(current.dir, "2026-06-21-same-2");
        assert_eq!(fs::read(&current.model_path).unwrap(), payload_b);
        assert!(!model_dir.join(&dir_a).exists(), "superseded dir A cleaned up after B wins");
    }

    #[tokio::test]
    async fn reserved_and_device_version_names_use_hashed_directory() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::Windows);
        let cdn = TestCdn::start().await;
        let payload = b"reserved-version-payload";
        let sha = format!("{:x}", <sha2::Sha256 as sha2::Digest>::digest(payload));
        let expected_prefix = format!("v-{}", &sha[..8]);

        for version in [
            "installed.json",
            "INSTALLED.JSON",
            ".lock",
            ".staging-123",
            ".staging",
            "con",
            "CON",
            "nul",
            "NUL.gguf",
            "prn",
            "aux",
            "com1",
            "lpt9",
        ] {
            assert_eq!(
                choose_version_dir_base(version, &sha),
                expected_prefix,
                "version={version}"
            );
        }

        // End-to-end install with version "installed.json" and "con" both succeed cleanly.
        for version in ["installed.json", ".lock", "con"] {
            set_manifest(
                &cdn,
                json!({
                    "models": {
                        SENSEVOICE_SMALL_ID: model_entry(&cdn, "sv.gguf", payload, version)
                    }
                }),
            )
            .await;
            let installed = with_test_cdn_base(&cdn.base, download(&core, None))
                .await
                .unwrap();
            assert!(installed.installed, "version={version}");
            let folder_name = PathBuf::from(installed.model_path.unwrap())
                .parent()
                .unwrap()
                .file_name()
                .unwrap()
                .to_string_lossy()
                .into_owned();
            assert!(
                folder_name == expected_prefix || folder_name.starts_with(&format!("{expected_prefix}-")),
                "version={version} -> folder={folder_name}"
            );
        }
        assert_only_the_cdn_was_contacted();
    }

    #[test]
    fn ios_startup_cleanup_prunes_app_group_folder_not_data_dir() {
        let dir = tempfile::tempdir().unwrap();
        let app_group = dir.path().join("app-group");
        let ios_user_root = app_group.join("keytao");
        fs::create_dir_all(&ios_user_root).unwrap();

        // Put a sentinel folder in data_dir/speech-models (must NOT be touched on iOS).
        let data_stale = core_speech::models_dir(&dir.path().join("data"))
            .join(SENSEVOICE_SMALL_ID)
            .join("data-dir-sentinel");
        fs::create_dir_all(&data_stale).unwrap();

        // Put a stale folder and an active model in <AppGroup>/speech-models.
        let group_models = core_speech::ios_models_dir(&ios_user_root);
        let group_model_dir = core_speech::model_dir(&group_models, SENSEVOICE_SMALL_ID).unwrap();
        let active_dir = group_model_dir.join("2026-06-21-ios");
        let stale_dir = group_model_dir.join("stale-ios-old");
        fs::create_dir_all(&active_dir).unwrap();
        fs::create_dir_all(&stale_dir).unwrap();
        let body = b"ios-model";
        fs::write(active_dir.join(SENSEVOICE_SMALL_FILE), body).unwrap();
        let manifest = InstalledSpeechModelManifest {
            version: "2026-06-21-ios".into(),
            dir: "2026-06-21-ios".into(),
            file_name: SENSEVOICE_SMALL_FILE.into(),
            size: body.len() as u64,
            sha256: "a".repeat(64),
            format: SENSEVOICE_SMALL_FORMAT.into(),
        };
        fs::write(
            group_model_dir.join(INSTALLED_MANIFEST_FILE),
            serde_json::to_vec(&manifest).unwrap(),
        )
        .unwrap();

        // Core::new on iOS does not touch data_dir/speech-models; set_ios_prediction_auth_root cleans App Group.
        let (core, _) = open_core(dir.path(), Platform::Ios);
        assert!(data_stale.is_dir(), "iOS Core::new must not prune data_dir/speech-models");
        assert!(stale_dir.is_dir(), "App Group not known until set_ios_prediction_auth_root");

        core.set_ios_prediction_auth_root(ios_user_root);
        assert!(!stale_dir.exists(), "iOS startup must prune stale folder in App Group");
        assert!(active_dir.is_dir(), "active iOS model must remain intact");
        assert!(data_stale.is_dir(), "data_dir/speech-models must remain untouched");
    }
}
