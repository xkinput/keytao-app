use crate::account::{API_BASE, ApiClient, account_id, same_account};
use crate::http_client::{ClientProfile, cached_client};
use crate::{Core, CoreError, CoreEvent, events::CloudTransferProgress};
use keytao_core::runtime_log::AppOperation;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::path::Path;
use std::time::Duration;

pub(crate) const PACKAGES_PATH: &str = concat!("/api/user/scheme", "-packages");
const MAX_PACKAGE_SIZE: u64 = 30 * 1024 * 1024;
pub(crate) const MAX_SERVER_NAME_UTF16: usize = 100;

/// Truncate `value` so its UTF-16 length (matching JS `string.length`) is at most `max_units`.
pub(crate) fn truncate_utf16(value: &str, max_units: usize, fallback: &str) -> String {
    let take = |s: &str| {
        let (mut out, mut units) = (String::new(), 0usize);
        for ch in s.chars() {
            let len = ch.len_utf16();
            if units + len > max_units {
                break;
            }
            out.push(ch);
            units += len;
        }
        out
    };
    let trimmed = take(value.trim());
    let trimmed = trimmed.trim();
    if trimmed.is_empty() {
        take(fallback)
    } else {
        trimmed.to_owned()
    }
}

pub(crate) enum PackageApiReply {
    Ok(Value),
    LimitReached { kind: String, limit: Option<u64> },
    Conflict,
}

/// Decode a JSON reply from `/api/user/scheme-packages` or `/complete`, sharing
/// 401/503/409/403-cloud_limit error handling across schemes, themes, and keyboards.
pub(crate) async fn decode_package_api_response(
    resp: reqwest::Response,
    unavailable_msg: &str,
    fallback_msg: &str,
) -> Result<PackageApiReply, CoreError> {
    let status = resp.status();
    if status == reqwest::StatusCode::UNAUTHORIZED {
        return Err(CoreError::Permission(
            crate::scheme::api_error_message(resp, "请先登录 KeyTao 账号").await,
        ));
    }
    if status == reqwest::StatusCode::SERVICE_UNAVAILABLE {
        return Err(CoreError::Other(unavailable_msg.into()));
    }
    if status == reqwest::StatusCode::CONFLICT {
        return Ok(PackageApiReply::Conflict);
    }
    let text = resp
        .text()
        .await
        .map_err(|e| CoreError::Other(format!("解析响应失败: {e}")))?;
    let value: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
    if !status.is_success() {
        if status == reqwest::StatusCode::FORBIDDEN && value["code"].as_str() == Some("cloud_limit")
        {
            return Ok(PackageApiReply::LimitReached {
                kind: value["kind"].as_str().unwrap_or("scheme").to_owned(),
                limit: value["limit"].as_u64(),
            });
        }
        let message = value["error"]
            .as_str()
            .filter(|m| !m.trim().is_empty())
            .unwrap_or(fallback_msg);
        return Err(CoreError::Other(format!(
            "HTTP {}: {message}",
            status.as_u16()
        )));
    }
    if text.trim().is_empty() {
        return Ok(PackageApiReply::Ok(Value::Null));
    }
    let parsed: Value =
        serde_json::from_str(&text).map_err(|e| CoreError::Other(format!("解析响应失败: {e}")))?;
    Ok(PackageApiReply::Ok(parsed))
}

pub(crate) fn format_cloud_limit_error(kind: &str, limit: Option<u64>) -> String {
    let label = match kind {
        "theme" => "云端主题",
        "keyboard" => "云端键盘",
        _ => "云端方案",
    };
    match limit.filter(|limit| *limit > 0) {
        Some(limit) => format!("{label}已存满（{limit} 个）"),
        None => format!("{label}已存满"),
    }
}

fn cloud_error(error: CoreError) -> CoreError {
    if error.to_string().starts_with("HTTP 503:") {
        CoreError::Other("云端方案暂不可用".into())
    } else {
        error
    }
}

fn ensure_account(core: &Core, expected: Option<i64>) -> Result<(), CoreError> {
    if same_account(&core.state(), expected) {
        Ok(())
    } else {
        Err(CoreError::Permission("登录状态已更改，请重新登录".into()))
    }
}

fn record_reference(
    core: &Core,
    expected: Option<i64>,
    scheme_key: &str,
    id: &str,
    stored_sha256: &str,
    from_sync: bool,
) -> Result<(), CoreError> {
    if !crate::package_store::PackageStore::new(core)
        .read_files(scheme_key)?
        .1
        .zip_sha256
        .eq_ignore_ascii_case(stored_sha256)
    {
        return Err(CoreError::Other("本地方案包已更新，请重试".into()));
    }
    let mut was_recorded = false;
    core.update_state_with_post(
        |state| {
            if same_account(state, expected) {
                state.scheme_cloud_ids.insert(scheme_key.into(), id.into());
                true
            } else {
                false
            }
        },
        |_before, next, recorded| {
            was_recorded = recorded;
            if from_sync && recorded && next.last_local_profile.is_some() {
                let raw_local =
                    crate::scheme_sync::export_raw_local_profile_from_state(core, next)?;
                crate::profile_parts::put_part_in_base(
                    &mut next.last_local_profile,
                    &raw_local,
                    &format!("package:{scheme_key}"),
                );
            }
            Ok(())
        },
    )?;
    if was_recorded {
        Ok(())
    } else {
        Err(CoreError::Permission("登录状态已更改，请重新登录".into()))
    }
}

#[cfg(test)]
#[path = "cloud_package_tests.rs"]
mod tests;

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CloudPackage {
    #[serde(deserialize_with = "deserialize_id")]
    pub id: String,
    pub scheme_key: String,
    pub name: String,
    pub version: Option<String>,
    pub size: u64,
    pub sha256: String,
    pub create_at: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub files: Vec<String>,
    #[serde(default)]
    pub total_size: u64,
    #[serde(default)]
    pub validation: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct UploadPreviewFile {
    pub name: String,
    pub size: u64,
}

#[derive(Serialize)]
pub struct UploadPreview {
    pub files: Vec<UploadPreviewFile>,
    pub total_size: u64,
    pub archive_size: u64,
    pub sha256: String,
    pub validation: String,
}

struct PreparedUpload {
    bundle: crate::upload_bundle::UploadBundle,
    meta: crate::packages::PackageMeta,
    ids: Vec<String>,
    shared: Option<std::path::PathBuf>,
}

fn eligible(core: &Core, scheme_key: &str, root: &Path) -> Result<(), CoreError> {
    let name = crate::runtime_materialize::package_name(core, scheme_key);
    if !keytao_core::RuntimeDirs::needs_migration(root) {
        let shared = crate::deploy::deploy_shared_data_dir(core, root);
        let ready = keytao_core::RuntimeDirs::for_package(root, &shared, scheme_key)
            .is_some_and(|dirs| keytao_core::package_build_ready(root, &dirs));
        return if ready {
            Ok(())
        } else {
            Err(CoreError::Other(format!("方案 {name} 没有本地部署成功记录")))
        };
    }
    let state = core.state();
    let activated = crate::package_activation::read_package(core, root, scheme_key)?.is_some();
    if !activated && state.active_scheme.as_deref() != Some(scheme_key) {
        return Err(CoreError::Other(format!(
            "方案 {name} 不是当前使用中的方案"
        )));
    }
    let Some(last) = state.last_deploy.as_ref() else {
        return Err(CoreError::Other(format!(
            "方案 {name} 没有本地部署成功记录"
        )));
    };
    if !last.success {
        return Err(CoreError::Other(format!(
            "方案 {name} 的最后一次本地部署未成功"
        )));
    }
    if !activated && last.scheme_key.as_deref() != Some(scheme_key) {
        return Err(CoreError::Other(format!(
            "方案 {name} 的最近部署记录属于其他方案"
        )));
    }
    let root = root.canonicalize().map_err(|e| {
        CoreError::Other(format!(
            "方案 {name}：Rime 目录 {}: {e}",
            root.display()
        ))
    })?;
    if root != last.root {
        return Err(CoreError::Other(format!(
            "方案 {name} 的最近部署记录不属于 Rime 目录 {}",
            root.display()
        )));
    }
    Ok(())
}

fn package_schema_ids(
    files: &[(String, Vec<u8>)],
    meta: &crate::packages::PackageMeta,
) -> Result<Vec<String>, CoreError> {
    let defaults = crate::package_schemas::default_schemas(files)?;
    if !defaults.is_empty() { return Ok(defaults); }
    let mut fallback = std::collections::BTreeSet::new();
    for name in meta.manifest.keys() {
        if !name.contains('/') {
            if let Some(id) = name.strip_suffix(".schema.yaml") {
                fallback.insert(id.to_owned());
            }
        }
    }
    for (name, bytes) in files {
        if matches!(name.as_str(), "default.custom.yaml" | "default-custom.yaml") {
            let text =
                std::str::from_utf8(bytes).map_err(|error| CoreError::Other(error.to_string()))?;
            let ids = keytao_core::parse_schema_list(text);
            if !ids.is_empty() {
                return Ok(ids);
            }
        }
        if !name.contains('/') {
            if let Some(id) = name.strip_suffix(".schema.yaml") {
                fallback.insert(id.to_owned());
            }
        }
    }
    Ok(fallback.into_iter().collect())
}

fn prepare_with_smoke(
    core: &Core,
    scheme_key: &str,
    root: &Path,
    shared: Option<&Path>,
    mut smoke: impl FnMut(&Path, &str, u32) -> Result<(), String>,
) -> Result<PreparedUpload, CoreError> {
    eligible(core, scheme_key, root)?;
    let (mut stored, meta) = crate::package_store::PackageStore::new(core).read_files(scheme_key)?;
    crate::package_schemas::filter_files(scheme_key, &mut stored,
        crate::package_schemas::read_selection(&crate::package_schemas::metadata_path(core, scheme_key)?)?.as_deref())?;
    let ids = package_schema_ids(&stored, &meta)?;
    // Android validates Kotlin's deploy result and artifacts, without in-process Rime.
    let smoke = if cfg!(target_os = "android") { None } else { Some(&mut smoke as _) };
    let bundle = crate::upload_bundle::verified_package(root, shared, scheme_key, &ids, smoke)?;
    if bundle.bytes.len() as u64 > MAX_PACKAGE_SIZE {
        return Err(CoreError::Other("方案包不能超过 30 MiB".into()));
    }
    Ok(PreparedUpload {
        bundle,
        meta,
        ids,
        shared: shared.map(Path::to_path_buf),
    })
}

fn validation() -> String {
    if cfg!(target_os = "android") {
        // Android's Rime runtime lives in Kotlin/JNI, outside this core process.
        "Android：已验证部署结果和构建产物，未执行进程内冒烟检查".into()
    } else {
        "已验证部署结果、构建产物和逐 schema 输入冒烟检查".into()
    }
}

#[cfg(any(target_os = "android", test))]
fn prepare_android(
    core: &Core,
    scheme_key: &str,
    root: &Path,
) -> Result<PreparedUpload, CoreError> {
    prepare_with_smoke(
        core,
        scheme_key,
        root,
        Some(&root.join("rime-data")),
        |_, _, _| Ok(()),
    )
}

fn prepare(core: &Core, scheme_key: &str, root: &Path) -> Result<PreparedUpload, CoreError> {
    #[cfg(target_os = "android")]
    return prepare_android(core, scheme_key, root);
    #[cfg(not(target_os = "android"))]
    {
        #[cfg(target_os = "ios")]
        let shared = crate::deploy::ios_app_shared_data_dir(core, root)
            .unwrap_or_else(keytao_core::default_shared_data_dir);
        #[cfg(not(target_os = "ios"))]
        let shared = crate::ime_status::app_shared_data_dir(core);
        let shared_root = (!shared.is_empty()).then(|| Path::new(&shared));
        prepare_with_smoke(core, scheme_key, root, shared_root, |source, id, key| {
            let runtime = keytao_core::ImeRuntime::with_dirs(source, &shared);
            let result = (|| {
                runtime.init_without_deploy()?;
                let session = runtime.create_session()?;
                session.select_schema(id)?;
                session.set_ascii_mode(false).ok_or("Rime session is unavailable")?;
                session.process_key_result(key, 0).ok_or("Rime key processing failed")?;
                Ok(())
            })();
            let shutdown = if source != root { runtime.shutdown() } else { Ok(()) };
            match (result, shutdown) {
                (Err(error), Err(shutdown)) => Err(format!("{error}; runtime shutdown failed: {shutdown}")),
                (result, Ok(())) => result,
                (Ok(()), Err(error)) => Err(error),
            }
        })
    }
}

pub fn preview(core: &Core, scheme_key: &str, root: &Path) -> Result<UploadPreview, CoreError> {
    let prepared = prepare(core, scheme_key, root)?;
    Ok(UploadPreview {
        archive_size: prepared.bundle.bytes.len() as u64,
        files: prepared
            .bundle
            .file_entries
            .into_iter()
            .map(|entry| UploadPreviewFile {
                name: entry.name,
                size: entry.size,
            })
            .collect(),
        total_size: prepared.bundle.total_size,
        sha256: prepared.bundle.sha256,
        validation: validation(),
    })
}

pub(crate) fn deserialize_id<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<String, D::Error> {
    let value = Value::deserialize(deserializer)?;
    let id = match value {
        Value::String(id) => id,
        Value::Number(id) => id.to_string(),
        _ => return Err(serde::de::Error::custom("Invalid package id")),
    };
    valid_id(&id).map_err(serde::de::Error::custom)?;
    Ok(id)
}

pub(crate) fn valid_id(id: &str) -> Result<(), String> {
    if !id.is_empty()
        && id.bytes().all(|byte| byte.is_ascii_digit())
        && id.parse::<i32>().is_ok_and(|id| id > 0)
    {
        Ok(())
    } else {
        Err("云端方案编号无效".into())
    }
}

pub async fn list(core: &Core) -> Result<Vec<CloudPackage>, CoreError> {
    list_at(core, API_BASE).await
}

pub(crate) async fn list_at(core: &Core, api_base: &str) -> Result<Vec<CloudPackage>, CoreError> {
    let value = ApiClient::new(core, api_base)
        .request(reqwest::Method::GET, PACKAGES_PATH, None)
        .await
        .map_err(cloud_error)?;
    let packages: Vec<CloudPackage> = serde_json::from_value(value["packages"].clone())?;
    for package in &packages {
        if package.size == 0
            || package.size > MAX_PACKAGE_SIZE
            || package.sha256.len() != 64
            || !package.sha256.bytes().all(|byte| byte.is_ascii_hexdigit())
        {
            return Err(CoreError::Other("云端方案信息无效".into()));
        }
    }
    Ok(packages)
}

pub async fn upload(
    core: &Core,
    scheme_key: &str,
    root: &Path,
    expected_sha256: Option<&str>,
) -> Result<CloudPackage, CoreError> {
    let prepared = prepare(core, scheme_key, root)?;
    if expected_sha256.is_some_and(|expected| expected != prepared.bundle.sha256) {
        let name = crate::runtime_materialize::package_name(core, scheme_key);
        return Err(CoreError::Other(format!(
            "方案 {name} 的依赖文件已更改，请重新确认上传清单"
        )));
    }
    upload_prepared_at(core, scheme_key, root, prepared, API_BASE).await
}

#[cfg(test)]
pub(crate) async fn upload_at(
    core: &Core,
    scheme_key: &str,
    root: &Path,
    api_base: &str,
) -> Result<CloudPackage, CoreError> {
    let prepared = prepare_with_smoke(core, scheme_key, root, None, |_, _, _| Ok(()))?;
    upload_prepared_at(core, scheme_key, root, prepared, api_base).await
}

async fn upload_prepared_at(
    core: &Core,
    scheme_key: &str,
    root: &Path,
    prepared: PreparedUpload,
    api_base: &str,
) -> Result<CloudPackage, CoreError> {
    let account = account_id(core);
    let PreparedUpload {
        bundle,
        meta,
        ids,
        shared,
    } = prepared;
    let crate::upload_bundle::UploadBundle {
        bytes,
        files,
        total_size,
        sha256,
        ..
    } = bundle;
    let archive_size = bytes.len() as u64;
    let mut progress = CloudTransferProgress {
        direction: "upload".into(),
        scheme_key: scheme_key.into(),
        bytes_transferred: 0,
        total_bytes: archive_size,
    };
    core.emit(CoreEvent::CloudTransferProgress(progress.clone()));
    let current = || -> Result<(), CoreError> {
        eligible(core, scheme_key, root)?;
        if crate::upload_bundle::verified_package(root, shared.as_deref(), scheme_key, &ids, None)?
            .sha256 != sha256
        {
            let name = crate::runtime_materialize::package_name(core, scheme_key);
            return Err(CoreError::Other(format!(
                "方案 {name} 的依赖文件已更改，请重新确认上传清单"
            )));
        }
        Ok(())
    };
    if let Some(mut package) = list_at(core, api_base)
        .await?
        .into_iter()
        .find(|package| package.sha256.eq_ignore_ascii_case(&sha256))
    {
        ensure_account(core, account)?;
        current()?;
        if package.size != archive_size {
            return Err(CoreError::Other(format!(
                "云端方案 {} 的大小与本地 zip 不符",
                package.id
            )));
        }
        if package.scheme_key == scheme_key {
            record_reference(core, account, scheme_key, &package.id, &meta.zip_sha256, false)?;
        }
        package.files = files;
        package.total_size = total_size;
        package.validation = validation();
        progress.bytes_transferred = archive_size;
        core.emit(CoreEvent::CloudTransferProgress(progress));
        return Ok(package);
    }
    ensure_account(core, account)?;
    current()?;
    let mut body = json!({"schemeKey": scheme_key,
        "name": truncate_utf16(meta.display_name.as_deref().unwrap_or(scheme_key), MAX_SERVER_NAME_UTF16, scheme_key),
        "size": bytes.len(), "sha256": sha256});
    if let Some(version) = &meta.version {
        body["version"] = json!(version);
    }
    let api = ApiClient::new(core, api_base);
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Ticket {
        #[serde(deserialize_with = "deserialize_id")]
        id: String,
        upload_url: String,
        headers: std::collections::BTreeMap<String, String>,
    }
    let ticket_response = api
        .send_raw(reqwest::Method::POST, PACKAGES_PATH, Some(&body))
        .await
        .map_err(cloud_error)?;
    let ticket_value =
        match decode_package_api_response(ticket_response, "云端方案暂不可用", "请求失败").await?
        {
            PackageApiReply::Ok(value) => value,
            PackageApiReply::LimitReached { kind, limit } => {
                return Err(CoreError::Other(format_cloud_limit_error(&kind, limit)));
            }
            PackageApiReply::Conflict => {
                return Err(CoreError::Other("HTTP 409: 云端已有更新版本".into()));
            }
        };
    let ticket: Ticket = serde_json::from_value(ticket_value)?;
    ensure_account(core, account)?;
    current()?;
    let client = storage_client()?;
    let mut request = client
        .put(storage_url(&ticket.upload_url)?)
        .timeout(Duration::from_secs(120));
    for (name, value) in ticket.headers {
        if name.eq_ignore_ascii_case(reqwest::header::CONTENT_LENGTH.as_str()) {
            continue;
        }
        request = request.header(name, value);
    }
    let sink = core.sink.clone();
    let stream = futures_util::stream::unfold(
        (bytes, 0, progress),
        move |(bytes, offset, mut progress)| {
            let sink = sink.clone();
            async move {
                if offset == bytes.len() {
                    return None;
                }
                let end = (offset + 64 * 1024).min(bytes.len());
                let chunk = bytes[offset..end].to_vec();
                progress.bytes_transferred = end as u64;
                sink.emit(CoreEvent::CloudTransferProgress(progress.clone()));
                Some((Ok::<_, std::io::Error>(chunk), (bytes, end, progress)))
            }
        },
    );
    let response = request
        .header(reqwest::header::CONTENT_LENGTH, archive_size)
        .body(reqwest::Body::wrap_stream(stream))
        .send()
        .await
        .map_err(|error| CoreError::Network(error.without_url().to_string()))?;
    if !response.status().is_success() {
        return Err(CoreError::Other(format!(
            "方案包上传失败: HTTP {}",
            response.status().as_u16()
        )));
    }
    let complete_resp = api
        .send_raw(
            reqwest::Method::POST,
            &format!("{PACKAGES_PATH}/{}/complete", ticket.id),
            None,
        )
        .await
        .map_err(cloud_error)?;
    match decode_package_api_response(complete_resp, "云端方案暂不可用", "完成上传失败").await?
    {
        PackageApiReply::Ok(_) => {}
        PackageApiReply::LimitReached { kind, limit } => {
            return Err(CoreError::Other(format_cloud_limit_error(&kind, limit)));
        }
        PackageApiReply::Conflict => {
            return Err(CoreError::Other("HTTP 409: 云端已有更新版本".into()));
        }
    }
    let mut package = list_at(core, api_base)
        .await?
        .into_iter()
        .find(|package| package.id == ticket.id)
        .ok_or_else(|| CoreError::Other("上传完成后未找到云端方案".into()))?;
    if !package.sha256.eq_ignore_ascii_case(&sha256)
        || package.scheme_key != scheme_key
        || package.size != archive_size
    {
        return Err(CoreError::Other(format!(
            "云端方案 {} 的标识、大小或 SHA-256 与上传内容不符",
            package.id
        )));
    }
    current()?;
    record_reference(core, account, scheme_key, &package.id, &meta.zip_sha256, false)?;
    package.files = files;
    package.total_size = total_size;
    package.validation = validation();
    Ok(package)
}

pub(crate) fn storage_client() -> Result<reqwest::Client, CoreError> {
    cached_client(ClientProfile::CloudStorage, || {
        reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(8))
    })
    .map_err(CoreError::Other)
}

pub(crate) fn storage_url(value: &str) -> Result<reqwest::Url, CoreError> {
    let url = reqwest::Url::parse(value).map_err(|_| CoreError::Other("方案包地址无效".into()))?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err(CoreError::Other("方案包地址无效".into()));
    }
    Ok(url)
}

pub(crate) async fn download_at(
    core: &Core,
    id: &str,
    user_root: &Path,
    api_base: &str,
) -> Result<(), CoreError> {
    download_at_tracked(core, id, user_root, api_base, false)
        .await
        .map(|_| ())
}

pub(crate) async fn download_at_tracked(
    core: &Core,
    id: &str,
    user_root: &Path,
    api_base: &str,
    from_sync: bool,
) -> Result<u64, CoreError> {
    AppOperation::run_async(
        "download_cloud_package",
        download_at_inner(core, id, user_root, api_base, from_sync),
    )
    .await
}

async fn download_at_inner(
    core: &Core,
    id: &str,
    user_root: &Path,
    api_base: &str,
    from_sync: bool,
) -> Result<u64, CoreError> {
    use futures_util::StreamExt;
    use std::io::{BufReader, Seek, Write};
    let account = account_id(core);
    valid_id(id).map_err(CoreError::Other)?;
    let package = list_at(core, api_base)
        .await?
        .into_iter()
        .find(|package| package.id == id)
        .ok_or_else(|| CoreError::Other("云端方案不存在".into()))?;
    crate::scheme::validate_scheme_key(&package.scheme_key).map_err(CoreError::Other)?;
    ensure_account(core, account)?;
    let mut progress = CloudTransferProgress {
        direction: "download".into(),
        scheme_key: package.scheme_key.clone(),
        bytes_transferred: 0,
        total_bytes: package.size,
    };
    core.emit(CoreEvent::CloudTransferProgress(progress.clone()));
    let url = ApiClient::new(core, api_base)
        .download_url(&format!("{PACKAGES_PATH}/{id}"))
        .await
        .map_err(cloud_error)?;
    let response = storage_client()?
        .get(storage_url(&url)?)
        .timeout(Duration::from_secs(120))
        .send()
        .await
        .map_err(|error| CoreError::Network(error.without_url().to_string()))?;
    if !response.status().is_success() {
        return Err(CoreError::Other(format!(
            "方案包下载失败: HTTP {}",
            response.status().as_u16()
        )));
    }
    if response
        .content_length()
        .is_some_and(|size| size > MAX_PACKAGE_SIZE)
    {
        return Err(CoreError::Other("方案包不能超过 30 MiB".into()));
    }
    let cache_dir = core.env().cache_dir.clone();
    std::fs::create_dir_all(&cache_dir)?;
    let mut archive = tempfile::NamedTempFile::new_in(&cache_dir)?;
    let mut digest = Sha256::new();
    let mut stream = response.bytes_stream();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|error| CoreError::Network(error.without_url().to_string()))?;
        if progress.bytes_transferred + chunk.len() as u64 > MAX_PACKAGE_SIZE {
            return Err(CoreError::Other("方案包不能超过 30 MiB".into()));
        }
        archive.write_all(&chunk)?;
        digest.update(&chunk);
        progress.bytes_transferred += chunk.len() as u64;
        core.emit(CoreEvent::CloudTransferProgress(progress.clone()));
    }
    if progress.bytes_transferred != package.size
        || !format!("{:x}", digest.finalize()).eq_ignore_ascii_case(&package.sha256)
    {
        return Err(CoreError::Other("方案包 SHA-256 校验失败".into()));
    }
    ensure_account(core, account)?;
    archive.rewind()?;
    let (scheme_key, revision_delta) = crate::packages::store_cloud_archive_reader_tracked(
        core,
        &package.scheme_key,
        package.version.as_deref(),
        "cloud",
        Some(&package.name),
        BufReader::new(archive.as_file()),
        user_root,
        Some(&url),
        from_sync,
    )?;
    record_reference(core, account, &scheme_key, id, &package.sha256, from_sync)?;
    Ok(revision_delta)
}

pub async fn download(core: &Core, id: &str, user_root: &Path) -> Result<(), CoreError> {
    crate::package_migration::ensure_before_write(core, user_root).await?;
    download_at(core, id, user_root, API_BASE).await
}

pub(crate) async fn delete_at(core: &Core, id: &str, api_base: &str) -> Result<(), CoreError> {
    let account = account_id(core);
    valid_id(id).map_err(CoreError::Other)?;
    ApiClient::new(core, api_base)
        .request(
            reqwest::Method::DELETE,
            &format!("{PACKAGES_PATH}/{id}"),
            None,
        )
        .await
        .map_err(cloud_error)?;
    ensure_account(core, account)?;
    core.update_state(|state| {
        if same_account(state, account) {
            state.scheme_cloud_ids.retain(|_, cloud_id| cloud_id != id);
        }
    })
}

pub async fn delete(core: &Core, id: &str) -> Result<(), CoreError> {
    delete_at(core, id, API_BASE).await
}
