//! Shared Rime `.gram` language model catalog and per-package selection.

use std::{
    collections::BTreeMap,
    fs,
    io,
    path::{Path, PathBuf},
    sync::Arc,
    time::Duration,
};

use keytao_core::runtime_log::AppOperation;
use serde::Serialize;

use crate::{
    Core, CoreError, CoreEvent,
    events::InstallProgress,
    scheme_host::SchemeHost,
    wanxiang::{self, GrammarModel, InstallReceipt, RemotePackage},
};

mod parameters;
mod imported;
pub use imported::{ImportedModelDefaults, imported_model_defaults};
pub(crate) use imported::imported_override_language;
pub use parameters::{ModelParameter, ModelParameters, SchemaModelParameters};
pub(crate) use parameters::managed_patch_for_schema;
#[cfg(test)]
pub(crate) use parameters::managed_patch_for;

pub const WANXIANG_HANS_ID: &str = "wanxiang-lts-zh-hans";
pub(crate) const IMPORTED_MODEL_OFF: &str = "@off";
const IMPORTED_MODEL_DEFAULT: &str = "@default";
pub const WANXIANG_HANT_ID: &str = "wanxiang-lts-zh-hant";
pub const OCTAGRAM_HANS_ID: &str = "zh-hans-t-essay-bgw";
pub const OCTAGRAM_HANT_ID: &str = "zh-hant-t-essay-bgw";
pub const MODELS_DIR: &str = "models";
pub use keytao_core::library_usage::{RERANKER_25M_ID, RERANKER_ID};
// Native ime_lm filters default to sentence-model.safetensors. Only schemas
// selected in KeyTao should resolve the downloaded weights.
pub(crate) const RERANKER_RUNTIME_FILE: &str = keytao_core::MANAGED_SENTENCE_MODEL_FILE;
pub(crate) const RERANKER_MAX_SENTENCES: i32 = 9;

pub(crate) fn store_relative_path(file_name: &str) -> String {
    format!("{MODELS_DIR}/{file_name}")
}

/// Migrates a legacy managed `.gram` placed directly under `root/` into `root/models/`
/// so Rime never sees unrequested `.gram` files at the control root.
pub(crate) fn migrate_legacy_root_model(root: &Path, file_name: &str, manifest_file: &str) {
    let Ok(legacy) = wanxiang::safe_target(root, file_name) else {
        return;
    };
    let Ok(manifest) = wanxiang::safe_target(root, manifest_file) else {
        return;
    };
    let Ok(stored) = wanxiang::safe_target(root, &store_relative_path(file_name)) else {
        return;
    };
    if !legacy.is_file() {
        return;
    }
    #[cfg(target_os = "android")]
    let Ok(_lease) = wanxiang::stage_lease(root) else {
        return;
    };
    let Some(owner) = fs::read(manifest).ok()
        .and_then(|bytes| serde_json::from_slice::<GrammarModel>(&bytes).ok())
    else { return };
    let matches_owner = |path: &Path| {
        fs::metadata(path).is_ok_and(|meta| meta.len() == owner.size)
            && wanxiang::fingerprint(path).is_ok_and(|(sha, _)| sha == owner.sha256)
    };
    if matches_owner(&legacy)
        && wanxiang::link_or_copy_grammar(&legacy, &stored).is_ok()
        && (wanxiang::same_file_identity(&legacy, &stored) || matches_owner(&stored))
    {
        let _ = fs::remove_file(&legacy);
    }
}

const WANXIANG_RELEASE_API: &str =
    "https://api.github.com/repos/amzxyz/rime-wanxiang-data/releases/tags/LTS";

#[derive(Clone, Copy, Debug)]
pub struct GrammarModelSpec {
    pub id: &'static str,
    pub file_name: &'static str,
    pub manifest_file: &'static str,
    pub name: &'static str,
    pub short_name: &'static str,
    pub description: &'static str,
    pub repo_url: &'static str,
    pub release_api: Option<&'static str>,
    pub download_url: &'static str,
    pub default_size: u64,
    pub default_version: &'static str,
    pub wanxiang_tuned: bool,
}

pub const CATALOG: &[GrammarModelSpec] = &[
    GrammarModelSpec {
        id: WANXIANG_HANS_ID,
        file_name: "wanxiang-lts-zh-hans.gram",
        manifest_file: ".keytao-wanxiang-grammar.json",
        name: "万象语法模型（简体）",
        short_name: "万象·简体",
        description: "简体大语料模型，整句与长句准确率高，适合万象、雾凇、白霜及各类双拼主力使用。",
        repo_url: "https://github.com/amzxyz/rime-wanxiang-data",
        release_api: Some(WANXIANG_RELEASE_API),
        download_url: "https://github.com/amzxyz/rime-wanxiang-data/releases/download/LTS/wanxiang-lts-zh-hans.gram",
        default_size: 390_786_092,
        default_version: "LTS",
        wanxiang_tuned: true,
    },
    GrammarModelSpec {
        id: WANXIANG_HANT_ID,
        file_name: "wanxiang-lts-zh-hant.gram",
        manifest_file: ".keytao-grammar-wanxiang-lts-zh-hant.json",
        name: "万象语法模型（繁体）",
        short_name: "万象·繁体",
        description: "万象同源繁体大语料模型，适合繁体拼音、注音、仓颉等繁体整句输入场景。",
        repo_url: "https://github.com/amzxyz/rime-wanxiang-data",
        release_api: Some(WANXIANG_RELEASE_API),
        download_url: "https://github.com/amzxyz/rime-wanxiang-data/releases/download/LTS/wanxiang-lts-zh-hant.gram",
        default_size: 409_859_116,
        default_version: "LTS",
        wanxiang_tuned: true,
    },
    GrammarModelSpec {
        id: OCTAGRAM_HANS_ID,
        file_name: "zh-hans-t-essay-bgw.gram",
        manifest_file: ".keytao-grammar-zh-hans-t-essay-bgw.json",
        name: "八股文·简体词级（Rime 官方）",
        short_name: "八股文·简体",
        description: "Rime 官方轻量简体词级模型，体积小、内存与流量占用低，适合移动端或轻量整句纠错。",
        repo_url: "https://github.com/lotem/rime-octagram-data",
        release_api: None,
        download_url: "https://raw.githubusercontent.com/lotem/rime-octagram-data/hans/zh-hans-t-essay-bgw.gram",
        default_size: 40_925_228,
        default_version: "hans",
        wanxiang_tuned: false,
    },
    GrammarModelSpec {
        id: OCTAGRAM_HANT_ID,
        file_name: "zh-hant-t-essay-bgw.gram",
        manifest_file: ".keytao-grammar-zh-hant-t-essay-bgw.json",
        name: "八股文·繁体词级（Rime 官方）",
        short_name: "八股文·繁体",
        description: "Rime 官方轻量繁体词级模型，搭配朙月、地球拼音等繁体方案开箱即用。",
        repo_url: "https://github.com/lotem/rime-octagram-data",
        release_api: None,
        download_url: "https://raw.githubusercontent.com/lotem/rime-octagram-data/hant/zh-hant-t-essay-bgw.gram",
        default_size: 41_415_724,
        default_version: "hant",
        wanxiang_tuned: false,
    },
];

pub const RERANKER: GrammarModelSpec = GrammarModelSpec {
    id: RERANKER_ID,
    file_name: "sentence-model.safetensors",
    manifest_file: "models/.keytao-metasequoia-4m.json",
    name: "水杉候选重排（4M）",
    short_name: "水杉 4M",
    description: "适合简体全拼、双拼整句。首选为自动组句时，根据上文在多个完整候选中择优。精确命中的词条保留原序。可与语法模型同时开启。",
    repo_url: "https://github.com/metasequoiaime/chinese-ime-lm",
    release_api: None,
    download_url: "https://github.com/metasequoiaime/chinese-ime-lm/releases/download/model-v1/sentence-model.safetensors",
    default_size: 4_486_280,
    default_version: "model-v1",
    wanxiang_tuned: false,
};

struct RerankerRelease {
    spec: GrammarModelSpec,
    runtime_file: &'static str,
    sha256: &'static str,
}

const RERANKERS: &[RerankerRelease] = &[
    RerankerRelease {
        spec: RERANKER,
        runtime_file: RERANKER_RUNTIME_FILE,
        sha256: "86ac529510cb3b4968a5e6ade83ec8080f5b34a0a681e75c362accbbd387d1c1",
    },
    RerankerRelease {
        spec: GrammarModelSpec {
            id: RERANKER_25M_ID,
            file_name: "sentence-model-25m.safetensors",
            manifest_file: "models/.keytao-metasequoia-25m.json",
            name: "水杉候选重排（25M）",
            short_name: "水杉 25M",
            repo_url: "https://huggingface.co/msime/pinyin-ime-reranker-25M",
            download_url: "https://huggingface.co/msime/pinyin-ime-reranker-25M/resolve/6f0fcec3563ddf0441d5d000bbc2d5bca5111f36/sentence-model.safetensors",
            default_size: 25_480_184,
            default_version: "6f0fcec",
            ..RERANKER
        },
        runtime_file: keytao_core::MANAGED_SENTENCE_25M_MODEL_FILE,
        sha256: "0a6ecba69bf1d39c7eb49549c716477dd6c03fdf05757773e1f50435262fb469",
    },
];

fn reranker_release(id: &str) -> Option<&'static RerankerRelease> {
    RERANKERS.iter().find(|release| release.spec.id == id)
}

pub(crate) fn reranker_spec(id: &str) -> Option<&'static GrammarModelSpec> {
    reranker_release(id).map(|release| &release.spec)
}

pub(crate) fn reranker_runtime_file(id: &str) -> Option<&'static str> {
    reranker_release(id).map(|release| release.runtime_file)
}

pub fn find_spec(id: &str) -> Option<&'static GrammarModelSpec> {
    CATALOG.iter().find(|spec| spec.id == id)
}

#[derive(Debug, Serialize)]
pub struct GrammarModelItem {
    pub id: String,
    pub name: String,
    pub short_name: String,
    pub description: String,
    pub repo_url: String,
    pub installed: bool,
    pub version: String,
    pub size: u64,
    pub parameters: Vec<ModelParameter>,
}

#[derive(Debug, Serialize)]
pub struct GrammarModelsOverview {
    pub available: bool,
    pub models: Vec<GrammarModelItem>,
    pub package_models: BTreeMap<String, String>,
    pub reranker_packages: std::collections::BTreeSet<String>,
    pub schema_models: BTreeMap<String, BTreeMap<String, String>>,
    pub reranker_schemas: BTreeMap<String, std::collections::BTreeSet<String>>,
    pub reranker_models: BTreeMap<String, BTreeMap<String, String>>,
    pub schema_model_parameters: BTreeMap<String, SchemaModelParameters>,
    pub migration_errors: Vec<String>,
}

pub(crate) fn downloadable_spec(id: &str) -> Option<&'static GrammarModelSpec> {
    find_spec(id).or_else(|| reranker_spec(id))
}

pub(crate) fn model_path(root: &Path, id: &str) -> Option<PathBuf> {
    let spec = downloadable_spec(id)?;
    if reranker_spec(id).is_some() {
        let path = wanxiang::safe_target(root, &store_relative_path(spec.file_name)).ok()?;
        return verified_reranker_for(id, &path).then_some(path);
    }
    if spec.id == WANXIANG_HANS_ID {
        return wanxiang::shared_grammar_model_path(root);
    }
    migrate_legacy_root_model(root, spec.file_name, spec.manifest_file);
    let stored = wanxiang::safe_target(root, &store_relative_path(spec.file_name)).ok()?;
    if fs::metadata(&stored).is_ok_and(|meta| meta.is_file() && meta.len() > 0) {
        return Some(stored);
    }
    None
}

pub(crate) fn verified_reranker_for(id: &str, path: &Path) -> bool {
    let Some(release) = reranker_release(id) else { return false };
    fs::symlink_metadata(path).is_ok_and(|m| m.is_file() && m.len() == release.spec.default_size)
        && wanxiang::fingerprint(path).is_ok_and(|(hash, _)| hash == release.sha256)
}

pub(crate) fn read_model_manifest(root: &Path, spec: &GrammarModelSpec) -> Result<Option<GrammarModel>, String> {
    let path = wanxiang::safe_target(root, spec.manifest_file)?;
    let bytes = match fs::read(&path) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(format!("读取语法模型记录失败：{error}")),
    };
    let model: GrammarModel =
        serde_json::from_slice(&bytes).map_err(|error| format!("语法模型记录损坏：{error}"))?;
    if model.size == 0 || model.size > wanxiang::MAX_GRAMMAR_BYTES || !wanxiang::valid_hash(&model.sha256) {
        return Err("语法模型安装记录无效".into());
    }
    Ok(Some(model))
}

fn write_model_manifest(
    root: &Path,
    spec: &GrammarModelSpec,
    model: Option<&GrammarModel>,
) -> Result<(), String> {
    let path = wanxiang::safe_target(root, spec.manifest_file)?;
    if let Some(model) = model {
        let bytes = serde_json::to_vec_pretty(model).map_err(|error| error.to_string())?;
        crate::scheme_files::write_file_atomic(&path, &bytes)
            .map_err(|error| format!("保存语法模型记录失败：{error}"))?;
    } else {
        match fs::remove_file(&path) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(format!("删除语法模型记录失败：{error}")),
        }
    }
    Ok(())
}

pub(crate) fn matches_shared_model(target: &Path, shared_path: Option<&Path>, shared_model: Option<&GrammarModel>) -> bool {
    if !fs::symlink_metadata(&target).is_ok_and(|meta| meta.is_file()) {
        return false;
    }
    shared_path.is_some_and(|shared| wanxiang::same_file_identity(shared, &target))
        || shared_model.is_some_and(|model| {
            wanxiang::fingerprint(&target)
                .ok()
                .is_some_and(|(sha, size)| sha == model.sha256 && size == model.size)
        })
}

fn remove_owned_model_file(target: &Path, shared_path: Option<&Path>, shared_model: Option<&GrammarModel>) {
    if matches_shared_model(target, shared_path, shared_model) {
        let _ = fs::remove_file(&target);
    }
}

pub(crate) fn prune_runtime_link(root: &Path, runtime: &Path, spec: &GrammarModelSpec, file_name: &str) {
    let target = runtime.join(file_name);
    if reranker_runtime_file(spec.id) == Some(file_name) {
        // Restored package backups can outlive the shared weights and their receipt.
        if verified_reranker_for(spec.id, &target) {
            let _ = fs::remove_file(&target);
        }
    } else if target.is_file() {
        remove_owned_model_file(&target, model_path(root, spec.id).as_deref(),
            read_model_manifest(root, spec).ok().flatten().as_ref());
    }
}

pub fn status(core: &Core, root: &Path) -> Result<GrammarModelsOverview, CoreError> {
    let result = || -> Result<_, String> {
        let available = wanxiang::grammar_supported();
        let (schema_models, reranker_models, schema_model_parameters, migration_errors) = crate::runtime_materialize::resolve_model_settings(core, root)
            .map_err(|error| error.to_string())?;
        let mut reranker_schemas = BTreeMap::<_, std::collections::BTreeSet<_>>::new();
        for (package, schemas) in &reranker_models {
            for (schema, model) in schemas {
                if model == RERANKER_ID {
                    reranker_schemas.entry(package.clone()).or_default().insert(schema.clone());
                }
            }
        }
        let package_models = crate::runtime_materialize::all_package_grammar_models(root)
            .map_err(|error| error.to_string())?;
        let rerankers = if keytao_core::ime_lm_available() { RERANKERS } else { &[] };
        let mut models = Vec::with_capacity(CATALOG.len() + rerankers.len());
        let reranker_packages = crate::runtime_materialize::reranker_packages(root)
            .map_err(|error| error.to_string())?;
        for spec in CATALOG.iter().chain(rerankers.iter().map(|release| &release.spec)) {
            if spec.id == WANXIANG_HANS_ID {
                let wx = wanxiang::grammar_status_for(core, root)
                    .map_err(|error| error.to_string())?;
                models.push(GrammarModelItem {
                    id: spec.id.into(),
                    name: spec.name.into(),
                    short_name: spec.short_name.into(),
                    description: spec.description.into(),
                    repo_url: spec.repo_url.into(),
                    installed: wx.installed,
                    version: wx.version,
                    size: if wx.installed { wx.size } else { spec.default_size },
                    parameters: spec.parameters(),
                });
                continue;
            }
            let reranker = reranker_spec(spec.id).is_some();
            if !reranker {
                migrate_legacy_root_model(root, spec.file_name, spec.manifest_file);
            }
            let path = wanxiang::safe_target(root, &store_relative_path(spec.file_name))?;
            let size = match fs::metadata(&path) {
                Ok(meta) if meta.is_file() => meta.len(),
                Ok(_) => return Err(format!("语法模型路径不是文件：{}", spec.file_name)),
                Err(error) if error.kind() == io::ErrorKind::NotFound => 0,
                Err(error) => return Err(format!("读取语法模型失败：{error}")),
            };
            let manifest = read_model_manifest(root, spec)?;
            let installed = size > 0 && (!reranker || verified_reranker_for(spec.id, &path));
            models.push(GrammarModelItem {
                id: spec.id.into(),
                name: spec.name.into(),
                short_name: spec.short_name.into(),
                description: spec.description.into(),
                repo_url: spec.repo_url.into(),
                installed,
                version: manifest.map_or_else(String::new, |m| m.version),
                size: if installed { size } else { spec.default_size },
                parameters: spec.parameters(),
            });
        }
        Ok(GrammarModelsOverview {
            available,
            models,
            package_models,
            reranker_packages,
            schema_models,
            reranker_schemas,
            reranker_models,
            schema_model_parameters,
            migration_errors,
        })
    };
    result().map_err(CoreError::Other)
}

pub(crate) fn release_asset_package(json: &str, spec: &GrammarModelSpec) -> Result<RemotePackage, String> {
    let release: serde_json::Value =
        serde_json::from_str(json).map_err(|error| error.to_string())?;
    let asset = release["assets"]
        .as_array()
        .into_iter()
        .flatten()
        .find(|asset| asset["name"].as_str() == Some(spec.file_name))
        .ok_or_else(|| format!("语法模型发布包不存在：{}", spec.file_name))?;
    let size = asset["size"]
        .as_u64()
        .filter(|size| *size > 0 && *size <= wanxiang::MAX_GRAMMAR_BYTES)
        .ok_or("语法模型发布大小无效")?;
    Ok(RemotePackage {
        version: format!(
            "{}@{}",
            spec.default_version,
            asset["updated_at"].as_str().unwrap_or("unknown")
        ),
        source: spec.release_api.unwrap_or(spec.download_url).into(),
        download_url: spec.download_url.into(),
        download_bytes: Some(size),
    })
}

async fn stream_model_from_url(
    core: &Core,
    client: &reqwest::Client,
    url: &str,
    expected_hint: Option<u64>,
    root: &Path,
    cancel: &mut tokio::sync::watch::Receiver<u64>,
) -> Result<(tempfile::TempPath, u64), String> {
    let response = tokio::select! {
        biased;
        _ = cancel.changed() => return Err(crate::download::DOWNLOAD_CANCELLED.into()),
        response = client.get(url).send() => response
            .map_err(|error| format!("语法模型下载失败：{error}"))?
            .error_for_status()
            .map_err(|error| format!("语法模型下载失败：{error}"))?,
    };
    let expected = expected_hint
        .or(response.content_length())
        .ok_or("语法模型下载缺少可校验的文件大小")?;
    if response
        .content_length()
        .is_some_and(|size| size != expected)
    {
        return Err("语法模型发布大小与下载大小不符".into());
    }
    wanxiang::verify_disk_space(wanxiang::available_disk_space(root)?, expected)?;
    let path = wanxiang::save_grammar_stream(
        root,
        response.bytes_stream(),
        expected,
        cancel,
        &|percent, message| {
            core.emit(CoreEvent::InstallProgress(InstallProgress {
                stage: "wanxiang-grammar-download".into(),
                percent: u32::from(percent),
                message: message.into(),
            }));
        },
    )
    .await?;
    Ok((path, expected))
}

async fn download_spec_model(
    core: &Core,
    root: &Path,
    spec: &GrammarModelSpec,
    cancel: &mut tokio::sync::watch::Receiver<u64>,
) -> Result<(tempfile::TempPath, RemotePackage), String> {
    let _operation = AppOperation::start("download_grammar_model");
    wanxiang::verify_disk_space(wanxiang::available_disk_space(root)?, spec.default_size)?;
    let cdn_entry = crate::cdn::grammar_model_entry(spec.id).await;
    let mut package = if let Some(ref entry) = cdn_entry {
        RemotePackage {
            version: if entry.version.trim().is_empty() {
                spec.default_version.into()
            } else {
                entry.version.clone()
            },
            source: spec.release_api.unwrap_or(spec.download_url).into(),
            download_url: spec.download_url.into(),
            download_bytes: reranker_spec(spec.id)
                .map(|model| model.default_size)
                .or_else(|| entry.size.filter(|size| *size > 0 && *size <= wanxiang::MAX_GRAMMAR_BYTES)),
        }
    } else if let Some(api) = spec.release_api {
        let lookup = tokio::select! {
            biased;
            _ = cancel.changed() => return Err(crate::download::DOWNLOAD_CANCELLED.into()),
            result = wanxiang::github_text(api) => result.and_then(|json| release_asset_package(&json, spec)),
        };
        lookup.unwrap_or_else(|error| {
            tracing::warn!(model = spec.id, %error, "Grammar release lookup failed; requiring Content-Length");
            RemotePackage {
                version: spec.default_version.into(),
                source: api.into(),
                download_url: spec.download_url.into(),
                download_bytes: None,
            }
        })
    } else {
        RemotePackage {
            version: spec.default_version.into(),
            source: spec.download_url.into(),
            download_url: spec.download_url.into(),
            download_bytes: reranker_spec(spec.id).map(|model| model.default_size),
        }
    };
    let client = wanxiang::addon_client(Duration::from_secs(24 * 60 * 60), true)?;
    let cdn_url = match cdn_entry {
        Some(entry) => Some(entry.url),
        None => crate::cdn::resolve_mirror(&package.download_url)
            .await
            .map(|mirror| mirror.cdn_url),
    };
    let (path, expected) = if let Some(ref primary_cdn_url) = cdn_url
        && primary_cdn_url != &package.download_url
    {
        match stream_model_from_url(
            core,
            &client,
            primary_cdn_url,
            package.download_bytes,
            root,
            cancel,
        )
        .await
        {
            Ok(done) => done,
            Err(error) if error == crate::download::DOWNLOAD_CANCELLED => return Err(error),
            Err(error) => {
                tracing::warn!(model = spec.id, %error, "CDN grammar model download failed; retrying from upstream");
                stream_model_from_url(
                    core,
                    &client,
                    &package.download_url,
                    package.download_bytes,
                    root,
                    cancel,
                )
                .await?
            }
        }
    } else {
        stream_model_from_url(
            core,
            &client,
            &package.download_url,
            package.download_bytes,
            root,
            cancel,
        )
        .await?
    };
    package.download_bytes = Some(expected);
    Ok((path, package))
}

pub async fn manage_model(
    core: &Arc<Core>,
    model_id: &str,
    installed: bool,
    host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    let spec = downloadable_spec(model_id)
        .ok_or_else(|| CoreError::Other(format!("不支持的语法模型：{model_id}")))?;
    let result: Result<_, String> = async {
        let reranker = reranker_release(spec.id);
        let supported = if reranker.is_some() { keytao_core::ime_lm_available() } else { wanxiang::grammar_supported() };
        if installed && !supported {
            return Err("当前平台未加载语法模型插件".into());
        }
        let root = host.user_root()?;
        if installed {
            crate::deploy::ensure_not_using_libjd(core, &root)
                .map_err(|error| error.to_string())?;
        }
        crate::package_migration::ensure_before_write(core, &root)
            .await
            .map_err(|error| error.to_string())?;
        if spec.id == WANXIANG_HANS_ID {
            wanxiang::migrate_isolated_grammar(core, &root)?;
        }
        let mut cancel = core.download_cancel.subscribe();
        cancel.borrow_and_update();
        core.emit(CoreEvent::InstallProgress(InstallProgress {
            stage: "wanxiang-grammar-download".into(),
            percent: 0,
            message: if installed {
                format!("正在准备{}…", spec.short_name)
            } else {
                format!("正在删除{}…", spec.short_name)
            },
        }));

        if reranker.is_none() {
            migrate_legacy_root_model(&root, spec.file_name, spec.manifest_file);
        }
        let relative_path = store_relative_path(spec.file_name);
        let target_path = wanxiang::safe_target(&root, &relative_path)?;
        if installed {
            let mut receipt = InstallReceipt::new(&root)?;
            let model = if target_path.is_file() {
                let (sha256, size) = wanxiang::fingerprint(&target_path)?;
                if reranker.is_some_and(|release| sha256 != release.sha256 || size != spec.default_size) {
                    return Err("已有水杉模型与发行文件不符，已保留原文件".into());
                }
                wanxiang::verify_download_with_limit(size, Some(size), wanxiang::MAX_GRAMMAR_BYTES)?;
                read_model_manifest(&root, spec)?.unwrap_or(GrammarModel {
                    version: "local".into(),
                    size,
                    sha256,
                })
            } else {
                let (path, package) = download_spec_model(core, &receipt.work, spec, &mut cancel).await?;
                if cancel.has_changed().unwrap_or(false) {
                    return Err(crate::download::DOWNLOAD_CANCELLED.into());
                }
                let (sha256, size) = wanxiang::fingerprint(path.as_ref())?;
                if reranker.is_some_and(|release| sha256 != release.sha256 || size != spec.default_size) {
                    return Err("水杉候选重排模型校验失败".into());
                }
                wanxiang::verify_download_with_limit(
                    size,
                    package.download_bytes,
                    wanxiang::MAX_GRAMMAR_BYTES,
                )?;
                receipt.replace(&relative_path, path.as_ref(), sha256.clone())?;
                GrammarModel {
                    version: package.version,
                    size,
                    sha256,
                }
            };
            write_model_manifest(&root, spec, Some(&model))?;
            receipt.finish()?;
            for pkg in crate::runtime_materialize::installed_packages_using_grammar_model(
                core, &root, spec.id,
            )
            .map_err(|error| error.to_string())?
            {
                core.emit(CoreEvent::InstallProgress(InstallProgress {
                    stage: "wanxiang-grammar-deploy".into(),
                    percent: 95,
                    message: format!("正在部署 {pkg}…"),
                }));
                host.deploy_package(&pkg).await?;
            }
        } else {
            let known_model = read_model_manifest(&root, spec)?;
            let affected = crate::runtime_materialize::installed_packages_using_grammar_model(
                core, &root, spec.id,
            )
            .map_err(|error| error.to_string())?;
            if target_path.is_file() && !known_model.as_ref().is_some_and(|model| {
                wanxiang::fingerprint(&target_path)
                    .is_ok_and(|(sha, size)| sha == model.sha256 && size == model.size)
            }) {
                return Err("语法模型已修改或没有所有权记录，已保留原文件".into());
            }
            if spec.id == WANXIANG_HANS_ID && wanxiang::legacy_grammar_needs_redeploy(core, &root)? {
                host.deploy_package(wanxiang::SCHEMA_ID).await?;
            }
            for pkg in affected {
                core.emit(CoreEvent::InstallProgress(InstallProgress {
                    stage: "wanxiang-grammar-deploy".into(),
                    percent: 95,
                    message: format!("正在重新部署 {pkg}…"),
                }));
                let ids = crate::runtime_materialize::available_schema_ids(core, &root, &pkg).map_err(|e| e.to_string())?;
                let previous = crate::runtime_materialize::choices_for(&root, &pkg, &ids).map_err(|e| e.to_string())?;
                let mut next = previous.clone();
                if reranker.is_some() {
                    next.rerankers.retain(|_, id| id != spec.id);
                } else {
                    next.models.retain(|_, id| id != spec.id);
                }
                deploy_choices(&root, &pkg, &previous, &next, host).await.map_err(|e| e.to_string())?;
            }
            crate::runtime_materialize::forget_uninstalled_model(&root, spec.id).map_err(|e| e.to_string())?;
            if target_path.is_file() {
                fs::remove_file(&target_path)
                    .map_err(|error| format!("删除语法模型失败：{error}"))?;
            }
            write_model_manifest(&root, spec, None)?;
        }

        core.emit(CoreEvent::InstallProgress(InstallProgress {
            stage: "done".into(),
            percent: 100,
            message: if installed {
                format!("{}已安装", spec.short_name)
            } else {
                format!("{}已删除", spec.short_name)
            },
        }));
        status(core, &root).map_err(|error| error.to_string())
    }
    .await;
    result.map_err(CoreError::Other)
}

pub async fn refresh_schema_model_status(
    core: &Core, root: &Path, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    use crate::runtime_materialize as runtime;
    let mut overview = status(core, root)?;
    for key in runtime::pending_model_deployments(root)? {
        let deploy = async {
            if runtime::package_installed(core, root, &key)? {
                let deployed = runtime::choices_for(root, &key, &[])?;
                host.deploy_package(&key).await.map_err(CoreError::Other)?;
                verify_explicit_patches(root, &key, &Default::default(), &deployed).map_err(CoreError::Other)?;
                runtime::finish_model_migration(root, &key, &deployed)?;
            }
            Ok::<(), CoreError>(())
        }.await;
        if let Err(error) = deploy {
            overview.migration_errors.push(format!("{key}：{error}"));
        }
    }
    Ok(overview)
}

fn schema_for_edit(
    core: &Core, root: &Path, key: &str, requested: Option<&str>,
) -> Result<(String, crate::runtime_materialize::ModelChoices), CoreError> {
    use crate::runtime_materialize as runtime;
    if key == crate::addon::EASY_EN_ADDON_ID || !runtime::package_installed(core, root, key)? {
        return Err(CoreError::Other("请选择已安装的独立 Rime 方案".into()));
    }
    let ids = runtime::available_schema_ids(core, root, key)?;
    let id = match requested {
        Some(id) if ids.iter().any(|candidate| candidate == id) => id.to_owned(),
        Some(_) => return Err(CoreError::Other("所选输入方案不在当前方案包中或未启用".into())),
        None => runtime::preferred_schema(root, key, &ids)
            .ok_or_else(|| CoreError::Other("没有可用的输入方案".into()))?,
    };
    Ok((id, runtime::choices_for(root, key, &ids)?))
}

pub async fn set_schema_reranker(
    core: &Core, key: &str, schema_id: &str, enabled: bool, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    set_reranker_model(core, key, Some(schema_id), RERANKER_ID, enabled, host).await
}

pub async fn set_package_reranker(
    core: &Core, key: &str, enabled: bool, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    set_reranker_model(core, key, None, RERANKER_ID, enabled, host).await
}

pub async fn set_reranker_model(
    core: &Core, key: &str, schema_id: Option<&str>, model_id: &str, enabled: bool, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    let spec = reranker_spec(model_id)
        .ok_or_else(|| CoreError::Other(format!("不支持的候选重排模型：{model_id}")))?;
    let root = host.user_root().map_err(CoreError::Other)?;
    crate::deploy::ensure_not_using_libjd(core, &root)?;
    crate::package_migration::ensure_before_write(core, &root).await?;
    let (id, previous) = schema_for_edit(core, &root, key, schema_id)?;
    if enabled && (!keytao_core::ime_lm_available() || model_path(&root, model_id).is_none()) {
        return Err(CoreError::Other(format!("启用前需安装水杉插件和{}", spec.name)));
    }
    let mut next = previous.clone();
    if enabled {
        next.rerankers.insert(id, model_id.into());
    } else if next.rerankers.get(&id).is_some_and(|selected| selected == model_id) {
        next.rerankers.remove(&id);
    }
    deploy_choices(&root, key, &previous, &next, host).await?;
    if enabled && previous != next {
        keytao_core::library_usage::model_enabled(&root, model_id);
    }
    status(core, &root)
}

pub async fn set_schema_model(
    core: &Core, key: &str, schema_id: &str, model_id: Option<&str>, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    set_model(core, key, Some(schema_id), model_id, host).await
}

pub async fn set_schema_model_parameters(
    core: &Core, key: &str, schema_id: &str, model_id: &str, parameters: ModelParameters,
    host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    let spec = downloadable_spec(model_id)
        .ok_or_else(|| CoreError::Other(format!("不支持的语法模型：{model_id}")))?;
    spec.validate_parameters(&parameters)?;
    let root = host.user_root().map_err(CoreError::Other)?;
    crate::deploy::ensure_not_using_libjd(core, &root)?;
    crate::package_migration::ensure_before_write(core, &root).await?;
    let (id, previous) = schema_for_edit(core, &root, key, Some(schema_id))?;
    let mut next = previous.clone();
    let models = next.parameters.entry(id.clone()).or_default();
    if parameters.is_empty() {
        models.remove(model_id);
        if models.is_empty() {
            next.parameters.remove(&id);
        }
    } else {
        models.insert(model_id.into(), parameters);
    }
    deploy_choices(&root, key, &previous, &next, host).await?;
    status(core, &root)
}

pub async fn set_package_model(
    core: &Core, key: &str, model_id: Option<&str>, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    set_model(core, key, None, model_id, host).await
}

async fn set_model(
    core: &Core, key: &str, schema_id: Option<&str>, model_id: Option<&str>, host: &impl SchemeHost,
) -> Result<GrammarModelsOverview, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    crate::deploy::ensure_not_using_libjd(core, &root)?;
    crate::package_migration::ensure_before_write(core, &root).await?;
    let (id, previous) = schema_for_edit(core, &root, key, schema_id)?;
    if key == wanxiang::SCHEMA_ID || (model_id == Some(WANXIANG_HANS_ID) && model_path(&root, WANXIANG_HANS_ID).is_none()) {
        wanxiang::migrate_isolated_grammar(core, &root).map_err(CoreError::Other)?;
    }
    let mut next = previous.clone();
    if model_id == Some(IMPORTED_MODEL_DEFAULT) && crate::scheme::is_local_scheme_key(key) {
        next.models.remove(&id);
    } else if let Some(model) = model_id {
        let spec = find_spec(model).ok_or_else(|| CoreError::Other(format!("不支持的语法模型：{model}")))?;
        if !wanxiang::grammar_supported() { return Err(CoreError::Other("当前平台未加载语法模型插件".into())); }
        if model_path(&root, model).is_none() {
            return Err(CoreError::Other(format!("请先在「语法模型」中下载{}", spec.name)));
        }
        next.models.insert(id, model.into());
    } else if imported_model_defaults(core, key)?.is_some() {
        next.models.insert(id, IMPORTED_MODEL_OFF.into());
    } else {
        next.models.remove(&id);
    }
    if key == wanxiang::SCHEMA_ID && model_id.is_none() && previous == next
        && wanxiang::legacy_grammar_needs_redeploy(core, &root).map_err(CoreError::Other)? {
        host.deploy_package(key).await.map_err(CoreError::Other)?;
    }
    deploy_choices(&root, key, &previous, &next, host).await?;
    if let Some(model) = model_id && find_spec(model).is_some() && previous != next {
        keytao_core::library_usage::model_enabled(&root, model);
    }
    status(core, &root)
}

async fn deploy_choices(
    root: &Path, key: &str, previous: &crate::runtime_materialize::ModelChoices,
    next: &crate::runtime_materialize::ModelChoices, host: &impl SchemeHost,
) -> Result<(), CoreError> {
    use crate::runtime_materialize as runtime;
    runtime::set_choices(root, key, previous, next)?;
    if !runtime::pending_model_deployments(root)?.contains(key) { return Ok(()); }
    if let Err(error) = host.deploy_package(key).await.and_then(|_| verify_explicit_patches(root, key, previous, next)) {
        runtime::set_choices(root, key, next, previous)?;
        host.deploy_package(key).await.map_err(|restore| CoreError::Other(format!("{error}；恢复原部署失败：{restore}")))?;
        runtime::finish_model_migration(root, key, previous)?;
        return Err(CoreError::Other(error));
    }
    runtime::finish_model_migration(root, key, next)?;
    Ok(())
}

fn verify_explicit_patches(
    root: &Path, key: &str,
    previous: &crate::runtime_materialize::ModelChoices,
    next: &crate::runtime_materialize::ModelChoices,
) -> Result<(), String> {
    let runtime = crate::packages::safe_path(root, &format!("runtime/{key}"))?;
    let changed = next.models.keys().chain(next.rerankers.keys()).collect::<std::collections::BTreeSet<_>>();
    for id in changed {
        if previous.models.get(id) == next.models.get(id)
            && previous.rerankers.get(id) == next.rerankers.get(id)
            && previous.parameters.get(id) == next.parameters.get(id) { continue; }
        let read = |relative: &str| -> Result<serde_yaml::Value, String> {
            let path = crate::packages::safe_path(&runtime, relative)?;
            let bytes = fs::read(path).map_err(|error| error.to_string())?;
            crate::upload_bundle::read_rime_yaml(&bytes).map_err(|error| error.to_string())
        };
        if read(&format!("{id}.schema.yaml"))?.get("__patch").is_none() { continue; }
        // An explicit root patch disables Rime's automatic schema.custom dependency.
        let compiled = read(&format!("build/{id}.schema.yaml"))?;
        let linked = compiled["__build_info"]["timestamps"].get(format!("{id}.custom")).is_some();
        let grammar = compiled["grammar"]["language"].as_str().unwrap_or_default();
        let wrong_reranker = next.rerankers.get(id).is_some_and(|model| {
            !reranker_runtime_file(model).is_some_and(|file| compiled_uses_reranker(&compiled, file))
        });
        if !linked || wrong_reranker || next.models.get(id).is_some_and(|model| {
            if model == IMPORTED_MODEL_OFF {
                !grammar.is_empty()
            } else {
                if crate::scheme::is_local_scheme_key(key) { grammar != imported_override_language(model) } else { grammar != model }
            }
        }) {
            return Err(format!("「{id}」的方案补丁未应用模型设置。请在方案根节点的 __patch 末尾加入 {id}.custom:/patch? 后重新部署。"));
        }
    }
    Ok(())
}

fn compiled_uses_reranker(compiled: &serde_yaml::Value, file: &str) -> bool {
    let Some(filters) = compiled["engine"]["filters"].as_sequence() else { return false };
    filters.iter().filter_map(|filter| filter.as_str()).any(|ticket| {
        let (class, namespace) = ticket.split_once('@').unwrap_or((ticket, "filter"));
        class == "ime_lm_filter" && namespace.split('/')
            .try_fold(compiled, |node, key| node.get(key))
            .and_then(|node| node["model"].as_str()) == Some(file)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use keytao_core::RuntimeDirs;

    #[cfg(all(not(target_os = "ios"), any(target_os = "macos", target_os = "linux")))]
    #[tokio::test]
    async fn schema_model_migration_and_switching_compile_each_child_independently() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        use crate::scheme_host::tests::AddonHost;
        use std::sync::atomic::Ordering;

        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let key = "builtin/keytao";
        let a = "keytao";
        let b = "keytao-yjl";
        let shared = crate::deploy::deploy_shared_data_dir(&host.core, root);
        let defaults = shared.join("default.yaml");
        let data = fs::read_to_string(&defaults).unwrap().replace("  - schema: keytao\n", "  - schema: keytao\n  - schema: keytao-yjl\n");
        fs::write(defaults, data).unwrap();
        let grammar = OCTAGRAM_HANS_ID;
        let a_schema = shared.join(format!("{a}.schema.yaml"));
        let base = fs::read_to_string(&a_schema).unwrap().replace("[table_translator]", "[table_translator, table_translator@custom_table]");
        let source = format!("{base}custom_table: {{dictionary: keytao}}\nlayout: {{grammar: {{language: {grammar}, collocation_penalty: -8.75}}}}\ngrammar: {{__include: layout/grammar}}\n");
        fs::write(&a_schema, &source).unwrap();
        fs::write(shared.join(format!("{b}.schema.yaml")), source.replace("schema_id: keytao,", "schema_id: keytao-yjl,")).unwrap();
        let spec = find_spec(grammar).unwrap();
        let weights = root.join(store_relative_path(spec.file_name));
        fs::create_dir_all(weights.parent().unwrap()).unwrap();
        fs::write(&weights, b"fixture weights").unwrap();
        manage_model(&host.core, grammar, true, &host).await.unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
        fs::create_dir_all(&runtime).unwrap();
        fs::write(runtime.join(".keytao-current-schema"), b).unwrap();
        let old = crate::managed_custom::set_patch("", "wanxiang-grammar", Some(&managed_patch_for(grammar, None).unwrap())).unwrap();
        for id in [a, b] {
            fs::write(runtime.join(format!("{id}.custom.yaml")), &old).unwrap();
        }
        fs::write(root.join(RuntimeDirs::SETTINGS_FILE), serde_json::json!({
            "package_grammar_models": {key: grammar}, "unrelated": "keep"
        }).to_string()).unwrap();
        let compiled = |schema: &str| -> serde_yaml::Value {
            serde_yaml::from_slice(&fs::read(runtime.join(format!("build/{schema}.schema.yaml"))).unwrap()).unwrap()
        };
        let score = |value: &serde_yaml::Value| value.as_f64().or_else(|| value.as_str()?.parse().ok());
        host.fail_deploys.store(1, Ordering::SeqCst);
        let pending = refresh_schema_model_status(&host.core, root, &host).await.unwrap();
        assert_eq!(pending.migration_errors.len(), 1);
        let migrated = refresh_schema_model_status(&host.core, root, &host).await.unwrap();
        assert!(migrated.migration_errors.is_empty());
        assert_eq!(migrated.schema_models[key], BTreeMap::from([(b.to_owned(), grammar.into())]));
        assert_eq!(compiled(a)["grammar"]["language"].as_str(), Some(""));
        assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(grammar));
        fs::write(runtime.join(".keytao-current-schema"), a).unwrap();
        assert_eq!(status(&host.core, root).unwrap().schema_models, migrated.schema_models);
        assert!(set_schema_model(&host.core, key, "foreign", Some(grammar), &host).await.is_err());

        let overrides = ModelParameters::from([("collocation_penalty".into(), -27), ("max_homographs".into(), 11)]);
        let deployments = host.deploys.load(Ordering::SeqCst);
        let saved = set_schema_model_parameters(&host.core, key, a, grammar, overrides.clone(), &host).await.unwrap();
        assert_eq!(saved.schema_model_parameters[key][a][grammar], overrides);
        assert_eq!(saved.schema_models, migrated.schema_models);
        assert_eq!(host.deploys.load(Ordering::SeqCst), deployments);
        set_schema_model(&host.core, key, a, Some(grammar), &host).await.unwrap();
        set_schema_model(&host.core, key, a, Some(grammar), &host).await.unwrap();
        assert_eq!(score(&compiled(a)["grammar"]["collocation_penalty"]), Some(-27.0));
        assert_eq!(compiled(a)["translator"]["max_homographs"].as_i64(), Some(11));
        assert_eq!(compiled(a)["custom_table"]["max_homographs"].as_i64(), Some(11));
        assert_eq!(score(&compiled(b)["grammar"]["collocation_penalty"]), Some(-8.75));
        assert_eq!(compiled(b)["translator"]["max_homographs"].as_i64(), Some(7));
        assert!(compiled(b)["custom_table"]["max_homographs"].is_null());
        host.fail_deploys.store(1, Ordering::SeqCst);
        assert!(set_schema_model_parameters(&host.core, key, a, grammar, ModelParameters::new(), &host).await.is_err());
        assert_eq!(status(&host.core, root).unwrap().schema_model_parameters[key][a][grammar], overrides);
        assert_eq!(score(&compiled(a)["grammar"]["collocation_penalty"]), Some(-27.0));
        set_schema_model(&host.core, key, a, None, &host).await.unwrap();
        assert_eq!(score(&compiled(a)["grammar"]["collocation_penalty"]), Some(-8.75));
        set_schema_model(&host.core, key, a, Some(grammar), &host).await.unwrap();
        assert_eq!(score(&compiled(a)["grammar"]["collocation_penalty"]), Some(-27.0));
        let reset = set_schema_model_parameters(&host.core, key, a, grammar, ModelParameters::new(), &host).await.unwrap();
        assert!(reset.schema_model_parameters.is_empty());
        assert_eq!(score(&compiled(a)["grammar"]["collocation_penalty"]), Some(-8.75));
        let usage = serde_json::from_slice::<serde_json::Value>(&fs::read(root.join(".keytao-library-usage.json")).unwrap()).unwrap();
        assert_eq!(usage["models"][grammar], 2);
        assert!(crate::package_orphans::report(&host.core, root).unwrap().files.iter()
            .all(|file| !file.path.starts_with(".keytao-library-usage.")));
        // Simulate a process exit after persisting a user edit but before deploy.
        let before = crate::runtime_materialize::choices_for(root, key, &[]).unwrap();
        let mut after = before.clone();
        after.models.remove(b);
        crate::runtime_materialize::set_choices(root, key, &before, &after).unwrap();
        assert!(crate::runtime_materialize::pending_model_deployments(root).unwrap().contains(key));
        assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(grammar));
        let recovered = refresh_schema_model_status(&host.core, root, &host).await.unwrap();
        assert!(recovered.migration_errors.is_empty());
        assert!(!crate::runtime_materialize::pending_model_deployments(root).unwrap().contains(key));
        assert!(runtime.join(spec.file_name).is_file());
        assert_eq!(compiled(a)["grammar"]["language"].as_str(), Some(grammar));
        assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(""));
        let other = find_spec(WANXIANG_HANS_ID).unwrap();
        fs::write(root.join(store_relative_path(other.file_name)), b"other weights").unwrap();
        manage_model(&host.core, other.id, true, &host).await.unwrap();
        set_schema_model(&host.core, key, b, Some(other.id), &host).await.unwrap();
        manage_model(&host.core, grammar, false, &host).await.unwrap();
        assert_eq!(compiled(a)["grammar"]["language"].as_str(), Some(""));
        assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(other.id));
        assert!(!runtime.join(spec.file_name).exists());
        assert!(runtime.join(other.file_name).is_file());
        assert_eq!(serde_json::from_slice::<serde_json::Value>(&fs::read(root.join(RuntimeDirs::SETTINGS_FILE)).unwrap()).unwrap()["unrelated"], "keep");

        if let Some(weights) = std::env::var_os("KEYTAO_TEST_RERANKER_WEIGHTS") {
            fs::copy(weights, root.join(store_relative_path(RERANKER.file_name))).unwrap();
            manage_model(&host.core, RERANKER_ID, true, &host).await.unwrap();
            let native = fs::read_to_string(&a_schema).unwrap().replace("engine: {translators: [table_translator, table_translator@custom_table]}", "engine: {translators: [script_translator@sentences, table_translator], filters: [ime_lm_filter]}\nsentences: {dictionary: keytao, sentence_cutoff_threshold: 0.23}");
            fs::write(&a_schema, native.replace("filters: [ime_lm_filter]", "filters: [simplifier, uniquifier]")).unwrap();
            fs::write(runtime.join(format!("{a}.custom.yaml")), "patch:\n  engine/filters/@last: reverse_lookup_filter\n").unwrap();
            host.deploy_package(key).await.unwrap();
            let mut expected = compiled(a)["engine"]["filters"].as_sequence().unwrap().clone();
            assert!(expected.iter().any(|filter| filter.as_str() == Some("simplifier")));
            assert!(expected.iter().any(|filter| filter.as_str() == Some("reverse_lookup_filter")));
            set_schema_reranker(&host.core, key, a, true, &host).await.unwrap();
            expected.push(serde_yaml::Value::from("ime_lm_filter@ime_lm_filter"));
            assert_eq!(compiled(a)["engine"]["filters"].as_sequence(), Some(&expected));
            set_schema_reranker(&host.core, key, a, false, &host).await.unwrap();
            fs::write(&a_schema, &native).unwrap();
            // Replace A's native filter list and append the same filter in B's
            // custom patch. Both configurations must yield exactly one filter.
            let replace = "patch:\n  engine/filters: [uniquifier]\n";
            let append = "patch:\n  engine/filters/+: [uniquifier, ime_lm_filter]\n";
            fs::write(runtime.join(format!("{a}.custom.yaml")), replace).unwrap();
            fs::write(runtime.join(format!("{b}.custom.yaml")), append).unwrap();
            let count_filter = |id: &str, name: &str| compiled(id)["engine"]["filters"]
                .as_sequence().unwrap().iter().filter(|filter| filter.as_str() == Some(name)).count();
            // Previous versions linked this basename, which every native ime_lm
            // filter resolves by default. The new deployment retires that link.
            fs::hard_link(root.join(store_relative_path(RERANKER.file_name)), runtime.join(RERANKER.file_name)).unwrap();
            set_schema_reranker(&host.core, key, a, true, &host).await.unwrap();
            assert_eq!(compiled(a)["sentences"]["max_sentences"].as_i64(), Some(9));
            assert_eq!(score(&compiled(a)["sentences"]["sentence_cutoff_threshold"]), Some(0.23));
            let parameters = ModelParameters::from([("max_sentences".into(), 3), ("sentence_cutoff_percent".into(), 44)]);
            set_schema_model_parameters(&host.core, key, a, RERANKER_ID, parameters, &host).await.unwrap();
            assert_eq!(compiled(a)["sentences"]["max_sentences"].as_i64(), Some(3));
            assert_eq!(score(&compiled(a)["sentences"]["sentence_cutoff_threshold"]), Some(0.44));
            assert_eq!(compiled(a)["ime_lm_filter"]["model"].as_str(), Some(RERANKER_RUNTIME_FILE));
            assert_eq!(count_filter(a, "ime_lm_filter@ime_lm_filter"), 1);
            assert_eq!(count_filter(a, "ime_lm_filter"), 0);
            assert_eq!(count_filter(a, "uniquifier"), 1, "{}", fs::read_to_string(runtime.join(format!("{a}.custom.yaml"))).unwrap());
            assert!(compiled(b)["ime_lm_filter"]["model"].is_null());
            assert!(compiled(b)["engine"]["filters"].as_sequence().unwrap().iter().any(|f| f.as_str() == Some("ime_lm_filter")));
            assert!(!runtime.join(RERANKER.file_name).exists());
            assert!(runtime.join(RERANKER_RUNTIME_FILE).exists());
            set_schema_reranker(&host.core, key, b, true, &host).await.unwrap();
            assert_eq!(count_filter(b, "ime_lm_filter@ime_lm_filter"), 1);
            assert_eq!(count_filter(b, "ime_lm_filter"), 0);
            assert_eq!(count_filter(b, "uniquifier"), 1);
            // A package update may now also ship the filter B already appends.
            fs::write(shared.join(format!("{b}.schema.yaml")), native.replace("schema_id: keytao,", "schema_id: keytao-yjl,")).unwrap();
            set_schema_reranker(&host.core, key, a, false, &host).await.unwrap();
            assert!(compiled(a)["sentences"]["max_sentences"].is_null());
            assert_eq!(score(&compiled(a)["sentences"]["sentence_cutoff_threshold"]), Some(0.23));
            assert_eq!(compiled(b)["sentences"]["max_sentences"].as_i64(), Some(9));
            assert_eq!(count_filter(b, "ime_lm_filter@ime_lm_filter"), 1, "{}", serde_yaml::to_string(&compiled(b)["engine"]["filters"]).unwrap());
            assert_eq!(count_filter(b, "ime_lm_filter"), 0);
            assert_eq!(count_filter(b, "uniquifier"), 1);
            assert_eq!(count_filter(a, "ime_lm_filter"), 0);
            assert_eq!(crate::managed_custom::strip(&fs::read_to_string(runtime.join(format!("{a}.custom.yaml"))).unwrap()).unwrap(), replace);
            assert_eq!(compiled(b)["ime_lm_filter"]["model"].as_str(), Some(RERANKER_RUNTIME_FILE));
            assert!(runtime.join(RERANKER_RUNTIME_FILE).exists());
            let alias = "patch:\n  engine/filters: [ime_lm_filter@private_model, uniquifier]\n";
            fs::write(runtime.join(format!("{b}.custom.yaml")), alias).unwrap();
            host.deploy_package(key).await.unwrap();
            assert_eq!(count_filter(b, "ime_lm_filter@private_model"), 1);
            assert_eq!(count_filter(b, "ime_lm_filter@ime_lm_filter"), 0);
            assert_eq!(compiled(b)["private_model"]["model"].as_str(), Some(RERANKER_RUNTIME_FILE));
            let large_file = reranker_runtime_file(RERANKER_25M_ID).unwrap();
            let large_weights = std::env::var_os("KEYTAO_TEST_RERANKER_25M_WEIGHTS");
            if let Some(weights) = &large_weights {
                let large = reranker_spec(RERANKER_25M_ID).unwrap();
                fs::copy(weights, root.join(store_relative_path(large.file_name))).unwrap();
                let installed = manage_model(&host.core, large.id, true, &host).await.unwrap();
                assert!(installed.models.iter().any(|model| model.id == large.id && model.installed));
                let source = shared.join(format!("{b}.schema.yaml"));
                let original = fs::read_to_string(&source).unwrap();
                fs::write(&source, format!("{original}\n__patch: ['{b}.custom:/patch?', {{private_model/model: {RERANKER_RUNTIME_FILE}}}]\n")).unwrap();
                let error = set_reranker_model(&host.core, key, Some(b), large.id, true, &host).await.unwrap_err();
                assert!(error.to_string().contains(&format!("{b}.custom:/patch?")), "{error}");
                assert_eq!(status(&host.core, root).unwrap().reranker_models[key][b], RERANKER_ID);
                assert_eq!(compiled(b)["private_model"]["model"].as_str(), Some(RERANKER_RUNTIME_FILE));
                fs::write(&source, format!("{original}\n__patch: ['{b}.custom:/patch?']\n")).unwrap();
                set_reranker_model(&host.core, key, Some(b), large.id, true, &host).await.unwrap();
                assert_eq!(compiled(b)["private_model"]["model"].as_str(), Some(large_file));
                assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(other.id));
                set_schema_reranker(&host.core, key, b, true, &host).await.unwrap();
                set_reranker_model(&host.core, key, Some(a), large.id, true, &host).await.unwrap();
                let mixed = set_schema_reranker(&host.core, key, a, false, &host).await.unwrap();
                assert_eq!(mixed.reranker_models[key][a], large.id);
                assert_eq!(mixed.reranker_models[key][b], RERANKER_ID);
                assert_eq!(mixed.reranker_schemas[key], [b.to_owned()].into());
                assert_eq!(compiled(a)["ime_lm_filter"]["model"].as_str(), Some(large_file));
                assert_eq!(compiled(b)["private_model"]["model"].as_str(), Some(RERANKER_RUNTIME_FILE));
            }
            manage_model(&host.core, RERANKER_ID, false, &host).await.unwrap();
            assert!(!runtime.join(RERANKER_RUNTIME_FILE).exists());
            assert_eq!(compiled(b)["grammar"]["language"].as_str(), Some(other.id));
            if let Some(weights) = large_weights {
                let remaining = status(&host.core, root).unwrap();
                assert_eq!(remaining.reranker_models[key], BTreeMap::from([(a.into(), RERANKER_25M_ID.into())]));
                assert!(verified_reranker_for(RERANKER_25M_ID, &runtime.join(large_file)));
                assert_eq!(compiled(a)["ime_lm_filter"]["model"].as_str(), Some(large_file));
                manage_model(&host.core, RERANKER_25M_ID, false, &host).await.unwrap();
                assert!(!runtime.join(large_file).exists());
                fs::copy(weights, runtime.join(large_file)).unwrap();
                prune_runtime_link(root, &runtime, reranker_spec(RERANKER_25M_ID).unwrap(), large_file);
                assert!(!runtime.join(large_file).exists());
            }
        }
    }

    #[test]
    fn compiled_reranker_resolves_aliases_and_the_default_filter_namespace() {
        let compiled = serde_yaml::from_str("engine: {filters: [ime_lm_filter@own/model, ime_lm_filter, uniquifier]}\nown: {model: {model: personal.safetensors}}\nfilter: {model: managed.safetensors}\nime_lm_filter: {model: inactive.safetensors}\n").unwrap();
        assert!(compiled_uses_reranker(&compiled, "personal.safetensors"));
        assert!(compiled_uses_reranker(&compiled, "managed.safetensors"));
        assert!(!compiled_uses_reranker(&compiled, "inactive.safetensors"));
    }

    #[test]
    fn reranker_selection_is_independent_and_damaged_weights_are_rejected() {
        use crate::runtime_materialize::{package_grammar_model, reranker_packages, update_package_grammar_model, update_reranker};
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        update_package_grammar_model(root, "local-a", Some(OCTAGRAM_HANS_ID)).unwrap();
        update_reranker(root, "local-a", true).unwrap();
        update_reranker(root, "local-b", true).unwrap();
        update_reranker(root, "local-a", false).unwrap();
        assert_eq!(package_grammar_model(root, "local-a").unwrap().as_deref(), Some(OCTAGRAM_HANS_ID));
        assert_eq!(reranker_packages(root).unwrap(), ["local-b".to_string()].into());
        for release in RERANKERS {
            let spec = &release.spec;
            assert!(managed_patch_for(spec.id, None).is_none());
            assert!(spec.validate_parameters(&ModelParameters::from([("max_sentences".into(), 7)])).is_ok());
            let path = root.join(store_relative_path(spec.file_name));
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::File::create(&path).unwrap().set_len(spec.default_size).unwrap();
            assert!(model_path(root, spec.id).is_none());
            let private = root.join(release.runtime_file);
            fs::write(&private, b"personal weights").unwrap();
            let (sha256, size) = wanxiang::fingerprint(&private).unwrap();
            write_model_manifest(root, spec, Some(&GrammarModel { version: "old".into(), sha256, size })).unwrap();
            prune_runtime_link(root, root, spec, release.runtime_file);
            assert_eq!(fs::read(&private).unwrap(), b"personal weights");
        }
    }

    #[tokio::test]
    #[cfg(target_os = "macos")]
    #[ignore = "Requires a bundled ime_lm plugin and the official model release"]
    async fn reranker_release_download_enable_disable_and_uninstall() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        use crate::scheme_host::tests::AddonHost;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let key = "builtin/keytao";
        let runtime = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
        fs::create_dir_all(&runtime).unwrap();
        let contains_filter = || fs::read_dir(&runtime).unwrap().filter_map(Result::ok)
            .any(|entry| entry.file_name().to_string_lossy().ends_with(".custom.yaml")
                && fs::read_to_string(entry.path()).unwrap().contains("ime_lm_filter"));
        let overview = manage_model(&host.core, RERANKER_ID, true, &host).await.unwrap();
        assert!(overview.models.iter().any(|m| m.id == RERANKER_ID && m.installed));
        assert!(!runtime.join(RERANKER_RUNTIME_FILE).exists());
        assert!(!contains_filter());
        let gram = find_spec(OCTAGRAM_HANS_ID).unwrap();
        fs::write(root.join(store_relative_path(gram.file_name)), b"fixture").unwrap();
        crate::runtime_materialize::update_package_grammar_model(root, key, Some(gram.id)).unwrap();
        set_package_reranker(&host.core, key, true, &host).await.unwrap();
        assert!(verified_reranker_for(RERANKER_ID, &runtime.join(RERANKER_RUNTIME_FILE)));
        assert!(contains_filter());
        let compiled = || -> serde_yaml::Value {
            serde_yaml::from_slice(&fs::read(runtime.join("build/keytao.schema.yaml")).unwrap()).unwrap()
        };
        let enabled = compiled();
        assert_eq!(enabled["grammar"]["language"].as_str(), Some(gram.id));
        assert_eq!(enabled["ime_lm_filter"]["model"].as_str(), Some(RERANKER_RUNTIME_FILE));
        assert!(enabled["engine"]["filters"].as_sequence().unwrap()
            .iter().any(|filter| filter.as_str() == Some("ime_lm_filter@ime_lm_filter")));
        set_package_reranker(&host.core, key, false, &host).await.unwrap();
        assert!(!runtime.join(RERANKER_RUNTIME_FILE).exists());
        assert!(!contains_filter());
        let disabled = compiled();
        assert_eq!(disabled["grammar"]["language"].as_str(), Some(gram.id));
        assert!(!disabled["engine"]["filters"].as_sequence().unwrap()
            .iter().any(|filter| filter.as_str().is_some_and(|name| name.starts_with("ime_lm_filter"))));
        assert!(model_path(root, RERANKER_ID).is_some());
        manage_model(&host.core, RERANKER_ID, false, &host).await.unwrap();
        assert!(model_path(root, RERANKER_ID).is_none());

        let release = reranker_release(RERANKER_25M_ID).unwrap();
        let stored = root.join(store_relative_path(release.spec.file_name));
        assert!(!stored.exists());
        let downloaded = manage_model(&host.core, RERANKER_25M_ID, true, &host).await.unwrap();
        let item = downloaded.models.iter().find(|item| item.id == RERANKER_25M_ID).unwrap();
        assert!(item.installed);
        assert_eq!(item.size, 25_480_184);
        assert_eq!(wanxiang::fingerprint(&stored).unwrap(), (release.sha256.into(), item.size));
        assert!(!runtime.join(release.runtime_file).exists());
        let removed = manage_model(&host.core, RERANKER_25M_ID, false, &host).await.unwrap();
        assert!(removed.models.iter().any(|item| item.id == RERANKER_25M_ID && !item.installed));
        assert!(!stored.exists());
        assert!(!root.join(release.spec.manifest_file).exists());
    }

    #[test]
    fn catalog_contains_four_models_with_distinct_ids_and_patches() {
        assert_eq!(CATALOG.len(), 4);
        for spec in CATALOG {
            assert!(find_spec(spec.id).is_some());
            let patch = managed_patch_for(spec.id, None).unwrap();
            assert!(patch.contains(&format!("grammar/language: {}", spec.id)));
            assert!(!spec.description.is_empty());
        }
        assert!(
            managed_patch_for(WANXIANG_HANS_ID, None)
                .unwrap()
                .contains("collocation_penalty: -14")
        );
        assert!(
            !managed_patch_for(OCTAGRAM_HANS_ID, None)
                .unwrap()
                .contains("collocation_penalty:")
        );
    }

    #[tokio::test]
    #[cfg(not(target_os = "ios"))]
    async fn switching_between_multiple_grammar_models_updates_runtime_cleanly() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        use crate::scheme_host::tests::AddonHost;
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "builtin/keytao").unwrap();
        fs::create_dir_all(&runtime).unwrap();

        for id in [WANXIANG_HANS_ID, OCTAGRAM_HANS_ID] {
            let spec = find_spec(id).unwrap();
            let path = root.join(store_relative_path(spec.file_name));
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, format!("fixture-{id}")).unwrap();
            let (sha256, size) = wanxiang::fingerprint(&path).unwrap();
            write_model_manifest(
                root,
                spec,
                Some(&GrammarModel {
                    version: spec.default_version.into(),
                    size,
                    sha256,
                }),
            )
            .unwrap();
        }
        // Downloaded models live under models/, never directly in the Rime root.
        assert!(!root.join("wanxiang-lts-zh-hans.gram").exists());
        assert!(!root.join("zh-hans-t-essay-bgw.gram").exists());
        // Before enabling on builtin/keytao, neither model is linked into its runtime.
        assert!(!runtime.join("wanxiang-lts-zh-hans.gram").exists());
        assert!(!runtime.join("zh-hans-t-essay-bgw.gram").exists());

        let overview = set_package_model(&host.core, "builtin/keytao", Some(OCTAGRAM_HANS_ID), &host)
            .await
            .unwrap();
        assert_eq!(
            overview.package_models.get("builtin/keytao").map(String::as_str),
            Some(OCTAGRAM_HANS_ID)
        );
        assert!(runtime.join("zh-hans-t-essay-bgw.gram").is_file());
        assert!(!runtime.join("wanxiang-lts-zh-hans.gram").exists());

        // Switching to Wanxiang Hans removes the old linked .gram and links the new one.
        let overview = set_package_model(&host.core, "builtin/keytao", Some(WANXIANG_HANS_ID), &host)
            .await
            .unwrap();
        assert_eq!(
            overview.package_models.get("builtin/keytao").map(String::as_str),
            Some(WANXIANG_HANS_ID)
        );
        assert!(runtime.join("wanxiang-lts-zh-hans.gram").is_file());
        assert!(!runtime.join("zh-hans-t-essay-bgw.gram").exists());

        // Disabling removes the linked .gram cleanly.
        let overview = set_package_model(&host.core, "builtin/keytao", None, &host)
            .await
            .unwrap();
        assert!(!overview.package_models.contains_key("builtin/keytao"));
        assert!(!runtime.join("wanxiang-lts-zh-hans.gram").exists());
        // Model remains stored under models/ and is never placed at root/.
        assert!(root.join(store_relative_path("wanxiang-lts-zh-hans.gram")).is_file());
        assert!(!root.join("wanxiang-lts-zh-hans.gram").exists());
    }

    #[test]
    #[cfg(not(target_os = "ios"))]
    fn legacy_root_migration_preserves_a_user_replacement() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let spec = find_spec(OCTAGRAM_HANS_ID).unwrap();
        let legacy = root.join(spec.file_name);
        fs::write(&legacy, b"old managed model").unwrap();
        let (sha256, size) = wanxiang::fingerprint(&legacy).unwrap();
        write_model_manifest(root, spec, Some(&GrammarModel { version: "fixture".into(), sha256, size })).unwrap();
        fs::write(&legacy, b"personal model").unwrap();
        migrate_legacy_root_model(root, spec.file_name, spec.manifest_file);
        assert_eq!(fs::read(legacy).unwrap(), b"personal model");
        assert!(!root.join(store_relative_path(spec.file_name)).exists());
    }

    #[tokio::test]
    #[cfg(not(target_os = "ios"))]
    async fn failed_uninstall_keeps_selected_package_and_shared_model_for_retry() {
        let _serial = crate::wanxiang::TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        use crate::scheme_host::tests::AddonHost;
        use std::sync::atomic::Ordering;
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let key = "builtin/keytao";
        let runtime = RuntimeDirs::isolated_user_data_dir(root, key).unwrap();
        fs::create_dir_all(&runtime).unwrap();
        let spec = find_spec(OCTAGRAM_HANS_ID).unwrap();
        let shared = root.join(store_relative_path(spec.file_name));
        fs::create_dir_all(shared.parent().unwrap()).unwrap();
        fs::write(&shared, b"installed fixture").unwrap();
        manage_model(&host.core, spec.id, true, &host).await.unwrap();
        set_package_model(&host.core, key, Some(spec.id), &host).await.unwrap();
        host.fail_deploys.store(1, Ordering::SeqCst);
        assert!(manage_model(&host.core, spec.id, false, &host).await.is_err());
        assert!(!crate::runtime_materialize::pending_model_deployments(root).unwrap().contains(key));
        assert!(read_model_manifest(root, spec).unwrap().is_some());
        assert!(shared.is_file() && runtime.join(spec.file_name).is_file());
        assert_eq!(crate::runtime_materialize::package_grammar_model(root, key).unwrap().as_deref(), Some(spec.id));
        let overview = manage_model(&host.core, spec.id, false, &host).await.unwrap();
        assert!(!overview.package_models.contains_key(key));
        assert!(!shared.exists() && !runtime.join(spec.file_name).exists());
    }

    #[test]
    #[cfg(not(target_os = "ios"))]
    fn unselected_package_never_auto_links_models_from_store() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let bundled = root.join("bundled");
        fs::create_dir_all(&bundled).unwrap();
        let model = root.join(store_relative_path("zh-hans-t-essay-bgw.gram"));
        fs::create_dir_all(model.parent().unwrap()).unwrap();
        fs::write(&model, b"fixture-bgw").unwrap();

        let runtime = RuntimeDirs::isolated_user_data_dir(root, "local-demo").unwrap();
        let mut sources = BTreeMap::new();
        sources.insert(
            "demo.schema.yaml".to_owned(),
            b"schema:\n  schema_id: demo\ngrammar:\n  language: zh-hans-t-essay-bgw\n".to_vec(),
        );
        sources.insert(
            "default.custom.yaml".to_owned(),
            b"patch:\n  schema_list:\n    - schema: demo\n".to_vec(),
        );
        crate::runtime_materialize::prepare_runtime_for_test(
            root,
            &bundled,
            "local-demo",
            sources,
            None,
            None,
        )
        .unwrap();
        // Because package_grammar_models has no entry for local-demo, the model must not be linked.
        assert!(!runtime.join("zh-hans-t-essay-bgw.gram").exists());
        assert!(!root.join("zh-hans-t-essay-bgw.gram").exists());
    }
}
