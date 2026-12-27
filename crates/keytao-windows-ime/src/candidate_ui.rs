//! TSF UIElement bridge for candidate lists.
//!
//! A host can ask the TIP not to draw its own window. In that case Windows
//! reads candidate data through ITfCandidateListUIElement and renders it in the
//! host UI. Desktop hosts that allow TIP UI continue to use CandidateWindow.

use std::{cell::RefCell, rc::Rc};

use keytao_core::{runtime_log::Level, ImeState};
use windows::{
    core::{implement, Interface, Result, BSTR, GUID},
    Win32::{
        Foundation::{BOOL, E_FAIL, E_INVALIDARG, S_FALSE},
        UI::TextServices::{
            ITfCandidateListUIElement, ITfCandidateListUIElement_Impl, ITfDocumentMgr,
            ITfThreadMgr, ITfUIElement, ITfUIElementMgr, ITfUIElement_Impl, TF_CLUIE_COUNT,
            TF_CLUIE_CURRENTPAGE, TF_CLUIE_DOCUMENTMGR, TF_CLUIE_PAGEINDEX, TF_CLUIE_SELECTION,
            TF_CLUIE_STRING,
        },
    },
};

use crate::{globals::DllActivityGuard, guard};

// UI metadata can require a refresh without making a declined key consumed.
fn ui_state_changed(before: &ImeState, after: &ImeState) -> bool {
    before.preedit != after.preedit
        || before.cursor != after.cursor
        || before.sel_start != after.sel_start
        || before.sel_end != after.sel_end
        || before.highlighted_candidate_index != after.highlighted_candidate_index
        || before.page != after.page
        || before.page_size != after.page_size
        || before.is_last_page != after.is_last_page
        || before.select_keys != after.select_keys
        || before.candidates.len() != after.candidates.len()
        || before
            .candidates
            .iter()
            .zip(after.candidates.iter())
            .any(|(before, after)| before.text != after.text || before.comment != after.comment)
}

const CANDIDATE_UI_GUID: GUID = GUID {
    data1: 0x8d7f2864,
    data2: 0x69b8,
    data3: 0x4f8d,
    data4: [0x96, 0xeb, 0xc2, 0x58, 0x94, 0xc1, 0x44, 0x35],
};

const ALL_CANDIDATE_FLAGS: u32 = TF_CLUIE_COUNT
    | TF_CLUIE_DOCUMENTMGR
    | TF_CLUIE_SELECTION
    | TF_CLUIE_STRING
    | TF_CLUIE_PAGEINDEX
    | TF_CLUIE_CURRENTPAGE;

struct CandidateUiData {
    state: ImeState,
    document_mgr: Option<ITfDocumentMgr>,
    updated_flags: u32,
    shown: bool,
}

#[implement(ITfCandidateListUIElement)]
struct CandidateUiElement {
    data: Rc<RefCell<CandidateUiData>>,
    _dll_guard: DllActivityGuard,
}

impl ITfUIElement_Impl for CandidateUiElement_Impl {
    fn GetDescription(&self) -> Result<BSTR> {
        guard(|| Ok(BSTR::from("KeyTao candidates")))
    }

    fn GetGUID(&self) -> Result<GUID> {
        guard(|| Ok(CANDIDATE_UI_GUID))
    }

    fn Show(&self, show: BOOL) -> Result<()> {
        guard(|| {
            self.data.borrow_mut().shown = show.as_bool();
            keytao_core::rt_log!(
                Level::Verbose,
                "ui",
                "candidate_ui_show",
                ui = Rc::as_ptr(&self.data) as usize,
                show = show.as_bool(),
            );
            Ok(())
        })
    }

    fn IsShown(&self) -> Result<BOOL> {
        guard(|| Ok(BOOL::from(self.data.borrow().shown)))
    }
}

impl ITfCandidateListUIElement_Impl for CandidateUiElement_Impl {
    fn GetUpdatedFlags(&self) -> Result<u32> {
        // Every UIElement sink must see the same update. Reading these flags
        // must not consume them before another observer queries the element.
        guard(|| Ok(self.data.borrow().updated_flags))
    }

    fn GetDocumentMgr(&self) -> Result<ITfDocumentMgr> {
        guard(|| {
            self.data
                .borrow()
                .document_mgr
                .clone()
                .ok_or_else(|| E_FAIL.into())
        })
    }

    fn GetCount(&self) -> Result<u32> {
        guard(|| Ok(self.data.borrow().state.candidates.len() as u32))
    }

    fn GetSelection(&self) -> Result<u32> {
        guard(|| {
            let data = self.data.borrow();
            let count = data.state.candidates.len();
            if count == 0 {
                return Err(windows::core::Error::from(S_FALSE));
            }
            Ok(data
                .state
                .highlighted_candidate_index
                .min(count.saturating_sub(1)) as u32)
        })
    }

    fn GetString(&self, index: u32) -> Result<BSTR> {
        guard(|| {
            let data = self.data.borrow();
            let candidate = data
                .state
                .candidates
                .get(index as usize)
                .ok_or_else(|| windows::core::Error::from(E_INVALIDARG))?;
            Ok(BSTR::from(candidate.text.as_str()))
        })
    }

    fn GetPageIndex(
        &self,
        page_indices: *mut u32,
        capacity: u32,
        page_count: *mut u32,
    ) -> Result<()> {
        guard(|| {
            if page_count.is_null() {
                return Err(E_INVALIDARG.into());
            }

            let has_candidates = !self.data.borrow().state.candidates.is_empty();
            unsafe {
                *page_count = u32::from(has_candidates);
                if has_candidates && capacity > 0 {
                    if page_indices.is_null() {
                        return Err(E_INVALIDARG.into());
                    }
                    *page_indices = 0;
                }
            }
            Ok(())
        })
    }

    fn SetPageIndex(&self, page_indices: *const u32, page_count: u32) -> Result<()> {
        guard(|| {
            if page_count == 0 {
                return Ok(());
            }
            if page_indices.is_null() || unsafe { *page_indices } != 0 {
                return Err(E_INVALIDARG.into());
            }
            Ok(())
        })
    }

    fn GetCurrentPage(&self) -> Result<u32> {
        guard(|| Ok(0))
    }
}

pub(crate) struct CandidateUiManager {
    data: Rc<RefCell<CandidateUiData>>,
    element: ITfCandidateListUIElement,
    ui_element_mgr: Option<ITfUIElementMgr>,
    ui_element_id: Option<u32>,
    host_allows_window: bool,
}

impl CandidateUiManager {
    pub(crate) fn new() -> Self {
        let data = Rc::new(RefCell::new(CandidateUiData {
            state: ImeState::empty(),
            document_mgr: None,
            updated_flags: ALL_CANDIDATE_FLAGS,
            shown: false,
        }));
        let element: ITfCandidateListUIElement = CandidateUiElement {
            data: Rc::clone(&data),
            _dll_guard: DllActivityGuard::new(),
        }
        .into();
        Self {
            data,
            element,
            ui_element_mgr: None,
            ui_element_id: None,
            host_allows_window: true,
        }
    }

    pub(crate) fn update(
        &mut self,
        thread_mgr: Option<&ITfThreadMgr>,
        document_mgr: Option<&ITfDocumentMgr>,
        state: &ImeState,
        allow_fallback_window: bool,
    ) -> bool {
        let has_content = !state.preedit.is_empty() || !state.candidates.is_empty();
        let changed = {
            let data = self.data.borrow();
            self.ui_element_id.is_none()
                || ui_state_changed(&data.state, state)
                || data.document_mgr.as_ref().map(Interface::as_raw)
                    != document_mgr.map(Interface::as_raw)
        };
        if changed {
            let mut data = self.data.borrow_mut();
            data.state = state.clone();
            data.document_mgr = document_mgr.cloned();
            data.updated_flags = ALL_CANDIDATE_FLAGS;
            if self.ui_element_id.is_none() || !has_content {
                data.shown = has_content;
            }
        }

        if !has_content {
            self.end();
            return false;
        }

        if self.ui_element_id.is_none() {
            let Some(thread_mgr) = thread_mgr else {
                return allow_fallback_window;
            };
            let Ok(ui_element_mgr) = thread_mgr.cast::<ITfUIElementMgr>() else {
                return allow_fallback_window;
            };
            let Ok(element) = self.element.cast::<ITfUIElement>() else {
                return allow_fallback_window;
            };

            let mut show = BOOL::from(true);
            let mut element_id = u32::MAX;
            if let Err(error) =
                unsafe { ui_element_mgr.BeginUIElement(&element, &mut show, &mut element_id) }
            {
                keytao_core::rt_log!(
                    Level::Verbose,
                    "ui",
                    "candidate_ui_begin",
                    ui = Rc::as_ptr(&self.data) as usize,
                    ok = false,
                    hr = format!("0x{:08X}", error.code().0 as u32),
                    allow_fallback_window = allow_fallback_window,
                );
                return allow_fallback_window;
            }

            self.host_allows_window = show.as_bool();
            self.ui_element_id = Some(element_id);
            self.ui_element_mgr = Some(ui_element_mgr);
            keytao_core::rt_log!(
                Level::Verbose,
                "ui",
                "candidate_ui_begin",
                ui = Rc::as_ptr(&self.data) as usize,
                ok = true,
                element_id = element_id,
                host_allows_window = show.as_bool(),
                allow_fallback_window = allow_fallback_window,
            );
        }

        // `pbShow=TRUE` only means the TIP may draw its own window; the advised
        // ITfUIElementSinks (accessibility, automation) still need every change.
        if changed {
            if let (Some(manager), Some(element_id)) = (&self.ui_element_mgr, self.ui_element_id) {
                unsafe {
                    let _ = manager.UpdateUIElement(element_id);
                }
            }
        }

        self.host_allows_window && self.data.borrow().shown
    }

    pub(crate) fn host_allows_window(&self) -> Option<bool> {
        self.ui_element_id.map(|_| self.host_allows_window)
    }

    pub(crate) fn end(&mut self) {
        if let (Some(manager), Some(element_id)) = (&self.ui_element_mgr, self.ui_element_id) {
            unsafe {
                let _ = manager.EndUIElement(element_id);
            }
        }
        self.ui_element_mgr = None;
        self.ui_element_id = None;
        self.host_allows_window = true;
        let mut data = self.data.borrow_mut();
        data.document_mgr = None;
        data.updated_flags = ALL_CANDIDATE_FLAGS;
        data.shown = false;
    }
}

impl Drop for CandidateUiManager {
    fn drop(&mut self) {
        self.end();
    }
}

#[cfg(test)]
#[path = "candidate_uiless_tests.rs"]
mod uiless_tests;

#[cfg(test)]
mod tests {
    use super::ui_state_changed;
    use keytao_core::{Candidate, ImeState};

    #[test]
    fn ui_state_comparison_includes_cursor_selection_comments_and_paging() {
        let mut before = ImeState::empty();
        before.candidates.push(Candidate {
            text: "candidate".into(),
            comment: None,
            ..Candidate::default()
        });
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
            assert!(ui_state_changed(&before, &after));
        }
        assert!(!ui_state_changed(&before, &before));
    }
}
