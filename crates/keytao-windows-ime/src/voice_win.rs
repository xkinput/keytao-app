//! Floating Win32 layered voice-input bar and state-driven window sync.
//!
//! Nothing is created before the first `VoiceToggle`: no window, no timer, no
//! worker thread, no pipe connection. The pipe worker lives beside `VoiceWindow`
//! in `TsfState` and touches neither Win32 windows nor COM, so toggle, cancel,
//! poll, and close reach it even while `VoiceWindow` is detached.
//!
//! All window reconciliation goes through the single function
//! `sync_voice_window`, backed by `voice_runtime::sync_voice_window_with`.
//! `Deactivate` raises the window epoch, stops the worker + interrupts
//! in-flight I/O via `CancelIoEx` without joining, kills all timers, and
//! destroys the window.

use std::{
    cell::{Cell, RefCell},
    collections::VecDeque,
    rc::Rc,
    sync::{
        atomic::{AtomicIsize, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

use keytao_ime_ipc::{VoicePhase, VoiceView};
use keytao_theme::voice_bar::{
    fade_state, place_voice_bar, LevelMeter, Rect as BarRect, Size as BarSize, VoiceBarButtonAction,
    VoiceBarPhase,
};
use windows::{
    core::{Interface, Result},
    Win32::{
        Foundation::{COLORREF, HWND, LPARAM, LRESULT, POINT, RECT, SIZE, WPARAM},
        Graphics::Gdi::{
            CreateCompatibleDC, CreateDIBSection, DeleteDC, DeleteObject, GdiFlush, GetDC,
            ReleaseDC, ScreenToClient, SelectObject, AC_SRC_ALPHA, AC_SRC_OVER, BITMAPINFO,
            BITMAPINFOHEADER, BI_RGB, BLENDFUNCTION, DIB_RGB_COLORS, HBITMAP, HGDIOBJ,
        },
        System::Threading::{GetCurrentProcessId, GetCurrentThreadId},
        UI::{
            Input::KeyboardAndMouse::GetFocus,
            TextServices::ITfContext,
            WindowsAndMessaging::{
                CreateWindowExW, DefWindowProcW, DestroyWindow, GetAncestor, GetForegroundWindow,
                GetWindowLongPtrW, GetWindowRect, GetWindowThreadProcessId, IsWindow, KillTimer,
                PostMessageW, RegisterClassExW, SetTimer, SetWindowLongPtrW, SetWindowPos,
                ShowWindow, UpdateLayeredWindow, CW_USEDEFAULT, GA_ROOT, GWLP_USERDATA, HTCLIENT,
                HTTRANSPARENT, HWND_TOPMOST, MA_NOACTIVATE, SWP_NOACTIVATE, SWP_NOMOVE,
                SWP_NOSIZE, SWP_SHOWWINDOW, SW_HIDE, ULW_ALPHA, WM_APP, WM_DISPLAYCHANGE,
                WM_DPICHANGED, WM_LBUTTONUP, WM_MOUSEACTIVATE, WM_NCDESTROY, WM_NCHITTEST,
                WM_SETTINGCHANGE, WM_TIMER, WNDCLASSEXW, WS_EX_LAYERED, WS_EX_NOACTIVATE,
                WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
            },
        },
    },
};

use crate::{
    app_actions::{launch_action, AppAction},
    candidate_win::{
        clear_host_backdrop, client_area_animations_enabled, dpi_scale, module_handle,
        monitor_work_area,
    },
    engine_pipe::VoicePipeClient,
    globals::{pin_module, DllActivityGuard},
    guard,
    input_context::{context_block_reason, is_native_password_window},
    panel::{load_font_with_weight, PanelRenderer},
    state::{
        current_theme, fallback_focus_window, input_is_blocked_fresh, same_com_object,
        CaretPosition, SharedState, TsfState, WeakState,
    },
    voice_runtime::{
        on_edit_session_guard_exit_with, sync_voice_window_from_message_with,
        sync_voice_window_with, ReattachOutcome, VoiceSyncHost, VoiceWindowDesired, VoiceWorker,
    },
    voice_state::{
        FieldMatch, FieldSnapshot, FocusCallbackDecision, FocusReturnDecision, FocusReturnSnapshot,
        MenuCloseAction, VoiceClientAction, VoiceRpcResult, VOICE_ANIM_INTERVAL_MS,
        VOICE_POLL_INTERVAL_MS,
    },
};

const VOICE_CLASS_NAME: &str = "KeyTaoVoiceBar\0";
const VOICE_POLL_TIMER_ID: usize = 1;
const VOICE_ANIM_TIMER_ID: usize = 2;
const VOICE_RPC_RESULT_MESSAGE: u32 = WM_APP + 0x51;
const CLEAR_HOST_BACKDROP_MESSAGE: u32 = WM_APP + 0x52;
const VOICE_SYNC_WINDOW_MESSAGE: u32 = WM_APP + 0x53;

fn voice_class_name_wide() -> Vec<u16> {
    VOICE_CLASS_NAME.encode_utf16().collect()
}

fn map_bar_phase(phase: VoicePhase) -> VoiceBarPhase {
    match phase {
        VoicePhase::Hidden => VoiceBarPhase::Hidden,
        VoicePhase::Listening => VoiceBarPhase::Listening,
        VoicePhase::Converting => VoiceBarPhase::Converting,
        VoicePhase::NoPermission => VoiceBarPhase::NoPermission,
        VoicePhase::NoMicrophone => VoiceBarPhase::NoMicrophone,
        VoicePhase::NoModel => VoiceBarPhase::NoModel,
        VoicePhase::Failed => VoiceBarPhase::Failed,
    }
}

struct VoiceWindowTarget {
    alive: Rc<Cell<bool>>,
    result_hwnd: Arc<AtomicIsize>,
    state: WeakState,
    button_hit: RefCell<Option<(BarRect, VoiceBarButtonAction)>>,
}

unsafe fn window_target(hwnd: HWND) -> Option<&'static VoiceWindowTarget> {
    let raw = GetWindowLongPtrW(hwnd, GWLP_USERDATA);
    if raw == 0 {
        None
    } else {
        Some(&*(raw as *const VoiceWindowTarget))
    }
}

unsafe extern "system" fn voice_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    guard(|| Ok(voice_wnd_proc_inner(hwnd, msg, wparam, lparam)))
        .unwrap_or_else(|_| DefWindowProcW(hwnd, msg, wparam, lparam))
}

unsafe fn voice_wnd_proc_inner(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match msg {
        WM_MOUSEACTIVATE => return LRESULT(MA_NOACTIVATE as isize),
        WM_SETTINGCHANGE => {
            if let Some(state) = window_target(hwnd).and_then(|t| t.state.upgrade()) {
                if let Ok(mut st) = state.try_borrow_mut() {
                    st.voice_win.mark_display_dirty();
                    st.voice_win.reset_sync_continuations();
                }
                post_sync_voice_window(&state);
            }
            let _ = PostMessageW(hwnd, CLEAR_HOST_BACKDROP_MESSAGE, WPARAM(0), LPARAM(0));
        }
        WM_DISPLAYCHANGE | WM_DPICHANGED => {
            if let Some(state) = window_target(hwnd).and_then(|t| t.state.upgrade()) {
                if let Ok(mut st) = state.try_borrow_mut() {
                    st.last_caret = None;
                    st.last_shown_caret = None;
                    st.last_shown_caret_source = None;
                    st.voice_win.mark_display_dirty();
                }
                sync_voice_window(&state);
            }
            let _ = PostMessageW(hwnd, CLEAR_HOST_BACKDROP_MESSAGE, WPARAM(0), LPARAM(0));
        }
        CLEAR_HOST_BACKDROP_MESSAGE => {
            clear_host_backdrop(hwnd);
            return LRESULT(0);
        }
        VOICE_SYNC_WINDOW_MESSAGE => {
            if let Some(state) = window_target(hwnd).and_then(|t| t.state.upgrade()) {
                state.borrow_mut().voice_win.on_sync_message_received();
                sync_voice_window_from_message(&state);
            }
            return LRESULT(0);
        }
        WM_NCHITTEST => {
            if let Some(target) = window_target(hwnd) {
                let mut pt = POINT {
                    x: (lparam.0 & 0xFFFF) as i16 as i32,
                    y: ((lparam.0 >> 16) & 0xFFFF) as i16 as i32,
                };
                if ScreenToClient(hwnd, &mut pt).as_bool() {
                    if let Ok(hit) = target.button_hit.try_borrow() {
                        if let Some((rect, _)) = *hit {
                            if rect.contains(pt.x as f32, pt.y as f32) {
                                return LRESULT(HTCLIENT as isize);
                            }
                        }
                    }
                    return LRESULT(HTTRANSPARENT as isize);
                }
            }
        }
        WM_LBUTTONUP => {
            let clicked = window_target(hwnd).and_then(|target| {
                let x = (lparam.0 & 0xFFFF) as i16 as f32;
                let y = ((lparam.0 >> 16) & 0xFFFF) as i16 as f32;
                let (rect, action) = (*target.button_hit.try_borrow().ok()?)?;
                rect.contains(x, y).then(|| (target.state.clone(), action))
            });
            if let Some((weak_state, action)) = clicked {
                let app_action = match action {
                    VoiceBarButtonAction::OpenModelDownload => AppAction::VoiceModelDownload,
                    VoiceBarButtonAction::OpenMicrophoneSettings => AppAction::MicrophoneSettings,
                };
                let _ = launch_action(app_action);
                if let Some(state) = weak_state.upgrade() {
                    cancel_voice(&state);
                }
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == VOICE_POLL_TIMER_ID => {
            if let Some(state) = window_target(hwnd).and_then(|t| t.state.upgrade()) {
                handle_poll_timer(&state);
            } else {
                let _ = KillTimer(hwnd, VOICE_POLL_TIMER_ID);
            }
            return LRESULT(0);
        }
        WM_TIMER if wparam.0 == VOICE_ANIM_TIMER_ID => {
            if let Some(state) = window_target(hwnd).and_then(|t| t.state.upgrade()) {
                handle_anim_timer(&state);
            } else {
                let _ = KillTimer(hwnd, VOICE_ANIM_TIMER_ID);
            }
            return LRESULT(0);
        }
        VOICE_RPC_RESULT_MESSAGE => {
            if let Some(state) = window_target(hwnd).and_then(|t| t.state.upgrade()) {
                drain_worker_results(&state, true);
            }
            return LRESULT(0);
        }
        WM_NCDESTROY => {
            let _ = KillTimer(hwnd, VOICE_POLL_TIMER_ID);
            let _ = KillTimer(hwnd, VOICE_ANIM_TIMER_ID);
            let raw = SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
            if raw != 0 {
                let target = Box::from_raw(raw as *mut VoiceWindowTarget);
                target.alive.set(false);
                let _ = target.result_hwnd.compare_exchange(
                    hwnd.0 as isize,
                    0,
                    Ordering::AcqRel,
                    Ordering::Acquire,
                );
            }
        }
        _ => {}
    }
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

fn post_window_message(hwnd_raw: isize, msg: u32) -> bool {
    if hwnd_raw == 0 {
        return false;
    }
    let hwnd = HWND(hwnd_raw as *mut _);
    unsafe {
        IsWindow(hwnd).as_bool() && PostMessageW(hwnd, msg, WPARAM(0), LPARAM(0)).is_ok()
    }
}

fn post_rpc_result_hwnd(hwnd_raw: isize) {
    let _ = post_window_message(hwnd_raw, VOICE_RPC_RESULT_MESSAGE);
}

fn edit_session_active(st: &TsfState) -> bool {
    st.ime_write_session_active
        || st.caret_probe_session_in_progress
        || st.voice_edit_session_active
}

/// Posts at most one `VOICE_SYNC_WINDOW_MESSAGE` when no edit session flag is
/// set. If an edit session is active, remembers that sync is needed so the
/// last exiting edit session guard posts once.
pub(crate) fn post_sync_voice_window(shared_state: &SharedState) {
    let hwnd_raw = {
        let mut st = shared_state.borrow_mut();
        if edit_session_active(&st) {
            st.voice_win.mark_sync_needed_in_edit_session();
            return;
        }
        if !st.voice_win.try_mark_sync_message_posted() {
            return;
        }
        st.voice_result_hwnd.load(Ordering::Acquire)
    };
    if !post_window_message(hwnd_raw, VOICE_SYNC_WINDOW_MESSAGE) {
        shared_state
            .borrow_mut()
            .voice_win
            .clear_sync_message_posted();
        let _ = shared_state
            .borrow()
            .candidate_win
            .as_ref()
            .is_some_and(crate::candidate_win::CandidateWindow::post_pending_ime_ui);
    }
}

struct FadeOutSnapshot {
    pixels_bgra: Vec<u8>,
    width: u32,
    height: u32,
    base_x: i32,
    base_y: i32,
    scale: f32,
}

pub(crate) struct VoiceWindow {
    hwnd: HWND,
    alive: Rc<Cell<bool>>,
    result_hwnd: Arc<AtomicIsize>,
    mailbox: Arc<Mutex<VecDeque<(u64, VoiceRpcResult)>>>,
    renderer: Option<PanelRenderer>,
    visible: bool,
    showing: bool,
    fade_started: Option<Instant>,
    fade_in_active: bool,
    content_anim_active: bool,
    anim_started: Instant,
    poll_timer_active: bool,
    anim_timer_active: bool,
    displayed_view: Option<VoiceView>,
    displayed_caret: Option<CaretPosition>,
    level_meter: LevelMeter,
    fade_out_snapshot: Option<FadeOutSnapshot>,
}

impl VoiceWindow {
    fn new(
        result_hwnd: Arc<AtomicIsize>,
        mailbox: Arc<Mutex<VecDeque<(u64, VoiceRpcResult)>>>,
    ) -> Self {
        Self {
            hwnd: HWND::default(),
            alive: Rc::new(Cell::new(false)),
            result_hwnd,
            mailbox,
            renderer: None,
            visible: false,
            showing: false,
            fade_started: None,
            fade_in_active: false,
            content_anim_active: false,
            anim_started: Instant::now(),
            poll_timer_active: false,
            anim_timer_active: false,
            displayed_view: None,
            displayed_caret: None,
            level_meter: LevelMeter::default(),
            fade_out_snapshot: None,
        }
    }

    fn has_live_window(&self) -> bool {
        !self.hwnd.0.is_null() && self.alive.get() && unsafe { IsWindow(self.hwnd).as_bool() }
    }

    fn ensure_window(&mut self, state: &WeakState) -> bool {
        if self.has_live_window() {
            self.result_hwnd
                .store(self.hwnd.0 as isize, Ordering::Release);
            return true;
        }
        self.hwnd = HWND::default();
        self.result_hwnd.store(0, Ordering::Release);
        self.visible = false;
        self.poll_timer_active = false;
        self.anim_timer_active = false;
        match unsafe { Self::create_window() } {
            Ok(hwnd) => {
                self.alive = Rc::new(Cell::new(true));
                let target = Box::new(VoiceWindowTarget {
                    alive: Rc::clone(&self.alive),
                    result_hwnd: Arc::clone(&self.result_hwnd),
                    state: state.clone(),
                    button_hit: RefCell::new(None),
                });
                unsafe {
                    SetWindowLongPtrW(hwnd, GWLP_USERDATA, Box::into_raw(target) as _);
                }
                self.hwnd = hwnd;
                self.result_hwnd.store(hwnd.0 as isize, Ordering::Release);
                // If the worker already queued a result before the HWND existed,
                // wake the window immediately so it is never stranded.
                let has_queued = !self
                    .mailbox
                    .lock()
                    .unwrap_or_else(|p| p.into_inner())
                    .is_empty();
                if has_queued {
                    post_rpc_result_hwnd(hwnd.0 as isize);
                }
                true
            }
            Err(_) => false,
        }
    }

    unsafe fn create_window() -> Result<HWND> {
        let hinstance = module_handle();
        let class_name = voice_class_name_wide();
        let wc = WNDCLASSEXW {
            cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(voice_wnd_proc),
            hInstance: hinstance.into(),
            lpszClassName: windows::core::PCWSTR(class_name.as_ptr()),
            ..Default::default()
        };
        RegisterClassExW(&wc);
        let hwnd = CreateWindowExW(
            WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
            windows::core::PCWSTR(class_name.as_ptr()),
            windows::core::PCWSTR(std::ptr::null()),
            WS_POPUP,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            1,
            1,
            HWND::default(),
            None,
            hinstance,
            None,
        )?;
        clear_host_backdrop(hwnd);
        Ok(hwnd)
    }

    fn ensure_renderer(&mut self, theme: &keytao_theme::ResolvedImeTheme) -> bool {
        let family = theme.font.effective_family.as_deref();
        let file = theme.font.effective_file.as_deref();
        let index = theme.font.effective_index;
        if self
            .renderer
            .as_ref()
            .is_some_and(|r| r.matches_font(family, file, index))
        {
            return true;
        }
        self.renderer = None;
        self.renderer =
            load_font_with_weight(family, file, index, theme.font.weight).map(PanelRenderer::new);
        self.renderer.is_some()
    }

    fn start_poll_timer(&mut self, state: &WeakState) {
        if !self.ensure_window(state) {
            return;
        }
        if !self.poll_timer_active {
            unsafe {
                if SetTimer(self.hwnd, VOICE_POLL_TIMER_ID, VOICE_POLL_INTERVAL_MS, None) != 0 {
                    self.poll_timer_active = true;
                }
            }
        }
    }

    fn stop_poll_timer(&mut self) {
        if self.poll_timer_active && self.has_live_window() {
            unsafe {
                let _ = KillTimer(self.hwnd, VOICE_POLL_TIMER_ID);
            }
        }
        self.poll_timer_active = false;
    }

    fn start_anim_timer(&mut self) {
        if !self.has_live_window() {
            return;
        }
        if !self.anim_timer_active {
            unsafe {
                if SetTimer(self.hwnd, VOICE_ANIM_TIMER_ID, VOICE_ANIM_INTERVAL_MS, None) != 0 {
                    self.anim_timer_active = true;
                }
            }
        }
    }

    fn stop_anim_timer(&mut self) {
        if self.anim_timer_active && self.has_live_window() {
            unsafe {
                let _ = KillTimer(self.hwnd, VOICE_ANIM_TIMER_ID);
            }
        }
        self.anim_timer_active = false;
    }

    fn clear_button_hit(&self) {
        if self.has_live_window() {
            if let Some(target) = unsafe { window_target(self.hwnd) } {
                if let Ok(mut hit) = target.button_hit.try_borrow_mut() {
                    *hit = None;
                }
            }
        }
    }

    fn hide_immediately(&mut self) {
        self.stop_anim_timer();
        self.showing = false;
        self.fade_started = None;
        self.fade_in_active = false;
        self.content_anim_active = false;
        self.displayed_view = None;
        self.displayed_caret = None;
        self.level_meter = LevelMeter::default();
        self.fade_out_snapshot = None;
        self.clear_button_hit();
        if self.has_live_window() && self.visible {
            unsafe {
                let _ = ShowWindow(self.hwnd, SW_HIDE);
            }
        }
        self.visible = false;
    }

    fn apply_sync(&mut self, desired: VoiceWindowDesired<CaretPosition>, state: &WeakState) {
        // 1. Reconcile poll timer against desired state.
        if desired.poll_timer_wanted {
            self.start_poll_timer(state);
        } else {
            self.stop_poll_timer();
        }

        // 2. Apply display/DPI backdrop refresh if window already exists.
        if desired.display_or_dpi_changed && self.has_live_window() {
            unsafe {
                clear_host_backdrop(self.hwnd);
            }
        }

        // 3. Reconcile visible bar & animation timer directly from `desired.view`.
        let now = Instant::now();
        let reduce_motion = !client_area_animations_enabled();
        match desired.view {
            Some(view) => {
                if !self.showing {
                    self.showing = true;
                    self.fade_started = Some(now);
                    self.anim_started = now;
                }
                let need_redraw = !self.visible
                    || self.displayed_view.as_ref() != Some(&view)
                    || self.displayed_caret != desired.caret
                    || desired.display_or_dpi_changed
                    || (desired.anim_tick && (self.fade_in_active || self.content_anim_active));
                if need_redraw {
                    self.render_visible_view(view, desired.caret, now, reduce_motion, state);
                }
                if self.visible && (self.fade_in_active || self.content_anim_active) {
                    self.start_anim_timer();
                } else {
                    self.stop_anim_timer();
                }
            }
            None => {
                self.displayed_view = None;
                self.displayed_caret = None;
                self.fade_in_active = false;
                self.content_anim_active = false;
                if !self.visible
                    || reduce_motion
                    || desired.hide_immediately
                    || self.fade_out_snapshot.is_none()
                {
                    self.hide_immediately();
                    return;
                }
                if self.showing {
                    self.showing = false;
                    self.fade_started = Some(now);
                    self.clear_button_hit();
                }
                let fade_elapsed = self
                    .fade_started
                    .map_or(Duration::from_secs(1), |started| {
                        now.saturating_duration_since(started)
                    });
                let (opacity, offset_y_logical, fade_next) = fade_state(fade_elapsed, false, false);
                if opacity <= 0.001 || !self.has_live_window() {
                    self.hide_immediately();
                    return;
                }
                let Some(snapshot) = self.fade_out_snapshot.as_ref() else {
                    self.hide_immediately();
                    return;
                };
                let win_x = snapshot.base_x;
                let win_y = snapshot.base_y + (offset_y_logical * snapshot.scale).round() as i32;
                let alpha = (opacity * 255.0).round().clamp(0.0, 255.0) as u8;
                unsafe {
                    self.upload_pixels(
                        &snapshot.pixels_bgra,
                        snapshot.width,
                        snapshot.height,
                        win_x,
                        win_y,
                        alpha,
                    );
                }
                if fade_next.is_some() {
                    self.start_anim_timer();
                } else {
                    self.hide_immediately();
                }
            }
        }
    }

    fn render_visible_view(
        &mut self,
        view: VoiceView,
        caret: Option<CaretPosition>,
        now: Instant,
        reduce_motion: bool,
        state: &WeakState,
    ) {
        let fade_elapsed = self
            .fade_started
            .map_or(Duration::from_secs(1), |started| {
                now.saturating_duration_since(started)
            });
        let (opacity, offset_y_logical, fade_next) = fade_state(fade_elapsed, true, reduce_motion);
        let (theme, _) = current_theme();
        if !self.ensure_window(state) || !self.ensure_renderer(&theme) {
            return;
        }
        let (caret_rect, owner_hwnd) = resolve_bar_anchor(caret);
        let anchor_pt = POINT {
            x: caret_rect.x.round() as i32,
            y: caret_rect.bottom().round() as i32,
        };
        let scale = dpi_scale(owner_hwnd, anchor_pt);
        let work = monitor_work_area(anchor_pt);
        let work_rect = BarRect::new(
            work.left as f32,
            work.top as f32,
            (work.right - work.left) as f32,
            (work.bottom - work.top) as f32,
        );
        let anim_elapsed = now.saturating_duration_since(self.anim_started);
        let draw_level = if view.phase == VoicePhase::Listening {
            self.level_meter.step(view.level, now)
        } else {
            self.level_meter = LevelMeter::default();
            0.0
        };
        let rendered = {
            let Some(renderer) = self.renderer.as_ref() else {
                return;
            };
            renderer.render_voice_bar(
                &theme,
                scale,
                map_bar_phase(view.phase),
                &view.text,
                draw_level,
                anim_elapsed,
                reduce_motion,
            )
        };
        let Some(rendered) = rendered else {
            self.hide_immediately();
            return;
        };
        let pos = place_voice_bar(
            caret_rect,
            BarSize {
                width: rendered.body_width as f32,
                height: rendered.body_height as f32,
            },
            work_rect,
            scale,
        );
        let inset = rendered.shadow_inset as i32;
        let base_x = pos.x.round() as i32 - inset;
        let base_y = pos.y.round() as i32 - inset;
        let win_y = base_y + (offset_y_logical * scale).round() as i32;
        let alpha = (opacity * 255.0).round().clamp(0.0, 255.0) as u8;
        if let Some(target) = unsafe { window_target(self.hwnd) } {
            if let Ok(mut hit) = target.button_hit.try_borrow_mut() {
                *hit = rendered.button_hit;
            }
        }
        unsafe {
            self.upload_pixels(
                &rendered.pixels_bgra,
                rendered.width,
                rendered.height,
                base_x,
                win_y,
                alpha,
            );
            let mut flags = SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE;
            if !self.visible {
                flags |= SWP_SHOWWINDOW;
            }
            let _ = SetWindowPos(self.hwnd, HWND_TOPMOST, 0, 0, 0, 0, flags);
        }
        self.visible = true;
        self.displayed_view = Some(view);
        self.displayed_caret = caret;
        self.fade_in_active = fade_next.is_some();
        self.content_anim_active = rendered.next_frame.is_some();
        self.fade_out_snapshot = Some(FadeOutSnapshot {
            pixels_bgra: rendered.pixels_bgra,
            width: rendered.width,
            height: rendered.height,
            base_x,
            base_y,
            scale,
        });
    }

    unsafe fn upload_pixels(
        &self,
        pixels: &[u8],
        w: u32,
        h: u32,
        x: i32,
        y: i32,
        constant_alpha: u8,
    ) -> bool {
        if !self.has_live_window() || w == 0 || h == 0 {
            return false;
        }
        let Some(expected) = (w as usize)
            .checked_mul(h as usize)
            .and_then(|n| n.checked_mul(4))
        else {
            return false;
        };
        if pixels.len() < expected {
            return false;
        }
        let screen_dc = GetDC(HWND::default());
        if screen_dc.is_invalid() {
            return false;
        }
        let mem_dc = CreateCompatibleDC(screen_dc);
        if mem_dc.is_invalid() {
            ReleaseDC(HWND::default(), screen_dc);
            return false;
        }
        let bmi = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w as i32,
                biHeight: -(h as i32),
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut bits: *mut std::ffi::c_void = std::ptr::null_mut();
        let hbm: HBITMAP = match CreateDIBSection(mem_dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0)
        {
            Ok(hbm) if !hbm.is_invalid() && !bits.is_null() => hbm,
            _ => {
                let _ = DeleteDC(mem_dc);
                ReleaseDC(HWND::default(), screen_dc);
                return false;
            }
        };
        std::ptr::copy_nonoverlapping(pixels.as_ptr(), bits as *mut u8, expected);
        let _ = GdiFlush();
        let old: HGDIOBJ = SelectObject(mem_dc, hbm);
        let dst = POINT { x, y };
        let src = POINT { x: 0, y: 0 };
        let sz = SIZE {
            cx: w as i32,
            cy: h as i32,
        };
        let blend = BLENDFUNCTION {
            BlendOp: AC_SRC_OVER as u8,
            BlendFlags: 0,
            SourceConstantAlpha: constant_alpha,
            AlphaFormat: AC_SRC_ALPHA as u8,
        };
        let ok = UpdateLayeredWindow(
            self.hwnd,
            screen_dc,
            Some(&dst),
            Some(&sz),
            mem_dc,
            Some(&src),
            COLORREF(0),
            Some(&blend),
            ULW_ALPHA,
        )
        .is_ok();
        SelectObject(mem_dc, old);
        let _ = DeleteObject(hbm);
        let _ = DeleteDC(mem_dc);
        ReleaseDC(HWND::default(), screen_dc);
        ok
    }

    pub(crate) fn destroy(&mut self) {
        self.result_hwnd.store(0, Ordering::Release);
        self.stop_poll_timer();
        self.stop_anim_timer();
        self.hide_immediately();
        if self.has_live_window() {
            unsafe {
                let _ = DestroyWindow(self.hwnd);
            }
        }
        self.hwnd = HWND::default();
        self.alive.set(false);
        self.renderer = None;
    }
}

impl Drop for VoiceWindow {
    fn drop(&mut self) {
        self.destroy();
    }
}

fn resolve_bar_anchor(caret: Option<CaretPosition>) -> (BarRect, HWND) {
    if let Some(c) = caret {
        let height = (c.y - c.top).max(16) as f32;
        return (
            BarRect::new(c.x as f32, c.top as f32, 1.0, height),
            c.owner_hwnd,
        );
    }
    let owner = fallback_focus_window();
    if !owner.0.is_null() {
        let mut rect = RECT::default();
        if unsafe { GetWindowRect(owner, &mut rect) }.is_ok()
            && rect.right > rect.left
            && rect.bottom > rect.top
        {
            let x = rect.left + 24;
            let y = (rect.bottom - 56).max(rect.top + 24);
            return (BarRect::new(x as f32, y as f32, 1.0, 20.0), owner);
        }
    }
    let work = monitor_work_area(POINT { x: 0, y: 0 });
    (
        BarRect::new((work.left + 24) as f32, (work.bottom - 64) as f32, 1.0, 20.0),
        HWND::default(),
    )
}

pub(crate) fn has_open_composition(st: &TsfState) -> bool {
    st.composition.is_some()
        || st
            .ime_state
            .as_ref()
            .is_some_and(|ime| !ime.preedit.is_empty())
        || st.deferred_keys.front().is_some()
}

pub(crate) fn current_focus_hwnd() -> Option<isize> {
    let hwnd = unsafe {
        let focus = GetFocus();
        if !focus.0.is_null() {
            focus
        } else {
            GetForegroundWindow()
        }
    };
    (!hwnd.0.is_null()).then_some(hwnd.0 as isize)
}

/// Inspect live TSF focus, HWND, compartments, and native Edit/RichEdit
/// password state with NO `RefCell` borrow held across any COM or Win32 call.
pub(crate) fn capture_field_snapshot(shared_state: &SharedState) -> FieldSnapshot {
    let (generation, keyboard_open, thread_mgr, fallback_ctx, started_ctx, started_hwnd) = {
        let st = shared_state.borrow();
        (
            st.input_generation,
            st.keyboard_open,
            st.thread_mgr.clone(),
            st.thread_mgr.is_none().then(|| st.key_context.clone()).flatten(),
            st.voice_context.clone(),
            st.voice_hwnd,
        )
    };
    let focused_ctx = match &thread_mgr {
        Some(mgr) => unsafe { mgr.GetFocus() }
            .ok()
            .and_then(|doc| unsafe { doc.GetTop() }.ok()),
        None => fallback_ctx,
    };
    let context_match = match (&started_ctx, &focused_ctx) {
        (Some(started), Some(focused)) => {
            if same_com_object(started, focused) {
                FieldMatch::Same
            } else {
                FieldMatch::Different
            }
        }
        (Some(_), None) => FieldMatch::Unknown,
        (None, _) => FieldMatch::Same,
    };
    let focused_hwnd = current_focus_hwnd();
    let hwnd_match = match (started_hwnd, focused_hwnd) {
        (Some(started), Some(focused)) => {
            if started == focused {
                FieldMatch::Same
            } else {
                FieldMatch::Different
            }
        }
        (Some(_), None) => FieldMatch::Unknown,
        (None, _) => FieldMatch::Same,
    };
    let native_pw = focused_hwnd.is_some_and(|raw| is_native_password_window(HWND(raw as *mut _)))
        || focused_ctx.as_ref().is_some_and(|ctx| {
            unsafe { ctx.GetActiveView() }
                .ok()
                .and_then(|v| unsafe { v.GetWnd() }.ok())
                .is_some_and(is_native_password_window)
        });
    let compartment_blocked = focused_ctx
        .as_ref()
        .is_some_and(|ctx| context_block_reason(thread_mgr.as_ref(), Some(ctx)).is_some());
    FieldSnapshot {
        generation,
        context: context_match,
        hwnd: hwnd_match,
        blocked_or_password: !keyboard_open || native_pw || compartment_blocked,
        menu_focus_suspended: is_menu_focus_suspended(shared_state),
    }
}

fn foreground_window_info() -> (Option<isize>, bool, bool) {
    unsafe {
        let fg = GetForegroundWindow();
        if fg.0.is_null() {
            return (None, false, false);
        }
        let mut pid = 0u32;
        let tid = GetWindowThreadProcessId(fg, Some(&mut pid));
        let is_ours = tid != 0 && pid == GetCurrentProcessId();
        let is_our_thread = tid != 0 && tid == GetCurrentThreadId();
        (Some(fg.0 as isize), is_ours, is_our_thread)
    }
}

pub(crate) fn window_belongs_to_current_process(hwnd: HWND) -> bool {
    if hwnd.0.is_null() {
        return false;
    }
    unsafe {
        let mut pid = 0u32;
        let tid = GetWindowThreadProcessId(hwnd, Some(&mut pid));
        tid != 0 && pid == GetCurrentProcessId()
    }
}

pub(crate) fn is_live_own_process_window(hwnd: HWND) -> bool {
    if hwnd.0.is_null() {
        return false;
    }
    unsafe { IsWindow(hwnd).as_bool() && window_belongs_to_current_process(hwnd) }
}

/// Resolve the top-level window of the field this thread currently owns before
/// the native language-bar menu opens: focused document's active view window
/// (`ITfContext::GetActiveView` + `ITfContextView::GetWnd`), else `GetFocus`,
/// promoted with `GetAncestor(GA_ROOT)`, verified live and in this process.
pub(crate) fn capture_thread_field_root_window(shared_state: &SharedState) -> Option<HWND> {
    let focused_ctx = focused_top_context(shared_state);
    let view_hwnd = focused_ctx.as_ref().and_then(|ctx| {
        unsafe { ctx.GetActiveView() }
            .ok()
            .and_then(|view| unsafe { view.GetWnd() }.ok())
            .filter(|hwnd| !hwnd.0.is_null())
    });
    drop(focused_ctx);
    let field_hwnd = view_hwnd.or_else(|| {
        let focus = unsafe { GetFocus() };
        (!focus.0.is_null()).then_some(focus)
    })?;
    let root = unsafe { GetAncestor(field_hwnd, GA_ROOT) };
    is_live_own_process_window(root).then_some(root)
}

fn com_object_identity(ctx: &ITfContext) -> usize {
    ctx.cast::<windows::core::IUnknown>()
        .map_or(ctx.as_raw() as usize, |unk| unk.as_raw() as usize)
}

fn focused_top_context(shared_state: &SharedState) -> Option<ITfContext> {
    let (thread_mgr, fallback_ctx) = {
        let st = shared_state.borrow();
        (
            st.thread_mgr.clone(),
            st.thread_mgr
                .is_none()
                .then(|| st.key_context.clone())
                .flatten(),
        )
    };
    match &thread_mgr {
        Some(mgr) => unsafe { mgr.GetFocus() }
            .ok()
            .and_then(|doc| unsafe { doc.GetTop() }.ok()),
        None => fallback_ctx,
    }
}

fn arm_voice_menu_timer(shared_state: &SharedState) -> bool {
    let weak = Rc::downgrade(shared_state);
    crate::state::with_detached_windows(shared_state, false, |candidate_win, _| {
        candidate_win.arm_voice_menu_focus(&weak)
    })
    .unwrap_or(false)
}

fn arm_voice_menu_timer_or_abort(shared_state: &SharedState) {
    if !arm_voice_menu_timer(shared_state) {
        let run_reset = shared_state.borrow_mut().voice_menu.reset();
        if run_reset {
            crate::state::reset_input_for_focus_change(shared_state);
        }
    }
}

fn disarm_voice_menu_timer(shared_state: &SharedState) {
    let _ = crate::state::with_detached_windows(shared_state, false, |candidate_win, _| {
        candidate_win.disarm_voice_menu_focus();
    });
}

pub(crate) fn begin_voice_menu(shared_state: &SharedState, owner_hwnd: HWND) {
    let mut st = shared_state.borrow_mut();
    let had_active_voice = st.voice.is_active();
    st.voice_menu
        .begin_menu(owner_hwnd.0 as isize, had_active_voice);
}

pub(crate) fn finish_voice_menu_before_restore(
    shared_state: &SharedState,
    selected_voice: bool,
    menu_dismissed: bool,
    menu_still_foreground: bool,
    voice_target_hwnd: Option<isize>,
    foreign_previous_foreground: Option<isize>,
) -> MenuCloseAction {
    shared_state
        .borrow_mut()
        .voice_menu
        .finish_menu_before_restore(
            selected_voice,
            menu_dismissed,
            menu_still_foreground,
            voice_target_hwnd,
            foreign_previous_foreground,
            Instant::now(),
        )
}

pub(crate) fn finish_voice_menu_after_restore(
    shared_state: &SharedState,
    close_action: MenuCloseAction,
    selected_voice: bool,
) {
    shared_state
        .borrow_mut()
        .voice_menu
        .mark_menu_restore_finished();
    match close_action {
        MenuCloseAction::RunDeferredReset => {
            disarm_voice_menu_timer(shared_state);
            crate::state::reset_input_for_focus_change(shared_state);
        }
        MenuCloseAction::WaitForRestore if !selected_voice => {
            arm_voice_menu_timer_or_abort(shared_state);
        }
        _ => {}
    }
}

pub(crate) fn abort_voice_menu_on_drop(shared_state: &SharedState) {
    let run_reset = shared_state.borrow_mut().voice_menu.reset();
    disarm_voice_menu_timer(shared_state);
    if run_reset {
        crate::state::reset_input_for_focus_change(shared_state);
    }
}

pub(crate) fn has_active_voice_menu_guard(shared_state: &SharedState) -> bool {
    shared_state
        .borrow()
        .voice_menu
        .suppresses_focus_callbacks()
}

pub(crate) fn is_menu_focus_suspended(shared_state: &SharedState) -> bool {
    if !shared_state
        .borrow()
        .voice_menu
        .suppresses_focus_callbacks()
    {
        return false;
    }
    let (fg_hwnd, _, _) = foreground_window_info();
    shared_state
        .borrow()
        .voice_menu
        .is_focus_suspended(fg_hwnd, Instant::now())
}

pub(crate) fn has_focused_top_context(shared_state: &SharedState) -> bool {
    let ctx = focused_top_context(shared_state);
    let present = ctx.is_some();
    drop(ctx);
    present
}

pub(crate) fn should_suppress_focus_reset(
    shared_state: &SharedState,
    returning_context: Option<&ITfContext>,
    is_kill_focus: bool,
) -> bool {
    if !shared_state
        .borrow()
        .voice_menu
        .suppresses_focus_callbacks()
    {
        return false;
    }
    let (fg_hwnd, fg_is_ours, _) = foreground_window_info();
    let expected_ctx = shared_state.borrow().voice_context.clone();
    let returning_same_context = match (returning_context, expected_ctx.as_ref()) {
        (Some(ret), Some(exp)) => Some(same_com_object(ret, exp)),
        _ => None,
    };
    drop(expected_ctx);
    let (decision, now_idle) = {
        let mut st = shared_state.borrow_mut();
        let decision = st.voice_menu.on_focus_callback(
            fg_hwnd,
            fg_is_ours,
            returning_same_context,
            is_kill_focus,
        );
        (decision, st.voice_menu.is_idle())
    };
    if decision == FocusCallbackDecision::NormalReset && now_idle {
        disarm_voice_menu_timer(shared_state);
    }
    decision == FocusCallbackDecision::SuppressReset
}

pub(crate) fn should_suppress_key_focus_reset(
    shared_state: &SharedState,
    is_kill_focus: bool,
) -> bool {
    if !shared_state
        .borrow()
        .voice_menu
        .suppresses_focus_callbacks()
    {
        return false;
    }
    let returning_context = (!is_kill_focus)
        .then(|| focused_top_context(shared_state))
        .flatten();
    let suppress =
        should_suppress_focus_reset(shared_state, returning_context.as_ref(), is_kill_focus);
    drop(returning_context);
    suppress
}

pub(crate) fn trigger_voice_from_context_menu(shared_state: &SharedState) {
    if !shared_state.borrow().supports_voice() {
        let _ = shared_state.borrow_mut().voice_menu.reset();
        disarm_voice_menu_timer(shared_state);
        return;
    }
    if shared_state.borrow().voice_menu.is_ready_for_timer() {
        arm_voice_menu_timer_or_abort(shared_state);
    }
}

pub(crate) fn trigger_voice_from_direct_menu_select(shared_state: &SharedState) {
    if !shared_state.borrow().supports_voice() {
        let _ = shared_state.borrow_mut().voice_menu.reset();
        disarm_voice_menu_timer(shared_state);
        return;
    }
    let (fg_hwnd, fg_is_ours, _) = foreground_window_info();
    let armed = {
        let mut st = shared_state.borrow_mut();
        let had_active_voice = st.voice.is_active();
        st.voice_menu.begin_direct_menu_select(
            fg_hwnd,
            fg_is_ours,
            had_active_voice,
            Instant::now(),
        )
    };
    if armed {
        arm_voice_menu_timer_or_abort(shared_state);
    }
}

pub(crate) fn note_focus_callback_for_voice_menu(shared_state: &SharedState) {
    let should_arm = {
        let mut st = shared_state.borrow_mut();
        if !st.voice_menu.is_awaiting_focus_return() {
            return;
        }
        st.voice_menu.note_focus_callback();
        st.voice_menu.is_ready_for_timer()
    };
    if should_arm {
        let _ = arm_voice_menu_timer(shared_state);
    }
}

pub(crate) fn poll_voice_menu_focus(shared_state: &SharedState) -> bool {
    if !shared_state.borrow().voice_menu.is_awaiting_focus_return() {
        return false;
    }
    let (fg_hwnd, fg_is_ours, fg_is_our_thread) = foreground_window_info();
    let focus_hwnd = unsafe { GetFocus() };
    let focus_hwnd_raw = (!focus_hwnd.0.is_null()).then_some(focus_hwnd.0 as isize);
    let thread_has_focus = focus_hwnd_raw.is_some() || fg_is_our_thread;
    let focused_ctx = focused_top_context(shared_state);
    let focused_context_id = focused_ctx.as_ref().map(com_object_identity);
    let (input_generation, started_ctx, started_hwnd, voice_still_active, had_active_voice) = {
        let st = shared_state.borrow();
        (
            st.input_generation,
            st.voice_context.clone(),
            st.voice_hwnd,
            st.voice.is_active(),
            st.voice_menu.had_active_voice(),
        )
    };
    let voice_field_match = if !had_active_voice {
        FieldMatch::Same
    } else {
        let ctx_match = match (&started_ctx, &focused_ctx) {
            (Some(started), Some(focused)) => {
                if same_com_object(started, focused) {
                    FieldMatch::Same
                } else {
                    FieldMatch::Different
                }
            }
            (Some(_), None) => FieldMatch::Unknown,
            (None, _) => FieldMatch::Same,
        };
        let hwnd_match = match started_hwnd {
            None => FieldMatch::Same,
            Some(expected) => match focus_hwnd_raw {
                Some(actual) => {
                    if actual == expected {
                        FieldMatch::Same
                    } else {
                        FieldMatch::Different
                    }
                }
                None => {
                    if fg_hwnd == Some(expected) {
                        FieldMatch::Same
                    } else {
                        FieldMatch::Unknown
                    }
                }
            },
        };
        if ctx_match == FieldMatch::Different || hwnd_match == FieldMatch::Different {
            FieldMatch::Different
        } else if ctx_match == FieldMatch::Unknown || hwnd_match == FieldMatch::Unknown {
            FieldMatch::Unknown
        } else {
            FieldMatch::Same
        }
    };
    drop(started_ctx);

    let snapshot = FocusReturnSnapshot {
        foreground_hwnd: fg_hwnd,
        foreground_is_ours: fg_is_ours,
        focus_hwnd: focus_hwnd_raw,
        focused_context_id,
        input_generation,
        thread_has_focus,
        voice_field_match,
        voice_still_active,
    };
    let decision = shared_state
        .borrow_mut()
        .voice_menu
        .evaluate_focus_return(snapshot, Instant::now());

    match decision {
        FocusReturnDecision::Idle => {
            drop(focused_ctx);
            false
        }
        FocusReturnDecision::Wait => {
            drop(focused_ctx);
            true
        }
        FocusReturnDecision::ExecuteToggle => {
            disarm_voice_menu_timer(shared_state);
            if let Some(ctx) = focused_ctx {
                if shared_state.borrow().supports_voice() {
                    if input_is_blocked_fresh(shared_state, &ctx) {
                        if had_active_voice {
                            cancel_voice(shared_state);
                        }
                    } else if crate::key_event_sink::commit_open_composition_for_voice_menu(
                        shared_state,
                        &ctx,
                    ) {
                        toggle_voice(shared_state, &ctx);
                    }
                }
            }
            false
        }
        FocusReturnDecision::ResumeActiveVoice => {
            drop(focused_ctx);
            disarm_voice_menu_timer(shared_state);
            if shared_state.borrow().voice.is_active() {
                handle_poll_timer(shared_state);
            }
            false
        }
        FocusReturnDecision::Abort { run_deferred_reset } => {
            drop(focused_ctx);
            disarm_voice_menu_timer(shared_state);
            if run_deferred_reset {
                crate::state::reset_input_for_focus_change(shared_state);
            }
            false
        }
    }
}

fn clear_voice_binding_if_inactive(shared_state: &SharedState) {
    let released = {
        let mut st = shared_state.borrow_mut();
        if !st.voice.is_active() {
            st.voice_hwnd = None;
            st.voice_context.take()
        } else {
            None
        }
    };
    // Drop COM reference outside RefCell borrow.
    drop(released);
}

/// Lazily pins the DLL module and spawns the pipe worker on `TsfState`.
/// Touches no Win32 window and no COM object.
pub(crate) fn ensure_voice_worker(shared_state: &SharedState) -> bool {
    if shared_state.borrow().voice_worker.is_some() {
        return true;
    }
    if pin_module().is_err() {
        return false;
    }
    let (result_hwnd, mailbox) = {
        let st = shared_state.borrow();
        (
            Arc::clone(&st.voice_result_hwnd),
            Arc::clone(&st.voice_mailbox),
        )
    };
    let transport = VoicePipeClient::new_transport();
    let cancel_io = transport.cancel_handle();
    let Ok(worker) = VoiceWorker::spawn(
        result_hwnd,
        mailbox,
        transport,
        cancel_io,
        post_rpc_result_hwnd,
        DllActivityGuard::new(),
    ) else {
        return false;
    };
    let mut st = shared_state.borrow_mut();
    if st.voice_worker.is_none() {
        st.voice_worker = Some(worker);
    } else {
        worker.stop();
    }
    true
}

struct TsfVoiceSyncHost<'a> {
    shared_state: &'a SharedState,
}

impl VoiceSyncHost for TsfVoiceSyncHost<'_> {
    type Window = VoiceWindow;
    type Caret = CaretPosition;

    fn in_edit_session(&self) -> bool {
        edit_session_active(&self.shared_state.borrow())
    }

    fn begin_sync_pass(&self) -> Option<(u64, VoiceWindow, VoiceWindowDesired<CaretPosition>)> {
        let mut st = self.shared_state.borrow_mut();
        if st.voice_win.is_detached() {
            st.voice_win.mark_dirty();
            return None;
        }
        let (display_or_dpi_changed, anim_tick) = st.voice_win.take_sync_flags();
        let composing = has_open_composition(&st);
        let desired = VoiceWindowDesired {
            view: st.voice.visible_view(composing).cloned(),
            caret: st.last_caret.or(st.last_shown_caret),
            poll_timer_wanted: st.voice.wants_poll_timer(),
            hide_immediately: st.voice.should_hide_immediately(composing),
            display_or_dpi_changed,
            anim_tick,
        };
        let create_if_missing = desired.needs_window();
        let result_hwnd = Arc::clone(&st.voice_result_hwnd);
        let mailbox = Arc::clone(&st.voice_mailbox);
        let (epoch, win) = st
            .voice_win
            .detach(create_if_missing, move || VoiceWindow::new(result_hwnd, mailbox))?;
        Some((epoch, win, desired))
    }

    fn sync_window(&self, window: &mut VoiceWindow, desired: VoiceWindowDesired<CaretPosition>) {
        let weak = Rc::downgrade(self.shared_state);
        window.apply_sync(desired, &weak);
    }

    fn finish_sync_pass(&self, epoch: u64, window: VoiceWindow) -> ReattachOutcome<VoiceWindow> {
        self.shared_state
            .borrow_mut()
            .voice_win
            .reattach(epoch, window)
    }

    fn destroy_window(&self, mut window: VoiceWindow) {
        window.destroy();
    }

    fn drain_results(&self) {
        drain_worker_results(self.shared_state, false);
    }

    fn needs_another_pass(&self) -> bool {
        self.shared_state.borrow().voice_win.is_dirty()
    }

    fn mark_sync_needed_in_edit_session(&self) {
        self.shared_state
            .borrow_mut()
            .voice_win
            .mark_sync_needed_in_edit_session();
    }

    fn take_sync_needed_after_edit(&self) -> bool {
        self.shared_state
            .borrow_mut()
            .voice_win
            .take_sync_needed_after_edit()
    }

    fn reset_sync_continuations(&self) {
        self.shared_state
            .borrow_mut()
            .voice_win
            .reset_sync_continuations();
    }

    fn consume_sync_continuation(&self) -> bool {
        self.shared_state
            .borrow_mut()
            .voice_win
            .consume_sync_continuation()
    }

    fn post_sync_message_once(&self) {
        post_sync_voice_window(self.shared_state);
    }
}

/// The single window synchronization entry point. Reads desired state from
/// `TsfState`, diffs against `VoiceWindow`, and loops on reentrant dirty marks
/// up to `MAX_VOICE_WINDOW_SYNC_PASSES` before continuing via a posted message.
pub(crate) fn sync_voice_window(shared_state: &SharedState) {
    let host = TsfVoiceSyncHost { shared_state };
    sync_voice_window_with(&host);
}

fn sync_voice_window_from_message(shared_state: &SharedState) {
    let host = TsfVoiceSyncHost { shared_state };
    sync_voice_window_from_message_with(&host);
}

pub(crate) fn on_edit_session_guard_exit(shared_state: &SharedState) {
    let host = TsfVoiceSyncHost { shared_state };
    on_edit_session_guard_exit_with(&host);
}

pub(crate) fn sync_voice_window_if_dirty(shared_state: &SharedState) {
    let dirty = shared_state.borrow().voice_win.is_dirty();
    if dirty {
        sync_voice_window(shared_state);
    }
}

fn execute_actions(shared_state: &SharedState, actions: Vec<VoiceClientAction>, sync_now: bool) {
    let mut commit_actions = Vec::new();
    for action in actions {
        match action {
            VoiceClientAction::SendToggle => {
                if ensure_voice_worker(shared_state) {
                    if let Some(worker) = shared_state.borrow().voice_worker.as_ref() {
                        worker.send_toggle();
                    }
                } else {
                    let old_context = {
                        let mut st = shared_state.borrow_mut();
                        let _ = st.voice.on_cancel();
                        st.voice_hwnd = None;
                        st.voice_context.take()
                    };
                    drop(old_context);
                }
            }
            VoiceClientAction::SendCancel => {
                if let Some(worker) = shared_state.borrow().voice_worker.as_ref() {
                    worker.send_cancel();
                }
            }
            VoiceClientAction::SendPoll { ack } => {
                if let Some(worker) = shared_state.borrow().voice_worker.as_ref() {
                    worker.send_poll(ack);
                }
            }
            VoiceClientAction::CloseIdle => {
                if let Some(worker) = shared_state.borrow().voice_worker.as_ref() {
                    worker.send_close_idle();
                }
            }
            VoiceClientAction::DisableVoiceForSession => {
                let mut st = shared_state.borrow_mut();
                if let Some(ime_state) = st.ime_state.as_mut() {
                    ime_state.voice_shortcut = None;
                    ime_state.voice_toggle = false;
                }
            }
            VoiceClientAction::CommitOpenComposition
            | VoiceClientAction::CommitText { .. } => {
                commit_actions.push(action);
            }
        }
    }

    shared_state.borrow_mut().voice_win.mark_dirty();
    if sync_now {
        sync_voice_window(shared_state);
    }

    for action in commit_actions {
        match action {
            VoiceClientAction::CommitOpenComposition => {
                crate::key_event_sink::commit_open_composition_for_voice(shared_state);
            }
            VoiceClientAction::CommitText {
                connection_id,
                dictation_id,
                text,
            } => {
                crate::key_event_sink::commit_voice_text(
                    shared_state,
                    connection_id,
                    dictation_id,
                    text,
                );
            }
            _ => {}
        }
    }
    clear_voice_binding_if_inactive(shared_state);
}

pub(crate) fn toggle_voice(shared_state: &SharedState, context: &ITfContext) {
    if input_is_blocked_fresh(shared_state, context) {
        return;
    }
    let hwnd = current_focus_hwnd();
    let (actions, need_caret_probe, old_context) = {
        let mut st = shared_state.borrow_mut();
        let was_active = st.voice.is_active();
        let field_changed = was_active
            && (st
                .voice_context
                .as_ref()
                .is_some_and(|prev| !same_com_object(prev, context))
                || match (st.voice_hwnd, hwnd) {
                    (Some(prev), Some(curr)) => prev != curr,
                    _ => false,
                });
        let mut actions = Vec::new();
        let mut old_context = None;
        if field_changed {
            actions.extend(st.voice.on_cancel());
            st.voice_hwnd = None;
            old_context = st.voice_context.take();
        }
        let generation = st.input_generation;
        actions.extend(st.voice.on_toggle(generation, false, Instant::now()));
        let started_new = (!was_active || field_changed) && st.voice.is_active();
        if started_new {
            st.voice_hwnd = hwnd;
            let prev = st.voice_context.replace(context.clone());
            if old_context.is_none() {
                old_context = prev;
            }
        }
        (actions, started_new, old_context)
    };
    drop(old_context);
    if need_caret_probe {
        crate::key_event_sink::probe_caret_for_voice(shared_state, context);
    }
    execute_actions(shared_state, actions, true);
}

pub(crate) fn cancel_voice(shared_state: &SharedState) {
    let (actions, old_context) = {
        let mut st = shared_state.borrow_mut();
        let actions = st.voice.on_cancel();
        st.voice_hwnd = None;
        (actions, st.voice_context.take())
    };
    drop(old_context);
    if !actions.is_empty() {
        execute_actions(shared_state, actions, true);
    }
}

/// Called from `TextService::Deactivate`: raises the epoch so any detached
/// window is destroyed on return, cancels active voice, signals the worker to
/// stop + calls `CancelIoEx` WITHOUT joining, kills timers, and destroys HWND.
pub(crate) fn destroy_voice(shared_state: &SharedState) {
    let (worker, win, old_context, result_hwnd, mailbox) = {
        let mut st = shared_state.borrow_mut();
        let _ = st.voice.on_cancel();
        let _ = st.voice_menu.reset();
        st.voice_hwnd = None;
        (
            st.voice_worker.take(),
            st.voice_win.deactivate(),
            st.voice_context.take(),
            Arc::clone(&st.voice_result_hwnd),
            Arc::clone(&st.voice_mailbox),
        )
    };
    result_hwnd.store(0, Ordering::Release);
    mailbox.lock().unwrap_or_else(|p| p.into_inner()).clear();
    drop(old_context);
    disarm_voice_menu_timer(shared_state);
    if let Some(worker) = worker {
        worker.stop();
    }
    if let Some(mut win) = win {
        win.destroy();
    }
}

pub(crate) fn on_composition_state_changed(shared_state: &SharedState) {
    let (is_active, composing) = {
        let st = shared_state.borrow();
        (st.voice.is_active(), has_open_composition(&st))
    };
    if !is_active {
        return;
    }
    let actions = if composing {
        Vec::new()
    } else {
        let field = capture_field_snapshot(shared_state);
        shared_state
            .borrow_mut()
            .voice
            .on_composition_ended(field, Instant::now())
    };
    execute_actions(shared_state, actions, true);
}

pub(crate) fn on_voice_commit_succeeded(
    shared_state: &SharedState,
    connection_id: u64,
    dictation_id: u64,
) {
    let actions = shared_state
        .borrow_mut()
        .voice
        .on_commit_succeeded(connection_id, dictation_id);
    execute_actions(shared_state, actions, true);
}

pub(crate) fn on_voice_commit_refused(
    shared_state: &SharedState,
    connection_id: u64,
    dictation_id: u64,
) {
    let actions = shared_state
        .borrow_mut()
        .voice
        .on_commit_refused(connection_id, dictation_id, Instant::now());
    execute_actions(shared_state, actions, true);
}

fn handle_poll_timer(shared_state: &SharedState) {
    let field = capture_field_snapshot(shared_state);
    let actions = {
        let mut st = shared_state.borrow_mut();
        let composing = has_open_composition(&st);
        st.voice.on_poll_tick(field, composing, Instant::now())
    };
    execute_actions(shared_state, actions, true);
}

fn handle_anim_timer(shared_state: &SharedState) {
    shared_state.borrow_mut().voice_win.mark_anim_tick();
    sync_voice_window(shared_state);
}

fn drain_worker_results(shared_state: &SharedState, sync_now: bool) {
    let mailbox = {
        let mut st = shared_state.borrow_mut();
        if !st.voice_win.begin_result_drain() {
            return;
        }
        Arc::clone(&st.voice_mailbox)
    };
    let items: Vec<(u64, VoiceRpcResult)> = {
        let mut queue = mailbox.lock().unwrap_or_else(|p| p.into_inner());
        queue.drain(..).collect()
    };
    for (connection_id, result) in items {
        let field = capture_field_snapshot(shared_state);
        let actions = {
            let mut st = shared_state.borrow_mut();
            let composing = has_open_composition(&st);
            st.voice
                .on_rpc_result(connection_id, result, field, composing, Instant::now())
        };
        execute_actions(shared_state, actions, sync_now);
    }
}

#[cfg(test)]
mod tests {
    use super::{
        destroy_voice, ensure_voice_worker, VoiceWindow, VOICE_RPC_RESULT_MESSAGE,
    };
    use crate::globals::is_module_pinned;
    use crate::state::new_shared_state;
    use crate::voice_state::VoiceRpcResult;
    use keytao_ime_ipc::VoiceView;
    use std::rc::Rc;
    use std::sync::Arc;
    use windows::Win32::UI::WindowsAndMessaging::{PeekMessageW, MSG, PM_REMOVE};

    #[test]
    fn worker_start_pins_module_before_spawning() {
        // Run in an isolated child process so earlier tests cannot have already
        // populated `DLL_PINNED`.
        const CHILD_ENV: &str = "KEYTAO_TEST_VOICE_WORKER_PIN_CHILD";
        if std::env::var_os(CHILD_ENV).is_none() {
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "voice_win::tests::worker_start_pins_module_before_spawning",
                ])
                .env(CHILD_ENV, "1")
                .status()
                .unwrap();
            assert!(status.success(), "isolated voice worker pin test failed");
            return;
        }
        assert!(!is_module_pinned());
        let state = new_shared_state();
        assert!(ensure_voice_worker(&state));
        assert!(is_module_pinned());
        assert!(state.borrow().voice_worker.is_some());
        destroy_voice(&state);
        assert!(state.borrow().voice_worker.is_none());
    }

    #[test]
    fn ensure_window_wakes_pre_hwnd_mailbox_items_and_skips_empty_mailbox() {
        // 1. Pre-HWND queued item must cause ensure_window to post VOICE_RPC_RESULT_MESSAGE.
        let state = new_shared_state();
        let (result_hwnd, mailbox) = {
            let st = state.borrow();
            (
                Arc::clone(&st.voice_result_hwnd),
                Arc::clone(&st.voice_mailbox),
            )
        };
        mailbox
            .lock()
            .unwrap()
            .push_back((1, VoiceRpcResult::View(VoiceView::default())));
        let mut win = VoiceWindow::new(result_hwnd, mailbox);
        assert!(win.ensure_window(&Rc::downgrade(&state)));
        let mut msg = MSG::default();
        let woke = unsafe {
            PeekMessageW(
                &mut msg,
                win.hwnd,
                VOICE_RPC_RESULT_MESSAGE,
                VOICE_RPC_RESULT_MESSAGE,
                PM_REMOVE,
            )
        }
        .as_bool();
        assert!(
            woke,
            "ensure_window must post VOICE_RPC_RESULT_MESSAGE when mailbox already holds items"
        );
        win.destroy();

        // 2. Empty mailbox must not post a spurious VOICE_RPC_RESULT_MESSAGE.
        let state_empty = new_shared_state();
        let (result_hwnd_empty, mailbox_empty) = {
            let st = state_empty.borrow();
            (
                Arc::clone(&st.voice_result_hwnd),
                Arc::clone(&st.voice_mailbox),
            )
        };
        let mut win_empty = VoiceWindow::new(result_hwnd_empty, mailbox_empty);
        assert!(win_empty.ensure_window(&Rc::downgrade(&state_empty)));
        let mut msg_empty = MSG::default();
        let woke_empty = unsafe {
            PeekMessageW(
                &mut msg_empty,
                win_empty.hwnd,
                VOICE_RPC_RESULT_MESSAGE,
                VOICE_RPC_RESULT_MESSAGE,
                PM_REMOVE,
            )
        }
        .as_bool();
        assert!(
            !woke_empty,
            "ensure_window must not post VOICE_RPC_RESULT_MESSAGE for an empty mailbox"
        );
        win_empty.destroy();
    }
}
