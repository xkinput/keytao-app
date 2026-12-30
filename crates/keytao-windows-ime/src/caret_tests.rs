//! Exercise the actual COM probe against a text store with no adjacent text.
//! Some hosts expose a valid collapsed caret even when both shifts return zero.

use std::{
    cell::{Cell, RefCell},
    collections::HashMap,
    mem::ManuallyDrop,
    rc::Rc,
};

use keytao_core::ImeState;
use windows::{
    core::{implement, IUnknown, Interface, Result, GUID, HRESULT, PCWSTR, PWSTR},
    Win32::{
        Foundation::{BOOL, E_FAIL, E_NOTIMPL, HWND, POINT, RECT},
        System::Com::IDataObject,
        UI::TextServices::*,
    },
};

// Keep unexercised COM methods explicit; accidentally using one fails the probe.
macro_rules! unimplemented_methods {
    ($(fn $name:ident(&self $(, $arg:ident: $ty:ty)*) -> $ret:ty;)*) => {
        $(#[allow(unused_variables)]
        fn $name(&self $(, $arg: $ty)*) -> Result<$ret> {
            Err(E_NOTIMPL.into())
        })*
    };
}

struct TextStore {
    collapsed_rect: RECT,
    clipped: bool,
    extent_fails: bool,
    has_adjacent_text: bool,
    adjacent_char: Option<u16>,
    viewport: Option<RECT>,
    viewport_queries: Cell<usize>,
    extent_queries: RefCell<Vec<bool>>,
    shift_requests: RefCell<Vec<i32>>,
}

impl TextStore {
    fn empty() -> Self {
        Self {
            collapsed_rect: RECT {
                left: 120,
                top: 200,
                right: 120,
                bottom: 220,
            },
            clipped: false,
            extent_fails: false,
            has_adjacent_text: false,
            adjacent_char: None,
            viewport: None,
            viewport_queries: Cell::new(0),
            extent_queries: RefCell::new(Vec::new()),
            shift_requests: RefCell::new(Vec::new()),
        }
    }

    fn range(self: &Rc<Self>, collapsed: bool) -> ITfRange {
        MockRange {
            store: self.clone(),
            collapsed: Cell::new(collapsed),
        }
        .into()
    }

    fn context(self: &Rc<Self>) -> ITfContext {
        MockContext {
            range: self.range(true),
            view: MockView {
                store: self.clone(),
            }
            .into(),
        }
        .into()
    }
}

#[implement(ITfRange)]
struct MockRange {
    store: Rc<TextStore>,
    collapsed: Cell<bool>,
}

impl MockRange_Impl {
    fn shift(&self, requested: i32, shifted: *mut i32) -> Result<()> {
        self.store.shift_requests.borrow_mut().push(requested);
        let count = if self.store.has_adjacent_text {
            requested
        } else {
            0
        };
        unsafe {
            *shifted = count;
        }
        if count != 0 {
            self.collapsed.set(false);
        }
        Ok(())
    }
}

impl ITfRange_Impl for MockRange_Impl {
    fn ShiftStart(
        &self,
        _ec: u32,
        requested: i32,
        shifted: *mut i32,
        _halt: *const TF_HALTCOND,
    ) -> Result<()> {
        self.shift(requested, shifted)
    }

    fn ShiftEnd(
        &self,
        _ec: u32,
        requested: i32,
        shifted: *mut i32,
        _halt: *const TF_HALTCOND,
    ) -> Result<()> {
        self.shift(requested, shifted)
    }

    fn IsEmpty(&self, _ec: u32) -> Result<BOOL> {
        Ok(BOOL::from(self.collapsed.get()))
    }

    fn Collapse(&self, _ec: u32, _anchor: TfAnchor) -> Result<()> {
        self.collapsed.set(true);
        Ok(())
    }

    fn Clone(&self) -> Result<ITfRange> {
        Ok(self.store.range(self.collapsed.get()))
    }

    fn GetText(
        &self,
        _ec: u32,
        _flags: u32,
        text: PWSTR,
        max: u32,
        count: *mut u32,
    ) -> Result<()> {
        let Some(ch) = self.store.adjacent_char else {
            return Err(E_NOTIMPL.into());
        };
        if max == 0 || text.is_null() || count.is_null() {
            return Err(E_FAIL.into());
        }
        unsafe {
            *text.0 = ch;
            *count = 1;
        }
        Ok(())
    }

    unimplemented_methods! {
        fn SetText(&self, ec: u32, flags: u32, text: &PCWSTR, count: i32) -> ();
        fn GetFormattedText(&self, ec: u32) -> IDataObject;
        fn GetEmbedded(&self, ec: u32, service: *const GUID, iid: *const GUID) -> IUnknown;
        fn InsertEmbedded(&self, ec: u32, flags: u32, data: Option<&IDataObject>) -> ();
        fn ShiftStartToRange(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> ();
        fn ShiftEndToRange(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> ();
        fn ShiftStartRegion(&self, ec: u32, direction: TfShiftDir) -> BOOL;
        fn ShiftEndRegion(&self, ec: u32, direction: TfShiftDir) -> BOOL;
        fn IsEqualStart(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> BOOL;
        fn IsEqualEnd(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> BOOL;
        fn CompareStart(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> i32;
        fn CompareEnd(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> i32;
        fn AdjustForInsert(&self, ec: u32, count: u32) -> BOOL;
        fn GetGravity(&self, start: *mut TfGravity, end: *mut TfGravity) -> ();
        fn SetGravity(&self, ec: u32, start: TfGravity, end: TfGravity) -> ();
        fn GetContext(&self) -> ITfContext;
    }
}

#[implement(ITfContextView)]
struct MockView {
    store: Rc<TextStore>,
}

impl ITfContextView_Impl for MockView_Impl {
    fn GetTextExt(
        &self,
        ec: u32,
        range: Option<&ITfRange>,
        rect: *mut RECT,
        clipped: *mut BOOL,
    ) -> Result<()> {
        let collapsed = unsafe { range.unwrap().IsEmpty(ec)?.as_bool() };
        self.store.extent_queries.borrow_mut().push(collapsed);
        unsafe {
            *rect = if collapsed {
                self.store.collapsed_rect
            } else {
                RECT {
                    left: 300,
                    top: 400,
                    right: 310,
                    bottom: 420,
                }
            };
            *clipped = BOOL::from(self.store.clipped);
        }
        if self.store.extent_fails {
            Err(E_FAIL.into())
        } else {
            Ok(())
        }
    }

    fn GetWnd(&self) -> Result<HWND> {
        // A non-window sentinel avoids consulting the user's focused window.
        // MonitorFromWindow's nearest-monitor fallback uses the primary display.
        Ok(HWND(1usize as *mut _))
    }

    fn GetScreenExt(&self) -> Result<RECT> {
        self.store
            .viewport_queries
            .set(self.store.viewport_queries.get() + 1);
        self.store.viewport.ok_or_else(|| E_NOTIMPL.into())
    }

    unimplemented_methods! {
        fn GetRangeFromPoint(&self, ec: u32, point: *const POINT, flags: u32) -> ITfRange;
    }
}

#[implement(ITfContext)]
struct MockContext {
    range: ITfRange,
    view: ITfContextView,
}

impl ITfContext_Impl for MockContext_Impl {
    fn GetSelection(
        &self,
        _ec: u32,
        index: u32,
        count: u32,
        selection: *mut TF_SELECTION,
        fetched: *mut u32,
    ) -> Result<()> {
        assert_eq!(index, TF_DEFAULT_SELECTION);
        assert!(count > 0);
        unsafe {
            *selection = TF_SELECTION {
                range: ManuallyDrop::new(Some(self.range.clone())),
                style: TF_SELECTIONSTYLE {
                    ase: TF_AE_END,
                    fInterimChar: BOOL(0),
                },
            };
            *fetched = 1;
        }
        Ok(())
    }

    fn GetActiveView(&self) -> Result<ITfContextView> {
        Ok(self.view.clone())
    }

    unimplemented_methods! {
        fn RequestEditSession(&self, tid: u32, session: Option<&ITfEditSession>, flags: TF_CONTEXT_EDIT_CONTEXT_FLAGS) -> HRESULT;
        fn InWriteSession(&self, tid: u32) -> BOOL;
        fn SetSelection(&self, ec: u32, count: u32, selection: *const TF_SELECTION) -> ();
        fn GetStart(&self, ec: u32) -> ITfRange;
        fn GetEnd(&self, ec: u32) -> ITfRange;
        fn EnumViews(&self) -> IEnumTfContextViews;
        fn GetStatus(&self) -> TS_STATUS;
        fn GetProperty(&self, guid: *const GUID) -> ITfProperty;
        fn GetAppProperty(&self, guid: *const GUID) -> ITfReadOnlyProperty;
        fn TrackProperties(&self, props: *const *const GUID, count: u32, app_props: *const *const GUID, app_count: u32) -> ITfReadOnlyProperty;
        fn EnumProperties(&self) -> IEnumTfProperties;
        fn GetDocumentMgr(&self) -> ITfDocumentMgr;
        fn CreateRangeBackup(&self, ec: u32, range: Option<&ITfRange>) -> ITfRangeBackup;
    }
}

fn probe(store: &Rc<TextStore>) -> Option<(i32, i32)> {
    super::probe_caret(0, &store.context(), None, &ImeState::empty(), false).position
}

#[test]
fn empty_editor_uses_collapsed_caret_when_adjacent_shifts_return_zero() {
    let store = Rc::new(TextStore::empty());

    assert_eq!(probe(&store), Some((120, 220)));
    assert_eq!(*store.shift_requests.borrow(), [1, -1]);
    assert_eq!(*store.extent_queries.borrow(), [true]);
}

#[test]
fn empty_editor_rejects_zero_height_caret() {
    let mut store = TextStore::empty();
    store.collapsed_rect.bottom = store.collapsed_rect.top;
    let store = Rc::new(store);

    assert_eq!(probe(&store), None);
    assert_eq!(*store.extent_queries.borrow(), [true]);
}

#[test]
fn empty_editor_rejects_clipped_caret() {
    let store = Rc::new(TextStore {
        clipped: true,
        ..TextStore::empty()
    });

    assert_eq!(probe(&store), None);
    assert_eq!(*store.extent_queries.borrow(), [true]);
}

#[test]
fn empty_editor_rejects_coordinates_returned_with_failed_extent() {
    let store = Rc::new(TextStore {
        extent_fails: true,
        ..TextStore::empty()
    });

    assert_eq!(probe(&store), None);
    assert_eq!(*store.extent_queries.borrow(), [true]);
}

#[test]
fn adjacent_character_extent_remains_preferred_over_collapsed_caret() {
    let store = Rc::new(TextStore {
        has_adjacent_text: true,
        ..TextStore::empty()
    });

    assert_eq!(probe(&store), Some((300, 420)));
    assert_eq!(*store.shift_requests.borrow(), [1]);
    assert_eq!(*store.extent_queries.borrow(), [false]);
}

#[test]
fn unusable_text_extents_keep_a_viewport_without_inventing_a_caret() {
    let viewport = RECT {
        left: 100,
        top: 200,
        right: 900,
        bottom: 800,
    };
    let store = Rc::new(TextStore {
        collapsed_rect: RECT {
            left: 5119,
            top: 2783,
            right: 5120,
            bottom: 2783,
        },
        viewport: Some(viewport),
        ..TextStore::empty()
    });
    let probe = super::probe_caret(0, &store.context(), None, &ImeState::empty(), false);
    assert_eq!(
        probe.position, None,
        "WPS zero-height sentinel is not a caret"
    );
    assert_eq!(probe.viewport, Some(viewport));
    assert_eq!(store.viewport_queries.get(), 1);
}

#[test]
fn fresh_caret_does_not_query_or_choose_a_fallback_viewport() {
    let store = Rc::new(TextStore {
        viewport: Some(RECT {
            left: 100,
            top: 200,
            right: 900,
            bottom: 800,
        }),
        ..TextStore::empty()
    });
    let probe = super::probe_caret(0, &store.context(), None, &ImeState::empty(), false);
    assert_eq!(probe.position, Some((120, 220)));
    assert_eq!(probe.viewport, None);
    assert_eq!(store.viewport_queries.get(), 0);
}

#[test]
fn failed_or_malformed_viewports_are_not_retained() {
    for viewport in [
        None,
        Some(RECT::default()),
        Some(RECT {
            left: 100,
            top: 200,
            right: 100,
            bottom: 800,
        }),
        Some(RECT {
            left: 100,
            top: 200,
            right: 900,
            bottom: 200,
        }),
        Some(RECT {
            left: 900,
            top: 200,
            right: 100,
            bottom: 800,
        }),
    ] {
        let store = Rc::new(TextStore {
            extent_fails: true,
            viewport,
            ..TextStore::empty()
        });
        let probe = super::probe_caret(0, &store.context(), None, &ImeState::empty(), false);
        assert_eq!(probe.position, None);
        assert_eq!(probe.viewport, None);
    }
}

#[test]
fn viewport_anchor_uses_only_the_visible_owner_intersection() {
    let client = RECT {
        left: 100,
        top: 200,
        right: 900,
        bottom: 800,
    };
    let viewport = RECT {
        left: 50,
        top: 300,
        right: 500,
        bottom: 1200,
    };
    assert_eq!(
        super::panel_fallback_position(Some(viewport), Some(client), true),
        Some(((108, 308), super::CaretSource::View))
    );
    let inside = RECT {
        left: 300,
        top: 400,
        right: 500,
        bottom: 600,
    };
    assert_eq!(
        super::panel_fallback_position(Some(inside), Some(client), true),
        Some(((308, 408), super::CaretSource::View))
    );
}

#[test]
fn rejected_viewport_falls_back_to_the_validated_window_client() {
    let client = RECT {
        left: 100,
        top: 200,
        right: 900,
        bottom: 800,
    };
    for viewport in [
        None,
        Some(RECT::default()),
        Some(RECT {
            left: 950,
            top: 200,
            right: 1200,
            bottom: 800,
        }),
        Some(RECT {
            left: 900,
            top: 200,
            right: 1200,
            bottom: 800,
        }),
        Some(RECT {
            left: 200,
            top: 500,
            right: 100,
            bottom: 600,
        }),
    ] {
        assert_eq!(
            super::panel_fallback_position(viewport, Some(client), true),
            Some(((108, 208), super::CaretSource::Window))
        );
    }
}

#[test]
fn viewports_cannot_anchor_mode_hints_or_bypass_missing_validated_owner() {
    let viewport = RECT {
        left: 100,
        top: 200,
        right: 900,
        bottom: 800,
    };
    assert_eq!(
        super::panel_fallback_position(Some(viewport), Some(viewport), false),
        None
    );
    for client in [None, Some(RECT::default())] {
        assert_eq!(
            super::panel_fallback_position(Some(viewport), client, true),
            None
        );
    }
}

#[test]
fn fallback_inset_stays_inside_small_negative_and_extreme_rectangles() {
    for area in [
        RECT {
            left: 100,
            top: 200,
            right: 101,
            bottom: 201,
        },
        RECT {
            left: -1900,
            top: -900,
            right: -100,
            bottom: -100,
        },
        RECT {
            left: i32::MIN,
            top: i32::MIN,
            right: i32::MAX,
            bottom: i32::MAX,
        },
    ] {
        let ((x, y), source) = super::panel_fallback_position(None, Some(area), true).unwrap();
        assert_eq!(source, super::CaretSource::Window);
        assert!(x >= area.left && x < area.right);
        assert!(y >= area.top && y < area.bottom);
    }
}

#[test]
fn fallback_sources_keep_the_bounded_caret_retry_active() {
    for source in [
        super::CaretSource::Accessibility,
        super::CaretSource::Clipped,
        super::CaretSource::View,
        super::CaretSource::Window,
    ] {
        assert!(super::should_arm_caret_reprobe(Some(source)));
    }
    assert!(!super::should_arm_caret_reprobe(Some(
        super::CaretSource::Probe
    )));
}

#[test]
fn synchronous_focus_changes_cannot_revive_an_old_window_update() {
    assert!(super::window_update_context_matches(true, 1, Some(1), None));
    assert!(super::window_update_context_matches(true, 1, None, Some(1)));
    assert!(!super::window_update_context_matches(
        false,
        1,
        Some(1),
        Some(1)
    ));
    assert!(!super::window_update_context_matches(true, 1, None, None));
    assert!(!super::window_update_context_matches(
        true,
        1,
        Some(2),
        Some(1)
    ));
    assert!(!super::window_update_context_matches(
        true,
        1,
        None,
        Some(2)
    ));
}

#[test]
fn a_consumed_reentrant_update_invalidates_the_older_same_context_snapshot() {
    let older = super::next_window_update_generation();
    assert!(super::window_update_generation_is_current(older));
    // The provider synchronously flushes a newer update, so its pending slot
    // may already be empty when the older accessibility query returns.
    let newer = super::next_window_update_generation();
    assert!(super::window_update_generation_is_current(newer));
    assert!(!super::window_update_generation_is_current(older));
    // Further freshness checks themselves do not advance the generation.
    assert!(super::window_update_generation_is_current(newer));
}

#[test]
fn returning_to_the_same_context_after_focus_reset_does_not_revive_old_ui() {
    let store = Rc::new(TextStore::empty());
    let context = store.context();
    let state = crate::state::new_shared_state();
    {
        let mut st = state.borrow_mut();
        st.key_context = Some(context.clone());
        st.ime_state = Some(ImeState::empty());
    }
    let update = super::PendingWindowUpdate {
        context: context.clone(),
        input_generation: state.borrow().input_generation,
        ime_state: ImeState::empty(),
        caret: super::CaretProbe::empty(HWND::default(), None),
        document_mgr: None,
        show_mode_hint: false,
        embedded: false,
        reposition_only: false,
        preedit_changed: false,
        key_started: None,
    };
    let generation = super::next_window_update_generation();
    assert!(super::window_update_is_current(&state, &update, generation));
    crate::state::reset_input_for_focus_change(&state);
    {
        let mut st = state.borrow_mut();
        st.key_context = Some(context);
        st.ime_state = Some(ImeState::empty());
    }
    assert!(!super::window_update_is_current(
        &state, &update, generation
    ));
}

#[test]
fn paragraph_break_adjacent_characters_are_skipped_for_collapsed_caret() {
    // Microsoft Word ends every paragraph with `\r`. On a blank line between
    // paragraphs, both adjacent shifts land on `\r`; skipping them avoids
    // anchoring to the previous paragraph or a bogus paragraph-mark extent.
    let store = Rc::new(TextStore {
        has_adjacent_text: true,
        adjacent_char: Some(b'\r' as u16),
        ..TextStore::empty()
    });
    assert_eq!(probe(&store), Some((120, 220)));
    assert_eq!(*store.shift_requests.borrow(), [1, -1]);
    assert_eq!(*store.extent_queries.borrow(), [true]);
}

#[test]
fn clipped_extent_is_preserved_only_as_secondary_fallback() {
    let store = Rc::new(TextStore {
        clipped: true,
        ..TextStore::empty()
    });
    let probed = super::probe_caret(0, &store.context(), None, &ImeState::empty(), false);
    assert_eq!(probed.position, None);
    assert_eq!(probed.clipped_position, Some((120, 220)));
}

struct DocStore {
    utf16: Vec<u16>,
    cursor: usize,
    char_width: i32,
    origin_x: i32,
    line_top: i32,
    line_bottom: i32,
    fail_word_extent: bool,
    bogus_fetched: Option<u32>,
    override_word_rect: Option<RECT>,
    ranges: RefCell<HashMap<usize, (usize, usize)>>,
}

#[implement(ITfRange)]
struct DocRange {
    store: Rc<DocStore>,
    start: Cell<usize>,
    end: Cell<usize>,
    raw_key: Rc<Cell<usize>>,
}

impl Drop for DocRange {
    fn drop(&mut self) {
        self.store.ranges.borrow_mut().remove(&self.raw_key.get());
    }
}

fn make_doc_range(store: &Rc<DocStore>, start: usize, end: usize) -> ITfRange {
    let raw_key = Rc::new(Cell::new(0usize));
    let range: ITfRange = DocRange {
        store: Rc::clone(store),
        start: Cell::new(start),
        end: Cell::new(end),
        raw_key: Rc::clone(&raw_key),
    }
    .into();
    let key = range.as_raw() as usize;
    raw_key.set(key);
    store.ranges.borrow_mut().insert(key, (start, end));
    range
}

impl ITfRange_Impl for DocRange_Impl {
    fn ShiftStart(
        &self,
        _ec: u32,
        requested: i32,
        shifted: *mut i32,
        _halt: *const TF_HALTCOND,
    ) -> Result<()> {
        let cur = self.start.get() as isize;
        let next = (cur + requested as isize).clamp(0, self.store.utf16.len() as isize) as usize;
        let actual = next as i32 - self.start.get() as i32;
        self.start.set(next);
        if self.end.get() < next {
            self.end.set(next);
        }
        self.store
            .ranges
            .borrow_mut()
            .insert(self.raw_key.get(), (self.start.get(), self.end.get()));
        unsafe {
            *shifted = actual;
        }
        Ok(())
    }

    fn ShiftEnd(
        &self,
        _ec: u32,
        requested: i32,
        shifted: *mut i32,
        _halt: *const TF_HALTCOND,
    ) -> Result<()> {
        let cur = self.end.get() as isize;
        let next = (cur + requested as isize).clamp(0, self.store.utf16.len() as isize) as usize;
        let actual = next as i32 - self.end.get() as i32;
        self.end.set(next);
        if self.start.get() > next {
            self.start.set(next);
        }
        self.store
            .ranges
            .borrow_mut()
            .insert(self.raw_key.get(), (self.start.get(), self.end.get()));
        unsafe {
            *shifted = actual;
        }
        Ok(())
    }

    fn IsEmpty(&self, _ec: u32) -> Result<BOOL> {
        Ok(BOOL::from(self.start.get() == self.end.get()))
    }

    fn Collapse(&self, _ec: u32, anchor: TfAnchor) -> Result<()> {
        if anchor == TF_ANCHOR_START {
            self.end.set(self.start.get());
        } else {
            self.start.set(self.end.get());
        }
        self.store
            .ranges
            .borrow_mut()
            .insert(self.raw_key.get(), (self.start.get(), self.end.get()));
        Ok(())
    }

    fn Clone(&self) -> Result<ITfRange> {
        Ok(make_doc_range(&self.store, self.start.get(), self.end.get()))
    }

    fn GetText(
        &self,
        _ec: u32,
        _flags: u32,
        text: PWSTR,
        max: u32,
        count: *mut u32,
    ) -> Result<()> {
        let slice = &self.store.utf16[self.start.get()..self.end.get()];
        let n = slice.len().min(max as usize);
        unsafe {
            std::ptr::copy_nonoverlapping(slice.as_ptr(), text.0, n);
            *count = self.store.bogus_fetched.unwrap_or(n as u32);
        }
        Ok(())
    }

    unimplemented_methods! {
        fn SetText(&self, ec: u32, flags: u32, text: &PCWSTR, count: i32) -> ();
        fn GetFormattedText(&self, ec: u32) -> IDataObject;
        fn GetEmbedded(&self, ec: u32, service: *const GUID, iid: *const GUID) -> IUnknown;
        fn InsertEmbedded(&self, ec: u32, flags: u32, data: Option<&IDataObject>) -> ();
        fn ShiftStartToRange(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> ();
        fn ShiftEndToRange(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> ();
        fn ShiftStartRegion(&self, ec: u32, direction: TfShiftDir) -> BOOL;
        fn ShiftEndRegion(&self, ec: u32, direction: TfShiftDir) -> BOOL;
        fn IsEqualStart(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> BOOL;
        fn IsEqualEnd(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> BOOL;
        fn CompareStart(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> i32;
        fn CompareEnd(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> i32;
        fn AdjustForInsert(&self, ec: u32, count: u32) -> BOOL;
        fn GetGravity(&self, start: *mut TfGravity, end: *mut TfGravity) -> ();
        fn SetGravity(&self, ec: u32, start: TfGravity, end: TfGravity) -> ();
        fn GetContext(&self) -> ITfContext;
    }
}

#[implement(ITfContextView)]
struct DocView {
    store: Rc<DocStore>,
}

impl ITfContextView_Impl for DocView_Impl {
    fn GetTextExt(
        &self,
        ec: u32,
        range: Option<&ITfRange>,
        rect: *mut RECT,
        clipped: *mut BOOL,
    ) -> Result<()> {
        let range = range.unwrap();
        let is_empty = unsafe { range.IsEmpty(ec)?.as_bool() };
        let (start, end) = if is_empty {
            (self.store.cursor, self.store.cursor)
        } else {
            let &(start, end) = self
                .store
                .ranges
                .borrow()
                .get(&(range.as_raw() as usize))
                .ok_or_else(|| windows::core::Error::from(E_FAIL))?;
            if end.saturating_sub(start) > 1 {
                if let Some(custom) = self.store.override_word_rect {
                    unsafe {
                        *rect = custom;
                        *clipped = BOOL::from(false);
                    }
                    return Ok(());
                }
                if self.store.fail_word_extent {
                    return Err(E_FAIL.into());
                }
            }
            (start, end)
        };
        unsafe {
            *rect = RECT {
                left: self.store.origin_x + start as i32 * self.store.char_width,
                top: self.store.line_top,
                right: self.store.origin_x + end as i32 * self.store.char_width,
                bottom: self.store.line_bottom,
            };
            *clipped = BOOL::from(false);
        }
        Ok(())
    }

    fn GetWnd(&self) -> Result<HWND> {
        Ok(HWND(1usize as *mut _))
    }

    fn GetScreenExt(&self) -> Result<RECT> {
        Err(E_NOTIMPL.into())
    }

    unimplemented_methods! {
        fn GetRangeFromPoint(&self, ec: u32, point: *const POINT, flags: u32) -> ITfRange;
    }
}

fn doc_context(store: &Rc<DocStore>) -> ITfContext {
    let range = make_doc_range(store, store.cursor, store.cursor);
    let view: ITfContextView = DocView {
        store: Rc::clone(store),
    }
    .into();
    MockContext { range, view }.into()
}

#[test]
fn correction_probe_verifies_tail_reads_word_rect_and_suppresses_stale_text() {
    let mut correction_state = ImeState::empty();
    correction_state.prediction = true;
    correction_state.candidates = vec![keytao_core::Candidate {
        text: "格式".into(),
        replace: Some("格试".into()),
        replace_tail: Some("格试文本".into()),
        ..Default::default()
    }];

    // 1) Live text matches `replace_tail`: returns exact GetTextExt rect of "格试".
    let matching_text: Vec<u16> = "前缀格试文本".encode_utf16().collect();
    let store = Rc::new(DocStore {
        cursor: matching_text.len(),
        utf16: matching_text,
        char_width: 20,
        origin_x: 100,
        line_top: 200,
        line_bottom: 224,
        fail_word_extent: false,
        bogus_fetched: None,
        override_word_rect: None,
        ranges: RefCell::new(HashMap::new()),
    });
    let probed = super::probe_caret(0, &doc_context(&store), None, &correction_state, false);
    assert!(!probed.stale_correction);
    // "格试" starts at UTF-16 index 2 -> left = 100 + 2 * 20 = 140.
    assert_eq!(probed.correction_anchor, Some((140, 200, 224)));

    // 2) Live text changed before caret: marks stale_correction so panel stays hidden.
    let changed_text: Vec<u16> = "前缀格式文本".encode_utf16().collect();
    let stale_store = Rc::new(DocStore {
        cursor: changed_text.len(),
        utf16: changed_text,
        char_width: 20,
        origin_x: 100,
        line_top: 200,
        line_bottom: 224,
        fail_word_extent: false,
        bogus_fetched: None,
        override_word_rect: None,
        ranges: RefCell::new(HashMap::new()),
    });
    let stale = super::probe_caret(0, &doc_context(&stale_store), None, &correction_state, false);
    assert!(stale.stale_correction);
    assert_eq!(stale.correction_anchor, None);

    // 3) Host fails GetTextExt for multi-char word range: falls back to estimated left shift.
    let fallback_text: Vec<u16> = "前缀格试文本".encode_utf16().collect();
    let fallback_store = Rc::new(DocStore {
        cursor: fallback_text.len(),
        utf16: fallback_text,
        char_width: 20,
        origin_x: 100,
        line_top: 200,
        line_bottom: 224,
        fail_word_extent: true,
        bogus_fetched: None,
        override_word_rect: None,
        ranges: RefCell::new(HashMap::new()),
    });
    let fallback =
        super::probe_caret(0, &doc_context(&fallback_store), None, &correction_state, false);
    assert!(!fallback.stale_correction);
    let (fx, ftop, fbot) = fallback.correction_anchor.expect("estimated fallback anchor");
    assert_eq!((ftop, fbot), (200, 224));
    assert!(fx < fallback.position.unwrap().0);

    // 4) F4: fewer chars before caret than `replace_tail` marks stale_correction.
    let short_text: Vec<u16> = "格式".encode_utf16().collect();
    let short_store = Rc::new(DocStore {
        cursor: short_text.len(),
        utf16: short_text,
        char_width: 20,
        origin_x: 100,
        line_top: 200,
        line_bottom: 224,
        fail_word_extent: false,
        bogus_fetched: None,
        override_word_rect: None,
        ranges: RefCell::new(HashMap::new()),
    });
    let short_probe =
        super::probe_caret(0, &doc_context(&short_store), None, &correction_state, false);
    assert!(short_probe.stale_correction);
    assert_eq!(short_probe.correction_anchor, None);

    // 5) F2: buggy host reporting fetched > 256 does not panic and leaves plain caret.
    let bogus_text: Vec<u16> = "前缀格试文本".encode_utf16().collect();
    let bogus_store = Rc::new(DocStore {
        cursor: bogus_text.len(),
        utf16: bogus_text,
        char_width: 20,
        origin_x: 100,
        line_top: 200,
        line_bottom: 224,
        fail_word_extent: false,
        bogus_fetched: Some(300),
        override_word_rect: None,
        ranges: RefCell::new(HashMap::new()),
    });
    let bogus_probe =
        super::probe_caret(0, &doc_context(&bogus_store), None, &correction_state, false);
    assert!(!bogus_probe.stale_correction);
    assert_eq!(bogus_probe.position, Some((220, 224)));
    assert_eq!(bogus_probe.correction_anchor, None);

    // 6) F5: wrong word on previous wrapped line (rect.left > caret_x, rect.top < caret_top) is accepted.
    let wrapped_text: Vec<u16> = "前缀格试文本".encode_utf16().collect();
    let wrapped_store = Rc::new(DocStore {
        cursor: wrapped_text.len(),
        utf16: wrapped_text,
        char_width: 10,
        origin_x: 80,
        line_top: 228,
        line_bottom: 252,
        fail_word_extent: false,
        bogus_fetched: None,
        override_word_rect: Some(RECT {
            left: 400,
            top: 200,
            right: 440,
            bottom: 224,
        }),
        ranges: RefCell::new(HashMap::new()),
    });
    let wrapped_probe =
        super::probe_caret(0, &doc_context(&wrapped_store), None, &correction_state, false);
    assert!(!wrapped_probe.stale_correction);
    assert_eq!(wrapped_probe.position, Some((140, 252)));
    assert_eq!(wrapped_probe.correction_anchor, Some((400, 200, 224)));
}

struct RealDocStore {
    utf16: RefCell<Vec<u16>>,
    selection: Cell<(usize, usize)>,
    origin_x: Cell<i32>,
    char_width: i32,
    line_top: i32,
    line_bottom: i32,
    fail_get_selection: bool,
    fail_shift_start: bool,
    fail_get_text: bool,
    empty_get_text: bool,
    bogus_fetched: Option<u32>,
    fail_set_text: bool,
    fail_extent: Cell<bool>,
    set_text_calls: Cell<usize>,
    ranges: RefCell<HashMap<usize, (usize, usize)>>,
}

impl RealDocStore {
    fn new_raw(text: &str, selection: (usize, usize)) -> Self {
        Self {
            utf16: RefCell::new(text.encode_utf16().collect()),
            selection: Cell::new(selection),
            origin_x: Cell::new(100),
            char_width: 20,
            line_top: 200,
            line_bottom: 224,
            fail_get_selection: false,
            fail_shift_start: false,
            fail_get_text: false,
            empty_get_text: false,
            bogus_fetched: None,
            fail_set_text: false,
            fail_extent: Cell::new(false),
            set_text_calls: Cell::new(0),
            ranges: RefCell::new(HashMap::new()),
        }
    }

    fn new(text: &str, selection: (usize, usize)) -> Rc<Self> {
        Rc::new(Self::new_raw(text, selection))
    }

    fn text(&self) -> String {
        String::from_utf16_lossy(&self.utf16.borrow())
    }

    fn context(self: &Rc<Self>) -> ITfContext {
        RealDocContext {
            store: Rc::clone(self),
            view: RealDocView {
                store: Rc::clone(self),
            }
            .into(),
        }
        .into()
    }
}

#[implement(ITfRange)]
struct RealDocRange {
    store: Rc<RealDocStore>,
    start: Cell<usize>,
    end: Cell<usize>,
    raw_key: Rc<Cell<usize>>,
}

impl Drop for RealDocRange {
    fn drop(&mut self) {
        self.store.ranges.borrow_mut().remove(&self.raw_key.get());
    }
}

fn make_real_doc_range(store: &Rc<RealDocStore>, start: usize, end: usize) -> ITfRange {
    let raw_key = Rc::new(Cell::new(0usize));
    let range: ITfRange = RealDocRange {
        store: Rc::clone(store),
        start: Cell::new(start),
        end: Cell::new(end),
        raw_key: Rc::clone(&raw_key),
    }
    .into();
    let key = range.as_raw() as usize;
    raw_key.set(key);
    store.ranges.borrow_mut().insert(key, (start, end));
    range
}

impl ITfRange_Impl for RealDocRange_Impl {
    fn ShiftStart(
        &self,
        _ec: u32,
        requested: i32,
        shifted: *mut i32,
        _halt: *const TF_HALTCOND,
    ) -> Result<()> {
        if self.store.fail_shift_start {
            return Err(E_NOTIMPL.into());
        }
        let doc_len = self.store.utf16.borrow().len() as isize;
        let cur = self.start.get() as isize;
        let next = (cur + requested as isize).clamp(0, doc_len) as usize;
        let actual = next as i32 - self.start.get() as i32;
        self.start.set(next);
        if self.end.get() < next {
            self.end.set(next);
        }
        self.store
            .ranges
            .borrow_mut()
            .insert(self.raw_key.get(), (self.start.get(), self.end.get()));
        unsafe {
            *shifted = actual;
        }
        Ok(())
    }

    fn ShiftEnd(
        &self,
        _ec: u32,
        requested: i32,
        shifted: *mut i32,
        _halt: *const TF_HALTCOND,
    ) -> Result<()> {
        let doc_len = self.store.utf16.borrow().len() as isize;
        let cur = self.end.get() as isize;
        let next = (cur + requested as isize).clamp(0, doc_len) as usize;
        let actual = next as i32 - self.end.get() as i32;
        self.end.set(next);
        if self.start.get() > next {
            self.start.set(next);
        }
        self.store
            .ranges
            .borrow_mut()
            .insert(self.raw_key.get(), (self.start.get(), self.end.get()));
        unsafe {
            *shifted = actual;
        }
        Ok(())
    }

    fn IsEmpty(&self, _ec: u32) -> Result<BOOL> {
        Ok(BOOL::from(self.start.get() == self.end.get()))
    }

    fn Collapse(&self, _ec: u32, anchor: TfAnchor) -> Result<()> {
        if anchor == TF_ANCHOR_START {
            self.end.set(self.start.get());
        } else {
            self.start.set(self.end.get());
        }
        self.store
            .ranges
            .borrow_mut()
            .insert(self.raw_key.get(), (self.start.get(), self.end.get()));
        Ok(())
    }

    fn Clone(&self) -> Result<ITfRange> {
        Ok(make_real_doc_range(
            &self.store,
            self.start.get(),
            self.end.get(),
        ))
    }

    fn GetText(
        &self,
        _ec: u32,
        _flags: u32,
        text: PWSTR,
        max: u32,
        count: *mut u32,
    ) -> Result<()> {
        if self.store.fail_get_text {
            return Err(E_FAIL.into());
        }
        if self.store.empty_get_text {
            unsafe {
                *count = 0;
            }
            return Ok(());
        }
        let buf = self.store.utf16.borrow();
        let start = self.start.get().min(buf.len());
        let end = self.end.get().min(buf.len()).max(start);
        let slice = &buf[start..end];
        let n = slice.len().min(max as usize);
        unsafe {
            std::ptr::copy_nonoverlapping(slice.as_ptr(), text.0, n);
            *count = self.store.bogus_fetched.unwrap_or(n as u32);
        }
        Ok(())
    }

    fn SetText(&self, _ec: u32, _flags: u32, text: &PCWSTR, count: i32) -> Result<()> {
        self.store
            .set_text_calls
            .set(self.store.set_text_calls.get() + 1);
        if self.store.fail_set_text {
            return Err(E_FAIL.into());
        }
        let replacement: Vec<u16> = unsafe {
            if count >= 0 {
                let raw = std::slice::from_raw_parts(text.0, count as usize);
                raw.iter()
                    .copied()
                    .take_while(|&u| u != 0)
                    .collect()
            } else {
                text.as_wide().to_vec()
            }
        };
        let mut buf = self.store.utf16.borrow_mut();
        let start = self.start.get().min(buf.len());
        let end = self.end.get().min(buf.len()).max(start);
        buf.splice(start..end, replacement.iter().copied());
        let new_end = start + replacement.len();
        self.start.set(start);
        self.end.set(new_end);
        self.store
            .ranges
            .borrow_mut()
            .insert(self.raw_key.get(), (start, new_end));
        Ok(())
    }

    unimplemented_methods! {
        fn GetFormattedText(&self, ec: u32) -> IDataObject;
        fn GetEmbedded(&self, ec: u32, service: *const GUID, iid: *const GUID) -> IUnknown;
        fn InsertEmbedded(&self, ec: u32, flags: u32, data: Option<&IDataObject>) -> ();
        fn ShiftStartToRange(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> ();
        fn ShiftEndToRange(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> ();
        fn ShiftStartRegion(&self, ec: u32, direction: TfShiftDir) -> BOOL;
        fn ShiftEndRegion(&self, ec: u32, direction: TfShiftDir) -> BOOL;
        fn IsEqualStart(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> BOOL;
        fn IsEqualEnd(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> BOOL;
        fn CompareStart(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> i32;
        fn CompareEnd(&self, ec: u32, range: Option<&ITfRange>, anchor: TfAnchor) -> i32;
        fn AdjustForInsert(&self, ec: u32, count: u32) -> BOOL;
        fn GetGravity(&self, start: *mut TfGravity, end: *mut TfGravity) -> ();
        fn SetGravity(&self, ec: u32, start: TfGravity, end: TfGravity) -> ();
        fn GetContext(&self) -> ITfContext;
    }
}

#[implement(ITfContextView)]
struct RealDocView {
    store: Rc<RealDocStore>,
}

impl ITfContextView_Impl for RealDocView_Impl {
    fn GetTextExt(
        &self,
        _ec: u32,
        range: Option<&ITfRange>,
        rect: *mut RECT,
        clipped: *mut BOOL,
    ) -> Result<()> {
        if self.store.fail_extent.get() {
            return Err(E_FAIL.into());
        }
        let range = range.unwrap();
        let (start, end) = self
            .store
            .ranges
            .borrow()
            .get(&(range.as_raw() as usize))
            .copied()
            .unwrap_or_else(|| self.store.selection.get());
        unsafe {
            *rect = RECT {
                left: self.store.origin_x.get() + start as i32 * self.store.char_width,
                top: self.store.line_top,
                right: self.store.origin_x.get() + end as i32 * self.store.char_width,
                bottom: self.store.line_bottom,
            };
            *clipped = BOOL::from(false);
        }
        Ok(())
    }

    fn GetWnd(&self) -> Result<HWND> {
        Ok(HWND(1usize as *mut _))
    }

    fn GetScreenExt(&self) -> Result<RECT> {
        Err(E_NOTIMPL.into())
    }

    unimplemented_methods! {
        fn GetRangeFromPoint(&self, ec: u32, point: *const POINT, flags: u32) -> ITfRange;
    }
}

#[implement(ITfContext)]
struct RealDocContext {
    store: Rc<RealDocStore>,
    view: ITfContextView,
}

impl ITfContext_Impl for RealDocContext_Impl {
    fn GetSelection(
        &self,
        _ec: u32,
        index: u32,
        count: u32,
        selection: *mut TF_SELECTION,
        fetched: *mut u32,
    ) -> Result<()> {
        assert_eq!(index, TF_DEFAULT_SELECTION);
        assert!(count > 0);
        if self.store.fail_get_selection {
            return Err(E_FAIL.into());
        }
        let (start, end) = self.store.selection.get();
        let range = make_real_doc_range(&self.store, start, end);
        unsafe {
            *selection = TF_SELECTION {
                range: ManuallyDrop::new(Some(range)),
                style: TF_SELECTIONSTYLE {
                    ase: TF_AE_END,
                    fInterimChar: BOOL(0),
                },
            };
            *fetched = 1;
        }
        Ok(())
    }

    fn SetSelection(&self, _ec: u32, count: u32, selection: *const TF_SELECTION) -> Result<()> {
        if count > 0 {
            let sel = unsafe { &*selection };
            if let Some(range) = sel.range.as_ref() {
                if let Some(&span) = self
                    .store
                    .ranges
                    .borrow()
                    .get(&(range.as_raw() as usize))
                {
                    self.store.selection.set(span);
                }
            }
        }
        Ok(())
    }

    fn GetActiveView(&self) -> Result<ITfContextView> {
        Ok(self.view.clone())
    }

    unimplemented_methods! {
        fn RequestEditSession(&self, tid: u32, session: Option<&ITfEditSession>, flags: TF_CONTEXT_EDIT_CONTEXT_FLAGS) -> HRESULT;
        fn InWriteSession(&self, tid: u32) -> BOOL;
        fn GetStart(&self, ec: u32) -> ITfRange;
        fn GetEnd(&self, ec: u32) -> ITfRange;
        fn EnumViews(&self) -> IEnumTfContextViews;
        fn GetStatus(&self) -> TS_STATUS;
        fn GetProperty(&self, guid: *const GUID) -> ITfProperty;
        fn GetAppProperty(&self, guid: *const GUID) -> ITfReadOnlyProperty;
        fn TrackProperties(&self, props: *const *const GUID, count: u32, app_props: *const *const GUID, app_count: u32) -> ITfReadOnlyProperty;
        fn EnumProperties(&self) -> IEnumTfProperties;
        fn GetDocumentMgr(&self) -> ITfDocumentMgr;
        fn CreateRangeBackup(&self, ec: u32, range: Option<&ITfRange>) -> ITfRangeBackup;
    }
}

#[test]
fn try_replace_surrounding_tsf_verifies_text_and_never_falls_back_on_readable_doc() {
    use crate::panel_placement::SurroundingReplaceOutcome;

    let mut correction_state = ImeState::empty();
    correction_state.prediction = true;
    correction_state.candidates = vec![keytao_core::Candidate {
        text: "格式文本".into(),
        replace: Some("格试".into()),
        replace_tail: Some("格试文本".into()),
        ..Default::default()
    }];

    // 1) Matching text before collapsed caret replaces in-place via SetText.
    let doc = RealDocStore::new("前缀格试文本", (6, 6));
    let ctx = doc.context();
    assert_eq!(
        super::try_replace_surrounding_tsf(0, &ctx, 4, 1, Some("格试文本"), "式文本"),
        SurroundingReplaceOutcome::Replaced
    );
    assert_eq!(doc.text(), "前缀格式文本");
    assert_eq!(doc.selection.get(), (6, 6));
    assert_eq!(doc.set_text_calls.get(), 1);

    // 2) F2 regression: shorter text before caret ("XY") is Aborted (never NoHostText -> never Backspaces).
    let short_doc = RealDocStore::new("XY", (2, 2));
    let short_ctx = short_doc.context();
    assert_eq!(
        super::try_replace_surrounding_tsf(0, &short_ctx, 4, 1, Some("格试文本"), "式文本"),
        SurroundingReplaceOutcome::Aborted
    );
    assert_eq!(short_doc.text(), "XY");
    assert_eq!(short_doc.set_text_calls.get(), 0);
    // Shared classification: probe_correction_word_rect also marks it stale.
    assert!(super::probe_caret(0, &short_ctx, None, &correction_state, false).stale_correction);

    // 3) Caret at document start (0 chars before, text following) is Aborted (never NoHostText).
    let start_doc = RealDocStore::new("格试文本", (0, 0));
    let start_ctx = start_doc.context();
    assert_eq!(
        super::try_replace_surrounding_tsf(0, &start_ctx, 4, 1, Some("格试文本"), "式文本"),
        SurroundingReplaceOutcome::Aborted
    );
    assert_eq!(start_doc.text(), "格试文本");
    assert_eq!(start_doc.set_text_calls.get(), 0);
    assert!(super::probe_caret(0, &start_ctx, None, &correction_state, false).stale_correction);

    // 4) Non-empty user selection is Aborted without touching text.
    let sel_doc = RealDocStore::new("前缀格试文本", (2, 6));
    let sel_ctx = sel_doc.context();
    assert_eq!(
        super::try_replace_surrounding_tsf(0, &sel_ctx, 4, 1, Some("格试文本"), "式文本"),
        SurroundingReplaceOutcome::Aborted
    );
    assert_eq!(sel_doc.text(), "前缀格试文本");
    assert_eq!(sel_doc.set_text_calls.get(), 0);

    // 5) Different text before caret is Aborted.
    let mismatch_doc = RealDocStore::new("前缀格式文本", (6, 6));
    let mismatch_ctx = mismatch_doc.context();
    assert_eq!(
        super::try_replace_surrounding_tsf(0, &mismatch_ctx, 4, 1, Some("格试文本"), "式文本"),
        SurroundingReplaceOutcome::Aborted
    );
    assert_eq!(mismatch_doc.text(), "前缀格式文本");
    assert_eq!(mismatch_doc.set_text_calls.get(), 0);

    // 6) GetText error is never "verified" and never falls back to Backspaces.
    let mut err_doc = RealDocStore::new_raw("前缀格试文本", (6, 6));
    err_doc.fail_get_text = true;
    let err_doc = Rc::new(err_doc);
    let err_ctx = err_doc.context();
    assert_eq!(
        super::try_replace_surrounding_tsf(0, &err_ctx, 4, 1, Some("格试文本"), "式文本"),
        SurroundingReplaceOutcome::Aborted
    );
    assert_eq!(err_doc.set_text_calls.get(), 0);

    // 7) GetText returning 0 units is never "verified".
    let mut empty_read = RealDocStore::new_raw("前缀格试文本", (6, 6));
    empty_read.empty_get_text = true;
    let empty_read = Rc::new(empty_read);
    let empty_read_ctx = empty_read.context();
    assert_eq!(
        super::try_replace_surrounding_tsf(0, &empty_read_ctx, 4, 1, Some("格试文本"), "式文本"),
        SurroundingReplaceOutcome::Aborted
    );
    assert_eq!(empty_read.set_text_calls.get(), 0);

    // 8) Corrupt GetText length (> buffer) is never "verified" and does not panic.
    let mut bogus_read = RealDocStore::new_raw("前缀格试文本", (6, 6));
    bogus_read.bogus_fetched = Some(300);
    let bogus_read = Rc::new(bogus_read);
    let bogus_read_ctx = bogus_read.context();
    assert_eq!(
        super::try_replace_surrounding_tsf(0, &bogus_read_ctx, 4, 1, Some("格试文本"), "式文本"),
        SurroundingReplaceOutcome::Aborted
    );
    assert_eq!(bogus_read.set_text_calls.get(), 0);

    // 9) Failed SetText returns Aborted (never NoHostText -> never Backspaces afterwards).
    let mut fail_set = RealDocStore::new_raw("前缀格试文本", (6, 6));
    fail_set.fail_set_text = true;
    let fail_set = Rc::new(fail_set);
    let fail_set_ctx = fail_set.context();
    assert_eq!(
        super::try_replace_surrounding_tsf(0, &fail_set_ctx, 4, 1, Some("格试文本"), "式文本"),
        SurroundingReplaceOutcome::Aborted
    );
    assert_eq!(fail_set.set_text_calls.get(), 1);
    assert_eq!(fail_set.text(), "前缀格试文本");

    // 10) Missing expected_original is Aborted without reading/writing.
    let no_orig = RealDocStore::new("前缀格试文本", (6, 6));
    let no_orig_ctx = no_orig.context();
    assert_eq!(
        super::try_replace_surrounding_tsf(0, &no_orig_ctx, 4, 0, None, "格式文本"),
        SurroundingReplaceOutcome::Aborted
    );
    assert_eq!(no_orig.set_text_calls.get(), 0);
}

#[test]
fn no_text_host_allows_fallback_only_when_caret_is_known_unmoved_and_same_session() {
    use crate::panel_placement::{
        allows_no_text_fallback, CaretMeasurementSource, ShownCorrectionAnchor,
        SurroundingReplaceOutcome,
    };

    // Empty stub host (Chromium/Electron/WeChat/Flutter/terminal) returns NoHostText.
    let stub = RealDocStore::new("", (0, 0));
    let ctx = stub.context();
    let outcome = super::try_replace_surrounding_tsf(0, &ctx, 4, 1, Some("格试文本"), "式文本");
    assert_eq!(outcome, SurroundingReplaceOutcome::NoHostText);

    // Also when ShiftStart or GetSelection is unimplemented by the host.
    let mut no_shift = RealDocStore::new_raw("", (0, 0));
    no_shift.fail_shift_start = true;
    assert_eq!(
        super::try_replace_surrounding_tsf(
            0,
            &Rc::new(no_shift).context(),
            4,
            1,
            Some("格试文本"),
            "式文本"
        ),
        SurroundingReplaceOutcome::NoHostText
    );
    let mut no_sel = RealDocStore::new_raw("", (0, 0));
    no_sel.fail_get_selection = true;
    assert_eq!(
        super::try_replace_surrounding_tsf(
            0,
            &Rc::new(no_sel).context(),
            4,
            1,
            Some("格试文本"),
            "式文本"
        ),
        SurroundingReplaceOutcome::NoHostText
    );

    // Record live Probe caret when card is shown.
    let initial = super::probe_caret(0, &ctx, None, &ImeState::empty(), false);
    let initial_caret = initial
        .position
        .map(|(x, y)| (CaretMeasurementSource::Probe, x, initial.line_top.unwrap_or(y), y));
    assert_eq!(
        initial_caret,
        Some((CaretMeasurementSource::Probe, 100, 200, 224))
    );
    let shown = ShownCorrectionAnchor {
        context_raw: ctx.as_raw() as usize,
        owner_hwnd: initial.owner_hwnd.0 as usize,
        focus_hwnd: 0x3000,
        input_generation: 5,
        caret: initial_caret,
    };

    // Unmoved caret in same context, keyboard-focus HWND, and generation -> allowed.
    let re_probe = super::probe_caret(0, &ctx, None, &ImeState::empty(), false);
    let same_caret = re_probe
        .position
        .map(|(x, y)| (CaretMeasurementSource::Probe, x, re_probe.line_top.unwrap_or(y), y));
    assert!(allows_no_text_fallback(
        outcome,
        Some(shown),
        ctx.as_raw() as usize,
        0x3000,
        5,
        same_caret,
    ));

    // Finding 7: different keyboard-focus HWND (or 0) -> blocked even at identical coordinates.
    assert!(!allows_no_text_fallback(
        outcome,
        Some(shown),
        ctx.as_raw() as usize,
        0x3001,
        5,
        same_caret,
    ));
    assert!(!allows_no_text_fallback(
        outcome,
        Some(shown),
        ctx.as_raw() as usize,
        0,
        5,
        same_caret,
    ));

    // Caret moved (e.g. mouse click) -> blocked.
    stub.origin_x.set(160);
    let moved_probe = super::probe_caret(0, &ctx, None, &ImeState::empty(), false);
    let moved_caret = moved_probe.position.map(|(x, y)| {
        (
            CaretMeasurementSource::Probe,
            x,
            moved_probe.line_top.unwrap_or(y),
            y,
        )
    });
    assert!(!allows_no_text_fallback(
        outcome,
        Some(shown),
        ctx.as_raw() as usize,
        0x3000,
        5,
        moved_caret,
    ));

    // Unknown caret at accept time -> counts as moved -> blocked.
    stub.origin_x.set(100);
    stub.fail_extent.set(true);
    let unknown_probe = super::probe_caret(0, &ctx, None, &ImeState::empty(), false);
    assert_eq!(unknown_probe.position, None);
    assert!(!allows_no_text_fallback(
        outcome,
        Some(shown),
        ctx.as_raw() as usize,
        0x3000,
        5,
        None,
    ));

    // Focus/context or input_generation change -> blocked.
    stub.fail_extent.set(false);
    assert!(!allows_no_text_fallback(
        outcome,
        Some(shown),
        ctx.as_raw() as usize,
        0x3000,
        6,
        same_caret,
    ));
    assert!(!allows_no_text_fallback(
        outcome,
        Some(shown),
        (ctx.as_raw() as usize).wrapping_add(8),
        0x3000,
        5,
        same_caret,
    ));
}

#[implement(ITfComposition)]
struct MockAnchorComposition {
    range: ITfRange,
}

impl ITfComposition_Impl for MockAnchorComposition_Impl {
    fn GetRange(&self) -> Result<ITfRange> {
        Ok(self.range.clone())
    }

    unimplemented_methods! {
        fn ShiftStart(&self, ec: u32, start: Option<&ITfRange>) -> ();
        fn ShiftEnd(&self, ec: u32, end: Option<&ITfRange>) -> ();
        fn EndComposition(&self, ec: u32) -> ();
    }
}

#[test]
fn panel_anchor_probe_succeeds_before_finish_and_fails_after_finish() {
    use crate::panel_placement::{
        allows_no_text_fallback, CaretMeasurementSource, ShownCorrectionAnchor,
        SurroundingReplaceOutcome,
    };

    // Host whose selection fails GetSelection (so GetTextExt is only reachable
    // while `panel_anchor`'s empty composition is still active).
    let mut store = RealDocStore::new_raw("", (0, 0));
    store.fail_get_selection = true;
    let store = Rc::new(store);
    let ctx = store.context();
    let anchor_range = make_real_doc_range(&store, 0, 0);
    let anchor_comp: ITfComposition = MockAnchorComposition {
        range: anchor_range,
    }
    .into();

    // Shown with active panel_anchor composition -> Probe succeeds.
    let shown_probe = super::probe_caret(0, &ctx, Some(&anchor_comp), &ImeState::empty(), false);
    let shown_caret = shown_probe.position.map(|(x, y)| {
        (
            CaretMeasurementSource::Probe,
            x,
            shown_probe.line_top.unwrap_or(y),
            y,
        )
    });
    assert_eq!(
        shown_caret,
        Some((CaretMeasurementSource::Probe, 100, 200, 224))
    );
    let shown = ShownCorrectionAnchor {
        context_raw: ctx.as_raw() as usize,
        owner_hwnd: shown_probe.owner_hwnd.0 as usize,
        focus_hwnd: 0x3000,
        input_generation: 3,
        caret: shown_caret,
    };

    // Re-probing BEFORE finish_panel_anchor (with composition still present) matches.
    let before_finish = super::probe_caret(0, &ctx, Some(&anchor_comp), &ImeState::empty(), false);
    let before_caret = before_finish.position.map(|(x, y)| {
        (
            CaretMeasurementSource::Probe,
            x,
            before_finish.line_top.unwrap_or(y),
            y,
        )
    });
    assert!(allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        Some(shown),
        ctx.as_raw() as usize,
        0x3000,
        3,
        before_caret,
    ));

    // Re-probing AFTER finish_panel_anchor (composition = None) returns None and would abort.
    let after_finish = super::probe_caret(0, &ctx, None, &ImeState::empty(), false);
    assert_eq!(after_finish.position, None);
    assert!(!allows_no_text_fallback(
        SurroundingReplaceOutcome::NoHostText,
        Some(shown),
        ctx.as_raw() as usize,
        0x3000,
        3,
        None,
    ));
}
