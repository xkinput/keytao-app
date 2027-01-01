//! Cloud sync for user-owned themes and keyboards, plus cloud plan usage.
//!
//! Only user-owned themes and keyboards travel here; built-in items and quick
//! adjustments of built-in themes travel via the profile (`look`).

pub(crate) mod archive;
mod http;

#[cfg(test)]
#[path = "../cloud_items_tests.rs"]
mod tests;

pub use archive::{MAX_KEYBOARD_CLOUD_BYTES, MAX_THEME_CLOUD_BYTES};

use crate::{
    Core, CoreError,
    account::{API_BASE, account_id, same_account},
    ime_host::ImeHost,
    keyboard_library, market, scheme_sync, theme_library,
};
use archive::{
    InstallOutcome, LocalItemMeta, LocalScanCache, ValidatedCloudPayload,
    compute_local_fingerprint_from_maps, install_validated_payload, pack_single_local_item,
    scan_local_items_meta_cached, validate_downloaded_payload, validate_item_key,
};
use http::{
    CloudTransport, HttpTransport, RemoteCloudPackage, UploadOutcome, fetch_remote_items_at,
    get_cloud_usage_at,
};
use keytao_theme::{keyboard_store, source::MAX_THEME_SOURCE_BYTES, theme_store};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

const CLOUD_ITEMS_STATE_FILE: &str = "cloud-items-state.json";
#[cfg(not(target_os = "ios"))]
const CLOUD_ITEMS_LOCK_FILE: &str = ".cloud-items-state.lock";
/// Contract 6: automatic sync runs at most every 10 minutes unless something changed.
pub const MIN_AUTO_SYNC_INTERVAL_MS: u64 = 10 * 60 * 1000;
/// Contract 6: 409 conflict retries (get, merge, put again, at most 3 times).
const MAX_CONFLICT_RETRIES: usize = 3;

/// Per-account cloud sync consent (Contract 5).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CloudConsent {
    None,
    Ask,
    Yes,
    No,
}

#[cfg(test)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum ConflictKillPoint {
    AfterCopy,
    AfterRepoint,
    AfterCloudWrite,
}

#[cfg(test)]
fn test_conflict_kill_points() -> &'static std::sync::Mutex<BTreeMap<PathBuf, ConflictKillPoint>> {
    static HOOKS: std::sync::OnceLock<std::sync::Mutex<BTreeMap<PathBuf, ConflictKillPoint>>> =
        std::sync::OnceLock::new();
    HOOKS.get_or_init(Default::default)
}

#[cfg(test)]
pub(crate) fn set_test_conflict_kill_point(core: &Core, point: Option<ConflictKillPoint>) {
    let mut map = test_conflict_kill_points()
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    match point {
        Some(p) => {
            map.insert(core.env().data_dir.clone(), p);
        }
        None => {
            map.remove(&core.env().data_dir);
        }
    }
}

#[cfg(test)]
fn check_test_conflict_kill(core: &Core, point: ConflictKillPoint) -> Result<(), CoreError> {
    let mut map = test_conflict_kill_points()
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if map.get(&core.env().data_dir).copied() == Some(point) {
        map.remove(&core.env().data_dir);
        return Err(CoreError::Other(format!(
            "__test_conflict_kill__:{point:?}"
        )));
    }
    Ok(())
}

/// The one answer of this account for everything that goes to the cloud.
pub fn cloud_consent(core: &Core) -> CloudConsent {
    match crate::input_memory::cloud_consent_for_account(core).as_str() {
        crate::input_memory::CONSENT_YES => CloudConsent::Yes,
        crate::input_memory::CONSENT_NO => CloudConsent::No,
        crate::input_memory::CONSENT_ASK => CloudConsent::Ask,
        _ => CloudConsent::None,
    }
}

fn remembered_keyboard_paths() -> &'static std::sync::Mutex<BTreeMap<PathBuf, PathBuf>> {
    static PATHS: std::sync::OnceLock<std::sync::Mutex<BTreeMap<PathBuf, PathBuf>>> =
        std::sync::OnceLock::new();
    PATHS.get_or_init(Default::default)
}

pub(crate) fn remember_keyboard_path(core: &Core, keyboard_path: &Path) {
    remembered_keyboard_paths()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(core.env().data_dir.clone(), keyboard_path.to_path_buf());
}

pub(crate) fn known_keyboard_path(core: &Core) -> Option<PathBuf> {
    if let Some(path) = remembered_keyboard_paths()
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&core.env().data_dir)
        .cloned()
    {
        return Some(path);
    }
    keytao_theme::default_user_theme_path().map(|tp| tp.with_file_name("keyboard.yaml"))
}

/// Per-account conflict-move notes (`"<kind>:<new_id>" -> "<old_id>"`), stored
/// in `cloud-items-state.json` so they survive sign-out/sign-in and alpha.5 rollbacks.
pub(crate) fn move_aliases_for_account(
    core: &Core,
    account: Option<i64>,
) -> BTreeMap<String, String> {
    let Some(account) = account else {
        return BTreeMap::new();
    };
    load_account_state(core, account).move_aliases
}

/// Drop per-kind conflict-move notes once the active theme or keyboard in
/// `scheme_sync_settings` is no longer an aliased moved item.
pub(crate) fn prune_move_aliases_for_settings(core: &Core, account: Option<i64>, settings: &Value) {
    let Some(account) = account else { return };
    let mut file = load_state_file(core);
    let Some(state) = file.accounts.get_mut(&account.to_string()) else {
        return;
    };
    if state.move_aliases.is_empty() {
        return;
    }
    let before = state.move_aliases.len();
    if let Some(tid) = settings.pointer("/ime_ui/theme_id").and_then(Value::as_str)
        && !state.move_aliases.contains_key(&format!("theme:{tid}"))
    {
        state.move_aliases.retain(|k, _| !k.starts_with("theme:"));
    }
    if let Some(kb_ref) = settings
        .pointer("/android/active_keyboard")
        .and_then(Value::as_str)
    {
        let base = kb_ref.split('#').next().unwrap_or(kb_ref);
        if !state.move_aliases.contains_key(&format!("keyboard:{base}")) {
            state
                .move_aliases
                .retain(|k, _| !k.starts_with("keyboard:"));
        }
    }
    if state.move_aliases.len() != before {
        let _ = save_state_file(core, &file, false);
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum CloudItemKind {
    Theme,
    Keyboard,
}

impl CloudItemKind {
    pub fn parse(kind: &str) -> Result<Self, CoreError> {
        match kind {
            "theme" => Ok(Self::Theme),
            "keyboard" => Ok(Self::Keyboard),
            _ => Err(CoreError::Other("不支持的云端条目类型".into())),
        }
    }

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Theme => "theme",
            Self::Keyboard => "keyboard",
        }
    }

    pub const fn max_cloud_bytes(self) -> usize {
        match self {
            Self::Theme => MAX_THEME_CLOUD_BYTES,
            Self::Keyboard => MAX_KEYBOARD_CLOUD_BYTES,
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CloudUsageCount {
    pub used: u32,
    pub limit: u32,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CloudUsage {
    pub tier: String,
    pub themes: CloudUsageCount,
    pub keyboards: CloudUsageCount,
    pub schemes: CloudUsageCount,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CloudItem {
    pub kind: String,
    pub key: String,
    pub name: String,
    pub local: bool,
    pub cloud: bool,
    pub synced: bool,
    pub size: u64,
    pub updated_at: Option<String>,
    pub has_image: bool,
    pub state: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CloudItemsSyncResult {
    pub items: Vec<CloudItem>,
    pub themes_changed: bool,
    pub keyboards_changed: bool,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct CloudItemsStateFile {
    #[serde(default)]
    accounts: BTreeMap<String, AccountSyncState>,
    #[serde(default)]
    local_cache: LocalScanCache,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct SkippedRemote {
    sha256: String,
    app_version: String,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct AccountSyncState {
    #[serde(default)]
    bases: BTreeMap<String, ItemBase>,
    #[serde(default)]
    off: BTreeSet<String>,
    #[serde(default)]
    deleted_locally: BTreeMap<String, String>,
    #[serde(default)]
    full: BTreeSet<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pending_moves: BTreeMap<String, PendingConflictMove>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    move_aliases: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    skipped_remote: BTreeMap<String, SkippedRemote>,
    #[serde(default)]
    cached_cloud: BTreeMap<String, CachedCloudEntry>,
    #[serde(default)]
    last_sync_epoch_ms: Option<u64>,
    #[serde(default)]
    last_local_fingerprint: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct ItemBase {
    hash: String,
    cloud_id: Option<String>,
    updated_at: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct PendingConflictMove {
    new_key: String,
    remote_sha256: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
struct CachedCloudEntry {
    id: String,
    name: String,
    size: u64,
    sha256: String,
    updated_at: Option<String>,
    has_image: bool,
}

struct ItemsLockGuard {
    _in_process: tokio::sync::OwnedMutexGuard<()>,
    #[cfg(not(target_os = "ios"))]
    _os_lock: Option<fs::File>,
}

async fn acquire_items_lock(core: &Core) -> Result<ItemsLockGuard, CoreError> {
    static LOCKS: std::sync::OnceLock<
        std::sync::Mutex<BTreeMap<PathBuf, std::sync::Arc<tokio::sync::Mutex<()>>>>,
    > = std::sync::OnceLock::new();
    let dir = &core.env().data_dir;
    let _ = fs::create_dir_all(dir);
    let canonical = fs::canonicalize(dir).unwrap_or_else(|_| dir.clone());
    let mutex = {
        let mut map = LOCKS
            .get_or_init(Default::default)
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        map.entry(canonical.clone())
            .or_insert_with(|| std::sync::Arc::new(tokio::sync::Mutex::new(())))
            .clone()
    };
    let in_process = mutex.lock_owned().await;
    // App-only cross-process file lock; never held on iOS (0xdead10cc safety) and never in the IME extension dir.
    #[cfg(not(target_os = "ios"))]
    let os_lock = {
        let lock_path = canonical.join(CLOUD_ITEMS_LOCK_FILE);
        tokio::task::spawn_blocking(move || acquire_os_file_lock(&lock_path))
            .await
            .map_err(|e| CoreError::Other(format!("获取云同步锁失败: {e}")))??
    };
    Ok(ItemsLockGuard {
        _in_process: in_process,
        #[cfg(not(target_os = "ios"))]
        _os_lock: os_lock,
    })
}

#[cfg(not(target_os = "ios"))]
fn acquire_os_file_lock(lock_path: &Path) -> Result<Option<fs::File>, CoreError> {
    use std::time::{Duration, Instant};
    if fs::symlink_metadata(lock_path).is_ok_and(|m| !m.is_file()) {
        return Ok(None);
    }
    let Ok(file) = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .open(lock_path)
    else {
        return Ok(None);
    };
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        match keytao_core::lock_file(&file, false) {
            Ok(()) => return Ok(Some(file)),
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                if Instant::now() >= deadline {
                    return Err(CoreError::Other(
                        "云同步状态文件正被占用，请稍后重试".into(),
                    ));
                }
                std::thread::sleep(Duration::from_millis(15));
            }
            Err(_) => return Ok(None),
        }
    }
}

fn composite_key(kind: CloudItemKind, key: &str) -> String {
    format!("{}:{key}", kind.as_str())
}

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

fn state_path(core: &Core) -> PathBuf {
    core.env().data_dir.join(CLOUD_ITEMS_STATE_FILE)
}

fn load_state_file(core: &Core) -> CloudItemsStateFile {
    fs::read(state_path(core))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default()
}

fn save_state_file(core: &Core, file: &CloudItemsStateFile, fsync: bool) -> Result<(), CoreError> {
    let dir = &core.env().data_dir;
    fs::create_dir_all(dir)?;
    let mut temp = tempfile::Builder::new()
        .prefix(".cloud-items-state-")
        .suffix(".tmp")
        .tempfile_in(dir)?;
    serde_json::to_writer_pretty(temp.as_file_mut(), file)?;
    if fsync {
        temp.as_file().sync_all()?;
    }
    temp.persist(state_path(core))
        .map_err(|e| CoreError::from(e.error))?;
    Ok(())
}

fn load_account_state(core: &Core, account: i64) -> AccountSyncState {
    load_state_file(core)
        .accounts
        .remove(&account.to_string())
        .unwrap_or_default()
}

fn save_account_and_cache(
    core: &Core,
    account: i64,
    state: &AccountSyncState,
    local_cache: Option<&LocalScanCache>,
    fsync: bool,
) -> Result<(), CoreError> {
    ensure_account(core, Some(account))?;
    let mut file = load_state_file(core);
    file.accounts.insert(account.to_string(), state.clone());
    if let Some(cache) = local_cache {
        file.local_cache = cache.clone();
    }
    save_state_file(core, &file, fsync)
}

const SYNC_STOPPED_MARKER: &str = "__cloud_items_sync_stopped__";

pub(crate) fn ensure_account(core: &Core, expected: Option<i64>) -> Result<(), CoreError> {
    if same_account(&core.state(), expected) {
        Ok(())
    } else {
        Err(CoreError::Permission("登录状态已更改，请重新登录".into()))
    }
}

fn ensure_action_allowed(
    core: &Core,
    expected: i64,
    require_follow_sync: bool,
) -> Result<(), CoreError> {
    ensure_account(core, Some(expected))?;
    if cloud_consent(core) != CloudConsent::Yes
        || (require_follow_sync && !core.state().follow_account_sync)
    {
        return Err(if require_follow_sync {
            CoreError::Other(SYNC_STOPPED_MARKER.into())
        } else {
            CoreError::Permission("请先开启云同步授权".into())
        });
    }
    Ok(())
}

fn is_sync_stopped(err: &CoreError) -> bool {
    matches!(err, CoreError::Other(msg) if msg == SYNC_STOPPED_MARKER)
}

fn require_consented_account(core: &Core) -> Result<i64, CoreError> {
    let Some(account) = account_id(core) else {
        return Err(CoreError::Permission("请先登录 KeyTao 账号".into()));
    };
    if cloud_consent(core) != CloudConsent::Yes {
        return Err(CoreError::Permission("请先开启云同步授权".into()));
    }
    crate::input_memory::record_synced_account(core, account).map_err(CoreError::Other)?;
    Ok(account)
}

fn host_paths(host: &impl ImeHost) -> Result<(PathBuf, PathBuf), CoreError> {
    Ok((
        theme_library::theme_path(host).map_err(CoreError::Other)?,
        keyboard_library::keyboard_path(host).map_err(CoreError::Other)?,
    ))
}

pub(crate) fn notify_mobile_dir(host: &impl ImeHost, path: &Path) {
    #[cfg(any(target_os = "android", target_os = "ios"))]
    if let Some(parent) = path.parent() {
        let _ = host.write_reload_stamp(parent);
    }
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    let _ = (host, path);
}

fn is_remote_metadata_valid(kind: CloudItemKind, key: &str, remote: &RemoteCloudPackage) -> bool {
    remote.size >= 1
        && remote.size <= kind.max_cloud_bytes() as u64
        && remote.sha256.len() == 64
        && remote.sha256.bytes().all(|b| b.is_ascii_hexdigit())
        && validate_item_key(kind, key).is_ok()
}

fn is_remote_skipped(state: &AccountSyncState, ck: &str, sha256: &str, app_version: &str) -> bool {
    state.skipped_remote.get(ck).is_some_and(|entry| {
        entry.sha256.eq_ignore_ascii_case(sha256) && entry.app_version == app_version
    })
}

fn mark_remote_skipped(state: &mut AccountSyncState, ck: &str, sha256: &str, app_version: &str) {
    state.skipped_remote.insert(
        ck.to_owned(),
        SkippedRemote {
            sha256: sha256.to_owned(),
            app_version: app_version.to_owned(),
        },
    );
}

fn is_fatal_item_error(err: &CoreError, is_upload: bool) -> bool {
    match err {
        CoreError::Network(_) | CoreError::Permission(_) => true,
        CoreError::Other(msg) => {
            if msg == SYNC_STOPPED_MARKER {
                return true;
            }
            #[cfg(test)]
            if msg.starts_with("__test_conflict_kill__:") {
                return true;
            }
            is_upload
                && (msg.starts_with("HTTP 404:")
                    || msg.starts_with("HTTP 405:")
                    || msg.starts_with("HTTP 501:")
                    || msg.starts_with("HTTP 503:")
                    || msg == "云端同步暂不可用")
        }
        _ => false,
    }
}

fn remote_to_cached(
    kind: CloudItemKind,
    remote: &RemoteCloudPackage,
    known_has_image: Option<bool>,
) -> CachedCloudEntry {
    CachedCloudEntry {
        id: remote.id.clone(),
        name: remote.name.clone(),
        size: remote.size,
        sha256: remote.sha256.clone(),
        updated_at: Some(remote.create_at.clone()),
        has_image: known_has_image
            .unwrap_or(kind == CloudItemKind::Theme && remote.size > MAX_THEME_SOURCE_BYTES as u64),
    }
}

fn update_cached_cloud_for_kind(
    state: &mut AccountSyncState,
    kind: CloudItemKind,
    remote_map: &BTreeMap<String, RemoteCloudPackage>,
) {
    let prefix = format!("{}:", kind.as_str());
    let prev: BTreeMap<String, CachedCloudEntry> = state
        .cached_cloud
        .iter()
        .filter(|(k, _)| k.starts_with(&prefix))
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    state.cached_cloud.retain(|k, _| !k.starts_with(&prefix));
    for (key, remote) in remote_map {
        let ck = composite_key(kind, key);
        let known_img = prev
            .get(&ck)
            .filter(|old| old.sha256.eq_ignore_ascii_case(&remote.sha256))
            .map(|old| old.has_image);
        state
            .cached_cloud
            .insert(ck, remote_to_cached(kind, remote, known_img));
    }
}

fn record_synced_remote(
    state: &mut AccountSyncState,
    kind: CloudItemKind,
    key: &str,
    remote: &RemoteCloudPackage,
    has_image: bool,
) {
    let ck = composite_key(kind, key);
    state.deleted_locally.remove(&ck);
    state.off.remove(&ck);
    state.full.remove(&ck);
    state.pending_moves.remove(&ck);
    state.skipped_remote.remove(&ck);
    state.bases.insert(
        ck.clone(),
        ItemBase {
            hash: remote.sha256.clone(),
            cloud_id: Some(remote.id.clone()),
            updated_at: Some(remote.create_at.clone()),
        },
    );
    state
        .cached_cloud
        .insert(ck, remote_to_cached(kind, remote, Some(has_image)));
}

fn record_uploaded_item(
    state: &mut AccountSyncState,
    kind: CloudItemKind,
    item: &LocalItemMeta,
    id: String,
    updated_at: String,
) {
    let ck = composite_key(kind, &item.key);
    let ts = (!updated_at.is_empty()).then_some(updated_at);
    state.full.remove(&ck);
    state.pending_moves.remove(&ck);
    state.skipped_remote.remove(&ck);
    state.bases.insert(
        ck.clone(),
        ItemBase {
            hash: item.sha256.clone(),
            cloud_id: Some(id.clone()),
            updated_at: ts.clone(),
        },
    );
    state.cached_cloud.insert(
        ck,
        CachedCloudEntry {
            id,
            name: item.name.clone(),
            size: item.size,
            sha256: item.sha256.clone(),
            updated_at: ts,
            has_image: item.has_image,
        },
    );
}

async fn scan_kind_blocking(
    kind: CloudItemKind,
    theme_path: &Path,
    keyboard_path: &Path,
    mut cache: LocalScanCache,
) -> Result<(BTreeMap<String, LocalItemMeta>, LocalScanCache, bool), CoreError> {
    let (tp, kp) = (theme_path.to_path_buf(), keyboard_path.to_path_buf());
    tokio::task::spawn_blocking(move || {
        let (map, dirty) = scan_local_items_meta_cached(kind, &tp, &kp, &mut cache)?;
        Ok((map, cache, dirty))
    })
    .await
    .map_err(|e| CoreError::Other(format!("扫描本地条目失败: {e}")))?
}

async fn scan_both_blocking(
    theme_path: &Path,
    keyboard_path: &Path,
    mut cache: LocalScanCache,
) -> Result<
    (
        BTreeMap<String, LocalItemMeta>,
        BTreeMap<String, LocalItemMeta>,
        LocalScanCache,
        bool,
    ),
    CoreError,
> {
    let (tp, kp) = (theme_path.to_path_buf(), keyboard_path.to_path_buf());
    tokio::task::spawn_blocking(move || {
        let (themes, d1) =
            scan_local_items_meta_cached(CloudItemKind::Theme, &tp, &kp, &mut cache)?;
        let (kbs, d2) =
            scan_local_items_meta_cached(CloudItemKind::Keyboard, &tp, &kp, &mut cache)?;
        Ok((themes, kbs, cache, d1 || d2))
    })
    .await
    .map_err(|e| CoreError::Other(format!("扫描本地条目失败: {e}")))?
}

enum UploadStepOutcome {
    Uploaded,
    LimitReached,
    Conflict,
    MissingLocal,
}

#[allow(clippy::too_many_arguments)]
async fn upload_single_local_item(
    core: &Core,
    account: i64,
    kind: CloudItemKind,
    key: &str,
    replaces: Option<&str>,
    theme_path: &Path,
    keyboard_path: &Path,
    transport: &impl CloudTransport,
    account_state: &mut AccountSyncState,
    require_follow_sync: bool,
) -> Result<UploadStepOutcome, CoreError> {
    ensure_action_allowed(core, account, require_follow_sync)?;
    let (tp, kp, key_owned) = (
        theme_path.to_path_buf(),
        keyboard_path.to_path_buf(),
        key.to_owned(),
    );
    let packed =
        tokio::task::spawn_blocking(move || pack_single_local_item(kind, &key_owned, &tp, &kp))
            .await
            .map_err(|e| CoreError::Other(format!("打包本地条目失败: {e}")))??;
    let Some(packed) = packed else {
        return Ok(UploadStepOutcome::MissingLocal);
    };
    ensure_action_allowed(core, account, require_follow_sync)?;
    let meta = packed.meta();
    let outcome = transport.upload(account, kind, &packed, replaces).await?;
    drop(packed);
    match outcome {
        UploadOutcome::Uploaded { id, updated_at } => {
            record_uploaded_item(account_state, kind, &meta, id, updated_at);
            Ok(UploadStepOutcome::Uploaded)
        }
        UploadOutcome::LimitReached => {
            account_state.full.insert(composite_key(kind, key));
            Ok(UploadStepOutcome::LimitReached)
        }
        UploadOutcome::Conflict => Ok(UploadStepOutcome::Conflict),
    }
}

/// Shared download / clean-update / conflict installer used across sync, toggle-on,
/// explicit download, and profile prefetch. Validates and writes off async threads,
/// and escalates to `resolve_conflict_with_validated` when local content (including
/// `.theme-adjustments.json`) changed while the download was in flight.
#[allow(clippy::too_many_arguments)]
async fn download_and_reconcile_remote(
    core: &Core,
    account: i64,
    kind: CloudItemKind,
    key: &str,
    remote: &RemoteCloudPackage,
    theme_path: &Path,
    keyboard_path: &Path,
    transport: &impl CloudTransport,
    account_state: &mut AccountSyncState,
    conflict: bool,
    expected_local_sha256: Option<&str>,
    changed_local: &mut bool,
    require_follow_sync: bool,
) -> Result<Option<String>, CoreError> {
    ensure_action_allowed(core, account, require_follow_sync)?;
    let bytes = transport.download(account, kind, remote).await?;
    let key_owned = key.to_owned();
    let validated =
        tokio::task::spawn_blocking(move || validate_downloaded_payload(kind, &key_owned, &bytes))
            .await
            .map_err(|e| CoreError::Other(format!("校验云端条目失败: {e}")))??;
    ensure_action_allowed(core, account, require_follow_sync)?;

    if conflict {
        let moved = resolve_conflict_with_validated(
            core,
            account,
            kind,
            key,
            remote,
            validated,
            theme_path,
            keyboard_path,
            account_state,
            changed_local,
            require_follow_sync,
        )
        .await?;
        return Ok(Some(moved));
    }

    let (tp, kp, key_owned, expected_owned) = (
        theme_path.to_path_buf(),
        keyboard_path.to_path_buf(),
        key.to_owned(),
        expected_local_sha256.map(str::to_owned),
    );
    let (outcome, validated) = tokio::task::spawn_blocking(move || {
        let res =
            install_validated_payload(&key_owned, &validated, &tp, &kp, expected_owned.as_deref());
        (res, validated)
    })
    .await
    .map_err(|e| CoreError::Other(format!("写入云端条目失败: {e}")))?;

    match outcome? {
        InstallOutcome::Installed { has_image } => {
            record_synced_remote(account_state, kind, key, remote, has_image);
            *changed_local = true;
            Ok(None)
        }
        InstallOutcome::LocalChanged => {
            // R3: Local quick settings or source changed while download ran -> run conflict rule!
            let moved = resolve_conflict_with_validated(
                core,
                account,
                kind,
                key,
                remote,
                validated,
                theme_path,
                keyboard_path,
                account_state,
                changed_local,
                require_follow_sync,
            )
            .await?;
            Ok(Some(moved))
        }
    }
}

fn build_cloud_items_view(
    kind: CloudItemKind,
    local_map: &BTreeMap<String, LocalItemMeta>,
    cloud_map: &BTreeMap<String, CachedCloudEntry>,
    account_state: &AccountSyncState,
    consent_yes: bool,
    app_version: &str,
) -> Vec<CloudItem> {
    let prefix = format!("{}:", kind.as_str());
    let mut all_keys: BTreeSet<String> = local_map.keys().cloned().collect();
    if consent_yes {
        all_keys.extend(
            cloud_map
                .keys()
                .filter_map(|ck| ck.strip_prefix(&prefix).map(str::to_owned)),
        );
    }
    let mut items = Vec::with_capacity(all_keys.len());
    for key in all_keys {
        let ck = composite_key(kind, &key);
        let local = local_map.get(&key);
        let cloud = consent_yes.then(|| cloud_map.get(&ck)).flatten();
        if let Some(c) = cloud
            && is_remote_skipped(account_state, &ck, &c.sha256, app_version)
        {
            items.push(CloudItem {
                kind: kind.as_str().to_owned(),
                key,
                name: c.name.clone(),
                local: false,
                cloud: true,
                synced: false,
                size: c.size,
                updated_at: c.updated_at.clone(),
                has_image: c.has_image,
                state: "cloudOnly".to_owned(),
            });
            continue;
        }
        let (is_off, is_full) = (
            account_state.off.contains(&ck),
            account_state.full.contains(&ck),
        );
        let (name, size, updated_at, has_image, synced, state) = match (local, cloud) {
            (Some(l), Some(c)) => {
                let (synced, state) = if !consent_yes || is_off {
                    (false, "off")
                } else if l.sha256.eq_ignore_ascii_case(&c.sha256) {
                    (true, "synced")
                } else {
                    (true, "changed")
                };
                (
                    l.name.clone(),
                    l.size,
                    c.updated_at.clone(),
                    l.has_image || c.has_image,
                    synced,
                    state,
                )
            }
            (Some(l), None) => {
                let (synced, state) = if !consent_yes || is_off {
                    (false, "off")
                } else if is_full {
                    (false, "full")
                } else {
                    (true, "changed")
                };
                (l.name.clone(), l.size, None, l.has_image, synced, state)
            }
            (None, Some(c)) => (
                c.name.clone(),
                c.size,
                c.updated_at.clone(),
                c.has_image,
                false,
                "cloudOnly",
            ),
            (None, None) => continue,
        };
        items.push(CloudItem {
            kind: kind.as_str().to_owned(),
            key,
            name,
            local: local.is_some(),
            cloud: cloud.is_some(),
            synced,
            size,
            updated_at,
            has_image,
            state: state.to_owned(),
        });
    }
    items
}

fn build_all_items_from_maps(
    theme_map: &BTreeMap<String, LocalItemMeta>,
    kb_map: &BTreeMap<String, LocalItemMeta>,
    cloud_map: &BTreeMap<String, CachedCloudEntry>,
    account_state: &AccountSyncState,
    consent_yes: bool,
    app_version: &str,
) -> Vec<CloudItem> {
    let mut all = build_cloud_items_view(
        CloudItemKind::Theme,
        theme_map,
        cloud_map,
        account_state,
        consent_yes,
        app_version,
    );
    all.extend(build_cloud_items_view(
        CloudItemKind::Keyboard,
        kb_map,
        cloud_map,
        account_state,
        consent_yes,
        app_version,
    ));
    all
}

/// One conflict rule: the item in the cloud keeps `key`; this device moves its
/// OWN version to a fresh `my.<slug>-<10 hex>` ID, repoints all local references,
/// records a move note ONLY if the item in use was actually moved, and only then
/// writes the cloud version under `key`. Crash-safe between every step.
#[allow(clippy::too_many_arguments)]
async fn resolve_conflict_with_validated(
    core: &Core,
    account: i64,
    kind: CloudItemKind,
    key: &str,
    remote: &RemoteCloudPackage,
    validated: ValidatedCloudPayload,
    theme_path: &Path,
    keyboard_path: &Path,
    account_state: &mut AccountSyncState,
    changed_local: &mut bool,
    require_follow_sync: bool,
) -> Result<String, CoreError> {
    let ck = composite_key(kind, key);
    ensure_action_allowed(core, account, require_follow_sync)?;

    let new_key = match account_state.pending_moves.get(&ck) {
        Some(pending) => pending.new_key.clone(),
        None => {
            let (tp, kp, key_owned) = (
                theme_path.to_path_buf(),
                keyboard_path.to_path_buf(),
                key.to_owned(),
            );
            let allocated = tokio::task::spawn_blocking(move || match kind {
                CloudItemKind::Theme => theme_store::allocate_cloud_move_theme_id(&tp, &key_owned),
                CloudItemKind::Keyboard => {
                    keyboard_store::allocate_cloud_move_keyboard_id(&kp, &key_owned)
                }
            })
            .await
            .map_err(|e| CoreError::Other(format!("分配移动标识失败: {e}")))?
            .map_err(CoreError::Other)?;
            account_state.pending_moves.insert(
                ck.clone(),
                PendingConflictMove {
                    new_key: allocated.clone(),
                    remote_sha256: remote.sha256.clone(),
                },
            );
            save_account_and_cache(core, account, account_state, None, false)?;
            allocated
        }
    };
    if let Some(pending) = account_state.pending_moves.get_mut(&ck) {
        pending.remote_sha256 = remote.sha256.clone();
    }

    // Step 1: Write this device's own version under `new_key` with next free numbered name.
    {
        let (tp, kp, key_owned, new_owned) = (
            theme_path.to_path_buf(),
            keyboard_path.to_path_buf(),
            key.to_owned(),
            new_key.clone(),
        );
        tokio::task::spawn_blocking(move || match kind {
            CloudItemKind::Theme => {
                theme_store::copy_own_theme_to_id(&tp, &key_owned, &new_owned).map(|_| ())
            }
            CloudItemKind::Keyboard => {
                keyboard_store::copy_own_keyboard_to_id(&kp, &key_owned, &new_owned).map(|_| ())
            }
        })
        .await
        .map_err(|e| CoreError::Other(format!("复制本地条目失败: {e}")))?
        .map_err(CoreError::Other)?;
    }
    *changed_local = true;
    #[cfg(test)]
    check_test_conflict_kill(core, ConflictKillPoint::AfterCopy)?;

    // Step 2: Move all local pointers from `key` to `new_key`. Record a move note
    // in `cloud-items-state.json` ONLY when the active item in use was really moved!
    let active_repointed = {
        let (tp, kp, key_owned, new_owned) = (
            theme_path.to_path_buf(),
            keyboard_path.to_path_buf(),
            key.to_owned(),
            new_key.clone(),
        );
        tokio::task::spawn_blocking(move || match kind {
            CloudItemKind::Theme => {
                theme_store::repoint_theme_references(&tp, &key_owned, &new_owned)
            }
            CloudItemKind::Keyboard => {
                keyboard_store::repoint_keyboard_references(&kp, &key_owned, &new_owned)
            }
        })
        .await
        .map_err(|e| CoreError::Other(format!("迁移本地引用失败: {e}")))?
        .map_err(CoreError::Other)?
    };
    let market_kind = match kind {
        CloudItemKind::Theme => market::MarketKind::Theme,
        CloudItemKind::Keyboard => market::MarketKind::Keyboard,
    };
    let _ = market::repoint_installed_local_id(core, market_kind, key, &new_key);

    if active_repointed || scheme_sync::active_setting_matches(core, kind.as_str(), key) {
        let old_alias_key = composite_key(kind, key);
        let canonical_old = account_state
            .move_aliases
            .get(&old_alias_key)
            .cloned()
            .unwrap_or_else(|| key.to_owned());
        account_state
            .move_aliases
            .insert(composite_key(kind, &new_key), canonical_old);
        save_account_and_cache(core, account, account_state, None, false)?;
        scheme_sync::repoint_active_setting_if_matches(core, kind.as_str(), key, &new_key)?;
    }
    #[cfg(test)]
    check_test_conflict_kill(core, ConflictKillPoint::AfterRepoint)?;

    // Step 3: Only now write the cloud version under `key`.
    ensure_action_allowed(core, account, require_follow_sync)?;
    let has_image = {
        let (tp, kp, key_owned) = (
            theme_path.to_path_buf(),
            keyboard_path.to_path_buf(),
            key.to_owned(),
        );
        match tokio::task::spawn_blocking(move || {
            install_validated_payload(&key_owned, &validated, &tp, &kp, None)
        })
        .await
        .map_err(|e| CoreError::Other(format!("写入云端条目失败: {e}")))??
        {
            InstallOutcome::Installed { has_image } => has_image,
            InstallOutcome::LocalChanged => unreachable!(),
        }
    };
    #[cfg(test)]
    check_test_conflict_kill(core, ConflictKillPoint::AfterCloudWrite)?;

    record_synced_remote(account_state, kind, key, remote, has_image);
    save_account_and_cache(core, account, account_state, None, false)?;
    Ok(new_key)
}

pub async fn get_cloud_usage(core: &Core) -> Result<CloudUsage, CoreError> {
    get_cloud_usage_at(core, API_BASE).await
}

pub async fn list_cloud_items(
    core: &Core,
    host: &impl ImeHost,
    kind: &str,
) -> Result<Vec<CloudItem>, CoreError> {
    let kind = CloudItemKind::parse(kind)?;
    let (theme_path, keyboard_path) = host_paths(host)?;
    list_cloud_items_at(core, &theme_path, &keyboard_path, API_BASE, kind).await
}

pub(crate) async fn list_cloud_items_at(
    core: &Core,
    theme_path: &Path,
    keyboard_path: &Path,
    api_base: &str,
    kind: CloudItemKind,
) -> Result<Vec<CloudItem>, CoreError> {
    remember_keyboard_path(core, keyboard_path);
    let _guard = acquire_items_lock(core).await?;
    let mut state_file = load_state_file(core);
    let (local_map, updated_cache, cache_dirty) = scan_kind_blocking(
        kind,
        theme_path,
        keyboard_path,
        std::mem::take(&mut state_file.local_cache),
    )
    .await?;
    state_file.local_cache = updated_cache;
    let app_version = core.env().app_version.as_str();
    let Some(account) = account_id(core) else {
        if cache_dirty {
            let _ = save_state_file(core, &state_file, false);
        }
        return Ok(build_cloud_items_view(
            kind,
            &local_map,
            &BTreeMap::new(),
            &AccountSyncState::default(),
            false,
            app_version,
        ));
    };
    let mut account_state = state_file
        .accounts
        .remove(&account.to_string())
        .unwrap_or_default();
    let consent_yes = cloud_consent(core) == CloudConsent::Yes;
    let mut state_dirty = cache_dirty;
    if consent_yes
        && let Ok(remote_map) = fetch_remote_items_at(core, api_base, kind).await
        && same_account(&core.state(), Some(account))
    {
        update_cached_cloud_for_kind(&mut account_state, kind, &remote_map);
        state_dirty = true;
    }
    if state_dirty {
        state_file
            .accounts
            .insert(account.to_string(), account_state.clone());
        let _ = save_state_file(core, &state_file, true);
    }
    Ok(build_cloud_items_view(
        kind,
        &local_map,
        &account_state.cached_cloud,
        &account_state,
        consent_yes,
        app_version,
    ))
}

pub async fn set_cloud_item_synced(
    core: &Core,
    host: &impl ImeHost,
    kind: &str,
    key: &str,
    synced: bool,
) -> Result<CloudItem, CoreError> {
    let kind = CloudItemKind::parse(kind)?;
    let (theme_path, keyboard_path) = host_paths(host)?;
    let transport = HttpTransport {
        core,
        api_base: API_BASE,
    };
    let item = set_cloud_item_synced_with_transport(
        core,
        &theme_path,
        &keyboard_path,
        &transport,
        kind,
        key,
        synced,
    )
    .await?;
    match kind {
        CloudItemKind::Theme => notify_mobile_dir(host, &theme_path),
        CloudItemKind::Keyboard => notify_mobile_dir(host, &keyboard_path),
    }
    Ok(item)
}

pub(crate) async fn set_cloud_item_synced_with_transport(
    core: &Core,
    theme_path: &Path,
    keyboard_path: &Path,
    transport: &impl CloudTransport,
    kind: CloudItemKind,
    key: &str,
    synced: bool,
) -> Result<CloudItem, CoreError> {
    remember_keyboard_path(core, keyboard_path);
    let _guard = acquire_items_lock(core).await?;
    validate_item_key(kind, key)?;
    let account = require_consented_account(core)?;
    let app_version = core.env().app_version.clone();
    let ck = composite_key(kind, key);
    let mut state_file = load_state_file(core);
    let mut account_state = state_file
        .accounts
        .remove(&account.to_string())
        .unwrap_or_default();
    let remote_map = transport.list(kind).await?;
    update_cached_cloud_for_kind(&mut account_state, kind, &remote_map);

    if let Some(remote) = remote_map.get(key)
        && is_remote_skipped(&account_state, &ck, &remote.sha256, &app_version)
    {
        return Err(CoreError::Other(
            "该云端条目需要更新版 KeyTao 才能读取，已跳过以防覆盖或删除".into(),
        ));
    }

    if !synced {
        if let Some(remote) = remote_map.get(key) {
            transport.delete(account, &remote.id).await?;
        }
        account_state.off.insert(ck.clone());
        account_state.bases.remove(&ck);
        account_state.full.remove(&ck);
        account_state.pending_moves.remove(&ck);
        account_state.cached_cloud.remove(&ck);
        let (local_map, cache, _) = scan_kind_blocking(
            kind,
            theme_path,
            keyboard_path,
            std::mem::take(&mut state_file.local_cache),
        )
        .await?;
        save_account_and_cache(core, account, &account_state, Some(&cache), true)?;
        return build_cloud_items_view(
            kind,
            &local_map,
            &account_state.cached_cloud,
            &account_state,
            true,
            &app_version,
        )
        .into_iter()
        .find(|item| item.key == key)
        .ok_or_else(|| CoreError::Other("条目不存在".into()));
    }

    account_state.off.remove(&ck);
    account_state.deleted_locally.remove(&ck);
    account_state.full.remove(&ck);
    save_account_and_cache(core, account, &account_state, None, false)?;

    let (local_map, mut cache, _) = scan_kind_blocking(
        kind,
        theme_path,
        keyboard_path,
        std::mem::take(&mut state_file.local_cache),
    )
    .await?;
    if let Some(local) = local_map.get(key).cloned() {
        let mut current_remote = remote_map.get(key).cloned();
        for _ in 0..MAX_CONFLICT_RETRIES {
            if let Some(ref remote) = current_remote {
                if !is_remote_metadata_valid(kind, key, remote) {
                    mark_remote_skipped(&mut account_state, &ck, &remote.sha256, &app_version);
                    return Err(CoreError::Other(
                        "该云端条目需要更新版 KeyTao 才能读取".into(),
                    ));
                }
                if local.sha256.eq_ignore_ascii_case(&remote.sha256) {
                    record_synced_remote(&mut account_state, kind, key, remote, local.has_image);
                    break;
                }
                let remote_matches_base = account_state
                    .bases
                    .get(&ck)
                    .is_some_and(|b| b.hash.eq_ignore_ascii_case(&remote.sha256));
                if !remote_matches_base {
                    let mut changed = false;
                    if let Some(moved_key) = download_and_reconcile_remote(
                        core,
                        account,
                        kind,
                        key,
                        remote,
                        theme_path,
                        keyboard_path,
                        transport,
                        &mut account_state,
                        true,
                        None,
                        &mut changed,
                        false,
                    )
                    .await?
                    {
                        let _ = upload_single_local_item(
                            core,
                            account,
                            kind,
                            &moved_key,
                            None,
                            theme_path,
                            keyboard_path,
                            transport,
                            &mut account_state,
                            false,
                        )
                        .await?;
                    }
                    break;
                }
            }
            match upload_single_local_item(
                core,
                account,
                kind,
                key,
                current_remote.as_ref().map(|r| r.id.as_str()),
                theme_path,
                keyboard_path,
                transport,
                &mut account_state,
                false,
            )
            .await?
            {
                UploadStepOutcome::Uploaded
                | UploadStepOutcome::LimitReached
                | UploadStepOutcome::MissingLocal => break,
                UploadStepOutcome::Conflict => {
                    let refreshed = transport.list(kind).await?;
                    update_cached_cloud_for_kind(&mut account_state, kind, &refreshed);
                    current_remote = refreshed.get(key).cloned();
                }
            }
        }
    } else if let Some(remote) = remote_map.get(key) {
        let mut changed = false;
        download_and_reconcile_remote(
            core,
            account,
            kind,
            key,
            remote,
            theme_path,
            keyboard_path,
            transport,
            &mut account_state,
            false,
            None,
            &mut changed,
            false,
        )
        .await?;
    } else {
        return Err(CoreError::Other("未找到本地或云端条目".into()));
    }

    let (local_map, next_cache, _) =
        scan_kind_blocking(kind, theme_path, keyboard_path, cache).await?;
    cache = next_cache;
    save_account_and_cache(core, account, &account_state, Some(&cache), true)?;
    build_cloud_items_view(
        kind,
        &local_map,
        &account_state.cached_cloud,
        &account_state,
        true,
        &app_version,
    )
    .into_iter()
    .find(|item| item.key == key)
    .ok_or_else(|| CoreError::Other("条目不存在".into()))
}

pub async fn download_cloud_item(
    core: &Core,
    host: &impl ImeHost,
    kind: &str,
    key: &str,
) -> Result<CloudItem, CoreError> {
    let kind = CloudItemKind::parse(kind)?;
    let (theme_path, keyboard_path) = host_paths(host)?;
    let transport = HttpTransport {
        core,
        api_base: API_BASE,
    };
    let item = download_cloud_item_with_transport(
        core,
        &theme_path,
        &keyboard_path,
        &transport,
        kind,
        key,
    )
    .await?;
    match kind {
        CloudItemKind::Theme => notify_mobile_dir(host, &theme_path),
        CloudItemKind::Keyboard => notify_mobile_dir(host, &keyboard_path),
    }
    Ok(item)
}

pub(crate) async fn download_cloud_item_with_transport(
    core: &Core,
    theme_path: &Path,
    keyboard_path: &Path,
    transport: &impl CloudTransport,
    kind: CloudItemKind,
    key: &str,
) -> Result<CloudItem, CoreError> {
    remember_keyboard_path(core, keyboard_path);
    let _guard = acquire_items_lock(core).await?;
    validate_item_key(kind, key)?;
    let account = require_consented_account(core)?;
    let app_version = core.env().app_version.clone();
    let mut state_file = load_state_file(core);
    let mut account_state = state_file
        .accounts
        .remove(&account.to_string())
        .unwrap_or_default();
    let remote_map = transport.list(kind).await?;
    update_cached_cloud_for_kind(&mut account_state, kind, &remote_map);
    let remote = remote_map
        .get(key)
        .ok_or_else(|| CoreError::Other("云端条目不存在".into()))?;
    if !is_remote_metadata_valid(kind, key, remote) {
        return Err(CoreError::Other(
            "云端条目元数据无效或超出当前版本限制".into(),
        ));
    }
    let mut changed = false;
    download_and_reconcile_remote(
        core,
        account,
        kind,
        key,
        remote,
        theme_path,
        keyboard_path,
        transport,
        &mut account_state,
        false,
        None,
        &mut changed,
        false,
    )
    .await?;
    let (local_map, cache, _) = scan_kind_blocking(
        kind,
        theme_path,
        keyboard_path,
        std::mem::take(&mut state_file.local_cache),
    )
    .await?;
    save_account_and_cache(core, account, &account_state, Some(&cache), true)?;
    build_cloud_items_view(
        kind,
        &local_map,
        &account_state.cached_cloud,
        &account_state,
        true,
        &app_version,
    )
    .into_iter()
    .find(|item| item.key == key)
    .ok_or_else(|| CoreError::Other("下载完成后未找到本地条目".into()))
}

pub async fn delete_cloud_item(
    core: &Core,
    host: &impl ImeHost,
    kind: &str,
    key: &str,
) -> Result<(), CoreError> {
    let kind = CloudItemKind::parse(kind)?;
    let (theme_path, keyboard_path) = host_paths(host)?;
    let transport = HttpTransport {
        core,
        api_base: API_BASE,
    };
    delete_cloud_item_with_transport(core, &theme_path, &keyboard_path, &transport, kind, key).await
}

pub(crate) async fn delete_cloud_item_with_transport(
    core: &Core,
    theme_path: &Path,
    keyboard_path: &Path,
    transport: &impl CloudTransport,
    kind: CloudItemKind,
    key: &str,
) -> Result<(), CoreError> {
    remember_keyboard_path(core, keyboard_path);
    let _guard = acquire_items_lock(core).await?;
    validate_item_key(kind, key)?;
    let account = require_consented_account(core)?;
    let app_version = core.env().app_version.clone();
    let ck = composite_key(kind, key);
    let mut state_file = load_state_file(core);
    let mut account_state = state_file
        .accounts
        .remove(&account.to_string())
        .unwrap_or_default();
    let remote_map = transport.list(kind).await?;
    if let Some(remote) = remote_map.get(key) {
        if is_remote_skipped(&account_state, &ck, &remote.sha256, &app_version) {
            return Err(CoreError::Other(
                "该云端条目需要更新版 KeyTao 才能读取，已跳过以防删除".into(),
            ));
        }
        transport.delete(account, &remote.id).await?;
    }
    account_state.bases.remove(&ck);
    account_state.full.remove(&ck);
    account_state.pending_moves.remove(&ck);
    account_state.skipped_remote.remove(&ck);
    account_state.cached_cloud.remove(&ck);
    let (local_map, cache, _) = scan_kind_blocking(
        kind,
        theme_path,
        keyboard_path,
        std::mem::take(&mut state_file.local_cache),
    )
    .await?;
    if local_map.contains_key(key) {
        account_state.off.insert(ck);
    } else {
        account_state.off.remove(&ck);
        account_state.deleted_locally.remove(&ck);
    }
    save_account_and_cache(core, account, &account_state, Some(&cache), true)
}

pub async fn sync_cloud_items(
    core: &Core,
    host: &impl ImeHost,
    force: bool,
) -> Result<CloudItemsSyncResult, CoreError> {
    let (theme_path, keyboard_path) = host_paths(host)?;
    let transport = HttpTransport {
        core,
        api_base: API_BASE,
    };
    let result = sync_cloud_items_with_transport(
        core,
        &theme_path,
        &keyboard_path,
        &transport,
        force,
        now_epoch_ms(),
    )
    .await?;
    if result.themes_changed {
        notify_mobile_dir(host, &theme_path);
    }
    if result.keyboards_changed {
        notify_mobile_dir(host, &keyboard_path);
    }
    Ok(result)
}

struct KindSyncOutcome {
    incomplete: bool,
    changed_local: bool,
    local_map: BTreeMap<String, LocalItemMeta>,
}

#[cfg(test)]
pub(crate) async fn sync_cloud_items_at(
    core: &Core,
    theme_path: &Path,
    keyboard_path: &Path,
    api_base: &str,
    force: bool,
    now_ms: u64,
) -> Result<CloudItemsSyncResult, CoreError> {
    let transport = HttpTransport { core, api_base };
    sync_cloud_items_with_transport(core, theme_path, keyboard_path, &transport, force, now_ms)
        .await
}

#[cfg(test)]
pub(crate) async fn set_cloud_item_synced_at(
    core: &Core,
    theme_path: &Path,
    keyboard_path: &Path,
    api_base: &str,
    kind: CloudItemKind,
    key: &str,
    synced: bool,
) -> Result<CloudItem, CoreError> {
    let transport = HttpTransport { core, api_base };
    set_cloud_item_synced_with_transport(
        core,
        theme_path,
        keyboard_path,
        &transport,
        kind,
        key,
        synced,
    )
    .await
}

pub(crate) async fn sync_cloud_items_with_transport(
    core: &Core,
    theme_path: &Path,
    keyboard_path: &Path,
    transport: &impl CloudTransport,
    force: bool,
    now_ms: u64,
) -> Result<CloudItemsSyncResult, CoreError> {
    remember_keyboard_path(core, keyboard_path);
    let _guard = acquire_items_lock(core).await?;
    let app_version = core.env().app_version.clone();
    let mut state_file = load_state_file(core);

    // One stat-cached metadata scan off the async threads per run!
    let (theme_map, kb_map, updated_cache, cache_dirty) = scan_both_blocking(
        theme_path,
        keyboard_path,
        std::mem::take(&mut state_file.local_cache),
    )
    .await?;
    state_file.local_cache = updated_cache;

    let Some(account) = account_id(core) else {
        if cache_dirty {
            let _ = save_state_file(core, &state_file, false);
        }
        return Ok(CloudItemsSyncResult {
            items: build_all_items_from_maps(
                &theme_map,
                &kb_map,
                &BTreeMap::new(),
                &AccountSyncState::default(),
                false,
                &app_version,
            ),
            ..Default::default()
        });
    };

    let mut account_state = state_file
        .accounts
        .remove(&account.to_string())
        .unwrap_or_default();
    let consent_yes = cloud_consent(core) == CloudConsent::Yes;
    let follow_sync = core.state().follow_account_sync;
    let local_fingerprint = compute_local_fingerprint_from_maps(&theme_map, &kb_map);
    let throttled = !force
        && account_state.last_sync_epoch_ms.is_some_and(|last_ms| {
            now_ms.saturating_sub(last_ms) < MIN_AUTO_SYNC_INTERVAL_MS
                && account_state.last_local_fingerprint.as_deref()
                    == Some(local_fingerprint.as_str())
        });
    if !consent_yes || !follow_sync || throttled {
        if cache_dirty {
            state_file
                .accounts
                .insert(account.to_string(), account_state.clone());
            let _ = save_state_file(core, &state_file, false);
        }
        return Ok(CloudItemsSyncResult {
            items: build_all_items_from_maps(
                &theme_map,
                &kb_map,
                &account_state.cached_cloud,
                &account_state,
                consent_yes,
                &app_version,
            ),
            ..Default::default()
        });
    }

    // Before the first request: another account must be asked even if this run is cut off.
    crate::input_memory::record_synced_account(core, account).map_err(CoreError::Other)?;
    let mut local_cache = state_file.local_cache;
    let theme_res = match sync_kind_with_transport(
        core,
        account,
        CloudItemKind::Theme,
        theme_path,
        keyboard_path,
        transport,
        &mut account_state,
        &mut local_cache,
        theme_map,
    )
    .await
    {
        Ok(res) => res,
        Err(err) if is_sync_stopped(&err) => {
            let (cur_themes, cur_kbs, cur_cache, _) =
                scan_both_blocking(theme_path, keyboard_path, local_cache).await?;
            let _ = save_account_and_cache(core, account, &account_state, Some(&cur_cache), false);
            return Ok(CloudItemsSyncResult {
                items: build_all_items_from_maps(
                    &cur_themes,
                    &cur_kbs,
                    &account_state.cached_cloud,
                    &account_state,
                    cloud_consent(core) == CloudConsent::Yes,
                    &app_version,
                ),
                ..Default::default()
            });
        }
        Err(err) => return Err(err),
    };
    let kb_res = match sync_kind_with_transport(
        core,
        account,
        CloudItemKind::Keyboard,
        theme_path,
        keyboard_path,
        transport,
        &mut account_state,
        &mut local_cache,
        kb_map,
    )
    .await
    {
        Ok(res) => res,
        Err(err) if is_sync_stopped(&err) => {
            let (cur_themes, cur_kbs, cur_cache, _) =
                scan_both_blocking(theme_path, keyboard_path, local_cache).await?;
            let _ = save_account_and_cache(core, account, &account_state, Some(&cur_cache), false);
            return Ok(CloudItemsSyncResult {
                items: build_all_items_from_maps(
                    &cur_themes,
                    &cur_kbs,
                    &account_state.cached_cloud,
                    &account_state,
                    cloud_consent(core) == CloudConsent::Yes,
                    &app_version,
                ),
                themes_changed: theme_res.changed_local,
                keyboards_changed: false,
            });
        }
        Err(err) => return Err(err),
    };

    if !theme_res.incomplete && !kb_res.incomplete {
        account_state.last_sync_epoch_ms = Some(now_ms);
        account_state.last_local_fingerprint = Some(compute_local_fingerprint_from_maps(
            &theme_res.local_map,
            &kb_res.local_map,
        ));
    }
    save_account_and_cache(core, account, &account_state, Some(&local_cache), true)?;

    let items = build_all_items_from_maps(
        &theme_res.local_map,
        &kb_res.local_map,
        &account_state.cached_cloud,
        &account_state,
        true,
        &app_version,
    );
    Ok(CloudItemsSyncResult {
        items,
        themes_changed: theme_res.changed_local,
        keyboards_changed: kb_res.changed_local,
    })
}

#[allow(clippy::too_many_arguments)]
async fn sync_kind_with_transport(
    core: &Core,
    account: i64,
    kind: CloudItemKind,
    theme_path: &Path,
    keyboard_path: &Path,
    transport: &impl CloudTransport,
    account_state: &mut AccountSyncState,
    local_cache: &mut LocalScanCache,
    initial_local_map: BTreeMap<String, LocalItemMeta>,
) -> Result<KindSyncOutcome, CoreError> {
    let prefix = format!("{}:", kind.as_str());
    let app_version = core.env().app_version.clone();
    let (mut changed_local, mut incomplete) = (false, false);
    let mut initial_map = Some(initial_local_map);

    let mut final_local_map = BTreeMap::new();
    for _ in 0..MAX_CONFLICT_RETRIES {
        ensure_action_allowed(core, account, true)?;
        let remote_map = transport.list(kind).await?;
        ensure_action_allowed(core, account, true)?;
        update_cached_cloud_for_kind(account_state, kind, &remote_map);
        let mut local_map = match initial_map.take() {
            Some(map) => map,
            None => {
                let (map, next_cache, _) = scan_kind_blocking(
                    kind,
                    theme_path,
                    keyboard_path,
                    std::mem::take(local_cache),
                )
                .await?;
                *local_cache = next_cache;
                map
            }
        };

        // Pre-validate remote metadata: mark invalid/oversized/disallowed-key entries skipped
        // without aborting any other item; clear stale skips if hash or App version changed.
        for (key, remote) in &remote_map {
            let ck = composite_key(kind, key);
            if !is_remote_skipped(account_state, &ck, &remote.sha256, &app_version) {
                account_state.skipped_remote.remove(&ck);
                if !is_remote_metadata_valid(kind, key, remote) {
                    tracing::warn!(kind = kind.as_str(), %key, size = remote.size, "Skipping cloud item with unsupported metadata or disallowed key");
                    mark_remote_skipped(account_state, &ck, &remote.sha256, &app_version);
                }
            }
        }

        // 1. Clean up metadata for keys absent from both local and cloud.
        let known_keys: BTreeSet<String> = account_state
            .bases
            .keys()
            .chain(account_state.off.iter())
            .chain(account_state.deleted_locally.keys())
            .chain(account_state.full.iter())
            .chain(account_state.pending_moves.keys())
            .chain(account_state.skipped_remote.keys())
            .filter_map(|k| k.strip_prefix(&prefix).map(str::to_owned))
            .collect();
        for key in known_keys {
            let ck = composite_key(kind, &key);
            if !remote_map.contains_key(&key) {
                account_state.skipped_remote.remove(&ck);
            }
            if !local_map.contains_key(&key) && !remote_map.contains_key(&key) {
                account_state.bases.remove(&ck);
                account_state.off.remove(&ck);
                account_state.deleted_locally.remove(&ck);
                account_state.full.remove(&ck);
                account_state.pending_moves.remove(&ck);
            }
        }

        // 2. Download brand-new cloud items FIRST (never resurrect locally-deleted items).
        let mut step2_downloaded = false;
        for (key, remote) in remote_map
            .iter()
            .filter(|(k, _)| !local_map.contains_key(*k))
        {
            let ck = composite_key(kind, key);
            if is_remote_skipped(account_state, &ck, &remote.sha256, &app_version)
                || account_state.deleted_locally.contains_key(&ck)
            {
                continue;
            }
            if account_state.off.remove(&ck) || account_state.bases.remove(&ck).is_some() {
                account_state.full.remove(&ck);
                account_state.pending_moves.remove(&ck);
                account_state
                    .deleted_locally
                    .insert(ck, remote.sha256.clone());
                continue;
            }
            match download_and_reconcile_remote(
                core,
                account,
                kind,
                key,
                remote,
                theme_path,
                keyboard_path,
                transport,
                account_state,
                false,
                None,
                &mut changed_local,
                true,
            )
            .await
            {
                Ok(_) => {
                    step2_downloaded = true;
                    save_account_and_cache(core, account, account_state, None, false)?;
                }
                Err(err) if is_fatal_item_error(&err, false) => return Err(err),
                Err(err) => {
                    tracing::warn!(%err, kind = kind.as_str(), %key, "Skipping unreadable cloud item");
                    mark_remote_skipped(account_state, &ck, &remote.sha256, &app_version);
                    save_account_and_cache(core, account, account_state, None, false)?;
                }
            }
        }

        if step2_downloaded {
            let (map, next_cache, _) =
                scan_kind_blocking(kind, theme_path, keyboard_path, std::mem::take(local_cache))
                    .await?;
            *local_cache = next_cache;
            local_map = map;
        }

        // 3. Detect items switched off on another device (local present, base present, cloud absent).
        for key in local_map.keys().filter(|k| !remote_map.contains_key(*k)) {
            let ck = composite_key(kind, key);
            if !account_state.off.contains(&ck) && account_state.bases.remove(&ck).is_some() {
                account_state.full.remove(&ck);
                account_state.pending_moves.remove(&ck);
                account_state.off.insert(ck);
            }
        }

        // 4. Reconcile items present on both sides: identical, clean update, or conflict.
        let both_keys: Vec<String> = local_map
            .keys()
            .filter(|k| remote_map.contains_key(*k))
            .cloned()
            .collect();
        let (mut updates_to_upload, mut kind_full, mut needs_retry) = (Vec::new(), false, false);
        let mut step4_changed = false;

        for key in both_keys {
            let ck = composite_key(kind, &key);
            let (Some(local), Some(remote)) = (local_map.get(&key).cloned(), remote_map.get(&key))
            else {
                continue;
            };
            if is_remote_skipped(account_state, &ck, &remote.sha256, &app_version) {
                continue;
            }
            account_state.deleted_locally.remove(&ck);
            if account_state.off.contains(&ck) {
                continue;
            }
            if local.sha256.eq_ignore_ascii_case(&remote.sha256) {
                record_synced_remote(account_state, kind, &key, remote, local.has_image);
                continue;
            }
            // Crash-recovery check: if Step 3 already wrote `pending.remote_sha256` before a kill,
            // treat that hash as our base so a newer cloud edit comes down cleanly without another copy.
            let mut force_conflict = false;
            if let Some(pending) = account_state.pending_moves.get(&ck).cloned() {
                if local.sha256.eq_ignore_ascii_case(&pending.remote_sha256) {
                    account_state.pending_moves.remove(&ck);
                    account_state.bases.insert(
                        ck.clone(),
                        ItemBase {
                            hash: pending.remote_sha256,
                            cloud_id: None,
                            updated_at: None,
                        },
                    );
                } else {
                    force_conflict = true;
                }
            }
            let base_hash = account_state.bases.get(&ck).map(|b| b.hash.as_str());
            let local_matches_base =
                !force_conflict && base_hash.is_some_and(|b| b.eq_ignore_ascii_case(&local.sha256));
            let remote_matches_base = !force_conflict
                && base_hash.is_some_and(|b| b.eq_ignore_ascii_case(&remote.sha256));

            if !local_matches_base && remote_matches_base {
                updates_to_upload.push(key);
                continue;
            }
            let is_conflict = !(local_matches_base && !remote_matches_base);
            let expected_sha = (!is_conflict).then_some(local.sha256.as_str());
            match download_and_reconcile_remote(
                core,
                account,
                kind,
                &key,
                remote,
                theme_path,
                keyboard_path,
                transport,
                account_state,
                is_conflict,
                expected_sha,
                &mut changed_local,
                true,
            )
            .await
            {
                Ok(_) => {
                    step4_changed = true;
                    save_account_and_cache(core, account, account_state, None, false)?;
                }
                Err(err) if is_fatal_item_error(&err, false) => return Err(err),
                Err(err) => {
                    tracing::warn!(%err, kind = kind.as_str(), %key, "Skipping unreadable cloud item during reconciliation");
                    mark_remote_skipped(account_state, &ck, &remote.sha256, &app_version);
                    save_account_and_cache(core, account, account_state, None, false)?;
                }
            }
        }

        if step4_changed {
            let (map, next_cache, _) =
                scan_kind_blocking(kind, theme_path, keyboard_path, std::mem::take(local_cache))
                    .await?;
            *local_cache = next_cache;
            local_map = map;
        }

        // 5. Upload updates for existing cloud items (updates always succeed even at limit).
        for key in updates_to_upload {
            let Some(remote) = remote_map.get(&key) else {
                continue;
            };
            let ck = composite_key(kind, &key);
            if is_remote_skipped(account_state, &ck, &remote.sha256, &app_version) {
                continue;
            }
            match upload_single_local_item(
                core,
                account,
                kind,
                &key,
                Some(&remote.id),
                theme_path,
                keyboard_path,
                transport,
                account_state,
                true,
            )
            .await
            {
                Ok(UploadStepOutcome::Uploaded) => {
                    save_account_and_cache(core, account, account_state, None, false)?;
                }
                Ok(UploadStepOutcome::Conflict) => {
                    needs_retry = true;
                }
                Ok(UploadStepOutcome::LimitReached | UploadStepOutcome::MissingLocal) => {}
                Err(err) if is_fatal_item_error(&err, true) => return Err(err),
                Err(err) => {
                    tracing::warn!(%err, kind = kind.as_str(), %key, "Skipping local item that failed to upload update");
                }
            }
        }

        // 6. Upload brand-new local items (including conflict-moved copies), newest first.
        let mut new_local: Vec<LocalItemMeta> = local_map
            .values()
            .filter(|item| {
                let ck = composite_key(kind, &item.key);
                !remote_map.contains_key(&item.key)
                    && !account_state.off.contains(&ck)
                    && !account_state.bases.contains_key(&ck)
            })
            .cloned()
            .collect();
        new_local.sort_by(|a, b| {
            b.modified_epoch_ms
                .cmp(&a.modified_epoch_ms)
                .then_with(|| a.key.cmp(&b.key))
        });

        for item in new_local {
            let ck = composite_key(kind, &item.key);
            if kind_full {
                account_state.full.insert(ck);
                continue;
            }
            match upload_single_local_item(
                core,
                account,
                kind,
                &item.key,
                None,
                theme_path,
                keyboard_path,
                transport,
                account_state,
                true,
            )
            .await
            {
                Ok(UploadStepOutcome::Uploaded) => {
                    save_account_and_cache(core, account, account_state, None, false)?;
                }
                Ok(UploadStepOutcome::LimitReached) => {
                    kind_full = true;
                }
                Ok(UploadStepOutcome::Conflict) => {
                    needs_retry = true;
                }
                Ok(UploadStepOutcome::MissingLocal) => {}
                Err(err) if is_fatal_item_error(&err, true) => return Err(err),
                Err(err) => {
                    tracing::warn!(%err, kind = kind.as_str(), key = %item.key, "Skipping new local item that failed to upload");
                }
            }
        }

        incomplete = needs_retry;
        final_local_map = local_map;
        if !needs_retry {
            break;
        }
    }
    Ok(KindSyncOutcome {
        incomplete,
        changed_local,
        local_map: final_local_map,
    })
}

/// Download any missing own theme or keyboard (including missing `#variant` on an
/// already-installed own keyboard) referenced by an incoming profile BEFORE the
/// profile's `look` / active keyboard is applied.
pub(crate) async fn download_missing_profile_items_at(
    core: &Core,
    offer_settings: &Value,
    theme_path: &Path,
    keyboard_path: &Path,
    api_base: &str,
) {
    remember_keyboard_path(core, keyboard_path);
    let Ok(account) = require_consented_account(core) else {
        return;
    };
    let missing_theme = offer_settings
        .pointer("/ime_ui/theme_id")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|id| {
            !id.is_empty()
                && !theme_store::is_built_in_theme_id(id)
                && validate_item_key(CloudItemKind::Theme, id).is_ok()
                && !theme_store::is_own_theme_installed(theme_path, id)
        })
        .map(str::to_owned);
    let missing_keyboard = offer_settings
        .pointer("/android/active_keyboard")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|raw| {
            let base_id = raw.split('#').next().unwrap_or("");
            !base_id.is_empty()
                && !keyboard_store::is_built_in_keyboard_id(base_id)
                && validate_item_key(CloudItemKind::Keyboard, base_id).is_ok()
                && !keyboard_store::is_own_keyboard_installed(keyboard_path, raw)
        })
        .and_then(|raw| raw.split('#').next())
        .map(str::to_owned);
    if missing_theme.is_none() && missing_keyboard.is_none() {
        return;
    }

    let Ok(_guard) = acquire_items_lock(core).await else {
        return;
    };
    let transport = HttpTransport { core, api_base };
    let app_version = core.env().app_version.clone();
    let mut state_file = load_state_file(core);
    let mut account_state = state_file
        .accounts
        .remove(&account.to_string())
        .unwrap_or_default();
    let mut local_cache = state_file.local_cache;
    let mut changed_state = false;

    for (kind, maybe_key) in [
        (CloudItemKind::Theme, missing_theme),
        (CloudItemKind::Keyboard, missing_keyboard),
    ] {
        let Some(key) = maybe_key else { continue };
        let ck = composite_key(kind, &key);
        if account_state.deleted_locally.contains_key(&ck) {
            continue;
        }
        let Ok(remote_map) = transport.list(kind).await else {
            continue;
        };
        update_cached_cloud_for_kind(&mut account_state, kind, &remote_map);
        let Some(remote) = remote_map.get(&key).cloned() else {
            continue;
        };
        if is_remote_skipped(&account_state, &ck, &remote.sha256, &app_version)
            || !is_remote_metadata_valid(kind, &key, &remote)
        {
            continue;
        }

        let (local_map, next_cache, _) = match scan_kind_blocking(
            kind,
            theme_path,
            keyboard_path,
            std::mem::take(&mut local_cache),
        )
        .await
        {
            Ok(v) => v,
            Err(_) => continue,
        };
        local_cache = next_cache;
        let local_entry = local_map.get(&key);
        let needs_conflict_move = local_entry.is_some_and(|local| {
            let local_matches_base = account_state
                .bases
                .get(&ck)
                .is_some_and(|b| b.hash.eq_ignore_ascii_case(&local.sha256));
            !local_matches_base && !local.sha256.eq_ignore_ascii_case(&remote.sha256)
        });
        let expected_sha = (!needs_conflict_move)
            .then(|| local_entry.map(|l| l.sha256.as_str()))
            .flatten();
        let mut changed = false;
        match download_and_reconcile_remote(
            core,
            account,
            kind,
            &key,
            &remote,
            theme_path,
            keyboard_path,
            &transport,
            &mut account_state,
            needs_conflict_move,
            expected_sha,
            &mut changed,
            false,
        )
        .await
        {
            Ok(_) => changed_state = true,
            Err(error) => {
                tracing::warn!(%error, kind = kind.as_str(), %key, "Failed to prefetch cloud item before profile apply")
            }
        }
    }
    if changed_state {
        let _ = save_account_and_cache(core, account, &account_state, Some(&local_cache), true);
    }
}
