use crate::{
    Core, CoreError,
    account::API_BASE,
    http_client::{ClientProfile, cached_client},
    ime_host::ImeHost,
    user_words,
};
use keytao_core::learning_rime::{
    self, LearningRimeState, LearningRuntimeInfo, LearningVerifiedCode,
};
use serde::{Deserialize, Serialize};
use std::{
    collections::{HashMap, HashSet},
    fs,
    path::{Path, PathBuf},
    sync::{LazyLock, Mutex},
    time::Duration,
};

const MAX_PHRASE_LEN: usize = 8;
const MAX_CODES_PER_SEGMENT: usize = 6;
const MAX_REMOTE_SENTENCES: usize = 16;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LearningSentence {
    pub id: String,
    pub title: String,
    pub text: String,
    pub source: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LearningSegment {
    pub text: String,
    pub learnable: bool,
    pub primary_code: String,
    pub codes: Vec<String>,
    pub is_phrase: bool,
    pub missing: bool,
    #[serde(default)]
    pub auto_commit: bool,
    #[serde(default)]
    pub candidate_index: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LearningPlan {
    pub scheme_key: String,
    #[serde(default)]
    pub schema_id: String,
    #[serde(default)]
    pub schema_name: String,
    #[serde(default)]
    pub librime_verified: bool,
    pub text: String,
    pub segments: Vec<LearningSegment>,
    pub total_keys: usize,
    pub total_words: usize,
    pub matched_words: usize,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LearningSentenceCatalog {
    pub sentences: Vec<LearningSentence>,
    pub remote_loaded: bool,
    pub notice: Option<String>,
}

pub fn builtin_learning_sentences() -> Vec<LearningSentence> {
    const ITEMS: &[(&str, &str, &str)] = &[
        (
            "builtin:1",
            "夜色与节奏",
            "夜色落下来时，桌前只剩下屏幕的光和键盘轻微的回声。",
        ),
        (
            "builtin:2",
            "呼吸与专注",
            "输入更像是在整理呼吸、整理节奏，也整理自己看待错误的方式。",
        ),
        (
            "builtin:3",
            "稳步重复",
            "看准字词，确认编码，按下去，再检查自己是不是在急躁里偷了步骤。",
        ),
        (
            "builtin:4",
            "没有迟疑",
            "眼睛知道自己在看什么，手指知道下一步应该去哪里。",
        ),
        (
            "builtin:5",
            "安静推进",
            "今天比昨天更稳一点，明天又比今天更完整一点。",
        ),
        (
            "builtin:6",
            "春风词组",
            "春风吹过山野，清晨的阳光照亮了远方的路途。",
        ),
        (
            "builtin:7",
            "高效沟通",
            "先理解编码规则，再通过高频词组建立自然的肌肉记忆。",
        ),
        (
            "builtin:8",
            "常用短句",
            "收到消息后会尽快处理，有新的进展我第一时间同步给你。",
        ),
    ];
    ITEMS
        .iter()
        .map(|(id, title, text)| LearningSentence {
            id: (*id).to_string(),
            title: (*title).to_string(),
            text: (*text).to_string(),
            source: "builtin".to_string(),
        })
        .collect()
}

fn is_cjk_learnable_char(ch: char) -> bool {
    matches!(
        ch as u32,
        0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xF900..=0xFAFF
            | 0x20000..=0x2A6DF
            | 0x2A700..=0x2B73F
            | 0x2B740..=0x2B81F
            | 0x2B820..=0x2CEAF
            | 0x2CEB0..=0x2EBEF
            | 0x30000..=0x3134F
    )
}

fn normalize_code(raw: &str) -> Option<String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.chars().all(|c| {
        c.is_ascii_lowercase()
            || c.is_ascii_digit()
            || matches!(c, ';' | '\'' | ',' | '.' | '/' | '-')
    }) {
        Some(trimmed)
    } else {
        None
    }
}

fn collect_candidate_substrings(text: &str) -> Vec<String> {
    let chars: Vec<char> = text.chars().collect();
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    let n = chars.len();
    for i in 0..n {
        if !is_cjk_learnable_char(chars[i]) {
            continue;
        }
        let max_len = MAX_PHRASE_LEN.min(n - i);
        let mut buf = String::new();
        for len in 1..=max_len {
            let ch = chars[i + len - 1];
            if !is_cjk_learnable_char(ch) {
                break;
            }
            buf.push(ch);
            if seen.insert(buf.clone()) {
                out.push(buf.clone());
            }
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Universal deployed Rime schema dictionary & lightweight algebra loader
// ---------------------------------------------------------------------------

struct CachedSchemaDict {
    runtime_user_dir: PathBuf,
    schema_id: String,
    reload_signature: Option<String>,
    entries: HashMap<String, Vec<String>>,
}

static SCHEMA_DICT_CACHE: LazyLock<Mutex<Option<CachedSchemaDict>>> =
    LazyLock::new(|| Mutex::new(None));

#[derive(Clone, Debug)]
enum AlgebraRule {
    Xform {
        anchor_start: bool,
        anchor_end: bool,
        from: String,
        to: String,
    },
    Lowercase,
}

fn parse_simple_algebra_rules(yaml: &serde_yaml::Value) -> Vec<AlgebraRule> {
    let Some(seq) = yaml
        .get("speller")
        .and_then(|s| s.get("algebra"))
        .and_then(serde_yaml::Value::as_sequence)
    else {
        return Vec::new();
    };
    let mut rules = Vec::new();
    for item in seq {
        let Some(raw) = item.as_str() else {
            continue;
        };
        let raw = raw.trim();
        if raw.starts_with("xlit/ABCDEFGHIJKLMNOPQRSTUVWXYZ/abcdefghijklmnopqrstuvwxyz/") {
            rules.push(AlgebraRule::Lowercase);
            continue;
        }
        let Some(rest) = raw.strip_prefix("xform/") else {
            continue;
        };
        let parts: Vec<&str> = rest.split('/').collect();
        if parts.len() < 3 {
            continue;
        }
        let mut pattern = parts[0];
        let to = parts[1];
        // Skip complex regex patterns with groups/classes/wildcards — librime verifies all outputs anyway.
        if pattern.contains(['(', ')', '[', ']', '.', '*', '+', '?', '\\', '|'])
            || to.contains('$')
        {
            continue;
        }
        let anchor_start = pattern.starts_with('^');
        if anchor_start {
            pattern = &pattern[1..];
        }
        let anchor_end = pattern.ends_with('$');
        if anchor_end {
            pattern = &pattern[..pattern.len() - 1];
        }
        if pattern.is_empty() {
            continue;
        }
        rules.push(AlgebraRule::Xform {
            anchor_start,
            anchor_end,
            from: pattern.to_string(),
            to: to.to_string(),
        });
    }
    rules
}

fn apply_simple_algebra(syllable: &str, rules: &[AlgebraRule]) -> String {
    let mut current = syllable.to_string();
    for rule in rules {
        match rule {
            AlgebraRule::Lowercase => current.make_ascii_lowercase(),
            AlgebraRule::Xform {
                anchor_start,
                anchor_end,
                from,
                to,
            } => match (*anchor_start, *anchor_end) {
                (true, true) => {
                    if current == *from {
                        current = to.clone();
                    }
                }
                (true, false) => {
                    if let Some(rest) = current.strip_prefix(from.as_str()) {
                        current = format!("{to}{rest}");
                    }
                }
                (false, true) => {
                    if let Some(rest) = current.strip_suffix(from.as_str()) {
                        current = format!("{rest}{to}");
                    }
                }
                (false, false) => {
                    if current.contains(from.as_str()) {
                        current = current.replace(from.as_str(), to.as_str());
                    }
                }
            },
        }
    }
    current.to_ascii_lowercase()
}

fn parse_schema_yaml_for_dicts(
    runtime_user_dir: &Path,
    shared_data_dir: &Path,
    schema_id: &str,
) -> (Vec<String>, Vec<String>, Vec<AlgebraRule>) {
    let candidates = [
        runtime_user_dir
            .join("build")
            .join(format!("{schema_id}.schema.yaml")),
        runtime_user_dir.join(format!("{schema_id}.schema.yaml")),
        shared_data_dir.join(format!("{schema_id}.schema.yaml")),
    ];
    let Some(yaml) = candidates
        .iter()
        .find_map(|path| fs::read_to_string(path).ok())
        .and_then(|text| serde_yaml::from_str::<serde_yaml::Value>(&text).ok())
    else {
        return (vec![schema_id.to_string()], Vec::new(), Vec::new());
    };

    let mut dict_names = Vec::new();
    let mut txt_tables = Vec::new();
    let mut push_dict = |name: &str| {
        let name = name.trim();
        if !name.is_empty() && !dict_names.iter().any(|d| d == name) {
            dict_names.push(name.to_string());
        }
    };

    if let Some(main) = yaml
        .get("translator")
        .and_then(|t| t.get("dictionary"))
        .and_then(serde_yaml::Value::as_str)
    {
        push_dict(main);
    }
    if let Some(translators) = yaml
        .get("engine")
        .and_then(|e| e.get("translators"))
        .and_then(serde_yaml::Value::as_sequence)
    {
        for tr in translators {
            let Some(name) = tr.as_str() else { continue };
            if let Some((_, section)) = name.split_once('@')
                && let Some(cfg) = yaml.get(section)
            {
                if let Some(dict) = cfg.get("dictionary").and_then(serde_yaml::Value::as_str) {
                    push_dict(dict);
                }
                if let Some(user_dict) = cfg.get("user_dict").and_then(serde_yaml::Value::as_str) {
                    let ud = user_dict.trim();
                    if !ud.is_empty() && !txt_tables.iter().any(|t| t == ud) {
                        txt_tables.push(ud.to_string());
                    }
                }
            }
        }
    }
    drop(push_dict);
    if dict_names.is_empty() {
        dict_names.push(schema_id.to_string());
    }
    let algebra = parse_simple_algebra_rules(&yaml);
    (dict_names, txt_tables, algebra)
}

fn find_dict_file(dirs: &[&Path], dict_name: &str) -> Option<PathBuf> {
    let file_name = format!("{dict_name}.dict.yaml");
    for dir in dirs {
        let direct = dir.join(&file_name);
        if direct.is_file() {
            return Some(direct);
        }
        let nested = dir.join("cn_dicts").join(&file_name);
        if nested.is_file() {
            return Some(nested);
        }
    }
    None
}

fn insert_entry_code(
    entries: &mut HashMap<String, Vec<String>>,
    word: &str,
    raw_code: &str,
    algebra: &[AlgebraRule],
) {
    let word = word.trim();
    if word.is_empty() || !word.chars().all(is_cjk_learnable_char) {
        return;
    }
    let char_len = word.chars().count();
    if char_len > MAX_PHRASE_LEN {
        return;
    }
    let raw_trimmed = raw_code.trim();
    if raw_trimmed.is_empty() {
        return;
    }

    let mut derived = Vec::new();
    if raw_trimmed.contains(' ') {
        let syllables: Vec<&str> = raw_trimmed.split_whitespace().collect();
        if !algebra.is_empty() {
            let alg_joined: String = syllables
                .iter()
                .map(|s| apply_simple_algebra(s, algebra))
                .collect();
            if let Some(c) = normalize_code(&alg_joined) {
                derived.push(c);
            }
        }
        let compact: String = syllables.concat();
        if let Some(c) = normalize_code(&compact)
            && !derived.contains(&c)
        {
            derived.push(c);
        }
    } else if let Some(c) = normalize_code(raw_trimmed) {
        derived.push(c);
        if !algebra.is_empty() {
            let alg = apply_simple_algebra(raw_trimmed, algebra);
            if let Some(ac) = normalize_code(&alg)
                && !derived.contains(&ac)
            {
                derived.push(ac);
            }
        }
    }

    if derived.is_empty() {
        return;
    }
    let list = entries.entry(word.to_string()).or_default();
    for code in derived {
        if !list.contains(&code) && list.len() < 12 {
            list.push(code);
        }
    }
}

fn load_schema_dict_index(
    control_root: &Path,
    runtime_user_dir: &Path,
    shared_data_dir: &Path,
    schema_id: &str,
) -> HashMap<String, Vec<String>> {
    let reload_signature = keytao_core::ReloadStamp::current_signature(control_root);
    {
        let cache = SCHEMA_DICT_CACHE
            .lock()
            .unwrap_or_else(|err| err.into_inner());
        if let Some(hit) = cache.as_ref()
            && hit.runtime_user_dir == runtime_user_dir
            && hit.schema_id == schema_id
            && hit.reload_signature == reload_signature
        {
            return hit.entries.clone();
        }
    }

    let (dict_names, txt_tables, algebra) =
        parse_schema_yaml_for_dicts(runtime_user_dir, shared_data_dir, schema_id);
    let search_dirs = [runtime_user_dir, control_root, shared_data_dir];
    let mut queue: Vec<String> = dict_names;
    let mut visited: HashSet<PathBuf> = HashSet::new();
    let mut entries: HashMap<String, Vec<String>> = HashMap::new();

    while let Some(dict_name) = queue.pop() {
        let Some(path) = find_dict_file(&search_dirs, &dict_name) else {
            continue;
        };
        if !visited.insert(path.clone()) {
            continue;
        }
        let Ok(bytes) = fs::read(&path) else {
            continue;
        };
        let Ok((header, body)) = user_words::dictionary_header(&bytes) else {
            continue;
        };
        if let Some(imports) = header
            .get("import_tables")
            .and_then(serde_yaml::Value::as_sequence)
        {
            for imp in imports {
                if let Some(name) = imp.as_str() {
                    queue.push(name.trim().to_string());
                }
            }
        }
        let columns: Vec<String> = header
            .get("columns")
            .and_then(serde_yaml::Value::as_sequence)
            .map(|seq| {
                seq.iter()
                    .filter_map(|v| v.as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_else(|| vec!["text".to_string(), "code".to_string()]);
        let text_col = columns.iter().position(|c| c == "text").unwrap_or(0);
        let code_col = columns.iter().position(|c| c == "code").unwrap_or(1);

        for raw_line in body.lines() {
            let line = raw_line.trim_end_matches('\r');
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let parts: Vec<&str> = line.split('\t').collect();
            if let (Some(word), Some(code)) = (parts.get(text_col), parts.get(code_col)) {
                insert_entry_code(&mut entries, word, code, &algebra);
            }
        }
    }

    for txt_name in txt_tables {
        let txt_file = format!("{txt_name}.txt");
        for dir in search_dirs {
            let path = dir.join(&txt_file);
            let Ok(content) = fs::read_to_string(&path) else {
                continue;
            };
            for raw_line in content.lines() {
                let line = raw_line.trim_end_matches('\r');
                if line.is_empty() || line.starts_with('#') {
                    continue;
                }
                let mut parts = line.split('\t');
                if let (Some(word), Some(code)) = (parts.next(), parts.next()) {
                    insert_entry_code(&mut entries, word, code, &algebra);
                }
            }
        }
    }

    for list in entries.values_mut() {
        list.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));
        list.dedup();
    }

    let mut cache = SCHEMA_DICT_CACHE
        .lock()
        .unwrap_or_else(|err| err.into_inner());
    *cache = Some(CachedSchemaDict {
        runtime_user_dir: runtime_user_dir.to_path_buf(),
        schema_id: schema_id.to_string(),
        reload_signature,
        entries: entries.clone(),
    });
    entries
}

// ---------------------------------------------------------------------------
// Shortest-code phrase-first DP planner
// ---------------------------------------------------------------------------

#[derive(Clone)]
struct SegmentChoice {
    codes: Vec<String>,
    auto_commit: bool,
    candidate_index: usize,
}

/// Shortest-code priority DP segmentation over a single contiguous CJK run.
fn segment_cjk_run(
    chars: &[char],
    choices: &HashMap<String, SegmentChoice>,
) -> Vec<LearningSegment> {
    let n = chars.len();
    if n == 0 {
        return Vec::new();
    }

    // Minimize: (missing_chars, total_keys, segment_count) — ties prefer longer phrases.
    #[derive(Clone)]
    struct Node {
        missing_chars: usize,
        total_keys: usize,
        segment_count: usize,
        prev: usize,
        text: String,
        codes: Vec<String>,
        missing: bool,
        auto_commit: bool,
        candidate_index: usize,
    }

    let mut dp: Vec<Option<Node>> = vec![None; n + 1];
    dp[0] = Some(Node {
        missing_chars: 0,
        total_keys: 0,
        segment_count: 0,
        prev: 0,
        text: String::new(),
        codes: Vec::new(),
        missing: false,
        auto_commit: false,
        candidate_index: 0,
    });

    for i in 0..n {
        let Some(prev) = dp[i].clone() else {
            continue;
        };
        let max_len = MAX_PHRASE_LEN.min(n - i);
        let mut substr = String::new();
        for len in 1..=max_len {
            substr.push(chars[i + len - 1]);
            let entry = choices.get(&substr);
            let mut normalized_codes: Vec<String> = entry
                .map(|choice| {
                    let mut uniq: Vec<String> = choice
                        .codes
                        .iter()
                        .filter_map(|c| normalize_code(c))
                        .collect();
                    uniq.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));
                    uniq.dedup();
                    uniq.truncate(MAX_CODES_PER_SEGMENT);
                    uniq
                })
                .unwrap_or_default();

            if normalized_codes.is_empty() && len > 1 {
                continue;
            }

            let is_missing = normalized_codes.is_empty();
            let best_len = normalized_codes
                .first()
                .map(|c| c.chars().count())
                .unwrap_or(0);
            let next_missing = prev.missing_chars + usize::from(is_missing);
            let next_keys = prev.total_keys + best_len;
            let next_segments = prev.segment_count + 1;
            let j = i + len;

            let should_replace = match &dp[j] {
                None => true,
                Some(cur) => {
                    (next_missing, next_keys, next_segments)
                        < (cur.missing_chars, cur.total_keys, cur.segment_count)
                        || ((next_missing, next_keys, next_segments)
                            == (cur.missing_chars, cur.total_keys, cur.segment_count)
                            && len > cur.text.chars().count())
                }
            };

            if should_replace {
                dp[j] = Some(Node {
                    missing_chars: next_missing,
                    total_keys: next_keys,
                    segment_count: next_segments,
                    prev: i,
                    text: substr.clone(),
                    codes: std::mem::take(&mut normalized_codes),
                    missing: is_missing,
                    auto_commit: entry.is_some_and(|e| e.auto_commit),
                    candidate_index: entry.map(|e| e.candidate_index).unwrap_or(0),
                });
            }
        }
    }

    let mut segments = Vec::new();
    let mut cur = n;
    while cur > 0 {
        let Some(node) = dp[cur].as_ref() else {
            break;
        };
        let primary_code = node.codes.first().cloned().unwrap_or_default();
        let char_count = node.text.chars().count();
        segments.push(LearningSegment {
            text: node.text.clone(),
            learnable: !node.missing && !primary_code.is_empty(),
            primary_code,
            codes: node.codes.clone(),
            is_phrase: char_count > 1,
            missing: node.missing,
            auto_commit: node.auto_commit,
            candidate_index: node.candidate_index,
        });
        cur = node.prev;
    }
    segments.reverse();
    segments
}

fn plan_sentence_from_choices(
    scheme_key: &str,
    schema_id: &str,
    schema_name: &str,
    librime_verified: bool,
    text: &str,
    choices: &HashMap<String, SegmentChoice>,
) -> LearningPlan {
    let cleaned = text.trim();
    let chars: Vec<char> = cleaned.chars().collect();
    let mut segments = Vec::new();
    let mut i = 0;

    while i < chars.len() {
        if is_cjk_learnable_char(chars[i]) {
            let start = i;
            while i < chars.len() && is_cjk_learnable_char(chars[i]) {
                i += 1;
            }
            segments.extend(segment_cjk_run(&chars[start..i], choices));
        } else {
            let start = i;
            while i < chars.len() && !is_cjk_learnable_char(chars[i]) {
                i += 1;
            }
            let sep: String = chars[start..i].iter().collect();
            segments.push(LearningSegment {
                text: sep,
                learnable: false,
                primary_code: String::new(),
                codes: Vec::new(),
                is_phrase: false,
                missing: false,
                auto_commit: false,
                candidate_index: 0,
            });
        }
    }

    let total_keys = segments
        .iter()
        .filter(|s| s.learnable)
        .map(|s| s.primary_code.chars().count())
        .sum();
    let matched_words = segments.iter().filter(|s| s.learnable).count();
    let total_words = segments
        .iter()
        .filter(|s| s.learnable || s.missing)
        .count();

    LearningPlan {
        scheme_key: scheme_key.to_string(),
        schema_id: schema_id.to_string(),
        schema_name: schema_name.to_string(),
        librime_verified,
        text: cleaned.to_string(),
        segments,
        total_keys,
        total_words,
        matched_words,
    }
}

#[cfg(test)]
fn plan_sentence_with_codes(
    scheme_key: &str,
    text: &str,
    word_codes: &HashMap<String, Vec<String>>,
) -> LearningPlan {
    let choices: HashMap<String, SegmentChoice> = word_codes
        .iter()
        .map(|(word, codes)| {
            (
                word.clone(),
                SegmentChoice {
                    codes: codes.clone(),
                    auto_commit: false,
                    candidate_index: 0,
                },
            )
        })
        .collect();
    plan_sentence_from_choices(scheme_key, scheme_key, scheme_key, false, text, &choices)
}

pub fn inspect_learning_runtime(host: &impl ImeHost) -> Result<LearningRuntimeInfo, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    learning_rime::inspect_runtime(&root).map_err(CoreError::Other)
}

pub fn learning_process_key(
    host: &impl ImeHost,
    schema_id: Option<&str>,
    keycode: u32,
    mask: u32,
) -> Result<LearningRimeState, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    match learning_rime::process_key(&root, schema_id, keycode, mask) {
        Ok(state) => Ok(state),
        Err(_) => Ok(LearningRimeState::unavailable(
            schema_id.unwrap_or_default(),
        )),
    }
}

pub fn learning_reset_session(
    host: &impl ImeHost,
    schema_id: Option<&str>,
) -> Result<LearningRimeState, CoreError> {
    let root = host.user_root().map_err(CoreError::Other)?;
    match learning_rime::reset_session(&root, schema_id) {
        Ok(state) => Ok(state),
        Err(_) => Ok(LearningRimeState::unavailable(
            schema_id.unwrap_or_default(),
        )),
    }
}

pub fn learning_close_session() {
    learning_rime::close_session();
}

pub fn plan_learning_sentence(
    core: &Core,
    host: &impl ImeHost,
    scheme_key: &str,
    text: &str,
) -> Result<LearningPlan, CoreError> {
    let cleaned = text.trim();
    if cleaned.is_empty() {
        return Ok(LearningPlan {
            scheme_key: scheme_key.to_string(),
            schema_id: scheme_key.to_string(),
            schema_name: scheme_key.to_string(),
            librime_verified: false,
            text: String::new(),
            segments: Vec::new(),
            total_keys: 0,
            total_words: 0,
            matched_words: 0,
        });
    }

    let candidates = collect_candidate_substrings(cleaned);
    let root = host.user_root().ok();

    let runtime_info = root
        .as_deref()
        .and_then(|r| learning_rime::inspect_runtime(r).ok());

    let requested_schema = runtime_info
        .as_ref()
        .map(|info| {
            if info.schemas.iter().any(|s| s.id == scheme_key) {
                scheme_key.to_string()
            } else if !info.active_schema_id.is_empty() {
                info.active_schema_id.clone()
            } else {
                scheme_key.to_string()
            }
        })
        .unwrap_or_else(|| scheme_key.to_string());

    let mut raw_word_codes: HashMap<String, Vec<String>> = HashMap::new();

    // 1. Universal deployed Rime schema dictionaries (works for ANY installed/imported Rime schema).
    if let (Some(root_path), Some(info)) = (root.as_deref(), runtime_info.as_ref()) {
        let index = load_schema_dict_index(
            root_path,
            &info.runtime_user_dir,
            &info.shared_data_dir,
            &requested_schema,
        );
        for word in &candidates {
            if let Some(codes) = index.get(word)
                && !codes.is_empty()
            {
                raw_word_codes.insert(word.clone(), codes.clone());
            }
        }
    }

    // 2. Merge managed package & user words index as an additional layer.
    if let Ok(managed) =
        user_words::lookup_scheme_word_codes(core, scheme_key, root.as_deref(), &candidates)
    {
        for (word, codes) in managed {
            let entry = raw_word_codes.entry(word).or_default();
            for code in codes {
                if let Some(norm) = normalize_code(&code)
                    && !entry.contains(&norm)
                {
                    entry.push(norm);
                }
            }
            entry.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));
            entry.dedup();
        }
    }

    // 3. Build phrase concatenation candidates (2..=4 chars) for Pinyin/Shuangpin/sentence Rime schemas.
    let mut phrase_concats: Vec<(String, Vec<String>)> = Vec::new();
    for word in &candidates {
        let chars: Vec<char> = word.chars().collect();
        if (2..=4).contains(&chars.len()) && !raw_word_codes.contains_key(word) {
            let mut joined = String::new();
            let mut ok = true;
            for ch in &chars {
                let key = ch.to_string();
                if let Some(code) = raw_word_codes.get(&key).and_then(|v| v.first()) {
                    joined.push_str(code);
                } else {
                    ok = false;
                    break;
                }
            }
            if ok && !joined.is_empty() {
                phrase_concats.push((word.clone(), vec![joined]));
            }
        }
    }

    // 4. Verify & discover true shortest effective codes directly through `librime`.
    if let Some(root_path) = root.as_deref()
        && !raw_word_codes.is_empty()
    {
        let requests: Vec<(String, Vec<String>)> = candidates
            .iter()
            .filter_map(|w| raw_word_codes.get(w).map(|c| (w.clone(), c.clone())))
            .collect();
        if let Ok((active_id, active_name, verified)) = learning_rime::verify_codes(
            root_path,
            Some(&requested_schema),
            &requests,
            &phrase_concats,
        ) && !verified.is_empty()
        {
            let mut choices: HashMap<String, SegmentChoice> = HashMap::new();
            for (word, list) in verified {
                let Some(best) = list.first() else { continue };
                let codes: Vec<String> = list
                    .iter()
                    .map(|item: &LearningVerifiedCode| item.effective_keys.clone())
                    .collect();
                choices.insert(
                    word,
                    SegmentChoice {
                        codes,
                        auto_commit: best.auto_commit,
                        candidate_index: best.candidate_index,
                    },
                );
            }
            // Keep unverified dictionary fallbacks only for words missing from verified map.
            for (word, codes) in raw_word_codes {
                choices.entry(word).or_insert(SegmentChoice {
                    codes,
                    auto_commit: false,
                    candidate_index: 0,
                });
            }
            return Ok(plan_sentence_from_choices(
                scheme_key,
                &active_id,
                &active_name,
                true,
                cleaned,
                &choices,
            ));
        }
    }

    let schema_name = runtime_info
        .as_ref()
        .and_then(|info| {
            info.schemas
                .iter()
                .find(|s| s.id == requested_schema)
                .map(|s| s.name.clone())
        })
        .unwrap_or_else(|| requested_schema.clone());
    let choices: HashMap<String, SegmentChoice> = raw_word_codes
        .into_iter()
        .map(|(word, codes)| {
            (
                word,
                SegmentChoice {
                    codes,
                    auto_commit: false,
                    candidate_index: 0,
                },
            )
        })
        .collect();
    Ok(plan_sentence_from_choices(
        scheme_key,
        &requested_schema,
        &schema_name,
        false,
        cleaned,
        &choices,
    ))
}

#[derive(Deserialize)]
struct RemoteArticlesResponse {
    #[serde(default)]
    articles: Vec<RemoteArticleItem>,
}

#[derive(Deserialize)]
struct RemoteArticleItem {
    #[serde(default)]
    id: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    text: String,
    #[serde(default)]
    source: String,
}

fn split_article_into_sentences(article: &RemoteArticleItem) -> Vec<LearningSentence> {
    let mut result = Vec::new();
    let mut current = String::new();
    let mut idx = 0usize;

    let push_if_valid = |buf: &mut String, out: &mut Vec<LearningSentence>, index: &mut usize| {
        let trimmed = buf.trim().to_string();
        buf.clear();
        let cjk_count = trimmed.chars().filter(|c| is_cjk_learnable_char(*c)).count();
        let total_chars = trimmed.chars().count();
        if (10..=44).contains(&cjk_count) && total_chars <= 56 {
            *index += 1;
            let base_id = if article.id.trim().is_empty() {
                "remote"
            } else {
                article.id.trim()
            };
            out.push(LearningSentence {
                id: format!("keytao-next:{base_id}:{index}"),
                title: if article.title.trim().is_empty() {
                    "线上文章摘选".to_string()
                } else {
                    article.title.trim().to_string()
                },
                text: trimmed,
                source: if article.source.trim().is_empty() {
                    "keytao-next".to_string()
                } else {
                    article.source.trim().to_string()
                },
            });
        }
    };

    for ch in article.text.chars() {
        if ch == '\n' || ch == '\r' {
            push_if_valid(&mut current, &mut result, &mut idx);
            continue;
        }
        current.push(ch);
        if matches!(ch, '。' | '！' | '？' | '；') {
            push_if_valid(&mut current, &mut result, &mut idx);
        }
    }
    push_if_valid(&mut current, &mut result, &mut idx);
    result
}

pub async fn fetch_learning_sentences_at(
    api_base: &str,
    refresh: bool,
) -> LearningSentenceCatalog {
    let builtin = builtin_learning_sentences();
    let url = if refresh {
        format!("{}/api/practice/articles?refresh=1", api_base.trim_end_matches('/'))
    } else {
        format!("{}/api/practice/articles", api_base.trim_end_matches('/'))
    };

    let client = match cached_client(
        ClientProfile::Addon {
            timeout: Duration::from_secs(8),
            follow_redirects: true,
        },
        || {
            reqwest::Client::builder()
                .timeout(Duration::from_secs(8))
                .user_agent("KeyTao-App/learning")
        },
    ) {
        Ok(c) => c,
        Err(err) => {
            return LearningSentenceCatalog {
                sentences: builtin,
                remote_loaded: false,
                notice: Some(format!("使用内置句子（网络客户端初始化失败：{err}）")),
            };
        }
    };

    let response = match client.get(&url).header("Accept", "application/json").send().await {
        Ok(res) if res.status().is_success() => res,
        Ok(res) => {
            return LearningSentenceCatalog {
                sentences: builtin,
                remote_loaded: false,
                notice: Some(format!(
                    "线上接口返回 {}，已回退内置句子",
                    res.status().as_u16()
                )),
            };
        }
        Err(_) => {
            return LearningSentenceCatalog {
                sentences: builtin,
                remote_loaded: false,
                notice: Some("暂未连接 keytao-next，已使用内置练习句子".to_string()),
            };
        }
    };

    let parsed = match response.json::<RemoteArticlesResponse>().await {
        Ok(p) => p,
        Err(_) => {
            return LearningSentenceCatalog {
                sentences: builtin,
                remote_loaded: false,
                notice: Some("线上句子解析失败，已使用内置句子".to_string()),
            };
        }
    };

    let mut seen_texts: HashSet<String> = HashSet::new();
    let mut remote_sentences = Vec::new();
    for article in &parsed.articles {
        for sentence in split_article_into_sentences(article) {
            if seen_texts.insert(sentence.text.clone()) {
                remote_sentences.push(sentence);
                if remote_sentences.len() >= MAX_REMOTE_SENTENCES {
                    break;
                }
            }
        }
        if remote_sentences.len() >= MAX_REMOTE_SENTENCES {
            break;
        }
    }

    if remote_sentences.is_empty() {
        return LearningSentenceCatalog {
            sentences: builtin,
            remote_loaded: false,
            notice: Some("线上文章未提取到合适短句，已使用内置句子".to_string()),
        };
    }

    let remote_count = remote_sentences.len();
    for item in builtin {
        if seen_texts.insert(item.text.clone()) {
            remote_sentences.push(item);
        }
    }

    LearningSentenceCatalog {
        sentences: remote_sentences,
        remote_loaded: true,
        notice: Some(format!("已从 keytao-next 加载 {remote_count} 条练习句子")),
    }
}

pub async fn fetch_learning_sentences(refresh: bool) -> LearningSentenceCatalog {
    fetch_learning_sentences_at(API_BASE, refresh).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dp_prefers_shortest_total_code_and_phrases() {
        let mut dict: HashMap<String, Vec<String>> = HashMap::new();
        dict.insert("输".into(), vec!["vu".into(), "vua".into()]);
        dict.insert("入".into(), vec!["ru".into(), "r".into()]);
        dict.insert("输入".into(), vec!["vr".into(), "vruo".into()]);
        dict.insert("法".into(), vec!["fa".into()]);
        dict.insert("输入法".into(), vec!["vrf".into()]);

        let plan = plan_sentence_with_codes("keytao", "输入法，很好！", &dict);
        assert_eq!(plan.segments[0].text, "输入法");
        assert_eq!(plan.segments[0].primary_code, "vrf");
        assert!(plan.segments[0].is_phrase);
        assert!(plan.segments[0].learnable);

        assert_eq!(plan.segments[1].text, "，");
        assert!(!plan.segments[1].learnable);
        assert!(!plan.segments[1].missing);

        assert_eq!(plan.segments[2].text, "很");
        assert!(plan.segments[2].missing);
        assert!(!plan.segments[2].learnable);
    }

    #[test]
    fn dp_prefers_phrase_when_keystroke_count_ties() {
        let mut dict: HashMap<String, Vec<String>> = HashMap::new();
        dict.insert("今".into(), vec!["jm".into()]);
        dict.insert("天".into(), vec!["tm".into()]);
        dict.insert("今天".into(), vec!["jmtm".into()]);

        let plan = plan_sentence_with_codes("keytao", "今天", &dict);
        assert_eq!(plan.segments.len(), 1);
        assert_eq!(plan.segments[0].text, "今天");
        assert_eq!(plan.segments[0].primary_code, "jmtm");
        assert!(plan.segments[0].is_phrase);
    }

    #[test]
    fn algebra_transforms_pinyin_phrase_into_shuangpin_code() {
        let yaml: serde_yaml::Value = serde_yaml::from_str(
            r#"
speller:
  algebra:
    - xform/^sh/U/
    - xform/ang$/H/
    - xlit/ABCDEFGHIJKLMNOPQRSTUVWXYZ/abcdefghijklmnopqrstuvwxyz/
"#,
        )
        .unwrap();
        let rules = parse_simple_algebra_rules(&yaml);
        let mut entries = HashMap::new();
        insert_entry_code(&mut entries, "上海", "shang hai", &rules);
        let codes = entries.get("上海").unwrap();
        assert!(codes.contains(&"uhhai".to_string()));
        assert!(codes.contains(&"shanghai".to_string()));
    }

    #[test]
    fn splits_keytao_next_articles_into_clean_sentences() {
        let article = RemoteArticleItem {
            id: "builtin:default-longform".into(),
            title: "键道练习长文".into(),
            text: "夜色落下来时，桌前只剩下屏幕的光和键盘轻微的回声。眼睛知道自己在看什么，手指知道下一步应该去哪里。短。".into(),
            source: "builtin".into(),
        };
        let list = split_article_into_sentences(&article);
        assert_eq!(list.len(), 2);
        assert_eq!(list[0].text, "夜色落下来时，桌前只剩下屏幕的光和键盘轻微的回声。");
        assert_eq!(list[1].text, "眼睛知道自己在看什么，手指知道下一步应该去哪里。");
    }
}
