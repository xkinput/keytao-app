use super::{ApiClient, CoreError, ImeHost, UserDictionarySyncResult};
use crate::dictionary_editor::{read_pair, replace_overlay_locked};
use crate::scheme_files::write_file_atomic;
use reqwest::Method;
use serde::{Deserialize, Serialize};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, fs, path::Path};

pub(super) const ENDPOINT: &str = "/api/user/dictionary-overlays";
const SCHEMAS: [&str; 4] = ["keytao", "keytao-dz", "keytao-bj", "keytao-yjl"];
const PACKAGE: &str = "keytao";
const LIMIT: usize = 512 * 1024;

#[derive(Deserialize, Serialize)]
struct CloudOverlay {
    schema: String,
    version: u32,
    #[serde(rename = "override")]
    overrides: String,
    remove: String,
}

#[derive(Serialize, Deserialize, PartialEq)]
struct Base {
    owner: i64,
    #[serde(default)]
    generation: Option<u64>,
    version: u32,
    digest: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    edited_digest: Option<String>,
}

fn digest(overrides: &str, removals: &str) -> String {
    let mut hash = Sha256::new();
    hash.update((overrides.len() as u64).to_be_bytes());
    hash.update(overrides.as_bytes());
    hash.update(removals.as_bytes());
    format!("{:x}", hash.finalize())
}

fn bad_response() -> CoreError {
    CoreError::Other("方案覆盖同步响应无效".into())
}

fn read_base(path: &Path) -> Result<Option<Base>, CoreError> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(serde_json::from_slice(&bytes)?)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

// Called under the package lock. Only claim a snapshot with known provenance.
pub(crate) fn bind_edit(
    core: &crate::Core,
    expected_account_id: Option<i64>,
    package: &str,
    schema: &str,
    dir: &Path,
    local: &(String, String),
    edited: (&str, &str),
) -> Result<(), CoreError> {
    if package != PACKAGE || !SCHEMAS.contains(&schema) {
        return Ok(());
    }
    let state = core.state();
    let account_id = state.authenticated_account_id();
    if account_id != expected_account_id {
        return Err(CoreError::Permission(
            "登录状态已更改，请重新打开词条编辑器".into(),
        ));
    }
    bind_edit_for_account(
        account_id,
        state.account_generation,
        package,
        schema,
        dir,
        local,
        edited,
    )
}

/// Same provenance binding as [`bind_edit`] for the out-of-process IME, which
/// reads the signed-in account and generation directly from `app-state.json`
/// under the package runtime lock.
pub(crate) fn bind_ime_edit(
    data_dir: &Path,
    package: &str,
    schema: &str,
    dir: &Path,
    local: &(String, String),
    edited: (&str, &str),
) -> Result<(), CoreError> {
    if package != PACKAGE || !SCHEMAS.contains(&schema) {
        return Ok(());
    }
    let state = crate::AppState::load_if_present(data_dir).ok().flatten();
    let account_id = state.as_ref().and_then(|s| s.authenticated_account_id());
    let generation = state.as_ref().map_or(0, |s| s.account_generation);
    bind_edit_for_account(account_id, generation, package, schema, dir, local, edited)
}

fn bind_edit_for_account(
    account_id: Option<i64>,
    account_generation: u64,
    package: &str,
    schema: &str,
    dir: &Path,
    local: &(String, String),
    edited: (&str, &str),
) -> Result<(), CoreError> {
    if package != PACKAGE || !SCHEMAS.contains(&schema) {
        return Ok(());
    }
    let Some(owner) = account_id else {
        return Ok(());
    };
    let path =
        crate::packages::safe_path(dir, "private-sync-base.json").map_err(CoreError::Other)?;
    let generation = Some(account_generation);
    let local_digest = digest(&local.0, &local.1);
    let mut base = match read_base(&path)? {
        Some(mut base) if base.owner == owner => {
            if base.generation != generation
                && base.digest != local_digest
                && base.edited_digest.as_ref() != Some(&local_digest)
            {
                return Ok(());
            }
            base.generation = generation;
            base
        }
        _ if local.0.is_empty() && local.1.is_empty() => Base {
            owner,
            generation,
            version: 0,
            digest: local_digest,
            edited_digest: None,
        },
        _ => return Ok(()),
    };
    base.edited_digest = Some(digest(edited.0, edited.1));
    fs::create_dir_all(dir)?;
    write_file_atomic(&path, &serde_json::to_vec(&base)?)?;
    Ok(())
}

pub(super) async fn sync(
    api: &ApiClient<'_>,
    host: &impl ImeHost,
    result: &mut UserDictionarySyncResult,
) -> Result<(), CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    let runtime = keytao_core::RuntimeDirs::isolated_user_data_dir(&root, PACKAGE)
        .ok_or_else(bad_response)?;
    let installed: Vec<_> = SCHEMAS
        .into_iter()
        .filter(|s| runtime.join(format!("{s}.schema.yaml")).is_file())
        .collect();
    if installed.is_empty() {
        return Ok(());
    }
    let response = api.request(Method::GET, ENDPOINT, None).await?;
    if response.is_null() {
        result.message.push_str("；当前服务端尚未提供方案覆盖同步");
        return Ok(());
    }
    let mut remote = BTreeMap::new();
    let overlays: Vec<CloudOverlay> = serde_json::from_value(response["overlays"].clone())?;
    for overlay in overlays {
        if overlay.version == 0
            || !SCHEMAS.contains(&overlay.schema.as_str())
            || overlay.overrides.len().saturating_add(overlay.remove.len()) > LIMIT
            || remote.insert(overlay.schema.clone(), overlay).is_some()
        {
            return Err(bad_response());
        }
    }
    for schema in installed {
        match sync_schema(api, &runtime, schema, remote.remove(schema)).await {
            Ok(changed) => result.overlay_changed |= changed,
            Err(error) => result
                .message
                .push_str(&format!("；{schema} 覆盖同步未完成：{error}")),
        }
    }
    Ok(())
}

async fn sync_schema(
    api: &ApiClient<'_>,
    runtime: &Path,
    schema: &str,
    remote: Option<CloudOverlay>,
) -> Result<bool, CoreError> {
    let owner = api.account_id.ok_or_else(bad_response)?;
    let generation = || {
        let state = api.core.state();
        if super::same_account(&state, Some(owner)) {
            Ok(state.account_generation)
        } else {
            Err(CoreError::Permission("登录状态已更改".into()))
        }
    };
    let session = generation()?;
    let dir = crate::packages::safe_path(runtime, &format!(".keytao-dictionary/{schema}"))
        .map_err(CoreError::Other)?;
    let path = |file: &str| crate::packages::safe_path(&dir, file).map_err(CoreError::Other);
    let base_path = path("private-sync-base.json")?;
    let (local, base) = {
        let _lock = crate::runtime_materialize::lock_runtime(runtime, true)?;
        (read_pair(&dir)?, read_base(&base_path)?)
    };
    if local.0.len().saturating_add(local.1.len()) > LIMIT {
        return Err(CoreError::Other("覆盖文件超过 512 KiB".into()));
    }
    let cloud_version = remote.as_ref().map_or(0, |r| r.version);
    let cloud = remote.map(|r| (r.overrides, r.remove)).unwrap_or_default();
    let empty = local.0.is_empty() && local.1.is_empty();
    if base.as_ref().is_some_and(|b| b.owner != owner) && !empty && local != cloud {
        return Err(CoreError::Other(
            "本地覆盖属于另一个账号。已保留两端内容，可备份并清空本地覆盖后下载当前账号的副本"
                .into(),
        ));
    }
    let local_digest = digest(&local.0, &local.1);
    let mut local_changed = false;
    let mut next = Base {
        owner,
        generation: Some(session),
        version: cloud_version,
        digest: digest(&cloud.0, &cloud.1),
        edited_digest: None,
    };
    let tracked = base.as_ref().filter(|b| b.owner == owner);
    let owned = tracked.is_some_and(|b| {
        b.generation == Some(session) || b.edited_digest.as_ref() == Some(&local_digest)
    });
    if local != cloud
        || (cloud_version == 0
            && tracked.is_some_and(|b| b.version > 0 && b.generation == Some(session)))
    {
        let remote_unchanged =
            tracked.is_some_and(|b| b.version == cloud_version && b.digest == next.digest);
        if remote_unchanged && owned && local != cloud {
            let _lock = crate::runtime_materialize::lock_runtime(runtime, true)?;
            replace_overlay_locked(&dir, &local, &local)?;
            if read_base(&base_path)? != base || generation()? != session {
                return Err(CoreError::Other(
                    "本地词库或登录状态已变化，请重新同步".into(),
                ));
            }
            drop(_lock);
            let response = api.request(Method::PUT,ENDPOINT,Some(json!({
                "schema":schema,"expectedVersion":cloud_version,"override":local.0,"remove":local.1
            }))).await?;
            let saved: CloudOverlay = serde_json::from_value(response["overlay"].clone())?;
            if saved.version != cloud_version.checked_add(1).ok_or_else(bad_response)?
                || saved.schema != schema
                || (saved.overrides, saved.remove) != local
            {
                return Err(bad_response());
            }
            next.version = saved.version;
            next.digest = local_digest;
        } else if cloud_version > 0
            && (tracked.is_some_and(|b| b.digest == local_digest && cloud_version > b.version)
                || (empty && tracked.is_none_or(|b| b.generation != Some(session))))
        {
            local_changed = true;
        } else if !owned {
            return Err(CoreError::Other(
                "无法确认本地修改所属的登录会话，已保留两端内容。可备份并清空本地覆盖后重新同步"
                    .into(),
            ));
        } else {
            let copy = path(&format!("cloud-conflict-{owner}-v{cloud_version}.json"))?;
            fs::create_dir_all(copy.parent().unwrap())?;
            write_file_atomic(
                &copy,
                &serde_json::to_vec_pretty(&json!({"schema":schema,
                "version":cloud_version,"override":cloud.0,"remove":cloud.1}))?,
            )?;
            return Err(CoreError::Other(format!(
                "本地和云端均有变更，保留本地文件。云端副本：{}",
                copy.display()
            )));
        }
    }
    let _lock = crate::runtime_materialize::lock_runtime(runtime, true)?;
    let current_base = read_base(&base_path)?;
    if generation()? != session {
        return Err(CoreError::Other(
            "本地词库或登录状态已变化，请重新同步".into(),
        ));
    }
    // Keep edits made while the server was acknowledging this upload eligible for the next sync.
    if next.version > cloud_version
        && let (Some(current), Some(previous)) = (&current_base, &base)
        && current.owner == previous.owner
        && current.generation == previous.generation
        && current.version == previous.version
        && current.digest == previous.digest
    {
        next.edited_digest = current.edited_digest.clone().filter(|d| d != &next.digest);
    } else if current_base != base || read_pair(&dir)? != local {
        return Err(CoreError::Other(
            "本地词库在同步过程中已变化，请重新同步".into(),
        ));
    }
    if local_changed {
        replace_overlay_locked(&dir, &local, &cloud)?;
    }
    if current_base.as_ref() == Some(&next) {
        return Ok(local_changed);
    }
    fs::create_dir_all(base_path.parent().unwrap())?;
    write_file_atomic(&base_path, &serde_json::to_vec(&next)?)?;
    Ok(local_changed)
}
