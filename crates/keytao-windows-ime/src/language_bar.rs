//! TSF language-bar item for the persistent Chinese/English input mode.

use std::{cell::RefCell, rc::Rc};

use windows::{
    core::{implement, w, Error, IUnknown, Interface, Result, BSTR, HRESULT, PCWSTR},
    Win32::{
        Foundation::{BOOL, E_INVALIDARG, HINSTANCE, HWND, POINT, RECT},
        UI::{
            TextServices::{
                ITfCompartmentMgr, ITfLangBarItem, ITfLangBarItemButton, ITfLangBarItemButton_Impl,
                ITfLangBarItemMgr, ITfLangBarItemSink, ITfLangBarItem_Impl, ITfMenu, ITfSource,
                ITfSource_Impl, ITfThreadMgr, TfLBIClick,
                GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION, TF_CONVERSIONMODE_NATIVE,
                TF_LANGBARITEMINFO, TF_LBI_CLK_LEFT, TF_LBI_CLK_RIGHT, TF_LBI_ICON, TF_LBI_STATUS,
                TF_LBI_STATUS_HIDDEN, TF_LBI_STYLE_BTN_BUTTON, TF_LBI_STYLE_SHOWNINTRAY,
                TF_LBI_TEXT, TF_LBI_TOOLTIP,
            },
            WindowsAndMessaging::{
                AppendMenuW, CreatePopupMenu, CreateWindowExW, DestroyMenu, DestroyWindow,
                GetForegroundWindow, GetSystemMetrics, LoadImageW, SetForegroundWindow,
                TrackPopupMenuEx, HICON, HMENU, IMAGE_ICON, LR_DEFAULTCOLOR, MF_SEPARATOR,
                MF_STRING, SM_CXSMICON, SM_CYSMICON, SM_MENUDROPALIGNMENT, TPMPARAMS,
                TPM_NONOTIFY, TPM_RETURNCMD, TPM_RIGHTALIGN, TPM_RIGHTBUTTON, WS_EX_TOOLWINDOW,
                WS_POPUP,
            },
        },
    },
};

use crate::{
    app_actions::{launch_action, AppAction},
    globals::{DllActivityGuard, DLL_INSTANCE},
    guard,
    state::{set_english_mode_from_language_bar, WeakState},
    CLSID_TEXT_SERVICE, GUID_LANG_BAR_INPUT_MODE, MODE_ICON_CHINESE_RESOURCE_ID,
    MODE_ICON_ENGLISH_RESOURCE_ID,
};

const LANG_BAR_SINK_COOKIE: u32 = 0x4B54_4C42;
const CONNECT_E_NOCONNECTION: HRESULT = HRESULT(0x8004_0200_u32 as i32);
const CONNECT_E_ADVISELIMIT: HRESULT = HRESULT(0x8004_0201_u32 as i32);
const CONNECT_E_CANNOTCONNECT: HRESULT = HRESULT(0x8004_0202_u32 as i32);
const MENU_REDEPLOY: u32 = 1;
const MENU_OPEN_APP: u32 = 2;
const MENU_AI_ASSISTANT: u32 = 3;
const MENU_AI_LIVE_TRANSLATE: u32 = 4;
const MENU_AI_LIVE_POLISH: u32 = 5;
const MENU_VOICE: u32 = 6;

enum ContextMenuEntry {
    AiItem(u32, keytao_core::ai_shortcuts::AiShortcutAction),
    Voice(u32),
    Item(u32, &'static str),
    Separator,
}

const MODE_MENU_ITEMS: [ContextMenuEntry; 7] = [
    ContextMenuEntry::AiItem(
        MENU_AI_ASSISTANT,
        keytao_core::ai_shortcuts::AiShortcutAction::Assistant,
    ),
    ContextMenuEntry::AiItem(
        MENU_AI_LIVE_TRANSLATE,
        keytao_core::ai_shortcuts::AiShortcutAction::LiveTranslate,
    ),
    ContextMenuEntry::AiItem(
        MENU_AI_LIVE_POLISH,
        keytao_core::ai_shortcuts::AiShortcutAction::LivePolish,
    ),
    ContextMenuEntry::Voice(MENU_VOICE),
    ContextMenuEntry::Separator,
    ContextMenuEntry::Item(MENU_REDEPLOY, "重新部署"),
    ContextMenuEntry::Item(MENU_OPEN_APP, "打开 App"),
];

#[derive(Default)]
struct LanguageBarModel {
    // The icon must already reflect the current mode when AddItem queries it.
    english_mode: Option<bool>,
    // A closed TSF keyboard passes keys through without changing the scheme mode.
    keyboard_closed: bool,
    hidden: bool,
    sink: Option<ITfLangBarItemSink>,
    notification_pending: bool,
    notifying: bool,
    notification_error: Option<HRESULT>,
    compartment_error: Option<HRESULT>,
    menu_open: bool,
}

impl LanguageBarModel {
    fn displays_english(&self) -> bool {
        self.keyboard_closed || self.english_mode.unwrap_or(false)
    }
}

fn dispatch_menu_action(
    id: u32,
    launch: impl FnOnce(AppAction) -> Result<()>,
    toggle_voice: impl FnOnce() -> Result<()>,
) -> Result<()> {
    match id {
        0 => Ok(()), // TrackPopupMenuEx returns zero when the menu is dismissed.
        MENU_REDEPLOY => launch(AppAction::Redeploy),
        MENU_OPEN_APP => launch(AppAction::OpenApp),
        MENU_AI_ASSISTANT => launch(AppAction::AiAssistant),
        MENU_AI_LIVE_TRANSLATE => launch(AppAction::AiLiveTranslate),
        MENU_AI_LIVE_POLISH => launch(AppAction::AiLivePolish),
        MENU_VOICE => toggle_voice(),
        _ => Err(E_INVALIDARG.into()),
    }
}

fn handle_button_click(
    click: TfLBIClick,
    toggle: impl FnOnce() -> Result<()>,
    menu: impl FnOnce() -> Result<u32>,
    launch: impl FnOnce(AppAction) -> Result<()>,
    toggle_voice: impl FnOnce() -> Result<()>,
) -> Result<()> {
    if click == TF_LBI_CLK_LEFT {
        toggle()
    } else if click == TF_LBI_CLK_RIGHT {
        dispatch_menu_action(menu()?, launch, toggle_voice)
    } else {
        Ok(())
    }
}

struct OwnedMenu(HMENU);

impl Drop for OwnedMenu {
    fn drop(&mut self) {
        unsafe {
            let _ = DestroyMenu(self.0);
        }
    }
}

fn read_ai_shortcuts_for_menu() -> (
    keytao_core::ai_shortcuts::AiShortcuts,
    Vec<keytao_core::SchemaShortcut>,
) {
    use keytao_core::ai_shortcuts::{
        blocked_shortcuts_for_root, read_ai_shortcuts_for_platform, AiShortcutPlatform, AiShortcuts,
    };
    let root = if crate::appcontainer::is_appcontainer().unwrap_or(false) {
        crate::appcontainer::public_schema_root().ok()
    } else {
        keytao_core::default_user_data_dir()
    };
    match root {
        Some(root) => (
            read_ai_shortcuts_for_platform(&root, AiShortcutPlatform::Windows),
            blocked_shortcuts_for_root(&root),
        ),
        None => (
            AiShortcuts::for_platform(AiShortcutPlatform::Windows),
            Vec::new(),
        ),
    }
}

fn create_context_menu(voice_available: bool) -> Result<OwnedMenu> {
    let (shortcuts, blocked) = read_ai_shortcuts_for_menu();
    create_context_menu_with_shortcuts_and_blocked(&shortcuts, &blocked, voice_available)
}

#[cfg(test)]
fn create_context_menu_with_shortcuts(
    shortcuts: &keytao_core::ai_shortcuts::AiShortcuts,
) -> Result<OwnedMenu> {
    create_context_menu_with_shortcuts_and_blocked(shortcuts, &[], true)
}

fn create_context_menu_with_shortcuts_and_blocked(
    shortcuts: &keytao_core::ai_shortcuts::AiShortcuts,
    blocked: &[keytao_core::SchemaShortcut],
    voice_available: bool,
) -> Result<OwnedMenu> {
    let menu = OwnedMenu(unsafe { CreatePopupMenu()? });
    for entry in MODE_MENU_ITEMS {
        match entry {
            ContextMenuEntry::AiItem(id, action) => {
                let label = shortcuts.menu_label_with_blocked(action, blocked);
                let label: Vec<u16> = label.encode_utf16().chain(Some(0)).collect();
                unsafe { AppendMenuW(menu.0, MF_STRING, id as usize, PCWSTR(label.as_ptr()))? };
            }
            ContextMenuEntry::Voice(id) => {
                if !voice_available {
                    continue;
                }
                let label = shortcuts.voice_menu_label_with_blocked(blocked);
                let label: Vec<u16> = label.encode_utf16().chain(Some(0)).collect();
                unsafe { AppendMenuW(menu.0, MF_STRING, id as usize, PCWSTR(label.as_ptr()))? };
            }
            ContextMenuEntry::Item(id, label) => {
                let label: Vec<u16> = label.encode_utf16().chain(Some(0)).collect();
                unsafe { AppendMenuW(menu.0, MF_STRING, id as usize, PCWSTR(label.as_ptr()))? };
            }
            ContextMenuEntry::Separator => {
                unsafe { AppendMenuW(menu.0, MF_SEPARATOR, 0, PCWSTR::null())? };
            }
        }
    }
    Ok(menu)
}

struct MenuOpenGuard(Rc<RefCell<LanguageBarModel>>);

impl MenuOpenGuard {
    fn begin(model: &Rc<RefCell<LanguageBarModel>>) -> Option<Self> {
        if std::mem::replace(&mut model.borrow_mut().menu_open, true) {
            return None;
        }
        Some(Self(Rc::clone(model)))
    }
}

impl Drop for MenuOpenGuard {
    fn drop(&mut self) {
        self.0.borrow_mut().menu_open = false;
    }
}

struct MenuOwner {
    window: HWND,
    previous_foreground: HWND,
    previous_foreground_is_ours: bool,
    field_root_window: Option<HWND>,
    state: WeakState,
    finished: bool,
}

impl MenuOwner {
    fn finish(&mut self, selected: u32) {
        self.finished = true;
        let selected_voice = selected == MENU_VOICE;
        let menu_dismissed = selected == 0;
        let menu_still_foreground = unsafe { GetForegroundWindow() == self.window };
        let prev_fg =
            (!self.previous_foreground.is_invalid()).then_some(self.previous_foreground.0 as isize);
        let live_field_root = self
            .field_root_window
            .filter(|&hwnd| crate::voice_win::is_live_own_process_window(hwnd))
            .map(|hwnd| hwnd.0 as isize);
        let plan = crate::voice_state::plan_menu_restore(
            selected_voice,
            prev_fg,
            self.previous_foreground_is_ours,
            live_field_root,
        );
        let foreign_previous_foreground = (!self.previous_foreground_is_ours)
            .then_some(prev_fg)
            .flatten();
        let close_action = self.state.upgrade().map(|st| {
            crate::voice_win::finish_voice_menu_before_restore(
                &st,
                selected_voice,
                menu_dismissed,
                menu_still_foreground,
                plan.voice_target_hwnd,
                foreign_previous_foreground,
            )
        });
        unsafe {
            // Do not take focus back if the user switched windows while the
            // menu was open. Dispatch the selected action only after this.
            if menu_still_foreground {
                if let Some(restore_raw) = plan.restore_hwnd {
                    let restore_hwnd = HWND(restore_raw as *mut _);
                    if !restore_hwnd.is_invalid() {
                        let _ = SetForegroundWindow(restore_hwnd);
                    }
                }
            }
            let _ = DestroyWindow(self.window);
        }
        self.window = HWND::default();
        if let (Some(st), Some(action)) = (self.state.upgrade(), close_action) {
            crate::voice_win::finish_voice_menu_after_restore(&st, action, selected_voice);
        }
    }
}

impl Drop for MenuOwner {
    fn drop(&mut self) {
        if self.finished {
            return;
        }
        unsafe {
            // Do not take focus back if the user switched windows while the
            // menu was open. Dispatch the selected App action only after this.
            if GetForegroundWindow() == self.window && !self.previous_foreground.is_invalid() {
                let _ = SetForegroundWindow(self.previous_foreground);
            }
            if !self.window.is_invalid() {
                let _ = DestroyWindow(self.window);
            }
        }
        if let Some(st) = self.state.upgrade() {
            crate::voice_win::abort_voice_menu_on_drop(&st);
        }
    }
}

fn show_context_menu(
    model: &Rc<RefCell<LanguageBarModel>>,
    state: &WeakState,
    point: &POINT,
    area: Option<RECT>,
) -> Result<u32> {
    let Some(_open) = MenuOpenGuard::begin(model) else {
        return Ok(0);
    };
    let voice_available = state
        .upgrade()
        .is_some_and(|st| st.borrow().supports_voice());
    let menu = create_context_menu(voice_available)?;
    unsafe {
        // Use our own hidden owner, not an editor's window procedure. A
        // foreground owner lets a tray menu dismiss on an outside click.
        // STATIC is a system class: no DLL callback remains after this call.
        let previous_foreground = GetForegroundWindow();
        let previous_foreground_is_ours =
            crate::voice_win::window_belongs_to_current_process(previous_foreground);
        let field_root_window = (!previous_foreground_is_ours)
            .then(|| {
                state
                    .upgrade()
                    .and_then(|st| crate::voice_win::capture_thread_field_root_window(&st))
            })
            .flatten();
        let window = CreateWindowExW(
            WS_EX_TOOLWINDOW,
            w!("STATIC"),
            w!("KeyTao input mode menu"),
            WS_POPUP,
            point.x,
            point.y,
            0,
            0,
            HWND::default(),
            HMENU::default(),
            HINSTANCE::default(),
            None,
        )?;
        let mut owner = MenuOwner {
            window,
            previous_foreground,
            previous_foreground_is_ours,
            field_root_window,
            state: state.clone(),
            finished: false,
        };
        if let Some(st) = state.upgrade() {
            crate::voice_win::begin_voice_menu(&st, owner.window);
        }
        let _ = SetForegroundWindow(owner.window);
        let mut flags = TPM_NONOTIFY | TPM_RETURNCMD | TPM_RIGHTBUTTON;
        if GetSystemMetrics(SM_MENUDROPALIGNMENT) != 0 {
            flags |= TPM_RIGHTALIGN;
        }
        let params = area.map(|area| TPMPARAMS {
            cbSize: std::mem::size_of::<TPMPARAMS>() as u32,
            rcExclude: area,
        });
        // Only this native menu owns right-click display. BTN_MENU would add a
        // separate TSF menu route / traditional language-bar dropdown arrow.
        let selected = TrackPopupMenuEx(
            menu.0,
            flags.0,
            point.x,
            point.y,
            owner.window,
            params.as_ref().map(|value| value as *const _),
        )
        .0 as u32;
        owner.finish(selected);
        Ok(selected)
    }
}

fn log_language_bar_error(event: &str, error: &Error) {
    keytao_core::rt_log!(
        keytao_core::runtime_log::Level::Info,
        "error",
        "language_bar_operation_failed",
        operation = event,
        hresult = format!("0x{:08X}", error.code().0 as u32),
        msg = error.to_string()
    );
}

fn update_cached_mode(current: &mut Option<bool>, next: bool) -> bool {
    std::mem::replace(current, Some(next)) != Some(next)
}

fn load_mode_icon(instance: HINSTANCE, english_mode: bool) -> Result<HICON> {
    let resource_id = if english_mode {
        MODE_ICON_ENGLISH_RESOURCE_ID
    } else {
        MODE_ICON_CHINESE_RESOURCE_ID
    };
    // GetIcon transfers ownership to TSF, which calls DestroyIcon. LR_SHARED
    // would return a cached handle that the caller must not destroy.
    let handle = unsafe {
        LoadImageW(
            instance,
            PCWSTR(resource_id as usize as *const u16),
            IMAGE_ICON,
            GetSystemMetrics(SM_CXSMICON),
            GetSystemMetrics(SM_CYSMICON),
            LR_DEFAULTCOLOR,
        )?
    };
    Ok(HICON(handle.0))
}

fn notify_model(model: &Rc<RefCell<LanguageBarModel>>) {
    let sink = {
        let mut model = model.borrow_mut();
        model.notification_pending = true;
        if model.notifying {
            return;
        }
        let Some(sink) = model.sink.clone() else {
            return;
        };
        model.notification_pending = false;
        model.notifying = true;
        sink
    };
    // OnUpdate may immediately query the button or reenter a focus callback.
    // Keep the model unborrowed, and leave any nested update pending instead
    // of recursively calling the shell again.
    let result =
        unsafe { sink.OnUpdate(TF_LBI_STATUS | TF_LBI_ICON | TF_LBI_TEXT | TF_LBI_TOOLTIP) };
    let mut model = model.borrow_mut();
    model.notifying = false;
    if let Err(error) = result {
        model.notification_pending = true;
        let changed = model.notification_error.replace(error.code()) != Some(error.code());
        drop(model);
        if changed {
            log_language_bar_error("language_bar_notify", &error);
        }
    } else {
        model.notification_error = None;
    }
}

#[implement(ITfLangBarItemButton, ITfSource)]
struct LanguageBarButton {
    model: Rc<RefCell<LanguageBarModel>>,
    state: WeakState,
    _dll_guard: DllActivityGuard,
}

impl ITfLangBarItem_Impl for LanguageBarButton_Impl {
    fn GetInfo(&self, info: *mut TF_LANGBARITEMINFO) -> Result<()> {
        guard(|| {
            if info.is_null() {
                return Err(E_INVALIDARG.into());
            }
            let mut value = TF_LANGBARITEMINFO {
                clsidService: CLSID_TEXT_SERVICE,
                guidItem: GUID_LANG_BAR_INPUT_MODE,
                // Keep the resource's white glyph on a transparent background;
                // TEXTCOLORICON would allow the shell to recolor it. The system
                // GUID above exposes this button in the modern Input Indicator.
                dwStyle: TF_LBI_STYLE_BTN_BUTTON | TF_LBI_STYLE_SHOWNINTRAY,
                ulSort: 1,
                ..Default::default()
            };
            let description: Vec<u16> = "KeyTao input mode".encode_utf16().collect();
            let count = description.len().min(value.szDescription.len() - 1);
            value.szDescription[..count].copy_from_slice(&description[..count]);
            unsafe {
                *info = value;
            }
            Ok(())
        })
    }

    fn GetStatus(&self) -> Result<u32> {
        guard(|| {
            Ok(if self.model.borrow().hidden {
                TF_LBI_STATUS_HIDDEN
            } else {
                0
            })
        })
    }

    fn Show(&self, _show: BOOL) -> Result<()> {
        // Keep the user's visibility setting independent of temporary TSF Show calls.
        // There is no model change to notify (and OnUpdate can call Show again).
        guard(|| Ok(()))
    }

    fn GetTooltipString(&self) -> Result<BSTR> {
        guard(|| {
            let label = if self.model.borrow().displays_english() {
                "KeyTao English input"
            } else {
                "KeyTao Chinese input"
            };
            Ok(BSTR::from(label))
        })
    }
}

impl ITfLangBarItemButton_Impl for LanguageBarButton_Impl {
    fn OnClick(&self, click: TfLBIClick, point: &POINT, area: *const RECT) -> Result<()> {
        guard(|| {
            let result = handle_button_click(
                click,
                || {
                    let english_mode = !self.model.borrow().displays_english();
                    if let Some(state) = self.state.upgrade() {
                        set_english_mode_from_language_bar(&state, english_mode);
                    }
                    Ok(())
                },
                || {
                    show_context_menu(&self.model, &self.state, point, unsafe {
                        area.as_ref().copied()
                    })
                },
                launch_action,
                || {
                    if let Some(state) = self.state.upgrade() {
                        crate::voice_win::trigger_voice_from_context_menu(&state);
                    }
                    Ok(())
                },
            );
            if let Err(error) = &result {
                log_language_bar_error("language_bar_menu", error);
            }
            result
        })
    }

    fn InitMenu(&self, _menu: Option<&ITfMenu>) -> Result<()> {
        // GUID_LBI_INPUTMODE stays a BTN_BUTTON: modern tray right-clicks are
        // delivered to OnClick. Do not add a second shell-managed menu.
        guard(|| Ok(()))
    }

    fn OnMenuSelect(&self, id: u32) -> Result<()> {
        guard(|| {
            dispatch_menu_action(id, launch_action, || {
                if let Some(state) = self.state.upgrade() {
                    crate::voice_win::trigger_voice_from_direct_menu_select(&state);
                }
                Ok(())
            })
        })
    }

    fn GetIcon(&self) -> Result<HICON> {
        guard(|| {
            let english_mode = self.model.borrow().displays_english();
            let instance = DLL_INSTANCE.get().copied().unwrap_or_default();
            load_mode_icon(HINSTANCE(instance as *mut _), english_mode)
        })
    }

    fn GetText(&self) -> Result<BSTR> {
        guard(|| {
            Ok(BSTR::from(
                if self.model.borrow().displays_english() {
                    "\u{82f1}"
                } else {
                    "\u{4e2d}"
                },
            ))
        })
    }
}

#[cfg(test)]
#[path = "language_bar_menu_tests.rs"]
mod menu_tests;

impl ITfSource_Impl for LanguageBarButton_Impl {
    fn AdviseSink(
        &self,
        riid: *const windows::core::GUID,
        source: Option<&IUnknown>,
    ) -> Result<u32> {
        guard(|| {
            if riid.is_null() || unsafe { *riid } != ITfLangBarItemSink::IID {
                return Err(Error::from(CONNECT_E_CANNOTCONNECT));
            }
            let source = source.ok_or_else(|| Error::from(E_INVALIDARG))?;
            let sink: ITfLangBarItemSink = source.cast()?;
            let mut model = self.model.borrow_mut();
            if model.sink.is_some() {
                return Err(Error::from(CONNECT_E_ADVISELIMIT));
            }
            model.sink = Some(sink);
            // The caller has not received its cookie yet. Replay on the next
            // update/focus refresh, not from inside the subscription call.
            model.notification_pending = true;
            Ok(LANG_BAR_SINK_COOKIE)
        })
    }

    fn UnadviseSink(&self, cookie: u32) -> Result<()> {
        guard(|| {
            let previous = {
                let mut model = self.model.borrow_mut();
                if cookie != LANG_BAR_SINK_COOKIE || model.sink.is_none() {
                    return Err(Error::from(CONNECT_E_NOCONNECTION));
                }
                model.notification_pending = true;
                model.sink.take()
            };
            // Release is also an external COM call.
            drop(previous);
            Ok(())
        })
    }
}

#[derive(Clone)]
pub(crate) struct LanguageBarItem {
    manager: ITfLangBarItemMgr,
    item: ITfLangBarItem,
    model: Rc<RefCell<LanguageBarModel>>,
    thread_mgr: ITfThreadMgr,
    client_id: u32,
}

impl LanguageBarItem {
    pub(crate) fn add(
        thread_mgr: &ITfThreadMgr,
        client_id: u32,
        state: WeakState,
        english_mode: bool,
        keyboard_open: bool,
        show_tray_mode_indicator: bool,
    ) -> Result<Self> {
        let manager: ITfLangBarItemMgr = thread_mgr.cast()?;
        let model = Rc::new(RefCell::new(LanguageBarModel {
            // AddItem can query the icon before it returns.
            english_mode: Some(english_mode),
            keyboard_closed: !keyboard_open,
            hidden: !show_tray_mode_indicator,
            sink: None,
            notification_pending: true,
            ..Default::default()
        }));
        let button: ITfLangBarItemButton = LanguageBarButton {
            model: Rc::clone(&model),
            state,
            _dll_guard: DllActivityGuard::new(),
        }
        .into();
        let item: ITfLangBarItem = button.cast()?;
        unsafe {
            manager.AddItem(&item)?;
        }
        Ok(Self {
            manager,
            item,
            model,
            thread_mgr: thread_mgr.clone(),
            client_id,
        })
    }

    pub(crate) fn update_mode(
        &self,
        english_mode: bool,
        keyboard_open: bool,
        show_tray_mode_indicator: bool,
    ) {
        let (mode_changed, display_changed, visibility_changed) = {
            let mut model = self.model.borrow_mut();
            let previous_display = model.displays_english();
            let mode_changed = update_cached_mode(&mut model.english_mode, english_mode);
            model.keyboard_closed = !keyboard_open;
            (
                mode_changed,
                previous_display != model.displays_english(),
                std::mem::replace(&mut model.hidden, !show_tray_mode_indicator)
                    != !show_tray_mode_indicator,
            )
        };
        if mode_changed {
            self.update_input_mode_compartment(english_mode);
        }
        if display_changed || visibility_changed || self.model.borrow().notification_pending {
            notify_model(&self.model);
        }
    }

    pub(crate) fn refresh_mode(
        &self,
        english_mode: bool,
        keyboard_open: bool,
        show_tray_mode_indicator: bool,
        sync_compartment: bool,
    ) {
        {
            let mut model = self.model.borrow_mut();
            update_cached_mode(&mut model.english_mode, english_mode);
            model.keyboard_closed = !keyboard_open;
            model.hidden = !show_tray_mode_indicator;
        }
        // A focus change or a delayed sink attachment needs a fresh snapshot
        // even when Rime stayed in the same Chinese/English mode.
        if sync_compartment {
            self.update_input_mode_compartment(english_mode);
        }
        notify_model(&self.model);
    }

    pub(crate) fn sync_input_mode_compartment(&self, english_mode: bool) {
        self.update_input_mode_compartment(english_mode);
    }

    fn update_input_mode_compartment(&self, english_mode: bool) {
        let result = (|| -> Result<()> {
            let manager = self.thread_mgr.cast::<ITfCompartmentMgr>()?;
            let compartment =
                unsafe { manager.GetCompartment(&GUID_COMPARTMENT_KEYBOARD_INPUTMODE_CONVERSION)? };
            if let Ok(current) = unsafe { compartment.GetValue() } {
                if !current.is_empty() {
                    if let Ok(mode) = i32::try_from(&current) {
                        let current_is_english = (mode as u32 & TF_CONVERSIONMODE_NATIVE) == 0;
                        if current_is_english == english_mode {
                            return Ok(());
                        }
                    }
                }
            }
            let flags = if english_mode {
                0
            } else {
                TF_CONVERSIONMODE_NATIVE as i32
            };
            let value = windows::core::VARIANT::from(flags);
            unsafe { compartment.SetValue(self.client_id, &value) }
        })();
        if let Err(error) = result {
            let changed = self
                .model
                .borrow_mut()
                .compartment_error
                .replace(error.code())
                != Some(error.code());
            if changed {
                log_language_bar_error("language_bar_conversion", &error);
            }
        } else {
            self.model.borrow_mut().compartment_error = None;
        }
    }

    pub(crate) fn remove(&self) {
        unsafe {
            let _ = self.manager.RemoveItem(&self.item);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::{
        load_mode_icon, notify_model, update_cached_mode, LanguageBarButton, LanguageBarModel,
    };
    use crate::{globals::DllActivityGuard, CLSID_TEXT_SERVICE};
    use std::{
        cell::{Cell, RefCell},
        rc::{Rc, Weak},
    };
    use windows::{
        core::{implement, IUnknown, Interface, Result},
        Win32::{
            Foundation::BOOL,
            System::LibraryLoader::GetModuleHandleW,
            UI::{
                TextServices::{
                    ITfLangBarItem, ITfLangBarItemButton, ITfLangBarItemSink,
                    ITfLangBarItemSink_Impl, ITfSource, GUID_LBI_INPUTMODE, TF_LANGBARITEMINFO,
                    TF_LBI_ICON, TF_LBI_STATUS, TF_LBI_STATUS_HIDDEN, TF_LBI_STYLE_BTN_BUTTON,
                    TF_LBI_TEXT, TF_LBI_TOOLTIP,
                },
                WindowsAndMessaging::DestroyIcon,
            },
        },
    };

    fn button() -> (Rc<RefCell<LanguageBarModel>>, ITfLangBarItemButton) {
        let model = Rc::new(RefCell::new(LanguageBarModel::default()));
        let button = LanguageBarButton {
            model: Rc::clone(&model),
            state: Weak::new(),
            _dll_guard: DllActivityGuard::new(),
        }
        .into();
        (model, button)
    }

    #[implement(ITfLangBarItemSink)]
    struct RecordingSink {
        model: Weak<RefCell<LanguageBarModel>>,
        observations: Rc<RefCell<Vec<(u32, bool)>>>,
        reenter_once: Cell<bool>,
    }

    impl ITfLangBarItemSink_Impl for RecordingSink_Impl {
        fn OnUpdate(&self, flags: u32) -> Result<()> {
            if let Some(model) = self.model.upgrade() {
                self.observations
                    .borrow_mut()
                    .push((flags, model.borrow().english_mode.unwrap_or(false)));
                if self.reenter_once.replace(false) {
                    notify_model(&model);
                }
            }
            Ok(())
        }
    }

    fn advise_recording_sink(
        source: &ITfSource,
        model: &Rc<RefCell<LanguageBarModel>>,
        observations: &Rc<RefCell<Vec<(u32, bool)>>>,
        reenter: bool,
    ) -> u32 {
        let sink: ITfLangBarItemSink = RecordingSink {
            model: Rc::downgrade(model),
            observations: Rc::clone(observations),
            reenter_once: Cell::new(reenter),
        }
        .into();
        let unknown: IUnknown = sink.cast().unwrap();
        unsafe {
            source
                .AdviseSink(&ITfLangBarItemSink::IID, &unknown)
                .unwrap()
        }
    }

    #[test]
    fn input_mode_publishes_initial_chinese_then_only_changes() {
        let mut english_mode = None;
        assert!(update_cached_mode(&mut english_mode, false));
        assert!(!update_cached_mode(&mut english_mode, false));
        assert!(update_cached_mode(&mut english_mode, true));
        assert_eq!(english_mode, Some(true));
        assert!(!update_cached_mode(&mut english_mode, true));
        assert!(update_cached_mode(&mut english_mode, false));
        assert_eq!(english_mode, Some(false));
    }

    #[test]
    fn input_indicator_finds_the_mode_button_by_the_system_guid() {
        let (model, button) = button();
        let item: ITfLangBarItem = button.cast().unwrap();
        unsafe {
            let mut info = TF_LANGBARITEMINFO::default();
            item.GetInfo(&mut info).unwrap();
            assert_eq!(info.guidItem, GUID_LBI_INPUTMODE);
            assert_eq!(info.clsidService, CLSID_TEXT_SERVICE);
            assert_ne!(info.dwStyle & TF_LBI_STYLE_BTN_BUTTON, 0);
            assert_eq!(item.GetStatus().unwrap() & TF_LBI_STATUS_HIDDEN, 0);
            assert_eq!(button.GetText().unwrap().to_string(), "中");
            model.borrow_mut().english_mode = Some(true);
            assert_eq!(button.GetText().unwrap().to_string(), "英");
        }
    }

    #[test]
    fn system_show_requests_do_not_leave_the_input_indicator_hidden() {
        let (model, button) = button();
        let item: ITfLangBarItem = button.cast().unwrap();
        let source: ITfSource = button.cast().unwrap();
        let observations = Rc::new(RefCell::new(Vec::new()));
        let cookie = advise_recording_sink(&source, &model, &observations, false);
        unsafe {
            item.Show(BOOL::from(false)).unwrap();
            item.Show(BOOL::from(false)).unwrap();
            assert_eq!(item.GetStatus().unwrap() & TF_LBI_STATUS_HIDDEN, 0);
            item.Show(BOOL::from(true)).unwrap();
            assert!(
                observations.borrow().is_empty(),
                "Show does not change the model or recurse into OnUpdate"
            );
            source.UnadviseSink(cookie).unwrap();
        }
    }

    #[test]
    fn hidden_setting_reports_status_and_notifies_the_sink() {
        let (model, button) = button();
        let item: ITfLangBarItem = button.cast().unwrap();
        let source: ITfSource = button.cast().unwrap();
        let observations = Rc::new(RefCell::new(Vec::new()));
        let cookie = advise_recording_sink(&source, &model, &observations, false);
        for hidden in [true, false] {
            model.borrow_mut().hidden = hidden;
            notify_model(&model);
            unsafe {
                item.Show(BOOL::from(true)).unwrap();
                assert_eq!(
                    item.GetStatus().unwrap(),
                    if hidden { TF_LBI_STATUS_HIDDEN } else { 0 }
                );
            }
            assert_ne!(observations.borrow().last().unwrap().0 & TF_LBI_STATUS, 0);
        }
        unsafe { source.UnadviseSink(cookie).unwrap() };
    }

    #[test]
    fn sink_reconnection_replays_current_mode_without_notifying_inside_advise() {
        let (model, button) = button();
        let source: ITfSource = button.cast().unwrap();
        model.borrow_mut().english_mode = Some(true);
        notify_model(&model);
        assert!(model.borrow().notification_pending);
        let first = Rc::new(RefCell::new(Vec::new()));
        let cookie = advise_recording_sink(&source, &model, &first, false);
        assert!(first.borrow().is_empty());
        notify_model(&model);
        let all_flags = TF_LBI_STATUS | TF_LBI_ICON | TF_LBI_TEXT | TF_LBI_TOOLTIP;
        assert_eq!(&*first.borrow(), &[(all_flags, true)]);
        assert!(!model.borrow().notification_pending);
        unsafe { source.UnadviseSink(cookie).unwrap() };

        model.borrow_mut().english_mode = Some(false);
        notify_model(&model);
        let second = Rc::new(RefCell::new(Vec::new()));
        let cookie = advise_recording_sink(&source, &model, &second, false);
        assert!(second.borrow().is_empty());
        assert!(model.borrow().notification_pending);
        notify_model(&model);
        assert_eq!(&*second.borrow(), &[(all_flags, false)]);
        assert_eq!(first.borrow().len(), 1);
        unsafe { source.UnadviseSink(cookie).unwrap() };
    }

    #[test]
    fn synchronous_notification_reentry_is_deferred_without_recursing() {
        let (model, button) = button();
        let source: ITfSource = button.cast().unwrap();
        let observations = Rc::new(RefCell::new(Vec::new()));
        let cookie = advise_recording_sink(&source, &model, &observations, true);
        notify_model(&model);
        assert_eq!(observations.borrow().len(), 1);
        assert!(model.borrow().notification_pending);
        assert!(!model.borrow().notifying);
        notify_model(&model);
        assert_eq!(observations.borrow().len(), 2);
        assert!(!model.borrow().notification_pending);
        unsafe { source.UnadviseSink(cookie).unwrap() };
    }

    #[test]
    fn mode_icons_are_individually_owned_by_the_caller() {
        let instance = unsafe { GetModuleHandleW(None).unwrap() }.into();
        for english_mode in [false, true] {
            let first = load_mode_icon(instance, english_mode).unwrap();
            let second = load_mode_icon(instance, english_mode).unwrap();
            assert_ne!(first, second, "GetIcon must not return a shared icon");
            unsafe {
                DestroyIcon(first).unwrap();
                DestroyIcon(second).unwrap();
            }
        }
    }
}
