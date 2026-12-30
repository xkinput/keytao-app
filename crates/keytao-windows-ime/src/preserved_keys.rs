//! Pure TSF `PreserveKey` slot planner, AltGr layout probe decision, and
//! repeat-suppression guard. Compiled on Windows and tested directly on macOS.

#![allow(dead_code)]

pub const MAX_PRESERVED_SLOTS: usize = 32;

// Win32 `TF_MOD_*` constants (`msctf.h`).
pub const TF_MOD_CONTROL: u32 = 0x0002;
pub const TF_MOD_SHIFT: u32 = 0x0004;
pub const TF_MOD_RALT: u32 = 0x0008;
pub const TF_MOD_LALT: u32 = 0x0040;

// Rime X11 modifier masks matching `keytao_core::RIME_MOD_*`.
pub const MOD_SHIFT: u32 = 1 << 0;
pub const MOD_LOCK: u32 = 1 << 1;
pub const MOD_CONTROL: u32 = 1 << 2;
pub const MOD_ALT: u32 = 1 << 3;
pub const MOD_SUPER: u32 = 1 << 26;

// Win32 virtual keys used by the pure planner and repeat guard.
const VK_BACK: u32 = 0x08;
const VK_TAB: u32 = 0x09;
const VK_RETURN: u32 = 0x0D;
const VK_CONTROL: u16 = 0x11;
const VK_MENU: u16 = 0x12;
const VK_ESCAPE: u32 = 0x1B;
const VK_SPACE: u32 = 0x20;
const VK_PRIOR: u32 = 0x21;
const VK_NEXT: u32 = 0x22;
const VK_END: u32 = 0x23;
const VK_HOME: u32 = 0x24;
const VK_LEFT: u32 = 0x25;
const VK_UP: u32 = 0x26;
const VK_RIGHT: u32 = 0x27;
const VK_DOWN: u32 = 0x28;
const VK_INSERT: u32 = 0x2D;
const VK_DELETE: u32 = 0x2E;
const VK_F1: u32 = 0x70;
const VK_F4: u32 = 0x73;
const VK_LCONTROL: u16 = 0xA2;
const VK_RCONTROL: u16 = 0xA3;
const VK_LMENU: u16 = 0xA4;
const VK_RMENU: u16 = 0xA5;

/// Base GUID `{7D4E5F60-1A2B-4C3D-9E8F-0A1B2C3D4E00}`; `data4[7]` encodes slot `0..32`.
const SLOT_GUID_D1: u32 = 0x7D4E_5F60;
const SLOT_GUID_D2: u16 = 0x1A2B;
const SLOT_GUID_D3: u16 = 0x4C3D;
const SLOT_GUID_D4_PREFIX: [u8; 7] = [0x9E, 0x8F, 0x0A, 0x1B, 0x2C, 0x3D, 0x4E];

/// Virtual keys probed with Ctrl+Alt to decide whether a keyboard layout has AltGr.
pub const ALTGR_PROBE_VKS: &[u16] = &[
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, // 0..=9
    0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x4A, // A..=J
    0x4B, 0x4C, 0x4D, 0x4E, 0x4F, 0x50, 0x51, 0x52, 0x53, 0x54, // K..=T
    0x55, 0x56, 0x57, 0x58, 0x59, 0x5A, // U..=Z
    0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0, // OEM_1..OEM_3
    0xDB, 0xDC, 0xDD, 0xDE, 0xDF, 0xE2, // OEM_4..OEM_8, OEM_102
];

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum PreservedAiAction {
    Assistant,
    LiveTranslate,
    LivePolish,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum PreservedShortcutKind {
    Schema {
        keysym: u32,
        rime_mods: u32,
    },
    Ai {
        action: Option<PreservedAiAction>,
        keysym: u32,
        rime_mods: u32,
    },
    Voice {
        keysym: u32,
        rime_mods: u32,
    },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ShortcutCandidate {
    pub keysym: u32,
    pub modifiers: u32,
    pub kind: PreservedShortcutKind,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct PreservedKeySpec {
    pub vk: u32,
    pub tf_mods: u32,
    pub kind: PreservedShortcutKind,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PreservedSlotEntry {
    pub slot: usize,
    pub spec: PreservedKeySpec,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PreserveSyncPlan {
    pub to_unpreserve: Vec<PreservedSlotEntry>,
    pub to_preserve: Vec<PreservedSlotEntry>,
}

/// True when a `ToUnicodeEx` probe with Ctrl+Alt produced a dead key or a
/// printable (non-control) UTF-16 code unit, meaning the layout uses AltGr.
pub fn is_altgr_output(count: i32, utf16_units: &[u16]) -> bool {
    if count < 0 {
        return true;
    }
    let len = (count as usize).min(utf16_units.len());
    utf16_units[..len]
        .iter()
        .any(|&unit| unit >= 0x20 && unit != 0x7F)
}

/// Decide whether the active keyboard layout has AltGr by probing keys with Ctrl+Alt.
pub fn layout_has_altgr_with_probe<F: FnMut(u16) -> bool>(mut produces_altgr_char: F) -> bool {
    ALTGR_PROBE_VKS.iter().copied().any(|vk| produces_altgr_char(vk))
}

/// On layouts with AltGr, Ctrl+RightAlt (or Ctrl+Alt without Left Alt) is AltGr.
/// On layouts without AltGr (e.g. US, zh-CN), Ctrl+RightAlt counts as Ctrl+Alt.
pub fn is_altgr_chord_for_layout(
    mods: u32,
    lmenu_down: bool,
    rmenu_down: bool,
    layout_has_altgr: bool,
) -> bool {
    layout_has_altgr
        && mods & (MOD_CONTROL | MOD_ALT) == (MOD_CONTROL | MOD_ALT)
        && (rmenu_down || !lmenu_down)
}

/// Small per-HKL cache for the AltGr probe result.
#[derive(Default, Debug)]
pub struct HklAltGrCache {
    entries: Vec<(isize, bool)>,
}

impl HklAltGrCache {
    const MAX_ENTRIES: usize = 32;

    pub fn get_or_probe<F: FnOnce() -> bool>(&mut self, hkl: isize, probe: F) -> bool {
        if let Some(&(_, has_altgr)) = self.entries.iter().find(|&&(k, _)| k == hkl) {
            return has_altgr;
        }
        let has_altgr = probe();
        if self.entries.len() >= Self::MAX_ENTRIES {
            self.entries.remove(0);
        }
        self.entries.push((hkl, has_altgr));
        has_altgr
    }
}

pub fn slot_guid_parts(slot: usize) -> Option<(u32, u16, u16, [u8; 8])> {
    if slot >= MAX_PRESERVED_SLOTS {
        return None;
    }
    let mut d4 = [0u8; 8];
    d4[..7].copy_from_slice(&SLOT_GUID_D4_PREFIX);
    d4[7] = slot as u8;
    Some((SLOT_GUID_D1, SLOT_GUID_D2, SLOT_GUID_D3, d4))
}

pub fn slot_from_guid_parts(d1: u32, d2: u16, d3: u16, d4: [u8; 8]) -> Option<usize> {
    if d1 != SLOT_GUID_D1 || d2 != SLOT_GUID_D2 || d3 != SLOT_GUID_D3 || d4[..7] != SLOT_GUID_D4_PREFIX {
        return None;
    }
    let slot = d4[7] as usize;
    (slot < MAX_PRESERVED_SLOTS).then_some(slot)
}

pub fn keysym_to_vk(keysym: u32) -> Option<u32> {
    keysym_to_vk_with_layout(keysym, |_| None)
}

pub fn keysym_to_vk_with_layout<F: Fn(char) -> Option<u32>>(
    keysym: u32,
    lookup_char_vk: F,
) -> Option<u32> {
    match keysym {
        0x0061..=0x007A => Some(keysym - 0x0061 + 0x41), // a..=z -> VK_A..=VK_Z
        0x0041..=0x005A => Some(keysym),                 // A..=Z -> VK_A..=VK_Z
        0x0030..=0x0039 => Some(keysym),                 // 0..=9 -> VK_0..=VK_9
        0x0020 => Some(VK_SPACE),
        0xFF08 => Some(VK_BACK),
        0xFF09 => Some(VK_TAB),
        0xFF0D => Some(VK_RETURN),
        0xFF1B => Some(VK_ESCAPE),
        0xFFFF => Some(VK_DELETE),
        0xFF63 => Some(VK_INSERT),
        0xFF50 => Some(VK_HOME),
        0xFF51 => Some(VK_LEFT),
        0xFF52 => Some(VK_UP),
        0xFF53 => Some(VK_RIGHT),
        0xFF54 => Some(VK_DOWN),
        0xFF55 => Some(VK_PRIOR),
        0xFF56 => Some(VK_NEXT),
        0xFF57 => Some(VK_END),
        0xFFBE..=0xFFD5 => Some(VK_F1 + (keysym - 0xFFBE)), // F1..=F24
        0x0021..=0x007E => {
            if let Some(ch) = char::from_u32(keysym) {
                if let Some(vk) = lookup_char_vk(ch) {
                    return Some(vk);
                }
            }
            match keysym as u8 {
                b'-' | b'_' => Some(0xBD),  // VK_OEM_MINUS
                b'=' | b'+' => Some(0xBB),  // VK_OEM_PLUS
                b',' | b'<' => Some(0xBC),  // VK_OEM_COMMA
                b'.' | b'>' => Some(0xBE),  // VK_OEM_PERIOD
                b';' | b':' => Some(0xBA),  // VK_OEM_1
                b'/' | b'?' => Some(0xBF),  // VK_OEM_2
                b'`' | b'~' => Some(0xC0),  // VK_OEM_3
                b'[' | b'{' => Some(0xDB),  // VK_OEM_4
                b'\\' | b'|' => Some(0xDC), // VK_OEM_5
                b']' | b'}' => Some(0xDD),  // VK_OEM_6
                b'\'' | b'"' => Some(0xDE), // VK_OEM_7
                _ => None,
            }
        }
        _ => None,
    }
}

fn is_reserved_alt_chord(vk: u32, mods: u32, is_schema: bool) -> bool {
    if mods & MOD_SUPER != 0 {
        return true;
    }
    let chord = mods & !MOD_LOCK;
    if matches!(vk, VK_F4 | VK_TAB | VK_ESCAPE) {
        return true;
    }
    if chord == (MOD_CONTROL | MOD_ALT) && vk == VK_DELETE {
        return true;
    }
    if vk == VK_SPACE {
        // Bare Alt+Space opens the window system menu. AI/voice never bind Space with Alt,
        // while schema/mode shortcuts such as Ctrl+Alt+Space are allowed.
        return !is_schema || chord == MOD_ALT;
    }
    false
}

pub fn build_preserved_specs(
    candidates: &[ShortcutCandidate],
    layout_has_altgr: bool,
) -> Vec<PreservedKeySpec> {
    build_preserved_specs_with_layout(candidates, layout_has_altgr, |_| None)
}

pub fn build_preserved_specs_with_layout<F: Fn(char) -> Option<u32>>(
    candidates: &[ShortcutCandidate],
    layout_has_altgr: bool,
    lookup_char_vk: F,
) -> Vec<PreservedKeySpec> {
    let mut specs: Vec<PreservedKeySpec> = Vec::new();
    for candidate in candidates {
        if candidate.modifiers & MOD_ALT == 0 || candidate.modifiers & MOD_SUPER != 0 {
            continue;
        }
        let Some(vk) = keysym_to_vk_with_layout(candidate.keysym, &lookup_char_vk) else {
            continue;
        };
        let is_schema = matches!(candidate.kind, PreservedShortcutKind::Schema { .. });
        if is_reserved_alt_chord(vk, candidate.modifiers, is_schema) {
            continue;
        }
        let mut base_tf = 0u32;
        if candidate.modifiers & MOD_CONTROL != 0 {
            base_tf |= TF_MOD_CONTROL;
        }
        if candidate.modifiers & MOD_SHIFT != 0 {
            base_tf |= TF_MOD_SHIFT;
        }

        let alt_variants: &[u32] = if layout_has_altgr {
            &[TF_MOD_LALT]
        } else {
            &[TF_MOD_LALT, TF_MOD_RALT]
        };
        for &alt_flag in alt_variants {
            let tf_mods = base_tf | alt_flag;
            if specs.iter().any(|s| s.vk == vk && s.tf_mods == tf_mods) {
                continue;
            }
            if specs.len() >= MAX_PRESERVED_SLOTS {
                return specs;
            }
            specs.push(PreservedKeySpec {
                vk,
                tf_mods,
                kind: candidate.kind,
            });
        }
    }
    specs
}

#[derive(Default, Debug)]
pub struct PreservedKeyRegistry {
    slots: [Option<PreservedKeySpec>; MAX_PRESERVED_SLOTS],
}

impl PreservedKeyRegistry {
    /// Diff `desired` against the currently registered slots.
    /// Returns an empty plan (zero COM calls) when the registered `(vk, tf_mods)` set is unchanged.
    pub fn plan_sync(&mut self, desired: &[PreservedKeySpec]) -> PreserveSyncPlan {
        let mut plan = PreserveSyncPlan::default();

        // 1. Unpreserve slots no longer in `desired`; update `kind` in place when key stays.
        for (slot, entry) in self.slots.iter_mut().enumerate() {
            let Some(current) = *entry else {
                continue;
            };
            if let Some(updated) = desired
                .iter()
                .find(|d| d.vk == current.vk && d.tf_mods == current.tf_mods)
            {
                *entry = Some(*updated);
            } else {
                *entry = None;
                plan.to_unpreserve.push(PreservedSlotEntry {
                    slot,
                    spec: current,
                });
            }
        }

        // 2. Preserve newly added specs into free slots.
        for &spec in desired {
            let already_registered = self
                .slots
                .iter()
                .flatten()
                .any(|s| s.vk == spec.vk && s.tf_mods == spec.tf_mods);
            if already_registered {
                continue;
            }
            let Some(slot) = self.slots.iter().position(Option::is_none) else {
                break;
            };
            self.slots[slot] = Some(spec);
            plan.to_preserve.push(PreservedSlotEntry { slot, spec });
        }

        plan
    }

    pub fn rollback_preserve(&mut self, slot: usize) {
        if let Some(entry) = self.slots.get_mut(slot) {
            *entry = None;
        }
    }

    pub fn clear(&mut self) -> Vec<PreservedSlotEntry> {
        let mut removed = Vec::new();
        for (slot, entry) in self.slots.iter_mut().enumerate() {
            if let Some(spec) = entry.take() {
                removed.push(PreservedSlotEntry { slot, spec });
            }
        }
        removed
    }

    pub fn get(&self, slot: usize) -> Option<PreservedKeySpec> {
        self.slots.get(slot).copied().flatten()
    }

    pub fn len(&self) -> usize {
        self.slots.iter().filter(|s| s.is_some()).count()
    }
}

/// Maximum gap between consecutive auto-repeat events while a key is held down.
/// If no repeat arrives within this window and all key-up notifications were
/// missed, the next press is treated as a fresh tap rather than a repeat.
pub const PRESERVED_REPEAT_STALE_MS: u64 = 1200;

/// Suppresses auto-repeat and sink/preserved double-delivery for a chord while
/// its key is held down. Both `OnPreservedKey` and `OnKeyDown` mark the same
/// latch so whichever path runs first claims the press and the other skips it.
#[derive(Default, Debug)]
pub struct PreservedKeyRepeatGuard {
    held: Option<(u64, u32, std::time::Instant)>,
}

impl PreservedKeyRepeatGuard {
    pub fn check_and_refresh_repeat(
        &mut self,
        generation: u64,
        vk: u32,
        now: std::time::Instant,
    ) -> bool {
        let Some((gen, held_vk, last_seen)) = self.held else {
            return false;
        };
        if gen == generation
            && held_vk == vk
            && now.saturating_duration_since(last_seen)
                <= std::time::Duration::from_millis(PRESERVED_REPEAT_STALE_MS)
        {
            self.held = Some((gen, held_vk, now));
            true
        } else {
            if gen == generation && held_vk == vk {
                self.held = None;
            }
            false
        }
    }

    pub fn is_held_vk(&self, generation: u64, vk: u32, now: std::time::Instant) -> bool {
        self.held.is_some_and(|(gen, held_vk, last_seen)| {
            gen == generation
                && held_vk == vk
                && now.saturating_duration_since(last_seen)
                    <= std::time::Duration::from_millis(PRESERVED_REPEAT_STALE_MS)
        })
    }

    pub fn mark_handled(&mut self, generation: u64, vk: u32, now: std::time::Instant) {
        self.held = Some((generation, vk, now));
    }

    pub fn on_key_up(&mut self, vk: u16) {
        let Some((_, held_vk, _)) = self.held else {
            return;
        };
        if u32::from(vk) == held_vk
            || matches!(
                vk,
                VK_MENU | VK_LMENU | VK_RMENU | VK_CONTROL | VK_LCONTROL | VK_RCONTROL
            )
        {
            self.held = None;
        }
    }

    pub fn poll_key_state<F: FnOnce(u32) -> bool>(&mut self, is_down: F) {
        let Some((_, held_vk, _)) = self.held else {
            return;
        };
        if !is_down(held_vk) {
            self.held = None;
        }
    }

    pub fn clear(&mut self) {
        self.held = None;
    }
}
