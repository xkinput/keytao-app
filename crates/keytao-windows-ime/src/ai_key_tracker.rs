//! Single owner for Windows swallowed AI shortcut physical keys and
//! `OnTestKeyDown` -> `OnKeyDown` claimed bindings.

/// Physical key identity from TSF `wparam`/`lparam`.
///
/// When a hardware scan code is present (bits 16..=24 including the extended
/// bit), matching uses the scan code so releasing Shift first or switching
/// keyboard layouts mid-press still matches the same physical key.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct PhysicalKey {
    pub vk: u16,
    pub scan_code: u16,
}

impl PhysicalKey {
    pub fn from_raw(wparam: usize, lparam: isize) -> Self {
        Self {
            vk: (wparam & 0xFFFF) as u16,
            scan_code: ((lparam as usize >> 16) & 0x1FF) as u16,
        }
    }

    pub fn is_repeat(lparam: isize) -> bool {
        (lparam & (1 << 30)) != 0
    }

    pub fn matches(self, other: Self) -> bool {
        if self.scan_code != 0 && other.scan_code != 0 {
            self.scan_code == other.scan_code
        } else {
            self.vk == other.vk
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct ClaimedAiKey {
    pub physical_key: PhysicalKey,
    pub lparam: isize,
    pub action: Option<u8>,
}

#[derive(Default, Debug)]
pub(crate) struct AiKeyTracker {
    generation: u64,
    swallowed: Vec<PhysicalKey>,
    claimed: Option<ClaimedAiKey>,
}

impl AiKeyTracker {
    fn sync_generation(&mut self, generation: u64) {
        if self.generation != generation {
            self.swallowed.clear();
            self.claimed = None;
            self.generation = generation;
        }
    }

    pub fn clear(&mut self, generation: u64) {
        self.swallowed.clear();
        self.claimed = None;
        self.generation = generation;
    }

    /// Run at the start of `OnTestKeyDown` for any non-modifier key.
    /// A new real press clears any stale swallowed record for that physical key.
    /// Returns `true` when this event is a hardware repeat of a physical key
    /// already swallowed for an AI shortcut, so repeats stay suppressed even if
    /// settings reload or modifiers change mid-hold.
    pub fn begin_test_key_down(&mut self, generation: u64, key: PhysicalKey, lparam: isize) -> bool {
        self.sync_generation(generation);
        self.claimed = None;
        if PhysicalKey::is_repeat(lparam) {
            self.swallowed.iter().any(|existing| existing.matches(key))
        } else {
            self.swallowed.retain(|existing| !existing.matches(key));
            false
        }
    }

    /// Store the AI binding decided by `OnTestKeyDown` when returning `TRUE`.
    pub fn claim_ai_key(&mut self, generation: u64, claimed: ClaimedAiKey) {
        self.sync_generation(generation);
        self.claimed = Some(claimed);
    }

    /// Run at the start of `OnKeyDown` for any non-modifier key.
    /// Returns the binding claimed by `OnTestKeyDown` if it matches this event,
    /// or a silent repeat claim when a hardware repeat matches an already
    /// swallowed AI shortcut key.
    pub fn begin_key_down(
        &mut self,
        generation: u64,
        key: PhysicalKey,
        lparam: isize,
    ) -> Option<ClaimedAiKey> {
        self.sync_generation(generation);
        let claimed = self
            .claimed
            .take()
            .filter(|claimed| claimed.physical_key.matches(key) && claimed.lparam == lparam);
        if claimed.is_some() {
            return claimed;
        }
        if PhysicalKey::is_repeat(lparam) {
            if self.swallowed.iter().any(|existing| existing.matches(key)) {
                return Some(ClaimedAiKey {
                    physical_key: key,
                    lparam,
                    action: None,
                });
            }
        } else {
            self.swallowed.retain(|existing| !existing.matches(key));
        }
        None
    }

    /// Complete a claimed AI key directly in `OnKeyDown` without dispatching
    /// through the engine again. Records the physical key as swallowed so its
    /// release is also consumed, and returns the action to launch only on a
    /// non-repeat press.
    pub fn consume_claimed_key_down(
        &mut self,
        generation: u64,
        claimed: ClaimedAiKey,
        lparam: isize,
    ) -> Option<u8> {
        self.record_swallowed(generation, claimed.physical_key);
        if PhysicalKey::is_repeat(lparam) {
            None
        } else {
            claimed.action
        }
    }

    /// Record a physical key whose press was swallowed by an AI shortcut
    /// (immediately or via deferral) so its matching release is also swallowed.
    pub fn record_swallowed(&mut self, generation: u64, key: PhysicalKey) {
        self.sync_generation(generation);
        if !self.swallowed.iter().any(|existing| existing.matches(key)) {
            self.swallowed.push(key);
        }
    }

    pub fn has_swallowed_release(&mut self, generation: u64, key: PhysicalKey) -> bool {
        self.sync_generation(generation);
        self.swallowed.iter().any(|existing| existing.matches(key))
    }

    pub fn take_swallowed_release(&mut self, generation: u64, key: PhysicalKey) -> bool {
        self.sync_generation(generation);
        if let Some(index) = self
            .swallowed
            .iter()
            .position(|existing| existing.matches(key))
        {
            self.swallowed.swap_remove(index);
            true
        } else {
            false
        }
    }
}
