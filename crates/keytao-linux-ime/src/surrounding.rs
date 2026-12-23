//! Validated, single-use surrounding text for Wayland's text-only fallback.
//! Protocol offsets and deletion lengths count UTF-8 bytes, not characters.

#[derive(Default)]
pub struct SurroundingText {
    current: Option<Snapshot>,
    pending: Option<Snapshot>,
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
        let cursor = cursor as usize;
        self.pending =
            (cursor == anchor as usize && cursor <= text.len() && text.is_char_boundary(cursor))
                .then_some(Snapshot { text, cursor });
    }

    pub fn done(&mut self) {
        self.current = self.pending.take();
    }

    /// Focus changes and our own edits invalidate both buffers. Never guess
    /// the cursor after an edit, or replay a late snapshot optimistically.
    pub fn invalidate(&mut self) {
        self.current = None;
        self.pending = None;
    }

    /// Verify that the authoritative surrounding text immediately before the
    /// cursor ends with `expected`. Returns `None` when the host has not
    /// provided a valid collapsed snapshot.
    pub fn matches_before_cursor(&self, expected: &str) -> Option<bool> {
        let snapshot = self.current.as_ref()?;
        Some(snapshot.text[..snapshot.cursor].ends_with(expected))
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
}
