use super::*;
use crate::preview;
use librime_sys::{rime_get_api, RimeApi};
use rime_api::create_session;
use std::path::Path;

pub(crate) fn preview_deployed_candidates(
    user_dir: &Path,
    request: &PreviewRequest,
    snapshot_ready: Option<&mut dyn FnMut() -> Result<(), String>>,
) -> Result<CandidatePreview, String> {
    request.validate()?;
    let runtime = RuntimeDirs::resolve(user_dir, user_dir)?;
    #[cfg(windows)]
    let _build_reader = isolated_deploy::VersionedBuildReader::acquire(&runtime)?;
    let schema = resolved_deployed_schema_id(&runtime).ok_or("no active deployed schema")?;
    let directory = preview::PreviewDirectory::snapshot(&runtime)?;
    let _rime = rime_api_lock();
    if *lock_ignore_poison(&RIME_INITIALIZED) {
        return Err("candidate preview requires a fresh child process".into());
    }
    // Rime's user config and user dictionaries are writable only in this snapshot.
    // Compiled dictionaries/models remain in the original, read-only data search path.
    let dirs = RuntimeDirs::flat(directory.path(), &runtime.user_data_dir);
    #[cfg(target_os = "macos")]
    let live_data_stamp = || {
        use std::os::unix::fs::MetadataExt;

        let identity = |path: &Path| match std::fs::metadata(path) {
            Ok(meta) => Ok(Some((
                meta.dev(),
                meta.ino(),
                meta.ctime(),
                meta.ctime_nsec(),
            ))),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(format!("inspect compiled preview data: {error}")),
        };
        let mut watched = vec![
            dirs.prebuilt_data_dir.clone(),
            runtime.user_data_dir.join(WANXIANG_GRAMMAR_FILE),
        ];
        watched.extend(SENTENCE_MODEL_FILES.map(|name| runtime.user_data_dir.join(name)));
        watched.push(user_dir.join("models").join("sentence-model.safetensors"));
        watched.push(user_dir.join("models").join("sentence-model-25m.safetensors"));
        for model in deployed_grammar_model_files(&runtime.user_data_dir) {
            if !watched.contains(&model) {
                watched.push(model);
            }
        }
        watched
            .into_iter()
            .map(|path| identity(&path))
            .collect::<Result<Vec<_>, String>>()
    };
    #[cfg(target_os = "macos")]
    let live_data_before = snapshot_ready.is_some().then(live_data_stamp).transpose()?;
    if let Some(ready) = snapshot_ready {
        ready()?;
    }
    let log_dir = directory.path().join("log");
    let _ = std::fs::create_dir_all(&log_dir);
    setup_rime(&dirs, &log_dir, false, &runtime.user_data_dir)?;
    *lock_ignore_poison(&RIME_INITIALIZED) = true;
    let result = preview_session(&schema, request, true);
    let finalized = finalize_rime();
    let preview = result.and_then(|preview| finalized.map(|()| preview))?;
    #[cfg(target_os = "macos")]
    if let Some(before) = live_data_before {
        if live_data_stamp()? != before {
            return Err("Compiled preview data changed during candidate preview".into());
        }
    }
    Ok(preview)
}

pub(crate) fn preview_session(
    schema_id: &str,
    request: &PreviewRequest,
    isolated: bool,
) -> Result<CandidatePreview, String> {
    request.validate()?;
    let _rime = rime_api_lock();
    // Creating a raw session restores the saved schema without ApplySchema's Save().
    let session = create_session().map_err(|e| format!("create preview session: {e:?}"))?;
    let active = session
        .status()
        .map_err(|e| format!("read preview schema: {e:?}"))?;
    if active.schema_id() != schema_id {
        if !isolated {
            return Err("active preview schema differs from the saved schema".into());
        }
        select_schema_checked(&session, schema_id)?;
    }
    let clear = unsafe {
        let api = rime_get_api();
        let set = rime_api_member!(api, set_option).ok_or("preview options API is unavailable")?;
        set(session.session_id, c"ascii_mode".as_ptr(), 0);
        rime_api_member!(api, clear_composition).ok_or("preview clear API is unavailable")?
    };
    let mut page_size = request.page_size;
    let mut candidates = Vec::new();
    let mut preedit = None;
    for probe_key in [b'f', b'a', b'h', b'w', b'2', b'g'] {
        session.process_key(key_event(u32::from(probe_key), 0));
        let context = session.context().ok_or("read preview context failed")?;
        let configured = u8::try_from(context.menu().page_size)
            .ok()
            .filter(|size| *size > 0)
            .ok_or("invalid deployed candidate page size")?;
        let effective_page_size = request.page_size.unwrap_or(configured);
        page_size = Some(effective_page_size);
        let probed: Vec<PreviewCandidate> =
            extract_all_candidates(&session, usize::from(effective_page_size))
                .ok_or("candidate preview iterator is unavailable")?
                .into_iter()
                .map(|candidate| PreviewCandidate {
                    text: candidate.text,
                    comment: candidate.comment.unwrap_or_default(),
                })
                .collect();
        let probed_preedit = context
            .composition()
            .preedit
            .filter(|text| !text.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| (probe_key as char).to_string());
        unsafe {
            clear(session.session_id);
        }
        if !probed.is_empty() {
            candidates = probed;
            preedit = Some(probed_preedit);
            break;
        }
        if preedit.is_none() {
            preedit = Some(probed_preedit);
        }
    }
    Ok(CandidatePreview {
        candidates,
        page_size: page_size.ok_or("invalid deployed candidate page size")?,
        preedit,
    })
}
