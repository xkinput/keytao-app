//! Validated, single-use surrounding text for Wayland's text-only fallback.
//! Protocol offsets and deletion lengths count UTF-8 bytes, not characters.

#[derive(Default)]
pub struct SurroundingText {
    current: Option<Snapshot>,
    pending: Option<Snapshot>,
    has_selection: bool,
    pending_selection: bool,
}

struct Snapshot {
    text: String,
    cursor: usize,
}

impl SurroundingText {
    /// A received snapshot becomes usable only at the following `done`.
    /// Selections are left to physical forwarding; the text-only protocol
    /// cannot safely reproduce their native deletion behavior here.
    pub fn stage(&mut self, text: String, cursor: u32, anchor: u32) {
        self.current = None;
        self.has_selection = false;
        let cursor = cursor as usize;
        let anchor = anchor as usize;
        self.pending_selection = cursor != anchor;
        self.pending =
            (cursor == anchor && cursor <= text.len() && text.is_char_boundary(cursor))
                .then_some(Snapshot { text, cursor });
    }

    pub fn done(&mut self) {
        self.current = self.pending.take();
        self.has_selection = std::mem::take(&mut self.pending_selection);
    }

    /// Apply a non-double-buffered surrounding-text update immediately
    /// (used by `zwp_input_method_context_v1` on KDE/KWin).
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn set(&mut self, text: String, cursor: u32, anchor: u32) {
        self.stage(text, cursor, anchor);
        self.done();
    }

    /// Focus changes and our own edits invalidate both buffers. Never guess
    /// the cursor after an edit, or replay a late snapshot optimistically.
    pub fn invalidate(&mut self) {
        self.current = None;
        self.pending = None;
        self.has_selection = false;
        self.pending_selection = false;
    }

    /// Verify that the authoritative surrounding text immediately before the
    /// cursor ends with `expected`. Returns `Some(false)` when there is an
    /// active non-empty selection or the text differs, and `None` when the
    /// host has not provided a snapshot.
    pub fn matches_before_cursor(&self, expected: &str) -> Option<bool> {
        if self.has_selection {
            return Some(false);
        }
        let snapshot = self.current.as_ref()?;
        Some(snapshot.text[..snapshot.cursor].ends_with(expected))
    }

    /// True when the host's surrounding text proves this correction's target is
    /// no longer immediately before a collapsed caret.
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
        self.matches_before_cursor(expected) == Some(false)
    }

    /// Re-check right before deleting surrounding text to accept a correction.
    /// Returns false when `replace_original` is missing or the surrounding text
    /// before the caret differs (or has an active selection).
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))]
    pub fn allows_inline_replacement(&self, replace_original: Option<&str>) -> bool {
        let Some(orig) = replace_original.filter(|s| !s.is_empty()) else {
            return false;
        };
        self.matches_before_cursor(orig) != Some(false)
    }

    /// Consume one authoritative snapshot. Repeats must wait for a new one;
    /// otherwise a delayed reply could make us cut into a multibyte scalar.
    pub fn take_delete(&mut self, backward: bool) -> Option<(u32, u32)> {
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
    fn done_without_surrounding_text_drops_the_previous_snapshot() {
        let mut state = snapshot("中", 3);
        state.done();
        assert_eq!(state.take_delete(true), None);
    }

    #[test]
    fn selection_rejects_inline_correction_match() {
        let mut state = SurroundingText::default();
        state.stage("格试".into(), 6, 3);
        state.done();
        assert_eq!(state.matches_before_cursor("格试"), Some(false));
    }
}
