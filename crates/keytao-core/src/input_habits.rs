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
    io::{BufRead, BufReader, ErrorKind, Read, Seek, SeekFrom, Write},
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

pub const MAX_FORGET_MARKS: usize = 5_000;
pub const MIN_VALID_UNIX_SECS: u64 = 1_577_836_800; // 2020-01-01T00:00:00Z
const COMPOUND_MIN_COUNT: u32 = 3;
const BIGRAM_SEP: char = '\u{1f}';
const BIGRAM_STACK_BUF: usize = MAX_KEY_CHARS * 4 + 4;
const CLEAR_LOCK_TIMEOUT: Duration = Duration::from_secs(2);
const CLEAR_LOCK_POLL: Duration = Duration::from_millis(10);
const COMPACT_MIN_OPS: usize = 512;
const FORMAT_MAJOR_VERSION: u32 = 1;
const CLOCK_SKEW_GRACE_SECS: u64 = 3_600;
const MAX_READ_TAIL_BYTES: u64 = 4 * 1024 * 1024;
const MAX_FULL_READ_BYTES: u64 = 16 * 1024 * 1024;
const MAX_LINE_BYTES: usize = 4 * 1024;
const READ_BUF_BYTES: usize = 16 * 1024;
const CLOUD_HABIT_HALF_LIFE_DAYS: f64 = 90.0;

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
                | '(' | ')' | '（' | '）'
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
    let mut count = 0usize;
    let mut last_label = "";
    for label in host.split('.') {
        if label.is_empty()
            || label.starts_with('-')
            || label.ends_with('-')
            || !label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        {
            return false;
        }
        last_label = label;
        count += 1;
    }
    count >= 2 && is_valid_tld(last_label)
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
        forgotten_at: u64,
    },
    ForgetBigram {
        a1: Box<str>,
        a2: Box<str>,
        b: Box<str>,
        forgotten_at: u64,
    },
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HabitUnigram {
    pub a: String,
    pub b: String,
    pub count: u32,
    pub last_used: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HabitBigram {
    pub a1: String,
    pub a2: String,
    pub b: String,
    pub count: u32,
    pub last_used: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HabitForgetUnigram {
    pub a: String,
    pub b: String,
    pub forgotten_at: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HabitForgetBigram {
    pub a1: String,
    pub a2: String,
    pub b: String,
    pub forgotten_at: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HabitSnapshot {
    pub clear_epoch: u64,
    pub unigrams: Vec<HabitUnigram>,
    pub bigrams: Vec<HabitBigram>,
    pub forget_unigrams: Vec<HabitForgetUnigram>,
    pub forget_bigrams: Vec<HabitForgetBigram>,
}

impl HabitSnapshot {
    pub fn live_count(&self) -> usize {
        self.unigrams.len() + self.bigrams.len()
    }

    pub fn forget_count(&self) -> usize {
        self.forget_unigrams.len() + self.forget_bigrams.len()
    }

    /// Select up to `limit` live habits ranked by 90-day half-life decayed count
    /// (ties broken deterministically by canonical wire bytes).
    pub fn select_top_live(
        &self,
        limit: usize,
        now_secs: u64,
    ) -> (Vec<HabitUnigram>, Vec<HabitBigram>) {
        if limit == 0 {
            return (Vec::new(), Vec::new());
        }
        if self.live_count() <= limit {
            return (self.unigrams.clone(), self.bigrams.clone());
        }
        let ref_secs = self
            .unigrams
            .iter()
            .map(|u| u.last_used)
            .chain(self.bigrams.iter().map(|b| b.last_used))
            .max()
            .unwrap_or(now_secs);
        enum Ranked<'a> {
            U(&'a HabitUnigram),
            B(&'a HabitBigram),
        }
        let mut ranked: Vec<(f64, String, Ranked<'_>)> = Vec::with_capacity(self.live_count());
        for u in &self.unigrams {
            ranked.push((
                habit_ranking_score(u.count, u.last_used, ref_secs),
                format!("U\t{}\t{}\t{}\t{}", u.a, u.b, u.count, u.last_used),
                Ranked::U(u),
            ));
        }
        for b in &self.bigrams {
            ranked.push((
                habit_ranking_score(b.count, b.last_used, ref_secs),
                format!(
                    "B\t{}\t{}\t{}\t{}\t{}",
                    b.a1, b.a2, b.b, b.count, b.last_used
                ),
                Ranked::B(b),
            ));
        }
        ranked.sort_by(|x, y| {
            y.0.total_cmp(&x.0)
                .then_with(|| x.1.as_bytes().cmp(y.1.as_bytes()))
        });
        let mut unigrams = Vec::new();
        let mut bigrams = Vec::new();
        for (_, _, item) in ranked.into_iter().take(limit) {
            match item {
                Ranked::U(u) => unigrams.push(u.clone()),
                Ranked::B(b) => bigrams.push(b.clone()),
            }
        }
        (unigrams, bigrams)
    }
}

/// Clamp a future habit timestamp to `now_secs` when `now_secs` is a valid clock.
pub fn clamp_future_habit_ts(ts: u64, now_secs: u64) -> u64 {
    if now_secs >= MIN_VALID_UNIX_SECS && ts > now_secs {
        now_secs
    } else {
        ts
    }
}

/// Ranking score for cloud / file selection: count with a 90-day half-life.
pub fn habit_ranking_score(count: u32, last_used: u64, ref_secs: u64) -> f64 {
    let age_days = ref_secs.saturating_sub(last_used) as f64 / 86_400.0;
    (count.max(1) as f64) * 0.5_f64.powf(age_days / CLOUD_HABIT_HALF_LIFE_DAYS)
}

/// Deterministic, commutative, associative, idempotent merge of two habit snapshots
/// following the cloud memory contract:
/// - U/B same key: count = max, last_used = max.
/// - X/Y same key: forgotten_at = max.
/// - A forget mark wins iff forgotten_at >= live.last_used.
/// - Habits and forget marks older than 180 days expire.
/// - If `clear_before_secs` is Some(cut), local entries/marks with time <= cut are dropped.
pub fn merge_habit_snapshots(
    local: &HabitSnapshot,
    incoming: &HabitSnapshot,
    now_secs: u64,
    clear_before_secs: Option<u64>,
) -> HabitSnapshot {
    use std::collections::BTreeMap;

    let mut unigrams: BTreeMap<(String, String), (u32, u64)> = BTreeMap::new();
    let mut bigrams: BTreeMap<(String, String, String), (u32, u64)> = BTreeMap::new();
    let mut forget_u: BTreeMap<(String, String), u64> = BTreeMap::new();
    let mut forget_b: BTreeMap<(String, String, String), u64> = BTreeMap::new();

    let mut add_u = |u: &HabitUnigram, cut: Option<u64>, clamp_local: bool| {
        if u.count == 0
            || u.last_used < MIN_VALID_UNIX_SECS
            || !is_valid_key(&u.a)
            || !is_valid_value(&u.b)
            || has_four_digits_over_parts(&[&u.a, &u.b])
            || is_expired(u.last_used, now_secs)
            || cut.is_some_and(|c| u.last_used <= c)
        {
            return;
        }
        let ts = if clamp_local {
            clamp_future_habit_ts(u.last_used, now_secs)
        } else {
            u.last_used
        };
        let key = (u.a.clone(), u.b.clone());
        unigrams
            .entry(key)
            .and_modify(|(c, cur_ts)| {
                *c = (*c).max(u.count);
                *cur_ts = (*cur_ts).max(ts);
            })
            .or_insert((u.count, ts));
    };

    let mut add_b = |b: &HabitBigram, cut: Option<u64>, clamp_local: bool| {
        if b.count == 0
            || b.last_used < MIN_VALID_UNIX_SECS
            || !is_valid_bigram(&b.a1, &b.a2)
            || !is_valid_value(&b.b)
            || has_four_digits_over_parts(&[&b.a1, &b.a2, &b.b])
            || is_expired(b.last_used, now_secs)
            || cut.is_some_and(|c| b.last_used <= c)
        {
            return;
        }
        let ts = if clamp_local {
            clamp_future_habit_ts(b.last_used, now_secs)
        } else {
            b.last_used
        };
        let key = (b.a1.clone(), b.a2.clone(), b.b.clone());
        bigrams
            .entry(key)
            .and_modify(|(c, cur_ts)| {
                *c = (*c).max(b.count);
                *cur_ts = (*cur_ts).max(ts);
            })
            .or_insert((b.count, ts));
    };

    let mut add_fu = |f: &HabitForgetUnigram, cut: Option<u64>| {
        if f.forgotten_at < MIN_VALID_UNIX_SECS
            || !is_valid_key(&f.a)
            || !is_valid_value(&f.b)
            || is_expired(f.forgotten_at, now_secs)
            || cut.is_some_and(|c| f.forgotten_at <= c)
        {
            return;
        }
        let key = (f.a.clone(), f.b.clone());
        forget_u
            .entry(key)
            .and_modify(|ts| *ts = (*ts).max(f.forgotten_at))
            .or_insert(f.forgotten_at);
    };

    let mut add_fb = |f: &HabitForgetBigram, cut: Option<u64>| {
        if f.forgotten_at < MIN_VALID_UNIX_SECS
            || !is_valid_bigram(&f.a1, &f.a2)
            || !is_valid_value(&f.b)
            || is_expired(f.forgotten_at, now_secs)
            || cut.is_some_and(|c| f.forgotten_at <= c)
        {
            return;
        }
        let key = (f.a1.clone(), f.a2.clone(), f.b.clone());
        forget_b
            .entry(key)
            .and_modify(|ts| *ts = (*ts).max(f.forgotten_at))
            .or_insert(f.forgotten_at);
    };

    for u in &local.unigrams {
        add_u(u, clear_before_secs, true);
    }
    for u in &incoming.unigrams {
        add_u(u, None, false);
    }
    for b in &local.bigrams {
        add_b(b, clear_before_secs, true);
    }
    for b in &incoming.bigrams {
        add_b(b, None, false);
    }
    for f in &local.forget_unigrams {
        add_fu(f, None);
    }
    for f in &incoming.forget_unigrams {
        add_fu(f, None);
    }
    for f in &local.forget_bigrams {
        add_fb(f, None);
    }
    for f in &incoming.forget_bigrams {
        add_fb(f, None);
    }

    // Apply forget precedence: forget wins when forgotten_at >= live.last_used.
    forget_u.retain(|key, &mut f_ts| {
        if let Some(&(_, live_ts)) = unigrams.get(key) {
            if f_ts >= live_ts {
                unigrams.remove(key);
                true
            } else {
                false
            }
        } else {
            true
        }
    });
    forget_b.retain(|key, &mut f_ts| {
        if let Some(&(_, live_ts)) = bigrams.get(key) {
            if f_ts >= live_ts {
                bigrams.remove(key);
                true
            } else {
                false
            }
        } else {
            true
        }
    });

    // Cap forget marks to MAX_FORGET_MARKS newest (ties broken by bytes).
    if forget_u.len() + forget_b.len() > MAX_FORGET_MARKS {
        enum FKey {
            U(String, String),
            B(String, String, String),
        }
        let mut all: Vec<(u64, String, FKey)> = Vec::with_capacity(forget_u.len() + forget_b.len());
        for ((a, b), ts) in forget_u {
            let line = format!("X\t{a}\t{b}\t{ts}");
            all.push((ts, line, FKey::U(a, b)));
        }
        for ((a1, a2, b), ts) in forget_b {
            let line = format!("Y\t{a1}\t{a2}\t{b}\t{ts}");
            all.push((ts, line, FKey::B(a1, a2, b)));
        }
        all.sort_by(|x, y| {
            y.0.cmp(&x.0)
                .then_with(|| x.1.as_bytes().cmp(y.1.as_bytes()))
        });
        all.truncate(MAX_FORGET_MARKS);
        forget_u = BTreeMap::new();
        forget_b = BTreeMap::new();
        for (ts, _, key) in all {
            match key {
                FKey::U(a, b) => {
                    forget_u.insert((a, b), ts);
                }
                FKey::B(a1, a2, b) => {
                    forget_b.insert((a1, a2, b), ts);
                }
            }
        }
    }

    HabitSnapshot {
        clear_epoch: local.clear_epoch,
        unigrams: unigrams
            .into_iter()
            .map(|((a, b), (count, last_used))| HabitUnigram {
                a,
                b,
                count,
                last_used,
            })
            .collect(),
        bigrams: bigrams
            .into_iter()
            .map(|((a1, a2, b), (count, last_used))| HabitBigram {
                a1,
                a2,
                b,
                count,
                last_used,
            })
            .collect(),
        forget_unigrams: forget_u
            .into_iter()
            .map(|((a, b), forgotten_at)| HabitForgetUnigram { a, b, forgotten_at })
            .collect(),
        forget_bigrams: forget_b
            .into_iter()
            .map(|((a1, a2, b), forgotten_at)| HabitForgetBigram {
                a1,
                a2,
                b,
                forgotten_at,
            })
            .collect(),
    }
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
        if is_pure_punctuation_or_space(text)
            || text.chars().any(is_invisible_or_control)
            || is_sensitive_token(text)
            || has_four_digits_over_parts(&[&self.recent_text, text])
        {
            return (self.finalize_and_break(), false);
        }
        let finalized = self.pending_learn.take();
        let suggestable = self.push_commit(text, now_secs);
        (finalized, suggestable)
    }

    /// Handle an accepted inline correction that replaced the tail of the
    /// previous commit: drop the typo's held-back pair and replace `last_commit`
    /// with the corrected text.
    pub fn on_inline_correction(
        &mut self,
        delete_chars: usize,
        commit_text: &str,
        now_secs: u64,
    ) -> bool {
        self.pending_learn = None;
        let keep = self.recent_text.chars().count().saturating_sub(delete_chars);
        if let Some((idx, _)) = self.recent_text.char_indices().nth(keep) {
            self.recent_text.truncate(idx);
        } else if keep == 0 {
            self.recent_text.clear();
        }
        if let Some(last) = &self.last_commit {
            if delete_chars >= last.chars().count() {
                self.last_commit = self.prev_commit.take();
            } else {
                let remain = last.chars().count() - delete_chars;
                self.last_commit = Some(last.chars().take(remain).collect());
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
        self.push_commit(commit_text, now_secs)
    }

    fn push_commit(&mut self, text: &str, now_secs: u64) -> bool {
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
            self.prev_commit = None;
            self.last_commit = None;
            self.recent_text.clear();
            return false;
        }
        self.prev_commit = self.last_commit.take();
        self.last_commit = Some(text.to_owned());
        self.append_recent_text(text);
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
    forgotten_unigrams: HashMap<(Arc<str>, Arc<str>), u64>,
    forgotten_bigrams: HashMap<(Arc<str>, Arc<str>), u64>,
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
            forgotten_unigrams: HashMap::new(),
            forgotten_bigrams: HashMap::new(),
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
    /// Non-blocking on lock; only reads owned regular files (at most last 4 MB).
    pub(crate) fn read_disk_sync(root: &Path, cursor: SyncCursor, now_secs: u64) -> DiskSync {
        let path = root.join(HABITS_FILE);
        match check_path_before_open(&path, false) {
            Ok(()) => {}
            Err(err) if err.kind() == ErrorKind::NotFound => {
                return if cursor.file_seen {
                    DiskSync::DeletedExternally
                } else {
                    DiskSync::NoChange
                };
            }
            Err(_) => return DiskSync::NoChange,
        }
        let Ok(lock) = open_lock_file(root) else {
            // Read-only root: still allow initial read once if file exists.
            if !cursor.loaded {
                if let Ok(file) = open_regular_read_nofollow(&path) {
                    let mut parsed = HabitStore::with_limit(cursor.max_pairs);
                    parsed.file_seen = true;
                    parsed.load_from_file(file, now_secs);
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
        _now_secs: u64,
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
            DiskSync::Reload { parsed } => self.merge_reloaded(parsed),
            DiskSync::Append { ops, new_offset } => {
                self.file_seen = true;
                for op in ops {
                    self.apply_op(&op, false);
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

    fn merge_reloaded(&mut self, mut parsed: Box<HabitStore>) -> (Option<Box<HabitStore>>, bool) {
        if self.needs_full_rewrite && !parsed.read_only_disk {
            // R6: In-memory state is authoritative; adopt only disk cursor.
            self.clear_epoch = parsed.clear_epoch;
            self.rewrite_seq = parsed.rewrite_seq;
            self.read_offset = parsed.read_offset;
            self.file_seen = parsed.file_seen;
            self.loaded = true;
            return (Some(parsed), false);
        }
        parsed.scoring = self.scoring;
        parsed.loaded = true;
        for op in std::mem::take(&mut self.pending_ops) {
            parsed.apply_op(&op, !parsed.read_only_disk);
        }
        if parsed.total_pairs > parsed.max_pairs {
            parsed.evict_to_limit();
        }
        (Some(Box::new(std::mem::replace(self, *parsed))), false)
    }

    fn snapshot_ops(&self) -> Vec<JournalOp> {
        let mut ops = Vec::with_capacity(
            self.total_pairs + self.forgotten_unigrams.len() + self.forgotten_bigrams.len(),
        );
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
        for ((a, b), &forgotten_at) in &self.forgotten_unigrams {
            ops.push(JournalOp::ForgetUnigram {
                a: a.as_ref().into(),
                b: b.as_ref().into(),
                forgotten_at,
            });
        }
        for ((key, b), &forgotten_at) in &self.forgotten_bigrams {
            if let Some((a1, a2)) = key.split_once(BIGRAM_SEP) {
                ops.push(JournalOp::ForgetBigram {
                    a1: a1.into(),
                    a2: a2.into(),
                    b: b.as_ref().into(),
                    forgotten_at,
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
        if check_path_before_open(&path, true).is_err() {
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
                // Newer or unreadable header on disk: never overwrite!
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

        if batch.needs_full_rewrite {
            // R6: State in memory (`batch.ops`) is authoritative; add only peer
            // lines appended after our cursor so forgotten entries stay gone
            // and no counts are ever doubled.
            let mut merged = HabitStore::with_limit(batch.cursor.max_pairs);
            for op in &batch.ops {
                merged.apply_op(op, false);
            }
            if let DiskSync::Append { ops: peer_ops, .. } = sync {
                for op in &peer_ops {
                    merged.apply_op(op, false);
                }
            }
            merged.clear_epoch = epoch;
            merged.rewrite_seq = rewrite;
            if merged.write_compacted_under_lock(&path, now_secs).is_err() {
                return FlushOutcome::Retry(batch.ops, true);
            }
            return FlushOutcome::Reloaded {
                parsed: Box::new(merged),
            };
        }

        if batch.should_compact {
            // Incremental compaction: disk state + uncommitted delta ops.
            let mut merged = match sync {
                DiskSync::Reload { parsed } => *parsed,
                _ => {
                    let mut store = HabitStore::with_limit(batch.cursor.max_pairs);
                    if let Ok(file) = open_regular_read_nofollow(&path) {
                        store.file_seen = true;
                        store.load_from_file(file, now_secs);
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
                merged.apply_op(op, false);
            }
            merged.clear_epoch = merged.clear_epoch.max(epoch);
            merged.rewrite_seq = merged.rewrite_seq.max(rewrite);
            if merged.write_compacted_under_lock(&path, now_secs).is_err() {
                return FlushOutcome::Retry(batch.ops, false);
            }
            return FlushOutcome::Reloaded {
                parsed: Box::new(merged),
            };
        }

        // Append-only fast path.
        if let Some(parent) = path.parent() {
            if fs::create_dir_all(parent).is_err() {
                return FlushOutcome::Retry(batch.ops, false);
            }
        }
        let (needs_header, needs_leading_newline) = match inspect_append_boundary(&path) {
            Ok(flags) => flags,
            Err(_) => return FlushOutcome::Retry(batch.ops, false),
        };
        let mut buf = Vec::with_capacity(batch.ops.len() * 48 + 32);
        if needs_header {
            let _ = writeln!(buf, "H\t{epoch}\t{rewrite}\tv{FORMAT_MAJOR_VERSION}");
        } else if needs_leading_newline {
            buf.push(b'\n');
        }
        for op in &batch.ops {
            write_journal_op(&mut buf, op, now_secs);
        }
        let Ok(mut file) = open_owner_only_append(&path) else {
            return FlushOutcome::Retry(batch.ops, false);
        };
        let Ok(new_len) = append_or_truncate(&mut file, &buf) else {
            return FlushOutcome::Retry(batch.ops, false);
        };
        let appended_ops = batch.ops.len();
        match sync {
            DiskSync::Reload { mut parsed } => {
                // Own entries MUST survive peer compaction: replay `batch.ops`
                // onto the parsed peer snapshot outside the mutex!
                for op in &batch.ops {
                    parsed.apply_op(op, false);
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
            FlushOutcome::Reloaded { parsed } => self.merge_reloaded(parsed),
            FlushOutcome::AppliedFast {
                peer_ops,
                new_cursor,
                appended_ops,
            } => {
                for op in peer_ops {
                    self.apply_op(&op, false);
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
        // R8: Never write timestamps from an unsynced clock (before 2020).
        let record = now_secs >= MIN_VALID_UNIX_SECS;
        self.insert_unigram(prev1, next, 1, now_secs, record);
        if let Some(a1) = prev2 {
            if is_valid_bigram(a1, prev1) {
                self.insert_bigram(a1, prev1, next, 1, now_secs, record);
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
                if self.remove_bigram_entry(key, a1, &ctx.last_commit, suggestion, now_secs, true) {
                    removed = true;
                }
            }
        }

        // 2. Direct unigram match on `last_commit`.
        if self.remove_unigram_entry(&ctx.last_commit, suggestion, now_secs, true) {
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
            if self.remove_unigram_entry(&key, suggestion, now_secs, true) {
                removed = true;
            }
        }

        // 4. If `suggestion` would still be generated as a compound 2-step
        //    `best + dominant_follower(best)`, remove that dominant link too.
        let current = self.suggest(ctx, now_secs);
        if current.len() >= 2 && current[1] == suggestion {
            let best = &current[0];
            if let Some(second) = suggestion.strip_prefix(best.as_str()) {
                if !second.is_empty() && self.remove_unigram_entry(best, second, now_secs, true) {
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
        self.forgotten_unigrams.clear();
        self.forgotten_bigrams.clear();
        self.total_pairs = 0;
        self.pending_ops.clear();
        self.pending_ops.shrink_to_fit();
        self.needs_full_rewrite = false;
    }

    /// Prune expired (> 180 days) entries and enforce `max_pairs`.
    /// Never deletes entries because of a clock that ran backwards (R8).
    pub fn prune(&mut self, now_secs: u64) -> usize {
        let before = self.total_pairs;
        let to_remove: Vec<u32> = self
            .entries
            .iter()
            .enumerate()
            .filter_map(|(idx, slot)| {
                slot.as_ref()
                    .filter(|e| is_expired(e.last_used, now_secs))
                    .map(|_| idx as u32)
            })
            .collect();
        for id in to_remove {
            let heap_idx = self.entries[id as usize].as_ref().unwrap().heap_idx as usize;
            self.heap_remove_at(heap_idx);
            self.detach_entry(id);
        }
        if self.total_pairs > self.max_pairs {
            self.evict_to_limit();
        }
        self.forgotten_unigrams
            .retain(|_, &mut ts| ts >= MIN_VALID_UNIX_SECS && !is_expired(ts, now_secs));
        self.forgotten_bigrams
            .retain(|_, &mut ts| ts >= MIN_VALID_UNIX_SECS && !is_expired(ts, now_secs));
        self.trim_forget_marks();
        before.saturating_sub(self.total_pairs)
    }

    fn trim_forget_marks(&mut self) {
        let total = self.forgotten_unigrams.len() + self.forgotten_bigrams.len();
        if total <= MAX_FORGET_MARKS {
            return;
        }
        let mut all: Vec<(u64, bool, Arc<str>, Arc<str>)> = Vec::with_capacity(total);
        for ((k, b), &ts) in &self.forgotten_unigrams {
            all.push((ts, false, Arc::clone(k), Arc::clone(b)));
        }
        for ((k, b), &ts) in &self.forgotten_bigrams {
            all.push((ts, true, Arc::clone(k), Arc::clone(b)));
        }
        all.sort_by(|x, y| {
            y.0.cmp(&x.0)
                .then_with(|| x.1.cmp(&y.1))
                .then_with(|| x.2.as_bytes().cmp(y.2.as_bytes()))
                .then_with(|| x.3.as_bytes().cmp(y.3.as_bytes()))
        });
        all.truncate(MAX_FORGET_MARKS);
        self.forgotten_unigrams.clear();
        self.forgotten_bigrams.clear();
        for (ts, is_bigram, k, b) in all {
            if is_bigram {
                self.forgotten_bigrams.insert((k, b), ts);
            } else {
                self.forgotten_unigrams.insert((k, b), ts);
            }
        }
    }

    /// Shrink internal containers so resident heap stays bound to `max_pairs` (R9).
    fn shrink_containers(&mut self) {
        while matches!(self.entries.last(), Some(None)) {
            let tail = (self.entries.len() - 1) as u32;
            self.entries.pop();
            if let Some(pos) = self.free_slots.iter().position(|&id| id == tail) {
                self.free_slots.swap_remove(pos);
            }
        }
        self.entries.shrink_to_fit();
        self.free_slots.shrink_to_fit();
        self.heap.shrink_to_fit();
        self.unigrams.shrink_to_fit();
        self.bigrams.shrink_to_fit();
        self.forgotten_unigrams.shrink_to_fit();
        self.forgotten_bigrams.shrink_to_fit();
    }

    /// Approximate heap bytes owned by the store (including hashbrown bucket
    /// tables, arena/heap buffers, `Arc<str>` headers, and `pending_ops`).
    pub fn estimated_heap_bytes(&self) -> usize {
        // hashbrown allocates `(cap * 8 / 7).next_power_of_two()` buckets (min 4),
        // with `size_of::<(K, V)>()` per bucket plus 1 control byte + 16 group bytes.
        let hashbrown_buckets = |cap: usize, elem_size: usize| -> usize {
            if cap == 0 {
                0
            } else {
                let raw = (cap.saturating_mul(8) / 7).max(4).next_power_of_two();
                raw * (elem_size + 1) + 16
            }
        };
        let arc_str_bytes = |len: usize| -> usize {
            // 2 * usize strong/weak refcounts + UTF-8 bytes.
            2 * std::mem::size_of::<usize>() + len
        };
        let map_bytes = |map: &HashMap<Arc<str>, Vec<u32>>| -> usize {
            let table =
                hashbrown_buckets(map.capacity(), std::mem::size_of::<(Arc<str>, Vec<u32>)>());
            let entries: usize = map
                .iter()
                .map(|(k, v)| arc_str_bytes(k.len()) + v.capacity() * std::mem::size_of::<u32>())
                .sum();
            table + entries
        };
        let forget_map_bytes = |map: &HashMap<(Arc<str>, Arc<str>), u64>| -> usize {
            let table = hashbrown_buckets(
                map.capacity(),
                std::mem::size_of::<((Arc<str>, Arc<str>), u64)>(),
            );
            let entries: usize = map
                .keys()
                .map(|(k, v)| arc_str_bytes(k.len()) + arc_str_bytes(v.len()))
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
                    JournalOp::AddUnigram { a, b, .. } | JournalOp::ForgetUnigram { a, b, .. } => {
                        a.len() + b.len()
                    }
                    JournalOp::AddBigram { a1, a2, b, .. }
                    | JournalOp::ForgetBigram { a1, a2, b, .. } => a1.len() + a2.len() + b.len(),
                })
                .sum::<usize>();
        map_bytes(&self.unigrams)
            + map_bytes(&self.bigrams)
            + forget_map_bytes(&self.forgotten_unigrams)
            + forget_map_bytes(&self.forgotten_bigrams)
            + arena_bytes
            + pending_bytes
    }

    // ── Persistence ───────────────────────────────────────────────────────────

    /// Initial load from disk (call off the key path, once per runtime).
    pub fn load_from_disk(&mut self, root: &Path, now_secs: u64) {
        self.loaded = false;
        self.sync_from_disk(root, now_secs);
    }

    /// Check disk for external clear, compaction, or peer appends. Non-blocking:
    /// if the lock is busy, skips quietly without waiting.
    pub fn sync_from_disk(&mut self, root: &Path, now_secs: u64) {
        let sync = Self::read_disk_sync(root, self.cursor(), now_secs);
        let _ = self.apply_disk_sync(sync, now_secs);
    }

    /// Flush buffered journal ops to disk via the same path used by the
    /// background worker. Non-blocking on the file lock.
    pub fn flush_to_disk(&mut self, root: &Path, now_secs: u64) {
        if let Some(batch) = self.take_flush_batch() {
            let outcome = Self::execute_flush_batch(root, batch, now_secs);
            let _ = self.apply_flush_outcome(outcome, now_secs);
        } else {
            self.sync_from_disk(root, now_secs);
        }
    }

    /// Clear all habits on disk (used by the App or an explicit clear call).
    /// Bumps the clear epoch so running IME processes notice on their next
    /// focus/sync and never write pre-clear entries back. Replaces the file
    /// even when its header is newer or unreadable (Small 3), while refusing
    /// non-regular / symlink / other-owner paths.
    pub fn clear_on_disk(root: &Path) -> Result<(), String> {
        fs::create_dir_all(root).map_err(|e| format!("clear input habits: {e}"))?;
        let path = root.join(HABITS_FILE);
        check_path_before_open(&path, true).map_err(|e| format!("clear input habits: {e}"))?;
        let lock = open_lock_file(root).map_err(|e| format!("clear input habits: {e}"))?;
        acquire_lock_with_timeout(&lock, CLEAR_LOCK_TIMEOUT)
            .map_err(|e| format!("clear input habits: {e}"))?;
        check_path_before_open(&path, true).map_err(|e| format!("clear input habits: {e}"))?;
        let current_epoch = open_regular_read_nofollow(&path)
            .ok()
            .and_then(|mut file| inspect_header(&mut file).ok())
            .and_then(|(hdr, _)| hdr.clear_epoch())
            .unwrap_or(0);
        let next_epoch = current_epoch.saturating_add(1).max(unix_now_millis());
        let content = format!("H\t{next_epoch}\t0\tv{FORMAT_MAJOR_VERSION}\n");
        write_owner_only_atomic(&path, content.as_bytes())
            .map_err(|e| format!("clear input habits: {e}"))?;
        Ok(())
    }

    /// Read the number of live (non-expired) learned pairs from disk.
    /// Non-blocking on FIFOs; reads at most the last 4 MB of an owned regular file.
    pub fn count_on_disk(root: &Path, now_secs: u64) -> usize {
        let path = root.join(HABITS_FILE);
        let Ok(file) = open_regular_read_nofollow(&path) else {
            return 0;
        };
        let mut store = Self::new();
        store.load_from_file(file, now_secs);
        store.pair_count()
    }

    /// Export all live pairs and forget marks currently held in this store.
    pub fn to_snapshot(&self, now_secs: u64) -> HabitSnapshot {
        let mut unigrams = Vec::new();
        let mut bigrams = Vec::new();
        for slot in &self.entries {
            let Some(entry) = slot else { continue };
            if entry.last_used < MIN_VALID_UNIX_SECS || is_expired(entry.last_used, now_secs) {
                continue;
            }
            if entry.is_bigram {
                if let Some((a1, a2)) = entry.key.split_once(BIGRAM_SEP) {
                    bigrams.push(HabitBigram {
                        a1: a1.to_owned(),
                        a2: a2.to_owned(),
                        b: entry.text.to_string(),
                        count: entry.count,
                        last_used: entry.last_used,
                    });
                }
            } else {
                unigrams.push(HabitUnigram {
                    a: entry.key.to_string(),
                    b: entry.text.to_string(),
                    count: entry.count,
                    last_used: entry.last_used,
                });
            }
        }
        let mut forget_unigrams: Vec<HabitForgetUnigram> = self
            .forgotten_unigrams
            .iter()
            .filter(|(_, &ts)| ts >= MIN_VALID_UNIX_SECS && !is_expired(ts, now_secs))
            .map(|((a, b), &forgotten_at)| HabitForgetUnigram {
                a: a.to_string(),
                b: b.to_string(),
                forgotten_at,
            })
            .collect();
        let mut forget_bigrams: Vec<HabitForgetBigram> = self
            .forgotten_bigrams
            .iter()
            .filter(|(_, &ts)| ts >= MIN_VALID_UNIX_SECS && !is_expired(ts, now_secs))
            .filter_map(|((key, b), &forgotten_at)| {
                let (a1, a2) = key.split_once(BIGRAM_SEP)?;
                Some(HabitForgetBigram {
                    a1: a1.to_owned(),
                    a2: a2.to_owned(),
                    b: b.to_string(),
                    forgotten_at,
                })
            })
            .collect();
        unigrams.sort_by(|x, y| {
            x.a.as_bytes()
                .cmp(y.a.as_bytes())
                .then_with(|| x.b.as_bytes().cmp(y.b.as_bytes()))
        });
        bigrams.sort_by(|x, y| {
            x.a1.as_bytes()
                .cmp(y.a1.as_bytes())
                .then_with(|| x.a2.as_bytes().cmp(y.a2.as_bytes()))
                .then_with(|| x.b.as_bytes().cmp(y.b.as_bytes()))
        });
        forget_unigrams.sort_by(|x, y| {
            x.a.as_bytes()
                .cmp(y.a.as_bytes())
                .then_with(|| x.b.as_bytes().cmp(y.b.as_bytes()))
        });
        forget_bigrams.sort_by(|x, y| {
            x.a1.as_bytes()
                .cmp(y.a1.as_bytes())
                .then_with(|| x.a2.as_bytes().cmp(y.a2.as_bytes()))
                .then_with(|| x.b.as_bytes().cmp(y.b.as_bytes()))
        });
        HabitSnapshot {
            clear_epoch: self.clear_epoch,
            unigrams,
            bigrams,
            forget_unigrams,
            forget_bigrams,
        }
    }

    /// Read all live pairs and forget marks from disk under the habits lock
    /// (for App-side cloud sync, never called on the key path).
    pub fn read_all_on_disk(root: &Path, now_secs: u64) -> Result<HabitSnapshot, String> {
        let path = root.join(HABITS_FILE);
        match check_path_before_open(&path, false) {
            Ok(()) => {}
            Err(err) if err.kind() == ErrorKind::NotFound => {
                return Ok(HabitSnapshot::default());
            }
            Err(err) => return Err(format!("read input habits: {err}")),
        }
        let lock = open_lock_file(root).map_err(|e| format!("read input habits: {e}"))?;
        acquire_lock_with_timeout(&lock, CLEAR_LOCK_TIMEOUT)
            .map_err(|e| format!("read input habits: {e}"))?;
        let file = match open_regular_read_nofollow(&path) {
            Ok(file) => file,
            Err(err) if err.kind() == ErrorKind::NotFound => {
                return Ok(HabitSnapshot::default());
            }
            Err(err) => return Err(format!("read input habits: {err}")),
        };
        let mut store = Self::with_limit(usize::MAX / 2);
        store.load_from_file(file, now_secs);
        Ok(store.to_snapshot(now_secs))
    }

    /// Merge an incoming cloud snapshot into the habits file in one atomic step
    /// under the existing file lock. Returns the FULL merged snapshot (even when
    /// the on-disk file is capped, e.g. 4,000 pairs on iOS) so the App always
    /// uploads from `cloud ∪ local`.
    pub fn merge_on_disk(
        root: &Path,
        incoming: &HabitSnapshot,
        now_secs: u64,
        clear_before_secs: Option<u64>,
    ) -> Result<HabitSnapshot, String> {
        Self::merge_on_disk_with_limit(
            root,
            incoming,
            now_secs,
            clear_before_secs,
            DEFAULT_MAX_PAIRS,
        )
    }

    /// Same as [`Self::merge_on_disk`] with an explicit on-disk file cap
    /// (for deterministic iOS-cap testing on desktop hosts).
    pub fn merge_on_disk_with_limit(
        root: &Path,
        incoming: &HabitSnapshot,
        now_secs: u64,
        clear_before_secs: Option<u64>,
        file_max_pairs: usize,
    ) -> Result<HabitSnapshot, String> {
        fs::create_dir_all(root).map_err(|e| format!("merge input habits: {e}"))?;
        let path = root.join(HABITS_FILE);
        check_path_before_open(&path, true).map_err(|e| format!("merge input habits: {e}"))?;
        let lock = open_lock_file(root).map_err(|e| format!("merge input habits: {e}"))?;
        acquire_lock_with_timeout(&lock, CLEAR_LOCK_TIMEOUT)
            .map_err(|e| format!("merge input habits: {e}"))?;
        check_path_before_open(&path, true).map_err(|e| format!("merge input habits: {e}"))?;

        let mut disk_store = Self::with_limit(usize::MAX / 2);
        let mut existed = false;
        match open_regular_read_nofollow(&path) {
            Ok(file) => {
                existed = true;
                disk_store.load_from_file(file, now_secs);
            }
            Err(err) if err.kind() == ErrorKind::NotFound => {}
            Err(err) => return Err(format!("merge input habits: {err}")),
        }
        if disk_store.read_only_disk {
            return Err("habits file has an unsupported newer format version".into());
        }

        let local_snapshot = disk_store.to_snapshot(now_secs);
        let mut merged =
            merge_habit_snapshots(&local_snapshot, incoming, now_secs, clear_before_secs);

        // Select up to `file_max_pairs` highest-ranked entries for the on-disk file
        // (keeping the full `merged` snapshot in memory for the App's cloud upload).
        let cap = file_max_pairs.max(1);
        let mut out_store = Self::with_limit(cap);
        out_store.clear_epoch = if clear_before_secs.is_some() {
            disk_store
                .clear_epoch
                .saturating_add(1)
                .max(unix_now_millis())
        } else {
            disk_store.clear_epoch
        };
        out_store.rewrite_seq = disk_store.rewrite_seq;

        let (kept_u, kept_b) = merged.select_top_live(cap, now_secs);
        for u in &kept_u {
            out_store.insert_unigram(&u.a, &u.b, u.count, u.last_used, false);
        }
        for b in &kept_b {
            out_store.insert_bigram(&b.a1, &b.a2, &b.b, b.count, b.last_used, false);
        }

        for f in &merged.forget_unigrams {
            out_store.record_forget_unigram(&f.a, &f.b, f.forgotten_at);
        }
        for f in &merged.forget_bigrams {
            out_store.record_forget_bigram(&f.a1, &f.a2, &f.b, f.forgotten_at);
        }

        let unchanged = !existed
            && merged.live_count() == 0
            && merged.forget_count() == 0
            && clear_before_secs.is_none();
        if !unchanged {
            out_store
                .write_compacted_under_lock(&path, now_secs)
                .map_err(|e| format!("merge input habits: {e}"))?;
        }
        merged.clear_epoch = out_store.clear_epoch;
        Ok(merged)
    }

    /// Remove habits with timestamp <= `cleared_at_secs` while keeping newer
    /// entries, bumping `clear_epoch` so running IME processes drop pre-clear state.
    pub fn clear_before_on_disk(
        root: &Path,
        cleared_at_secs: u64,
        now_secs: u64,
    ) -> Result<HabitSnapshot, String> {
        Self::merge_on_disk(
            root,
            &HabitSnapshot::default(),
            now_secs,
            Some(cleared_at_secs),
        )
    }

    // ── Internal helpers ──────────────────────────────────────────────────────

    /// Stream at most the last 4 MB of `file` line by line (R9), preserving
    /// header inspection from byte 0 (R7) and evicting incrementally so heap
    /// stays bound to `max_pairs`.
    fn load_from_file(&mut self, mut file: File, now_secs: u64) {
        self.clear_in_memory();
        self.read_only_disk = false;
        self.clear_epoch = 0;
        self.rewrite_seq = 0;
        self.journal_ops = 0;
        let file_len = file.metadata().map_or(0, |m| m.len());
        let (header, header_end) = match inspect_header(&mut file) {
            Ok(v) => v,
            Err(_) => {
                self.read_offset = file_len;
                self.loaded = true;
                return;
            }
        };
        match header {
            HeaderCheck::Empty => {
                self.read_offset = file_len;
                self.loaded = true;
                return;
            }
            HeaderCheck::Writable(hdr) => {
                self.clear_epoch = hdr.clear_epoch;
                self.rewrite_seq = hdr.rewrite_seq;
            }
            HeaderCheck::ReadOnly(opt_hdr) => {
                self.read_only_disk = true;
                if let Some(hdr) = opt_hdr {
                    self.clear_epoch = hdr.clear_epoch;
                    self.rewrite_seq = hdr.rewrite_seq;
                }
            }
        }

        let max_tail = if self.max_pairs > DEFAULT_MAX_PAIRS {
            MAX_FULL_READ_BYTES
        } else {
            MAX_READ_TAIL_BYTES
        };
        let tail_start = file_len.saturating_sub(max_tail).max(header_end);
        let seek_pos = if tail_start > header_end {
            tail_start
        } else {
            header_end
        };
        if file.seek(SeekFrom::Start(seek_pos)).is_err() {
            self.read_offset = file_len;
            self.loaded = true;
            return;
        }
        let mut reader = BufReader::with_capacity(READ_BUF_BYTES, file);
        let mut buf = Vec::with_capacity(256);
        if tail_start > header_end {
            // Landed mid-line inside the 4 MB tail: discard the partial line.
            if !matches!(
                read_bounded_line(&mut reader, &mut buf),
                Ok(LineRead::Complete | LineRead::TooLong)
            ) {
                self.read_offset = file_len;
                self.loaded = true;
                return;
            }
        }

        let evict_threshold = self.max_pairs.saturating_add(256);
        for_each_complete_line(&mut reader, &mut buf, |line| {
            match parse_journal_line(line, now_secs) {
                Some(LineEvent::Header(hdr)) => {
                    if hdr.major_version > FORMAT_MAJOR_VERSION {
                        self.read_only_disk = true;
                    }
                    if hdr.clear_epoch > self.clear_epoch {
                        self.clear_in_memory();
                        self.clear_epoch = hdr.clear_epoch;
                        self.rewrite_seq = hdr.rewrite_seq;
                    }
                }
                Some(LineEvent::Op(op)) => {
                    self.apply_borrowed_op(op);
                    self.journal_ops += 1;
                    if self.total_pairs > evict_threshold {
                        self.evict_to_limit();
                    }
                }
                None => {}
            }
        });
        self.prune(now_secs);
        self.shrink_containers();
        self.read_offset = file_len;
        self.loaded = true;
    }

    fn apply_borrowed_op(&mut self, op: BorrowedOp<'_>) {
        match op {
            BorrowedOp::AddU(a, b, d, ts) => self.insert_unigram(a, b, d, ts, false),
            BorrowedOp::AddB(a1, a2, b, d, ts) => self.insert_bigram(a1, a2, b, d, ts, false),
            BorrowedOp::ForgetU(a, b, ts) => {
                self.apply_forget_unigram(a, b, ts);
            }
            BorrowedOp::ForgetB(a1, a2, b, ts) => {
                self.apply_forget_bigram(a1, a2, b, ts);
            }
        }
    }

    fn write_compacted_under_lock(&mut self, path: &Path, now_secs: u64) -> std::io::Result<()> {
        check_path_before_open(path, true)?;
        self.prune(now_secs);
        let next_rewrite = self.rewrite_seq.wrapping_add(1);
        let mut buf = Vec::with_capacity(
            (self.total_pairs + self.forgotten_unigrams.len() + self.forgotten_bigrams.len()) * 40
                + 32,
        );
        let _ = writeln!(
            buf,
            "H\t{}\t{}\tv{FORMAT_MAJOR_VERSION}",
            self.clear_epoch, next_rewrite
        );
        for slot in &self.entries {
            let Some(entry) = slot else { continue };
            // R8: Never write timestamps from an unsynced clock (before 2020).
            if entry.last_used < MIN_VALID_UNIX_SECS {
                continue;
            }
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
        // Persist timed forget marks after live entries. Older versions (alpha.4/alpha.5)
        // parse the first 2/3 fields and ignore the trailing timestamp; because live
        // entries and forget marks are disjoint, older versions lose zero live words.
        let mut fu_lines: Vec<(&str, &str, u64)> = self
            .forgotten_unigrams
            .iter()
            .filter(|(_, &ts)| ts >= MIN_VALID_UNIX_SECS)
            .map(|((a, b), &ts)| (a.as_ref(), b.as_ref(), ts))
            .collect();
        fu_lines.sort_unstable();
        for (a, b, ts) in fu_lines {
            let _ = writeln!(buf, "FU\t{a}\t{b}\t{ts}");
        }
        let mut fb_lines: Vec<(&str, &str, &str, u64)> = self
            .forgotten_bigrams
            .iter()
            .filter(|(_, &ts)| ts >= MIN_VALID_UNIX_SECS)
            .filter_map(|((key, b), &ts)| {
                let (a1, a2) = key.split_once(BIGRAM_SEP)?;
                Some((a1, a2, b.as_ref(), ts))
            })
            .collect();
        fb_lines.sort_unstable();
        for (a1, a2, b, ts) in fb_lines {
            let _ = writeln!(buf, "FB\t{a1}\t{a2}\t{b}\t{ts}");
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

    fn apply_op(&mut self, op: &JournalOp, record_pending: bool) {
        match op {
            JournalOp::AddUnigram {
                a,
                b,
                delta,
                last_used,
            } => self.insert_unigram(a, b, *delta, *last_used, record_pending),
            JournalOp::AddBigram {
                a1,
                a2,
                b,
                delta,
                last_used,
            } => self.insert_bigram(a1, a2, b, *delta, *last_used, record_pending),
            JournalOp::ForgetUnigram { a, b, forgotten_at } => {
                if record_pending {
                    self.remove_unigram_entry(a, b, *forgotten_at, true);
                } else {
                    self.apply_forget_unigram(a, b, *forgotten_at);
                }
            }
            JournalOp::ForgetBigram {
                a1,
                a2,
                b,
                forgotten_at,
            } => {
                if record_pending {
                    let mut buf = [0u8; BIGRAM_STACK_BUF];
                    if let Some(key) = encode_bigram(a1, a2, &mut buf) {
                        self.remove_bigram_entry(key, a1, a2, b, *forgotten_at, true);
                    }
                } else {
                    self.apply_forget_bigram(a1, a2, b, *forgotten_at);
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

    fn upsert_entry(
        &mut self,
        is_bigram: bool,
        key_ref: &str,
        make_key: impl FnOnce() -> Arc<str>,
        b: &str,
        delta: u32,
        last_used: u64,
    ) {
        let map = if is_bigram { &self.bigrams } else { &self.unigrams };
        let existing_id = map.get(key_ref).and_then(|list| {
            list.iter()
                .copied()
                .find(|&id| self.entries[id as usize].as_ref().is_some_and(|e| e.text.as_ref() == b))
        });
        if let Some(id) = existing_id {
            let entry = self.entries[id as usize].as_mut().unwrap();
            entry.count = entry.count.saturating_add(delta);
            if last_used >= MIN_VALID_UNIX_SECS {
                if entry.last_used > last_used.saturating_add(CLOCK_SKEW_GRACE_SECS) {
                    entry.last_used = last_used;
                } else {
                    entry.last_used = entry.last_used.max(last_used);
                }
            }
            self.heap_update(id);
            return;
        }
        let key = map
            .get_key_value(key_ref)
            .map(|(k, _)| Arc::clone(k))
            .unwrap_or_else(make_key);
        let id = self.alloc_entry(PairEntry {
            is_bigram,
            key: Arc::clone(&key),
            text: Arc::from(b),
            count: delta,
            last_used,
            heap_idx: 0,
        });
        self.heap_push(id);
        let map = if is_bigram { &mut self.bigrams } else { &mut self.unigrams };
        if let Some(list) = map.get_mut(key_ref) {
            list.push(id);
        } else {
            map.insert(key, vec![id]);
        }
        self.total_pairs += 1;
    }

    fn clear_forget_unigram(&mut self, a: &str, b: &str) -> Option<u64> {
        let key = (Arc::from(a), Arc::from(b));
        self.forgotten_unigrams.remove(&key)
    }

    fn clear_forget_bigram(&mut self, key_ref: &str, b: &str) -> Option<u64> {
        let key = (Arc::from(key_ref), Arc::from(b));
        self.forgotten_bigrams.remove(&key)
    }

    fn record_forget_unigram(&mut self, a: &str, b: &str, forgotten_at: u64) {
        if forgotten_at < MIN_VALID_UNIX_SECS || !is_valid_key(a) || !is_valid_value(b) {
            return;
        }
        let key = (Arc::from(a), Arc::from(b));
        self.forgotten_unigrams
            .entry(key)
            .and_modify(|ts| *ts = (*ts).max(forgotten_at))
            .or_insert(forgotten_at);
        if self.forgotten_unigrams.len() + self.forgotten_bigrams.len() > MAX_FORGET_MARKS + 256 {
            self.trim_forget_marks();
        }
    }

    fn record_forget_bigram(&mut self, a1: &str, a2: &str, b: &str, forgotten_at: u64) {
        if forgotten_at < MIN_VALID_UNIX_SECS || !is_valid_bigram(a1, a2) || !is_valid_value(b) {
            return;
        }
        let key = (encode_bigram_owned(a1, a2), Arc::from(b));
        self.forgotten_bigrams
            .entry(key)
            .and_modify(|ts| *ts = (*ts).max(forgotten_at))
            .or_insert(forgotten_at);
        if self.forgotten_unigrams.len() + self.forgotten_bigrams.len() > MAX_FORGET_MARKS + 256 {
            self.trim_forget_marks();
        }
    }

    fn insert_unigram(&mut self, a: &str, b: &str, delta: u32, last_used: u64, record: bool) {
        let mut effective_ts = last_used;
        if let Some(f_ts) = self.clear_forget_unigram(a, b) {
            if record && effective_ts >= MIN_VALID_UNIX_SECS && f_ts >= effective_ts {
                effective_ts = f_ts.saturating_add(1);
            }
        }
        self.upsert_entry(false, a, || Arc::from(a), b, delta, effective_ts);
        if record {
            self.push_pending_op(JournalOp::AddUnigram {
                a: a.into(),
                b: b.into(),
                delta,
                last_used: effective_ts,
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
        let mut effective_ts = last_used;
        if let Some(f_ts) = self.clear_forget_bigram(key_ref, b) {
            if record && effective_ts >= MIN_VALID_UNIX_SECS && f_ts >= effective_ts {
                effective_ts = f_ts.saturating_add(1);
            }
        }
        self.upsert_entry(
            true,
            key_ref,
            || encode_bigram_owned(a1, a2),
            b,
            delta,
            effective_ts,
        );
        if record {
            self.push_pending_op(JournalOp::AddBigram {
                a1: a1.into(),
                a2: a2.into(),
                b: b.into(),
                delta,
                last_used: effective_ts,
            });
        }
    }

    fn remove_entry(&mut self, is_bigram: bool, key: &str, b: &str) -> Option<u64> {
        let map = if is_bigram { &self.bigrams } else { &self.unigrams };
        let id = map.get(key).and_then(|list| {
            list.iter()
                .copied()
                .find(|&id| self.entries[id as usize].as_ref().is_some_and(|e| e.text.as_ref() == b))
        })?;
        let entry = self.entries[id as usize].as_ref().unwrap();
        let last_used = entry.last_used;
        let heap_idx = entry.heap_idx as usize;
        self.heap_remove_at(heap_idx);
        self.detach_entry(id);
        Some(last_used)
    }

    fn apply_forget_unigram(&mut self, a: &str, b: &str, forgotten_at: u64) {
        let _ = self.remove_entry(false, a, b);
        self.record_forget_unigram(a, b, forgotten_at);
    }

    fn apply_forget_bigram(&mut self, a1: &str, a2: &str, b: &str, forgotten_at: u64) {
        let mut buf = [0u8; BIGRAM_STACK_BUF];
        if let Some(key) = encode_bigram(a1, a2, &mut buf) {
            let _ = self.remove_entry(true, key, b);
        }
        self.record_forget_bigram(a1, a2, b, forgotten_at);
    }

    fn remove_unigram_entry(&mut self, a: &str, b: &str, forgotten_at: u64, record: bool) -> bool {
        let Some(prev_last_used) = self.remove_entry(false, a, b) else {
            return false;
        };
        let effective_ts = forgotten_at.max(prev_last_used);
        self.record_forget_unigram(a, b, effective_ts);
        if record {
            self.push_pending_op(JournalOp::ForgetUnigram {
                a: a.into(),
                b: b.into(),
                forgotten_at: effective_ts,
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
        forgotten_at: u64,
        record: bool,
    ) -> bool {
        let Some(prev_last_used) = self.remove_entry(true, key, b) else {
            return false;
        };
        let effective_ts = forgotten_at.max(prev_last_used);
        self.record_forget_bigram(a1, a2, b, effective_ts);
        if record {
            self.push_pending_op(JournalOp::ForgetBigram {
                a1: a1.into(),
                a2: a2.into(),
                b: b.into(),
                forgotten_at: effective_ts,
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
            if splits_ascii_word(hist, byte_idx) {
                continue;
            }
            if let Some(ids) = self.unigrams.get(&hist[byte_idx..]) {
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
            if len_minus_1 + 1 < min_suffix_chars || splits_ascii_word(hist, idx) {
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

fn splits_ascii_word(hist: &str, byte_idx: usize) -> bool {
    byte_idx > 0
        && hist[byte_idx..]
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_alphanumeric())
        && hist[..byte_idx]
            .chars()
            .next_back()
            .is_some_and(|c| c.is_ascii_alphanumeric())
}

fn is_expired(last_used: u64, now_secs: u64) -> bool {
    now_secs >= MIN_VALID_UNIX_SECS
        && last_used >= MIN_VALID_UNIX_SECS
        && now_secs.saturating_sub(last_used) > RETENTION_SECS
}

enum BorrowedOp<'a> {
    AddU(&'a str, &'a str, u32, u64),
    AddB(&'a str, &'a str, &'a str, u32, u64),
    ForgetU(&'a str, &'a str, u64),
    ForgetB(&'a str, &'a str, &'a str, u64),
}

impl BorrowedOp<'_> {
    fn into_owned(self) -> JournalOp {
        match self {
            Self::AddU(a, b, delta, last_used) => JournalOp::AddUnigram {
                a: a.into(),
                b: b.into(),
                delta,
                last_used,
            },
            Self::AddB(a1, a2, b, delta, last_used) => JournalOp::AddBigram {
                a1: a1.into(),
                a2: a2.into(),
                b: b.into(),
                delta,
                last_used,
            },
            Self::ForgetU(a, b, forgotten_at) => JournalOp::ForgetUnigram {
                a: a.into(),
                b: b.into(),
                forgotten_at,
            },
            Self::ForgetB(a1, a2, b, forgotten_at) => JournalOp::ForgetBigram {
                a1: a1.into(),
                a2: a2.into(),
                b: b.into(),
                forgotten_at,
            },
        }
    }
}

enum LineRead {
    Complete,
    TooLong,
    Truncated,
    Eof,
}

/// Read one `\n`-terminated line into `buf` (stripping trailing `\n`/`\r`),
/// never growing `buf` past `MAX_LINE_BYTES`.
fn read_bounded_line<R: BufRead>(reader: &mut R, buf: &mut Vec<u8>) -> std::io::Result<LineRead> {
    buf.clear();
    let mut read_any = false;
    let mut overflow = false;
    loop {
        let available = reader.fill_buf()?;
        if available.is_empty() {
            return Ok(if !read_any {
                LineRead::Eof
            } else if overflow {
                LineRead::TooLong
            } else {
                LineRead::Truncated
            });
        }
        read_any = true;
        if let Some(nl) = available.iter().position(|&b| b == b'\n') {
            if !overflow && buf.len() + nl <= MAX_LINE_BYTES {
                buf.extend_from_slice(&available[..nl]);
            } else {
                overflow = true;
            }
            reader.consume(nl + 1);
            if overflow {
                buf.clear();
                return Ok(LineRead::TooLong);
            }
            if buf.last() == Some(&b'\r') {
                buf.pop();
            }
            return Ok(LineRead::Complete);
        }
        let len = available.len();
        if !overflow && buf.len() + len <= MAX_LINE_BYTES {
            buf.extend_from_slice(available);
        } else {
            overflow = true;
            buf.clear();
        }
        reader.consume(len);
    }
}

fn for_each_complete_line<R: BufRead>(
    reader: &mut R,
    buf: &mut Vec<u8>,
    mut f: impl FnMut(&str),
) {
    loop {
        match read_bounded_line(reader, buf) {
            Ok(LineRead::Complete) => {
                if let Ok(line) = std::str::from_utf8(buf) {
                    f(line);
                }
            }
            Ok(LineRead::TooLong) => continue,
            Ok(LineRead::Truncated | LineRead::Eof) | Err(_) => break,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum HeaderCheck {
    Empty,
    Writable(ParsedHeader),
    ReadOnly(Option<ParsedHeader>),
}

impl HeaderCheck {
    fn clear_epoch(self) -> Option<u64> {
        match self {
            HeaderCheck::Writable(h) | HeaderCheck::ReadOnly(Some(h)) => Some(h.clear_epoch),
            HeaderCheck::Empty | HeaderCheck::ReadOnly(None) => None,
        }
    }
}

fn inspect_header(file: &mut File) -> std::io::Result<(HeaderCheck, u64)> {
    file.seek(SeekFrom::Start(0))?;
    let mut reader = BufReader::with_capacity(MAX_LINE_BYTES.min(4096), file);
    let mut buf = Vec::with_capacity(128);
    let status = read_bounded_line(&mut reader, &mut buf)?;
    let pos = reader.stream_position().unwrap_or(0);
    let check = match status {
        LineRead::Eof => HeaderCheck::Empty,
        LineRead::TooLong | LineRead::Truncated => HeaderCheck::ReadOnly(None),
        LineRead::Complete => match std::str::from_utf8(&buf).ok().and_then(parse_header_str) {
            Some(hdr) if hdr.major_version <= FORMAT_MAJOR_VERSION => HeaderCheck::Writable(hdr),
            Some(hdr) => HeaderCheck::ReadOnly(Some(hdr)),
            None => HeaderCheck::ReadOnly(None),
        },
    };
    Ok((check, pos))
}

enum LineEvent<'a> {
    Header(ParsedHeader),
    Op(BorrowedOp<'a>),
}

fn parse_journal_line(line: &str, now_secs: u64) -> Option<LineEvent<'_>> {
    let mut parts = line.split('\t');
    match parts.next()? {
        "H" => parse_header_str(line).map(LineEvent::Header),
        "U" => {
            let (a, b, d, ts) = (parts.next()?, parts.next()?, parts.next()?, parts.next()?);
            let (delta, ts) = (d.parse::<u32>().ok()?, ts.parse::<u64>().ok()?);
            (delta > 0
                && is_valid_key(a)
                && is_valid_value(b)
                && !has_four_digits_over_parts(&[a, b])
                && !is_expired(ts, now_secs))
            .then_some(LineEvent::Op(BorrowedOp::AddU(a, b, delta, ts)))
        }
        "B" => {
            let (a1, a2, b, d, ts) = (
                parts.next()?,
                parts.next()?,
                parts.next()?,
                parts.next()?,
                parts.next()?,
            );
            let (delta, ts) = (d.parse::<u32>().ok()?, ts.parse::<u64>().ok()?);
            (delta > 0
                && is_valid_bigram(a1, a2)
                && is_valid_value(b)
                && !has_four_digits_over_parts(&[a1, a2, b])
                && !is_expired(ts, now_secs))
            .then_some(LineEvent::Op(BorrowedOp::AddB(a1, a2, b, delta, ts)))
        }
        "FU" => {
            let (a, b) = (parts.next()?, parts.next()?);
            let ts = parts
                .next()
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(0);
            Some(LineEvent::Op(BorrowedOp::ForgetU(a, b, ts)))
        }
        "FB" => {
            let (a1, a2, b) = (parts.next()?, parts.next()?, parts.next()?);
            let ts = parts
                .next()
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(0);
            Some(LineEvent::Op(BorrowedOp::ForgetB(a1, a2, b, ts)))
        }
        _ => None,
    }
}

fn inspect_disk_under_lock(root: &Path, cursor: SyncCursor, now_secs: u64) -> DiskSync {
    let path = root.join(HABITS_FILE);
    match check_path_before_open(&path, false) {
        Ok(()) => {}
        Err(err) if err.kind() == ErrorKind::NotFound => {
            return if cursor.file_seen {
                DiskSync::DeletedExternally
            } else {
                DiskSync::NoChange
            };
        }
        Err(_) => return DiskSync::NoChange,
    }
    let Ok(mut file) = open_regular_read_nofollow(&path) else {
        return DiskSync::NoChange;
    };
    let file_len = file.metadata().map_or(0, |m| m.len());
    let Ok((header_check, _)) = inspect_header(&mut file) else {
        return DiskSync::NoChange;
    };

    let parse_store = |file: File| -> Box<HabitStore> {
        let mut parsed = HabitStore::with_limit(cursor.max_pairs);
        parsed.file_seen = true;
        parsed.load_from_file(file, now_secs);
        Box::new(parsed)
    };

    if !cursor.loaded {
        return DiskSync::Reload { parsed: parse_store(file) };
    }

    match header_check {
        HeaderCheck::Empty => {
            if file_len < cursor.read_offset {
                DiskSync::Reload { parsed: parse_store(file) }
            } else {
                DiskSync::NoChange
            }
        }
        HeaderCheck::ReadOnly(opt_hdr) => {
            if opt_hdr.is_some_and(|h| h.clear_epoch > cursor.clear_epoch) {
                DiskSync::Cleared { parsed: parse_store(file) }
            } else if !cursor.read_only_disk
                || opt_hdr.is_some_and(|h| h.rewrite_seq != cursor.rewrite_seq)
                || file_len != cursor.read_offset
            {
                DiskSync::Reload { parsed: parse_store(file) }
            } else {
                DiskSync::NoChange
            }
        }
        HeaderCheck::Writable(header) => {
            if header.clear_epoch > cursor.clear_epoch {
                DiskSync::Cleared { parsed: parse_store(file) }
            } else if cursor.read_only_disk
                || header.rewrite_seq != cursor.rewrite_seq
                || file_len < cursor.read_offset
                || file_len.saturating_sub(cursor.read_offset) > MAX_READ_TAIL_BYTES
            {
                DiskSync::Reload { parsed: parse_store(file) }
            } else if file_len > cursor.read_offset
                && file.seek(SeekFrom::Start(cursor.read_offset)).is_ok()
            {
                let mut reader = BufReader::with_capacity(READ_BUF_BYTES, file);
                let mut buf = Vec::with_capacity(256);
                let mut ops = Vec::new();
                for_each_complete_line(&mut reader, &mut buf, |line| {
                    if let Some(LineEvent::Op(op)) = parse_journal_line(line, now_secs) {
                        ops.push(op.into_owned());
                    }
                });
                DiskSync::Append {
                    ops,
                    new_offset: file_len,
                }
            } else {
                DiskSync::NoChange
            }
        }
    }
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
    let stripped = token.strip_prefix(['v', 'V']).unwrap_or(token);
    let digits = stripped.bytes().take_while(u8::is_ascii_digit).count();
    (digits > 0)
        .then(|| stripped[..digits].parse::<u32>().ok())
        .flatten()
}

fn parse_header_str(line: &str) -> Option<ParsedHeader> {
    let mut parts = line.split('\t');
    if parts.next()? != "H" {
        return None;
    }
    let clear_epoch = parts.next()?.parse::<u64>().ok()?;
    let rewrite_seq = parts.next()?.parse::<u64>().ok()?;
    let major_version = match parts.next() {
        None | Some("") => FORMAT_MAJOR_VERSION,
        Some(token) => parse_major_version(token)?,
    };
    // Any additional trailing columns are ignored (M9).
    Some(ParsedHeader {
        clear_epoch,
        rewrite_seq,
        major_version,
    })
}

fn write_journal_op(buf: &mut Vec<u8>, op: &JournalOp, now_secs: u64) {
    match op {
        JournalOp::AddUnigram {
            a,
            b,
            delta,
            last_used,
        } if *last_used >= MIN_VALID_UNIX_SECS => {
            let ts = clamp_future_habit_ts(*last_used, now_secs);
            let _ = writeln!(buf, "U\t{a}\t{b}\t{delta}\t{ts}");
        }
        JournalOp::AddBigram {
            a1,
            a2,
            b,
            delta,
            last_used,
        } if *last_used >= MIN_VALID_UNIX_SECS => {
            let ts = clamp_future_habit_ts(*last_used, now_secs);
            let _ = writeln!(buf, "B\t{a1}\t{a2}\t{b}\t{delta}\t{ts}");
        }
        JournalOp::ForgetUnigram { a, b, forgotten_at } => {
            if *forgotten_at >= MIN_VALID_UNIX_SECS {
                let _ = writeln!(buf, "FU\t{a}\t{b}\t{forgotten_at}");
            } else {
                let _ = writeln!(buf, "FU\t{a}\t{b}");
            }
        }
        JournalOp::ForgetBigram {
            a1,
            a2,
            b,
            forgotten_at,
        } => {
            if *forgotten_at >= MIN_VALID_UNIX_SECS {
                let _ = writeln!(buf, "FB\t{a1}\t{a2}\t{b}\t{forgotten_at}");
            } else {
                let _ = writeln!(buf, "FB\t{a1}\t{a2}\t{b}");
            }
        }
        _ => {}
    }
}

/// Android's shared storage names the media provider as the owner of every file,
/// also of our own; only the permission of this App guards that folder.
#[cfg(unix)]
fn owned_by_this_user(meta: &fs::Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    cfg!(target_os = "android") || meta.uid() == unsafe { libc::geteuid() }
}

/// Reject symlinks, non-regular files (FIFOs, dirs, devices), and files owned
/// by another UID before calling `open()` (R9).
fn check_path_before_open(path: &Path, allow_missing: bool) -> std::io::Result<()> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_file() {
                return Err(std::io::Error::new(
                    ErrorKind::InvalidInput,
                    "habits path is not a regular file",
                ));
            }
            #[cfg(unix)]
            {
                if !owned_by_this_user(&meta) {
                    return Err(std::io::Error::new(
                        ErrorKind::PermissionDenied,
                        "habits path is owned by another user",
                    ));
                }
            }
            Ok(())
        }
        Err(err) if allow_missing && err.kind() == ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err),
    }
}

/// Verify on the opened fd that it is a regular file owned by the current user,
/// and optionally not hardlinked (`nlink == 1`, Small 2).
fn validate_owned_regular_file(file: &File, reject_hardlinks: bool) -> std::io::Result<fs::Metadata> {
    let meta = file.metadata()?;
    if !meta.is_file() {
        return Err(std::io::Error::new(
            ErrorKind::InvalidInput,
            "habits path is not a regular file",
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if !owned_by_this_user(&meta) {
            return Err(std::io::Error::new(
                ErrorKind::PermissionDenied,
                "habits file is owned by another user",
            ));
        }
        if reject_hardlinks && meta.nlink() > 1 {
            return Err(std::io::Error::new(
                ErrorKind::InvalidInput,
                "refusing to write hardlinked habits file",
            ));
        }
    }
    #[cfg(not(unix))]
    let _ = reject_hardlinks;
    Ok(meta)
}

fn open_regular_read_nofollow(path: &Path) -> std::io::Result<File> {
    check_path_before_open(path, false)?;
    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let file = opts.open(path)?;
    validate_owned_regular_file(&file, false)?;
    Ok(file)
}

fn inspect_append_boundary(path: &Path) -> std::io::Result<(bool, bool)> {
    let mut needs_header = true;
    let mut needs_leading_newline = false;
    match open_regular_read_nofollow(path) {
        Ok(mut existing) => {
            if existing.metadata()?.len() > 0 {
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
    let old_len = file.seek(SeekFrom::End(0))?;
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

fn open_owner_only(path: &Path, append: bool) -> std::io::Result<File> {
    check_path_before_open(path, true)?;
    let mut opts = OpenOptions::new();
    if append {
        // Not `append(true)`: on Windows such a handle cannot be truncated after a failed write.
        opts.write(true).create(true).truncate(false);
    } else {
        opts.read(true).write(true).create(true).truncate(false);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let file = opts.open(path)?;
    validate_owned_regular_file(&file, true)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
    }
    Ok(file)
}

fn open_lock_file(root: &Path) -> std::io::Result<File> {
    open_owner_only(&root.join(HABITS_LOCK_FILE), false)
}

fn open_owner_only_append(path: &Path) -> std::io::Result<File> {
    open_owner_only(path, true)
}

fn write_owner_only_atomic(path: &Path, content: &[u8]) -> std::io::Result<()> {
    use std::sync::atomic::{AtomicU64, Ordering};

    check_path_before_open(path, true)?;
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
        opts.mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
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
            check_path_before_open(path, true)?;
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
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map_or(0, |d| d.as_nanos());
            loop {
                let path = std::env::temp_dir().join(format!(
                    "keytao-habits-{label}-{}-{nanos}-{}",
                    std::process::id(),
                    SEQ.fetch_add(1, Ordering::Relaxed)
                ));
                match fs::create_dir(&path) {
                    Ok(()) => return Self(path),
                    Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => continue,
                    Err(err) => panic!("create scratch dir {}: {err}", path.display()),
                }
            }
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
        let dir = ScratchDir::new("clear-second-process");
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
        let dir = ScratchDir::new("two-writers");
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
        let dir = ScratchDir::new("owner-only");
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
        let dir = ScratchDir::new("settings");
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

    #[test]
    fn fault2_09_needs_full_rewrite_doubles_counts_and_resurrects_forgotten() {
        let dir = ScratchDir::new("rewrite-double-resurrect");
        let t = 1_700_000_000u64;
        let mut store = HabitStore::with_limit(25);
        store.load_from_disk(dir.path(), t);

        // 1. Learn "明天 -> 错词" (count 5) and "明天 -> 保留词" (count 5), flush via worker path.
        for k in 0..5u64 {
            store.learn_pair(None, "明天", "错词", t + k);
            store.learn_pair(None, "明天", "保留词", t + k);
        }
        let batch = store.take_flush_batch().unwrap();
        let outcome = HabitStore::execute_flush_batch(dir.path(), batch, t + 5);
        store.apply_flush_outcome(outcome, t + 5);

        // 2. Peer process appends one new pair after our cursor.
        let mut peer = HabitStore::with_limit(25);
        peer.load_from_disk(dir.path(), t + 6);
        peer.learn_pair(None, "同行", "新词", t + 6);
        peer.flush_to_disk(dir.path(), t + 6);

        // 3. Accumulate >= max_pairs unflushed ops, arming `needs_full_rewrite = true`.
        for i in 0..27u64 {
            store.learn_pair(None, &format!("新词{i}"), &format!("后{i}"), t + 10 + i);
        }
        assert!(store.needs_full_rewrite);

        // User forgets "明天 -> 错词" while `needs_full_rewrite` is active.
        assert!(store.forget_suggestion(&ctx(None, "明天", "明天"), "错词", t + 40));

        // 4. Detached worker flushes the `needs_full_rewrite` batch.
        let batch = store.take_flush_batch().expect("needs_full_rewrite batch");
        assert!(batch.needs_full_rewrite);
        let outcome = HabitStore::execute_flush_batch(dir.path(), batch, t + 41);
        store.apply_flush_outcome(outcome, t + 41);

        let disk_text = fs::read_to_string(dir.path().join(HABITS_FILE)).unwrap();
        let resurrected_in_mem = store
            .suggest(&ctx(None, "明天", "明天"), t + 42)
            .iter()
            .any(|s| s == "错词");
        let resurrected_on_disk = disk_text
            .lines()
            .any(|line| line.starts_with("U\t明天\t错词\t"));
        let forget_mark_on_disk = disk_text
            .lines()
            .any(|line| line.starts_with(&format!("FU\t明天\t错词\t{}", t + 40)));
        let kept_count: Option<u32> = disk_text.lines().find_map(|line| {
            let parts: Vec<&str> = line.split('\t').collect();
            (parts.len() >= 5 && parts[0] == "U" && parts[1] == "明天" && parts[2] == "保留词")
                .then(|| parts[3].parse::<u32>().ok())
                .flatten()
        });
        assert!(
            !resurrected_in_mem && !resurrected_on_disk && forget_mark_on_disk && kept_count == Some(5),
            "needs_full_rewrite corrupted state: resurrected_in_mem={resurrected_in_mem}, resurrected_on_disk={resurrected_on_disk}, forget_mark_on_disk={forget_mark_on_disk}, kept_count={kept_count:?}"
        );
        // Peer append after our cursor MUST survive the full rewrite.
        assert!(
            disk_text.contains("\t同行\t新词\t"),
            "peer append after cursor was lost during needs_full_rewrite"
        );
    }
}
