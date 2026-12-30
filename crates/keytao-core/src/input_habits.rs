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
    io::{Read, Seek, SeekFrom, Write},
    path::Path,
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
                | '\u{200B}'..='\u{200F}'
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
    )
}

pub fn is_punctuation_char(ch: char) -> bool {
    ch.is_ascii_punctuation()
        || matches!(
            ch,
            '\u{2000}'..='\u{206F}'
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

fn has_four_consecutive_digits(text: &str) -> bool {
    let mut run = 0usize;
    for ch in text.chars() {
        if ch.is_ascii_digit() || ('０'..='９').contains(&ch) {
            run += 1;
            if run >= 4 {
                return true;
            }
        } else {
            run = 0;
        }
    }
    false
}

fn looks_like_email(text: &str) -> bool {
    for token in text.split_whitespace() {
        if let Some((local, domain)) = token.split_once('@') {
            if !local.is_empty()
                && !domain.is_empty()
                && !domain.starts_with('.')
                && !domain.ends_with('.')
                && domain.contains('.')
                && domain
                    .rsplit('.')
                    .next()
                    .is_some_and(|tld| tld.len() >= 2 && tld.bytes().all(|b| b.is_ascii_alphabetic()))
            {
                return true;
            }
        }
    }
    false
}

fn looks_like_link(text: &str) -> bool {
    const COMMON_TLDS: &[&str] = &[
        "com", "cn", "net", "org", "io", "gov", "edu", "app", "dev", "me", "co", "uk", "jp",
        "tv", "cc", "ai", "xyz", "info", "top", "vip", "icu", "gg", "ly", "im", "hk", "tw",
    ];
    for token in text.split_whitespace() {
        let lower = token.to_ascii_lowercase();
        if lower.contains("://") || lower.starts_with("www.") || lower.starts_with("mailto:") {
            return true;
        }
        let host = lower
            .split(['/', '?', '#', ':'])
            .next()
            .unwrap_or("")
            .trim_matches(|ch: char| !ch.is_ascii_alphanumeric() && ch != '.' && ch != '-');
        if let Some((prefix, tld)) = host.rsplit_once('.') {
            if !prefix.is_empty()
                && prefix
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-'))
                && prefix.bytes().any(|b| b.is_ascii_alphabetic())
                && COMMON_TLDS.contains(&tld)
            {
                return true;
            }
        }
    }
    false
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
    !has_four_consecutive_digits(text) && !looks_like_email(text) && !looks_like_link(text)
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

fn encode_bigram_owned(a1: &str, a2: &str) -> Box<str> {
    let mut s = String::with_capacity(a1.len() + 1 + a2.len());
    s.push_str(a1);
    s.push(BIGRAM_SEP);
    s.push_str(a2);
    s.into_boxed_str()
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Follower {
    text: Box<str>,
    count: u32,
    last_used: u64,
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

        let finalized = self.pending_learn.take();
        let ends_break = ends_with_chain_break(text);

        if is_valid_value(text) {
            if let Some(prev1) = self.last_commit.clone() {
                if is_valid_key(&prev1) {
                    let prev2 = self
                        .prev_commit
                        .clone()
                        .filter(|p2| is_valid_bigram(p2, &prev1));
                    self.pending_learn = Some(PendingHabitLearn {
                        prev2,
                        prev1,
                        next: text.to_owned(),
                        learned_at: now_secs,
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
        {
            self.discard_and_break();
            return false;
        }
        let ends_break = ends_with_chain_break(commit_text);
        if is_valid_value(commit_text) {
            if let Some(prev1) = self.last_commit.clone() {
                if is_valid_key(&prev1) {
                    let prev2 = self
                        .prev_commit
                        .clone()
                        .filter(|p2| is_valid_bigram(p2, &prev1));
                    self.pending_learn = Some(PendingHabitLearn {
                        prev2,
                        prev1,
                        next: commit_text.to_owned(),
                        learned_at: now_secs,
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

/// Cached eviction victim entry so repeated evictions at capacity stay O(1)
/// amortized without scanning the full table on every insert.
#[derive(Clone, Debug)]
struct EvictCandidate {
    is_bigram: bool,
    key: Box<str>,
    value: Box<str>,
    count: u32,
    last_used: u64,
}

/// Cursor tracking what a [`HabitStore`] has already observed on disk.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct SyncCursor {
    pub clear_epoch: u64,
    pub rewrite_seq: u64,
    pub read_offset: u64,
    pub loaded: bool,
    pub file_seen: bool,
}

/// Outcome of inspecting the habits file off the in-memory mutex.
pub(crate) enum DiskSync {
    NoChange,
    DeletedExternally,
    Cleared {
        bytes: Vec<u8>,
        epoch: u64,
        rewrite: u64,
    },
    Reload {
        bytes: Vec<u8>,
    },
    Append {
        tail: Vec<u8>,
        new_offset: u64,
    },
}

/// Detached flush batch captured briefly under the in-memory mutex so disk I/O
/// never blocks key-path lookups or learning.
pub(crate) struct FlushBatch {
    cursor: SyncCursor,
    ops: Vec<JournalOp>,
    should_compact: bool,
}

/// Outcome of a detached disk flush.
pub(crate) enum FlushOutcome {
    Retry(Vec<JournalOp>),
    Cleared {
        bytes: Vec<u8>,
        epoch: u64,
        rewrite: u64,
    },
    Applied {
        sync: DiskSync,
        new_cursor: SyncCursor,
        compacted: bool,
        appended_ops: usize,
    },
}

/// In-memory habit store with crash-safe journal persistence.
pub struct HabitStore {
    unigrams: HashMap<Box<str>, Vec<Follower>>,
    bigrams: HashMap<Box<str>, Vec<Follower>>,
    total_pairs: usize,
    max_pairs: usize,
    scoring: ScoringParams,
    clear_epoch: u64,
    rewrite_seq: u64,
    read_offset: u64,
    journal_ops: usize,
    loaded: bool,
    file_seen: bool,
    pending_ops: Vec<JournalOp>,
    evict_cache: Vec<EvictCandidate>,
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
            pending_ops: Vec::new(),
            evict_cache: Vec::new(),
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

    pub fn has_pending_writes(&self) -> bool {
        !self.pending_ops.is_empty()
    }

    pub fn pair_count(&self) -> usize {
        self.total_pairs
    }

    pub fn max_pairs(&self) -> usize {
        self.max_pairs
    }

    pub(crate) fn cursor(&self) -> SyncCursor {
        SyncCursor {
            clear_epoch: self.clear_epoch,
            rewrite_seq: self.rewrite_seq,
            read_offset: self.read_offset,
            loaded: self.loaded,
            file_seen: self.file_seen,
        }
    }

    /// Inspect disk without holding the in-memory mutex. Non-blocking on lock.
    pub(crate) fn read_disk_sync(root: &Path, cursor: SyncCursor) -> DiskSync {
        let path = root.join(HABITS_FILE);
        if !path.exists() {
            return if cursor.file_seen {
                DiskSync::DeletedExternally
            } else {
                DiskSync::NoChange
            };
        }
        let Ok(lock) = open_lock_file(root) else {
            // Read-only root: still allow initial read once if file exists.
            if !cursor.loaded {
                if let Ok(bytes) = fs::read(&path) {
                    return DiskSync::Reload { bytes };
                }
            }
            return DiskSync::NoChange;
        };
        if crate::lock_file(&lock, false).is_err() {
            return DiskSync::NoChange;
        }
        inspect_disk_under_lock(root, cursor)
    }

    /// Apply a previously read [`DiskSync`] in memory (microseconds, no I/O).
    pub(crate) fn apply_disk_sync(&mut self, sync: DiskSync, now_secs: u64) {
        match sync {
            DiskSync::NoChange => {
                self.loaded = true;
            }
            DiskSync::DeletedExternally => {
                self.clear_in_memory();
                self.clear_epoch = 0;
                self.rewrite_seq = 0;
                self.read_offset = 0;
                self.journal_ops = 0;
                self.file_seen = false;
                self.loaded = true;
            }
            DiskSync::Cleared {
                bytes,
                epoch,
                rewrite,
            } => {
                self.file_seen = true;
                if bytes.is_empty() {
                    self.clear_in_memory();
                    self.clear_epoch = epoch;
                    self.rewrite_seq = rewrite;
                    self.read_offset = 0;
                    self.journal_ops = 0;
                    self.loaded = true;
                } else {
                    self.load_bytes(&bytes, now_secs);
                }
            }
            DiskSync::Reload { bytes } => {
                self.file_seen = true;
                let pending = std::mem::take(&mut self.pending_ops);
                self.load_bytes(&bytes, now_secs);
                for op in pending {
                    self.apply_op(&op, true);
                }
                if self.total_pairs > self.max_pairs {
                    self.evict_to_limit(now_secs);
                }
            }
            DiskSync::Append { tail, new_offset } => {
                self.file_seen = true;
                self.apply_journal_bytes(&tail, now_secs);
                self.read_offset = new_offset;
                self.loaded = true;
                if self.total_pairs > self.max_pairs {
                    self.evict_to_limit(now_secs);
                }
            }
        }
    }

    /// Drain pending journal ops into a detached batch for off-mutex disk flush.
    pub(crate) fn take_flush_batch(&mut self) -> Option<FlushBatch> {
        if self.pending_ops.is_empty() {
            return None;
        }
        let ops = std::mem::take(&mut self.pending_ops);
        let should_compact =
            self.journal_ops + ops.len() >= COMPACT_MIN_OPS && self.journal_ops + ops.len() >= self.total_pairs.max(1);
        Some(FlushBatch {
            cursor: self.cursor(),
            ops,
            should_compact,
        })
    }

    /// Execute a detached flush on disk without holding the in-memory mutex.
    pub(crate) fn execute_flush_batch(root: &Path, batch: FlushBatch, now_secs: u64) -> FlushOutcome {
        let Ok(lock) = open_lock_file(root) else {
            return FlushOutcome::Retry(batch.ops);
        };
        if crate::lock_file(&lock, false).is_err() {
            return FlushOutcome::Retry(batch.ops);
        }
        let sync = inspect_disk_under_lock(root, batch.cursor);
        if let DiskSync::Cleared {
            bytes,
            epoch,
            rewrite,
        } = sync
        {
            // External clear happened: drop pre-clear ops and never write them back!
            return FlushOutcome::Cleared {
                bytes,
                epoch,
                rewrite,
            };
        }
        let path = root.join(HABITS_FILE);
        let (mut epoch, mut rewrite, mut read_offset) = match &sync {
            DiskSync::NoChange => (
                batch.cursor.clear_epoch,
                batch.cursor.rewrite_seq,
                batch.cursor.read_offset,
            ),
            DiskSync::DeletedExternally => (0, 0, 0),
            DiskSync::Reload { bytes } => {
                let (e, r) = parse_header_line(bytes).unwrap_or((0, 0));
                (e, r, bytes.len() as u64)
            }
            DiskSync::Append { new_offset, .. } => (
                batch.cursor.clear_epoch,
                batch.cursor.rewrite_seq,
                *new_offset,
            ),
            DiskSync::Cleared { .. } => unreachable!(),
        };

        if batch.should_compact {
            // Build compacted snapshot from disk + batch ops.
            let mut merged = HabitStore::new();
            if let Ok(bytes) = fs::read(&path) {
                merged.load_bytes(&bytes, now_secs);
            }
            for op in &batch.ops {
                merged.apply_op(op, false);
            }
            merged.clear_epoch = epoch;
            merged.rewrite_seq = rewrite;
            if merged.write_compacted_under_lock(&path, now_secs).is_err() {
                return FlushOutcome::Retry(batch.ops);
            }
            epoch = merged.clear_epoch;
            rewrite = merged.rewrite_seq;
            read_offset = merged.read_offset;
            return FlushOutcome::Applied {
                sync,
                new_cursor: SyncCursor {
                    clear_epoch: epoch,
                    rewrite_seq: rewrite,
                    read_offset,
                    loaded: true,
                    file_seen: true,
                },
                compacted: true,
                appended_ops: 0,
            };
        }

        // Append-only fast path.
        if let Some(parent) = path.parent() {
            if fs::create_dir_all(parent).is_err() {
                return FlushOutcome::Retry(batch.ops);
            }
        }
        let mut needs_header = true;
        let mut needs_leading_newline = false;
        if let Ok(mut existing) = File::open(&path) {
            if let Ok(meta) = existing.metadata() {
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
        }
        let mut buf = Vec::with_capacity(batch.ops.len() * 48 + 32);
        if needs_header {
            let _ = writeln!(buf, "H\t{epoch}\t{rewrite}");
        } else if needs_leading_newline {
            buf.push(b'\n');
        }
        for op in &batch.ops {
            write_journal_op(&mut buf, op);
        }
        let Ok(mut file) = open_owner_only_append(&path) else {
            return FlushOutcome::Retry(batch.ops);
        };
        if file.write_all(&buf).is_err() || file.flush().is_err() {
            return FlushOutcome::Retry(batch.ops);
        }
        let new_len = file
            .metadata()
            .map_or(read_offset + buf.len() as u64, |m| m.len());
        FlushOutcome::Applied {
            sync,
            new_cursor: SyncCursor {
                clear_epoch: epoch,
                rewrite_seq: rewrite,
                read_offset: new_len,
                loaded: true,
                file_seen: true,
            },
            compacted: false,
            appended_ops: batch.ops.len(),
        }
    }

    /// Reconcile a detached flush outcome back into the in-memory store.
    pub(crate) fn apply_flush_outcome(&mut self, outcome: FlushOutcome, now_secs: u64) {
        match outcome {
            FlushOutcome::Retry(mut ops) => {
                // Keep order: earlier batch ops first, then any newer ops learned while flushing.
                ops.append(&mut self.pending_ops);
                self.pending_ops = ops;
            }
            FlushOutcome::Cleared {
                bytes,
                epoch,
                rewrite,
            } => {
                self.apply_disk_sync(
                    DiskSync::Cleared {
                        bytes,
                        epoch,
                        rewrite,
                    },
                    now_secs,
                );
            }
            FlushOutcome::Applied {
                sync,
                new_cursor,
                compacted,
                appended_ops,
            } => {
                match sync {
                    DiskSync::NoChange => {}
                    other => self.apply_disk_sync(other, now_secs),
                }
                self.clear_epoch = new_cursor.clear_epoch;
                self.rewrite_seq = new_cursor.rewrite_seq;
                self.read_offset = new_cursor.read_offset;
                self.loaded = true;
                self.file_seen = true;
                if compacted {
                    self.journal_ops = 0;
                } else {
                    self.journal_ops += appended_ops;
                }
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
        if !is_valid_key(prev1) || !is_valid_value(next) {
            return false;
        }
        self.insert_unigram(prev1, next, 1, now_secs, true);
        if let Some(a1) = prev2 {
            if is_valid_bigram(a1, prev1) {
                self.insert_bigram(a1, prev1, next, 1, now_secs, true);
            }
        }
        if self.total_pairs > self.max_pairs {
            self.evict_to_limit(now_secs);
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
    pub fn suggest(&self, ctx: &LookupContext, now_secs: u64) -> Vec<String> {
        let mut scores: HashMap<&str, (f64, u64, u32)> = HashMap::new();
        fn add_hits<'a>(
            scores: &mut HashMap<&'a str, (f64, u64, u32)>,
            followers: &'a [Follower],
            match_weight: f64,
            now_secs: u64,
            scoring: &ScoringParams,
        ) {
            for f in followers {
                if is_expired(f.last_used, now_secs) {
                    continue;
                }
                let score = compute_score(f.count, f.last_used, now_secs, match_weight, scoring);
                scores
                    .entry(f.text.as_ref())
                    .and_modify(|best| {
                        if score > best.0
                            || (score == best.0 && (f.last_used, f.count) > (best.1, best.2))
                        {
                            *best = (score, f.last_used, f.count);
                        }
                    })
                    .or_insert((score, f.last_used, f.count));
            }
        }

        let last_chars = ctx.last_commit.chars().count();
        let mut matched_whole = false;

        // 1. Two-commit bigram match (A1, A2).
        if let Some(a1) = ctx.prev_commit.as_deref() {
            let mut buf = [0u8; BIGRAM_STACK_BUF];
            if let Some(key) = encode_bigram(a1, &ctx.last_commit, &mut buf) {
                if let Some(followers) = self.bigrams.get(key) {
                    let len = (a1.chars().count() + last_chars).min(12) as f64;
                    let weight = self.scoring.bigram_base + self.scoring.bigram_len_step * len;
                    add_hits(&mut scores, followers, weight, now_secs, &self.scoring);
                    if !followers.is_empty() {
                        matched_whole = true;
                    }
                }
            }
        }

        // 2. Exact unigram commit match A2.
        if last_chars > 0 && last_chars <= MAX_KEY_CHARS {
            if let Some(followers) = self.unigrams.get(ctx.last_commit.as_str()) {
                let len = last_chars.min(8) as f64;
                let weight = self.scoring.unigram_base + self.scoring.unigram_len_step * len;
                add_hits(&mut scores, followers, weight, now_secs, &self.scoring);
                if !followers.is_empty() {
                    matched_whole = true;
                }
            }
        }

        // 3. Suffix lookup on unbroken recent history without a dictionary:
        //    - Always check suffixes strictly longer than `last_commit` (helps 键道/五笔
        //      single-char sequences match multi-char learned keys).
        //    - When no whole commit matched, find the longest known key that is a suffix
        //      of `recent_text` (at least 2 chars, or 1 when `last_commit` itself was 1 char).
        let min_suffix_chars = if last_chars == 1 { 1 } else { 2 };
        let hist = if ctx.recent_text.is_empty() {
            ctx.last_commit.as_str()
        } else {
            ctx.recent_text.as_str()
        };
        if let Some((suffix_len, followers)) =
            self.longest_known_suffix(hist, last_chars, min_suffix_chars, matched_whole)
        {
            let len = suffix_len.min(8) as f64;
            let weight = self.scoring.suffix_base + self.scoring.unigram_len_step * len;
            add_hits(&mut scores, followers, weight, now_secs, &self.scoring);
        }

        // Rule 5: No suggestion equal to what was just typed twice in a row.
        let repeated_word = ctx
            .prev_commit
            .as_deref()
            .filter(|prev| *prev == ctx.last_commit);

        let mut ranked: Vec<(&str, f64, u64, u32)> = scores
            .into_iter()
            .filter(|(text, _)| repeated_word != Some(*text))
            .map(|(text, (score, last_used, count))| (text, score, last_used, count))
            .collect();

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

        if removed {
            self.evict_cache.clear();
        }
        removed
    }

    pub fn clear_in_memory(&mut self) {
        self.unigrams.clear();
        self.bigrams.clear();
        self.total_pairs = 0;
        self.pending_ops.clear();
        self.evict_cache.clear();
    }

    /// Prune expired (> 180 days) entries and enforce `max_pairs`.
    pub fn prune(&mut self, now_secs: u64) -> usize {
        let before = self.total_pairs;
        let remove_expired = |map: &mut HashMap<Box<str>, Vec<Follower>>, total: &mut usize| {
            map.retain(|_, list| {
                let len_before = list.len();
                list.retain(|f| !is_expired(f.last_used, now_secs));
                *total = total.saturating_sub(len_before - list.len());
                !list.is_empty()
            });
        };
        remove_expired(&mut self.unigrams, &mut self.total_pairs);
        remove_expired(&mut self.bigrams, &mut self.total_pairs);
        if self.total_pairs > self.max_pairs {
            self.evict_to_limit(now_secs);
        }
        if self.total_pairs != before {
            self.evict_cache.clear();
        }
        before.saturating_sub(self.total_pairs)
    }

    /// Approximate heap bytes owned by the store (for telemetry & memory assertions).
    pub fn estimated_heap_bytes(&self) -> usize {
        let map_bytes = |map: &HashMap<Box<str>, Vec<Follower>>| -> usize {
            let table = map.capacity()
                * (std::mem::size_of::<Box<str>>() + std::mem::size_of::<Vec<Follower>>() + 1);
            let entries: usize = map
                .iter()
                .map(|(k, v)| {
                    k.len()
                        + v.capacity() * std::mem::size_of::<Follower>()
                        + v.iter().map(|f| f.text.len()).sum::<usize>()
                })
                .sum();
            table + entries
        };
        map_bytes(&self.unigrams)
            + map_bytes(&self.bigrams)
            + self.evict_cache.capacity() * std::mem::size_of::<EvictCandidate>()
    }

    // ── Persistence ───────────────────────────────────────────────────────────

    /// Initial load from disk (call off the key path, once per runtime).
    pub fn load_from_disk(&mut self, root: &Path, now_secs: u64) {
        self.loaded = true;
        let path = root.join(HABITS_FILE);
        if !path.exists() {
            return;
        }
        let lock_file = open_lock_file(root).ok();
        let locked = lock_file
            .as_ref()
            .is_some_and(|file| crate::lock_file(file, false).is_ok());
        // Even if the lock is currently held or the root is read-only, we can
        // still read any existing snapshot safely (torn lines are skipped).
        let _ = locked;
        if let Ok(bytes) = fs::read(&path) {
            self.file_seen = true;
            self.load_bytes(&bytes, now_secs);
        }
    }

    /// Check disk for external clear, compaction, or peer appends. Non-blocking:
    /// if the lock is busy, skips quietly without waiting.
    pub fn sync_from_disk(&mut self, root: &Path, now_secs: u64) {
        if !root.join(HABITS_FILE).exists() {
            if self.file_seen {
                self.clear_in_memory();
                self.clear_epoch = 0;
                self.rewrite_seq = 0;
                self.read_offset = 0;
                self.journal_ops = 0;
                self.file_seen = false;
            }
            self.loaded = true;
            return;
        }
        let Ok(lock) = open_lock_file(root) else {
            return;
        };
        if crate::lock_file(&lock, false).is_err() {
            return;
        }
        self.sync_under_lock(root, now_secs);
    }

    /// Flush buffered journal ops to disk (appending or compacting). Non-blocking
    /// on the file lock; if the root is read-only or locked, keeps working in memory.
    pub fn flush_to_disk(&mut self, root: &Path, now_secs: u64) {
        let Ok(lock) = open_lock_file(root) else {
            return;
        };
        if crate::lock_file(&lock, false).is_err() {
            return;
        }
        self.sync_under_lock(root, now_secs);
        if self.pending_ops.is_empty() {
            return;
        }
        let path = root.join(HABITS_FILE);
        let should_compact = self.journal_ops >= COMPACT_MIN_OPS
            && self.journal_ops >= self.total_pairs.max(1);
        if should_compact {
            let _ = self.write_compacted_under_lock(&path, now_secs);
        } else if self.append_pending_under_lock(&path).is_err() {
            // Best-effort fallback: leave in memory if unwritable.
        }
    }

    /// Clear all habits on disk (used by the App or an explicit clear call).
    /// Bumps the clear epoch so running IME processes notice on their next
    /// commit/sync and never write pre-clear entries back.
    pub fn clear_on_disk(root: &Path) -> Result<(), String> {
        fs::create_dir_all(root).map_err(|e| format!("clear input habits: {e}"))?;
        let lock = open_lock_file(root).map_err(|e| format!("clear input habits: {e}"))?;
        acquire_lock_with_timeout(&lock, CLEAR_LOCK_TIMEOUT)
            .map_err(|e| format!("clear input habits: {e}"))?;
        let path = root.join(HABITS_FILE);
        let current_epoch = fs::read(&path)
            .ok()
            .and_then(|bytes| parse_header_line(&bytes).map(|(epoch, _)| epoch))
            .unwrap_or(0);
        let next_epoch = current_epoch.saturating_add(1).max(unix_now_millis());
        let content = format!("H\t{next_epoch}\t0\n");
        write_owner_only_atomic(&path, content.as_bytes())
            .map_err(|e| format!("clear input habits: {e}"))?;
        Ok(())
    }

    /// Read the number of live (non-expired) learned pairs from disk.
    pub fn count_on_disk(root: &Path, now_secs: u64) -> usize {
        let path = root.join(HABITS_FILE);
        let Ok(bytes) = fs::read(&path) else {
            return 0;
        };
        let mut store = Self::new();
        store.load_bytes(&bytes, now_secs);
        store.pair_count()
    }

    // ── Internal helpers ──────────────────────────────────────────────────────

    fn sync_under_lock(&mut self, root: &Path, now_secs: u64) {
        let path = root.join(HABITS_FILE);
        let meta = match fs::symlink_metadata(&path) {
            Ok(meta) if meta.is_file() => meta,
            _ => {
                if self.file_seen {
                    // File was deleted externally: treat as clear.
                    self.clear_in_memory();
                    self.clear_epoch = 0;
                    self.rewrite_seq = 0;
                    self.read_offset = 0;
                    self.journal_ops = 0;
                    self.file_seen = false;
                }
                self.loaded = true;
                return;
            }
        };
        self.file_seen = true;
        let file_len = meta.len();
        let Ok(mut file) = File::open(&path) else {
            return;
        };
        // Read first line to inspect header epoch & rewrite_seq.
        let mut head_buf = [0u8; 64];
        let head_n = file.read(&mut head_buf).unwrap_or(0);
        let (disk_epoch, disk_rewrite) = parse_header_line(&head_buf[..head_n]).unwrap_or((0, 0));

        if !self.loaded {
            if let Ok(bytes) = fs::read(&path) {
                let pending = std::mem::take(&mut self.pending_ops);
                self.load_bytes(&bytes, now_secs);
                for op in pending {
                    self.apply_op(&op, true);
                }
                if self.total_pairs > self.max_pairs {
                    self.evict_to_limit(now_secs);
                }
            }
            self.loaded = true;
            return;
        }

        if disk_epoch > self.clear_epoch {
            // Another process cleared habits: wipe everything and drop pre-clear pending ops!
            if let Ok(bytes) = fs::read(&path) {
                self.load_bytes(&bytes, now_secs);
            } else {
                self.clear_in_memory();
                self.clear_epoch = disk_epoch;
                self.rewrite_seq = disk_rewrite;
                self.read_offset = file_len;
                self.journal_ops = 0;
            }
            return;
        }

        if disk_epoch == self.clear_epoch
            && (disk_rewrite != self.rewrite_seq || file_len < self.read_offset)
        {
            // Another process compacted the file: reload and replay local pending ops.
            if let Ok(bytes) = fs::read(&path) {
                let pending = std::mem::take(&mut self.pending_ops);
                self.load_bytes(&bytes, now_secs);
                for op in pending {
                    self.apply_op(&op, true);
                }
                if self.total_pairs > self.max_pairs {
                    self.evict_to_limit(now_secs);
                }
            }
            return;
        }

        if file_len > self.read_offset {
            if file.seek(SeekFrom::Start(self.read_offset)).is_ok() {
                let mut tail = Vec::with_capacity((file_len - self.read_offset) as usize);
                if file.read_to_end(&mut tail).is_ok() {
                    self.apply_journal_bytes(&tail, now_secs);
                    self.read_offset = file_len;
                    if self.total_pairs > self.max_pairs {
                        self.evict_to_limit(now_secs);
                    }
                }
            }
        }
    }

    fn load_bytes(&mut self, bytes: &[u8], now_secs: u64) {
        self.clear_in_memory();
        let (epoch, rewrite) = parse_header_line(bytes).unwrap_or((0, 0));
        self.clear_epoch = epoch;
        self.rewrite_seq = rewrite;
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
                    if let (Some(ep), Some(rw), None) = (parts.next(), parts.next(), parts.next()) {
                        if let (Ok(ep), Ok(rw)) = (ep.parse::<u64>(), rw.parse::<u64>()) {
                            if ep > self.clear_epoch {
                                self.clear_in_memory();
                                self.clear_epoch = ep;
                                self.rewrite_seq = rw;
                            }
                        }
                    }
                }
                "U" => {
                    if let (Some(a), Some(b), Some(delta), Some(ts), None) = (
                        parts.next(),
                        parts.next(),
                        parts.next(),
                        parts.next(),
                        parts.next(),
                    ) {
                        if let (Ok(delta), Ok(ts)) = (delta.parse::<u32>(), ts.parse::<u64>()) {
                            if delta > 0
                                && is_valid_key(a)
                                && is_valid_value(b)
                                && !is_expired(ts, now_secs)
                            {
                                self.insert_unigram(a, b, delta, ts, false);
                                self.journal_ops += 1;
                            }
                        }
                    }
                }
                "B" => {
                    if let (Some(a1), Some(a2), Some(b), Some(delta), Some(ts), None) = (
                        parts.next(),
                        parts.next(),
                        parts.next(),
                        parts.next(),
                        parts.next(),
                        parts.next(),
                    ) {
                        if let (Ok(delta), Ok(ts)) = (delta.parse::<u32>(), ts.parse::<u64>()) {
                            if delta > 0
                                && is_valid_bigram(a1, a2)
                                && is_valid_value(b)
                                && !is_expired(ts, now_secs)
                            {
                                self.insert_bigram(a1, a2, b, delta, ts, false);
                                self.journal_ops += 1;
                            }
                        }
                    }
                }
                "FU" => {
                    if let (Some(a), Some(b), None) = (parts.next(), parts.next(), parts.next()) {
                        self.remove_unigram_entry(a, b, false);
                        self.journal_ops += 1;
                    }
                }
                "FB" => {
                    if let (Some(a1), Some(a2), Some(b), None) =
                        (parts.next(), parts.next(), parts.next(), parts.next())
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
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut needs_header = true;
        let mut needs_leading_newline = false;
        if let Ok(mut existing) = File::open(path) {
            if let Ok(meta) = existing.metadata() {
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
        }

        let mut buf = Vec::with_capacity(self.pending_ops.len() * 48 + 32);
        if needs_header {
            let _ = writeln!(buf, "H\t{}\t{}", self.clear_epoch, self.rewrite_seq);
        } else if needs_leading_newline {
            buf.push(b'\n');
        }
        for op in &self.pending_ops {
            write_journal_op(&mut buf, op);
        }

        let mut file = open_owner_only_append(path)?;
        file.write_all(&buf)?;
        file.flush()?;
        let new_len = file.metadata().map_or(self.read_offset + buf.len() as u64, |m| m.len());
        self.read_offset = new_len;
        self.journal_ops += self.pending_ops.len();
        self.pending_ops.clear();
        self.file_seen = true;
        Ok(())
    }

    fn write_compacted_under_lock(&mut self, path: &Path, now_secs: u64) -> std::io::Result<()> {
        self.prune(now_secs);
        let next_rewrite = self.rewrite_seq.wrapping_add(1);
        let mut buf = Vec::with_capacity(self.total_pairs * 40 + 32);
        let _ = writeln!(buf, "H\t{}\t{}", self.clear_epoch, next_rewrite);
        for (a, followers) in &self.unigrams {
            for f in followers {
                let _ = writeln!(buf, "U\t{a}\t{}\t{}\t{}", f.text, f.count, f.last_used);
            }
        }
        for (key, followers) in &self.bigrams {
            if let Some((a1, a2)) = key.split_once(BIGRAM_SEP) {
                for f in followers {
                    let _ = writeln!(buf, "B\t{a1}\t{a2}\t{}\t{}\t{}", f.text, f.count, f.last_used);
                }
            }
        }
        write_owner_only_atomic(path, &buf)?;
        self.rewrite_seq = next_rewrite;
        self.read_offset = buf.len() as u64;
        self.journal_ops = 0;
        self.pending_ops.clear();
        self.file_seen = true;
        Ok(())
    }

    fn apply_op(&mut self, op: &JournalOp, record_pending: bool) {
        match op {
            JournalOp::AddUnigram { a, b, delta, last_used } => {
                self.insert_unigram(a, b, *delta, *last_used, record_pending);
            }
            JournalOp::AddBigram { a1, a2, b, delta, last_used } => {
                self.insert_bigram(a1, a2, b, *delta, *last_used, record_pending);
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

    fn insert_unigram(&mut self, a: &str, b: &str, delta: u32, last_used: u64, record: bool) {
        if let Some(list) = self.unigrams.get_mut(a) {
            if let Some(entry) = list.iter_mut().find(|f| f.text.as_ref() == b) {
                entry.count = entry.count.saturating_add(delta);
                entry.last_used = entry.last_used.max(last_used);
            } else {
                list.push(Follower {
                    text: b.into(),
                    count: delta,
                    last_used,
                });
                self.total_pairs += 1;
            }
        } else {
            let mut list = Vec::with_capacity(1);
            list.push(Follower {
                text: b.into(),
                count: delta,
                last_used,
            });
            self.unigrams.insert(a.into(), list);
            self.total_pairs += 1;
        }
        if record {
            self.pending_ops.push(JournalOp::AddUnigram {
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
        if let Some(list) = self.bigrams.get_mut(key_ref) {
            if let Some(entry) = list.iter_mut().find(|f| f.text.as_ref() == b) {
                entry.count = entry.count.saturating_add(delta);
                entry.last_used = entry.last_used.max(last_used);
            } else {
                list.push(Follower {
                    text: b.into(),
                    count: delta,
                    last_used,
                });
                self.total_pairs += 1;
            }
        } else {
            let mut list = Vec::with_capacity(1);
            list.push(Follower {
                text: b.into(),
                count: delta,
                last_used,
            });
            self.bigrams.insert(encode_bigram_owned(a1, a2), list);
            self.total_pairs += 1;
        }
        if record {
            self.pending_ops.push(JournalOp::AddBigram {
                a1: a1.into(),
                a2: a2.into(),
                b: b.into(),
                delta,
                last_used,
            });
        }
    }

    fn remove_unigram_entry(&mut self, a: &str, b: &str, record: bool) -> bool {
        let mut removed = false;
        let mut empty = false;
        if let Some(list) = self.unigrams.get_mut(a) {
            if let Some(pos) = list.iter().position(|f| f.text.as_ref() == b) {
                list.swap_remove(pos);
                self.total_pairs = self.total_pairs.saturating_sub(1);
                removed = true;
                empty = list.is_empty();
            }
        }
        if empty {
            self.unigrams.remove(a);
        }
        if removed && record {
            self.pending_ops.push(JournalOp::ForgetUnigram {
                a: a.into(),
                b: b.into(),
            });
        }
        removed
    }

    fn remove_bigram_entry(
        &mut self,
        key: &str,
        a1: &str,
        a2: &str,
        b: &str,
        record: bool,
    ) -> bool {
        let mut removed = false;
        let mut empty = false;
        if let Some(list) = self.bigrams.get_mut(key) {
            if let Some(pos) = list.iter().position(|f| f.text.as_ref() == b) {
                list.swap_remove(pos);
                self.total_pairs = self.total_pairs.saturating_sub(1);
                removed = true;
                empty = list.is_empty();
            }
        }
        if empty {
            self.bigrams.remove(key);
        }
        if removed && record {
            self.pending_ops.push(JournalOp::ForgetBigram {
                a1: a1.into(),
                a2: a2.into(),
                b: b.into(),
            });
        }
        removed
    }

    fn longest_known_suffix<'a>(
        &'a self,
        hist: &str,
        last_chars: usize,
        min_suffix_chars: usize,
        matched_whole: bool,
    ) -> Option<(usize, &'a [Follower])> {
        let mut char_starts: [usize; MAX_KEY_CHARS + 1] = [0; MAX_KEY_CHARS + 1];
        let mut count = 0usize;
        for (idx, _) in hist.char_indices().rev().take(MAX_KEY_CHARS) {
            count += 1;
            char_starts[count] = idx;
        }
        // Try suffixes from longest down to `min_len`.
        // If we already matched the whole commit, only look for suffixes strictly
        // longer than `last_commit` (e.g. "明天" when user typed "明" then "天").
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
            let suffix = &hist[char_starts[len]..];
            if let Some(followers) = self.unigrams.get(suffix) {
                if !followers.is_empty() {
                    return Some((len, followers.as_slice()));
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
            let suffix = &hist[idx..];
            if let Some(followers) = self.unigrams.get(suffix) {
                if followers.iter().any(|f| f.text.as_ref() == value) && seen.insert(suffix) {
                    keys.push(suffix);
                }
            }
        }
        keys
    }

    fn dominant_follower(&self, key: &str, now_secs: u64) -> Option<&str> {
        let followers = self.unigrams.get(key)?;
        let mut total: u64 = 0;
        let mut best: Option<&Follower> = None;
        for f in followers {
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

    /// Evict oldest and rarest pairs until `total_pairs <= max_pairs`.
    /// Uses a cached batch of lowest-priority victims so single-step evictions
    /// at full capacity stay well below 0.1 ms.
    fn evict_to_limit(&mut self, now_secs: u64) {
        const BATCH_SIZE: usize = 128;
        while self.total_pairs > self.max_pairs {
            if let Some(candidate) = self.evict_cache.pop() {
                let still_matches = if candidate.is_bigram {
                    self.bigrams.get(candidate.key.as_ref()).is_some_and(|list| {
                        list.iter().any(|f| {
                            f.text == candidate.value
                                && f.count == candidate.count
                                && f.last_used == candidate.last_used
                        })
                    })
                } else {
                    self.unigrams.get(candidate.key.as_ref()).is_some_and(|list| {
                        list.iter().any(|f| {
                            f.text == candidate.value
                                && f.count == candidate.count
                                && f.last_used == candidate.last_used
                        })
                    })
                };
                if still_matches {
                    if candidate.is_bigram {
                        let empty = if let Some(list) = self.bigrams.get_mut(candidate.key.as_ref()) {
                            if let Some(pos) = list.iter().position(|f| f.text == candidate.value) {
                                list.swap_remove(pos);
                                self.total_pairs = self.total_pairs.saturating_sub(1);
                            }
                            list.is_empty()
                        } else {
                            false
                        };
                        if empty {
                            self.bigrams.remove(candidate.key.as_ref());
                        }
                    } else {
                        let empty = if let Some(list) = self.unigrams.get_mut(candidate.key.as_ref()) {
                            if let Some(pos) = list.iter().position(|f| f.text == candidate.value) {
                                list.swap_remove(pos);
                                self.total_pairs = self.total_pairs.saturating_sub(1);
                            }
                            list.is_empty()
                        } else {
                            false
                        };
                        if empty {
                            self.unigrams.remove(candidate.key.as_ref());
                        }
                    }
                }
                continue;
            }

            // Refill eviction batch: first drop any expired entries, then collect
            // the `BATCH_SIZE` rarest-and-oldest remaining entries.
            let mut expired_removed = false;
            for map in [&mut self.unigrams, &mut self.bigrams] {
                map.retain(|_, list| {
                    let before = list.len();
                    list.retain(|f| !is_expired(f.last_used, now_secs));
                    let removed = before - list.len();
                    if removed > 0 {
                        self.total_pairs = self.total_pairs.saturating_sub(removed);
                        expired_removed = true;
                    }
                    !list.is_empty()
                });
            }
            if expired_removed && self.total_pairs <= self.max_pairs {
                break;
            }

            // Collect lowest (count, last_used) pairs. Priority: lowest count, then oldest last_used.
            // To keep scanning fast, maintain a bounded vec of the `BATCH_SIZE` smallest.
            let mut victims: Vec<EvictCandidate> = Vec::with_capacity(BATCH_SIZE + 1);
            let mut max_priority: (u32, u64) = (u32::MAX, u64::MAX);
            for (is_bigram, map) in [(false, &self.unigrams), (true, &self.bigrams)] {
                for (key, list) in map {
                    for f in list {
                        let prio = (f.count, f.last_used);
                        if victims.len() < BATCH_SIZE || prio < max_priority {
                            victims.push(EvictCandidate {
                                is_bigram,
                                key: key.clone(),
                                value: f.text.clone(),
                                count: f.count,
                                last_used: f.last_used,
                            });
                            if victims.len() > BATCH_SIZE * 2 {
                                victims.sort_unstable_by_key(|c| (c.count, c.last_used));
                                victims.truncate(BATCH_SIZE);
                                let last = victims.last().unwrap();
                                max_priority = (last.count, last.last_used);
                            }
                        }
                    }
                }
            }
            if victims.is_empty() {
                break;
            }
            victims.sort_unstable_by_key(|c| (c.count, c.last_used));
            victims.truncate(BATCH_SIZE);
            // Reverse so `pop()` yields the very rarest & oldest first.
            victims.reverse();
            self.evict_cache = victims;
        }
    }
}

fn is_expired(last_used: u64, now_secs: u64) -> bool {
    now_secs.saturating_sub(last_used) > RETENTION_SECS
}

fn inspect_disk_under_lock(root: &Path, cursor: SyncCursor) -> DiskSync {
    let path = root.join(HABITS_FILE);
    let meta = match fs::symlink_metadata(&path) {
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
    let Ok(mut file) = File::open(&path) else {
        return DiskSync::NoChange;
    };
    let mut head_buf = [0u8; 64];
    let head_n = file.read(&mut head_buf).unwrap_or(0);
    let (disk_epoch, disk_rewrite) = parse_header_line(&head_buf[..head_n]).unwrap_or((0, 0));

    if !cursor.loaded {
        return match fs::read(&path) {
            Ok(bytes) => DiskSync::Reload { bytes },
            Err(_) => DiskSync::NoChange,
        };
    }

    if disk_epoch > cursor.clear_epoch {
        let bytes = fs::read(&path).unwrap_or_default();
        return DiskSync::Cleared {
            bytes,
            epoch: disk_epoch,
            rewrite: disk_rewrite,
        };
    }

    if disk_epoch == cursor.clear_epoch
        && (disk_rewrite != cursor.rewrite_seq || file_len < cursor.read_offset)
    {
        return match fs::read(&path) {
            Ok(bytes) => DiskSync::Reload { bytes },
            Err(_) => DiskSync::NoChange,
        };
    }

    if file_len > cursor.read_offset {
        if file.seek(SeekFrom::Start(cursor.read_offset)).is_ok() {
            let mut tail = Vec::with_capacity((file_len - cursor.read_offset) as usize);
            if file.read_to_end(&mut tail).is_ok() {
                return DiskSync::Append {
                    tail,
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
    let age_days = now_secs.saturating_sub(last_used) as f64 / 86_400.0;
    let recency = 0.5_f64.powf(age_days / params.half_life_days);
    let freq = 1.0 + (count.max(1) as f64).ln();
    match_weight * freq * recency
}

fn parse_header_line(bytes: &[u8]) -> Option<(u64, u64)> {
    let end = bytes.iter().position(|&b| b == b'\n')?;
    let line = std::str::from_utf8(&bytes[..end]).ok()?.trim_end_matches('\r');
    let mut parts = line.split('\t');
    if parts.next()? != "H" {
        return None;
    }
    let epoch = parts.next()?.parse::<u64>().ok()?;
    let rewrite = parts.next()?.parse::<u64>().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some((epoch, rewrite))
}

fn write_journal_op(buf: &mut Vec<u8>, op: &JournalOp) {
    match op {
        JournalOp::AddUnigram { a, b, delta, last_used } => {
            let _ = writeln!(buf, "U\t{a}\t{b}\t{delta}\t{last_used}");
        }
        JournalOp::AddBigram { a1, a2, b, delta, last_used } => {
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

fn open_lock_file(root: &Path) -> std::io::Result<File> {
    let lock_path = root.join(HABITS_LOCK_FILE);
    let mut opts = OpenOptions::new();
    opts.read(true).write(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let file = opts.open(&lock_path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(&lock_path, fs::Permissions::from_mode(0o600));
    }
    Ok(file)
}

fn open_owner_only_append(path: &Path) -> std::io::Result<File> {
    let mut opts = OpenOptions::new();
    opts.create(true).append(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let file = opts.open(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
    Ok(file)
}

fn write_owner_only_atomic(path: &Path, content: &[u8]) -> std::io::Result<()> {
    use std::sync::atomic::{AtomicU64, Ordering};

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
        opts.mode(0o600);
    }
    let outcome = opts
        .open(&tmp)
        .and_then(|mut file| {
            file.write_all(content)?;
            file.sync_all()
        })
        .and_then(|()| {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
            }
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
}
