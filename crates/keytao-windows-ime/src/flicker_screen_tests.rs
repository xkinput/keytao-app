//! Real-desktop Windows flicker capture test (`#[ignore]`, run via GitHub Actions
//! `workflow_dispatch` input `flicker_trace`).
//!
//! Intentionally uses only the public/pre-repair `CandidateWindow` API so the
//! coordinator can run this exact test on both the pre-repair and post-repair
//! commits and compare the invalid-frame counts side by side.

use std::{
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

use keytao_core::{Candidate, ImeState};
use windows::{
    core::{Interface, PCWSTR},
    Win32::{
        Foundation::{COLORREF, HWND, LPARAM, LRESULT, POINT, RECT, WPARAM},
        Graphics::{
            Direct3D::D3D_DRIVER_TYPE_HARDWARE,
            Direct3D11::{
                D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Texture2D,
                D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAPPED_SUBRESOURCE,
                D3D11_MAP_READ, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
            },
            Dxgi::{
                IDXGIDevice, IDXGIOutput1, IDXGIOutputDuplication, IDXGIResource,
                DXGI_ERROR_WAIT_TIMEOUT, DXGI_OUTDUPL_FRAME_INFO,
            },
            Gdi::{
                BeginPaint, BitBlt, CreateCompatibleDC, CreateDIBSection, CreateSolidBrush,
                DeleteDC, DeleteObject, EndPaint, FillRect, GetDC, ReleaseDC, SelectObject,
                BITMAPINFO, BITMAPINFOHEADER, BI_RGB, CAPTUREBLT, DIB_RGB_COLORS, HBITMAP, HDC,
                HGDIOBJ, PAINTSTRUCT, SRCCOPY,
            },
        },
        UI::WindowsAndMessaging::{
            CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, PeekMessageW,
            RegisterClassExW, ShowWindow, TranslateMessage, MSG, PM_REMOVE, SW_SHOWNOACTIVATE,
            WM_ERASEBKGND, WM_PAINT, WNDCLASSEXW, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_POPUP,
            WS_VISIBLE,
        },
    },
};

use super::{client_area_animations_enabled, module_handle, monitor_work_area, CandidateWindow};

const BACKDROP_CLASS: &str = "KeyTaoFlickerTestBackdrop\0";
const BACKDROP_RGB: COLORREF = COLORREF(0x002A_1C12); // RGB(18, 28, 42)
const CHANNEL_TOLERANCE: u8 = 4;

unsafe extern "system" fn backdrop_wnd_proc(
    hwnd: HWND,
    msg: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match msg {
        WM_ERASEBKGND => return LRESULT(1),
        WM_PAINT => {
            let mut ps = PAINTSTRUCT::default();
            let hdc = BeginPaint(hwnd, &mut ps);
            let brush = CreateSolidBrush(BACKDROP_RGB);
            let _ = FillRect(hdc, &ps.rcPaint, brush);
            let _ = DeleteObject(brush);
            let _ = EndPaint(hwnd, &ps);
            return LRESULT(0);
        }
        _ => {}
    }
    DefWindowProcW(hwnd, msg, wparam, lparam)
}

struct BackdropWindow {
    hwnd: HWND,
    rect: RECT,
}

impl BackdropWindow {
    fn create() -> Self {
        let work = monitor_work_area(POINT { x: 100, y: 100 });
        let work_w = (work.right - work.left).max(640);
        let work_h = (work.bottom - work.top).max(480);
        let margin_x = (work_w / 16).min(40);
        let width = (work_w - margin_x * 2).min(960).max(500);
        let bottom = work.bottom - 16;
        let height = (work_h - 48).min(640).max(360);
        let top = (bottom - height).max(work.top + 16);
        let left = work.left + margin_x;
        let rect = RECT {
            left,
            top,
            right: left + width,
            bottom,
        };

        let class_wide: Vec<u16> = BACKDROP_CLASS.encode_utf16().collect();
        let hinstance = module_handle();
        let wc = WNDCLASSEXW {
            cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
            lpfnWndProc: Some(backdrop_wnd_proc),
            hInstance: hinstance.into(),
            lpszClassName: PCWSTR(class_wide.as_ptr()),
            ..Default::default()
        };
        let hwnd = unsafe {
            RegisterClassExW(&wc);
            let hwnd = CreateWindowExW(
                WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW,
                PCWSTR(class_wide.as_ptr()),
                PCWSTR::null(),
                WS_POPUP | WS_VISIBLE,
                left,
                top,
                width,
                height,
                None,
                None,
                hinstance,
                None,
            )
            .expect("create flicker test backdrop window");
            let _ = ShowWindow(hwnd, SW_SHOWNOACTIVATE);
            hwnd
        };
        pump_messages_for(Duration::from_millis(80));
        Self { hwnd, rect }
    }
}

impl Drop for BackdropWindow {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyWindow(self.hwnd);
        }
    }
}

fn pump_messages() {
    unsafe {
        let mut msg = MSG::default();
        while PeekMessageW(&mut msg, HWND::default(), 0, 0, PM_REMOVE).as_bool() {
            let _ = TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
}

fn pump_messages_for(duration: Duration) {
    let deadline = Instant::now() + duration;
    loop {
        pump_messages();
        let now = Instant::now();
        if now >= deadline {
            break;
        }
        std::thread::sleep((deadline - now).min(Duration::from_millis(4)));
    }
}

struct GdiCapturer {
    rect: RECT,
    width: usize,
    height: usize,
    screen_dc: HDC,
    mem_dc: HDC,
    bitmap: HBITMAP,
    old_bitmap: HGDIOBJ,
    bits: *mut u8,
}

impl GdiCapturer {
    fn new(rect: RECT) -> Option<Self> {
        let width = (rect.right - rect.left).max(1) as usize;
        let height = (rect.bottom - rect.top).max(1) as usize;
        unsafe {
            let screen_dc = GetDC(HWND::default());
            if screen_dc.is_invalid() {
                return None;
            }
            let mem_dc = CreateCompatibleDC(screen_dc);
            if mem_dc.is_invalid() {
                ReleaseDC(HWND::default(), screen_dc);
                return None;
            }
            let mut bits: *mut std::ffi::c_void = std::ptr::null_mut();
            let bmi = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: width as i32,
                    biHeight: -(height as i32),
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            let Ok(bitmap) =
                CreateDIBSection(screen_dc, &bmi, DIB_RGB_COLORS, &mut bits, None, 0)
            else {
                let _ = DeleteDC(mem_dc);
                ReleaseDC(HWND::default(), screen_dc);
                return None;
            };
            if bitmap.is_invalid() || bits.is_null() {
                if !bitmap.is_invalid() {
                    let _ = DeleteObject(bitmap);
                }
                let _ = DeleteDC(mem_dc);
                ReleaseDC(HWND::default(), screen_dc);
                return None;
            }
            let old_bitmap = SelectObject(mem_dc, bitmap);
            Some(Self {
                rect,
                width,
                height,
                screen_dc,
                mem_dc,
                bitmap,
                old_bitmap,
                bits: bits.cast::<u8>(),
            })
        }
    }

    fn capture(&mut self, out: &mut Vec<u8>) -> Option<Instant> {
        let len = self.width * self.height * 4;
        out.resize(len, 0);
        unsafe {
            if BitBlt(
                self.mem_dc,
                0,
                0,
                self.width as i32,
                self.height as i32,
                self.screen_dc,
                self.rect.left,
                self.rect.top,
                SRCCOPY | CAPTUREBLT,
            )
            .is_err()
            {
                return None;
            }
            let captured_at = Instant::now();
            std::ptr::copy_nonoverlapping(self.bits, out.as_mut_ptr(), len);
            Some(captured_at)
        }
    }
}

impl Drop for GdiCapturer {
    fn drop(&mut self) {
        unsafe {
            SelectObject(self.mem_dc, self.old_bitmap);
            let _ = DeleteObject(self.bitmap);
            let _ = DeleteDC(self.mem_dc);
            ReleaseDC(HWND::default(), self.screen_dc);
        }
    }
}

struct DxgiCapturer {
    rect: RECT,
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    duplication: IDXGIOutputDuplication,
    staging: Option<ID3D11Texture2D>,
    output_left: i32,
    output_top: i32,
}

impl DxgiCapturer {
    fn try_new(rect: RECT) -> Option<Self> {
        unsafe {
            let mut device = None;
            let mut context = None;
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_HARDWARE,
                None,
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )
            .ok()?;
            let device = device?;
            let context = context?;
            let dxgi_device: IDXGIDevice = device.cast().ok()?;
            let adapter = dxgi_device.GetAdapter().ok()?;
            let output = adapter.EnumOutputs(0).ok()?;
            let desc = output.GetDesc().ok()?;
            let desktop = desc.DesktopCoordinates;
            if rect.left < desktop.left
                || rect.top < desktop.top
                || rect.right > desktop.right
                || rect.bottom > desktop.bottom
            {
                return None;
            }
            let output1: IDXGIOutput1 = output.cast().ok()?;
            let duplication = output1.DuplicateOutput(&device).ok()?;
            Some(Self {
                rect,
                device,
                context,
                duplication,
                staging: None,
                output_left: desktop.left,
                output_top: desktop.top,
            })
        }
    }

    fn capture(&mut self, timeout_ms: u32, out: &mut Vec<u8>) -> Option<Option<Instant>> {
        unsafe {
            let mut frame_info = DXGI_OUTDUPL_FRAME_INFO::default();
            let mut resource: Option<IDXGIResource> = None;
            match self
                .duplication
                .AcquireNextFrame(timeout_ms, &mut frame_info, &mut resource)
            {
                Ok(()) => {}
                Err(err) if err.code() == DXGI_ERROR_WAIT_TIMEOUT => return Some(None),
                Err(_) => return None,
            }
            let acquired_at = Instant::now();
            let result = (|| -> Option<Option<Instant>> {
                let resource = resource?;
                let tex: ID3D11Texture2D = resource.cast().ok()?;
                let mut desc = D3D11_TEXTURE2D_DESC::default();
                tex.GetDesc(&mut desc);
                if self.staging.is_none() {
                    let staging_desc = D3D11_TEXTURE2D_DESC {
                        Usage: D3D11_USAGE_STAGING,
                        BindFlags: 0,
                        CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                        MiscFlags: 0,
                        ..desc
                    };
                    let mut staging = None;
                    self.device
                        .CreateTexture2D(&staging_desc, None, Some(&mut staging))
                        .ok()?;
                    self.staging = staging;
                }
                let staging = self.staging.as_ref()?;
                self.context.CopyResource(staging, &tex);
                let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
                self.context
                    .Map(staging, 0, D3D11_MAP_READ, 0, Some(&mut mapped))
                    .ok()?;
                let roi_w = (self.rect.right - self.rect.left) as usize;
                let roi_h = (self.rect.bottom - self.rect.top) as usize;
                let ox = (self.rect.left - self.output_left) as usize;
                let oy = (self.rect.top - self.output_top) as usize;
                out.resize(roi_w * roi_h * 4, 0);
                let src_base = mapped.pData.cast::<u8>();
                let pitch = mapped.RowPitch as usize;
                for row in 0..roi_h {
                    let src = src_base.add((oy + row) * pitch + ox * 4);
                    let dst = out.as_mut_ptr().add(row * roi_w * 4);
                    std::ptr::copy_nonoverlapping(src, dst, roi_w * 4);
                }
                self.context.Unmap(staging, 0);
                Some(Some(acquired_at))
            })();
            let _ = self.duplication.ReleaseFrame();
            result
        }
    }
}

enum ScreenCapturer {
    Dxgi(DxgiCapturer),
    Gdi(GdiCapturer),
}

impl ScreenCapturer {
    fn new(rect: RECT) -> (Self, &'static str) {
        if let Some(dxgi) = DxgiCapturer::try_new(rect) {
            (Self::Dxgi(dxgi), "dxgi")
        } else {
            let gdi = GdiCapturer::new(rect).expect("create GDI screen capturer");
            (Self::Gdi(gdi), "gdi_bitblt")
        }
    }

    fn capture_blocking(&mut self, out: &mut Vec<u8>) -> Option<Instant> {
        match self {
            Self::Dxgi(dxgi) => {
                // Keep timeout strictly below step_interval so at most one
                // transition can occur during a single capture call.
                dxgi.capture(15, out).flatten()
            }
            Self::Gdi(gdi) => gdi.capture(out),
        }
    }

    fn capture_settled(&mut self, out: &mut Vec<u8>) -> bool {
        match self {
            Self::Dxgi(dxgi) => {
                let deadline = Instant::now() + Duration::from_millis(250);
                let mut got = false;
                while Instant::now() < deadline {
                    if matches!(dxgi.capture(40, out), Some(Some(_))) {
                        got = true;
                    } else if got {
                        break;
                    }
                }
                got
            }
            Self::Gdi(gdi) => gdi.capture(out).is_some(),
        }
    }
}

#[derive(Clone, Copy)]
struct PixelBox {
    left: usize,
    top: usize,
    right: usize,
    bottom: usize,
}

struct StepReference {
    pixels: Vec<u8>,
    /// Optional small bounding box for the time-varying AI loading sparkle icon
    /// when desktop client-area animations are enabled.
    sparkle_box: Option<PixelBox>,
}

fn frames_match(a: &[u8], b: &[u8]) -> bool {
    frames_match_masked(a, b, 0, None)
}

fn frames_match_masked(a: &[u8], b: &[u8], width: usize, mask: Option<PixelBox>) -> bool {
    if a.len() != b.len() {
        return false;
    }
    for (idx, (pa, pb)) in a.chunks_exact(4).zip(b.chunks_exact(4)).enumerate() {
        if let Some(m) = mask {
            let x = idx % width;
            let y = idx / width;
            if x >= m.left && x <= m.right && y >= m.top && y <= m.bottom {
                continue;
            }
        }
        if pa[0].abs_diff(pb[0]) > CHANNEL_TOLERANCE
            || pa[1].abs_diff(pb[1]) > CHANNEL_TOLERANCE
            || pa[2].abs_diff(pb[2]) > CHANNEL_TOLERANCE
        {
            return false;
        }
    }
    true
}

fn detect_sparkle_box(
    base: &[u8],
    samples: &[Vec<u8>],
    width: usize,
    height: usize,
) -> Option<PixelBox> {
    let mut min_x = usize::MAX;
    let mut min_y = usize::MAX;
    let mut max_x = 0usize;
    let mut max_y = 0usize;
    let mut count = 0usize;
    for sample in samples {
        for (idx, (pa, pb)) in base.chunks_exact(4).zip(sample.chunks_exact(4)).enumerate() {
            if pa[0].abs_diff(pb[0]) > CHANNEL_TOLERANCE
                || pa[1].abs_diff(pb[1]) > CHANNEL_TOLERANCE
                || pa[2].abs_diff(pb[2]) > CHANNEL_TOLERANCE
            {
                let x = idx % width;
                let y = idx / width;
                min_x = min_x.min(x);
                min_y = min_y.min(y);
                max_x = max_x.max(x);
                max_y = max_y.max(y);
                count += 1;
            }
        }
    }
    if count == 0 {
        return None;
    }
    let left = min_x.saturating_sub(4);
    let top = min_y.saturating_sub(4);
    let right = (max_x + 4).min(width.saturating_sub(1));
    let bottom = (max_y + 4).min(height.saturating_sub(1));
    let box_w = right - left + 1;
    let box_h = bottom - top + 1;
    // Only mask a compact sparkle icon box so torn or shifted bars can never be masked.
    (box_w <= 64 && box_h <= 64).then_some(PixelBox {
        left,
        top,
        right,
        bottom,
    })
}

fn diff_pixel_count(a: &[u8], b: &[u8]) -> usize {
    a.chunks_exact(4)
        .zip(b.chunks_exact(4))
        .filter(|(pa, pb)| {
            pa[0].abs_diff(pb[0]) > CHANNEL_TOLERANCE
                || pa[1].abs_diff(pb[1]) > CHANNEL_TOLERANCE
                || pa[2].abs_diff(pb[2]) > CHANNEL_TOLERANCE
        })
        .count()
}

fn make_state(preedit: &str, texts: &[&str], cloud_start: Option<usize>, prediction: bool) -> ImeState {
    let mut state = ImeState::empty();
    state.preedit = preedit.to_owned();
    state.cursor = preedit.chars().count();
    state.candidates = texts
        .iter()
        .map(|text| Candidate {
            text: (*text).to_owned(),
            ..Candidate::default()
        })
        .collect();
    state.page_size = state.candidates.len();
    state.is_last_page = true;
    state.cloud_start = cloud_start;
    state.prediction = prediction;
    state
}

fn make_loading_state(preedit: &str, texts: &[&str]) -> ImeState {
    let mut state = make_state(preedit, texts, None, false);
    state.prediction_loading = true;
    state
}

fn make_correction_state(wrong: &str, fixed: &str) -> ImeState {
    let mut state = ImeState::empty();
    state.prediction = true;
    state.candidates = vec![
        Candidate {
            text: fixed.to_owned(),
            replace: Some(wrong.to_owned()),
            replace_tail: Some(wrong.to_owned()),
            ..Candidate::default()
        },
        Candidate {
            text: format!("{fixed}内容"),
            ..Candidate::default()
        },
    ];
    state.page_size = state.candidates.len();
    state.is_last_page = true;
    state
}

#[derive(Clone, Copy)]
struct TransitionEvent {
    started: Instant,
    from_idx: usize,
    to_idx: usize,
}

/// Strictly identify the step active at `cap_end`: a captured frame is valid
/// only if it equals the state before (`from_idx`) or after (`to_idx`) that step.
fn active_step_states(events: &[TransitionEvent], cap_end: Instant) -> (usize, usize) {
    match events.iter().rfind(|ev| ev.started <= cap_end) {
        Some(ev) => (ev.from_idx, ev.to_idx),
        None => (0, 0),
    }
}

enum ScenarioStep {
    Show {
        state: ImeState,
        caret_x: i32,
        caret_top: i32,
        caret_y: i32,
    },
    Hide,
}

impl ScenarioStep {
    fn show(state: ImeState, caret_x: i32, caret_top: i32, caret_y: i32) -> Self {
        Self::Show {
            state,
            caret_x,
            caret_top,
            caret_y,
        }
    }

    fn is_loading(&self) -> bool {
        matches!(self, Self::Show { state, .. } if state.prediction_loading)
    }

    fn is_hide(&self) -> bool {
        matches!(self, Self::Hide)
    }
}

fn apply_step(
    window: &mut CandidateWindow,
    step: &ScenarioStep,
    owner_hwnd: HWND,
    weak: &crate::state::WeakState,
) {
    match step {
        ScenarioStep::Show {
            state,
            caret_x,
            caret_top,
            caret_y,
        } => {
            assert!(window.show(
                state,
                *caret_x,
                *caret_top,
                *caret_y,
                owner_hwnd,
                weak,
                false,
                None,
            ));
            if state.prediction_loading {
                // Allow the composing loading gate (150ms) to reveal the row.
                pump_messages_for(Duration::from_millis(165));
                assert!(window.show(
                    state,
                    *caret_x,
                    *caret_top,
                    *caret_y,
                    owner_hwnd,
                    weak,
                    false,
                    None,
                ));
            }
        }
        ScenarioStep::Hide => {
            window.hide();
        }
    }
}

struct ScenarioResult {
    name: &'static str,
    backend: &'static str,
    transitions: usize,
    captured_frames: usize,
    valid_frames: usize,
    blank_frames: usize,
    torn_frames: usize,
    distinct_refs: usize,
    expected_distinct_refs: usize,
    backdrop_pixels_changed: usize,
    hide_residual_pixels: usize,
}

fn run_scenario(
    name: &'static str,
    backdrop: &BackdropWindow,
    steps: &[ScenarioStep],
    expected_distinct_refs: usize,
    duration: Duration,
    step_interval: Duration,
) -> ScenarioResult {
    let shared_state = crate::state::new_shared_state();
    let weak = std::rc::Rc::downgrade(&shared_state);
    let mut window = CandidateWindow::new();
    let roi_width = (backdrop.rect.right - backdrop.rect.left).max(1) as usize;
    let roi_height = (backdrop.rect.bottom - backdrop.rect.top).max(1) as usize;
    let animations_enabled = client_area_animations_enabled();

    // Capture the clean empty backdrop first.
    let (mut ref_capturer, backend) = ScreenCapturer::new(backdrop.rect);
    let mut backdrop_frame = Vec::new();
    let mut gdi_fallback = GdiCapturer::new(backdrop.rect).expect("GDI fallback for refs");
    if !ref_capturer.capture_settled(&mut backdrop_frame) {
        assert!(gdi_fallback.capture(&mut backdrop_frame).is_some());
    }

    // Capture settled reference frames for every step.
    let mut refs: Vec<StepReference> = Vec::with_capacity(steps.len());
    let mut min_backdrop_diff = usize::MAX;
    let mut max_hide_residual = 0usize;
    for step in steps {
        apply_step(&mut window, step, backdrop.hwnd, &weak);
        pump_messages_for(Duration::from_millis(240));
        let mut buf = Vec::new();
        if !ref_capturer.capture_settled(&mut buf) {
            assert!(gdi_fallback.capture(&mut buf).is_some());
        }
        // Sample 5 more phases (6 total across the 1.3 s twinkle cycle) so the
        // sparkle mask covers peak halo pixels without missing outer fringes.
        let sparkle_box = if step.is_loading() && animations_enabled {
            let mut phase_samples = Vec::with_capacity(5);
            for _ in 0..5 {
                pump_messages_for(Duration::from_millis(60));
                apply_step(&mut window, step, backdrop.hwnd, &weak);
                pump_messages_for(Duration::from_millis(40));
                let mut sample = Vec::new();
                if !ref_capturer.capture_settled(&mut sample) {
                    assert!(gdi_fallback.capture(&mut sample).is_some());
                }
                phase_samples.push(sample);
            }
            detect_sparkle_box(&buf, &phase_samples, roi_width, roi_height)
        } else {
            None
        };
        let changed = diff_pixel_count(&buf, &backdrop_frame);
        if step.is_hide() {
            max_hide_residual = max_hide_residual.max(changed);
        } else {
            min_backdrop_diff = min_backdrop_diff.min(changed);
        }
        refs.push(StepReference {
            pixels: buf,
            sparkle_box,
        });
    }
    let mut distinct_refs = 0usize;
    for i in 0..refs.len() {
        if (0..i).all(|j| !frames_match(&refs[i].pixels, &refs[j].pixels)) {
            distinct_refs += 1;
        }
    }

    // Position at step 0 before launching the concurrent capture thread.
    apply_step(&mut window, &steps[0], backdrop.hwnd, &weak);
    pump_messages_for(Duration::from_millis(120));

    drop(ref_capturer);
    drop(gdi_fallback);

    let stop = Arc::new(AtomicBool::new(false));
    let log = Arc::new(Mutex::new(Vec::<TransitionEvent>::new()));
    let captured = Arc::new(Mutex::new(Vec::<(Instant, Vec<u8>)>::new()));

    let stop_cap = Arc::clone(&stop);
    let captured_cap = Arc::clone(&captured);
    let roi = backdrop.rect;
    let cap_thread = std::thread::spawn(move || {
        let (mut capturer, _) = ScreenCapturer::new(roi);
        let mut buf = Vec::new();
        while !stop_cap.load(Ordering::Relaxed) {
            if let Some(acquired_at) = capturer.capture_blocking(&mut buf) {
                if !buf.is_empty() {
                    captured_cap.lock().unwrap().push((acquired_at, buf.clone()));
                }
            }
            // Yield briefly when using GDI so we do not starve the UI thread.
            if matches!(capturer, ScreenCapturer::Gdi(_)) {
                std::thread::sleep(Duration::from_millis(3));
            }
        }
    });

    let start = Instant::now();
    let mut current_idx = 0usize;
    let mut transitions = 0usize;
    while start.elapsed() < duration {
        let next_idx = (current_idx + 1) % steps.len();
        let t0 = Instant::now();
        apply_step(&mut window, &steps[next_idx], backdrop.hwnd, &weak);
        pump_messages();
        log.lock().unwrap().push(TransitionEvent {
            started: t0,
            from_idx: current_idx,
            to_idx: next_idx,
        });
        current_idx = next_idx;
        transitions += 1;
        pump_messages_for(step_interval);
    }

    stop.store(true, Ordering::Relaxed);
    cap_thread.join().expect("join capture thread");
    window.hide();
    pump_messages_for(Duration::from_millis(40));

    let events = log.lock().unwrap();
    let frames = captured.lock().unwrap();
    let mut valid_frames = 0usize;
    let mut blank_frames = 0usize;
    let mut torn_frames = 0usize;

    for (cap_end, frame) in frames.iter() {
        let (from_idx, to_idx) = active_step_states(&events, *cap_end);
        let matches_idx = |idx: usize| {
            frames_match_masked(frame, &refs[idx].pixels, roi_width, refs[idx].sparkle_box)
        };
        if matches_idx(from_idx) || matches_idx(to_idx) {
            valid_frames += 1;
        } else if frames_match(frame, &backdrop_frame) {
            blank_frames += 1;
        } else {
            torn_frames += 1;
        }
    }

    ScenarioResult {
        name,
        backend,
        transitions,
        captured_frames: frames.len(),
        valid_frames,
        blank_frames,
        torn_frames,
        distinct_refs,
        expected_distinct_refs,
        backdrop_pixels_changed: if min_backdrop_diff == usize::MAX {
            0
        } else {
            min_backdrop_diff
        },
        hide_residual_pixels: max_hide_residual,
    }
}

#[test]
#[ignore = "Requires a live Windows desktop session; run via workflow_dispatch flicker_trace"]
fn desktop_candidate_bar_flicker_capture() {
    let backdrop = BackdropWindow::create();
    let bx = backdrop.rect.left + 80;
    let top_caret_y = backdrop.rect.top + 60;
    let bottom_caret_y = backdrop.rect.bottom - 20;

    let show = |state, x, y| ScenarioStep::show(state, x, y - 20, y);

    let below_steps = vec![
        show(make_state("n", &["你", "年", "能"], None, false), bx, top_caret_y),
        show(make_state("nihaom", &["你好吗", "你好么", "你好美", "你好忙", "你好萌"], None, false), bx, top_caret_y),
        show(make_state("ni", &["你", "拟", "泥", "逆", "尼"], None, false), bx, top_caret_y),
        show(make_state("nihaoma", &["你好吗啊", "你好世界", "你好朋友", "你好欢迎", "你好再见"], None, false), bx, top_caret_y),
    ];

    let above_steps = vec![
        show(make_state("n", &["你", "年", "能"], None, false), bx, bottom_caret_y),
        show(make_state("nihaom", &["你好吗", "你好么", "你好美", "你好忙", "你好萌"], None, false), bx + 16, bottom_caret_y),
        show(make_correction_state("格试", "格式"), bx + 16, bottom_caret_y),
    ];

    let embedded_steps = vec![
        show(make_state("n", &["你", "年", "能", "那", "内"], None, false), bx, top_caret_y),
        show(make_state("ni", &["你", "拟", "泥", "逆", "尼"], None, false), bx + 12, top_caret_y),
        show(make_state("nih", &["你好", "你会", "你很", "你还", "你和"], None, false), bx + 24, top_caret_y),
        show(make_state("niha", &["你好", "你哈", "你害", "你喊", "你寒"], None, false), bx + 36, top_caret_y),
        show(make_state("nihao", &["你好", "你好吗", "你好呀", "你好啊", "你好哇"], None, false), bx + 48, top_caret_y),
        show(make_state("m", &["吗", "没", "们", "明", "每"], None, false), bx + 64, top_caret_y),
    ];

    let hide_show_steps = vec![
        show(make_state("n", &["你", "年", "能"], None, false), bx, top_caret_y),
        ScenarioStep::Hide,
        show(make_state("nihaom", &["你好吗", "你好么", "你好美", "你好忙", "你好萌"], None, false), bx + 160, top_caret_y + 120),
        ScenarioStep::Hide,
        show(make_state("ni", &["你", "拟", "泥", "逆", "尼"], None, false), bx + 40, bottom_caret_y),
        ScenarioStep::Hide,
    ];

    let ai_loading_steps = vec![
        show(make_state("nihao", &["你好", "你好吗", "你好呀"], None, false), bx, top_caret_y),
        show(make_loading_state("nihao", &["你好", "你好吗", "你好呀"]), bx, top_caret_y),
        show(make_state("nihaom", &["你好吗", "你好么", "你好美", "你好忙"], None, false), bx + 12, top_caret_y),
        show(make_loading_state("nihaom", &["你好吗", "你好么", "你好美", "你好忙"]), bx + 12, top_caret_y),
    ];

    let scenarios = [
        run_scenario("below_caret_typing", &backdrop, &below_steps, 4, Duration::from_secs(3), Duration::from_millis(45)),
        run_scenario("above_caret_typing", &backdrop, &above_steps, 3, Duration::from_secs(3), Duration::from_millis(45)),
        run_scenario("embedded_caret_advance", &backdrop, &embedded_steps, 6, Duration::from_secs(3), Duration::from_millis(45)),
        run_scenario("hide_then_show_moved", &backdrop, &hide_show_steps, 4, Duration::from_secs(3), Duration::from_millis(50)),
        run_scenario("ai_loading_appear_and_clear", &backdrop, &ai_loading_steps, 4, Duration::from_secs(3), Duration::from_millis(50)),
    ];

    let mut total_captured = 0usize;
    let mut total_invalid = 0usize;
    println!("=== WINDOWS CANDIDATE BAR FLICKER CAPTURE ===");
    for r in &scenarios {
        let invalid = r.blank_frames + r.torn_frames;
        total_captured += r.captured_frames;
        total_invalid += invalid;
        println!(
            "scenario={} backend={} transitions={} captured={} valid={} invalid={} (blank={} torn={}) distinct_refs={}/{} min_backdrop_diff_px={} hide_residual_px={}",
            r.name,
            r.backend,
            r.transitions,
            r.captured_frames,
            r.valid_frames,
            invalid,
            r.blank_frames,
            r.torn_frames,
            r.distinct_refs,
            r.expected_distinct_refs,
            r.backdrop_pixels_changed,
            r.hide_residual_pixels,
        );
    }
    println!(
        "TOTAL captured={} invalid={} status={}",
        total_captured,
        total_invalid,
        if total_invalid == 0 {
            "NO_FLICKER_OBSERVED"
        } else {
            "FLICKER_DETECTED"
        }
    );

    assert!(
        total_captured > 0,
        "screen capture returned 0 frames; desktop session may be unavailable"
    );
    for r in &scenarios {
        assert!(
            r.captured_frames > 0,
            "scenario {} captured 0 frames (backend={})",
            r.name, r.backend
        );
        assert!(
            r.backdrop_pixels_changed > 0,
            "scenario {} captured no candidate bar pixels over backdrop (min_backdrop_diff_px=0)",
            r.name
        );
        assert_eq!(
            r.hide_residual_pixels, 0,
            "scenario {} left visible pixels after hide (hide_residual_px={})",
            r.name, r.hide_residual_pixels
        );
        assert_eq!(
            r.distinct_refs, r.expected_distinct_refs,
            "scenario {} references were not all distinct (distinct_refs={}, expected={})",
            r.name, r.distinct_refs, r.expected_distinct_refs
        );
    }
    assert_eq!(
        total_invalid, 0,
        "detected {total_invalid} invalid (blank/torn) frames across scenarios"
    );
}
