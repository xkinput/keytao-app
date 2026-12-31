//! Input memory (next-word habits + Rime learned words) cloud sync, consent,
//! mailbox exchange, clear, and reminders.
//!
//! Privacy invariant: NEVER log or include word text, codes, or document
//! contents in logs, error strings, or diagnostic exports.

mod format;
mod state;

pub(crate) use format::{
    LearnedWord, MAX_GZIP_BYTES, MemoryDocError, MemoryDocument, format_rfc3339_utc,
    format_rime_snapshot, parse_rime_snapshot,
};
pub use state::{
    InputMemoryState, answer_cloud_consent, dismiss_input_memory_reminder, get_input_memory_state,
    set_input_memory_enabled,
};
#[cfg(test)]
pub(crate) use state::{
    CONSENT_NONE, MEMORY_NOTICE_FILE, MEMORY_STATE_FILE, reminder_step_for_count,
    update_memory_notice,
};
pub(crate) use state::{
    CONSENT_ASK, CONSENT_NO, CONSENT_YES, InputMemoryRuntime, cloud_consent_for_account,
    on_account_changed, on_follow_account_sync_changed, on_startup_init, record_synced_account,
};

use crate::{Core, account::ApiClient, ime_host::ImeHost};
use format::{build_delta_import_parts, format_dee, parse_http_date};
use keytao_core::{
    input_habits::{DEFAULT_MAX_PAIRS, HabitStore, InputHabitsSettings, unix_now_secs},
    is_valid_user_dict_name, memory_mailbox,
};
use serde::Deserialize;
use state::{
    AccountSyncState, LastSyncStamp, PackageWordsMeta, active_package_key, build_state,
    clear_words_cache, effective_consent, load_persisted, load_words_cache, read_habits_file_stamp,
    save_words_cache, should_clear_cloud, sync_mailbox_on_marker, with_persisted_lock,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

pub(crate) const SYNC_MIN_INTERVAL_SECS: u64 = 10 * 60;
pub(crate) const SYNC_RETRY_INTERVAL_SECS: u64 = 60;
pub(crate) const CONFLICT_MAX_RETRIES: usize = 3;

pub async fn sync_input_memory(
    core: &Core,
    host: impl ImeHost + Clone,
    force: bool,
) -> Result<InputMemoryState, String> {
    sync_input_memory_at(
        core,
        host,
        force,
        crate::account::API_BASE,
        DEFAULT_MAX_PAIRS,
        true,
    )
    .await
}

pub async fn clear_input_memory(
    core: &Core,
    host: impl ImeHost + Clone,
) -> Result<InputMemoryState, String> {
    clear_input_memory_at(core, host, crate::account::API_BASE, true).await
}

#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct ServerMemoryMeta {
    #[serde(default)]
    revision: u64,
    #[serde(default)]
    count: u32,
    #[serde(default)]
    bytes: u64,
    #[serde(default)]
    updated_at: Option<String>,
    #[serde(default)]
    cleared_at: Option<u64>,
    #[serde(default)]
    limit: u32,
    #[serde(default)]
    allowed: u32,
}

impl ServerMemoryMeta {
    fn effective_allowed(&self) -> usize {
        self.allowed.max(self.limit).max(self.count) as usize
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ServerTooLargeBody {
    #[serde(default)]
    allowed: u32,
    #[serde(default)]
    limit: u32,
}

enum PutOutcome {
    Ok(ServerMemoryMeta),
    Conflict,
    TooLarge(Option<usize>),
}

async fn send_memory_request(
    core: &Core,
    api_base: &str,
    account_id: i64,
    method: reqwest::Method,
    path: &str,
    headers: &[(&str, String)],
    body: Option<Vec<u8>>,
    timeout: Duration,
) -> Result<reqwest::Response, String> {
    ApiClient::for_account(core, api_base, account_id)
        .send_bytes(method, path, headers, body, timeout)
        .await
        .map_err(|e| {
            if e.to_string().contains("登录") {
                "请先登录 KeyTao 账号".into()
            } else {
                "记忆同步网络请求失败".into()
            }
        })
}

async fn fetch_memory_meta(
    core: &Core,
    api_base: &str,
    account_id: i64,
) -> Result<(ServerMemoryMeta, Option<u64>), String> {
    let resp = send_memory_request(
        core,
        api_base,
        account_id,
        reqwest::Method::GET,
        "/api/user/input-memory",
        &[],
        None,
        Duration::from_secs(15),
    )
    .await?;
    if !resp.status().is_success() {
        return Err(format!(
            "获取记忆状态失败 (HTTP {})",
            resp.status().as_u16()
        ));
    }
    let server_now = resp
        .headers()
        .get(reqwest::header::DATE)
        .and_then(|v| v.to_str().ok())
        .and_then(parse_http_date);
    let meta = resp
        .json::<ServerMemoryMeta>()
        .await
        .map_err(|_| "解析记忆状态失败".to_string())?;
    Ok((meta, server_now))
}

async fn fetch_memory_content(
    core: &Core,
    api_base: &str,
    account_id: i64,
) -> Result<Option<(Vec<u8>, u64)>, String> {
    let mut resp = send_memory_request(
        core,
        api_base,
        account_id,
        reqwest::Method::GET,
        "/api/user/input-memory/content",
        &[],
        None,
        Duration::from_secs(30),
    )
    .await?;
    if resp.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(None);
    }
    if !resp.status().is_success() {
        return Err(format!("下载记忆失败 (HTTP {})", resp.status().as_u16()));
    }
    let rev = resp
        .headers()
        .get("X-Memory-Revision")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let mut buf = Vec::new();
    while let Some(chunk) = resp
        .chunk()
        .await
        .map_err(|_| "读取云端记忆内容失败".to_string())?
    {
        if buf.len().saturating_add(chunk.len()) > MAX_GZIP_BYTES {
            return Err("云端记忆体积超限".into());
        }
        buf.extend_from_slice(&chunk);
    }
    Ok(Some((buf, rev)))
}

async fn put_memory_content(
    core: &Core,
    api_base: &str,
    account_id: i64,
    base_rev: u64,
    gz_body: Vec<u8>,
) -> Result<PutOutcome, String> {
    let headers = [
        ("X-Memory-Base", base_rev.to_string()),
        ("Content-Type", "application/gzip".into()),
    ];
    let resp = send_memory_request(
        core,
        api_base,
        account_id,
        reqwest::Method::PUT,
        "/api/user/input-memory/content",
        &headers,
        Some(gz_body),
        Duration::from_secs(30),
    )
    .await?;
    match resp.status() {
        s if s.is_success() => Ok(PutOutcome::Ok(
            resp.json()
                .await
                .map_err(|_| "解析上传响应失败".to_string())?,
        )),
        reqwest::StatusCode::CONFLICT => Ok(PutOutcome::Conflict),
        reqwest::StatusCode::PAYLOAD_TOO_LARGE => Ok(PutOutcome::TooLarge(
            resp.json::<ServerTooLargeBody>()
                .await
                .ok()
                .map(|b| b.allowed.max(b.limit) as usize)
                .filter(|&v| v > 0),
        )),
        s => Err(format!("上传记忆失败 (HTTP {})", s.as_u16())),
    }
}

async fn send_delete_memory(
    core: &Core,
    api_base: &str,
    account_id: i64,
) -> Result<ServerMemoryMeta, String> {
    let resp = send_memory_request(
        core,
        api_base,
        account_id,
        reqwest::Method::DELETE,
        "/api/user/input-memory",
        &[],
        None,
        Duration::from_secs(15),
    )
    .await?;
    if !resp.status().is_success() {
        return Err(format!(
            "清空云端记忆失败 (HTTP {})",
            resp.status().as_u16()
        ));
    }
    resp.json().await.map_err(|_| "解析清空响应失败".into())
}

struct SyncingGuard<'a>(&'a AtomicBool);
impl Drop for SyncingGuard<'_> {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

/// Private scratch directory: ALWAYS deleted on drop, including after any error.
struct ScratchDir(PathBuf);
impl Drop for ScratchDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn set_last_error(core: &Core, error: Option<String>) {
    *core
        .input_memory
        .last_error
        .lock()
        .unwrap_or_else(|e| e.into_inner()) = error;
}

fn set_last_error_for_account(core: &Core, account_id: i64, error: String) {
    if core.state().authenticated_account_id() == Some(account_id) {
        set_last_error(core, Some(error));
    }
}

/// Gate checked before writing habits, writing into `in/`, updating persisted
/// sync metadata, or uploading to the cloud.
fn can_publish_memory(core: &Core, root: &Path, account_id: i64, start_epoch: u64) -> bool {
    let st = core.state();
    core.input_memory.stop_epoch.load(Ordering::Acquire) == start_epoch
        && st.authenticated_account_id() == Some(account_id)
        && st.follow_account_sync
        && InputHabitsSettings::read(root).enabled
        && memory_mailbox::is_enabled(root)
        && !memory_mailbox::clear_exists(root)
        && effective_consent(&load_persisted(core), account_id, st.follow_account_sync)
            == CONSENT_YES
}

struct SyncCleanStamp {
    habits_stamp: Option<String>,
    pkg_key: String,
    snapshot_id: Option<String>,
}

fn record_account_meta(
    acct: &mut AccountSyncState,
    meta: &ServerMemoryMeta,
    now_secs: u64,
    force_zero: bool,
    clean_stamp: Option<SyncCleanStamp>,
) {
    acct.revision = meta.revision;
    acct.cloud_count = Some(if force_zero { 0 } else { meta.count });
    acct.last_synced_at = meta
        .updated_at
        .as_deref()
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| Some(format_rfc3339_utc(now_secs)));
    acct.last_synced_unix_secs = now_secs;
    if let Some(cleared) = meta.cleared_at {
        acct.last_seen_cleared_at = Some(
            acct.last_seen_cleared_at
                .map_or(cleared, |prev| prev.max(cleared)),
        );
        acct.last_seen_cleared_revision = acct.last_seen_cleared_revision.max(meta.revision);
    }
    match clean_stamp {
        Some(stamp) => {
            acct.last_sync_stamp = stamp.habits_stamp.map(|habits_stamp| LastSyncStamp {
                bytes: if force_zero { 0 } else { meta.bytes },
                limit: meta.limit,
                habits_stamp,
                pkg_key: stamp.pkg_key,
                snapshot_id: stamp.snapshot_id,
            });
        }
        None if force_zero => {
            acct.last_sync_stamp = None;
        }
        None => {}
    }
}

fn finish_account_sync(
    core: &Core,
    account_id: i64,
    meta: &ServerMemoryMeta,
    now_secs: u64,
    clear_done: bool,
    clean_stamp: Option<SyncCleanStamp>,
) -> Result<(), String> {
    with_persisted_lock(core, |p| {
        let acct = p.accounts.entry(account_id).or_default();
        if clear_done {
            acct.pending_clear = false;
            acct.pending_local_cut = None;
        }
        record_account_meta(acct, meta, now_secs, clear_done, clean_stamp);
        Ok(((), true))
    })
}

fn merge_cached_words(
    ticks: &mut BTreeMap<String, u64>,
    words: &mut BTreeMap<(String, String, String), LearnedWord>,
    core: &Core,
) {
    let cached = load_words_cache(core);
    for (d, t) in cached.ticks {
        ticks.entry(d).or_insert(t);
    }
    for (k, w) in cached.words {
        words.entry(k).or_insert(w);
    }
}

enum MailboxClearMode {
    None,
    EmptyOnly,
    RequestClear,
}

fn reset_package_words_meta(p: &mut state::PersistedMemoryState) {
    for pkg in p.packages.values_mut() {
        pkg.live_count = 0;
        pkg.last_snapshot_id = None;
    }
}

fn apply_mailbox_clear_locked(
    core: &Core,
    root: &Path,
    mode: MailboxClearMode,
) -> Result<(), String> {
    match mode {
        MailboxClearMode::None => Ok(()),
        MailboxClearMode::EmptyOnly => {
            let _mb_guard = core
                .input_memory
                .mailbox_write_lock
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            memory_mailbox::empty_all_mailboxes(root);
            Ok(())
        }
        MailboxClearMode::RequestClear => {
            let _mb_guard = core
                .input_memory
                .mailbox_write_lock
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            memory_mailbox::request_clear(root)
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn clear_local_memory_before<T>(
    core: &Core,
    root: &Path,
    habits_dir: &Path,
    habits_cut: Option<(u64, u64)>,
    clear_migration_backups: bool,
    mailbox_mode: MailboxClearMode,
    update_persisted: impl FnOnce(&mut state::PersistedMemoryState) -> T,
) -> Result<T, String> {
    if let Some((cut_secs, now_secs)) = habits_cut {
        let dir = habits_dir.to_path_buf();
        tokio::task::spawn_blocking(move || {
            HabitStore::clear_before_on_disk(&dir, cut_secs, now_secs)
        })
        .await
        .map_err(|e| format!("clear habits task failed: {e}"))??;
        keytao_core::notify_input_habits_cleared(habits_dir);
    }
    clear_words_cache(core);
    if clear_migration_backups {
        memory_mailbox::clear_migration_backup_userdbs(root);
    }
    apply_mailbox_clear_locked(core, root, mailbox_mode)?;
    with_persisted_lock(core, |p| {
        reset_package_words_meta(p);
        Ok((update_persisted(p), true))
    })
}

#[allow(clippy::too_many_arguments)]
async fn apply_remote_clear(
    core: &Core,
    root: &Path,
    habits_dir: &Path,
    account_id: i64,
    cleared_ms: u64,
    meta_revision: u64,
    cut_secs: u64,
    effective_now: u64,
    clear_habits_now: bool,
    request_ime_clear: bool,
) -> Result<(), String> {
    clear_local_memory_before(
        core,
        root,
        habits_dir,
        clear_habits_now.then_some((cut_secs, effective_now)),
        true,
        if request_ime_clear {
            MailboxClearMode::RequestClear
        } else {
            MailboxClearMode::EmptyOnly
        },
        |p| {
            let acct = p.accounts.entry(account_id).or_default();
            acct.last_seen_cleared_at = Some(
                acct.last_seen_cleared_at
                    .map_or(cleared_ms, |prev| prev.max(cleared_ms)),
            );
            acct.last_seen_cleared_revision = acct.last_seen_cleared_revision.max(meta_revision);
            acct.last_sync_stamp = None;
        },
    )
    .await
}

pub(crate) async fn clear_input_memory_at(
    core: &Core,
    host: impl ImeHost + Clone,
    api_base: &str,
    write_clear_marker: bool,
) -> Result<InputMemoryState, String> {
    let (root, habits_dir) = (host.user_root()?, host.input_habits_dir()?);
    // 1. Signal any running sync BEFORE waiting on sync_lock so it aborts before
    // writing habits, `in/`, cache, or uploading words back to the cloud.
    core.input_memory.stop_epoch.fetch_add(1, Ordering::AcqRel);
    let cut = unix_now_secs();
    // 2. Persist `pending_clear` + `pending_local_cut` before local cleanup and
    // before awaiting `sync_lock` so a kill or error at any step finishes on restart.
    let start_account_id = core.state().authenticated_account_id();
    if let Some(id) = start_account_id {
        with_persisted_lock(core, |p| {
            if should_clear_cloud(p, id) {
                let acct = p.accounts.entry(id).or_default();
                acct.pending_clear = true;
                acct.pending_local_cut = Some(cut);
                acct.last_sync_stamp = None;
                Ok(((), true))
            } else {
                Ok(((), false))
            }
        })?;
    }
    // 3. Whole local clear right away, BEFORE waiting for `sync_lock`.
    // If any step fails, return the error with both marks still persisted.
    crate::ime_settings::clear_input_habits(host.clone())?;
    clear_words_cache(core);
    memory_mailbox::clear_migration_backup_userdbs(&root);
    with_persisted_lock(core, |p| {
        reset_package_words_meta(p);
        Ok(((), true))
    })?;
    apply_mailbox_clear_locked(
        core,
        &root,
        if write_clear_marker {
            MailboxClearMode::RequestClear
        } else {
            MailboxClearMode::EmptyOnly
        },
    )?;
    if let Some(id) = start_account_id {
        with_persisted_lock(core, |p| {
            if let Some(acct) = p.accounts.get_mut(&id)
                && acct.pending_local_cut.is_some()
            {
                acct.pending_local_cut = None;
                return Ok(((), true));
            }
            Ok(((), false))
        })?;
    }
    let _ = state::update_memory_notice(&root, start_account_id.is_some(), Some(0), None);

    // 4. Wait for `sync_lock`, then clean only what an in-flight sync may have
    // written in between (`clear_before_on_disk(cut)`, words cache, packages).
    // No second `request_clear`: `mailbox_write_lock` + `stop_epoch` already block
    // old-epoch writes into `in/` and `snapshot/`.
    let _sync_guard = core.input_memory.sync_lock.lock().await;
    core.input_memory.syncing.store(true, Ordering::Release);
    let _flag = SyncingGuard(&core.input_memory.syncing);
    set_last_error(core, None);

    // Another account that signed in while this waited keeps its cloud copy.
    let account_id =
        start_account_id.filter(|&id| core.state().authenticated_account_id() == Some(id));
    let should_send_delete = clear_local_memory_before(
        core,
        &root,
        &habits_dir,
        Some((cut, unix_now_secs())),
        false,
        MailboxClearMode::None,
        |p| {
            let send_del = account_id.is_some_and(|id| should_clear_cloud(p, id));
            if let Some(id) = account_id.filter(|_| send_del) {
                let acct = p.accounts.entry(id).or_default();
                acct.pending_clear = true;
                acct.last_sync_stamp = None;
            }
            send_del
        },
    )
    .await?;

    // 5. Cloud delete.
    if let Some(id) = account_id.filter(|_| should_send_delete) {
        match send_delete_memory(core, api_base, id).await {
            Ok(meta) => {
                let _ = finish_account_sync(core, id, &meta, unix_now_secs(), true, None);
                tracing::info!(revision = meta.revision, "input memory cleared on server");
            }
            Err(err) => set_last_error_for_account(core, id, err),
        }
    }
    drop(_flag);
    Ok(build_state(core, &root, &habits_dir))
}

async fn flush_pending_clear(
    core: &Core,
    root: &Path,
    habits_dir: &Path,
    account_id: i64,
    api_base: &str,
    enable_rime_exchange: bool,
) -> Result<(), String> {
    if let Some(cut) = load_persisted(core)
        .accounts
        .get(&account_id)
        .and_then(|a| a.pending_local_cut)
    {
        clear_local_memory_before(
            core,
            root,
            habits_dir,
            Some((cut, unix_now_secs())),
            true,
            if enable_rime_exchange {
                MailboxClearMode::RequestClear
            } else {
                MailboxClearMode::EmptyOnly
            },
            |p| {
                if let Some(acct) = p.accounts.get_mut(&account_id) {
                    acct.pending_local_cut = None;
                }
            },
        )
        .await?;
    }
    if let Ok((pre_meta, pre_server_now)) = fetch_memory_meta(core, api_base, account_id).await {
        let prev_seen = load_persisted(core)
            .accounts
            .get(&account_id)
            .and_then(|a| a.last_seen_cleared_at);
        if let Some(remote_ms) = pre_meta
            .cleared_at
            .filter(|&ms| prev_seen.is_none_or(|s| ms > s))
        {
            let local_now = unix_now_secs();
            let cut = (remote_ms / 1000)
                .saturating_add(pre_server_now.map_or(0, |s| local_now.saturating_sub(s)));
            apply_remote_clear(
                core,
                root,
                habits_dir,
                account_id,
                remote_ms,
                pre_meta.revision,
                cut,
                pre_server_now.unwrap_or(local_now),
                true,
                enable_rime_exchange,
            )
            .await?;
        }
    }
    let meta = send_delete_memory(core, api_base, account_id).await?;
    finish_account_sync(core, account_id, &meta, unix_now_secs(), true, None)?;
    Ok(())
}

pub(crate) async fn sync_input_memory_at(
    core: &Core,
    host: impl ImeHost + Clone,
    force: bool,
    api_base: &str,
    habits_file_cap: usize,
    enable_rime_exchange: bool,
) -> Result<InputMemoryState, String> {
    let _sync_guard = core.input_memory.sync_lock.lock().await;
    let start_epoch = core.input_memory.stop_epoch.load(Ordering::Acquire);
    let (root, habits_dir) = (host.user_root()?, host.input_habits_dir()?);
    memory_mailbox::sweep_stale_dirs(&root, true);

    let app_state = core.state();
    let Some(account_id) = app_state.authenticated_account_id() else {
        return Ok(build_state(core, &root, &habits_dir));
    };
    let enabled = InputHabitsSettings::read(&root).enabled;
    let persisted = load_persisted(core);
    let has_pending_clear = persisted
        .accounts
        .get(&account_id)
        .is_some_and(|a| a.pending_clear)
        && should_clear_cloud(&persisted, account_id);
    let can_sync_now = app_state.follow_account_sync
        && enabled
        && effective_consent(&persisted, account_id, app_state.follow_account_sync) == CONSENT_YES;

    // An offline clear wish must still be sent later even while either switch is off.
    if has_pending_clear && !can_sync_now {
        let _ = sync_mailbox_on_marker(&root, enabled);
        core.input_memory.syncing.store(true, Ordering::Release);
        let _flag = SyncingGuard(&core.input_memory.syncing);
        set_last_error(core, None);
        if let Err(err) = flush_pending_clear(
            core,
            &root,
            &habits_dir,
            account_id,
            api_base,
            enable_rime_exchange,
        )
        .await
        {
            set_last_error_for_account(core, account_id, err);
        }
        drop(_flag);
        return Ok(build_state(core, &root, &habits_dir));
    }

    if !can_sync_now {
        let _ = sync_mailbox_on_marker(&root, enabled);
        return Ok(build_state(core, &root, &habits_dir));
    }

    let now_secs = unix_now_secs();
    let acct_state = persisted.accounts.get(&account_id);
    if !force && !has_pending_clear {
        let (recent, interval) = core
            .input_memory
            .last_sync_attempt
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&account_id)
            .copied()
            .unwrap_or_else(|| {
                (
                    acct_state.map_or(0, |a| a.last_synced_unix_secs),
                    SYNC_MIN_INTERVAL_SECS,
                )
            });
        if recent <= now_secs && now_secs - recent < interval {
            return Ok(build_state(core, &root, &habits_dir));
        }
    }

    core.input_memory.syncing.store(true, Ordering::Release);
    let _flag = SyncingGuard(&core.input_memory.syncing);
    set_last_error(core, None);

    let sync_res = match sync_mailbox_on_marker(&root, true) {
        Ok(()) => {
            sync_input_memory_inner(
                core,
                &root,
                &habits_dir,
                account_id,
                api_base,
                habits_file_cap,
                enable_rime_exchange,
                start_epoch,
            )
            .await
        }
        Err(err) => Err(err),
    };
    let cooldown = match sync_res {
        Ok(()) => SYNC_MIN_INTERVAL_SECS,
        Err(err) => {
            if core.input_memory.stop_epoch.load(Ordering::Acquire) == start_epoch {
                set_last_error_for_account(core, account_id, err);
            }
            SYNC_RETRY_INTERVAL_SECS
        }
    };
    core.input_memory
        .last_sync_attempt
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .insert(account_id, (unix_now_secs(), cooldown));
    drop(_flag);
    Ok(build_state(core, &root, &habits_dir))
}

#[allow(clippy::too_many_arguments)]
async fn sync_input_memory_inner(
    core: &Core,
    root: &Path,
    habits_dir: &Path,
    account_id: i64,
    api_base: &str,
    habits_file_cap: usize,
    enable_rime_exchange: bool,
    start_epoch: u64,
) -> Result<(), String> {
    let prev_synced_account = load_persisted(core).last_synced_account_id;
    let account_switched = prev_synced_account.is_some_and(|prev| prev != account_id);
    record_synced_account(core, account_id)?;
    if load_persisted(core)
        .accounts
        .get(&account_id)
        .is_some_and(|a| a.pending_clear)
    {
        flush_pending_clear(
            core,
            root,
            habits_dir,
            account_id,
            api_base,
            enable_rime_exchange,
        )
        .await?;
    }

    let pkg_key = active_package_key(root);
    for attempt in 0..=CONFLICT_MAX_RETRIES {
        let local_now = unix_now_secs();
        let (meta, server_now) = fetch_memory_meta(core, api_base, account_id).await?;
        let effective_now = server_now.unwrap_or(local_now);
        let ahead_skew = server_now.map_or(0, |s| local_now.saturating_sub(s));

        let acct_snap = load_persisted(core)
            .accounts
            .get(&account_id)
            .cloned()
            .unwrap_or_default();
        let remote_clear = meta.cleared_at.and_then(|ms| {
            let unseen = acct_snap.last_seen_cleared_at.is_none_or(|seen| {
                ms > seen
                    || (ms == seen
                        && meta.count == 0
                        && meta.revision > acct_snap.last_seen_cleared_revision)
            });
            unseen.then_some((ms, (ms / 1000).saturating_add(ahead_skew)))
        });

        // Fast path (M5b): when nothing changed on either side (same account,
        // same package, same snapshot, same habits file, same server revision/count/bytes/limit,
        // no clear involved), finish after the single GET /api/user/input-memory without
        // downloading /content or rewriting .keytao-input-habits.
        let current_snap_id = if enable_rime_exchange {
            memory_mailbox::read_snapshot_meta(root, &pkg_key).map(|m| m.id)
        } else {
            None
        };
        let current_habits_stamp = read_habits_file_stamp(habits_dir);
        let unchanged = attempt == 0
            && !account_switched
            && remote_clear.is_none()
            && !acct_snap.pending_clear
            && !memory_mailbox::clear_exists(root)
            && meta.revision == acct_snap.revision
            && acct_snap.cloud_count == Some(meta.count)
            && current_habits_stamp.is_some_and(|habits_stamp| {
                acct_snap.last_sync_stamp.as_ref()
                    == Some(&LastSyncStamp {
                        bytes: meta.bytes,
                        limit: meta.limit,
                        habits_stamp,
                        pkg_key: pkg_key.clone(),
                        snapshot_id: current_snap_id.clone(),
                    })
            });
        if unchanged {
            if can_publish_memory(core, root, account_id, start_epoch) {
                finish_account_sync(core, account_id, &meta, effective_now, false, None)?;
            }
            return Ok(());
        }

        let (cloud_doc, cloud_sha256) = if meta.count > 0 || meta.bytes > 0 {
            match fetch_memory_content(core, api_base, account_id).await? {
                Some((gz, _)) => match MemoryDocument::parse_gzip_with_sha256(&gz, effective_now) {
                    Ok((doc, hash)) => (doc, Some(hash)),
                    Err(MemoryDocError::UnsupportedVersion(v)) => {
                        return Err(format!("云端记忆格式版本过高 (v{v})"));
                    }
                    Err(err) => return Err(err.to_string()),
                },
                None => (MemoryDocument::default(), None),
            }
        } else {
            (MemoryDocument::default(), None)
        };

        if !can_publish_memory(core, root, account_id, start_epoch) {
            return Ok(());
        }

        let clear_before = remote_clear.map(|(_, secs)| secs);
        let (dir_owned, incoming_habits) = (habits_dir.to_path_buf(), cloud_doc.habits.clone());
        let merged_habits = tokio::task::spawn_blocking(move || {
            HabitStore::merge_on_disk_with_limit(
                &dir_owned,
                &incoming_habits,
                effective_now,
                clear_before,
                habits_file_cap,
            )
        })
        .await
        .map_err(|e| format!("merge habits task failed: {e}"))??;
        if clear_before.is_some() {
            keytao_core::notify_input_habits_cleared(habits_dir);
        }
        let merged_habits_stamp = read_habits_file_stamp(habits_dir);

        if !can_publish_memory(core, root, account_id, start_epoch) {
            return Ok(());
        }
        if let Some((cleared_ms, cut_secs)) = remote_clear {
            apply_remote_clear(
                core,
                root,
                habits_dir,
                account_id,
                cleared_ms,
                meta.revision,
                cut_secs,
                effective_now,
                false,
                enable_rime_exchange,
            )
            .await?;
        }

        if memory_mailbox::clear_exists(root) {
            if remote_clear.is_some()
                && core.input_memory.stop_epoch.load(Ordering::Acquire) == start_epoch
            {
                if meta.count == 0 {
                    finish_account_sync(core, account_id, &meta, effective_now, false, None)?;
                } else {
                    // Cloud already has post-clear words waiting for the IME to finish
                    // clearing: surface current cloud_count/last_synced_at without advancing
                    // revision or stamps so the next sync still pulls those words.
                    with_persisted_lock(core, |p| {
                        let acct = p.accounts.entry(account_id).or_default();
                        acct.cloud_count = Some(meta.count);
                        acct.last_synced_at = meta
                            .updated_at
                            .as_deref()
                            .filter(|s| !s.is_empty())
                            .map(str::to_owned)
                            .or_else(|| Some(format_rfc3339_utc(effective_now)));
                        acct.last_sync_stamp = None;
                        Ok(((), true))
                    })?;
                }
            }
            return Ok(());
        }
        if !can_publish_memory(core, root, account_id, start_epoch) {
            return Ok(());
        }

        let pkg_meta = load_persisted(core)
            .packages
            .get(&pkg_key)
            .cloned()
            .unwrap_or_default();
        let mut synced_snapshot_id = if enable_rime_exchange {
            pkg_meta.last_snapshot_id.clone()
        } else {
            None
        };
        let (mut merged_ticks, mut merged_words) =
            (cloud_doc.ticks.clone(), cloud_doc.words.clone());
        if enable_rime_exchange {
            match execute_mailbox_rime_exchange(
                core,
                root,
                account_id,
                &pkg_key,
                &pkg_meta,
                &cloud_doc.ticks,
                &cloud_doc.words,
                start_epoch,
            )
            .await
            {
                Ok(ExchangeOutcome::Completed {
                    ticks,
                    words,
                    live_count,
                    snapshot_id,
                }) => {
                    if !can_publish_memory(core, root, account_id, start_epoch) {
                        return Ok(());
                    }
                    let dicts: BTreeSet<String> = ticks
                        .keys()
                        .chain(words.keys().map(|(d, _, _)| d))
                        .cloned()
                        .collect();
                    merged_words.retain(|(d, _, _), _| !dicts.contains(d));
                    merged_ticks.extend(ticks);
                    merged_words.extend(words);
                    synced_snapshot_id = snapshot_id.clone();
                    with_persisted_lock(core, |p| {
                        let e = p.packages.entry(pkg_key.clone()).or_default();
                        e.live_count = live_count;
                        e.last_snapshot_id = snapshot_id;
                        Ok(((), true))
                    })?;
                }
                Ok(ExchangeOutcome::Aborted) => return Ok(()),
                Ok(ExchangeOutcome::NoOp) => {
                    merge_cached_words(&mut merged_ticks, &mut merged_words, core)
                }
                Err(err) => {
                    tracing::warn!(%err, "learned-words mailbox exchange skipped; continuing habits sync")
                }
            }
        } else {
            merge_cached_words(&mut merged_ticks, &mut merged_words, core);
        }

        if !can_publish_memory(core, root, account_id, start_epoch) {
            return Ok(());
        }
        let merged_doc = MemoryDocument {
            habits: merged_habits,
            ticks: merged_ticks,
            words: merged_words,
        };
        save_words_cache(core, &merged_doc);

        let mut allowed = meta.effective_allowed();
        let (mut gz_bytes, doc_sha256, mut entry_count) = merged_doc
            .encode_gzip_bounded(allowed, effective_now)
            .map_err(|e| e.to_string())?;
        let both_empty =
            meta.count == 0 && merged_doc.live_entry_count() == 0 && merged_doc.mark_count() == 0;
        let clean_stamp = SyncCleanStamp {
            habits_stamp: merged_habits_stamp,
            pkg_key: pkg_key.clone(),
            snapshot_id: synced_snapshot_id,
        };
        if both_empty || cloud_sha256.as_deref() == Some(doc_sha256.as_str()) {
            if can_publish_memory(core, root, account_id, start_epoch) {
                finish_account_sync(
                    core,
                    account_id,
                    &meta,
                    effective_now,
                    false,
                    Some(clean_stamp),
                )?;
            }
            return Ok(());
        }

        let (mut retried_413, mut server_named_limit) = (false, None::<usize>);
        loop {
            if !can_publish_memory(core, root, account_id, start_epoch) {
                return Ok(());
            }
            if entry_count < meta.count as usize
                && remote_clear.is_none()
                && entry_count != merged_doc.live_entry_count()
                && !server_named_limit.is_some_and(|lim| lim > 0 && entry_count <= lim)
            {
                return Err("云端记忆条目数异常减少，已中止上传".into());
            }
            match put_memory_content(core, api_base, account_id, meta.revision, gz_bytes.clone())
                .await?
            {
                PutOutcome::Ok(new_meta) => {
                    if !can_publish_memory(core, root, account_id, start_epoch) {
                        return Ok(());
                    }
                    finish_account_sync(
                        core,
                        account_id,
                        &new_meta,
                        unix_now_secs(),
                        false,
                        Some(clean_stamp),
                    )?;
                    tracing::info!(
                        revision = new_meta.revision,
                        entries = entry_count,
                        bytes = gz_bytes.len(),
                        "input memory synced"
                    );
                    return Ok(());
                }
                PutOutcome::Conflict => {
                    tracing::info!(attempt, "input memory revision conflict (409), retrying");
                    break;
                }
                PutOutcome::TooLarge(Some(lim)) if !retried_413 && lim < allowed => {
                    retried_413 = true;
                    allowed = lim;
                    server_named_limit = Some(lim);
                    let (gz, _, count) = merged_doc
                        .encode_gzip_bounded(allowed, effective_now)
                        .map_err(|e| e.to_string())?;
                    gz_bytes = gz;
                    entry_count = count;
                }
                PutOutcome::TooLarge(_) => return Err("记忆同步暂时不可用，请稍后重试".into()),
            }
        }
    }
    Err("同步冲突次数过多，请稍后重试".into())
}

enum ExchangeOutcome {
    Completed {
        ticks: BTreeMap<String, u64>,
        words: BTreeMap<(String, String, String), LearnedWord>,
        live_count: u32,
        snapshot_id: Option<String>,
    },
    NoOp,
    Aborted,
}

fn read_snapshot_dir(
    dir: &Path,
) -> (
    BTreeMap<String, u64>,
    BTreeMap<(String, String, String), LearnedWord>,
) {
    let (mut ticks, mut words) = (BTreeMap::new(), BTreeMap::new());
    for entry in fs::read_dir(dir).ok().into_iter().flatten().flatten() {
        let path = entry.path();
        let Some(dict) = path
            .is_file()
            .then(|| path.file_name()?.to_str()?.strip_suffix(".userdb.txt"))
            .flatten()
        else {
            continue;
        };
        if !is_valid_user_dict_name(dict) {
            continue;
        }
        if let Ok(content) = fs::read_to_string(&path) {
            let (tick, parsed) = parse_rime_snapshot(dict, &content);
            ticks.insert(dict.to_owned(), tick);
            for w in parsed {
                words.insert((w.dict.clone(), w.code.clone(), w.text.clone()), w);
            }
        }
    }
    (ticks, words)
}

#[allow(clippy::too_many_arguments)]
async fn execute_mailbox_rime_exchange(
    core: &Core,
    root: &Path,
    account_id: i64,
    pkg_key: &str,
    pkg_meta: &PackageWordsMeta,
    cloud_ticks: &BTreeMap<String, u64>,
    cloud_words: &BTreeMap<(String, String, String), LearnedWord>,
    start_epoch: u64,
) -> Result<ExchangeOutcome, String> {
    if !keytao_core::engine_choice::is_enabled(root)
        || keytao_core::engine_choice::read(
            root,
            keytao_core::engine_choice::active_package(root).as_deref(),
        ) == keytao_core::engine_choice::PackageEngine::Libjd
        || keytao_core::deployment_in_progress(root)
    {
        return Ok(ExchangeOutcome::NoOp);
    }

    let shared_dir = crate::deploy::deploy_shared_data_dir(core, root);
    let runtime_root = keytao_core::RuntimeDirs::resolve(root, &shared_dir)?.user_data_dir;
    let active_dicts = keytao_core::active_package_user_dictionaries(&runtime_root);
    let prev_cache = load_words_cache(core);

    let snap_meta = memory_mailbox::read_snapshot_meta(root, pkg_key);
    let snapshot_changed =
        snap_meta.as_ref().map(|m| m.id.as_str()) != pkg_meta.last_snapshot_id.as_deref();
    let cloud_changed = cloud_words.iter().any(|(k, w)| {
        active_dicts.contains(&w.dict)
            && !prev_cache.words.get(k).is_some_and(|c| {
                c.commits == w.commits && c.tick == w.tick && format_dee(c.dee) == format_dee(w.dee)
            })
    });
    if (!snapshot_changed && !cloud_changed) || (snap_meta.is_none() && !cloud_changed) {
        return Ok(ExchangeOutcome::NoOp);
    }

    let mut final_snap_id = snap_meta.as_ref().map(|m| m.id.clone());
    let mut attempt_result = None;
    for retry in 0..2 {
        let scratch = ScratchDir(memory_mailbox::new_scratch_dir(root)?);
        let cur_meta = if retry == 0 {
            snap_meta.clone()
        } else {
            memory_mailbox::read_snapshot_meta(root, pkg_key)
        };
        final_snap_id = cur_meta.as_ref().map(|m| m.id.clone());
        let snap_opt = cur_meta.map(|_| memory_mailbox::snapshot_dir(root, pkg_key));
        let (r, s, p) = (root.to_path_buf(), shared_dir.clone(), scratch.0.clone());
        let (c_ticks, c_words, prev_words, dicts) = (
            cloud_ticks.clone(),
            cloud_words.clone(),
            prev_cache.words.clone(),
            active_dicts.clone(),
        );
        let res = tokio::task::spawn_blocking(move || {
            let (mut bt, mut bw) = (BTreeMap::new(), BTreeMap::new());
            let has_inc = keytao_core::export_and_merge_user_dicts_in_scratch(
                &r,
                &s,
                snap_opt.as_deref(),
                &p,
                |out_before, in_dir| {
                    (bt, bw) = read_snapshot_dir(out_before);
                    let mut inc: BTreeMap<(String, String, String), LearnedWord> = c_words
                        .iter()
                        .filter(|(_, w)| dicts.contains(&w.dict))
                        .map(|(k, w)| (k.clone(), w.clone()))
                        .collect();
                    for (key, lw) in &bw {
                        if lw.commits < 0 {
                            if let Some(prev) = c_words.get(key).or_else(|| prev_words.get(key)) {
                                if prev.commits > 0 && prev.commits == lw.commits.abs() {
                                    let mut bumped = lw.clone();
                                    bumped.commits = -(prev.commits + 1);
                                    inc.insert(key.clone(), bumped);
                                }
                            }
                        }
                    }
                    if inc.is_empty() {
                        return Ok(false);
                    }
                    let mut by_dict: BTreeMap<&str, Vec<&LearnedWord>> = BTreeMap::new();
                    for w in inc.values() {
                        by_dict.entry(w.dict.as_str()).or_default().push(w);
                    }
                    for (dict, words) in by_dict {
                        let tick = c_ticks
                            .get(dict)
                            .copied()
                            .unwrap_or(0)
                            .max(words.iter().map(|w| w.tick).max().unwrap_or(0));
                        keytao_core::write_file_atomic(
                            &in_dir.join(format!("{dict}.userdb.txt")),
                            format_rime_snapshot(dict, tick, &words).as_bytes(),
                        )
                        .map_err(|e| format!("write scratch incoming snapshot: {e}"))?;
                    }
                    Ok(true)
                },
            )?;
            let (mt, mw) = if has_inc {
                read_snapshot_dir(&p.join("out_after"))
            } else {
                (bt, bw.clone())
            };
            Ok::<_, String>((bw, mt, mw))
        })
        .await
        .map_err(|e| format!("scratch export task failed: {e}"))?;
        match res {
            Ok(v) => {
                attempt_result = Some(Ok(v));
                break;
            }
            Err(e) if retry == 0 && e.contains("No such file") => continue,
            Err(e) => {
                attempt_result = Some(Err(e));
                break;
            }
        }
    }
    let (local_before_words, merged_ticks, merged_words) = attempt_result.unwrap()?;
    let delta_parts = build_delta_import_parts(&local_before_words, &merged_ticks, &merged_words);
    {
        let _mb_guard = core
            .input_memory
            .mailbox_write_lock
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if !can_publish_memory(core, root, account_id, start_epoch) {
            return Ok(ExchangeOutcome::Aborted);
        }
        if !delta_parts.is_empty() {
            memory_mailbox::write_import_parts(root, pkg_key, &delta_parts)?;
        }
    }
    let live_count = merged_words
        .values()
        .filter(|w| w.commits > 0)
        .count()
        .min(u32::MAX as usize) as u32;
    Ok(ExchangeOutcome::Completed {
        ticks: merged_ticks,
        words: merged_words,
        live_count,
        snapshot_id: final_snap_id,
    })
}

#[cfg(test)]
#[path = "../input_memory_tests.rs"]
mod tests;
