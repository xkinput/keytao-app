//! Pure TSF `PreserveKey` set selection, slot diffing, `VkKeyScanExW` AltGr
//! detection, and key-release repeat guard. Compiled on Windows and tested
//! directly on macOS.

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

/// Release-poll interval while a carried-out chord key is still held down.
pub const CHORD_REPEAT_POLL_INTERVAL_MS: u32 = 15;

/// Bounded self-retry delays (ms) when a host refuses the initial password
/// scope probe (`ContextProbe::ProbeFailed`). After these three attempts,
/// retries happen only on the next keystroke or focus change.
pub const PROBE_FAILED_RETRY_DELAYS_MS: [u32; 3] = [50, 200, 800];

// Win32 virtual keys used by the pure planner and repeat guard.
const VK_BACK: u32 = 0x08;
const VK_TAB: u32 = 0x09;
const VK_RETURN: u32 = 0x0D;
const VK_SHIFT: u16 = 0x10;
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
const VK_LSHIFT: u16 = 0xA0;
const VK_RSHIFT: u16 = 0xA1;
const VK_LCONTROL: u16 = 0xA2;
const VK_RCONTROL: u16 = 0xA3;
const VK_LMENU: u16 = 0xA4;
const VK_RMENU: u16 = 0xA5;

/// Base GUID `{7D4E5F60-1A2B-4C3D-9E8F-0A1B2C3D4E00}`; `data4[7]` encodes slot `0..32`.
const SLOT_GUID_D1: u32 = 0x7D4E_5F60;
const SLOT_GUID_D2: u16 = 0x1A2B;
const SLOT_GUID_D3: u16 = 0x4C3D;
const SLOT_GUID_D4_PREFIX: [u8; 7] = [0x9E, 0x8F, 0x0A, 0x1B, 0x2C, 0x3D, 0x4E];

/// Conditions that must all hold before any shortcut is registered with `PreserveKey`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PreservedSetConditions {
    pub service_active: bool,
    pub has_focused_context: bool,
    pub keyboard_open: bool,
    pub context_allowed: bool,
    pub not_paused: bool,
    pub engine_ready: bool,
    pub no_engine_error: bool,
    pub supports_voice: bool,
}

impl PreservedSetConditions {
    pub fn allows_any(self) -> bool {
        self.service_active
            && self.has_focused_context
            && self.keyboard_open
            && self.context_allowed
            && self.not_paused
            && self.engine_ready
            && self.no_engine_error
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ShortcutCandidate {
    pub keysym: u32,
    pub modifiers: u32,
    pub is_voice: bool,
    pub allow_ctrl_alt_space: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct PreservedKeySpec {
    pub vk: u32,
    pub tf_mods: u32,
    pub keysym: u32,
    pub rime_mods: u32,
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

/// True when a `VkKeyScanExW` return value needs Ctrl+Alt (AltGr):
/// mapped (`scan != -1`) and high byte has both Ctrl (bit 1 = 2) and Alt (bit 2 = 4).
pub fn vk_scan_needs_ctrl_alt(scan: i16) -> bool {
    if scan == -1 {
        return false;
    }
    let shift_state = ((scan as u16) >> 8) & 0xFF;
    shift_state & (2 | 4) == (2 | 4)
}

/// Decide whether a keyboard layout has AltGr by checking whether any character
/// in `U+0021..=U+05FF` or `€` (`U+20AC`) requires Ctrl+Alt via `VkKeyScanExW`.
pub fn layout_has_altgr_with_vk_scan<F: FnMut(u16) -> i16>(mut scan_char: F) -> bool {
    (0x0021u16..=0x05FFu16)
        .chain(std::iter::once(0x20ACu16))
        .any(|ch| vk_scan_needs_ctrl_alt(scan_char(ch)))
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
/// `HKL == 0` counts as "has AltGr" and is never stored.
#[derive(Default, Debug)]
pub struct HklAltGrCache {
    entries: Vec<(isize, bool)>,
}

impl HklAltGrCache {
    const MAX_ENTRIES: usize = 32;

    pub fn get_or_probe<F: FnOnce() -> bool>(&mut self, hkl: isize, probe: F) -> bool {
        if hkl == 0 {
            return true;
        }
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

    pub fn len(&self) -> usize {
        self.entries.len()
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
    if d1 != SLOT_GUID_D1
        || d2 != SLOT_GUID_D2
        || d3 != SLOT_GUID_D3
        || d4[..7] != SLOT_GUID_D4_PREFIX
    {
        return None;
    }
    let slot = d4[7] as usize;
    (slot < MAX_PRESERVED_SLOTS).then_some(slot)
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
        // Layout-dependent ASCII punctuation must come from the active layout;
        // if the layout has no direct key for it, skip registration instead of
        // falling back to a US OEM virtual key that maps to another character.
        0x0021..=0x007E => char::from_u32(keysym).and_then(lookup_char_vk),
        _ => None,
    }
}

/// System-reserved chords shared between `PreserveKey` registration and the TSF
/// key callbacks. Bare `Alt+Space` opens the window menu; `Ctrl+Alt+Space` is
/// allowed only for schema/switch shortcuts (`allow_ctrl_alt_space == true`).
pub fn is_reserved_shortcut_chord(vk: u32, mods: u32, allow_ctrl_alt_space: bool) -> bool {
    if mods & MOD_SUPER != 0 {
        return true;
    }
    let chord = mods & !MOD_LOCK;
    let alt = mods & MOD_ALT != 0;
    if (chord == MOD_CONTROL && vk == VK_SPACE)
        || (chord == (MOD_CONTROL | MOD_SHIFT) && vk == VK_ESCAPE)
        || (chord == (MOD_CONTROL | MOD_ALT) && vk == VK_DELETE)
        || (alt && matches!(vk, VK_F4 | VK_TAB | VK_ESCAPE))
    {
        return true;
    }
    if alt && vk == VK_SPACE {
        return !allow_ctrl_alt_space || chord == MOD_ALT;
    }
    false
}

/// Single decision function for the set of `PreserveKey` registrations.
/// `candidates` must be ordered by priority: voice first, then AI, then switch/menu/schema.
pub fn decide_preserved_specs<F: Fn(char) -> Option<u32>>(
    conditions: PreservedSetConditions,
    candidates: &[ShortcutCandidate],
    layout_has_altgr: bool,
    lookup_char_vk: F,
) -> Vec<PreservedKeySpec> {
    if !conditions.allows_any() {
        return Vec::new();
    }
    let mut specs: Vec<PreservedKeySpec> = Vec::new();
    for candidate in candidates {
        if candidate.is_voice && !conditions.supports_voice {
            continue;
        }
        if candidate.modifiers & MOD_ALT == 0 || candidate.modifiers & MOD_SUPER != 0 {
            continue;
        }
        let Some(vk) = keysym_to_vk_with_layout(candidate.keysym, &lookup_char_vk) else {
            continue;
        };
        if is_reserved_shortcut_chord(vk, candidate.modifiers, candidate.allow_ctrl_alt_space) {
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
                keysym: candidate.keysym,
                rime_mods: candidate.modifiers,
            });
        }
    }
    specs
}

#[derive(Default, Debug)]
pub struct PreservedKeyRegistry {
    slots: [Option<PreservedKeySpec>; MAX_PRESERVED_SLOTS],
    last_desired_keys: Vec<(u32, u32)>,
    last_hkl: isize,
    refused: Vec<(u32, u32)>,
}

impl PreservedKeyRegistry {
    /// Diff `desired` against the currently registered slots for `hkl`.
    /// Returns an empty plan (zero COM calls) when unchanged; refused keys are
    /// not retried until the desired set or `hkl` changes.
    pub fn plan_sync(&mut self, desired: &[PreservedKeySpec], hkl: isize) -> PreserveSyncPlan {
        let mut desired_keys: Vec<(u32, u32)> = desired.iter().map(|s| (s.vk, s.tf_mods)).collect();
        desired_keys.sort_unstable();
        desired_keys.dedup();
        if desired_keys != self.last_desired_keys || hkl != self.last_hkl {
            self.refused.clear();
            self.last_desired_keys = desired_keys;
            self.last_hkl = hkl;
        }

        let mut plan = PreserveSyncPlan::default();

        // 1. Unpreserve slots no longer in `desired`; update metadata in place when key stays.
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

        // 2. Preserve newly added specs into free slots (skipping refused keys).
        for &spec in desired {
            let key = (spec.vk, spec.tf_mods);
            if self.refused.contains(&key)
                || self
                    .slots
                    .iter()
                    .flatten()
                    .any(|s| s.vk == spec.vk && s.tf_mods == spec.tf_mods)
            {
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

    /// Undo a failed `PreserveKey` call and suppress retries until the desired set or HKL changes.
    pub fn rollback_preserve(&mut self, slot: usize) {
        if let Some(spec) = self.slots.get_mut(slot).and_then(Option::take) {
            let key = (spec.vk, spec.tf_mods);
            if !self.refused.contains(&key) {
                self.refused.push(key);
            }
        }
    }

    pub fn clear(&mut self) -> Vec<PreservedSlotEntry> {
        self.refused.clear();
        self.last_desired_keys.clear();
        self.last_hkl = 0;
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

    pub fn active_specs(&self) -> Vec<PreservedKeySpec> {
        self.slots.iter().flatten().copied().collect()
    }

    pub fn len(&self) -> usize {
        self.slots.iter().filter(|s| s.is_some()).count()
    }
}

/// True only when both `spec.vk` AND every modifier required by `spec.tf_mods`
/// are physically held down. Prevents plain keys or partial chords from being
/// latched on focus arrival or registration.
pub fn preserved_spec_physically_down<F: Fn(u32) -> bool>(
    spec: PreservedKeySpec,
    is_vk_down: F,
) -> bool {
    if !is_vk_down(spec.vk) {
        return false;
    }
    if spec.tf_mods & TF_MOD_CONTROL != 0
        && !is_vk_down(u32::from(VK_CONTROL))
        && !is_vk_down(u32::from(VK_LCONTROL))
        && !is_vk_down(u32::from(VK_RCONTROL))
    {
        return false;
    }
    if spec.tf_mods & TF_MOD_SHIFT != 0
        && !is_vk_down(u32::from(VK_SHIFT))
        && !is_vk_down(u32::from(VK_LSHIFT))
        && !is_vk_down(u32::from(VK_RSHIFT))
    {
        return false;
    }
    if spec.tf_mods & TF_MOD_LALT != 0
        && !is_vk_down(u32::from(VK_LMENU))
        && !(is_vk_down(u32::from(VK_MENU)) && !is_vk_down(u32::from(VK_RMENU)))
    {
        return false;
    }
    if spec.tf_mods & TF_MOD_RALT != 0 && !is_vk_down(u32::from(VK_RMENU)) {
        return false;
    }
    true
}

pub fn find_physically_down_preserved_spec<F: Fn(u32) -> bool>(
    specs: &[PreservedKeySpec],
    is_vk_down: F,
) -> Option<PreservedKeySpec> {
    specs
        .iter()
        .copied()
        .find(|&spec| preserved_spec_physically_down(spec, &is_vk_down))
}

/// True when an `OnTestKeyDown` / `OnKeyDown` auto-repeat (`lParam` bit 30 set)
/// matches an AI or voice shortcut and must be swallowed without carrying out
/// any action. Schema shortcuts (e.g. candidate paging) and host keys keep
/// repeating.
pub fn should_swallow_shortcut_repeat(
    is_repeat: bool,
    matched_ai_shortcut: bool,
    matched_voice_shortcut: bool,
) -> bool {
    is_repeat && (matched_ai_shortcut || matched_voice_shortcut)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct HeldChord {
    generation: u64,
    vk: u32,
}

/// Pure repeat and double-delivery guard for carried-out chords (both
/// `OnPreservedKey` and `OnKeyDown`, covering voice, AI, and schema shortcuts).
/// A press ends when the key is released: key-up clears it immediately and a
/// short release timer (~15 ms) polls physical key state until up.
#[derive(Default, Debug)]
pub struct ChordRepeatGuard {
    held: Option<HeldChord>,
}

impl ChordRepeatGuard {
    pub fn is_swallowed(&mut self, generation: u64, vk: u32) -> bool {
        let Some(held) = self.held else {
            return false;
        };
        if held.generation != generation {
            self.held = None;
            return false;
        }
        held.vk == vk
    }

    pub fn mark_handled(&mut self, generation: u64, vk: u32) {
        self.held = Some(HeldChord { generation, vk });
    }

    /// Returns `true` if a key is still remembered (timer stays armed),
    /// `false` when forgotten (stop timer).
    pub fn on_key_up(&mut self, vk: u16) -> bool {
        let Some(held) = self.held else {
            return false;
        };
        if u32::from(vk) == held.vk
            || matches!(
                vk,
                VK_MENU | VK_LMENU | VK_RMENU | VK_CONTROL | VK_LCONTROL | VK_RCONTROL
            )
        {
            self.held = None;
            false
        } else {
            true
        }
    }

    /// Polls key-down state on timer tick. Returns `true` while still held
    /// (keep timer running), `false` once released (stop timer).
    pub fn on_poll_tick<F: FnOnce(u32) -> bool>(&mut self, is_down: F) -> bool {
        let Some(held) = self.held else {
            return false;
        };
        if !is_down(held.vk) {
            self.held = None;
            return false;
        }
        true
    }

    pub fn is_active(&self) -> bool {
        self.held.is_some()
    }

    pub fn clear(&mut self) {
        self.held = None;
    }
}

/// Pure synchronization gate between STA hidden-window lifetime and background
/// engine/reaper wakeups. Always held under a `Mutex` on Windows so `WM_NCDESTROY`
/// detaches the HWND before user32 can recycle the handle to another process.
#[derive(Default, Debug, Clone, PartialEq, Eq)]
pub struct EngineWakeGate {
    hwnd: isize,
    pending: bool,
    deactivated: bool,
}

impl EngineWakeGate {
    pub fn activate(&mut self) {
        self.deactivated = false;
    }

    pub fn deactivate(&mut self) {
        self.deactivated = true;
        self.hwnd = 0;
        self.pending = false;
    }

    /// Bind a live hidden-window HWND. If a wakeup arrived before the window
    /// existed or while it was being recreated, immediately posts to it.
    pub fn attach_hwnd<F: FnOnce(isize) -> bool>(&mut self, hwnd: isize, post: F) -> bool {
        if self.deactivated || hwnd == 0 {
            return false;
        }
        self.hwnd = hwnd;
        if self.pending {
            if post(hwnd) {
                self.pending = false;
                return true;
            }
        }
        false
    }

    /// Clear `hwnd` from `WM_NCDESTROY` before the OS frees the handle.
    pub fn detach_hwnd(&mut self, hwnd: isize) {
        if hwnd != 0 && self.hwnd == hwnd {
            self.hwnd = 0;
        }
    }

    /// Signal the STA thread from a background warmup, reload, or reaper thread.
    pub fn notify<F: FnOnce(isize) -> bool>(&mut self, post: F) -> bool {
        if self.deactivated {
            return false;
        }
        if self.hwnd != 0 && post(self.hwnd) {
            self.pending = false;
            return true;
        }
        self.pending = true;
        false
    }

    pub fn has_hwnd(&self) -> bool {
        self.hwnd != 0
    }

    pub fn is_pending(&self) -> bool {
        self.pending
    }
}

/// Pure bounded retry scheduler for `ContextProbe::ProbeFailed` (50, 200, 800 ms).
#[derive(Default, Debug, Clone, PartialEq, Eq)]
pub struct ProbeFailedRetry {
    context_id: Option<usize>,
    attempts_scheduled: u8,
    armed: bool,
}

impl ProbeFailedRetry {
    /// Update after a context inspection. Returns `Some(delay_ms)` when a new
    /// one-shot retry timer should be armed, or `None` when resolved, already
    /// armed, or all 3 automatic retries are exhausted.
    pub fn on_probe_result(
        &mut self,
        context_id: Option<usize>,
        probe_failed: bool,
    ) -> Option<u32> {
        let Some(id) = context_id.filter(|_| probe_failed) else {
            self.clear();
            return None;
        };
        if self.context_id != Some(id) {
            self.context_id = Some(id);
            self.attempts_scheduled = 0;
            self.armed = false;
        }
        if self.armed {
            return None;
        }
        let delay = *PROBE_FAILED_RETRY_DELAYS_MS.get(self.attempts_scheduled as usize)?;
        self.attempts_scheduled = self.attempts_scheduled.saturating_add(1);
        self.armed = true;
        Some(delay)
    }

    /// Roll back the last scheduled attempt if arming the timer failed.
    pub fn on_arm_failed(&mut self) {
        if self.armed {
            self.armed = false;
            self.attempts_scheduled = self.attempts_scheduled.saturating_sub(1);
        }
    }

    /// Mark the one-shot timer as fired; returns whether this retry still
    /// belongs to `current_context_id`.
    pub fn on_timer_fired(&mut self, current_context_id: Option<usize>) -> bool {
        self.armed = false;
        self.context_id.is_some() && self.context_id == current_context_id
    }

    pub fn is_armed(&self) -> bool {
        self.armed
    }

    pub fn clear(&mut self) {
        self.context_id = None;
        self.attempts_scheduled = 0;
        self.armed = false;
    }
}
