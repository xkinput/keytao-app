//! Windows Virtual Key → X11 keysym + modifier mask conversion.
//!
//! librime uses X11 keysyms internally (same convention as the Linux backends).
//! The Wayland backend converts hardware keycodes via xkbcommon; here we convert
//! Windows VK codes directly.

use keytao_core::key_policy::keysym_for_char;
pub use keytao_core::{
    key_policy, RIME_MOD_ALT, RIME_MOD_CONTROL, RIME_MOD_LOCK, RIME_MOD_SHIFT, RIME_MOD_SUPER,
    RIME_RELEASE_MASK,
};

const XK_PAGE_UP: u32 = 0xFF55;
const XK_PAGE_DOWN: u32 = 0xFF56;
const TOUCH_KEYBOARD_NEXT_PAGE: u32 = 0xF003;
const TOUCH_KEYBOARD_PREVIOUS_PAGE: u32 = 0xF004;

/// Read Shift, Control, Alt, the Windows key and the CapsLock toggle into an
/// X11 modifier mask.
///
/// CapsLock is reported as `RIME_MOD_LOCK`; librime needs both the produced
/// character and the lock state for its ASCII composer.
pub fn current_mod_mask() -> u32 {
    let mut mask = 0u32;
    unsafe {
        use windows::Win32::UI::Input::KeyboardAndMouse::*;
        if GetKeyState(VK_SHIFT.0 as i32) as u16 & 0x8000 != 0 {
            mask |= RIME_MOD_SHIFT;
        }
        if GetKeyState(VK_CONTROL.0 as i32) as u16 & 0x8000 != 0 {
            mask |= RIME_MOD_CONTROL;
        }
        if GetKeyState(VK_MENU.0 as i32) as u16 & 0x8000 != 0 {
            mask |= RIME_MOD_ALT;
        }
        if GetKeyState(VK_LWIN.0 as i32) as u16 & 0x8000 != 0
            || GetKeyState(VK_RWIN.0 as i32) as u16 & 0x8000 != 0
        {
            mask |= RIME_MOD_SUPER;
        }
        if GetKeyState(VK_CAPITAL.0 as i32) as u16 & 0x0001 != 0 {
            mask |= RIME_MOD_LOCK;
        }
    }
    mask
}

/// Whether CapsLock or Shift (but not both) is in effect for letter keys.
fn letters_are_uppercase(mods: u32) -> bool {
    (mods & RIME_MOD_LOCK != 0) != (mods & RIME_MOD_SHIFT != 0)
}

/// Convert a Windows Virtual Key code to an X11 keysym.
///
/// Returns `None` for keys the IME should never eat (e.g. media keys).
pub fn vk_to_keysym(vk: u16, lparam: isize, mods: u32) -> Option<u32> {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    let sym = match VIRTUAL_KEY(vk) {
        VK_PACKET => packet_keysym()?,

        // --- Printable ASCII letters ---
        // Match Linux/macOS semantics: the keysym reflects the produced
        // printable character while the modifier mask still carries Shift.
        // CapsLock and Shift cancel each other out, which is what the layout
        // produces and what librime's ascii_composer expects to see.
        key if is_letter_vk(key) => {
            let base = if letters_are_uppercase(mods) {
                b'A'
            } else {
                b'a'
            };
            base as u32 + (key.0 - VK_A.0) as u32
        }

        // Printable keys are resolved with the active keyboard layout. This
        // preserves non-US OEM punctuation and shifted number-row symbols.
        key if is_printable_vk(key) => printable_keysym(key, vk, lparam, mods)?,

        // --- Numpad ---
        VK_NUMPAD0 => 0x0030,
        VK_NUMPAD1 => 0x0031,
        VK_NUMPAD2 => 0x0032,
        VK_NUMPAD3 => 0x0033,
        VK_NUMPAD4 => 0x0034,
        VK_NUMPAD5 => 0x0035,
        VK_NUMPAD6 => 0x0036,
        VK_NUMPAD7 => 0x0037,
        VK_NUMPAD8 => 0x0038,
        VK_NUMPAD9 => 0x0039,
        VK_MULTIPLY => 0x002A,
        VK_ADD => 0x002B,
        VK_SUBTRACT => 0x002D,
        VK_DECIMAL => key_policy::XK_KP_DECIMAL,
        VK_DIVIDE => 0x002F,

        // --- Control keys ---
        VK_BACK => 0xFF08,    // XK_BackSpace
        VK_TAB => 0xFF09,     // XK_Tab
        VK_RETURN => 0xFF0D,  // XK_Return
        VK_ESCAPE => 0xFF1B,  // XK_Escape
        VK_SPACE => 0x0020,   // XK_space
        VK_DELETE => 0xFFFF,  // XK_Delete
        VK_INSERT => 0xFF63,  // XK_Insert
        VK_CAPITAL => 0xFFE5, // XK_Caps_Lock

        // --- Navigation ---
        VK_LEFT => 0xFF51,       // XK_Left
        VK_UP => 0xFF52,         // XK_Up
        VK_RIGHT => 0xFF53,      // XK_Right
        VK_DOWN => 0xFF54,       // XK_Down
        VK_HOME => 0xFF50,       // XK_Home
        VK_END => 0xFF57,        // XK_End
        VK_PRIOR => XK_PAGE_UP,  // XK_Prior (Page Up)
        VK_NEXT => XK_PAGE_DOWN, // XK_Next  (Page Down)
        key if (VK_F1.0..=VK_F24.0).contains(&key.0) => 0xffbe + u32::from(key.0 - VK_F1.0),

        // Anything else (other function keys, media keys, etc.) — don't intercept
        _ => return None,
    };
    Some(sym)
}

enum PrintableTranslation {
    Character(u32),
    DeadKey,
    Unavailable,
}

fn printable_keysym(
    key: windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY,
    vk: u16,
    lparam: isize,
    mods: u32,
) -> Option<u32> {
    if mods & RIME_MOD_CONTROL != 0 {
        // ToUnicodeEx folds Control chords into control characters (Ctrl+[ →
        // U+001B), which would reach librime as an unrelated keysym. Rime wants
        // the unmodified character plus the Control mask.
        return fallback_printable_keysym(key, mods);
    }
    match translated_printable_keysym(vk, lparam, false) {
        PrintableTranslation::Character(keysym) => Some(keysym),
        PrintableTranslation::DeadKey => None,
        PrintableTranslation::Unavailable => fallback_printable_keysym(key, mods),
    }
}

fn translated_printable_keysym(
    vk: u16,
    lparam: isize,
    ignore_shortcut_modifiers: bool,
) -> PrintableTranslation {
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        GetKeyboardLayout, GetKeyboardState, ToUnicodeEx, VK_CONTROL, VK_LCONTROL, VK_LMENU,
        VK_LWIN, VK_MENU, VK_RCONTROL, VK_RMENU, VK_RWIN,
    };

    let mut keyboard_state = [0u8; 256];
    unsafe {
        if GetKeyboardState(&mut keyboard_state).is_err() {
            return PrintableTranslation::Unavailable;
        }
        if ignore_shortcut_modifiers {
            for key in [
                VK_CONTROL,
                VK_LCONTROL,
                VK_RCONTROL,
                VK_MENU,
                VK_LMENU,
                VK_RMENU,
                VK_LWIN,
                VK_RWIN,
            ] {
                keyboard_state[key.0 as usize] = 0;
            }
        }
        let scan_code = ((lparam as usize >> 16) & 0xff) as u32;
        let mut buffer = [0u16; 4];
        // Bit 2 asks Windows 10 1607+ not to mutate the keyboard dead-key state.
        let count = ToUnicodeEx(
            vk as u32,
            scan_code,
            &keyboard_state,
            &mut buffer,
            4,
            GetKeyboardLayout(0),
        );
        if count < 0 {
            return PrintableTranslation::DeadKey;
        }
        if count != 1 {
            return PrintableTranslation::Unavailable;
        }
        let Some(ch) = char::from_u32(buffer[0] as u32) else {
            return PrintableTranslation::Unavailable;
        };
        match keysym_for_char(ch) {
            Some(keysym) => PrintableTranslation::Character(keysym),
            None => PrintableTranslation::Unavailable,
        }
    }
}

fn fallback_printable_keysym(
    vk: windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY,
    mods: u32,
) -> Option<u32> {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    let shifted = mods & RIME_MOD_SHIFT != 0;
    let value = match vk {
        VK_0 => {
            if shifted {
                ')'
            } else {
                '0'
            }
        }
        VK_1 => {
            if shifted {
                '!'
            } else {
                '1'
            }
        }
        VK_2 => {
            if shifted {
                '@'
            } else {
                '2'
            }
        }
        VK_3 => {
            if shifted {
                '#'
            } else {
                '3'
            }
        }
        VK_4 => {
            if shifted {
                '$'
            } else {
                '4'
            }
        }
        VK_5 => {
            if shifted {
                '%'
            } else {
                '5'
            }
        }
        VK_6 => {
            if shifted {
                '^'
            } else {
                '6'
            }
        }
        VK_7 => {
            if shifted {
                '&'
            } else {
                '7'
            }
        }
        VK_8 => {
            if shifted {
                '*'
            } else {
                '8'
            }
        }
        VK_9 => {
            if shifted {
                '('
            } else {
                '9'
            }
        }
        VK_OEM_MINUS => {
            if shifted {
                '_'
            } else {
                '-'
            }
        }
        VK_OEM_PLUS => {
            if shifted {
                '+'
            } else {
                '='
            }
        }
        VK_OEM_COMMA => {
            if shifted {
                '<'
            } else {
                ','
            }
        }
        VK_OEM_PERIOD => {
            if shifted {
                '>'
            } else {
                '.'
            }
        }
        VK_OEM_1 => {
            if shifted {
                ':'
            } else {
                ';'
            }
        }
        VK_OEM_2 => {
            if shifted {
                '?'
            } else {
                '/'
            }
        }
        VK_OEM_3 => {
            if shifted {
                '~'
            } else {
                '`'
            }
        }
        VK_OEM_4 => {
            if shifted {
                '{'
            } else {
                '['
            }
        }
        VK_OEM_5 | VK_OEM_102 => {
            if shifted {
                '|'
            } else {
                '\\'
            }
        }
        VK_OEM_6 => {
            if shifted {
                '}'
            } else {
                ']'
            }
        }
        VK_OEM_7 => {
            if shifted {
                '"'
            } else {
                '\''
            }
        }
        _ => return None,
    };
    Some(value as u32)
}

fn is_printable_vk(vk: windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    matches!(
        vk,
        VK_0 | VK_1
            | VK_2
            | VK_3
            | VK_4
            | VK_5
            | VK_6
            | VK_7
            | VK_8
            | VK_9
            | VK_OEM_MINUS
            | VK_OEM_PLUS
            | VK_OEM_COMMA
            | VK_OEM_PERIOD
            | VK_OEM_1
            | VK_OEM_2
            | VK_OEM_3
            | VK_OEM_4
            | VK_OEM_5
            | VK_OEM_6
            | VK_OEM_7
            | VK_OEM_102
    )
}

pub fn shift_keysym_for_vk(vk: u16) -> Option<u32> {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    match VIRTUAL_KEY(vk) {
        VK_SHIFT | VK_LSHIFT => Some(0xffe1),
        VK_RSHIFT => Some(0xffe2),
        _ => None,
    }
}

pub fn is_shift_vk(vk: u16) -> bool {
    shift_keysym_for_vk(vk).is_some()
}

pub fn is_caps_lock_vk(vk: u16) -> bool {
    vk == windows::Win32::UI::Input::KeyboardAndMouse::VK_CAPITAL.0
}

pub fn rime_mod_mask_for_vk(vk: u16, mods: u32) -> u32 {
    if is_caps_lock_vk(vk) {
        // GetKeyState already reflects the toggle; Rime expects the prior state.
        mods ^ RIME_MOD_LOCK
    } else {
        mods
    }
}

pub(crate) fn modifier_tap_keysym(vk: u16, lparam: isize) -> Option<u32> {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    let extended = lparam & (1 << 24) != 0;
    match VIRTUAL_KEY(vk) {
        VK_SHIFT | VK_LSHIFT | VK_RSHIFT => Some(crate::solo_shift::solo_shift_keysym(vk, lparam)),
        VK_CONTROL if extended => Some(0xffe4),
        VK_CONTROL | VK_LCONTROL => Some(0xffe3),
        VK_RCONTROL => Some(0xffe4),
        VK_MENU if extended => Some(0xffea),
        VK_MENU | VK_LMENU => Some(0xffe9),
        VK_RMENU => Some(0xffea),
        _ => None,
    }
}

pub(crate) fn modifier_tap_is_alone(keysym: u32, mods: u32) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    let (own, opposite_side) = match keysym {
        0xffe1 => (RIME_MOD_SHIFT, VK_RSHIFT),
        0xffe2 => (RIME_MOD_SHIFT, VK_LSHIFT),
        0xffe3 => (RIME_MOD_CONTROL, VK_RCONTROL),
        0xffe4 => (RIME_MOD_CONTROL, VK_LCONTROL),
        0xffe9 => (RIME_MOD_ALT, VK_RMENU),
        0xffea => (RIME_MOD_ALT, VK_LMENU),
        _ => return false,
    };
    mods & (RIME_MOD_SHIFT | RIME_MOD_CONTROL | RIME_MOD_ALT) & !own == 0
        && !key_policy::is_system_reserved_modifier(mods)
        && unsafe { GetKeyState(i32::from(opposite_side.0)) as u16 & 0x8000 == 0 }
}

pub fn is_enter_vk(vk: u16) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    matches!(VIRTUAL_KEY(vk), VK_RETURN)
}

pub fn unfocused_habit_list_owns_vk(vk: u16, mods: u32, state: &keytao_core::ImeState) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    let sym = match VIRTUAL_KEY(vk) {
        VK_TAB => key_policy::XK_TAB,
        VK_DOWN => key_policy::XK_DOWN,
        VK_ESCAPE => key_policy::XK_ESCAPE,
        _ => return false,
    };
    key_policy::unfocused_habit_list_owns_key(sym, mods, state)
}

pub fn should_bypass_empty_composition(vk: u16, mods: u32, state: &keytao_core::ImeState) -> bool {
    if unfocused_habit_list_owns_vk(vk, mods, state) {
        return false;
    }
    key_policy::should_bypass_empty_composition_key(is_nonstarter_vk(vk), mods, state)
}

pub fn chord_keysym_for_vk(
    vk: u16,
    lparam: isize,
    mods: u32,
    state: &keytao_core::ImeState,
) -> Option<u32> {
    use windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY;

    if !state.chord_composer || state.ascii_mode {
        return None;
    }
    let key = VIRTUAL_KEY(vk);
    let keysym = if is_printable_vk(key) {
        // A newly pressed shortcut modifier must not change the released chord key.
        match translated_printable_keysym(vk, lparam, true) {
            PrintableTranslation::Character(keysym) => Some(keysym),
            PrintableTranslation::DeadKey => None,
            PrintableTranslation::Unavailable => fallback_printable_keysym(key, mods),
        }
    } else {
        vk_to_keysym(vk, lparam, mods)
    };
    keysym.filter(|&sym| key_policy::should_forward_chord_release(sym, mods, state))
}

/// Windows applications own Ctrl/Alt/Win chords, even with a live preedit.
/// Rime's default Emacs bindings otherwise turn Ctrl+V into candidate paging
/// and Ctrl+A into preedit navigation. Preserve only the desktop IME's menu
/// and option hotkeys; ordinary shortcuts must never be offered to the schema.
/// The one exception is librime's delete-candidate chord (Ctrl+Delete, bound in
/// `rime/gear/editor.cc`): while a composition is visible it goes to Rime so a
/// learned phrase can be forgotten; otherwise it stays the host's delete-word.
pub fn is_application_shortcut(vk: u16, mods: u32, has_composition: bool) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::{VK_1, VK_5, VK_DELETE, VK_F4, VK_INSERT};

    if key_policy::is_system_reserved_modifier(mods) || mods & RIME_MOD_ALT != 0 {
        // This also leaves AltGr (Ctrl+Alt) to the host's keyboard layout.
        return true;
    }
    if mods & RIME_MOD_SHIFT != 0 && [VK_F4.0, VK_INSERT.0, VK_DELETE.0].contains(&vk) {
        return true;
    }
    if has_composition && vk == VK_DELETE.0 && mods & !RIME_MOD_LOCK == RIME_MOD_CONTROL {
        return false;
    }
    if mods & RIME_MOD_CONTROL == 0 {
        return false;
    }
    if mods & RIME_MOD_SHIFT != 0 && (VK_1.0..=VK_5.0).contains(&vk) {
        return false;
    }
    true
}

/// Probe whether a keyboard layout (`HKL`) defines any AltGr character (a key
/// that produces a printable character or dead key when Ctrl+Alt is held),
/// using `ToUnicodeEx` with bit 2 (`0x0004`) so dead-key state is untouched.
/// Cached per `HKL`.
pub fn layout_has_altgr(
    hkl: windows::Win32::UI::Input::KeyboardAndMouse::HKL,
) -> bool {
    use std::sync::{Mutex, OnceLock};
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        MapVirtualKeyExW, ToUnicodeEx, MAPVK_VK_TO_VSC_EX, VK_CONTROL, VK_LCONTROL, VK_MENU,
        VK_RMENU,
    };

    static CACHE: OnceLock<Mutex<crate::preserved_keys::HklAltGrCache>> = OnceLock::new();
    let cache = CACHE.get_or_init(|| Mutex::new(crate::preserved_keys::HklAltGrCache::default()));
    let mut guard = cache
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    guard.get_or_probe(hkl.0 as isize, || {
        let mut keyboard_state = [0u8; 256];
        keyboard_state[VK_CONTROL.0 as usize] = 0x80;
        keyboard_state[VK_LCONTROL.0 as usize] = 0x80;
        keyboard_state[VK_MENU.0 as usize] = 0x80;
        keyboard_state[VK_RMENU.0 as usize] = 0x80;
        crate::preserved_keys::layout_has_altgr_with_probe(|vk| {
            let scan = unsafe { MapVirtualKeyExW(u32::from(vk), MAPVK_VK_TO_VSC_EX, hkl) } & 0xFF;
            let mut buf = [0u16; 4];
            let count = unsafe { ToUnicodeEx(u32::from(vk), scan, &keyboard_state, &mut buf, 4, hkl) };
            crate::preserved_keys::is_altgr_output(count, &buf)
        })
    })
}

#[cfg(test)]
thread_local! {
    static TEST_ALTGR_OVERRIDE: std::cell::Cell<Option<bool>> = const { std::cell::Cell::new(None) };
}

#[cfg(test)]
pub struct AltGrOverrideGuard(Option<bool>);

#[cfg(test)]
impl Drop for AltGrOverrideGuard {
    fn drop(&mut self) {
        TEST_ALTGR_OVERRIDE.with(|cell| cell.set(self.0));
    }
}

#[cfg(test)]
pub fn set_test_layout_has_altgr(value: Option<bool>) -> AltGrOverrideGuard {
    let prev = TEST_ALTGR_OVERRIDE.with(|cell| cell.replace(value));
    AltGrOverrideGuard(prev)
}

pub fn current_layout_has_altgr() -> bool {
    #[cfg(test)]
    if let Some(override_val) = TEST_ALTGR_OVERRIDE.with(|cell| cell.get()) {
        return override_val;
    }
    use windows::Win32::UI::Input::KeyboardAndMouse::GetKeyboardLayout;
    layout_has_altgr(unsafe { GetKeyboardLayout(0) })
}

pub fn vk_for_char_in_layout(
    ch: char,
    hkl: windows::Win32::UI::Input::KeyboardAndMouse::HKL,
) -> Option<u32> {
    use windows::Win32::UI::Input::KeyboardAndMouse::VkKeyScanExW;
    let code = u16::try_from(ch as u32).ok()?;
    let result = unsafe { VkKeyScanExW(code, hkl) };
    if result == -1 {
        return None;
    }
    let shift_state = ((result as u16) >> 8) & 0xFF;
    // Ignore characters that themselves require Ctrl or Alt on this layout.
    if shift_state & (2 | 4) != 0 {
        return None;
    }
    Some(u32::from((result as u16) & 0xFF))
}

/// On Windows, AltGr arrives as Left Control + Right Alt (`VK_LCONTROL` +
/// `VK_RMENU`). On layouts with AltGr, reject any Ctrl+Alt chord where Right
/// Alt is held or Left Alt is not held so Polish and other AltGr layouts keep
/// typing their letters.
#[cfg(test)]
pub fn is_altgr_chord(mods: u32, lmenu_down: bool, rmenu_down: bool) -> bool {
    crate::preserved_keys::is_altgr_chord_for_layout(mods, lmenu_down, rmenu_down, true)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MatchedAiShortcut {
    pub keysym: u32,
    pub mods: u32,
    pub action: Option<keytao_core::ai_shortcuts::AiShortcutAction>,
}

/// Match an active desktop AI shortcut from the cached `ImeState` snapshot on
/// the TSF key callbacks, filtering out AltGr and system-reserved chords.
pub fn ai_shortcut_binding(
    vk: u16,
    lparam: isize,
    mods: u32,
    state: &keytao_core::ImeState,
) -> Option<MatchedAiShortcut> {
    use windows::Win32::UI::Input::KeyboardAndMouse::{GetKeyState, VK_LMENU, VK_RMENU};

    let lmenu_down = unsafe { GetKeyState(VK_LMENU.0 as i32) as u16 & 0x8000 != 0 };
    let rmenu_down = unsafe { GetKeyState(VK_RMENU.0 as i32) as u16 & 0x8000 != 0 };
    ai_shortcut_binding_with_alt_state_and_layout(
        vk,
        lparam,
        mods,
        lmenu_down,
        rmenu_down,
        current_layout_has_altgr(),
        state,
    )
}

#[cfg(test)]
pub fn ai_shortcut_key_with_alt_state(
    vk: u16,
    lparam: isize,
    mods: u32,
    lmenu_down: bool,
    rmenu_down: bool,
    state: &keytao_core::ImeState,
) -> Option<(u32, u32)> {
    ai_shortcut_binding_with_alt_state(vk, lparam, mods, lmenu_down, rmenu_down, state)
        .map(|hit| (hit.keysym, hit.mods))
}

#[cfg(test)]
pub fn ai_shortcut_binding_with_alt_state(
    vk: u16,
    lparam: isize,
    mods: u32,
    lmenu_down: bool,
    rmenu_down: bool,
    state: &keytao_core::ImeState,
) -> Option<MatchedAiShortcut> {
    ai_shortcut_binding_with_alt_state_and_layout(vk, lparam, mods, lmenu_down, rmenu_down, true, state)
}

pub fn ai_shortcut_binding_with_alt_state_and_layout(
    vk: u16,
    lparam: isize,
    mods: u32,
    lmenu_down: bool,
    rmenu_down: bool,
    layout_has_altgr: bool,
    state: &keytao_core::ImeState,
) -> Option<MatchedAiShortcut> {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    if (state.ai_bindings.is_empty() && state.ai_shortcuts.is_empty())
        || key_policy::is_system_reserved_modifier(mods)
        || is_shift_vk(vk)
        || is_caps_lock_vk(vk)
        || crate::preserved_keys::is_altgr_chord_for_layout(
            mods,
            lmenu_down,
            rmenu_down,
            layout_has_altgr,
        )
    {
        return None;
    }
    let key = VIRTUAL_KEY(vk);
    let control = mods & RIME_MOD_CONTROL != 0;
    let alt = mods & RIME_MOD_ALT != 0;
    let chord = mods & !RIME_MOD_LOCK;
    if (chord == RIME_MOD_CONTROL && key == VK_SPACE)
        || (chord == (RIME_MOD_CONTROL | RIME_MOD_SHIFT) && key == VK_ESCAPE)
        || (chord == (RIME_MOD_CONTROL | RIME_MOD_ALT) && key == VK_DELETE)
        || (alt && matches!(key, VK_F4 | VK_TAB | VK_ESCAPE | VK_SPACE))
    {
        return None;
    }

    let keysym = if is_letter_vk(key) {
        b'a' as u32 + u32::from(key.0 - VK_A.0)
    } else if is_printable_vk(key) && (control || alt) {
        match translated_printable_keysym(vk, lparam, true) {
            PrintableTranslation::Character(keysym) => keysym,
            PrintableTranslation::DeadKey => return None,
            PrintableTranslation::Unavailable => fallback_printable_keysym(key, mods)?,
        }
    } else {
        vk_to_keysym(vk, lparam, mods)?
    };
    let unshifted = (!is_letter_vk(key) && mods & (RIME_MOD_SHIFT | RIME_MOD_LOCK) != 0)
        .then(|| fallback_printable_keysym(key, 0))
        .flatten();
    for symbol in [Some(keysym), unshifted].into_iter().flatten() {
        if let Some(binding) = state
            .ai_bindings
            .iter()
            .find(|binding| binding.shortcut.matches_ai_key(symbol, mods))
        {
            return Some(MatchedAiShortcut {
                keysym: binding.shortcut.key,
                mods: binding.shortcut.modifiers,
                action: Some(binding.action),
            });
        }
        if let Some(shortcut) = state
            .ai_shortcuts
            .iter()
            .find(|shortcut| shortcut.matches_ai_key(symbol, mods))
        {
            return Some(MatchedAiShortcut {
                keysym: shortcut.key,
                mods: shortcut.modifiers,
                action: None,
            });
        }
    }
    None
}

/// Match an active desktop voice shortcut from the cached `ImeState` snapshot on
/// the TSF key callbacks, filtering out AltGr and system-reserved chords.
pub fn voice_shortcut_key(
    vk: u16,
    lparam: isize,
    mods: u32,
    state: &keytao_core::ImeState,
) -> Option<(u32, u32)> {
    use windows::Win32::UI::Input::KeyboardAndMouse::{GetKeyState, VK_LMENU, VK_RMENU};

    let lmenu_down = unsafe { GetKeyState(VK_LMENU.0 as i32) as u16 & 0x8000 != 0 };
    let rmenu_down = unsafe { GetKeyState(VK_RMENU.0 as i32) as u16 & 0x8000 != 0 };
    voice_shortcut_key_with_alt_state_and_layout(
        vk,
        lparam,
        mods,
        lmenu_down,
        rmenu_down,
        current_layout_has_altgr(),
        state,
    )
}

#[cfg(test)]
pub fn voice_shortcut_key_with_alt_state(
    vk: u16,
    lparam: isize,
    mods: u32,
    lmenu_down: bool,
    rmenu_down: bool,
    state: &keytao_core::ImeState,
) -> Option<(u32, u32)> {
    voice_shortcut_key_with_alt_state_and_layout(
        vk, lparam, mods, lmenu_down, rmenu_down, true, state,
    )
}

pub fn voice_shortcut_key_with_alt_state_and_layout(
    vk: u16,
    lparam: isize,
    mods: u32,
    lmenu_down: bool,
    rmenu_down: bool,
    layout_has_altgr: bool,
    state: &keytao_core::ImeState,
) -> Option<(u32, u32)> {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    let shortcut = state.voice_shortcut?;
    if key_policy::is_system_reserved_modifier(mods)
        || is_shift_vk(vk)
        || is_caps_lock_vk(vk)
        || crate::preserved_keys::is_altgr_chord_for_layout(
            mods,
            lmenu_down,
            rmenu_down,
            layout_has_altgr,
        )
    {
        return None;
    }
    let key = VIRTUAL_KEY(vk);
    let control = mods & RIME_MOD_CONTROL != 0;
    let alt = mods & RIME_MOD_ALT != 0;
    let chord = mods & !RIME_MOD_LOCK;
    if (chord == RIME_MOD_CONTROL && key == VK_SPACE)
        || (chord == (RIME_MOD_CONTROL | RIME_MOD_SHIFT) && key == VK_ESCAPE)
        || (chord == (RIME_MOD_CONTROL | RIME_MOD_ALT) && key == VK_DELETE)
        || (alt && matches!(key, VK_F4 | VK_TAB | VK_ESCAPE | VK_SPACE))
    {
        return None;
    }

    let keysym = if is_letter_vk(key) {
        b'a' as u32 + u32::from(key.0 - VK_A.0)
    } else if is_printable_vk(key) && (control || alt) {
        match translated_printable_keysym(vk, lparam, true) {
            PrintableTranslation::Character(keysym) => keysym,
            PrintableTranslation::DeadKey => return None,
            PrintableTranslation::Unavailable => fallback_printable_keysym(key, mods)?,
        }
    } else {
        vk_to_keysym(vk, lparam, mods)?
    };
    let unshifted = (!is_letter_vk(key) && mods & (RIME_MOD_SHIFT | RIME_MOD_LOCK) != 0)
        .then(|| fallback_printable_keysym(key, 0))
        .flatten();
    for symbol in [Some(keysym), unshifted].into_iter().flatten() {
        if shortcut.matches_ai_key(symbol, mods) {
            return Some((shortcut.key, shortcut.modifiers));
        }
    }
    None
}

/// Only shortcuts declared by the active Rime schema override
/// the ordinary host shortcut rule. Use the cached snapshot on the TSF test path.
pub fn schema_shortcut_key(
    vk: u16,
    lparam: isize,
    mods: u32,
    state: &keytao_core::ImeState,
) -> Option<(u32, u32)> {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    let key = VIRTUAL_KEY(vk);
    let unmodified_non_function = mods & !RIME_MOD_LOCK == 0 && !(VK_F1.0..=VK_F24.0).contains(&vk);
    if state.schema_shortcuts.is_empty()
        || key_policy::is_system_reserved_modifier(mods)
        || is_shift_vk(vk)
        || is_caps_lock_vk(vk)
        || (unmodified_non_function && !state.schema_shortcuts.iter().any(|shortcut| {
            shortcut.is_switcher()
                && (shortcut.modifiers == 0 || shortcut.modifiers == mods)
                && !(0xffbe..=0xffd5).contains(&shortcut.key)
        }))
    {
        return None;
    }
    let control = mods & RIME_MOD_CONTROL != 0;
    let alt = mods & RIME_MOD_ALT != 0;
    let chord = mods & !RIME_MOD_LOCK;
    if (chord == RIME_MOD_CONTROL && key == VK_SPACE)
        || (chord == (RIME_MOD_CONTROL | RIME_MOD_SHIFT) && key == VK_ESCAPE)
        || (alt && matches!(key, VK_F4 | VK_TAB | VK_ESCAPE | VK_SPACE))
        || (control && alt && (key == VK_DELETE || unsafe {
            GetKeyState(VK_RMENU.0 as i32) as u16 & 0x8000 != 0
        }))
    {
        return None;
    }

    let keysym = if is_printable_vk(key) && (control || alt) {
        match translated_printable_keysym(vk, lparam, true) {
            PrintableTranslation::Character(keysym) => keysym,
            PrintableTranslation::DeadKey => return None,
            PrintableTranslation::Unavailable => fallback_printable_keysym(key, mods)?,
        }
    } else {
        vk_to_keysym(vk, lparam, mods)?
    };
    let unshifted = (mods & (RIME_MOD_SHIFT | RIME_MOD_LOCK) != 0)
        .then(|| {
            if is_letter_vk(key) {
                vk_to_keysym(vk, lparam, mods & !(RIME_MOD_SHIFT | RIME_MOD_LOCK))
            } else {
                fallback_printable_keysym(key, 0)
            }
        })
        .flatten();
    for symbol in [Some(keysym), unshifted].into_iter().flatten() {
        if let Some(shortcut) = state.schema_shortcuts.iter().find(|shortcut| {
            shortcut.key == symbol
                && (shortcut.modifiers == mods || shortcut.modifiers == chord)
                && (!unmodified_non_function || shortcut.is_switcher())
                && shortcut.applies(state)
        }) {
            return Some((shortcut.key, shortcut.modifiers));
        }
    }
    None
}

/// Returns true for keys the IME may handle, i.e. the keys `OnTestKeyDown`
/// claims so that TSF calls `OnKeyDown` for them.
///
/// TSF never calls `OnKeyDown` for a key the test callback declined, so this is
/// deliberately an over-approximation for ordinary printable input. Application
/// shortcuts are declined in both callbacks before any engine processing;
/// they cannot depend on a schema declining them later.
pub fn should_eat_key(vk: u16, has_composition: bool, mods: u32) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    if is_application_shortcut(vk, mods, has_composition) {
        return false;
    }

    if is_shift_vk(vk) {
        return false;
    }

    let key = VIRTUAL_KEY(vk);
    if key == VK_CAPITAL {
        return true;
    }
    if key == VK_PACKET {
        return packet_keysym()
            .map(|sym| has_composition || is_touch_keyboard_page_key(sym))
            .unwrap_or(false);
    }

    if has_composition {
        return is_nonstarter_vk(vk) || produces_text_vk(key);
    }

    // Without a composition the navigation and editing keys belong to the
    // application; everything printable — letters, digits and OEM punctuation —
    // is offered to librime so that the punctuator can emit full-width forms.
    !is_nonstarter_vk(vk) && produces_text_vk(key)
}

/// Whether librime's `ascii_composer` rejects this key in `ascii_mode` with no
/// composition, so `OnTestKeyDown` must not claim it. IMM32/CUAS hosts (Flutter)
/// turn a claimed key into `VK_PROCESSKEY` and never produce the character when
/// `OnKeyDown` later declines it.
pub fn ascii_mode_rejects_key(vk: u16, mods: u32) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::VK_SPACE;

    if is_caps_lock_vk(vk) || mods & (RIME_MOD_CONTROL | RIME_MOD_ALT | RIME_MOD_SUPER) != 0 {
        return false;
    }
    !(mods & RIME_MOD_SHIFT != 0 && vk == VK_SPACE.0)
}

fn packet_keysym() -> Option<u32> {
    use windows::Win32::UI::Input::KeyboardAndMouse::{GetKeyboardState, ToUnicode, VK_PACKET};

    let mut state = [0u8; 256];
    unsafe {
        GetKeyboardState(&mut state).ok()?;
        let mut buf = [0u16; 2];
        if ToUnicode(VK_PACKET.0 as u32, 0, Some(&state), &mut buf, 0) != 1 {
            return None;
        }
        let raw = buf[0] as u32;
        Some(match raw {
            TOUCH_KEYBOARD_NEXT_PAGE => XK_PAGE_DOWN,
            TOUCH_KEYBOARD_PREVIOUS_PAGE => XK_PAGE_UP,
            _ => char::from_u32(raw).and_then(keysym_for_char)?,
        })
    }
}

fn is_touch_keyboard_page_key(sym: u32) -> bool {
    matches!(sym, XK_PAGE_UP | XK_PAGE_DOWN)
}

fn is_letter_vk(vk: windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::{VK_A, VK_Z};

    (VK_A.0..=VK_Z.0).contains(&vk.0)
}

/// Every key `vk_to_keysym` turns into a printable character.
fn produces_text_vk(vk: windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY) -> bool {
    is_letter_vk(vk) || is_printable_vk(vk) || is_numpad_text_vk(vk)
}

fn is_numpad_text_vk(vk: windows::Win32::UI::Input::KeyboardAndMouse::VIRTUAL_KEY) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    (VK_NUMPAD0.0..=VK_NUMPAD9.0).contains(&vk.0)
        || matches!(
            vk,
            VK_MULTIPLY | VK_ADD | VK_SUBTRACT | VK_DECIMAL | VK_DIVIDE
        )
}

fn is_nonstarter_vk(vk: u16) -> bool {
    use windows::Win32::UI::Input::KeyboardAndMouse::*;

    matches!(
        VIRTUAL_KEY(vk),
        VK_SPACE
            | VK_BACK
            | VK_TAB
            | VK_DELETE
            | VK_ESCAPE
            | VK_RETURN
            | VK_LEFT
            | VK_RIGHT
            | VK_UP
            | VK_DOWN
            | VK_HOME
            | VK_END
            | VK_PRIOR
            | VK_NEXT
            | VK_DECIMAL
    )
}

#[cfg(test)]
mod tests {
    use keytao_core::{
        key_policy, Candidate, ImeState, RIME_MOD_ALT, RIME_MOD_CONTROL, RIME_MOD_LOCK,
        RIME_MOD_SHIFT, RIME_MOD_SUPER,
    };
    use windows::Win32::UI::Input::KeyboardAndMouse::{
        VK_1, VK_A, VK_BACK, VK_CAPITAL, VK_F4, VK_OEM_1, VK_OEM_COMMA, VK_RETURN, VK_SHIFT,
        VK_SPACE,
    };

    use super::{
        ascii_mode_rejects_key, chord_keysym_for_vk, fallback_printable_keysym,
        is_application_shortcut, letters_are_uppercase, rime_mod_mask_for_vk,
        modifier_tap_keysym, should_bypass_empty_composition, should_eat_key, vk_to_keysym,
    };

    fn composing_state() -> ImeState {
        let mut state = ImeState::empty();
        state.preedit = "ni".into();
        state.candidates.push(Candidate {
            text: "你".into(),
            comment: None,
            ..Candidate::default()
        });
        state
    }

    #[test]
    fn fallback_printable_mapping_respects_shift() {
        assert_eq!(fallback_printable_keysym(VK_1, 0), Some('1' as u32));
        assert_eq!(
            fallback_printable_keysym(VK_1, RIME_MOD_SHIFT),
            Some('!' as u32)
        );
        assert_eq!(
            fallback_printable_keysym(VK_OEM_1, RIME_MOD_SHIFT),
            Some(':' as u32)
        );
    }

    #[test]
    fn unicode_keysym_uses_x11_unicode_encoding() {
        assert_eq!(key_policy::keysym_for_char('a'), Some(0x61));
        assert_eq!(
            key_policy::keysym_for_char('键'),
            Some(0x0100_0000 | '键' as u32)
        );
        assert_eq!(key_policy::keysym_for_char('（'), Some(0x0100_ff08));
        assert_eq!(key_policy::keysym_for_char('\n'), None);
    }

    #[test]
    fn caps_lock_and_shift_cancel_out_for_letters() {
        assert!(!letters_are_uppercase(0));
        assert!(letters_are_uppercase(RIME_MOD_SHIFT));
        assert!(letters_are_uppercase(RIME_MOD_LOCK));
        assert!(!letters_are_uppercase(RIME_MOD_LOCK | RIME_MOD_SHIFT));

        assert_eq!(vk_to_keysym(VK_A.0, 0, RIME_MOD_LOCK), Some('A' as u32));
        assert_eq!(
            vk_to_keysym(VK_A.0, 0, RIME_MOD_LOCK | RIME_MOD_SHIFT),
            Some('a' as u32)
        );
    }

    #[test]
    fn caps_lock_reaches_rime_in_both_modes_with_the_pre_toggle_mask() {
        for mods in [
            0,
            RIME_MOD_LOCK,
            RIME_MOD_SHIFT,
            RIME_MOD_SHIFT | RIME_MOD_LOCK,
        ] {
            assert_eq!(vk_to_keysym(VK_CAPITAL.0, 0, mods), Some(0xffe5));
            assert!(should_eat_key(VK_CAPITAL.0, false, mods));
            assert!(should_eat_key(VK_CAPITAL.0, true, mods));
            assert!(!ascii_mode_rejects_key(VK_CAPITAL.0, mods));
            assert_eq!(
                rime_mod_mask_for_vk(VK_CAPITAL.0, mods),
                mods ^ RIME_MOD_LOCK
            );
            assert_eq!(rime_mod_mask_for_vk(VK_A.0, mods), mods);
        }
    }

    #[test]
    fn punctuation_reaches_rime_without_a_composition() {
        // Chinese punctuation only works if the punctuator sees the key, so the
        // test callback has to claim it (cross-3 / windows-2).
        assert!(should_eat_key(VK_OEM_COMMA.0, false, 0));
        assert!(should_eat_key(VK_1.0, false, 0));
        assert!(should_eat_key(VK_A.0, false, 0));
    }

    #[test]
    fn chord_releases_require_the_active_chord_schema_and_preserve_shortcut_presses() {
        let mut state = ImeState::empty();
        assert_eq!(chord_keysym_for_vk(VK_A.0, 0, 0, &state), None);
        state.chord_composer = true;
        assert_eq!(chord_keysym_for_vk(VK_A.0, 0, 0, &state), Some('a' as u32));
        assert_eq!(
            chord_keysym_for_vk(VK_SPACE.0, 0, 0, &state),
            Some(' ' as u32)
        );
        assert_eq!(chord_keysym_for_vk(VK_BACK.0, 0, 0, &state), None);
        assert_eq!(chord_keysym_for_vk(VK_SHIFT.0, 0, 0, &state), None);
        for mods in [RIME_MOD_CONTROL, RIME_MOD_ALT, RIME_MOD_SUPER] {
            assert_eq!(
                chord_keysym_for_vk(VK_A.0, 0, mods, &state),
                Some('a' as u32)
            );
            assert!(is_application_shortcut(VK_A.0, mods, false));
            assert!(!should_eat_key(VK_A.0, false, mods));
            assert!(!should_eat_key(VK_A.0, true, mods));
        }
        state.ascii_mode = true;
        assert_eq!(chord_keysym_for_vk(VK_A.0, 0, 0, &state), None);
    }

    #[test]
    fn modified_chord_releases_keep_the_layout_character() {
        use windows::Win32::UI::Input::KeyboardAndMouse::*;

        // SetKeyboardState affects only this dedicated thread, which exits here.
        std::thread::spawn(|| {
            let mut state = ImeState::empty();
            state.chord_composer = true;
            for key in [VK_1, VK_OEM_COMMA] {
                unsafe { SetKeyboardState(&[0; 256]).unwrap() };
                let expected = chord_keysym_for_vk(key.0, 0, 0, &state);
                for (mods, modifier_keys) in [
                    (RIME_MOD_CONTROL, [VK_CONTROL, VK_LCONTROL]),
                    (RIME_MOD_ALT, [VK_MENU, VK_LMENU]),
                    (RIME_MOD_SUPER, [VK_LWIN, VK_LWIN]),
                    (RIME_MOD_CONTROL | RIME_MOD_ALT, [VK_CONTROL, VK_MENU]),
                ] {
                    let mut keyboard = [0; 256];
                    for modifier in modifier_keys {
                        keyboard[modifier.0 as usize] = 0x80;
                    }
                    unsafe { SetKeyboardState(&keyboard).unwrap() };
                    assert_eq!(chord_keysym_for_vk(key.0, 0, mods, &state), expected);
                }
            }
        })
        .join()
        .unwrap();
    }

    #[test]
    fn ascii_mode_leaves_plain_keys_to_the_host() {
        for vk in [VK_A, VK_1, VK_OEM_COMMA, VK_SPACE] {
            assert!(ascii_mode_rejects_key(vk.0, 0));
            assert!(ascii_mode_rejects_key(vk.0, RIME_MOD_LOCK));
        }
        assert!(ascii_mode_rejects_key(VK_A.0, RIME_MOD_SHIFT));
        assert!(!ascii_mode_rejects_key(VK_SPACE.0, RIME_MOD_SHIFT));
        for modifier in [RIME_MOD_CONTROL, RIME_MOD_ALT, RIME_MOD_SUPER] {
            assert!(!ascii_mode_rejects_key(VK_A.0, modifier));
        }
    }

    #[test]
    fn editing_keys_are_left_to_the_application_without_a_composition() {
        use windows::Win32::UI::Input::KeyboardAndMouse::{VK_DOWN, VK_ESCAPE, VK_UP};
        let empty = ImeState::empty();
        for vk in [VK_BACK, VK_RETURN, VK_SPACE] {
            assert!(!should_eat_key(vk.0, false, 0));
            assert!(should_bypass_empty_composition(vk.0, 0, &empty));
        }
        // With a composition (including the candidate-only F4 switcher menu,
        // even when ascii_mode is true) navigation and Return belong to the IME.
        let composing = composing_state();
        let mut switcher = ImeState::empty();
        switcher.ascii_mode = true;
        switcher.schema_id = keytao_core::switcher_model::SCHEMA_ID.to_owned();
        switcher.candidates.push(keytao_core::Candidate {
            text: "键道6".to_owned(),
            comment: None,
            ..keytao_core::Candidate::default()
        });
        for state in [&composing, &switcher] {
            for vk in [VK_BACK, VK_RETURN, VK_SPACE, VK_UP, VK_DOWN, VK_ESCAPE, VK_1] {
                assert!(should_eat_key(vk.0, true, 0));
                assert!(!should_bypass_empty_composition(vk.0, 0, state));
            }
        }
    }

    #[test]
    fn application_chords_bypass_rime_even_during_composition() {
        use windows::Win32::UI::Input::KeyboardAndMouse::*;
        for vk in [
            VK_A, VK_C, VK_V, VK_X, VK_Z, VK_Y, VK_F, VK_S, VK_O, VK_INSERT, VK_DELETE, VK_BACK,
            VK_RETURN, VK_TAB, VK_LEFT, VK_SPACE, VK_F4,
        ] {
            for mods in [
                RIME_MOD_CONTROL,
                RIME_MOD_CONTROL | RIME_MOD_SHIFT,
                RIME_MOD_CONTROL | RIME_MOD_LOCK,
                RIME_MOD_CONTROL | RIME_MOD_ALT,
            ] {
                assert!(is_application_shortcut(vk.0, mods, false));
                assert!(!should_eat_key(vk.0, false, mods));
                // Ctrl+Delete alone is Rime's delete-candidate chord.
                let delete_candidate =
                    vk == VK_DELETE && mods & !RIME_MOD_LOCK == RIME_MOD_CONTROL;
                assert_eq!(is_application_shortcut(vk.0, mods, true), !delete_candidate);
                assert_eq!(should_eat_key(vk.0, true, mods), delete_candidate);
            }
        }
        assert!(!should_eat_key(VK_A.0, true, RIME_MOD_ALT));
        for vk in [VK_F4, VK_INSERT, VK_DELETE] {
            assert!(is_application_shortcut(vk.0, RIME_MOD_SHIFT, true));
            assert!(!should_eat_key(vk.0, true, RIME_MOD_SHIFT));
        }
    }

    #[test]
    fn delete_candidate_chord_reaches_rime_only_while_composing() {
        use windows::Win32::UI::Input::KeyboardAndMouse::*;
        for mods in [RIME_MOD_CONTROL, RIME_MOD_CONTROL | RIME_MOD_LOCK] {
            assert!(!is_application_shortcut(VK_DELETE.0, mods, true));
            assert!(should_eat_key(VK_DELETE.0, true, mods));
            assert!(is_application_shortcut(VK_DELETE.0, mods, false));
            assert!(!should_eat_key(VK_DELETE.0, false, mods));
        }
        assert!(is_application_shortcut(VK_V.0, RIME_MOD_CONTROL, true));
        assert!(!should_eat_key(VK_V.0, true, RIME_MOD_CONTROL));
        for mods in [RIME_MOD_CONTROL | RIME_MOD_SHIFT, RIME_MOD_CONTROL | RIME_MOD_ALT] {
            assert!(is_application_shortcut(VK_DELETE.0, mods, true));
        }
    }

    #[test]
    fn ime_menu_and_option_hotkeys_follow_active_schema_shortcuts() {
        use windows::Win32::UI::Input::KeyboardAndMouse::*;
        // Without a declared switcher shortcut, F4 and Ctrl+` pass through to host apps.
        for composing in [false, true] {
            assert!(!should_eat_key(VK_F4.0, composing, 0));
            for mods in [RIME_MOD_CONTROL, RIME_MOD_CONTROL | RIME_MOD_SHIFT] {
                assert!(!should_eat_key(VK_OEM_3.0, composing, mods));
            }
            for vk in VK_1.0..=VK_5.0 {
                assert!(should_eat_key(
                    vk,
                    composing,
                    RIME_MOD_CONTROL | RIME_MOD_SHIFT
                ));
            }
        }
        assert!(!should_eat_key(
            VK_OEM_3.0,
            true,
            RIME_MOD_CONTROL | RIME_MOD_ALT
        ));

        // Active switcher hotkeys are claimed via `schema_shortcut_key` in both Chinese and ASCII modes.
        let mut default_state = ImeState::empty();
        default_state.schema_shortcuts = keytao_core::switcher_model::default_hotkeys();
        for ascii_mode in [false, true] {
            default_state.ascii_mode = ascii_mode;
            assert_eq!(
                super::schema_shortcut_key(VK_F4.0, 0, 0, &default_state),
                Some((key_policy::XK_F4, 0))
            );
            assert_eq!(
                super::schema_shortcut_key(VK_OEM_3.0, 0, RIME_MOD_CONTROL, &default_state),
                Some((0x60, RIME_MOD_CONTROL))
            );
            // Alt+F4 is always reserved by the system.
            assert_eq!(
                super::schema_shortcut_key(VK_F4.0, 0, RIME_MOD_ALT, &default_state),
                None
            );
        }

        // Removing F4 (e.g. `switcher/hotkeys: [Control+grave]`) lets F4 pass through.
        let mut ctrl_grave_only = ImeState::empty();
        keytao_core::switcher_model::SwitcherHotkey::parse("Control+grave")
            .unwrap()
            .apply_to_state(&mut ctrl_grave_only);
        assert_eq!(super::schema_shortcut_key(VK_F4.0, 0, 0, &ctrl_grave_only), None);
        assert_eq!(
            super::schema_shortcut_key(VK_OEM_3.0, 0, RIME_MOD_CONTROL, &ctrl_grave_only),
            Some((0x60, RIME_MOD_CONTROL))
        );
    }

    #[test]
    fn modifier_taps_distinguish_extended_ctrl_and_alt_from_left_keys() {
        use windows::Win32::UI::Input::KeyboardAndMouse::{VK_CONTROL, VK_MENU};

        assert_eq!(modifier_tap_keysym(VK_SHIFT.0, 0x36 << 16), Some(0xffe2));
        assert_eq!(modifier_tap_keysym(VK_CONTROL.0, 0), Some(0xffe3));
        assert_eq!(modifier_tap_keysym(VK_CONTROL.0, 1 << 24), Some(0xffe4));
        assert_eq!(modifier_tap_keysym(VK_MENU.0, 0), Some(0xffe9));
        assert_eq!(modifier_tap_keysym(VK_MENU.0, 1 << 24), Some(0xffea));
        assert_eq!(modifier_tap_keysym(VK_A.0, 0), None);
    }

    #[test]
    fn shell_and_window_chords_are_never_claimed() {
        assert!(!should_eat_key(VK_A.0, true, RIME_MOD_SUPER));
        assert!(!should_eat_key(VK_F4.0, false, RIME_MOD_ALT));
        assert!(!should_eat_key(VK_F4.0, false, 0));
        assert!(!should_eat_key(VK_SHIFT.0, true, 0));
        assert!(key_policy::is_system_reserved_modifier(RIME_MOD_SUPER));
    }

    #[test]
    fn numpad_decimal_bypasses_empty_composition_and_uses_kp_decimal_keysym() {
        use windows::Win32::UI::Input::KeyboardAndMouse::VK_DECIMAL;

        let empty = ImeState::empty();
        let composing = composing_state();
        assert_eq!(vk_to_keysym(VK_DECIMAL.0, 0, 0), Some(key_policy::XK_KP_DECIMAL));
        assert!(!should_eat_key(VK_DECIMAL.0, false, 0));
        assert!(should_bypass_empty_composition(VK_DECIMAL.0, 0, &empty));
        assert!(should_eat_key(VK_DECIMAL.0, true, 0));
        assert!(!should_bypass_empty_composition(VK_DECIMAL.0, 0, &composing));
    }

    #[test]
    fn ai_shortcuts_reject_altgr_and_match_left_alt_with_capslock() {
        use keytao_core::ai_shortcuts::{AiShortcutPlatform, AiShortcuts};
        use windows::Win32::UI::Input::KeyboardAndMouse::{VK_B, VK_P, VK_T};

        let mut state = ImeState::empty();
        AiShortcuts::for_platform(AiShortcutPlatform::Windows).apply_to_state(&mut state, &[]);
        let ctrl_alt = RIME_MOD_CONTROL | RIME_MOD_ALT;

        // AltGr (Ctrl + Right Alt) must pass through on layouts with AltGr,
        // while layouts without AltGr (US, zh-CN) accept Right Alt like Left Alt.
        assert!(super::is_altgr_chord(ctrl_alt, false, true));
        assert!(!super::is_altgr_chord(ctrl_alt, true, false));
        for (vk, letter) in [(VK_A, b'a'), (VK_T, b't'), (VK_P, b'p')] {
            assert_eq!(
                super::ai_shortcut_key_with_alt_state(vk.0, 0, ctrl_alt, false, true, &state),
                None
            );
            assert_eq!(
                super::ai_shortcut_key_with_alt_state(vk.0, 0, ctrl_alt, true, true, &state),
                None
            );
            assert_eq!(
                super::ai_shortcut_binding_with_alt_state_and_layout(
                    vk.0, 0, ctrl_alt, false, true, false, &state
                )
                .map(|hit| (hit.keysym, hit.mods)),
                Some((u32::from(letter), ctrl_alt))
            );
        }
        assert_eq!(
            super::ai_shortcut_binding_with_alt_state_and_layout(
                VK_B.0, 0, ctrl_alt, false, true, false, &state
            ),
            None
        );

        // Left Ctrl + Left Alt matches the three defaults even with CapsLock on.
        for (vk, letter) in [(VK_A, b'a'), (VK_T, b't'), (VK_P, b'p')] {
            assert_eq!(
                super::ai_shortcut_key_with_alt_state(
                    vk.0,
                    0,
                    ctrl_alt | RIME_MOD_LOCK,
                    true,
                    false,
                    &state
                ),
                Some((u32::from(letter), ctrl_alt))
            );
        }
        // Unbound letter and extra Shift do not match.
        assert_eq!(
            super::ai_shortcut_key_with_alt_state(VK_B.0, 0, ctrl_alt, true, false, &state),
            None
        );
        assert_eq!(
            super::ai_shortcut_key_with_alt_state(
                VK_A.0,
                0,
                ctrl_alt | RIME_MOD_SHIFT,
                true,
                false,
                &state
            ),
            None
        );
    }

    #[test]
    fn voice_shortcut_rejects_altgr_and_matches_default_ctrl_alt_r() {
        use keytao_core::ai_shortcuts::{AiShortcutPlatform, AiShortcuts};
        use windows::Win32::UI::Input::KeyboardAndMouse::{VK_B, VK_R};

        let mut state = ImeState::empty();
        AiShortcuts::for_platform(AiShortcutPlatform::Windows).apply_to_state(&mut state, &[]);
        let ctrl_alt = RIME_MOD_CONTROL | RIME_MOD_ALT;

        // Layout WITH AltGr rejects Right Alt; layout WITHOUT AltGr accepts it.
        assert_eq!(
            super::voice_shortcut_key_with_alt_state(VK_R.0, 0, ctrl_alt, false, true, &state),
            None
        );
        assert_eq!(
            super::voice_shortcut_key_with_alt_state_and_layout(
                VK_R.0, 0, ctrl_alt, false, true, false, &state
            ),
            Some((u32::from(b'r'), ctrl_alt))
        );
        assert_eq!(
            super::voice_shortcut_key_with_alt_state_and_layout(
                VK_B.0, 0, ctrl_alt, false, true, false, &state
            ),
            None
        );
        assert_eq!(
            super::voice_shortcut_key_with_alt_state(
                VK_R.0,
                0,
                ctrl_alt | RIME_MOD_LOCK,
                true,
                false,
                &state
            ),
            Some((u32::from(b'r'), ctrl_alt))
        );
        assert_eq!(
            super::voice_shortcut_key_with_alt_state(VK_B.0, 0, ctrl_alt, true, false, &state),
            None
        );
    }
}
