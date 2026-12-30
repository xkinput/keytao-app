use super::*;
use std::path::Path;

// ── Native desktop engine (guarded at the module level) ──────────────────────

#[cfg(any(
    target_os = "linux",
    target_os = "windows",
    target_os = "macos",
    target_os = "android",
    target_os = "ios"
))]
/// Operations on a single input session. The runtime owns input policy,
/// batching across policy changes, and the backend's lifecycle.
pub(crate) trait ImeBackend: Send + Sync + english_mode::EnglishBackend {
    fn input_state(&self) -> global_input::InputState;
    /// Clear transient composition/commit state before returning a backend to
    /// the warm session pool so the next field starts clean.
    fn reset_for_pool(&self) {}
    fn process_key_result(&self, keycode: u32, mask: u32) -> KeyProcessResult;
    fn process_key_result_with_raw(
        &self,
        keycode: u32,
        mask: u32,
    ) -> (KeyProcessResult, Option<std::ops::Range<usize>>) {
        (self.process_key_result(keycode, mask), None)
    }
    fn switcher_hotkeys(&self) -> &[SchemaShortcut] {
        &[]
    }
    fn has_declared_shortcut(&self, _keycode: u32, _mask: u32) -> bool {
        false
    }
    fn shift_switch_disabled(&self, _schema: &str, _keycode: u32) -> bool {
        false
    }
    #[allow(
        dead_code,
        reason = "The runtime applies input policy between keys in a batch"
    )]
    fn process_keys_result(&self, keys: &[(u32, u32)]) -> Option<KeyProcessResult> {
        key_batch::process_keys(keys, |keycode, mask| self.process_key_result(keycode, mask))
    }
    fn process_enter(&self) -> KeyProcessResult;
    fn process_enter_with_raw(&self) -> (KeyProcessResult, Option<std::ops::Range<usize>>) {
        (self.process_enter(), None)
    }
    fn select_candidate_on_page(&self, index: usize) -> ImeState;
    fn select_candidate_global(&self, index: usize) -> ImeState;
    fn highlight_candidate_on_page(&self, index: usize) -> ImeState;
    fn candidate_is_user_phrase_on_page(&self, index: usize) -> bool;
    fn delete_candidate_on_page_result(&self, index: usize) -> (ImeState, bool);
    fn all_candidates_limited(&self, max_count: usize) -> Vec<Candidate>;
    fn change_page(&self, backward: bool) -> ImeState;
    fn reset(&self) -> ImeState;
    fn clear_composition(&self) -> ImeState;
    fn commit_composition(&self) -> ImeState;
    fn raw_input(&self) -> Option<String>;
    fn commit_raw_input(&self) -> ImeState;
    fn commit_raw_input_with_raw(&self) -> (ImeState, Option<std::ops::Range<usize>>) {
        let state = self.commit_raw_input();
        let raw = state.committed.as_ref().map(|text| 0..text.len());
        (state, raw)
    }
    fn list_schemas(&self) -> Vec<SchemaInfo>;
    fn active_switches(&self) -> Vec<SchemaSwitchSetting>;
    fn persist_switch_options(&self, options: &[(String, bool)]);
    fn apply_switch_request(
        &self,
        request: &SchemaSwitchRequest,
        reset_only: bool,
    ) -> Result<(), String>;
    fn apply_reset_switch_request(&self, root: &Path) -> Result<(), String>;
    fn is_ascii_mode(&self) -> bool;
    fn is_composing(&self) -> bool;
    fn supports_native_inline_ascii(&self) -> bool {
        false
    }
    fn capabilities(&self) -> EngineCapabilities;
}
