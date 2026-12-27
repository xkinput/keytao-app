//! Read a custom caret exposed through MSAA or UI Automation without reading document text.
//!
//! Call only after releasing TSF edit locks and all `TsfState` borrows:
//! `AccessibleObjectFromWindow`, `accLocation`, and UIA providers can call back into the host.
//! https://devblogs.microsoft.com/oldnewthing/20260108-00/?p=111973

use std::{cell::Cell, mem::MaybeUninit, sync::OnceLock};

use windows::{
    core::{s, w, Interface, HRESULT, VARIANT},
    Win32::{
        Foundation::{BOOL, HWND, POINT, RECT, S_OK},
        System::{
            Com::{CoCreateInstance, CLSCTX_INPROC_SERVER, SAFEARRAY},
            LibraryLoader::{GetModuleHandleW, GetProcAddress},
            Ole::{
                SafeArrayAccessData, SafeArrayDestroy, SafeArrayGetLBound, SafeArrayGetUBound,
                SafeArrayUnaccessData,
            },
            Threading::{GetCurrentProcessId, GetCurrentThreadId},
        },
        UI::{
            Accessibility::{
                AccessibleObjectFromWindow, CUIAutomation, IAccessible, IUIAutomation,
                IUIAutomationTextPattern2, IUIAutomationTextRange, TextUnit_Character,
                UIA_TextPattern2Id,
            },
            HiDpi::{DPI_AWARENESS_CONTEXT, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2},
            WindowsAndMessaging::{
                GetAncestor, GetForegroundWindow, GetGUIThreadInfo, GetSystemMetrics,
                GetWindowThreadProcessId, IsIconic, IsWindow, IsWindowVisible, CHILDID_SELF,
                GA_ROOT, GA_ROOTOWNER, GUITHREADINFO, OBJID_CARET, SM_CXVIRTUALSCREEN,
                SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN,
            },
        },
    },
};

thread_local! {
    static QUERY_IN_PROGRESS: Cell<bool> = const { Cell::new(false) };
}

struct QueryGuard;

impl QueryGuard {
    fn enter() -> Option<Self> {
        QUERY_IN_PROGRESS.with(|active| {
            if active.replace(true) {
                None
            } else {
                Some(Self)
            }
        })
    }
}

impl Drop for QueryGuard {
    fn drop(&mut self) {
        QUERY_IN_PROGRESS.with(|active| active.set(false));
    }
}

/// Return the focused control's caret rectangle in the host window's screen coordinates.
///
/// The caller must not hold a document edit lock or a `TsfState` borrow. This
/// does not activate a window, change focus, or read the control's text.
pub(crate) fn accessible_caret_rect(owner_hwnd: HWND) -> Option<RECT> {
    let _guard = QueryGuard::enter()?;
    let focus = validated_focus(owner_hwnd)?;
    let screen = virtual_screen_bounds()?;
    let physical = query_accessible_location(focus, &screen, || {
        validated_focus(owner_hwnd) == Some(focus)
    })
    .or_else(|| {
        query_uia_caret_location(focus, &screen, || {
            validated_focus(owner_hwnd) == Some(focus)
        })
    })?;
    // Releasing the accessibility object can also reenter. Its lifetime ends
    // inside the query helpers, before this final focus check.
    if validated_focus(owner_hwnd) != Some(focus) {
        return None;
    }
    Some(physical_rect_to_window_logical(focus, physical))
}

fn shares_root_or_owner(first: HWND, second: HWND) -> bool {
    if first.0.is_null() || second.0.is_null() {
        return false;
    }
    unsafe {
        let first_root = GetAncestor(first, GA_ROOT);
        let second_root = GetAncestor(second, GA_ROOT);
        if !first_root.0.is_null() && first_root == second_root {
            return true;
        }
        let first_owner = GetAncestor(first, GA_ROOTOWNER);
        let second_owner = GetAncestor(second, GA_ROOTOWNER);
        !first_owner.0.is_null() && first_owner == second_owner
    }
}

fn validated_focus(owner: HWND) -> Option<HWND> {
    unsafe {
        let thread_id = GetCurrentThreadId();
        let process_id = GetCurrentProcessId();
        if !usable_window(owner) {
            return None;
        }
        let mut owner_process = 0;
        if GetWindowThreadProcessId(owner, Some(&mut owner_process)) == 0
            || owner_process != process_id
        {
            return None;
        }

        let mut info = GUITHREADINFO {
            cbSize: std::mem::size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        GetGUIThreadInfo(thread_id, &mut info).ok()?;
        let focus = if usable_window(info.hwndFocus) {
            info.hwndFocus
        } else {
            owner
        };
        let mut focus_process = 0;
        if !usable_window(focus)
            || GetWindowThreadProcessId(focus, Some(&mut focus_process)) == 0
            || focus_process != process_id
        {
            return None;
        }
        let root = GetAncestor(owner, GA_ROOT);
        if !usable_window(root)
            || !shares_root_or_owner(focus, owner)
            || !shares_root_or_owner(GetForegroundWindow(), owner)
        {
            return None;
        }
        Some(focus)
    }
}

unsafe fn usable_window(window: HWND) -> bool {
    !window.0.is_null()
        && IsWindow(window).as_bool()
        && IsWindowVisible(window).as_bool()
        && !IsIconic(window).as_bool()
}

type PhysicalToLogicalFn = unsafe extern "system" fn(HWND, *mut POINT) -> BOOL;
type SetThreadDpiAwarenessContextFn =
    unsafe extern "system" fn(DPI_AWARENESS_CONTEXT) -> DPI_AWARENESS_CONTEXT;

struct DynamicCaretDpiApis {
    physical_to_logical: Option<PhysicalToLogicalFn>,
    set_thread_dpi_awareness_context: Option<SetThreadDpiAwarenessContextFn>,
}

fn dynamic_caret_dpi_apis() -> &'static DynamicCaretDpiApis {
    static APIS: OnceLock<DynamicCaretDpiApis> = OnceLock::new();
    APIS.get_or_init(|| unsafe {
        let user32 = GetModuleHandleW(w!("user32.dll")).ok();
        let physical_to_logical = user32
            .and_then(|m| GetProcAddress(m, s!("PhysicalToLogicalPointForPerMonitorDPI")))
            .map(|p| std::mem::transmute::<_, PhysicalToLogicalFn>(p));
        let set_thread_dpi_awareness_context = user32
            .and_then(|m| GetProcAddress(m, s!("SetThreadDpiAwarenessContext")))
            .map(|p| std::mem::transmute::<_, SetThreadDpiAwarenessContextFn>(p));
        DynamicCaretDpiApis {
            physical_to_logical,
            set_thread_dpi_awareness_context,
        }
    })
}

/// Convert physical screen coordinates (MSAA/UIA) into the host window's DPI coordinate space.
fn physical_rect_to_window_logical(window: HWND, rect: RECT) -> RECT {
    let Some(convert) = dynamic_caret_dpi_apis().physical_to_logical else {
        return rect;
    };
    unsafe {
        let mut top_left = POINT {
            x: rect.left,
            y: rect.top,
        };
        let mut bottom_right = POINT {
            x: rect.right,
            y: rect.bottom,
        };
        if convert(window, &mut top_left).as_bool()
            && convert(window, &mut bottom_right).as_bool()
            && bottom_right.x >= top_left.x
            && bottom_right.y > top_left.y
        {
            return RECT {
                left: top_left.x,
                top: top_left.y,
                right: bottom_right.x,
                bottom: bottom_right.y,
            };
        }
    }
    rect
}

struct PhysicalGeometryGuard(Option<DPI_AWARENESS_CONTEXT>);

impl PhysicalGeometryGuard {
    fn enter() -> Option<Self> {
        let Some(set_context) = dynamic_caret_dpi_apis().set_thread_dpi_awareness_context else {
            // Windows 7 / 8.1 lacks per-thread DPI awareness context; system metrics
            // already match MSAA/UIA coordinates in the host's DPI space.
            return Some(Self(None));
        };
        let previous = unsafe { set_context(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
        if previous.0.is_null() {
            None
        } else {
            Some(Self(Some(previous)))
        }
    }
}

impl Drop for PhysicalGeometryGuard {
    fn drop(&mut self) {
        if let (Some(previous), Some(set_context)) = (
            self.0,
            dynamic_caret_dpi_apis().set_thread_dpi_awareness_context,
        ) {
            unsafe {
                set_context(previous);
            }
        }
    }
}

fn virtual_screen_bounds() -> Option<RECT> {
    // MSAA and UIA return physical screen coordinates. Query matching bounds even
    // in a DPI-unaware host, and restore its thread context on every return path.
    // This scope contains only geometry queries: it ends before any COM call can
    // enter the host's code under a changed DPI awareness context.
    let _physical_geometry = PhysicalGeometryGuard::enter()?;
    unsafe {
        let left = GetSystemMetrics(SM_XVIRTUALSCREEN);
        let top = GetSystemMetrics(SM_YVIRTUALSCREEN);
        let width = GetSystemMetrics(SM_CXVIRTUALSCREEN);
        let height = GetSystemMetrics(SM_CYVIRTUALSCREEN);
        if width <= 0 || height <= 0 {
            return None;
        }
        Some(RECT {
            left,
            top,
            right: left.checked_add(width)?,
            bottom: top.checked_add(height)?,
        })
    }
}

fn query_accessible_location(
    focus: HWND,
    screen: &RECT,
    still_focused: impl FnOnce() -> bool,
) -> Option<RECT> {
    unsafe {
        let mut raw = std::ptr::null_mut();
        let result =
            AccessibleObjectFromWindow(focus, OBJID_CARET.0 as u32, &IAccessible::IID, &mut raw);
        // Own any returned interface even if a broken provider also fails.
        let accessible = (!raw.is_null()).then(|| IAccessible::from_raw(raw));
        result.ok()?;
        let accessible = accessible?;
        if !still_focused() {
            return None;
        }
        location_from_query(screen, |child, left, top, width, height| {
            // The projection maps S_FALSE to Ok(()). Only S_OK confirms a
            // location, as in the Microsoft sample. CHILDID_SELF is VT_I4 and
            // owns no allocations when passed by value to the COM method.
            (Interface::vtable(&accessible).accLocation)(
                accessible.as_raw(),
                left,
                top,
                width,
                height,
                MaybeUninit::new(child.clone()),
            )
        })
    }
}

/// Modern Microsoft Word (`_WwG`), Office 365, and WinUI controls expose the
/// caret via `IUIAutomationTextPattern2::GetCaretRange` even when TSF
/// `GetTextExt` and legacy MSAA `OBJID_CARET` return nothing.
fn query_uia_caret_location(
    focus: HWND,
    screen: &RECT,
    still_focused: impl FnOnce() -> bool,
) -> Option<RECT> {
    unsafe {
        let automation: IUIAutomation =
            CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER).ok()?;
        let element = automation.ElementFromHandle(focus).ok()?;
        let pattern: IUIAutomationTextPattern2 =
            element.GetCurrentPatternAs(UIA_TextPattern2Id).ok()?;
        let mut is_active = BOOL::default();
        let range = pattern.GetCaretRange(&mut is_active).ok()?;
        if !is_active.as_bool() || !still_focused() {
            return None;
        }
        if let Some(rect) = uia_range_rect(&range, screen) {
            return Some(rect);
        }
        // At end-of-line/paragraph in Word, a degenerate range can return an
        // empty rectangle list until expanded to its enclosing character.
        let expanded = range.Clone().ok()?;
        expanded.ExpandToEnclosingUnit(TextUnit_Character).ok()?;
        let rect = uia_range_rect(&expanded, screen)?;
        Some(RECT {
            left: rect.left,
            top: rect.top,
            right: rect.left,
            bottom: rect.bottom,
        })
    }
}

unsafe fn uia_range_rect(range: &IUIAutomationTextRange, screen: &RECT) -> Option<RECT> {
    let array = range.GetBoundingRectangles().ok()?;
    let rect = extract_first_uia_rect(array, screen);
    let _ = SafeArrayDestroy(array);
    rect
}

unsafe fn extract_first_uia_rect(array: *mut SAFEARRAY, screen: &RECT) -> Option<RECT> {
    if array.is_null() {
        return None;
    }
    let lbound = SafeArrayGetLBound(array, 1).ok()?;
    let ubound = SafeArrayGetUBound(array, 1).ok()?;
    let count = ubound.checked_sub(lbound)?.checked_add(1)?;
    if count < 4 {
        return None;
    }
    let mut data_ptr = std::ptr::null_mut();
    SafeArrayAccessData(array, &mut data_ptr).ok()?;
    let result = if data_ptr.is_null() {
        None
    } else {
        let values = std::slice::from_raw_parts(data_ptr.cast::<f64>(), 4);
        rect_from_f64_xywh(screen, values[0], values[1], values[2], values[3])
    };
    let _ = SafeArrayUnaccessData(array);
    result
}

fn rect_from_f64_xywh(
    screen: &RECT,
    left: f64,
    top: f64,
    width: f64,
    height: f64,
) -> Option<RECT> {
    if !left.is_finite()
        || !top.is_finite()
        || !width.is_finite()
        || !height.is_finite()
        || width < 0.0
        || height <= 0.0
    {
        return None;
    }
    validate_screen_rect(
        screen,
        left.round() as i32,
        top.round() as i32,
        width.round() as i32,
        height.round() as i32,
    )
}

fn location_from_query(
    screen: &RECT,
    query: impl FnOnce(&VARIANT, &mut i32, &mut i32, &mut i32, &mut i32) -> HRESULT,
) -> Option<RECT> {
    let (mut left, mut top, mut width, mut height) = (0, 0, 0, 0);
    let child = VARIANT::from(CHILDID_SELF as i32);
    if query(&child, &mut left, &mut top, &mut width, &mut height) != S_OK {
        return None;
    }
    validate_screen_rect(screen, left, top, width, height)
}

fn validate_screen_rect(
    screen: &RECT,
    left: i32,
    top: i32,
    width: i32,
    height: i32,
) -> Option<RECT> {
    if width < 0 || height <= 0 || screen.right <= screen.left || screen.bottom <= screen.top {
        return None;
    }
    let rect = RECT {
        left,
        top,
        right: left.checked_add(width)?,
        bottom: top.checked_add(height)?,
    };
    // Preserve zero-width carets and negative coordinates on secondary monitors,
    // while rejecting off-screen, oversized, or overflowing provider output.
    (rect.left >= screen.left
        && rect.top >= screen.top
        && rect.right <= screen.right
        && rect.bottom <= screen.bottom)
        .then_some(rect)
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::Foundation::{E_FAIL, S_FALSE};

    const SCREEN: RECT = RECT {
        left: -1920,
        top: -1080,
        right: 1920,
        bottom: 1080,
    };

    fn location(hr: HRESULT, values: (i32, i32, i32, i32)) -> Option<RECT> {
        location_from_query(&SCREEN, |child, left, top, width, height| {
            assert_eq!(i32::try_from(child).unwrap(), CHILDID_SELF as i32);
            (*left, *top, *width, *height) = values;
            hr
        })
    }

    #[test]
    fn successful_msaa_location_preserves_screen_coordinates_and_zero_width() {
        let rect = location(S_OK, (-1200, -500, 0, 24)).unwrap();
        assert_eq!(
            (rect.left, rect.top, rect.right, rect.bottom),
            (-1200, -500, -1200, -476)
        );
        assert!(location(S_OK, (0, 0, 2, 24)).is_some());
    }

    #[test]
    fn uia_floating_point_bounds_are_validated_and_rounded() {
        let rect = rect_from_f64_xywh(&SCREEN, 420.4, 300.6, 0.0, 22.2).unwrap();
        assert_eq!((rect.left, rect.top, rect.right, rect.bottom), (420, 301, 420, 323));
        assert!(rect_from_f64_xywh(&SCREEN, f64::NAN, 100.0, 2.0, 20.0).is_none());
        assert!(rect_from_f64_xywh(&SCREEN, 100.0, 100.0, 2.0, 0.0).is_none());
        assert!(rect_from_f64_xywh(&SCREEN, 2000.0, 100.0, 2.0, 20.0).is_none());
    }

    #[test]
    fn failed_or_false_com_result_never_supplies_a_location() {
        for hr in [E_FAIL, S_FALSE] {
            assert!(location(hr, (100, 200, 2, 24)).is_none());
        }
    }

    #[test]
    fn malformed_and_overflowing_msaa_extents_are_rejected() {
        for values in [
            (100, 200, -1, 24),
            (100, 200, 2, 0),
            (100, 200, 2, -1),
            (i32::MAX, 200, 1, 24),
            (100, i32::MAX, 2, 1),
        ] {
            assert!(location(S_OK, values).is_none(), "{values:?}");
        }
    }

    #[test]
    fn off_screen_and_oversized_msaa_extents_are_rejected() {
        for values in [
            (-1921, 200, 2, 24),
            (100, -1081, 2, 24),
            (1920, 200, 2, 24),
            (100, 1070, 2, 24),
            (0, 0, 4000, 24),
            (0, 0, 2, 4000),
        ] {
            assert!(location(S_OK, values).is_none(), "{values:?}");
        }
    }

    #[test]
    fn query_guard_blocks_reentry_and_recovers_after_return() {
        let first = QueryGuard::enter().unwrap();
        assert!(QueryGuard::enter().is_none());
        assert!(QueryGuard::enter().is_none());
        drop(first);
        assert!(QueryGuard::enter().is_some());
    }
}
