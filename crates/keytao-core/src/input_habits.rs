//! Local, privacy-preserving next-word habit learning and suggestions.
//!
//! Stores `(context -> next_word)` pairs in a single append-friendly journal
//! file inside the IME control root (next to `keytao-ime.json`). Never logs
//! word text, never blocks on the key path, survives crashes and torn lines,
//! and coordinates cleanly across multiple processes via `file_lock`.

use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    fs::{self, File, OpenOptions},
    io::{ErrorKind, Read, Seek, SeekFrom, Write},
    path::Path,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

pub const HABITS_FILE: &str = ".keytao-input-habits";
pub const HABITS_LOCK_FILE: &str = ".keytao-input-habits.lock";
pub const INPUT_HABITS_SETTING: &str = "inputHabits";

pub const MAX_SUGGESTIONS: usize = 5;
pub const MAX_KEY_CHARS: usize = 24;
pub const MAX_VALUE_CHARS: usize = 16;
pub const RETENTION_DAYS: u64 = 180;
pub const RETENTION_SECS: u64 = RETENTION_DAYS * 86_400;
pub const DESKTOP_HABIT_DELAY_MS: u64 = 400;
pub const PAUSE_FLUSH_DELAY: Duration = Duration::from_secs(3);
pub const MAX_FLUSH_INTERVAL: Duration = Duration::from_secs(30);

const COMPOUND_MIN_COUNT: u32 = 3;
const BIGRAM_SEP: char = '\u{1f}';
const BIGRAM_STACK_BUF: usize = MAX_KEY_CHARS * 4 + 4;
const CLEAR_LOCK_TIMEOUT: Duration = Duration::from_secs(2);
const CLEAR_LOCK_POLL: Duration = Duration::from_millis(10);
const COMPACT_MIN_OPS: usize = 512;
const FORMAT_MAJOR_VERSION: u32 = 1;
const CLOCK_SKEW_GRACE_SECS: u64 = 3_600;

#[cfg(target_os = "ios")]
pub const DEFAULT_MAX_PAIRS: usize = 4_000;
#[cfg(not(target_os = "ios"))]
pub const DEFAULT_MAX_PAIRS: usize = 20_000;

/// Scoring parameters for habit ranking, exposed for deterministic replay evaluation.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ScoringParams {
    pub half_life_days: f64,
    pub bigram_base: f64,
    pub bigram_len_step: f64,
    pub unigram_base: f64,
    pub suffix_base: f64,
    pub unigram_len_step: f64,
}

impl Default for ScoringParams {
    fn default() -> Self {
        Self {
            half_life_days: 14.0,
            bigram_base: 2.4,
            bigram_len_step: 0.20,
            unigram_base: 1.0,
            suffix_base: 0.95,
            unigram_len_step: 0.25,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct InputHabitsSettings {
    pub enabled: bool,
}

impl Default for InputHabitsSettings {
    fn default() -> Self {
        Self { enabled: true }
    }
}

impl InputHabitsSettings {
    pub fn read(root: &Path) -> Self {
        crate::runtime_dirs::read_regular_file(&root.join(crate::english_mode::SETTINGS_FILE))
            .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
            .and_then(|mut value| {
                let settings = value.get_mut(INPUT_HABITS_SETTING)?;
                settings.is_object().then_some(())?;
                serde_json::from_value(settings.take()).ok()
            })
            .unwrap_or_default()
    }

    /// Update `inputHabits.enabled` in `keytao-ime.json` while preserving both
    /// unrelated top-level keys and unknown future keys inside `inputHabits`.
    pub fn write_enabled(root: &Path, enabled: bool) -> Result<Self, String> {
        crate::english_mode::update_ime_settings_json(root, "input habits settings", |object| {
            let entry = object
                .entry(INPUT_HABITS_SETTING.to_owned())
                .or_insert_with(|| serde_json::json!({}));
            if !entry.is_object() {
                *entry = serde_json::json!({});
            }
            if let Some(map) = entry.as_object_mut() {
                map.insert("enabled".into(), serde_json::Value::Bool(enabled));
            }
        })?;
        Ok(Self { enabled })
    }
}

pub fn unix_now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

fn unix_now_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_millis().min(u128::from(u64::MAX)) as u64)
}

pub fn is_invisible_or_control(ch: char) -> bool {
    ch.is_control()
        || matches!(
            ch,
            '\u{00AD}'
                | '\u{034F}'
                | '\u{061C}'
                | '\u{115F}'
                | '\u{1160}'
                | '\u{17B4}'
                | '\u{17B5}'
                | '\u{180E}'
                | '\u{200B}'
                | '\u{200E}'
                | '\u{200F}'
                | '\u{2028}'..='\u{202F}'
                | '\u{2060}'..='\u{206F}'
                | '\u{3164}'
                | '\u{FEFF}'
                | '\u{FFA0}'
                | '\u{FFFC}'
                | '\u{FFFD}'
        )
}

/// Characters that end a sentence or clause and break the learning chain.
pub fn is_chain_break_punct(ch: char) -> bool {
    matches!(
        ch,
        '。' | '！' | '？' | '!' | '?' | '\n' | '\r'
            | '，' | ',' | '、' | '；' | ';' | '：' | ':' | '…' | '—'
            | '｡' | '､'
    )
}

pub fn is_punctuation_char(ch: char) -> bool {
    ch.is_ascii_punctuation()
        || matches!(
            ch,
            '·' | '・'
                | '\u{2000}'..='\u{206F}'
                | '\u{3000}'..='\u{303F}'
                | '\u{FF01}'..='\u{FF0F}'
                | '\u{FF1A}'..='\u{FF20}'
                | '\u{FF3B}'..='\u{FF40}'
                | '\u{FF5B}'..='\u{FF65}'
        )
}

pub fn is_pure_punctuation_or_space(text: &str) -> bool {
    text.is_empty()
        || text
            .chars()
            .all(|ch| ch.is_whitespace() || is_punctuation_char(ch))
}

pub fn ends_with_chain_break(text: &str) -> bool {
    text.chars().next_back().is_some_and(is_chain_break_punct)
}

fn is_digit_char(ch: char) -> bool {
    ch.is_ascii_digit() || ('０'..='９').contains(&ch)
}

fn is_digit_separator(ch: char) -> bool {
    ch.is_whitespace()
        || matches!(
            ch,
            '-' | '－' | '–' | '—' | '_' | '.' | '/' | ',' | '，' | '·' | '・'
        )
}

/// Reject tokens made solely of digits and separators (e.g. `138`, `138-001`,
/// `424 242`, `12/34`, `+86 138`, `10:30`).
pub fn is_pure_digits_and_separators(text: &str) -> bool {
    let mut has_digit = false;
    for ch in text.chars() {
        if is_digit_char(ch) {
            has_digit = true;
        } else if ch.is_whitespace()
            || is_punctuation_char(ch)
            || matches!(ch, '+' | '-' | '－' | '—' | '–')
        {
            continue;
        } else {
            return false;
        }
    }
    has_digit
}

fn has_four_digits_over_parts(parts: &[&str]) -> bool {
    let mut run = 0usize;
    for part in parts {
        for ch in part.chars() {
            if is_digit_char(ch) {
                run += 1;
                if run >= 4 {
                    return true;
                }
            } else if run > 0 && is_digit_separator(ch) {
                continue;
            } else {
                run = 0;
            }
        }
    }
    false
}

fn has_four_consecutive_digits(text: &str) -> bool {
    has_four_digits_over_parts(&[text])
}

fn is_valid_tld(tld: &str) -> bool {
    if tld.len() >= 2 && tld.len() <= 24 && tld.bytes().all(|b| b.is_ascii_alphabetic()) {
        return true;
    }
    if let Some(rest) = tld.strip_prefix("xn--") {
        return rest.len() >= 2
            && rest.len() <= 59
            && rest.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            && !rest.starts_with('-')
            && !rest.ends_with('-');
    }
    false
}

fn is_valid_domain_host(host: &str) -> bool {
    if host.is_empty() || host.starts_with('.') || host.ends_with('.') || !host.contains('.') {
        return false;
    }
    let mut labels = host.split('.');
    let mut count = 0usize;
    let mut has_alpha_prefix = false;
    let mut last_label = "";
    for label in &mut labels {
        if label.is_empty()
            || label.starts_with('-')
            || label.ends_with('-')
            || !label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        {
            return false;
        }
        if count > 0 {
            if last_label.bytes().any(|b| b.is_ascii_alphabetic()) {
                has_alpha_prefix = true;
            }
        }
        last_label = label;
        count += 1;
    }
    count >= 2 && has_alpha_prefix && is_valid_tld(last_label)
}

fn looks_like_email(text: &str) -> bool {
    let bytes = text.as_bytes();
    for (at, &b) in bytes.iter().enumerate() {
        if b != b'@' {
            continue;
        }
        let mut local_start = at;
        while local_start > 0 {
            let prev = bytes[local_start - 1];
            if prev.is_ascii_alphanumeric() || matches!(prev, b'.' | b'_' | b'-' | b'+' | b'%') {
                local_start -= 1;
            } else {
                break;
            }
        }
        let local = text[local_start..at].trim_matches('.');
        if local.is_empty() || !local.bytes().any(|c| c.is_ascii_alphanumeric()) {
            continue;
        }
        let mut dom_end = at + 1;
        while dom_end < bytes.len() {
            let next = bytes[dom_end];
            if next.is_ascii_alphanumeric() || matches!(next, b'.' | b'-') {
                dom_end += 1;
            } else {
                break;
            }
        }
        let domain = text[at + 1..dom_end]
            .trim_end_matches('.')
            .to_ascii_lowercase();
        if is_valid_domain_host(&domain) {
            return true;
        }
    }
    false
}

fn looks_like_link(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    if lower.contains("://") || lower.contains("mailto:") {
        return true;
    }
    let bytes = lower.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        while i < bytes.len()
            && !(bytes[i].is_ascii_alphanumeric()
                || matches!(
                    bytes[i],
                    b'.' | b'-' | b'/' | b'?' | b'#' | b':' | b'_' | b'~' | b'%' | b'=' | b'&'
                ))
        {
            i += 1;
        }
        let start = i;
        while i < bytes.len()
            && (bytes[i].is_ascii_alphanumeric()
                || matches!(
                    bytes[i],
                    b'.' | b'-' | b'/' | b'?' | b'#' | b':' | b'_' | b'~' | b'%' | b'=' | b'&'
                ))
        {
            i += 1;
        }
        if start == i {
            break;
        }
        let run = &lower[start..i];
        if run.starts_with("www.") && run.len() > 4 {
            return true;
        }
        let host = run
            .split(['/', '?', '#', ':'])
            .next()
            .unwrap_or("")
            .trim_matches('.');
        if is_valid_domain_host(host) {
            return true;
        }
    }
    false
}

fn is_sensitive_token(text: &str) -> bool {
    is_pure_digits_and_separators(text)
        || has_four_consecutive_digits(text)
        || looks_like_email(text)
        || looks_like_link(text)
}

fn is_valid_token(text: &str, max_chars: usize) -> bool {
    if text.is_empty() || is_pure_punctuation_or_space(text) {
        return false;
    }
    let mut chars = 0usize;
    for ch in text.chars() {
        if is_invisible_or_control(ch) {
            return false;
        }
        chars += 1;
        if chars > max_chars {
            return false;
        }
    }
    !is_sensitive_token(text)
}

pub fn is_valid_key(text: &str) -> bool {
    is_valid_token(text, MAX_KEY_CHARS)
}

pub fn is_valid_value(text: &str) -> bool {
    is_valid_token(text, MAX_VALUE_CHARS)
}

pub fn is_valid_bigram(a1: &str, a2: &str) -> bool {
    is_valid_key(a1) && is_valid_key(a2) && (a1.chars().count() + a2.chars().count() <= MAX_KEY_CHARS)
}

fn encode_bigram<'a>(a1: &str, a2: &str, buf: &'a mut [u8; BIGRAM_STACK_BUF]) -> Option<&'a str> {
    let total = a1.len() + 1 + a2.len();
    if total > buf.len() {
        return None;
    }
    buf[..a1.len()].copy_from_slice(a1.as_bytes());
    buf[a1.len()] = BIGRAM_SEP as u8;
    buf[a1.len() + 1..total].copy_from_slice(a2.as_bytes());
    std::str::from_utf8(&buf[..total]).ok()
}

fn encode_bigram_owned(a1: &str, a2: &str) -> Arc<str> {
    let mut s = String::with_capacity(a1.len() + 1 + a2.len());
    s.push_str(a1);
    s.push(BIGRAM_SEP);
    s.push_str(a2);
    Arc::from(s)
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct PairEntry {
    is_bigram: bool,
    key: Arc<str>,
    text: Arc<str>,
    count: u32,
    last_used: u64,
    heap_idx: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum JournalOp {
    AddUnigram {
        a: Box<str>,
        b: Box<str>,
        delta: u32,
        last_used: u64,
    },
    AddBigram {
        a1: Box<str>,
        a2: Box<str>,
        b: Box<str>,
        delta: u32,
        last_used: u64,
    },
    ForgetUnigram {
        a: Box<str>,
        b: Box<str>,
    },
    ForgetBigram {
        a1: Box<str>,
        a2: Box<str>,
        b: Box<str>,
    },
}

/// A held-back pair waiting for the next commit or a normal context end before
/// being committed into the store (discarded if the user deletes right after).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PendingHabitLearn {
    pub prev2: Option<String>,
    pub prev1: String,
    pub next: String,
    pub learned_at: u64,
    pub clear_seq: u64,
}

/// Per-session unbroken commit chain in the current input field.
#[derive(Clone, Debug, Default)]
pub struct HabitChain {
    prev_commit: Option<String>,
    last_commit: Option<String>,
    recent_text: String,
    pending_learn: Option<PendingHabitLearn>,
}

const MAX_RECENT_TEXT_CHARS: usize = 64;

impl HabitChain {
    pub fn prev_commit(&self) -> Option<&str> {
        self.prev_commit.as_deref()
    }

    pub fn last_commit(&self) -> Option<&str> {
        self.last_commit.as_deref()
    }

    pub fn recent_text(&self) -> &str {
        &self.recent_text
    }

    pub fn has_pending(&self) -> bool {
        self.pending_learn.is_some()
    }

    /// Take the held-back pair to commit into the store on normal context end.
    pub fn take_pending(&mut self) -> Option<PendingHabitLearn> {
        self.pending_learn.take()
    }

    /// Tag any currently held-back pair with the runtime's current clear sequence
    /// so an external or in-process clear can never resurrect pre-clear pairs.
    pub(crate) fn tag_pending_clear_seq(&mut self, clear_seq: u64) {
        if let Some(pending) = self.pending_learn.as_mut() {
            pending.clear_seq = clear_seq;
        }
    }

    /// Discard the held-back pair (e.g. user deleted right after committing B)
    /// and break the chain.
    pub fn discard_and_break(&mut self) {
        self.pending_learn = None;
        self.prev_commit = None;
        self.last_commit = None;
        self.recent_text.clear();
    }

    /// Normal chain break: returns the held-back pair so the caller can commit
    /// it into the store before clearing the chain.
    pub fn finalize_and_break(&mut self) -> Option<PendingHabitLearn> {
        let pending = self.pending_learn.take();
        self.prev_commit = None;
        self.last_commit = None;
        self.recent_text.clear();
        pending
    }

    /// Process a committed text chunk. Returns:
    /// - `finalized`: any previously held-back pair that is now confirmed
    /// - `suggestable`: whether the chain is still unbroken and eligible for next-word lookup
    pub fn on_commit(&mut self, text: &str, now_secs: u64) -> (Option<PendingHabitLearn>, bool) {
        if text.is_empty() {
            return (None, false);
        }
        // Pure punctuation / whitespace (comma, period, 、, etc.): not learned,
        // confirms previous pair, breaks chain.
        if is_pure_punctuation_or_space(text) {
            return (self.finalize_and_break(), false);
        }
        // Control chars / newlines break the chain and confirm any prior pair.
        if text.chars().any(is_invisible_or_control) {
            return (self.finalize_and_break(), false);
        }
        // Sensitive tokens or 4+ digits formed across the join with recent commits:
        // never store, never retain in chain, confirm any prior valid pair and break.
        if is_sensitive_token(text) || has_four_digits_over_parts(&[&self.recent_text, text]) {
            return (self.finalize_and_break(), false);
        }

        let finalized = self.pending_learn.take();
        let ends_break = ends_with_chain_break(text);

        if is_valid_value(text) {
            if let Some(prev1) = self.last_commit.clone() {
                if is_valid_key(&prev1) && !has_four_digits_over_parts(&[&prev1, text]) {
                    let prev2 = self.prev_commit.clone().filter(|p2| {
                        is_valid_bigram(p2, &prev1)
                            && !has_four_digits_over_parts(&[p2, &prev1, text])
                    });
                    self.pending_learn = Some(PendingHabitLearn {
                        prev2,
                        prev1,
                        next: text.to_owned(),
                        learned_at: now_secs,
                        clear_seq: 0,
                    });
                }
            }
        }

        if ends_break {
            // Confirm this pair immediately if the commit ended a sentence?
            // Wait: if user typed A then "好的。" and immediately deletes "好的。",
            // keeping it in pending_learn would let delete cancel it; breaking the
            // chain prevents suggesting after "。" or pairing the next sentence.
            self.prev_commit = None;
            self.last_commit = None;
            self.recent_text.clear();
            return (finalized, false);
        }

        self.prev_commit = self.last_commit.take();
        self.last_commit = Some(text.to_owned());
        self.append_recent_text(text);
        (finalized, true)
    }

    /// Handle an accepted inline correction that replaced the tail of the
    /// previous commit: drop the typo's held-back pair and replace `last_commit`
    /// with the corrected text.
    pub fn on_inline_correction(&mut self, delete_chars: usize, commit_text: &str, now_secs: u64) -> bool {
        // Discard any unconfirmed pair involving the typo.
        self.pending_learn = None;
        // Trim `delete_chars` from recent_text.
        let keep = self.recent_text.chars().count().saturating_sub(delete_chars);
        if let Some((idx, _)) = self.recent_text.char_indices().nth(keep) {
            self.recent_text.truncate(idx);
        } else if keep == 0 {
            self.recent_text.clear();
        }
        // Reset last_commit if the deletion reached into or past it.
        if let Some(last) = &self.last_commit {
            if delete_chars >= last.chars().count() {
                self.last_commit = self.prev_commit.take();
            } else {
                let remain = last.chars().count() - delete_chars;
                let prefix: String = last.chars().take(remain).collect();
                self.last_commit = Some(prefix);
            }
        }
        if commit_text.is_empty()
            || is_pure_punctuation_or_space(commit_text)
            || commit_text.chars().any(is_invisible_or_control)
            || is_sensitive_token(commit_text)
            || has_four_digits_over_parts(&[&self.recent_text, commit_text])
        {
            self.discard_and_break();
            return false;
        }
        let ends_break = ends_with_chain_break(commit_text);
        if is_valid_value(commit_text) {
            if let Some(prev1) = self.last_commit.clone() {
                if is_valid_key(&prev1) && !has_four_digits_over_parts(&[&prev1, commit_text]) {
                    let prev2 = self.prev_commit.clone().filter(|p2| {
                        is_valid_bigram(p2, &prev1)
                            && !has_four_digits_over_parts(&[p2, &prev1, commit_text])
                    });
                    self.pending_learn = Some(PendingHabitLearn {
                        prev2,
                        prev1,
                        next: commit_text.to_owned(),
                        learned_at: now_secs,
                        clear_seq: 0,
                    });
                }
            }
        }
        if ends_break {
            self.prev_commit = None;
            self.last_commit = None;
            self.recent_text.clear();
            return false;
        }
        self.prev_commit = self.last_commit.take();
        self.last_commit = Some(commit_text.to_owned());
        self.append_recent_text(commit_text);
        true
    }

    fn append_recent_text(&mut self, text: &str) {
        self.recent_text.push_str(text);
        let char_count = self.recent_text.chars().count();
        if char_count > MAX_RECENT_TEXT_CHARS {
            let drop_chars = char_count - MAX_RECENT_TEXT_CHARS;
            if let Some((byte_idx, _)) = self.recent_text.char_indices().nth(drop_chars) {
                self.recent_text.drain(..byte_idx);
            }
        }
    }
}

/// Snapshot of the keys consulted for a context so `forget_suggestion` removes
/// every entry that would produce the suggestion for this context.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LookupContext {
    pub prev_commit: Option<String>,
    pub last_commit: String,
    pub recent_text: String,
}

impl LookupContext {
    pub fn from_chain(chain: &HabitChain) -> Option<Self> {
        let last_commit = chain.last_commit()?.to_owned();
        Some(Self {
            prev_commit: chain.prev_commit().map(str::to_owned),
            last_commit,
            recent_text: chain.recent_text().to_owned(),
        })
    }
}

/// Parsed `H` header line.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct ParsedHeader {
    clear_epoch: u64,
    rewrite_seq: u64,
    major_version: u32,
}

/// Cursor tracking what a [`HabitStore`] has already observed on disk.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct SyncCursor {
    pub clear_epoch: u64,
    pub rewrite_seq: u64,
    pub read_offset: u64,
    pub loaded: bool,
    pub file_seen: bool,
    pub read_only_disk: bool,
    pub max_pairs: usize,
}

impl Default for SyncCursor {
    fn default() -> Self {
        Self {
            clear_epoch: 0,
            rewrite_seq: 0,
            read_offset: 0,
            loaded: false,
            file_seen: false,
            read_only_disk: false,
            max_pairs: DEFAULT_MAX_PAIRS,
        }
    }
}

/// Outcome of inspecting the habits file off the in-memory mutex.
/// Heavy file parsing always happens BEFORE acquiring the in-memory lock.
pub(crate) enum DiskSync {
    NoChange,
    DeletedExternally,
    Cleared {
        parsed: Box<HabitStore>,
    },
    Reload {
        parsed: Box<HabitStore>,
    },
    Append {
        ops: Vec<JournalOp>,
        new_offset: u64,
    },
}

/// Detached flush batch captured briefly under the in-memory mutex so disk I/O
/// never blocks key-path lookups or learning.
pub(crate) struct FlushBatch {
    cursor: SyncCursor,
    ops: Vec<JournalOp>,
    should_compact: bool,
    needs_full_rewrite: bool,
}

/// Outcome of a detached disk flush.
pub(crate) enum FlushOutcome {
    Retry(Vec<JournalOp>, bool),
    ReadOnly,
    DeletedExternally,
    Cleared {
        parsed: Box<HabitStore>,
    },
    Reloaded {
        parsed: Box<HabitStore>,
    },
    AppliedFast {
        peer_ops: Vec<JournalOp>,
        new_cursor: SyncCursor,
        appended_ops: usize,
    },
}

/// In-memory habit store with crash-safe journal persistence and O(log N)
/// indexed min-heap eviction.
pub struct HabitStore {
    entries: Vec<Option<PairEntry>>,
    free_slots: Vec<u32>,
    heap: Vec<u32>,
    unigrams: HashMap<Arc<str>, Vec<u32>>,
    bigrams: HashMap<Arc<str>, Vec<u32>>,
    total_pairs: usize,
    max_pairs: usize,
    scoring: ScoringParams,
    clear_epoch: u64,
    rewrite_seq: u64,
    read_offset: u64,
    journal_ops: usize,
    loaded: bool,
    file_seen: bool,
    read_only_disk: bool,
    needs_full_rewrite: bool,
    pending_ops: Vec<JournalOp>,
}

impl Default for HabitStore {
    fn default() -> Self {
        Self::new()
    }
}

impl HabitStore {
    pub fn new() -> Self {
        Self::with_limit(DEFAULT_MAX_PAIRS)
    }

    pub fn with_limit(max_pairs: usize) -> Self {
        Self {
            entries: Vec::new(),
            free_slots: Vec::new(),
            heap: Vec::new(),
            unigrams: HashMap::new(),
            bigrams: HashMap::new(),
            total_pairs: 0,
            max_pairs: max_pairs.max(1),
            scoring: ScoringParams::default(),
            clear_epoch: 0,
            rewrite_seq: 0,
            read_offset: 0,
            journal_ops: 0,
            loaded: false,
            file_seen: false,
            read_only_disk: false,
            needs_full_rewrite: false,
            pending_ops: Vec::new(),
        }
    }

    pub fn with_scoring(mut self, scoring: ScoringParams) -> Self {
        self.scoring = scoring;
        self
    }

    pub fn set_scoring(&mut self, scoring: ScoringParams) {
        self.scoring = scoring;
    }

    pub fn is_loaded(&self) -> bool {
        self.loaded
    }

    pub fn is_read_only_disk(&self) -> bool {
        self.read_only_disk
    }

    pub fn has_pending_writes(&self) -> bool {
        !self.pending_ops.is_empty() || self.needs_full_rewrite
    }

    pub fn pair_count(&self) -> usize {
        self.total_pairs
    }

    pub fn max_pairs(&self) -> usize {
        self.max_pairs
    }

    pub(crate) fn reset_for_new_root(&mut self) -> Option<Box<HabitStore>> {
        let scoring = self.scoring;
        let max_pairs = self.max_pairs;
        let old = std::mem::replace(self, Self::with_limit(max_pairs).with_scoring(scoring));
        Some(Box::new(old))
    }

    pub(crate) fn cursor(&self) -> SyncCursor {
        SyncCursor {
            clear_epoch: self.clear_epoch,
            rewrite_seq: self.rewrite_seq,
            read_offset: self.read_offset,
            loaded: self.loaded,
            file_seen: self.file_seen,
            read_only_disk: self.read_only_disk,
            max_pairs: self.max_pairs,
        }
    }

    /// Inspect disk and parse any changed file **outside** the in-memory mutex.
    /// Non-blocking on lock; never follows symlinks.
    pub(crate) fn read_disk_sync(root: &Path, cursor: SyncCursor, now_secs: u64) -> DiskSync {
        let path = root.join(HABITS_FILE);
        match fs::symlink_metadata(&path) {
            Ok(meta) if meta.file_type().is_symlink() => return DiskSync::NoChange,
            Ok(meta) if meta.is_file() => {}
            _ => {
                return if cursor.file_seen {
                    DiskSync::DeletedExternally
                } else {
                    DiskSync::NoChange
                };
            }
        }
        let Ok(lock) = open_lock_file(root) else {
            // Read-only root: still allow initial read once if file exists.
            if !cursor.loaded {
                if let Ok(bytes) = read_regular_nofollow(&path) {
                    let mut parsed = HabitStore::with_limit(cursor.max_pairs);
                    parsed.file_seen = true;
                    parsed.load_bytes(&bytes, now_secs);
                    return DiskSync::Reload {
                        parsed: Box::new(parsed),
                    };
                }
            }
            return DiskSync::NoChange;
        };
        if crate::lock_file(&lock, false).is_err() {
            return DiskSync::NoChange;
        }
        inspect_disk_under_lock(root, cursor, now_secs)
    }

    /// Swap a previously parsed [`DiskSync`] into memory (microseconds, no I/O,
    /// no full-file parsing under lock). Returns `(old_store_to_drop, was_cleared)`
    /// so the caller can deallocate the old store outside the mutex.
    pub(crate) fn apply_disk_sync(
        &mut self,
        sync: DiskSync,
        now_secs: u64,
    ) -> (Option<Box<HabitStore>>, bool) {
        match sync {
            DiskSync::NoChange => {
                self.loaded = true;
                (None, false)
            }
            DiskSync::DeletedExternally => {
                let scoring = self.scoring;
                let max_pairs = self.max_pairs;
                let mut replacement = Self::with_limit(max_pairs).with_scoring(scoring);
                replacement.loaded = true;
                let old = std::mem::replace(self, replacement);
                (Some(Box::new(old)), true)
            }
            DiskSync::Cleared { mut parsed } => {
                parsed.scoring = self.scoring;
                parsed.loaded = true;
                let old = std::mem::replace(self, *parsed);
                (Some(Box::new(old)), true)
            }
            DiskSync::Reload { mut parsed } => {
                parsed.scoring = self.scoring;
                parsed.loaded = true;
                let pending = std::mem::take(&mut self.pending_ops);
                let had_full_rewrite = self.needs_full_rewrite;
                if had_full_rewrite && !parsed.read_only_disk {
                    let snapshot = self.snapshot_ops();
                    for op in snapshot {
                        parsed.apply_op(&op, false, now_secs);
                    }
                    parsed.needs_full_rewrite = true;
                } else {
                    for op in pending {
                        parsed.apply_op(&op, !parsed.read_only_disk, now_secs);
                    }
                }
                if parsed.total_pairs > parsed.max_pairs {
                    parsed.evict_to_limit();
                }
                let old = std::mem::replace(self, *parsed);
                (Some(Box::new(old)), false)
            }
            DiskSync::Append { ops, new_offset } => {
                self.file_seen = true;
                for op in ops {
                    self.apply_op(&op, false, now_secs);
                    self.journal_ops += 1;
                }
                self.read_offset = new_offset;
                self.loaded = true;
                if self.total_pairs > self.max_pairs {
                    self.evict_to_limit();
                }
                (None, false)
            }
        }
    }

    fn snapshot_ops(&self) -> Vec<JournalOp> {
        let mut ops = Vec::with_capacity(self.total_pairs);
        for slot in &self.entries {
            let Some(entry) = slot else { continue };
            if entry.is_bigram {
                if let Some((a1, a2)) = entry.key.split_once(BIGRAM_SEP) {
                    ops.push(JournalOp::AddBigram {
                        a1: a1.into(),
                        a2: a2.into(),
                        b: entry.text.as_ref().into(),
                        delta: entry.count,
                        last_used: entry.last_used,
                    });
                }
            } else {
                ops.push(JournalOp::AddUnigram {
                    a: entry.key.as_ref().into(),
                    b: entry.text.as_ref().into(),
                    delta: entry.count,
                    last_used: entry.last_used,
                });
            }
        }
        ops
    }

    /// Drain pending journal ops into a detached batch for off-mutex disk flush.
    pub(crate) fn take_flush_batch(&mut self) -> Option<FlushBatch> {
        if self.read_only_disk || (self.pending_ops.is_empty() && !self.needs_full_rewrite) {
            return None;
        }
        let needs_full_rewrite = std::mem::take(&mut self.needs_full_rewrite);
        let ops = if needs_full_rewrite {
            self.pending_ops.clear();
            self.pending_ops.shrink_to_fit();
            self.snapshot_ops()
        } else {
            std::mem::take(&mut self.pending_ops)
        };
        let should_compact = needs_full_rewrite
            || (self.journal_ops + ops.len() >= COMPACT_MIN_OPS
                && self.journal_ops + ops.len() >= self.total_pairs.max(1));
        Some(FlushBatch {
            cursor: self.cursor(),
            ops,
            should_compact,
            needs_full_rewrite,
        })
    }

    /// Execute a detached flush on disk without holding the in-memory mutex.
    pub(crate) fn execute_flush_batch(root: &Path, batch: FlushBatch, now_secs: u64) -> FlushOutcome {
        if batch.cursor.read_only_disk {
            return FlushOutcome::ReadOnly;
        }
        let path = root.join(HABITS_FILE);
        if is_symlink_path(&path) {
            return FlushOutcome::Retry(batch.ops, batch.needs_full_rewrite);
        }
        let Ok(lock) = open_lock_file(root) else {
            return FlushOutcome::Retry(batch.ops, batch.needs_full_rewrite);
        };
        if crate::lock_file(&lock, false).is_err() {
            return FlushOutcome::Retry(batch.ops, batch.needs_full_rewrite);
        }
        let sync = inspect_disk_under_lock(root, batch.cursor, now_secs);
        match sync {
            DiskSync::Cleared { parsed } => {
                // External clear happened: drop pre-clear ops and never write them back!
                return FlushOutcome::Cleared { parsed };
            }
            DiskSync::DeletedExternally => {
                // External file deletion acts as a clear: never resurrect pre-delete ops!
                return FlushOutcome::DeletedExternally;
            }
            DiskSync::Reload { ref parsed } if parsed.read_only_disk => {
                // Newer major version on disk: read as far as possible, never overwrite!
                let DiskSync::Reload { parsed } = sync else {
                    unreachable!()
                };
                return FlushOutcome::Reloaded { parsed };
            }
            _ => {}
        }

        let (epoch, rewrite, read_offset) = match &sync {
            DiskSync::NoChange => (
                batch.cursor.clear_epoch,
                batch.cursor.rewrite_seq,
                batch.cursor.read_offset,
            ),
            DiskSync::Reload { parsed } => (
                parsed.clear_epoch,
                parsed.rewrite_seq,
                parsed.read_offset,
            ),
            DiskSync::Append { new_offset, .. } => (
                batch.cursor.clear_epoch,
                batch.cursor.rewrite_seq,
                *new_offset,
            ),
            DiskSync::Cleared { .. } | DiskSync::DeletedExternally => unreachable!(),
        };

        if batch.should_compact || batch.needs_full_rewrite {
            // Build compacted snapshot from disk + batch ops (preserving `max_pairs`).
            let mut merged = match sync {
                DiskSync::Reload { parsed } => *parsed,
                _ => {
                    let mut store = HabitStore::with_limit(batch.cursor.max_pairs);
                    if let Ok(bytes) = read_regular_nofollow(&path) {
                        store.file_seen = true;
                        store.load_bytes(&bytes, now_secs);
                    }
                    store
                }
            };
            if merged.read_only_disk {
                return FlushOutcome::Reloaded {
                    parsed: Box::new(merged),
                };
            }
            for op in &batch.ops {
                merged.apply_op(op, false, now_secs);
            }
            merged.clear_epoch = merged.clear_epoch.max(epoch);
            merged.rewrite_seq = merged.rewrite_seq.max(rewrite);
            if merged.write_compacted_under_lock(&path, now_secs).is_err() {
                return FlushOutcome::Retry(batch.ops, batch.needs_full_rewrite);
            }
            return FlushOutcome::Reloaded {
                parsed: Box::new(merged),
            };
        }

        // Append-only fast path.
        if let Some(parent) = path.parent() {
            if fs::create_dir_all(parent).is_err() {
                return FlushOutcome::Retry(batch.ops, batch.needs_full_rewrite);
            }
        }
        let (needs_header, needs_leading_newline) = match inspect_append_boundary(&path) {
            Ok(flags) => flags,
            Err(_) => return FlushOutcome::Retry(batch.ops, batch.needs_full_rewrite),
        };
        let mut buf = Vec::with_capacity(batch.ops.len() * 48 + 32);
        if needs_header {
            let _ = writeln!(buf, "H\t{epoch}\t{rewrite}\tv{FORMAT_MAJOR_VERSION}");
        } else if needs_leading_newline {
            buf.push(b'\n');
        }
        for op in &batch.ops {
            write_journal_op(&mut buf, op);
        }
        let Ok(mut file) = open_owner_only_append(&path) else {
            return FlushOutcome::Retry(batch.ops, batch.needs_full_rewrite);
        };
        let Ok(new_len) = append_or_truncate(&mut file, &buf) else {
            return FlushOutcome::Retry(batch.ops, batch.needs_full_rewrite);
        };
        let appended_ops = batch.ops.len();
        match sync {
            DiskSync::Reload { mut parsed } => {
                // Own entries MUST survive peer compaction: replay `batch.ops`
                // onto the parsed peer snapshot outside the mutex!
                for op in &batch.ops {
                    parsed.apply_op(op, false, now_secs);
                }
                if parsed.total_pairs > parsed.max_pairs {
                    parsed.evict_to_limit();
                }
                parsed.read_offset = new_len;
                parsed.journal_ops += appended_ops;
                parsed.loaded = true;
                parsed.file_seen = true;
                FlushOutcome::Reloaded { parsed }
            }
            DiskSync::Append { ops: peer_ops, .. } => FlushOutcome::AppliedFast {
                peer_ops,
                new_cursor: SyncCursor {
                    clear_epoch: epoch,
                    rewrite_seq: rewrite,
                    read_offset: new_len,
                    loaded: true,
                    file_seen: true,
                    read_only_disk: false,
                    max_pairs: batch.cursor.max_pairs,
                },
                appended_ops,
            },
            DiskSync::NoChange => FlushOutcome::AppliedFast {
                peer_ops: Vec::new(),
                new_cursor: SyncCursor {
                    clear_epoch: epoch,
                    rewrite_seq: rewrite,
                    read_offset: new_len.max(read_offset),
                    loaded: true,
                    file_seen: true,
                    read_only_disk: false,
                    max_pairs: batch.cursor.max_pairs,
                },
                appended_ops,
            },
            DiskSync::Cleared { .. } | DiskSync::DeletedExternally => unreachable!(),
        }
    }

    /// Reconcile a detached flush outcome back into the in-memory store.
    /// Returns `(old_store_to_drop_outside_lock, was_cleared)`.
    pub(crate) fn apply_flush_outcome(
        &mut self,
        outcome: FlushOutcome,
        now_secs: u64,
    ) -> (Option<Box<HabitStore>>, bool) {
        match outcome {
            FlushOutcome::ReadOnly => (None, false),
            FlushOutcome::Retry(mut ops, was_full_rewrite) => {
                if self.read_only_disk {
                    self.pending_ops.clear();
                    self.needs_full_rewrite = false;
                    return (None, false);
                }
                if was_full_rewrite
                    || self.needs_full_rewrite
                    || ops.len().saturating_add(self.pending_ops.len()) >= self.max_pairs
                {
                    self.pending_ops.clear();
                    self.pending_ops.shrink_to_fit();
                    self.needs_full_rewrite = true;
                } else {
                    ops.append(&mut self.pending_ops);
                    self.pending_ops = ops;
                }
                (None, false)
            }
            FlushOutcome::DeletedExternally => {
                self.apply_disk_sync(DiskSync::DeletedExternally, now_secs)
            }
            FlushOutcome::Cleared { parsed } => {
                self.apply_disk_sync(DiskSync::Cleared { parsed }, now_secs)
            }
            FlushOutcome::Reloaded { mut parsed } => {
                parsed.scoring = self.scoring;
                parsed.loaded = true;
                // Replay any new ops learned while the flush was in flight.
                let inflight_pending = std::mem::take(&mut self.pending_ops);
                let inflight_full = std::mem::take(&mut self.needs_full_rewrite);
                if inflight_full && !parsed.read_only_disk {
                    for op in self.snapshot_ops() {
                        parsed.apply_op(&op, false, now_secs);
                    }
                    parsed.needs_full_rewrite = true;
                } else {
                    for op in inflight_pending {
                        parsed.apply_op(&op, !parsed.read_only_disk, now_secs);
                    }
                }
                if parsed.total_pairs > parsed.max_pairs {
                    parsed.evict_to_limit();
                }
                let old = std::mem::replace(self, *parsed);
                (Some(Box::new(old)), false)
            }
            FlushOutcome::AppliedFast {
                peer_ops,
                new_cursor,
                appended_ops,
            } => {
                for op in peer_ops {
                    self.apply_op(&op, false, now_secs);
                    self.journal_ops += 1;
                }
                if self.total_pairs > self.max_pairs {
                    self.evict_to_limit();
                }
                self.clear_epoch = new_cursor.clear_epoch;
                self.rewrite_seq = new_cursor.rewrite_seq;
                self.read_offset = new_cursor.read_offset;
                self.loaded = true;
                self.file_seen = true;
                self.journal_ops += appended_ops;
                (None, false)
            }
        }
    }

    /// Learn a confirmed pair `(prev1 -> next)` and optional bigram
    /// `(prev2, prev1) -> next` at timestamp `now_secs`.
    pub fn learn_pair(
        &mut self,
        prev2: Option<&str>,
        prev1: &str,
        next: &str,
        now_secs: u64,
    ) -> bool {
        if !is_valid_key(prev1)
            || !is_valid_value(next)
            || has_four_digits_over_parts(&[prev1, next])
        {
            return false;
        }
        if let Some(a1) = prev2 {
            if has_four_digits_over_parts(&[a1, prev1, next]) {
                return false;
            }
        }
        self.insert_unigram(prev1, next, 1, now_secs, true);
        if let Some(a1) = prev2 {
            if is_valid_bigram(a1, prev1) {
                self.insert_bigram(a1, prev1, next, 1, now_secs, true);
            }
        }
        if self.total_pairs > self.max_pairs {
            self.evict_to_limit();
        }
        true
    }

    pub fn learn_pending(&mut self, pending: PendingHabitLearn) -> bool {
        self.learn_pair(
            pending.prev2.as_deref(),
            &pending.prev1,
            &pending.next,
            pending.learned_at,
        )
    }

    /// Suggest up to `MAX_SUGGESTIONS` (5) next words for the given context at `now_secs`.
    /// Zero `HashMap` allocation: scans each matched list into a fixed top-6 buffer
    /// (since scores combine by `max`, at most `MAX_SUGGESTIONS + 1` items per source
    /// can ever place in the final top 5 even with the repeated-word filter).
    pub fn suggest(&self, ctx: &LookupContext, now_secs: u64) -> Vec<String> {
        const TOP_K: usize = MAX_SUGGESTIONS + 1;
        type Scored<'a> = (&'a str, f64, u64, u32);

        let repeated_word = ctx
            .prev_commit
            .as_deref()
            .filter(|prev| *prev == ctx.last_commit);

        let mut merged: [Option<Scored<'_>>; TOP_K * 3] = [None; TOP_K * 3];
        let mut merged_len = 0usize;

        let better = |a: &Scored<'_>, b: &Scored<'_>| -> bool {
            match a.1.total_cmp(&b.1) {
                std::cmp::Ordering::Greater => true,
                std::cmp::Ordering::Less => false,
                std::cmp::Ordering::Equal => (a.2, a.3, std::cmp::Reverse(a.0))
                    > (b.2, b.3, std::cmp::Reverse(b.0)),
            }
        };

        let mut collect_top = |ids: &[u32], match_weight: f64| {
            let mut local: [Option<Scored<'_>>; TOP_K] = [None; TOP_K];
            let mut local_len = 0usize;
            for &id in ids {
                let Some(entry) = self.entries[id as usize].as_ref() else {
                    continue;
                };
                if is_expired(entry.last_used, now_secs) {
                    continue;
                }
                let text = entry.text.as_ref();
                if repeated_word == Some(text) {
                    continue;
                }
                let score =
                    compute_score(entry.count, entry.last_used, now_secs, match_weight, &self.scoring);
                let cand: Scored<'_> = (text, score, entry.last_used, entry.count);
                if local_len == TOP_K && !better(&cand, local[TOP_K - 1].as_ref().unwrap()) {
                    continue;
                }
                let mut pos = local_len.min(TOP_K - 1);
                if local_len < TOP_K {
                    local_len += 1;
                }
                while pos > 0 && better(&cand, local[pos - 1].as_ref().unwrap()) {
                    local[pos] = local[pos - 1];
                    pos -= 1;
                }
                local[pos] = Some(cand);
            }
            for cand in local.into_iter().take(local_len).flatten() {
                if let Some(existing) = merged[..merged_len]
                    .iter_mut()
                    .flatten()
                    .find(|item| item.0 == cand.0)
                {
                    if better(&cand, existing) {
                        *existing = cand;
                    }
                } else if merged_len < merged.len() {
                    merged[merged_len] = Some(cand);
                    merged_len += 1;
                }
            }
        };

        let last_chars = ctx.last_commit.chars().count();
        let mut matched_whole = false;

        // 1. Two-commit bigram match (A1, A2).
        if let Some(a1) = ctx.prev_commit.as_deref() {
            let mut buf = [0u8; BIGRAM_STACK_BUF];
            if let Some(key) = encode_bigram(a1, &ctx.last_commit, &mut buf) {
                if let Some(ids) = self.bigrams.get(key) {
                    let len = (a1.chars().count() + last_chars).min(12) as f64;
                    let weight = self.scoring.bigram_base + self.scoring.bigram_len_step * len;
                    collect_top(ids, weight);
                    if !ids.is_empty() {
                        matched_whole = true;
                    }
                }
            }
        }

        // 2. Exact unigram commit match A2.
        if last_chars > 0 && last_chars <= MAX_KEY_CHARS {
            if let Some(ids) = self.unigrams.get(ctx.last_commit.as_str()) {
                let len = last_chars.min(8) as f64;
                let weight = self.scoring.unigram_base + self.scoring.unigram_len_step * len;
                collect_top(ids, weight);
                if !ids.is_empty() {
                    matched_whole = true;
                }
            }
        }

        // 3. Suffix lookup on unbroken recent history without a dictionary.
        let min_suffix_chars = if last_chars == 1 { 1 } else { 2 };
        let hist = if ctx.recent_text.is_empty() {
            ctx.last_commit.as_str()
        } else {
            ctx.recent_text.as_str()
        };
        if let Some((suffix_len, ids)) =
            self.longest_known_suffix(hist, last_chars, min_suffix_chars, matched_whole)
        {
            let len = suffix_len.min(8) as f64;
            let weight = self.scoring.suffix_base + self.scoring.unigram_len_step * len;
            collect_top(ids, weight);
        }

        let mut ranked: Vec<Scored<'_>> = merged[..merged_len].iter().flatten().copied().collect();
        ranked.sort_by(|a, b| {
            b.1.total_cmp(&a.1)
                .then_with(|| b.2.cmp(&a.2))
                .then_with(|| b.3.cmp(&a.3))
                .then_with(|| a.0.cmp(b.0))
        });

        let mut results: Vec<String> = ranked
            .into_iter()
            .take(MAX_SUGGESTIONS)
            .map(|(text, _, _, _)| text.to_owned())
            .collect();

        // Compound 2-step suggestion: if the best next word has one clearly
        // dominant follower (count >= 3 and > half of its followers), offer
        // both joined (<= 16 chars) right after the best one.
        if let Some(best) = results.first().cloned() {
            if let Some(second) = self.dominant_follower(&best, now_secs) {
                if best.chars().count() + second.chars().count() <= MAX_VALUE_CHARS {
                    let mut joined = String::with_capacity(best.len() + second.len());
                    joined.push_str(&best);
                    joined.push_str(second);
                    if repeated_word != Some(joined.as_str()) {
                        if let Some(existing) = results.iter().position(|item| item == &joined) {
                            if existing > 1 {
                                results.remove(existing);
                                results.insert(1, joined);
                            }
                        } else {
                            results.insert(1, joined);
                            results.truncate(MAX_SUGGESTIONS);
                        }
                    }
                }
            }
        }

        results
    }

    /// Remove every entry that would produce `suggestion` for `ctx` (Rule 10).
    pub fn forget_suggestion(&mut self, ctx: &LookupContext, suggestion: &str, now_secs: u64) -> bool {
        if suggestion.is_empty() {
            return false;
        }
        let mut removed = false;
        let last_chars = ctx.last_commit.chars().count();

        // 1. Direct bigram match.
        if let Some(a1) = ctx.prev_commit.as_deref() {
            let mut buf = [0u8; BIGRAM_STACK_BUF];
            if let Some(key) = encode_bigram(a1, &ctx.last_commit, &mut buf) {
                if self.remove_bigram_entry(key, a1, &ctx.last_commit, suggestion, true) {
                    removed = true;
                }
            }
        }

        // 2. Direct unigram match on `last_commit`.
        if self.remove_unigram_entry(&ctx.last_commit, suggestion, true) {
            removed = true;
        }

        // 3. Any suffix of `recent_text` that contains `suggestion`.
        let hist = if ctx.recent_text.is_empty() {
            ctx.last_commit.as_str()
        } else {
            ctx.recent_text.as_str()
        };
        let min_suffix_chars = if last_chars == 1 { 1 } else { 2 };
        let matching_suffixes: Vec<String> = self
            .suffix_keys_with_value(hist, min_suffix_chars, suggestion)
            .into_iter()
            .map(str::to_owned)
            .collect();
        for key in matching_suffixes {
            if self.remove_unigram_entry(&key, suggestion, true) {
                removed = true;
            }
        }

        // 4. If `suggestion` would still be generated as a compound 2-step
        //    `best + dominant_follower(best)`, remove that dominant link too.
        let current = self.suggest(ctx, now_secs);
        if current.len() >= 2 && current[1] == suggestion {
            let best = &current[0];
            if let Some(second) = suggestion.strip_prefix(best.as_str()) {
                if !second.is_empty() && self.remove_unigram_entry(best, second, true) {
                    removed = true;
                }
            }
        }

        removed
    }

    pub fn clear_in_memory(&mut self) {
        self.entries.clear();
        self.free_slots.clear();
        self.heap.clear();
        self.unigrams.clear();
        self.bigrams.clear();
        self.total_pairs = 0;
        self.pending_ops.clear();
        self.pending_ops.shrink_to_fit();
        self.needs_full_rewrite = false;
    }

    /// Prune expired (> 180 days) entries, clamp future-jumped timestamps, and
    /// enforce `max_pairs`.
    pub fn prune(&mut self, now_secs: u64) -> usize {
        let before = self.total_pairs;
        let mut to_remove = Vec::new();
        let mut clamped_ids = Vec::new();
        for (idx, slot) in self.entries.iter_mut().enumerate() {
            let Some(entry) = slot.as_mut() else {
                continue;
            };
            if is_expired(entry.last_used, now_secs) {
                to_remove.push(idx as u32);
            } else if entry.last_used > now_secs.saturating_add(CLOCK_SKEW_GRACE_SECS) {
                entry.last_used = now_secs;
                clamped_ids.push(idx as u32);
            }
        }
        for id in clamped_ids {
            self.heap_update(id);
        }
        for id in to_remove {
            let heap_idx = self.entries[id as usize].as_ref().unwrap().heap_idx as usize;
            self.heap_remove_at(heap_idx);
            self.detach_entry(id);
        }
        if self.total_pairs > self.max_pairs {
            self.evict_to_limit();
        }
        before.saturating_sub(self.total_pairs)
    }

    /// Approximate heap bytes owned by the store (including hashbrown bucket
    /// tables, arena/heap buffers, `Arc<str>` headers, and `pending_ops`).
    pub fn estimated_heap_bytes(&self) -> usize {
        // hashbrown allocates `(cap * 8 / 7).next_power_of_two()` buckets (min 4),
        // with `size_of::<(K, V)>()` per bucket plus 1 control byte + 16 group bytes.
        let hashbrown_buckets = |cap: usize| -> usize {
            if cap == 0 {
                0
            } else {
                let raw = (cap.saturating_mul(8) / 7).max(4).next_power_of_two();
                raw * (std::mem::size_of::<(Arc<str>, Vec<u32>)>() + 1) + 16
            }
        };
        let arc_str_bytes = |len: usize| -> usize {
            // 2 * usize strong/weak refcounts + UTF-8 bytes.
            2 * std::mem::size_of::<usize>() + len
        };
        let map_bytes = |map: &HashMap<Arc<str>, Vec<u32>>| -> usize {
            let table = hashbrown_buckets(map.capacity());
            let entries: usize = map
                .iter()
                .map(|(k, v)| arc_str_bytes(k.len()) + v.capacity() * std::mem::size_of::<u32>())
                .sum();
            table + entries
        };
        let arena_bytes = self.entries.capacity() * std::mem::size_of::<Option<PairEntry>>()
            + self.free_slots.capacity() * std::mem::size_of::<u32>()
            + self.heap.capacity() * std::mem::size_of::<u32>()
            + self
                .entries
                .iter()
                .flatten()
                .map(|e| arc_str_bytes(e.text.len()))
                .sum::<usize>();
        let pending_bytes = self.pending_ops.capacity() * std::mem::size_of::<JournalOp>()
            + self
                .pending_ops
                .iter()
                .map(|op| match op {
                    JournalOp::AddUnigram { a, b, .. } | JournalOp::ForgetUnigram { a, b } => {
                        a.len() + b.len()
                    }
                    JournalOp::AddBigram { a1, a2, b, .. }
                    | JournalOp::ForgetBigram { a1, a2, b } => a1.len() + a2.len() + b.len(),
                })
                .sum::<usize>();
        map_bytes(&self.unigrams) + map_bytes(&self.bigrams) + arena_bytes + pending_bytes
    }

    // ── Persistence ───────────────────────────────────────────────────────────

    /// Initial load from disk (call off the key path, once per runtime).
    pub fn load_from_disk(&mut self, root: &Path, now_secs: u64) {
        self.loaded = true;
        let path = root.join(HABITS_FILE);
        match fs::symlink_metadata(&path) {
            Ok(meta) if !meta.file_type().is_symlink() && meta.is_file() => {}
            _ => return,
        }
        let lock_file = open_lock_file(root).ok();
        let _locked = lock_file
            .as_ref()
            .is_some_and(|file| crate::lock_file(file, false).is_ok());
        if let Ok(bytes) = read_regular_nofollow(&path) {
            self.file_seen = true;
            self.load_bytes(&bytes, now_secs);
        }
    }

    /// Check disk for external clear, compaction, or peer appends. Non-blocking:
    /// if the lock is busy, skips quietly without waiting.
    pub fn sync_from_disk(&mut self, root: &Path, now_secs: u64) {
        let sync = Self::read_disk_sync(root, self.cursor(), now_secs);
        let _ = self.apply_disk_sync(sync, now_secs);
    }

    /// Flush buffered journal ops to disk (appending or compacting). Non-blocking
    /// on the file lock; if the root is read-only or locked, keeps working in memory.
    pub fn flush_to_disk(&mut self, root: &Path, now_secs: u64) {
        if self.read_only_disk {
            return;
        }
        let path = root.join(HABITS_FILE);
        if is_symlink_path(&path) {
            return;
        }
        let Ok(lock) = open_lock_file(root) else {
            return;
        };
        if crate::lock_file(&lock, false).is_err() {
            return;
        }
        let sync = inspect_disk_under_lock(root, self.cursor(), now_secs);
        let _ = self.apply_disk_sync(sync, now_secs);
        if self.read_only_disk || (self.pending_ops.is_empty() && !self.needs_full_rewrite) {
            return;
        }
        let should_compact = self.needs_full_rewrite
            || (self.journal_ops >= COMPACT_MIN_OPS
                && self.journal_ops >= self.total_pairs.max(1));
        if should_compact {
            let _ = self.write_compacted_under_lock(&path, now_secs);
        } else if self.append_pending_under_lock(&path).is_err() {
            // Keep memory bounded even when disk is unwritable.
            if self.pending_ops.len() >= self.max_pairs {
                self.pending_ops.clear();
                self.pending_ops.shrink_to_fit();
                self.needs_full_rewrite = true;
            }
        }
    }

    /// Clear all habits on disk (used by the App or an explicit clear call).
    /// Bumps the clear epoch so running IME processes notice on their next
    /// focus/sync and never write pre-clear entries back. Never follows symlinks.
    pub fn clear_on_disk(root: &Path) -> Result<(), String> {
        fs::create_dir_all(root).map_err(|e| format!("clear input habits: {e}"))?;
        let path = root.join(HABITS_FILE);
        reject_if_symlink(&path).map_err(|e| format!("clear input habits: {e}"))?;
        let lock = open_lock_file(root).map_err(|e| format!("clear input habits: {e}"))?;
        acquire_lock_with_timeout(&lock, CLEAR_LOCK_TIMEOUT)
            .map_err(|e| format!("clear input habits: {e}"))?;
        reject_if_symlink(&path).map_err(|e| format!("clear input habits: {e}"))?;
        let current_epoch = read_regular_nofollow(&path)
            .ok()
            .and_then(|bytes| parse_header_line(&bytes).map(|h| h.clear_epoch))
            .unwrap_or(0);
        let next_epoch = current_epoch.saturating_add(1).max(unix_now_millis());
        let content = format!("H\t{next_epoch}\t0\tv{FORMAT_MAJOR_VERSION}\n");
        write_owner_only_atomic(&path, content.as_bytes())
            .map_err(|e| format!("clear input habits: {e}"))?;
        Ok(())
    }

    /// Read the number of live (non-expired) learned pairs from disk.
    /// Never follows symlinks.
    pub fn count_on_disk(root: &Path, now_secs: u64) -> usize {
        let path = root.join(HABITS_FILE);
        let Ok(bytes) = read_regular_nofollow(&path) else {
            return 0;
        };
        let mut store = Self::new();
        store.load_bytes(&bytes, now_secs);
        store.pair_count()
    }

    // ── Internal helpers ──────────────────────────────────────────────────────

    fn load_bytes(&mut self, bytes: &[u8], now_secs: u64) {
        self.clear_in_memory();
        self.read_only_disk = false;
        if let Some(header) = parse_header_line(bytes) {
            self.clear_epoch = header.clear_epoch;
            self.rewrite_seq = header.rewrite_seq;
            if header.major_version > FORMAT_MAJOR_VERSION {
                self.read_only_disk = true;
            }
        } else {
            self.clear_epoch = 0;
            self.rewrite_seq = 0;
        }
        self.journal_ops = 0;
        self.apply_journal_bytes(bytes, now_secs);
        self.prune(now_secs);
        self.read_offset = bytes.len() as u64;
        self.loaded = true;
    }

    fn apply_journal_bytes(&mut self, bytes: &[u8], now_secs: u64) {
        // Ignore an incomplete trailing line without '\n' (torn write on crash).
        let complete = match bytes.iter().rposition(|&b| b == b'\n') {
            Some(pos) => &bytes[..=pos],
            None => return,
        };
        for raw_line in complete.split(|&b| b == b'\n') {
            if raw_line.is_empty() {
                continue;
            }
            let Ok(line) = std::str::from_utf8(raw_line) else {
                continue;
            };
            let line = line.strip_suffix('\r').unwrap_or(line);
            if line.is_empty() {
                continue;
            }
            let mut parts = line.split('\t');
            let Some(tag) = parts.next() else {
                continue;
            };
            match tag {
                "H" => {
                    if let Some(header) = parse_header_str(line) {
                        if header.major_version > FORMAT_MAJOR_VERSION {
                            self.read_only_disk = true;
                        }
                        if header.clear_epoch > self.clear_epoch {
                            self.clear_in_memory();
                            self.clear_epoch = header.clear_epoch;
                            self.rewrite_seq = header.rewrite_seq;
                        }
                    }
                }
                "U" => {
                    if let (Some(a), Some(b), Some(delta), Some(ts)) =
                        (parts.next(), parts.next(), parts.next(), parts.next())
                    {
                        // Unknown trailing columns are ignored (M9).
                        if let (Ok(delta), Ok(raw_ts)) = (delta.parse::<u32>(), ts.parse::<u64>()) {
                            let ts = clamp_future_ts(raw_ts, now_secs);
                            if delta > 0
                                && is_valid_key(a)
                                && is_valid_value(b)
                                && !has_four_digits_over_parts(&[a, b])
                                && !is_expired(ts, now_secs)
                            {
                                self.insert_unigram(a, b, delta, ts, false);
                                self.journal_ops += 1;
                            }
                        }
                    }
                }
                "B" => {
                    if let (Some(a1), Some(a2), Some(b), Some(delta), Some(ts)) = (
                        parts.next(),
                        parts.next(),
                        parts.next(),
                        parts.next(),
                        parts.next(),
                    ) {
                        // Unknown trailing columns are ignored (M9).
                        if let (Ok(delta), Ok(raw_ts)) = (delta.parse::<u32>(), ts.parse::<u64>()) {
                            let ts = clamp_future_ts(raw_ts, now_secs);
                            if delta > 0
                                && is_valid_bigram(a1, a2)
                                && is_valid_value(b)
                                && !has_four_digits_over_parts(&[a1, a2, b])
                                && !is_expired(ts, now_secs)
                            {
                                self.insert_bigram(a1, a2, b, delta, ts, false);
                                self.journal_ops += 1;
                            }
                        }
                    }
                }
                "FU" => {
                    if let (Some(a), Some(b)) = (parts.next(), parts.next()) {
                        self.remove_unigram_entry(a, b, false);
                        self.journal_ops += 1;
                    }
                }
                "FB" => {
                    if let (Some(a1), Some(a2), Some(b)) = (parts.next(), parts.next(), parts.next())
                    {
                        let mut buf = [0u8; BIGRAM_STACK_BUF];
                        if let Some(key) = encode_bigram(a1, a2, &mut buf) {
                            self.remove_bigram_entry(key, a1, a2, b, false);
                            self.journal_ops += 1;
                        }
                    }
                }
                _ => {}
            }
        }
    }

    fn append_pending_under_lock(&mut self, path: &Path) -> std::io::Result<()> {
        reject_if_symlink(path)?;
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let (needs_header, needs_leading_newline) = inspect_append_boundary(path)?;
        let mut buf = Vec::with_capacity(self.pending_ops.len() * 48 + 32);
        if needs_header {
            let _ = writeln!(
                buf,
                "H\t{}\t{}\tv{FORMAT_MAJOR_VERSION}",
                self.clear_epoch, self.rewrite_seq
            );
        } else if needs_leading_newline {
            buf.push(b'\n');
        }
        for op in &self.pending_ops {
            write_journal_op(&mut buf, op);
        }

        let mut file = open_owner_only_append(path)?;
        let new_len = append_or_truncate(&mut file, &buf)?;
        self.read_offset = new_len;
        self.journal_ops += self.pending_ops.len();
        self.pending_ops.clear();
        self.file_seen = true;
        Ok(())
    }

    fn write_compacted_under_lock(&mut self, path: &Path, now_secs: u64) -> std::io::Result<()> {
        reject_if_symlink(path)?;
        self.prune(now_secs);
        let next_rewrite = self.rewrite_seq.wrapping_add(1);
        let mut buf = Vec::with_capacity(self.total_pairs * 40 + 32);
        let _ = writeln!(
            buf,
            "H\t{}\t{}\tv{FORMAT_MAJOR_VERSION}",
            self.clear_epoch, next_rewrite
        );
        for slot in &self.entries {
            let Some(entry) = slot else { continue };
            if entry.is_bigram {
                if let Some((a1, a2)) = entry.key.split_once(BIGRAM_SEP) {
                    let _ = writeln!(
                        buf,
                        "B\t{a1}\t{a2}\t{}\t{}\t{}",
                        entry.text, entry.count, entry.last_used
                    );
                }
            } else {
                let _ = writeln!(
                    buf,
                    "U\t{}\t{}\t{}\t{}",
                    entry.key, entry.text, entry.count, entry.last_used
                );
            }
        }
        write_owner_only_atomic(path, &buf)?;
        self.rewrite_seq = next_rewrite;
        self.read_offset = buf.len() as u64;
        self.journal_ops = 0;
        self.pending_ops.clear();
        self.needs_full_rewrite = false;
        self.file_seen = true;
        Ok(())
    }

    fn apply_op(&mut self, op: &JournalOp, record_pending: bool, now_secs: u64) {
        match op {
            JournalOp::AddUnigram {
                a,
                b,
                delta,
                last_used,
            } => {
                let ts = clamp_future_ts(*last_used, now_secs);
                self.insert_unigram(a, b, *delta, ts, record_pending);
            }
            JournalOp::AddBigram {
                a1,
                a2,
                b,
                delta,
                last_used,
            } => {
                let ts = clamp_future_ts(*last_used, now_secs);
                self.insert_bigram(a1, a2, b, *delta, ts, record_pending);
            }
            JournalOp::ForgetUnigram { a, b } => {
                self.remove_unigram_entry(a, b, record_pending);
            }
            JournalOp::ForgetBigram { a1, a2, b } => {
                let mut buf = [0u8; BIGRAM_STACK_BUF];
                if let Some(key) = encode_bigram(a1, a2, &mut buf) {
                    self.remove_bigram_entry(key, a1, a2, b, record_pending);
                }
            }
        }
    }

    fn push_pending_op(&mut self, op: JournalOp) {
        if self.read_only_disk || self.needs_full_rewrite {
            return;
        }
        if self.pending_ops.len() >= self.max_pairs {
            self.pending_ops.clear();
            self.pending_ops.shrink_to_fit();
            self.needs_full_rewrite = true;
            return;
        }
        self.pending_ops.push(op);
    }

    fn alloc_entry(&mut self, entry: PairEntry) -> u32 {
        if let Some(id) = self.free_slots.pop() {
            self.entries[id as usize] = Some(entry);
            id
        } else {
            let id = self.entries.len() as u32;
            self.entries.push(Some(entry));
            id
        }
    }

    fn heap_less(&self, a: u32, b: u32) -> bool {
        let ea = self.entries[a as usize].as_ref().unwrap();
        let eb = self.entries[b as usize].as_ref().unwrap();
        (ea.count, ea.last_used) < (eb.count, eb.last_used)
    }

    fn heap_swap(&mut self, i: usize, j: usize) {
        self.heap.swap(i, j);
        let id_i = self.heap[i];
        let id_j = self.heap[j];
        self.entries[id_i as usize].as_mut().unwrap().heap_idx = i as u32;
        self.entries[id_j as usize].as_mut().unwrap().heap_idx = j as u32;
    }

    fn heap_sift_up(&mut self, mut idx: usize) {
        while idx > 0 {
            let parent = (idx - 1) / 2;
            if self.heap_less(self.heap[idx], self.heap[parent]) {
                self.heap_swap(idx, parent);
                idx = parent;
            } else {
                break;
            }
        }
    }

    fn heap_sift_down(&mut self, mut idx: usize) {
        let len = self.heap.len();
        loop {
            let left = idx * 2 + 1;
            if left >= len {
                break;
            }
            let right = left + 1;
            let mut smallest = idx;
            if self.heap_less(self.heap[left], self.heap[smallest]) {
                smallest = left;
            }
            if right < len && self.heap_less(self.heap[right], self.heap[smallest]) {
                smallest = right;
            }
            if smallest == idx {
                break;
            }
            self.heap_swap(idx, smallest);
            idx = smallest;
        }
    }

    fn heap_push(&mut self, id: u32) {
        let idx = self.heap.len();
        self.entries[id as usize].as_mut().unwrap().heap_idx = idx as u32;
        self.heap.push(id);
        self.heap_sift_up(idx);
    }

    fn heap_remove_at(&mut self, idx: usize) -> u32 {
        let last = self.heap.len() - 1;
        if idx == last {
            return self.heap.pop().unwrap();
        }
        self.heap_swap(idx, last);
        let removed = self.heap.pop().unwrap();
        self.heap_sift_up(idx);
        self.heap_sift_down(idx);
        removed
    }

    fn heap_update(&mut self, id: u32) {
        let idx = self.entries[id as usize].as_ref().unwrap().heap_idx as usize;
        self.heap_sift_up(idx);
        self.heap_sift_down(idx);
    }

    fn detach_entry(&mut self, id: u32) {
        let Some(entry) = self.entries[id as usize].take() else {
            return;
        };
        let map = if entry.is_bigram {
            &mut self.bigrams
        } else {
            &mut self.unigrams
        };
        let mut empty = false;
        if let Some(list) = map.get_mut(entry.key.as_ref()) {
            if let Some(pos) = list.iter().position(|&eid| eid == id) {
                list.swap_remove(pos);
            }
            empty = list.is_empty();
        }
        if empty {
            map.remove(entry.key.as_ref());
        }
        self.free_slots.push(id);
        self.total_pairs = self.total_pairs.saturating_sub(1);
    }

    fn insert_unigram(&mut self, a: &str, b: &str, delta: u32, last_used: u64, record: bool) {
        let existing_id = self.unigrams.get(a).and_then(|list| {
            list.iter()
                .copied()
                .find(|&id| self.entries[id as usize].as_ref().is_some_and(|e| e.text.as_ref() == b))
        });
        if let Some(id) = existing_id {
            let entry = self.entries[id as usize].as_mut().unwrap();
            entry.count = entry.count.saturating_add(delta);
            if entry.last_used > last_used.saturating_add(CLOCK_SKEW_GRACE_SECS) {
                entry.last_used = last_used;
            } else {
                entry.last_used = entry.last_used.max(last_used);
            }
            self.heap_update(id);
        } else {
            let key: Arc<str> = if let Some((k, _)) = self.unigrams.get_key_value(a) {
                Arc::clone(k)
            } else {
                Arc::from(a)
            };
            let id = self.alloc_entry(PairEntry {
                is_bigram: false,
                key: Arc::clone(&key),
                text: Arc::from(b),
                count: delta,
                last_used,
                heap_idx: 0,
            });
            self.heap_push(id);
            if let Some(list) = self.unigrams.get_mut(a) {
                list.push(id);
            } else {
                let mut list = Vec::with_capacity(1);
                list.push(id);
                self.unigrams.insert(key, list);
            }
            self.total_pairs += 1;
        }
        if record {
            self.push_pending_op(JournalOp::AddUnigram {
                a: a.into(),
                b: b.into(),
                delta,
                last_used,
            });
        }
    }

    fn insert_bigram(
        &mut self,
        a1: &str,
        a2: &str,
        b: &str,
        delta: u32,
        last_used: u64,
        record: bool,
    ) {
        let mut buf = [0u8; BIGRAM_STACK_BUF];
        let Some(key_ref) = encode_bigram(a1, a2, &mut buf) else {
            return;
        };
        let existing_id = self.bigrams.get(key_ref).and_then(|list| {
            list.iter()
                .copied()
                .find(|&id| self.entries[id as usize].as_ref().is_some_and(|e| e.text.as_ref() == b))
        });
        if let Some(id) = existing_id {
            let entry = self.entries[id as usize].as_mut().unwrap();
            entry.count = entry.count.saturating_add(delta);
            if entry.last_used > last_used.saturating_add(CLOCK_SKEW_GRACE_SECS) {
                entry.last_used = last_used;
            } else {
                entry.last_used = entry.last_used.max(last_used);
            }
            self.heap_update(id);
        } else {
            let key: Arc<str> = if let Some((k, _)) = self.bigrams.get_key_value(key_ref) {
                Arc::clone(k)
            } else {
                encode_bigram_owned(a1, a2)
            };
            let id = self.alloc_entry(PairEntry {
                is_bigram: true,
                key: Arc::clone(&key),
                text: Arc::from(b),
                count: delta,
                last_used,
                heap_idx: 0,
            });
            self.heap_push(id);
            if let Some(list) = self.bigrams.get_mut(key_ref) {
                list.push(id);
            } else {
                let mut list = Vec::with_capacity(1);
                list.push(id);
                self.bigrams.insert(key, list);
            }
            self.total_pairs += 1;
        }
        if record {
            self.push_pending_op(JournalOp::AddBigram {
                a1: a1.into(),
                a2: a2.into(),
                b: b.into(),
                delta,
                last_used,
            });
        }
    }

    fn remove_unigram_entry(&mut self, a: &str, b: &str, record: bool) -> bool {
        let found = self.unigrams.get(a).and_then(|list| {
            list.iter()
                .copied()
                .find(|&id| self.entries[id as usize].as_ref().is_some_and(|e| e.text.as_ref() == b))
        });
        let Some(id) = found else {
            return false;
        };
        let heap_idx = self.entries[id as usize].as_ref().unwrap().heap_idx as usize;
        self.heap_remove_at(heap_idx);
        self.detach_entry(id);
        if record {
            self.push_pending_op(JournalOp::ForgetUnigram {
                a: a.into(),
                b: b.into(),
            });
        }
        true
    }

    fn remove_bigram_entry(
        &mut self,
        key: &str,
        a1: &str,
        a2: &str,
        b: &str,
        record: bool,
    ) -> bool {
        let found = self.bigrams.get(key).and_then(|list| {
            list.iter()
                .copied()
                .find(|&id| self.entries[id as usize].as_ref().is_some_and(|e| e.text.as_ref() == b))
        });
        let Some(id) = found else {
            return false;
        };
        let heap_idx = self.entries[id as usize].as_ref().unwrap().heap_idx as usize;
        self.heap_remove_at(heap_idx);
        self.detach_entry(id);
        if record {
            self.push_pending_op(JournalOp::ForgetBigram {
                a1: a1.into(),
                a2: a2.into(),
                b: b.into(),
            });
        }
        true
    }

    fn longest_known_suffix<'a>(
        &'a self,
        hist: &str,
        last_chars: usize,
        min_suffix_chars: usize,
        matched_whole: bool,
    ) -> Option<(usize, &'a [u32])> {
        let mut char_starts: [usize; MAX_KEY_CHARS + 1] = [0; MAX_KEY_CHARS + 1];
        let mut count = 0usize;
        for (idx, _) in hist.char_indices().rev().take(MAX_KEY_CHARS) {
            count += 1;
            char_starts[count] = idx;
        }
        let min_len = if matched_whole {
            last_chars + 1
        } else {
            min_suffix_chars
        };
        if count < min_len {
            return None;
        }
        for len in (min_len..=count).rev() {
            if len == last_chars {
                continue;
            }
            let byte_idx = char_starts[len];
            // M14: Never split in the middle of an ASCII alphanumeric word
            // (e.g. "cargo" must not match suffix "go").
            if byte_idx > 0
                && hist[byte_idx..]
                    .chars()
                    .next()
                    .is_some_and(|c| c.is_ascii_alphanumeric())
                && hist[..byte_idx]
                    .chars()
                    .next_back()
                    .is_some_and(|c| c.is_ascii_alphanumeric())
            {
                continue;
            }
            let suffix = &hist[byte_idx..];
            if let Some(ids) = self.unigrams.get(suffix) {
                if !ids.is_empty() {
                    return Some((len, ids.as_slice()));
                }
            }
        }
        None
    }

    fn suffix_keys_with_value<'a>(
        &self,
        hist: &'a str,
        min_suffix_chars: usize,
        value: &str,
    ) -> Vec<&'a str> {
        let mut keys = Vec::new();
        let mut seen = HashSet::new();
        for (len_minus_1, (idx, _)) in hist.char_indices().rev().take(MAX_KEY_CHARS).enumerate() {
            let len = len_minus_1 + 1;
            if len < min_suffix_chars {
                continue;
            }
            if idx > 0
                && hist[idx..]
                    .chars()
                    .next()
                    .is_some_and(|c| c.is_ascii_alphanumeric())
                && hist[..idx]
                    .chars()
                    .next_back()
                    .is_some_and(|c| c.is_ascii_alphanumeric())
            {
                continue;
            }
            let suffix = &hist[idx..];
            if let Some(ids) = self.unigrams.get(suffix) {
                if ids.iter().any(|&id| {
                    self.entries[id as usize]
                        .as_ref()
                        .is_some_and(|e| e.text.as_ref() == value)
                }) && seen.insert(suffix)
                {
                    keys.push(suffix);
                }
            }
        }
        keys
    }

    fn dominant_follower(&self, key: &str, now_secs: u64) -> Option<&str> {
        let ids = self.unigrams.get(key)?;
        let mut total: u64 = 0;
        let mut best: Option<&PairEntry> = None;
        for &id in ids {
            let Some(f) = self.entries[id as usize].as_ref() else {
                continue;
            };
            if is_expired(f.last_used, now_secs) {
                continue;
            }
            total = total.saturating_add(u64::from(f.count));
            if best.is_none_or(|b| (f.count, f.last_used) > (b.count, b.last_used)) {
                best = Some(f);
            }
        }
        let best = best?;
        (best.count >= COMPOUND_MIN_COUNT && u64::from(best.count) * 2 > total)
            .then_some(best.text.as_ref())
    }

    /// Evict oldest and rarest pairs until `total_pairs <= max_pairs` in O(log N)
    /// per evicted entry using the indexed min-heap (no full-table scans).
    fn evict_to_limit(&mut self) {
        while self.total_pairs > self.max_pairs {
            if self.heap.is_empty() {
                break;
            }
            let victim_id = self.heap_remove_at(0);
            self.detach_entry(victim_id);
        }
    }
}

fn clamp_future_ts(ts: u64, now_secs: u64) -> u64 {
    if ts > now_secs.saturating_add(CLOCK_SKEW_GRACE_SECS) {
        now_secs
    } else {
        ts
    }
}

fn is_expired(last_used: u64, now_secs: u64) -> bool {
    if last_used > now_secs.saturating_add(CLOCK_SKEW_GRACE_SECS) {
        last_used - now_secs > RETENTION_SECS
    } else {
        now_secs.saturating_sub(last_used) > RETENTION_SECS
    }
}

fn parse_journal_ops_slice(bytes: &[u8], now_secs: u64) -> Vec<JournalOp> {
    let complete = match bytes.iter().rposition(|&b| b == b'\n') {
        Some(pos) => &bytes[..=pos],
        None => return Vec::new(),
    };
    let mut ops = Vec::new();
    for raw_line in complete.split(|&b| b == b'\n') {
        if raw_line.is_empty() {
            continue;
        }
        let Ok(line) = std::str::from_utf8(raw_line) else {
            continue;
        };
        let line = line.strip_suffix('\r').unwrap_or(line);
        if line.is_empty() {
            continue;
        }
        let mut parts = line.split('\t');
        let Some(tag) = parts.next() else {
            continue;
        };
        match tag {
            "U" => {
                if let (Some(a), Some(b), Some(delta), Some(ts)) =
                    (parts.next(), parts.next(), parts.next(), parts.next())
                {
                    if let (Ok(delta), Ok(raw_ts)) = (delta.parse::<u32>(), ts.parse::<u64>()) {
                        let ts = clamp_future_ts(raw_ts, now_secs);
                        if delta > 0
                            && is_valid_key(a)
                            && is_valid_value(b)
                            && !has_four_digits_over_parts(&[a, b])
                            && !is_expired(ts, now_secs)
                        {
                            ops.push(JournalOp::AddUnigram {
                                a: a.into(),
                                b: b.into(),
                                delta,
                                last_used: ts,
                            });
                        }
                    }
                }
            }
            "B" => {
                if let (Some(a1), Some(a2), Some(b), Some(delta), Some(ts)) = (
                    parts.next(),
                    parts.next(),
                    parts.next(),
                    parts.next(),
                    parts.next(),
                ) {
                    if let (Ok(delta), Ok(raw_ts)) = (delta.parse::<u32>(), ts.parse::<u64>()) {
                        let ts = clamp_future_ts(raw_ts, now_secs);
                        if delta > 0
                            && is_valid_bigram(a1, a2)
                            && is_valid_value(b)
                            && !has_four_digits_over_parts(&[a1, a2, b])
                            && !is_expired(ts, now_secs)
                        {
                            ops.push(JournalOp::AddBigram {
                                a1: a1.into(),
                                a2: a2.into(),
                                b: b.into(),
                                delta,
                                last_used: ts,
                            });
                        }
                    }
                }
            }
            "FU" => {
                if let (Some(a), Some(b)) = (parts.next(), parts.next()) {
                    ops.push(JournalOp::ForgetUnigram {
                        a: a.into(),
                        b: b.into(),
                    });
                }
            }
            "FB" => {
                if let (Some(a1), Some(a2), Some(b)) = (parts.next(), parts.next(), parts.next()) {
                    ops.push(JournalOp::ForgetBigram {
                        a1: a1.into(),
                        a2: a2.into(),
                        b: b.into(),
                    });
                }
            }
            _ => {}
        }
    }
    ops
}

fn inspect_disk_under_lock(root: &Path, cursor: SyncCursor, now_secs: u64) -> DiskSync {
    let path = root.join(HABITS_FILE);
    let meta = match fs::symlink_metadata(&path) {
        Ok(meta) if meta.file_type().is_symlink() => return DiskSync::NoChange,
        Ok(meta) if meta.is_file() => meta,
        _ => {
            return if cursor.file_seen {
                DiskSync::DeletedExternally
            } else {
                DiskSync::NoChange
            };
        }
    };
    let file_len = meta.len();
    let Ok(mut file) = open_regular_read_nofollow(&path) else {
        return DiskSync::NoChange;
    };
    let mut head_buf = [0u8; 128];
    let head_n = file.read(&mut head_buf).unwrap_or(0);
    let header = parse_header_line(&head_buf[..head_n]).unwrap_or(ParsedHeader {
        clear_epoch: 0,
        rewrite_seq: 0,
        major_version: FORMAT_MAJOR_VERSION,
    });

    if !cursor.loaded {
        return match read_regular_nofollow(&path) {
            Ok(bytes) => {
                let mut parsed = HabitStore::with_limit(cursor.max_pairs);
                parsed.file_seen = true;
                parsed.load_bytes(&bytes, now_secs);
                DiskSync::Reload {
                    parsed: Box::new(parsed),
                }
            }
            Err(_) => DiskSync::NoChange,
        };
    }

    if header.clear_epoch > cursor.clear_epoch {
        let mut parsed = HabitStore::with_limit(cursor.max_pairs);
        parsed.file_seen = true;
        if let Ok(bytes) = read_regular_nofollow(&path) {
            parsed.load_bytes(&bytes, now_secs);
        } else {
            parsed.clear_epoch = header.clear_epoch;
            parsed.rewrite_seq = header.rewrite_seq;
            parsed.read_offset = file_len;
            parsed.loaded = true;
        }
        return DiskSync::Cleared {
            parsed: Box::new(parsed),
        };
    }

    if header.clear_epoch == cursor.clear_epoch
        && (header.rewrite_seq != cursor.rewrite_seq
            || file_len < cursor.read_offset
            || (header.major_version > FORMAT_MAJOR_VERSION && !cursor.read_only_disk))
    {
        return match read_regular_nofollow(&path) {
            Ok(bytes) => {
                let mut parsed = HabitStore::with_limit(cursor.max_pairs);
                parsed.file_seen = true;
                parsed.load_bytes(&bytes, now_secs);
                DiskSync::Reload {
                    parsed: Box::new(parsed),
                }
            }
            Err(_) => DiskSync::NoChange,
        };
    }

    if file_len > cursor.read_offset {
        if file.seek(SeekFrom::Start(cursor.read_offset)).is_ok() {
            let mut tail = Vec::with_capacity((file_len - cursor.read_offset) as usize);
            if file.read_to_end(&mut tail).is_ok() {
                let ops = parse_journal_ops_slice(&tail, now_secs);
                return DiskSync::Append {
                    ops,
                    new_offset: file_len,
                };
            }
        }
    }

    DiskSync::NoChange
}

fn compute_score(
    count: u32,
    last_used: u64,
    now_secs: u64,
    match_weight: f64,
    params: &ScoringParams,
) -> f64 {
    let age_secs = if last_used > now_secs.saturating_add(CLOCK_SKEW_GRACE_SECS) {
        last_used - now_secs
    } else {
        now_secs.saturating_sub(last_used)
    };
    let age_days = age_secs as f64 / 86_400.0;
    let recency = 0.5_f64.powf(age_days / params.half_life_days);
    let freq = 1.0 + (count.max(1) as f64).ln();
    match_weight * freq * recency
}

fn parse_major_version(token: &str) -> Option<u32> {
    let stripped = token
        .strip_prefix('v')
        .or_else(|| token.strip_prefix('V'))
        .unwrap_or(token);
    let major = stripped.split('.').next()?;
    if major.is_empty() || !major.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    major.parse::<u32>().ok()
}

fn parse_header_str(line: &str) -> Option<ParsedHeader> {
    let mut parts = line.split('\t');
    if parts.next()? != "H" {
        return None;
    }
    let clear_epoch = parts.next()?.parse::<u64>().ok()?;
    let rewrite_seq = parts.next()?.parse::<u64>().ok()?;
    let major_version = parts
        .next()
        .and_then(parse_major_version)
        .unwrap_or(FORMAT_MAJOR_VERSION);
    // Any additional trailing columns are ignored (M9).
    Some(ParsedHeader {
        clear_epoch,
        rewrite_seq,
        major_version,
    })
}

fn parse_header_line(bytes: &[u8]) -> Option<ParsedHeader> {
    let end = bytes.iter().position(|&b| b == b'\n')?;
    let line = std::str::from_utf8(&bytes[..end]).ok()?.trim_end_matches('\r');
    parse_header_str(line)
}

fn write_journal_op(buf: &mut Vec<u8>, op: &JournalOp) {
    match op {
        JournalOp::AddUnigram {
            a,
            b,
            delta,
            last_used,
        } => {
            let _ = writeln!(buf, "U\t{a}\t{b}\t{delta}\t{last_used}");
        }
        JournalOp::AddBigram {
            a1,
            a2,
            b,
            delta,
            last_used,
        } => {
            let _ = writeln!(buf, "B\t{a1}\t{a2}\t{b}\t{delta}\t{last_used}");
        }
        JournalOp::ForgetUnigram { a, b } => {
            let _ = writeln!(buf, "FU\t{a}\t{b}");
        }
        JournalOp::ForgetBigram { a1, a2, b } => {
            let _ = writeln!(buf, "FB\t{a1}\t{a2}\t{b}");
        }
    }
}

fn is_symlink_path(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_symlink())
}

fn reject_if_symlink(path: &Path) -> std::io::Result<()> {
    if is_symlink_path(path) {
        return Err(std::io::Error::new(
            ErrorKind::InvalidInput,
            "refusing to follow symlink",
        ));
    }
    Ok(())
}

fn open_regular_read_nofollow(path: &Path) -> std::io::Result<File> {
    reject_if_symlink(path)?;
    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW);
    }
    let file = opts.open(path)?;
    if !file.metadata()?.is_file() {
        return Err(std::io::Error::new(
            ErrorKind::InvalidInput,
            "habits path is not a regular file",
        ));
    }
    Ok(file)
}

fn read_regular_nofollow(path: &Path) -> std::io::Result<Vec<u8>> {
    let mut file = open_regular_read_nofollow(path)?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes)?;
    Ok(bytes)
}

fn inspect_append_boundary(path: &Path) -> std::io::Result<(bool, bool)> {
    reject_if_symlink(path)?;
    let mut needs_header = true;
    let mut needs_leading_newline = false;
    match open_regular_read_nofollow(path) {
        Ok(mut existing) => {
            let meta = existing.metadata()?;
            if meta.len() > 0 {
                needs_header = false;
                if existing.seek(SeekFrom::End(-1)).is_ok() {
                    let mut last = [0u8; 1];
                    if existing.read_exact(&mut last).is_ok() && last[0] != b'\n' {
                        needs_leading_newline = true;
                    }
                }
            }
        }
        Err(err) if err.kind() == ErrorKind::NotFound => {}
        Err(err) => return Err(err),
    }
    Ok((needs_header, needs_leading_newline))
}

fn append_with_writer(
    file: &mut File,
    write_fn: impl FnOnce(&mut File) -> std::io::Result<()>,
) -> std::io::Result<u64> {
    let old_len = file.metadata()?.len();
    if let Err(err) = write_fn(file) {
        let _ = file.set_len(old_len);
        return Err(err);
    }
    Ok(file.metadata().map_or(old_len, |m| m.len()))
}

fn append_or_truncate(file: &mut File, buf: &[u8]) -> std::io::Result<u64> {
    append_with_writer(file, |f| {
        f.write_all(buf)?;
        f.flush()
    })
}

fn open_lock_file(root: &Path) -> std::io::Result<File> {
    let lock_path = root.join(HABITS_LOCK_FILE);
    reject_if_symlink(&lock_path)?;
    let mut opts = OpenOptions::new();
    opts.read(true).write(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let file = opts.open(&lock_path)?;
    if !file.metadata()?.is_file() {
        return Err(std::io::Error::new(
            ErrorKind::InvalidInput,
            "habits lock path is not a regular file",
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
    }
    Ok(file)
}

fn open_owner_only_append(path: &Path) -> std::io::Result<File> {
    reject_if_symlink(path)?;
    let mut opts = OpenOptions::new();
    opts.write(true).create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let file = opts.open(path)?;
    if !file.metadata()?.is_file() {
        return Err(std::io::Error::new(
            ErrorKind::InvalidInput,
            "habits path is not a regular file",
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
    }
    Ok(file)
}

fn write_owner_only_atomic(path: &Path, content: &[u8]) -> std::io::Result<()> {
    use std::sync::atomic::{AtomicU64, Ordering};

    reject_if_symlink(path)?;
    static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);
    let dir = path.parent().unwrap_or_else(|| Path::new("."));
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("keytao-habits");
    let tmp = dir.join(format!(
        ".{name}.{}.{}.tmp",
        std::process::id(),
        TEMP_SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let outcome = opts
        .open(&tmp)
        .and_then(|mut file| {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
            }
            file.write_all(content)?;
            file.sync_all()
        })
        .and_then(|()| {
            reject_if_symlink(path)?;
            fs::rename(&tmp, path)
        });
    if outcome.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    outcome
}

fn acquire_lock_with_timeout(file: &File, timeout: Duration) -> std::io::Result<()> {
    let deadline = std::time::Instant::now() + timeout;
    loop {
        match crate::lock_file(file, false) {
            Ok(()) => return Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::Unsupported => return Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                let now = std::time::Instant::now();
                if now >= deadline {
                    return Err(std::io::Error::new(
                        std::io::ErrorKind::TimedOut,
                        "timed out waiting for habits lock",
                    ));
                }
                std::thread::sleep(CLEAR_LOCK_POLL.min(deadline - now));
            }
            Err(error) => return Err(error),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct ScratchDir(PathBuf);

    impl ScratchDir {
        fn new(label: &str) -> Self {
            static SEQ: AtomicU64 = AtomicU64::new(0);
            let path = std::env::temp_dir().join(format!(
                "keytao-habits-{label}-{}-{}",
                std::process::id(),
                SEQ.fetch_add(1, Ordering::Relaxed)
            ));
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for ScratchDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn ctx(prev: Option<&str>, last: &str, recent: &str) -> LookupContext {
        LookupContext {
            prev_commit: prev.map(str::to_owned),
            last_commit: last.to_owned(),
            recent_text: recent.to_owned(),
        }
    }

    #[test]
    fn filters_reject_sensitive_or_invalid_tokens() {
        assert!(is_valid_value("下午"));
        assert!(is_valid_value("三点见"));
        assert!(is_valid_value("第123")); // 3 digits allowed
        assert!(!is_valid_value("1234")); // 4 digits in a row rejected
        assert!(!is_valid_value("验证码123456"));
        assert!(!is_valid_value("１２３４")); // fullwidth 4 digits rejected
        assert!(!is_valid_value("user@example.com"));
        assert!(!is_valid_value("https://example.com/a"));
        assert!(!is_valid_value("www.keytao.app"));
        assert!(!is_valid_value("example.cn/path"));
        assert!(!is_valid_value("，"));
        assert!(!is_valid_value("。"));
        assert!(!is_valid_value("!"));
        assert!(!is_valid_value("……"));
        assert!(!is_valid_value(""));
        assert!(!is_valid_value("   "));
        assert!(!is_valid_value("你好\n世界"));
        assert!(!is_valid_value("你好\u{200B}世界"));
        assert!(!is_valid_value("你好\u{FEFF}"));
        assert!(is_valid_value(&"字".repeat(16)));
        assert!(!is_valid_value(&"字".repeat(17)));
        assert!(is_valid_key(&"字".repeat(24)));
        assert!(!is_valid_key(&"字".repeat(25)));
    }

    #[test]
    fn scoring_prefers_bigram_recency_and_longer_match() {
        let mut store = HabitStore::new();
        let day = 86_400;
        let t0 = 1_700_000_000;

        // Habit used today (count 2) beats an old one with higher count (count 5, 30 days ago).
        for _ in 0..5 {
            store.learn_pair(None, "明天", "旧习惯", t0);
        }
        for _ in 0..2 {
            store.learn_pair(None, "明天", "新习惯", t0 + 30 * day);
        }
        let res = store.suggest(&ctx(None, "明天", "明天"), t0 + 30 * day);
        assert_eq!(res, vec!["新习惯", "旧习惯"]);

        // Bigram (A1, A2) outranks unigram A2.
        store.learn_pair(Some("公司"), "明天", "开会", t0 + 30 * day);
        let res = store.suggest(&ctx(Some("公司"), "明天", "公司明天"), t0 + 30 * day);
        assert_eq!(res[0], "开会");
    }

    #[test]
    fn compound_two_step_offered_when_dominant_and_within_16_chars() {
        let mut store = HabitStore::new();
        let t = 1_700_000_000;
        store.learn_pair(None, "明天", "下午", t);
        store.learn_pair(None, "明天", "见", t);
        for _ in 0..3 {
            store.learn_pair(None, "下午", "三点", t);
        }
        store.learn_pair(None, "下午", "开会", t);
        // 3 out of 4 > half and >= 3 -> "下午三点" offered right after "下午".
        let res = store.suggest(&ctx(None, "明天", "明天"), t);
        assert_eq!(res[0], "下午");
        assert_eq!(res[1], "下午三点");

        // Adding 2 more alternatives makes 3 out of 6 (not > half) -> no compound.
        store.learn_pair(None, "下午", "吃饭", t);
        store.learn_pair(None, "下午", "回家", t);
        let res = store.suggest(&ctx(None, "明天", "明天"), t);
        assert!(!res.iter().any(|s| s == "下午三点"));
    }

    #[test]
    fn suffix_matching_works_for_long_commits_and_single_chars() {
        let mut store = HabitStore::new();
        let t = 1_700_000_000;
        store.learn_pair(None, "明天", "下午", t);
        store.learn_pair(None, "天", "气", t);

        // Long commit "我们明天" matches suffix "明天", not 1-char "天".
        assert_eq!(
            store.suggest(&ctx(None, "我们明天", "我们明天"), t),
            vec!["下午"]
        );
        // Long commit "我们昨天" has no >= 2-char suffix match; must NOT match 1-char "天".
        assert!(store.suggest(&ctx(None, "我们昨天", "我们昨天"), t).is_empty());
        // Single-char commit "天" matches 1-char "天".
        assert_eq!(store.suggest(&ctx(None, "天", "天"), t), vec!["气"]);
        // Single-char commits "明" then "天" (history "明天") match longer suffix "明天" above "天".
        let res = store.suggest(&ctx(Some("明"), "天", "明天"), t);
        assert_eq!(res[0], "下午");
    }

    #[test]
    fn repeated_word_suppressed_after_two_in_a_row() {
        let mut store = HabitStore::new();
        let t = 1_700_000_000;
        // Not learned yet -> never offered.
        assert!(store.suggest(&ctx(None, "好", "好"), t).is_empty());
        // Learned once -> offered after one "好".
        store.learn_pair(None, "好", "好", t);
        assert_eq!(store.suggest(&ctx(None, "好", "好"), t), vec!["好"]);
        // After two "好" in a row -> suppressed!
        assert!(store.suggest(&ctx(Some("好"), "好", "好好"), t).is_empty());
    }

    #[test]
    fn expiry_after_180_days_and_capacity_eviction() {
        let mut store = HabitStore::with_limit(5);
        let day = 86_400;
        let t0 = 1_700_000_000;

        // Pair unseen for > 180 days expires.
        store.learn_pair(None, "旧词", "旧后继", t0);
        assert!(store
            .suggest(&ctx(None, "旧词", "旧词"), t0 + 181 * day)
            .is_empty());

        // Fill above limit: oldest & rarest evicted first.
        let mut store = HabitStore::with_limit(3);
        store.learn_pair(None, "一", "甲", t0); // count 1, oldest -> evicted
        store.learn_pair(None, "二", "乙", t0 + 10); // count 1, second oldest -> evicted
        store.learn_pair(None, "三", "丙", t0 + 20);
        store.learn_pair(None, "三", "丙", t0 + 21); // count 2
        store.learn_pair(None, "四", "丁", t0 + 30); // count 1, newer
        store.learn_pair(None, "五", "戊", t0 + 40); // count 1, newest
        assert_eq!(store.pair_count(), 3);
        assert!(store.suggest(&ctx(None, "一", "一"), t0 + 50).is_empty());
        assert!(store.suggest(&ctx(None, "二", "二"), t0 + 50).is_empty());
        assert_eq!(store.suggest(&ctx(None, "三", "三"), t0 + 50), vec!["丙"]);
    }

    #[test]
    fn torn_file_and_corrupt_lines_preserve_valid_entries() {
        let dir = ScratchDir::new("torn");
        let t = 1_700_000_000;
        let broken = format!(
            "H\t1\t0\n\
             U\t明天\t下午\t2\t{t}\n\
             garbage line without tabs\n\
             U\t坏行\t值\tnotanumber\t{t}\n\
             U\t今天\t开会\t1\t{t}\n\
             U\t残缺\t未写完"
        );
        fs::write(dir.path().join(HABITS_FILE), broken.as_bytes()).unwrap();

        let mut store = HabitStore::new();
        store.load_from_disk(dir.path(), t);
        assert_eq!(store.pair_count(), 2);
        assert_eq!(store.suggest(&ctx(None, "明天", "明天"), t), vec!["下午"]);
        assert_eq!(store.suggest(&ctx(None, "今天", "今天"), t), vec!["开会"]);

        // Subsequent append recovers cleanly after torn last line without '\n'.
        store.learn_pair(None, "晚上", "吃饭", t + 1);
        store.flush_to_disk(dir.path(), t + 1);

        let mut reloaded = HabitStore::new();
        reloaded.load_from_disk(dir.path(), t + 1);
        assert_eq!(reloaded.pair_count(), 3);
        assert_eq!(reloaded.suggest(&ctx(None, "晚上", "晚上"), t + 1), vec!["吃饭"]);
    }

    #[test]
    fn clear_from_second_process_wipes_running_store_without_writing_old_entries_back() {
        let dir = ScratchDir::new("torn");
        let t = 1_700_000_000;
        let mut ime = HabitStore::new();
        ime.load_from_disk(dir.path(), t);
        ime.learn_pair(None, "明天", "下午", t);
        ime.flush_to_disk(dir.path(), t);
        // Unflushed in-memory entry in the running IME process.
        ime.learn_pair(None, "今天", "天气", t + 1);
        assert_eq!(ime.pair_count(), 2);

        // Second process (App) clears habits on disk.
        HabitStore::clear_on_disk(dir.path()).unwrap();
        assert_eq!(HabitStore::count_on_disk(dir.path(), t + 2), 0);

        // Running IME syncs and flushes: old entries must disappear and NOT be written back.
        ime.flush_to_disk(dir.path(), t + 2);
        assert_eq!(ime.pair_count(), 0);
        assert!(ime.suggest(&ctx(None, "明天", "明天"), t + 2).is_empty());
        assert_eq!(HabitStore::count_on_disk(dir.path(), t + 2), 0);

        // Learning after noticing the clear works normally.
        ime.learn_pair(None, "新的", "词", t + 3);
        ime.flush_to_disk(dir.path(), t + 3);
        assert_eq!(HabitStore::count_on_disk(dir.path(), t + 3), 1);
    }

    #[test]
    fn two_writers_merge_without_losing_entries() {
        let dir = ScratchDir::new("torn");
        let t = 1_700_000_000;
        let mut writer_a = HabitStore::new();
        let mut writer_b = HabitStore::new();
        writer_a.load_from_disk(dir.path(), t);
        writer_b.load_from_disk(dir.path(), t);

        writer_a.learn_pair(None, "明天", "下午", t);
        writer_b.learn_pair(None, "今天", "开会", t + 1);
        writer_a.flush_to_disk(dir.path(), t);
        writer_b.flush_to_disk(dir.path(), t + 1);

        let mut reader = HabitStore::new();
        reader.load_from_disk(dir.path(), t + 2);
        assert_eq!(reader.pair_count(), 2);
        assert_eq!(reader.suggest(&ctx(None, "明天", "明天"), t + 2), vec!["下午"]);
        assert_eq!(reader.suggest(&ctx(None, "今天", "今天"), t + 2), vec!["开会"]);
    }

    #[cfg(unix)]
    #[test]
    fn habits_file_is_owner_only_on_unix() {
        use std::os::unix::fs::PermissionsExt;
        let dir = ScratchDir::new("torn");
        let t = 1_700_000_000;
        let mut store = HabitStore::new();
        store.load_from_disk(dir.path(), t);
        store.learn_pair(None, "明天", "下午", t);
        store.flush_to_disk(dir.path(), t);
        let mode = fs::metadata(dir.path().join(HABITS_FILE))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
    }

    #[test]
    fn settings_default_on_and_preserve_unknown_keys() {
        let dir = ScratchDir::new("torn");
        assert!(InputHabitsSettings::read(dir.path()).enabled);

        fs::write(
            dir.path().join(crate::english_mode::SETTINGS_FILE),
            br#"{"other": 123, "inputHabits": {"enabled": true, "futureOption": "keep"}}"#,
        )
        .unwrap();
        InputHabitsSettings::write_enabled(dir.path(), false).unwrap();
        assert!(!InputHabitsSettings::read(dir.path()).enabled);

        let raw: serde_json::Value = serde_json::from_slice(
            &fs::read(dir.path().join(crate::english_mode::SETTINGS_FILE)).unwrap(),
        )
        .unwrap();
        assert_eq!(raw["other"], 123);
        assert_eq!(raw["inputHabits"]["enabled"], false);
        assert_eq!(raw["inputHabits"]["futureOption"], "keep");
    }

    #[test]
    fn review_fault_detached_flush_after_peer_compaction_wipes_own_entry() {
        let dir = ScratchDir::new("peer-compact");
        let t = 1_700_000_000;

        let mut proc_a = HabitStore::new();
        proc_a.load_from_disk(dir.path(), t);
        proc_a.learn_pair(None, "进程甲", "原词", t);
        proc_a.flush_to_disk(dir.path(), t);

        let mut proc_b = HabitStore::new();
        proc_b.load_from_disk(dir.path(), t);

        // Process A compacts the file (bumping rewrite_seq).
        proc_a.journal_ops = COMPACT_MIN_OPS + 10;
        proc_a.learn_pair(None, "进程甲", "压缩词", t + 1);
        proc_a.flush_to_disk(dir.path(), t + 1);

        // Process B learns its own entry and flushes via the real detached worker path.
        proc_b.learn_pair(None, "进程乙", "丢失词", t + 2);
        let batch = proc_b.take_flush_batch().expect("pending batch");
        let outcome = HabitStore::execute_flush_batch(dir.path(), batch, t + 2);
        proc_b.apply_flush_outcome(outcome, t + 2);

        assert_eq!(
            proc_b.suggest(&ctx(None, "进程乙", "进程乙"), t + 3),
            vec!["丢失词"],
            "detached flush after peer compaction wiped Process B's own newly-learned entry from memory!"
        );
    }

    #[cfg(unix)]
    #[test]
    fn m6_symlink_rejected_for_lock_file_read_write_clear_and_count() {
        use std::os::unix::fs::{symlink, PermissionsExt};

        let dir = ScratchDir::new("symlink-all");
        let victim = dir.path().join("victim.txt");
        fs::write(&victim, b"SAFE\n").unwrap();
        fs::set_permissions(&victim, fs::Permissions::from_mode(0o644)).unwrap();

        // 1. Lock file is a symlink -> must not follow or chmod victim.
        symlink(&victim, dir.path().join(HABITS_LOCK_FILE)).unwrap();
        let t = 1_700_000_000;
        let mut store = HabitStore::new();
        store.learn_pair(None, "明天", "下午", t);
        store.flush_to_disk(dir.path(), t);
        assert!(HabitStore::clear_on_disk(dir.path()).is_err());
        assert_eq!(fs::read(&victim).unwrap(), b"SAFE\n");
        assert_eq!(
            fs::metadata(&victim).unwrap().permissions().mode() & 0o777,
            0o644
        );
        fs::remove_file(dir.path().join(HABITS_LOCK_FILE)).unwrap();

        // 2. Habits file is a symlink -> read, count, flush, and clear must all refuse it.
        let secret = dir.path().join("secret.txt");
        fs::write(&secret, format!("H\t1\t0\tv1\nU\t秘密\t词\t5\t{t}\n")).unwrap();
        symlink(&secret, dir.path().join(HABITS_FILE)).unwrap();

        let mut reader = HabitStore::new();
        reader.load_from_disk(dir.path(), t);
        assert_eq!(reader.pair_count(), 0);
        assert_eq!(HabitStore::count_on_disk(dir.path(), t), 0);
        assert!(HabitStore::clear_on_disk(dir.path()).is_err());
        assert!(fs::read_to_string(&secret).unwrap().contains("秘密"));
    }

    #[test]
    fn m8_partial_append_truncates_and_deleted_externally_does_not_resurrect() {
        let dir = ScratchDir::new("partial-append");
        let t = 1_700_000_000;

        // 1. Partial append truncates file back to old length so nothing is written twice.
        let path = dir.path().join(HABITS_FILE);
        let initial = format!("H\t1\t0\tv1\nU\t明天\t下午\t1\t{t}\n");
        fs::write(&path, initial.as_bytes()).unwrap();
        let old_len = initial.len() as u64;

        let mut file = open_owner_only_append(&path).unwrap();
        let res = append_with_writer(&mut file, |f| {
            f.write_all(format!("U\t今天\t开会\t1\t{t}\nU\t半截").as_bytes())?;
            Err(std::io::Error::new(ErrorKind::WriteZero, "simulated ENOSPC"))
        });
        assert!(res.is_err());
        assert_eq!(
            fs::metadata(&path).unwrap().len(),
            old_len,
            "failed partial append must truncate back to old length"
        );
        assert_eq!(fs::read_to_string(&path).unwrap(), initial);

        // 2. DeletedExternally drops pre-delete batch ops instead of resurrecting them.
        let mut store = HabitStore::new();
        store.load_from_disk(dir.path(), t);
        assert_eq!(store.pair_count(), 1);
        store.learn_pair(None, "旧词", "旧值", t + 1);
        fs::remove_file(&path).unwrap();
        let batch = store.take_flush_batch().unwrap();
        let outcome = HabitStore::execute_flush_batch(dir.path(), batch, t + 2);
        let (_old, cleared) = store.apply_flush_outcome(outcome, t + 2);
        assert!(cleared);
        assert_eq!(store.pair_count(), 0);
        assert!(!path.exists(), "DeletedExternally must not resurrect pre-delete ops");
    }

    #[test]
    fn m9_trailing_columns_ignored_and_higher_major_version_never_overwritten() {
        let dir = ScratchDir::new("versioning");
        let t = 1_700_000_000;

        // 1. Same major version (v1.2) with unknown trailing columns: readable AND writable.
        let v1_minor = format!(
            "H\t42\t3\tv1.2\tfuture_hdr\n\
             U\t明天\t下午\t2\t{t}\textra1\textra2\n\
             B\t今天\t明天\t开会\t4\t{t}\tmeta\n\
             UNKNOWN_TAG\tfoo\tbar\n"
        );
        fs::write(dir.path().join(HABITS_FILE), v1_minor.as_bytes()).unwrap();
        let mut minor_store = HabitStore::new();
        minor_store.load_from_disk(dir.path(), t);
        assert!(!minor_store.is_read_only_disk());
        assert_eq!(minor_store.clear_epoch, 42);
        assert_eq!(minor_store.pair_count(), 2);
        assert_eq!(minor_store.suggest(&ctx(Some("今天"), "明天", "今天明天"), t)[0], "开会");

        // 2. Higher major version (v2): read as far as possible, NEVER overwritten!
        let v2_content = format!(
            "H\t9999\t7\tv2\tfuture\n\
             U\t明天\t下午\t3\t{t}\tcol5\n\
             NEWREC\t1\t2\t3\n"
        );
        fs::write(dir.path().join(HABITS_FILE), v2_content.as_bytes()).unwrap();
        let mut v2_store = HabitStore::new();
        v2_store.load_from_disk(dir.path(), t);
        assert!(v2_store.is_read_only_disk());
        assert_eq!(v2_store.clear_epoch, 9999);
        assert_eq!(v2_store.pair_count(), 1);
        assert_eq!(v2_store.suggest(&ctx(None, "明天", "明天"), t), vec!["下午"]);

        // Learning & flushing must stay in memory and NEVER modify the v2 file on disk.
        v2_store.learn_pair(None, "本地", "新词", t + 1);
        v2_store.flush_to_disk(dir.path(), t + 1);
        assert!(v2_store.take_flush_batch().is_none());
        assert_eq!(
            fs::read_to_string(dir.path().join(HABITS_FILE)).unwrap(),
            v2_content,
            "higher major version file must never be overwritten or appended to"
        );
    }

    #[test]
    fn m11_reload_parses_outside_lock_and_swaps_in_microseconds() {
        const CHARS: &[char] = &[
            '明', '天', '下', '午', '开', '会', '晚', '上', '吃', '饭', '回', '家', '路', '过',
            '超', '市', '买', '水', '果', '顺', '便', '拿', '快', '递', '周', '末', '一', '起',
            '去', '公', '园', '散', '步', '休', '息', '工', '作', '项', '目', '进', '度', '今',
        ];
        let cjk = |prefix: char, id: usize| -> String {
            let n = CHARS.len();
            format!(
                "{prefix}{}{}{}",
                CHARS[id % n],
                CHARS[(id / n) % n],
                CHARS[(id / (n * n)) % n]
            )
        };
        let dir = ScratchDir::new("reload-lock");
        let t = 1_700_000_000;
        let mut seed = HabitStore::with_limit(20_000);
        for i in 0..20_000usize {
            assert!(seed.learn_pair(
                None,
                &cjk('词', i),
                &cjk('后', i % 200),
                t - (i as u64 % 30) * 86_400
            ));
        }
        assert_eq!(seed.pair_count(), 20_000);
        seed.flush_to_disk(dir.path(), t);

        let mut live = HabitStore::with_limit(20_000);
        let cursor = live.cursor();
        // Parse happens OFF the mutex.
        let sync = HabitStore::read_disk_sync(dir.path(), cursor, t);
        // Only the pointer/struct swap happens UNDER the mutex; old store drops outside.
        let started = std::time::Instant::now();
        let (old, cleared) = live.apply_disk_sync(sync, t);
        let swap_us = started.elapsed().as_secs_f64() * 1_000_000.0;
        drop(old);

        assert!(!cleared);
        assert_eq!(live.pair_count(), 20_000);
        println!(
            "RELOAD_SWAP_20K | pairs={} | swap_mutex_hold={:.2}us | release={}",
            live.pair_count(),
            swap_us,
            !cfg!(debug_assertions)
        );
        if !cfg!(debug_assertions) {
            assert!(
                swap_us < 100.0,
                "reload swap under lock took {swap_us:.2} us, must be < 100 us (0.1 ms)"
            );
        }
    }
}
