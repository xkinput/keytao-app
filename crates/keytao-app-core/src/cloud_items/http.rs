//! HTTP transport and server-contract encoding for cloud themes, keyboards, and usage.

use super::{CloudItemKind, CloudUsage, archive::PackedLocalItem, ensure_account};
use crate::{
    Core, CoreError,
    account::ApiClient,
    cloud_packages::{
        MAX_SERVER_NAME_UTF16, PACKAGES_PATH, PackageApiReply, decode_package_api_response,
        deserialize_id, storage_client, storage_url, truncate_utf16, valid_id,
    },
};
use futures_util::StreamExt;
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, time::Duration};

const CLOUD_USAGE_PATH: &str = "/api/user/cloud-usage";

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct RemoteCloudPackage {
    #[serde(deserialize_with = "deserialize_id")]
    pub(crate) id: String,
    pub(crate) scheme_key: String,
    pub(crate) name: String,
    pub(crate) size: u64,
    pub(crate) sha256: String,
    pub(crate) create_at: String,
}

pub(crate) enum UploadOutcome {
    Uploaded { id: String, updated_at: String },
    LimitReached,
    Conflict,
}

#[allow(async_fn_in_trait)]
pub(crate) trait CloudTransport {
    async fn list(
        &self,
        kind: CloudItemKind,
    ) -> Result<BTreeMap<String, RemoteCloudPackage>, CoreError>;
    async fn upload(
        &self,
        account: i64,
        kind: CloudItemKind,
        item: &PackedLocalItem,
        replaces: Option<&str>,
    ) -> Result<UploadOutcome, CoreError>;
    async fn download(
        &self,
        account: i64,
        kind: CloudItemKind,
        remote: &RemoteCloudPackage,
    ) -> Result<Vec<u8>, CoreError>;
    async fn delete(&self, account: i64, id: &str) -> Result<(), CoreError>;
}

pub(crate) struct HttpTransport<'a> {
    pub(crate) core: &'a Core,
    pub(crate) api_base: &'a str,
}

impl CloudTransport for HttpTransport<'_> {
    async fn list(
        &self,
        kind: CloudItemKind,
    ) -> Result<BTreeMap<String, RemoteCloudPackage>, CoreError> {
        fetch_remote_items_at(self.core, self.api_base, kind).await
    }

    async fn upload(
        &self,
        account: i64,
        kind: CloudItemKind,
        item: &PackedLocalItem,
        replaces: Option<&str>,
    ) -> Result<UploadOutcome, CoreError> {
        upload_item_at(self.core, self.api_base, account, kind, item, replaces).await
    }

    async fn download(
        &self,
        account: i64,
        kind: CloudItemKind,
        remote: &RemoteCloudPackage,
    ) -> Result<Vec<u8>, CoreError> {
        download_item_bytes_at(self.core, self.api_base, account, kind, remote).await
    }

    async fn delete(&self, account: i64, id: &str) -> Result<(), CoreError> {
        delete_remote_id_at(self.core, self.api_base, account, id).await
    }
}

fn now_rfc3339() -> String {
    let n = time::OffsetDateTime::now_utc();
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
        n.year(),
        n.month() as u8,
        n.day(),
        n.hour(),
        n.minute(),
        n.second()
    )
}

async fn check_get_json_response(
    resp: reqwest::Response,
    unavailable_msg: &str,
    fallback_msg: &str,
) -> Result<reqwest::Response, CoreError> {
    let status = resp.status();
    if status == reqwest::StatusCode::UNAUTHORIZED {
        return Err(CoreError::Permission(
            crate::scheme::api_error_message(resp, "请先登录 KeyTao 账号").await,
        ));
    }
    if status == reqwest::StatusCode::NOT_FOUND {
        return Err(CoreError::Other("HTTP 404: Not Found".into()));
    }
    if status == reqwest::StatusCode::SERVICE_UNAVAILABLE {
        return Err(CoreError::Other(unavailable_msg.into()));
    }
    if !status.is_success() {
        let message = crate::scheme::api_error_message(resp, fallback_msg).await;
        return Err(CoreError::Other(format!(
            "HTTP {}: {message}",
            status.as_u16()
        )));
    }
    Ok(resp)
}

pub(crate) async fn get_cloud_usage_at(
    core: &Core,
    api_base: &str,
) -> Result<CloudUsage, CoreError> {
    let resp = ApiClient::new(core, api_base)
        .send_raw(reqwest::Method::GET, CLOUD_USAGE_PATH, None)
        .await?;
    let resp =
        check_get_json_response(resp, "云端空间信息暂不可用", "获取云端空间信息失败").await?;
    resp.json::<CloudUsage>()
        .await
        .map_err(|e| CoreError::Other(format!("解析云端空间信息失败: {e}")))
}

pub(crate) async fn fetch_remote_items_at(
    core: &Core,
    api_base: &str,
    kind: CloudItemKind,
) -> Result<BTreeMap<String, RemoteCloudPackage>, CoreError> {
    let path = format!("{PACKAGES_PATH}?kind={}", kind.as_str());
    let resp = ApiClient::new(core, api_base)
        .send_raw(reqwest::Method::GET, &path, None)
        .await?;
    let resp = check_get_json_response(resp, "云端同步暂不可用", "获取云端条目列表失败").await?;
    let value: Value = resp
        .json()
        .await
        .map_err(|e| CoreError::Other(format!("解析云端条目列表失败: {e}")))?;
    let raw_packages = value["packages"]
        .as_array()
        .ok_or_else(|| CoreError::Other("云端条目列表格式无效".into()))?;
    let mut map: BTreeMap<String, RemoteCloudPackage> = BTreeMap::new();
    for entry in raw_packages {
        if let Some(row_kind) = entry.get("kind").filter(|v| !v.is_null())
            && row_kind.as_str() != Some(kind.as_str())
        {
            continue;
        }
        let pkg: RemoteCloudPackage = match serde_json::from_value(entry.clone()) {
            Ok(pkg) => pkg,
            Err(error) => {
                tracing::warn!(%error, kind = kind.as_str(), "Skipping cloud package with unrecognized metadata shape");
                continue;
            }
        };
        if pkg.scheme_key.trim().is_empty() {
            continue;
        }
        let replace = map.get(&pkg.scheme_key).is_none_or(|cur| {
            pkg.create_at > cur.create_at
                || (pkg.create_at == cur.create_at
                    && pkg.id.parse::<u64>().unwrap_or(0) > cur.id.parse::<u64>().unwrap_or(0))
        });
        if replace {
            map.insert(pkg.scheme_key.clone(), pkg);
        }
    }
    Ok(map)
}

pub(crate) async fn upload_item_at(
    core: &Core,
    api_base: &str,
    account: i64,
    kind: CloudItemKind,
    item: &PackedLocalItem,
    replaces: Option<&str>,
) -> Result<UploadOutcome, CoreError> {
    let replaces_num: Option<i64> = replaces
        .map(|raw| {
            raw.parse::<i64>()
                .ok()
                .filter(|&n| n > 0 && n <= i64::from(i32::MAX))
                .ok_or_else(|| CoreError::Other("云端条目 replaces 编号无效".into()))
        })
        .transpose()?;
    ensure_account(core, Some(account))?;
    let api = ApiClient::for_account(core, api_base, account);
    let body = json!({
        "kind": kind.as_str(),
        "schemeKey": item.key,
        "name": truncate_utf16(&item.name, MAX_SERVER_NAME_UTF16, &item.key),
        "size": item.bytes.len(),
        "sha256": item.sha256,
    });
    let resp = api
        .send_raw(reqwest::Method::POST, PACKAGES_PATH, Some(&body))
        .await?;
    let ticket_val = match decode_package_api_response(resp, "云端同步暂不可用", "请求失败").await?
    {
        PackageApiReply::Ok(val) => val,
        PackageApiReply::LimitReached { .. } => return Ok(UploadOutcome::LimitReached),
        PackageApiReply::Conflict => return Ok(UploadOutcome::Conflict),
    };
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Ticket {
        #[serde(deserialize_with = "deserialize_id")]
        id: String,
        upload_url: String,
        #[serde(default)]
        headers: BTreeMap<String, String>,
    }
    let ticket: Ticket = serde_json::from_value(ticket_val)?;
    ensure_account(core, Some(account))?;

    let mut put_req = storage_client()?
        .put(storage_url(&ticket.upload_url)?)
        .timeout(Duration::from_secs(120));
    for (name, value) in ticket.headers {
        if !name.eq_ignore_ascii_case(reqwest::header::CONTENT_LENGTH.as_str()) {
            put_req = put_req.header(name, value);
        }
    }
    let put_resp = put_req
        .header(reqwest::header::CONTENT_LENGTH, item.bytes.len() as u64)
        .body(item.bytes.clone())
        .send()
        .await
        .map_err(|e| CoreError::Network(e.without_url().to_string()))?;
    if !put_resp.status().is_success() {
        let code = put_resp.status().as_u16();
        let msg = format!("云端条目上传失败: HTTP {code}");
        return Err(if put_resp.status().is_server_error() {
            CoreError::Network(msg)
        } else {
            CoreError::Other(msg)
        });
    }
    ensure_account(core, Some(account))?;

    let complete_resp = api
        .send_raw(
            reqwest::Method::POST,
            &format!("{PACKAGES_PATH}/{}/complete", ticket.id),
            Some(&json!({ "replaces": replaces_num })),
        )
        .await?;
    let complete_val =
        match decode_package_api_response(complete_resp, "云端同步暂不可用", "完成上传失败").await?
        {
            PackageApiReply::Ok(val) => val,
            PackageApiReply::LimitReached { .. } => return Ok(UploadOutcome::LimitReached),
            PackageApiReply::Conflict => return Ok(UploadOutcome::Conflict),
        };
    let updated_at = complete_val["createAt"]
        .as_str()
        .or_else(|| complete_val["package"]["createAt"].as_str())
        .filter(|s| !s.trim().is_empty())
        .map(str::to_owned)
        .unwrap_or_else(now_rfc3339);
    Ok(UploadOutcome::Uploaded {
        id: ticket.id,
        updated_at,
    })
}

pub(crate) async fn download_item_bytes_at(
    core: &Core,
    api_base: &str,
    account: i64,
    kind: CloudItemKind,
    remote: &RemoteCloudPackage,
) -> Result<Vec<u8>, CoreError> {
    valid_id(&remote.id).map_err(CoreError::Other)?;
    ensure_account(core, Some(account))?;
    let url = ApiClient::for_account(core, api_base, account)
        .download_url(&format!("{PACKAGES_PATH}/{}", remote.id))
        .await?;
    let response = storage_client()?
        .get(storage_url(&url)?)
        .timeout(Duration::from_secs(120))
        .send()
        .await
        .map_err(|e| CoreError::Network(e.without_url().to_string()))?;
    if !response.status().is_success() {
        let code = response.status().as_u16();
        let msg = format!("云端条目下载失败: HTTP {code}");
        return Err(if response.status().is_server_error() {
            CoreError::Network(msg)
        } else {
            CoreError::Other(msg)
        });
    }
    let max_bytes = kind.max_cloud_bytes() as u64;
    if response.content_length().is_some_and(|len| len > max_bytes) {
        return Err(CoreError::Other("云端条目超出体积上限".into()));
    }
    let mut bytes = Vec::with_capacity(remote.size.min(max_bytes) as usize);
    let mut digest = Sha256::new();
    let mut stream = response.bytes_stream();
    while let Some(chunk) = stream.next().await {
        let chunk = chunk.map_err(|e| CoreError::Network(e.without_url().to_string()))?;
        if bytes.len() as u64 + chunk.len() as u64 > max_bytes {
            return Err(CoreError::Other("云端条目超出体积上限".into()));
        }
        bytes.extend_from_slice(&chunk);
        digest.update(&chunk);
    }
    if bytes.len() as u64 != remote.size
        || !format!("{:x}", digest.finalize()).eq_ignore_ascii_case(&remote.sha256)
    {
        return Err(CoreError::Other("云端条目 SHA-256 校验失败".into()));
    }
    ensure_account(core, Some(account))?;
    Ok(bytes)
}

pub(crate) async fn delete_remote_id_at(
    core: &Core,
    api_base: &str,
    account: i64,
    id: &str,
) -> Result<(), CoreError> {
    valid_id(id).map_err(CoreError::Other)?;
    ensure_account(core, Some(account))?;
    let resp = ApiClient::for_account(core, api_base, account)
        .send_raw(
            reqwest::Method::DELETE,
            &format!("{PACKAGES_PATH}/{id}"),
            None,
        )
        .await?;
    let status = resp.status();
    if status == reqwest::StatusCode::UNAUTHORIZED {
        return Err(CoreError::Permission(
            crate::scheme::api_error_message(resp, "请先登录 KeyTao 账号").await,
        ));
    }
    if status.is_success() || status == reqwest::StatusCode::NOT_FOUND {
        return Ok(());
    }
    let message = crate::scheme::api_error_message(resp, "删除云端条目失败").await;
    Err(CoreError::Other(format!(
        "HTTP {}: {message}",
        status.as_u16()
    )))
}
