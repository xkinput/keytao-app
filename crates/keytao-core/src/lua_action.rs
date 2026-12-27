use crate::RuntimeDirs;
use serde::{Deserialize, Serialize};
use std::{
    path::Path,
    time::{Duration, Instant},
};

pub const ACTION_REQUEST_FILE: &str = ".keytao-action.json";
pub const PENDING_APP_ACTION_FILE: &str = ".keytao-pending-action.json";
const WORD_WINDOW_PREFIX: &str = ".keytao-word-window-";
const MAX_ACTION_BYTES: u64 = 4096;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct LuaActionRequest {
    pub action: String,
    #[serde(
        default,
        rename = "packageKey",
        skip_serializing_if = "Option::is_none"
    )]
    pub package_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub schema: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub word: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
}

impl LuaActionRequest {
    fn opens_word_form(&self) -> bool {
        matches!(
            self.action.as_str(),
            "add_user_word" | "edit_code_order" | "insert_code_word"
        )
    }

    fn supported(&self) -> bool {
        self.opens_word_form()
            || (matches!(self.action.as_str(), "pin_candidate" | "hide_candidate")
                && [&self.package_key, &self.schema, &self.word, &self.code]
                    .into_iter()
                    .all(|field| field.as_deref().is_some_and(|s| {
                        !s.trim().is_empty() && !s.chars().any(char::is_control)
                    })))
    }
}

fn read_and_claim_action_file(path: &Path) -> Option<LuaActionRequest> {
    let metadata = std::fs::symlink_metadata(path).ok()?;
    if !metadata.is_file() || metadata.file_type().is_symlink() || metadata.len() > MAX_ACTION_BYTES
    {
        return None;
    }
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let claimed = path.with_extension(format!("claimed-{}-{id}", std::process::id()));
    std::fs::rename(path, &claimed).ok()?;
    let bytes = std::fs::symlink_metadata(&claimed)
        .ok()
        .filter(|metadata| metadata.is_file() && metadata.len() <= MAX_ACTION_BYTES)
        .and_then(|_| std::fs::read(&claimed).ok());
    let _ = std::fs::remove_file(&claimed);
    let bytes = bytes?;
    let request: LuaActionRequest = serde_json::from_slice(&bytes).ok()?;
    if !request.supported() {
        return None;
    }
    Some(request)
}

/// Claim a Lua action from its originating runtime or the legacy flat directory.
pub fn claim_lua_action(control_root: &Path) -> Option<LuaActionRequest> {
    // Scheme-authored actions can open a form. Immediate edits come from the native candidate menu.
    let claim_form =
        |path: &Path| read_and_claim_action_file(path).filter(LuaActionRequest::opens_word_form);
    let active = RuntimeDirs::active_package_key(control_root);
    let claim_package = |key: &str| {
        let dir = RuntimeDirs::isolated_user_data_dir(control_root, key)?;
        let mut request = claim_form(&dir.join(ACTION_REQUEST_FILE))?;
        request.package_key = Some(key.to_owned());
        Some(request)
    };
    if let Some(request) = active.as_deref().and_then(claim_package) {
        return Some(request);
    }
    if let Some(mut request) = claim_form(&control_root.join(ACTION_REQUEST_FILE)) {
        request.package_key = None;
        return Some(request);
    }
    // A switch can finish between the Lua write and the IME's next poll.
    static SCANNED: std::sync::Mutex<Option<(std::path::PathBuf, Option<String>, Instant)>> =
        std::sync::Mutex::new(None);
    let mut previous = crate::lock_ignore_poison(&SCANNED);
    if previous.as_ref().is_some_and(|(root, key, at)| {
        root == control_root && key == &active && at.elapsed() < Duration::from_secs(2)
    }) {
        return None;
    }
    for prefix in ["", "builtin/"] {
        let parent = control_root.join("runtime").join(prefix);
        if !std::fs::symlink_metadata(&parent).is_ok_and(|entry| entry.is_dir()) {
            continue;
        }
        let Ok(dirs) = std::fs::read_dir(parent) else {
            continue;
        };
        for dir in dirs
            .flatten()
            .filter(|entry| entry.file_type().is_ok_and(|t| t.is_dir()))
        {
            let key = format!("{prefix}{}", dir.file_name().to_string_lossy());
            if Some(&key) == active.as_ref() {
                continue;
            }
            if let Some(request) = claim_package(&key) {
                *previous = None;
                return Some(request);
            }
        }
    }
    *previous = Some((control_root.to_owned(), active, Instant::now()));
    None
}

/// Persist a claimed Lua action at `control_root/.keytao-pending-action.json` so
/// the Flutter app can pick it up on launch, focus, or resume even without URL args.
#[cfg(test)]
pub(crate) fn stage_pending_app_action(control_root: &Path, request: &LuaActionRequest) {
    let path = control_root.join(PENDING_APP_ACTION_FILE);
    if std::fs::symlink_metadata(&path).is_ok_and(|meta| meta.file_type().is_symlink()) {
        return;
    }
    if let Ok(bytes) = serde_json::to_vec(request) {
        let _ = crate::schema_switch_request::write_file_atomic(&path, &bytes);
    }
}

/// Consume an action staged by the IME for the Flutter app.
pub fn claim_pending_app_action(control_root: &Path) -> Option<LuaActionRequest> {
    let pending = control_root.join(PENDING_APP_ACTION_FILE);
    read_and_claim_action_file(&pending)
}

// A separately launched form and the main app can wake up at the same time.
pub fn stage_quick_add_action(root: &Path, request: &LuaActionRequest) -> std::io::Result<()> {
    if !request.supported() {
        return Err(std::io::Error::other("Unsupported word window request"));
    }
    // Keep every trigger until its window can claim it, even while another form is open.
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let timestamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let seq = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let path = root.join(format!(
        "{WORD_WINDOW_PREFIX}{timestamp:039}-{}-{seq:020}.json",
        std::process::id()
    ));
    let bytes = serde_json::to_vec(request)?;
    if bytes.len() as u64 > MAX_ACTION_BYTES {
        return Err(std::io::Error::other("Word window request is too large"));
    }
    crate::schema_switch_request::write_file_atomic(&path, &bytes)
}

pub fn claim_quick_add_action(root: &Path) -> Option<LuaActionRequest> {
    if let Some(request) = read_and_claim_action_file(&root.join(".keytao-quick-add.json"))
        .filter(LuaActionRequest::opens_word_form)
    {
        return Some(request);
    }
    let mut pending = std::fs::read_dir(root)
        .ok()?
        .flatten()
        .filter(|entry| {
            entry
                .file_name()
                .to_str()
                .is_some_and(|name| name.starts_with(WORD_WINDOW_PREFIX) && name.ends_with(".json"))
        })
        .map(|entry| entry.path())
        .collect::<Vec<_>>();
    pending.sort_unstable();
    pending
        .iter()
        .find_map(|path| read_and_claim_action_file(path))
}
