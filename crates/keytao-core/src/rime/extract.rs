use super::*;
use librime_sys::{rime_get_api, RimeApi, RimeCandidateListIterator, RimeContext};
use std::ffi::CStr;
use std::sync::atomic::Ordering;

/// Snapshot after a state-changing call: takes the pending commit with it.
pub(super) fn extract_state_with_commit(engine: &RimeBackend) -> ImeState {
    let committed = engine.session.commit().map(|c| c.text().to_string());
    if committed.is_some() {
        // A mouse or touch selection comes without a key press.
        backend::save_commit_of_other_session(engine.session.session_id);
        backend::LAST_COMMIT_SESSION.store(engine.session.session_id, Ordering::Relaxed);
        if !backend::get_session_option(&engine.session, "private_mode") {
            PROCESS_RIME.record_word_mutation();
        }
    }
    extract_state(engine, committed)
}

/// Snapshot for read-only queries: leaves the pending commit for the next
/// key event so that no text is dropped on the floor.
pub(super) fn extract_state_readonly(engine: &RimeBackend) -> ImeState {
    extract_state(engine, None)
}

pub(super) fn session_select_keys(session: &rime_api::Session) -> Option<String> {
    let ctx = session.context()?;
    ctx.menu().select_keys.map(|keys: &str| keys.to_string())
}

fn extract_state(engine: &RimeBackend, committed: Option<String>) -> ImeState {
    let session = &engine.session;
    let status = session.status().ok();
    let ascii_mode = status.as_ref().map(|s| s.is_ascii_mode).unwrap_or(false);
    let schema_id = status
        .as_ref()
        .map(|s| s.schema_id().to_string())
        .unwrap_or_default();
    let schema_name = status
        .as_ref()
        .map(|s| s.schema_name().to_string())
        .unwrap_or_default();
    let (chord_composer, schema_shortcuts, modifier_taps) = {
        let cached = engine.schema_key_policy(&schema_id);
        (
            cached.chord_composer,
            cached.shortcuts.clone(),
            cached.modifier_taps.clone(),
        )
    };
    let Some(ctx) = session.context() else {
        return ImeState {
            committed,
            delete_before: 0,
            replace_original: None,
            ascii_mode,
            chord_composer,
            schema_shortcuts,
            modifier_taps,
            schema_id,
            schema_name,
            ..ImeState::empty()
        };
    };

    let comp = ctx.composition();
    let preedit = comp.preedit.unwrap_or("").to_string();
    // librime counts in UTF-8 bytes; the contract is Unicode scalars.
    let cursor = char_offset_from_utf8(&preedit, comp.cursor_pos);
    let sel_start = char_offset_from_utf8(&preedit, comp.sel_start);
    let sel_end = char_offset_from_utf8(&preedit, comp.sel_end);

    let menu = ctx.menu();
    let candidates: Vec<Candidate> = menu
        .candidates
        .iter()
        .map(|c| Candidate {
            text: c.text.to_string(),
            comment: c.comment.map(|s: &str| s.to_string()),
            ..Candidate::default()
        })
        .collect();

    let is_last_page = candidates.is_empty() || menu.is_last_page;

    ImeState {
        preedit,
        commit_preview: unsafe { context_commit_preview(&ctx.raw()) },
        cursor,
        sel_start,
        sel_end,
        candidates,
        prediction: false,
        prediction_source: None,
        prediction_loading: false,
        cloud_start: None,
        cloud_focused: false,
        highlighted_candidate_index: menu.highlighted_candidate_index,
        page_size: menu.page_size,
        page: menu.page_no,
        is_last_page,
        committed,
        delete_before: 0,
        replace_original: None,
        select_keys: menu.select_keys.map(|s: &str| s.to_string()),
        ascii_mode,
        switch_hint: None,
        chord_composer,
        schema_shortcuts,
        ai_shortcuts: Vec::new(),
        ai_bindings: Vec::new(),
        ai_action: None,
        voice_shortcut: None,
        voice_toggle: false,
        modifier_taps,
        schema_id,
        schema_name,
    }
}

/// The context must still own the preview pointer returned by librime.
unsafe fn context_commit_preview(context: &RimeContext) -> String {
    if context.menu.num_candidates > 0 {
        candidate_string(context.commit_text_preview)
    } else {
        String::new()
    }
}

pub(super) fn extract_all_candidates(
    session: &rime_api::Session,
    max_count: usize,
) -> Option<Vec<Candidate>> {
    if max_count == 0 {
        return Some(Vec::new());
    }
    unsafe {
        let api = rime_get_api();
        let candidate_list_begin = rime_api_member!(api, candidate_list_begin)?;
        let candidate_list_next = rime_api_member!(api, candidate_list_next)?;
        let candidate_list_end = rime_api_member!(api, candidate_list_end)?;
        let mut iterator =
            std::mem::MaybeUninit::<RimeCandidateListIterator>::zeroed().assume_init();
        if candidate_list_begin(session.session_id, &mut iterator) == 0 {
            return None;
        }

        let mut candidates = Vec::new();
        loop {
            let text = candidate_string(iterator.candidate.text);
            let comment = candidate_optional_string(iterator.candidate.comment);
            if !text.is_empty() {
                candidates.push(Candidate {
                    text,
                    comment,
                    ..Candidate::default()
                });
            }
            if candidates.len() >= max_count {
                break;
            }
            if candidate_list_next(&mut iterator) == 0 {
                break;
            }
        }
        candidate_list_end(&mut iterator);
        Some(candidates)
    }
}

unsafe fn candidate_string(value: *mut std::os::raw::c_char) -> String {
    if value.is_null() {
        String::new()
    } else {
        CStr::from_ptr(value).to_string_lossy().into_owned()
    }
}

unsafe fn candidate_optional_string(value: *mut std::os::raw::c_char) -> Option<String> {
    if value.is_null() {
        None
    } else {
        let value = CStr::from_ptr(value).to_string_lossy().into_owned();
        (!value.is_empty()).then_some(value)
    }
}

#[cfg(test)]
mod tests {
    use super::{context_commit_preview, ImeState};
    use librime_sys::RimeContext;
    use std::ffi::CString;

    #[test]
    fn commit_preview_preserves_converted_prefix_and_requires_a_candidate() {
        librime_sys::rime_struct!(context: RimeContext);
        let preview = CString::new("已转换之").unwrap();
        context.commit_text_preview = preview.as_ptr().cast_mut();
        context.menu.num_candidates = 3;
        context.menu.highlighted_candidate_index = 1;
        assert_eq!(unsafe { context_commit_preview(&context) }, "已转换之");

        // Rime may preview raw input even when the menu has no candidate.
        let raw = CString::new("zz").unwrap();
        context.commit_text_preview = raw.as_ptr().cast_mut();
        context.menu.num_candidates = 0;
        assert_eq!(unsafe { context_commit_preview(&context) }, "");
        assert!(ImeState::empty().commit_preview.is_empty());
    }
}
