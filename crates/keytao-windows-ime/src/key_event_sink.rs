//! ITfKeyEventSink + ITfCompositionSink — the hot path for all keystrokes.
//!
//! Key handling mirrors keytao-linux-ime/src/wayland_backend.rs:
//!   VK → X11 keysym → ImeEngineBackend::process_key() → ImeState
//!   committed text  → write via TSF edit session (ITfInsertAtSelection)
//!   preedit text    → manage ITfComposition
//!   candidate list  → update CandidateWindow (same tiny-skia panel as Linux)

use std::{
    cell::{Cell, RefCell},
    rc::Rc,
    time::{Duration, Instant},
};

use std::sync::atomic::{AtomicUsize, Ordering};

use keytao_core::{
    key_policy,
    runtime_log::{self, Level},
    utf16_offset_from_chars, ImeState, KeyProcessResult,
};
use windows::{
    core::{implement, Interface, Result, GUID, PCWSTR, VARIANT},
    Win32::{
        Foundation::{
            BOOL, E_FAIL, E_INVALIDARG, E_UNEXPECTED, HWND, LPARAM, POINT, RECT, S_FALSE, WPARAM,
        },
        Graphics::Gdi::{
            ClientToScreen, GetMonitorInfoW, MonitorFromPoint, MonitorFromWindow, MONITORINFO,
            MONITOR_DEFAULTTONEAREST,
        },
        System::Threading::{GetCurrentProcessId, GetCurrentThreadId},
        UI::Input::KeyboardAndMouse::{
            GetKeyboardLayout, SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT,
            KEYEVENTF_KEYUP, KEYEVENTF_UNICODE, VIRTUAL_KEY, VK_BACK, VK_CAPITAL, VK_LWIN, VK_RWIN,
        },
        UI::TextServices::*,
        UI::WindowsAndMessaging::{
            GetAncestor, GetClientRect, GetForegroundWindow, GetGUIThreadInfo,
            GetMessageExtraInfo, GetWindowThreadProcessId, IsIconic, IsWindow, IsWindowVisible,
            GA_ROOT, GA_ROOTOWNER, GUITHREADINFO,
        },
    },
};

use crate::{
    ai_key_tracker::{AiKeyTracker, ClaimedAiKey, PhysicalKey},
    composition_rules::{
        composition_end_retry_delay_ms, composition_end_to_finish_first,
        leftover_to_delete_on_host_termination, may_process_key, may_terminate_composition,
        should_backoff_composition_end_failure, should_drop_pending_context, should_retry_commit,
    },
    deferred_keys::{DeferredKey, KeyEventSource},
    edit_session::{
        take_selection_range, with_async_dontcare_write_session, with_async_read_session,
        with_async_write_session, with_read_session, with_write_session,
    },
    engine_backend::ImeEngineBackend,
    globals::DllActivityGuard,
    guard,
    key_map::{
        ai_shortcut_binding, ascii_mode_rejects_key, chord_keysym_for_vk, current_mod_mask,
        is_application_shortcut, is_caps_lock_vk, is_enter_vk, modifier_tap_is_alone,
        modifier_tap_keysym, rime_mod_mask_for_vk, schema_shortcut_key,
        should_bypass_empty_composition, should_eat_key, vk_to_keysym, voice_shortcut_key,
        RIME_RELEASE_MASK,
    },
    candidate_win::client_area_animations_enabled,
    panel_anchor::{start_panel_anchor, PanelAnchor},
    panel_placement::{
        allows_no_text_fallback, clamp_utf16_fetched, clamped_estimated_anchor_x,
        classify_tail_shift, correction_tail_matches, decide_anchor_on_redraw,
        decide_key_passthrough_action, estimated_text_advance,
        prefer_last_shown_over_corner_fallback, verify_tsf_read_utf16,
        word_rect_precedes_caret, AnchorRedrawDecision, CaretMeasurementSource,
        PassedThroughKeyAction, ScreenPoint, ScreenRect, ShownCorrectionAnchor,
        SurroundingReplaceOutcome, TailShiftStatus,
    },
    solo_shift::{modifier_tap_matches, modifier_tap_should_apply, record_modifier_tap},
    state::{
        append_diagnostic, apply_pending_session_reset, clear_host_ascii_override,
        clear_input_after_composition_terminated, clear_input_for_blocked_context,
        clear_layout_sink, clear_stale_correction_session, defer_ime_ui_hide, diagnostics_enabled,
        embedded_composition, fallback_focus_window, flush_pending_ime_ui, hide_candidate_window, host_is_uiless,
        input_is_blocked, layout_sink_context, poll_engine_builds, post_pending_ime_ui,
        prime_theme_resolver, refresh_engine_for_focus, refresh_input_context,
        reset_input_for_focus_change, start_engine_warmup, start_reload_if_needed,
        store_layout_sink, sync_input_policy, update_ime_windows, update_language_bar_mode,
        with_current_theme, CaretPosition, LayoutSinkRegistration, SharedState, TsfState,
        WeakState,
    },
};

static KEY_DIAGNOSTIC_COUNT: AtomicUsize = AtomicUsize::new(0);
const KEY_DIAGNOSTIC_LIMIT: usize = 65_536;

macro_rules! append_key_diagnostic {
    ($($arg:tt)*) => {
        if diagnostics_enabled()
            && KEY_DIAGNOSTIC_COUNT.fetch_add(1, Ordering::Relaxed) < KEY_DIAGNOSTIC_LIMIT
        {
            append_diagnostic(format!($($arg)*));
        }
    };
}

fn upgrade_state(state: &WeakState) -> Option<SharedState> {
    state.upgrade()
}

fn modifier_tap_enabled(st: &TsfState, keysym: u32) -> bool {
    matches!(keysym, 0xffe1 | 0xffe2)
        || st
            .ime_state
            .as_ref()
            .is_some_and(|ime| key_policy::is_configured_modifier_tap(keysym, ime))
}

fn record_modifier_press(state: &SharedState, keysym: u32, lparam: isize, mods: u32) {
    let mut st = state.borrow_mut();
    st.modifier_tap_press = if st.keyboard_open
        && modifier_tap_enabled(&st, keysym)
        && modifier_tap_is_alone(keysym, mods)
    {
        record_modifier_tap(st.modifier_tap_press, keysym, lparam, Instant::now())
    } else {
        None
    };
}

fn modifier_tap_pending(st: &TsfState, keysym: u32, mods: u32) -> bool {
    modifier_tap_matches(st.modifier_tap_press, keysym, Instant::now())
        && modifier_tap_enabled(st, keysym)
        && modifier_tap_is_alone(keysym, mods)
}

// ── Composition helpers ───────────────────────────────────────────────────────

fn normalize_commit_newlines(text: &str) -> String {
    let mut normalized = String::with_capacity(text.len());
    let mut previous = '\0';
    for character in text.chars() {
        if character == '\n' && previous != '\r' {
            normalized.push('\r');
        }
        normalized.push(character);
        previous = character;
    }
    normalized
}

#[cfg(test)]
mod commit_text_tests {
    use super::normalize_commit_newlines;

    #[test]
    fn commit_newlines_preserve_existing_carriage_returns_and_unicode() {
        for (input, expected) in [
            ("a\nb", "a\r\nb"),
            ("a\r\nb", "a\r\nb"),
            ("\n\n", "\r\n\r\n"),
            ("a\u{200b}\nb", "a\u{200b}\r\nb"),
            ("a\rb", "a\rb"),
            ("甲😀\n乙", "甲😀\r\n乙"),
        ] {
            assert_eq!(normalize_commit_newlines(input), expected);
        }
    }
}

fn to_wide(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

/// Create the native composition before any text write, so a later failure
/// cannot lose the only handle needed to clean it up.
fn start_composition(
    ec: u32,
    context: &ITfContext,
    comp_sink: &ITfCompositionSink,
) -> Result<ITfComposition> {
    unsafe {
        // Get insertion point (query only — don't insert yet)
        let ins: ITfInsertAtSelection = context.cast()?;
        let mut raw_range = std::ptr::null_mut();
        (ins.vtable().InsertTextAtSelection)(
            ins.as_raw(),
            ec,
            TF_IAS_QUERYONLY,
            PCWSTR::null(),
            0,
            &mut raw_range,
        )
        .ok()?;
        if raw_range.is_null() {
            return Err(E_FAIL.into());
        }
        let range = ITfRange::from_raw(raw_range);

        let ctx_comp: ITfContextComposition = context.cast()?;
        ctx_comp.StartComposition(ec, &range, comp_sink)
    }
}

/// Update preedit text on an existing composition.
fn update_composition_text(
    ec: u32,
    context: &ITfContext,
    composition: &ITfComposition,
    preedit: &str,
    cursor: usize,
    display_attribute_atom: Option<u32>,
    input: (&SharedState, u64),
    written: &Cell<bool>,
) -> Result<()> {
    unsafe {
        let range = composition.GetRange()?;
        require_current_input(Some(input))?;
        let wide = to_wide(preedit);
        range.SetText(ec, 0, &wide)?;
        written.set(true);
        let mut st = input.0.borrow_mut();
        st.written_preedits
            .retain(|(identity, _, _)| *identity != composition.as_raw() as usize);
        st.written_preedits.push((
            composition.as_raw() as usize,
            context.clone(),
            preedit.to_owned(),
        ));
        drop(st);
        require_current_input(Some(input))?;
        set_composition_display_attribute(ec, context, &range, display_attribute_atom)?;
        set_composition_cursor(ec, context, &range, preedit, cursor, input)?;
    }
    Ok(())
}

fn set_composition_cursor(
    ec: u32,
    context: &ITfContext,
    composition_range: &ITfRange,
    preedit: &str,
    cursor: usize,
    input: (&SharedState, u64),
) -> Result<()> {
    unsafe {
        let caret = composition_range.Clone()?;
        caret.Collapse(ec, TF_ANCHOR_START)?;
        // `ImeState::cursor` counts Unicode scalars; TSF ranges count UTF-16
        // code units.
        let requested = utf16_offset_from_chars(preedit, cursor) as i32;
        let mut shifted = 0;
        caret.ShiftEnd(ec, requested, &mut shifted, std::ptr::null())?;
        caret.Collapse(ec, TF_ANCHOR_END)?;
        require_current_input(Some(input))?;

        let mut selections = [TF_SELECTION::default()];
        selections[0].range = std::mem::ManuallyDrop::new(Some(caret));
        selections[0].style.ase = TF_AE_END;
        selections[0].style.fInterimChar = BOOL::from(false);
        let result = context.SetSelection(ec, &selections);
        std::mem::ManuallyDrop::drop(&mut selections[0].range);
        result?;
    }
    Ok(())
}

/// Commit (end) the composition, writing the final committed text.
fn end_composition(
    ec: u32,
    context: &ITfContext,
    composition: &ITfComposition,
    committed: Option<&str>,
) -> Result<()> {
    end_composition_with_commit_tracking(ec, context, composition, committed, None, None)
}

fn end_composition_with_commit_tracking(
    ec: u32,
    context: &ITfContext,
    composition: &ITfComposition,
    committed: Option<&str>,
    written: Option<&Cell<bool>>,
    input: Option<(&SharedState, u64)>,
) -> Result<()> {
    unsafe {
        let range = composition.GetRange()?;
        require_current_input(input)?;
        clear_composition_display_attribute(ec, context, &range);
        require_current_input(input)?;
        let wide = committed
            .map(|text| to_wide(&normalize_commit_newlines(text)))
            .unwrap_or_default();
        range.SetText(ec, 0, &wide)?;
        if let Some((state, _)) = input {
            forget_written_preedit(state, composition.as_raw() as usize);
        }
        if committed.is_some() {
            if let Some(written) = written {
                written.set(true);
            }
        }

        // SetText can leave the document selection spanning the old
        // composition range. Collapse it after the committed text so a
        // top-up result containing both commit and new preedit starts the new
        // composition after the committed character instead of before it.
        if committed.is_some() {
            let caret = range.Clone()?;
            caret.Collapse(ec, TF_ANCHOR_END)?;
            require_current_input(input)?;
            let mut selections = [TF_SELECTION::default()];
            selections[0].range = std::mem::ManuallyDrop::new(Some(caret));
            selections[0].style.ase = TF_AE_NONE;
            selections[0].style.fInterimChar = BOOL::from(false);
            let result = context.SetSelection(ec, &selections);
            std::mem::ManuallyDrop::drop(&mut selections[0].range);
            result?;
            require_current_input(input)?;
        }
        composition.EndComposition(ec)?;
    }
    Ok(())
}

fn require_current_input(input: Option<(&SharedState, u64)>) -> Result<()> {
    if input.is_some_and(|(state, generation)| state.borrow().input_generation != generation) {
        return Err(E_UNEXPECTED.into());
    }
    Ok(())
}

fn set_composition_display_attribute(
    ec: u32,
    context: &ITfContext,
    range: &ITfRange,
    atom: Option<u32>,
) -> Result<()> {
    let Some(atom) = atom else {
        return Ok(());
    };
    unsafe {
        let property = context.GetProperty(&GUID_PROP_ATTRIBUTE)?;
        let value = VARIANT::from(atom as i32);
        property.SetValue(ec, range, &value)?;
    }
    Ok(())
}

fn clear_composition_display_attribute(ec: u32, context: &ITfContext, range: &ITfRange) {
    unsafe {
        if let Ok(property) = context.GetProperty(&GUID_PROP_ATTRIBUTE) {
            let _ = property.Clear(ec, range);
        }
    }
}

/// What one `GetTextExt` attempt yielded.
///
/// `position` stays `None` when the host has not laid the text out yet
/// (`TF_E_NOLAYOUT`) or refuses the query; the owner window is still usable in
/// that case, so the two answers are kept apart.
#[derive(Clone)]
struct CaretProbe {
    owner_hwnd: HWND,
    position: Option<(i32, i32)>,
    line_top: Option<i32>,
    /// Verified `(left, top, bottom)` anchor for an inline correction card
    /// placed directly above the wrong word.
    correction_anchor: Option<(i32, i32, i32)>,
    /// True when the live text before the caret no longer matches `replace_tail`
    /// so the stale correction must not be shown.
    stale_correction: bool,
    /// Clipped extent inside the owner monitor; used only if unclipped,
    /// system, cached, and accessibility carets all fail, before falling back
    /// to the top-left viewport corner.
    clipped_position: Option<(i32, i32)>,
    // An editing viewport is a last-resort panel anchor, never a caret.
    viewport: Option<RECT>,
}

impl CaretProbe {
    fn empty(owner_hwnd: HWND, viewport: Option<RECT>) -> Self {
        Self {
            owner_hwnd,
            position: None,
            line_top: None,
            correction_anchor: None,
            stale_correction: false,
            clipped_position: None,
            viewport,
        }
    }
}

#[derive(Clone)]
pub(crate) struct PendingWindowUpdate {
    context: ITfContext,
    input_generation: u64,
    ime_state: ImeState,
    caret: CaretProbe,
    document_mgr: Option<ITfDocumentMgr>,
    show_mode_hint: bool,
    embedded: bool,
    reposition_only: bool,
    preedit_changed: bool,
    key_started: Option<Instant>,
}

pub(crate) struct PendingCommitRetry {
    context: ITfContext,
    client_id: u32,
    input_generation: u64,
    ime_state: ImeState,
}

pub(crate) struct PendingAccessibleCorrection {
    pub(crate) context_raw: usize,
    pub(crate) shown: ShownCorrectionAnchor,
    pub(crate) input_generation: u64,
    pub(crate) delete_chars: usize,
    pub(crate) insert_text: String,
}

fn is_lone_modifier_vk(vk: u16, lparam: isize) -> bool {
    modifier_tap_keysym(vk, lparam).is_some()
        || matches!(VIRTUAL_KEY(vk), VK_LWIN | VK_RWIN | VK_CAPITAL)
}

/// Called in one place (the `OnTestKeyDown`/`OnKeyDown` wrapper) whenever a
/// non-synthetic, non-lone-modifier key press returns `FALSE` to the host.
/// Sends `key_left_to_application(keysym, mask)` to the session only when a
/// prediction can exist (zero IPC traffic during plain English typing, at most
/// one message per key), drops any shown correction anchor and pending
/// accessible correction, clears standalone prediction/correction state, and
/// hides the card.
fn handle_key_left_to_application(
    state: &SharedState,
    vk: u16,
    lparam: isize,
    keysym: u32,
    mask: u32,
) {
    let (session_to_notify, should_hide) = {
        let Ok(mut st) = state.try_borrow_mut() else {
            return;
        };
        let had_anchor = st.shown_correction_anchor.take().is_some();
        st.pending_accessible_correction = None;
        st.prediction_poll_ticks = 0;
        st.prediction_context = None;
        let standalone_prediction = st
            .ime_state
            .as_ref()
            .is_some_and(|ime| ime.preedit.is_empty() && ime.has_visible_prediction());
        let had_cloud = st
            .ime_state
            .as_ref()
            .is_some_and(|ime| ime.cloud_start.is_some() || ime.prediction_loading);
        if standalone_prediction || had_anchor || had_cloud {
            st.prediction_gate.ensure_possible();
        }
        let session_to_notify = if st.prediction_gate.should_notify_key_left(vk, lparam) {
            st.session()
        } else {
            None
        };
        if standalone_prediction {
            st.clear_ime_state();
        } else if let Some(ime) = st.ime_state.as_mut() {
            if let Some(cloud_start) = ime.cloud_start.take() {
                ime.candidates.truncate(cloud_start);
            }
            ime.prediction_loading = false;
        }
        (session_to_notify, standalone_prediction || had_anchor)
    };
    if let Some(session) = session_to_notify {
        session.key_left_to_application(keysym, mask);
    }
    if should_hide {
        hide_candidate_window(state);
    }
}

type ApplyEdit = Box<dyn FnOnce(u32, &ITfContext) -> Result<()>>;

pub(crate) struct PendingImeApply {
    context: ITfContext,
    client_id: u32,
    generation: u64,
    queued: bool,
    apply: ApplyEdit,
}

fn request_pending_ime_apply(state: &SharedState, asynchronous: bool) -> Result<()> {
    {
        let st = state.borrow();
        if st.pending_ime_apply.as_ref().is_some_and(|apply| {
            st.pending_composition_ends
                .iter()
                .any(|end| !end.exhausted && end.context.as_raw() == apply.context.as_raw())
        }) {
            return Ok(());
        }
    }
    let (context, client_id, generation) = {
        let mut st = state.borrow_mut();
        let Some(pending) = st.pending_ime_apply.as_mut() else {
            return Ok(());
        };
        if pending.queued {
            return Ok(());
        }
        pending.queued = true;
        (
            pending.context.clone(),
            pending.client_id,
            pending.generation,
        )
    };
    if discard_disconnected_context(state, &context, false) {
        return Ok(());
    }
    let request_active = Rc::new(Cell::new(true));
    let request_active_for_session = request_active.clone();
    let for_session = state.clone();
    let apply = move |ec, ctx: &ITfContext| {
        if for_session
            .borrow()
            .pending_ime_apply
            .as_ref()
            .is_none_or(|pending| pending.generation != generation)
        {
            return Ok(());
        }
        {
            let _guard = ImeWriteSessionGuard::enter(&for_session);
            if let Err(error) = finish_pending_composition_ends_first(ec, ctx, &for_session) {
                if let Some(pending) = for_session.borrow_mut().pending_ime_apply.as_mut() {
                    pending.queued = false;
                }
                post_pending_ime_ui(&for_session);
                return Err(error);
            }
        }
        let pending = for_session.borrow_mut().pending_ime_apply.take();
        let result = if let Some(pending) = pending {
            (pending.apply)(ec, ctx)
        } else {
            Ok(())
        };
        // Inline callbacks leave flushing to the caller until the request returns.
        if !request_active_for_session.get() {
            post_pending_ime_ui(&for_session);
        }
        result
    };
    let result = if asynchronous {
        with_async_dontcare_write_session(&context, client_id, apply)
    } else {
        with_write_session(&context, client_id, apply)
    };
    request_active.set(false);
    if result.as_ref().is_err_and(|error| {
        discard_disconnected_context(state, &context, error.code() == TF_E_DISCONNECTED)
    }) {
        return result;
    }
    if result.is_err() {
        if let Some(pending) = state.borrow_mut().pending_ime_apply.as_mut() {
            if pending.generation == generation {
                pending.queued = false;
            }
        }
    }
    result
}

pub(crate) fn flush_pending_ime_apply(state: &SharedState) {
    let context = state
        .borrow()
        .pending_ime_apply
        .as_ref()
        .map(|pending| pending.context.clone());
    if context.is_some_and(|context| discard_disconnected_context(state, &context, false)) {
        return;
    }
    let ready = {
        let st = state.borrow();
        !st.ime_write_session_active
            && !st.caret_probe_session_in_progress
            && st
                .pending_ime_apply
                .as_ref()
                .is_some_and(|pending| !pending.queued)
    };
    if ready {
        let _ = request_pending_ime_apply(state, true);
        if state.borrow().pending_ime_apply.is_none() {
            post_pending_ime_ui(state);
        }
    }
}

#[derive(Clone)]
pub(crate) struct PendingCompositionEnd {
    context: ITfContext,
    pub(crate) composition: ITfComposition,
    pub(crate) queued: bool,
    clear_text: bool,
    terminated_range: Option<(Option<ITfRange>, String)>,
    panel_anchor: Option<PanelAnchor>,
    failures: u8,
    pub(crate) retry_after: Option<Instant>,
    pub(crate) exhausted: bool,
}

impl PendingCompositionEnd {
    pub(crate) fn has_terminated_range(&self) -> bool {
        self.terminated_range.is_some()
    }
}

pub(crate) fn has_active_composition_ends(st: &TsfState) -> bool {
    st.pending_composition_ends
        .iter()
        .any(|pending| !pending.exhausted)
}

fn forget_written_preedit(state: &SharedState, identity: usize) {
    state
        .borrow_mut()
        .written_preedits
        .retain(|(written, _, _)| *written != identity);
}

fn discard_disconnected_context(
    state: &SharedState,
    context: &ITfContext,
    session_disconnected: bool,
) -> bool {
    // Keep S_FALSE distinct from unknown errors; the wrapper maps NULL to E_POINTER.
    let mut document = std::ptr::null_mut();
    let status = unsafe { (context.vtable().GetDocumentMgr)(context.as_raw(), &mut document) };
    if !document.is_null() {
        drop(unsafe { ITfDocumentMgr::from_raw(document) });
    }
    let attached = if status == S_FALSE {
        Some(false)
    } else if status.is_ok() {
        Some(true)
    } else {
        None
    };
    if !should_drop_pending_context(
        attached,
        session_disconnected || status == TF_E_DISCONNECTED,
    ) {
        return false;
    }
    let mut st = state.borrow_mut();
    st.pending_composition_ends
        .retain(|pending| pending.context.as_raw() != context.as_raw());
    st.written_preedits
        .retain(|(_, written_context, _)| written_context.as_raw() != context.as_raw());
    if st
        .pending_ime_apply
        .as_ref()
        .is_some_and(|pending| pending.context.as_raw() == context.as_raw())
    {
        st.pending_ime_apply = None;
    }
    if st
        .pending_commit_retry
        .as_ref()
        .is_some_and(|pending| pending.context.as_raw() == context.as_raw())
    {
        st.pending_commit_retry = None;
    }
    if st
        .deferred_context
        .as_ref()
        .is_some_and(|deferred| deferred.as_raw() == context.as_raw())
    {
        st.deferred_keys.reset();
        st.deferred_context = None;
    }
    true
}

pub(crate) fn defer_failed_composition_end(
    shared_state: &SharedState,
    context: &ITfContext,
    composition: &ITfComposition,
    clear_text: bool,
) {
    let mut st = shared_state.borrow_mut();
    if let Some(pending) = st
        .pending_composition_ends
        .iter_mut()
        .find(|pending| pending.composition.as_raw() == composition.as_raw())
    {
        pending.queued = false;
        pending.clear_text = clear_text;
        pending.failures = 0;
        pending.retry_after = None;
        pending.exhausted = false;
    } else {
        st.pending_composition_ends.push(PendingCompositionEnd {
            context: context.clone(),
            composition: composition.clone(),
            queued: false,
            clear_text,
            terminated_range: None,
            panel_anchor: None,
            failures: 0,
            retry_after: None,
            exhausted: false,
        });
    }
}

pub(crate) fn take_pending_composition_end(
    shared_state: &SharedState,
    identity: usize,
) -> Option<PendingCompositionEnd> {
    let mut st = shared_state.borrow_mut();
    let index = st
        .pending_composition_ends
        .iter()
        .position(|pending| pending.composition.as_raw() as usize == identity)?;
    Some(st.pending_composition_ends.remove(index))
}

struct CompositionEndFlushGuard(SharedState);

impl Drop for CompositionEndFlushGuard {
    fn drop(&mut self) {
        self.0.borrow_mut().composition_end_flush_in_progress = false;
    }
}

fn record_composition_end_failure(state: &SharedState, identity: usize) -> bool {
    let mut st = state.borrow_mut();
    let Some(pending) = st
        .pending_composition_ends
        .iter_mut()
        .find(|pending| pending.composition.as_raw() as usize == identity)
    else {
        return true;
    };
    pending.failures = pending.failures.saturating_add(1);
    pending.queued = false;
    if let Some(delay) = composition_end_retry_delay_ms(pending.failures) {
        pending.retry_after = Some(Instant::now() + Duration::from_millis(delay));
        return false;
    }
    let context = pending.context.as_raw();
    st.pending_composition_ends.retain(|entry| {
        entry.context.as_raw() != context
            || !entry
                .panel_anchor
                .as_ref()
                .is_some_and(|anchor| anchor.composition().is_none())
    });
    for entry in &mut st.pending_composition_ends {
        if entry.context.as_raw() == context {
            entry.exhausted = true;
            entry.queued = false;
            entry.retry_after = None;
        }
    }
    const MAX_EXHAUSTED_PER_CONTEXT: usize = 8;
    while st
        .pending_composition_ends
        .iter()
        .filter(|entry| entry.context.as_raw() == context && entry.exhausted)
        .count()
        > MAX_EXHAUSTED_PER_CONTEXT
    {
        if let Some(evict) = st
            .pending_composition_ends
            .iter()
            .position(|entry| entry.context.as_raw() == context && entry.exhausted)
        {
            let removed = st.pending_composition_ends.remove(evict);
            let removed_id = removed.composition.as_raw() as usize;
            st.written_preedits
                .retain(|(written, _, _)| *written != removed_id);
        }
    }
    drop(st);
    append_diagnostic(format!(
        "composition end retries exhausted attempts=5 context={context:p}; releasing queued keys"
    ));
    true
}

fn finish_pending_composition_end(ec: u32, state: &SharedState, identity: usize) -> Result<()> {
    let pending = state
        .borrow()
        .pending_composition_ends
        .iter()
        .find(|pending| pending.composition.as_raw() as usize == identity)
        .cloned();
    let Some(pending) = pending else {
        return Ok(());
    };
    if pending
        .retry_after
        .is_some_and(|deadline| Instant::now() < deadline)
    {
        return Err(E_FAIL.into());
    }
    if pending
        .panel_anchor
        .as_ref()
        .is_some_and(|anchor| anchor.composition().is_none())
    {
        drop(take_pending_composition_end(state, identity));
        return Ok(());
    }
    track_composition_in_flight(state, Some(&pending.composition));
    let result = (|| unsafe {
        if let Some((range, last_preedit)) = &pending.terminated_range {
            let range = match range {
                Some(range) => range.clone(),
                None => pending.composition.GetRange()?,
            };
            let mut text = vec![0u16; last_preedit.encode_utf16().count() + 1];
            let mut fetched = 0;
            range.GetText(ec, 0, &mut text, &mut fetched)?;
            let text = clamp_utf16_fetched(fetched, text.len())
                .and_then(|len| String::from_utf16(&text[..len]).ok());
            if text.is_some_and(|text| {
                leftover_to_delete_on_host_termination(&text, last_preedit, false)
            }) {
                range.SetText(ec, 0, &[])?;
            }
        } else {
            if pending.clear_text {
                let range = pending.composition.GetRange()?;
                clear_composition_display_attribute(ec, &pending.context, &range);
                range.SetText(ec, 0, &[])?;
                forget_written_preedit(state, identity);
                if let Some(entry) = state
                    .borrow_mut()
                    .pending_composition_ends
                    .iter_mut()
                    .find(|entry| entry.composition.as_raw() as usize == identity)
                {
                    entry.clear_text = false;
                }
            }
            pending.composition.EndComposition(ec)?;
        }
        Ok(())
    })();
    track_composition_in_flight(state, None);
    if result.is_ok() {
        drop(take_pending_composition_end(state, identity));
        forget_written_preedit(state, identity);
    } else if record_composition_end_failure(state, identity) {
        return Ok(());
    }
    result
}

fn finish_exhausted_composition_end(ec: u32, state: &SharedState, pending: PendingCompositionEnd) {
    let identity = pending.composition.as_raw() as usize;
    if pending
        .panel_anchor
        .as_ref()
        .is_some_and(|anchor| anchor.composition().is_none())
    {
        forget_written_preedit(state, identity);
        return;
    }
    let written_preedit = state
        .borrow()
        .written_preedits
        .iter()
        .find(|(written, _, _)| *written == identity)
        .map(|(_, _, text)| text.clone());
    track_composition_in_flight(state, Some(&pending.composition));
    unsafe {
        if let Some((range, last_preedit)) = &pending.terminated_range {
            if let Ok(range) = range
                .clone()
                .ok_or_else(|| E_FAIL.into())
                .or_else(|_: windows::core::Error| pending.composition.GetRange())
            {
                let mut text = vec![0u16; last_preedit.encode_utf16().count() + 1];
                let mut fetched = 0;
                if range.GetText(ec, 0, &mut text, &mut fetched).is_ok()
                    && clamp_utf16_fetched(fetched, text.len())
                        .and_then(|len| String::from_utf16(&text[..len]).ok())
                        .is_some_and(|text| {
                            leftover_to_delete_on_host_termination(&text, last_preedit, false)
                        })
                {
                    let _ = range.SetText(ec, 0, &[]);
                }
            }
        } else {
            if pending.clear_text {
                if let (Some(last_preedit), Ok(range)) =
                    (written_preedit.as_deref(), pending.composition.GetRange())
                {
                    let mut text = vec![0u16; last_preedit.encode_utf16().count() + 1];
                    let mut fetched = 0;
                    if range.GetText(ec, 0, &mut text, &mut fetched).is_ok()
                        && clamp_utf16_fetched(fetched, text.len())
                            .and_then(|len| String::from_utf16(&text[..len]).ok())
                            .is_some_and(|text| {
                                leftover_to_delete_on_host_termination(&text, last_preedit, false)
                            })
                    {
                        clear_composition_display_attribute(ec, &pending.context, &range);
                        let _ = range.SetText(ec, 0, &[]);
                    }
                }
            }
            let _ = pending.composition.EndComposition(ec);
        }
    }
    track_composition_in_flight(state, None);
    forget_written_preedit(state, identity);
}

fn finish_pending_composition_ends_first(
    ec: u32,
    context: &ITfContext,
    state: &SharedState,
) -> Result<()> {
    loop {
        let exhausted = {
            let mut st = state.borrow_mut();
            st.pending_composition_ends
                .iter()
                .position(|pending| {
                    pending.exhausted && pending.context.as_raw() == context.as_raw()
                })
                .map(|index| st.pending_composition_ends.remove(index))
        };
        let Some(pending) = exhausted else {
            break;
        };
        finish_exhausted_composition_end(ec, state, pending);
    }
    loop {
        let pending = {
            let st = state.borrow();
            composition_end_to_finish_first(
                st.pending_composition_ends.iter().map(|pending| {
                    (
                        pending.context.as_raw() as usize,
                        !pending.exhausted && pending.queued,
                    )
                }),
                context.as_raw() as usize,
            )
            .map(|index| st.pending_composition_ends[index].composition.as_raw() as usize)
        };
        let Some(identity) = pending else {
            break;
        };
        finish_pending_composition_end(ec, state, identity)?;
    }
    if state
        .borrow()
        .pending_composition_ends
        .iter()
        .any(|pending| !pending.exhausted && pending.context.as_raw() == context.as_raw())
    {
        return Err(E_FAIL.into());
    }
    Ok(())
}

pub(crate) fn queue_terminated_preedit_cleanup(state: &SharedState, composition: &ITfComposition) {
    let identity = composition.as_raw() as usize;
    let written = {
        let mut st = state.borrow_mut();
        st.written_preedits
            .iter()
            .position(|(written, _, _)| *written == identity)
            .map(|index| st.written_preedits.remove(index))
    };
    if let Some((_, context, text)) = written {
        if discard_disconnected_context(state, &context, false) {
            return;
        }
        let range = unsafe { composition.GetRange().ok() };
        state
            .borrow_mut()
            .pending_composition_ends
            .push(PendingCompositionEnd {
                context,
                composition: composition.clone(),
                queued: false,
                clear_text: true,
                terminated_range: Some((range, text)),
                panel_anchor: None,
                failures: 0,
                retry_after: None,
                exhausted: false,
            });
    }
}

pub(crate) fn queue_panel_anchor_end(state: &SharedState, anchor: PanelAnchor) {
    let Some(composition) = anchor.composition() else {
        return;
    };
    let identity = composition.as_raw() as usize;
    defer_failed_composition_end(state, anchor.context(), composition, false);
    if let Some(pending) = state
        .borrow_mut()
        .pending_composition_ends
        .iter_mut()
        .find(|pending| pending.composition.as_raw() as usize == identity)
    {
        pending.panel_anchor = Some(anchor);
    }
}

fn try_terminate_pending_composition(shared_state: &SharedState, identity: usize) -> bool {
    let current = shared_state
        .borrow()
        .pending_composition_ends
        .iter()
        .find(|entry| entry.composition.as_raw() as usize == identity)
        .cloned();
    let Some(current) = current else {
        return true;
    };
    if current.terminated_range.is_none() && may_terminate_composition(current.clear_text, false) {
        if let (Ok(services), Ok(view)) = (
            current.context.cast::<ITfContextOwnerCompositionServices>(),
            current.composition.cast::<ITfCompositionView>(),
        ) {
            if unsafe { services.TerminateComposition(&view) }.is_ok() {
                drop(take_pending_composition_end(shared_state, identity));
                forget_written_preedit(shared_state, identity);
                return true;
            }
        }
    }
    false
}

/// Clear owned preedit under a write lock before any lock-free termination.
pub(crate) fn flush_pending_composition_ends(shared_state: &SharedState) {
    let pending = {
        let mut st = shared_state.borrow_mut();
        if st.ime_write_session_active
            || st.caret_probe_session_in_progress
            || st.composition_end_flush_in_progress
        {
            return;
        }
        st.composition_end_flush_in_progress = true;
        st.pending_composition_ends
            .iter()
            .cloned()
            .collect::<Vec<_>>()
    };
    let _guard = CompositionEndFlushGuard(shared_state.clone());
    for pending in pending {
        if discard_disconnected_context(shared_state, &pending.context, false) {
            continue;
        }
        if pending.exhausted
            || pending.queued
            || pending
                .retry_after
                .is_some_and(|deadline| Instant::now() < deadline)
        {
            continue;
        }
        let identity = pending.composition.as_raw() as usize;
        let client_id = shared_state.borrow().client_id;
        if client_id == 0 {
            continue;
        }
        if let Some(entry) = shared_state
            .borrow_mut()
            .pending_composition_ends
            .iter_mut()
            .find(|entry| entry.composition.as_raw() as usize == identity)
        {
            entry.queued = true;
        }
        let make_apply = |entered_session: Rc<Cell<bool>>| {
            let state = shared_state.clone();
            move |ec, ctx: &ITfContext| {
                entered_session.set(true);
                let result = {
                    let _guard = ImeWriteSessionGuard::enter(&state);
                    finish_pending_composition_end(ec, &state, identity)
                };
                if result.as_ref().is_err_and(|error| {
                    discard_disconnected_context(&state, ctx, error.code() == TF_E_DISCONNECTED)
                }) {
                    return result;
                }
                if result.is_ok() {
                    post_pending_ime_ui(&state);
                }
                result
            }
        };
        let entered = Rc::new(Cell::new(false));
        let sync_attempt = pending.failures == 0;
        let result = if sync_attempt {
            with_write_session(&pending.context, client_id, make_apply(entered.clone()))
        } else {
            with_async_write_session(&pending.context, client_id, make_apply(entered.clone()))
        };
        if let Err(error) = result {
            if discard_disconnected_context(
                shared_state,
                &pending.context,
                error.code() == TF_E_DISCONNECTED,
            ) {
                continue;
            }
            if !should_backoff_composition_end_failure(sync_attempt, entered.get()) {
                if try_terminate_pending_composition(shared_state, identity) {
                    continue;
                }
                let entered_async = Rc::new(Cell::new(false));
                if let Err(async_error) = with_async_write_session(
                    &pending.context,
                    client_id,
                    make_apply(entered_async.clone()),
                ) {
                    if discard_disconnected_context(
                        shared_state,
                        &pending.context,
                        async_error.code() == TF_E_DISCONNECTED,
                    ) {
                        continue;
                    }
                    if !entered_async.get()
                        && record_composition_end_failure(shared_state, identity)
                    {
                        continue;
                    }
                    let _ = try_terminate_pending_composition(shared_state, identity);
                }
                continue;
            }
            if !entered.get() && record_composition_end_failure(shared_state, identity) {
                continue;
            }
            let _ = try_terminate_pending_composition(shared_state, identity);
        }
    }
    if {
        let st = shared_state.borrow();
        has_active_composition_ends(&st)
            || st.pending_ime_apply.is_some()
            || st.pending_commit_retry.is_some()
    } {
        let weak = Rc::downgrade(shared_state);
        crate::state::with_detached_windows(shared_state, false, |window, _| {
            window.arm_deferred_keys(&weak);
        });
    }
}

fn end_composition_or_defer(
    ec: u32,
    context: &ITfContext,
    shared_state: &SharedState,
    composition: &ITfComposition,
    clear_text: bool,
) {
    let ended = if clear_text {
        end_composition(ec, context, composition, None)
    } else {
        unsafe { composition.EndComposition(ec) }
    };
    if ended.is_err() {
        defer_failed_composition_end(shared_state, context, composition, clear_text);
    } else {
        forget_written_preedit(shared_state, composition.as_raw() as usize);
        drop(take_pending_composition_end(
            shared_state,
            composition.as_raw() as usize,
        ));
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum CaretSource {
    Probe,
    Cache,
    System,
    Accessibility,
    Clipped,
    View,
    Window,
}

pub(crate) fn should_arm_caret_reprobe(source: Option<CaretSource>) -> bool {
    source != Some(CaretSource::Probe)
}

fn should_schedule_layout_reposition(
    has_content: bool,
    lcode: TfLayoutCode,
    pending: bool,
) -> bool {
    has_content && lcode == TF_LC_CHANGE && !pending
}

fn caret_probe_extent_is_usable(rect: &RECT, clipped: bool) -> bool {
    !clipped && keytao_core::caret_extent_is_usable(rect.left, rect.top, rect.right, rect.bottom)
}

fn system_caret_extent_is_usable(rect: &RECT) -> bool {
    rect.right >= rect.left
        && keytao_core::caret_extent_is_usable(rect.left, rect.top, rect.right, rect.bottom)
        && (rect.left != 0 || rect.top != 0)
}

fn has_same_root_window(caret_hwnd: HWND, owner_hwnd: HWND) -> bool {
    if caret_hwnd.0.is_null() || owner_hwnd.0.is_null() {
        return false;
    }
    unsafe {
        let caret_root = GetAncestor(caret_hwnd, GA_ROOT);
        let owner_root = GetAncestor(owner_hwnd, GA_ROOT);
        if !caret_root.0.is_null() && caret_root == owner_root {
            return true;
        }
        let caret_owner = GetAncestor(caret_hwnd, GA_ROOTOWNER);
        let owner_owner = GetAncestor(owner_hwnd, GA_ROOTOWNER);
        !caret_owner.0.is_null() && caret_owner == owner_owner
    }
}

/// Returns true if `range` contains only a line/paragraph break (`\r`, `\n`,
/// `\u{000B}`, `\u{000C}`). In Microsoft Word every paragraph ends with `\r`:
/// probing an adjacent `\r` yields either a failing/wrong-line extent or an
/// anchor on the previous paragraph instead of the current line's caret.
unsafe fn range_is_line_break(ec: u32, range: &ITfRange) -> bool {
    let mut buf = [0u16; 2];
    let mut fetched = 0u32;
    if range.GetText(ec, 0, &mut buf, &mut fetched).is_err() || fetched == 0 {
        return false;
    }
    matches!(buf[0], 0x000A | 0x000B | 0x000C | 0x000D)
}

fn caret_is_inside_monitor(x: i32, y: i32, monitor: &RECT) -> bool {
    x >= monitor.left && x <= monitor.right && y >= monitor.top && y <= monitor.bottom
}

fn caret_is_inside_owner_monitor(owner_hwnd: HWND, x: i32, y: i32) -> bool {
    if owner_hwnd.0.is_null() {
        return true;
    }
    unsafe {
        let monitor = MonitorFromWindow(owner_hwnd, MONITOR_DEFAULTTONEAREST);
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if monitor.0.is_null() || !GetMonitorInfoW(monitor, &mut info).as_bool() {
            return true;
        }
        caret_is_inside_monitor(x, y, &info.rcMonitor)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum AdjacentChar {
    Before,
    After,
}

impl AdjacentChar {
    fn caret_position(self, rect: &RECT) -> (i32, i32) {
        let x = match self {
            Self::Before => rect.right,
            Self::After => rect.left,
        };
        (x, rect.bottom)
    }
}

fn active_correction(ime_state: &ImeState) -> Option<(&str, Option<&str>)> {
    if !ime_state.prediction {
        return None;
    }
    let selected = ime_state
        .candidates
        .get(ime_state.highlighted_candidate_index)
        .filter(|c| c.replace.as_deref().is_some_and(|r| !r.is_empty()));
    let candidate = selected.or_else(|| ime_state.candidates.first())?;
    let wrong = candidate.replace.as_deref().filter(|r| !r.is_empty())?;
    Some((wrong, candidate.replace_tail.as_deref()))
}

enum CorrectionRangeProbe {
    WordRect(i32, i32, i32),
    Stale,
    Unavailable,
}

fn caret_monitor_rect(owner_hwnd: HWND, x: i32, y: i32) -> Option<RECT> {
    unsafe {
        let monitor = MonitorFromPoint(POINT { x, y }, MONITOR_DEFAULTTONEAREST);
        let monitor = if monitor.0.is_null() && !owner_hwnd.0.is_null() {
            MonitorFromWindow(owner_hwnd, MONITOR_DEFAULTTONEAREST)
        } else {
            monitor
        };
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        (!monitor.0.is_null() && GetMonitorInfoW(monitor, &mut info).as_bool())
            .then_some(info.rcMonitor)
    }
}

enum TsfTailProbe {
    /// Shifted the full `requested_utf16` units before the caret into the range.
    Full(ITfRange),
    /// Host exposes a readable document with fewer than `requested_utf16` units
    /// before the caret (including 0 before the caret with text following).
    Shorter,
    /// Host exposes no readable TSF text (failed Clone/Collapse/ShiftStart, or
    /// 0 units before and 0 units after the caret).
    NoText,
}

/// Shared TSF shift classification used by both `probe_correction_word_rect`
/// and `try_replace_surrounding_tsf`.
unsafe fn shift_tail_before_caret(
    ec: u32,
    caret: &ITfRange,
    requested_utf16: usize,
) -> TsfTailProbe {
    if requested_utf16 == 0 || requested_utf16 > i32::MAX as usize {
        return TsfTailProbe::Shorter;
    }
    let Ok(tail_range) = caret.Clone() else {
        return TsfTailProbe::NoText;
    };
    if tail_range.Collapse(ec, TF_ANCHOR_START).is_err() {
        return TsfTailProbe::NoText;
    }
    let mut shifted = 0i32;
    if tail_range
        .ShiftStart(ec, -(requested_utf16 as i32), &mut shifted, std::ptr::null())
        .is_err()
    {
        return TsfTailProbe::NoText;
    }
    let has_following = if shifted == 0 {
        tail_range.Clone().ok().is_some_and(|fwd_range| {
            let mut fwd = 0i32;
            fwd_range
                .ShiftEnd(ec, 1, &mut fwd, std::ptr::null())
                .is_ok()
                && fwd > 0
        })
    } else {
        false
    };
    match classify_tail_shift(requested_utf16, shifted, has_following) {
        TailShiftStatus::Full => TsfTailProbe::Full(tail_range),
        TailShiftStatus::Shorter => TsfTailProbe::Shorter,
        TailShiftStatus::Empty => TsfTailProbe::NoText,
    }
}

/// Verify that the text immediately before `caret` still matches `replace_tail`
/// and ask `ITfContextView::GetTextExt` for the screen rectangle of `wrong`.
unsafe fn probe_correction_word_rect(
    ec: u32,
    view: &ITfContextView,
    caret: &ITfRange,
    owner_hwnd: HWND,
    wrong: &str,
    replace_tail: Option<&str>,
    caret_pos: Option<(i32, i32, i32)>,
) -> CorrectionRangeProbe {
    const MAX_TAIL_UTF16: usize = 256;
    if let Some(tail) = replace_tail.filter(|s| !s.is_empty()) {
        let tail_utf16 = tail.encode_utf16().count();
        let wrong_utf16 = wrong.encode_utf16().count();
        if tail_utf16 > 0 && tail_utf16 <= MAX_TAIL_UTF16 {
            match shift_tail_before_caret(ec, caret, tail_utf16) {
                TsfTailProbe::Shorter => return CorrectionRangeProbe::Stale,
                TsfTailProbe::NoText => {}
                TsfTailProbe::Full(tail_range) => {
                    let mut buf = [0u16; MAX_TAIL_UTF16];
                    let mut fetched = 0u32;
                    if tail_range.GetText(ec, 0, &mut buf, &mut fetched).is_ok() && fetched > 0 {
                        let Some(len) = clamp_utf16_fetched(fetched, buf.len()) else {
                            // Corrupt host count (> buffer length): ignore and leave
                            // the plain caret position instead of panicking.
                            return CorrectionRangeProbe::Unavailable;
                        };
                        let live_tail = String::from_utf16_lossy(&buf[..len]);
                        if !correction_tail_matches(Some(&live_tail), tail) {
                            return CorrectionRangeProbe::Stale;
                        }
                        if wrong_utf16 > 0 && wrong_utf16 <= tail_utf16 {
                            if let Ok(word_range) = tail_range.Clone() {
                                if word_range.Collapse(ec, TF_ANCHOR_START).is_ok() {
                                    let mut word_shifted = 0i32;
                                    if word_range
                                        .ShiftEnd(
                                            ec,
                                            wrong_utf16 as i32,
                                            &mut word_shifted,
                                            std::ptr::null(),
                                        )
                                        .is_ok()
                                        && word_shifted == wrong_utf16 as i32
                                    {
                                        let mut rect = RECT::default();
                                        let mut clipped = BOOL::default();
                                        if view
                                            .GetTextExt(
                                                ec,
                                                &word_range,
                                                &mut rect,
                                                &mut clipped,
                                            )
                                            .is_ok()
                                            && caret_probe_extent_is_usable(&rect, clipped.as_bool())
                                            && caret_is_inside_owner_monitor(
                                                owner_hwnd,
                                                rect.left,
                                                rect.bottom,
                                            )
                                            && caret_pos.map_or(true, |(cx, ctop, _)| {
                                                word_rect_precedes_caret(
                                                    rect.left, rect.top, cx, ctop,
                                                )
                                            })
                                        {
                                            return CorrectionRangeProbe::WordRect(
                                                rect.left,
                                                rect.top,
                                                rect.bottom,
                                            );
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        // Fallback when the host cannot report character geometry for earlier
        // ranges (e.g. Chromium/Electron): estimate horizontal shift from the caret,
        // clamped to the caret's monitor so it never crosses onto another display.
        if let Some((cx, ctop, cbot)) = caret_pos {
            let line_height = (cbot - ctop).max(16) as f32;
            let shift = estimated_text_advance(tail, line_height).round() as i32;
            let anchor_x = match caret_monitor_rect(owner_hwnd, cx, cbot) {
                Some(mon) => clamped_estimated_anchor_x(cx, shift, mon.left, mon.right),
                None => cx - shift,
            };
            return CorrectionRangeProbe::WordRect(anchor_x, ctop, cbot);
        }
    }
    CorrectionRangeProbe::Unavailable
}

/// Get caret screen position and the owner HWND from the current context view.
fn probe_caret(
    ec: u32,
    context: &ITfContext,
    composition: Option<&ITfComposition>,
    ime_state: &ImeState,
    embedded: bool,
) -> CaretProbe {
    unsafe {
        let Ok(view) = context.GetActiveView() else {
            return CaretProbe::empty(fallback_focus_window(), None);
        };
        let owner_hwnd = view
            .GetWnd()
            .ok()
            .filter(|hwnd| !hwnd.0.is_null())
            .unwrap_or_else(fallback_focus_window);
        let clipped_position = Cell::new(None);

        let log_probe = |kind: &str,
                         hr: u32,
                         rect: &RECT,
                         clipped: i32,
                         usable: bool,
                         shift: Option<(u32, i32)>| {
            if !diagnostics_enabled() {
                return;
            }
            if let Some((shift_hr, shifted)) = shift {
                append_diagnostic(format!(
                    "caret probe range={kind} hr=0x{hr:08X} rect=({},{},{},{}) clipped={clipped} usable={} ctx=0x{:x} owner=0x{:x} shift_hr=0x{shift_hr:08X} shifted={shifted}",
                    rect.left,
                    rect.top,
                    rect.right,
                    rect.bottom,
                    u8::from(usable),
                    context.as_raw() as usize,
                    owner_hwnd.0 as usize,
                ));
            } else {
                append_diagnostic(format!(
                    "caret probe range={kind} hr=0x{hr:08X} rect=({},{},{},{}) clipped={clipped} usable={} ctx=0x{:x} owner=0x{:x}",
                    rect.left,
                    rect.top,
                    rect.right,
                    rect.bottom,
                    u8::from(usable),
                    context.as_raw() as usize,
                    owner_hwnd.0 as usize,
                ));
            }
        };

        let try_range = |kind: &str,
                         range: &ITfRange,
                         adjacent: AdjacentChar,
                         shift: Option<(u32, i32)>|
         -> Option<(i32, i32, i32)> {
            let mut rect = RECT::default();
            let mut clipped = BOOL::default();
            let result = view.GetTextExt(ec, range, &mut rect, &mut clipped);
            let hr = result
                .as_ref()
                .err()
                .map_or(0, |error| error.code().0 as u32);
            let (x, y) = adjacent.caret_position(&rect);
            let extent_usable = result.is_ok()
                && keytao_core::caret_extent_is_usable(
                    rect.left,
                    rect.top,
                    rect.right,
                    rect.bottom,
                );
            let in_monitor = extent_usable && caret_is_inside_owner_monitor(owner_hwnd, x, y);
            let usable = in_monitor && caret_probe_extent_is_usable(&rect, clipped.as_bool());
            if !usable && clipped_position.get().is_none() {
                if (in_monitor && clipped.as_bool())
                    || (extent_usable && caret_probe_extent_is_usable(&rect, false))
                {
                    clipped_position.set(Some((x, y)));
                }
            }
            log_probe(kind, hr, &rect, clipped.0, usable, shift);
            usable.then_some((x, rect.top, y))
        };

        let try_adjacent =
            |kind: &str, caret: &ITfRange, adjacent: AdjacentChar| -> Option<(i32, i32, i32)> {
                let range = match caret.Clone() {
                    Ok(range) => range,
                    Err(error) => {
                        log_probe(
                            kind,
                            error.code().0 as u32,
                            &RECT::default(),
                            0,
                            false,
                            None,
                        );
                        return None;
                    }
                };
                let requested = match adjacent {
                    AdjacentChar::Before => -1,
                    AdjacentChar::After => 1,
                };
                let mut shifted = 0;
                let shift_result = match adjacent {
                    AdjacentChar::Before => {
                        range.ShiftStart(ec, requested, &mut shifted, std::ptr::null())
                    }
                    AdjacentChar::After => {
                        range.ShiftEnd(ec, requested, &mut shifted, std::ptr::null())
                    }
                };
                let shift_hr = shift_result
                    .as_ref()
                    .err()
                    .map_or(0, |error| error.code().0 as u32);
                if shift_result.is_err() || shifted != requested {
                    log_probe(
                        kind,
                        shift_hr,
                        &RECT::default(),
                        0,
                        false,
                        Some((shift_hr, shifted)),
                    );
                    return None;
                }
                if range_is_line_break(ec, &range) {
                    if diagnostics_enabled() {
                        append_diagnostic(format!("caret probe range={kind} skipped=line_break"));
                    }
                    return None;
                }
                try_range(kind, &range, adjacent, Some((shift_hr, shifted)))
            };

        let correction = active_correction(ime_state);
        let finish_probe = |caret_range: Option<&ITfRange>,
                            caret_pos: Option<(i32, i32, i32)>|
         -> Option<CaretProbe> {
            let (correction_anchor, stale_correction) =
                match (correction, caret_range) {
                    (Some((wrong, tail)), Some(range)) => {
                        match probe_correction_word_rect(
                            ec, &view, range, owner_hwnd, wrong, tail, caret_pos,
                        ) {
                            CorrectionRangeProbe::WordRect(l, t, b) => (Some((l, t, b)), false),
                            CorrectionRangeProbe::Stale => (None, true),
                            CorrectionRangeProbe::Unavailable => (None, false),
                        }
                    }
                    _ => (None, false),
                };
            if stale_correction || caret_pos.is_some() || correction_anchor.is_some() {
                Some(CaretProbe {
                    owner_hwnd,
                    position: caret_pos.map(|(x, _, y)| (x, y)),
                    line_top: caret_pos.map(|(_, top, _)| top),
                    correction_anchor,
                    stale_correction,
                    clipped_position: None,
                    viewport: None,
                })
            } else {
                None
            }
        };

        let mut selections = [TF_SELECTION::default()];
        let mut count: u32 = 0;
        let selection_result =
            context.GetSelection(ec, TF_DEFAULT_SELECTION, &mut selections, &mut count);
        let selection_anchor = selections[0].style.ase;
        let range = take_selection_range(&mut selections[0]);
        if selection_result.is_ok() && count > 0 {
            if let Some(range) = range {
                let caret = range.Clone().and_then(|caret| {
                    let anchor = if selection_anchor == TF_AE_START {
                        TF_ANCHOR_START
                    } else {
                        TF_ANCHOR_END
                    };
                    caret.Collapse(ec, anchor)?;
                    Ok(caret)
                });
                if let Ok(caret) = caret {
                    let mut caret_pos = None;
                    for (kind, adjacent) in [
                        ("selection-after", AdjacentChar::After),
                        ("selection-before", AdjacentChar::Before),
                    ] {
                        if let Some(pos) = try_adjacent(kind, &caret, adjacent) {
                            caret_pos = Some(pos);
                            break;
                        }
                    }
                    if caret_pos.is_none() {
                        // Empty editors have no adjacent character to expand into.
                        // They can still report a valid, zero-width caret extent.
                        caret_pos =
                            try_range("selection-caret", &caret, AdjacentChar::After, None);
                    }
                    if let Some(probe) = finish_probe(Some(&caret), caret_pos) {
                        return probe;
                    }
                }
            }
        }

        if let Some(composition) = composition {
            let cursor_offset = if embedded {
                utf16_offset_from_chars(&ime_state.preedit, ime_state.cursor).min(i32::MAX as usize)
                    as i32
            } else {
                0
            };
            let caret = (|| -> Result<ITfRange> {
                let range = composition.GetRange()?;
                let range = range.Clone()?;
                range.Collapse(ec, TF_ANCHOR_START)?;
                if cursor_offset > 0 {
                    let mut shifted = 0;
                    range.ShiftEnd(ec, cursor_offset, &mut shifted, std::ptr::null())?;
                    if shifted != cursor_offset {
                        return Err(E_FAIL.into());
                    }
                    range.Collapse(ec, TF_ANCHOR_END)?;
                }
                Ok(range)
            })();
            match caret {
                Ok(caret) => {
                    let attempts = if cursor_offset == 0 {
                        [
                            ("composition-after", AdjacentChar::After),
                            ("composition-before", AdjacentChar::Before),
                        ]
                    } else {
                        [
                            ("composition-before", AdjacentChar::Before),
                            ("composition-after", AdjacentChar::After),
                        ]
                    };
                    let mut caret_pos = None;
                    for (kind, adjacent) in attempts {
                        if let Some(pos) = try_adjacent(kind, &caret, adjacent) {
                            caret_pos = Some(pos);
                            break;
                        }
                    }
                    if caret_pos.is_none() {
                        caret_pos =
                            try_range("composition-caret", &caret, AdjacentChar::After, None);
                    }
                    if let Some(probe) = finish_probe(Some(&caret), caret_pos) {
                        return probe;
                    }
                }
                Err(error) => log_probe(
                    "composition-cursor",
                    error.code().0 as u32,
                    &RECT::default(),
                    0,
                    false,
                    None,
                ),
            }
        }

        CaretProbe {
            owner_hwnd,
            position: None,
            line_top: None,
            correction_anchor: None,
            stale_correction: false,
            clipped_position: clipped_position.get(),
            viewport: view.GetScreenExt().ok().filter(valid_panel_area),
        }
    }
}

/// Turn a probe into a position to draw at, remembering the last good caret.
fn resolve_caret(
    shared_state: &SharedState,
    probe: CaretProbe,
    embedded: bool,
    allow_panel_fallback: bool,
    skip_accessibility: bool,
) -> Option<(CaretPosition, CaretSource)> {
    if let Some((x, top, bottom)) = probe.correction_anchor {
        if let Some((cx, cy)) = probe.position {
            shared_state.borrow_mut().last_caret = Some(CaretPosition {
                x: cx,
                y: cy,
                top: probe.line_top.unwrap_or(cy),
                owner_hwnd: probe.owner_hwnd,
            });
        }
        let anchor = CaretPosition {
            x,
            y: bottom,
            top,
            owner_hwnd: probe.owner_hwnd,
        };
        if diagnostics_enabled() {
            append_diagnostic(format!(
                "caret resolved via=correction-probe x={x} top={top} y={bottom}"
            ));
        }
        return Some((anchor, CaretSource::Probe));
    }
    if let Some((x, y)) = probe.position {
        let caret = CaretPosition {
            x,
            y,
            top: probe.line_top.unwrap_or(y),
            owner_hwnd: probe.owner_hwnd,
        };
        shared_state.borrow_mut().last_caret = Some(caret);
        if diagnostics_enabled() {
            append_diagnostic(format!("caret resolved via=probe x={x} y={y}"));
        }
        return Some((caret, CaretSource::Probe));
    }
    if !embedded {
        if let Some(caret) = resolved_system_caret(probe.owner_hwnd) {
            return Some(caret);
        }
    }
    let cached = shared_state.borrow().last_caret;
    if let Some(mut caret) = cached {
        if !probe.owner_hwnd.0.is_null() {
            caret.owner_hwnd = probe.owner_hwnd;
        }
        if caret_is_inside_owner_monitor(caret.owner_hwnd, caret.x, caret.y) {
            if diagnostics_enabled() {
                append_diagnostic(format!(
                    "caret resolved via=cache x={} y={}",
                    caret.x, caret.y
                ));
            }
            return Some((caret, CaretSource::Cache));
        }
    }
    if embedded {
        if let Some(caret) = resolved_system_caret(probe.owner_hwnd) {
            return Some(caret);
        }
    }
    if !skip_accessibility {
        if let Some(rect) = crate::accessible_caret::accessible_caret_rect(probe.owner_hwnd) {
            if rect.right >= rect.left
                && keytao_core::caret_extent_is_usable(
                    rect.left,
                    rect.top,
                    rect.right,
                    rect.bottom,
                )
                && caret_is_inside_owner_monitor(probe.owner_hwnd, rect.left, rect.bottom)
            {
                if diagnostics_enabled() {
                    append_diagnostic(format!(
                        "caret resolved via=accessibility x={} y={}",
                        rect.left, rect.bottom
                    ));
                }
                return Some((
                    CaretPosition {
                        x: rect.left,
                        y: rect.bottom,
                        top: rect.top.min(rect.bottom),
                        owner_hwnd: probe.owner_hwnd,
                    },
                    CaretSource::Accessibility,
                ));
            }
        }
    }
    let visible_client = visible_owner_client(probe.owner_hwnd);
    if let (Some((x, y)), Some(client)) = (probe.clipped_position, visible_client) {
        if caret_is_inside_monitor(x, y, &client) {
            if diagnostics_enabled() {
                append_diagnostic(format!("caret resolved via=clipped x={x} y={y}"));
            }
            return Some((
                CaretPosition {
                    x,
                    y,
                    top: y,
                    owner_hwnd: probe.owner_hwnd,
                },
                CaretSource::Clipped,
            ));
        }
    }
    if allow_panel_fallback {
        if let Some(((x, y), source)) =
            panel_fallback_position(probe.viewport, visible_client, allow_panel_fallback)
        {
            if diagnostics_enabled() {
                append_diagnostic(format!(
                    "caret resolved via={} x={x} y={y} owner=0x{:x}",
                    if source == CaretSource::View {
                        "view"
                    } else {
                        "window"
                    },
                    probe.owner_hwnd.0 as usize,
                ));
            }
            // Do not cache this position or label it Probe: layout callbacks
            // and the bounded retry ladder must immediately prefer a real caret.
            return Some((
                CaretPosition {
                    x,
                    y,
                    top: y,
                    owner_hwnd: probe.owner_hwnd,
                },
                source,
            ));
        }
        // Last resort (e.g. after switching laptop to external-only display when
        // host DPI virtualization disagrees with rcMonitor): clamp to the active
        // monitor work area so the candidate window never vanishes completely.
        if let Some(work) = active_monitor_work_area(probe.owner_hwnd) {
            let (x, y, source) = match probe.clipped_position {
                Some((raw_x, raw_y)) => (
                    raw_x.clamp(work.left, work.right),
                    raw_y.clamp(work.top, work.bottom),
                    CaretSource::Clipped,
                ),
                None => {
                    let width = work.right - work.left;
                    (
                        work.left + (width / 3).min(360),
                        (work.bottom - 96).max(work.top + 32),
                        CaretSource::Window,
                    )
                }
            };
            if diagnostics_enabled() {
                append_diagnostic(format!(
                    "caret resolved via=monitor-fallback x={x} y={y} owner=0x{:x}",
                    probe.owner_hwnd.0 as usize,
                ));
            }
            return Some((
                CaretPosition {
                    x,
                    y,
                    top: y,
                    owner_hwnd: probe.owner_hwnd,
                },
                source,
            ));
        }
    }
    if diagnostics_enabled() {
        append_diagnostic("caret resolved via=none x=0 y=0");
    }
    None
}

fn valid_panel_area(rect: &RECT) -> bool {
    rect.right > rect.left && rect.bottom > rect.top
}

fn intersect_panel_areas(first: RECT, second: RECT) -> Option<RECT> {
    if !valid_panel_area(&first) || !valid_panel_area(&second) {
        return None;
    }
    let intersection = RECT {
        left: first.left.max(second.left),
        top: first.top.max(second.top),
        right: first.right.min(second.right),
        bottom: first.bottom.min(second.bottom),
    };
    valid_panel_area(&intersection).then_some(intersection)
}

/// Geometry only. `visible_client` is supplied only after ownership, focus,
/// visibility and clipping checks; an arbitrary TSF viewport is not sufficient.
fn panel_fallback_position(
    viewport: Option<RECT>,
    visible_client: Option<RECT>,
    has_panel_content: bool,
) -> Option<((i32, i32), CaretSource)> {
    if !has_panel_content {
        return None;
    }
    let client = visible_client.filter(valid_panel_area)?;
    let (area, source) = match viewport.and_then(|view| intersect_panel_areas(view, client)) {
        Some(area) => (area, CaretSource::View),
        None => (client, CaretSource::Window),
    };
    let width = i64::from(area.right) - i64::from(area.left);
    let height = i64::from(area.bottom) - i64::from(area.top);
    let x = i64::from(area.left) + 8.min(width - 1);
    let y = i64::from(area.top) + 8.min(height - 1);
    Some(((x as i32, y as i32), source))
}

fn active_monitor_work_area(owner: HWND) -> Option<RECT> {
    unsafe {
        let candidates = [owner, fallback_focus_window(), GetForegroundWindow()];
        for hwnd in candidates {
            if hwnd.0.is_null() || !IsWindow(hwnd).as_bool() {
                continue;
            }
            let monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
            let mut info = MONITORINFO {
                cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                ..Default::default()
            };
            if !monitor.0.is_null()
                && GetMonitorInfoW(monitor, &mut info).as_bool()
                && valid_panel_area(&info.rcWork)
            {
                return Some(info.rcWork);
            }
        }
        None
    }
}

/// Never place a fallback panel over an unrelated or hidden application. TSF
/// can hand back a stale or cross-thread child HWND, so verify same-process
/// ownership and foreground ancestry, falling back to the thread's focus window.
fn visible_owner_client(owner: HWND) -> Option<RECT> {
    let focus = fallback_focus_window();
    for candidate in [owner, focus] {
        if let Some(rect) = visible_window_client(candidate, focus) {
            return Some(rect);
        }
    }
    None
}

fn visible_window_client(owner: HWND, focus: HWND) -> Option<RECT> {
    unsafe {
        if owner.0.is_null() || !IsWindow(owner).as_bool() || !IsWindowVisible(owner).as_bool() {
            return None;
        }
        let mut process = 0;
        if GetWindowThreadProcessId(owner, Some(&mut process)) == 0
            || process != GetCurrentProcessId()
        {
            return None;
        }
        if (!focus.0.is_null() && !has_same_root_window(focus, owner))
            || !has_same_root_window(GetForegroundWindow(), owner)
        {
            return None;
        }
        let root = GetAncestor(owner, GA_ROOT);
        if root.0.is_null()
            || !IsWindowVisible(root).as_bool()
            || IsIconic(owner).as_bool()
            || IsIconic(root).as_bool()
        {
            return None;
        }
        let owner_client = client_screen_rect(owner)?;
        let root_client = client_screen_rect(root)?;
        let visible = intersect_panel_areas(owner_client, root_client)?;
        let monitor = MonitorFromWindow(owner, MONITOR_DEFAULTTONEAREST);
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if monitor.0.is_null() || !GetMonitorInfoW(monitor, &mut info).as_bool() {
            return None;
        }
        intersect_panel_areas(visible, info.rcWork)
    }
}

unsafe fn client_screen_rect(window: HWND) -> Option<RECT> {
    let mut rect = RECT::default();
    GetClientRect(window, &mut rect).ok()?;
    if !valid_panel_area(&rect) {
        return None;
    }
    let mut start = POINT {
        x: rect.left,
        y: rect.top,
    };
    let mut end = POINT {
        x: rect.right,
        y: rect.bottom,
    };
    if !ClientToScreen(window, &mut start).as_bool() || !ClientToScreen(window, &mut end).as_bool()
    {
        return None;
    }
    let rect = RECT {
        left: start.x,
        top: start.y,
        right: end.x,
        bottom: end.y,
    };
    valid_panel_area(&rect).then_some(rect)
}

fn resolved_system_caret(owner_hwnd: HWND) -> Option<(CaretPosition, CaretSource)> {
    let caret = system_caret(owner_hwnd)?;
    if diagnostics_enabled() {
        append_diagnostic(format!(
            "caret resolved via=system x={} y={}",
            caret.x, caret.y
        ));
    }
    Some((caret, CaretSource::System))
}

/// Current thread's keyboard-focus HWND (`GetGUIThreadInfo().hwndFocus`),
/// or `0` when unavailable. Used by rule (b) so switching between child windows
/// sharing a top-level root/context never reuses an earlier correction anchor.
fn current_thread_focus_hwnd() -> usize {
    unsafe {
        let mut info = GUITHREADINFO {
            cbSize: std::mem::size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        if GetGUIThreadInfo(GetCurrentThreadId(), &mut info).is_ok() {
            info.hwndFocus.0 as usize
        } else {
            0
        }
    }
}

fn measured_live_caret(
    probe: &CaretProbe,
    resolved: Option<(CaretPosition, CaretSource)>,
) -> Option<(CaretMeasurementSource, i32, i32, i32)> {
    if let Some((x, y)) = probe.position {
        Some((
            CaretMeasurementSource::Probe,
            x,
            probe.line_top.unwrap_or(y),
            y,
        ))
    } else {
        match resolved {
            Some((pos, CaretSource::System)) => {
                Some((CaretMeasurementSource::System, pos.x, pos.top, pos.y))
            }
            Some((pos, CaretSource::Accessibility)) => {
                Some((CaretMeasurementSource::Accessibility, pos.x, pos.top, pos.y))
            }
            _ => None,
        }
    }
}

/// Use a validated system caret when the host cannot report a text extent.
fn system_caret(owner_hwnd: HWND) -> Option<CaretPosition> {
    let owner_hwnd = if owner_hwnd.0.is_null() {
        fallback_focus_window()
    } else {
        owner_hwnd
    };
    unsafe {
        let mut info = GUITHREADINFO {
            cbSize: std::mem::size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        if GetGUIThreadInfo(GetCurrentThreadId(), &mut info).is_ok()
            && !info.hwndCaret.0.is_null()
            && has_same_root_window(info.hwndCaret, owner_hwnd)
            && system_caret_extent_is_usable(&info.rcCaret)
        {
            let mut point = POINT {
                x: info.rcCaret.left,
                y: info.rcCaret.bottom,
            };
            let mut top_point = POINT {
                x: info.rcCaret.left,
                y: info.rcCaret.top,
            };
            if ClientToScreen(info.hwndCaret, &mut point).as_bool() {
                if !caret_is_inside_owner_monitor(owner_hwnd, point.x, point.y) {
                    return None;
                }
                let top = if ClientToScreen(info.hwndCaret, &mut top_point).as_bool() {
                    top_point.y.min(point.y)
                } else {
                    point.y
                };
                return Some(CaretPosition {
                    x: point.x,
                    y: point.y,
                    top,
                    owner_hwnd,
                });
            }
        }
    }
    None
}

struct ImeWriteSessionGuard {
    state: SharedState,
    previous: Option<(Option<usize>, bool)>,
    active: bool,
}

impl ImeWriteSessionGuard {
    fn enter(state: &SharedState) -> Self {
        let previous = {
            let mut st = state.borrow_mut();
            let previous = st
                .ime_write_session_active
                .then_some((st.composition_in_flight, st.composition_clear_pending));
            st.ime_write_session_active = true;
            st.composition_in_flight = None;
            st.composition_clear_pending = false;
            previous
        };
        Self {
            state: Rc::clone(state),
            previous,
            active: true,
        }
    }

    fn finish(&mut self) {
        if !self.active {
            return;
        }
        {
            let mut st = self.state.borrow_mut();
            st.ime_write_session_active = self.previous.is_some();
            (st.composition_in_flight, st.composition_clear_pending) =
                self.previous.unwrap_or((None, false));
        }
        self.active = false;
        crate::voice_win::on_edit_session_guard_exit(&self.state);
    }
}

impl Drop for ImeWriteSessionGuard {
    fn drop(&mut self) {
        self.finish();
    }
}

struct CaretProbeSessionGuard {
    state: SharedState,
}

impl CaretProbeSessionGuard {
    fn enter(state: &SharedState, context: &ITfContext) -> Option<Self> {
        let mut st = state.borrow_mut();
        let context_mismatch = st
            .panel_context
            .as_ref()
            .is_some_and(|active| active.as_raw() != context.as_raw());
        if context_mismatch || st.ime_write_session_active || st.caret_probe_session_in_progress {
            return None;
        }
        st.caret_probe_session_in_progress = true;
        drop(st);
        Some(Self {
            state: Rc::clone(state),
        })
    }
}

impl Drop for CaretProbeSessionGuard {
    fn drop(&mut self) {
        self.state.borrow_mut().caret_probe_session_in_progress = false;
        crate::voice_win::on_edit_session_guard_exit(&self.state);
    }
}

fn track_composition_in_flight(shared_state: &SharedState, composition: Option<&ITfComposition>) {
    shared_state.borrow_mut().composition_in_flight =
        composition.map(|composition| composition.as_raw() as usize);
}

fn queue_lost_commit_once(
    context: &ITfContext,
    client_id: u32,
    shared_state: &SharedState,
    ime_state: &ImeState,
    scheduled: &Cell<bool>,
    input_generation: u64,
    committed_written: &Cell<bool>,
) {
    if !should_retry_commit(committed_written.get()) || scheduled.replace(true) {
        return;
    }
    let Some(committed) = ime_state
        .committed
        .as_deref()
        .filter(|text| !text.is_empty())
    else {
        return;
    };
    let committed_len = committed.chars().count();
    keytao_core::rt_log!(Level::Info, "error", "commit_lost", len = committed_len);
    let mut st = shared_state.borrow_mut();
    if st.input_generation != input_generation || st.client_id != client_id {
        return;
    }
    st.pending_commit_retry = Some(PendingCommitRetry {
        context: context.clone(),
        client_id,
        input_generation,
        ime_state: ImeState {
            committed: Some(committed.to_owned()),
            ascii_mode: ime_state.ascii_mode,
            schema_id: ime_state.schema_id.clone(),
            schema_name: ime_state.schema_name.clone(),
            prediction: false,
            cloud_start: None,
            ..ImeState::empty()
        },
    });
}

pub(crate) fn flush_pending_commit_retry(shared_state: &SharedState) {
    if shared_state.borrow().pending_ime_apply.is_some() {
        return;
    }
    let Some(retry) = shared_state.borrow_mut().pending_commit_retry.take() else {
        return;
    };
    if !commit_retry_is_current(shared_state, &retry) {
        return;
    }
    if shared_state
        .borrow()
        .pending_composition_ends
        .iter()
        .any(|pending| !pending.exhausted && pending.context.as_raw() == retry.context.as_raw())
    {
        shared_state.borrow_mut().pending_commit_retry = Some(retry);
        return;
    }
    let _ = apply_ime_state(
        &retry.context,
        retry.client_id,
        shared_state,
        retry.ime_state,
        false,
        true,
        None,
    );
}

fn commit_retry_is_current(shared_state: &SharedState, retry: &PendingCommitRetry) -> bool {
    let st = shared_state.borrow();
    st.client_id != 0
        && st.client_id == retry.client_id
        && st.input_generation == retry.input_generation
}

/// RAII guard marking that a voice-owned TSF `DoEditSession` is currently
/// executing on this thread so no window creation, rendering, positioning, or
/// timer calls ever run while the host holds a document lock.
struct VoiceEditSessionGuard {
    state: SharedState,
    previous: bool,
}

impl VoiceEditSessionGuard {
    fn enter(state: &SharedState) -> Self {
        let previous = {
            let mut st = state.borrow_mut();
            let prev = st.voice_edit_session_active;
            st.voice_edit_session_active = true;
            prev
        };
        Self {
            state: Rc::clone(state),
            previous,
        }
    }
}

impl Drop for VoiceEditSessionGuard {
    fn drop(&mut self) {
        let post_ime_ui = {
            let mut st = self.state.borrow_mut();
            st.voice_edit_session_active = self.previous;
            !(st.ime_write_session_active
                || st.caret_probe_session_in_progress
                || st.voice_edit_session_active)
                && st.windows_dirty
        };
        crate::voice_win::on_edit_session_guard_exit(&self.state);
        if post_ime_ui {
            let _ = self
                .state
                .borrow()
                .candidate_win
                .as_ref()
                .is_some_and(crate::candidate_win::CandidateWindow::post_pending_ime_ui);
        }
    }
}

/// Probe the caret position once when voice dictation starts via an async TSF
/// read session so the floating voice bar opens below the caret even when no
/// composition was active beforehand. Never touches Win32 windows inside
/// `DoEditSession`: stores the caret, marks dirty, and continues via a posted
/// message once the document lock is gone.
pub(crate) fn probe_caret_for_voice(shared_state: &SharedState, context: &ITfContext) {
    let (client_id, expected_generation) = {
        let st = shared_state.borrow();
        (st.client_id, st.input_generation)
    };
    if client_id == 0 {
        return;
    }
    let state_for_session = Rc::clone(shared_state);
    let _ = with_async_read_session(context, client_id, move |ec, ctx| {
        let _edit_guard = VoiceEditSessionGuard::enter(&state_for_session);
        if state_for_session.borrow().input_generation != expected_generation {
            return Ok(());
        }
        let probe = probe_caret(ec, ctx, None, &ImeState::empty(), false);
        if let Some((x, y)) = probe.position.or(probe.clipped_position) {
            let caret = CaretPosition {
                x,
                y,
                top: probe.line_top.unwrap_or(y - 20),
                owner_hwnd: probe.owner_hwnd,
            };
            let mut st = state_for_session.borrow_mut();
            if st.input_generation == expected_generation {
                st.last_caret = Some(caret);
                if st.voice.is_active() {
                    st.voice_win.mark_sync_needed_in_edit_session();
                    st.voice_win.reset_sync_continuations();
                }
            }
        }
        Ok(())
    });
}

/// Amendment 1 rule 1a: after 10 s with a composition still open, commit the
/// composition ALONE through the normal `process_enter` + `apply_ime_state`
/// path without touching the waiting voice text or clearing state manually.
pub(crate) fn commit_open_composition_for_voice(shared_state: &SharedState) {
    let field = crate::voice_win::capture_field_snapshot(shared_state);
    if field.context == crate::voice_state::FieldMatch::Different
        || field.hwnd == crate::voice_state::FieldMatch::Different
        || field.blocked_or_password
    {
        crate::voice_win::cancel_voice(shared_state);
        return;
    }
    if field.context == crate::voice_state::FieldMatch::Unknown
        || field.hwnd == crate::voice_state::FieldMatch::Unknown
    {
        return;
    }
    let (context, client_id, session) = {
        let st = shared_state.borrow();
        let context = st
            .voice_context
            .clone()
            .or_else(|| st.composition_context.clone())
            .or_else(|| st.key_context.clone());
        (context, st.client_id, st.session())
    };
    let (Some(context), Some(session)) = (context, session) else {
        return;
    };
    if client_id == 0 {
        return;
    }
    if crate::state::input_is_blocked_fresh(shared_state, &context) {
        crate::voice_win::cancel_voice(shared_state);
        return;
    }
    let Some(result) = session.process_enter() else {
        return;
    };
    let mut clean_state = result.state;
    clean_state.voice_toggle = false;
    let _ = apply_ime_state(
        &context,
        client_id,
        shared_state,
        clean_state,
        false,
        true,
        None,
    );
}

struct TsfVoiceCommitHost<'a> {
    shared_state: &'a SharedState,
    resolved: Option<(ITfContext, u32, u64, Option<isize>)>,
}

impl crate::voice_runtime::VoiceCommitHost for TsfVoiceCommitHost<'_> {
    fn check_pre_write(&mut self) -> crate::voice_runtime::PreWriteCheck {
        use crate::voice_runtime::PreWriteCheck;
        use crate::voice_state::FieldMatch;

        let field = crate::voice_win::capture_field_snapshot(self.shared_state);
        if field.context == FieldMatch::Different
            || field.hwnd == FieldMatch::Different
            || field.blocked_or_password
        {
            return PreWriteCheck::FocusOrPasswordBlocked;
        }
        if field.context == FieldMatch::Unknown || field.hwnd == FieldMatch::Unknown {
            return PreWriteCheck::FieldUnknown;
        }
        let (composing, context, client_id, expected_generation, expected_hwnd) = {
            let st = self.shared_state.borrow();
            let context = st
                .voice_context
                .clone()
                .or_else(|| st.key_context.clone());
            (
                crate::voice_win::has_open_composition(&st),
                context,
                st.client_id,
                st.input_generation,
                st.voice_hwnd,
            )
        };
        if composing {
            return PreWriteCheck::CompositionOpen;
        }
        let Some(context) = context else {
            return PreWriteCheck::NotReady;
        };
        if client_id == 0 {
            return PreWriteCheck::NotReady;
        }
        if crate::state::input_is_blocked_fresh(self.shared_state, &context) {
            return PreWriteCheck::FocusOrPasswordBlocked;
        }
        self.resolved = Some((context, client_id, expected_generation, expected_hwnd));
        PreWriteCheck::Ready
    }

    fn request_async_write(&mut self, connection_id: u64, dictation_id: u64, text: String) -> bool {
        let Some((context, client_id, expected_generation, expected_hwnd)) = self.resolved.take()
        else {
            return false;
        };
        struct VoiceCommitDropGuard {
            state: WeakState,
            connection_id: u64,
            dictation_id: u64,
            handled: Cell<bool>,
        }
        impl Drop for VoiceCommitDropGuard {
            fn drop(&mut self) {
                if !self.handled.get() {
                    if let Some(state) = self.state.upgrade() {
                        crate::voice_win::on_voice_commit_refused(
                            &state,
                            self.connection_id,
                            self.dictation_id,
                        );
                    }
                }
            }
        }
        let drop_guard = VoiceCommitDropGuard {
            state: Rc::downgrade(self.shared_state),
            connection_id,
            dictation_id,
            handled: Cell::new(false),
        };
        let state_for_session = Rc::clone(self.shared_state);
        let comp_sink_iface: ITfCompositionSink = CompositionSink {
            state: Rc::downgrade(self.shared_state),
            _dll_guard: DllActivityGuard::new(),
        }
        .into();

        let result = with_async_write_session(&context, client_id, move |ec, ctx| {
            use crate::input_context::{
                context_block_reason, is_native_password_window, probe_password_scope_in_session,
                ContextProbe,
            };
            use crate::voice_runtime::{finish_voice_commit_session, SessionWriteOutcome};

            // Keep voice_edit_session_active set for the ENTIRE DoEditSession so
            // cancel / commit-succeeded / commit-refused callbacks only update
            // state + worker and defer window sync via PostMessageW.
            let _voice_edit_guard = VoiceEditSessionGuard::enter(&state_for_session);
            drop_guard.handled.set(true);
            let (state_ok, already_written, composing, thread_mgr, started_ctx) = {
                let st = state_for_session.borrow();
                let state_ok = st.input_generation == expected_generation
                    && st.client_id == client_id
                    && st.client_id != 0
                    && st.keyboard_open
                    && st.voice.is_active();
                (
                    state_ok,
                    st.voice.is_written(connection_id, dictation_id),
                    st.composition.is_some(),
                    st.thread_mgr.clone(),
                    st.voice_context.clone(),
                )
            };
            if already_written {
                let mut sink = ();
                finish_voice_commit_session(
                    &mut sink,
                    SessionWriteOutcome::AlreadyWritten,
                    |_| {},
                    |_| {},
                    |_| {},
                );
                return Ok(());
            }
            let same_ctx = started_ctx
                .as_ref()
                .is_some_and(|started| crate::state::same_com_object(started, ctx));
            let focused_hwnd = crate::voice_win::current_focus_hwnd();
            let same_hwnd = match (expected_hwnd, focused_hwnd) {
                (Some(expected), Some(actual)) => expected == actual,
                (Some(_), None) => false,
                (None, _) => true,
            };
            let focus_pw = focused_hwnd.is_some_and(|raw| {
                is_native_password_window(windows::Win32::Foundation::HWND(raw as *mut _))
            });
            let compartment_blocked =
                context_block_reason(thread_mgr.as_ref(), Some(ctx)).is_some();
            let scope = probe_password_scope_in_session(ec, ctx);
            let scope_blocked = matches!(
                scope,
                ContextProbe::Restricted
                    | ContextProbe::Unknown
                    | ContextProbe::UncertainPrivate
            );
            drop(started_ctx);
            drop(thread_mgr);

            if !state_ok || !same_ctx || !same_hwnd || focus_pw || compartment_blocked || scope_blocked {
                let mut sink = &state_for_session;
                finish_voice_commit_session(
                    &mut sink,
                    SessionWriteOutcome::FocusOrPasswordBlocked,
                    |st| crate::voice_win::cancel_voice(st),
                    |_| {},
                    |_| {},
                );
                return Ok(());
            }
            if composing {
                let mut sink = &state_for_session;
                finish_voice_commit_session(
                    &mut sink,
                    SessionWriteOutcome::Refused,
                    |_| {},
                    |_| {},
                    |st| {
                        crate::voice_win::on_voice_commit_refused(st, connection_id, dictation_id)
                    },
                );
                return Ok(());
            }

            let committed_written = Cell::new(false);
            let write_result = {
                let _write_guard = ImeWriteSessionGuard::enter(&state_for_session);
                finish_pending_composition_ends_first(ec, ctx, &state_for_session)?;
                let comp = start_composition(ec, ctx, &comp_sink_iface)?;
                track_composition_in_flight(&state_for_session, Some(&comp));
                let res = end_composition_with_commit_tracking(
                    ec,
                    ctx,
                    &comp,
                    Some(&text),
                    Some(&committed_written),
                    Some((&state_for_session, expected_generation)),
                );
                if res.is_err() {
                    end_composition_or_defer(ec, ctx, &state_for_session, &comp, false);
                }
                track_composition_in_flight(&state_for_session, None);
                res
            };
            let outcome = if committed_written.get() {
                SessionWriteOutcome::Written
            } else {
                SessionWriteOutcome::Refused
            };
            let mut sink = &state_for_session;
            finish_voice_commit_session(
                &mut sink,
                outcome,
                |st| crate::voice_win::cancel_voice(st),
                |st| crate::voice_win::on_voice_commit_succeeded(st, connection_id, dictation_id),
                |st| crate::voice_win::on_voice_commit_refused(st, connection_id, dictation_id),
            );
            write_result
        });
        result.is_ok()
    }

    fn cancel_voice(&mut self) {
        crate::voice_win::cancel_voice(self.shared_state);
    }

    fn on_commit_refused(&mut self, connection_id: u64, dictation_id: u64) {
        crate::voice_win::on_voice_commit_refused(self.shared_state, connection_id, dictation_id);
    }
}

/// Write finished voice dictation text through an async TSF write edit session,
/// matching the normal commit path. Verifies field identity (`IUnknown`), HWND,
/// compartments, InputScope, and native password state both before requesting
/// the edit session and inside `DoEditSession` with its edit cookie. Acks
/// `dictation_id` ONLY after the text is written.
pub(crate) fn commit_voice_text(
    shared_state: &SharedState,
    connection_id: u64,
    dictation_id: u64,
    text: String,
) {
    if let Some(session) = runtime_session(shared_state) {
        // Small 5: Break habit chain on non-shortcut voice commits over both
        // in-proc and IPC backends without adding a new IPC opcode.
        session.key_left_to_application(key_policy::XK_RETURN, 0);
    }
    let mut host = TsfVoiceCommitHost {
        shared_state,
        resolved: None,
    };
    crate::voice_runtime::execute_voice_commit_request(&mut host, connection_id, dictation_id, text);
}

fn window_update_context_matches(
    has_ime_state: bool,
    expected: usize,
    key_context: Option<usize>,
    panel_context: Option<usize>,
) -> bool {
    has_ime_state && key_context.or(panel_context) == Some(expected)
}

thread_local! {
    // A provider may synchronously flush a newer update for the same context.
    // Context identity and an empty pending slot alone cannot detect that case.
    static WINDOW_UPDATE_GENERATION: Cell<u64> = const { Cell::new(0) };
}

fn next_window_update_generation() -> u64 {
    WINDOW_UPDATE_GENERATION.with(|current| {
        let next = current.get().wrapping_add(1);
        current.set(next);
        next
    })
}

fn window_update_generation_is_current(generation: u64) -> bool {
    WINDOW_UPDATE_GENERATION.with(|current| current.get() == generation)
}

fn window_update_is_current(
    shared_state: &SharedState,
    update: &PendingWindowUpdate,
    generation: u64,
) -> bool {
    if !window_update_generation_is_current(generation) {
        return false;
    }
    let st = shared_state.borrow();
    window_update_context_matches(
        st.ime_state.is_some() || st.deployment_hint.is_some(),
        update.context.as_raw() as usize,
        st.key_context
            .as_ref()
            .map(|context| context.as_raw() as usize),
        st.panel_context
            .as_ref()
            .map(|context| context.as_raw() as usize),
    ) && st.input_generation == update.input_generation
        && st.pending_window_update.is_none()
}

/// Execute a deferred Accessibility-measured rule (b) correction immediately
/// after the TSF edit lock is released (zero wait between check and SendInput).
fn execute_pending_accessible_correction(shared_state: &SharedState) -> bool {
    let Some(pending) = shared_state.borrow_mut().pending_accessible_correction.take() else {
        return false;
    };
    let still_current = {
        let st = shared_state.borrow();
        let active_ctx = st
            .panel_context
            .as_ref()
            .or(st.key_context.as_ref())
            .map(|c| c.as_raw() as usize)
            .unwrap_or(0);
        st.input_generation == pending.input_generation && active_ctx == pending.context_raw
    };
    if !still_current {
        clear_stale_correction_session(shared_state);
        return false;
    }
    let owner_hwnd = HWND(pending.shown.owner_hwnd as *mut _);
    let current_caret = crate::accessible_caret::accessible_caret_rect(owner_hwnd)
        .filter(|rect| {
            rect.right >= rect.left
                && keytao_core::caret_extent_is_usable(
                    rect.left,
                    rect.top,
                    rect.right,
                    rect.bottom,
                )
                && caret_is_inside_owner_monitor(owner_hwnd, rect.left, rect.bottom)
        })
        .map(|rect| {
            (
                CaretMeasurementSource::Accessibility,
                rect.left,
                rect.top.min(rect.bottom),
                rect.bottom,
            )
        });
    let (current_ctx, current_gen) = {
        let st = shared_state.borrow();
        let active_ctx = st
            .panel_context
            .as_ref()
            .or(st.key_context.as_ref())
            .map(|c| c.as_raw() as usize)
            .unwrap_or(0);
        (active_ctx, st.input_generation)
    };
    let current_focus = current_thread_focus_hwnd();
    if allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        Some(pending.shown),
        current_ctx,
        current_focus,
        current_gen,
        current_caret,
    ) && send_atomic_backspace_and_unicode(pending.delete_chars, &pending.insert_text)
    {
        append_key_diagnostic!(
            "commit path=replace-sendinput-accessible delete_chars={} len={}",
            pending.delete_chars,
            pending.insert_text.chars().count()
        );
        true
    } else {
        append_key_diagnostic!("commit path=replace-sendinput-accessible-aborted");
        clear_stale_correction_session(shared_state);
        false
    }
}

pub(crate) fn flush_pending_window_update(shared_state: &SharedState) {
    if shared_state.borrow().pending_accessible_correction.is_some() {
        let _ = execute_pending_accessible_correction(shared_state);
    }
    let Some(mut update) = shared_state.borrow_mut().pending_window_update.take() else {
        return;
    };
    let generation = next_window_update_generation();
    if !window_update_is_current(shared_state, &update, generation) {
        return;
    }
    if update.caret.stale_correction {
        clear_stale_correction_session(shared_state);
        return;
    }

    if !update.reposition_only {
        if has_visible_panel_state(&update.ime_state) {
            ensure_layout_sink(shared_state, &update.context);
        } else {
            clear_layout_sink(shared_state);
        }
    }
    if !window_update_is_current(shared_state, &update, generation) {
        return;
    }
    if !update.reposition_only && update.preedit_changed {
        let _ = crate::state::with_detached_windows(shared_state, false, |win, _| {
            win.note_key_input();
        });
    }
    let (has_visible_panel, skip_accessibility) = {
        let st = shared_state.borrow();
        let has_visible_panel =
            has_visible_panel_state(&update.ime_state) || st.deployment_hint.is_some();
        // On background layout retries, avoid repeating MSAA/UIA queries when
        // a real Accessibility/System caret is already displayed; only let a
        // fresh TSF Probe upgrade the position.
        let skip_accessibility = update.reposition_only
            && update.caret.position.is_none()
            && st.last_shown_caret.is_some()
            && matches!(
                st.last_shown_caret_source,
                Some(CaretSource::Accessibility | CaretSource::System)
            );
        (has_visible_panel, skip_accessibility)
    };
    let caret = resolve_caret(
        shared_state,
        update.caret.clone(),
        update.embedded,
        has_visible_panel,
        skip_accessibility,
    );
    let caret = {
        let st = shared_state.borrow();
        let panel_visible = st
            .candidate_win
            .as_ref()
            .is_some_and(crate::candidate_win::CandidateWindow::is_visible);
        let is_corner = matches!(
            caret.map(|(_, src)| src),
            Some(CaretSource::View | CaretSource::Window)
        );
        let held = if panel_visible && is_corner {
            st.last_shown_caret.filter(|shown| {
                let visible_client =
                    visible_owner_client(update.caret.owner_hwnd).filter(valid_panel_area);
                let current_area = visible_client
                    .map(|client| {
                        update
                            .caret
                            .viewport
                            .filter(valid_panel_area)
                            .and_then(|view| intersect_panel_areas(view, client))
                            .unwrap_or(client)
                    })
                    .map(|r| ScreenRect {
                        left: r.left,
                        top: r.top,
                        right: r.right,
                        bottom: r.bottom,
                    });
                prefer_last_shown_over_corner_fallback(
                    panel_visible,
                    is_corner,
                    shown.owner_hwnd.0 as usize,
                    update.caret.owner_hwnd.0 as usize,
                    ScreenPoint {
                        x: shown.x,
                        y: shown.y,
                    },
                    current_area,
                )
            })
        } else {
            None
        };
        match held {
            Some(shown) => Some((shown, CaretSource::Cache)),
            None => caret,
        }
    };
    // Accessibility providers can synchronously reenter TSF and move focus,
    // even to another document in the same HWND. Never resurrect the old panel
    // after such a callback or overwrite a newer pending update.
    if !window_update_is_current(shared_state, &update, generation) {
        return;
    }
    let caret_source = caret.map(|(_, source)| source);
    {
        let mut st = shared_state.borrow_mut();
        if st.ime_state.is_none() && st.deployment_hint.is_none() {
            return;
        }
        if caret_source == Some(CaretSource::Probe) {
            st.caret_retry_armed = true;
            st.caret_retry_active = false;
        }
        st.caret_retry_mode_hint = update.show_mode_hint && should_arm_caret_reprobe(caret_source);
        st.panel_context =
            (has_visible_panel_state(&update.ime_state) || st.deployment_hint.is_some())
                .then(|| update.context.clone());
    }
    if caret_source == Some(CaretSource::Probe) {
        crate::state::stop_caret_reprobe(shared_state);
    }
    let has_correction = active_correction(&update.ime_state).is_some();
    let live_caret = measured_live_caret(&update.caret, caret);
    let focus_hwnd = current_thread_focus_hwnd();
    if has_correction {
        let existing = shared_state.borrow().shown_correction_anchor;
        if existing.is_some() {
            match decide_anchor_on_redraw(
                existing,
                true,
                true,
                update.context.as_raw() as usize,
                update.caret.owner_hwnd.0 as usize,
                focus_hwnd,
                update.input_generation,
                live_caret,
            ) {
                AnchorRedrawDecision::EndCorrection => {
                    clear_stale_correction_session(shared_state);
                    return;
                }
                AnchorRedrawDecision::Keep(anchor) => {
                    shared_state.borrow_mut().shown_correction_anchor = Some(anchor);
                }
                AnchorRedrawDecision::ClearAnchor => {
                    shared_state.borrow_mut().shown_correction_anchor = None;
                }
            }
        }
    }
    if update.reposition_only
        && !update.show_mode_hint
        && shared_state.borrow().deployment_hint.is_none()
        && caret.map(|(position, _)| position) == shared_state.borrow().last_shown_caret
    {
        return;
    }
    if !update.reposition_only {
        update_language_bar_mode(shared_state, update.ime_state.is_english_mode());
    }
    if !window_update_is_current(shared_state, &update, generation) {
        return;
    }
    let updated = update_ime_windows(
        shared_state,
        &update.ime_state,
        update.document_mgr.as_ref(),
        caret,
        update.show_mode_hint,
        update.embedded,
    );
    if let Some(started) = update.key_started.take() {
        runtime_log::record_keystroke(started.elapsed().as_secs_f64() * 1000.0);
    }
    if !updated {
        if !window_update_is_current(shared_state, &update, generation) {
            return;
        }
        let mut st = shared_state.borrow_mut();
        if st.pending_window_update.is_none() {
            st.pending_window_update = Some(update);
        }
        return;
    }
    if window_update_is_current(shared_state, &update, generation) {
        let (existing, card_shown) = {
            let st = shared_state.borrow();
            (st.shown_correction_anchor, st.last_shown_caret.is_some())
        };
        match decide_anchor_on_redraw(
            existing,
            has_correction,
            card_shown,
            update.context.as_raw() as usize,
            update.caret.owner_hwnd.0 as usize,
            focus_hwnd,
            update.input_generation,
            live_caret,
        ) {
            AnchorRedrawDecision::ClearAnchor => {
                shared_state.borrow_mut().shown_correction_anchor = None;
            }
            AnchorRedrawDecision::Keep(anchor) => {
                shared_state.borrow_mut().shown_correction_anchor = Some(anchor);
            }
            AnchorRedrawDecision::EndCorrection => {
                clear_stale_correction_session(shared_state);
                return;
            }
        }
    }
    // If the host just denied our candidate window via BeginUIElement(pbShow=FALSE)
    // during a non-embedded frame, immediately resync the active preedit into a
    // TSF composition (without replaying any already-committed text).
    if !update.embedded
        && !update.reposition_only
        && window_update_is_current(shared_state, &update, generation)
    {
        let resync = {
            let st = shared_state.borrow();
            let hide_candidate_panel = with_current_theme(|theme| theme.ui.hide_candidate_panel);
            if host_is_uiless(&st)
                && st.composition.is_none()
                && st.pending_ime_apply.is_none()
                && st.client_id != 0
            {
                st.ime_state
                    .as_ref()
                    .filter(|ime| !composition_text(ime, hide_candidate_panel).0.is_empty())
                    .map(|ime| (st.client_id, uiless_embedded_resync_state(ime)))
            } else {
                None
            }
        };
        if let Some((client_id, ime_state)) = resync {
            let _ = apply_ime_state(
                &update.context,
                client_id,
                shared_state,
                ime_state,
                false,
                true,
                None,
            );
        }
    }
}

fn uiless_embedded_resync_state(state: &ImeState) -> ImeState {
    let mut resync = state.clone();
    resync.committed = None;
    resync.delete_before = 0;
    resync.replace_original = None;
    resync.switch_hint = None;
    resync
}

fn finish_panel_anchor(ec: u32, anchor: Option<PanelAnchor>, client_id: u32, state: &SharedState) {
    if let Some(anchor) = anchor {
        if let Err(error) = anchor.end(ec) {
            append_key_diagnostic!("panel anchor end hr=0x{:08X}", error.code().0 as u32);
            crate::state::request_panel_anchor_end(state, anchor, client_id);
        }
    }
}

fn apply_ime_state(
    context: &ITfContext,
    client_id: u32,
    shared_state: &SharedState,
    ime_state: ImeState,
    show_mode_hint_on_change: bool,
    async_dontcare: bool,
    key_started: Option<Instant>,
) -> Result<()> {
    if shared_state.borrow().pending_ime_apply.is_some() {
        return Err(E_UNEXPECTED.into());
    }
    let (update_generation, was_loading) = {
        let mut st = shared_state.borrow_mut();
        st.ime_update_generation = st.ime_update_generation.wrapping_add(1);
        let was_loading = st
            .ime_state
            .as_ref()
            .is_some_and(|ime| ime.prediction_loading);
        (st.ime_update_generation, was_loading)
    };
    let state_arc = Rc::clone(shared_state);
    let state_arc_for_session = Rc::clone(&state_arc);
    let ime_state_clone = ime_state.clone();
    let failed_commit_retry_scheduled = Rc::new(Cell::new(false));
    let failed_commit_retry_for_session = Rc::clone(&failed_commit_retry_scheduled);
    let committed_written = Rc::new(Cell::new(false));
    let committed_written_for_session = Rc::clone(&committed_written);
    let aborted_correction = Rc::new(Cell::new(false));
    let aborted_correction_for_session = Rc::clone(&aborted_correction);
    let committed_for_retry = ime_state
        .committed
        .as_deref()
        .filter(|text| !text.is_empty())
        .map(str::to_owned);
    let comp_sink_obj = CompositionSink {
        state: Rc::downgrade(shared_state),
        _dll_guard: DllActivityGuard::new(),
    };
    let comp_sink_iface: ITfCompositionSink = comp_sink_obj.into();
    let hide_candidate_panel = with_current_theme(|theme| theme.ui.hide_candidate_panel);
    let (display_attribute_atom, uiless) = {
        let st = shared_state.borrow();
        (
            if hide_candidate_panel {
                st.converted_display_attribute_atom
            } else {
                st.display_attribute_atom
            },
            host_is_uiless(&st),
        )
    };
    // `host_is_uiless` includes hosts that omit TF_TMAE/TF_TMF_UIELEMENTENABLEDONLY
    // and deny self-drawn windows via BeginUIElement(pbShow=FALSE).
    let embedded = embedded_composition() || uiless;
    {
        let mut st = shared_state.borrow_mut();
        st.embedded_mode_cached = embedded;
        st.caret_retry_attempts = 0;
        st.caret_retry_armed = false;
        st.caret_retry_active = false;
        st.caret_retry_mode_hint = false;
    }
    crate::state::stop_caret_reprobe(shared_state);
    let display_attribute_atom = if embedded {
        display_attribute_atom
    } else {
        None
    };
    let plan = plan_composition(&ime_state, embedded, hide_candidate_panel);
    if diagnostics_enabled() {
        let mode = if embedded { "embedded" } else { "panel" };
        let target = match plan.target {
            CompositionTarget::None => "none",
            CompositionTarget::Preedit => "preedit",
        };
        append_diagnostic(format!(
            "ime apply mode={mode} uiless={} preedit_len={} candidates={} commit={} target={target}",
            u8::from(uiless),
            ime_state.preedit.chars().count(),
            ime_state.candidates.len(),
            u8::from(plan.commit),
        ));
    }
    let input_generation = state_arc_for_session.borrow().input_generation;
    let apply_session = move |ec: u32, ctx: &ITfContext| {
        // A queued mouse edit can run after this input session has ended.
        if {
            let st = state_arc_for_session.borrow();
            st.input_generation != input_generation
                || st.client_id == 0
                || st.client_id != client_id
        } {
            return Ok(());
        }
        if !plan.commit && state_arc_for_session.borrow().ime_update_generation != update_generation
        {
            return Ok(());
        }
        let _write_session_guard = ImeWriteSessionGuard::enter(&state_arc_for_session);
        let committed = ime_state_clone
            .committed
            .as_deref()
            .filter(|text| !text.is_empty());

        let mut composition = {
            let mut st = state_arc_for_session.borrow_mut();
            st.composition_context = None;
            st.composition.take()
        };
        track_composition_in_flight(&state_arc_for_session, composition.as_ref());
        let mut panel_anchor = state_arc_for_session.borrow_mut().panel_anchor.take();
        if panel_anchor
            .as_ref()
            .is_some_and(|anchor| anchor.context().as_raw() != ctx.as_raw())
        {
            if let Some(anchor) = panel_anchor.take() {
                crate::state::request_panel_anchor_end(&state_arc_for_session, anchor, client_id);
            }
        }
        // Measure the live TSF caret BEFORE ending `panel_anchor` so hosts that
        // only expose `GetTextExt` during an active composition report the same
        // live caret they reported when the correction card was shown.
        let pre_finish_probe_caret = if committed.is_some()
            && ime_state_clone.delete_before > 0
            && composition.is_none()
            && state_arc_for_session
                .borrow()
                .shown_correction_anchor
                .and_then(|a| a.caret)
                .is_some_and(|(src, _, _, _)| src == CaretMeasurementSource::Probe)
        {
            let live_probe = probe_caret(
                ec,
                ctx,
                panel_anchor.as_ref().and_then(PanelAnchor::composition),
                &ImeState::empty(),
                false,
            );
            live_probe.position.map(|(x, y)| {
                (
                    CaretMeasurementSource::Probe,
                    x,
                    live_probe.line_top.unwrap_or(y),
                    y,
                )
            })
        } else {
            None
        };
        // Anchors own no text. End them before the original selection-based
        // commit/inline path, and never run the preedit range-clearing helper.
        if plan.target != CompositionTarget::None
            || committed.is_some()
            || !has_visible_panel_state(&ime_state_clone)
        {
            finish_panel_anchor(ec, panel_anchor.take(), client_id, &state_arc_for_session);
        }
        panel_anchor = panel_anchor.filter(|anchor| anchor.composition().is_some());
        if state_arc_for_session.borrow().input_generation != input_generation {
            finish_panel_anchor(ec, panel_anchor.take(), client_id, &state_arc_for_session);
            if let Some(comp) = composition.as_ref() {
                track_composition_in_flight(&state_arc_for_session, Some(comp));
                end_composition_or_defer(ec, ctx, &state_arc_for_session, comp, true);
                track_composition_in_flight(&state_arc_for_session, None);
            }
            return Ok(());
        }

        let mut committing_composition = false;
        let mut preedit_changed = false;
        let composition_owns_text = Cell::new(composition.is_some());
        let apply_result = (|| -> Result<()> {
            if let Some(committed) = committed {
                preedit_changed = true;
                let committed_len = committed.chars().count();
                let mut replaced_surrounding = false;
                if ime_state_clone.delete_before > 0 && composition.is_none() {
                    let (full_utf16, prefix_utf16, delete_chars, insert_text) =
                        match ime_state_clone.replace_original.as_deref() {
                            Some(original) => {
                                let (prefix_utf16, del_suffix, ins_suffix) =
                                    minimal_inline_replacement(original, committed);
                                (
                                    original.encode_utf16().count(),
                                    prefix_utf16,
                                    del_suffix.chars().count(),
                                    ins_suffix,
                                )
                            }
                            None => (0, 0, ime_state_clone.delete_before, committed),
                        };
                    let shown_anchor = {
                        let mut st = state_arc_for_session.borrow_mut();
                        st.pending_accessible_correction = None;
                        st.shown_correction_anchor.take()
                    };
                    if delete_chars == 0 && insert_text.is_empty() {
                        replaced_surrounding = true;
                    } else {
                        append_key_diagnostic!(
                            "commit path=replace-surrounding full_utf16={full_utf16} delete_chars={delete_chars} len={}",
                            insert_text.chars().count()
                        );
                        finish_pending_composition_ends_first(ec, ctx, &state_arc_for_session)?;
                        let outcome = try_replace_surrounding_tsf(
                            ec,
                            ctx,
                            full_utf16,
                            prefix_utf16,
                            ime_state_clone.replace_original.as_deref(),
                            insert_text,
                        );
                        match outcome {
                            SurroundingReplaceOutcome::Replaced => {
                                committed_written_for_session.set(true);
                                replaced_surrounding = true;
                            }
                            SurroundingReplaceOutcome::Aborted => {
                                append_key_diagnostic!(
                                    "commit path=replace-surrounding-aborted"
                                );
                                aborted_correction_for_session.set(true);
                                replaced_surrounding = true;
                            }
                            SurroundingReplaceOutcome::NoHostText => {
                                // Rule (b): hosts that expose no TSF text at all
                                // (Chromium/Electron, Qt/WeChat, Flutter, terminals)
                                // may use one atomic Win32 SendInput batch ONLY when
                                // the caret is known, measured the same way as when
                                // the card was shown, unmoved, and in the same
                                // context and input_generation.
                                let context_raw = ctx.as_raw() as usize;
                                if delete_chars <= 24 {
                                    match shown_anchor.and_then(|anchor| {
                                        anchor.caret.map(|(source, _, _, _)| (anchor, source))
                                    }) {
                                        Some((anchor, CaretMeasurementSource::Probe)) => {
                                            let current_caret = pre_finish_probe_caret;
                                            let current_gen =
                                                state_arc_for_session.borrow().input_generation;
                                            let current_focus = current_thread_focus_hwnd();
                                            if allows_no_text_fallback(
                                                outcome,
                                                Some(anchor),
                                                context_raw,
                                                current_focus,
                                                current_gen,
                                                current_caret,
                                            ) && send_atomic_backspace_and_unicode(
                                                delete_chars,
                                                insert_text,
                                            ) {
                                                append_key_diagnostic!(
                                                    "commit path=replace-sendinput-probe delete_chars={delete_chars} len={}",
                                                    insert_text.chars().count()
                                                );
                                                committed_written_for_session.set(true);
                                            } else {
                                                append_key_diagnostic!(
                                                    "commit path=replace-sendinput-probe-aborted"
                                                );
                                                aborted_correction_for_session.set(true);
                                            }
                                        }
                                        Some((anchor, CaretMeasurementSource::System)) => {
                                            let current_caret =
                                                system_caret(HWND(anchor.owner_hwnd as *mut _))
                                                    .map(|c| {
                                                        (
                                                            CaretMeasurementSource::System,
                                                            c.x,
                                                            c.top,
                                                            c.y,
                                                        )
                                                    });
                                            let current_gen =
                                                state_arc_for_session.borrow().input_generation;
                                            let current_focus = current_thread_focus_hwnd();
                                            if allows_no_text_fallback(
                                                outcome,
                                                Some(anchor),
                                                context_raw,
                                                current_focus,
                                                current_gen,
                                                current_caret,
                                            ) && send_atomic_backspace_and_unicode(
                                                delete_chars,
                                                insert_text,
                                            ) {
                                                append_key_diagnostic!(
                                                    "commit path=replace-sendinput-system delete_chars={delete_chars} len={}",
                                                    insert_text.chars().count()
                                                );
                                                committed_written_for_session.set(true);
                                            } else {
                                                append_key_diagnostic!(
                                                    "commit path=replace-sendinput-system-aborted"
                                                );
                                                aborted_correction_for_session.set(true);
                                            }
                                        }
                                        Some((anchor, CaretMeasurementSource::Accessibility)) => {
                                            // Accessibility queries cannot run inside a TSF edit lock;
                                            // execute immediately when RequestEditSession returns.
                                            state_arc_for_session
                                                .borrow_mut()
                                                .pending_accessible_correction =
                                                Some(PendingAccessibleCorrection {
                                                    context_raw,
                                                    shown: anchor,
                                                    input_generation,
                                                    delete_chars,
                                                    insert_text: insert_text.to_owned(),
                                                });
                                        }
                                        None => {
                                            append_key_diagnostic!(
                                                "commit path=replace-sendinput-unknown-caret"
                                            );
                                            aborted_correction_for_session.set(true);
                                        }
                                    }
                                } else {
                                    append_key_diagnostic!(
                                        "commit path=replace-sendinput-skipped delete_chars={delete_chars}"
                                    );
                                    aborted_correction_for_session.set(true);
                                }
                                // Never fall through and append duplicate text after
                                // an un-deleted wrong word.
                                replaced_surrounding = true;
                            }
                        }
                    }
                }
                if !replaced_surrounding {
                    if composition.is_some() {
                        append_key_diagnostic!("commit path=composition len={committed_len}");
                    } else {
                        append_key_diagnostic!("commit path=fresh-composition len={committed_len}");
                        finish_pending_composition_ends_first(ec, ctx, &state_arc_for_session)?;
                        composition = Some(start_composition(ec, ctx, &comp_sink_iface)?);
                    }
                    committing_composition = true;
                    let comp = composition.as_ref().unwrap();
                    track_composition_in_flight(&state_arc_for_session, Some(&comp));
                    end_composition_with_commit_tracking(
                        ec,
                        ctx,
                        comp,
                        Some(committed),
                        Some(&committed_written_for_session),
                        Some((&state_arc_for_session, input_generation)),
                    )?;
                    track_composition_in_flight(&state_arc_for_session, None);
                    composition = None;
                    committing_composition = false;
                    composition_owns_text.set(false);
                }
            }

            match plan.target {
                CompositionTarget::None => {
                    if let Some(comp) = composition.as_ref() {
                        append_key_diagnostic!("composition end reason=clear");
                        track_composition_in_flight(&state_arc_for_session, Some(&comp));
                        end_composition(ec, ctx, &comp, None)?;
                        track_composition_in_flight(&state_arc_for_session, None);
                        forget_written_preedit(&state_arc_for_session, comp.as_raw() as usize);
                        composition = None;
                        preedit_changed = true;
                    }
                }
                CompositionTarget::Preedit => {
                    let (preedit, cursor) =
                        composition_text(&ime_state_clone, hide_candidate_panel);
                    if let Some(comp) = composition.as_ref() {
                        append_key_diagnostic!(
                            "composition update mode=embedded text_len={}",
                            preedit.chars().count()
                        );
                        update_composition_text(
                            ec,
                            ctx,
                            comp,
                            preedit,
                            cursor,
                            display_attribute_atom,
                            (&state_arc_for_session, input_generation),
                            &composition_owns_text,
                        )?;
                    } else {
                        append_key_diagnostic!(
                            "composition start mode=embedded text_len={}",
                            preedit.chars().count()
                        );
                        finish_pending_composition_ends_first(ec, ctx, &state_arc_for_session)?;
                        composition = Some(start_composition(ec, ctx, &comp_sink_iface)?);
                        track_composition_in_flight(&state_arc_for_session, composition.as_ref());
                        update_composition_text(
                            ec,
                            ctx,
                            composition.as_ref().unwrap(),
                            preedit,
                            cursor,
                            display_attribute_atom,
                            (&state_arc_for_session, input_generation),
                            &composition_owns_text,
                        )?;
                        preedit_changed = true;
                    }
                }
            }
            Ok(())
        })();

        if let Err(error) = apply_result {
            finish_panel_anchor(ec, panel_anchor.take(), client_id, &state_arc_for_session);
            if let Some(comp) = composition.as_ref() {
                track_composition_in_flight(&state_arc_for_session, Some(comp));
                if (committing_composition && committed_written_for_session.get())
                    || !composition_owns_text.get()
                {
                    // SetText already inserted the commit. Cleanup must neither
                    // erase it nor schedule a second insertion after a later
                    // selection/EndComposition/preedit failure. A fresh range
                    // whose SetText failed still contains the user's selection.
                    end_composition_or_defer(ec, ctx, &state_arc_for_session, comp, false);
                } else {
                    end_composition_or_defer(ec, ctx, &state_arc_for_session, comp, true);
                }
            }
            track_composition_in_flight(&state_arc_for_session, None);
            if state_arc_for_session.borrow().input_generation != input_generation {
                return Err(error);
            }
            let mut st = state_arc_for_session.borrow_mut();
            st.composition = None;
            st.composition_context = None;
            st.panel_context = None;
            st.clear_ime_state();
            st.pending_window_update = None;
            drop(st);
            keytao_core::rt_log!(
                Level::Info,
                "error",
                "edit_session_failed",
                stage = "apply",
                hr = error.code().0,
            );
            if committed.is_some() {
                queue_lost_commit_once(
                    ctx,
                    client_id,
                    &state_arc_for_session,
                    &ime_state_clone,
                    &failed_commit_retry_for_session,
                    input_generation,
                    &committed_written_for_session,
                );
            }
            if async_dontcare {
                defer_ime_ui_hide(&state_arc_for_session);
                post_pending_ime_ui(&state_arc_for_session);
            }
            return Err(error);
        }

        if std::mem::take(&mut state_arc_for_session.borrow_mut().composition_clear_pending) {
            finish_panel_anchor(ec, panel_anchor.take(), client_id, &state_arc_for_session);
            if let Some(comp) = composition.as_ref() {
                track_composition_in_flight(&state_arc_for_session, Some(comp));
                end_composition_or_defer(ec, ctx, &state_arc_for_session, comp, true);
                track_composition_in_flight(&state_arc_for_session, None);
            }
            if async_dontcare {
                post_pending_ime_ui(&state_arc_for_session);
            }
            return Ok(());
        }
        let mut caret = probe_caret(
            ec,
            ctx,
            composition
                .as_ref()
                .or_else(|| panel_anchor.as_ref().and_then(PanelAnchor::composition)),
            &ime_state_clone,
            embedded,
        );
        if should_hold_panel_anchor(plan.target, &ime_state_clone, caret.position.is_some())
            && panel_anchor
                .as_ref()
                .and_then(PanelAnchor::composition)
                .is_none()
            && state_arc_for_session.borrow().input_generation == input_generation
        {
            // Some TSF/IMM hosts supply geometry only after WM_IME_STARTCOMPOSITION,
            // and Chromium/Electron/IMM hosts also gate `isComposing` on an active
            // TSF composition when candidate-only menus (such as F4) are open.
            // A native empty range activates that protocol without writing into the
            // document or moving the original selection.
            panel_anchor = match start_panel_anchor(ec, ctx) {
                Ok(anchor) => anchor,
                Err(error) => {
                    append_key_diagnostic!("panel anchor start hr=0x{:08X}", error.code().0 as u32);
                    None
                }
            };
            if caret.position.is_none()
                && state_arc_for_session.borrow().input_generation == input_generation
            {
                caret = probe_caret(
                    ec,
                    ctx,
                    panel_anchor.as_ref().and_then(PanelAnchor::composition),
                    &ime_state_clone,
                    false,
                );
            }
        }
        let document_mgr = unsafe { ctx.GetDocumentMgr().ok() };
        // Start/GetRange/GetTextExt/GetDocumentMgr may synchronously reset focus,
        // including leave+reenter of the same context. Never restore that state.
        if state_arc_for_session.borrow().input_generation != input_generation {
            finish_panel_anchor(ec, panel_anchor.take(), client_id, &state_arc_for_session);
            if let Some(comp) = composition.as_ref() {
                track_composition_in_flight(&state_arc_for_session, Some(comp));
                end_composition_or_defer(ec, ctx, &state_arc_for_session, comp, true);
                track_composition_in_flight(&state_arc_for_session, None);
            }
            return Ok(());
        }
        let effective_ime_state = if aborted_correction_for_session.get() {
            let mut cleared = ime_state_clone.clone();
            cleared.committed = None;
            cleared.delete_before = 0;
            cleared.replace_original = None;
            cleared.candidates.clear();
            cleared.preedit.clear();
            cleared.prediction = false;
            cleared.prediction_loading = false;
            cleared.cloud_start = None;
            cleared.switch_hint = None;
            cleared
        } else {
            ime_state_clone.clone()
        };
        let live_panel_anchor = panel_anchor.filter(|anchor| anchor.composition().is_some());
        let mode_changed = {
            let mut st = state_arc_for_session.borrow_mut();
            if !preedit_changed {
                preedit_changed = st.ime_state.as_ref().map_or(
                    !effective_ime_state.preedit.is_empty(),
                    |prev| {
                        prev.preedit != effective_ime_state.preedit
                            || prev.cursor != effective_ime_state.cursor
                    },
                );
            }
            let mode_changed = effective_ime_state.is_english_mode() != st.english_mode;
            let same_panel_context = st
                .panel_context
                .as_ref()
                .is_some_and(|panel_ctx| panel_ctx.as_raw() == ctx.as_raw());
            // Retain the cached caret for a mode-only hint without a commit,
            // and while continuing a non-embedded composition in the same
            // context (no document edit moved the caret).
            let mode_only_update = (mode_changed || effective_ime_state.switch_hint.is_some())
                && !has_visible_panel_state(&effective_ime_state);
            if committed.is_some()
                || (!has_visible_panel_state(&effective_ime_state) && !mode_only_update)
                || (composition.is_none() && !mode_only_update && !same_panel_context)
            {
                st.last_caret = None;
            }
            st.composition_context = composition.as_ref().map(|_| ctx.clone());
            st.composition_in_flight = None;
            st.composition = composition;
            st.panel_anchor = live_panel_anchor;
            st.ascii_mode = effective_ime_state.ascii_mode;
            st.english_mode = effective_ime_state.is_english_mode();
            st.mode_synced = true;
            if mode_changed || effective_ime_state.switch_hint.is_some() {
                st.clear_host_ascii_override_fields();
            }
            if aborted_correction_for_session.get() {
                st.clear_ime_state();
                st.shown_correction_anchor = None;
                st.prediction_poll_ticks = 0;
                st.prediction_context = None;
            } else if st.store_ime_state(effective_ime_state.clone()) {
                // Defer PreserveKey sync out of DoEditSession into flush_pending_ime_ui.
                st.preserved_keys_sync_pending = true;
                st.windows_dirty = true;
            }
            mode_changed
        };
        let show_mode_hint = (show_mode_hint_on_change && mode_changed)
            || effective_ime_state.switch_hint.is_some();
        {
            let mut st = state_arc_for_session.borrow_mut();
            st.pending_window_update = Some(PendingWindowUpdate {
                context: ctx.clone(),
                input_generation,
                ime_state: effective_ime_state,
                caret,
                document_mgr,
                show_mode_hint,
                embedded,
                reposition_only: false,
                preedit_changed,
                key_started,
            });
        }
        if async_dontcare {
            post_pending_ime_ui(&state_arc_for_session);
        }
        Ok(())
    };
    if has_visible_panel_state(&ime_state) {
        ensure_layout_sink(&state_arc, context);
    }
    state_arc.borrow_mut().pending_ime_apply = Some(PendingImeApply {
        context: context.clone(),
        client_id,
        generation: update_generation,
        queued: false,
        apply: Box::new(apply_session),
    });
    let mut session_result = request_pending_ime_apply(&state_arc, async_dontcare);
    if session_result.is_err() && state_arc.borrow().pending_ime_apply.is_some() {
        // A refused lock has not executed this frame; retain it and stop engine replay.
        if !async_dontcare {
            session_result = request_pending_ime_apply(&state_arc, true);
        }
        flush_pending_ime_ui(&state_arc);
        return session_result;
    }
    if state_arc.borrow().pending_accessible_correction.is_some() {
        if execute_pending_accessible_correction(&state_arc) {
            committed_written.set(true);
        } else {
            aborted_correction.set(true);
        }
    }
    if aborted_correction.get() {
        clear_stale_correction_session(&state_arc);
    }
    if let Err(error) = &session_result {
        keytao_core::rt_log!(
            Level::Info,
            "error",
            "edit_session_failed",
            stage = "request",
            hr = error.code().0,
        );
        if committed_for_retry.is_some() && !aborted_correction.get() && ime_state.delete_before == 0
        {
            queue_lost_commit_once(
                context,
                client_id,
                &state_arc,
                &ime_state,
                &failed_commit_retry_scheduled,
                input_generation,
                &committed_written,
            );
        }
        // COM calls may have switched focus while the failed frame was being
        // applied. Do not clear that newer input session. A retry from this
        // frame alone survives our own cleanup, then expires on any later reset.
        if state_arc.borrow().input_generation == input_generation {
            let retry = state_arc.borrow_mut().pending_commit_retry.take();
            reset_input_for_focus_change(&state_arc);
            let mut st = state_arc.borrow_mut();
            if st.input_generation == input_generation.wrapping_add(1) {
                st.pending_commit_retry = retry.map(|mut retry| {
                    retry.input_generation = st.input_generation;
                    retry
                });
            }
        }
        flush_pending_ime_ui(&state_arc);
    } else {
        flush_pending_ime_ui(&state_arc);
        let should_poll_prediction = !aborted_correction.get()
            && (committed_for_retry.is_some()
                || ime_state.prediction_loading
                || (!ime_state.preedit.is_empty()
                    && !ime_state.prediction
                    && ime_state.cloud_start.is_none()));
        if should_poll_prediction {
            {
                let mut st = state_arc.borrow_mut();
                st.prediction_gate.mark_possible();
                st.prediction_poll_ticks = PREDICTION_POLL_INITIAL_TICKS;
                st.prediction_context = Some(context.clone());
            }
            let weak = std::rc::Rc::downgrade(&state_arc);
            let _ = crate::state::with_detached_windows(&state_arc, false, |win, _| {
                win.arm_prediction_poll(&weak);
            });
        } else if (ime_state.prediction
            && ime_state.prediction_source != Some(keytao_core::PredictionSource::Habit))
            || ime_state.cloud_start.is_some()
            || (was_loading && !ime_state.prediction_loading)
            || state_arc.borrow().prediction_selection_explicit
        {
            {
                let mut st = state_arc.borrow_mut();
                st.prediction_gate.mark_possible();
                st.prediction_poll_ticks = 0;
                st.prediction_context = None;
            }
            let _ = crate::state::with_detached_windows(&state_arc, false, |win, _| {
                win.disarm_prediction_poll();
            });
        }
    }
    session_result
}

/// 50ms/tick × 140 = 7.0s — covers adaptive post-commit debounce (650ms–1100ms)
/// plus cloud prediction round-trip latency before giving up.
const PREDICTION_POLL_INITIAL_TICKS: u16 = 140;
/// Floor of 4.0s remaining ticks whenever the backend reports active loading.
const PREDICTION_POLL_LOADING_MIN_TICKS: u16 = 80;

/// Bounded remaining ticks while a habit-only list is up so an in-flight
/// AI reply can still merge `Habit` -> `Mixed`/`Ai`, stopping cleanly afterwards.
const PREDICTION_POLL_HABIT_AI_TICKS: u16 = 40;

/// Bounded poll called by `PREDICTION_POLL_TIMER_ID` after a key or commit so
/// asynchronously arriving cloud predictions from `keytao-windows-ime-server`
/// appear in the candidate window without spawning threads inside TSF.
pub(crate) fn poll_cloud_prediction(shared_state: &SharedState) -> bool {
    let (runtime, context, client_id, input_generation, prev_sig) = {
        let Ok(mut st) = shared_state.try_borrow_mut() else {
            return true;
        };
        if st.prediction_poll_ticks == 0 {
            st.prediction_context = None;
            return false;
        }
        st.prediction_poll_ticks -= 1;
        if st.ime_write_session_active
            || st.caret_probe_session_in_progress
            || st.pending_ime_apply.is_some()
            || st.deferred_keys.front().is_some()
        {
            return st.prediction_poll_ticks > 0;
        }
        let Some(runtime) = st.runtime.clone() else {
            st.prediction_poll_ticks = 0;
            st.prediction_context = None;
            return false;
        };
        let Some(context) = st
            .panel_context
            .clone()
            .or_else(|| st.composition_context.clone())
            .or_else(|| st.prediction_context.clone())
            .or_else(|| st.key_context.clone())
        else {
            st.prediction_poll_ticks = 0;
            st.prediction_context = None;
            return false;
        };
        let sig = st.ime_state.as_ref().map(|ime| {
            (
                ime.prediction,
                ime.prediction_source,
                ime.cloud_focused,
                ime.prediction_loading,
                ime.cloud_start,
                ime.candidates.len(),
                ime.candidates.first().map(|c| c.text.clone()),
                ime.candidates.last().map(|c| c.text.clone()),
            )
        });
        (runtime, context, st.client_id, st.input_generation, sig)
    };
    let latest = runtime.state();
    if shared_state
        .try_borrow()
        .is_ok_and(|st| st.input_generation != input_generation)
    {
        return false;
    }
    let has_cloud_update = latest.has_visible_prediction() || latest.cloud_start.is_some();
    let was_loading = prev_sig.as_ref().is_some_and(|sig| sig.3);
    if has_cloud_update || was_loading {
        let next_sig = Some((
            latest.prediction,
            latest.prediction_source,
            latest.cloud_focused,
            latest.prediction_loading,
            latest.cloud_start,
            latest.candidates.len(),
            latest.candidates.first().map(|c| c.text.clone()),
            latest.candidates.last().map(|c| c.text.clone()),
        ));
        if next_sig != prev_sig {
            let candidates_changed = prev_sig.as_ref().is_some_and(|prev| {
                prev.5 != latest.candidates.len()
                    || prev.6 != latest.candidates.first().map(|c| c.text.clone())
                    || prev.7 != latest.candidates.last().map(|c| c.text.clone())
            });
            let is_habit_only = latest.prediction
                && latest.prediction_source == Some(keytao_core::PredictionSource::Habit);
            let keep_polling = latest.prediction_loading || (is_habit_only && !was_loading);
            if let Ok(mut st) = shared_state.try_borrow_mut() {
                if !latest.prediction || candidates_changed {
                    st.prediction_selection_explicit = false;
                }
                if latest.prediction_loading {
                    st.prediction_poll_ticks =
                        st.prediction_poll_ticks.max(PREDICTION_POLL_LOADING_MIN_TICKS);
                } else if is_habit_only && !was_loading {
                    st.prediction_poll_ticks =
                        st.prediction_poll_ticks.min(PREDICTION_POLL_HABIT_AI_TICKS);
                } else {
                    st.prediction_poll_ticks = 0;
                    st.prediction_context = None;
                }
            }
            let _ = apply_ime_state(&context, client_id, shared_state, latest, false, true, None);
            if !keep_polling {
                return false;
            }
        } else if latest.prediction_loading {
            if let Ok(mut st) = shared_state.try_borrow_mut() {
                st.prediction_poll_ticks =
                    st.prediction_poll_ticks.max(PREDICTION_POLL_LOADING_MIN_TICKS);
            }
            let _ = crate::state::with_detached_windows(shared_state, false, |win, _| {
                if !win.try_reveal_deferred_loading()
                    && win.is_showing_loading_pill()
                    && client_area_animations_enabled()
                {
                    win.refresh_pointer();
                }
            });
        }
    }
    let keep_alive = shared_state
        .try_borrow()
        .is_ok_and(|st| st.prediction_poll_ticks > 0);
    if !keep_alive {
        if let Ok(mut st) = shared_state.try_borrow_mut() {
            st.prediction_context = None;
        }
    }
    keep_alive
}

/// Re-run the caret query for the context the panel is anchored to.
///
/// Hosts that answered `TF_E_NOLAYOUT` earlier call `OnLayoutChange` once the
/// text is laid out; scrolling and window moves report the same way.
pub(crate) fn reposition_ime_windows(
    shared_state: &SharedState,
    context: &ITfContext,
    show_mode_hint: bool,
) -> bool {
    let Some(_probe_session_guard) = CaretProbeSessionGuard::enter(shared_state, context) else {
        return false;
    };
    let (client_id, ime_state, composition, embedded, input_generation) = {
        let st = shared_state.borrow();
        (
            st.client_id,
            st.ime_state
                .clone()
                .or_else(|| st.deployment_hint.as_ref().map(|_| ImeState::empty())),
            st.composition.clone().or_else(|| {
                st.panel_anchor
                    .as_ref()
                    .and_then(PanelAnchor::composition)
                    .cloned()
            }),
            st.embedded_mode_cached,
            st.input_generation,
        )
    };
    let Some(ime_state) = ime_state else {
        return true;
    };
    if client_id == 0
        || (!has_visible_panel_state(&ime_state)
            && !show_mode_hint
            && shared_state.borrow().deployment_hint.is_none())
    {
        return true;
    }
    let owner_hwnd = unsafe {
        context
            .GetActiveView()
            .ok()
            .and_then(|view| view.GetWnd().ok())
            .filter(|hwnd| !hwnd.0.is_null())
            .unwrap_or_else(fallback_focus_window)
    };
    let document_mgr = unsafe { context.GetDocumentMgr().ok() };

    let probe = Rc::new(RefCell::new(None));
    let probe_for_session = Rc::clone(&probe);
    let ime_state_for_probe = ime_state.clone();
    let session_result = with_read_session(context, client_id, move |ec, ctx| {
        *probe_for_session.borrow_mut() = Some(probe_caret(
            ec,
            ctx,
            composition.as_ref(),
            &ime_state_for_probe,
            embedded,
        ));
        Ok(())
    });
    let session_probe = probe.borrow_mut().take();
    let probe = match session_result {
        Ok(()) => session_probe.unwrap_or_else(|| {
            CaretProbe::empty(
                owner_hwnd,
                unsafe {
                    context
                        .GetActiveView()
                        .and_then(|view| view.GetScreenExt())
                        .ok()
                }
                .filter(valid_panel_area),
            )
        }),
        Err(error) => {
            if diagnostics_enabled() {
                append_diagnostic(format!(
                    "reposition read session hr=0x{:08X}",
                    error.code().0 as u32
                ));
            }
            CaretProbe::empty(
                owner_hwnd,
                unsafe {
                    context
                        .GetActiveView()
                        .and_then(|view| view.GetScreenExt())
                        .ok()
                }
                .filter(valid_panel_area),
            )
        }
    };

    if shared_state.borrow().input_generation != input_generation {
        return true;
    }
    shared_state.borrow_mut().pending_window_update = Some(PendingWindowUpdate {
        context: context.clone(),
        input_generation,
        ime_state,
        caret: probe,
        document_mgr,
        show_mode_hint,
        embedded,
        reposition_only: true,
        preedit_changed: false,
        key_started: None,
    });
    // The synchronous TSF read session has returned. Let the deferred UI flush
    // run now without carrying a document-lock guard into accessibility calls.
    drop(_probe_session_guard);
    flush_pending_ime_ui(shared_state);
    true
}

pub(crate) fn retry_caret_probe(shared_state: &SharedState) {
    let (attempt, context, show_mode_hint) = {
        let mut st = shared_state.borrow_mut();
        if !st.caret_retry_active
            || crate::candidate_win::caret_retry_delay_ms(st.caret_retry_attempts).is_none()
        {
            st.caret_retry_active = false;
            return;
        }
        st.caret_retry_attempts = st.caret_retry_attempts.saturating_add(1);
        (
            st.caret_retry_attempts,
            st.panel_context.clone().or_else(|| st.key_context.clone()),
            st.caret_retry_mode_hint,
        )
    };
    if diagnostics_enabled() {
        append_diagnostic(format!("caret retry attempt={attempt} fired"));
    }
    if let Some(context) = context {
        if !reposition_ime_windows(shared_state, &context, show_mode_hint) {
            // A reentrant callback did not probe; it must not spend a step.
            let mut st = shared_state.borrow_mut();
            st.caret_retry_attempts = st.caret_retry_attempts.saturating_sub(1);
        }
        crate::state::request_caret_reprobe_rearm(shared_state);
    }
}

pub(crate) fn flush_layout_reposition(shared_state: &SharedState) {
    let context = {
        let mut st = shared_state.borrow_mut();
        if !std::mem::take(&mut st.layout_reposition_pending)
            || !st.ime_state.as_ref().is_some_and(has_visible_panel_state)
        {
            return;
        }
        st.panel_context.clone()
    };
    if let Some(context) = context {
        reposition_ime_windows(shared_state, &context, false);
    }
}

fn ensure_layout_sink(shared_state: &SharedState, context: &ITfContext) {
    let already_advised = layout_sink_context(shared_state)
        .is_some_and(|advised| advised.as_raw() == context.as_raw());
    if already_advised {
        return;
    }
    let Ok(source) = context.cast::<ITfSource>() else {
        return;
    };
    let sink: ITfTextLayoutSink = TextLayoutSink {
        state: Rc::downgrade(shared_state),
        _dll_guard: DllActivityGuard::new(),
    }
    .into();
    let Ok(cookie) = (unsafe { source.AdviseSink(&ITfTextLayoutSink::IID, &sink) }) else {
        return;
    };
    store_layout_sink(
        shared_state,
        LayoutSinkRegistration {
            source,
            cookie,
            sink,
            context: context.clone(),
        },
    );
}

fn runtime_session(shared_state: &SharedState) -> Option<std::sync::Arc<dyn ImeEngineBackend>> {
    shared_state.borrow().session()
}

fn cached_ime_state(shared_state: &SharedState) -> Option<ImeState> {
    shared_state.borrow().ime_state.clone()
}

fn input_engine_paused(shared_state: &SharedState) -> bool {
    let (paused, changed, has_input, should_reload) = {
        let mut state = shared_state.borrow_mut();
        let was_enabled = state.input_engine_enabled;
        let enabled = state.input_engine_enabled_cached();
        let changed = was_enabled != enabled;
        if enabled {
            (false, changed, false, false)
        } else {
            state.modifier_tap_press = None;
            state.claimed_key = None;
            let has_input = state.composition.is_some()
                || state.panel_anchor.is_some()
                || state.deferred_context.is_some()
                || state.pending_ime_apply.is_some()
                || state
                    .ime_state
                    .as_ref()
                    .is_some_and(has_visible_panel_state);
            (true, changed, has_input, state.reload_needed_cached())
        }
    };
    if changed {
        crate::state::sync_preserved_keys(shared_state);
    }
    if !paused {
        return false;
    }
    if has_input {
        reset_input_for_focus_change(shared_state);
    }
    if should_reload {
        start_reload_if_needed(shared_state);
    }
    true
}

fn poll_pending_key_state(shared_state: &SharedState) {
    let pending = {
        let st = shared_state.borrow();
        st.engine_building || st.reload_in_progress || (st.ime_state.is_none() && st.engine_ready())
    };
    if pending {
        poll_engine_builds(shared_state);
    }
}

pub(crate) fn has_visible_state(state: &ImeState) -> bool {
    !state.preedit.is_empty() || !state.candidates.is_empty()
}

pub(crate) fn has_active_list_for_key(
    vk: u16,
    mods: u32,
    state: &ImeState,
    selection_explicit: bool,
) -> bool {
    if state.prediction {
        crate::key_map::prediction_list_owns_vk(vk, mods, state, selection_explicit)
    } else {
        has_visible_state(state)
    }
}

/// Single pre-engine decision shared by `OnTestKeyDown` and `OnKeyDown`:
/// whether a non-modifier key press (outside voice/AI shortcut overrides)
/// should be claimed by the IME.
#[allow(clippy::too_many_arguments)]
pub(crate) fn should_claim_non_modifier_key(
    vk: u16,
    mods: u32,
    ime_state: Option<&ImeState>,
    selection_explicit: bool,
    ascii_mode: bool,
    deferred_pending: bool,
    has_shortcut: bool,
    has_chord_key: bool,
) -> bool {
    let prediction_owned = ime_state.is_some_and(|ime| {
        crate::key_map::prediction_list_owns_vk(vk, mods, ime, selection_explicit)
    });
    let composing = ime_state
        .is_some_and(|ime| has_active_list_for_key(vk, mods, ime, selection_explicit))
        || deferred_pending;
    if !prediction_owned && !has_shortcut && is_application_shortcut(vk, mods, composing) {
        return false;
    }
    if !prediction_owned
        && !has_shortcut
        && !composing
        && ascii_mode
        && ascii_mode_rejects_key(vk, mods)
    {
        return false;
    }
    prediction_owned || has_shortcut || has_chord_key || should_eat_key(vk, composing, mods)
}

/// Whether the highlight on a post-commit prediction list was explicitly moved
/// by this key (enabling Space/Enter confirmation on the next press).
pub(crate) fn next_prediction_selection_explicit(
    before: &ImeState,
    after: &ImeState,
    accepted: bool,
    keysym: u32,
    mods: u32,
) -> bool {
    accepted
        && before.prediction
        && after.prediction
        && !after.candidates.is_empty()
        && matches!(
            key_policy::prediction_list_key_action(keysym, mods, before, false),
            Some(key_policy::PredictionListKeyAction::Move { .. })
        )
}

pub(crate) fn has_visible_panel_state(state: &ImeState) -> bool {
    has_visible_state(state) || state.prediction_loading
}

const KEYTAO_SYNTHETIC_INPUT_TAG: usize = 0x4B54_4352; // "KTCR"

/// Trims the longest shared Unicode-scalar prefix between `original` and
/// `committed`, returning `(prefix_utf16_len, delete_suffix, insert_suffix)`.
fn minimal_inline_replacement<'a>(original: &'a str, committed: &'a str) -> (usize, &'a str, &'a str) {
    let mut byte_prefix = 0usize;
    for (o, c) in original.chars().zip(committed.chars()) {
        if o != c {
            break;
        }
        byte_prefix += o.len_utf8();
    }
    let prefix_utf16 = original[..byte_prefix].encode_utf16().count();
    (prefix_utf16, &original[byte_prefix..], &committed[byte_prefix..])
}

fn try_replace_surrounding_tsf(
    ec: u32,
    ctx: &ITfContext,
    full_utf16: usize,
    prefix_utf16: usize,
    expected_original: Option<&str>,
    insert_text: &str,
) -> SurroundingReplaceOutcome {
    let Some(expected) = expected_original.filter(|s| !s.is_empty()) else {
        return SurroundingReplaceOutcome::Aborted;
    };
    let expected_wide: Vec<u16> = expected.encode_utf16().collect();
    if full_utf16 == 0 || expected_wide.len() != full_utf16 {
        return SurroundingReplaceOutcome::Aborted;
    }
    let mut selection = [TF_SELECTION::default()];
    let mut fetched = 0u32;
    let outcome = unsafe {
        if ctx
            .GetSelection(ec, TF_DEFAULT_SELECTION, &mut selection, &mut fetched)
            .is_err()
            || fetched == 0
        {
            SurroundingReplaceOutcome::NoHostText
        } else if let Some(sel_range) = selection[0].range.as_ref() {
            // Rule (a): never overwrite a non-collapsed selection; if IsEmpty
            // fails we cannot prove the caret is collapsed.
            match sel_range.IsEmpty(ec) {
                Ok(empty) if empty.as_bool() => {
                    match shift_tail_before_caret(ec, sel_range, full_utf16) {
                        TsfTailProbe::Shorter => SurroundingReplaceOutcome::Aborted,
                        TsfTailProbe::NoText => SurroundingReplaceOutcome::NoHostText,
                        TsfTailProbe::Full(range) => {
                            let mut actual = vec![0u16; expected_wide.len()];
                            let mut actual_len = 0u32;
                            let read_ok =
                                range.GetText(ec, 0, &mut actual, &mut actual_len).is_ok();
                            if !verify_tsf_read_utf16(read_ok, actual_len, &actual, &expected_wide)
                            {
                                SurroundingReplaceOutcome::Aborted
                            } else {
                                let prefix_ok = if prefix_utf16 > 0 {
                                    let mut adv = 0;
                                    range
                                        .ShiftStart(
                                            ec,
                                            prefix_utf16 as i32,
                                            &mut adv,
                                            std::ptr::null(),
                                        )
                                        .is_ok()
                                        && adv == prefix_utf16 as i32
                                } else {
                                    true
                                };
                                if !prefix_ok {
                                    SurroundingReplaceOutcome::Aborted
                                } else {
                                    let wide = to_wide(&normalize_commit_newlines(insert_text));
                                    if range.SetText(ec, 0, &wide).is_err() {
                                        // A failed SetText must never fall back to Backspaces.
                                        SurroundingReplaceOutcome::Aborted
                                    } else {
                                        let _ = range.Collapse(ec, TF_ANCHOR_END);
                                        let mut next = [TF_SELECTION::default()];
                                        next[0].range = std::mem::ManuallyDrop::new(Some(range));
                                        next[0].style.ase = TF_AE_END;
                                        next[0].style.fInterimChar = BOOL::from(false);
                                        let _ = ctx.SetSelection(ec, &next);
                                        std::mem::ManuallyDrop::drop(&mut next[0].range);
                                        SurroundingReplaceOutcome::Replaced
                                    }
                                }
                            }
                        }
                    }
                }
                _ => SurroundingReplaceOutcome::Aborted,
            }
        } else {
            SurroundingReplaceOutcome::NoHostText
        }
    };
    unsafe { std::mem::ManuallyDrop::drop(&mut selection[0].range) };
    outcome
}

fn send_atomic_backspace_and_unicode(delete_chars: usize, insert_text: &str) -> bool {
    let normalized = normalize_commit_newlines(insert_text);
    let units: Vec<u16> = normalized.encode_utf16().collect();
    let mut inputs = Vec::with_capacity((delete_chars + units.len()) * 2);
    for _ in 0..delete_chars {
        inputs.push(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VK_BACK,
                    wScan: 0,
                    dwFlags: Default::default(),
                    time: 0,
                    dwExtraInfo: KEYTAO_SYNTHETIC_INPUT_TAG,
                },
            },
        });
        inputs.push(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VK_BACK,
                    wScan: 0,
                    dwFlags: KEYEVENTF_KEYUP,
                    time: 0,
                    dwExtraInfo: KEYTAO_SYNTHETIC_INPUT_TAG,
                },
            },
        });
    }
    for unit in units {
        inputs.push(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VIRTUAL_KEY(0),
                    wScan: unit,
                    dwFlags: KEYEVENTF_UNICODE,
                    time: 0,
                    dwExtraInfo: KEYTAO_SYNTHETIC_INPUT_TAG,
                },
            },
        });
        inputs.push(INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: VIRTUAL_KEY(0),
                    wScan: unit,
                    dwFlags: KEYEVENTF_UNICODE | KEYEVENTF_KEYUP,
                    time: 0,
                    dwExtraInfo: KEYTAO_SYNTHETIC_INPUT_TAG,
                },
            },
        });
    }
    if inputs.is_empty() {
        return true;
    }
    let sent = unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) };
    sent as usize == inputs.len()
}

fn has_commit(state: &ImeState) -> bool {
    state
        .committed
        .as_deref()
        .map(|text| !text.is_empty())
        .unwrap_or(false)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum CompositionTarget {
    None,
    Preedit,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct CompositionPlan {
    pub commit: bool,
    pub target: CompositionTarget,
}

fn composition_text(state: &ImeState, hide_candidate_panel: bool) -> (&str, usize) {
    if hide_candidate_panel {
        let text = if state.commit_preview.is_empty() {
            &state.preedit
        } else {
            &state.commit_preview
        };
        (text, text.chars().count())
    } else {
        (&state.preedit, state.cursor)
    }
}

fn plan_composition(
    state: &ImeState,
    embedded: bool,
    hide_candidate_panel: bool,
) -> CompositionPlan {
    let target = if embedded {
        if composition_text(state, hide_candidate_panel && !state.is_package_switcher())
            .0
            .is_empty()
        {
            CompositionTarget::None
        } else {
            CompositionTarget::Preedit
        }
    } else {
        CompositionTarget::None
    };
    CompositionPlan {
        commit: has_commit(state),
        target,
    }
}

fn should_hold_panel_anchor(
    target: CompositionTarget,
    state: &ImeState,
    has_caret: bool,
) -> bool {
    target == CompositionTarget::None
        && has_visible_panel_state(state)
        && (state.is_package_switcher() || !has_caret)
}

fn visible_state_changed(before: &ImeState, after: &ImeState) -> bool {
    before.preedit != after.preedit
        || before.highlighted_candidate_index != after.highlighted_candidate_index
        || before.page != after.page
        || before.candidates.len() != after.candidates.len()
        || before
            .candidates
            .iter()
            .zip(after.candidates.iter())
            .any(|(before, after)| before.text != after.text)
}

fn should_apply_processed_state(consumed: bool, before: &ImeState, after: &ImeState) -> bool {
    consumed || before.ascii_mode != after.ascii_mode
}

/// Whether `OnKeyDown` should report the key as eaten.
///
/// `OnTestKeyDown` deliberately claims more than librime will take (every
/// printable key has to be offered to the punctuator). Declined printable keys
/// declined by Rime are completed by `complete_unhandled_key` before this check;
/// other declined keys are handed back to the host. Anything librime actually did
/// — accepting the key, committing text, or changing the composition — is
/// eaten so the host never sees it twice.
fn should_consume_processed_state(accepted: bool, before: &ImeState, after: &ImeState) -> bool {
    if !accepted
        && !has_commit(after)
        && before.has_visible_prediction()
        && !has_visible_state(after)
    {
        return false;
    }
    accepted || has_commit(after) || visible_state_changed(before, after)
}

/// Complete a printable key that Rime left to the application.
/// IMM32/CUAS hosts (including Flutter) may already have replaced the physical
/// key with VK_PROCESSKEY after OnTestKeyDown claimed it. Returning false from
/// OnKeyDown then loses the character. Use the normal TSF commit path instead,
/// but only after Rime has had the chance to handle schema bindings, digit
/// codes and full-width punctuation itself. ExpressEditor can commit the old
/// composition and still reject the triggering character; append that character
/// to the commit so neither half of the input disappears.
fn complete_unhandled_key(keysym: u32, mods: u32, result: &mut KeyProcessResult) {
    if result.accepted
        || has_visible_state(&result.state)
        || mods & !(keytao_core::RIME_MOD_SHIFT | keytao_core::RIME_MOD_LOCK) != 0
    {
        return;
    }
    if let Some(ch) = key_policy::char_for_keysym(keysym) {
        result
            .state
            .committed
            .get_or_insert_with(String::new)
            .push(ch);
    }
}

fn process_key_result(
    shared_state: &SharedState,
    keysym: u32,
    mods: u32,
) -> Option<KeyProcessResult> {
    runtime_session(shared_state)?.process_key(keysym, mods)
}

fn process_deferred_key(
    state: &SharedState,
    key: DeferredKey,
    before: &ImeState,
) -> Option<KeyProcessResult> {
    if key.modifier_tap {
        return runtime_session(state)?
            .process_keys(&[(key.keysym, 0), (key.keysym, RIME_RELEASE_MASK)]);
    }
    if key.enter {
        return runtime_session(state)?.process_enter();
    }
    let panel_layout = with_current_theme(|theme| {
        if theme.ui.hide_candidate_panel && !before.is_package_switcher() {
            key_policy::CandidatePanelLayout::Hidden
        } else {
            match theme.panel.orientation {
                keytao_theme::PanelOrientation::Horizontal => {
                    key_policy::CandidatePanelLayout::Horizontal
                }
                keytao_theme::PanelOrientation::Vertical => {
                    key_policy::CandidatePanelLayout::Vertical
                }
            }
        }
    });
    let keysym = key_policy::candidate_arrow_key(key.keysym, key.mods, before, panel_layout);
    process_key_result(state, keysym, key.mods)
}

fn defer_key(
    state: &SharedState,
    context: &ITfContext,
    key: DeferredKey,
    already_written: bool,
) -> bool {
    let consumed = {
        let mut st = state.borrow_mut();
        if st
            .deferred_context
            .as_ref()
            .is_some_and(|old| old.as_raw() != context.as_raw())
        {
            st.deferred_keys.reset();
        }
        let consumed = st
            .deferred_keys
            .defer_failed(key, already_written, Instant::now());
        if !already_written {
            st.deferred_context = consumed.then(|| context.clone());
        }
        consumed
    };
    if consumed && !already_written {
        let weak = Rc::downgrade(state);
        crate::state::with_detached_windows(state, false, |window, _| {
            window.arm_deferred_keys(&weak);
        });
    }
    consumed
}

fn may_process_context_key(st: &TsfState, context: &ITfContext) -> bool {
    may_process_key(
        st.pending_ime_apply.is_some(),
        st.pending_composition_ends
            .iter()
            .filter(|pending| !pending.exhausted)
            .map(|pending| pending.context.as_raw() as usize),
        context.as_raw() as usize,
    )
}

fn deferred_input_pending(state: &SharedState, context: Option<&ITfContext>) -> bool {
    let st = state.borrow();
    st.deferred_keys.front().is_some()
        || st.deferred_replaying
        || st.pending_commit_retry.is_some()
        || context.is_some_and(|context| !may_process_context_key(&st, context))
}

pub(crate) fn flush_deferred_keys(state: &SharedState) {
    flush_pending_ime_ui(state);
    let (context, generation) = {
        let Ok(mut st) = state.try_borrow_mut() else {
            return;
        };
        st.deferred_keys.expire(Instant::now());
        if st.deferred_keys.front().is_none() {
            st.deferred_context = None;
            return;
        }
        let Some(context) = st.deferred_context.clone() else {
            return;
        };
        if st.deferred_replaying
            || st.ime_write_session_active
            || st.caret_probe_session_in_progress
            || st.pending_commit_retry.is_some()
            || !may_process_context_key(&st, &context)
        {
            return;
        }
        st.deferred_replaying = true;
        (context, st.input_generation)
    };
    let _ = (|| -> Result<()> {
        if input_is_blocked(state, Some(&context)) {
            reset_input_for_focus_change(state);
            return Ok(());
        }
        let Some(client_id) = prepare_engine_for_key(&context, state, KeyEventSource::DeferredKey)?
        else {
            return Ok(());
        };
        loop {
            let key = {
                let mut st = state.borrow_mut();
                if st.input_generation != generation
                    || !may_process_context_key(&st, &context)
                    || st
                        .deferred_context
                        .as_ref()
                        .is_none_or(|bound| bound.as_raw() != context.as_raw())
                {
                    break;
                }
                st.deferred_keys.expire(Instant::now());
                let Some(key) = st.deferred_keys.front() else {
                    break;
                };
                key
            };
            let before = cached_ime_state(state).unwrap_or_else(ImeState::empty);
            let result = process_deferred_key(state, key, &before);
            if state.borrow().input_generation != generation {
                break;
            }
            let Some(mut result) = result else {
                if runtime_session(state).is_some_and(|session| session.consume_failed_key()) {
                    state.borrow_mut().deferred_keys.pop();
                    continue;
                }
                start_reload_if_needed(state);
                break;
            };
            state.borrow_mut().deferred_keys.pop();
            let ai_action = result.state.ai_action;
            if ai_action.is_some()
                || (result.accepted
                    && key.is_repeat
                    && key_policy::is_configured_ai_shortcut(key.keysym, key.mods, &result.state))
            {
                if !key.is_repeat {
                    if let Some(action) = ai_action {
                        let _ = crate::app_actions::launch_action(action.into());
                    }
                }
                continue;
            }
            let voice_toggle = result.state.voice_toggle;
            let voice_supported = state.borrow().supports_voice();
            if !voice_supported && voice_toggle && !key.is_repeat {
                if crate::state::inspect_voice_fresh_block(state, &context)
                    != crate::state::FreshBlockStatus::Password
                {
                    let reason = crate::state::voice_client_refusal_reason();
                    crate::voice_win::refuse_voice_start(state, &context, reason);
                }
            }
            if voice_supported
                && (voice_toggle
                    || (result.accepted
                        && key.is_repeat
                        && key_policy::is_configured_voice_shortcut(
                            key.keysym,
                            key.mods,
                            &result.state,
                        )))
            {
                let mut clean_state = result.state;
                clean_state.voice_toggle = false;
                if has_commit(&clean_state) || !before.preedit.is_empty() {
                    apply_ime_state(&context, client_id, state, clean_state, false, true, None)?;
                    if state.borrow().input_generation != generation {
                        break;
                    }
                } else if state.borrow_mut().store_ime_state(clean_state) {
                    crate::state::sync_preserved_keys(state);
                }
                if !key.is_repeat && voice_toggle {
                    crate::voice_win::toggle_voice(state, &context);
                }
                continue;
            }
            if key.modifier_tap {
                if !modifier_tap_should_apply(
                    result.accepted,
                    before.ascii_mode,
                    result.state.ascii_mode,
                ) {
                    continue;
                }
            } else {
                complete_unhandled_key(key.keysym, key.mods, &mut result);
                state.borrow_mut().prediction_selection_explicit =
                    next_prediction_selection_explicit(
                        &before,
                        &result.state,
                        result.accepted,
                        key.keysym,
                        key.mods,
                    );
            }
            // Timer replay runs outside TSF key callbacks, where synchronous writes may be rejected.
            apply_ime_state(&context, client_id, state, result.state, true, true, None)?;
            if state.borrow().input_generation != generation {
                break;
            }
        }
        Ok(())
    })();
    let mut st = state.borrow_mut();
    st.deferred_replaying = false;
    if st.deferred_keys.front().is_none() {
        st.deferred_context = None;
    }
}

/// What a click on the candidate panel maps to.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum PanelClick {
    Candidate(usize),
    PreviousPage,
    NextPage,
}

/// Apply a candidate-panel click. Runs from the popup's `wnd_proc`, i.e. on the
/// same STA thread as the key callbacks but outside any TSF callback.
pub(crate) fn handle_panel_click(shared_state: &SharedState, click: PanelClick) {
    let (context, client_id) = {
        let st = shared_state.borrow();
        (
            st.panel_context.clone().or_else(|| st.key_context.clone()),
            st.client_id,
        )
    };
    let Some(context) = context else {
        return;
    };
    if client_id == 0 || input_is_blocked(shared_state, Some(&context)) {
        return;
    }
    if deferred_input_pending(shared_state, Some(&context)) {
        return;
    }
    let Some(session) = runtime_session(shared_state) else {
        return;
    };
    let ime_state = match click {
        PanelClick::Candidate(index) => session.select_candidate_on_page(index),
        PanelClick::PreviousPage => session.change_page(true),
        PanelClick::NextPage => session.change_page(false),
    };
    if let Some(ime_state) = ime_state {
        let _ = apply_ime_state(
            &context,
            client_id,
            shared_state,
            ime_state,
            false,
            true,
            None,
        );
    }
}

pub(crate) fn handle_forget_habit_click(shared_state: &SharedState, word: &str) {
    let (context, client_id) = {
        let st = shared_state.borrow();
        (
            st.panel_context.clone().or_else(|| st.key_context.clone()),
            st.client_id,
        )
    };
    let Some(context) = context else {
        return;
    };
    if client_id == 0 || input_is_blocked(shared_state, Some(&context)) {
        return;
    }
    let Some(session) = runtime_session(shared_state) else {
        return;
    };
    if let Some(ime_state) = session.forget_habit_suggestion(word) {
        let _ = apply_ime_state(
            &context,
            client_id,
            shared_state,
            ime_state,
            false,
            true,
            None,
        );
    }
}

fn prepare_engine_for_key(
    context: &ITfContext,
    shared_state: &SharedState,
    callback: KeyEventSource,
) -> Result<Option<u32>> {
    {
        let st = shared_state.borrow();
        if st.ime_write_session_active || !may_process_context_key(&st, context) {
            return Ok(None);
        }
    }
    poll_engine_builds(shared_state);
    let (engine_ready, engine_building, engine_error) = {
        let st = shared_state.borrow();
        (
            st.engine_ready(),
            st.engine_building,
            st.engine_error.clone(),
        )
    };
    if !engine_ready {
        start_engine_warmup(shared_state);
        append_key_diagnostic!(
            "{callback:?} engine not ready building={engine_building} error={engine_error:?}"
        );
        return Ok(None);
    }

    let reset_acknowledged = apply_pending_session_reset(shared_state);
    // The context policy is decided on focus changes, but the engine is built
    // in the background and may only have arrived since.
    sync_input_policy(shared_state);

    let reload_started = start_reload_if_needed(shared_state);
    let (client_id, reload_in_progress, should_clear_reload) = {
        let mut st = shared_state.borrow_mut();
        (
            st.client_id,
            st.reload_in_progress,
            st.take_reload_clear_pending(),
        )
    };

    if should_clear_reload {
        apply_ime_state(
            context,
            client_id,
            shared_state,
            ImeState::empty(),
            false,
            callback.async_dontcare(),
            None,
        )?;
    }

    if !reset_acknowledged || reload_started || reload_in_progress {
        return Ok(None);
    }

    Ok(Some(client_id))
}

// ── KeyEventSink + CompositionSink (one COM object, shared state) ─────────────

fn encode_ai_action(action: keytao_core::ai_shortcuts::AiShortcutAction) -> u8 {
    match action {
        keytao_core::ai_shortcuts::AiShortcutAction::Assistant => 0,
        keytao_core::ai_shortcuts::AiShortcutAction::LiveTranslate => 1,
        keytao_core::ai_shortcuts::AiShortcutAction::LivePolish => 2,
    }
}

fn decode_ai_action(code: u8) -> Option<keytao_core::ai_shortcuts::AiShortcutAction> {
    match code {
        0 => Some(keytao_core::ai_shortcuts::AiShortcutAction::Assistant),
        1 => Some(keytao_core::ai_shortcuts::AiShortcutAction::LiveTranslate),
        2 => Some(keytao_core::ai_shortcuts::AiShortcutAction::LivePolish),
        _ => None,
    }
}

#[implement(ITfKeyEventSink)]
pub(crate) struct KeyEventSink {
    pub(crate) state: WeakState,
    pub(crate) _dll_guard: DllActivityGuard,
    pub(crate) ai_tracker: RefCell<AiKeyTracker>,
}

impl KeyEventSink {
    pub(crate) fn new(state: WeakState, dll_guard: DllActivityGuard) -> Self {
        Self {
            state,
            _dll_guard: dll_guard,
            ai_tracker: RefCell::new(AiKeyTracker::default()),
        }
    }
}

impl KeyEventSink_Impl {
    fn finish_key_press_callback(
        &self,
        wparam: WPARAM,
        lparam: LPARAM,
        eaten: bool,
    ) -> Result<BOOL> {
        let is_synthetic =
            unsafe { GetMessageExtraInfo().0 as usize } == KEYTAO_SYNTHETIC_INPUT_TAG;
        let vk = (wparam.0 & 0xFFFF) as u16;
        let is_lone_modifier = is_lone_modifier_vk(vk, lparam.0);
        if eaten {
            if let Some(state) = upgrade_state(&self.state) {
                if let Ok(mut st) = state.try_borrow_mut() {
                    st.prediction_gate.on_key_eaten();
                }
            }
        } else if decide_key_passthrough_action(eaten, is_synthetic, is_lone_modifier)
            == PassedThroughKeyAction::EndCorrection
        {
            if let Some(state) = upgrade_state(&self.state) {
                let mods = current_mod_mask();
                let keysym = vk_to_keysym(vk, lparam.0, mods).unwrap_or(0);
                let mask = rime_mod_mask_for_vk(vk, mods);
                handle_key_left_to_application(&state, vk, lparam.0, keysym, mask);
            }
        }
        Ok(BOOL::from(eaten))
    }

    fn test_key_down_inner(
        &self,
        pic: Option<&ITfContext>,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> Result<bool> {
        let Some(state) = upgrade_state(&self.state) else {
            return Ok(false);
        };
        if unsafe { GetMessageExtraInfo().0 as usize } == KEYTAO_SYNTHETIC_INPUT_TAG {
            return Ok(false);
        }
        let input_generation = state.borrow().input_generation;
        if input_engine_paused(&state) {
            self.ai_tracker.borrow_mut().clear(input_generation);
            return Ok(false);
        }
        let vk = (wparam.0 & 0xFFFF) as u16;
        let physical_key = PhysicalKey::from_raw(wparam.0, lparam.0);
        let mods = current_mod_mask();
        let is_ctrl_or_alt =
            (mods & (keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT)) != 0;
        let modifier = modifier_tap_keysym(vk, lparam.0);
        if modifier.is_none()
            && state
                .borrow_mut()
                .preserved_repeat
                .is_swallowed(input_generation, u32::from(vk))
        {
            keytao_core::rt_log!(
                Level::Verbose,
                "input",
                "chord_event",
                path = "test_key_down",
                mods = mods,
                matched = true,
            );
            return Ok(true);
        }
        state.borrow_mut().claimed_key = None;
        // Intervening application shortcuts may never reach OnKeyDown.
        let swallowed_repeat = if modifier.is_none() {
            state.borrow_mut().modifier_tap_press = None;
            self.ai_tracker
                .borrow_mut()
                .begin_test_key_down(input_generation, physical_key, lparam.0)
        } else {
            false
        };
        poll_pending_key_state(&state);
        if let Some(keysym) = modifier {
            record_modifier_press(&state, keysym, lparam.0, mods);
            return Ok(false);
        }
        let eaten = self.test_key_down_non_modifier(
            &state,
            pic,
            vk,
            physical_key,
            lparam,
            mods,
            swallowed_repeat,
        )?;
        if is_ctrl_or_alt {
            keytao_core::rt_log!(
                Level::Verbose,
                "input",
                "chord_event",
                path = "test_key_down",
                mods = mods,
                matched = eaten,
            );
        }
        Ok(eaten)
    }

    fn test_key_down_non_modifier(
        &self,
        state: &SharedState,
        pic: Option<&ITfContext>,
        vk: u16,
        physical_key: PhysicalKey,
        lparam: LPARAM,
        mods: u32,
        swallowed_repeat: bool,
    ) -> Result<bool> {
        let state = state.clone();
        let (
            composing,
            prediction_owned,
            schema_shortcut,
            ai_shortcut,
            voice_shortcut,
            voice_esc,
            voice_error,
        ) = {
            let st = state.borrow();
            let ime_state = st.ime_state.as_ref();
            let selection_explicit = st.prediction_selection_explicit;
            let shortcut_state = st.shortcut_state();
            let prediction_owned = ime_state.is_some_and(|ime| {
                crate::key_map::prediction_list_owns_vk(vk, mods, ime, selection_explicit)
            });
            let composing = ime_state
                .is_some_and(|ime| has_active_list_for_key(vk, mods, ime, selection_explicit))
                || deferred_input_pending(&state, pic);
            let voice_shortcut = st
                .supports_voice()
                .then(|| shortcut_state.and_then(|ime| voice_shortcut_key(vk, lparam.0, mods, ime)))
                .flatten();
            let plain_esc = crate::voice_state::is_plain_esc(
                vk,
                mods,
                windows::Win32::UI::Input::KeyboardAndMouse::VK_ESCAPE.0,
                keytao_core::RIME_MOD_SHIFT,
                keytao_core::RIME_MOD_CONTROL,
                keytao_core::RIME_MOD_ALT,
                keytao_core::RIME_MOD_SUPER,
            );
            (
                composing,
                prediction_owned,
                shortcut_state.and_then(|ime| schema_shortcut_key(vk, lparam.0, mods, ime)),
                shortcut_state.and_then(|ime| ai_shortcut_binding(vk, lparam.0, mods, ime)),
                voice_shortcut,
                plain_esc && st.voice.should_swallow_esc(composing, Instant::now()),
                st.voice.is_showing_error(),
            )
        };
        if voice_error && voice_shortcut.is_none() {
            crate::voice_win::cancel_voice(&state);
        }
        if voice_esc {
            state.borrow_mut().claimed_key = Some((vk, lparam.0));
            return Ok(true);
        }
        if !swallowed_repeat
            && !prediction_owned
            && schema_shortcut.is_none()
            && ai_shortcut.is_none()
            && voice_shortcut.is_none()
            && is_application_shortcut(vk, mods, composing)
        {
            return Ok(false);
        }
        prime_theme_resolver();
        poll_engine_builds(&state);
        let (composing, prediction_owned, schema_shortcut, ai_shortcut, voice_shortcut, chord_key) = {
            let st = state.borrow();
            let ime_state = st.ime_state.as_ref();
            let selection_explicit = st.prediction_selection_explicit;
            let shortcut_state = st.shortcut_state();
            (
                ime_state
                    .is_some_and(|ime| has_active_list_for_key(vk, mods, ime, selection_explicit))
                    || deferred_input_pending(&state, pic),
                ime_state.is_some_and(|ime| {
                    crate::key_map::prediction_list_owns_vk(vk, mods, ime, selection_explicit)
                }),
                shortcut_state.and_then(|ime| schema_shortcut_key(vk, lparam.0, mods, ime)),
                shortcut_state.and_then(|ime| ai_shortcut_binding(vk, lparam.0, mods, ime)),
                st.supports_voice()
                    .then(|| {
                        shortcut_state.and_then(|ime| voice_shortcut_key(vk, lparam.0, mods, ime))
                    })
                    .flatten(),
                ime_state
                    .is_some_and(|ime| chord_keysym_for_vk(vk, lparam.0, mods, ime).is_some()),
            )
        };
        if !swallowed_repeat
            && !prediction_owned
            && schema_shortcut.is_none()
            && ai_shortcut.is_none()
            && voice_shortcut.is_none()
            && !chord_key
            && !should_eat_key(vk, composing, mods)
        {
            return Ok(false);
        }
        if input_is_blocked(&state, pic) {
            // The host may have revoked the keyboard while a composition was up
            // and `OnKeyDown` will not run to clean it away.
            self.ai_tracker
                .borrow_mut()
                .clear(state.borrow().input_generation);
            clear_input_for_blocked_context(&state);
            return Ok(false);
        }
        if !crate::state::deployment_key_pressed(&state, pic) {
            return Ok(false);
        }
        let (
            engine_ready,
            reload_needed,
            ime_state,
            selection_explicit,
            schema_shortcut,
            ai_shortcut,
            voice_shortcut,
            chord_key,
            ascii_mode,
        ) = {
            let mut st = state.borrow_mut();
            let reload_needed = st.reload_needed_cached();
            let ime_state = st.ime_state.clone();
            let selection_explicit = st.prediction_selection_explicit;
            let shortcut_state = st.shortcut_state();
            (
                st.engine_ready(),
                reload_needed,
                ime_state.clone(),
                selection_explicit,
                shortcut_state.and_then(|ime| schema_shortcut_key(vk, lparam.0, mods, ime)),
                shortcut_state.and_then(|ime| ai_shortcut_binding(vk, lparam.0, mods, ime)),
                st.supports_voice()
                    .then(|| {
                        shortcut_state.and_then(|ime| voice_shortcut_key(vk, lparam.0, mods, ime))
                    })
                    .flatten(),
                ime_state
                    .as_ref()
                    .is_some_and(|ime| chord_keysym_for_vk(vk, lparam.0, mods, ime).is_some()),
                ime_state.as_ref().map_or(st.ascii_mode, |ime| ime.ascii_mode),
            )
        };
        let swallow_shortcut_repeat = crate::preserved_keys::should_swallow_shortcut_repeat(
            PhysicalKey::is_repeat(lparam.0),
            ai_shortcut.is_some(),
            voice_shortcut.is_some(),
        );
        let claimed_ai_action = if swallow_shortcut_repeat {
            None
        } else {
            ai_shortcut.and_then(|hit| hit.action).map(encode_ai_action)
        };
        if claimed_ai_action.is_some() || swallow_shortcut_repeat || swallowed_repeat {
            if !engine_ready {
                start_engine_warmup(&state);
            }
            if reload_needed {
                start_reload_if_needed(&state);
            }
            let generation = state.borrow().input_generation;
            state.borrow_mut().claimed_key = Some((vk, lparam.0));
            self.ai_tracker.borrow_mut().claim_ai_key(
                generation,
                ClaimedAiKey {
                    physical_key,
                    lparam: lparam.0,
                    action: claimed_ai_action,
                },
            );
            return Ok(true);
        }
        let deferred_pending = deferred_input_pending(&state, pic);
        let has_shortcut =
            schema_shortcut.is_some() || ai_shortcut.is_some() || voice_shortcut.is_some();
        let should_claim = should_claim_non_modifier_key(
            vk,
            mods,
            ime_state.as_ref(),
            selection_explicit,
            ascii_mode,
            deferred_pending,
            has_shortcut,
            chord_key,
        );
        if !should_claim {
            return Ok(false);
        }
        if !engine_ready || reload_needed {
            if !engine_ready {
                start_engine_warmup(&state);
            }
            if reload_needed {
                start_reload_if_needed(&state);
            }
            crate::state::refresh_deployment_hint(&state);
            let eat = !is_caps_lock_vk(vk)
                && state.borrow_mut().deferred_keys.can_queue(Instant::now());
            state.borrow_mut().claimed_key = eat.then_some((vk, lparam.0));
            return Ok(eat);
        }
        state.borrow_mut().claimed_key = Some((vk, lparam.0));
        append_key_diagnostic!(
            "OnTestKeyDown ready={engine_ready} reload={reload_needed} composing={} eat=true",
            ime_state
                .as_ref()
                .is_some_and(|ime| has_active_list_for_key(vk, mods, ime, selection_explicit))
                || deferred_pending,
        );
        Ok(true)
    }

    fn key_down_inner(
        &self,
        pic: Option<&ITfContext>,
        wparam: WPARAM,
        lparam: LPARAM,
        key_started: Option<Instant>,
    ) -> Result<bool> {
        let Some(state) = upgrade_state(&self.state) else {
            return Ok(false);
        };
        if unsafe { GetMessageExtraInfo().0 as usize } == KEYTAO_SYNTHETIC_INPUT_TAG {
            return Ok(false);
        }
        let gen = state.borrow().input_generation;
        if input_engine_paused(&state) {
            self.ai_tracker.borrow_mut().clear(gen);
            return Ok(false);
        }
        let vk = (wparam.0 & 0xFFFF) as u16;
        let physical_key = PhysicalKey::from_raw(wparam.0, lparam.0);
        let is_repeat = PhysicalKey::is_repeat(lparam.0);
        let mods = current_mod_mask();
        let modifier = modifier_tap_keysym(vk, lparam.0);
        if modifier.is_none()
            && state
                .borrow_mut()
                .preserved_repeat
                .is_swallowed(gen, u32::from(vk))
        {
            return Ok(true);
        }
        let claimed = state.borrow_mut().claimed_key.take() == Some((vk, lparam.0));
        let claimed_ai = if modifier.is_none() {
            state.borrow_mut().modifier_tap_press = None;
            self.ai_tracker
                .borrow_mut()
                .begin_key_down(gen, physical_key, lparam.0)
        } else {
            None
        };
        poll_pending_key_state(&state);
        if let Some(keysym) = modifier {
            record_modifier_press(&state, keysym, lparam.0, mods);
            return Ok(false);
        }
        // Some hosts call OnKeyDown without OnTestKeyDown. Apply the same
        // shortcut policy before context inspection, warmup, or Enter's
        // modifier-free process_enter path.
        let (
            composing,
            prediction_owned,
            schema_shortcut,
            ai_shortcut,
            voice_shortcut,
            voice_esc,
            voice_error,
        ) = {
            let st = state.borrow();
            let ime_state = st.ime_state.as_ref();
            let selection_explicit = st.prediction_selection_explicit;
            let shortcut_state = st.shortcut_state();
            let prediction_owned = ime_state.is_some_and(|ime| {
                crate::key_map::prediction_list_owns_vk(vk, mods, ime, selection_explicit)
            });
            let composing = ime_state
                .is_some_and(|ime| has_active_list_for_key(vk, mods, ime, selection_explicit))
                || deferred_input_pending(&state, pic);
            let voice_shortcut = st
                .supports_voice()
                .then(|| shortcut_state.and_then(|ime| voice_shortcut_key(vk, lparam.0, mods, ime)))
                .flatten();
            let plain_esc = crate::voice_state::is_plain_esc(
                vk,
                mods,
                windows::Win32::UI::Input::KeyboardAndMouse::VK_ESCAPE.0,
                keytao_core::RIME_MOD_SHIFT,
                keytao_core::RIME_MOD_CONTROL,
                keytao_core::RIME_MOD_ALT,
                keytao_core::RIME_MOD_SUPER,
            );
            (
                composing,
                prediction_owned,
                shortcut_state.and_then(|ime| schema_shortcut_key(vk, lparam.0, mods, ime)),
                shortcut_state.and_then(|ime| ai_shortcut_binding(vk, lparam.0, mods, ime)),
                voice_shortcut,
                plain_esc && st.voice.should_swallow_esc(composing, Instant::now()),
                st.voice.is_showing_error(),
            )
        };
        if voice_error && voice_shortcut.is_none() {
            crate::voice_win::cancel_voice(&state);
        }
        if voice_esc {
            let gen = state.borrow().input_generation;
            self.ai_tracker
                .borrow_mut()
                .record_swallowed(gen, physical_key);
            crate::voice_win::cancel_voice(&state);
            return Ok(true);
        }
        let shortcut_hit = schema_shortcut
            .or_else(|| ai_shortcut.map(|hit| (hit.keysym, hit.mods)))
            .or(voice_shortcut);
        if !claimed
            && !prediction_owned
            && claimed_ai.is_none()
            && shortcut_hit.is_none()
            && is_application_shortcut(vk, mods, composing)
        {
            return Ok(false);
        }
        poll_engine_builds(&state);
        let (schema_shortcut, ai_shortcut, voice_shortcut, ime_state, selection_explicit, ascii_mode, chord_key) = {
            let st = state.borrow();
            let ime_state = st.ime_state.clone();
            let selection_explicit = st.prediction_selection_explicit;
            let shortcut_state = st.shortcut_state();
            (
                shortcut_state.and_then(|ime| schema_shortcut_key(vk, lparam.0, mods, ime)),
                shortcut_state.and_then(|ime| ai_shortcut_binding(vk, lparam.0, mods, ime)),
                st.supports_voice()
                    .then(|| {
                        shortcut_state.and_then(|ime| voice_shortcut_key(vk, lparam.0, mods, ime))
                    })
                    .flatten(),
                ime_state.clone(),
                selection_explicit,
                ime_state.as_ref().map_or(st.ascii_mode, |ime| ime.ascii_mode),
                ime_state
                    .as_ref()
                    .is_some_and(|ime| chord_keysym_for_vk(vk, lparam.0, mods, ime).is_some()),
            )
        };
        let schema_shortcut = schema_shortcut
            .or_else(|| ai_shortcut.map(|hit| (hit.keysym, hit.mods)))
            .or(voice_shortcut);
        let deferred_pending = deferred_input_pending(&state, pic);
        if !claimed
            && claimed_ai.is_none()
            && !should_claim_non_modifier_key(
                vk,
                mods,
                ime_state.as_ref(),
                selection_explicit,
                ascii_mode,
                deferred_pending,
                schema_shortcut.is_some(),
                chord_key,
            )
        {
            return Ok(false);
        }
        let context = pic.ok_or(windows::core::Error::from(E_INVALIDARG))?.clone();

        if input_is_blocked(&state, Some(&context)) {
            self.ai_tracker
                .borrow_mut()
                .clear(state.borrow().input_generation);
            reset_input_for_focus_change(&state);
            return Ok(false);
        }
        if !crate::state::deployment_key_pressed(&state, Some(&context)) {
            return Ok(false);
        }

        // A key OnTestKeyDown already claimed for an AI action (or a repeat
        // of an already swallowed AI/voice key) never enters the engine or the
        // deferred queue: it launches the claimed action directly and leaves
        // composition untouched even if settings reloaded in between.
        if let Some(claimed) = claimed_ai {
            let gen = state.borrow().input_generation;
            if let Some(action_code) = self
                .ai_tracker
                .borrow_mut()
                .consume_claimed_key_down(gen, claimed, lparam.0)
            {
                if !is_repeat {
                    if let Some(action) = decode_ai_action(action_code) {
                        crate::state::mark_chord_handled(&state, gen, u32::from(vk));
                        let _ = crate::app_actions::launch_action(action.into());
                    }
                }
            }
            return Ok(true);
        }

        if crate::preserved_keys::should_swallow_shortcut_repeat(
            is_repeat,
            ai_shortcut.is_some(),
            voice_shortcut.is_some(),
        ) {
            let gen = state.borrow().input_generation;
            self.ai_tracker
                .borrow_mut()
                .record_swallowed(gen, physical_key);
            return Ok(true);
        }

        let Some((keysym, mods)) = schema_shortcut.or_else(|| {
            vk_to_keysym(vk, lparam.0, mods).map(|key| (key, rime_mod_mask_for_vk(vk, mods)))
        }) else {
            return Ok(false);
        };
        let dispatch_mods = if (ai_shortcut.is_some() || voice_shortcut.is_some()) && is_repeat {
            mods | keytao_core::RIME_REPEAT_MASK
        } else {
            mods
        };
        let key = DeferredKey {
            keysym,
            mods: dispatch_mods,
            enter: schema_shortcut.is_none() && is_enter_vk(vk),
            modifier_tap: false,
            is_repeat,
        };
        if deferred_input_pending(&state, Some(&context)) {
            let consumed = !is_caps_lock_vk(vk) && defer_key(&state, &context, key, false);
            if consumed && (ai_shortcut.is_some() || voice_shortcut.is_some()) {
                let gen = state.borrow().input_generation;
                self.ai_tracker.borrow_mut().record_swallowed(gen, physical_key);
            }
            flush_deferred_keys(&state);
            return Ok(consumed);
        }

        let prepared_engine = {
            let mut st = state.borrow_mut();
            st.modifier_tap_press = None;
            st.key_context = Some(context.clone());
            drop(st);
            prepare_engine_for_key(&context, &state, KeyEventSource::OnKeyDown)?
        };
        let client_id = match prepared_engine {
            Some(client_id) => client_id,
            None => {
                let consumed = !is_caps_lock_vk(vk) && defer_key(&state, &context, key, false);
                if consumed && (ai_shortcut.is_some() || voice_shortcut.is_some()) {
                    let gen = state.borrow().input_generation;
                    self.ai_tracker.borrow_mut().record_swallowed(gen, physical_key);
                }
                return Ok(consumed);
            }
        };

        let (before_state, selection_explicit) = {
            let st = state.borrow();
            (
                st.ime_state.clone().unwrap_or_else(ImeState::empty),
                st.prediction_selection_explicit,
            )
        };

        if !claimed
            && schema_shortcut.is_none()
            && should_bypass_empty_composition(vk, mods, &before_state, selection_explicit)
            && chord_keysym_for_vk(vk, lparam.0, mods, &before_state).is_none()
        {
            hide_candidate_window(&state);
            return Ok(false);
        }

        let mods = key.mods;
        // Enter has exactly one meaning across all platforms: hand XK_Return to
        // Rime and let core fall back to committing the raw input (D5).
        let result = process_deferred_key(&state, key, &before_state);
        let result = match result {
            Some(r) => r,
            None => {
                let already_written =
                    runtime_session(&state).is_some_and(|session| session.consume_failed_key());
                let consumed =
                    !is_caps_lock_vk(vk) && defer_key(&state, &context, key, already_written);
                if consumed && (ai_shortcut.is_some() || voice_shortcut.is_some()) {
                    let gen = state.borrow().input_generation;
                    self.ai_tracker.borrow_mut().record_swallowed(gen, physical_key);
                }
                append_key_diagnostic!("OnKeyDown result=false eat={consumed}");
                // Another text service in this host may be deploying a
                // new public snapshot. Core declines without waiting for
                // its reload lock; do not leave obsolete candidates up.
                hide_candidate_window(&state);
                crate::state::refresh_deployment_hint(&state);
                return Ok(consumed);
            }
        };
        let is_chord = schema_shortcut.is_some()
            || (mods & (keytao_core::RIME_MOD_CONTROL | keytao_core::RIME_MOD_ALT)) != 0;
        self.execute_engine_key_result(
            &context,
            client_id,
            &state,
            vk,
            Some(physical_key),
            is_repeat,
            is_chord,
            keysym,
            mods,
            &before_state,
            result,
            key_started,
        )
    }

    /// Single execution path shared by `OnKeyDown` and `OnPreservedKey` after
    /// the engine has answered a key/chord.
    #[allow(clippy::too_many_arguments)]
    fn execute_engine_key_result(
        &self,
        context: &ITfContext,
        client_id: u32,
        state: &SharedState,
        vk: u16,
        physical_key: Option<PhysicalKey>,
        is_repeat: bool,
        is_chord: bool,
        keysym: u32,
        mods: u32,
        before_state: &ImeState,
        mut result: KeyProcessResult,
        key_started: Option<Instant>,
    ) -> Result<bool> {
        state.borrow_mut().deferred_keys.reset();
        state.borrow_mut().deployment_loaded_cached();
        let ai_action = result.state.ai_action;
        let ai_hit = ai_action.is_some()
            || (result.accepted
                && is_repeat
                && key_policy::is_configured_ai_shortcut(keysym, mods, &result.state));
        if ai_hit {
            if state.borrow().voice.is_showing_error() {
                crate::voice_win::cancel_voice(state);
            }
            let gen = state.borrow().input_generation;
            if let Some(pk) = physical_key {
                self.ai_tracker.borrow_mut().record_swallowed(gen, pk);
            }
            crate::state::mark_chord_handled(state, gen, u32::from(vk));
            if !is_repeat {
                if let Some(action) = ai_action {
                    let _ = crate::app_actions::launch_action(action.into());
                }
            }
            return Ok(true);
        }
        let voice_toggle = result.state.voice_toggle;
        let voice_hit = voice_toggle
            || (result.accepted
                && is_repeat
                && key_policy::is_configured_voice_shortcut(keysym, mods, &result.state));
        if voice_hit {
            match crate::state::inspect_voice_fresh_block(state, context) {
                crate::state::FreshBlockStatus::Password => return Ok(false),
                crate::state::FreshBlockStatus::BlockedField => {
                    if !is_repeat && voice_toggle {
                        keytao_core::rt_log!(
                            Level::Info,
                            "input",
                            "voice_start_refused",
                            reason = "blocked_field"
                        );
                        crate::state::sync_preserved_keys(state);
                    }
                    return Ok(false);
                }
                crate::state::FreshBlockStatus::Allowed => {}
            }
            if !state.borrow().supports_voice() {
                if !is_repeat && voice_toggle {
                    let reason = crate::state::voice_client_refusal_reason();
                    crate::voice_win::refuse_voice_start(state, context, reason);
                    crate::state::sync_preserved_keys(state);
                }
                return Ok(false);
            }
            let gen = state.borrow().input_generation;
            if let Some(pk) = physical_key {
                self.ai_tracker.borrow_mut().record_swallowed(gen, pk);
            }
            crate::state::mark_chord_handled(state, gen, u32::from(vk));
            let mut clean_state = result.state;
            clean_state.voice_toggle = false;
            if has_commit(&clean_state) || !before_state.preedit.is_empty() {
                let _ = apply_ime_state(
                    context,
                    client_id,
                    state,
                    clean_state,
                    false,
                    false,
                    key_started,
                );
            } else if state.borrow_mut().store_ime_state(clean_state) {
                crate::state::sync_preserved_keys(state);
            }
            if !is_repeat && voice_toggle {
                crate::voice_win::toggle_voice(state, context);
            }
            return Ok(true);
        }
        if state.borrow().voice.is_showing_error() {
            crate::voice_win::cancel_voice(state);
        }
        complete_unhandled_key(keysym, mods, &mut result);
        let ime_state = result.state;

        let processed = should_consume_processed_state(result.accepted, before_state, &ime_state);
        // Apply Caps Lock's commit/mode change while preserving its native toggle.
        let consumed = processed && !is_caps_lock_vk(vk);
        append_key_diagnostic!(
            "OnKeyDown accepted={} consumed={} preedit_len={} candidates={} commit={}",
            result.accepted,
            consumed,
            ime_state.preedit.chars().count(),
            ime_state.candidates.len(),
            has_commit(&ime_state),
        );

        if !should_apply_processed_state(processed, before_state, &ime_state) {
            if state.borrow_mut().remember_shortcuts(&ime_state) {
                crate::state::sync_preserved_keys(state);
            }
            return Ok(false);
        }

        state.borrow_mut().prediction_selection_explicit = next_prediction_selection_explicit(
            before_state,
            &ime_state,
            result.accepted,
            keysym,
            mods,
        );

        if consumed && is_chord {
            let gen = state.borrow().input_generation;
            crate::state::mark_chord_handled(state, gen, u32::from(vk));
        }

        if apply_ime_state(
            context,
            client_id,
            state,
            ime_state,
            true,
            false,
            key_started,
        )
        .is_err()
        {
            return Ok(consumed);
        }

        Ok(consumed)
    }
}

impl ITfKeyEventSink_Impl for KeyEventSink_Impl {
    fn OnSetFocus(&self, foreground: BOOL) -> Result<()> {
        guard(|| {
            let Some(state) = upgrade_state(&self.state) else {
                self.ai_tracker.borrow_mut().clear(0);
                return Ok(());
            };
            let gen = state.borrow().input_generation;
            self.ai_tracker.borrow_mut().clear(gen);
            if !foreground.as_bool() {
                clear_host_ascii_override(&state);
            }
            reset_input_for_focus_change(&state);
            refresh_input_context(&state, None);
            refresh_engine_for_focus(&state);
            Ok(())
        })
    }

    fn OnTestKeyDown(
        &self,
        pic: Option<&ITfContext>,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> Result<BOOL> {
        guard(|| {
            let eaten = self.test_key_down_inner(pic, wparam, lparam).unwrap_or(false);
            self.finish_key_press_callback(wparam, lparam, eaten)
        })
        .or(Ok(BOOL::from(false)))
    }

    fn OnTestKeyUp(
        &self,
        pic: Option<&ITfContext>,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> Result<BOOL> {
        guard(|| {
            let Some(state) = upgrade_state(&self.state) else {
                return Ok(BOOL::from(false));
            };
            let gen = state.borrow().input_generation;
            if input_engine_paused(&state) {
                self.ai_tracker.borrow_mut().clear(gen);
                return Ok(BOOL::from(false));
            }
            let vk = (wparam.0 & 0xFFFF) as u16;
            crate::state::clear_chord_repeat_on_key_up(&state, vk);
            let physical_key = PhysicalKey::from_raw(wparam.0, lparam.0);
            if self
                .ai_tracker
                .borrow_mut()
                .has_swallowed_release(gen, physical_key)
            {
                return Ok(BOOL::from(true));
            }
            let modifier = modifier_tap_keysym(vk, lparam.0);
            if let Some(keysym) = modifier {
                if !modifier_tap_pending(&state.borrow(), keysym, current_mod_mask()) {
                    state.borrow_mut().modifier_tap_press = None;
                    return Ok(BOOL::from(false));
                }
            } else if !state.borrow().ime_state.as_ref().is_some_and(|st| {
                st.chord_composer
                    && chord_keysym_for_vk(vk, lparam.0, current_mod_mask(), st).is_some()
            }) {
                return Ok(BOOL::from(false));
            }
            poll_engine_builds(&state);
            let is_modifier_tap = modifier.is_some();
            if input_is_blocked(&state, pic) {
                append_key_diagnostic!("OnTestKeyUp modifier_tap={is_modifier_tap} blocked=true eat=false");
                return Ok(BOOL::from(false));
            }
            let input_generation = state.borrow().input_generation;
            crate::state::refresh_deployment_hint(&state);
            if state.borrow().input_generation != input_generation {
                return Ok(BOOL::from(false));
            }
            let (should_eat, should_retry, should_reload) = {
                let mut st = state.borrow_mut();
                let reload_needed = st.reload_needed_cached();
                (
                    modifier.is_none_or(|keysym| modifier_tap_pending(&st, keysym, current_mod_mask()))
                        && st.engine_ready()
                        && !reload_needed,
                    !st.engine_ready(),
                    reload_needed,
                )
            };
            if should_retry {
                start_engine_warmup(&state);
            }
            if should_reload {
                start_reload_if_needed(&state);
            }
            append_key_diagnostic!(
                "OnTestKeyUp modifier_tap={is_modifier_tap} pending={} ready={} reload={} eat={should_eat}",
                state.borrow().modifier_tap_press.is_some(),
                !should_retry,
                should_reload,
            );
            Ok(BOOL::from(should_eat))
        })
        .or(Ok(BOOL::from(false)))
    }

    fn OnKeyDown(&self, pic: Option<&ITfContext>, wparam: WPARAM, lparam: LPARAM) -> Result<BOOL> {
        let key_started = runtime_log::enabled(Level::Info).then(Instant::now);
        guard(|| {
            let eaten = self
                .key_down_inner(pic, wparam, lparam, key_started)
                .unwrap_or(false);
            self.finish_key_press_callback(wparam, lparam, eaten)
        })
        .or(Ok(BOOL::from(false)))
    }

    fn OnKeyUp(&self, pic: Option<&ITfContext>, wparam: WPARAM, lparam: LPARAM) -> Result<BOOL> {
        guard(|| {
            let Some(state) = upgrade_state(&self.state) else {
                return Ok(BOOL::from(false));
            };
            let gen = state.borrow().input_generation;
            if input_engine_paused(&state) {
                self.ai_tracker.borrow_mut().clear(gen);
                return Ok(BOOL::from(false));
            }
            let vk = (wparam.0 & 0xFFFF) as u16;
            crate::state::clear_chord_repeat_on_key_up(&state, vk);
            let physical_key = PhysicalKey::from_raw(wparam.0, lparam.0);
            if self
                .ai_tracker
                .borrow_mut()
                .take_swallowed_release(gen, physical_key)
            {
                return Ok(BOOL::from(true));
            }
            let modifier = modifier_tap_keysym(vk, lparam.0);
            let is_modifier_tap = modifier.is_some();
            let (keysym, mods) = if let Some(keysym) = modifier {
                if !modifier_tap_pending(&state.borrow(), keysym, current_mod_mask()) {
                    state.borrow_mut().modifier_tap_press = None;
                    return Ok(BOOL::from(false));
                }
                (keysym, 0)
            } else {
                let st = state.borrow();
                let Some(before_state) = st
                    .ime_state
                    .as_ref()
                    .filter(|ime| ime.chord_composer && !ime.ascii_mode)
                else {
                    return Ok(BOOL::from(false));
                };
                let mods = current_mod_mask();
                let Some(keysym) = chord_keysym_for_vk(vk, lparam.0, mods, before_state) else {
                    return Ok(BOOL::from(false));
                };
                (keysym, mods)
            };
            let context = pic.ok_or(windows::core::Error::from(E_INVALIDARG))?.clone();
            if input_is_blocked(&state, Some(&context)) {
                return Ok(BOOL::from(false));
            }
            let input_generation = state.borrow().input_generation;
            crate::state::refresh_deployment_hint(&state);
            if state.borrow().input_generation != input_generation {
                return Ok(BOOL::from(false));
            }
            if is_modifier_tap
                && !state
                    .borrow_mut()
                    .modifier_tap_press
                    .take()
                    .is_some_and(|(key, _)| key == keysym)
            {
                return Ok(BOOL::from(false));
            }
            let key = DeferredKey {
                keysym,
                mods: if is_modifier_tap {
                    0
                } else {
                    mods | RIME_RELEASE_MASK
                },
                enter: false,
                modifier_tap: is_modifier_tap,
                is_repeat: false,
            };
            if deferred_input_pending(&state, Some(&context)) {
                state.borrow_mut().modifier_tap_press = None;
                let consumed = defer_key(&state, &context, key, false);
                flush_deferred_keys(&state);
                return Ok(BOOL::from(consumed));
            }
            let prepared_engine = {
                let mut st = state.borrow_mut();
                st.key_context = Some(context.clone());
                drop(st);
                prepare_engine_for_key(&context, &state, KeyEventSource::OnKeyUp)?
            };
            let client_id = match prepared_engine {
                Some(client_id) => client_id,
                None => return Ok(BOOL::from(defer_key(&state, &context, key, false))),
            };

            let before_state = cached_ime_state(&state).unwrap_or_else(ImeState::empty);
            if !is_modifier_tap
                && !key_policy::should_forward_chord_release(keysym, mods, &before_state)
            {
                return Ok(BOOL::from(false));
            }
            // ascii_composer only recognizes a release after seeing its press.
            // Both run here so test callbacks remain entirely outside librime.
            let result = process_deferred_key(&state, key, &before_state);
            let Some(result) = result else {
                let already_written =
                    runtime_session(&state).is_some_and(|session| session.consume_failed_key());
                let consumed = defer_key(&state, &context, key, already_written);
                append_key_diagnostic!("OnKeyUp modifier_tap={is_modifier_tap} result=false");
                hide_candidate_window(&state);
                crate::state::refresh_deployment_hint(&state);
                return Ok(BOOL::from(consumed));
            };
            state.borrow_mut().deployment_loaded_cached();
            append_key_diagnostic!(
                "OnKeyUp modifier_tap={is_modifier_tap} accepted={} ascii={}->{}",
                result.accepted,
                before_state.ascii_mode,
                result.state.ascii_mode,
            );
            let processed = if is_modifier_tap {
                modifier_tap_should_apply(
                    result.accepted,
                    before_state.ascii_mode,
                    result.state.ascii_mode,
                )
            } else {
                should_consume_processed_state(result.accepted, &before_state, &result.state)
            };
            let consumed = result.accepted || (is_modifier_tap && processed);
            if (if is_modifier_tap {
                processed
            } else {
                should_apply_processed_state(processed, &before_state, &result.state)
            }) && apply_ime_state(&context, client_id, &state, result.state, true, false, None)
                .is_err()
            {
                return Ok(BOOL::from(consumed));
            }
            Ok(BOOL::from(consumed))
        })
        .or(Ok(BOOL::from(false)))
    }

    fn OnPreservedKey(&self, pic: Option<&ITfContext>, rguid: *const GUID) -> Result<BOOL> {
        guard(|| {
            let Some(state) = upgrade_state(&self.state) else {
                return Ok(BOOL::from(false));
            };
            let eaten = self
                .on_preserved_key_inner(&state, pic, rguid)
                .unwrap_or(false);
            Ok(BOOL::from(eaten))
        })
        .or(Ok(BOOL::from(false)))
    }
}

impl KeyEventSink_Impl {
    fn on_preserved_key_inner(
        &self,
        state: &SharedState,
        pic: Option<&ITfContext>,
        rguid: *const GUID,
    ) -> Result<bool> {
        use crate::preserved_keys::{slot_from_guid_parts, TF_MOD_RALT};

        let slot_spec = if rguid.is_null() {
            None
        } else {
            let g = unsafe { *rguid };
            slot_from_guid_parts(g.data1, g.data2, g.data3, g.data4)
                .and_then(|slot| state.borrow().preserved_keys.get(slot).map(|spec| (slot, spec)))
        };

        let Some((slot, spec)) = slot_spec else {
            state.borrow_mut().modifier_tap_press = None;
            crate::voice_win::cancel_voice(state);
            keytao_core::rt_log!(
                Level::Verbose,
                "input",
                "chord_event",
                path = "preserved",
                mods = 0u32,
                matched = false,
            );
            return Ok(false);
        };

        let hkl = unsafe { GetKeyboardLayout(0) }.0 as isize;
        if state.borrow().preserved_keys_hkl != hkl {
            crate::state::sync_preserved_keys(state);
            if state.borrow().preserved_keys.get(slot) != Some(spec) {
                return Ok(false);
            }
        }
        // Re-check Right Alt against the active layout before carrying out the chord.
        if spec.tf_mods & TF_MOD_RALT != 0 && crate::key_map::current_layout_has_altgr() {
            crate::state::sync_preserved_keys(state);
            return Ok(false);
        }

        let eaten = self.dispatch_preserved_spec(state, pic, spec)?;
        keytao_core::rt_log!(
            Level::Verbose,
            "input",
            "chord_event",
            path = "preserved",
            mods = spec.tf_mods,
            matched = eaten,
        );
        Ok(eaten)
    }

    fn dispatch_preserved_spec(
        &self,
        state: &SharedState,
        pic: Option<&ITfContext>,
        spec: crate::preserved_keys::PreservedKeySpec,
    ) -> Result<bool> {
        let gen = state.borrow().input_generation;
        if input_engine_paused(state) {
            self.ai_tracker.borrow_mut().clear(gen);
            return Ok(false);
        }

        {
            let mut st = state.borrow_mut();
            st.modifier_tap_press = None;
            if st.preserved_repeat.is_swallowed(gen, spec.vk) {
                return Ok(true);
            }
        }

        poll_pending_key_state(state);

        let context = match pic {
            Some(ctx) => ctx.clone(),
            None => {
                let mgr = state.borrow().thread_mgr.clone();
                let Some(ctx) = mgr
                    .and_then(|m| unsafe { m.GetFocus() }.ok())
                    .and_then(|d| unsafe { d.GetTop() }.ok())
                else {
                    crate::state::sync_preserved_keys(state);
                    return Ok(false);
                };
                ctx
            }
        };

        if input_is_blocked(state, Some(&context)) {
            self.ai_tracker.borrow_mut().clear(gen);
            clear_input_for_blocked_context(state);
            crate::state::sync_preserved_keys(state);
            return Ok(false);
        }

        if !crate::state::deployment_key_pressed(state, Some(&context)) {
            return Ok(false);
        }

        let (engine_ready, reload_needed) = {
            let mut st = state.borrow_mut();
            (st.engine_ready(), st.reload_needed_cached())
        };
        if reload_needed {
            start_reload_if_needed(state);
            crate::state::sync_preserved_keys(state);
            return Ok(false);
        }
        if !engine_ready || deferred_input_pending(state, Some(&context)) {
            if !engine_ready {
                start_engine_warmup(state);
            }
            crate::state::sync_preserved_keys(state);
            return Ok(false);
        }

        let prepared_engine = {
            let mut st = state.borrow_mut();
            st.key_context = Some(context.clone());
            drop(st);
            prepare_engine_for_key(&context, state, KeyEventSource::OnKeyDown)?
        };
        let Some(client_id) = prepared_engine else {
            start_engine_warmup(state);
            crate::state::sync_preserved_keys(state);
            return Ok(false);
        };

        let key = DeferredKey {
            keysym: spec.keysym,
            mods: spec.rime_mods,
            enter: false,
            modifier_tap: false,
            is_repeat: false,
        };
        let before_state = cached_ime_state(state).unwrap_or_else(ImeState::empty);
        let Some(result) = process_deferred_key(state, key, &before_state) else {
            hide_candidate_window(state);
            crate::state::refresh_deployment_hint(state);
            start_reload_if_needed(state);
            crate::state::sync_preserved_keys(state);
            return Ok(false);
        };

        self.execute_engine_key_result(
            &context,
            client_id,
            state,
            spec.vk as u16,
            None,
            false,
            true,
            spec.keysym,
            spec.rime_mods,
            &before_state,
            result,
            None,
        )
    }
}

// ── ITfCompositionSink ────────────────────────────────────────────────────────

/// Separate COM object for ITfCompositionSink (passed to StartComposition).
/// TSF calls OnCompositionTerminated when the application externally ends
/// our composition (e.g. user clicks somewhere else).
#[implement(ITfCompositionSink)]
pub(crate) struct CompositionSink {
    pub(crate) state: WeakState,
    pub(crate) _dll_guard: DllActivityGuard,
}

impl ITfCompositionSink_Impl for CompositionSink_Impl {
    fn OnCompositionTerminated(
        &self,
        _ecwrite: u32,
        pcomposition: Option<&ITfComposition>,
    ) -> Result<()> {
        guard(|| {
            let Some(state) = upgrade_state(&self.state) else {
                return Ok(());
            };
            clear_input_after_composition_terminated(&state, pcomposition);
            Ok(())
        })
    }
}

// ── ITfTextLayoutSink ─────────────────────────────────────────────────────────

/// Tells us when a host that answered `TF_E_NOLAYOUT` has laid the text out,
/// and when the caret moved because the document scrolled or the window moved.
#[implement(ITfTextLayoutSink)]
struct TextLayoutSink {
    state: WeakState,
    _dll_guard: DllActivityGuard,
}

impl ITfTextLayoutSink_Impl for TextLayoutSink_Impl {
    fn OnLayoutChange(
        &self,
        pic: Option<&ITfContext>,
        lcode: TfLayoutCode,
        _pview: Option<&ITfContextView>,
    ) -> Result<()> {
        guard(|| {
            let Some(state) = upgrade_state(&self.state) else {
                return Ok(());
            };
            let Some(context) = pic else {
                return Ok(());
            };
            let schedule = {
                let mut st = state.borrow_mut();
                // A first GetTextExt can return TF_E_NOLAYOUT before a popup
                // has ever been shown. Its later layout event must recover it.
                let has_content = st.ime_state.as_ref().is_some_and(has_visible_panel_state)
                    && st
                        .panel_context
                        .as_ref()
                        .is_some_and(|active| active.as_raw() == context.as_raw());
                let schedule = should_schedule_layout_reposition(
                    has_content,
                    lcode,
                    st.layout_reposition_pending,
                );
                if schedule {
                    st.layout_reposition_pending = true;
                }
                schedule
            };
            if schedule {
                append_key_diagnostic!(
                    "layout change scheduled ctx=0x{:x}",
                    context.as_raw() as usize
                );
                crate::state::schedule_layout_reposition(&state);
            }
            Ok(())
        })
    }
}

#[cfg(test)]
#[path = "caret_tests.rs"]
mod caret_tests;

#[cfg(test)]
mod tests {
    use keytao_core::{Candidate, ImeState};
    use windows::Win32::Foundation::RECT;
    use windows::Win32::UI::TextServices::{TF_LC_CHANGE, TF_LC_CREATE, TF_LC_DESTROY};

    use super::{
        caret_is_inside_monitor, caret_probe_extent_is_usable, composition_text, plan_composition,
        should_apply_processed_state, should_arm_caret_reprobe, should_consume_processed_state,
        should_hold_panel_anchor, should_schedule_layout_reposition,
        system_caret_extent_is_usable, AdjacentChar, CaretSource, CompositionPlan,
        CompositionTarget, ImeWriteSessionGuard, VoiceEditSessionGuard,
    };

    fn empty_state() -> ImeState {
        ImeState::empty()
    }

    #[test]
    fn mode_change_applies_even_when_the_key_is_not_consumed() {
        let before = empty_state();
        let mut after = before.clone();
        after.is_last_page = false;
        after.ascii_mode = !before.ascii_mode;
        let consumed = should_consume_processed_state(false, &before, &after);
        assert!(!consumed);
        assert!(should_apply_processed_state(consumed, &before, &after));
        assert!(should_apply_processed_state(true, &before, &before));
        assert!(!should_apply_processed_state(false, &before, &before));
    }

    #[test]
    fn layout_changes_coalesce_while_candidates_are_waiting_for_layout() {
        assert!(should_schedule_layout_reposition(true, TF_LC_CHANGE, false));
        assert!(!should_schedule_layout_reposition(true, TF_LC_CHANGE, true));
        assert!(!should_schedule_layout_reposition(
            false,
            TF_LC_CHANGE,
            false
        ));
        for lcode in [TF_LC_CREATE, TF_LC_DESTROY] {
            assert!(!should_schedule_layout_reposition(true, lcode, false));
        }
    }

    #[test]
    fn ui_metadata_changes_do_not_consume_declined_keys() {
        let before = state_with_candidate("candidate");
        let changes: [fn(&mut ImeState); 7] = [
            |state| state.cursor += 1,
            |state| state.sel_start += 1,
            |state| state.sel_end += 1,
            |state| state.page_size += 1,
            |state| state.is_last_page = !state.is_last_page,
            |state| state.select_keys = Some("asdf".into()),
            |state| state.candidates[0].comment = Some("comment".into()),
        ];
        for change in changes {
            let mut after = before.clone();
            change(&mut after);
            assert!(!should_consume_processed_state(false, &before, &after));
        }
    }

    fn state_with_preedit(text: &str) -> ImeState {
        let mut state = ImeState::empty();
        state.preedit = text.to_string();
        state
    }

    fn state_with_candidate(text: &str) -> ImeState {
        let mut state = ImeState::empty();
        state.candidates.push(Candidate {
            text: text.to_string(),
            comment: None,
            ..Candidate::default()
        });
        state
    }

    fn state_with_commit(text: &str) -> ImeState {
        let mut state = ImeState::empty();
        state.committed = Some(text.to_string());
        state
    }

    fn state_with_commit_and_preedit(committed: &str, preedit: &str) -> ImeState {
        let mut state = state_with_commit(committed);
        state.preedit = preedit.to_string();
        state
    }

    #[test]
    fn write_session_guard_clears_flags_during_unwind() {
        let state = crate::state::new_shared_state();
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _guard = ImeWriteSessionGuard::enter(&state);
            let mut st = state.borrow_mut();
            st.composition_in_flight = Some(0x1234);
            st.composition_clear_pending = true;
            drop(st);
            panic!("deferred edit session panic");
        }));

        assert!(result.is_err());
        let st = state.borrow();
        assert!(!st.ime_write_session_active);
        assert_eq!(st.composition_in_flight, None);
        assert!(!st.composition_clear_pending);
    }

    #[test]
    fn nested_write_session_guard_preserves_the_outer_lock_state() {
        let state = crate::state::new_shared_state();
        let outer = ImeWriteSessionGuard::enter(&state);
        state.borrow_mut().composition_in_flight = Some(7);
        state.borrow_mut().composition_clear_pending = true;
        drop(ImeWriteSessionGuard::enter(&state));
        assert!(state.borrow().ime_write_session_active);
        assert_eq!(state.borrow().composition_in_flight, Some(7));
        assert!(state.borrow().composition_clear_pending);
        drop(outer);
        assert!(!state.borrow().ime_write_session_active);
    }

    #[test]
    fn voice_edit_session_guard_restores_flag_on_normal_nested_and_unwind_exit() {
        let state = crate::state::new_shared_state();
        {
            let outer = VoiceEditSessionGuard::enter(&state);
            assert!(state.borrow().voice_edit_session_active);

            // flush_pending_ime_ui must defer while voice_edit_session_active is set.
            state.borrow_mut().windows_dirty = false;
            crate::state::flush_pending_ime_ui(&state);
            assert!(state.borrow().windows_dirty);

            drop(VoiceEditSessionGuard::enter(&state));
            assert!(state.borrow().voice_edit_session_active);
            drop(outer);
        }
        assert!(!state.borrow().voice_edit_session_active);

        let panicked = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _guard = VoiceEditSessionGuard::enter(&state);
            assert!(state.borrow().voice_edit_session_active);
            panic!("voice edit session panic");
        }));
        assert!(panicked.is_err());
        assert!(!state.borrow().voice_edit_session_active);
    }

    #[test]
    fn only_a_fresh_probe_suppresses_caret_reprobe() {
        assert!(!should_arm_caret_reprobe(Some(CaretSource::Probe)));
        assert!(should_arm_caret_reprobe(Some(CaretSource::Cache)));
        assert!(should_arm_caret_reprobe(Some(CaretSource::System)));
        assert!(should_arm_caret_reprobe(Some(CaretSource::Clipped)));
        assert!(should_arm_caret_reprobe(None));
    }

    #[test]
    fn clipped_caret_extent_is_never_usable() {
        let rect = RECT {
            left: 100,
            top: 200,
            right: 100,
            bottom: 220,
        };
        assert!(caret_probe_extent_is_usable(&rect, false));
        assert!(!caret_probe_extent_is_usable(&rect, true));
    }

    #[test]
    fn system_caret_rejects_degenerate_and_client_origin_rects() {
        assert!(system_caret_extent_is_usable(&RECT {
            left: 0,
            top: 10,
            right: 2,
            bottom: 30,
        }));
        assert!(!system_caret_extent_is_usable(&RECT {
            left: 10,
            top: 20,
            right: 10,
            bottom: 20,
        }));
        assert!(!system_caret_extent_is_usable(&RECT {
            left: 0,
            top: 0,
            right: 2,
            bottom: 20,
        }));
    }

    #[test]
    fn adjacent_character_edge_selects_the_caret_x() {
        let rect = RECT {
            left: 120,
            top: 200,
            right: 140,
            bottom: 220,
        };
        assert_eq!(AdjacentChar::After.caret_position(&rect), (120, 220));
        assert_eq!(AdjacentChar::Before.caret_position(&rect), (140, 220));
    }

    #[test]
    fn caret_monitor_sanity_rejects_other_monitor_coordinates() {
        let monitor = RECT {
            left: -1920,
            top: 0,
            right: 0,
            bottom: 1080,
        };
        assert!(caret_is_inside_monitor(-100, 500, &monitor));
        assert!(caret_is_inside_monitor(-1920, 0, &monitor));
        assert!(caret_is_inside_monitor(0, 500, &monitor));
        assert!(caret_is_inside_monitor(-100, 1080, &monitor));
        assert!(!caret_is_inside_monitor(1, 500, &monitor));
        assert!(!caret_is_inside_monitor(-100, 1081, &monitor));
        assert!(!caret_is_inside_monitor(100, 500, &monitor));
    }

    #[test]
    fn hidden_composition_uses_commit_preview_with_a_trailing_caret() {
        let mut state = state_with_preedit("prefix f");
        state.cursor = 0;
        state.commit_preview = "converted这😀".into();
        assert_eq!(composition_text(&state, true), ("converted这😀", 11));
        assert_eq!(composition_text(&state, false), ("prefix f", 0));

        state.commit_preview.clear();
        assert_eq!(composition_text(&state, true), ("prefix f", 8));
    }

    #[test]
    fn embedded_preedit_goes_into_document() {
        assert_eq!(
            plan_composition(&state_with_preedit("ni"), true, false),
            CompositionPlan {
                commit: false,
                target: CompositionTarget::Preedit,
            }
        );
    }

    #[test]
    fn embedded_without_preedit_ends_composition() {
        assert_eq!(
            plan_composition(&empty_state(), true, false),
            CompositionPlan {
                commit: false,
                target: CompositionTarget::None,
            }
        );
    }

    #[test]
    fn panel_mode_never_creates_a_composition_for_preedit() {
        assert_eq!(
            plan_composition(&state_with_preedit("ni"), false, false),
            CompositionPlan {
                commit: false,
                target: CompositionTarget::None,
            }
        );
    }

    #[test]
    fn panel_mode_never_creates_a_composition_for_candidates_only() {
        assert_eq!(
            plan_composition(&state_with_candidate("你"), false, false),
            CompositionPlan {
                commit: false,
                target: CompositionTarget::None,
            }
        );
    }

    #[test]
    fn commit_only_ends_composition_in_both_modes() {
        let state = state_with_commit("，");
        let expected = CompositionPlan {
            commit: true,
            target: CompositionTarget::None,
        };

        assert_eq!(plan_composition(&state, true, false), expected);
        assert_eq!(plan_composition(&state, false, false), expected);
    }

    #[test]
    fn top_up_restarts_composition_in_both_modes() {
        let state = state_with_commit_and_preedit("缤", "c");

        assert_eq!(
            plan_composition(&state, true, false),
            CompositionPlan {
                commit: true,
                target: CompositionTarget::Preedit,
            }
        );
        assert_eq!(
            plan_composition(&state, false, false),
            CompositionPlan {
                commit: true,
                target: CompositionTarget::None,
            }
        );
    }

    #[test]
    fn embedded_plan_matches_legacy_behaviour() {
        for state in [
            empty_state(),
            state_with_candidate("你"),
            state_with_preedit("ni"),
            state_with_commit_and_preedit("你", "hao"),
        ] {
            let plan = plan_composition(&state, true, false);
            assert_eq!(
                plan.target,
                if state.preedit.is_empty() {
                    CompositionTarget::None
                } else {
                    CompositionTarget::Preedit
                }
            );
        }
    }

    #[test]
    fn package_switcher_holds_panel_anchor_even_with_embedded_mode_and_resolved_caret() {
        let mut switcher = state_with_candidate("键道6");
        switcher.schema_id = keytao_core::switcher_model::SCHEMA_ID.to_owned();
        let plan = plan_composition(&switcher, true, true);
        assert_eq!(plan.target, CompositionTarget::None);
        assert!(should_hold_panel_anchor(plan.target, &switcher, true));
        assert!(should_hold_panel_anchor(plan.target, &switcher, false));

        let inline = state_with_preedit("ni");
        let inline_plan = plan_composition(&inline, true, false);
        assert_eq!(inline_plan.target, CompositionTarget::Preedit);
        assert!(!should_hold_panel_anchor(inline_plan.target, &inline, false));
        assert!(!should_hold_panel_anchor(
            CompositionTarget::None,
            &empty_state(),
            false
        ));
    }

    #[test]
    fn minimal_inline_replacement_trims_shared_prefix() {
        assert_eq!(
            super::minimal_inline_replacement("我要去吃反", "我要去吃饭"),
            (4, "反", "饭")
        );
        assert_eq!(
            super::minimal_inline_replacement("我门明天去吃反", "我们明天去吃饭"),
            (1, "门明天去吃反", "们明天去吃饭")
        );
        assert_eq!(
            super::minimal_inline_replacement("hello", "hello!"),
            (5, "", "!")
        );
        assert_eq!(
            super::minimal_inline_replacement("格试", "格试"),
            (2, "", "")
        );
    }

    #[test]
    fn prediction_loading_shows_panel_and_anchor_without_marking_composing() {
        let mut loading = empty_state();
        loading.prediction_loading = true;
        assert!(!super::has_visible_state(&loading));
        assert!(super::has_visible_panel_state(&loading));
        assert!(should_hold_panel_anchor(
            CompositionTarget::None,
            &loading,
            false
        ));
        assert!(!should_hold_panel_anchor(
            CompositionTarget::None,
            &loading,
            true
        ));
    }

    #[test]
    fn consumes_when_rime_accepts_key() {
        assert!(should_consume_processed_state(
            true,
            &empty_state(),
            &empty_state()
        ));
    }

    #[test]
    fn consumes_when_candidates_become_visible_even_if_rime_passes() {
        assert!(should_consume_processed_state(
            false,
            &empty_state(),
            &state_with_candidate("candidate")
        ));
    }

    #[test]
    fn consumes_when_existing_composition_is_cleared() {
        assert!(should_consume_processed_state(
            false,
            &state_with_preedit("ni"),
            &empty_state()
        ));
    }

    #[test]
    fn consumes_when_commit_is_available_even_if_rime_passes() {
        assert!(should_consume_processed_state(
            false,
            &empty_state(),
            &state_with_commit("commit")
        ));
    }

    #[test]
    fn passes_plain_key_when_rime_passes_without_ime_state() {
        assert!(!should_consume_processed_state(
            false,
            &empty_state(),
            &empty_state()
        ));
    }

    #[test]
    fn passes_first_key_after_focus_reset_when_only_no_menu_metadata_changes() {
        let no_menu_state = ImeState {
            is_last_page: false,
            prediction: false,
            cloud_start: None,
            ..ImeState::empty()
        };
        assert!(!should_consume_processed_state(
            false,
            &ImeState::empty(),
            &no_menu_state
        ));
    }

    #[test]
    fn passes_shortcuts_rime_declined_while_composing() {
        // Any remaining schema key that leaves the composition untouched and
        // is declined must be released too. Application shortcuts bypass the
        // engine before reaching this decision.
        assert!(!should_consume_processed_state(
            false,
            &state_with_preedit("ni"),
            &state_with_preedit("ni")
        ));
    }

    #[test]
    fn uiless_embedded_resync_strips_commit_and_replacement_fields() {
        let state = ImeState {
            preedit: "ni".into(),
            cursor: 2,
            committed: Some("已上屏".into()),
            delete_before: 3,
            replace_original: Some("原文".into()),
            switch_hint: Some("中".into()),
            ..ImeState::empty()
        };
        let resync = super::uiless_embedded_resync_state(&state);
        assert_eq!(resync.preedit, "ni");
        assert_eq!(resync.cursor, 2);
        assert_eq!(resync.committed, None);
        assert_eq!(resync.delete_before, 0);
        assert_eq!(resync.replace_original, None);
        assert_eq!(resync.switch_hint, None);
    }

    #[test]
    fn prediction_list_key_decision_table_all_three_sources() {
        use keytao_core::{
            key_policy::{self, PredictionListKeyAction},
            KeyProcessResult, PredictionSource, RIME_MOD_ALT, RIME_MOD_CONTROL, RIME_MOD_LOCK,
            RIME_MOD_SHIFT, RIME_MOD_SUPER,
        };
        use windows::Win32::UI::Input::KeyboardAndMouse::{
            VK_0, VK_1, VK_2, VK_3, VK_4, VK_9, VK_A, VK_BACK, VK_C, VK_DECIMAL, VK_DELETE,
            VK_DOWN, VK_END, VK_ESCAPE, VK_HOME, VK_LEFT, VK_NEXT, VK_NUMPAD0, VK_NUMPAD1,
            VK_NUMPAD2, VK_NUMPAD3, VK_NUMPAD4, VK_NUMPAD9, VK_OEM_COMMA, VK_PRIOR, VK_RETURN,
            VK_RIGHT, VK_SPACE, VK_TAB, VK_UP,
        };

        // Full Windows OnTestKeyDown / OnKeyDown agreement table over all keys of the brief
        // × 3 sources (Ai, Mixed, Habit) × selection_explicit (false, true) × ascii_mode (false, true).
        for source in [
            PredictionSource::Ai,
            PredictionSource::Mixed,
            PredictionSource::Habit,
        ] {
            for selection_explicit in [false, true] {
                for ascii_mode in [false, true] {
                    let mut pred = empty_state();
                    pred.prediction = true;
                    pred.prediction_source = Some(source);
                    pred.cloud_focused = true;
                    pred.ascii_mode = ascii_mode;
                    pred.select_keys = Some("123".into());
                    for text in ["下午", "开会", "见"] {
                        pred.candidates.push(keytao_core::Candidate {
                            text: text.into(),
                            comment: None,
                            ..keytao_core::Candidate::default()
                        });
                    }
                    pred.page_size = 3;

                    let is_habit_or_mixed =
                        matches!(source, PredictionSource::Habit | PredictionSource::Mixed);

                    // (label, vk, lparam, mods, keysym, rime_accepts_if_sent, expected_eaten)
                    let cases: Vec<(&str, u16, isize, u32, u32, bool, bool)> = vec![
                        // Owned unconditionally (plain + CapsLock): Tab, 1..=3, Numpad 1..=3, arrows, Esc.
                        ("Tab", VK_TAB.0, 0, 0, key_policy::XK_TAB, false, true),
                        ("Tab+Caps", VK_TAB.0, 0, RIME_MOD_LOCK, key_policy::XK_TAB, false, true),
                        ("1", VK_1.0, 0, 0, b'1' as u32, false, true),
                        ("2", VK_2.0, 0, 0, b'2' as u32, false, true),
                        ("3", VK_3.0, 0, RIME_MOD_LOCK, b'3' as u32, false, true),
                        ("KP_1", VK_NUMPAD1.0, 0, 0, b'1' as u32, false, true),
                        ("KP_2", VK_NUMPAD2.0, 0, 0, b'2' as u32, false, true),
                        ("KP_3", VK_NUMPAD3.0, 0, RIME_MOD_LOCK, b'3' as u32, false, true),
                        ("Left", VK_LEFT.0, 0, 0, key_policy::XK_LEFT, false, true),
                        ("Up", VK_UP.0, 0, 0, key_policy::XK_UP, false, true),
                        ("Right", VK_RIGHT.0, 0, RIME_MOD_LOCK, key_policy::XK_RIGHT, false, true),
                        ("Down", VK_DOWN.0, 0, 0, key_policy::XK_DOWN, false, true),
                        ("Esc", VK_ESCAPE.0, 0, 0, key_policy::XK_ESCAPE, false, true),
                        // Space, Enter, Keypad Enter: owned ONLY when highlight was moved.
                        ("Space", VK_SPACE.0, 0, 0, key_policy::XK_SPACE, false, selection_explicit),
                        ("Space+Caps", VK_SPACE.0, 0, RIME_MOD_LOCK, key_policy::XK_SPACE, false, selection_explicit),
                        ("Enter", VK_RETURN.0, 0, 0, key_policy::XK_RETURN, false, selection_explicit),
                        ("Enter+Caps", VK_RETURN.0, 0, RIME_MOD_LOCK, key_policy::XK_RETURN, false, selection_explicit),
                        ("KP_Enter", VK_RETURN.0, 1 << 24, 0, key_policy::XK_RETURN, false, selection_explicit),
                        // Forget chords: owned on Habit & Mixed, passthrough on Ai.
                        ("Shift+Del", VK_DELETE.0, 0, RIME_MOD_SHIFT, key_policy::XK_DELETE, false, is_habit_or_mixed),
                        ("Ctrl+Del", VK_DELETE.0, 0, RIME_MOD_CONTROL, key_policy::XK_DELETE, false, is_habit_or_mixed),
                        ("Shift+Back", VK_BACK.0, 0, RIME_MOD_SHIFT, key_policy::XK_BACK_SPACE, false, is_habit_or_mixed),
                        ("Ctrl+Back", VK_BACK.0, 0, RIME_MOD_CONTROL, key_policy::XK_BACK_SPACE, false, is_habit_or_mixed),
                        // Non-owned editing/navigation keys: ALWAYS false on both OnTestKeyDown and OnKeyDown.
                        ("BackSpace", VK_BACK.0, 0, 0, key_policy::XK_BACK_SPACE, false, false),
                        ("Delete", VK_DELETE.0, 0, 0, key_policy::XK_DELETE, false, false),
                        ("Home", VK_HOME.0, 0, 0, key_policy::XK_HOME, false, false),
                        ("End", VK_END.0, 0, 0, key_policy::XK_END, false, false),
                        ("PgUp", VK_PRIOR.0, 0, 0, key_policy::XK_PAGE_UP, false, false),
                        ("PgDn", VK_NEXT.0, 0, 0, key_policy::XK_PAGE_DOWN, false, false),
                        ("KP_Decimal", VK_DECIMAL.0, 0, 0, key_policy::XK_KP_DECIMAL, false, false),
                        // Non-owned chords: ALWAYS false on both OnTestKeyDown and OnKeyDown.
                        ("Ctrl+C", VK_C.0, 0, RIME_MOD_CONTROL, b'c' as u32, false, false),
                        ("Shift+Tab", VK_TAB.0, 0, RIME_MOD_SHIFT, key_policy::XK_TAB, false, false),
                        ("Shift+Left", VK_LEFT.0, 0, RIME_MOD_SHIFT, key_policy::XK_LEFT, false, false),
                        ("Alt+Left", VK_LEFT.0, 0, RIME_MOD_ALT, key_policy::XK_LEFT, false, false),
                        ("Win+A", VK_A.0, 0, RIME_MOD_SUPER, b'a' as u32, false, false),
                        ("Shift+Enter", VK_RETURN.0, 0, RIME_MOD_SHIFT, key_policy::XK_RETURN, false, false),
                        ("Ctrl+Enter", VK_RETURN.0, 0, RIME_MOD_CONTROL, key_policy::XK_RETURN, false, false),
                        ("Alt+Enter", VK_RETURN.0, 0, RIME_MOD_ALT, key_policy::XK_RETURN, false, false),
                        ("Shift+Space", VK_SPACE.0, 0, RIME_MOD_SHIFT, key_policy::XK_SPACE, false, false),
                        ("Ctrl+Space", VK_SPACE.0, 0, RIME_MOD_CONTROL, key_policy::XK_SPACE, false, false),
                        ("Ctrl+1", VK_1.0, 0, RIME_MOD_CONTROL, b'1' as u32, false, false),
                        ("Alt+1", VK_1.0, 0, RIME_MOD_ALT, b'1' as u32, false, false),
                        ("Win+1", VK_1.0, 0, RIME_MOD_SUPER, b'1' as u32, false, false),
                        ("Ctrl+Shift+Del", VK_DELETE.0, 0, RIME_MOD_CONTROL | RIME_MOD_SHIFT, key_policy::XK_DELETE, false, false),
                        // Digits above count & 0 (main + numpad): in Chinese mode OnTestKeyDown claims
                        // and OnKeyDown commits via complete_unhandled_key (true/true); in English mode
                        // ascii_mode_rejects_key declines both (false/false).
                        ("4", VK_4.0, 0, 0, b'4' as u32, false, !ascii_mode),
                        ("9", VK_9.0, 0, 0, b'9' as u32, false, !ascii_mode),
                        ("0", VK_0.0, 0, 0, b'0' as u32, false, !ascii_mode),
                        ("KP_4", VK_NUMPAD4.0, 0, 0, b'4' as u32, false, !ascii_mode),
                        ("KP_9", VK_NUMPAD9.0, 0, 0, b'9' as u32, false, !ascii_mode),
                        ("KP_0", VK_NUMPAD0.0, 0, 0, b'0' as u32, false, !ascii_mode),
                        // Letters & punctuation: in Chinese mode claimed & accepted/completed (true/true);
                        // in English mode declined by both (false/false).
                        ("a (starts comp)", VK_A.0, 0, 0, b'a' as u32, true, !ascii_mode),
                        ("Shift+A (unwanted letter)", VK_A.0, 0, RIME_MOD_SHIFT, b'A' as u32, false, !ascii_mode),
                        ("comma (punct)", VK_OEM_COMMA.0, 0, 0, b',' as u32, true, !ascii_mode),
                        ("Shift+1 ('!')", VK_1.0, 0, RIME_MOD_SHIFT, b'!' as u32, false, !ascii_mode),
                    ];

                    for (label, vk, lparam, mods, keysym, rime_accepts, expected_eaten) in cases {
                        let on_test = super::should_claim_non_modifier_key(
                            vk,
                            mods,
                            Some(&pred),
                            selection_explicit,
                            ascii_mode,
                            false,
                            false,
                            false,
                        );
                        assert_eq!(
                            on_test, expected_eaten,
                            "{source:?} sel_exp={selection_explicit} ascii={ascii_mode} {label}: OnTestKeyDown mismatch"
                        );

                        // Simulate OnKeyDown using the real pre-engine gate + post-engine decision.
                        let on_down = if !on_test {
                            // Pre-engine gate in key_down_inner returns false, and
                            // finish_key_press_callback triggers handle_key_left_to_application.
                            assert_eq!(
                                super::decide_key_passthrough_action(
                                    false,
                                    false,
                                    super::is_lone_modifier_vk(vk, lparam),
                                ),
                                super::PassedThroughKeyAction::EndCorrection,
                                "{source:?} {label}: passthrough must close prediction list"
                            );
                            false
                        } else {
                            let mut result = match key_policy::prediction_list_key_action(
                                keysym,
                                mods,
                                &pred,
                                selection_explicit,
                            ) {
                                Some(PredictionListKeyAction::Accept(idx)) => KeyProcessResult {
                                    accepted: true,
                                    state: state_with_commit(&pred.candidates[idx].text),
                                },
                                Some(PredictionListKeyAction::Move { forward }) => {
                                    let mut moved = pred.clone();
                                    let n = moved.candidates.len();
                                    moved.highlighted_candidate_index =
                                        (moved.highlighted_candidate_index
                                            + if forward { 1 } else { n - 1 })
                                            % n;
                                    KeyProcessResult {
                                        accepted: true,
                                        state: moved,
                                    }
                                }
                                Some(PredictionListKeyAction::Dismiss) => KeyProcessResult {
                                    accepted: true,
                                    state: empty_state(),
                                },
                                Some(PredictionListKeyAction::ForgetHabit) => {
                                    let mut kept = pred.clone();
                                    kept.candidates.remove(0);
                                    KeyProcessResult {
                                        accepted: true,
                                        state: kept,
                                    }
                                }
                                None if rime_accepts => KeyProcessResult {
                                    accepted: true,
                                    state: state_with_preedit("a"),
                                },
                                None => KeyProcessResult {
                                    accepted: false,
                                    state: empty_state(),
                                },
                            };
                            super::complete_unhandled_key(keysym, mods, &mut result);
                            should_consume_processed_state(result.accepted, &pred, &result.state)
                        };

                        assert_eq!(
                            on_test, on_down,
                            "{source:?} sel_exp={selection_explicit} ascii={ascii_mode} {label}: OnTestKeyDown ({on_test}) and OnKeyDown ({on_down}) must agree"
                        );
                    }

                    // Verify `next_prediction_selection_explicit` transitions.
                    let mut moved = pred.clone();
                    moved.highlighted_candidate_index = 1;
                    assert!(super::next_prediction_selection_explicit(
                        &pred,
                        &moved,
                        true,
                        key_policy::XK_RIGHT,
                        0,
                    ));
                    assert!(!super::next_prediction_selection_explicit(
                        &pred,
                        &empty_state(),
                        true,
                        key_policy::XK_ESCAPE,
                        0,
                    ));
                    assert!(!super::next_prediction_selection_explicit(
                        &pred,
                        &state_with_commit("下午"),
                        true,
                        key_policy::XK_TAB,
                        0,
                    ));
                    if is_habit_or_mixed {
                        let mut forgotten = pred.clone();
                        forgotten.candidates.remove(0);
                        assert!(!super::next_prediction_selection_explicit(
                            &pred,
                            &forgotten,
                            true,
                            key_policy::XK_DELETE,
                            RIME_MOD_SHIFT,
                        ));
                    }
                }
            }
        }
    }
}

#[cfg(test)]
#[path = "shortcut_passthrough_tests.rs"]
mod shortcut_passthrough_tests;

#[cfg(test)]
#[path = "commit_retry_tests.rs"]
mod commit_retry_tests;

#[cfg(test)]
#[path = "unhandled_key_tests.rs"]
mod unhandled_key_tests;
