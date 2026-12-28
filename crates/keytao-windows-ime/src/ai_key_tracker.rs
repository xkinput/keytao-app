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
    pub keysym: u32,
    pub mods: u32,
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
    pub fn begin_test_key_down(&mut self, generation: u64, key: PhysicalKey, lparam: isize) {
        self.sync_generation(generation);
        self.claimed = None;
        if !PhysicalKey::is_repeat(lparam) {
            self.swallowed.retain(|existing| !existing.matches(key));
        }
    }

    /// Store the AI binding decided by `OnTestKeyDown` when returning `TRUE`.
    pub fn claim_ai_key(&mut self, generation: u64, claimed: ClaimedAiKey) {
        self.sync_generation(generation);
        self.claimed = Some(claimed);
    }

    /// Run at the start of `OnKeyDown` for any non-modifier key.
    /// Returns the binding claimed by `OnTestKeyDown` if it matches this event.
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
        if !PhysicalKey::is_repeat(lparam) {
            self.swallowed.retain(|existing| !existing.matches(key));
        }
        claimed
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
