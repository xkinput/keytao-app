//! Persisted memory state (locked, versioned, `.damaged` fail-closed recovery),
//! cloud consent, local count, reminder steps, and `.keytao-memory-notice.json`.

use super::format::MemoryDocument;
use crate::{Core, ime_host::ImeHost};
use keytao_core::{
    input_habits::{HabitSnapshot, HabitStore, InputHabitsSettings, unix_now_secs},
    memory_mailbox,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, OpenOptions},
    io::BufRead as _,
    path::Path,
    sync::{
        Mutex,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    time::UNIX_EPOCH,
};

pub(crate) const MEMORY_STATE_FILE: &str = "input-memory-state.json";
const MEMORY_STATE_LOCK_FILE: &str = ".input-memory-state.lock";
const MEMORY_STATE_DAMAGED_FILE: &str = "input-memory-state.json.damaged";
pub(crate) const MEMORY_WORDS_CACHE_FILE: &str = ".input-memory-words-cache.gz";
#[cfg(test)]
pub(crate) use keytao_core::memory_notice::MEMORY_NOTICE_FILE;
pub(crate) use keytao_core::memory_notice::{reminder_step_for_count, update_memory_notice};

pub(crate) const CONSENT_NONE: &str = "none";
pub(crate) const CONSENT_ASK: &str = "ask";
pub(crate) const CONSENT_YES: &str = "yes";
pub(crate) const CONSENT_NO: &str = "no";
pub(crate) const STATE_VERSION: u32 = 1;

fn default_state_version() -> u32 {
    STATE_VERSION
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InputMemoryState {
    pub enabled: bool,
    pub local_count: Option<u32>,
    pub cloud_count: Option<u32>,
    pub last_synced_at: Option<String>,
    pub consent: String,
    pub other_account: bool,
    pub syncing: bool,
    pub error: Option<String>,
    pub reminder: Option<u32>,
}

#[derive(Default)]
pub(crate) struct InputMemoryRuntime {
    pub(crate) sync_lock: tokio::sync::Mutex<()>,
    pub(crate) mailbox_write_lock: Mutex<()>,
    pub(crate) syncing: AtomicBool,
    pub(crate) swept_stale: AtomicBool,
    /// Raised by "clear" and "switch off"; a running sync that sees a new value stops.
    pub(crate) stop_epoch: AtomicU64,
    pub(crate) last_error: Mutex<Option<String>>,
    /// Per-account `(attempt_unix_secs, cooldown_secs)` for automatic sync throttling.
    pub(crate) last_sync_attempt: Mutex<BTreeMap<i64, (u64, u64)>>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct LastSyncStamp {
    pub(crate) bytes: u64,
    /// The limit of the last sync: a higher one lets words up which stayed here.
    pub(crate) limit: u32,
    pub(crate) habits_stamp: String,
    pub(crate) pkg_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) snapshot_id: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct AccountSyncState {
    pub(crate) revision: u64,
    pub(crate) cloud_count: Option<u32>,
    pub(crate) last_synced_at: Option<String>,
    pub(crate) last_synced_unix_secs: u64,
    pub(crate) last_seen_cleared_at: Option<u64>,
    pub(crate) last_seen_cleared_revision: u64,
    pub(crate) pending_clear: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) pending_local_cut: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) last_sync_stamp: Option<LastSyncStamp>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct PackageWordsMeta {
    pub(crate) live_count: u32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(crate) last_snapshot_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub(crate) struct PersistedMemoryState {
    #[serde(default = "default_state_version")]
    pub(crate) version: u32,
    pub(crate) consents: BTreeMap<i64, String>,
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub(crate) upgrade_pending_accounts: BTreeSet<i64>,
    pub(crate) last_synced_account_id: Option<i64>,
    pub(crate) accounts: BTreeMap<i64, AccountSyncState>,
    pub(crate) packages: BTreeMap<String, PackageWordsMeta>,
    pub(crate) dismissed_reminder_step: u32,
    pub(crate) require_ask_unknown: bool,
}

impl Default for PersistedMemoryState {
    fn default() -> Self {
        Self {
            version: STATE_VERSION,
            consents: BTreeMap::new(),
            upgrade_pending_accounts: BTreeSet::new(),
            last_synced_account_id: None,
            accounts: BTreeMap::new(),
            packages: BTreeMap::new(),
            dismissed_reminder_step: 0,
            require_ask_unknown: false,
        }
    }
}

fn acquire_state_lock(core: &Core) -> Result<fs::File, String> {
    fs::create_dir_all(&core.env().data_dir).map_err(|e| e.to_string())?;
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(core.env().data_dir.join(MEMORY_STATE_LOCK_FILE))
        .map_err(|e| format!("open memory state lock: {e}"))?;
    keytao_core::lock_file(&file, true).map_err(|e| format!("lock memory state: {e}"))?;
    Ok(file)
}

fn save_persisted_unlocked(core: &Core, state: &PersistedMemoryState) -> Result<(), String> {
    fs::create_dir_all(&core.env().data_dir).map_err(|e| e.to_string())?;
    let bytes = serde_json::to_vec(state).map_err(|e| e.to_string())?;
    crate::scheme_files::write_file_atomic(&core.env().data_dir.join(MEMORY_STATE_FILE), &bytes)
        .map_err(|e| e.to_string())
}

fn load_persisted_unlocked(core: &Core) -> PersistedMemoryState {
    let bytes = match fs::read(core.env().data_dir.join(MEMORY_STATE_FILE)) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return PersistedMemoryState::default();
        }
        Err(_) => {
            return PersistedMemoryState {
                require_ask_unknown: true,
                ..Default::default()
            };
        }
    };
    match serde_json::from_slice::<PersistedMemoryState>(&bytes) {
        Ok(state) if (1..=STATE_VERSION).contains(&state.version) => state,
        _ => {
            let _ = crate::scheme_files::write_file_atomic(
                &core.env().data_dir.join(MEMORY_STATE_DAMAGED_FILE),
                &bytes,
            );
            let mut recovered = PersistedMemoryState {
                require_ask_unknown: true,
                ..Default::default()
            };
            if let Some(id) = core.state().authenticated_account_id() {
                recovered.consents.insert(id, CONSENT_ASK.to_owned());
            }
            let _ = save_persisted_unlocked(core, &recovered);
            recovered
        }
    }
}

pub(crate) fn load_persisted(core: &Core) -> PersistedMemoryState {
    let _lock = acquire_state_lock(core);
    load_persisted_unlocked(core)
}

pub(crate) fn with_persisted_lock<T>(
    core: &Core,
    f: impl FnOnce(&mut PersistedMemoryState) -> Result<(T, bool), String>,
) -> Result<T, String> {
    let _lock = acquire_state_lock(core)?;
    let mut state = load_persisted_unlocked(core);
    let (result, dirty) = f(&mut state)?;
    if dirty {
        state.version = STATE_VERSION;
        save_persisted_unlocked(core, &state)?;
    }
    Ok(result)
}

/// Remember the account this device sends to, for memory, themes and keyboards alike.
/// Any other account, also one that agreed before, is asked before something goes to it.
pub(crate) fn record_synced_account(core: &Core, account_id: i64) -> Result<(), String> {
    with_persisted_lock(core, |persisted| {
        let changed = persisted.last_synced_account_id != Some(account_id);
        if changed {
            persisted
                .consents
                .retain(|&id, consent| id == account_id || consent != CONSENT_YES);
            for (&id, acct) in &mut persisted.accounts {
                if id != account_id {
                    acct.last_sync_stamp = None;
                }
            }
            persisted.last_synced_account_id = Some(account_id);
        }
        Ok(((), changed))
    })
}

pub(crate) fn load_words_cache(core: &Core) -> MemoryDocument {
    fs::read(core.env().data_dir.join(MEMORY_WORDS_CACHE_FILE))
        .ok()
        .and_then(|bytes| MemoryDocument::parse_gzip(&bytes, unix_now_secs()).ok())
        .unwrap_or_default()
}

pub(crate) fn save_words_cache(core: &Core, doc: &MemoryDocument) {
    let words_only = MemoryDocument {
        habits: HabitSnapshot::default(),
        ticks: doc.ticks.clone(),
        words: doc.words.clone(),
    };
    if let Ok((gz, _, _)) = words_only.encode_gzip_bounded(usize::MAX / 2, unix_now_secs()) {
        let _ = fs::create_dir_all(&core.env().data_dir);
        let _ = crate::scheme_files::write_file_atomic(
            &core.env().data_dir.join(MEMORY_WORDS_CACHE_FILE),
            &gz,
        );
    }
}

pub(crate) fn clear_words_cache(core: &Core) {
    let _ = fs::remove_file(core.env().data_dir.join(MEMORY_WORDS_CACHE_FILE));
}

pub(crate) fn on_startup_init(core: &Core, state_file_existed: bool) {
    if core.env().data_dir.join(MEMORY_STATE_FILE).exists() || !state_file_existed {
        return;
    }
    let st = core.state();
    if let Some(account_id) = st.authenticated_account_id() {
        let follow = st.follow_account_sync;
        let _ = with_persisted_lock(core, |p| {
            if follow {
                p.consents
                    .entry(account_id)
                    .or_insert_with(|| CONSENT_ASK.to_owned());
            } else {
                p.upgrade_pending_accounts.insert(account_id);
            }
            Ok(((), true))
        });
    }
}

pub(crate) fn on_follow_account_sync_changed(core: &Core, follow: bool) {
    if !follow {
        core.input_memory.stop_epoch.fetch_add(1, Ordering::AcqRel);
        return;
    }
    let Some(account_id) = core.state().authenticated_account_id() else {
        return;
    };
    let _ = with_persisted_lock(core, |p| {
        if p.upgrade_pending_accounts.remove(&account_id) {
            p.consents
                .entry(account_id)
                .or_insert_with(|| CONSENT_ASK.to_owned());
            Ok(((), true))
        } else {
            Ok(((), false))
        }
    });
}

pub(crate) fn on_account_changed(
    core: &Core,
    prev: Option<i64>,
    next: Option<i64>,
    follow: bool,
) {
    *core
        .input_memory
        .last_error
        .lock()
        .unwrap_or_else(|e| e.into_inner()) = None;
    if next.is_none() && !core.env().data_dir.join(MEMORY_STATE_FILE).exists() {
        return;
    }
    let _ = with_persisted_lock(core, |p| {
        let mut dirty = false;
        if let Some(old_id) = prev
            && next.is_none()
        {
            dirty |= p.upgrade_pending_accounts.remove(&old_id);
        }
        if let Some(new_id) = next
            && !p.upgrade_pending_accounts.contains(&new_id)
        {
            let next_consent = effective_consent(p, new_id, follow);
            if p.consents.get(&new_id).map(String::as_str) != Some(next_consent) {
                p.consents.insert(new_id, next_consent.to_owned());
                dirty = true;
            }
        }
        Ok(((), dirty))
    });
}

pub(crate) fn cloud_consent_for_account(core: &Core) -> String {
    let st = core.state();
    st.authenticated_account_id().map_or_else(
        || CONSENT_NONE.to_owned(),
        |id| effective_consent(&load_persisted(core), id, st.follow_account_sync).to_owned(),
    )
}

pub(crate) fn effective_consent(
    persisted: &PersistedMemoryState,
    account_id: i64,
    follow_account_sync: bool,
) -> &'static str {
    match persisted.consents.get(&account_id).map(String::as_str) {
        Some(CONSENT_ASK) => CONSENT_ASK,
        Some(CONSENT_NO) => CONSENT_NO,
        Some(CONSENT_YES) => CONSENT_YES,
        _ if persisted.upgrade_pending_accounts.contains(&account_id) => {
            if follow_account_sync {
                CONSENT_ASK
            } else {
                CONSENT_NO
            }
        }
        _ if persisted.require_ask_unknown
            || persisted
                .last_synced_account_id
                .is_some_and(|p| p != account_id) =>
        {
            CONSENT_ASK
        }
        _ => CONSENT_YES,
    }
}

/// Single rule deciding whether "clear" deletes the cloud copy for `account_id`:
/// true when the signed-in account has consented OR a cloud copy for it is known,
/// regardless of whether 输入记忆词条 or 跟随账号同步 is currently switched off.
pub(crate) fn should_clear_cloud(persisted: &PersistedMemoryState, account_id: i64) -> bool {
    effective_consent(persisted, account_id, false) == CONSENT_YES
        || persisted
            .accounts
            .get(&account_id)
            .is_some_and(|a| a.cloud_count.is_some() || a.revision > 0 || a.pending_clear)
}

/// Lightweight fingerprint of `.keytao-input-habits` (existence, byte length, mtime,
/// and header line) used to skip full content download/rewrite when nothing changed.
/// Returns `None` on unexpected I/O errors so callers fall back to the full sync path.
pub(crate) fn read_habits_file_stamp(habits_dir: &Path) -> Option<String> {
    let path = habits_dir.join(keytao_core::input_habits::HABITS_FILE);
    let file = match fs::File::open(&path) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Some("missing".to_owned()),
        Err(_) => return None,
    };
    let meta = file.metadata().ok()?;
    let mtime_nanos = meta
        .modified()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()?
        .as_nanos();
    let mut reader = std::io::BufReader::new(file);
    let mut first_line = String::new();
    reader.read_line(&mut first_line).ok()?;
    Some(format!(
        "{}:{}:{}",
        meta.len(),
        mtime_nanos,
        first_line.trim_end_matches(&['\r', '\n'][..])
    ))
}

fn has_any_userdb_dir(dir: &Path) -> bool {
    fs::read_dir(dir)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .any(|entry| {
            entry
                .file_name()
                .to_str()
                .is_some_and(|n| n.ends_with(".userdb"))
                && entry.path().is_dir()
        })
}

fn runtime_has_userdb(core: &Core, root: &Path) -> bool {
    if !keytao_core::engine_choice::is_enabled(root)
        || keytao_core::engine_choice::read(
            root,
            keytao_core::engine_choice::active_package(root).as_deref(),
        ) == keytao_core::engine_choice::PackageEngine::Libjd
    {
        return false;
    }
    let shared_dir = crate::deploy::deploy_shared_data_dir(core, root);
    let runtime_root = keytao_core::RuntimeDirs::resolve(root, &shared_dir)
        .map(|d| d.user_data_dir)
        .unwrap_or_else(|_| root.to_path_buf());
    has_any_userdb_dir(&runtime_root)
}

pub(crate) fn active_package_key(root: &Path) -> String {
    memory_mailbox::runtime_key_for_active(
        keytao_core::RuntimeDirs::active_package_key(root).as_deref(),
    )
    .to_owned()
}

pub(crate) fn sync_mailbox_on_marker(root: &Path, enabled: bool) -> Result<(), String> {
    if enabled != memory_mailbox::is_enabled(root) {
        memory_mailbox::set_enabled(root, enabled)?;
    }
    Ok(())
}

pub(crate) fn build_state(core: &Core, root: &Path, habits_dir: &Path) -> InputMemoryState {
    if !core.input_memory.swept_stale.swap(true, Ordering::AcqRel) {
        memory_mailbox::sweep_stale_dirs(root, true);
    }
    let enabled = InputHabitsSettings::read(root).enabled;
    let _ = sync_mailbox_on_marker(root, enabled);
    let persisted = load_persisted(core);
    let (habits_count, words_count): (u32, Option<u32>) = if memory_mailbox::clear_exists(root) {
        (0, Some(0))
    } else {
        let habits_count =
            HabitStore::count_on_disk(habits_dir, unix_now_secs()).min(u32::MAX as usize) as u32;
        let pkg_key = active_package_key(root);
        let words_count = match memory_mailbox::read_snapshot_meta(root, &pkg_key) {
            Some(snap) => {
                let pkg = persisted.packages.get(&pkg_key);
                if pkg.and_then(|p| p.last_snapshot_id.as_deref()) == Some(snap.id.as_str()) {
                    Some(pkg.map_or(0, |p| p.live_count))
                } else {
                    snap.count
                }
            }
            None => (!runtime_has_userdb(core, root)).then_some(0),
        };
        (habits_count, words_count)
    };
    let local_count = words_count.map(|w| habits_count.saturating_add(w));
    let app_state = core.state();
    let account_id = app_state.authenticated_account_id();
    // The keyboards add their live habits to these words themselves.
    let shown_app = update_memory_notice(
        root,
        account_id.is_some(),
        words_count,
        Some(persisted.dismissed_reminder_step),
    )
    .unwrap_or(persisted.dismissed_reminder_step);
    let (consent, other_account, cloud_count, last_synced_at) = match account_id {
        None => (CONSENT_NONE.to_owned(), false, None, None),
        Some(id) => {
            let acct = persisted.accounts.get(&id);
            (
                effective_consent(&persisted, id, app_state.follow_account_sync).to_owned(),
                persisted
                    .last_synced_account_id
                    .is_some_and(|prev| prev != id),
                acct.and_then(|a| a.cloud_count),
                acct.and_then(|a| a.last_synced_at.clone()),
            )
        }
    };
    InputMemoryState {
        enabled,
        local_count,
        cloud_count,
        last_synced_at,
        consent,
        other_account,
        syncing: core.input_memory.syncing.load(Ordering::Acquire),
        error: core
            .input_memory
            .last_error
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone(),
        reminder: (enabled && account_id.is_none())
            .then(|| {
                local_count
                    .and_then(reminder_step_for_count)
                    .filter(|&s| s > shown_app)
            })
            .flatten(),
    }
}

pub fn get_input_memory_state(core: &Core, host: impl ImeHost) -> Result<InputMemoryState, String> {
    Ok(build_state(
        core,
        &host.user_root()?,
        &host.input_habits_dir()?,
    ))
}

pub async fn set_input_memory_enabled(
    core: &Core,
    host: impl ImeHost + Clone,
    enabled: bool,
) -> Result<InputMemoryState, String> {
    let root = host.user_root()?;
    if !enabled {
        core.input_memory.stop_epoch.fetch_add(1, Ordering::AcqRel);
    }
    {
        let _mb_guard = core
            .input_memory
            .mailbox_write_lock
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        crate::ime_settings::set_input_habits_settings(
            host.clone(),
            InputHabitsSettings { enabled },
        )?;
        memory_mailbox::set_enabled(&root, enabled)?;
    }
    get_input_memory_state(core, host)
}

pub async fn answer_cloud_consent(
    core: &Core,
    host: impl ImeHost + Clone,
    allow: bool,
) -> Result<InputMemoryState, String> {
    if !allow {
        core.input_memory.stop_epoch.fetch_add(1, Ordering::AcqRel);
    }
    if let Some(id) = core.state().authenticated_account_id() {
        with_persisted_lock(core, |p| {
            p.upgrade_pending_accounts.remove(&id);
            p.consents
                .insert(id, if allow { CONSENT_YES } else { CONSENT_NO }.to_owned());
            Ok(((), true))
        })?;
    }
    get_input_memory_state(core, host)
}

pub fn dismiss_input_memory_reminder(
    core: &Core,
    host: impl ImeHost + Clone,
    step: u32,
) -> Result<InputMemoryState, String> {
    let (root, habits_dir) = (host.user_root()?, host.input_habits_dir()?);
    with_persisted_lock(core, |p| {
        let changed = step > p.dismissed_reminder_step;
        if changed {
            p.dismissed_reminder_step = step;
        }
        Ok(((), changed))
    })?;
    Ok(build_state(core, &root, &habits_dir))
}
