//! TinyASR offline speech recognition model and language management.
//!
//! Reuses `speech_models` locking, staging, atomic commit, pruning, and delete
//! primitives with per-model ids (`tinyasr-<pack>`, `tinyasr-lid`, `tinyasr-vad`,
//! and `tinyasr`). All files are stored unpacked on disk; downloads verify
//! packed size/SHA-256 during transfer and stream-gunzip into a staging folder
//! while enforcing `unpackedSize` and `unpackedSha256`.

use std::{
    collections::{BTreeMap, HashSet},
    fs,
    io::Write,
    path::Path,
    sync::Arc,
};

use keytao_core::{
    runtime_log::AppOperation,
    speech_models::{self as core_speech, InstalledSpeechModel},
    tinyasr::{
        self as core_tinyasr, LANGUAGES, TINYASR_CONFIG_FILE, TINYASR_CONFIG_FORMAT, TINYASR_ID,
        TINYASR_LID_FILE, TINYASR_LID_FORMAT, TINYASR_LID_ID, TINYASR_PACK_FORMAT,
        TINYASR_VAD_FILE, TINYASR_VAD_FORMAT, TINYASR_VAD_ID, TinyAsrConfig,
        TinyAsrConfigLanguage, TinyAsrLanguage, ZH_ID, ZH_SIMPLIFIED_CODE, ZH_TRADITIONAL_CODE,
    },
};
use serde::Serialize;

use crate::{
    Core, CoreError, CoreEvent,
    cdn::{SchemesManifest, SpeechModelPackage},
    download::{DOWNLOAD_CANCELLED, download_with_progress},
    events::InstallProgress,
    speech_models::{
        self, DONE_STAGE, DirRemover, MAX_SPEECH_MODEL_BYTES, ModelDirLock, StagingDirGuard,
        TINYASR_TX_LOCK_FILE, available_space_for_path, commit_staging_dir_for, create_staging_dir,
        default_dir_remover, delete_model_dir_with, emit_download_progress, progress_percent,
        short_chinese_error, unpack_gzip_verified, verify_free_space,
    },
};

type WriteHook = Arc<dyn Fn(&str) -> Result<(), String> + Send + Sync>;

fn noop_write_hook() -> WriteHook {
    Arc::new(|_| Ok(()))
}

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

struct ActiveTinyAsrDownloadGuard<'a>(&'a Core);

impl Drop for ActiveTinyAsrDownloadGuard<'_> {
    fn drop(&mut self) {
        self.0.set_tinyasr_download_progress(None);
    }
}

struct AssetSpec {
    model_id: String,
    file_name: String,
    format: &'static str,
}

struct StagedAsset {
    model_id: String,
    version: String,
    file_name: String,
    unpacked_size: u64,
    unpacked_sha256: String,
    format: &'static str,
    stage: StagingDirGuard,
}

fn lock_tinyasr_tx(models_root: &Path) -> Result<ModelDirLock, String> {
    let tinyasr_dir = core_speech::model_dir(models_root, TINYASR_ID)
        .ok_or_else(|| "语音模型目录无效".to_owned())?;
    ModelDirLock::lock_named(&tinyasr_dir, TINYASR_TX_LOCK_FILE)
}

/// Removes stale staging folders and superseded/deleted version directories for
/// all TinyASR model folders under `models_root`. Never blocks startup: skips
/// if a TinyASR transaction lock is currently held.
pub(crate) fn prune_stale_files_in(models_root: &Path) {
    prune_stale_files_in_for(models_root, LANGUAGES, &|path: &Path| {
        fs::remove_dir_all(path)
    });
}

pub(crate) fn prune_stale_files_in_for<R>(
    models_root: &Path,
    table: &[TinyAsrLanguage],
    remove_dir: &R,
) where
    R: Fn(&Path) -> std::io::Result<()> + ?Sized,
{
    let Some(tinyasr_dir) = core_speech::model_dir(models_root, TINYASR_ID) else {
        return;
    };
    let _tx_lock = if tinyasr_dir.is_dir() {
        let Some(lock) = ModelDirLock::try_lock_named(&tinyasr_dir, TINYASR_TX_LOCK_FILE) else {
            return;
        };
        Some(lock)
    } else {
        None
    };

    let mut ids: HashSet<String> = HashSet::new();
    ids.insert(TINYASR_ID.into());
    ids.insert(TINYASR_LID_ID.into());
    ids.insert(TINYASR_VAD_ID.into());
    for lang in table {
        ids.insert(core_tinyasr::pack_model_id(lang.pack));
    }
    if let Ok(entries) = fs::read_dir(models_root) {
        for entry in entries.flatten() {
            if let Some(name) = entry.file_name().to_str()
                && name.starts_with("tinyasr-")
                && core_speech::is_safe_segment(name)
            {
                ids.insert(name.to_owned());
            }
        }
    }
    for model_id in ids {
        speech_models::prune_stale_files_in_for_table_with(models_root, &model_id, table, remove_dir);
    }
}

fn build_status_for(
    core: &Core,
    models_root: &Path,
    table: &[TinyAsrLanguage],
    manifest: Option<&SchemesManifest>,
) -> TinyAsrStatus {
    let installed_config = core_tinyasr::read_installed_config_for(models_root, table);
    let enabled_ids: HashSet<&str> = installed_config
        .as_ref()
        .map(|(_, cfg)| cfg.languages.iter().map(|l| l.id.as_str()).collect())
        .unwrap_or_default();
    let traditional = installed_config
        .as_ref()
        .is_some_and(|(_, cfg)| cfg.is_traditional());

    let mut installed_packs: HashSet<&str> = HashSet::new();
    let mut installed_size = 0u64;
    let mut seen_packs: HashSet<&str> = HashSet::new();
    for lang in table {
        if seen_packs.insert(lang.pack) {
            let model_id = core_tinyasr::pack_model_id(lang.pack);
            if let Some(installed) = core_speech::read_installed_for(models_root, &model_id, table)
            {
                installed_packs.insert(lang.pack);
                installed_size = installed_size.saturating_add(installed.size);
            }
        }
    }
    if let Some(lid) = core_speech::read_installed_for(models_root, TINYASR_LID_ID, table) {
        installed_size = installed_size.saturating_add(lid.size);
    }
    if let Some(vad) = core_speech::read_installed_for(models_root, TINYASR_VAD_ID, table) {
        installed_size = installed_size.saturating_add(vad.size);
    }

    let languages = table
        .iter()
        .map(|lang| {
            let pack_id = core_tinyasr::pack_model_id(lang.pack);
            let size = manifest
                .and_then(|m| {
                    crate::cdn::extract_packed_speech_model(m, &pack_id, TINYASR_PACK_FORMAT)
                })
                .and_then(|pkg| pkg.file.size);
            TinyAsrLanguageStatus {
                id: lang.id.to_owned(),
                name: lang.name.to_owned(),
                pack: lang.pack.to_owned(),
                enabled: enabled_ids.contains(lang.id),
                installed: installed_packs.contains(lang.pack),
                size,
            }
        })
        .collect();

    let downloading = core
        .tinyasr_download_progress()
        .map(|(language, done, total)| TinyAsrDownload {
            language,
            done,
            total,
        });

    TinyAsrStatus {
        languages,
        traditional,
        installed_size,
        downloading,
        model_path: installed_config
            .as_ref()
            .map(|(m, _)| m.model_path.to_string_lossy().into_owned()),
        version: installed_config.map(|(m, _)| m.version),
    }
}

/// Returns the current TinyASR status. When `check_remote` is true, reads the
/// CDN manifest for packed sizes; network errors are ignored so offline status
/// checks still succeed with `size: None`.
pub async fn status(
    core: &Core,
    user_root: Option<&Path>,
    check_remote: bool,
) -> Result<TinyAsrStatus, CoreError> {
    status_for(core, user_root, LANGUAGES, check_remote).await
}

async fn status_for(
    core: &Core,
    user_root: Option<&Path>,
    table: &[TinyAsrLanguage],
    check_remote: bool,
) -> Result<TinyAsrStatus, CoreError> {
    let root = speech_models::models_root(core, user_root);
    let manifest = if check_remote {
        crate::cdn::schemes_manifest().await.ok()
    } else {
        None
    };
    Ok(build_status_for(core, &root, table, manifest.as_ref()))
}

fn relative_model_path(model_id: &str, installed: &InstalledSpeechModel) -> String {
    format!("{model_id}/{}/{}", installed.dir, installed.file_name)
}

fn commit_config_locked<R, W>(
    models_root: &Path,
    config: &TinyAsrConfig,
    table: &[TinyAsrLanguage],
    remove_dir: &R,
    before_write: &W,
) -> Result<(), String>
where
    R: Fn(&Path) -> std::io::Result<()> + ?Sized,
    W: Fn(&str) -> Result<(), String> + ?Sized,
{
    config.validate_files_for(models_root, table)?;
    let (bytes, version, sha256) = config.content_version_for(table)?;
    let tinyasr_dir = core_speech::model_dir(models_root, TINYASR_ID)
        .ok_or_else(|| "语音模型目录无效".to_owned())?;
    let mut stage = create_staging_dir(&tinyasr_dir)?;
    let staged_config = stage.path().join(TINYASR_CONFIG_FILE);
    let mut file = fs::File::create(&staged_config)
        .map_err(|_| "保存语音模型配置失败，请检查存储空间后重试".to_owned())?;
    file.write_all(&bytes)
        .and_then(|_| file.sync_all())
        .map_err(|_| "保存语音模型配置失败，请检查存储空间后重试".to_owned())?;
    drop(file);
    let prefix = format!("{TINYASR_ID}:");
    let scoped_hook = |step: &str| before_write(&format!("{prefix}{step}"));
    commit_staging_dir_for(
        models_root,
        TINYASR_ID,
        &tinyasr_dir,
        &mut stage,
        &version,
        TINYASR_CONFIG_FILE,
        bytes.len() as u64,
        &sha256,
        TINYASR_CONFIG_FORMAT,
        table,
        remove_dir,
        &scoped_hook,
    )?;
    Ok(())
}

fn build_config_with_language_enabled(
    models_root: &Path,
    existing: Option<&TinyAsrConfig>,
    lang: &TinyAsrLanguage,
    installed_pack: &InstalledSpeechModel,
    installed_lid: &InstalledSpeechModel,
    installed_vad: &InstalledSpeechModel,
    table: &[TinyAsrLanguage],
) -> Result<TinyAsrConfig, String> {
    let mut by_id: BTreeMap<&str, TinyAsrConfigLanguage> = BTreeMap::new();
    if let Some(cfg) = existing {
        for item in &cfg.languages {
            if let Some(spec) = core_tinyasr::find_language_in(table, &item.id) {
                by_id.insert(spec.id, item.clone());
            }
        }
    }
    let pack_id = core_tinyasr::pack_model_id(lang.pack);
    by_id.entry(lang.id).or_insert_with(|| TinyAsrConfigLanguage {
        id: lang.id.to_owned(),
        code: lang.code.to_owned(),
        lid: lang.lid.to_owned(),
        pack: relative_model_path(&pack_id, installed_pack),
    });

    let languages = table
        .iter()
        .filter_map(|spec| by_id.remove(spec.id))
        .collect();
    let lid = existing
        .map(|cfg| cfg.lid.clone())
        .unwrap_or_else(|| relative_model_path(TINYASR_LID_ID, installed_lid));
    let vad = existing
        .map(|cfg| cfg.vad.clone())
        .unwrap_or_else(|| relative_model_path(TINYASR_VAD_ID, installed_vad));

    let next = TinyAsrConfig {
        format: TINYASR_CONFIG_FORMAT.into(),
        languages,
        lid,
        vad,
    };
    next.validate_files_for(models_root, table)?;
    Ok(next)
}

/// Switches a TinyASR language on or off. Switching on downloads any missing
/// pack, lid, or vad under a single progress bar before updating `tinyasr.json`.
/// Switching off only updates (or removes) `tinyasr.json`.
pub async fn set_language(
    core: &Core,
    user_root: Option<&Path>,
    id: String,
    enabled: bool,
) -> Result<TinyAsrStatus, CoreError> {
    set_language_with_hooks(
        core,
        user_root,
        id,
        enabled,
        LANGUAGES,
        available_space_for_path,
        default_dir_remover(),
        noop_write_hook(),
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn set_language_with_hooks<F>(
    core: &Core,
    user_root: Option<&Path>,
    id: String,
    enabled: bool,
    table: &'static [TinyAsrLanguage],
    free_space: F,
    remove_dir: DirRemover,
    before_write: WriteHook,
) -> Result<TinyAsrStatus, CoreError>
where
    F: Fn(&Path) -> Result<u64, String>,
{
    let Some(lang) = core_tinyasr::find_language_in(table, &id).copied() else {
        return Err(CoreError::Other(format!("未知的语言：{id}")));
    };
    let _guard = core.speech_model_lock.lock().await;
    let root = speech_models::models_root(core, user_root);
    let result: Result<TinyAsrStatus, String> = AppOperation::run_async(
        "set_tinyasr_language",
        set_language_inner(
            core,
            &root,
            lang,
            enabled,
            table,
            &free_space,
            remove_dir,
            before_write,
        ),
    )
    .await;
    result.map_err(CoreError::Other)
}

#[allow(clippy::too_many_arguments)]
async fn set_language_inner<F>(
    core: &Core,
    models_root: &Path,
    lang: TinyAsrLanguage,
    enabled: bool,
    table: &'static [TinyAsrLanguage],
    free_space: &F,
    remove_dir: DirRemover,
    before_write: WriteHook,
) -> Result<TinyAsrStatus, String>
where
    F: Fn(&Path) -> Result<u64, String>,
{
    if !enabled {
        let root_owned = models_root.to_path_buf();
        let lang_id = lang.id.to_owned();
        tokio::task::spawn_blocking(move || -> Result<(), String> {
            let _tx = lock_tinyasr_tx(&root_owned)?;
            let Some((_, mut config)) = core_tinyasr::read_installed_config_for(&root_owned, table)
            else {
                return Ok(());
            };
            if !config.has_language(&lang_id) {
                return Ok(());
            }
            config.languages.retain(|item| item.id != lang_id);
            if config.languages.is_empty() {
                let prefix = format!("{TINYASR_ID}:");
                let scoped_hook = |step: &str| before_write(&format!("{prefix}{step}"));
                delete_model_dir_with(&root_owned, TINYASR_ID, table, &*remove_dir, &scoped_hook)?;
            } else {
                commit_config_locked(&root_owned, &config, table, &*remove_dir, &*before_write)?;
            }
            Ok(())
        })
        .await
        .map_err(|_| "保存语音模型配置失败，请重试".to_owned())??;

        let manifest = crate::cdn::cached_schemes_manifest().await;
        return Ok(build_status_for(core, models_root, table, manifest.as_ref()));
    }

    let required_assets = [
        AssetSpec {
            model_id: core_tinyasr::pack_model_id(lang.pack),
            file_name: core_tinyasr::pack_file_name(lang.pack),
            format: TINYASR_PACK_FORMAT,
        },
        AssetSpec {
            model_id: TINYASR_LID_ID.into(),
            file_name: TINYASR_LID_FILE.into(),
            format: TINYASR_LID_FORMAT,
        },
        AssetSpec {
            model_id: TINYASR_VAD_ID.into(),
            file_name: TINYASR_VAD_FILE.into(),
            format: TINYASR_VAD_FORMAT,
        },
    ];

    // Up to two passes in case another process removed an already-installed pack
    // between our pre-check and acquiring the cross-process transaction lock.
    for _attempt in 0..2 {
        // ponytail: installed TinyASR packs, lid, and vad are kept as-is when the
        // CDN publishes a newer version; newly added languages may use a newer
        // version until old packs are explicitly deleted and re-downloaded.
        let missing: Vec<&AssetSpec> = required_assets
            .iter()
            .filter(|spec| {
                core_speech::read_installed_for(models_root, &spec.model_id, table).is_none()
            })
            .collect();

        if missing.is_empty() {
            let root_owned = models_root.to_path_buf();
            let remove_dir_clone = remove_dir.clone();
            let before_write_clone = before_write.clone();
            let committed = tokio::task::spawn_blocking(move || -> Result<bool, String> {
                let _tx = lock_tinyasr_tx(&root_owned)?;
                let pack_id = core_tinyasr::pack_model_id(lang.pack);
                let Some(installed_pack) =
                    core_speech::read_installed_for(&root_owned, &pack_id, table)
                else {
                    return Ok(false);
                };
                let Some(installed_lid) =
                    core_speech::read_installed_for(&root_owned, TINYASR_LID_ID, table)
                else {
                    return Ok(false);
                };
                let Some(installed_vad) =
                    core_speech::read_installed_for(&root_owned, TINYASR_VAD_ID, table)
                else {
                    return Ok(false);
                };
                let existing = core_tinyasr::read_installed_config_for(&root_owned, table)
                    .map(|(_, cfg)| cfg);
                let next = build_config_with_language_enabled(
                    &root_owned,
                    existing.as_ref(),
                    &lang,
                    &installed_pack,
                    &installed_lid,
                    &installed_vad,
                    table,
                )?;
                if existing.as_ref() != Some(&next) {
                    commit_config_locked(
                        &root_owned,
                        &next,
                        table,
                        &*remove_dir_clone,
                        &*before_write_clone,
                    )?;
                }
                Ok(true)
            })
            .await
            .map_err(|_| "保存语音模型配置失败，请重试".to_owned())??;

            if committed {
                let manifest = crate::cdn::cached_schemes_manifest().await;
                return Ok(build_status_for(core, models_root, table, manifest.as_ref()));
            }
            continue;
        }

        let mut cancel = core.subscribe_speech_download_cancel();
        let manifest = tokio::select! {
            biased;
            _ = cancel.changed() => return Err(DOWNLOAD_CANCELLED.into()),
            manifest = crate::cdn::schemes_manifest() => manifest?,
        };

        let mut plan: Vec<(&AssetSpec, SpeechModelPackage, u64, u64, String)> =
            Vec::with_capacity(missing.len());
        let mut total_packed = 0u64;
        let mut total_unpacked = 0u64;
        for spec in missing {
            let Some(pkg) =
                crate::cdn::extract_packed_speech_model(&manifest, &spec.model_id, spec.format)
            else {
                crate::cdn::forget_manifests().await;
                return Err("当前没有可用的语音模型版本，请稍后重试".into());
            };
            let packed_size = pkg.file.size.ok_or(crate::cdn::INVALID_FILE)?;
            let unpacked_size = pkg.unpacked_size.ok_or(crate::cdn::INVALID_FILE)?;
            let unpacked_sha256 = pkg
                .unpacked_sha256
                .clone()
                .ok_or(crate::cdn::INVALID_FILE)?;
            if packed_size > MAX_SPEECH_MODEL_BYTES || unpacked_size > MAX_SPEECH_MODEL_BYTES {
                return Err("下载文件超过大小限制".into());
            }
            total_packed = total_packed.saturating_add(packed_size);
            total_unpacked = total_unpacked.saturating_add(unpacked_size);
            plan.push((spec, pkg, packed_size, unpacked_size, unpacked_sha256));
        }

        // Check free space for packed + unpacked before touching the network.
        verify_free_space(
            models_root,
            total_packed.saturating_add(total_unpacked),
            free_space,
        )?;
        verify_free_space(&core.env().cache_dir, total_packed, free_space)?;

        core.set_tinyasr_download_progress(Some((lang.id.to_owned(), 0, total_packed)));
        let active = ActiveTinyAsrDownloadGuard(core);
        emit_download_progress(core, 0, total_packed);

        let mut staged: Vec<StagedAsset> = Vec::with_capacity(plan.len());
        let mut offset = 0u64;
        let mut last_percent = 0u32;
        let mut last_mb = 0u64;

        for (spec, pkg, packed_size, unpacked_size, unpacked_sha256) in plan {
            let request = pkg.file.request()?;
            let mut temp = match download_with_progress(
                core,
                request,
                &mut cancel,
                Some(&pkg.file),
                Some(MAX_SPEECH_MODEL_BYTES),
                |file_done, _| {
                    let done = offset.saturating_add(file_done).min(total_packed);
                    core.set_tinyasr_download_progress(Some((
                        lang.id.to_owned(),
                        done,
                        total_packed,
                    )));
                    let percent = progress_percent(done, total_packed);
                    let done_mb = done / 1_000_000;
                    if done == total_packed || percent != last_percent || done_mb != last_mb {
                        last_percent = percent;
                        last_mb = done_mb;
                        emit_download_progress(core, done, total_packed);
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

            let root_owned = models_root.to_path_buf();
            let model_id = spec.model_id.clone();
            let file_name = spec.file_name.clone();
            let format = spec.format;
            let version = pkg.version.clone();
            let unpacked_sha256_owned = unpacked_sha256.clone();

            let asset = tokio::task::spawn_blocking(move || -> Result<StagedAsset, String> {
                let model_dir = core_speech::model_dir(&root_owned, &model_id)
                    .ok_or_else(|| "语音模型目录无效".to_owned())?;
                let stage = create_staging_dir(&model_dir)?;
                let dest_path = stage.path().join(&file_name);
                unpack_gzip_verified(
                    temp.as_file_mut(),
                    &dest_path,
                    unpacked_size,
                    &unpacked_sha256_owned,
                )?;
                drop(temp);
                Ok(StagedAsset {
                    model_id,
                    version,
                    file_name,
                    unpacked_size,
                    unpacked_sha256: unpacked_sha256_owned,
                    format,
                    stage,
                })
            })
            .await
            .map_err(|_| "保存语音模型失败，请重试".to_owned())?;

            match asset {
                Ok(asset) => staged.push(asset),
                Err(error) => {
                    crate::cdn::forget_manifests().await;
                    return Err(error);
                }
            }

            offset = offset.saturating_add(packed_size);
        }

        if cancel.has_changed().unwrap_or(false) {
            return Err(DOWNLOAD_CANCELLED.into());
        }

        let root_owned = models_root.to_path_buf();
        let remove_dir_clone = remove_dir.clone();
        let before_write_clone = before_write.clone();
        let committed = tokio::task::spawn_blocking(move || -> Result<bool, String> {
            let _tx = lock_tinyasr_tx(&root_owned)?;
            for mut asset in staged {
                // ponytail: if another process installed this asset while we were
                // downloading, keep the already-installed copy instead of replacing it.
                if core_speech::read_installed_for(&root_owned, &asset.model_id, table).is_none() {
                    let model_dir = core_speech::model_dir(&root_owned, &asset.model_id)
                        .ok_or_else(|| "语音模型目录无效".to_owned())?;
                    let prefix = format!("{}:", asset.model_id);
                    let scoped_hook = |step: &str| before_write_clone(&format!("{prefix}{step}"));
                    commit_staging_dir_for(
                        &root_owned,
                        &asset.model_id,
                        &model_dir,
                        &mut asset.stage,
                        &asset.version,
                        &asset.file_name,
                        asset.unpacked_size,
                        &asset.unpacked_sha256,
                        asset.format,
                        table,
                        &*remove_dir_clone,
                        &scoped_hook,
                    )?;
                }
            }

            let pack_id = core_tinyasr::pack_model_id(lang.pack);
            let Some(installed_pack) = core_speech::read_installed_for(&root_owned, &pack_id, table)
            else {
                return Ok(false);
            };
            let Some(installed_lid) =
                core_speech::read_installed_for(&root_owned, TINYASR_LID_ID, table)
            else {
                return Ok(false);
            };
            let Some(installed_vad) =
                core_speech::read_installed_for(&root_owned, TINYASR_VAD_ID, table)
            else {
                return Ok(false);
            };

            let existing =
                core_tinyasr::read_installed_config_for(&root_owned, table).map(|(_, cfg)| cfg);
            let next = build_config_with_language_enabled(
                &root_owned,
                existing.as_ref(),
                &lang,
                &installed_pack,
                &installed_lid,
                &installed_vad,
                table,
            )?;
            if existing.as_ref() != Some(&next) {
                commit_config_locked(
                    &root_owned,
                    &next,
                    table,
                    &*remove_dir_clone,
                    &*before_write_clone,
                )?;
            }
            Ok(true)
        })
        .await
        .map_err(|_| "保存语音模型失败，请重试".to_owned())??;

        drop(active);
        if committed {
            core.emit(CoreEvent::InstallProgress(InstallProgress {
                stage: DONE_STAGE.into(),
                percent: 100,
                message: "TinyASR 语言包已就绪".into(),
            }));
            return Ok(build_status_for(core, models_root, table, Some(&manifest)));
        }
    }

    Err("保存语音模型失败，请重试".into())
}

/// Switches Chinese recognition output between simplified (`zh-Hans`) and
/// traditional (`zh-Hant`). Requires Chinese (`zh`) to be enabled.
pub async fn set_traditional(
    core: &Core,
    user_root: Option<&Path>,
    traditional: bool,
) -> Result<TinyAsrStatus, CoreError> {
    set_traditional_with_hooks(
        core,
        user_root,
        traditional,
        LANGUAGES,
        default_dir_remover(),
        noop_write_hook(),
    )
    .await
}

async fn set_traditional_with_hooks(
    core: &Core,
    user_root: Option<&Path>,
    traditional: bool,
    table: &'static [TinyAsrLanguage],
    remove_dir: DirRemover,
    before_write: WriteHook,
) -> Result<TinyAsrStatus, CoreError> {
    let _guard = core.speech_model_lock.lock().await;
    let root = speech_models::models_root(core, user_root);
    let root_owned = root.clone();
    let result: Result<(), String> = tokio::task::spawn_blocking(move || {
        let _tx = lock_tinyasr_tx(&root_owned)?;
        let Some((_, mut config)) = core_tinyasr::read_installed_config_for(&root_owned, table)
        else {
            return Err("请先开启中文语音识别".into());
        };
        let Some(zh) = config.languages.iter_mut().find(|item| item.id == ZH_ID) else {
            return Err("请先开启中文语音识别".into());
        };
        let desired = if traditional {
            ZH_TRADITIONAL_CODE
        } else {
            ZH_SIMPLIFIED_CODE
        };
        if zh.code != desired {
            zh.code = desired.into();
            commit_config_locked(&root_owned, &config, table, &*remove_dir, &*before_write)?;
        }
        Ok(())
    })
    .await
    .map_err(|_| CoreError::Other("保存语音模型配置失败，请重试".into()))?;
    result.map_err(CoreError::Other)?;
    let manifest = crate::cdn::cached_schemes_manifest().await;
    Ok(build_status_for(core, &root, table, manifest.as_ref()))
}

/// Removes an installed TinyASR pack. Refused while any language using `pack`
/// is currently enabled. When the last installed pack is removed, `lid` and
/// `vad` are removed as well so installed size returns to 0.
pub async fn delete_pack(
    core: &Core,
    user_root: Option<&Path>,
    pack: String,
) -> Result<TinyAsrStatus, CoreError> {
    delete_pack_with_hooks(
        core,
        user_root,
        pack,
        LANGUAGES,
        default_dir_remover(),
        noop_write_hook(),
    )
    .await
}

async fn delete_pack_with_hooks(
    core: &Core,
    user_root: Option<&Path>,
    pack: String,
    table: &'static [TinyAsrLanguage],
    remove_dir: DirRemover,
    before_write: WriteHook,
) -> Result<TinyAsrStatus, CoreError> {
    if !core_tinyasr::is_known_pack_in(table, &pack) {
        return Err(CoreError::Other(format!("未知的语音语言包：{pack}")));
    }
    let _guard = core.speech_model_lock.lock().await;
    let root = speech_models::models_root(core, user_root);
    let root_owned = root.clone();
    let result: Result<(), String> = tokio::task::spawn_blocking(move || {
        let _tx = lock_tinyasr_tx(&root_owned)?;
        let installed_config = core_tinyasr::read_installed_config_for(&root_owned, table);
        if let Some((_, ref cfg)) = installed_config
            && core_tinyasr::languages_for_pack_in(table, &pack)
                .any(|lang| cfg.has_language(lang.id))
        {
            return Err("请先关闭使用该语言包的语言".into());
        }

        let pack_id = core_tinyasr::pack_model_id(&pack);
        let pack_prefix = format!("{pack_id}:");
        let pack_hook = |step: &str| before_write(&format!("{pack_prefix}{step}"));
        delete_model_dir_with(&root_owned, &pack_id, table, &*remove_dir, &pack_hook)?;

        // If no language packs remain installed (and therefore no config exists),
        // also remove the shared lid and vad files so installed_size reaches 0.
        let any_pack_left = table.iter().any(|lang| {
            let id = core_tinyasr::pack_model_id(lang.pack);
            core_speech::read_installed_for(&root_owned, &id, table).is_some()
        });
        if !any_pack_left && installed_config.is_none() {
            for shared_id in [TINYASR_LID_ID, TINYASR_VAD_ID] {
                let prefix = format!("{shared_id}:");
                let hook = |step: &str| before_write(&format!("{prefix}{step}"));
                delete_model_dir_with(&root_owned, shared_id, table, &*remove_dir, &hook)?;
            }
        }
        Ok(())
    })
    .await
    .map_err(|_| CoreError::Other("删除语音模型失败，请重试".into()))?;
    result.map_err(CoreError::Other)?;
    let manifest = crate::cdn::cached_schemes_manifest().await;
    Ok(build_status_for(core, &root, table, manifest.as_ref()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        AppEnv, EventSink, Platform,
        cdn::{
            tests::{TestCdn, assert_only_the_cdn_was_contacted, with},
            with_test_cdn_base,
        },
        speech_models::DOWNLOAD_STAGE,
    };
    use flate2::{Compression, write::GzEncoder};
    use serde_json::{Value, json};
    use sha2::{Digest, Sha256};
    use std::{
        io,
        path::PathBuf,
        sync::{
            Mutex,
            atomic::{AtomicU64, AtomicUsize, Ordering},
        },
    };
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

    fn gzip_bytes(raw: &[u8]) -> Vec<u8> {
        let mut enc = GzEncoder::new(Vec::new(), Compression::default());
        enc.write_all(raw).unwrap();
        enc.finish().unwrap()
    }

    fn sha256_hex(bytes: &[u8]) -> String {
        format!("{:x}", Sha256::digest(bytes))
    }

    fn packed_entry(
        cdn: &TestCdn,
        url_name: &str,
        file_name_gz: &str,
        unpacked: &[u8],
        version: &str,
        format: &str,
    ) -> Value {
        let packed = gzip_bytes(unpacked);
        with(
            cdn.file(url_name, &packed),
            json!({
                "version": version,
                "fileName": file_name_gz,
                "source": "https://huggingface.co/TelegramMessenger/TinyASR",
                "format": format,
                "unpackedSize": unpacked.len(),
                "unpackedSha256": sha256_hex(unpacked),
            }),
        )
    }

    fn standard_models(cdn: &TestCdn, version: &str, salt: &str) -> serde_json::Map<String, Value> {
        let mut models = serde_json::Map::new();
        for pack in core_tinyasr::PACKS {
            let unpacked = format!("pack-{pack}-{version}-{salt}-payload").repeat(16);
            models.insert(
                core_tinyasr::pack_model_id(pack),
                packed_entry(
                    cdn,
                    &format!("{pack}-{version}.tzf.gz"),
                    &format!("{pack}.tzf.gz"),
                    unpacked.as_bytes(),
                    version,
                    TINYASR_PACK_FORMAT,
                ),
            );
        }
        let lid_raw = format!("lid-{version}-{salt}-payload").repeat(12);
        models.insert(
            TINYASR_LID_ID.into(),
            packed_entry(
                cdn,
                &format!("tinylid-{version}.bin.gz"),
                "tinylid.bin.gz",
                lid_raw.as_bytes(),
                version,
                TINYASR_LID_FORMAT,
            ),
        );
        let vad_raw = format!("vad-{version}-{salt}-payload").repeat(10);
        models.insert(
            TINYASR_VAD_ID.into(),
            packed_entry(
                cdn,
                &format!("silero_vad-{version}.onnx.gz"),
                "silero_vad.onnx.gz",
                vad_raw.as_bytes(),
                version,
                TINYASR_VAD_FORMAT,
            ),
        );
        models
    }

    async fn set_manifest(cdn: &TestCdn, manifest: Value) {
        cdn.manifest(manifest);
        with_test_cdn_base(&cdn.base, crate::cdn::forget_manifests()).await;
    }

    fn assert_config_consistent(models_root: &Path, table: &[TinyAsrLanguage]) {
        let manifest = core_speech::manifest_path(models_root, TINYASR_ID).unwrap();
        if manifest.exists() {
            let installed = core_speech::read_installed_for(models_root, TINYASR_ID, table)
                .expect("tinyasr/installed.json exists so read_installed must succeed");
            let cfg = core_tinyasr::read_config_from_path_for(&installed.model_path, table)
                .expect("tinyasr.json on disk must always be readable by its own reader");
            cfg.validate_files_for(models_root, table)
                .expect("tinyasr.json must never name a missing file");
        }
    }

    #[tokio::test]
    async fn cdn_rejects_missing_unpacked_fields_or_wrong_format() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);
        let cdn = TestCdn::start().await;

        let base_models = standard_models(&cdn, "v1", "a");
        for (label, mutate) in [
            (
                "missing unpackedSize",
                Box::new(|e: &mut Value| {
                    e.as_object_mut().unwrap().remove("unpackedSize");
                }) as Box<dyn Fn(&mut Value)>,
            ),
            (
                "zero unpackedSize",
                Box::new(|e: &mut Value| {
                    e["unpackedSize"] = json!(0);
                }),
            ),
            (
                "missing unpackedSha256",
                Box::new(|e: &mut Value| {
                    e.as_object_mut().unwrap().remove("unpackedSha256");
                }),
            ),
            (
                "invalid unpackedSha256",
                Box::new(|e: &mut Value| {
                    e["unpackedSha256"] = json!("not-hex");
                }),
            ),
            (
                "foreign format",
                Box::new(|e: &mut Value| {
                    e["format"] = json!("tinyasr-pack-2");
                }),
            ),
        ] {
            let mut models = base_models.clone();
            mutate(models.get_mut("tinyasr-zh").unwrap());
            set_manifest(&cdn, json!({"models": models})).await;

            let st = with_test_cdn_base(&cdn.base, status(&core, None, true))
                .await
                .unwrap();
            let zh = st.languages.iter().find(|l| l.id == "zh").unwrap();
            assert_eq!(zh.size, None, "{label}: size must be None");

            let err = with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), true))
                .await
                .unwrap_err();
            assert!(err.to_string().contains("没有可用"), "{label}: {err}");
        }
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn enable_disable_variant_delete_and_cdn_version_pinning() {
        let dir = tempfile::tempdir().unwrap();
        let (core, sink) = open_core(dir.path(), Platform::MacOs);
        let cdn = TestCdn::start().await;
        let models_v1 = standard_models(&cdn, "2026-12-01", "v1");
        set_manifest(&cdn, json!({"models": models_v1})).await;

        // Remote status reports packed sizes for all 5 languages in table order.
        let initial = with_test_cdn_base(&cdn.base, status(&core, None, true))
            .await
            .unwrap();
        assert_eq!(initial.languages.len(), 5);
        assert_eq!(
            initial
                .languages
                .iter()
                .map(|l| l.id.as_str())
                .collect::<Vec<_>>(),
            vec!["zh", "yue", "en", "ja", "ko"]
        );
        assert!(initial.languages.iter().all(|l| !l.enabled && !l.installed && l.size.is_some()));
        assert_eq!(initial.installed_size, 0);
        assert_eq!(initial.model_path, None);
        assert_eq!(initial.version, None);

        // set_traditional fails before zh is enabled.
        assert!(
            with_test_cdn_base(&cdn.base, set_traditional(&core, None, true))
                .await
                .is_err()
        );

        // Enable `en` first: downloads en-es-it-pt + lid + vad under one progress.
        let _ = cdn.requests();
        let after_en = with_test_cdn_base(&cdn.base, set_language(&core, None, "en".into(), true))
            .await
            .unwrap();
        let reqs = cdn.requests();
        assert!(reqs.iter().any(|r| r.contains("en-es-it-pt-2026-12-01.tzf.gz")));
        assert!(reqs.iter().any(|r| r.contains("tinylid-2026-12-01.bin.gz")));
        assert!(reqs.iter().any(|r| r.contains("silero_vad-2026-12-01.onnx.gz")));
        assert!(after_en.model_path.is_some());
        let en_ver = after_en.version.clone().unwrap();
        assert_eq!(en_ver.len(), 16);
        assert!(after_en.installed_size > 0);
        let en_row = after_en.languages.iter().find(|l| l.id == "en").unwrap();
        assert!(en_row.enabled && en_row.installed);

        // Progress events were emitted monotonically across the combined download + done.
        let events = sink.events();
        let dl_events: Vec<u32> = events
            .iter()
            .filter(|e| e.stage == DOWNLOAD_STAGE)
            .map(|e| e.percent)
            .collect();
        assert!(!dl_events.is_empty());
        assert!(dl_events.windows(2).all(|w| w[0] <= w[1]), "{dl_events:?}");
        assert!(events.iter().any(|e| e.stage == DONE_STAGE));

        // CDN publishes v2 for everything; already-installed en/lid/vad must NOT be replaced,
        // while newly added `zh` uses v2!
        let models_v2 = standard_models(&cdn, "2026-12-20", "v2");
        set_manifest(&cdn, json!({"models": models_v2})).await;
        let _ = cdn.requests();
        let after_zh = with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), true))
            .await
            .unwrap();
        let reqs = cdn.requests();
        assert!(reqs.iter().any(|r| r.contains("zh-2026-12-20.tzf.gz")));
        assert!(!reqs.iter().any(|r| r.contains("tinylid")));
        assert!(!reqs.iter().any(|r| r.contains("silero_vad")));
        assert!(!reqs.iter().any(|r| r.contains("en-es-it-pt")));

        let root = speech_models::models_root(&core, None);
        let (_, cfg) = core_tinyasr::read_installed_config(&root).unwrap();
        // Table order: zh before en even though en was enabled first.
        assert_eq!(
            cfg.languages.iter().map(|l| l.id.as_str()).collect::<Vec<_>>(),
            vec!["zh", "en"]
        );
        assert!(cfg.languages[0].pack.contains("2026-12-20"), "{}", cfg.languages[0].pack);
        assert!(cfg.languages[1].pack.contains("2026-12-01"), "{}", cfg.languages[1].pack);
        assert!(cfg.lid.contains("2026-12-01"), "{}", cfg.lid);
        assert!(cfg.vad.contains("2026-12-01"), "{}", cfg.vad);
        assert_eq!(cfg.languages[0].code, ZH_SIMPLIFIED_CODE);
        assert!(!after_zh.traditional);
        let zh_en_ver = after_zh.version.clone().unwrap();
        assert_ne!(zh_en_ver, en_ver);

        // Toggle traditional on and off: changes config version and path each time.
        let trad = with_test_cdn_base(&cdn.base, set_traditional(&core, None, true))
            .await
            .unwrap();
        assert!(trad.traditional);
        let trad_ver = trad.version.clone().unwrap();
        assert_ne!(trad_ver, zh_en_ver);
        let (_, cfg_trad) = core_tinyasr::read_installed_config(&root).unwrap();
        assert_eq!(cfg_trad.languages[0].code, ZH_TRADITIONAL_CODE);

        let simp = with_test_cdn_base(&cdn.base, set_traditional(&core, None, false))
            .await
            .unwrap();
        assert!(!simp.traditional);
        assert_eq!(simp.version.as_deref(), Some(zh_en_ver.as_str()));

        // Deleting an active pack is refused.
        let err = with_test_cdn_base(&cdn.base, delete_pack(&core, None, "zh".into()))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("关闭"), "{err}");

        // Switching zh off writes config only (zero network), keeps zh pack installed.
        let _ = cdn.requests();
        let off_zh = with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), false))
            .await
            .unwrap();
        assert!(cdn.requests().is_empty());
        assert!(!off_zh.languages.iter().find(|l| l.id == "zh").unwrap().enabled);
        assert!(off_zh.languages.iter().find(|l| l.id == "zh").unwrap().installed);
        assert!(off_zh.languages.iter().find(|l| l.id == "en").unwrap().enabled);
        assert!(off_zh.model_path.is_some());

        // Now deleting zh pack succeeds; en, lid and vad stay intact.
        let del_zh = with_test_cdn_base(&cdn.base, delete_pack(&core, None, "zh".into()))
            .await
            .unwrap();
        assert!(!del_zh.languages.iter().find(|l| l.id == "zh").unwrap().installed);
        assert!(core_speech::read_installed(&root, TINYASR_LID_ID).is_some());
        assert!(core_speech::read_installed(&root, TINYASR_VAD_ID).is_some());
        assert_config_consistent(&root, LANGUAGES);

        // Switching last language (en) off removes tinyasr config ("not installed"), keeps en pack.
        let off_en = with_test_cdn_base(&cdn.base, set_language(&core, None, "en".into(), false))
            .await
            .unwrap();
        assert_eq!(off_en.model_path, None);
        assert_eq!(off_en.version, None);
        assert_eq!(core_speech::read_installed(&root, TINYASR_ID), None);
        assert!(off_en.languages.iter().find(|l| l.id == "en").unwrap().installed);

        // Re-enabling en when already installed needs zero network and keeps v1!
        let _ = cdn.requests();
        let re_en = with_test_cdn_base(&cdn.base, set_language(&core, None, "en".into(), true))
            .await
            .unwrap();
        assert!(cdn.requests().is_empty());
        assert_eq!(re_en.version.as_deref(), Some(en_ver.as_str()));

        // Turn en off again and delete last pack -> lid and vad removed too, installed_size == 0.
        with_test_cdn_base(&cdn.base, set_language(&core, None, "en".into(), false))
            .await
            .unwrap();
        let empty = with_test_cdn_base(&cdn.base, delete_pack(&core, None, "en-es-it-pt".into()))
            .await
            .unwrap();
        assert_eq!(empty.installed_size, 0);
        assert!(core_speech::read_installed(&root, TINYASR_LID_ID).is_none());
        assert!(core_speech::read_installed(&root, TINYASR_VAD_ID).is_none());
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn shared_pack_with_two_languages_reuses_download_counts_size_once_and_guards_delete() {
        static SHARED_TABLE: &[TinyAsrLanguage] = &[
            TinyAsrLanguage {
                id: "en",
                name: "英语",
                code: "en",
                lid: "en",
                pack: "en-es-it-pt",
            },
            TinyAsrLanguage {
                id: "es",
                name: "西班牙语",
                code: "es",
                lid: "es",
                pack: "en-es-it-pt",
            },
        ];

        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);
        let cdn = TestCdn::start().await;
        let models = standard_models(&cdn, "v1", "shared");
        set_manifest(&cdn, json!({"models": models})).await;

        let st1 = with_test_cdn_base(
            &cdn.base,
            set_language_with_hooks(
                &core,
                None,
                "en".into(),
                true,
                SHARED_TABLE,
                available_space_for_path,
                default_dir_remover(),
                noop_write_hook(),
            ),
        )
        .await
        .unwrap();
        let size_with_one = st1.installed_size;
        assert!(st1.languages[0].enabled && st1.languages[0].installed);
        assert!(!st1.languages[1].enabled && st1.languages[1].installed);

        // Enabling second language in the same pack makes ZERO network calls and does not double-count size.
        let _ = cdn.requests();
        let st2 = with_test_cdn_base(
            &cdn.base,
            set_language_with_hooks(
                &core,
                None,
                "es".into(),
                true,
                SHARED_TABLE,
                available_space_for_path,
                default_dir_remover(),
                noop_write_hook(),
            ),
        )
        .await
        .unwrap();
        assert!(cdn.requests().is_empty());
        assert_eq!(st2.installed_size, size_with_one);
        assert!(st2.languages[0].enabled && st2.languages[1].enabled);

        // Turn off `en` only: `es` still uses the pack, so delete MUST be refused!
        with_test_cdn_base(
            &cdn.base,
            set_language_with_hooks(
                &core,
                None,
                "en".into(),
                false,
                SHARED_TABLE,
                available_space_for_path,
                default_dir_remover(),
                noop_write_hook(),
            ),
        )
        .await
        .unwrap();
        assert!(
            with_test_cdn_base(
                &cdn.base,
                delete_pack_with_hooks(
                    &core,
                    None,
                    "en-es-it-pt".into(),
                    SHARED_TABLE,
                    default_dir_remover(),
                    noop_write_hook(),
                ),
            )
            .await
            .is_err()
        );

        // Turn off `es`: now delete succeeds and cleans up pack + lid + vad.
        with_test_cdn_base(
            &cdn.base,
            set_language_with_hooks(
                &core,
                None,
                "es".into(),
                false,
                SHARED_TABLE,
                available_space_for_path,
                default_dir_remover(),
                noop_write_hook(),
            ),
        )
        .await
        .unwrap();
        let st3 = with_test_cdn_base(
            &cdn.base,
            delete_pack_with_hooks(
                &core,
                None,
                "en-es-it-pt".into(),
                SHARED_TABLE,
                default_dir_remover(),
                noop_write_hook(),
            ),
        )
        .await
        .unwrap();
        assert_eq!(st3.installed_size, 0);
        assert!(!st3.languages[0].installed && !st3.languages[1].installed);
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn cancel_during_each_of_the_three_files_leaves_state_clean() {
        for pause_on in ["zh.tzf.gz", "tinylid.bin.gz", "silero_vad.onnx.gz"] {
            let dir = tempfile::tempdir().unwrap();
            let (core, _) = open_core(dir.path(), Platform::MacOs);
            let root = speech_models::models_root(&core, None);

            let pack_raw = b"cancel-zh-pack-bytes-1234567890";
            let lid_raw = b"cancel-lid-bytes-1234567890";
            let vad_raw = b"cancel-vad-bytes-1234567890";
            let pack_gz = gzip_bytes(pack_raw);
            let lid_gz = gzip_bytes(lid_raw);
            let vad_gz = gzip_bytes(vad_raw);

            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let base = format!("http://{}", listener.local_addr().unwrap());
            let manifest_body = json!({
                "models": {
                    "tinyasr-zh": {
                        "version": "v1",
                        "fileName": "zh.tzf.gz",
                        "format": TINYASR_PACK_FORMAT,
                        "url": format!("{base}/zh.tzf.gz"),
                        "size": pack_gz.len(),
                        "sha256": sha256_hex(&pack_gz),
                        "unpackedSize": pack_raw.len(),
                        "unpackedSha256": sha256_hex(pack_raw),
                    },
                    TINYASR_LID_ID: {
                        "version": "v1",
                        "fileName": "tinylid.bin.gz",
                        "format": TINYASR_LID_FORMAT,
                        "url": format!("{base}/tinylid.bin.gz"),
                        "size": lid_gz.len(),
                        "sha256": sha256_hex(&lid_gz),
                        "unpackedSize": lid_raw.len(),
                        "unpackedSha256": sha256_hex(lid_raw),
                    },
                    TINYASR_VAD_ID: {
                        "version": "v1",
                        "fileName": "silero_vad.onnx.gz",
                        "format": TINYASR_VAD_FORMAT,
                        "url": format!("{base}/silero_vad.onnx.gz"),
                        "size": vad_gz.len(),
                        "sha256": sha256_hex(&vad_gz),
                        "unpackedSize": vad_raw.len(),
                        "unpackedSha256": sha256_hex(vad_raw),
                    },
                }
            })
            .to_string();

            let (paused_tx, paused_rx) = tokio::sync::oneshot::channel();
            let server = tokio::spawn({
                let pause_target = pause_on.to_owned();
                let mut paused_tx = Some(paused_tx);
                async move {
                    while let Ok((mut stream, _)) = listener.accept().await {
                        let mut req = Vec::new();
                        let mut buf = [0u8; 512];
                        while !req.ends_with(b"\r\n\r\n") {
                            let n = stream.read(&mut buf).await.unwrap_or(0);
                            if n == 0 {
                                break;
                            }
                            req.extend_from_slice(&buf[..n]);
                        }
                        let head = String::from_utf8_lossy(&req);
                        let path = head.split(' ').nth(1).unwrap_or("");
                        if path.contains(&pause_target) {
                            // Send response headers with partial body and hold open until cancelled.
                            let body = if path.contains("zh.tzf") {
                                &pack_gz
                            } else if path.contains("tinylid") {
                                &lid_gz
                            } else {
                                &vad_gz
                            };
                            let resp = format!(
                                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                                body.len()
                            );
                            let _ = stream.write_all(resp.as_bytes()).await;
                            let _ = stream.write_all(&body[..1]).await;
                            if let Some(tx) = paused_tx.take() {
                                let _ = tx.send(());
                            }
                            // Wait for client disconnect.
                            let _ = stream.read(&mut buf).await;
                            break;
                        }
                        let body: &[u8] = if path.contains("manifest.json") {
                            manifest_body.as_bytes()
                        } else if path.contains("zh.tzf") {
                            &pack_gz
                        } else if path.contains("tinylid") {
                            &lid_gz
                        } else {
                            &vad_gz
                        };
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            body.len()
                        );
                        let _ = stream.write_all(resp.as_bytes()).await;
                        let _ = stream.write_all(body).await;
                    }
                }
            });

            with_test_cdn_base(&base, crate::cdn::forget_manifests()).await;
            let task = tokio::spawn({
                let core = core.clone();
                let base = base.clone();
                async move {
                    with_test_cdn_base(&base, set_language(&core, None, "zh".into(), true)).await
                }
            });

            tokio::time::timeout(std::time::Duration::from_secs(5), paused_rx)
                .await
                .unwrap_or_else(|_| panic!("never reached {pause_on}"))
                .unwrap();

            // While downloading, tinyasr status shows downloading="zh", SenseVoice shows None!
            let during_tiny = status(&core, None, false).await.unwrap();
            assert_eq!(
                during_tiny.downloading.as_ref().map(|d| d.language.as_str()),
                Some("zh"),
                "pause_on={pause_on}"
            );
            let during_sv = speech_models::status(&core, None, false).await.unwrap();
            assert_eq!(during_sv.state, speech_models::SpeechModelState::None);

            speech_models::cancel(&core);
            let err = tokio::time::timeout(std::time::Duration::from_secs(3), task)
                .await
                .unwrap_or_else(|_| panic!("cancel timed out on {pause_on}"))
                .unwrap()
                .unwrap_err();
            assert_eq!(err.to_string(), DOWNLOAD_CANCELLED, "pause_on={pause_on}");
            server.abort();

            // Nothing installed, nothing half-written, no staging dirs left behind.
            assert_eq!(core_speech::read_installed(&root, TINYASR_ID), None);
            assert_eq!(core_speech::read_installed(&root, "tinyasr-zh"), None);
            assert_eq!(core_speech::read_installed(&root, TINYASR_LID_ID), None);
            assert_eq!(core_speech::read_installed(&root, TINYASR_VAD_ID), None);
            for id in ["tinyasr-zh", TINYASR_LID_ID, TINYASR_VAD_ID, TINYASR_ID] {
                if let Ok(entries) = fs::read_dir(root.join(id)) {
                    for entry in entries.flatten() {
                        let name = entry.file_name().to_string_lossy().into_owned();
                        assert!(
                            !name.starts_with(".staging-"),
                            "leftover staging dir on {pause_on}: {name}"
                        );
                    }
                }
            }
        }
    }

    #[tokio::test]
    async fn damaged_packed_damaged_content_gzip_bomb_and_disk_full_leave_state_intact() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);
        let root = speech_models::models_root(&core, None);
        let cdn = TestCdn::start().await;

        // 1. Damaged packed file (wire sha256 mismatch).
        let mut models = standard_models(&cdn, "v1", "dmg");
        models["tinyasr-zh"]["sha256"] = json!("ff".repeat(32));
        set_manifest(&cdn, json!({"models": models})).await;
        let err = with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), true))
            .await
            .unwrap_err();
        assert_eq!(err.to_string(), crate::cdn::DIGEST_MISMATCH);
        assert_eq!(core_speech::read_installed(&root, TINYASR_ID), None);

        // 2. Damaged packed gzip stream (packed sha256 matches corrupt non-gzip bytes).
        let mut models = standard_models(&cdn, "v1", "badgz");
        let not_gzip = b"definitely-not-a-valid-gzip-stream";
        models["tinyasr-zh"] = with(
            cdn.file("corrupt.tzf.gz", not_gzip),
            json!({
                "version": "v1",
                "fileName": "zh.tzf.gz",
                "format": TINYASR_PACK_FORMAT,
                "unpackedSize": 100,
                "unpackedSha256": "aa".repeat(32),
            }),
        );
        set_manifest(&cdn, json!({"models": models})).await;
        let err = with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), true))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("解压失败"), "{err}");
        assert_eq!(core_speech::read_installed(&root, "tinyasr-zh"), None);

        // 3. Damaged unpacked content: valid gzip, right size, wrong unpackedSha256.
        let mut models = standard_models(&cdn, "v1", "badsha");
        models["tinyasr-zh"]["unpackedSha256"] = json!("ee".repeat(32));
        set_manifest(&cdn, json!({"models": models})).await;
        let err = with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), true))
            .await
            .unwrap_err();
        assert_eq!(err.to_string(), crate::cdn::DIGEST_MISMATCH);
        assert_eq!(core_speech::read_installed(&root, "tinyasr-zh"), None);

        // 4. Damaged unpacked content: fewer bytes than announced unpackedSize.
        let mut models = standard_models(&cdn, "v1", "short");
        let announced = models["tinyasr-zh"]["unpackedSize"].as_u64().unwrap() + 100;
        models["tinyasr-zh"]["unpackedSize"] = json!(announced);
        set_manifest(&cdn, json!({"models": models})).await;
        let err = with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), true))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("解压大小"), "{err}");
        assert_eq!(core_speech::read_installed(&root, "tinyasr-zh"), None);

        // 5. Gzip bomb: 2 MB of zeros compresses to ~2 KB, manifest announces 4096 bytes.
        let bomb_raw = vec![0u8; 2 * 1024 * 1024];
        let bomb_gz = gzip_bytes(&bomb_raw);
        let mut models = standard_models(&cdn, "v1", "bomb");
        models["tinyasr-zh"] = with(
            cdn.file("bomb.tzf.gz", &bomb_gz),
            json!({
                "version": "v1",
                "fileName": "zh.tzf.gz",
                "format": TINYASR_PACK_FORMAT,
                "unpackedSize": 4096,
                "unpackedSha256": sha256_hex(&bomb_raw[..4096]),
            }),
        );
        set_manifest(&cdn, json!({"models": models})).await;
        let err = with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), true))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("超过预期大小"), "{err}");
        assert_eq!(core_speech::read_installed(&root, "tinyasr-zh"), None);

        // 5b. Concatenated two-member gzip bomb (member 1 = exact size, member 2 = extra byte).
        let member1 = vec![b'A'; 1024];
        let mut concat_gz = gzip_bytes(&member1);
        concat_gz.extend_from_slice(&gzip_bytes(b"extra"));
        let mut models = standard_models(&cdn, "v1", "bomb2");
        models["tinyasr-zh"] = with(
            cdn.file("bomb2.tzf.gz", &concat_gz),
            json!({
                "version": "v1",
                "fileName": "zh.tzf.gz",
                "format": TINYASR_PACK_FORMAT,
                "unpackedSize": member1.len(),
                "unpackedSha256": sha256_hex(&member1),
            }),
        );
        set_manifest(&cdn, json!({"models": models})).await;
        let err = with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), true))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("超过预期大小"), "{err}");
        assert_eq!(core_speech::read_installed(&root, "tinyasr-zh"), None);

        // 6. Disk full: space enough for unpacked + headroom, NOT packed + unpacked + headroom.
        let mut models = standard_models(&cdn, "v1", "disk");
        let big_unpacked: Vec<u8> = (0..100_000u32).map(|i| (i.wrapping_mul(37) % 251) as u8).collect();
        models["tinyasr-zh"] = packed_entry(
            &cdn,
            "big-zh.tzf.gz",
            "zh.tzf.gz",
            &big_unpacked,
            "v1",
            TINYASR_PACK_FORMAT,
        );
        let unpacked_sum = models["tinyasr-zh"]["unpackedSize"].as_u64().unwrap()
            + models[TINYASR_LID_ID]["unpackedSize"].as_u64().unwrap()
            + models[TINYASR_VAD_ID]["unpackedSize"].as_u64().unwrap();
        let headroom = 64 * 1024 * 1024u64;
        set_manifest(&cdn, json!({"models": models})).await;
        let _ = cdn.requests();
        let err = with_test_cdn_base(
            &cdn.base,
            set_language_with_hooks(
                &core,
                None,
                "zh".into(),
                true,
                LANGUAGES,
                move |_| Ok(unpacked_sum + headroom),
                default_dir_remover(),
                noop_write_hook(),
            ),
        )
        .await
        .unwrap_err();
        assert!(err.to_string().contains("磁盘空间不足"), "{err}");
        assert!(
            !cdn.requests().iter().any(|r| r.contains(".gz")),
            "must not fetch blobs when packed + unpacked exceeds free space"
        );
        assert_eq!(core_speech::read_installed(&root, TINYASR_ID), None);
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn kill_between_every_two_writes_and_restart_keeps_config_valid() {
        let cdn = TestCdn::start().await;
        let models = standard_models(&cdn, "v1", "kill");
        set_manifest(&cdn, json!({"models": models})).await;

        // Record every write boundary during fresh install of zh, adding en, disabling en,
        // disabling zh, and deleting packs.
        async fn record_steps<F, Fut>(op: F) -> Vec<String>
        where
            F: FnOnce(WriteHook) -> Fut,
            Fut: std::future::Future<Output = Result<TinyAsrStatus, CoreError>>,
        {
            let recorded = Arc::new(Mutex::new(Vec::<String>::new()));
            let hook: WriteHook = {
                let recorded = recorded.clone();
                Arc::new(move |step: &str| {
                    recorded.lock().unwrap().push(step.to_owned());
                    Ok(())
                })
            };
            op(hook).await.unwrap();
            let steps = recorded.lock().unwrap().clone();
            steps
        }

        // Phase A: fresh set_language("zh", true)
        let probe_dir = tempfile::tempdir().unwrap();
        let (probe_core, _) = open_core(probe_dir.path(), Platform::MacOs);
        let install_steps = record_steps(|hook| {
            let base = cdn.base.clone();
            let core = probe_core.clone();
            async move {
                with_test_cdn_base(
                    &base,
                    set_language_with_hooks(
                        &core,
                        None,
                        "zh".into(),
                        true,
                        LANGUAGES,
                        available_space_for_path,
                        default_dir_remover(),
                        hook,
                    ),
                )
                .await
            }
        })
        .await;
        assert!(install_steps.len() >= 12, "expected >=12 write steps, got {install_steps:?}");

        for kill_at in 0..install_steps.len() {
            let dir = tempfile::tempdir().unwrap();
            let (core, _) = open_core(dir.path(), Platform::MacOs);
            let root = speech_models::models_root(&core, None);
            let counter = Arc::new(AtomicUsize::new(0));
            let hook: WriteHook = {
                let counter = counter.clone();
                Arc::new(move |step: &str| {
                    let idx = counter.fetch_add(1, Ordering::SeqCst);
                    if idx == kill_at {
                        return Err(format!("simulated kill at {idx}:{step}"));
                    }
                    Ok(())
                })
            };
            let res = with_test_cdn_base(
                &cdn.base,
                set_language_with_hooks(
                    &core,
                    None,
                    "zh".into(),
                    true,
                    LANGUAGES,
                    available_space_for_path,
                    default_dir_remover(),
                    hook,
                ),
            )
            .await;
            assert!(res.is_err(), "kill_at={kill_at} should fail");
            // Immediately after kill: config on disk must be readable or absent, never broken.
            assert_config_consistent(&root, LANGUAGES);

            // Simulate restart: Core::new runs startup prune_stale_files.
            let (restarted, _) = open_core(dir.path(), Platform::MacOs);
            assert_config_consistent(&root, LANGUAGES);

            // Retry completes cleanly.
            let done = with_test_cdn_base(
                &cdn.base,
                set_language(&restarted, None, "zh".into(), true),
            )
            .await
            .unwrap();
            assert!(done.languages.iter().find(|l| l.id == "zh").unwrap().enabled);
            assert_config_consistent(&root, LANGUAGES);
        }

        // Phase B: kill at every write of disable (2 -> 1), disable (1 -> 0), and delete_pack (last pack).
        for phase in ["disable_one", "disable_last", "delete_last_pack"] {
            let probe = tempfile::tempdir().unwrap();
            let (pc, _) = open_core(probe.path(), Platform::MacOs);
            with_test_cdn_base(&cdn.base, set_language(&pc, None, "zh".into(), true))
                .await
                .unwrap();
            if phase == "disable_one" {
                with_test_cdn_base(&cdn.base, set_language(&pc, None, "en".into(), true))
                    .await
                    .unwrap();
            } else if phase == "delete_last_pack" {
                with_test_cdn_base(&cdn.base, set_language(&pc, None, "zh".into(), false))
                    .await
                    .unwrap();
            }
            let steps = record_steps(|hook| {
                let base = cdn.base.clone();
                let core = pc.clone();
                async move {
                    match phase {
                        "disable_one" => {
                            with_test_cdn_base(
                                &base,
                                set_language_with_hooks(
                                    &core,
                                    None,
                                    "en".into(),
                                    false,
                                    LANGUAGES,
                                    available_space_for_path,
                                    default_dir_remover(),
                                    hook,
                                ),
                            )
                            .await
                        }
                        "disable_last" => {
                            with_test_cdn_base(
                                &base,
                                set_language_with_hooks(
                                    &core,
                                    None,
                                    "zh".into(),
                                    false,
                                    LANGUAGES,
                                    available_space_for_path,
                                    default_dir_remover(),
                                    hook,
                                ),
                            )
                            .await
                        }
                        _ => {
                            with_test_cdn_base(
                                &base,
                                delete_pack_with_hooks(
                                    &core,
                                    None,
                                    "zh".into(),
                                    LANGUAGES,
                                    default_dir_remover(),
                                    hook,
                                ),
                            )
                            .await
                        }
                    }
                }
            })
            .await;
            assert!(!steps.is_empty(), "{phase}");

            for kill_at in 0..steps.len() {
                let dir = tempfile::tempdir().unwrap();
                let (core, _) = open_core(dir.path(), Platform::MacOs);
                let root = speech_models::models_root(&core, None);
                with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), true))
                    .await
                    .unwrap();
                if phase == "disable_one" {
                    with_test_cdn_base(&cdn.base, set_language(&core, None, "en".into(), true))
                        .await
                        .unwrap();
                } else if phase == "delete_last_pack" {
                    with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), false))
                        .await
                        .unwrap();
                }
                let counter = Arc::new(AtomicUsize::new(0));
                let hook: WriteHook = {
                    let counter = counter.clone();
                    Arc::new(move |step: &str| {
                        let idx = counter.fetch_add(1, Ordering::SeqCst);
                        if idx == kill_at {
                            return Err(format!("simulated kill at {phase}:{idx}:{step}"));
                        }
                        Ok(())
                    })
                };
                let res = match phase {
                    "disable_one" => {
                        with_test_cdn_base(
                            &cdn.base,
                            set_language_with_hooks(
                                &core,
                                None,
                                "en".into(),
                                false,
                                LANGUAGES,
                                available_space_for_path,
                                default_dir_remover(),
                                hook,
                            ),
                        )
                        .await
                    }
                    "disable_last" => {
                        with_test_cdn_base(
                            &cdn.base,
                            set_language_with_hooks(
                                &core,
                                None,
                                "zh".into(),
                                false,
                                LANGUAGES,
                                available_space_for_path,
                                default_dir_remover(),
                                hook,
                            ),
                        )
                        .await
                    }
                    _ => {
                        with_test_cdn_base(
                            &cdn.base,
                            delete_pack_with_hooks(
                                &core,
                                None,
                                "zh".into(),
                                LANGUAGES,
                                default_dir_remover(),
                                hook,
                            ),
                        )
                        .await
                    }
                };
                assert!(res.is_err(), "{phase} kill_at={kill_at}");
                assert_config_consistent(&root, LANGUAGES);

                let (restarted, _) = open_core(dir.path(), Platform::MacOs);
                assert_config_consistent(&root, LANGUAGES);

                let final_status = match phase {
                    "disable_one" => {
                        with_test_cdn_base(
                            &cdn.base,
                            set_language(&restarted, None, "en".into(), false),
                        )
                        .await
                        .unwrap()
                    }
                    "disable_last" => {
                        with_test_cdn_base(
                            &cdn.base,
                            set_language(&restarted, None, "zh".into(), false),
                        )
                        .await
                        .unwrap()
                    }
                    _ => {
                        with_test_cdn_base(&cdn.base, delete_pack(&restarted, None, "zh".into()))
                            .await
                            .unwrap()
                    }
                };
                assert_config_consistent(&root, LANGUAGES);
                match phase {
                    "disable_one" => {
                        assert!(final_status.languages.iter().find(|l| l.id == "zh").unwrap().enabled);
                        assert!(!final_status.languages.iter().find(|l| l.id == "en").unwrap().enabled);
                    }
                    "disable_last" => {
                        assert_eq!(final_status.model_path, None);
                    }
                    _ => {
                        assert!(!final_status.languages.iter().find(|l| l.id == "zh").unwrap().installed);
                    }
                }
            }
        }
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn concurrent_app_twice_double_click_and_sensevoice_preserve_all_languages() {
        let dir = tempfile::tempdir().unwrap();
        let (core1, _) = open_core(dir.path(), Platform::MacOs);
        let (core2, _) = open_core(dir.path(), Platform::MacOs);
        let root = speech_models::models_root(&core1, None);
        let cdn = TestCdn::start().await;

        let mut models = standard_models(&cdn, "v1", "conc");
        let sv_bytes = b"sensevoice-concurrent-payload";
        models.insert(
            core_speech::SENSEVOICE_SMALL_ID.into(),
            with(
                cdn.file("sv.gguf", sv_bytes),
                json!({
                    "version": "2026-12-01",
                    "fileName": core_speech::SENSEVOICE_SMALL_FILE,
                    "format": core_speech::SENSEVOICE_SMALL_FORMAT,
                }),
            ),
        );
        set_manifest(&cdn, json!({"models": models})).await;

        // 1. Two App instances concurrently enable zh and en -> neither language is lost.
        let t1 = tokio::spawn({
            let core = core1.clone();
            let base = cdn.base.clone();
            async move { with_test_cdn_base(&base, set_language(&core, None, "zh".into(), true)).await }
        });
        let t2 = tokio::spawn({
            let core = core2.clone();
            let base = cdn.base.clone();
            async move { with_test_cdn_base(&base, set_language(&core, None, "en".into(), true)).await }
        });
        t1.await.unwrap().unwrap();
        t2.await.unwrap().unwrap();
        assert_config_consistent(&root, LANGUAGES);
        let st = status(&core1, None, false).await.unwrap();
        assert!(st.languages.iter().find(|l| l.id == "zh").unwrap().enabled);
        assert!(st.languages.iter().find(|l| l.id == "en").unwrap().enabled);

        // 2. Double click + SenseVoice download at the same time on the same App.
        let d1 = tokio::spawn({
            let core = core1.clone();
            let base = cdn.base.clone();
            async move { with_test_cdn_base(&base, set_language(&core, None, "ja".into(), true)).await }
        });
        let d2 = tokio::spawn({
            let core = core1.clone();
            let base = cdn.base.clone();
            async move { with_test_cdn_base(&base, set_language(&core, None, "ja".into(), true)).await }
        });
        let sv = tokio::spawn({
            let core = core1.clone();
            let base = cdn.base.clone();
            async move { with_test_cdn_base(&base, speech_models::download(&core, None)).await }
        });
        d1.await.unwrap().unwrap();
        d2.await.unwrap().unwrap();
        let sv_status = sv.await.unwrap().unwrap();
        assert!(sv_status.installed);
        assert_config_consistent(&root, LANGUAGES);
        let st_all = status(&core1, None, false).await.unwrap();
        for id in ["zh", "en", "ja"] {
            assert!(
                st_all.languages.iter().find(|l| l.id == id).unwrap().enabled,
                "{id} must remain enabled"
            );
        }

        // 3. Concurrent delete_pack and set_language on two App instances never produce broken config.
        with_test_cdn_base(&cdn.base, set_language(&core1, None, "ja".into(), false))
            .await
            .unwrap();
        let c_del = tokio::spawn({
            let core = core1.clone();
            let base = cdn.base.clone();
            async move { with_test_cdn_base(&base, delete_pack(&core, None, "ja".into())).await }
        });
        let c_en = tokio::spawn({
            let core = core2.clone();
            let base = cdn.base.clone();
            async move { with_test_cdn_base(&base, set_language(&core, None, "ja".into(), true)).await }
        });
        let _ = c_del.await.unwrap();
        c_en.await.unwrap().unwrap();
        assert_config_consistent(&root, LANGUAGES);
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn windows_locked_files_deferred_to_startup_prune_and_last_language_preserved() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::Windows);
        let root = speech_models::models_root(&core, None);
        let cdn = TestCdn::start().await;
        set_manifest(&cdn, json!({"models": standard_models(&cdn, "v1", "win")})).await;

        let locked = Arc::new(Mutex::new(HashSet::<PathBuf>::new()));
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

        let first = with_test_cdn_base(
            &cdn.base,
            set_language_with_hooks(
                &core,
                None,
                "zh".into(),
                true,
                LANGUAGES,
                available_space_for_path,
                make_remover(locked.clone()),
                noop_write_hook(),
            ),
        )
        .await
        .unwrap();
        let cfg_dir = PathBuf::from(first.model_path.unwrap())
            .parent()
            .unwrap()
            .to_path_buf();
        let pack_dir = core_speech::read_installed(&root, "tinyasr-zh")
            .unwrap()
            .model_path
            .parent()
            .unwrap()
            .to_path_buf();

        // Simulate engine writing tinyasr/last-language.
        let last_lang_file = root.join(TINYASR_ID).join(core_tinyasr::TINYASR_LAST_LANGUAGE_FILE);
        fs::write(&last_lang_file, b"zh").unwrap();

        // Lock both config dir and pack dir (e.g. open in Windows helper).
        locked.lock().unwrap().insert(cfg_dir.clone());
        locked.lock().unwrap().insert(pack_dir.clone());

        // Turn off zh and delete zh pack: manifests go, locked dirs stay for startup prune.
        with_test_cdn_base(
            &cdn.base,
            set_language_with_hooks(
                &core,
                None,
                "zh".into(),
                false,
                LANGUAGES,
                available_space_for_path,
                make_remover(locked.clone()),
                noop_write_hook(),
            ),
        )
        .await
        .unwrap();
        with_test_cdn_base(
            &cdn.base,
            delete_pack_with_hooks(
                &core,
                None,
                "zh".into(),
                LANGUAGES,
                make_remover(locked.clone()),
                noop_write_hook(),
            ),
        )
        .await
        .unwrap();
        assert!(cfg_dir.is_dir());
        assert!(pack_dir.is_dir());
        assert_eq!(core_speech::read_installed(&root, "tinyasr-zh"), None);

        // Immediately re-enable zh while old dirs still locked -> picks -2 suffix!
        let second = with_test_cdn_base(
            &cdn.base,
            set_language_with_hooks(
                &core,
                None,
                "zh".into(),
                true,
                LANGUAGES,
                available_space_for_path,
                make_remover(locked.clone()),
                noop_write_hook(),
            ),
        )
        .await
        .unwrap();
        let cfg_dir2 = PathBuf::from(second.model_path.unwrap())
            .parent()
            .unwrap()
            .to_path_buf();
        let pack_dir2 = core_speech::read_installed(&root, "tinyasr-zh")
            .unwrap()
            .model_path
            .parent()
            .unwrap()
            .to_path_buf();
        assert_ne!(cfg_dir2, cfg_dir);
        assert_ne!(pack_dir2, pack_dir);

        // Release Windows locks -> startup prune removes old dirs, keeps active + last-language!
        locked.lock().unwrap().clear();
        speech_models::prune_stale_files(&core, None);
        assert!(!cfg_dir.exists());
        assert!(!pack_dir.exists());
        assert!(cfg_dir2.is_dir());
        assert!(pack_dir2.is_dir());
        assert_eq!(fs::read(&last_lang_file).unwrap(), b"zh");
        assert_only_the_cdn_was_contacted();
    }

    #[tokio::test]
    async fn offline_size_is_none_and_installed_features_keep_working() {
        let dir = tempfile::tempdir().unwrap();
        let (core, _) = open_core(dir.path(), Platform::MacOs);
        let cdn = TestCdn::start().await;
        set_manifest(&cdn, json!({"models": standard_models(&cdn, "v1", "off")})).await;

        with_test_cdn_base(&cdn.base, set_language(&core, None, "zh".into(), true))
            .await
            .unwrap();
        with_test_cdn_base(&cdn.base, set_language(&core, None, "en".into(), true))
            .await
            .unwrap();

        // Switch to an unreachable CDN (offline).
        let closed = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let closed_base = format!("http://{}", closed.local_addr().unwrap());
        drop(closed);
        with_test_cdn_base(&closed_base, crate::cdn::forget_manifests()).await;

        let st = with_test_cdn_base(&closed_base, status(&core, None, true))
            .await
            .unwrap();
        assert!(st.languages.iter().all(|l| l.size.is_none()));
        assert!(st.languages.iter().find(|l| l.id == "zh").unwrap().enabled);
        assert!(st.languages.iter().find(|l| l.id == "en").unwrap().enabled);
        assert!(st.installed_size > 0);
        assert!(st.model_path.is_some());

        // Traditional toggle, disabling, re-enabling installed pack, and deleting work offline!
        let trad = with_test_cdn_base(&closed_base, set_traditional(&core, None, true))
            .await
            .unwrap();
        assert!(trad.traditional);
        assert!(trad.languages.iter().all(|l| l.size.is_none()));

        let off = with_test_cdn_base(&closed_base, set_language(&core, None, "en".into(), false))
            .await
            .unwrap();
        assert!(!off.languages.iter().find(|l| l.id == "en").unwrap().enabled);

        let on_again = with_test_cdn_base(&closed_base, set_language(&core, None, "en".into(), true))
            .await
            .unwrap();
        assert!(on_again.languages.iter().find(|l| l.id == "en").unwrap().enabled);

        with_test_cdn_base(&closed_base, set_language(&core, None, "en".into(), false))
            .await
            .unwrap();
        let deleted = with_test_cdn_base(&closed_base, delete_pack(&core, None, "en-es-it-pt".into()))
            .await
            .unwrap();
        assert!(!deleted.languages.iter().find(|l| l.id == "en").unwrap().installed);
    }

    #[tokio::test]
    async fn migration_orphan_cleanup_and_sync_do_not_touch_tinyasr_folders() {
        let dir = tempfile::tempdir().unwrap();
        let user_root = dir.path().join("rime");
        fs::create_dir_all(&user_root).unwrap();
        let (core, _) = open_core(dir.path(), Platform::Android);
        let cdn = TestCdn::start().await;
        set_manifest(&cdn, json!({"models": standard_models(&cdn, "v1", "mig")})).await;

        let installed = with_test_cdn_base(&cdn.base, set_language(&core, Some(&user_root), "zh".into(), true))
            .await
            .unwrap();
        let config_path = PathBuf::from(installed.model_path.unwrap());
        let root = speech_models::models_root(&core, Some(&user_root));
        let pack_path = core_speech::read_installed(&root, "tinyasr-zh").unwrap().model_path;
        assert!(config_path.is_file());
        assert!(pack_path.is_file());

        // 1. 清理残留文件 must not offer any installed pack or config file (even if co-located).
        let orphans = crate::package_orphans::report(&core, &user_root).unwrap();
        assert!(
            orphans
                .files
                .iter()
                .all(|f| !f.path.contains("speech-models") && !f.path.contains("tinyasr")),
            "unexpected orphan: {:?}",
            orphans.files
        );
        let colocated_cfg = user_root
            .join(core_speech::SPEECH_MODELS_DIR)
            .join("tinyasr/v1/tinyasr.json");
        let colocated_pack = user_root
            .join(core_speech::SPEECH_MODELS_DIR)
            .join("tinyasr-zh/v1/zh.tzf");
        fs::create_dir_all(colocated_cfg.parent().unwrap()).unwrap();
        fs::create_dir_all(colocated_pack.parent().unwrap()).unwrap();
        fs::write(&colocated_cfg, b"{}").unwrap();
        fs::write(&colocated_pack, b"pack").unwrap();
        let orphans_colocated = crate::package_orphans::report(&core, &user_root).unwrap();
        assert!(
            orphans_colocated
                .files
                .iter()
                .all(|f| !f.path.contains("speech-models") && !f.path.contains("tinyasr")),
            "co-located tinyasr leaked into orphan cleanup: {:?}",
            orphans_colocated.files
        );
        fs::remove_dir_all(user_root.join(core_speech::SPEECH_MODELS_DIR)).unwrap();

        // 2. Package migration preserves TinyASR folders and does not archive them.
        fs::write(user_root.join("default.yaml"), "schema_list: []\n").unwrap();
        assert!(crate::package_migration::migrate_if_needed(&core, &user_root, &user_root).unwrap());
        assert!(config_path.is_file());
        assert!(pack_path.is_file());
        assert!(core_tinyasr::read_installed_config(&root).is_some());

        // 3. Profile sync export contains no tinyasr or speech-models.
        let profile = crate::scheme_sync::export_profile(&core).unwrap();
        let profile_text = serde_json::to_string(&profile).unwrap();
        assert!(!profile_text.contains("tinyasr"));
        assert!(!profile_text.contains("speech-models"));

        // 4. Fallback URL is never contacted.
        let fallback_hits = Arc::new(AtomicU64::new(0));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let fallback_url = format!("http://{}/zh.tzf.gz", listener.local_addr().unwrap());
        let fallback_task = tokio::spawn({
            let hits = fallback_hits.clone();
            async move {
                while let Ok((mut s, _)) = listener.accept().await {
                    hits.fetch_add(1, Ordering::SeqCst);
                    let mut buf = [0u8; 256];
                    let _ = s.read(&mut buf).await;
                    let _ = s.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n").await;
                }
            }
        });
        let mut models = standard_models(&cdn, "v1", "fb");
        models["tinyasr-ja"]["url"] = json!(format!("{}/missing-ja.tzf.gz", cdn.base));
        models["tinyasr-ja"]["fallbackUrl"] = json!(fallback_url);
        set_manifest(&cdn, json!({"models": models})).await;
        assert!(
            with_test_cdn_base(&cdn.base, set_language(&core, Some(&user_root), "ja".into(), true))
                .await
                .is_err()
        );
        assert_eq!(fallback_hits.load(Ordering::SeqCst), 0);
        fallback_task.abort();
        assert_only_the_cdn_was_contacted();
    }
}
