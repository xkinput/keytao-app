//! Win32 candidate popup window.
//!
//! Mirrors the Linux panel: same BGRA buffer from panel.rs fed to
//! UpdateLayeredWindow instead of wl_shm / XCB image upload.
//!
//! Window style: WS_POPUP | WS_EX_LAYERED | WS_EX_TOPMOST |
//!               WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW
//! The candidate panel takes mouse input (clicking a candidate selects it)
//! without ever taking activation away from the host; the transient mode hint
//! adds WS_EX_TRANSPARENT so it stays click-through.

use std::{
    cell::{Cell, RefCell},
    collections::hash_map::DefaultHasher,
    fmt::{self, Debug, Write},
    hash::Hasher,
    rc::Rc,
    sync::{Arc, Mutex, OnceLock},
    time::{Duration, Instant},
};

use keytao_core::{
    runtime_log::{self, Level},
    ImeState,
};
use keytao_theme::{
    ai_card::{self, AiFocus},
    panel_hit::{PanelClick as PanelHit, PanelHitAreas},
    CandidatePanelModel, ResolvedImeTheme,
};
use windows::{
    core::{s, w, HRESULT, Result},
    Win32::{
        Foundation::{BOOL, COLORREF, HMODULE, HWND, LPARAM, LRESULT, POINT, RECT, SIZE, WPARAM},
        Graphics::Dwm::{
            DwmExtendFrameIntoClientArea, DwmSetWindowAttribute, DWMSBT_NONE,
            DWMWA_SYSTEMBACKDROP_TYPE,
        },
        Graphics::Gdi::{
            ClientToScreen, CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, GdiFlush,
            GetDC, GetDeviceCaps, GetMonitorInfoW, MonitorFromPoint, ReleaseDC, ScreenToClient,
            SelectObject, AC_SRC_ALPHA, AC_SRC_OVER, BITMAPINFO, BITMAPINFOHEADER, BI_RGB,
            BLENDFUNCTION, DIB_RGB_COLORS, HBITMAP, HDC, HGDIOBJ, HMONITOR, LOGPIXELSX,
            MONITORINFO, MONITOR_DEFAULTTONEAREST,
        },
        System::Com::{CoCreateInstance, CLSCTX_INPROC_SERVER},
        System::LibraryLoader::{GetModuleHandleW, GetProcAddress, LoadLibraryW},
        System::Threading::GetCurrentProcessId,
        UI::Accessibility::NotifyWinEvent,
        UI::Controls::{MARGINS, WM_MOUSELEAVE},
        UI::HiDpi::{MDT_EFFECTIVE_DPI, MONITOR_DPI_TYPE},
        UI::Input::KeyboardAndMouse::{TrackMouseEvent, TME_LEAVE, TRACKMOUSEEVENT},
        UI::Shell::{FrameworkInputPane, IFrameworkInputPane},
        UI::WindowsAndMessaging::{
            AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu,
            DestroyWindow, GetAncestor, GetSystemMetrics, GetWindow, GetWindowLongPtrW,
            GetWindowThreadProcessId, IsWindow, IsWindowVisible, KillTimer, PostMessageW,
            RegisterClassExW, SetTimer,
            SetWindowLongPtrW, SetWindowPos, ShowWindow, SystemParametersInfoW, TrackPopupMenuEx,
            UpdateLayeredWindowIndirect, CW_USEDEFAULT, EVENT_OBJECT_IME_CHANGE,
            EVENT_OBJECT_IME_HIDE, EVENT_OBJECT_IME_SHOW, GA_ROOT, GWL_EXSTYLE, GWLP_USERDATA,
            GW_HWNDPREV, HTCLIENT, HTTRANSPARENT, HWND_TOPMOST, MA_NOACTIVATE, MF_STRING,
            OBJID_CLIENT, SM_CMONITORS, SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN,
            SM_YVIRTUALSCREEN, SPI_GETCLIENTAREAANIMATION, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOSIZE,
            SWP_SHOWWINDOW, SW_HIDE, SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS, TPM_NONOTIFY,
            TPM_RETURNCMD, TPM_RIGHTBUTTON, ULW_ALPHA, UPDATELAYEREDWINDOWINFO, WM_APP,
            WM_DISPLAYCHANGE, WM_DPICHANGED, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_MOUSEACTIVATE,
            WM_MOUSEMOVE, WM_NCDESTROY, WM_NCHITTEST, WM_RBUTTONUP, WM_SETTINGCHANGE, WM_TIMER,
            WNDCLASSEXW, WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST,
            WS_EX_TRANSPARENT, WS_POPUP,
        },
    },
};

use crate::{
    globals::DLL_INSTANCE,
    guard,
    key_event_sink::{handle_panel_click, PanelClick},
    panel::{ai_focus_from_state, candidate_panel_model, PanelRenderer, RenderedPanel},
    panel_placement::{
        can_skip_panel_upload as placement_can_skip_upload, decide_raise_topmost,
        dirty_rect_for_blit, managed_window_timers, offset_hit_areas, offset_interactive_rects,
        plan_surface_frame, point_in_boxes, popup_placement, run_layered_upload,
        should_animate_loading_sparkle, should_start_card_entrance_for_parts, ComposingLoadingGate,
        LiveWindowTimers, PanelUploadSignature, PopupPlacement, ScreenPoint, ScreenRect,
        SurfaceFrame, SurfaceState, UploadGeometry, VisibleWindowAbove, CARET_RETRY_TIMER_ID,
        DEFERRED_KEY_TIMER_ID, DEPLOYMENT_HINT_TIMER_ID, PREDICTION_POLL_TIMER_ID,
        VOICE_MENU_START_TIMER_ID,
    },
    state::{append_diagnostic, current_theme, diagnostics_enabled, with_current_theme, WeakState},
};

const CLASS_NAME: &str = "KeyTaoCandidate\0";
const MODE_HINT_TIMER_ID: usize = 1;
const LAYOUT_REPOSITION_TIMER_ID: usize = 3;
const CARD_ENTRANCE_TIMER_ID: usize = 7;
const CHORD_REPEAT_TIMER_ID: usize = 9;
const PROBE_RETRY_TIMER_ID: usize = 10;
const IDLE_TRIM_TIMER_ID: usize = 11;
const IDLE_TRIM_DELAY_MS: u32 = 5_000;
const CARD_ENTRANCE_TICK_MS: u32 = 16;
const PENDING_IME_UI_MESSAGE: u32 = WM_APP + 0x4B;
const CLEAR_HOST_BACKDROP_MESSAGE: u32 = WM_APP + 0x4C;
const ENGINE_WAKE_MESSAGE: u32 = WM_APP + 0x4D;

/// Thread-safe handle used by warmup/reload workers and the pipe reaper to wake
/// the STA thread. All `PostMessageW` calls run under the same mutex that
/// `WM_NCDESTROY` acquires before user32 frees the HWND, preventing messages to
/// handles later recycled by another process.
#[derive(Default)]
pub(crate) struct EngineWakeHandle {
    gate: Mutex<crate::preserved_keys::EngineWakeGate>,
}

impl EngineWakeHandle {
    pub(crate) fn new() -> Self {
        Self::default()
    }

    pub(crate) fn activate(&self) {
        self.gate
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .activate();
    }

    pub(crate) fn deactivate(&self) {
        self.gate
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .deactivate();
    }

    pub(crate) fn attach_hwnd(&self, hwnd: HWND) {
        self.gate
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .attach_hwnd(hwnd.0 as isize, post_engine_wake_hwnd);
    }

    pub(crate) fn detach_hwnd(&self, hwnd: HWND) {
        self.gate
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .detach_hwnd(hwnd.0 as isize);
    }

    pub(crate) fn notify(&self) -> bool {
        self.gate
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .notify(post_engine_wake_hwnd)
    }
}

fn post_engine_wake_hwnd(hwnd_raw: isize) -> bool {
    if hwnd_raw == 0 {
        return false;
    }
    let hwnd = HWND(hwnd_raw as *mut _);
    unsafe {
        let mut pid = 0u32;
        let tid = GetWindowThreadProcessId(hwnd, Some(&mut pid));
        if tid == 0 || pid != GetCurrentProcessId() || !IsWindow(hwnd).as_bool() {
            return false;
        }
        PostMessageW(hwnd, ENGINE_WAKE_MESSAGE, WPARAM(0), LPARAM(0)).is_ok()
    }
}
const INPUT_PANE_VISIBLE_POLL_INTERVAL: Duration = Duration::from_millis(250);
const INPUT_PANE_HIDDEN_POLL_INTERVAL: Duration = Duration::from_secs(2);
const CARET_RETRY_DELAYS_MS: [u32; 5] = [16, 32, 64, 128, 256];

// Hash all fields of the derived model/theme Debug output without allocating
// a formatted string. These signatures are only compared within this process.
pub(crate) fn value_signature(value: &impl Debug) -> u64 {
    struct SignatureWriter(DefaultHasher);
    impl Write for SignatureWriter {
        fn write_str(&mut self, value: &str) -> fmt::Result {
            self.0.write(value.as_bytes());
            Ok(())
        }
    }
    let mut writer = SignatureWriter(DefaultHasher::new());
    let _ = write!(&mut writer, "{value:?}");
    writer.0.finish()
}

#[cfg(test)]
fn can_skip_panel_upload(
    visible: bool,
    previous: Option<PanelUploadSignature>,
    next: PanelUploadSignature,
) -> bool {
    placement_can_skip_upload(visible, false, previous, next)
}

pub(crate) fn caret_retry_delay_ms(completed_attempts: u8) -> Option<u32> {
    CARET_RETRY_DELAYS_MS
        .get(completed_attempts as usize)
        .copied()
}

fn class_name_wide() -> Vec<u16> {
    CLASS_NAME.encode_utf16().collect()
}

pub(crate) fn module_handle() -> HMODULE {
    DLL_INSTANCE
        .get()
        .map(|raw| HMODULE(*raw as _))
        .unwrap_or_else(|| unsafe { GetModuleHandleW(None).unwrap_or_default() })
}

type DisplayTopologySignature = (i32, i32, i32, i32, i32);

fn display_topology_signature() -> DisplayTopologySignature {
    unsafe {
        (
            GetSystemMetrics(SM_CMONITORS),
            GetSystemMetrics(SM_XVIRTUALSCREEN),
            GetSystemMetrics(SM_YVIRTUALSCREEN),
            GetSystemMetrics(SM_CXVIRTUALSCREEN),
            GetSystemMetrics(SM_CYVIRTUALSCREEN),
        )
    }
}

type GetDpiForWindowFn = unsafe extern "system" fn(HWND) -> u32;
type GetDpiForSystemFn = unsafe extern "system" fn() -> u32;
type GetDpiForMonitorFn =
    unsafe extern "system" fn(HMONITOR, MONITOR_DPI_TYPE, *mut u32, *mut u32) -> HRESULT;

struct DynamicDpiApis {
    get_dpi_for_window: Option<GetDpiForWindowFn>,
    get_dpi_for_system: Option<GetDpiForSystemFn>,
    get_dpi_for_monitor: Option<GetDpiForMonitorFn>,
}

fn dynamic_dpi_apis() -> &'static DynamicDpiApis {
    static APIS: OnceLock<DynamicDpiApis> = OnceLock::new();
    APIS.get_or_init(|| unsafe {
        let user32 = GetModuleHandleW(w!("user32.dll")).ok();
        let get_dpi_for_window = user32
            .and_then(|m| GetProcAddress(m, s!("GetDpiForWindow")))
            .map(|p| std::mem::transmute::<_, GetDpiForWindowFn>(p));
        let get_dpi_for_system = user32
            .and_then(|m| GetProcAddress(m, s!("GetDpiForSystem")))
            .map(|p| std::mem::transmute::<_, GetDpiForSystemFn>(p));
        let shcore = LoadLibraryW(w!("shcore.dll")).ok();
        let get_dpi_for_monitor = shcore
            .and_then(|m| GetProcAddress(m, s!("GetDpiForMonitor")))
            .map(|p| std::mem::transmute::<_, GetDpiForMonitorFn>(p));
        DynamicDpiApis {
            get_dpi_for_window,
            get_dpi_for_system,
            get_dpi_for_monitor,
        }
    })
}

fn legacy_system_dpi() -> u32 {
    unsafe {
        let hdc = GetDC(HWND::default());
        if hdc.is_invalid() {
            return 96;
        }
        let dpi = GetDeviceCaps(hdc, LOGPIXELSX);
        ReleaseDC(HWND::default(), hdc);
        if dpi > 0 {
            dpi as u32
        } else {
            96
        }
    }
}

pub(crate) fn dpi_scale(owner_hwnd: HWND, point: POINT) -> f32 {
    let apis = dynamic_dpi_apis();
    let dpi = unsafe {
        let window_dpi = if !owner_hwnd.0.is_null() {
            apis.get_dpi_for_window.map(|f| f(owner_hwnd)).unwrap_or(0)
        } else {
            0
        };
        if window_dpi > 0 {
            window_dpi
        } else {
            let monitor = MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST);
            let mut dpi_x = 0u32;
            let mut dpi_y = 0u32;
            if !monitor.0.is_null()
                && apis
                    .get_dpi_for_monitor
                    .is_some_and(|f| f(monitor, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y).is_ok())
                && dpi_x > 0
            {
                dpi_x
            } else if let Some(get_system_dpi) = apis.get_dpi_for_system {
                let system_dpi = get_system_dpi();
                if system_dpi > 0 {
                    system_dpi
                } else {
                    legacy_system_dpi()
                }
            } else {
                legacy_system_dpi()
            }
        }
    };
    render_scale_for_dpi(dpi)
}

fn render_scale_for_dpi(dpi: u32) -> f32 {
    if dpi == 0 {
        1.0
    } else {
        (dpi as f32 / 96.0).clamp(1.0, 3.0)
    }
}

pub(crate) fn monitor_work_area(point: POINT) -> windows::Win32::Foundation::RECT {
    unsafe {
        let monitor = MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST);
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if !monitor.0.is_null() && GetMonitorInfoW(monitor, &mut info).as_bool() {
            return info.rcWork;
        }

        let left = GetSystemMetrics(SM_XVIRTUALSCREEN);
        let top = GetSystemMetrics(SM_YVIRTUALSCREEN);
        windows::Win32::Foundation::RECT {
            left,
            top,
            right: left + GetSystemMetrics(SM_CXVIRTUALSCREEN),
            bottom: top + GetSystemMetrics(SM_CYVIRTUALSCREEN),
        }
    }
}

/// The touch keyboard sits in a higher z-order band than any application and
/// does not shrink the monitor work area, so a bottom-docked pane has to be
/// carved out by hand (`IME and touch keyboard` in the IME requirements).
fn subtract_touch_keyboard(work: RECT, pane: RECT) -> RECT {
    let overlaps_horizontally = pane.left < work.right && pane.right > work.left;
    let overlaps_vertically = pane.top < work.bottom && pane.bottom > work.top;
    if !overlaps_horizontally || !overlaps_vertically || pane.top <= work.top {
        return work;
    }
    RECT {
        bottom: pane.top,
        ..work
    }
}

fn to_screen_rect(work: RECT) -> ScreenRect {
    ScreenRect {
        left: work.left,
        top: work.top,
        right: work.right,
        bottom: work.bottom,
    }
}

#[allow(clippy::too_many_arguments)]
fn popup_placement_for_anchor(
    work: RECT,
    anchor_x: i32,
    anchor_top: i32,
    anchor_bottom: i32,
    width: u32,
    height: u32,
    gap: i32,
    shadow_inset: u32,
    native_x: i32,
    prefer_above: bool,
) -> PopupPlacement {
    popup_placement(
        to_screen_rect(work),
        anchor_x,
        anchor_top,
        anchor_bottom,
        width,
        height,
        gap,
        shadow_inset,
        native_x,
        prefer_above,
    )
}

fn popup_position_in(
    work: RECT,
    caret_x: i32,
    caret_y: i32,
    width: u32,
    height: u32,
    gap: i32,
    shadow_inset: u32,
) -> POINT {
    let pt = popup_placement_for_anchor(
        work,
        caret_x,
        caret_y,
        caret_y,
        width,
        height,
        gap,
        shadow_inset,
        0,
        false,
    )
    .position;
    POINT { x: pt.x, y: pt.y }
}

/// Per-window state, owned by the HWND through `GWLP_USERDATA`.
struct ClickTarget {
    alive: Rc<Cell<bool>>,
    display_changed: Rc<Cell<bool>>,
    engine_wake: Option<Arc<EngineWakeHandle>>,
    state: WeakState,
    hit_areas: RefCell<PanelHitAreas>,
    interactive_rects: RefCell<Vec<(f32, f32, f32, f32)>>,
    caret_reprobe_pending: Cell<bool>,
    hovered: Cell<Option<PanelHit>>,
    pressed: Cell<Option<PanelHit>>,
}

struct CachedPanel {
    model: CandidatePanelModel,
    theme: Arc<ResolvedImeTheme>,
    scale: f32,
    available_width: f32,
    available_height: f32,
    preedit_caret: Option<usize>,
    work: ScreenRect,
    caret_x: i32,
    anchor_top: i32,
    caret_y: i32,
    gap: i32,
    prefer_above: bool,
    frame: SurfaceFrame,
    ai_focus: AiFocus,
    raw_ai_focus: AiFocus,
    suppressed_loading: bool,
}

pub(crate) fn client_area_animations_enabled() -> bool {
    let mut enabled = BOOL::from(true);
    let ok = unsafe {
        SystemParametersInfoW(
            SPI_GETCLIENTAREAANIMATION,
            0,
            Some((&mut enabled as *mut BOOL).cast()),
            SYSTEM_PARAMETERS_INFO_UPDATE_FLAGS(0),
        )
    };
    ok.is_err() || enabled.as_bool()
}

fn is_correction_state(ime_state: &ImeState) -> bool {
    if !ime_state.prediction {
        return false;
    }
    let selected = ime_state
        .candidates
        .get(ime_state.highlighted_candidate_index)
        .filter(|c| c.replace.as_deref().is_some_and(|r| !r.is_empty()));
    selected
        .or_else(|| ime_state.candidates.first())
        .is_some_and(|c| c.replace.as_deref().is_some_and(|r| !r.is_empty()))
}

fn tick_card_entrance(hwnd: HWND) {
    let Some(state) = click_target(hwnd).and_then(|target| target.state.upgrade()) else {
        unsafe {
            let _ = KillTimer(hwnd, CARD_ENTRANCE_TIMER_ID);
        }
        return;
    };
    crate::state::with_detached_windows(&state, false, |window, _| window.tick_card_entrance());
}

fn refresh_pointer(hwnd: HWND) {
    let Some(state) = click_target(hwnd).and_then(|target| target.state.upgrade()) else {
        return;
    };
    crate::state::with_detached_windows(&state, false, |window, _| window.refresh_pointer());
}

fn click_target<'a>(hwnd: HWND) -> Option<&'a ClickTarget> {
    let raw = unsafe { GetWindowLongPtrW(hwnd, GWLP_USERDATA) };
    if raw == 0 {
        return None;
    }
    // SAFETY: the pointer is a Box<ClickTarget> installed right after window
    // creation and taken back on WM_NCDESTROY; the window and its user data
    // only ever live on the STA thread that created them.
    Some(unsafe { &*(raw as *const ClickTarget) })
}

pub(crate) unsafe fn clear_host_backdrop(hwnd: HWND) {
    let backdrop = DWMSBT_NONE;
    let _ = DwmSetWindowAttribute(
        hwnd,
        DWMWA_SYSTEMBACKDROP_TYPE,
        std::ptr::from_ref(&backdrop).cast(),
        std::mem::size_of_val(&backdrop) as u32,
    );
    let _ = DwmExtendFrameIntoClientArea(hwnd, &MARGINS::default());
}

unsafe extern "system" fn wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    guard(|| Ok(wnd_proc_inner(hwnd, msg, wparam, lparam)))
        .unwrap_or_else(|_| DefWindowProcW(hwnd, msg, wparam, lparam))
}

unsafe fn wnd_proc_inner(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match msg {
        WM_SETTINGCHANGE => {
            // Hosts like NanaZip subclass every window on their UI thread and apply Mica
            // and an extended frame, painting an opaque rectangle behind the layered panel.
            // Post the reset so it runs after the host reapplies the frame on return.
            let _ = PostMessageW(hwnd, CLEAR_HOST_BACKDROP_MESSAGE, WPARAM(0), LPARAM(0));
        }
        WM_DISPLAYCHANGE | WM_DPICHANGED => {
            // Monitor hot-plug / external-only switch / DPI change invalidates
            // cached coordinates, DWM layered surfaces, and touch-keyboard bounds.
            if let Some(target) = click_target(hwnd) {
                target.display_changed.set(true);
                if let Some(state) = target.state.upgrade() {
                    if let Ok(mut st) = state.try_borrow_mut() {
                        st.last_caret = None;
                        st.last_shown_caret = None;
                        st.last_shown_caret_source = None;
                    }
                }
            }
            let _ = PostMessageW(hwnd, CLEAR_HOST_BACKDROP_MESSAGE, WPARAM(0), LPARAM(0));
        }
        CLEAR_HOST_BACKDROP_MESSAGE => {
            clear_host_backdrop(hwnd);
            return LRESULT(0);
        }
        ENGINE_WAKE_MESSAGE => {
            if let Some(state) = click_target(hwnd).and_then(|target| target.state.upgrade()) {
                crate::state::handle_engine_wake(&state);
            }
            return LRESULT(0);
        }
        PENDING_IME_UI_MESSAGE => {
            if let Some(state) = click_target(hwnd).and_then(|target| target.state.upgrade()) {
                crate::key_event_sink::flush_deferred_keys(&state);
                if state.try_borrow().is_ok_and(|st| {
                    st.deferred_keys.front().is_none()
                        && !crate::key_event_sink::has_active_composition_ends(&st)
                        && st.pending_ime_apply.is_none()
                        && st.pending_commit_retry.is_none()
                }) {
                    let _ = KillTimer(hwnd, DEFERRED_KEY_TIMER_ID);
                }
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == CARET_RETRY_TIMER_ID => {
            let _ = KillTimer(hwnd, CARET_RETRY_TIMER_ID);
            if let Some(target) = click_target(hwnd) {
                target.caret_reprobe_pending.set(false);
                if let Some(state) = target.state.upgrade() {
                    crate::key_event_sink::retry_caret_probe(&state);
                }
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == LAYOUT_REPOSITION_TIMER_ID => {
            let _ = KillTimer(hwnd, LAYOUT_REPOSITION_TIMER_ID);
            if let Some(target) = click_target(hwnd) {
                if let Some(state) = target.state.upgrade() {
                    crate::key_event_sink::flush_layout_reposition(&state);
                }
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == MODE_HINT_TIMER_ID => {
            let _ = KillTimer(hwnd, MODE_HINT_TIMER_ID);
            if let Some(state) = click_target(hwnd).and_then(|target| target.state.upgrade()) {
                let _ = crate::state::with_detached_windows(&state, false, |_, mode_hint_win| {
                    mode_hint_win.hide();
                });
            } else {
                let _ = ShowWindow(hwnd, SW_HIDE);
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == DEPLOYMENT_HINT_TIMER_ID => {
            if let Some(state) = click_target(hwnd).and_then(|target| target.state.upgrade()) {
                crate::state::poll_deployment_hint(&state);
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == DEFERRED_KEY_TIMER_ID => {
            if let Some(state) = click_target(hwnd).and_then(|target| target.state.upgrade()) {
                crate::key_event_sink::flush_deferred_keys(&state);
                if state.try_borrow().is_ok_and(|st| {
                    st.deferred_keys.front().is_none()
                        && !crate::key_event_sink::has_active_composition_ends(&st)
                        && st.pending_ime_apply.is_none()
                        && st.pending_commit_retry.is_none()
                }) {
                    let _ = KillTimer(hwnd, DEFERRED_KEY_TIMER_ID);
                }
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == PREDICTION_POLL_TIMER_ID => {
            if let Some(state) = click_target(hwnd).and_then(|target| target.state.upgrade()) {
                if !crate::key_event_sink::poll_cloud_prediction(&state) {
                    let _ = KillTimer(hwnd, PREDICTION_POLL_TIMER_ID);
                }
            } else {
                let _ = KillTimer(hwnd, PREDICTION_POLL_TIMER_ID);
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == CARD_ENTRANCE_TIMER_ID => {
            tick_card_entrance(hwnd);
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == VOICE_MENU_START_TIMER_ID => {
            let keep = click_target(hwnd)
                .and_then(|t| t.state.upgrade())
                .is_some_and(|state| crate::voice_win::poll_voice_menu_start(&state));
            if !keep {
                let _ = KillTimer(hwnd, VOICE_MENU_START_TIMER_ID);
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == CHORD_REPEAT_TIMER_ID => {
            let keep = click_target(hwnd)
                .and_then(|t| t.state.upgrade())
                .is_some_and(|state| crate::state::poll_chord_repeat(&state));
            if !keep {
                let _ = KillTimer(hwnd, CHORD_REPEAT_TIMER_ID);
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == PROBE_RETRY_TIMER_ID => {
            let _ = KillTimer(hwnd, PROBE_RETRY_TIMER_ID);
            if let Some(state) = click_target(hwnd).and_then(|t| t.state.upgrade()) {
                crate::state::retry_password_probe_timer(&state);
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == IDLE_TRIM_TIMER_ID => {
            let _ = KillTimer(hwnd, IDLE_TRIM_TIMER_ID);
            if let Some(state) = click_target(hwnd).and_then(|t| t.state.upgrade()) {
                let _ = crate::state::with_detached_windows(
                    &state,
                    false,
                    |candidate_win, mode_hint_win| {
                        candidate_win.trim_idle_caches();
                        mode_hint_win.trim_idle_caches();
                    },
                );
            }
            return LRESULT(0);
        }
        // Let clicks pass through transparent areas (gap, shadow halo, card header,
        // loading-only pill, and empty space beside the narrower box) while keeping
        // clickable candidate options and page buttons responsive.
        WM_NCHITTEST => {
            if let Some(target) = click_target(hwnd) {
                let mut pt = POINT {
                    x: (lparam.0 & 0xFFFF) as i16 as i32,
                    y: ((lparam.0 >> 16) & 0xFFFF) as i16 as i32,
                };
                if ScreenToClient(hwnd, &mut pt).as_bool() {
                    let rects = target.interactive_rects.borrow();
                    if !point_in_boxes(&rects, pt.x as f64, pt.y as f64) {
                        return LRESULT(HTTRANSPARENT as isize);
                    }
                    return LRESULT(HTCLIENT as isize);
                }
            }
        }
        // Selecting a candidate must never move the caret out of the host.
        WM_MOUSEACTIVATE => return LRESULT(MA_NOACTIVATE as _),
        WM_MOUSEMOVE | WM_LBUTTONDOWN | WM_MOUSELEAVE => {
            if let Some(target) = click_target(hwnd) {
                let hovered = if msg == WM_MOUSELEAVE {
                    None
                } else {
                    let x = (lparam.0 & 0xFFFF) as i16;
                    let y = ((lparam.0 >> 16) & 0xFFFF) as i16;
                    let _ = TrackMouseEvent(&mut TRACKMOUSEEVENT {
                        cbSize: std::mem::size_of::<TRACKMOUSEEVENT>() as u32,
                        dwFlags: TME_LEAVE,
                        hwndTrack: hwnd,
                        ..Default::default()
                    });
                    target.hit_areas.borrow().click_at(x as f64, y as f64)
                };
                let changed = target.hovered.replace(hovered) != hovered;
                let pressed = if msg == WM_LBUTTONDOWN {
                    hovered
                } else if msg == WM_MOUSELEAVE {
                    None
                } else {
                    target.pressed.get()
                };
                if target.pressed.replace(pressed) != pressed || changed {
                    refresh_pointer(hwnd);
                }
            }
            return LRESULT(0);
        }
        WM_RBUTTONUP => {
            let _ = candidate_word_menu(hwnd, lparam);
            return LRESULT(0);
        }
        WM_LBUTTONUP => {
            if let Some(target) = click_target(hwnd) {
                target.pressed.set(None);
            }
            refresh_pointer(hwnd);
            let x = (lparam.0 & 0xFFFF) as i16 as i32;
            let y = ((lparam.0 >> 16) & 0xFFFF) as i16 as i32;
            let clicked = click_target(hwnd).and_then(|target| {
                let click = match target.hit_areas.borrow().click_at(x as f64, y as f64)? {
                    PanelHit::Candidate(index) => PanelClick::Candidate(index),
                    PanelHit::PreviousPage => PanelClick::PreviousPage,
                    PanelHit::NextPage => PanelClick::NextPage,
                };
                Some((target.state.clone(), click))
            });
            if let Some((state, click)) = clicked {
                if let Some(state) = state.upgrade() {
                    handle_panel_click(&state, click);
                }
            }
            return LRESULT(0);
        }
        WM_NCDESTROY => {
            let _ = KillTimer(hwnd, CARET_RETRY_TIMER_ID);
            let _ = KillTimer(hwnd, LAYOUT_REPOSITION_TIMER_ID);
            let _ = KillTimer(hwnd, CARD_ENTRANCE_TIMER_ID);
            let _ = KillTimer(hwnd, VOICE_MENU_START_TIMER_ID);
            let _ = KillTimer(hwnd, CHORD_REPEAT_TIMER_ID);
            let _ = KillTimer(hwnd, PROBE_RETRY_TIMER_ID);
            let _ = KillTimer(hwnd, IDLE_TRIM_TIMER_ID);
            let raw = SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
            if raw != 0 {
                let target = Box::from_raw(raw as *mut ClickTarget);
                target.alive.set(false);
                if let Some(wake) = &target.engine_wake {
                    wake.detach_hwnd(hwnd);
                }
            }
        }
        _ => {}
    }
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

unsafe fn candidate_word_menu(hwnd: HWND, point: LPARAM) -> Result<()> {
    let target = match click_target(hwnd) {
        Some(value) => value,
        None => return Ok(()),
    };
    let x = (point.0 & 0xffff) as i16;
    let y = ((point.0 >> 16) & 0xffff) as i16;
    let Some(PanelHit::Candidate(index)) = target.hit_areas.borrow().click_at(x.into(), y.into())
    else {
        return Ok(());
    };
    let Some(state) = target.state.upgrade() else {
        return Ok(());
    };
    let Some((session, word, is_habit_suggestion)) = state.try_borrow().ok().and_then(|s| {
        let model = &s.candidate_win.as_ref()?.cached_panel.as_ref()?.model;
        let is_habit_suggestion = s.ime_state.as_ref().is_some_and(|ime| {
            ime.prediction
                && matches!(
                    ime.prediction_source,
                    Some(
                        keytao_core::PredictionSource::Habit
                            | keytao_core::PredictionSource::Mixed
                    )
                )
        });
        Some((
            s.session()?,
            model
                .candidates
                .iter()
                .find(|item| item.index == index)?
                .text
                .clone(),
            is_habit_suggestion,
        ))
    }) else {
        return Ok(());
    };
    if is_habit_suggestion {
        session.mark_prediction_in_use();
        let mut position = POINT {
            x: x.into(),
            y: y.into(),
        };
        ClientToScreen(hwnd, &mut position).ok()?;
        let menu = CreatePopupMenu()?;
        let items = AppendMenuW(menu, MF_STRING, 1, w!("忘记"));
        let selected = if items.is_ok() {
            TrackPopupMenuEx(
                menu,
                (TPM_NONOTIFY | TPM_RETURNCMD | TPM_RIGHTBUTTON).0,
                position.x,
                position.y,
                hwnd,
                None,
            )
            .0
        } else {
            0
        };
        let _ = DestroyMenu(menu);
        if selected == 1 {
            crate::key_event_sink::handle_forget_habit_click(&state, &word);
        }
        return items;
    }
    let Some(mut request) = session
        .candidate_word_action(index)
        .filter(|action| action.word.as_deref() == Some(word.as_str()))
    else {
        return Ok(());
    };
    let mut position = POINT {
        x: x.into(),
        y: y.into(),
    };
    ClientToScreen(hwnd, &mut position).ok()?;
    let menu = CreatePopupMenu()?;
    let mut items = AppendMenuW(menu, MF_STRING, 1, w!("修改词条"))
        .and_then(|_| AppendMenuW(menu, MF_STRING, 2, w!("插入词条")));
    if request.package_key.as_deref().is_some_and(|key| !key.is_empty()) {
        items = items
            .and_then(|_| AppendMenuW(menu, MF_STRING, 3, w!("置顶")))
            .and_then(|_| AppendMenuW(menu, MF_STRING, 4, w!("隐藏")));
    }
    let selected = if items.is_ok() {
        TrackPopupMenuEx(
            menu,
            (TPM_NONOTIFY | TPM_RETURNCMD | TPM_RIGHTBUTTON).0,
            position.x,
            position.y,
            hwnd,
            None,
        )
        .0
    } else {
        0
    };
    let _ = DestroyMenu(menu);
    match selected {
        1 | 2 => crate::app_actions::launch_word_action(request, selected == 2)?,
        3 | 4 => {
            request.action = if selected == 3 {
                "pin_candidate"
            } else {
                "hide_candidate"
            }
            .into();
            crate::app_actions::launch_staged_word_action(request)?;
        }
        _ => {}
    }
    items
}

struct LayeredSurface {
    mem_dc: HDC,
    bitmap: HBITMAP,
    old_bitmap: HGDIOBJ,
    bits: *mut u8,
    width: u32,
    height: u32,
    last_content: Option<(u32, u32, u32, u32)>,
}

impl LayeredSurface {
    unsafe fn new(screen_dc: HDC, width: u32, height: u32) -> Option<Self> {
        let total_bytes = (width as usize)
            .checked_mul(height as usize)
            .and_then(|px| px.checked_mul(4))?;
        let mem_dc = CreateCompatibleDC(screen_dc);
        if mem_dc.0.is_null() {
            return None;
        }
        let mut bits: *mut std::ffi::c_void = std::ptr::null_mut();
        let bmi = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width as i32,
                biHeight: -(height as i32), // top-down BGRA
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let Ok(bitmap) = CreateDIBSection(screen_dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0)
        else {
            let _ = DeleteDC(mem_dc);
            return None;
        };
        if bitmap.0.is_null() || bits.is_null() {
            if !bitmap.0.is_null() {
                let _ = DeleteObject(bitmap);
            }
            let _ = DeleteDC(mem_dc);
            return None;
        }
        let bits = bits.cast::<u8>();
        std::ptr::write_bytes(bits, 0, total_bytes);
        let old_bitmap = SelectObject(mem_dc, bitmap);
        Some(Self {
            mem_dc,
            bitmap,
            old_bitmap,
            bits,
            width,
            height,
            last_content: None,
        })
    }

    unsafe fn blit_at(
        &mut self,
        pixels: &[u8],
        content_w: u32,
        content_h: u32,
        ox: u32,
        oy: u32,
        partial_dirty: Option<(u32, u32, u32, u32)>,
    ) -> Option<RECT> {
        let row_bytes = (content_w as usize).checked_mul(4)?;
        let needed_src = row_bytes.checked_mul(content_h as usize)?;
        if pixels.len() < needed_src
            || ox.saturating_add(content_w) > self.width
            || oy.saturating_add(content_h) > self.height
        {
            return None;
        }
        let dst_stride = (self.width as usize) * 4;
        if let Some((dx, dy, dw, dh)) = partial_dirty.filter(|&(dx, dy, dw, dh)| {
            self.last_content == Some((ox, oy, content_w, content_h))
                && dw > 0
                && dh > 0
                && dx.saturating_add(dw) <= content_w
                && dy.saturating_add(dh) <= content_h
        }) {
            let copy_bytes = (dw as usize) * 4;
            let src_x_bytes = (dx as usize) * 4;
            let dst_x_bytes = (ox as usize + dx as usize) * 4;
            for row in 0..dh as usize {
                let src = pixels
                    .as_ptr()
                    .add((dy as usize + row) * row_bytes + src_x_bytes);
                let dst = self
                    .bits
                    .add((oy as usize + dy as usize + row) * dst_stride + dst_x_bytes);
                std::ptr::copy_nonoverlapping(src, dst, copy_bytes);
            }
            return Some(RECT {
                left: (ox + dx) as i32,
                top: (oy + dy) as i32,
                right: (ox + dx + dw) as i32,
                bottom: (oy + dy + dh) as i32,
            });
        }
        let dirty = dirty_rect_for_blit(self.last_content, (ox, oy, content_w, content_h));
        if ox == 0 && oy == 0 && content_w == self.width && content_h == self.height {
            std::ptr::copy_nonoverlapping(pixels.as_ptr(), self.bits, needed_src);
        } else {
            // Clear only the previous content box to transparent BGRA (0,0,0,0)
            // so old frames leave no ghost pixels and transparent margins stay untouched.
            if let Some((old_x, old_y, old_w, old_h)) = self.last_content {
                let old_row_bytes = (old_w as usize) * 4;
                let old_x_bytes = (old_x as usize) * 4;
                for row in 0..old_h as usize {
                    let dst = self.bits.add((old_y as usize + row) * dst_stride + old_x_bytes);
                    std::ptr::write_bytes(dst, 0, old_row_bytes);
                }
            }
            let ox_bytes = (ox as usize) * 4;
            for row in 0..content_h as usize {
                let src = pixels.as_ptr().add(row * row_bytes);
                let dst = self.bits.add((oy as usize + row) * dst_stride + ox_bytes);
                std::ptr::copy_nonoverlapping(src, dst, row_bytes);
            }
        }
        self.last_content = Some((ox, oy, content_w, content_h));
        Some(RECT {
            left: dirty.0 as i32,
            top: dirty.1 as i32,
            right: dirty.2 as i32,
            bottom: dirty.3 as i32,
        })
    }
}

impl Drop for LayeredSurface {
    fn drop(&mut self) {
        unsafe {
            if !self.mem_dc.0.is_null() {
                if !self.old_bitmap.0.is_null() {
                    SelectObject(self.mem_dc, self.old_bitmap);
                }
                if !self.bitmap.0.is_null() {
                    let _ = DeleteObject(self.bitmap);
                }
                let _ = DeleteDC(self.mem_dc);
            }
        }
    }
}

/// Manages the floating candidate panel window.
pub struct CandidateWindow {
    hwnd: HWND,
    // An owner can destroy this popup without going through CandidateWindow.
    // IsWindow alone cannot detect a handle subsequently reused by Windows.
    alive: Rc<Cell<bool>>,
    display_changed: Rc<Cell<bool>>,
    engine_wake: Option<Arc<EngineWakeHandle>>,
    last_display_topology: Option<DisplayTopologySignature>,
    owner_hwnd: HWND,
    renderer: Option<PanelRenderer>,
    visible: bool,
    click_through: bool,
    input_pane: Option<IFrameworkInputPane>,
    input_pane_unavailable: bool,
    input_pane_rect: Option<RECT>,
    input_pane_queried_at: Option<Instant>,
    last_upload: Option<PanelUploadSignature>,
    last_upload_geometry: UploadGeometry,
    last_had_card: bool,
    showing_loading_pill: bool,
    owner_changed_for_show: bool,
    card_entrance_started: Option<Instant>,
    cached_panel: Option<CachedPanel>,
    surface: Option<LayeredSurface>,
    surface_state: Option<SurfaceState>,
    force_full_upload: bool,
    topmost_ceiling: Option<usize>,
    loading_gate: ComposingLoadingGate,
    loading_epoch: Instant,
}

impl CandidateWindow {
    pub fn new() -> Self {
        Self {
            hwnd: HWND(std::ptr::null_mut()),
            alive: Rc::new(Cell::new(false)),
            display_changed: Rc::new(Cell::new(false)),
            engine_wake: None,
            last_display_topology: None,
            owner_hwnd: HWND(std::ptr::null_mut()),
            renderer: None,
            visible: false,
            click_through: false,
            input_pane: None,
            input_pane_unavailable: false,
            input_pane_rect: None,
            input_pane_queried_at: None,
            last_upload: None,
            last_upload_geometry: UploadGeometry::default(),
            last_had_card: false,
            showing_loading_pill: false,
            owner_changed_for_show: false,
            card_entrance_started: None,
            cached_panel: None,
            surface: None,
            surface_state: None,
            force_full_upload: false,
            topmost_ceiling: None,
            loading_gate: ComposingLoadingGate::default(),
            loading_epoch: Instant::now(),
        }
    }

    pub(crate) fn set_engine_wake(&mut self, wake: Arc<EngineWakeHandle>) {
        if self.has_live_window() {
            wake.attach_hwnd(self.hwnd);
        }
        self.engine_wake = Some(wake);
    }

    pub(crate) fn is_visible(&self) -> bool {
        self.visible && self.has_live_window()
    }

    pub(crate) fn is_showing_loading_pill(&self) -> bool {
        self.visible && self.showing_loading_pill && self.has_live_window()
    }

    pub(crate) fn note_key_input(&mut self) {
        self.loading_gate.reset();
    }

    /// The transient Chinese/English hint carries no interaction.
    pub fn new_mode_hint() -> Self {
        let mut window = Self::new();
        window.click_through = true;
        window
    }

    fn has_live_window(&self) -> bool {
        self.alive.get() && !self.hwnd.0.is_null()
    }

    fn forget_destroyed_window(&mut self) {
        if !self.has_live_window() {
            self.hwnd = HWND(std::ptr::null_mut());
            self.owner_hwnd = HWND(std::ptr::null_mut());
            self.visible = false;
            self.last_upload = None;
            self.last_upload_geometry = UploadGeometry::default();
            self.last_had_card = false;
            self.showing_loading_pill = false;
            self.card_entrance_started = None;
            self.cached_panel = None;
            self.surface = None;
            self.surface_state = None;
            self.force_full_upload = false;
            self.topmost_ceiling = None;
        }
    }

    fn normalize_owner_hwnd(owner_hwnd: HWND) -> HWND {
        if owner_hwnd.0.is_null() {
            return HWND(std::ptr::null_mut());
        }
        unsafe {
            if !IsWindow(owner_hwnd).as_bool() {
                return HWND(std::ptr::null_mut());
            }
            // Win32 top-level popup ownership only works cleanly with top-level
            // owners; child HWNDs (e.g. Chromium/CEF render hosts) are promoted
            // to their root window.
            let root = GetAncestor(owner_hwnd, GA_ROOT);
            if !root.0.is_null() && IsWindow(root).as_bool() {
                root
            } else {
                owner_hwnd
            }
        }
    }

    fn reset_for_display_change(&mut self) {
        self.display_changed.set(false);
        self.input_pane_rect = None;
        self.input_pane_queried_at = None;
        self.hide();
        if self.has_live_window() {
            unsafe {
                let _ = DestroyWindow(self.hwnd);
            }
        }
        self.alive.set(false);
        self.forget_destroyed_window();
    }

    fn ensure_window(&mut self, owner_hwnd: HWND, state: &WeakState) -> bool {
        self.forget_destroyed_window();
        let topology = display_topology_signature();
        if self.display_changed.get()
            || self
                .last_display_topology
                .is_some_and(|previous| previous != topology)
        {
            self.reset_for_display_change();
        }
        self.last_display_topology = Some(topology);
        // The shell can hide owned windows without calling our hide(). Make
        // the next show upload/show again instead of trusting the cached flag.
        if self.has_live_window() && !unsafe { IsWindowVisible(self.hwnd) }.as_bool() {
            self.visible = false;
        }
        let normalized = Self::normalize_owner_hwnd(owner_hwnd);
        let owner_hwnd = if normalized.0.is_null()
            && !self.owner_hwnd.0.is_null()
            && unsafe { IsWindow(self.owner_hwnd) }.as_bool()
        {
            self.owner_hwnd
        } else {
            normalized
        };
        // Never mutate GWLP_HWNDPARENT in place on an existing WS_POPUP window:
        // Win32 does not support reparenting top-level popups and can strip
        // WS_EX_TOPMOST or trap the popup behind other windows when switching
        // between a floating/topmost popover and the main window.
        if !self.hwnd.0.is_null() && self.owner_hwnd != owner_hwnd {
            self.hide();
            if self.has_live_window() {
                unsafe {
                    if DestroyWindow(self.hwnd).is_err() {
                        return false;
                    }
                }
            }
            self.forget_destroyed_window();
            self.owner_changed_for_show = true;
        }
        if !self.hwnd.0.is_null() {
            return true;
        }
        let (created, effective_owner) =
            match unsafe { Self::create_window(owner_hwnd, self.click_through) } {
                Ok(hwnd) => (Ok(hwnd), owner_hwnd),
                Err(_) if !owner_hwnd.0.is_null() => (
                    unsafe { Self::create_window(HWND(std::ptr::null_mut()), self.click_through) },
                    HWND(std::ptr::null_mut()),
                ),
                Err(error) => (Err(error), owner_hwnd),
            };
        match created {
            Ok(hwnd) => {
                self.alive = Rc::new(Cell::new(true));
                self.display_changed = Rc::new(Cell::new(false));
                // Mode hints need the same lifetime tracking and state access
                // so timer expiry can release their surface through hide().
                let target = Box::new(ClickTarget {
                    alive: Rc::clone(&self.alive),
                    display_changed: Rc::clone(&self.display_changed),
                    engine_wake: self.engine_wake.clone(),
                    state: state.clone(),
                    hit_areas: RefCell::new(PanelHitAreas::default()),
                    interactive_rects: RefCell::new(Vec::new()),
                    caret_reprobe_pending: Cell::new(false),
                    hovered: Cell::new(None),
                    pressed: Cell::new(None),
                });
                unsafe {
                    SetWindowLongPtrW(hwnd, GWLP_USERDATA, Box::into_raw(target) as _);
                }
                self.hwnd = hwnd;
                self.owner_hwnd = effective_owner;
                if let Some(wake) = &self.engine_wake {
                    wake.attach_hwnd(hwnd);
                }
                self.rearm_live_timers(state);
                true
            }
            Err(e) => {
                tracing::warn!("candidate window: failed to create popup window: {e}");
                keytao_core::rt_log!(
                    Level::Info,
                    "error",
                    "candidate_window_create_failed",
                    owner = owner_hwnd.0 as usize,
                    hr = e.code().0,
                );
                false
            }
        }
    }

    unsafe fn first_visible_window_above(hwnd: HWND) -> VisibleWindowAbove {
        let mut cur = hwnd;
        for _ in 0..128 {
            let Ok(prev) = GetWindow(cur, GW_HWNDPREV) else {
                return VisibleWindowAbove::None;
            };
            if prev.0.is_null() || prev == cur {
                return VisibleWindowAbove::None;
            }
            if IsWindowVisible(prev).as_bool() {
                return VisibleWindowAbove::Window(prev.0 as usize);
            }
            cur = prev;
        }
        VisibleWindowAbove::LimitReached
    }

    /// Re-assert HWND_TOPMOST without activating so the candidate panel stays
    /// above topmost popups/floating drawers (e.g. Electron/CEF sub-windows).
    unsafe fn raise_topmost(&self, show_window: bool) {
        if !self.has_live_window() {
            return;
        }
        let mut flags = SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE;
        if show_window {
            flags |= SWP_SHOWWINDOW;
        }
        let _ = SetWindowPos(self.hwnd, HWND_TOPMOST, 0, 0, 0, 0, flags);
    }

    unsafe fn ensure_topmost(&mut self, was_visible: bool, owner_changed: bool) {
        if !self.has_live_window() {
            return;
        }
        let ex_style = GetWindowLongPtrW(self.hwnd, GWL_EXSTYLE) as u32;
        let has_topmost_style = (ex_style & WS_EX_TOPMOST.0) != 0;
        let first_above = if was_visible && !owner_changed && has_topmost_style {
            Self::first_visible_window_above(self.hwnd)
        } else {
            VisibleWindowAbove::None
        };
        let decision = decide_raise_topmost(
            was_visible,
            owner_changed,
            has_topmost_style,
            first_above,
            self.topmost_ceiling,
        );
        if decision.call_set_window_pos {
            self.raise_topmost(decision.show_window);
            if self.has_live_window() {
                self.topmost_ceiling = match Self::first_visible_window_above(self.hwnd) {
                    VisibleWindowAbove::Window(above) => Some(above),
                    VisibleWindowAbove::None | VisibleWindowAbove::LimitReached => None,
                };
            }
        } else {
            self.topmost_ceiling = decision.next_ceiling;
        }
    }

    /// Work area minus the touch keyboard, if one is showing.
    fn available_area(&mut self, point: POINT) -> RECT {
        let work = monitor_work_area(point);
        match self.touch_keyboard_rect() {
            Some(pane) => subtract_touch_keyboard(work, pane),
            None => work,
        }
    }

    /// `Location()` reaches into the shell, so the answer is cached for a few
    /// frames — the panel is redrawn on every keystroke.
    fn touch_keyboard_rect(&mut self) -> Option<RECT> {
        if self.input_pane_unavailable {
            return None;
        }
        if let Some(queried_at) = self.input_pane_queried_at {
            let interval = if self.input_pane_rect.is_some() {
                INPUT_PANE_VISIBLE_POLL_INTERVAL
            } else {
                INPUT_PANE_HIDDEN_POLL_INTERVAL
            };
            if queried_at.elapsed() < interval {
                return self.input_pane_rect;
            }
        }
        if self.input_pane.is_none() {
            match unsafe { CoCreateInstance(&FrameworkInputPane, None, CLSCTX_INPROC_SERVER) } {
                Ok(pane) => self.input_pane = Some(pane),
                Err(_) => {
                    self.input_pane_unavailable = true;
                    return None;
                }
            }
        }
        self.input_pane_queried_at = Some(Instant::now());
        self.input_pane_rect = unsafe { self.input_pane.as_ref()?.Location() }
            .ok()
            .filter(|rect| rect.right > rect.left && rect.bottom > rect.top);
        self.input_pane_rect
    }

    #[cfg(test)]
    fn ensure_renderer(&mut self, family: Option<&str>, file: Option<&str>, index: u32) -> bool {
        self.ensure_renderer_with_weight(family, file, index, keytao_theme::FontWeight::Regular)
    }

    fn ensure_renderer_with_weight(
        &mut self,
        family: Option<&str>,
        file: Option<&str>,
        index: u32,
        weight: keytao_theme::FontWeight,
    ) -> bool {
        if self
            .renderer
            .as_ref()
            .is_some_and(|renderer| renderer.matches_font(family, file, index))
        {
            return true;
        }
        // Drop the previous renderer first so an unused imported font mapping is released.
        self.renderer = None;
        self.renderer =
            crate::panel::load_font_with_weight(family, file, index, weight).map(PanelRenderer::new);
        if self.renderer.is_none() {
            tracing::warn!("candidate window: no CJK font found");
        }
        self.renderer.is_some()
    }

    pub(crate) fn drop_renderer_if_stale(
        &mut self,
        family: Option<&str>,
        file: Option<&str>,
        index: u32,
    ) {
        if self
            .renderer
            .as_ref()
            .is_some_and(|renderer| !renderer.matches_font(family, file, index))
        {
            self.renderer = None;
        }
    }

    pub(crate) fn drop_renderer_if_failed(&mut self) {
        if self
            .renderer
            .as_ref()
            .is_some_and(|renderer| !renderer.imported_loaded())
        {
            self.renderer = None;
        }
    }

    pub(crate) fn drop_renderer(&mut self) {
        self.renderer = None;
    }

    /// Release idle renderer pixmaps, glyph caches, D2D/DWrite color emoji
    /// factories, and shell input-pane COM proxies after the window stays hidden.
    pub(crate) fn trim_idle_caches(&mut self) {
        if self.visible {
            return;
        }
        if let Some(renderer) = &self.renderer {
            renderer.trim_idle_caches();
        }
        self.input_pane = None;
        self.input_pane_rect = None;
        self.input_pane_queried_at = None;
    }

    unsafe fn create_window(owner_hwnd: HWND, click_through: bool) -> Result<HWND> {
        let hinstance = module_handle();

        let class_name = class_name_wide();

        // Register window class (idempotent — fails silently if already registered)
        let wc = WNDCLASSEXW {
            cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(wnd_proc),
            hInstance: hinstance.into(),
            lpszClassName: windows::core::PCWSTR(class_name.as_ptr()),
            ..Default::default()
        };
        RegisterClassExW(&wc); // ignore duplicate-class error

        let mut ex_style = WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW;
        if click_through {
            ex_style |= WS_EX_TRANSPARENT;
        }
        let hwnd = CreateWindowExW(
            ex_style,
            windows::core::PCWSTR(class_name.as_ptr()),
            windows::core::PCWSTR(std::ptr::null()),
            WS_POPUP,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            1,
            1, // initial size — overwritten by redraw
            owner_hwnd,
            None,
            hinstance,
            None,
        )?;
        clear_host_backdrop(hwnd);
        Ok(hwnd)
    }

    fn live_window_timers(st: &crate::state::TsfState) -> [(usize, Option<u32>, bool); 5] {
        managed_window_timers(LiveWindowTimers {
            prediction_poll: st.prediction_poll_ticks > 0,
            caret_retry_delay_ms: caret_retry_delay_ms(st.caret_retry_attempts),
            caret_retry_active: st.caret_retry_active,
            deployment_hint: st.deployment_hint.is_some(),
            deferred_keys: st.deferred_keys.front().is_some()
                || crate::key_event_sink::has_active_composition_ends(st)
                || st.pending_ime_apply.is_some()
                || st.pending_commit_retry.is_some(),
            voice_menu_start: st.pending_voice_menu_start.is_some(),
        })
    }

    fn arm_timer_on_current_hwnd(&self, timer_id: usize, interval_ms: u32) -> (bool, bool) {
        if !self.has_live_window() {
            return (false, false);
        }
        if timer_id == CARET_RETRY_TIMER_ID {
            let Some(target) = click_target(self.hwnd) else {
                return (false, false);
            };
            if target.caret_reprobe_pending.get() {
                return (true, false);
            }
            if unsafe { SetTimer(self.hwnd, timer_id, interval_ms, None) } != 0 {
                target.caret_reprobe_pending.set(true);
                return (true, true);
            }
            return (false, false);
        }
        let ok = unsafe { SetTimer(self.hwnd, timer_id, interval_ms, None) != 0 };
        (ok, ok)
    }

    fn rearm_live_timers(&self, state: &WeakState) {
        if self.click_through || !self.has_live_window() {
            return;
        }
        let Some(shared_state) = state.upgrade() else {
            return;
        };
        let Ok(st) = shared_state.try_borrow() else {
            return;
        };
        let timers = Self::live_window_timers(&st);
        drop(st);
        for (timer_id, interval_ms, is_live) in timers {
            if is_live {
                if let Some(delay_ms) = interval_ms {
                    let _ = self.arm_timer_on_current_hwnd(timer_id, delay_ms);
                }
            }
        }
    }

    fn arm_managed_timer(&mut self, timer_id: usize, state: &WeakState) -> bool {
        let Some(shared_state) = state.upgrade() else {
            return false;
        };
        let (interval_ms, caret_attempts) = {
            let Ok(st) = shared_state.try_borrow() else {
                return false;
            };
            let interval = Self::live_window_timers(&st)
                .into_iter()
                .find(|(id, _, _)| *id == timer_id)
                .and_then(|(_, delay_ms, _)| delay_ms);
            (interval, st.caret_retry_attempts)
        };
        let Some(delay_ms) = interval_ms else {
            if timer_id == CARET_RETRY_TIMER_ID {
                keytao_core::rt_log!(
                    Level::Info,
                    "ui",
                    "caret_retry_gave_up",
                    attempts = caret_attempts,
                );
            }
            return false;
        };
        // The first timer arming can run before show() has created our HWND.
        // Create a hidden popup to receive the timer; no position is invented.
        if !self.has_live_window()
            && !self.ensure_window(crate::state::fallback_focus_window(), state)
        {
            return false;
        }
        let (armed, newly_armed) = self.arm_timer_on_current_hwnd(timer_id, delay_ms);
        if newly_armed && timer_id == CARET_RETRY_TIMER_ID && diagnostics_enabled() {
            let attempt = caret_attempts + 1;
            append_diagnostic(format!("caret retry attempt={attempt} armed"));
        }
        armed
    }

    pub fn arm_caret_reprobe(&mut self, state: &WeakState) -> bool {
        self.arm_managed_timer(CARET_RETRY_TIMER_ID, state)
    }

    pub fn post_pending_ime_ui(&self) -> bool {
        if !self.has_live_window() {
            return false;
        }
        unsafe { PostMessageW(self.hwnd, PENDING_IME_UI_MESSAGE, WPARAM(0), LPARAM(0)).is_ok() }
    }

    pub(crate) fn set_deployment_hint_polling(&mut self, state: &WeakState, active: bool) {
        if active {
            let _ = self.arm_managed_timer(DEPLOYMENT_HINT_TIMER_ID, state);
        } else if self.has_live_window() {
            unsafe {
                let _ = KillTimer(self.hwnd, DEPLOYMENT_HINT_TIMER_ID);
            }
        }
    }

    pub fn arm_layout_reposition(&mut self, state: &WeakState) -> bool {
        if !self.has_live_window()
            && !self.ensure_window(crate::state::fallback_focus_window(), state)
        {
            return false;
        }
        unsafe { SetTimer(self.hwnd, LAYOUT_REPOSITION_TIMER_ID, 16, None) != 0 }
    }

    pub(crate) fn arm_deferred_keys(&mut self, state: &WeakState) -> bool {
        self.arm_managed_timer(DEFERRED_KEY_TIMER_ID, state)
    }

    pub(crate) fn arm_prediction_poll(&mut self, state: &WeakState) -> bool {
        self.arm_managed_timer(PREDICTION_POLL_TIMER_ID, state)
    }

    pub(crate) fn arm_voice_menu_start(&mut self, state: &WeakState) -> bool {
        self.arm_managed_timer(VOICE_MENU_START_TIMER_ID, state)
    }

    pub(crate) fn ensure_wake_window(&mut self, state: &WeakState) -> bool {
        if !self.has_live_window()
            && !self.ensure_window(crate::state::fallback_focus_window(), state)
        {
            return false;
        }
        if let Some(wake) = &self.engine_wake {
            wake.attach_hwnd(self.hwnd);
        }
        true
    }

    pub(crate) fn arm_probe_retry(&mut self, state: &WeakState, delay_ms: u32) -> bool {
        if !self.has_live_window()
            && !self.ensure_window(crate::state::fallback_focus_window(), state)
        {
            return false;
        }
        unsafe { SetTimer(self.hwnd, PROBE_RETRY_TIMER_ID, delay_ms, None) != 0 }
    }

    pub(crate) fn disarm_probe_retry(&mut self) {
        if !self.has_live_window() {
            return;
        }
        unsafe {
            let _ = KillTimer(self.hwnd, PROBE_RETRY_TIMER_ID);
        }
    }

    pub(crate) fn arm_chord_repeat_poll(&mut self, state: &WeakState) -> bool {
        if !self.has_live_window()
            && !self.ensure_window(crate::state::fallback_focus_window(), state)
        {
            return false;
        }
        unsafe {
            SetTimer(
                self.hwnd,
                CHORD_REPEAT_TIMER_ID,
                crate::preserved_keys::CHORD_REPEAT_POLL_INTERVAL_MS,
                None,
            ) != 0
        }
    }

    pub(crate) fn disarm_chord_repeat_poll(&mut self) {
        if !self.has_live_window() {
            return;
        }
        unsafe {
            let _ = KillTimer(self.hwnd, CHORD_REPEAT_TIMER_ID);
        }
    }

    pub(crate) fn disarm_prediction_poll(&mut self) {
        if !self.has_live_window() {
            return;
        }
        unsafe {
            let _ = KillTimer(self.hwnd, PREDICTION_POLL_TIMER_ID);
        }
    }

    fn disarm_layout_reposition(&mut self) {
        if !self.has_live_window() {
            return;
        }
        unsafe {
            let _ = KillTimer(self.hwnd, LAYOUT_REPOSITION_TIMER_ID);
        }
        if let Some(state) = click_target(self.hwnd).and_then(|target| target.state.upgrade()) {
            state.borrow_mut().layout_reposition_pending = false;
        }
    }

    pub fn disarm_caret_reprobe(&mut self) {
        if !self.has_live_window() {
            return;
        }
        unsafe {
            let _ = KillTimer(self.hwnd, CARET_RETRY_TIMER_ID);
        }
        if let Some(target) = click_target(self.hwnd) {
            target.caret_reprobe_pending.set(false);
        }
    }

    fn stop_card_entrance(&mut self) {
        self.card_entrance_started = None;
        if self.has_live_window() {
            unsafe {
                let _ = KillTimer(self.hwnd, CARD_ENTRANCE_TIMER_ID);
            }
        }
    }

    fn current_card_entrance(&mut self, scale: f32) -> Option<(f32, f32)> {
        let started = self.card_entrance_started?;
        match ai_card::entrance(started.elapsed(), scale) {
            Some(frame) => Some(frame),
            None => {
                self.stop_card_entrance();
                None
            }
        }
    }

    pub(crate) fn tick_card_entrance(&mut self) {
        if !self.visible || self.card_entrance_started.is_none() || self.cached_panel.is_none() {
            self.stop_card_entrance();
            return;
        }
        let scale = self.cached_panel.as_ref().map_or(1.0, |c| c.scale);
        let entrance = self.current_card_entrance(scale);
        let (frame, placed_pos, mut rendered) = {
            let (Some(cached), Some(renderer), Some(target)) =
                (&self.cached_panel, &self.renderer, click_target(self.hwnd))
            else {
                self.stop_card_entrance();
                return;
            };
            let frame = SurfaceFrame {
                moved: false,
                resized: false,
                ..cached.frame
            };
            let placed_pos = ScreenPoint {
                x: frame.window_pos.x + frame.content_offset.0 as i32,
                y: frame.window_pos.y + frame.content_offset.1 as i32,
            };
            (
                frame,
                placed_pos,
                renderer.render_with_pointer_and_motion(
                    &cached.model,
                    cached.scale,
                    &cached.theme,
                    cached.available_width,
                    cached.available_height,
                    cached.preedit_caret,
                    target.hovered.get(),
                    target.pressed.get(),
                    cached.ai_focus,
                    entrance,
                    client_area_animations_enabled(),
                ),
            )
        };
        if self
            .upload_or_recover_cached(&mut rendered, frame, placed_pos, false)
            .is_none()
        {
            self.stop_card_entrance();
            self.last_upload = None;
            return;
        }
        if entrance.is_some() {
            self.last_upload = None;
        }
    }

    pub(crate) fn try_reveal_deferred_loading(&mut self) -> bool {
        if !self.visible {
            return false;
        }
        let Some(cached) = self.cached_panel.as_ref() else {
            return false;
        };
        if !cached.suppressed_loading {
            return false;
        }
        let raw_parts = ai_card::split_panel(&cached.model, cached.raw_ai_focus);
        let now_ms = self.loading_epoch.elapsed().as_millis() as u64;
        if !self.loading_gate.resolve(
            raw_parts.shows_native,
            raw_parts.loading_only,
            self.last_had_card,
            now_ms,
        ) {
            return false;
        }
        let animations_enabled = client_area_animations_enabled();
        let (mut rendered, work, caret_x, anchor_top, caret_y, gap, prefer_above, scale, raw_focus) = {
            let (Some(cached), Some(renderer), Some(target)) =
                (&self.cached_panel, &self.renderer, click_target(self.hwnd))
            else {
                return false;
            };
            (
                renderer.render_with_pointer_and_motion(
                    &cached.model,
                    cached.scale,
                    &cached.theme,
                    cached.available_width,
                    cached.available_height,
                    cached.preedit_caret,
                    target.hovered.get(),
                    target.pressed.get(),
                    cached.raw_ai_focus,
                    None,
                    animations_enabled,
                ),
                cached.work,
                cached.caret_x,
                cached.anchor_top,
                cached.caret_y,
                cached.gap,
                cached.prefer_above,
                cached.scale,
                cached.raw_ai_focus,
            )
        };
        let (w, h) = (rendered.width, rendered.height);
        if w == 0 || h == 0 {
            return false;
        }
        let placed = popup_placement(
            work,
            caret_x,
            anchor_top,
            caret_y,
            w,
            h,
            gap,
            rendered.shadow_inset,
            rendered.native_x,
            prefer_above,
        );
        let frame = plan_surface_frame(
            self.surface_state,
            work,
            placed.position,
            w,
            h,
            scale,
            placed.placed_above,
            !self.click_through,
        );
        let Some(active_frame) =
            self.upload_or_recover_cached(&mut rendered, frame, placed.position, true)
        else {
            return false;
        };
        self.last_upload = None;
        self.last_upload_geometry = UploadGeometry {
            width: w,
            height: h,
            shadow_inset: rendered.shadow_inset,
            native_x: rendered.native_x,
        };
        self.last_had_card = rendered.shows_card;
        self.showing_loading_pill = rendered.loading_only;
        if let Some(cached) = self.cached_panel.as_mut() {
            cached.frame = active_frame;
            cached.ai_focus = raw_focus;
            cached.suppressed_loading = false;
        }
        true
    }

    /// Show/update the panel near caret position (screen coordinates).
    #[allow(clippy::too_many_arguments)]
    pub fn show(
        &mut self,
        ime_state: &ImeState,
        caret_x: i32,
        caret_top: i32,
        caret_y: i32,
        owner_hwnd: HWND,
        state: &WeakState,
        embedded: bool,
        deployment_hint: Option<&str>,
    ) -> bool {
        let started = (!self.visible && runtime_log::enabled(Level::Info)).then(Instant::now);
        let has_content = deployment_hint.is_some()
            || !ime_state.candidates.is_empty()
            || !ime_state.preedit.is_empty()
            || ime_state.prediction_loading;
        if !has_content {
            self.hide();
            return false;
        }
        let (theme, theme_signature) = current_theme();
        let theme_ms = started
            .map(|t| t.elapsed().as_secs_f64() * 1000.0)
            .unwrap_or(0.0);
        let was_visibly_shown =
            self.is_visible() && unsafe { IsWindowVisible(self.hwnd) }.as_bool();
        let prev_had_card = was_visibly_shown && self.last_had_card;
        let prev_loading_gate = was_visibly_shown.then_some(self.loading_gate);
        let win_t0 = started.map(|_| Instant::now());
        if !self.ensure_window(owner_hwnd, state) {
            return false;
        }
        let window_ms = win_t0
            .map(|t| t.elapsed().as_secs_f64() * 1000.0)
            .unwrap_or(0.0);
        let rend_t0 = started.map(|_| Instant::now());
        if !self.ensure_renderer_with_weight(
            theme.font.effective_family.as_deref(),
            theme.font.effective_file.as_deref(),
            theme.font.effective_index,
            theme.font.weight,
        ) {
            return false;
        }
        let renderer_ms = rend_t0
            .map(|t| t.elapsed().as_secs_f64() * 1000.0)
            .unwrap_or(0.0);
        unsafe {
            let _ = KillTimer(self.hwnd, IDLE_TRIM_TIMER_ID);
        }
        let scale = dpi_scale(
            self.owner_hwnd,
            POINT {
                x: caret_x,
                y: caret_y,
            },
        );
        let mut model = candidate_panel_model(ime_state, embedded, &theme);
        if let Some(hint) = deployment_hint {
            model.preedit = Some(hint.to_string());
            model.candidates.clear();
            model.navigation.can_go_previous = false;
            model.navigation.can_go_next = false;
        }
        let preedit_caret = model
            .preedit
            .as_ref()
            .filter(|_| deployment_hint.is_none())
            .map(|preedit| {
                ime_state
                    .cursor
                    .min(preedit.chars().count().saturating_sub(1))
            });
        let mut work = self.available_area(POINT {
            x: caret_x,
            y: caret_y,
        });
        let margin = (theme.panel.screen_margin * scale).round() as i32;
        work.left += margin;
        work.right = (work.right - margin).max(work.left + 1);
        work.top += margin;
        work.bottom = (work.bottom - margin).max(work.top + 1);
        let work_rect = to_screen_rect(work);
        let available_width = (work.right - work.left) as f32;
        let available_height = (work.bottom - work.top) as f32;
        let hovered = click_target(self.hwnd).and_then(|target| target.hovered.get());
        let pressed = click_target(self.hwnd).and_then(|target| target.pressed.get());
        let raw_ai_focus = if deployment_hint.is_some() {
            AiFocus::default()
        } else {
            ai_focus_from_state(ime_state)
        };
        // Input-pane COM calls can reenter the host after ensure_window().
        // Recheck before the cached-upload fast path trusts our visible flag.
        if !self.has_live_window() {
            return false;
        }
        if !unsafe { IsWindowVisible(self.hwnd) }.as_bool() {
            self.visible = false;
            self.last_had_card = false;
            self.showing_loading_pill = false;
            self.surface_state = None;
            self.topmost_ceiling = None;
            self.stop_card_entrance();
        }
        if self.owner_changed_for_show {
            if let Some(gate) = prev_loading_gate {
                self.loading_gate = gate;
            }
        }
        let had_visible_card =
            (self.visible && self.last_had_card) || (self.owner_changed_for_show && prev_had_card);
        let raw_parts = ai_card::split_panel(&model, raw_ai_focus);
        let now_ms = self.loading_epoch.elapsed().as_millis() as u64;
        let allow_loading = self.loading_gate.resolve(
            raw_parts.shows_native,
            raw_parts.loading_only,
            had_visible_card,
            now_ms,
        );
        let suppressed_loading = raw_parts.loading_only && !allow_loading;
        let mut ai_focus = raw_ai_focus;
        if suppressed_loading {
            ai_focus.loading = false;
        }
        let parts_preview = ai_card::split_panel(&model, ai_focus);
        let loading_only = parts_preview.loading_only;
        let prefer_above = deployment_hint.is_none() && is_correction_state(ime_state);
        let anchor_top = if caret_top < caret_y {
            caret_top
        } else if prefer_above {
            caret_y - (theme.font.size * 1.2 * scale).round() as i32
        } else {
            caret_y
        };
        let mut signature = PanelUploadSignature {
            model: value_signature(&(
                &model,
                available_width,
                available_height,
                preedit_caret,
                hovered,
                pressed,
                prefer_above,
                anchor_top,
                ai_focus.habit_only,
            )),
            position: (0, 0),
            scale: scale.to_bits(),
            theme: theme_signature,
            focus: (
                ai_focus.prediction,
                ai_focus.cloud_start,
                ai_focus.cloud_focused,
                ai_focus.loading,
            ),
        };
        let animations_enabled = client_area_animations_enabled();
        if !parts_preview.shows_card || !parts_preview.shows_native {
            self.stop_card_entrance();
        } else if should_start_card_entrance_for_parts(
            parts_preview.shows_card,
            parts_preview.shows_native,
            parts_preview.loading_only,
            had_visible_card,
            animations_enabled,
        ) {
            self.card_entrance_started = Some(Instant::now());
            unsafe {
                let _ = SetTimer(
                    self.hwnd,
                    CARD_ENTRANCE_TIMER_ID,
                    CARD_ENTRANCE_TICK_MS,
                    None,
                );
            }
        }
        let card_entrance = self.current_card_entrance(scale);
        let animating =
            should_animate_loading_sparkle(loading_only, animations_enabled)
                || card_entrance.is_some();
        let gap = (4.0 * scale).round() as i32;
        if !animating {
            if let Some(previous) = self.last_upload {
                if previous.model == signature.model
                    && previous.scale == signature.scale
                    && previous.theme == signature.theme
                    && previous.focus == signature.focus
                {
                    let geom = self.last_upload_geometry;
                    let placed = popup_placement_for_anchor(
                        work,
                        caret_x,
                        anchor_top,
                        caret_y,
                        geom.width,
                        geom.height,
                        gap,
                        geom.shadow_inset,
                        geom.native_x,
                        prefer_above,
                    );
                    signature.position = (placed.position.x, placed.position.y);
                    if placement_can_skip_upload(self.visible, animating, self.last_upload, signature)
                    {
                        if let Some(cached) = self.cached_panel.as_mut() {
                            cached.raw_ai_focus = raw_ai_focus;
                            cached.suppressed_loading = suppressed_loading;
                        }
                        let owner_changed = std::mem::take(&mut self.owner_changed_for_show);
                        unsafe {
                            self.ensure_topmost(true, owner_changed);
                        }
                        return self.has_live_window();
                    }
                }
            }
        }
        let Some(renderer) = &self.renderer else {
            return false;
        };
        let render_t0 = started.map(|_| Instant::now());
        let mut rendered = renderer.render_with_pointer_and_motion(
            &model,
            scale,
            &theme,
            available_width,
            available_height,
            preedit_caret,
            hovered,
            pressed,
            ai_focus,
            card_entrance,
            animations_enabled,
        );
        let render_ms = render_t0
            .map(|t| t.elapsed().as_secs_f64() * 1000.0)
            .unwrap_or(0.0);
        let (w, h) = (rendered.width, rendered.height);
        if w == 0 || h == 0 {
            self.stop_card_entrance();
            if self.visible {
                self.hide();
            }
            return false;
        }
        let inset = rendered.shadow_inset;
        let native_x = rendered.native_x;
        let placed = popup_placement_for_anchor(
            work,
            caret_x,
            anchor_top,
            caret_y,
            w,
            h,
            gap,
            inset,
            native_x,
            prefer_above,
        );
        let prev_surface = self.visible.then_some(self.surface_state).flatten();
        let frame = plan_surface_frame(
            prev_surface,
            work_rect,
            placed.position,
            w,
            h,
            scale,
            placed.placed_above,
            !self.click_through,
        );
        signature.position = (placed.position.x, placed.position.y);
        if diagnostics_enabled() {
            append_diagnostic(format!(
                "panel show caret=({caret_x},{caret_y}) pos=({},{}) size={w}x{h} surf={}x{} win=({},{}) off=({},{})",
                placed.position.x,
                placed.position.y,
                frame.surface_width,
                frame.surface_height,
                frame.window_pos.x,
                frame.window_pos.y,
                frame.content_offset.0,
                frame.content_offset.1,
            ));
        }

        let mut active_frame = frame;
        let upload_t0 = started.map(|_| Instant::now());
        if !unsafe { self.upload_pixels(&rendered.pixels, w, h, frame, rendered.dirty_rect) } {
            // Self-heal if DWM invalidated the layered popup surface after a
            // display switch or monitor disconnect.
            self.reset_for_display_change();
            let retry_frame = plan_surface_frame(
                None,
                work_rect,
                placed.position,
                w,
                h,
                scale,
                placed.placed_above,
                !self.click_through,
            );
            if !self.ensure_window(owner_hwnd, state)
                || !unsafe { self.upload_pixels(&rendered.pixels, w, h, retry_frame, None) }
            {
                self.hide();
                return false;
            }
            active_frame = retry_frame;
        }
        let upload_ms = upload_t0
            .map(|t| t.elapsed().as_secs_f64() * 1000.0)
            .unwrap_or(0.0);
        offset_hit_areas(
            &mut rendered.hit_areas,
            active_frame.content_offset.0 as f32,
            active_frame.content_offset.1 as f32,
        );
        offset_interactive_rects(
            &mut rendered.interactive_rects,
            active_frame.content_offset.0 as f32,
            active_frame.content_offset.1 as f32,
        );
        if let Some(target) = click_target(self.hwnd) {
            *target.hit_areas.borrow_mut() = rendered.hit_areas;
            *target.interactive_rects.borrow_mut() = rendered.interactive_rects;
        }
        self.last_upload = (!animating).then_some(signature);
        self.last_upload_geometry = UploadGeometry {
            width: w,
            height: h,
            shadow_inset: inset,
            native_x,
        };
        self.last_had_card = rendered.shows_card;
        self.showing_loading_pill = rendered.loading_only;
        let _ = rendered.shows_native;
        self.cached_panel = Some(CachedPanel {
            model,
            theme,
            scale,
            available_width,
            available_height,
            preedit_caret,
            work: work_rect,
            caret_x,
            anchor_top,
            caret_y,
            gap,
            prefer_above,
            frame: active_frame,
            ai_focus,
            raw_ai_focus,
            suppressed_loading,
        });
        let was_visible = self.visible;
        let owner_changed = std::mem::take(&mut self.owner_changed_for_show);
        unsafe {
            self.ensure_topmost(was_visible, owner_changed);
        }
        if !self.has_live_window() {
            return false;
        }
        if !was_visible {
            self.visible = true;
            self.notify_ime_event(EVENT_OBJECT_IME_SHOW);
            if let Some(started) = started {
                keytao_core::rt_log!(
                    Level::Info,
                    "ui",
                    "candidate_show",
                    dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                    theme_ms = theme_ms,
                    window_ms = window_ms,
                    renderer_ms = renderer_ms,
                    render_ms = render_ms,
                    upload_ms = upload_ms,
                    candidates = ime_state.candidates.len(),
                    preedit_len = ime_state.preedit.chars().count(),
                );
            }
        }
        if deployment_hint.is_some() {
            unsafe {
                let _ = GdiFlush();
            }
        }
        self.has_live_window()
    }

    pub fn hide(&mut self) {
        self.forget_destroyed_window();
        let started = (self.visible && !self.click_through && runtime_log::enabled(Level::Info))
            .then(Instant::now);
        self.last_upload = None;
        self.last_had_card = false;
        self.showing_loading_pill = false;
        self.owner_changed_for_show = false;
        self.loading_gate.reset();
        self.stop_card_entrance();
        self.cached_panel = None;
        // Release the layered DIB surface on hide so idle host processes retain 0 bytes.
        self.surface = None;
        self.surface_state = None;
        self.topmost_ceiling = None;
        if let Some(target) = click_target(self.hwnd) {
            target.hovered.set(None);
            target.pressed.set(None);
        }
        if !self.hwnd.0.is_null() {
            self.disarm_caret_reprobe();
            self.disarm_layout_reposition();
            unsafe {
                let _ = KillTimer(self.hwnd, MODE_HINT_TIMER_ID);
                if self.visible {
                    let _ = ShowWindow(self.hwnd, SW_HIDE);
                }
            }
            if self.visible {
                self.visible = false;
                self.notify_ime_event(EVENT_OBJECT_IME_HIDE);
                if let Some(started) = started {
                    keytao_core::rt_log!(
                        Level::Info,
                        "ui",
                        "candidate_hide",
                        dur_ms = started.elapsed().as_secs_f64() * 1000.0,
                    );
                }
            }
            if self.click_through {
                // Transient mode-hint popups are rare; release their renderer
                // immediately so hidden hosts never hold a second cache set.
                self.renderer = None;
                self.input_pane = None;
            } else if self.renderer.is_some() {
                unsafe {
                    let _ = SetTimer(self.hwnd, IDLE_TRIM_TIMER_ID, IDLE_TRIM_DELAY_MS, None);
                }
            }
        } else if self.click_through {
            self.renderer = None;
            self.input_pane = None;
        }
    }

    pub(crate) fn refresh_pointer(&mut self) {
        if !self.visible {
            return;
        }
        let scale = self.cached_panel.as_ref().map_or(1.0, |c| c.scale);
        let card_entrance = self.current_card_entrance(scale);
        let (frame, placed_pos, mut rendered) = {
            let (Some(cached), Some(renderer), Some(target)) =
                (&self.cached_panel, &self.renderer, click_target(self.hwnd))
            else {
                return;
            };
            let frame = SurfaceFrame {
                moved: false,
                resized: false,
                ..cached.frame
            };
            let placed_pos = ScreenPoint {
                x: frame.window_pos.x + frame.content_offset.0 as i32,
                y: frame.window_pos.y + frame.content_offset.1 as i32,
            };
            (
                frame,
                placed_pos,
                renderer.render_with_pointer_and_motion(
                    &cached.model,
                    cached.scale,
                    &cached.theme,
                    cached.available_width,
                    cached.available_height,
                    cached.preedit_caret,
                    target.hovered.get(),
                    target.pressed.get(),
                    cached.ai_focus,
                    card_entrance,
                    client_area_animations_enabled(),
                ),
            )
        };
        let _ = self.upload_or_recover_cached(&mut rendered, frame, placed_pos, false);
        self.last_upload = None;
    }

    pub fn show_mode_hint(
        &mut self,
        ime_state: &ImeState,
        caret_x: i32,
        caret_y: i32,
        owner_hwnd: HWND,
        state: &WeakState,
    ) {
        let theme = with_current_theme(Clone::clone);
        if !self.ensure_window(owner_hwnd, state)
            || !self.ensure_renderer_with_weight(
                theme.font.effective_family.as_deref(),
                theme.font.effective_file.as_deref(),
                theme.font.effective_index,
                theme.font.weight,
            )
        {
            return;
        }
        let Some(renderer) = &self.renderer else {
            return;
        };

        let scale = dpi_scale(
            self.owner_hwnd,
            POINT {
                x: caret_x,
                y: caret_y,
            },
        );
        let hint_duration_ms = PanelRenderer::mode_hint_duration_ms(&theme);
        let rendered = renderer.render_mode_hint(
            ime_state.is_english_mode(),
            scale,
            theme,
            ime_state.switch_hint.as_deref(),
        );
        let (w, h) = (rendered.width, rendered.height);
        if w == 0 || h == 0 {
            return;
        }

        let inset = rendered.shadow_inset;
        let anchor_x = caret_x - (w - inset * 2) as i32 / 2;
        let work = self.available_area(POINT {
            x: anchor_x,
            y: caret_y,
        });
        let position = popup_position_in(
            work,
            anchor_x,
            caret_y,
            w,
            h,
            (8.0 * scale).round() as i32,
            inset,
        );

        if !self.has_live_window() {
            return;
        }
        if !unsafe { IsWindowVisible(self.hwnd) }.as_bool() {
            self.visible = false;
            self.surface_state = None;
            self.topmost_ceiling = None;
        }
        let mut was_visible = self.visible;
        let frame = plan_surface_frame(
            was_visible.then_some(self.surface_state).flatten(),
            to_screen_rect(work),
            ScreenPoint {
                x: position.x,
                y: position.y,
            },
            w,
            h,
            scale,
            false,
            false,
        );

        unsafe {
            if !self.upload_pixels(&rendered.pixels, w, h, frame, None) {
                self.reset_for_display_change();
                was_visible = false;
                let retry_frame = plan_surface_frame(
                    None,
                    to_screen_rect(work),
                    ScreenPoint {
                        x: position.x,
                        y: position.y,
                    },
                    w,
                    h,
                    scale,
                    false,
                    false,
                );
                if !self.ensure_window(owner_hwnd, state)
                    || !self.upload_pixels(&rendered.pixels, w, h, retry_frame, None)
                {
                    self.hide();
                    return;
                }
            }
            let owner_changed = std::mem::take(&mut self.owner_changed_for_show);
            self.ensure_topmost(was_visible, owner_changed);
            if !self.has_live_window() {
                return;
            }
            let _ = SetTimer(self.hwnd, MODE_HINT_TIMER_ID, hint_duration_ms, None);
        }
        self.visible = true;
        if !was_visible {
            self.notify_ime_event(EVENT_OBJECT_IME_SHOW);
        }
    }

    fn upload_or_recover_cached(
        &mut self,
        rendered: &mut RenderedPanel,
        frame: SurfaceFrame,
        placed_pos: ScreenPoint,
        update_hit_areas_on_direct: bool,
    ) -> Option<SurfaceFrame> {
        let (w, h) = (rendered.width, rendered.height);
        let (active_frame, update_hit_areas) =
            if unsafe { self.upload_pixels(&rendered.pixels, w, h, frame, rendered.dirty_rect) } {
                (frame, update_hit_areas_on_direct)
            } else {
                let state = click_target(self.hwnd).map(|target| target.state.clone())?;
                let hovered = click_target(self.hwnd).and_then(|target| target.hovered.get());
                let pressed = click_target(self.hwnd).and_then(|target| target.pressed.get());
                let owner_hwnd = self.owner_hwnd;
                let saved_cached = self.cached_panel.take()?;
                let saved_had_card = self.last_had_card;
                let saved_loading_pill = self.showing_loading_pill;
                let saved_loading_gate = self.loading_gate;
                let saved_entrance = self.card_entrance_started;

                self.reset_for_display_change();
                let retry_frame = plan_surface_frame(
                    None,
                    saved_cached.work,
                    placed_pos,
                    w,
                    h,
                    saved_cached.scale,
                    frame.placed_above,
                    !self.click_through,
                );
                if !self.ensure_window(owner_hwnd, &state)
                    || !unsafe { self.upload_pixels(&rendered.pixels, w, h, retry_frame, None) }
                {
                    self.hide();
                    return None;
                }
                if let Some(target) = click_target(self.hwnd) {
                    target.hovered.set(hovered);
                    target.pressed.set(pressed);
                }
                self.last_upload = None;
                self.last_had_card = saved_had_card;
                self.showing_loading_pill = saved_loading_pill;
                self.loading_gate = saved_loading_gate;
                self.card_entrance_started = saved_entrance;
                if self.card_entrance_started.is_some() {
                    unsafe {
                        let _ = SetTimer(
                            self.hwnd,
                            CARD_ENTRANCE_TIMER_ID,
                            CARD_ENTRANCE_TICK_MS,
                            None,
                        );
                    }
                }
                let mut restored = saved_cached;
                restored.frame = retry_frame;
                self.cached_panel = Some(restored);
                let owner_changed = std::mem::take(&mut self.owner_changed_for_show);
                unsafe {
                    self.ensure_topmost(false, owner_changed);
                }
                if !self.has_live_window() {
                    self.hide();
                    return None;
                }
                self.visible = true;
                self.notify_ime_event(EVENT_OBJECT_IME_SHOW);
                (retry_frame, true)
            };
        if update_hit_areas {
            offset_hit_areas(
                &mut rendered.hit_areas,
                active_frame.content_offset.0 as f32,
                active_frame.content_offset.1 as f32,
            );
            offset_interactive_rects(
                &mut rendered.interactive_rects,
                active_frame.content_offset.0 as f32,
                active_frame.content_offset.1 as f32,
            );
            if let Some(target) = click_target(self.hwnd) {
                *target.hit_areas.borrow_mut() = std::mem::take(&mut rendered.hit_areas);
                *target.interactive_rects.borrow_mut() =
                    std::mem::take(&mut rendered.interactive_rects);
            }
        }
        Some(active_frame)
    }

    /// Upload BGRA pixel buffer via UpdateLayeredWindowIndirect (per-pixel alpha).
    ///
    /// The layered HWND keeps one size while visible, so DWM can keep its
    /// redirection surface. When the surface size and window origin are unchanged,
    /// `prcDirty` restricts the copy to the union of old and new content bounds,
    /// falling back immediately to a full upload (`prcDirty = NULL`) if rejected.
    unsafe fn upload_pixels(
        &mut self,
        pixels: &[u8],
        content_w: u32,
        content_h: u32,
        frame: SurfaceFrame,
        partial_dirty: Option<(u32, u32, u32, u32)>,
    ) -> bool {
        if !self.has_live_window() {
            return false;
        }
        let screen_dc = GetDC(HWND(std::ptr::null_mut()));
        let needs_surface = self.surface.as_ref().is_none_or(|surface| {
            surface.width != frame.surface_width || surface.height != frame.surface_height
        });
        if needs_surface {
            self.surface =
                LayeredSurface::new(screen_dc, frame.surface_width, frame.surface_height);
        }
        let Some(surface) = self.surface.as_mut() else {
            ReleaseDC(HWND(std::ptr::null_mut()), screen_dc);
            return false;
        };

        let effective_partial = if needs_surface || self.surface_state.is_none() {
            None
        } else {
            partial_dirty
        };
        let Some(dirty_rect) = surface.blit_at(
            pixels,
            content_w,
            content_h,
            frame.content_offset.0,
            frame.content_offset.1,
            effective_partial,
        ) else {
            ReleaseDC(HWND(std::ptr::null_mut()), screen_dc);
            return false;
        };

        let blend = BLENDFUNCTION {
            BlendOp: AC_SRC_OVER as u8,
            BlendFlags: 0,
            SourceConstantAlpha: 255,
            AlphaFormat: AC_SRC_ALPHA as u8,
        };
        let pt_dst = POINT {
            x: frame.window_pos.x,
            y: frame.window_pos.y,
        };
        let pt_src = POINT { x: 0, y: 0 };
        let sz = SIZE {
            cx: frame.surface_width as i32,
            cy: frame.surface_height as i32,
        };
        let can_use_dirty = !needs_surface && self.surface_state.is_some() && !frame.moved;
        let upload_result =
            run_layered_upload(&mut self.force_full_upload, can_use_dirty, |use_dirty| {
                let info = UPDATELAYEREDWINDOWINFO {
                    cbSize: std::mem::size_of::<UPDATELAYEREDWINDOWINFO>() as u32,
                    hdcDst: screen_dc,
                    pptDst: &pt_dst,
                    // Windows reports success without a size but keeps the old picture.
                    psize: &sz,
                    hdcSrc: surface.mem_dc,
                    pptSrc: &pt_src,
                    crKey: COLORREF(0),
                    pblend: &blend,
                    dwFlags: ULW_ALPHA,
                    prcDirty: if use_dirty {
                        &dirty_rect
                    } else {
                        std::ptr::null()
                    },
                };
                UpdateLayeredWindowIndirect(self.hwnd, &info).ok()
            });
        if let Err(error) = &upload_result {
            keytao_core::rt_log!(
                Level::Info,
                "error",
                "candidate_window_upload_failed",
                hwnd = self.hwnd.0 as usize,
                hr = error.code().0,
            );
        }
        let uploaded = upload_result.is_ok();
        if uploaded {
            self.surface_state = Some(frame.state());
            self.notify_ime_event(EVENT_OBJECT_IME_CHANGE);
        } else {
            self.surface_state = None;
        }

        ReleaseDC(HWND(std::ptr::null_mut()), screen_dc);
        uploaded && self.has_live_window()
    }

    fn notify_ime_event(&self, event: u32) {
        if !self.has_live_window() {
            return;
        }
        unsafe {
            NotifyWinEvent(event, self.hwnd, OBJID_CLIENT.0, 0);
        }
    }
}

impl Drop for CandidateWindow {
    fn drop(&mut self) {
        unsafe {
            if self.has_live_window() {
                let _ = DestroyWindow(self.hwnd);
            }
        }
    }
}

#[cfg(test)]
#[path = "flicker_screen_tests.rs"]
mod flicker_screen_tests;

#[cfg(test)]
mod tests {
    use keytao_theme::{
        CandidateOptionModel, CandidatePanelModel, PageNavigationModel, PanelOrientation,
        ResolvedCapabilities,
    };
    use windows::Win32::Foundation::RECT;

    use super::{
        can_skip_panel_upload, caret_retry_delay_ms, popup_position_in, render_scale_for_dpi,
        subtract_touch_keyboard, value_signature, PanelUploadSignature,
    };
    use keytao_theme::panel_hit::{PanelClick, PanelHitAreas, PanelRect};

    fn work_area() -> RECT {
        RECT {
            left: 0,
            top: 0,
            right: 1920,
            bottom: 1080,
        }
    }

    #[test]
    fn first_caret_retry_creates_a_hidden_window_and_receives_its_timer() {
        use std::rc::Rc;
        use windows::Win32::{
            Foundation::{LPARAM, WPARAM},
            UI::WindowsAndMessaging::{IsWindowVisible, SendMessageW, WM_TIMER},
        };

        let state = crate::state::new_shared_state();
        state.borrow_mut().caret_retry_active = true;
        let mut window = super::CandidateWindow::new();
        assert!(window.hwnd.0.is_null());
        assert!(window.arm_caret_reprobe(&Rc::downgrade(&state)));
        assert!(!window.hwnd.0.is_null());
        assert!(!unsafe { IsWindowVisible(window.hwnd) }.as_bool());
        assert!(super::click_target(window.hwnd)
            .unwrap()
            .caret_reprobe_pending
            .get());
        // Deliver the timer through Win32 to exercise the window procedure and
        // its weak state reference without waiting on the test runner's pump.
        unsafe {
            SendMessageW(
                window.hwnd,
                WM_TIMER,
                WPARAM(super::CARET_RETRY_TIMER_ID),
                LPARAM(0),
            );
        }
        assert_eq!(state.borrow().caret_retry_attempts, 1);
        assert!(!super::click_target(window.hwnd)
            .unwrap()
            .caret_reprobe_pending
            .get());
        assert!(!window.visible);
    }

    #[test]
    fn layout_reposition_can_start_before_the_first_panel_show() {
        let state = crate::state::new_shared_state();
        let mut window = super::CandidateWindow::new();
        assert!(window.arm_layout_reposition(&std::rc::Rc::downgrade(&state)));
        assert!(!window.hwnd.0.is_null());
        assert!(!window.visible);
    }

    #[test]
    fn caret_retry_does_not_create_a_window_for_a_released_service() {
        let mut window = super::CandidateWindow::new();
        assert!(!window.arm_caret_reprobe(&std::rc::Weak::new()));
        assert!(window.hwnd.0.is_null());
    }

    #[test]
    fn owner_destruction_recreates_candidate_and_mode_hint_windows() {
        use windows::Win32::UI::WindowsAndMessaging::{IsWindow, IsWindowVisible};

        let state = crate::state::new_shared_state();
        let weak = std::rc::Rc::downgrade(&state);
        for click_through in [false, true] {
            let mut owner = super::CandidateWindow::new();
            assert!(owner.ensure_window(Default::default(), &weak));
            let mut popup = if click_through {
                super::CandidateWindow::new_mode_hint()
            } else {
                super::CandidateWindow::new()
            };
            assert!(popup.ensure_window(owner.hwnd, &weak));
            let old_hwnd = popup.hwnd;
            let old_lifetime = std::rc::Rc::clone(&popup.alive);
            assert!(old_lifetime.get());

            // Win32 destroys owned popups when their owner is destroyed.
            // All these windows stay hidden and never take keyboard focus.
            drop(owner);
            assert!(!old_lifetime.get());
            assert!(!unsafe { IsWindow(old_hwnd) }.as_bool());
            assert!(!popup.post_pending_ime_ui());
            assert!(popup.ensure_window(Default::default(), &weak));
            assert!(popup.has_live_window());
            assert!(!std::rc::Rc::ptr_eq(&popup.alive, &old_lifetime));
            assert!(unsafe { IsWindow(popup.hwnd) }.as_bool());
            assert!(!unsafe { IsWindowVisible(popup.hwnd) }.as_bool());
            assert!(!popup.visible);
        }
    }

    #[test]
    fn caret_and_layout_timers_recover_after_owner_destruction() {
        use windows::Win32::{
            Foundation::{LPARAM, WPARAM},
            UI::WindowsAndMessaging::{KillTimer, SendMessageW, WM_TIMER},
        };

        let state = crate::state::new_shared_state();
        let weak = std::rc::Rc::downgrade(&state);
        let mut owner = super::CandidateWindow::new();
        assert!(owner.ensure_window(Default::default(), &weak));
        let mut popup = super::CandidateWindow::new();
        assert!(popup.ensure_window(owner.hwnd, &weak));
        state.borrow_mut().caret_retry_active = true;
        assert!(popup.arm_caret_reprobe(&weak));
        drop(owner);

        assert!(popup.arm_caret_reprobe(&weak));
        assert!(popup.has_live_window());
        unsafe {
            SendMessageW(
                popup.hwnd,
                WM_TIMER,
                WPARAM(super::CARET_RETRY_TIMER_ID),
                LPARAM(0),
            );
        }
        assert_eq!(state.borrow().caret_retry_attempts, 1);
        assert!(!super::click_target(popup.hwnd)
            .unwrap()
            .caret_reprobe_pending
            .get());

        // Exercise the independent layout timer's recreation entry point too.
        unsafe { windows::Win32::UI::WindowsAndMessaging::DestroyWindow(popup.hwnd).unwrap() };
        assert!(!popup.has_live_window());
        assert!(popup.arm_layout_reposition(&weak));
        assert!(popup.has_live_window());
        assert!(unsafe { KillTimer(popup.hwnd, super::LAYOUT_REPOSITION_TIMER_ID) }.is_ok());
    }

    #[test]
    fn destroyed_window_never_reuses_an_unrelated_live_handle() {
        use windows::Win32::UI::WindowsAndMessaging::{
            DestroyWindow, IsWindow, KillTimer, SetTimer,
        };

        let state = crate::state::new_shared_state();
        let weak = std::rc::Rc::downgrade(&state);
        let mut popup = super::CandidateWindow::new();
        assert!(popup.ensure_window(Default::default(), &weak));
        unsafe { DestroyWindow(popup.hwnd).unwrap() };
        assert!(!popup.has_live_window());

        let mut unrelated = super::CandidateWindow::new();
        assert!(unrelated.ensure_window(Default::default(), &weak));
        // Deterministically model Windows reusing the numeric HWND. A plain
        // IsWindow check would accept it, but this popup's lifetime has ended.
        popup.hwnd = unrelated.hwnd;
        assert!(unsafe { IsWindow(popup.hwnd) }.as_bool());
        assert_ne!(
            unsafe { SetTimer(unrelated.hwnd, super::CARET_RETRY_TIMER_ID, 1000, None) },
            0
        );
        assert!(!popup.post_pending_ime_ui());
        popup.disarm_caret_reprobe();
        assert!(unsafe { KillTimer(unrelated.hwnd, super::CARET_RETRY_TIMER_ID) }.is_ok());
        assert!(popup.ensure_window(Default::default(), &weak));
        assert_ne!(popup.hwnd, unrelated.hwnd);
        assert!(unrelated.has_live_window());

        unsafe { DestroyWindow(popup.hwnd).unwrap() };
        popup.hwnd = unrelated.hwnd;
        popup.hide();
        assert!(unrelated.has_live_window());
        popup.hwnd = unrelated.hwnd;
        drop(popup);
        assert!(unrelated.has_live_window());
        assert!(unsafe { IsWindow(unrelated.hwnd) }.as_bool());
    }

    #[test]
    fn externally_hidden_window_invalidates_the_cached_visible_flag() {
        use windows::Win32::UI::WindowsAndMessaging::{ShowWindow, SW_HIDE};

        let state = crate::state::new_shared_state();
        let weak = std::rc::Rc::downgrade(&state);
        let mut popup = super::CandidateWindow::new();
        assert!(popup.ensure_window(Default::default(), &weak));
        // Seed the state left after an external hide without ever showing UI.
        popup.visible = true;
        unsafe {
            let _ = ShowWindow(popup.hwnd, SW_HIDE);
        }
        assert!(popup.ensure_window(Default::default(), &weak));
        assert!(!popup.visible);
    }

    #[test]
    fn panel_upload_skips_only_an_equal_visible_signature() {
        let signature = PanelUploadSignature {
            model: 1,
            position: (200, 300),
            scale: 1.23_f32.to_bits(),
            theme: 2,
            focus: (false, Some(4), false, false),
        };
        assert!(can_skip_panel_upload(true, Some(signature), signature));
        assert!(!can_skip_panel_upload(false, Some(signature), signature));
        assert!(!can_skip_panel_upload(true, None, signature));
        for changed in [
            PanelUploadSignature {
                model: 3,
                ..signature
            },
            PanelUploadSignature {
                position: (201, 300),
                ..signature
            },
            PanelUploadSignature {
                scale: 1.64_f32.to_bits(),
                ..signature
            },
            PanelUploadSignature {
                theme: 4,
                ..signature
            },
            PanelUploadSignature {
                focus: (false, Some(4), true, false),
                ..signature
            },
        ] {
            assert!(!can_skip_panel_upload(true, Some(signature), changed));
        }
    }

    #[test]
    fn panel_signature_covers_the_full_model_not_only_candidate_text() {
        let model = CandidatePanelModel {
            preedit: Some("n|i".to_owned()),
            orientation: PanelOrientation::Horizontal,
            candidates: vec![CandidateOptionModel {
                index: 0,
                label: "1".to_owned(),
                text: "candidate".to_owned(),
                comment: None,
                selected: true,
                ..CandidateOptionModel::default()
            }],
            navigation: PageNavigationModel {
                can_go_previous: false,
                can_go_next: true,
            },
            capabilities: ResolvedCapabilities {
                custom_colors: true,
                vertical: true,
                hover: true,
                shadow: true,
                separator: true,
                system_lookup_table_only: false,
            },
        };
        let signature = value_signature(&model);
        assert_eq!(signature, value_signature(&model.clone()));
        let changes: [fn(&mut CandidatePanelModel); 8] = [
            |model| model.preedit = Some("ni|".to_owned()),
            |model| model.orientation = PanelOrientation::Vertical,
            |model| model.candidates[0].index = 1,
            |model| model.candidates[0].label = "a".to_owned(),
            |model| model.candidates[0].comment = Some("comment".to_owned()),
            |model| model.candidates[0].selected = false,
            |model| model.navigation.can_go_next = false,
            |model| model.capabilities.separator = false,
        ];
        for change in changes {
            let mut changed = model.clone();
            change(&mut changed);
            assert_ne!(signature, value_signature(&changed));
        }
    }

    #[test]
    fn render_scale_converts_resolved_dips_to_monitor_pixels() {
        assert!((render_scale_for_dpi(96) - 1.0).abs() < 0.001);
        assert!((render_scale_for_dpi(144) - 1.5).abs() < 0.001);
        assert!((render_scale_for_dpi(192) - 2.0).abs() < 0.001);
    }

    #[test]
    fn caret_retry_uses_bounded_exponential_backoff() {
        assert_eq!(caret_retry_delay_ms(0), Some(16));
        assert_eq!(caret_retry_delay_ms(1), Some(32));
        assert_eq!(caret_retry_delay_ms(2), Some(64));
        assert_eq!(caret_retry_delay_ms(3), Some(128));
        assert_eq!(caret_retry_delay_ms(4), Some(256));
        assert_eq!(caret_retry_delay_ms(5), None);
    }

    #[test]
    fn touch_keyboard_is_carved_out_of_the_work_area() {
        let pane = RECT {
            left: 0,
            top: 700,
            right: 1920,
            bottom: 1080,
        };
        assert_eq!(subtract_touch_keyboard(work_area(), pane).bottom, 700);

        // A pane on another monitor, or one that covers everything, is ignored.
        let elsewhere = RECT {
            left: 2000,
            top: 700,
            right: 3800,
            bottom: 1080,
        };
        assert_eq!(subtract_touch_keyboard(work_area(), elsewhere).bottom, 1080);
        let covering = RECT {
            left: 0,
            top: 0,
            right: 1920,
            bottom: 1080,
        };
        assert_eq!(subtract_touch_keyboard(work_area(), covering).bottom, 1080);
    }

    #[test]
    fn panel_flips_above_the_caret_when_the_touch_keyboard_takes_the_bottom() {
        let work = subtract_touch_keyboard(
            work_area(),
            RECT {
                left: 0,
                top: 700,
                right: 1920,
                bottom: 1080,
            },
        );
        let position = popup_position_in(work, 300, 660, 400, 120, 4, 0);
        assert!(position.y + 120 <= 700, "panel must stay above the pane");
    }

    #[test]
    fn shadow_inset_keeps_the_panel_body_at_the_caret() {
        for scale in [1.0_f32, 1.25, 2.0] {
            let inset = (24.0 * scale).ceil() as i32;
            let width = (200.0 * scale) as u32 + 2 * inset as u32;
            let height = (80.0 * scale) as u32 + 2 * inset as u32;
            let gap = (4.0 * scale).round() as i32;
            let below = popup_position_in(work_area(), 300, 200, width, height, gap, inset as u32);
            assert_eq!((below.x + inset, below.y + inset), (300, 200 + gap));
            let caret_y = work_area().bottom - inset - gap;
            let above = popup_position_in(work_area(), 300, caret_y, width, height, gap, inset as u32);
            assert_eq!(above.x + inset, 300);
            assert_eq!(above.y + height as i32 - inset, caret_y - gap);
        }
    }

    #[test]
    fn shadow_window_clamps_to_the_work_area_and_centers_mode_hint_body() {
        let work = work_area();
        let (width, height, inset) = (248, 128, 24);
        for caret_x in [-20, 1910] {
            let position = popup_position_in(work, caret_x, 200, width, height, 4, inset);
            assert!(position.x >= work.left);
            assert!(position.x + width as i32 <= work.right);
        }
        for caret_y in [0, 2000] {
            let position = popup_position_in(work, 300, caret_y, width, height, 4, inset);
            assert!(position.y >= work.top);
            assert!(position.y + height as i32 <= work.bottom);
        }
        let anchor_x = 300 - (width - inset * 2) as i32 / 2;
        for caret_y in [200, 1050] {
            let position = popup_position_in(work, anchor_x, caret_y, width, height, 8, inset);
            assert_eq!(position.x + width as i32 / 2, 300);
            if caret_y == 200 {
                assert_eq!(position.y + inset as i32, caret_y + 8);
            } else {
                assert_eq!(position.y + height as i32 - inset as i32, caret_y - 8);
            }
        }
    }

    #[test]
    fn clicks_map_to_candidates_and_paging() {
        let hit_areas = PanelHitAreas {
            candidates: vec![
                PanelRect {
                    x: 0.0,
                    y: 0.0,
                    width: 50.0,
                    height: 30.0,
                },
                PanelRect {
                    x: 50.0,
                    y: 0.0,
                    width: 50.0,
                    height: 30.0,
                },
            ],
            previous_page: Some(PanelRect {
                x: 100.0,
                y: 0.0,
                width: 20.0,
                height: 30.0,
            }),
            next_page: Some(PanelRect {
                x: 120.0,
                y: 0.0,
                width: 20.0,
                height: 30.0,
            }),
        };
        assert_eq!(
            hit_areas.click_at(10.0, 10.0),
            Some(PanelClick::Candidate(0))
        );
        assert_eq!(
            hit_areas.click_at(60.0, 10.0),
            Some(PanelClick::Candidate(1))
        );
        assert_eq!(
            hit_areas.click_at(105.0, 10.0),
            Some(PanelClick::PreviousPage)
        );
        assert_eq!(hit_areas.click_at(125.0, 10.0), Some(PanelClick::NextPage));
        assert_eq!(hit_areas.click_at(300.0, 10.0), None);
    }

    #[test]
    fn ensure_renderer_tracks_file_and_index_and_drops_stale_renderer() {
        let mut window = super::CandidateWindow::new();
        assert!(window.ensure_renderer(Some("KeyTaoMissing"), Some(r"C:\missing\a.ttf"), 0));
        assert!(!window.renderer.as_ref().unwrap().imported_loaded());
        let first_fonts = std::sync::Arc::clone(window.renderer.as_ref().unwrap().fonts());
        // Same family + file + index avoids retrying on every paint while unchanged.
        assert!(window.ensure_renderer(Some("KeyTaoMissing"), Some(r"C:\missing\a.ttf"), 0));
        assert!(std::sync::Arc::ptr_eq(
            &first_fonts,
            window.renderer.as_ref().unwrap().fonts()
        ));
        // Changing only the file or index invalidates the renderer.
        assert!(window.ensure_renderer(Some("KeyTaoMissing"), Some(r"C:\missing\b.ttf"), 0));
        let second_fonts = std::sync::Arc::clone(window.renderer.as_ref().unwrap().fonts());
        assert!(!std::sync::Arc::ptr_eq(&first_fonts, &second_fonts));
        assert!(window.ensure_renderer(Some("KeyTaoMissing"), Some(r"C:\missing\b.ttf"), 1));
        assert!(!std::sync::Arc::ptr_eq(
            &second_fonts,
            window.renderer.as_ref().unwrap().fonts()
        ));
        // Dropping a failed renderer lets a re-imported font retry cleanly.
        window.drop_renderer_if_failed();
        assert!(window.renderer.is_none());
        // Leaving the imported font drops a stale renderer immediately.
        assert!(window.ensure_renderer(Some("KeyTaoMissing"), Some(r"C:\missing\b.ttf"), 1));
        window.drop_renderer_if_stale(None, None, 0);
        assert!(window.renderer.is_none());
        crate::panel::clear_font_cache();
    }

    #[test]
    fn card_entrance_stops_on_hide_and_after_duration_and_never_runs_when_empty() {
        let state = crate::state::new_shared_state();
        let weak = std::rc::Rc::downgrade(&state);
        let mut window = super::CandidateWindow::new();
        assert!(window.ensure_window(Default::default(), &weak));
        assert!(window.card_entrance_started.is_none());

        // An expired entrance stops itself cleanly.
        window.card_entrance_started = Some(
            std::time::Instant::now() - std::time::Duration::from_millis(250),
        );
        assert!(window.current_card_entrance(1.0).is_none());
        assert!(window.card_entrance_started.is_none());

        // Active entrance stops on hide.
        window.card_entrance_started = Some(std::time::Instant::now());
        window.hide();
        assert!(window.card_entrance_started.is_none());
        assert!(!window.last_had_card);
        assert!(window.surface.is_none());
        assert!(window.surface_state.is_none());
        assert!(window.topmost_ceiling.is_none());
    }

    #[test]
    fn hide_frees_layered_surface() {
        let mut window = super::CandidateWindow::new();
        let null_hwnd = windows::Win32::Foundation::HWND::default();
        let screen_dc = unsafe { windows::Win32::Graphics::Gdi::GetDC(null_hwnd) };
        window.surface = unsafe { super::LayeredSurface::new(screen_dc, 768, 192) };
        unsafe {
            windows::Win32::Graphics::Gdi::ReleaseDC(null_hwnd, screen_dc);
        }
        assert!(window.surface.is_some());
        window.hide();
        assert!(window.surface.is_none());
        assert!(window.surface_state.is_none());
        assert!(!window.owner_changed_for_show);
    }

    #[test]
    fn ensure_window_rearms_all_live_timers_after_handle_replacement() {
        use std::time::Instant;
        use windows::Win32::UI::WindowsAndMessaging::KillTimer;

        let state = crate::state::new_shared_state();
        let weak = std::rc::Rc::downgrade(&state);
        {
            let mut st = state.borrow_mut();
            st.prediction_poll_ticks = 10;
            st.caret_retry_active = true;
            st.caret_retry_attempts = 1;
            st.deployment_hint = Some("deploying".to_owned());
            assert!(st.deferred_keys.defer_failed(
                crate::deferred_keys::DeferredKey {
                    keysym: 0x61,
                    mods: 0,
                    enter: false,
                    modifier_tap: false,
                    is_repeat: false,
                },
                false,
                Instant::now(),
            ));
            st.pending_voice_menu_start = Some(crate::voice_state::PendingVoiceMenuStart::new(
                1,
                None,
                Instant::now(),
            ));
        }

        let mut owner1 = super::CandidateWindow::new();
        let mut owner2 = super::CandidateWindow::new();
        assert!(owner1.ensure_window(Default::default(), &weak));
        assert!(owner2.ensure_window(Default::default(), &weak));

        let mut popup = super::CandidateWindow::new();
        assert!(popup.ensure_window(owner1.hwnd, &weak));
        let hwnd_1 = popup.hwnd;

        // Owner change destroys hwnd_1 and creates hwnd_2; every live timer must be re-armed.
        assert!(popup.ensure_window(owner2.hwnd, &weak));
        assert_ne!(popup.hwnd, hwnd_1);
        assert!(super::click_target(popup.hwnd)
            .unwrap()
            .caret_reprobe_pending
            .get());
        for timer_id in [
            super::PREDICTION_POLL_TIMER_ID,
            super::CARET_RETRY_TIMER_ID,
            super::DEPLOYMENT_HINT_TIMER_ID,
            super::DEFERRED_KEY_TIMER_ID,
            super::VOICE_MENU_START_TIMER_ID,
        ] {
            assert!(
                unsafe { KillTimer(popup.hwnd, timer_id) }.is_ok(),
                "live timer {timer_id} was lost on owner-change handle replacement"
            );
        }

        // DPI/display change destroys hwnd_2 and creates hwnd_3; every live timer must be re-armed.
        let hwnd_2 = popup.hwnd;
        popup.display_changed.set(true);
        assert!(popup.ensure_window(owner2.hwnd, &weak));
        assert_ne!(popup.hwnd, hwnd_2);
        for timer_id in [
            super::PREDICTION_POLL_TIMER_ID,
            super::CARET_RETRY_TIMER_ID,
            super::DEPLOYMENT_HINT_TIMER_ID,
            super::DEFERRED_KEY_TIMER_ID,
            super::VOICE_MENU_START_TIMER_ID,
        ] {
            assert!(
                unsafe { KillTimer(popup.hwnd, timer_id) }.is_ok(),
                "live timer {timer_id} was lost on display-change handle replacement"
            );
        }

        // Inactive timers must not be armed on the replacement handle.
        {
            let mut st = state.borrow_mut();
            st.prediction_poll_ticks = 0;
            st.deployment_hint = None;
        }
        assert!(popup.ensure_window(owner1.hwnd, &weak));
        assert!(unsafe { KillTimer(popup.hwnd, super::PREDICTION_POLL_TIMER_ID) }.is_err());
        assert!(unsafe { KillTimer(popup.hwnd, super::DEPLOYMENT_HINT_TIMER_ID) }.is_err());
        for timer_id in [
            super::CARET_RETRY_TIMER_ID,
            super::DEFERRED_KEY_TIMER_ID,
            super::VOICE_MENU_START_TIMER_ID,
        ] {
            assert!(
                unsafe { KillTimer(popup.hwnd, timer_id) }.is_ok(),
                "remaining live timer {timer_id} was lost on handle replacement"
            );
        }

        // Mode-hint popup (click_through) must never steal candidate-window timers.
        let mut mode_hint = super::CandidateWindow::new_mode_hint();
        assert!(mode_hint.ensure_window(owner1.hwnd, &weak));
        for timer_id in [
            super::PREDICTION_POLL_TIMER_ID,
            super::CARET_RETRY_TIMER_ID,
            super::DEPLOYMENT_HINT_TIMER_ID,
            super::DEFERRED_KEY_TIMER_ID,
            super::VOICE_MENU_START_TIMER_ID,
        ] {
            assert!(
                unsafe { KillTimer(mode_hint.hwnd, timer_id) }.is_err(),
                "mode-hint window unexpectedly armed candidate timer {timer_id}"
            );
        }
    }
}
