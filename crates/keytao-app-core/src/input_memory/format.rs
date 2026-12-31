//! Cloud memory wire format (Contract 3), Rime snapshot parsing/formatting,
//! delta part splitting, and RFC3339 / HTTP-Date helpers.

use flate2::{Compression, read::GzDecoder, write::GzEncoder};
use keytao_core::{
    input_habits::{
        HabitBigram, HabitForgetBigram, HabitForgetUnigram, HabitSnapshot, HabitUnigram,
        clamp_future_habit_ts, is_valid_bigram, is_valid_key, is_valid_value,
        merge_habit_snapshots,
    },
    is_valid_user_dict_name,
};
use sha2::{Digest, Sha256};
use std::{
    cmp::Ordering as CmpOrdering,
    collections::BTreeMap,
    fmt::Write as _,
    io::{Read, Write},
};

pub(crate) const MEMORY_DOC_VERSION: u32 = 1;
pub(crate) const MAX_LINE_BYTES: usize = 1024;
pub(crate) const MAX_TEXT_BYTES: usize = 16 * 1024 * 1024;
pub(crate) const MAX_GZIP_BYTES: usize = 4 * 1024 * 1024;
pub(crate) const MAX_MARKS: usize = 5_000;
pub(crate) const MAX_DICT_TICKS: usize = 256;
pub(crate) const MAX_IMPORT_PART_WORDS: usize = 250;

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct LearnedWord {
    pub(crate) dict: String,
    pub(crate) code: String,
    pub(crate) text: String,
    pub(crate) commits: i64,
    pub(crate) dee: f64,
    pub(crate) tick: u64,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct MemoryDocument {
    pub(crate) habits: HabitSnapshot,
    pub(crate) ticks: BTreeMap<String, u64>,
    pub(crate) words: BTreeMap<(String, String, String), LearnedWord>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum MemoryDocError {
    UnsupportedVersion(u32),
    Corrupt(&'static str),
    TooLarge(&'static str),
}

impl std::fmt::Display for MemoryDocError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::UnsupportedVersion(v) => write!(f, "unsupported memory document version {v}"),
            Self::Corrupt(r) => write!(f, "corrupt memory document: {r}"),
            Self::TooLarge(r) => write!(f, "memory document exceeds limit: {r}"),
        }
    }
}

pub(crate) fn is_valid_word_field(s: &str) -> bool {
    !s.is_empty() && !s.bytes().any(|b| b < 0x20 || b == 0x7f)
}

fn is_valid_word(w: &LearnedWord) -> bool {
    is_valid_user_dict_name(&w.dict) && is_valid_word_field(&w.code) && is_valid_word_field(&w.text)
}

/// Zero-allocation tie-breaker matching byte order of `W\t<dict>\t<code>\t<text>\t...`
/// (valid fields contain only bytes >= 0x20 while `\t` is 0x09 < 0x20).
fn cmp_word_key_bytes(a: &LearnedWord, b: &LearnedWord) -> CmpOrdering {
    (a.dict.as_bytes(), a.code.as_bytes(), a.text.as_bytes()).cmp(&(
        b.dict.as_bytes(),
        b.code.as_bytes(),
        b.text.as_bytes(),
    ))
}

pub(crate) fn format_dee(d: f64) -> String {
    let clamped = if d.is_finite() && d >= 0.0 {
        d.min(10_000.0)
    } else {
        0.0
    };
    if clamped == 0.0 {
        return "0".to_owned();
    }
    let s = format!("{clamped:.6}");
    let trimmed = s.trim_end_matches('0').trim_end_matches('.');
    if trimmed.is_empty() {
        "0".to_owned()
    } else {
        trimmed.to_owned()
    }
}

/// Librime's decayed frequency formula (`algo::formula_d(0, present_tick, d, t)`).
pub(crate) fn rime_decayed_frequency(dee: f64, tick: u64, present_tick: u64) -> f64 {
    let d = if dee.is_finite() && dee >= 0.0 {
        dee.min(10_000.0)
    } else {
        0.0
    };
    if tick < present_tick {
        d * (((tick as f64) - (present_tick as f64)) / 200.0).exp()
    } else {
        d
    }
}

fn proportional_split(quota: usize, a: usize, b: usize) -> (usize, usize) {
    let total = a + b;
    if total <= quota {
        return (a, b);
    }
    if quota == 0 {
        return (0, 0);
    }
    let mut qa = (((quota as u128 * a as u128) / (total as u128)) as usize).min(a);
    let mut qb = (quota - qa).min(b);
    if qa + qb < quota && qa < a {
        qa = (quota - qb).min(a);
    }
    if qa + qb < quota && qb < b {
        qb = (quota - qa).min(b);
    }
    (qa, qb)
}

pub(crate) fn sha256_hex(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(64);
    for b in Sha256::digest(bytes) {
        let _ = write!(s, "{b:02x}");
    }
    s
}

fn parse_field<T: std::str::FromStr>(s: &str, err: &'static str) -> Result<T, MemoryDocError> {
    s.parse().map_err(|_| MemoryDocError::Corrupt(err))
}

fn push_bounded_line(buf: &mut Vec<u8>, line: &str) -> Result<(), MemoryDocError> {
    if line.len() > MAX_LINE_BYTES {
        return Ok(());
    }
    if buf.len() + line.len() + 1 > MAX_TEXT_BYTES {
        return Err(MemoryDocError::TooLarge("encoded text exceeds 16 MB"));
    }
    buf.extend_from_slice(line.as_bytes());
    buf.push(b'\n');
    Ok(())
}

impl MemoryDocument {
    pub fn live_word_count(&self) -> usize {
        self.words.values().filter(|w| w.commits > 0).count()
    }
    pub fn live_entry_count(&self) -> usize {
        self.habits.live_count() + self.live_word_count()
    }
    pub fn mark_count(&self) -> usize {
        self.habits.forget_count() + self.words.values().filter(|w| w.commits <= 0).count()
    }

    pub fn parse_gzip(bytes: &[u8], now_secs: u64) -> Result<Self, MemoryDocError> {
        Self::parse_gzip_with_sha256(bytes, now_secs).map(|(doc, _)| doc)
    }

    pub fn parse_gzip_with_sha256(
        bytes: &[u8],
        now_secs: u64,
    ) -> Result<(Self, String), MemoryDocError> {
        if bytes.len() > MAX_GZIP_BYTES {
            return Err(MemoryDocError::TooLarge("gzip exceeds 4 MB"));
        }
        let mut out = Vec::new();
        GzDecoder::new(bytes)
            .take((MAX_TEXT_BYTES + 1) as u64)
            .read_to_end(&mut out)
            .map_err(|_| MemoryDocError::Corrupt("invalid gzip stream"))?;
        if out.len() > MAX_TEXT_BYTES {
            return Err(MemoryDocError::TooLarge("text exceeds 16 MB"));
        }
        let hash = sha256_hex(&out);
        let text = String::from_utf8(out).map_err(|_| MemoryDocError::Corrupt("invalid UTF-8"))?;
        Ok((Self::parse_text(&text, now_secs)?, hash))
    }

    pub fn parse_text(text: &str, now_secs: u64) -> Result<Self, MemoryDocError> {
        if text.len() > MAX_TEXT_BYTES {
            return Err(MemoryDocError::TooLarge("text exceeds 16 MB"));
        }
        let mut lines = text.split('\n');
        let first = lines
            .next()
            .ok_or(MemoryDocError::Corrupt("empty document"))?;
        if first.len() > MAX_LINE_BYTES {
            return Err(MemoryDocError::Corrupt("header line exceeds 1 KB"));
        }
        let hdr: Vec<&str> = first.split('\t').collect();
        if hdr.len() != 2 || hdr[0] != "M" {
            return Err(MemoryDocError::Corrupt("malformed M header"));
        }
        let version: u32 = parse_field(hdr[1], "invalid M version")?;
        if version == 0 {
            return Err(MemoryDocError::Corrupt("malformed M header"));
        }
        if version > MEMORY_DOC_VERSION {
            return Err(MemoryDocError::UnsupportedVersion(version));
        }

        let (mut raw_habits, mut ticks, mut words) =
            (HabitSnapshot::default(), BTreeMap::new(), BTreeMap::new());
        for line in lines {
            if line.is_empty() {
                continue;
            }
            if line.len() > MAX_LINE_BYTES {
                return Err(MemoryDocError::Corrupt("line exceeds 1 KB"));
            }
            let p: Vec<&str> = line.split('\t').collect();
            match p[0] {
                "U" if p.len() == 5 => {
                    let (count, last_used) = (
                        parse_field::<u32>(p[3], "invalid U count")?,
                        parse_field(p[4], "invalid U time")?,
                    );
                    if count == 0 || !is_valid_key(p[1]) || !is_valid_value(p[2]) {
                        return Err(MemoryDocError::Corrupt("invalid U fields"));
                    }
                    raw_habits.unigrams.push(HabitUnigram {
                        a: p[1].into(),
                        b: p[2].into(),
                        count,
                        last_used,
                    });
                }
                "B" if p.len() == 6 => {
                    let (count, last_used) = (
                        parse_field::<u32>(p[4], "invalid B count")?,
                        parse_field(p[5], "invalid B time")?,
                    );
                    if count == 0 || !is_valid_bigram(p[1], p[2]) || !is_valid_value(p[3]) {
                        return Err(MemoryDocError::Corrupt("invalid B fields"));
                    }
                    raw_habits.bigrams.push(HabitBigram {
                        a1: p[1].into(),
                        a2: p[2].into(),
                        b: p[3].into(),
                        count,
                        last_used,
                    });
                }
                "X" if p.len() == 4 => {
                    let forgotten_at = parse_field(p[3], "invalid X time")?;
                    if !is_valid_key(p[1]) || !is_valid_value(p[2]) {
                        return Err(MemoryDocError::Corrupt("invalid X fields"));
                    }
                    raw_habits.forget_unigrams.push(HabitForgetUnigram {
                        a: p[1].into(),
                        b: p[2].into(),
                        forgotten_at,
                    });
                }
                "Y" if p.len() == 5 => {
                    let forgotten_at = parse_field(p[4], "invalid Y time")?;
                    if !is_valid_bigram(p[1], p[2]) || !is_valid_value(p[3]) {
                        return Err(MemoryDocError::Corrupt("invalid Y fields"));
                    }
                    raw_habits.forget_bigrams.push(HabitForgetBigram {
                        a1: p[1].into(),
                        a2: p[2].into(),
                        b: p[3].into(),
                        forgotten_at,
                    });
                }
                "T" if p.len() == 3 => {
                    if !is_valid_user_dict_name(p[1]) {
                        return Err(MemoryDocError::Corrupt("invalid T dictionary"));
                    }
                    let tick: u64 = parse_field(p[2], "invalid T tick")?;
                    if !ticks.contains_key(p[1]) && ticks.len() >= MAX_DICT_TICKS {
                        return Err(MemoryDocError::TooLarge("too many T dictionaries"));
                    }
                    ticks
                        .entry(p[1].into())
                        .and_modify(|c: &mut u64| *c = (*c).max(tick))
                        .or_insert(tick);
                }
                "W" if p.len() == 7 => {
                    let (dict, code, word_text) = (p[1], p[2].trim_end_matches(' '), p[3]);
                    if !is_valid_user_dict_name(dict)
                        || !is_valid_word_field(code)
                        || !is_valid_word_field(word_text)
                    {
                        return Err(MemoryDocError::Corrupt("invalid W fields"));
                    }
                    let (commits, dee, tick) = (
                        parse_field(p[4], "invalid W commits")?,
                        parse_field::<f64>(p[5], "invalid W dee")?,
                        parse_field(p[6], "invalid W tick")?,
                    );
                    if !dee.is_finite() || dee < 0.0 {
                        return Err(MemoryDocError::Corrupt("invalid W dee value"));
                    }
                    words.insert(
                        (dict.into(), code.into(), word_text.into()),
                        LearnedWord {
                            dict: dict.into(),
                            code: code.into(),
                            text: word_text.into(),
                            commits,
                            dee: dee.min(10_000.0),
                            tick,
                        },
                    );
                }
                _ => return Err(MemoryDocError::Corrupt("malformed record")),
            }
        }
        Ok(Self {
            habits: merge_habit_snapshots(&HabitSnapshot::default(), &raw_habits, now_secs, None),
            ticks,
            words,
        })
    }

    fn select_for_upload<'a>(
        &'a self,
        allowed: usize,
        now_secs: u64,
    ) -> (
        HabitSnapshot,
        BTreeMap<&'a str, u64>,
        Vec<&'a LearnedWord>,
        usize,
    ) {
        let mut norm =
            merge_habit_snapshots(&self.habits, &HabitSnapshot::default(), now_secs, None);
        for u in &mut norm.unigrams {
            u.last_used = clamp_future_habit_ts(u.last_used, now_secs);
        }
        for b in &mut norm.bigrams {
            b.last_used = clamp_future_habit_ts(b.last_used, now_secs);
        }

        let w_live: Vec<&LearnedWord> = self
            .words
            .values()
            .filter(|w| w.commits > 0 && is_valid_word(w))
            .collect();
        let (habit_quota, word_quota) =
            proportional_split(allowed, norm.live_count(), w_live.len());
        let (kept_unigrams, kept_bigrams) = norm.select_top_live(habit_quota, now_secs);

        let mut present_tick: BTreeMap<&str, u64> =
            self.ticks.iter().map(|(d, &t)| (d.as_str(), t)).collect();
        for w in self.words.values() {
            present_tick
                .entry(w.dict.as_str())
                .and_modify(|t| *t = (*t).max(w.tick))
                .or_insert(w.tick);
        }

        let mut selected: Vec<&LearnedWord> =
            Vec::with_capacity(word_quota.min(w_live.len()) + MAX_MARKS.min(self.words.len()));
        if word_quota >= w_live.len() {
            selected.extend(w_live);
        } else if word_quota > 0 {
            let mut ranked: Vec<(f64, &LearnedWord)> = w_live
                .into_iter()
                .map(|w| {
                    (
                        rime_decayed_frequency(
                            w.dee,
                            w.tick,
                            present_tick.get(w.dict.as_str()).copied().unwrap_or(w.tick),
                        ),
                        w,
                    )
                })
                .collect();
            ranked.select_nth_unstable_by(word_quota - 1, |x, y| {
                y.0.total_cmp(&x.0)
                    .then_with(|| cmp_word_key_bytes(x.1, y.1))
            });
            selected.extend(ranked[..word_quota].iter().map(|(_, w)| *w));
        }
        let live_selected = kept_unigrams.len() + kept_bigrams.len() + selected.len();

        let w_deleted: Vec<&LearnedWord> = self
            .words
            .values()
            .filter(|w| w.commits <= 0 && is_valid_word(w))
            .collect();
        let (hm_quota, wm_quota) =
            proportional_split(MAX_MARKS, norm.forget_count(), w_deleted.len());

        let (mut kept_fu, mut kept_fb) = (Vec::new(), Vec::new());
        if hm_quota >= norm.forget_count() {
            kept_fu = norm.forget_unigrams;
            kept_fb = norm.forget_bigrams;
        } else if hm_quota > 0 {
            enum F {
                U(HabitForgetUnigram),
                B(HabitForgetBigram),
            }
            let mut items: Vec<F> = norm
                .forget_unigrams
                .into_iter()
                .map(F::U)
                .chain(norm.forget_bigrams.into_iter().map(F::B))
                .collect();
            fn key(f: &F) -> (u8, &[u8], &[u8], &[u8]) {
                match f {
                    F::U(u) => (0, u.a.as_bytes(), u.b.as_bytes(), &[]),
                    F::B(b) => (1, b.a1.as_bytes(), b.a2.as_bytes(), b.b.as_bytes()),
                }
            }
            items.sort_by(|x, y| {
                let ts = |f: &F| match f {
                    F::U(u) => u.forgotten_at,
                    F::B(b) => b.forgotten_at,
                };
                ts(y).cmp(&ts(x)).then_with(|| key(x).cmp(&key(y)))
            });
            for item in items.into_iter().take(hm_quota) {
                match item {
                    F::U(f) => kept_fu.push(f),
                    F::B(f) => kept_fb.push(f),
                }
            }
        }

        if wm_quota >= w_deleted.len() {
            selected.extend(w_deleted);
        } else if wm_quota > 0 {
            let mut ranked = w_deleted;
            ranked.select_nth_unstable_by(wm_quota - 1, |x, y| {
                y.tick.cmp(&x.tick).then_with(|| cmp_word_key_bytes(x, y))
            });
            selected.extend(&ranked[..wm_quota]);
        }

        selected.sort_by(|a, b| cmp_word_key_bytes(a, b));
        let mut kept_ticks: BTreeMap<&str, u64> = BTreeMap::new();
        for w in &selected {
            let t = self.ticks.get(&w.dict).copied().unwrap_or(0).max(w.tick);
            if kept_ticks.contains_key(w.dict.as_str()) || kept_ticks.len() < MAX_DICT_TICKS {
                kept_ticks
                    .entry(w.dict.as_str())
                    .and_modify(|c| *c = (*c).max(t))
                    .or_insert(t);
            }
        }
        (
            HabitSnapshot {
                clear_epoch: norm.clear_epoch,
                unigrams: kept_unigrams,
                bigrams: kept_bigrams,
                forget_unigrams: kept_fu,
                forget_bigrams: kept_fb,
            },
            kept_ticks,
            selected,
            live_selected,
        )
    }

    #[cfg(test)]
    pub(crate) fn trim_for_upload(&self, allowed: usize, now_secs: u64) -> Self {
        let (habits, kept_ticks, selected, _) = self.select_for_upload(allowed, now_secs);
        Self {
            habits,
            ticks: kept_ticks
                .into_iter()
                .map(|(k, v)| (k.to_owned(), v))
                .collect(),
            words: selected
                .into_iter()
                .map(|w| ((w.dict.clone(), w.code.clone(), w.text.clone()), w.clone()))
                .collect(),
        }
    }

    fn encode_parts_to_bytes(
        habits: &HabitSnapshot,
        ticks: &BTreeMap<&str, u64>,
        words: &[&LearnedWord],
    ) -> Result<Vec<u8>, MemoryDocError> {
        let mut buf =
            Vec::with_capacity((4 + (habits.live_count() + words.len()) * 40).min(MAX_TEXT_BYTES));
        buf.extend_from_slice(b"M\t1\n");
        let mut line = String::with_capacity(128);
        // Tags B < T < U < W < X < Y are strictly ordered; fields >= 0x20 > '\t' (0x09).
        let mut bigrams: Vec<&HabitBigram> = habits.bigrams.iter().collect();
        bigrams.sort_by_key(|b| (b.a1.as_bytes(), b.a2.as_bytes(), b.b.as_bytes()));
        for b in bigrams {
            line.clear();
            let _ = write!(
                line,
                "B\t{}\t{}\t{}\t{}\t{}",
                b.a1, b.a2, b.b, b.count, b.last_used
            );
            push_bounded_line(&mut buf, &line)?;
        }
        for (&dict, &tick) in ticks.iter().take(MAX_DICT_TICKS) {
            if is_valid_user_dict_name(dict) {
                line.clear();
                let _ = write!(line, "T\t{dict}\t{tick}");
                push_bounded_line(&mut buf, &line)?;
            }
        }
        let mut unigrams: Vec<&HabitUnigram> = habits.unigrams.iter().collect();
        unigrams.sort_by_key(|u| (u.a.as_bytes(), u.b.as_bytes()));
        for u in unigrams {
            line.clear();
            let _ = write!(line, "U\t{}\t{}\t{}\t{}", u.a, u.b, u.count, u.last_used);
            push_bounded_line(&mut buf, &line)?;
        }
        for w in words {
            if is_valid_word(w) {
                line.clear();
                let _ = write!(
                    line,
                    "W\t{}\t{}\t{}\t{}\t{}\t{}",
                    w.dict,
                    w.code,
                    w.text,
                    w.commits,
                    format_dee(w.dee),
                    w.tick
                );
                push_bounded_line(&mut buf, &line)?;
            }
        }
        let mut fu: Vec<&HabitForgetUnigram> = habits.forget_unigrams.iter().collect();
        fu.sort_by_key(|f| (f.a.as_bytes(), f.b.as_bytes()));
        for f in fu {
            line.clear();
            let _ = write!(line, "X\t{}\t{}\t{}", f.a, f.b, f.forgotten_at);
            push_bounded_line(&mut buf, &line)?;
        }
        let mut fb: Vec<&HabitForgetBigram> = habits.forget_bigrams.iter().collect();
        fb.sort_by_key(|f| (f.a1.as_bytes(), f.a2.as_bytes(), f.b.as_bytes()));
        for f in fb {
            line.clear();
            let _ = write!(line, "Y\t{}\t{}\t{}\t{}", f.a1, f.a2, f.b, f.forgotten_at);
            push_bounded_line(&mut buf, &line)?;
        }
        Ok(buf)
    }

    #[cfg(test)]
    pub(crate) fn encode_text(&self) -> Result<String, MemoryDocError> {
        let ticks: BTreeMap<&str, u64> = self.ticks.iter().map(|(k, &v)| (k.as_str(), v)).collect();
        let words: Vec<&LearnedWord> = self.words.values().collect();
        String::from_utf8(Self::encode_parts_to_bytes(&self.habits, &ticks, &words)?)
            .map_err(|_| MemoryDocError::Corrupt("invalid UTF-8"))
    }

    pub fn encode_gzip_bounded(
        &self,
        allowed: usize,
        now_secs: u64,
    ) -> Result<(Vec<u8>, String, usize), MemoryDocError> {
        let mut cap = allowed.min(self.live_entry_count());
        loop {
            let (habits, ticks, words, live_count) = self.select_for_upload(cap, now_secs);
            match Self::encode_parts_to_bytes(&habits, &ticks, &words) {
                Ok(text) => {
                    let mut enc = GzEncoder::new(Vec::new(), Compression::default());
                    enc.write_all(&text)
                        .map_err(|_| MemoryDocError::Corrupt("gzip encode failed"))?;
                    let gz = enc
                        .finish()
                        .map_err(|_| MemoryDocError::Corrupt("gzip finish failed"))?;
                    if gz.len() <= MAX_GZIP_BYTES {
                        return Ok((gz, sha256_hex(&text), live_count));
                    }
                    if cap == 0 {
                        return Err(MemoryDocError::TooLarge("gzip exceeds 4 MB"));
                    }
                    cap = ((cap as u128 * 8) / 10) as usize;
                }
                Err(MemoryDocError::TooLarge(_)) if cap > 0 => {
                    cap = ((cap as u128 * 8) / 10) as usize
                }
                Err(err) => return Err(err),
            }
        }
    }
}

pub(crate) fn parse_rime_snapshot(dict_name: &str, content: &str) -> (u64, Vec<LearnedWord>) {
    let (mut tick, mut words, mut comments) = (0u64, Vec::new(), true);
    for raw in content.lines() {
        let line = raw.trim_end_matches(['\r', '\n']);
        if line.is_empty() {
            continue;
        }
        if comments && line.starts_with('#') {
            if let Some(v) = line
                .strip_prefix("#@/tick\t")
                .and_then(|v| v.trim().parse::<u64>().ok())
            {
                tick = tick.max(v);
            } else if line == "# no comment" {
                comments = false;
            }
            continue;
        }
        let mut parts = line.split('\t');
        let (Some(raw_code), Some(text), Some(meta)) = (parts.next(), parts.next(), parts.next())
        else {
            continue;
        };
        let code = raw_code.trim_end_matches(' ');
        if !is_valid_word_field(code) || !is_valid_word_field(text) {
            continue;
        }
        let (mut commits, mut dee, mut entry_tick) = (None, 0.0f64, 0u64);
        for tok in meta.split_whitespace() {
            if let Some(v) = tok.strip_prefix("c=") {
                commits = v.parse().ok();
            } else if let Some(v) = tok
                .strip_prefix("d=")
                .and_then(|v| v.parse::<f64>().ok())
                .filter(|p| p.is_finite() && *p >= 0.0)
            {
                dee = v.min(10_000.0);
            } else if let Some(v) = tok.strip_prefix("t=").and_then(|v| v.parse().ok()) {
                entry_tick = v;
            }
        }
        let Some(commits) = commits else { continue };
        tick = tick.max(entry_tick);
        words.push(LearnedWord {
            dict: dict_name.into(),
            code: code.into(),
            text: text.into(),
            commits,
            dee,
            tick: entry_tick,
        });
    }
    (tick, words)
}

pub(crate) fn format_rime_snapshot(dict_name: &str, tick: u64, words: &[&LearnedWord]) -> String {
    let mut out = String::with_capacity(256 + words.len() * 48);
    let _ = write!(
        out,
        "# Rime user dictionary\n#@/db_name\t{dict_name}\n#@/db_type\tuserdb\n#@/rime_version\t1.19.0\n#@/tick\t{tick}\n#@/user_id\tkeytao-cloud\n# no comment\n"
    );
    for w in words {
        let _ = writeln!(
            out,
            "{} \t{}\tc={} d={} t={}",
            w.code,
            w.text,
            w.commits,
            format_dee(w.dee),
            w.tick
        );
    }
    out
}

pub(crate) fn build_delta_import_parts(
    local_before: &BTreeMap<(String, String, String), LearnedWord>,
    wanted_ticks: &BTreeMap<String, u64>,
    wanted_words: &BTreeMap<(String, String, String), LearnedWord>,
) -> Vec<String> {
    let mut by_dict: BTreeMap<&str, Vec<&LearnedWord>> = BTreeMap::new();
    for (key, w) in wanted_words {
        let same = local_before.get(key).is_some_and(|c| {
            c.commits == w.commits && c.tick == w.tick && format_dee(c.dee) == format_dee(w.dee)
        });
        if !same {
            by_dict.entry(w.dict.as_str()).or_default().push(w);
        }
    }
    let mut parts = Vec::new();
    for (dict, words) in by_dict {
        let tick = wanted_ticks
            .get(dict)
            .copied()
            .unwrap_or(0)
            .max(words.iter().map(|w| w.tick).max().unwrap_or(0));
        for chunk in words.chunks(MAX_IMPORT_PART_WORDS) {
            parts.push(format_rime_snapshot(dict, tick, chunk));
        }
    }
    parts
}

pub(crate) fn format_rfc3339_utc(unix_secs: u64) -> String {
    let dt = time::OffsetDateTime::from_unix_timestamp(unix_secs.min(i64::MAX as u64) as i64)
        .unwrap_or(time::OffsetDateTime::UNIX_EPOCH);
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
        dt.year(),
        u8::from(dt.month()),
        dt.day(),
        dt.hour(),
        dt.minute(),
        dt.second()
    )
}

pub(crate) fn parse_http_date(raw: &str) -> Option<u64> {
    u64::try_from(
        time::OffsetDateTime::parse(raw.trim(), &time::format_description::well_known::Rfc2822)
            .ok()?
            .unix_timestamp(),
    )
    .ok()
}
