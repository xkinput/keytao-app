use super::*;
use crate::preview;
use librime_sys::{rime_get_api, RimeApi};
use rime_api::{create_session, KeyStatus};
use std::collections::HashMap;
use std::ffi::CStr;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

static LEARNING_SESSION: Mutex<Option<LearningSessionHost>> = Mutex::new(None);

struct LearningSessionHost {
    runtime_user_dir: PathBuf,
    reload_signature: Option<String>,
    schema_id: String,
    schema_name: String,
    session: rime_api::Session,
    _snapshot: Option<preview::PreviewDirectory>,
    owns_rime: bool,
}

pub(crate) fn drop_learning_session_for_finalize() {
    let _ = lock_ignore_poison(&LEARNING_SESSION).take();
}

pub(crate) fn learning_close_session() {
    let _rime = rime_api_lock();
    let host = lock_ignore_poison(&LEARNING_SESSION).take();
    if let Some(LearningSessionHost {
        session,
        _snapshot,
        owns_rime,
        ..
    }) = host
    {
        drop(session);
        if owns_rime {
            let _ = finalize_rime();
        }
        drop(_snapshot);
    }
}

fn clear_raw_session(session: &rime_api::Session) {
    unsafe {
        let api = rime_get_api();
        if let Some(clear) = rime_api_member!(api, clear_composition) {
            clear(session.session_id);
        }
    }
    let _ = session.commit();
}

fn raw_session_input(session: &rime_api::Session) -> String {
    unsafe {
        let api = rime_get_api();
        let Some(get_input) = rime_api_member!(api, get_input) else {
            return String::new();
        };
        let ptr = get_input(session.session_id);
        if ptr.is_null() {
            String::new()
        } else {
            CStr::from_ptr(ptr).to_string_lossy().into_owned()
        }
    }
}

fn ensure_learning_session_locked<'a>(
    slot: &'a mut Option<LearningSessionHost>,
    control_root: &Path,
    requested_schema_id: Option<&str>,
) -> Result<&'a mut LearningSessionHost, String> {
    let runtime = RuntimeDirs::resolve(control_root, control_root)?;
    let target_schema = requested_schema_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| resolved_deployed_schema_id(&runtime))
        .or_else(|| {
            deployed_schemas(&runtime.user_data_dir)
                .into_iter()
                .next()
                .map(|s| s.id)
        })
        .ok_or_else(|| "no active deployed schema".to_string())?;
    let reload_signature = ReloadStamp::current_signature(control_root);

    let needs_rebuild = match slot.as_ref() {
        Some(host) => {
            host.runtime_user_dir != runtime.user_data_dir
                || host.reload_signature != reload_signature
        }
        None => true,
    };

    if needs_rebuild {
        if let Some(old) = slot.take() {
            let owns = old.owns_rime;
            let snap = old._snapshot;
            drop(old.session);
            if owns {
                let _ = finalize_rime();
            }
            drop(snap);
        }
        let already_init = *lock_ignore_poison(&RIME_INITIALIZED);
        let (snapshot, owns_rime) = if !already_init {
            let snap = preview::PreviewDirectory::snapshot(&runtime)?;
            let dirs = RuntimeDirs::flat(snap.path(), &runtime.user_data_dir);
            setup_rime(
                &dirs,
                &snap.path().join("log").to_string_lossy(),
                false,
                &runtime.user_data_dir,
            );
            *lock_ignore_poison(&RIME_INITIALIZED) = true;
            (Some(snap), true)
        } else {
            (None, false)
        };
        let session = create_session().map_err(|e| format!("create learning session: {e:?}"))?;
        if let Ok(active) = session.status() {
            if active.schema_id() != target_schema {
                let _ = select_schema_checked(&session, &target_schema);
            }
        } else {
            let _ = select_schema_checked(&session, &target_schema);
        }
        unsafe {
            let api = rime_get_api();
            if let Some(set) = rime_api_member!(api, set_option) {
                set(session.session_id, c"ascii_mode".as_ptr(), 0);
            }
        }
        clear_raw_session(&session);
        let (schema_id, schema_name) = match session.status() {
            Ok(status) => (
                status.schema_id().to_string(),
                status.schema_name().to_string(),
            ),
            Err(_) => (target_schema.clone(), target_schema.clone()),
        };
        *slot = Some(LearningSessionHost {
            runtime_user_dir: runtime.user_data_dir,
            reload_signature,
            schema_id,
            schema_name,
            session,
            _snapshot: snapshot,
            owns_rime,
        });
    } else if let Some(host) = slot.as_mut() {
        if host.schema_id != target_schema {
            select_schema_checked(&host.session, &target_schema)?;
            unsafe {
                let api = rime_get_api();
                if let Some(set) = rime_api_member!(api, set_option) {
                    set(host.session.session_id, c"ascii_mode".as_ptr(), 0);
                }
            }
            clear_raw_session(&host.session);
            if let Ok(status) = host.session.status() {
                host.schema_id = status.schema_id().to_string();
                host.schema_name = status.schema_name().to_string();
            } else {
                host.schema_id = target_schema;
            }
        }
    }
    Ok(slot.as_mut().expect("learning session initialized"))
}

fn read_learning_state(
    host: &LearningSessionHost,
    accepted: bool,
    committed: Option<String>,
) -> learning_rime::LearningRimeState {
    let select_keys =
        session_select_keys(&host.session).unwrap_or_else(|| DEFAULT_SELECT_KEYS.to_string());
    let preedit = host
        .session
        .context()
        .and_then(|ctx| ctx.composition().preedit.map(str::to_string))
        .unwrap_or_default();
    let raw_input = raw_session_input(&host.session);
    let candidates = extract_all_candidates(&host.session, 6)
        .unwrap_or_default()
        .into_iter()
        .enumerate()
        .map(|(idx, cand)| {
            let label = select_keys
                .chars()
                .nth(idx)
                .map(|c| c.to_string())
                .unwrap_or_else(|| (idx + 1).to_string());
            learning_rime::LearningRimeCandidate {
                text: cand.text,
                comment: cand.comment.unwrap_or_default(),
                label,
            }
        })
        .collect();
    learning_rime::LearningRimeState {
        available: true,
        schema_id: host.schema_id.clone(),
        schema_name: host.schema_name.clone(),
        preedit,
        raw_input,
        committed: committed.filter(|c| !c.is_empty()),
        candidates,
        accepted,
        select_keys,
    }
}

fn probe_single_code(
    session: &rime_api::Session,
    select_keys: &str,
    word: &str,
    code: &str,
    allow_prefix_shortcut: bool,
    out: &mut Vec<learning_rime::LearningVerifiedCode>,
) {
    clear_raw_session(session);
    let chars: Vec<char> = code.chars().collect();
    if chars.is_empty() {
        return;
    }
    let mut prefix = String::new();
    for (idx, &ch) in chars.iter().enumerate() {
        prefix.push(ch);
        let _ = session.process_key(key_event(u32::from(ch), 0));
        if let Some(commit) = session.commit() {
            if commit.text() == word {
                out.push(learning_rime::LearningVerifiedCode {
                    code: prefix.clone(),
                    effective_keys: prefix,
                    candidate_index: 0,
                    auto_commit: true,
                    needs_space: false,
                });
                clear_raw_session(session);
                return;
            }
            // Auto-committed something else — this code sequence does not produce `word`.
            clear_raw_session(session);
            return;
        }
        let is_last = idx + 1 == chars.len();
        if !is_last && allow_prefix_shortcut {
            if let Some(cands) = extract_all_candidates(session, 1) {
                if cands.first().is_some_and(|c| c.text == word) {
                    out.push(learning_rime::LearningVerifiedCode {
                        code: prefix.clone(),
                        effective_keys: prefix.clone(),
                        candidate_index: 0,
                        auto_commit: false,
                        needs_space: true,
                    });
                }
            }
        }
    }
    if let Some(cands) = extract_all_candidates(session, 9) {
        if let Some(pos) = cands.iter().position(|c| c.text == word) {
            if pos == 0 {
                out.push(learning_rime::LearningVerifiedCode {
                    code: code.to_string(),
                    effective_keys: code.to_string(),
                    candidate_index: 0,
                    auto_commit: false,
                    needs_space: true,
                });
            } else if let Some(sel) = select_keys.chars().nth(pos) {
                let mut eff = code.to_string();
                eff.push(sel);
                out.push(learning_rime::LearningVerifiedCode {
                    code: code.to_string(),
                    effective_keys: eff,
                    candidate_index: pos,
                    auto_commit: false,
                    needs_space: false,
                });
            }
        }
    }
    clear_raw_session(session);
}

pub(crate) fn learning_verify_codes(
    control_root: &Path,
    schema_id: Option<&str>,
    requests: &[(String, Vec<String>)],
    phrase_concats: &[(String, Vec<String>)],
) -> Result<
    (
        String,
        String,
        HashMap<String, Vec<learning_rime::LearningVerifiedCode>>,
    ),
    String,
> {
    let _rime = rime_api_lock();
    let mut slot = lock_ignore_poison(&LEARNING_SESSION);
    let host = ensure_learning_session_locked(&mut slot, control_root, schema_id)?;
    clear_raw_session(&host.session);
    let select_keys =
        session_select_keys(&host.session).unwrap_or_else(|| DEFAULT_SELECT_KEYS.to_string());
    let mut verified: HashMap<String, Vec<learning_rime::LearningVerifiedCode>> = HashMap::new();

    for (word, codes) in requests {
        let mut found = Vec::new();
        for code in codes.iter().take(6) {
            probe_single_code(&host.session, &select_keys, word, code, true, &mut found);
        }
        if !found.is_empty() {
            found.sort_by(|a, b| {
                a.effective_keys
                    .chars()
                    .count()
                    .cmp(&b.effective_keys.chars().count())
                    .then_with(|| a.candidate_index.cmp(&b.candidate_index))
                    .then_with(|| b.auto_commit.cmp(&a.auto_commit))
                    .then_with(|| a.effective_keys.cmp(&b.effective_keys))
            });
            let mut seen = std::collections::HashSet::new();
            found.retain(|item| seen.insert(item.effective_keys.clone()));
            found.truncate(6);
            verified.insert(word.clone(), found);
        }
    }

    for (phrase, codes) in phrase_concats {
        if verified.contains_key(phrase) {
            continue;
        }
        let mut found = Vec::new();
        for code in codes.iter().take(2) {
            probe_single_code(&host.session, &select_keys, phrase, code, false, &mut found);
        }
        // Only keep synthesized phrase codes that rank cleanly (top 2 candidates).
        found.retain(|item| item.candidate_index <= 1);
        if !found.is_empty() {
            found.sort_by(|a, b| {
                a.effective_keys
                    .chars()
                    .count()
                    .cmp(&b.effective_keys.chars().count())
                    .then_with(|| a.candidate_index.cmp(&b.candidate_index))
                    .then_with(|| a.effective_keys.cmp(&b.effective_keys))
            });
            let mut seen = std::collections::HashSet::new();
            found.retain(|item| seen.insert(item.effective_keys.clone()));
            found.truncate(4);
            verified.insert(phrase.clone(), found);
        }
    }

    clear_raw_session(&host.session);
    Ok((host.schema_id.clone(), host.schema_name.clone(), verified))
}

pub(crate) fn learning_process_key(
    control_root: &Path,
    schema_id: Option<&str>,
    keycode: u32,
    mask: u32,
) -> Result<learning_rime::LearningRimeState, String> {
    let _rime = rime_api_lock();
    let mut slot = lock_ignore_poison(&LEARNING_SESSION);
    let host = ensure_learning_session_locked(&mut slot, control_root, schema_id)?;
    let status = host.session.process_key(key_event(keycode, mask));
    let committed = host.session.commit().map(|c| c.text().to_string());
    Ok(read_learning_state(
        host,
        matches!(status, KeyStatus::Accept),
        committed,
    ))
}

pub(crate) fn learning_reset_session(
    control_root: &Path,
    schema_id: Option<&str>,
) -> Result<learning_rime::LearningRimeState, String> {
    let _rime = rime_api_lock();
    let mut slot = lock_ignore_poison(&LEARNING_SESSION);
    let host = ensure_learning_session_locked(&mut slot, control_root, schema_id)?;
    clear_raw_session(&host.session);
    Ok(read_learning_state(host, true, None))
}
