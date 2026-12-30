use crate::{
    CoreError,
    packages::safe_path,
    scheme_files::write_file_atomic,
    user_words::{dictionary_columns, dictionary_header},
};
use keytao_core::isolated_deploy::{InputStat, stable_input_stat};
use serde::{Deserialize, Serialize};
use serde_yaml::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
};

pub(crate) const DIRECTORY: &str = ".keytao-dictionary";
const OVERRIDE: &str = "override.dict.yaml";
const REMOVE: &str = "remove.txt";
const HEADER: &str = "---\nname: override\nversion: '1'\nsort: original\n...\n";

#[derive(Clone, Serialize)]
pub struct DictionaryRow {
    pub word: String,
    pub code: String,
    pub weight: String,
    pub table: String,
    pub overridden: bool,
}

#[derive(Serialize)]
pub struct DictionaryPage {
    pub rows: Vec<DictionaryRow>,
    pub total: usize,
    pub tables: Vec<String>,
}

fn error(message: impl ToString) -> CoreError {
    CoreError::Other(message.to_string())
}

fn path(root: &Path, relative: &str) -> Result<PathBuf, CoreError> {
    safe_path(root, relative).map_err(error)
}

fn directory(runtime: &Path, schema: &str) -> Result<PathBuf, CoreError> {
    if schema.contains('/') || crate::packages::validate_relative(schema).is_err() {
        return Err(error("无效的方案 ID"));
    }
    path(runtime, &format!("{DIRECTORY}/{schema}"))
}

fn optional(path: &Path) -> Result<Option<String>, CoreError> {
    match fs::read_to_string(path) {
        Ok(text) => Ok(Some(text)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

// A recode changes two editable files. Replay interrupted writes under the package lock.
#[derive(Serialize, Deserialize)]
struct Change {
    before: Option<String>,
    after: String,
}

type Transaction = [Change; 2];
fn finish(dir: &Path, changes: &Transaction) -> Result<(), CoreError> {
    let files = [path(dir, OVERRIDE)?, path(dir, REMOVE)?];
    for (file, change) in files.iter().zip(changes) {
        let actual = optional(file)?;
        if actual != change.before && actual.as_deref() != Some(change.after.as_str()) {
            return Err(error(format!(
                "词库文件在保存过程中发生了变化：{}",
                file.display()
            )));
        }
    }
    for (file, change) in files.iter().zip(changes) {
        write_file_atomic(file, change.after.as_bytes())?;
    }
    fs::remove_file(path(dir, "pending.json")?)?;
    Ok(())
}

#[derive(Default)]
pub(crate) struct Overlay {
    pub(crate) rows: Vec<DictionaryRow>,
    suppressed: BTreeMap<String, BTreeSet<String>>,
    removed: BTreeMap<String, BTreeSet<String>>,
}

impl Overlay {
    pub(crate) fn load(runtime: &Path, schema: &str) -> Result<Self, CoreError> {
        let dir = directory(runtime, schema)?;
        let (overrides, removals) = read_pair(&dir)?;
        Self::parse(&overrides, &removals)
    }

    fn parse(overrides: &str, removals: &str) -> Result<Self, CoreError> {
        let mut overlay = Self::default();
        if !removals.is_empty() {
            for line in removals
                .lines()
                .filter(|line| !line.is_empty() && !line.starts_with('#'))
            {
                let (word, code) = line
                    .split_once('\t')
                    .ok_or_else(|| error("remove.txt 需要词条和编码两列"))?;
                validate(word, code)?;
                overlay
                    .removed
                    .entry(code.into())
                    .or_default()
                    .insert(word.into());
            }
        }
        overlay.suppressed = overlay.removed.clone();
        if !overrides.is_empty() {
            if !overrides.lines().any(|line| line.trim() == "...") {
                return Err(error("override.dict.yaml 缺少表头结束标记"));
            }
            let (header, body) = dictionary_header(overrides.as_bytes())?;
            if dictionary_columns(&header)? != ["text", "code", "weight"] {
                return Err(error("override.dict.yaml 需要 text、code、weight 列"));
            }
            for line in body
                .lines()
                .filter(|line| !line.is_empty() && !line.starts_with('#'))
            {
                let mut fields = line.split('\t');
                let word = fields.next().unwrap_or_default();
                let code = fields.next().unwrap_or_default();
                let weight = fields.next().unwrap_or_default();
                validate(word, code)?;
                if fields.next().is_some() {
                    return Err(error("override.dict.yaml 中存在额外列"));
                }
                overlay
                    .suppressed
                    .entry(code.into())
                    .or_default()
                    .insert(word.into());
                overlay.rows.push(DictionaryRow {
                    word: word.into(),
                    code: code.into(),
                    weight: weight.into(),
                    table: OVERRIDE.into(),
                    overridden: true,
                });
            }
        }
        Ok(overlay)
    }

    pub(crate) fn suppresses(&self, word: &str, code: &str) -> bool {
        self.suppressed
            .get(code)
            .is_some_and(|words| words.contains(word))
    }

    pub(crate) fn is_empty(&self) -> bool {
        self.suppressed.is_empty()
    }
}

pub(crate) fn read_pair(dir: &Path) -> Result<(String, String), CoreError> {
    if let Some(pending) = optional(&path(dir, "pending.json")?)? {
        finish(dir, &serde_json::from_str(&pending)?)?;
    }
    let overrides = optional(&path(dir, OVERRIDE)?)?;
    let removals = optional(&path(dir, REMOVE)?)?;
    Ok(normalize_pair(overrides.as_deref(), removals.as_deref()))
}

fn normalize_pair(overrides: Option<&str>, removals: Option<&str>) -> (String, String) {
    (
        overrides
            .filter(|s| *s != HEADER)
            .unwrap_or_default()
            .into(),
        removals.unwrap_or_default().into(),
    )
}

pub(crate) fn replace_overlay_locked(
    dir: &Path,
    expected: &(String, String),
    next: &(String, String),
) -> Result<(), CoreError> {
    if read_pair(dir)? != *expected {
        return Err(error("本地词库在同步过程中已变化"));
    }
    if next.0.len().saturating_add(next.1.len()) > 16 * 1024 * 1024 {
        return Err(error("云端词库覆盖文件过大"));
    }
    Overlay::parse(&next.0, &next.1)?;
    if expected == next {
        return Ok(());
    }
    write_pair(
        dir,
        expected,
        if next.0.is_empty() {
            HEADER.to_owned()
        } else {
            next.0.clone()
        },
        next.1.clone(),
    )
}

fn write_pair(
    dir: &Path,
    expected: &(String, String),
    overrides: String,
    removals: String,
) -> Result<(), CoreError> {
    fs::create_dir_all(dir)?;
    let changes = [
        Change {
            before: optional(&path(dir, OVERRIDE)?)?,
            after: overrides,
        },
        Change {
            before: optional(&path(dir, REMOVE)?)?,
            after: removals,
        },
    ];
    if normalize_pair(changes[0].before.as_deref(), changes[1].before.as_deref()) != *expected {
        return Err(error("词库文件已更改，请刷新后重试"));
    }
    write_file_atomic(&path(dir, "pending.json")?, &serde_json::to_vec(&changes)?)?;
    finish(dir, &changes)
}

fn validate(word: &str, code: &str) -> Result<(), CoreError> {
    if word.trim().is_empty()
        || word.starts_with('#')
        || word.chars().any(char::is_control)
        || code.trim().is_empty()
        || code != code.trim()
        || code.chars().any(char::is_control)
    {
        return Err(error("词条或编码无效"));
    }
    Ok(())
}

struct Columns {
    names: Vec<String>,
    text: usize,
    code: Option<usize>,
    weight: Option<usize>,
}

impl Columns {
    fn new(header: &Value) -> Result<Self, CoreError> {
        let names = dictionary_columns(header)?;
        let position = |s| names.iter().position(|name| name == s);
        Ok(Self {
            text: position("text").ok_or_else(|| error("词库缺少 text 列"))?,
            code: position("code"),
            weight: position("weight"),
            names,
        })
    }

    fn entry<'a>(&self, line: &'a str) -> Option<(&'a str, &'a str, &'a str)> {
        let field = |i| {
            line.trim_end_matches(['\n', '\r'])
                .split('\t')
                .nth(i)
                .map(str::trim)
        };
        let word = field(self.text)?;
        let code = field(self.code?)?;
        (!word.is_empty() && !code.is_empty())
            .then(|| (word, code, self.weight.and_then(field).unwrap_or("")))
    }

    fn encode(&self, row: &DictionaryRow) -> Result<String, CoreError> {
        let mut fields = vec![""; self.names.len()];
        fields[self.text] = &row.word;
        fields[self
            .code
            .ok_or_else(|| error("主词库缺少 code 列，无法写入覆盖词条"))?] = &row.code;
        if let Some(index) = self.weight {
            fields[index] = &row.weight;
        }
        Ok(fields.join("\t") + "\n")
    }
}

fn imports(header: &Value) -> Result<Vec<String>, CoreError> {
    if header["import_tables"].is_null() {
        return Ok(Vec::new());
    }
    serde_yaml::from_value(header["import_tables"].clone()).map_err(error)
}

pub(crate) fn schema_dictionary(
    schema_bytes: &[u8],
    custom: &str,
    mut read: impl FnMut(&str) -> Result<Vec<u8>, CoreError>,
) -> Result<(String, String, Option<String>), CoreError> {
    let mut config = crate::upload_bundle::read_rime_yaml(schema_bytes).map_err(error)?;
    let custom: Value = serde_yaml::from_str(&crate::managed_custom::strip(custom).map_err(error)?)
        .map_err(error)?;
    let mut seen = BTreeSet::new();
    let mut main = None;
    let mut user_dictionary = None;
    loop {
        let namespace =
            crate::libjd_dictionary::dictionary_namespace(&config).unwrap_or("translator");
        let key = format!("{namespace}/dictionary");
        if let Some(name) = custom["patch"][&key]
            .as_str()
            .or_else(|| custom["patch"][namespace]["dictionary"].as_str())
            .or_else(|| config[namespace]["dictionary"].as_str())
            .filter(|name| !name.is_empty())
        {
            main.get_or_insert((namespace.to_owned(), name.to_owned()));
        }
        if let Some(user) = custom["patch"][format!("{namespace}/user_dict")]
            .as_str()
            .or_else(|| custom["patch"][namespace]["user_dict"].as_str())
            .or_else(|| config[namespace]["user_dict"].as_str())
        {
            user_dictionary.get_or_insert_with(|| user.to_owned());
        }
        let Some(reference) = config[namespace]["__include"]
            .as_str()
            .or_else(|| config["__include"].as_str())
            .and_then(|value| value.split_once(":/"))
        else {
            break;
        };
        if main.is_some() && user_dictionary.is_some() {
            break;
        }
        let relative = format!("{}.yaml", reference.0);
        crate::packages::validate_relative(&relative).map_err(error)?;
        if !seen.insert(relative.clone()) || seen.len() > 32 {
            return Err(error("方案引用循环或层级过深"));
        }
        let included = crate::upload_bundle::read_rime_yaml(&read(&relative)?).map_err(error)?;
        if reference.1.is_empty() {
            config = included;
        } else {
            let mut section = &included;
            for key in reference.1.split('/') {
                section = &section[key];
            }
            config = serde_yaml::to_value(serde_json::json!({namespace:section})).map_err(error)?;
        }
    }
    main.map(|(namespace, name)| (namespace, name, user_dictionary))
        .ok_or_else(|| error("该方案没有可浏览的主词库"))
}

fn runtime(root: &Path, package: &str) -> Result<PathBuf, CoreError> {
    let runtime = keytao_core::RuntimeDirs::isolated_user_data_dir(root, package)
        .ok_or_else(|| error("无效的方案包"))?;
    if !runtime.is_dir() {
        return Err(error("请先部署此方案包"));
    }
    Ok(runtime)
}

pub fn ensure_runtime(core: &crate::Core, root: &Path, package: &str) -> Result<(), CoreError> {
    let run = keytao_core::RuntimeDirs::isolated_user_data_dir(root, package)
        .ok_or_else(|| error("无效的方案包"))?;
    if !path(&run, keytao_core::RuntimeDirs::MANIFEST_FILE)?.is_file() {
        crate::runtime_materialize::materialize_installed_package(
            core,
            root,
            &crate::deploy::deploy_shared_data_dir(core, root),
            package,
        )?;
    }
    if !path(&run, keytao_core::RuntimeDirs::MANIFEST_FILE)?.is_file() {
        return Err(error("找不到此方案包的可编辑 Rime 源文件"));
    }
    Ok(())
}

pub fn package_schemas(
    core: &crate::Core,
    root: &Path,
    package: &str,
) -> Result<Vec<crate::package_schemas::PackageSchema>, CoreError> {
    if package != "builtin/keytao" {
        return crate::package_schemas::package_schemas(core, package);
    }
    ensure_runtime(core, root, package)?;
    let files = crate::package_schemas::directory_schemas(&runtime(root, package)?)?;
    crate::package_schemas::enumerate(package, &files, None)
}

fn read_source(file: &Path) -> Result<Vec<u8>, CoreError> {
    let metadata = fs::symlink_metadata(file)?;
    if !metadata.is_file() || metadata.len() > 512 * 1024 * 1024 {
        return Err(error("词库文件无效或过大"));
    }
    Ok(fs::read(file)?)
}

struct Cached {
    runtime: PathBuf,
    schema: String,
    inputs: Vec<(PathBuf, Option<InputStat>)>,
    index: Arc<DictionaryIndex>,
}

struct DictionaryIndex {
    rows: Vec<DictionaryRow>,
    tables: Vec<String>,
    removed: Vec<DictionaryRow>,
}

fn stamp(file: &Path) -> std::io::Result<Option<InputStat>> {
    match stable_input_stat(file) {
        Ok(stat) => Ok(Some(stat)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e),
    }
}

impl Cached {
    fn current(&self) -> bool {
        self.inputs
            .iter()
            .all(|(file, before)| stamp(file).is_ok_and(|now| &now == before))
    }
}

static INDEX: Mutex<Option<Cached>> = Mutex::new(None);
pub(crate) fn release_index() {
    *INDEX.lock().unwrap_or_else(|e| e.into_inner()) = None;
}

fn index(runtime: &Path, schema: &str) -> Result<Arc<DictionaryIndex>, CoreError> {
    let mut cache = INDEX.lock().unwrap_or_else(|e| e.into_inner());
    let dir = directory(runtime, schema)?;
    if let Some(cached) = cache.as_ref()
        && cached.runtime == runtime
        && cached.schema == schema
        && cached.current()
        && !path(&dir, "pending.json")?.try_exists()?
    {
        return Ok(cached.index.clone());
    }
    let mut inputs = Vec::new();
    let mut stable = true;
    let mut track = |file: PathBuf| {
        match stamp(&file) {
            Ok(stat) => inputs.push((file.clone(), stat)),
            Err(_) => stable = false,
        }
        file
    };
    track(path(&dir, OVERRIDE)?);
    track(path(&dir, REMOVE)?);
    let overlay = Overlay::load(runtime, schema)?;
    let custom =
        optional(&track(path(runtime, &format!("{schema}.custom.yaml"))?))?.unwrap_or_default();
    let (_, primary, _) = schema_dictionary(
        &fs::read(track(path(runtime, &format!("{schema}.schema.yaml"))?))?,
        &custom,
        |name| Ok(fs::read(track(path(runtime, name)?))?),
    )?;
    let legacy = if matches!(schema, "keytao" | "keytao-bj" | "keytao-dz" | "keytao-yjl") {
        track(path(runtime, crate::account::USER_WORD_REMOVALS)?);
        crate::user_words::read_user_word_removals(runtime)?
            .into_iter()
            .map(|row| (row.word, row.code))
            .collect::<BTreeSet<_>>()
    } else {
        BTreeSet::new()
    };
    let mut rows = overlay.rows.clone();
    let mut seen = BTreeSet::new();
    let mut pending = vec![primary.clone()];
    let mut weighted = false;
    while let Some(name) = pending.pop() {
        if !seen.insert(name.clone()) {
            continue;
        }
        if seen.len() > 10000 {
            return Err(error("词库引用过多"));
        }
        let source = read_source(&track(path(runtime, &format!("{name}.dict.yaml"))?))?;
        let (header, body) = dictionary_header(&source)?;
        if name == primary {
            weighted = header["sort"].as_str() != Some("original");
        }
        let columns = Columns::new(&header)?;
        let mut comments = true;
        for line in body.lines() {
            if comments && line.starts_with('#') {
                comments = line != "# no comment";
                continue;
            }
            if let Some((word, code, weight)) = columns.entry(line)
                && !overlay.suppresses(word, code)
            {
                rows.push(DictionaryRow {
                    word: word.into(),
                    code: code.into(),
                    weight: weight.into(),
                    table: name.clone(),
                    overridden: false,
                });
            }
        }
        pending.extend(imports(&header)?.into_iter().rev());
    }
    rows.sort_by(|a, b| {
        a.code.cmp(&b.code).then_with(|| {
            if weighted {
                let weight = |row: &DictionaryRow| {
                    row.weight
                        .trim_end_matches('%')
                        .parse::<f64>()
                        .unwrap_or(0.)
                };
                weight(b).total_cmp(&weight(a))
            } else {
                std::cmp::Ordering::Equal
            }
        })
    });
    let mut last = String::new();
    let mut unique = BTreeSet::new();
    rows.retain(|r| {
        if last != r.code {
            last.clone_from(&r.code);
            unique.clear();
        }
        (legacy.is_empty() || !legacy.contains(&(r.word.clone(), r.code.clone())))
            && unique.insert(r.word.clone())
    });
    if !overlay.rows.is_empty() {
        seen.insert(OVERRIDE.into());
    }
    let mut removed = Vec::new();
    for (code, words) in overlay.removed {
        for word in words {
            removed.push(DictionaryRow {
                word,
                code: code.clone(),
                table: REMOVE.into(),
                weight: String::new(),
                overridden: true,
            });
        }
    }
    if !removed.is_empty() {
        seen.insert(REMOVE.into());
    }
    let index = Arc::new(DictionaryIndex {
        rows,
        removed,
        tables: seen.into_iter().collect(),
    });
    let rebuilt = Cached {
        runtime: runtime.into(),
        schema: schema.into(),
        inputs,
        index: index.clone(),
    };
    *cache = (stable && rebuilt.current()).then_some(rebuilt);
    Ok(index)
}

fn chain<'a>(rows: &'a [DictionaryRow], code: &str) -> &'a [DictionaryRow] {
    let first = rows.partition_point(|r| r.code.as_str() < code);
    let last = rows.partition_point(|r| r.code.as_str() <= code);
    &rows[first..last]
}

/// Only live dictionary entries can anchor an edit or a positional insertion.
pub fn candidate_codes(
    root: &Path,
    package: &str,
    schema: &str,
    word: &str,
) -> Result<Vec<String>, CoreError> {
    let runtime = runtime(root, package)?;
    let _lock = crate::runtime_materialize::lock_runtime(&runtime, true)?;
    let index = index(&runtime, schema)?;
    let mut codes: Vec<_> = index.rows.iter()
        .filter(|row| row.word == word)
        .map(|row| row.code.clone())
        .collect();
    codes.dedup(); // Rows are grouped by code.
    Ok(codes)
}

pub fn browse(
    root: &Path,
    package: &str,
    schema: &str,
    query: &str,
    exact_code: bool,
    offset: usize,
    limit: usize,
) -> Result<DictionaryPage, CoreError> {
    browse_filtered(
        root, package, schema, query, exact_code, offset, limit, None, false, false,
    )
}

pub fn browse_filtered(
    root: &Path,
    package: &str,
    schema: &str,
    query: &str,
    exact_code: bool,
    offset: usize,
    limit: usize,
    table: Option<&str>,
    modified_only: bool,
    homographs_only: bool,
) -> Result<DictionaryPage, CoreError> {
    let runtime = runtime(root, package)?;
    let _lock = crate::runtime_materialize::lock_runtime(&runtime, true)?;
    let index = index(&runtime, schema)?;
    let query = query.trim();
    let rows = if exact_code {
        chain(&index.rows, query)
    } else {
        &index.rows
    };
    if table.is_none() && !modified_only && !homographs_only && (exact_code || query.is_empty()) {
        let start = offset.min(rows.len());
        return Ok(DictionaryPage {
            rows: rows[start..(start + limit.min(500)).min(rows.len())].into(),
            total: rows.len(),
            tables: index.tables.clone(),
        });
    }
    let mut page = DictionaryPage {
        rows: Vec::new(),
        total: 0,
        tables: index.tables.clone(),
    };
    let mut add = |row: &DictionaryRow| {
        if table.is_some_and(|name| name != row.table)
            || (modified_only && !row.overridden)
            || !(if exact_code {
                row.code == query
            } else {
                row.word.contains(query) || row.code.starts_with(query)
            })
        {
            return;
        }
        if page.total >= offset && page.rows.len() < limit.min(500) {
            page.rows.push(row.clone());
        }
        page.total += 1;
    };
    for group in rows.chunk_by(|a, b| a.code == b.code) {
        if !homographs_only || group.len() > 1 {
            group.iter().for_each(&mut add);
        }
    }
    if (modified_only || table == Some(REMOVE)) && !homographs_only {
        index.removed.iter().for_each(add);
    }
    Ok(page)
}

enum EditAccountBinding<'a> {
    App(&'a crate::Core, Option<i64>),
    Ime(&'a Path),
}

pub fn edit(
    core: &crate::Core,
    expected_account_id: Option<i64>,
    root: &Path,
    package: &str,
    schema: &str,
    code: &str,
    expected: &[String],
    ordered: &[String],
    recode: Option<(&str, &str, &str)>,
    restore: bool,
) -> Result<(), CoreError> {
    edit_inner(
        Some(EditAccountBinding::App(core, expected_account_id)),
        root,
        package,
        schema,
        code,
        expected,
        ordered,
        recode,
        restore,
    )
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ImeCandidateActionResult {
    pub message: String,
    pub resolved_code: String,
    pub needs_deploy: bool,
    pub previous_chain: Option<Vec<String>>,
}

/// Runs Android IME candidate actions (`pin_candidate`, `hide_candidate`, `replace_candidate`,
/// `restore_chain`) directly against the same dictionary overlay editor used by the App.
/// When `data_dir` is provided, binds the edit to the signed-in account in `app-state.json`
/// (or leaves it unowned when nobody is signed in), matching App edits.
#[allow(clippy::too_many_arguments)]
pub fn ime_candidate_word_action(
    root: &Path,
    data_dir: Option<&Path>,
    package: &str,
    schema: &str,
    action: &str,
    word: &str,
    code: &str,
    new_word: Option<&str>,
    new_code: Option<&str>,
    restore_words: Option<&[String]>,
) -> Result<ImeCandidateActionResult, CoreError> {
    let binding = data_dir.map(EditAccountBinding::Ime);
    let package = package.trim();
    let schema = schema.trim();
    let code_input = code.trim().to_ascii_lowercase();
    if package.is_empty() || schema.is_empty() || code_input.is_empty() {
        return Err(error("缺少方案或编码"));
    }

    if action == "restore_chain" {
        let target_words = restore_words.ok_or_else(|| error("缺少撤销数据"))?;
        let current = chain_words_local(root, package, schema, &code_input)?;
        edit_inner(
            binding,
            root,
            package,
            schema,
            &code_input,
            &current,
            target_words,
            None,
            false,
        )?;
        return Ok(ImeCandidateActionResult {
            message: "已撤销".into(),
            resolved_code: code_input,
            needs_deploy: true,
            previous_chain: None,
        });
    }

    let word = word.trim();
    if word.is_empty() {
        return Err(error("缺少候选词"));
    }

    let (resolved_code, words, first_overridden) =
        resolve_candidate_chain_local(root, package, schema, word, &code_input)?;

    match action {
        "pin_candidate" => {
            if words.first().map(String::as_str) == Some(word) {
                return Ok(ImeCandidateActionResult {
                    message: format!("「{word}」已在首位"),
                    resolved_code,
                    needs_deploy: first_overridden,
                    previous_chain: None,
                });
            }
            let mut ordered = Vec::with_capacity(words.len());
            ordered.push(word.to_owned());
            ordered.extend(words.iter().filter(|w| w.as_str() != word).cloned());
            edit_inner(
                binding,
                root,
                package,
                schema,
                &resolved_code,
                &words,
                &ordered,
                None,
                false,
            )?;
            Ok(ImeCandidateActionResult {
                message: format!("已置顶「{word}」"),
                resolved_code,
                needs_deploy: true,
                previous_chain: Some(words),
            })
        }
        "hide_candidate" => {
            let ordered: Vec<String> = words.iter().filter(|w| w.as_str() != word).cloned().collect();
            edit_inner(
                binding,
                root,
                package,
                schema,
                &resolved_code,
                &words,
                &ordered,
                None,
                false,
            )?;
            Ok(ImeCandidateActionResult {
                message: format!("已隐藏「{word}」"),
                resolved_code,
                needs_deploy: true,
                previous_chain: Some(words),
            })
        }
        "replace_candidate" => {
            let replacement = new_word.unwrap_or("").trim();
            let target_code = new_code.unwrap_or(&resolved_code).trim().to_ascii_lowercase();
            if replacement.is_empty() {
                return Err(error("请输入词条"));
            }
            if target_code.is_empty() {
                return Err(error("请输入编码"));
            }
            validate(replacement, &target_code)?;
            if target_code == resolved_code {
                if replacement == word {
                    return Ok(ImeCandidateActionResult {
                        message: format!("已保存「{replacement}」({target_code})"),
                        resolved_code: target_code,
                        needs_deploy: false,
                        previous_chain: None,
                    });
                }
                let mut ordered = Vec::with_capacity(words.len());
                for existing in &words {
                    if existing == word {
                        if !ordered.iter().any(|w| w == replacement) {
                            ordered.push(replacement.to_owned());
                        }
                    } else if existing != replacement {
                        ordered.push(existing.clone());
                    }
                }
                edit_inner(
                    binding,
                    root,
                    package,
                    schema,
                    &resolved_code,
                    &words,
                    &ordered,
                    None,
                    false,
                )?;
            } else {
                edit_inner(
                    binding,
                    root,
                    package,
                    schema,
                    &resolved_code,
                    &words,
                    &words,
                    Some((word, &target_code, replacement)),
                    false,
                )?;
            }
            Ok(ImeCandidateActionResult {
                message: format!("已更新「{replacement}」({target_code})"),
                resolved_code: target_code,
                needs_deploy: true,
                previous_chain: Some(words),
            })
        }
        _ => Err(error("不支持的词条操作")),
    }
}

fn chain_words_local(
    root: &Path,
    package: &str,
    schema: &str,
    code: &str,
) -> Result<Vec<String>, CoreError> {
    let runtime = runtime(root, package)?;
    let _lock = crate::runtime_materialize::lock_runtime(&runtime, true)?;
    let idx = index(&runtime, schema)?;
    Ok(chain(&idx.rows, code).iter().map(|r| r.word.clone()).collect())
}

fn resolve_candidate_chain_local(
    root: &Path,
    package: &str,
    schema: &str,
    word: &str,
    code: &str,
) -> Result<(String, Vec<String>, bool), CoreError> {
    let runtime = runtime(root, package)?;
    let _lock = crate::runtime_materialize::lock_runtime(&runtime, true)?;
    let idx = index(&runtime, schema)?;
    let exact = chain(&idx.rows, code);
    if exact.iter().any(|r| r.word == word) {
        let words = exact.iter().map(|r| r.word.clone()).collect();
        let first_overridden = exact.first().is_some_and(|r| r.overridden);
        return Ok((code.to_owned(), words, first_overridden));
    }
    let mut completions: Vec<String> = idx
        .rows
        .iter()
        .filter(|r| r.word == word && r.code.starts_with(code))
        .map(|r| r.code.clone())
        .collect();
    completions.dedup();
    let chosen = match completions.len() {
        1 => completions.remove(0),
        0 => return Err(error(format!("当前方案的可编辑词库中没有「{word}」"))),
        _ => return Err(error(format!("「{word}」对应多个编码，请输入完整编码后操作"))),
    };
    let rows = chain(&idx.rows, &chosen);
    let words = rows.iter().map(|r| r.word.clone()).collect();
    let first_overridden = rows.first().is_some_and(|r| r.overridden);
    Ok((chosen, words, first_overridden))
}

#[allow(clippy::too_many_arguments)]
fn edit_inner(
    account_binding: Option<EditAccountBinding<'_>>,
    root: &Path,
    package: &str,
    schema: &str,
    code: &str,
    expected: &[String],
    ordered: &[String],
    recode: Option<(&str, &str, &str)>,
    restore: bool,
) -> Result<(), CoreError> {
    let runtime = runtime(root, package)?;
    let _lock = crate::runtime_materialize::lock_runtime(&runtime, true)?;
    let dir = directory(&runtime, schema)?;
    let snapshot = read_pair(&dir)?;
    let overlay = Overlay::parse(&snapshot.0, &snapshot.1)?;
    let rows = index(&runtime, schema)?;
    let current = chain(&rows.rows, code);
    if !current.iter().map(|r| &r.word).eq(expected) {
        return Err(error("此编码的词条已变化，请刷新后重试"));
    }
    validate("word", code)?;
    let mut distinct = BTreeSet::new();
    for word in ordered {
        validate(word, code)?;
        if !distinct.insert(word) {
            return Err(error("同一编码下存在重复词条"));
        }
    }
    let mut affected = BTreeSet::from([code]);
    let mut chains = BTreeMap::new();
    if !restore {
        let words = ordered
            .iter()
            .filter(|word| !recode.is_some_and(|(old, _, _)| old == word.as_str()))
            .cloned()
            .collect::<Vec<_>>();
        if let Some((word, target, replacement)) = recode {
            validate(replacement, target)?;
            if target == code || !expected.iter().any(|w| w == word) {
                return Err(error("原词条或新编码无效"));
            }
            let mut target_chain: Vec<_> = chain(&rows.rows, target)
                .iter()
                .map(|r| r.word.clone())
                .collect();
            if !target_chain.iter().any(|w| w == replacement) {
                target_chain.push(replacement.into());
            }
            affected.insert(target);
            chains.insert(target, target_chain);
        }
        chains.insert(code, words);
    }
    let original = if snapshot.0.is_empty() {
        HEADER
    } else {
        &snapshot.0
    };
    let (_, body) = dictionary_header(original.as_bytes())?;
    let mut overrides = original[..original.len() - body.len()].to_owned();
    let mut removals = String::new();
    for (text, result) in [(body, &mut overrides), (snapshot.1.as_str(), &mut removals)] {
        for line in text.split_inclusive('\n') {
            if line.starts_with('#')
                || !line
                    .trim_end_matches(['\r', '\n'])
                    .split('\t')
                    .nth(1)
                    .is_some_and(|c| affected.contains(c))
            {
                result.push_str(line);
            }
        }
        if !result.is_empty() && !result.ends_with('\n') {
            result.push('\n');
        }
    }
    for (key, words) in chains {
        let mut hidden = overlay.removed.get(key).cloned().unwrap_or_default();
        if key == code {
            hidden.extend(expected.iter().cloned());
        }
        let mut weights: Vec<_> = chain(&rows.rows, key).iter().map(|r| &r.weight).collect();
        weights.sort_by(|a, b| {
            let score = |weight: &str| weight.trim_end_matches('%').parse::<f64>().unwrap_or(0.);
            score(b).total_cmp(&score(a))
        });
        for (i, word) in words.iter().enumerate() {
            hidden.remove(word);
            let weight = weights.get(i).map(|s| s.as_str()).unwrap_or("");
            overrides.push_str(&format!("{word}\t{key}\t{weight}\n"));
        }
        for word in hidden {
            removals.push_str(&format!("{word}\t{key}\n"));
        }
    }
    let edited = (
        if overrides == HEADER { "" } else { &overrides },
        removals.as_str(),
    );
    match account_binding {
        Some(EditAccountBinding::App(core, expected_account_id)) => {
            crate::account::dictionary_overlays::bind_edit(
                core,
                expected_account_id,
                package,
                schema,
                &dir,
                &snapshot,
                edited,
            )?;
        }
        Some(EditAccountBinding::Ime(data_dir)) => {
            crate::account::dictionary_overlays::bind_ime_edit(
                data_dir,
                package,
                schema,
                &dir,
                &snapshot,
                edited,
            )?;
        }
        None => {}
    }
    write_pair(&dir, &snapshot, overrides, removals)
}

pub(crate) fn projected_name(schema: &str) -> String {
    format!("keytao_editor_main_{schema}")
}

pub(crate) fn project(
    runtime: &Path,
    schema: &str,
    schema_bytes: &[u8],
    custom: &str,
    read: impl Fn(&str) -> Result<Vec<u8>, CoreError>,
) -> Result<Option<(String, BTreeMap<String, Vec<u8>>)>, CoreError> {
    if !path(runtime, DIRECTORY)?.is_dir() {
        return Ok(None);
    }
    let overlay = Overlay::load(runtime, schema)?;
    if overlay.is_empty() {
        return Ok(None);
    }
    let (namespace, primary, user_dictionary) = schema_dictionary(schema_bytes, custom, &read)?;
    let mut projection = Projection {
        overlay: &overlay,
        read,
        tables: BTreeMap::new(),
        names: BTreeMap::new(),
        visiting: BTreeSet::new(),
        prefix: projected_name(schema),
    };
    let name = projection.table(&primary, true)?;
    let mut patch = serde_json::json!({ format!("{namespace}/dictionary"): name });
    // Without an explicit user_dict librime derives its database name from dictionary.
    if user_dictionary.is_none() {
        patch[format!("{namespace}/user_dict")] = primary.into();
    }
    let updated =
        crate::managed_custom::set_patch(custom, "dictionary-editor", Some(&patch.to_string()))
            .map_err(error)?;
    Ok(Some((updated, projection.tables)))
}

struct Projection<'a, F> {
    overlay: &'a Overlay,
    read: F,
    tables: BTreeMap<String, Vec<u8>>,
    names: BTreeMap<String, String>,
    visiting: BTreeSet<String>,
    prefix: String,
}

impl<F: Fn(&str) -> Result<Vec<u8>, CoreError>> Projection<'_, F> {
    fn table(&mut self, name: &str, primary: bool) -> Result<String, CoreError> {
        if let Some(done) = self.names.get(name) {
            return Ok(done.clone());
        }
        if self.visiting.len() >= 64
            || !self.visiting.insert(name.into())
            || self.names.len() > 10_000
        {
            return Err(error("词库引用循环、层级过深或数量过多"));
        }
        let relative = format!("{name}.dict.yaml");
        crate::packages::validate_relative(&relative).map_err(error)?;
        let bytes = (self.read)(&relative)?;
        let (mut header, body) = dictionary_header(&bytes)?;
        let columns = Columns::new(&header)?;
        let mut changed = primary;
        let mut children = imports(&header)?;
        for child in &mut children {
            let projected = self.table(child, false)?;
            changed |= *child != projected;
            *child = projected;
        }
        let mut rows = String::new();
        if primary {
            for row in &self.overlay.rows {
                rows.push_str(&columns.encode(row)?);
            }
        }
        let mut comments = true;
        for line in body.split_inclusive('\n') {
            if comments && line.starts_with('#') {
                comments = line.trim_end_matches(['\r', '\n']) != "# no comment";
            } else if columns
                .entry(line)
                .is_some_and(|(word, code, _)| self.overlay.suppresses(word, code))
            {
                changed = true;
                continue;
            }
            rows.push_str(line);
        }
        let projected = if changed {
            let id = if primary {
                self.prefix.clone()
            } else {
                format!("keytao_editor_table_{}_{}", self.prefix, self.names.len())
            };
            header["name"] = Value::String(id.clone());
            if !children.is_empty() {
                header["import_tables"] = serde_yaml::to_value(children).map_err(error)?;
            }
            let output = format!(
                "---\n{}...\n{rows}",
                serde_yaml::to_string(&header).map_err(error)?
            );
            self.tables
                .insert(format!("{id}.dict.yaml"), output.into_bytes());
            id
        } else {
            name.into()
        };
        self.visiting.remove(name);
        self.names.insert(name.into(), projected.clone());
        Ok(projected)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sync_and_restore_preserve_manual_rows_and_check_snapshot() {
        let temp = tempfile::tempdir().unwrap();
        let run = temp.path().join("runtime/keytao");
        fs::create_dir_all(&run).unwrap();
        fs::write(
            run.join("keytao.schema.yaml"),
            "translator: {dictionary: base}\n",
        )
        .unwrap();
        fs::write(
            run.join("base.dict.yaml"),
            "name: base\nsort: original\n...\n甲\taa\n乙\taa\n",
        )
        .unwrap();
        let root = temp.path();
        let core = crate::tests::open_core(&root.join("state")).unwrap();
        let dir = directory(&run, "keytao").unwrap();
        let empty = (String::new(), String::new());
        let manual = (
            format!("{HEADER}# editorial note\n己\tbb\t5\n"),
            "# hidden words\n".into(),
        );
        replace_overlay_locked(&dir, &empty, &manual).unwrap();
        let words = ["甲", "乙"].map(String::from);
        edit(
            &core,
            None,
            root,
            "keytao",
            "keytao",
            "aa",
            &words,
            &words[1..],
            None,
            false,
        )
        .unwrap();
        assert!(replace_overlay_locked(&dir, &manual, &empty).is_err());
        let removed = browse_filtered(
            root,
            "keytao",
            "keytao",
            "",
            false,
            0,
            1,
            Some(REMOVE),
            true,
            false,
        )
        .unwrap();
        assert_eq!(removed.total, 1);
        assert_eq!(removed.rows[0].word, "甲");
        assert!(removed.tables.contains(&"base".into()));
        edit(
            &core,
            None,
            root,
            "keytao",
            "keytao",
            "aa",
            &words[1..],
            &[],
            None,
            true,
        )
        .unwrap();
        assert_eq!(read_pair(&dir).unwrap(), manual);
        let page =
            browse_filtered(root, "keytao", "keytao", "", false, 1, 1, None, false, true).unwrap();
        assert_eq!(page.total, 2);
        assert_eq!(page.rows[0].word, "乙");
    }

    #[test]
    fn built_in_variants_inherit_the_source_dictionary() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let runtime = root.join("runtime/builtin/keytao");
        fs::create_dir_all(&runtime).unwrap();
        fs::write(
            runtime.join("luna.schema.yaml"),
            "translator: {dictionary: luna}\nlayout:\n  __patch: a:/one\n  __patch: a:/two\n",
        )
        .unwrap();
        fs::write(
            runtime.join("simple.schema.yaml"),
            "__include: luna.schema:/\ntranslator: {prism: simple}\n",
        )
        .unwrap();
        fs::write(runtime.join("luna.dict.yaml"), "name: luna\n...\n月\tyue\n").unwrap();
        let page = browse(root, "builtin/keytao", "simple", "yue", true, 0, 10).unwrap();
        assert_eq!(page.rows[0].word, "月");
        assert_eq!(page.tables, ["luna"]);
    }

    #[test]
    fn ime_candidate_word_actions_pin_hide_restore_and_replace() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let runtime = root.join("runtime/keytao");
        fs::create_dir_all(&runtime).unwrap();
        fs::write(runtime.join("keytao.schema.yaml"), "translator: {dictionary: keytao}\n").unwrap();
        fs::write(
            runtime.join("keytao.dict.yaml"),
            "name: keytao\nsort: original\n...\n甲\taa\n乙\taa\n丙\taa\n丁\tbb\n",
        )
        .unwrap();

        // Pin 丙 to front of aa
        let pinned = ime_candidate_word_action(
            root, None, "keytao", "keytao", "pin_candidate", "丙", "aa", None, None, None,
        )
        .unwrap();
        assert!(pinned.needs_deploy);
        assert_eq!(pinned.previous_chain, Some(vec!["甲".into(), "乙".into(), "丙".into()]));
        assert_eq!(
            browse(root, "keytao", "keytao", "aa", true, 0, 10).unwrap().rows.iter().map(|r| r.word.as_str()).collect::<Vec<_>>(),
            vec!["丙", "甲", "乙"]
        );

        // Undo pin via restore_chain
        let undone = ime_candidate_word_action(
            root, None, "keytao", "keytao", "restore_chain", "", "aa", None, None, pinned.previous_chain.as_deref(),
        )
        .unwrap();
        assert!(undone.needs_deploy);
        assert_eq!(
            browse(root, "keytao", "keytao", "aa", true, 0, 10).unwrap().rows.iter().map(|r| r.word.as_str()).collect::<Vec<_>>(),
            vec!["甲", "乙", "丙"]
        );

        // Hide 乙 from aa, then undo
        let hidden = ime_candidate_word_action(
            root, None, "keytao", "keytao", "hide_candidate", "乙", "aa", None, None, None,
        )
        .unwrap();
        assert_eq!(
            browse(root, "keytao", "keytao", "aa", true, 0, 10).unwrap().rows.iter().map(|r| r.word.as_str()).collect::<Vec<_>>(),
            vec!["甲", "丙"]
        );
        ime_candidate_word_action(
            root, None, "keytao", "keytao", "restore_chain", "", "aa", None, None, hidden.previous_chain.as_deref(),
        )
        .unwrap();
        assert_eq!(
            browse(root, "keytao", "keytao", "aa", true, 0, 10).unwrap().rows.iter().map(|r| r.word.as_str()).collect::<Vec<_>>(),
            vec!["甲", "乙", "丙"]
        );

        // Replace same code (乙 -> 戊 on aa)
        ime_candidate_word_action(
            root, None, "keytao", "keytao", "replace_candidate", "乙", "aa", Some("戊"), Some("aa"), None,
        )
        .unwrap();
        assert_eq!(
            browse(root, "keytao", "keytao", "aa", true, 0, 10).unwrap().rows.iter().map(|r| r.word.as_str()).collect::<Vec<_>>(),
            vec!["甲", "戊", "丙"]
        );

        // Replace with recode (戊 on aa -> 己 on bb)
        ime_candidate_word_action(
            root, None, "keytao", "keytao", "replace_candidate", "戊", "aa", Some("己"), Some("bb"), None,
        )
        .unwrap();
        assert_eq!(
            browse(root, "keytao", "keytao", "aa", true, 0, 10).unwrap().rows.iter().map(|r| r.word.as_str()).collect::<Vec<_>>(),
            vec!["甲", "丙"]
        );
        assert_eq!(
            browse(root, "keytao", "keytao", "bb", true, 0, 10).unwrap().rows.iter().map(|r| r.word.as_str()).collect::<Vec<_>>(),
            vec!["丁", "己"]
        );
    }

    #[test]
    #[ignore = "requires the upstream KeyTao source dictionaries"]
    fn upstream_dictionary_browse_timing() {
        let source = PathBuf::from(std::env::var_os("KEYTAO_TEST_DICTIONARY_SOURCE").unwrap());
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let runtime = root.join("runtime/keytao");
        fs::create_dir_all(&runtime).unwrap();
        for entry in fs::read_dir(source).unwrap() {
            let entry = entry.unwrap();
            let name = entry.file_name();
            if name.to_string_lossy().ends_with(".dict.yaml") || name == "keytao.schema.yaml" {
                fs::copy(entry.path(), runtime.join(name)).unwrap();
            }
        }
        // Stable input metadata deliberately excludes files rewritten in the last two seconds.
        std::thread::sleep(std::time::Duration::from_secs(3));
        let start = std::time::Instant::now();
        let page = browse(root, "keytao", "keytao", "", false, 0, 40).unwrap();
        assert!(page.total > 100_000);
        let cold = start.elapsed();
        let start = std::time::Instant::now();
        let exact = browse(root, "keytao", "keytao", "bgx", true, 0, 40).unwrap();
        assert!(exact.rows.iter().any(|row| row.word == "不高兴"));
        let exact_time = start.elapsed();
        let start = std::time::Instant::now();
        let search = browse(root, "keytao", "keytao", "不高兴", false, 0, 40).unwrap();
        assert!(search.total > 0);
        eprintln!(
            "rows={} cold={cold:?} exact={exact_time:?} substring={:?}",
            page.total,
            start.elapsed()
        );
    }
}
