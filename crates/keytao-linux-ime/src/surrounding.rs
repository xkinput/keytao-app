//! Validated, single-use surrounding text for Wayland's text-only fallback.
//! Protocol offsets and deletion lengths count UTF-8 bytes, not characters.

#[derive(Default)]
pub struct SurroundingText {
    current: Option<Snapshot>,
    pending: Option<Snapshot>,
    has_selection: bool,
    pending_selection: bool,
    /// True once `stage()` has been called since the last `done()`.
    /// In Wayland `zwp_input_method_v2`, a `done` without a preceding
    /// `surrounding_text` keeps the current state unchanged.
    pending_update: bool,
}

struct Snapshot {
    text: String,
    cursor: usize,
    /// True when updated in place by `apply_commit` rather than read directly
    /// from the client. Good enough to keep an inline correction card visible
    /// across prediction/echo arrival order, but never used to delete text
    /// (`allows_inline_replacement` and `take_delete` both require a real echo).
    expected: bool,
}

impl SurroundingText {
    /// A received snapshot becomes usable only at the following `done`.
    /// Selections are left to physical forwarding; the text-only protocol
    /// cannot safely reproduce their native deletion behavior here.
    pub fn stage(&mut self, text: String, cursor: u32, anchor: u32) {
        self.current = None;
        self.has_selection = false;
        self.pending_update = true;
        let cursor = cursor as usize;
        let anchor = anchor as usize;
        self.pending_selection = cursor != anchor;
        self.pending =
            (cursor == anchor && cursor <= text.len() && text.is_char_boundary(cursor)).then_some(
                Snapshot {
                    text,
                    cursor,
                    expected: false,
                },
            );
    }

    /// Commit any staged `surrounding_text` update. A bare `done` without a new
    /// `surrounding_text` since the previous `done` leaves the current snapshot
    /// unchanged and returns `false`.
    pub fn done(&mut self) -> bool {
        if !std::mem::take(&mut self.pending_update) {
            return false;
        }
        self.current = self.pending.take();
        self.has_selection = std::mem::take(&mut self.pending_selection);
        true
    }

    /// Apply a non-double-buffered surrounding-text update immediately
    /// (used by `zwp_input_method_context_v1` on KDE/KWin).
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn set(&mut self, text: String, cursor: u32, anchor: u32) {
        self.stage(text, cursor, anchor);
        self.done();
    }

    /// Apply a surrounding-text snapshot whose offsets count Unicode scalar
    /// values rather than UTF-8 bytes (used by IBus `SetSurroundingText`).
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn set_char_offsets(&mut self, text: String, cursor_chars: u32, anchor_chars: u32) {
        self.current = None;
        self.pending = None;
        self.has_selection = cursor_chars != anchor_chars;
        self.pending_selection = false;
        self.pending_update = false;
        if cursor_chars != anchor_chars {
            return;
        }
        self.current = char_offset_to_byte(&text, cursor_chars as usize).map(|cursor| Snapshot {
            text,
            cursor,
            expected: false,
        });
    }

    /// Apply our own commit to the current snapshot in place (removing
    /// `deleted_before` immediately before the caret first, then inserting
    /// `inserted` at the caret) and mark the result as expected until the
    /// client echoes a real snapshot. Unknown stays unknown: without a valid
    /// collapsed snapshot before the commit, there is none after it.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn apply_commit(&mut self, deleted_before: &str, inserted: &str) {
        self.pending = None;
        self.pending_selection = false;
        self.pending_update = false;
        if self.has_selection {
            self.current = None;
            self.has_selection = false;
            return;
        }
        let Some(snapshot) = self.current.as_mut() else {
            return;
        };
        let remove_bytes = if deleted_before.is_empty() {
            0
        } else if snapshot.text[..snapshot.cursor].ends_with(deleted_before) {
            deleted_before.len()
        } else {
            self.current = None;
            return;
        };
        let edit_start = snapshot.cursor - remove_bytes;
        snapshot
            .text
            .replace_range(edit_start..snapshot.cursor, inserted);
        snapshot.cursor = edit_start + inserted.len();
        snapshot.expected = true;
    }

    /// Focus changes, resets, sensitive fields, reloads, and forwarded keys
    /// invalidate both buffers. Never replay a late snapshot optimistically.
    pub fn invalidate(&mut self) {
        self.current = None;
        self.pending = None;
        self.has_selection = false;
        self.pending_selection = false;
        self.pending_update = false;
    }

    /// Verify that the authoritative surrounding text immediately before the
    /// cursor ends with `expected`. Returns `Some(false)` when there is an
    /// active non-empty selection or the text differs, and `None` when the
    /// host has not provided a valid collapsed snapshot.
    pub fn matches_before_cursor(&self, expected: &str) -> Option<bool> {
        if self.has_selection {
            return Some(false);
        }
        let snapshot = self.current.as_ref()?;
        Some(snapshot.text[..snapshot.cursor].ends_with(expected))
    }

    /// True when this candidate is an inline replacement whose target text is
    /// not affirmatively proven (`Some(true)`) to sit immediately before a
    /// collapsed caret. Unknown (`None`) counts as stale/disallowed.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn is_stale_replacement(
        &self,
        replace: Option<&str>,
        replace_tail: Option<&str>,
    ) -> bool {
        let Some(expected) = replace_tail
            .filter(|s| !s.is_empty())
            .or_else(|| replace.filter(|s| !s.is_empty()))
        else {
            return false;
        };
        self.matches_before_cursor(expected) != Some(true)
    }

    /// Re-check right before deleting surrounding text to accept a correction.
    /// Returns true ONLY when `replace_original` is non-empty and a real
    /// (non-`expected`) surrounding-text snapshot from the host affirmatively
    /// ends with it immediately before a collapsed caret (`Some(true)`).
    /// Expected, missing, invalid, selected, or dropped snapshots return false.
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn allows_inline_replacement(&self, replace_original: Option<&str>) -> bool {
        if self.current.as_ref().is_some_and(|s| s.expected) {
            return false;
        }
        let Some(orig) = replace_original.filter(|s| !s.is_empty()) else {
            return false;
        };
        self.matches_before_cursor(orig) == Some(true)
    }

    /// Consume one authoritative real snapshot (never an expected one). Repeats
    /// must wait for a new real snapshot; otherwise a delayed reply could make
    /// us cut into a multibyte scalar.
    pub fn take_delete(&mut self, backward: bool) -> Option<(u32, u32)> {
        if self.current.as_ref().is_some_and(|s| s.expected) {
            return None;
        }
        let snapshot = self.current.take()?;
        if backward {
            let ch = snapshot.text[..snapshot.cursor].chars().next_back()?;
            Some((ch.len_utf8() as u32, 0))
        } else {
            let ch = snapshot.text[snapshot.cursor..].chars().next()?;
            Some((0, ch.len_utf8() as u32))
        }
    }
}

/// Convert a Unicode scalar index into a UTF-8 byte offset within `text`.
/// Returns `None` when `char_offset` exceeds `text.chars().count()`.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn char_offset_to_byte(text: &str, char_offset: usize) -> Option<usize> {
    let mut iter = text.char_indices();
    for _ in 0..char_offset {
        iter.next()?;
    }
    Some(iter.next().map_or(text.len(), |(idx, _)| idx))
}

#[cfg(target_os = "linux")]
pub fn is_inline_replacement_candidate(candidate: &keytao_core::Candidate) -> bool {
    candidate.delete_chars.is_some_and(|n| n > 0)
        || candidate.replace.as_deref().is_some_and(|s| !s.is_empty())
        || candidate
            .replace_tail
            .as_deref()
            .is_some_and(|s| !s.is_empty())
}

/// Strip post-commit inline-correction candidates unless `surrounding`
/// affirmatively proves (`Some(true)`) that the target text sits immediately
/// before a collapsed caret. Pure suggestions that only add text are preserved.
/// Returns `true` if any candidate was removed.
#[cfg(target_os = "linux")]
pub fn strip_unverified_corrections(
    state: &mut keytao_core::ImeState,
    surrounding: &SurroundingText,
) -> bool {
    if !state.prediction {
        return false;
    }
    let highlighted = state.highlighted_candidate_index;
    let mut new_highlighted = None;
    let mut kept = Vec::with_capacity(state.candidates.len());
    let mut removed = false;
    for (idx, candidate) in state.candidates.drain(..).enumerate() {
        let keep = if !is_inline_replacement_candidate(&candidate) {
            true
        } else {
            let has_target = candidate
                .replace_tail
                .as_deref()
                .is_some_and(|s| !s.is_empty())
                || candidate.replace.as_deref().is_some_and(|s| !s.is_empty());
            has_target
                && !surrounding.is_stale_replacement(
                    candidate.replace.as_deref(),
                    candidate.replace_tail.as_deref(),
                )
        };
        if keep {
            if idx == highlighted {
                new_highlighted = Some(kept.len());
            }
            kept.push(candidate);
        } else {
            removed = true;
        }
    }
    state.candidates = kept;
    if !removed {
        return false;
    }
    if state.candidates.is_empty() {
        state.prediction = false;
        state.highlighted_candidate_index = 0;
    } else {
        state.highlighted_candidate_index = new_highlighted.unwrap_or(0);
    }
    true
}

/// Prune unverified post-commit inline corrections from `session` so no later
/// Tab, digit, Enter, or click can accept a correction that is not verified.
/// Pure suggestions are preserved. Returns `true` if the session overlay changed.
#[cfg(target_os = "linux")]
pub fn retain_verified_corrections(
    session: &crate::engine::ImeSession,
    surrounding: &SurroundingText,
) -> bool {
    session.retain_inline_corrections(|replace, replace_tail| {
        let has_target = replace_tail.is_some_and(|s| !s.is_empty())
            || replace.is_some_and(|s| !s.is_empty());
        has_target && !surrounding.is_stale_replacement(replace, replace_tail)
    })
}

/// Trim the longest shared Unicode-scalar prefix between `original` and
/// `committed` so surrounding-text deletions and commits touch only the
/// differing suffix (e.g. "我要去吃反" -> "我要去吃饭" deletes "反" and commits "饭").
pub fn minimal_inline_replacement<'a>(original: &'a str, committed: &'a str) -> (&'a str, &'a str) {
    let mut byte_prefix = 0usize;
    for (o, c) in original.chars().zip(committed.chars()) {
        if o != c {
            break;
        }
        byte_prefix += o.len_utf8();
    }
    (&original[byte_prefix..], &committed[byte_prefix..])
}

#[cfg(test)]
mod tests {
    use super::{minimal_inline_replacement, SurroundingText};

    fn snapshot(text: &str, cursor: u32) -> SurroundingText {
        let mut state = SurroundingText::default();
        state.stage(text.into(), cursor, cursor);
        state.done();
        state
    }

    #[test]
    fn deletion_counts_adjacent_unicode_scalar_bytes() {
        for (text, cursor, backward, expected) in [
            ("a中😀z", 1, true, (1, 0)),
            ("a中😀z", 4, true, (3, 0)),
            ("a中😀z", 8, true, (4, 0)),
            ("a中😀z", 1, false, (0, 3)),
            ("a中😀z", 4, false, (0, 4)),
        ] {
            assert_eq!(snapshot(text, cursor).take_delete(backward), Some(expected));
        }
    }

    #[test]
    fn repeat_waits_for_each_new_done_snapshot() {
        let mut state = snapshot("a中😀", 8);
        assert_eq!(state.take_delete(true), Some((4, 0)));
        assert_eq!(state.take_delete(true), None);
        state.stage("a中".into(), 4, 4);
        assert_eq!(state.take_delete(true), None);
        state.done();
        assert_eq!(state.take_delete(true), Some((3, 0)));
        assert_eq!(state.take_delete(true), None);
        state.stage("a".into(), 1, 1);
        state.done();
        assert_eq!(state.take_delete(true), Some((1, 0)));
    }

    #[test]
    fn selection_and_invalid_byte_offsets_do_not_delete_neighbors() {
        for (cursor, anchor) in [(1, 4), (4, 1), (2, 2), (20, 20)] {
            let mut state = SurroundingText::default();
            state.stage("a中😀".into(), cursor, anchor);
            state.done();
            assert_eq!(state.take_delete(true), None);
            assert_eq!(state.take_delete(false), None);
        }
    }

    #[test]
    fn pending_selection_replaces_an_older_collapsed_snapshot() {
        let mut state = snapshot("a中", 4);
        state.stage("a中".into(), 4, 1);
        assert_eq!(state.take_delete(true), None);
        state.done();
        assert_eq!(state.take_delete(true), None);
    }

    #[test]
    fn missing_or_truncated_surrounding_text_never_guesses_a_byte() {
        assert_eq!(SurroundingText::default().take_delete(true), None);
        assert_eq!(snapshot("中", 0).take_delete(true), None);
        assert_eq!(snapshot("中", 3).take_delete(false), None);
    }

    #[test]
    fn surrounding_match_and_minimal_inline_replacement() {
        let text = "我要去吃反";
        let state = snapshot(text, text.len() as u32);
        assert_eq!(state.matches_before_cursor("我要去吃反"), Some(true));
        assert_eq!(state.matches_before_cursor("吃反"), Some(true));
        assert_eq!(state.matches_before_cursor("吃饭"), Some(false));
        assert_eq!(SurroundingText::default().matches_before_cursor("吃反"), None);

        assert_eq!(
            minimal_inline_replacement("我要去吃反", "我要去吃饭"),
            ("反", "饭")
        );
        assert_eq!(
            minimal_inline_replacement("我门明天去吃反", "我们明天去吃饭"),
            ("门明天去吃反", "们明天去吃饭")
        );
        assert_eq!(minimal_inline_replacement("hello", "hello!"), ("", "!"));
        assert_eq!(minimal_inline_replacement("格试", "格试"), ("", ""));
    }

    #[test]
    fn focus_and_own_edits_discard_current_and_pending_snapshots() {
        let mut state = snapshot("中", 3);
        state.invalidate();
        assert_eq!(state.take_delete(true), None);
        state.stage("😀".into(), 4, 4);
        state.invalidate();
        state.done();
        assert_eq!(state.take_delete(true), None);
    }

    #[test]
    fn done_without_surrounding_text_preserves_the_previous_snapshot() {
        let mut state = snapshot("中", 3);
        assert!(!state.done());
        assert_eq!(state.matches_before_cursor("中"), Some(true));
        assert_eq!(state.take_delete(true), Some((3, 0)));
    }

    #[test]
    fn expected_snapshot_verifies_corrections_never_take_delete_and_unknown_stays_unknown() {
        // Unknown stays unknown after commit when no snapshot preceded it.
        let mut unknown = SurroundingText::default();
        unknown.apply_commit("", "格试文本");
        assert_eq!(unknown.matches_before_cursor("格试文本"), None);
        assert!(!unknown.allows_inline_replacement(Some("格试文本")));
        assert_eq!(unknown.take_delete(true), None);

        // Normal commit updates real snapshot in place and marks it expected.
        let mut state = snapshot("今天尾部", 6); // caret between "今天" and "尾部"
        state.apply_commit("", "格试文本");
        assert_eq!(state.matches_before_cursor("格试文本"), Some(true));
        assert_eq!(state.matches_before_cursor("今天格试文本"), Some(true));
        assert!(!state.is_stale_replacement(Some("格试"), Some("格试文本")));
        // Accepting/deleting never uses an expected snapshot.
        assert!(!state.allows_inline_replacement(Some("格试文本")));
        assert!(!state.allows_inline_replacement(Some("今天格试文本")));
        assert_eq!(state.take_delete(true), None);
        assert_eq!(state.take_delete(false), None);

        // Correction commit removes deleted suffix before inserting replacement.
        state.apply_commit("试文本", "式文本");
        assert_eq!(state.matches_before_cursor("今天格式文本"), Some(true));
        assert_eq!(state.matches_before_cursor("格试文本"), Some(false));
        assert!(!state.allows_inline_replacement(Some("今天格式文本")));
        assert!(!state.allows_inline_replacement(Some("格试文本")));
        assert_eq!(state.take_delete(true), None);

        // A real snapshot replaces the expected one and re-enables replacement and take_delete.
        state.stage("今天格式文本尾部".into(), 18, 18);
        assert!(state.done());
        assert!(state.allows_inline_replacement(Some("今天格式文本")));
        assert_eq!(state.take_delete(true), Some((3, 0)));
    }

    #[test]
    fn unconfirmed_or_mismatched_echo_forbids_inline_replacement_until_matching_echo() {
        // Commit without real echo: card may be shown, accepting is refused.
        let mut state = snapshot("前缀", 6);
        state.apply_commit("", "格试文本");
        assert!(!state.is_stale_replacement(Some("格试"), Some("格试文本")));
        assert!(!state.allows_inline_replacement(Some("格试文本")));

        // Truncated echo refuses replacement and marks correction stale.
        state.stage("前缀格试".into(), 12, 12);
        assert!(state.done());
        assert!(state.is_stale_replacement(Some("格试"), Some("格试文本")));
        assert!(!state.allows_inline_replacement(Some("格试文本")));

        // Auto-completed echo refuses replacement and marks correction stale.
        state.stage("前缀格试文本。".into(), 21, 21);
        assert!(state.done());
        assert!(state.is_stale_replacement(Some("格试"), Some("格试文本")));
        assert!(!state.allows_inline_replacement(Some("格试文本")));

        // Matching real echo permits replacement.
        state.stage("前缀格试文本".into(), 18, 18);
        assert!(state.done());
        assert!(!state.is_stale_replacement(Some("格试"), Some("格试文本")));
        assert!(state.allows_inline_replacement(Some("格试文本")));
    }

    #[test]
    fn selection_rejects_inline_correction_match() {
        let mut state = SurroundingText::default();
        state.stage("格试".into(), 6, 3);
        state.done();
        assert_eq!(state.matches_before_cursor("格试"), Some(false));
    }

    #[test]
    fn unknown_invalid_selection_or_dropped_surrounding_forbids_inline_replacement() {
        // Missing snapshot: unknown is never allowed.
        let empty = SurroundingText::default();
        assert!(!empty.allows_inline_replacement(Some("格试文本")));
        assert!(empty.is_stale_replacement(Some("格试"), Some("格试文本")));
        // Pure suggestions without replace are unaffected.
        assert!(!empty.is_stale_replacement(None, None));

        // Mid-character UTF-8 offset.
        let mut mid = SurroundingText::default();
        mid.stage("格试文本".into(), 2, 2);
        mid.done();
        assert!(!mid.allows_inline_replacement(Some("格试文本")));
        assert!(mid.is_stale_replacement(Some("格试"), Some("格试文本")));

        // Out-of-range offset.
        let mut oob = SurroundingText::default();
        oob.stage("格试文本".into(), 99, 99);
        oob.done();
        assert!(!oob.allows_inline_replacement(Some("格试文本")));
        assert!(oob.is_stale_replacement(Some("格试"), Some("格试文本")));

        // Non-collapsed selection.
        let mut sel = SurroundingText::default();
        sel.stage("格试文本".into(), 12, 6);
        sel.done();
        assert!(!sel.allows_inline_replacement(Some("格试文本")));
        assert!(sel.is_stale_replacement(Some("格试"), Some("格试文本")));

        // Late / staged snapshot before done.
        let mut staged = SurroundingText::default();
        staged.stage("格试文本".into(), 12, 12);
        assert!(!staged.allows_inline_replacement(Some("格试文本")));
        assert!(staged.is_stale_replacement(Some("格试"), Some("格试文本")));

        // Valid snapshot becomes allowed after done, survives a bare done,
        // and becomes forbidden after invalidate or a mismatched snapshot.
        staged.done();
        assert!(staged.allows_inline_replacement(Some("格试文本")));
        assert!(!staged.is_stale_replacement(Some("格试"), Some("格试文本")));
        assert!(!staged.done());
        assert!(staged.allows_inline_replacement(Some("格试文本")));

        let mut edited = snapshot("格试文本", 12);
        edited.invalidate();
        assert!(!edited.allows_inline_replacement(Some("格试文本")));
        assert!(edited.is_stale_replacement(Some("格试"), Some("格试文本")));
    }
}
