//! Exercise the real COM key callbacks without a TSF manager, native editor,
//! Rime session, message pump, or installed TIP. SetKeyboardState changes only
//! this dedicated test thread's table and is restored even when an assertion fails.

use super::KeyEventSink;
use crate::{
    globals::DllActivityGuard,
    input_context::ContextInputState,
    key_map::{current_mod_mask, RIME_MOD_ALT, RIME_MOD_CONTROL, RIME_MOD_SHIFT, RIME_MOD_SUPER},
    state::{new_shared_state, SharedState},
};
use keytao_core::{Candidate, ImeState};
use std::{cell::RefCell, rc::Rc};
use windows::{
    core::{implement, w, Result, GUID, HRESULT},
    Win32::{
        Foundation::{BOOL, E_NOTIMPL, HMODULE, LPARAM, WPARAM},
        System::{Com::IEnumGUID, LibraryLoader::GetModuleHandleW},
        UI::{Input::KeyboardAndMouse::*, TextServices::*},
    },
};

type Calls = Rc<RefCell<Vec<&'static str>>>;

#[implement(ITfContext, ITfCompartmentMgr)]
struct SpyContext {
    calls: Calls,
    allow_input: bool,
}

macro_rules! spy_methods {
    ($(fn $name:ident(&self $(, $arg:ident: $ty:ty)*) -> $ret:ty;)*) => {
        $(#[allow(unused_variables)]
        fn $name(&self $(, $arg: $ty)*) -> Result<$ret> {
            self.calls.borrow_mut().push(stringify!($name));
            Err(E_NOTIMPL.into())
        })*
    };
}

impl ITfContext_Impl for SpyContext_Impl {
    fn RequestEditSession(
        &self,
        _tid: u32,
        _session: Option<&ITfEditSession>,
        _flags: TF_CONTEXT_EDIT_CONTEXT_FLAGS,
    ) -> Result<HRESULT> {
        self.calls.borrow_mut().push("RequestEditSession");
        Err(if self.allow_input {
            TS_E_SYNCHRONOUS
        } else {
            E_NOTIMPL
        }
        .into())
    }

    spy_methods! {
        fn InWriteSession(&self, tid: u32) -> BOOL;
        fn GetSelection(&self, ec: u32, index: u32, count: u32, selection: *mut TF_SELECTION, fetched: *mut u32) -> ();
        fn SetSelection(&self, ec: u32, count: u32, selection: *const TF_SELECTION) -> ();
        fn GetStart(&self, ec: u32) -> ITfRange;
        fn GetEnd(&self, ec: u32) -> ITfRange;
        fn GetActiveView(&self) -> ITfContextView;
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

impl ITfCompartmentMgr_Impl for SpyContext_Impl {
    fn GetCompartment(&self, _guid: *const GUID) -> Result<ITfCompartment> {
        self.calls.borrow_mut().push("GetCompartment");
        if self.allow_input {
            Ok(ClearCompartment.into())
        } else {
            Err(E_NOTIMPL.into())
        }
    }

    spy_methods! {
        fn ClearCompartment(&self, tid: u32, guid: *const GUID) -> ();
        fn EnumCompartments(&self) -> IEnumGUID;
    }
}

#[implement(ITfCompartment)]
struct ClearCompartment;

impl ITfCompartment_Impl for ClearCompartment_Impl {
    fn GetValue(&self) -> Result<windows::core::VARIANT> {
        Ok(windows::core::VARIANT::from(0_i32))
    }

    fn SetValue(&self, _tid: u32, _value: *const windows::core::VARIANT) -> Result<()> {
        Err(E_NOTIMPL.into())
    }
}

struct KeyboardStateGuard([u8; 256]);

impl KeyboardStateGuard {
    fn save() -> Self {
        let mut original = [0; 256];
        unsafe { GetKeyboardState(&mut original).unwrap() };
        Self(original)
    }

    fn set(&self, key: VIRTUAL_KEY, mods: u32) {
        self.set_table(Some(key), mods);
    }

    fn set_table(&self, key: Option<VIRTUAL_KEY>, mods: u32) {
        let mut keyboard = [0; 256];
        if let Some(key) = key {
            keyboard[key.0 as usize] = 0x80;
        }
        for (modifier, generic, side) in [
            (RIME_MOD_CONTROL, VK_CONTROL, VK_LCONTROL),
            (RIME_MOD_SHIFT, VK_SHIFT, VK_LSHIFT),
            (RIME_MOD_ALT, VK_MENU, VK_LMENU),
            (RIME_MOD_SUPER, VK_LWIN, VK_LWIN),
        ] {
            if mods & modifier != 0 {
                keyboard[generic.0 as usize] = 0x80;
                keyboard[side.0 as usize] = 0x80;
            }
        }
        unsafe { SetKeyboardState(&keyboard).unwrap() };
        assert_eq!(current_mod_mask(), mods, "test thread modifier setup");
    }
}

impl Drop for KeyboardStateGuard {
    fn drop(&mut self) {
        // The guard lives inside the dedicated thread, including while it
        // unwinds. No SendInput or shared/global keyboard state is involved.
        let restored = unsafe { SetKeyboardState(&self.0) };
        if !std::thread::panicking() {
            restored.unwrap();
        }
    }
}

fn state_and_sink(ime: ImeState) -> (SharedState, ITfKeyEventSink) {
    let state = new_shared_state();
    {
        let mut st = state.borrow_mut();
        st.client_id = 1;
        st.input_context = ContextInputState::unrestricted();
        st.ascii_mode = ime.ascii_mode;
        st.english_mode = ime.is_english_mode();
        st.ime_state = Some(ime);
        // A passed-through chord must still disarm solo-Shift tracking.
        st.modifier_tap_press = Some((0xffe1, std::time::Instant::now()));
    }
    let sink = KeyEventSink::new(Rc::downgrade(&state), DllActivityGuard::new()).into();
    (state, sink)
}

fn composition(english: bool) -> ImeState {
    ImeState {
        preedit: "fixture".into(),
        cursor: 3,
        sel_start: 1,
        sel_end: 3,
        candidates: vec![Candidate {
            text: "fixture candidate".into(),
            comment: Some("fixture comment".into()),
            ..Candidate::default()
        }],
        page: 2,
        schema_id: if english { "easy_en" } else { "keytao" }.into(),
        schema_name: if english { "Easy English" } else { "KeyTao" }.into(),
        prediction: false,
        cloud_start: None,
        ..ImeState::empty()
    }
}

fn mapped_input_modules() -> [Option<HMODULE>; 3] {
    unsafe {
        [
            GetModuleHandleW(w!("rime.dll")).ok(),
            GetModuleHandleW(w!("rime-arm64.dll")).ok(),
            GetModuleHandleW(w!("keytao_windows_ime.dll")).ok(),
        ]
    }
}

#[test]
fn application_shortcuts_pass_through_com_before_context_or_engine_work() {
    std::thread::spawn(|| {
        let keyboard = KeyboardStateGuard::save();
        let initial_modules = mapped_input_modules();
        let calls = Calls::default();
        let context: ITfContext = SpyContext {
            calls: calls.clone(),
            allow_input: false,
        }
        .into();
        let mut shortcuts = Vec::new();
        for key in [VK_C, VK_V, VK_X, VK_A, VK_Z, VK_Y, VK_S, VK_F] {
            shortcuts.push((key, RIME_MOD_CONTROL));
            shortcuts.push((key, RIME_MOD_CONTROL | RIME_MOD_SHIFT));
        }
        shortcuts.extend([
            (VK_F4, RIME_MOD_ALT),
            (VK_F4, RIME_MOD_CONTROL),
            (VK_SPACE, RIME_MOD_CONTROL),
            (VK_TAB, RIME_MOD_CONTROL),
            (VK_C, RIME_MOD_SUPER),
            (VK_V, RIME_MOD_SUPER | RIME_MOD_SHIFT),
            (VK_E, RIME_MOD_CONTROL | RIME_MOD_ALT),
            (VK_INSERT, RIME_MOD_SHIFT),
            (VK_DELETE, RIME_MOD_SHIFT),
            (VK_F4, RIME_MOD_SHIFT),
        ]);

        for (label, ime) in [
            ("idle", ImeState::empty()),
            ("Chinese composition", composition(false)),
            ("English dictionary composition", composition(true)),
        ] {
            for (key, mods) in &shortcuts {
                for test_callback in [true, false] {
                    keyboard.set(*key, *mods);
                    let (state, sink) = state_and_sink(ime.clone());
                    let before = format!("{:?}", state.borrow().ime_state);
                    let callback = if test_callback {
                        "OnTestKeyDown"
                    } else {
                        "OnKeyDown"
                    };
                    let eaten = unsafe {
                        if test_callback {
                            sink.OnTestKeyDown(&context, WPARAM(key.0 as usize), LPARAM(0))
                        } else {
                            // Hosts may call this without a preceding test.
                            sink.OnKeyDown(&context, WPARAM(key.0 as usize), LPARAM(0))
                        }
                    }
                    .unwrap()
                    .as_bool();
                    let case = format!("{callback}: {label}, vk={}, modifiers={mods}", key.0);
                    assert!(!eaten, "{case}");
                    assert!(
                        calls.borrow().is_empty(),
                        "{case}: probed host context: {:?}",
                        calls.borrow()
                    );
                    let st = state.borrow();
                    assert_eq!(
                        format!("{:?}", st.ime_state),
                        before,
                        "{case}: changed composition"
                    );
                    assert_eq!(st.ascii_mode, ime.ascii_mode, "{case}");
                    assert_eq!(st.english_mode, ime.is_english_mode(), "{case}");
                    assert_eq!(
                        st.input_context,
                        ContextInputState::unrestricted(),
                        "{case}"
                    );
                    assert!(st.modifier_tap_press.is_none(), "{case}: stale solo Shift");
                    assert!(
                        !st.engine_building && st.engine_error.is_none(),
                        "{case}: started warmup"
                    );
                    assert!(
                        st.runtime.is_none() && st.session.is_none(),
                        "{case}: initialized Rime"
                    );
                    assert!(
                        !st.reload_in_progress && !st.reload_clear_pending,
                        "{case}: started reload"
                    );
                    assert!(st.key_context.is_none(), "{case}: retained key context");
                    assert!(
                        !st.windows_dirty && !st.windows_hide_pending,
                        "{case}: changed UI"
                    );
                }
            }
        }

        // Positive control: without shortcut modifiers the same real COM entry
        // reaches the spy. Thus the matrix above cannot pass solely because the
        // runtime is absent. The failing spy blocks before any engine warmup.
        keyboard.set(VK_A, 0);
        let (state, sink) = state_and_sink(ImeState::empty());
        assert!(
            !unsafe { sink.OnTestKeyDown(&context, WPARAM(VK_A.0 as usize), LPARAM(0)) }
                .unwrap()
                .as_bool()
        );
        assert!(
            !calls.borrow().is_empty(),
            "ordinary key never reached context spy"
        );
        assert!(
            !state.borrow().engine_building,
            "spy must block before warmup"
        );
        assert_eq!(
            mapped_input_modules(),
            initial_modules,
            "COM-only test loaded Rime or installed TIP"
        );
    })
    .join()
    .unwrap();
}

#[test]
fn combo_bindings_override_pass_through_but_system_shortcuts_stay_native() {
    std::thread::spawn(|| {
        // The runner has a US layout, where right Alt counts as a normal Alt.
        let _altgr_guard = crate::key_map::set_test_layout_has_altgr(Some(true));
        let keyboard = KeyboardStateGuard::save();
        let mut ime = ImeState::empty();
        // Shortcuts of a state without a schema are not trusted.
        ime.schema_id = "keytao".into();
        ime.ascii_mode = true;
        ime.schema_shortcuts = serde_yaml::from_str(
            "- { key: 32, modifiers: 1, condition: Always }\n\
             - { key: 65477, modifiers: 12, condition: Always }\n\
             - { key: 97, modifiers: 5, condition: Always }\n\
             - { key: 32, modifiers: 4, condition: Always }\n\
             - { key: 65473, modifiers: 8, condition: Always }\n",
        )
        .unwrap();
        keyboard.set(VK_RMENU, RIME_MOD_CONTROL | RIME_MOD_ALT);
        assert!(crate::key_map::schema_shortcut_key(
            VK_F8.0,
            0,
            current_mod_mask(),
            &ime,
        )
        .is_none());
        for (key, mods, should_probe_context) in [
            (VK_SPACE, RIME_MOD_SHIFT, true),
            (VK_F8, RIME_MOD_CONTROL | RIME_MOD_ALT, true),
            (VK_A, RIME_MOD_CONTROL | RIME_MOD_SHIFT, true),
            (VK_SPACE, RIME_MOD_CONTROL, false),
            (VK_F4, RIME_MOD_ALT, false),
            (VK_V, RIME_MOD_CONTROL, false),
        ] {
            for test_callback in [true, false] {
                keyboard.set(key, mods);
                let (_state, sink) = state_and_sink(ime.clone());
                let calls = Calls::default();
                let context: ITfContext = SpyContext {
                    calls: calls.clone(),
                    allow_input: false,
                }
                .into();
                let (wparam, lparam) = (WPARAM(key.0.into()), LPARAM(0));
                let eaten = unsafe {
                    if test_callback {
                        sink.OnTestKeyDown(&context, wparam, lparam)
                    } else {
                        sink.OnKeyDown(&context, wparam, lparam)
                    }
                }
                .unwrap()
                .as_bool();
                assert!(!eaten, "the context spy refuses input");
                assert_eq!(
                    !calls.borrow().is_empty(),
                    should_probe_context,
                    "vk={}, modifiers={mods}, test={test_callback}",
                    key.0
                );
            }
        }
    })
    .join()
    .unwrap();
}

#[test]
fn control_shift_release_order_never_toggles_mode_or_probes_context() {
    std::thread::spawn(|| {
        let keyboard = KeyboardStateGuard::save();
        let initial_modules = mapped_input_modules();
        let calls = Calls::default();
        let context: ITfContext = SpyContext {
            calls: calls.clone(),
            allow_input: false,
        }
        .into();
        let control = RIME_MOD_CONTROL;
        let shift = RIME_MOD_SHIFT;
        // bool = key down. The modifier mask is the state at that callback,
        // so a released modifier is already absent from the thread table.
        let sequences = [
            [
                (true, VK_CONTROL, control),
                (true, VK_SHIFT, control | shift),
                (false, VK_SHIFT, control),
                (false, VK_CONTROL, 0),
            ],
            [
                (true, VK_CONTROL, control),
                (true, VK_SHIFT, control | shift),
                (false, VK_CONTROL, shift),
                (false, VK_SHIFT, 0),
            ],
            [
                (true, VK_SHIFT, shift),
                (true, VK_CONTROL, control | shift),
                (false, VK_CONTROL, shift),
                (false, VK_SHIFT, 0),
            ],
            [
                (true, VK_SHIFT, shift),
                (true, VK_CONTROL, control | shift),
                (false, VK_SHIFT, control),
                (false, VK_CONTROL, 0),
            ],
        ];
        for mut ime in [ImeState::empty(), composition(false), composition(true)] {
            ime.modifier_taps = vec![0xffe3];
            for (index, sequence) in sequences.iter().enumerate() {
                for test_callback in [true, false] {
                    let (state, sink) = state_and_sink(ime.clone());
                    state.borrow_mut().modifier_tap_press = None;
                    let before = format!("{:?}", state.borrow().ime_state);
                    for (down, key, mods) in sequence {
                        keyboard.set_table(None, *mods);
                        let eaten = unsafe {
                            match (*down, test_callback) {
                                (true, true) => {
                                    sink.OnTestKeyDown(&context, WPARAM(key.0 as usize), LPARAM(0))
                                }
                                (true, false) => {
                                    sink.OnKeyDown(&context, WPARAM(key.0 as usize), LPARAM(0))
                                }
                                (false, true) => {
                                    sink.OnTestKeyUp(&context, WPARAM(key.0 as usize), LPARAM(0))
                                }
                                (false, false) => {
                                    sink.OnKeyUp(&context, WPARAM(key.0 as usize), LPARAM(0))
                                }
                            }
                        }
                        .unwrap()
                        .as_bool();
                        assert!(
                            !eaten,
                            "sequence {index}: down={down}, test={test_callback}, vk={}",
                            key.0
                        );
                        assert!(
                            calls.borrow().is_empty(),
                            "Ctrl+Shift probed context: {:?}",
                            calls.borrow()
                        );
                        let st = state.borrow();
                        assert_eq!(format!("{:?}", st.ime_state), before);
                        assert_eq!(st.english_mode, ime.is_english_mode());
                        assert_eq!(st.ascii_mode, ime.ascii_mode);
                        assert!(!st.engine_building && st.session.is_none());
                        assert!(st.key_context.is_none());
                        assert!(st.deployment_hint.is_none());
                    }
                    assert!(
                        state.borrow().modifier_tap_press.is_none(),
                        "sequence {index}: left solo Shift armed"
                    );
                }
            }
        }
        assert_eq!(
            mapped_input_modules(),
            initial_modules,
            "modifier test loaded Rime or installed TIP"
        );
    })
    .join()
    .unwrap();
}

#[test]
fn only_configured_ctrl_and_alt_taps_arm_and_application_chords_disarm_them() {
    std::thread::spawn(|| {
        let keyboard = KeyboardStateGuard::save();
        let calls = Calls::default();
        let context: ITfContext = SpyContext {
            calls: calls.clone(),
            allow_input: false,
        }
        .into();
        for configured in [false, true] {
            for test_callback in [false, true] {
                let mut ime = ImeState::empty();
                if configured {
                    ime.modifier_taps = vec![0xffe3, 0xffe9, 0xffea];
                }
                let (state, sink) = state_and_sink(ime);
                state.borrow_mut().modifier_tap_press = None;
                let press = |key: VIRTUAL_KEY, mods| {
                    keyboard.set(key, mods);
                    let vk = WPARAM(usize::from(key.0));
                    let eaten = unsafe {
                        if test_callback {
                            sink.OnTestKeyDown(&context, vk, LPARAM(0))
                        } else {
                            sink.OnKeyDown(&context, vk, LPARAM(0))
                        }
                    }
                    .unwrap()
                    .as_bool();
                    assert!(!eaten);
                    state.borrow().modifier_tap_press.map(|(key, _)| key)
                };
                assert_eq!(press(VK_CONTROL, RIME_MOD_CONTROL), configured.then_some(0xffe3));
                assert_eq!(press(VK_SPACE, RIME_MOD_CONTROL), None);
                assert_eq!(press(VK_MENU, RIME_MOD_ALT), configured.then_some(0xffe9));
                assert_eq!(press(VK_TAB, RIME_MOD_ALT), None);
                assert_eq!(press(VK_RMENU, RIME_MOD_CONTROL | RIME_MOD_ALT), None);
                assert!(calls.borrow().is_empty());
            }
        }
    })
    .join()
    .unwrap();
}

#[test]
fn deployment_hint_entry_requires_a_handled_key_even_before_engine_ready() {
    std::thread::spawn(|| {
        let keyboard = KeyboardStateGuard::save();
        let initial_modules = mapped_input_modules();
        let calls = Calls::default();
        // Clear compartments and a refused scope session allow the real hint
        // entry to run, unlike the fail-closed spy in the shortcut tests.
        let context: ITfContext = SpyContext {
            calls: calls.clone(),
            allow_input: true,
        }
        .into();
        for (key, mods) in [
            (VK_SHIFT, RIME_MOD_SHIFT),
            (VK_LSHIFT, RIME_MOD_SHIFT),
            (VK_RSHIFT, RIME_MOD_SHIFT),
            (VK_CONTROL, RIME_MOD_CONTROL),
            (VK_MENU, RIME_MOD_ALT),
            (VK_LWIN, RIME_MOD_SUPER),
            (VK_A, RIME_MOD_CONTROL),
            (VK_F4, RIME_MOD_ALT),
            (VK_INSERT, RIME_MOD_SHIFT),
            (VK_LEFT, 0),
            (VK_RETURN, 0),
            (VK_F1, 0),
        ] {
            for test_callback in [true, false] {
                keyboard.set(key, mods);
                let (state, sink) = state_and_sink(ImeState::empty());
                {
                    let mut st = state.borrow_mut();
                    st.engine_building = true;
                    st.deployment_hint = Some("正在部署中".to_owned());
                }
                let eaten = unsafe {
                    if test_callback {
                        sink.OnTestKeyDown(&context, WPARAM(key.0 as usize), LPARAM(0))
                    } else {
                        sink.OnKeyDown(&context, WPARAM(key.0 as usize), LPARAM(0))
                    }
                }
                .unwrap()
                .as_bool();
                assert!(!eaten, "vk={}, test={test_callback}", key.0);
                assert!(calls.borrow().is_empty(), "{:?}", calls.borrow());
                let st = state.borrow();
                assert!(st.key_context.is_none(), "passthrough requested a hint");
                assert_eq!(st.deployment_hint.as_deref(), Some("正在部署中"));
                assert!(st.runtime.is_none() && st.session.is_none());
            }
        }

        // OnTestKeyDown only retains key_context through deployment_key_pressed.
        // Typing reaches the hint entry and is claimed while warmup is deferred.
        keyboard.set(VK_A, 0);
        let (state, sink) = state_and_sink(ImeState::empty());
        state.borrow_mut().engine_building = true;
        assert!(
            unsafe { sink.OnTestKeyDown(&context, WPARAM(VK_A.0 as usize), LPARAM(0)) }
                .unwrap()
                .as_bool()
        );
        let st = state.borrow();
        assert!(state.borrow().key_context.is_some(), "typing skipped the hint entry");
        assert_eq!(st.claimed_key, Some((VK_A.0, 0)));
        assert!(st.deferred_keys.front().is_none());
        assert!(st.runtime.is_none() && st.session.is_none());
        assert_eq!(mapped_input_modules(), initial_modules);
    })
    .join()
    .unwrap();
}

#[test]
fn ai_shortcuts_let_altgr_through_and_claim_only_configured_left_alt_chords() {
    use keytao_core::ai_shortcuts::{AiShortcutPlatform, AiShortcuts};

    std::thread::spawn(|| {
        let keyboard = KeyboardStateGuard::save();
        let mut ime = ImeState::empty();
        // Shortcuts of a state without a schema are not trusted.
        ime.schema_id = "keytao".into();
        AiShortcuts::for_platform(AiShortcutPlatform::Windows).apply_to_state(&mut ime, &[]);

        let make_right_alt_table = |vk: VIRTUAL_KEY| {
            let mut table = [0u8; 256];
            table[VK_CONTROL.0 as usize] = 0x80;
            table[VK_LCONTROL.0 as usize] = 0x80;
            table[VK_MENU.0 as usize] = 0x80;
            table[VK_RMENU.0 as usize] = 0x80;
            table[vk.0 as usize] = 0x80;
            table
        };

        // On an AltGr layout, VK_LCONTROL + VK_RMENU + A must never probe context or be eaten.
        {
            let _altgr = crate::key_map::set_test_layout_has_altgr(Some(true));
            let altgr_table = make_right_alt_table(VK_A);
            unsafe { SetKeyboardState(&altgr_table).unwrap() };
            for test_callback in [true, false] {
                let (_state, sink) = state_and_sink(ime.clone());
                let calls = Calls::default();
                let context: ITfContext = SpyContext {
                    calls: calls.clone(),
                    allow_input: false,
                }
                .into();
                let eaten = unsafe {
                    if test_callback {
                        sink.OnTestKeyDown(&context, WPARAM(VK_A.0.into()), LPARAM(0))
                    } else {
                        sink.OnKeyDown(&context, WPARAM(VK_A.0.into()), LPARAM(0))
                    }
                }
                .unwrap()
                .as_bool();
                assert!(!eaten, "AltGr+A must not be swallowed on an AltGr layout");
                assert!(
                    calls.borrow().is_empty(),
                    "AltGr+A must not probe context on an AltGr layout"
                );
            }
        }

        // On a layout without AltGr (e.g. US / zh-CN), Ctrl + Right Alt + A is claimed like
        // Left Alt (probes context), while unbound Ctrl + Right Alt + B passes untouched.
        {
            let _no_altgr = crate::key_map::set_test_layout_has_altgr(Some(false));
            for (key, should_probe) in [(VK_A, true), (VK_T, true), (VK_P, true), (VK_B, false)] {
                let table = make_right_alt_table(key);
                unsafe { SetKeyboardState(&table).unwrap() };
                let (_state, sink) = state_and_sink(ime.clone());
                let calls = Calls::default();
                let context: ITfContext = SpyContext {
                    calls: calls.clone(),
                    allow_input: false,
                }
                .into();
                let eaten = unsafe {
                    sink.OnTestKeyDown(&context, WPARAM(key.0.into()), LPARAM(0))
                }
                .unwrap()
                .as_bool();
                assert!(!eaten, "spy refuses context");
                assert_eq!(
                    !calls.borrow().is_empty(),
                    should_probe,
                    "non-AltGr right-Alt vk={}",
                    key.0
                );
            }
        }

        // Left Ctrl + Left Alt + A/T/P probe context; Left Ctrl + Left Alt + B passes through,
        // regardless of whether the layout has AltGr.
        for has_altgr in [true, false] {
            let _guard = crate::key_map::set_test_layout_has_altgr(Some(has_altgr));
            for (key, should_probe) in [
                (VK_A, true),
                (VK_T, true),
                (VK_P, true),
                (VK_B, false),
            ] {
                keyboard.set(key, RIME_MOD_CONTROL | RIME_MOD_ALT);
                let (_state, sink) = state_and_sink(ime.clone());
                let calls = Calls::default();
                let context: ITfContext = SpyContext {
                    calls: calls.clone(),
                    allow_input: false,
                }
                .into();
                let eaten = unsafe {
                    sink.OnTestKeyDown(&context, WPARAM(key.0.into()), LPARAM(0))
                }
                .unwrap()
                .as_bool();
                assert!(!eaten, "spy refuses context");
                assert_eq!(
                    !calls.borrow().is_empty(),
                    should_probe,
                    "left-Alt has_altgr={has_altgr} vk={}",
                    key.0
                );
            }
        }
    })
    .join()
    .unwrap();
}

#[test]
fn on_test_key_down_declined_keys_end_correction_and_keep_lone_modifiers() {
    use crate::panel_placement::{CaretMeasurementSource, ShownCorrectionAnchor};
    use windows::core::Interface;

    std::thread::spawn(|| {
        let keyboard = KeyboardStateGuard::save();
        let calls = Calls::default();
        let context: ITfContext = SpyContext {
            calls,
            allow_input: false,
        }
        .into();

        let make_correction = || {
            let mut ime = ImeState::empty();
            ime.prediction = true;
            ime.candidates.push(Candidate {
                text: "格式文本".into(),
                replace: Some("格试".into()),
                replace_tail: Some("格试文本".into()),
                ..Candidate::default()
            });
            ime
        };
        let make_loading = || {
            let mut ime = ImeState::empty();
            ime.prediction_loading = true;
            ime
        };
        let seed_anchor = |state: &SharedState| {
            let mut st = state.borrow_mut();
            let gen = st.input_generation;
            st.shown_correction_anchor = Some(ShownCorrectionAnchor {
                context_raw: context.as_raw() as usize,
                owner_hwnd: 0x2000,
                focus_hwnd: 0x3000,
                input_generation: gen,
                caret: Some((CaretMeasurementSource::Probe, 220, 200, 224)),
            });
        };

        // Ctrl+A, Ctrl+Z, Ctrl+V while correction card is shown -> OnTestKeyDown returns FALSE and ends correction.
        for key in [VK_A, VK_Z, VK_V] {
            keyboard.set(key, RIME_MOD_CONTROL);
            let (state, sink) = state_and_sink(make_correction());
            seed_anchor(&state);
            let eaten = unsafe { sink.OnTestKeyDown(&context, WPARAM(key.0.into()), LPARAM(0)) }
                .unwrap()
                .as_bool();
            assert!(!eaten, "Ctrl+{} must pass through OnTestKeyDown", key.0);
            assert_eq!(
                state.borrow().shown_correction_anchor,
                None,
                "Ctrl+{} must drop shown_correction_anchor",
                key.0
            );
            assert!(
                state.borrow().ime_state.is_none(),
                "Ctrl+{} must clear standalone correction state",
                key.0
            );
        }

        // Backspace and Left while idle/prediction_loading -> OnTestKeyDown returns FALSE and ends prediction/correction.
        for key in [VK_BACK, VK_LEFT] {
            keyboard.set(key, 0);
            let (state, sink) = state_and_sink(make_loading());
            seed_anchor(&state);
            let eaten = unsafe { sink.OnTestKeyDown(&context, WPARAM(key.0.into()), LPARAM(0)) }
                .unwrap()
                .as_bool();
            assert!(!eaten, "vk {} must pass through OnTestKeyDown", key.0);
            assert_eq!(
                state.borrow().shown_correction_anchor,
                None,
                "vk {} must drop shown_correction_anchor",
                key.0
            );
            assert!(
                state.borrow().ime_state.is_none(),
                "vk {} must clear standalone prediction_loading state",
                key.0
            );
        }

        // Lone modifiers (Ctrl, Shift, Alt, Win) return FALSE without ending the correction.
        for (key, mods) in [
            (VK_CONTROL, RIME_MOD_CONTROL),
            (VK_SHIFT, RIME_MOD_SHIFT),
            (VK_MENU, RIME_MOD_ALT),
            (VK_LWIN, RIME_MOD_SUPER),
        ] {
            keyboard.set(key, mods);
            let (state, sink) = state_and_sink(make_correction());
            seed_anchor(&state);
            let eaten = unsafe { sink.OnTestKeyDown(&context, WPARAM(key.0.into()), LPARAM(0)) }
                .unwrap()
                .as_bool();
            assert!(!eaten, "lone modifier {} must not be eaten", key.0);
            assert!(
                state.borrow().shown_correction_anchor.is_some(),
                "lone modifier {} must preserve shown_correction_anchor",
                key.0
            );
            assert!(
                state
                    .borrow()
                    .ime_state
                    .as_ref()
                    .is_some_and(|s| s.prediction),
                "lone modifier {} must preserve visible correction card",
                key.0
            );
        }
    })
    .join()
    .unwrap();
}

struct RecordingPredictionBackend {
    calls: std::sync::Mutex<Vec<(u32, u32)>>,
    generation: std::sync::atomic::AtomicU64,
    overlay: std::sync::Mutex<Option<ImeState>>,
}

impl RecordingPredictionBackend {
    fn new() -> std::sync::Arc<Self> {
        std::sync::Arc::new(Self {
            calls: std::sync::Mutex::new(Vec::new()),
            generation: std::sync::atomic::AtomicU64::new(1),
            overlay: std::sync::Mutex::new(None),
        })
    }

    fn deliver_late_prediction(&self, request_generation: u64, state: ImeState) {
        if self.generation.load(std::sync::atomic::Ordering::Acquire) == request_generation {
            *self.overlay.lock().unwrap() = Some(state);
        }
    }

    fn call_count(&self) -> usize {
        self.calls.lock().unwrap().len()
    }
}

impl crate::engine_backend::ImeEngineBackend for RecordingPredictionBackend {
    fn build(&self) -> std::result::Result<crate::engine_backend::EngineHandle, String> {
        Ok(crate::engine_backend::EngineHandle {
            schema_id: "keytao".into(),
        })
    }
    fn reload_needed(&self) -> bool {
        false
    }
    fn drop_session(&self) {}
    fn process_key(&self, _: u32, _: u32) -> Option<keytao_core::KeyProcessResult> {
        None
    }
    fn process_keys(&self, _: &[(u32, u32)]) -> Option<keytao_core::KeyProcessResult> {
        None
    }
    fn process_enter(&self) -> Option<keytao_core::KeyProcessResult> {
        None
    }
    fn select_candidate_on_page(&self, _: usize) -> Option<ImeState> {
        None
    }
    fn change_page(&self, _: bool) -> Option<ImeState> {
        None
    }
    fn reset(&self) -> Option<ImeState> {
        self.generation
            .fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        *self.overlay.lock().unwrap() = None;
        Some(ImeState::empty())
    }
    fn key_left_to_application(&self, keysym: u32, mask: u32) {
        self.calls.lock().unwrap().push((keysym, mask));
        self.generation
            .fetch_add(1, std::sync::atomic::Ordering::AcqRel);
        *self.overlay.lock().unwrap() = None;
    }
    fn state(&self) -> ImeState {
        self.overlay
            .lock()
            .unwrap()
            .clone()
            .unwrap_or_else(ImeState::empty)
    }
    fn set_input_policy(&self, _: keytao_core::InputContextPolicy) -> Option<ImeState> {
        Some(ImeState::empty())
    }
    fn set_context_ascii_mode(&self, _: Option<bool>) -> Option<ImeState> {
        Some(ImeState::empty())
    }
    fn set_english_mode(&self, _: bool) -> std::result::Result<ImeState, String> {
        Ok(ImeState::empty())
    }
}

#[test]
fn late_prediction_after_app_key_is_not_shown_and_plain_english_sends_zero_messages() {
    use crate::engine_backend::{EngineHandle, ImeEngineBackend};
    use std::sync::{atomic::Ordering, Arc, Mutex};

    std::thread::spawn(|| {
        let keyboard = KeyboardStateGuard::save();
        let context: ITfContext = SpyContext {
            calls: Calls::default(),
            allow_input: true,
        }
        .into();

        let make_late_prediction = || {
            let mut pred = ImeState::empty();
            pred.prediction = true;
            pred.candidates.push(Candidate {
                text: "格式文本".into(),
                replace: Some("格试".into()),
                replace_tail: Some("格试文本".into()),
                ..Candidate::default()
            });
            pred
        };

        // Backspace, Left, Ctrl+A, and a plain English letter ('a' in ASCII mode)
        // each notify the session once across OnTestKeyDown + OnKeyDown and prevent
        // a late-arriving prediction from being shown.
        for (label, key, mods, ascii_mode, expected_keysym, expected_mask) in [
            ("Backspace", VK_BACK, 0, false, 0xff08, 0),
            ("Left", VK_LEFT, 0, false, 0xff51, 0),
            ("Ctrl+A", VK_A, RIME_MOD_CONTROL, false, b'a' as u32, RIME_MOD_CONTROL),
            ("plain letter in English mode", VK_A, 0, true, b'a' as u32, 0),
        ] {
            keyboard.set(key, mods);
            let backend = RecordingPredictionBackend::new();
            let mut ime = ImeState::empty();
            ime.ascii_mode = ascii_mode;
            ime.prediction_loading = true;
            let (state, sink) = state_and_sink(ime);
            {
                let mut st = state.borrow_mut();
                st.adopt_input_context(&context);
                st.runtime = Some(backend.clone());
                st.session = Some(EngineHandle {
                    schema_id: "keytao".into(),
                });
                st.prediction_gate.mark_possible();
            }
            let req_gen = backend.generation.load(Ordering::Acquire);
            let lparam = LPARAM(0x001E0001);
            let eaten_test = unsafe { sink.OnTestKeyDown(&context, WPARAM(key.0.into()), lparam) }
                .unwrap()
                .as_bool();
            let eaten_down = unsafe { sink.OnKeyDown(&context, WPARAM(key.0.into()), lparam) }
                .unwrap()
                .as_bool();
            assert!(!eaten_test, "{label}: OnTestKeyDown must pass through");
            assert!(!eaten_down, "{label}: OnKeyDown must pass through");
            assert_eq!(
                backend.calls.lock().unwrap().as_slice(),
                &[(expected_keysym, expected_mask)],
                "{label}: one key must send at most one key_left_to_application notification"
            );
            backend.deliver_late_prediction(req_gen, make_late_prediction());
            assert!(
                !backend.state().prediction,
                "{label}: late prediction arriving after app key must not be shown"
            );
            assert!(
                state.borrow().ime_state.is_none(),
                "{label}: pending prediction UI must be cleared"
            );
        }

        // Plain English typing with no prior commit/prediction causes zero messages to the host.
        let backend = RecordingPredictionBackend::new();
        let mut english = ImeState::empty();
        english.ascii_mode = true;
        let (state, sink) = state_and_sink(english);
        {
            let mut st = state.borrow_mut();
            st.adopt_input_context(&context);
            st.runtime = Some(backend.clone());
            st.session = Some(EngineHandle {
                schema_id: "keytao".into(),
            });
        }
        for (key, mods) in [
            (VK_H, 0),
            (VK_E, 0),
            (VK_L, 0),
            (VK_O, 0),
            (VK_BACK, 0),
            (VK_LEFT, 0),
            (VK_A, RIME_MOD_CONTROL),
        ] {
            keyboard.set(key, mods);
            let eaten = unsafe { sink.OnTestKeyDown(&context, WPARAM(key.0.into()), LPARAM(0)) }
                .unwrap()
                .as_bool();
            assert!(!eaten);
        }
        assert_eq!(
            backend.call_count(),
            0,
            "plain English typing must send zero key_left_to_application messages"
        );

        // After a commit (ticks armed, no prediction and no loading yet):
        // Ctrl+A, Ctrl+Z, Ctrl+V, plain English 'a', BackSpace, Left must disarm
        // polling and drop prediction_context, so a late prediction is never shown
        // even when the session cannot deliver key_left_to_application.
        struct UndeliveredPredictionBackend {
            overlay: Mutex<Option<ImeState>>,
            state_calls: std::sync::atomic::AtomicUsize,
        }

        impl ImeEngineBackend for UndeliveredPredictionBackend {
            fn build(&self) -> std::result::Result<EngineHandle, String> {
                Ok(EngineHandle {
                    schema_id: "keytao".into(),
                })
            }
            fn reload_needed(&self) -> bool {
                false
            }
            fn drop_session(&self) {}
            fn process_key(&self, _: u32, _: u32) -> Option<keytao_core::KeyProcessResult> {
                None
            }
            fn process_keys(&self, _: &[(u32, u32)]) -> Option<keytao_core::KeyProcessResult> {
                None
            }
            fn process_enter(&self) -> Option<keytao_core::KeyProcessResult> {
                None
            }
            fn select_candidate_on_page(&self, _: usize) -> Option<ImeState> {
                None
            }
            fn change_page(&self, _: bool) -> Option<ImeState> {
                None
            }
            fn reset(&self) -> Option<ImeState> {
                Some(ImeState::empty())
            }
            fn key_left_to_application(&self, _: u32, _: u32) {
                // Simulate busy pipe try_lock() or protocol-5 server: server never sees it.
            }
            fn state(&self) -> ImeState {
                self.state_calls.fetch_add(1, Ordering::AcqRel);
                self.overlay
                    .lock()
                    .unwrap()
                    .clone()
                    .unwrap_or_else(ImeState::empty)
            }
            fn set_input_policy(&self, _: keytao_core::InputContextPolicy) -> Option<ImeState> {
                Some(ImeState::empty())
            }
            fn set_context_ascii_mode(&self, _: Option<bool>) -> Option<ImeState> {
                Some(ImeState::empty())
            }
            fn set_english_mode(&self, _: bool) -> std::result::Result<ImeState, String> {
                Ok(ImeState::empty())
            }
        }

        for (label, key, mods, ascii_mode) in [
            ("Ctrl+A", VK_A, RIME_MOD_CONTROL, false),
            ("Ctrl+Z", VK_Z, RIME_MOD_CONTROL, false),
            ("Ctrl+V", VK_V, RIME_MOD_CONTROL, false),
            ("plain English a", VK_A, 0, true),
            ("BackSpace", VK_BACK, 0, false),
            ("Left", VK_LEFT, 0, false),
        ] {
            keyboard.set(key, mods);
            let backend = Arc::new(UndeliveredPredictionBackend {
                overlay: Mutex::new(None),
                state_calls: std::sync::atomic::AtomicUsize::new(0),
            });
            let mut ime = ImeState::empty();
            ime.ascii_mode = ascii_mode;
            let (state, sink) = state_and_sink(ime);
            {
                let mut st = state.borrow_mut();
                st.adopt_input_context(&context);
                st.runtime = Some(backend.clone());
                st.session = Some(EngineHandle {
                    schema_id: "keytao".into(),
                });
                st.prediction_gate.mark_possible();
                st.prediction_poll_ticks = 140;
                st.prediction_context = Some(context.clone());
            }
            let lparam = LPARAM(0x001E0001);
            let eaten_test = unsafe { sink.OnTestKeyDown(&context, WPARAM(key.0.into()), lparam) }
                .unwrap()
                .as_bool();
            let eaten_down = unsafe { sink.OnKeyDown(&context, WPARAM(key.0.into()), lparam) }
                .unwrap()
                .as_bool();
            assert!(!eaten_test, "{label}: OnTestKeyDown must pass through");
            assert!(!eaten_down, "{label}: OnKeyDown must pass through");
            assert_eq!(
                state.borrow().prediction_poll_ticks,
                0,
                "{label}: prediction_poll_ticks must be cleared"
            );
            assert!(
                state.borrow().prediction_context.is_none(),
                "{label}: prediction_context must be cleared"
            );

            // Late prediction arrives on the server anyway; polling must stop immediately and never show it.
            *backend.overlay.lock().unwrap() = Some(make_late_prediction());
            assert!(
                !super::poll_cloud_prediction(&state),
                "{label}: poll timer must terminate immediately"
            );
            assert_eq!(
                backend.state_calls.load(Ordering::Acquire),
                0,
                "{label}: poll must not query server once disarmed"
            );
            assert!(
                !state
                    .borrow()
                    .ime_state
                    .as_ref()
                    .is_some_and(|ime| ime.prediction || ime.prediction_loading),
                "{label}: late prediction must not be shown"
            );
            assert!(
                state.borrow().pending_window_update.is_none(),
                "{label}: late prediction must not queue UI update"
            );
        }

        // BackSpace going ONLY through OnKeyDown (including after hide_candidate_window)
        // still sends key_left_to_application once and clears poll state.
        for hide_first in [false, true] {
            keyboard.set(VK_BACK, 0);
            let backend = RecordingPredictionBackend::new();
            let (state, sink) = state_and_sink(ImeState::empty());
            {
                let mut st = state.borrow_mut();
                st.adopt_input_context(&context);
                st.runtime = Some(backend.clone());
                st.session = Some(EngineHandle {
                    schema_id: "keytao".into(),
                });
                st.prediction_gate.mark_possible();
                st.prediction_poll_ticks = 140;
                st.prediction_context = Some(context.clone());
            }
            if hide_first {
                crate::state::hide_candidate_window(&state);
            }
            let eaten_down =
                unsafe { sink.OnKeyDown(&context, WPARAM(VK_BACK.0.into()), LPARAM(0x000E0001)) }
                    .unwrap()
                    .as_bool();
            assert!(!eaten_down, "OnKeyDown-only BackSpace must pass through");
            assert_eq!(
                backend.calls.lock().unwrap().as_slice(),
                &[(0xff08, 0)],
                "OnKeyDown-only BackSpace (hide_first={hide_first}) must notify once"
            );
            assert_eq!(
                state.borrow().prediction_poll_ticks,
                0,
                "OnKeyDown-only BackSpace must clear prediction_poll_ticks"
            );
            assert!(
                state.borrow().prediction_context.is_none(),
                "OnKeyDown-only BackSpace must clear prediction_context"
            );
        }
    })
    .join()
    .unwrap();
}

#[test]
fn chords_match_known_shortcuts_when_ime_state_is_none_for_empty_composition() {
    use keytao_core::ai_shortcuts::{AiShortcutPlatform, AiShortcuts};
    use keytao_core::SchemaShortcut;

    std::thread::spawn(|| {
        let _altgr_guard = crate::key_map::set_test_layout_has_altgr(Some(true));
        let keyboard = KeyboardStateGuard::save();
        let calls = Calls::default();
        let context: ITfContext = SpyContext {
            calls: calls.clone(),
            allow_input: true,
        }
        .into();

        // Populate `known_shortcuts` from a complete state (with preedit/candidates
        // and a composing-only schema shortcut), then clear `ime_state = None`.
        let mut complete = composition(false);
        AiShortcuts::for_platform(AiShortcutPlatform::Windows).apply_to_state(&mut complete, &[]);
        complete.schema_shortcuts = keytao_core::switcher_model::default_hotkeys();
        let composing_only = serde_yaml::from_str::<SchemaShortcut>(
            "key: 107\nmodifiers: 12\ncondition: Composing\n",
        )
        .expect("deserialize composing-only shortcut");
        complete.schema_shortcuts.push(composing_only);

        let state = new_shared_state();
        {
            let mut st = state.borrow_mut();
            st.client_id = 1;
            st.input_context = ContextInputState::unrestricted();
            st.adopt_input_context(&context);
            assert!(st.store_ime_state(complete));
            // Simulate focus reset / cleared ime_state: known_shortcuts must survive.
            st.ime_state = None;
            assert!(st.known_shortcuts.is_some());
        }
        let sink: ITfKeyEventSink =
            KeyEventSink::new(Rc::downgrade(&state), DllActivityGuard::new()).into();

        // AI shortcut (Ctrl+Alt+A) matches from known_shortcuts even when ime_state is None.
        let ctrl_alt = RIME_MOD_CONTROL | RIME_MOD_ALT;
        keyboard.set(VK_A, ctrl_alt);
        let eaten_ai = unsafe { sink.OnTestKeyDown(&context, WPARAM(VK_A.0.into()), LPARAM(0)) }
            .unwrap()
            .as_bool();
        assert!(
            eaten_ai,
            "AI shortcut must match known_shortcuts when ime_state is None"
        );

        // Switcher shortcut (F4) matches from known_shortcuts when ime_state is None.
        keyboard.set(VK_F4, 0);
        let eaten_switcher =
            unsafe { sink.OnTestKeyDown(&context, WPARAM(VK_F4.0.into()), LPARAM(0)) }
                .unwrap()
                .as_bool();
        assert!(
            eaten_switcher,
            "switcher shortcut must match known_shortcuts when ime_state is None"
        );

        // Composing-only shortcut (Ctrl+Alt+K) must NOT match when ime_state is None
        // (conditions are evaluated for an empty composition).
        keyboard.set(VK_K, ctrl_alt);
        let eaten_composing =
            unsafe { sink.OnTestKeyDown(&context, WPARAM(VK_K.0.into()), LPARAM(0)) }
                .unwrap()
                .as_bool();
        assert!(
            !eaten_composing,
            "composing-only shortcut must not match known_shortcuts when ime_state is None"
        );
    })
    .join()
    .unwrap();
}

#[test]
fn prediction_list_unmoved_enter_space_and_editing_keys_decline_in_on_test_key_down_and_close_list() {
    use crate::engine_backend::EngineHandle;
    use keytao_core::PredictionSource;

    std::thread::spawn(|| {
        let keyboard = KeyboardStateGuard::save();
        let calls = Calls::default();
        let context: ITfContext = SpyContext {
            calls: calls.clone(),
            allow_input: true,
        }
        .into();

        let make_prediction = |source: PredictionSource| {
            let mut ime = ImeState::empty();
            ime.prediction = true;
            ime.prediction_source = Some(source);
            ime.cloud_focused = true;
            ime.select_keys = Some("123".into());
            for text in ["下午", "开会", "见"] {
                ime.candidates.push(Candidate {
                    text: text.into(),
                    comment: None,
                    ..Candidate::default()
                });
            }
            ime.page_size = 3;
            ime
        };

        for source in [
            PredictionSource::Ai,
            PredictionSource::Mixed,
            PredictionSource::Habit,
        ] {
            // Unmoved Enter, Keypad Enter, Space, Backspace, Delete must be declined directly
            // in OnTestKeyDown, close the list, disarm polling, and notify core once.
            for (label, vk, lparam, expected_sym) in [
                ("Enter", VK_RETURN, LPARAM(0x001C_0001), 0xff0du32),
                ("KP_Enter", VK_RETURN, LPARAM(0x011C_0001), 0xff0du32),
                ("Space", VK_SPACE, LPARAM(0x0039_0001), 0x0020u32),
                ("BackSpace", VK_BACK, LPARAM(0x000E_0001), 0xff08u32),
                ("Delete", VK_DELETE, LPARAM(0x0153_0001), 0xffffu32),
            ] {
                keyboard.set(vk, 0);
                let backend = RecordingPredictionBackend::new();
                let (state, sink) = state_and_sink(make_prediction(source));
                {
                    let mut st = state.borrow_mut();
                    st.adopt_input_context(&context);
                    st.runtime = Some(backend.clone());
                    st.session = Some(EngineHandle {
                        schema_id: "keytao".into(),
                    });
                    st.prediction_gate.mark_possible();
                    st.prediction_poll_ticks = 80;
                    st.prediction_context = Some(context.clone());
                    st.prediction_selection_explicit = false;
                }
                let eaten_test =
                    unsafe { sink.OnTestKeyDown(&context, WPARAM(vk.0.into()), lparam) }
                        .unwrap()
                        .as_bool();
                assert!(
                    !eaten_test,
                    "{source:?} {label}: unmoved OnTestKeyDown must decline key"
                );
                assert!(
                    state.borrow().ime_state.is_none(),
                    "{source:?} {label}: declined key must close prediction list"
                );
                assert_eq!(
                    state.borrow().prediction_poll_ticks,
                    0,
                    "{source:?} {label}: poll ticks must disarm on close"
                );
                assert_eq!(
                    backend.calls.lock().unwrap().as_slice(),
                    &[(expected_sym, 0)],
                    "{source:?} {label}: core must receive key_left_to_application once"
                );
            }

            // Once highlight is moved (`prediction_selection_explicit = true`), Enter, Keypad Enter,
            // and Space are claimed in OnTestKeyDown.
            for (label, vk, lparam) in [
                ("Enter", VK_RETURN, LPARAM(0x001C_0001)),
                ("KP_Enter", VK_RETURN, LPARAM(0x011C_0001)),
                ("Space", VK_SPACE, LPARAM(0x0039_0001)),
            ] {
                keyboard.set(vk, 0);
                let (state, sink) = state_and_sink(make_prediction(source));
                {
                    let mut st = state.borrow_mut();
                    st.adopt_input_context(&context);
                    st.prediction_selection_explicit = true;
                }
                let eaten_test =
                    unsafe { sink.OnTestKeyDown(&context, WPARAM(vk.0.into()), lparam) }
                        .unwrap()
                        .as_bool();
                assert!(
                    eaten_test,
                    "{source:?} {label}: moved OnTestKeyDown must claim key"
                );
            }
        }
    })
    .join()
    .unwrap();
}
