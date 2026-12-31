use crate::{Core, CoreError};
use keytao_core::runtime_log::AppOperation;
use serde::Serialize;
use std::{
    borrow::Cow,
    collections::{BTreeSet, HashMap, HashSet},
    fs,
    io::{BufRead, Write},
    path::{Component, Path, PathBuf},
    sync::{Arc, OnceLock},
    time::SystemTime,
};

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct UserWord {
    pub id: u32,
    pub word: String,
    pub code: String,
    pub weight: Option<String>,
    pub remove: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct UserWordComparison {
    pub entry: UserWord,
    pub status: String,
    pub words: Vec<String>,
    pub codes: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct UserWordMutation {
    pub already_exists: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct UserWordsReport {
    pub removed: Vec<UserWord>,
    pub conflicts: Vec<UserWordComparison>,
}

#[derive(Default)]
pub(crate) struct UserWordsState {
    reports: HashMap<String, Result<UserWordsReport, String>>,
    packages: HashMap<String, CachedPackage>,
}

#[derive(PartialEq, Eq)]
struct PackageFingerprint {
    length: u64,
    modified: Option<SystemTime>,
    metadata: Vec<u8>,
    #[cfg(unix)]
    identity: (u64, i64, i64),
}

struct CachedPackage {
    fingerprint: Option<PackageFingerprint>,
    data: Arc<PackageData>,
}

struct PackageData {
    user_name: Option<String>,
    template: Option<Vec<u8>>,
    main: Option<String>,
    index: OnceLock<Result<PackageIndex, String>>,
}

impl PackageData {
    fn user_name(&self) -> Result<&str, CoreError> {
        self.user_name
            .as_deref()
            .ok_or_else(|| CoreError::Other("该方案不支持自造词".into()))
    }

    fn user_template(&self) -> Result<Cow<'_, [u8]>, CoreError> {
        let user_name = self.user_name()?;
        Ok(match &self.template {
            Some(bytes) => Cow::Borrowed(bytes),
            None => Cow::Owned(
                format!("---\nname: {user_name}\nversion: \"1\"\nsort: original\n...\n")
                    .into_bytes(),
            ),
        })
    }
}

type DictionaryFiles = HashMap<String, Vec<u8>>;

impl PackageData {
    fn visit_stock_entries(
        &self,
        dictionaries: &DictionaryFiles,
        mut visit: impl FnMut(&str, &str),
    ) -> Result<(), CoreError> {
        let main = self.main.as_ref().ok_or_else(|| {
            CoreError::Other(
                "Stored package has no main dictionary; comparison is unavailable".into(),
            )
        })?;
        let mut remaining = vec![main.clone()];
        let mut visited = HashSet::new();
        while let Some(name) = remaining.pop() {
            if name.ends_with(".user") {
                continue;
            }
            let (path, bytes) = package_file(dictionaries, &name)?.ok_or_else(|| {
                CoreError::Other(format!("Imported package dictionary is missing: {name}"))
            })?;
            if !visited.insert(path) {
                continue;
            }
            let (yaml, body) = dictionary_header(bytes)?;
            remaining.extend(imports(&yaml));
            let columns = dictionary_columns(&yaml)?;
            let text = dictionary_column(&columns, "text")?;
            let code = dictionary_column(&columns, "code")?;
            for line in body.split_inclusive('\n') {
                if let Some(body) = entry_body(line) {
                    let mut fields = body.split('\t');
                    let (word, code) = if text < code {
                        (fields.nth(text), fields.nth(code - text - 1))
                    } else {
                        let value = fields.nth(code);
                        (fields.nth(text - code - 1), value)
                    };
                    if let (Some(word), Some(code)) = (word, code)
                        && !word.is_empty()
                        && !code.is_empty()
                    {
                        visit(word, code);
                    }
                }
            }
        }
        Ok(())
    }
}

struct StockMatches {
    by_word: HashMap<String, BTreeSet<String>>,
    by_code: HashMap<String, BTreeSet<String>>,
}

impl StockMatches {
    fn scan(
        package: &PackageData,
        dictionaries: &DictionaryFiles,
        entries: &[UserWord],
    ) -> Result<Self, CoreError> {
        let mut matches = Self {
            by_word: entries
                .iter()
                .filter(|entry| !entry.remove)
                .map(|entry| (entry.word.clone(), BTreeSet::new()))
                .collect(),
            by_code: entries
                .iter()
                .filter(|entry| !entry.remove)
                .map(|entry| (entry.code.clone(), BTreeSet::new()))
                .collect(),
        };
        package.visit_stock_entries(dictionaries, |word, code| {
            if let Some(codes) = matches.by_word.get_mut(word) {
                codes.insert(code.into());
            }
            if let Some(words) = matches.by_code.get_mut(code) {
                words.insert(word.into());
            }
        })?;
        Ok(matches)
    }

    fn compare(&self, entry: UserWord) -> UserWordComparison {
        let words = self
            .by_code
            .get(entry.code.as_str())
            .into_iter()
            .flatten()
            .map(String::as_str);
        let codes = self
            .by_word
            .get(entry.word.as_str())
            .into_iter()
            .flatten()
            .map(String::as_str);
        compare_stock(entry, words, codes)
    }
}

fn compare_stock<'a>(
    entry: UserWord,
    words: impl Iterator<Item = &'a str>,
    codes: impl Iterator<Item = &'a str>,
) -> UserWordComparison {
    if entry.remove {
        return UserWordComparison {
            entry,
            status: "removed".into(),
            words: Vec::new(),
            codes: Vec::new(),
        };
    }
    let words: Vec<_> = words
        .filter(|word| *word != entry.word)
        .map(String::from)
        .collect();
    let mut identical = false;
    let codes: Vec<_> = codes
        .filter(|code| {
            let same = *code == entry.code;
            identical |= same;
            !same
        })
        .map(String::from)
        .collect();
    let status = if identical {
        "identical"
    } else if !words.is_empty() {
        "code_taken"
    } else if !codes.is_empty() {
        "word_has_code"
    } else {
        "none"
    };
    UserWordComparison {
        entry,
        status: status.into(),
        words,
        codes,
    }
}

#[derive(Clone, Copy)]
struct EntryOffsets {
    word: u32,
    code: u32,
    end: u32,
}

impl EntryOffsets {
    fn entry(self, text: &str) -> (&str, &str) {
        (
            &text[self.word as usize..self.code as usize],
            &text[self.code as usize..self.end as usize],
        )
    }
}

#[derive(Default)]
struct PackageIndex {
    text: String,
    by_word: Vec<EntryOffsets>,
    by_code: Vec<u32>,
}

impl PackageIndex {
    fn build(package: &PackageData, dictionaries: &DictionaryFiles) -> Result<Self, CoreError> {
        AppOperation::run("build_user_words_index", || {
            let mut index = Self::default();
            package.visit_stock_entries(dictionaries, |word, code| index.push(word, code))?;
            index.finish();
            Ok(index)
        })
    }

    fn push(&mut self, word: &str, code: &str) {
        // The package store limits expanded files to 512 MiB.
        let start = self.text.len() as u32;
        self.text.push_str(word);
        let middle = self.text.len() as u32;
        self.text.push_str(code);
        self.by_word.push(EntryOffsets {
            word: start,
            code: middle,
            end: self.text.len() as u32,
        });
    }

    fn finish(&mut self) {
        self.by_word
            .sort_unstable_by(|left, right| left.entry(&self.text).cmp(&right.entry(&self.text)));
        self.by_word
            .dedup_by(|left, right| left.entry(&self.text) == right.entry(&self.text));
        self.by_code = (0..self.by_word.len() as u32).collect();
        self.by_code.sort_unstable_by(|&left, &right| {
            let (left_word, left_code) = self.by_word[left as usize].entry(&self.text);
            let (right_word, right_code) = self.by_word[right as usize].entry(&self.text);
            (left_code, left_word).cmp(&(right_code, right_word))
        });
        self.text.shrink_to_fit();
        self.by_word.shrink_to_fit();
    }

    fn codes_for_word(&self, word: &str) -> Vec<String> {
        let word_start = self
            .by_word
            .partition_point(|row| row.entry(&self.text).0 < word);
        let word_rows = &self.by_word[word_start..];
        let word_end = word_rows.partition_point(|row| row.entry(&self.text).0 == word);
        word_rows[..word_end]
            .iter()
            .map(|row| row.entry(&self.text).1.to_string())
            .collect()
    }

    fn compare(&self, entry: UserWord) -> UserWordComparison {
        let word_start = self
            .by_word
            .partition_point(|row| row.entry(&self.text).0 < entry.word.as_str());
        let word_rows = &self.by_word[word_start..];
        let word_end = word_rows.partition_point(|row| row.entry(&self.text).0 == entry.word);
        let code_start = self.by_code.partition_point(|&row| {
            self.by_word[row as usize].entry(&self.text).1 < entry.code.as_str()
        });
        let code_rows = &self.by_code[code_start..];
        let code_end = code_rows
            .partition_point(|&row| self.by_word[row as usize].entry(&self.text).1 == entry.code);
        let codes = word_rows[..word_end]
            .iter()
            .map(|row| row.entry(&self.text).1);
        let words = code_rows[..code_end]
            .iter()
            .map(|&row| self.by_word[row as usize].entry(&self.text).0);
        compare_stock(entry, words, codes)
    }
}

fn package_index<'a>(
    package: &'a PackageData,
    dictionaries: &DictionaryFiles,
) -> Result<&'a PackageIndex, CoreError> {
    package
        .index
        .get_or_init(|| {
            PackageIndex::build(package, dictionaries).map_err(|error| error.to_string())
        })
        .as_ref()
        .map_err(|error| CoreError::Other(error.clone()))
}

fn header(bytes: &[u8]) -> Result<serde_yaml::Value, CoreError> {
    dictionary_header(bytes).map(|(yaml, _)| yaml)
}

pub(crate) fn dictionary_header(bytes: &[u8]) -> Result<(serde_yaml::Value, &str), CoreError> {
    let text = std::str::from_utf8(bytes).map_err(|error| CoreError::Other(error.to_string()))?;
    let end = text
        .split_inclusive('\n')
        .scan(0, |offset, line| {
            *offset += line.len();
            Some((line_body(line).trim() == "...", *offset))
        })
        .find_map(|(end, offset)| end.then_some(offset))
        .unwrap_or(text.len());
    let yaml = serde_yaml::from_str(text[..end].trim_start_matches('\u{feff}'))
        .map_err(|error| CoreError::Other(error.to_string()))?;
    Ok((yaml, &text[end..]))
}

fn imports(header: &serde_yaml::Value) -> Vec<String> {
    header
        .get("import_tables")
        .and_then(|value| value.as_sequence())
        .map(|values| {
            values
                .iter()
                .filter_map(|value| value.as_str().map(String::from))
                .collect()
        })
        .unwrap_or_default()
}

fn safe_name(name: &str) -> bool {
    !name.is_empty()
        && !name.contains('\\')
        && !name.chars().any(char::is_whitespace)
        && Path::new(name)
            .components()
            .all(|component| matches!(component, Component::Normal(_)))
}

fn package_file<'a>(
    files: &'a DictionaryFiles,
    name: &str,
) -> Result<Option<(&'a String, &'a Vec<u8>)>, CoreError> {
    if let Some(entry) = files.get_key_value(name) {
        return Ok(Some(entry));
    }
    let suffix = format!("/{name}");
    let mut matches = files.iter().filter(|(path, _)| path.ends_with(&suffix));
    let found = matches.next();
    if matches.next().is_some() {
        return Err(CoreError::Other(format!(
            "Package dictionary path is ambiguous: {name}"
        )));
    }
    Ok(found)
}

fn package_data(
    state: &mut UserWordsState,
    core: &Core,
    scheme: &str,
) -> Result<Arc<PackageData>, CoreError> {
    Ok(load_package_data(state, core, scheme, PackageAccess::Metadata)?.0)
}

#[derive(Clone, Copy)]
enum PackageAccess {
    Support,
    Metadata,
    Scan,
    Index,
}

fn load_package_data(
    state: &mut UserWordsState,
    core: &Core,
    scheme: &str,
    access: PackageAccess,
) -> Result<(Arc<PackageData>, DictionaryFiles), CoreError> {
    let scheme = match scheme {
        "keytao-dz" | "keytao-bj" | "keytao-yjl" => "keytao",
        _ => scheme,
    };
    crate::scheme::validate_scheme_key(scheme).map_err(CoreError::Other)?;
    let store = crate::package_store::PackageStore::new(core);
    let path = store.package_path(scheme);
    for candidate in [&store.root(), &path] {
        if fs::symlink_metadata(candidate).is_ok_and(|meta| meta.file_type().is_symlink()) {
            return Err(CoreError::Other(
                "Stored package must not be a symlink".into(),
            ));
        }
    }
    let fingerprint = match fs::metadata(&path) {
        Ok(metadata) => {
            #[cfg(unix)]
            use std::os::unix::fs::MetadataExt;
            Some(PackageFingerprint {
                length: metadata.len(),
                modified: metadata.modified().ok(),
                metadata: match store.read_metadata_bytes(scheme) {
                    Ok(bytes) => bytes,
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => Vec::new(),
                    Err(error) => return Err(error.into()),
                },
                #[cfg(unix)]
                identity: (metadata.ino(), metadata.ctime(), metadata.ctime_nsec()),
            })
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(error.into()),
    };
    if state
        .packages
        .get(scheme)
        .is_some_and(|cached| cached.fingerprint != fingerprint)
    {
        state.packages.remove(scheme);
    }
    if let Some(cached) = state.packages.get(scheme).filter(|cached| match access {
        PackageAccess::Support | PackageAccess::Metadata => true,
        PackageAccess::Scan => false,
        PackageAccess::Index => cached.data.index.get().is_some(),
    }) {
        return Ok((cached.data.clone(), HashMap::new()));
    }
    let mut dictionaries = HashMap::new();
    let mut schemas = HashMap::new();
    if fingerprint.is_some() {
        let (files, _) = store.read_files(scheme)?;
        for (filename, content) in files {
            if !(filename.ends_with(".dict.yaml") || filename.ends_with(".schema.yaml")) {
                continue;
            }
            let mut bytes = Vec::new();
            if matches!(access, PackageAccess::Support) && filename.ends_with(".dict.yaml") {
                let mut reader = content.as_slice();
                loop {
                    let offset = bytes.len();
                    if reader.read_until(b'\n', &mut bytes)? == 0
                        || std::str::from_utf8(&bytes[offset..])
                            .is_ok_and(|line| line_body(line).trim() == "...")
                    {
                        break;
                    }
                }
            } else {
                bytes = content;
            }
            if let Some(name) = filename.strip_suffix(".dict.yaml") {
                dictionaries.insert(name.to_owned(), bytes);
            } else if let Some(name) = filename.strip_suffix(".schema.yaml") {
                schemas.insert(name.to_owned(), bytes);
            }
        }
    }
    let base = match scheme {
        "xmjd" | "xmjd-feiding" => "xmjd6",
        _ => scheme,
    };
    let mut candidates = Vec::new();
    if let Some((_, schema)) = package_file(&schemas, base)? {
        if let Some(name) = header(schema)?
            .get("translator")
            .and_then(|value| value.get("dictionary"))
            .and_then(|value| value.as_str())
        {
            candidates.push(name.to_owned());
        }
    }
    candidates.extend([format!("{base}.extended"), base.into()]);
    let mut main = None;
    for name in candidates {
        if package_file(&dictionaries, &name)?.is_some() {
            main = Some(name);
            break;
        }
    }
    let user_name = if let Some(name) = &main {
        imports(&header(package_file(&dictionaries, name)?.unwrap().1)?)
            .into_iter()
            .find(|name| name.ends_with(".user"))
    } else {
        None
    };
    let user_name = match user_name {
        Some(name) if name.contains('/') => {
            return Err(CoreError::Unsupported(
                "Nested user dictionary paths are not supported".into(),
            ));
        }
        Some(name) if safe_name(&name) => Some(name),
        Some(_) => {
            return Err(CoreError::Other(
                "Invalid user dictionary name in package".into(),
            ));
        }
        None if fingerprint.is_some() => None,
        None => fallback_dict(scheme)?.map(String::from),
    };
    let template = match &user_name {
        Some(name) => package_file(&dictionaries, name)?.map(|(_, bytes)| bytes.clone()),
        None => None,
    };
    let data = Arc::new(PackageData {
        user_name,
        template,
        main,
        index: OnceLock::new(),
    });
    if matches!(access, PackageAccess::Metadata | PackageAccess::Index) {
        state.packages.insert(
            scheme.into(),
            CachedPackage {
                fingerprint,
                data: data.clone(),
            },
        );
    }
    Ok((data, dictionaries))
}

pub(crate) fn supports_user_words(core: &Core, scheme: &str) -> Result<bool, CoreError> {
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    Ok(
        load_package_data(&mut state, core, scheme, PackageAccess::Support)?
            .0
            .user_name
            .is_some(),
    )
}

impl Core {
    pub fn release_user_words_stock_cache(&self) {
        crate::dictionary_editor::release_index();
        self.user_words
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .packages
            .clear();
    }
}

pub fn take_user_words_report(core: &Core, scheme: &str) -> Result<UserWordsReport, CoreError> {
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    state
        .reports
        .remove(scheme)
        .unwrap_or_else(|| Ok(UserWordsReport::default()))
        .map_err(CoreError::Other)
}

pub fn remember_reconciliation(core: &Core, scheme: &str, root: &Path, remove: bool) {
    let report = AppOperation::run("reconcile_user_words", || {
        reconcile_user_words(core, scheme, root, remove).map_err(|error| error.to_string())
    });
    core.user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .reports
        .insert(scheme.into(), report);
}

pub fn compare_user_words(
    core: &Core,
    scheme: &str,
    root: &Path,
) -> Result<Vec<UserWordComparison>, CoreError> {
    AppOperation::run("compare_user_words", || {
        compare_user_words_inner(core, scheme, root)
    })
}

fn compare_user_words_inner(
    core: &Core,
    scheme: &str,
    root: &Path,
) -> Result<Vec<UserWordComparison>, CoreError> {
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let (package, dictionaries) =
        load_package_data(&mut state, core, scheme, PackageAccess::Scan)?;
    if package.user_name.is_none() {
        return Ok(Vec::new());
    }
    let create = is_active_scheme(core, scheme, root);
    let path = user_path_no_create(core, &package, root);
    let missing = path
        .as_ref()
        .is_ok_and(|path| matches!(path.try_exists(), Ok(false)));
    let entries = path.and_then(|path| {
        if missing && !create {
            return if matches!(scheme, "keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl") {
                read_user_word_removals(root)
            } else {
                Ok(Vec::new())
            };
        }
        let bytes = if missing {
            package.user_template()?.into_owned()
        } else {
            fs::read(path)?
        };
        user_entries(&bytes, scheme, root)
    });
    // Validate the stock tables before creating a missing user dictionary.
    let mut matches = StockMatches::scan(
        &package,
        &dictionaries,
        entries.as_deref().unwrap_or_default(),
    )?;
    let entries = if missing && create {
        let path = ensure_user_path(core, &package, root)?;
        let current = user_entries(&fs::read(path)?, scheme, root)?;
        if entries.as_ref().ok() != Some(&current) {
            matches = StockMatches::scan(&package, &dictionaries, &current)?;
        }
        current
    } else {
        entries?
    };
    Ok(entries
        .into_iter()
        .map(|entry| matches.compare(entry))
        .collect())
}

pub fn lookup_user_word(
    core: &Core,
    scheme: &str,
    word: &str,
    code: &str,
) -> Result<UserWordComparison, CoreError> {
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let (package, dictionaries) =
        load_package_data(&mut state, core, scheme, PackageAccess::Index)?;
    package.user_name()?;
    Ok(package_index(&package, &dictionaries)?.compare(UserWord {
        id: 0,
        word: word.into(),
        code: code.into(),
        weight: None,
        remove: false,
    }))
}

pub fn search_stock_words(
    core: &Core,
    scheme: &str,
    query: &str,
) -> Result<Vec<UserWord>, CoreError> {
    require_keytao_scheme(scheme)?;
    let query = query.trim();
    if query.is_empty() {
        return Ok(Vec::new());
    }
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let (package, dictionaries) =
        load_package_data(&mut state, core, scheme, PackageAccess::Index)?;
    let index = package_index(&package, &dictionaries)?;
    Ok(index
        .by_word
        .iter()
        .map(|row| row.entry(&index.text))
        .filter(|(word, code)| word.contains(query) || code.contains(query))
        .take(100)
        .map(|(word, code)| UserWord {
            id: 0,
            word: word.into(),
            code: code.into(),
            weight: None,
            remove: false,
        })
        .collect())
}

pub(crate) fn lookup_scheme_word_codes(
    core: &Core,
    scheme: &str,
    root: Option<&Path>,
    candidates: &[String],
) -> Result<HashMap<String, Vec<String>>, CoreError> {
    let mut map: HashMap<String, Vec<String>> = HashMap::new();
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    if let Ok((package, dictionaries)) =
        load_package_data(&mut state, core, scheme, PackageAccess::Index)
        && let Ok(index) = package_index(&package, &dictionaries)
    {
        for word in candidates {
            let codes = index.codes_for_word(word);
            if !codes.is_empty() {
                map.insert(word.clone(), codes);
            }
        }
    }
    drop(state);

    if let Some(root_path) = root
        && let Ok(user_entries) = list_user_words(core, scheme, root_path)
    {
        let wanted: HashSet<&str> = candidates.iter().map(String::as_str).collect();
        for entry in user_entries {
            if entry.remove || !wanted.contains(entry.word.as_str()) {
                continue;
            }
            let list = map.entry(entry.word).or_default();
            if !list.contains(&entry.code) {
                list.push(entry.code);
            }
        }
    }

    Ok(map)
}

fn removable_reconcile_entries(entries: &[UserWord], matches: &StockMatches) -> Vec<UserWord> {
    let mut code_counts = HashMap::new();
    for entry in entries {
        *code_counts.entry(entry.code.as_str()).or_insert(0) += 1;
    }
    entries
        .iter()
        .filter(|entry| {
            code_counts[entry.code.as_str()] == 1
                && matches
                    .by_code
                    .get(entry.code.as_str())
                    .is_some_and(|words| words.len() == 1 && words.contains(&entry.word))
        })
        .cloned()
        .collect()
}

pub fn reconcile_user_words(
    core: &Core,
    scheme: &str,
    root: &Path,
    remove: bool,
) -> Result<UserWordsReport, CoreError> {
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let (package, dictionaries) =
        load_package_data(&mut state, core, scheme, PackageAccess::Scan)?;
    if package.user_name.is_none() || package.main.is_none() {
        return Ok(UserWordsReport::default());
    }
    let path = user_path_no_create(core, &package, root)?;
    if !path.try_exists()? {
        return Ok(UserWordsReport::default());
    }
    let initial_bytes = fs::read(&path);
    let dictionary = initial_bytes
        .as_deref()
        .map_err(|error| CoreError::Io(std::io::Error::new(error.kind(), error.to_string())))
        .and_then(Dictionary::parse);
    let entries = dictionary
        .as_ref()
        .map(Dictionary::entries)
        .unwrap_or_default();
    let mut matches = StockMatches::scan(&package, &dictionaries, &entries)?;
    let mut initial_bytes = initial_bytes?;
    let mut dictionary = dictionary?;
    let mut removed = if remove {
        removable_reconcile_entries(&entries, &matches)
    } else {
        Vec::new()
    };
    const MAX_RECONCILE_RETRIES: usize = 4;
    for attempt in 0..MAX_RECONCILE_RETRIES {
        if removed.is_empty() {
            break;
        }
        let lock = lock_user_words(lock_dir_for(&path))?;
        let fresh_bytes = match fs::read(&path) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Ok(UserWordsReport::default());
            }
            Err(error) => return Err(CoreError::Io(error)),
        };
        if fresh_bytes == initial_bytes {
            let ids: HashSet<usize> = removed.iter().map(|entry| entry.id as usize).collect();
            dictionary.lines = dictionary
                .lines
                .into_iter()
                .enumerate()
                .filter_map(|(id, line)| (!ids.contains(&id)).then_some(line))
                .collect();
            dictionary.write(&path, &lock)?;
            break;
        }
        if attempt + 1 < MAX_RECONCILE_RETRIES {
            // Release UserWordsLock before re-scanning stock dictionaries so the lock is never
            // held across a full stock scan.
            drop(lock);
            initial_bytes = fresh_bytes;
            dictionary = Dictionary::parse(&initial_bytes)?;
            let fresh_entries = dictionary.entries();
            matches = StockMatches::scan(&package, &dictionaries, &fresh_entries)?;
            removed = removable_reconcile_entries(&fresh_entries, &matches);
        } else {
            // Final attempt: compare against the already-scanned matches without re-scanning
            // stock tables under the lock.
            dictionary = Dictionary::parse(&fresh_bytes)?;
            let fresh_entries = dictionary.entries();
            removed = removable_reconcile_entries(&fresh_entries, &matches);
            if !removed.is_empty() {
                let ids: HashSet<usize> = removed.iter().map(|entry| entry.id as usize).collect();
                dictionary.lines = dictionary
                    .lines
                    .into_iter()
                    .enumerate()
                    .filter_map(|(id, line)| (!ids.contains(&id)).then_some(line))
                    .collect();
                dictionary.write(&path, &lock)?;
            }
        }
    }
    let conflicts = dictionary
        .entries()
        .into_iter()
        .map(|entry| matches.compare(entry))
        .filter(|comparison| matches!(comparison.status.as_str(), "code_taken" | "word_has_code"))
        .collect();
    Ok(UserWordsReport { removed, conflicts })
}

fn fallback_dict(scheme: &str) -> Result<Option<&'static str>, CoreError> {
    crate::scheme::validate_scheme_key(scheme).map_err(CoreError::Other)?;
    Ok(match scheme {
        "xmjd" | "xmjd-feiding" => Some("xmjd6.user"),
        "txjx" => Some("txjx.user"),
        "keydo" | "snow_jiandao" => None,
        _ => Some("keytao.user"),
    })
}

pub(crate) const USER_WORDS_LOCK_FILE: &str = ".keytao-user-words.lock";
const USER_WORDS_LOCK_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);
const QUICK_ADD_IME_LOCK_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(1);
const USER_WORDS_LOCK_RETRY_STEP: std::time::Duration = std::time::Duration::from_millis(10);
const USER_WORDS_LOCK_BUSY_MESSAGE: &str = "词库正被其他程序使用，请稍后重试";

/// Held exclusive file lock on `<dir>/.keytao-user-words.lock`.
///
/// Global lock order (never invert):
///   1. Bridge async lock (`state.install_lock` or `state.sync_lock`, never nested)
///   2. `core.user_words` in-process mutex
///   3. `runtime_materialize::lock_runtime(&runtime, ...)` (`.keytao-materialize.lock`)
///   4. `UserWordsLock` on control root (`root/.keytao-user-words.lock`)
///   5. `UserWordsLock` on runtime dir (`runtime/<pkg>/.keytao-user-words.lock`,
///      used only by non-KeyTao schemes with a root mirror and `apply_quick_add_to_runtime`)
///
/// For KeyTao schemes, App and IME write only the control root dictionary under
/// `UserWordsLock`; deployment (`runtime_materialize`) is the sole writer of
/// `runtime/<pkg>/keytao.user.dict.yaml` and `keytao.user.remove.txt`.
///
/// Inner read-modify-write helpers take `&UserWordsLock` so the type system
/// guarantees the lock is acquired once at the outer writer boundary before
/// reading and kept until the replacement file is persisted.
#[derive(Debug)]
pub(crate) struct UserWordsLock {
    _lease: fs::File,
    dir: PathBuf,
}

impl UserWordsLock {
    fn assert_covers(&self, path: &Path) {
        let parent = lock_dir_for(path);
        debug_assert_eq!(
            self.dir,
            parent,
            "UserWordsLock for {} does not cover {}",
            self.dir.display(),
            path.display()
        );
    }
}

fn lock_dir_for(path: &Path) -> &Path {
    path.parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."))
}

fn normalized_lock_dir(parent: &Path) -> PathBuf {
    if parent.as_os_str().is_empty() {
        PathBuf::from(".")
    } else {
        parent.to_path_buf()
    }
}

#[cfg(any(windows, test))]
fn is_windows_sharing_violation(raw_os_error: Option<i32>) -> bool {
    // Windows ERROR_SHARING_VIOLATION (32) when another process opened the lock file
    // without FILE_SHARE_WRITE.
    raw_os_error == Some(32)
}

fn is_busy_lock_error(error: &std::io::Error) -> bool {
    if error.kind() == std::io::ErrorKind::WouldBlock {
        return true;
    }
    #[cfg(windows)]
    if is_windows_sharing_violation(error.raw_os_error()) {
        return true;
    }
    false
}

pub(crate) fn lock_user_words(parent: &Path) -> Result<UserWordsLock, CoreError> {
    lock_user_words_with_timeout(parent, USER_WORDS_LOCK_TIMEOUT)
}

pub(crate) fn lock_user_words_with_timeout(
    parent: &Path,
    timeout: std::time::Duration,
) -> Result<UserWordsLock, CoreError> {
    lock_user_words_until(parent, std::time::Instant::now() + timeout)
}

pub(crate) fn lock_user_words_until(
    parent: &Path,
    deadline: std::time::Instant,
) -> Result<UserWordsLock, CoreError> {
    let lock_path = parent.join(USER_WORDS_LOCK_FILE);
    loop {
        match crate::package_fs::file_lease(&lock_path, false) {
            Ok(lease) => {
                return Ok(UserWordsLock {
                    _lease: lease,
                    dir: normalized_lock_dir(parent),
                });
            }
            Err(error) if is_busy_lock_error(&error) => {
                let now = std::time::Instant::now();
                if now >= deadline {
                    return Err(CoreError::Other(USER_WORDS_LOCK_BUSY_MESSAGE.into()));
                }
                std::thread::sleep((deadline - now).min(USER_WORDS_LOCK_RETRY_STEP));
            }
            Err(error) => return Err(CoreError::Io(error)),
        }
    }
}

#[cfg(any(target_os = "android", test))]
fn ignore_android_fchmod_error(error: &std::io::Error) -> bool {
    matches!(
        error.kind(),
        std::io::ErrorKind::PermissionDenied | std::io::ErrorKind::Unsupported
    )
}

fn copy_existing_permissions(source: &Path, target: &fs::File) -> std::io::Result<()> {
    let Ok(metadata) = fs::symlink_metadata(source) else {
        return Ok(());
    };
    if metadata.file_type().is_symlink() {
        return Ok(());
    }
    match target.set_permissions(metadata.permissions()) {
        Ok(()) => Ok(()),
        #[cfg(target_os = "android")]
        Err(error) if ignore_android_fchmod_error(&error) => Ok(()),
        Err(error) => Err(error),
    }
}

fn user_path_no_create(
    _core: &Core,
    package: &PackageData,
    root: &Path,
) -> Result<PathBuf, CoreError> {
    let user_name = package.user_name()?;
    let relative = format!("{user_name}.dict.yaml");
    let mut path = root.to_path_buf();
    for component in Path::new(&relative).components() {
        path.push(component);
        if fs::symlink_metadata(&path).is_ok_and(|meta| meta.file_type().is_symlink()) {
            return Err(CoreError::Other(
                "User dictionary must not be a symlink".into(),
            ));
        }
    }
    Ok(path)
}

fn ensure_user_path_locked(
    core: &Core,
    package: &PackageData,
    root: &Path,
    lock: &UserWordsLock,
) -> Result<PathBuf, CoreError> {
    let path = user_path_no_create(core, package, root)?;
    lock.assert_covers(&path);
    if !path.try_exists()? {
        let user_name = package.user_name()?;
        let parent = lock_dir_for(&path);
        fs::create_dir_all(parent)?;
        let bytes = package.user_template()?;
        Dictionary::parse(&bytes)?;
        if user_name == "keytao.user" {
            // A recreated dictionary cannot authorize deletions from an older instance.
            crate::account::invalidate_dictionary_bases(core, root)?;
        }
        let mut temporary = tempfile::NamedTempFile::new_in(parent)?;
        temporary.write_all(&bytes)?;
        temporary.as_file().sync_all()?;
        match crate::package_fs::persist_new_file(temporary, &path) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(CoreError::Io(error)),
        }
    }
    Ok(path)
}

fn ensure_user_path(
    core: &Core,
    package: &PackageData,
    root: &Path,
) -> Result<PathBuf, CoreError> {
    let path = user_path_no_create(core, package, root)?;
    if !path.try_exists()? {
        let parent = lock_dir_for(&path);
        fs::create_dir_all(parent)?;
        let lock = lock_user_words(parent)?;
        return ensure_user_path_locked(core, package, root, &lock);
    }
    Ok(path)
}

fn line_body(line: &str) -> &str {
    let body = line.strip_suffix('\n').unwrap_or(line);
    body.strip_suffix('\r').unwrap_or(body)
}

fn entry_body(line: &str) -> Option<&str> {
    let body = line_body(line);
    let trimmed = body.trim_start();
    (!trimmed.is_empty() && !trimmed.starts_with('#')).then_some(body)
}

pub(crate) fn dictionary_columns(yaml: &serde_yaml::Value) -> Result<Vec<String>, CoreError> {
    match yaml.get("columns") {
        Some(value) => value
            .as_sequence()
            .ok_or_else(|| CoreError::Other("Dictionary columns must be a list".into()))?
            .iter()
            .map(|value| {
                value.as_str().map(String::from).ok_or_else(|| {
                    CoreError::Other("Dictionary column names must be strings".into())
                })
            })
            .collect(),
        None => Ok(vec!["text".into(), "code".into(), "weight".into()]),
    }
}

fn dictionary_column(columns: &[String], name: &str) -> Result<usize, CoreError> {
    columns
        .iter()
        .position(|column| column == name)
        .ok_or_else(|| CoreError::Other(format!("Dictionary has no {name} column")))
}

fn validate_input(word: &str, code: &str, weight: Option<&str>) -> Result<(), CoreError> {
    if word.trim().is_empty() || word.contains(['\t', '\r', '\n']) {
        return Err(CoreError::Other(
            "Word must be nonempty and contain no tabs or newlines".into(),
        ));
    }
    if code.is_empty() || code.chars().any(char::is_whitespace) {
        return Err(CoreError::Other(
            "Code must be nonempty and contain no whitespace".into(),
        ));
    }
    if weight.is_some_and(|weight| weight.contains(['\t', '\r', '\n'])) {
        return Err(CoreError::Other(
            "Weight must contain no tabs or newlines".into(),
        ));
    }
    Ok(())
}

fn require_keytao_scheme(scheme: &str) -> Result<(), CoreError> {
    if !matches!(scheme, "keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl") {
        return Err(CoreError::Unsupported(
            "Stock word removal is only supported by KeyTao schemes".into(),
        ));
    }
    Ok(())
}

fn removals_path(root: &Path) -> Result<PathBuf, CoreError> {
    let path = root.join("keytao.user.remove.txt");
    if fs::symlink_metadata(&path).is_ok_and(|metadata| metadata.file_type().is_symlink()) {
        return Err(CoreError::Other(
            "User word removals must not be a symlink".into(),
        ));
    }
    Ok(path)
}

pub(crate) fn read_user_word_removals(root: &Path) -> Result<Vec<UserWord>, CoreError> {
    let source = match fs::read_to_string(removals_path(root)?) {
        Ok(source) => source,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.into()),
    };
    source
        .lines()
        .enumerate()
        .filter(|(_, line)| !line.is_empty())
        .map(|(id, line)| {
            let (word, code) = line
                .split_once('\t')
                .ok_or_else(|| CoreError::Other("Invalid user word removal format".into()))?;
            validate_input(word, code, None)?;
            Ok(UserWord {
                id: id
                    .try_into()
                    .map_err(|_| CoreError::Other("Too many user word removals".into()))?,
                word: word.into(),
                code: code.into(),
                weight: None,
                remove: true,
            })
        })
        .collect()
}

pub(crate) fn write_user_word_removals(
    root: &Path,
    entries: &[UserWord],
    lock: &UserWordsLock,
) -> Result<(), CoreError> {
    let path = removals_path(root)?;
    prepare_user_word_removals(root, &path, entries, lock)?
        .persist(&path)
        .map_err(|error| CoreError::Io(error.error))?;
    Ok(())
}

fn prepare_user_word_removals(
    root: &Path,
    path: &Path,
    entries: &[UserWord],
    lock: &UserWordsLock,
) -> Result<tempfile::NamedTempFile, CoreError> {
    lock.assert_covers(path);
    let mut removals = BTreeSet::new();
    for entry in entries {
        validate_input(&entry.word, &entry.code, None)?;
        if !entry.remove {
            return Err(CoreError::Other("Expected a user word removal".into()));
        }
        removals.insert((&entry.word, &entry.code));
    }
    fs::create_dir_all(root)?;
    let mut temporary = tempfile::NamedTempFile::new_in(root)?;
    copy_existing_permissions(path, temporary.as_file())?;
    for (word, code) in removals {
        writeln!(temporary, "{word}\t{code}")?;
    }
    temporary.as_file().sync_all()?;
    Ok(temporary)
}

pub fn set_user_word_removed(
    core: &Core,
    scheme: &str,
    root: &Path,
    word: &str,
    code: &str,
    remove: bool,
) -> Result<(), CoreError> {
    require_keytao_scheme(scheme)?;
    validate_input(word, code, None)?;
    removals_path(root)?;
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let package = package_data(&mut state, core, scheme)?;
    user_path_no_create(core, &package, root)?;
    fs::create_dir_all(root)?;
    let lock = lock_user_words(root)?;
    set_user_word_removed_locked(core, &mut state, scheme, root, &lock, word, code, remove)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn set_user_word_removed_locked(
    core: &Core,
    state: &mut UserWordsState,
    scheme: &str,
    root: &Path,
    lock: &UserWordsLock,
    word: &str,
    code: &str,
    remove: bool,
) -> Result<(), CoreError> {
    require_keytao_scheme(scheme)?;
    validate_input(word, code, None)?;
    let package = package_data(state, core, scheme)?;
    ensure_user_path_locked(core, &package, root, lock)?;
    let mut entries = read_user_word_removals(root)?;
    let exists = entries
        .iter()
        .any(|entry| entry.word == word && entry.code == code);
    if exists == remove {
        return Ok(());
    }
    if remove {
        crate::account::ensure_user_dictionary_imports(root).map_err(CoreError::Other)?;
        entries.push(UserWord {
            id: 0,
            word: word.into(),
            code: code.into(),
            weight: None,
            remove: true,
        });
    } else {
        entries.retain(|entry| entry.word != word || entry.code != code);
    }
    write_user_word_removals(root, &entries, lock)
}

struct Dictionary {
    lines: Vec<String>,
    data_start: usize,
    columns: Vec<String>,
    trailing_newline: bool,
}

impl Dictionary {
    fn parse(bytes: &[u8]) -> Result<Self, CoreError> {
        let source =
            std::str::from_utf8(bytes).map_err(|error| CoreError::Other(error.to_string()))?;
        let lines: Vec<String> = source.split_inclusive('\n').map(String::from).collect();
        let data_start = lines
            .iter()
            .position(|line| line_body(line).trim() == "...")
            .map_or(lines.len(), |end| end + 1);
        let header = lines[..data_start].concat();
        let yaml: serde_yaml::Value = serde_yaml::from_str(header.trim_start_matches('\u{feff}'))
            .map_err(|error| CoreError::Other(error.to_string()))?;
        let columns = dictionary_columns(&yaml)?;
        let document = Self {
            lines,
            data_start,
            columns,
            trailing_newline: source.ends_with('\n'),
        };
        document.column("text")?;
        document.column("code")?;
        Ok(document)
    }

    fn column(&self, name: &str) -> Result<usize, CoreError> {
        dictionary_column(&self.columns, name)
    }

    fn entries(&self) -> Vec<UserWord> {
        let text_column = self.column("text").unwrap();
        let code_column = self.column("code").unwrap();
        let weight_column = self.columns.iter().position(|column| column == "weight");
        self.lines
            .iter()
            .enumerate()
            .skip(self.data_start)
            .filter_map(|(id, line)| {
                let body = entry_body(line)?;
                let fields: Vec<&str> = body.split('\t').collect();
                let word = *fields.get(text_column)?;
                let code = *fields.get(code_column)?;
                if word.is_empty() || code.is_empty() {
                    return None;
                }
                Some(UserWord {
                    id: id.try_into().ok()?,
                    word: word.into(),
                    code: code.into(),
                    weight: weight_column
                        .and_then(|column| fields.get(column))
                        .filter(|value| !value.is_empty())
                        .map(|value| (*value).into()),
                    remove: false,
                })
            })
            .collect()
    }

    fn row(
        &self,
        original: Option<&str>,
        word: &str,
        code: &str,
        weight: Option<&str>,
        newline: &str,
    ) -> Result<String, CoreError> {
        let mut fields: Vec<String> = original
            .map(|line| line_body(line).split('\t').map(String::from).collect())
            .unwrap_or_default();
        let text_column = self.column("text")?;
        let code_column = self.column("code")?;
        let weight_column = self.columns.iter().position(|column| column == "weight");
        let width = (text_column.max(code_column) + 1)
            .max(weight.and(weight_column).map_or(0, |column| column + 1));
        fields.resize(fields.len().max(width), String::new());
        fields[text_column] = word.into();
        fields[code_column] = code.into();
        if let Some(column) = weight_column.filter(|column| *column < fields.len()) {
            fields[column] = weight.unwrap_or_default().into();
        }
        let ending = original
            .map(|line| {
                if line.ends_with("\r\n") {
                    "\r\n"
                } else if line.ends_with('\n') {
                    "\n"
                } else {
                    ""
                }
            })
            .unwrap_or(newline);
        let row = fields.join("\t");
        if row.trim_start().starts_with('#') {
            return Err(CoreError::Other(
                "The first dictionary column cannot begin with a comment marker".into(),
            ));
        }
        Ok(format!("{row}{ending}"))
    }

    fn newline(&self) -> &'static str {
        if self.lines.iter().any(|line| line.ends_with("\r\n")) {
            "\r\n"
        } else {
            "\n"
        }
    }

    fn append(
        &mut self,
        word: &str,
        code: &str,
        weight: Option<&str>,
        newline: &str,
    ) -> Result<(), CoreError> {
        let row = self.row(None, word, code, weight, newline)?;
        if self.lines.last().is_some_and(|line| !line.ends_with('\n')) {
            self.lines.push(newline.into());
        }
        if self.data_start == 0 || line_body(&self.lines[self.data_start - 1]).trim() != "..." {
            self.lines.push(format!("...{newline}"));
            self.data_start = self.lines.len();
        }
        self.lines.push(row);
        Ok(())
    }

    fn write(&self, path: &Path, lock: &UserWordsLock) -> Result<(), CoreError> {
        self.prepare_write(path, lock)?
            .persist(path)
            .map_err(|error| CoreError::Io(error.error))?;
        Ok(())
    }

    fn prepare_write(
        &self,
        path: &Path,
        lock: &UserWordsLock,
    ) -> Result<tempfile::NamedTempFile, CoreError> {
        lock.assert_covers(path);
        let parent = path
            .parent()
            .ok_or_else(|| CoreError::Other("Dictionary has no parent directory".into()))?;
        let mut temporary = tempfile::NamedTempFile::new_in(parent)?;
        copy_existing_permissions(path, temporary.as_file())?;
        for (index, line) in self.lines.iter().enumerate() {
            let line = if index + 1 == self.lines.len()
                && !self.trailing_newline
                && line.ends_with('\n')
            {
                line_body(line)
            } else {
                line
            };
            temporary.write_all(line.as_bytes())?;
        }
        temporary.as_file().sync_all()?;
        Ok(temporary)
    }
}

fn canonical_scheme(scheme: &str) -> &str {
    let scheme = scheme.strip_prefix("builtin/").unwrap_or(scheme);
    match scheme {
        "keytao-dz" | "keytao-bj" | "keytao-yjl" => "keytao",
        "xmjd-feiding" => "xmjd",
        _ => scheme,
    }
}

fn is_active_scheme(core: &Core, scheme: &str, root: &Path) -> bool {
    let active = keytao_core::RuntimeDirs::active_package_key(root)
        .or_else(|| core.state().active_scheme);
    let active = active.as_deref().unwrap_or("keytao");
    canonical_scheme(active) == canonical_scheme(scheme)
}

pub fn list_user_words(core: &Core, scheme: &str, root: &Path) -> Result<Vec<UserWord>, CoreError> {
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let create = is_active_scheme(core, scheme, root);
    read_user_words_locked_opt(core, &mut state, scheme, root, create).map(|(_, entries)| entries)
}

pub(crate) fn read_user_words_locked(
    core: &Core,
    state: &mut UserWordsState,
    scheme: &str,
    root: &Path,
) -> Result<(Vec<u8>, Vec<UserWord>), CoreError> {
    read_user_words_locked_opt(core, state, scheme, root, true)
}

fn read_user_words_locked_opt(
    core: &Core,
    state: &mut UserWordsState,
    scheme: &str,
    root: &Path,
    create: bool,
) -> Result<(Vec<u8>, Vec<UserWord>), CoreError> {
    let package = package_data(state, core, scheme)?;
    if package.user_name.is_none() {
        return Ok((Vec::new(), Vec::new()));
    }
    let path = if create {
        ensure_user_path(core, &package, root)?
    } else {
        user_path_no_create(core, &package, root)?
    };
    let content = match fs::read(&path) {
        Ok(content) => content,
        Err(error) if !create && error.kind() == std::io::ErrorKind::NotFound => {
            let entries = if matches!(scheme, "keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl")
            {
                read_user_word_removals(root)?
            } else {
                Vec::new()
            };
            return Ok((Vec::new(), entries));
        }
        Err(error) => return Err(CoreError::Io(error)),
    };
    let entries = user_entries(&content, scheme, root)?;
    Ok((content, entries))
}

fn user_entries(bytes: &[u8], scheme: &str, root: &Path) -> Result<Vec<UserWord>, CoreError> {
    let mut entries = Dictionary::parse(bytes)?.entries();
    if matches!(scheme, "keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl") {
        entries.extend(read_user_word_removals(root)?);
    }
    Ok(entries)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn apply_batch_locked<'a>(
    core: &Core,
    state: &mut UserWordsState,
    root: &Path,
    lock: &UserWordsLock,
    current: &[u8],
    mut markers: Vec<UserWord>,
    deletes: impl Iterator<Item = &'a UserWord>,
    adds: impl Iterator<Item = UserWord>,
) -> Result<(), CoreError> {
    let (marker_deletes, word_deletes): (Vec<_>, Vec<_>) = deletes.partition(|entry| entry.remove);
    let (marker_adds, word_adds): (Vec<_>, Vec<_>) = adds.partition(|entry| entry.remove);
    if marker_deletes.is_empty()
        && marker_adds.is_empty()
        && word_deletes.is_empty()
        && word_adds.is_empty()
    {
        return Ok(());
    }
    let package = package_data(state, core, "keytao")?;
    let path = user_path_no_create(core, &package, root)?;
    let words = if word_deletes.is_empty() && word_adds.is_empty() {
        None
    } else {
        let mut dictionary = if path == root.join(crate::account::USER_DICTIONARY) {
            Dictionary::parse(current)?
        } else {
            Dictionary::parse(&fs::read(&path)?)?
        };
        let mut entries: HashMap<_, _> = dictionary
            .entries()
            .into_iter()
            .map(|entry| (entry.id, (entry.word, entry.code)))
            .collect();
        let mut deleted = HashSet::new();
        for entry in word_deletes {
            if !entries
                .remove(&entry.id)
                .is_some_and(|(word, code)| word == entry.word && code == entry.code)
            {
                return Err(CoreError::Other("Stale user word; reload the list".into()));
            }
            deleted.insert(entry.id as usize);
        }
        let mut line_id = 0;
        dictionary.lines.retain(|_| {
            let keep = !deleted.contains(&line_id);
            line_id += 1;
            keep
        });
        let newline = dictionary.newline();
        let mut existing: HashSet<_> = entries.into_values().collect();
        let mut changed = !deleted.is_empty();
        for entry in word_adds {
            let weight = entry.weight.as_deref();
            validate_input(&entry.word, &entry.code, weight)?;
            if existing.insert((entry.word.clone(), entry.code.clone())) {
                dictionary.append(&entry.word, &entry.code, weight, newline)?;
                changed = true;
            }
        }
        changed
            .then(|| dictionary.prepare_write(&path, lock))
            .transpose()?
    };
    let markers = if marker_deletes.is_empty() && marker_adds.is_empty() {
        None
    } else {
        let path = removals_path(root)?;
        let deleted: HashSet<_> = marker_deletes
            .into_iter()
            .map(|entry| (entry.word.as_str(), entry.code.as_str()))
            .collect();
        markers.retain(|entry| !deleted.contains(&(entry.word.as_str(), entry.code.as_str())));
        markers.extend(marker_adds);
        Some((prepare_user_word_removals(root, &path, &markers, lock)?, path))
    };
    if let Some(words) = words {
        words
            .persist(&path)
            .map_err(|error| CoreError::Io(error.error))?;
    }
    if let Some((markers, path)) = markers {
        markers
            .persist(&path)
            .map_err(|error| CoreError::Io(error.error))?;
    }
    Ok(())
}

pub fn add_user_word(
    core: &Core,
    scheme: &str,
    root: &Path,
    word: &str,
    code: &str,
    weight: Option<String>,
) -> Result<UserWordMutation, CoreError> {
    validate_input(word, code, weight.as_deref())?;
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let package = package_data(&mut state, core, scheme)?;
    let path = user_path_no_create(core, &package, root)?;
    let parent = lock_dir_for(&path);
    fs::create_dir_all(parent)?;
    let lock = lock_user_words(parent)?;
    add_user_word_locked(core, &mut state, scheme, root, &lock, word, code, weight)
}

/// Apply only this quick-add operation to an existing, independently edited
/// runtime dictionary. The control-root dictionary remains the cloud sync source.
pub fn apply_quick_add_to_runtime(
    core: &Core,
    scheme: &str,
    root: &Path,
    package_key: &str,
    entries: &[(String, String)],
) -> Result<(), CoreError> {
    if entries.is_empty() {
        return Ok(());
    }
    let owner = package_key.strip_prefix("builtin/").unwrap_or(package_key);
    if scheme != owner
        && !(owner == "keytao" && matches!(scheme, "keytao-dz" | "keytao-bj" | "keytao-yjl"))
    {
        return Err(CoreError::Other("User dictionary package mismatch".into()));
    }
    let runtime = keytao_core::RuntimeDirs::isolated_user_data_dir(root, package_key)
        .ok_or_else(|| CoreError::Other("Invalid runtime package".into()))?;
    crate::packages::safe_path(root, &format!("runtime/{package_key}")).map_err(CoreError::Other)?;
    if !runtime.try_exists()? {
        return Ok(());
    }
    let name = {
        let mut state = core.user_words.lock().unwrap_or_else(|err| err.into_inner());
        let package = package_data(&mut state, core, scheme)?;
        format!("{}.dict.yaml", package.user_name()?)
    };
    let _runtime_lease = crate::runtime_materialize::lock_runtime(&runtime, true)?;
    let path = crate::packages::safe_path(&runtime, &name).map_err(CoreError::Other)?;
    let source = crate::packages::safe_path(root, &name).map_err(CoreError::Other)?;
    for file in [&path, &source] {
        match file.symlink_metadata() {
            Ok(metadata) if metadata.is_file() && !crate::package_fs::is_link(&metadata) => {}
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(err) => return Err(err.into()),
            _ => return Err(CoreError::Other("Invalid user dictionary file".into())),
        }
    }
    let lock = lock_user_words(&runtime)?;
    let previous = fs::read(&path)?;
    if name == crate::account::USER_DICTIONARY {
        // Unedited managed copies already follow the complete control dictionary at deploy.
        let manifest = crate::runtime_materialize::current_manifest(&runtime, package_key)?;
        if !manifest.user_owned.contains_key(&name)
            && !manifest.manually_edited(&name)
            && manifest.fingerprint(&name) == Some(&crate::packages::sha256_reader(&previous[..])?)
        {
            return Ok(());
        }
    }
    let mut requested: HashSet<_> = entries.iter().cloned().collect();
    let mut target = Dictionary::parse(&previous)?;
    for row in target.entries() {
        requested.remove(&(row.word, row.code));
    }
    if requested.is_empty() {
        return Ok(());
    }
    let mut changed = false;
    for row in Dictionary::parse(&fs::read(&source)?)?.entries() {
        let pair = (row.word, row.code);
        if requested.remove(&pair) {
            target.append(&pair.0, &pair.1, row.weight.as_deref(), target.newline())?;
            changed = true;
        }
    }
    if changed {
        let staged = target.prepare_write(&path, &lock)?;
        if fs::read(&path)? != previous {
            return Err(CoreError::Other("Runtime dictionary changed; retry deployment".into()));
        }
        staged.persist(&path).map_err(|error| CoreError::Io(error.error))?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn add_user_word_locked(
    core: &Core,
    state: &mut UserWordsState,
    scheme: &str,
    root: &Path,
    lock: &UserWordsLock,
    word: &str,
    code: &str,
    weight: Option<String>,
) -> Result<UserWordMutation, CoreError> {
    validate_input(word, code, weight.as_deref())?;
    let package = package_data(state, core, scheme)?;
    let path = ensure_user_path_locked(core, &package, root, lock)?;
    let mut dictionary = Dictionary::parse(&fs::read(&path)?)?;
    if matches!(scheme, "keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl") {
        crate::account::ensure_user_dictionary_imports(root).map_err(CoreError::Other)?;
    }
    if dictionary
        .entries()
        .iter()
        .any(|entry| entry.word == word && entry.code == code)
    {
        return Ok(UserWordMutation {
            already_exists: true,
        });
    }
    dictionary.append(word, code, weight.as_deref(), dictionary.newline())?;
    dictionary.write(&path, lock)?;
    Ok(UserWordMutation {
        already_exists: false,
    })
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct BatchAddUserWordsResult {
    pub added_count: usize,
    pub duplicate_count: usize,
    pub invalid_lines: Vec<String>,
    pub added_entries: Vec<UserWord>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedRimeDict {
    pub entries: Vec<(String, String, Option<String>)>,
    pub invalid_lines: Vec<String>,
    pub invalid_count: usize,
}

#[derive(Clone, Copy, Debug)]
struct DictColumnLayout {
    text: usize,
    code: usize,
    weight: Option<usize>,
    total: usize,
}

impl DictColumnLayout {
    fn default_layout() -> Self {
        Self {
            text: 0,
            code: 1,
            weight: Some(2),
            total: 3,
        }
    }

    fn from_header(yaml: &serde_yaml::Value) -> Result<Self, CoreError> {
        let Some(columns_value) = yaml.get("columns") else {
            return Ok(Self::default_layout());
        };
        let items = columns_value
            .as_sequence()
            .ok_or_else(|| CoreError::Other("词库表头 columns 必须为列名列表".into()))?;
        let mut names = Vec::with_capacity(items.len());
        for item in items {
            let name = item.as_str().ok_or_else(|| {
                CoreError::Other("词库表头 columns 中的列名必须为字符串".into())
            })?;
            names.push(name);
        }
        let text = names.iter().position(|&name| name == "text");
        let code = names.iter().position(|&name| name == "code");
        let (text, code) = match (text, code) {
            (Some(text), Some(code)) => (text, code),
            (None, None) => {
                return Err(CoreError::Other(
                    "词库表头 columns 缺少 text 和 code 列，无法导入".into(),
                ));
            }
            (None, Some(_)) => {
                return Err(CoreError::Other(
                    "词库表头 columns 缺少 text 列，无法导入".into(),
                ));
            }
            (Some(_), None) => {
                return Err(CoreError::Other(
                    "词库表头 columns 缺少 code 列，无法导入".into(),
                ));
            }
        };
        let weight = names.iter().position(|&name| name == "weight");
        Ok(Self {
            text,
            code,
            weight,
            total: names.len(),
        })
    }

    fn required_columns(self) -> usize {
        self.text.max(self.code) + 1
    }
}

fn is_rime_header_mapping(yaml: &serde_yaml::Value) -> bool {
    yaml.as_mapping().is_some_and(|map| {
        ["name", "version", "sort", "columns"]
            .iter()
            .any(|key| map.contains_key(serde_yaml::Value::String((*key).into())))
    })
}

fn parse_rime_dict_header(lines: &[&str]) -> Result<(DictColumnLayout, usize), CoreError> {
    let Some(first_content) = lines.iter().position(|line| {
        let trimmed = line.trim();
        !trimmed.is_empty() && !trimmed.starts_with('#')
    }) else {
        return Ok((DictColumnLayout::default_layout(), 0));
    };

    if lines[first_content].trim() == "---" {
        let Some(rel_end) = lines[first_content + 1..]
            .iter()
            .position(|line| line.trim() == "...")
        else {
            return Err(CoreError::Other("词库表头缺少结束标记 ...".into()));
        };
        let end = first_content + 1 + rel_end;
        let header_text = lines[first_content..end].join("\n");
        let yaml: serde_yaml::Value = serde_yaml::from_str(&header_text)
            .map_err(|error| CoreError::Other(format!("词库表头 YAML 格式无效：{error}")))?;
        if !yaml.is_null() && !yaml.is_mapping() {
            return Err(CoreError::Other("词库表头 YAML 格式无效".into()));
        }
        return Ok((DictColumnLayout::from_header(&yaml)?, end + 1));
    }

    if let Some(rel_end) = lines[first_content..]
        .iter()
        .position(|line| line.trim() == "...")
    {
        let end = first_content + rel_end;
        if end > first_content {
            let header_text = lines[first_content..end].join("\n");
            if let Ok(yaml) = serde_yaml::from_str::<serde_yaml::Value>(&header_text)
                && is_rime_header_mapping(&yaml)
            {
                return Ok((DictColumnLayout::from_header(&yaml)?, end + 1));
            }
        }
    }

    Ok((DictColumnLayout::default_layout(), 0))
}

/// Parses Rime dict text using the column order from an optional YAML header
/// (with or without leading `---`, terminated by `...`), defaulting to
/// `text, code, weight`. Respects blank lines, `#` comments, `# no comment`,
/// tab-separated rows, and the whitespace-separated fallback.
pub fn parse_rime_dict_text(text: &str) -> Result<ParsedRimeDict, CoreError> {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let raw_lines: Vec<&str> = text
        .lines()
        .map(|line| line.trim_end_matches('\r'))
        .collect();
    let (layout, data_start) = parse_rime_dict_header(&raw_lines)?;
    let required_cols = layout.required_columns();

    let mut entries = Vec::new();
    let mut invalid_lines = Vec::new();
    let mut invalid_count = 0usize;
    let mut comments = true;

    for (index, &line) in raw_lines.iter().enumerate().skip(data_start) {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if comments && trimmed.starts_with('#') {
            if trimmed == "# no comment" {
                comments = false;
            }
            continue;
        }
        let parsed = if line.contains('\t') {
            let parts: Vec<&str> = line.split('\t').collect();
            if parts.len() >= required_cols {
                let word = parts[layout.text].trim();
                let code = parts[layout.code].trim();
                let weight = layout
                    .weight
                    .and_then(|col| parts.get(col))
                    .map(|value| value.trim())
                    .filter(|value| !value.is_empty())
                    .map(str::to_owned);
                Some((word.to_owned(), code.to_owned(), weight))
            } else {
                None
            }
        } else {
            let parts: Vec<&str> = trimmed.split_whitespace().collect();
            if parts.len() >= required_cols && parts.len() <= layout.total {
                let word = parts[layout.text];
                let code = parts[layout.code];
                let weight = layout
                    .weight
                    .and_then(|col| parts.get(col))
                    .filter(|value| !value.is_empty())
                    .map(|value| (*value).to_owned());
                Some((word.to_owned(), code.to_owned(), weight))
            } else {
                None
            }
        };
        match parsed {
            Some((word, code, weight))
                if validate_input(&word, &code, weight.as_deref()).is_ok() =>
            {
                entries.push((word, code, weight));
            }
            _ => {
                invalid_count += 1;
                if invalid_lines.len() < 20 {
                    invalid_lines.push(format!("第 {} 行：{}", index + 1, trimmed));
                }
            }
        }
    }
    Ok(ParsedRimeDict {
        entries,
        invalid_lines,
        invalid_count,
    })
}

pub fn add_user_words_batch(
    core: &Core,
    scheme: &str,
    root: &Path,
    text: &str,
) -> Result<BatchAddUserWordsResult, CoreError> {
    let ParsedRimeDict {
        entries: parsed,
        invalid_lines,
        ..
    } = parse_rime_dict_text(text)?;
    if parsed.is_empty() {
        return Err(CoreError::Other(if invalid_lines.is_empty() {
            "未识别到可添加的词条，请按「词组<Tab>编码[<Tab>权重]」格式输入".into()
        } else {
            format!("未识别到有效词条（{}）", invalid_lines[0])
        }));
    }
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let package = package_data(&mut state, core, scheme)?;
    let path = user_path_no_create(core, &package, root)?;
    let parent = lock_dir_for(&path);
    fs::create_dir_all(parent)?;
    let lock = lock_user_words(parent)?;
    let path = ensure_user_path_locked(core, &package, root, &lock)?;
    let mut dictionary = Dictionary::parse(&fs::read(&path)?)?;
    if matches!(scheme, "keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl") {
        crate::account::ensure_user_dictionary_imports(root).map_err(CoreError::Other)?;
    }
    let mut existing: HashSet<(String, String)> = dictionary
        .entries()
        .into_iter()
        .map(|entry| (entry.word, entry.code))
        .collect();
    let newline = dictionary.newline().to_owned();
    let mut duplicate_count = 0usize;
    let mut added_entries = Vec::new();
    for (word, code, weight) in parsed {
        if !existing.insert((word.clone(), code.clone())) {
            duplicate_count += 1;
            continue;
        }
        dictionary.append(&word, &code, weight.as_deref(), &newline)?;
        added_entries.push(UserWord {
            id: 0,
            word,
            code,
            weight,
            remove: false,
        });
    }
    if !added_entries.is_empty() {
        dictionary.write(&path, &lock)?;
    }
    Ok(BatchAddUserWordsResult {
        added_count: added_entries.len(),
        duplicate_count,
        invalid_lines,
        added_entries,
    })
}

fn resolve_user_word_line(
    dictionary: &Dictionary,
    id: u32,
    expected_word: &str,
    expected_code: &str,
    expected_weight: Option<&str>,
    expected_remove: bool,
) -> Result<usize, CoreError> {
    let entries = dictionary.entries();
    let matches = |entry: &UserWord| {
        entry.word == expected_word
            && entry.code == expected_code
            && entry.weight.as_deref() == expected_weight
            && entry.remove == expected_remove
    };
    if let Some(entry) = entries
        .iter()
        .find(|entry| entry.id == id && matches(entry))
    {
        return Ok(entry.id as usize);
    }
    entries
        .iter()
        .filter(|entry| matches(entry))
        .min_by_key(|entry| (entry.id.abs_diff(id), entry.id))
        .map(|entry| entry.id as usize)
        .ok_or_else(|| CoreError::Other("Stale user word; reload the list".into()))
}

#[allow(clippy::too_many_arguments)]
pub fn update_user_word(
    core: &Core,
    scheme: &str,
    root: &Path,
    id: u32,
    expected_word: &str,
    expected_code: &str,
    expected_weight: Option<&str>,
    expected_remove: bool,
    word: &str,
    code: &str,
    weight: Option<String>,
) -> Result<UserWordMutation, CoreError> {
    validate_input(word, code, weight.as_deref())?;
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let package = package_data(&mut state, core, scheme)?;
    let path = user_path_no_create(core, &package, root)?;
    if !path.try_exists()? {
        return Err(CoreError::Other("Stale user word; reload the list".into()));
    }
    let lock = lock_user_words(lock_dir_for(&path))?;
    let content = match fs::read(&path) {
        Ok(content) => content,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Err(CoreError::Other("Stale user word; reload the list".into()));
        }
        Err(error) => return Err(CoreError::Io(error)),
    };
    let mut dictionary = Dictionary::parse(&content)?;
    let line = resolve_user_word_line(
        &dictionary,
        id,
        expected_word,
        expected_code,
        expected_weight,
        expected_remove,
    )?;
    dictionary.lines[line] = dictionary.row(
        Some(&dictionary.lines[line]),
        word,
        code,
        weight.as_deref(),
        "",
    )?;
    dictionary.write(&path, &lock)?;
    Ok(UserWordMutation {
        already_exists: false,
    })
}

#[allow(clippy::too_many_arguments)]
pub fn delete_user_word(
    core: &Core,
    scheme: &str,
    root: &Path,
    id: u32,
    expected_word: &str,
    expected_code: &str,
    expected_weight: Option<&str>,
    expected_remove: bool,
) -> Result<(), CoreError> {
    let mut state = core
        .user_words
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let package = package_data(&mut state, core, scheme)?;
    let path = user_path_no_create(core, &package, root)?;
    if !path.try_exists()? {
        return Err(CoreError::Other("Stale user word; reload the list".into()));
    }
    let lock = lock_user_words(lock_dir_for(&path))?;
    delete_user_word_locked(
        core,
        &mut state,
        scheme,
        root,
        &lock,
        id,
        expected_word,
        expected_code,
        expected_weight,
        expected_remove,
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn delete_user_word_locked(
    core: &Core,
    state: &mut UserWordsState,
    scheme: &str,
    root: &Path,
    lock: &UserWordsLock,
    id: u32,
    expected_word: &str,
    expected_code: &str,
    expected_weight: Option<&str>,
    expected_remove: bool,
) -> Result<(), CoreError> {
    let package = package_data(state, core, scheme)?;
    let path = user_path_no_create(core, &package, root)?;
    lock.assert_covers(&path);
    let content = match fs::read(&path) {
        Ok(content) => content,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Err(CoreError::Other("Stale user word; reload the list".into()));
        }
        Err(error) => return Err(CoreError::Io(error)),
    };
    let mut dictionary = Dictionary::parse(&content)?;
    let line = resolve_user_word_line(
        &dictionary,
        id,
        expected_word,
        expected_code,
        expected_weight,
        expected_remove,
    )?;
    dictionary.lines.remove(line);
    dictionary.write(&path, lock)?;
    Ok(())
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct QuickAddImeResult {
    pub word: String,
    pub code: String,
    pub already_exists: bool,
    pub message: String,
    pub needs_deploy: bool,
}

fn default_user_dict_bytes(name: &str) -> Vec<u8> {
    format!(
        "---\nname: {name}\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n"
    )
    .into_bytes()
}

fn reject_quick_add_symlink(path: &Path) -> Result<(), CoreError> {
    if fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_symlink()) {
        return Err(CoreError::Other("用户词典不能是符号链接".into()));
    }
    Ok(())
}

fn append_quick_add_file_locked(
    path: &Path,
    dict_name: &str,
    word: &str,
    code: &str,
    lock: &UserWordsLock,
) -> Result<bool, CoreError> {
    reject_quick_add_symlink(path)?;
    lock.assert_covers(path);
    let parent = lock_dir_for(path);
    if !path.try_exists()? {
        let bytes = default_user_dict_bytes(dict_name);
        Dictionary::parse(&bytes)?;
        let mut temporary = tempfile::NamedTempFile::new_in(parent)?;
        temporary.write_all(&bytes)?;
        temporary.as_file().sync_all()?;
        match crate::package_fs::persist_new_file(temporary, path) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(CoreError::Io(error)),
        }
    }
    let mut dictionary = Dictionary::parse(&fs::read(path)?)?;
    if dictionary
        .entries()
        .iter()
        .any(|entry| entry.word == word && entry.code == code)
    {
        return Ok(true);
    }
    dictionary.append(word, code, None, dictionary.newline())?;
    dictionary.write(path, lock)?;
    Ok(false)
}

fn restore_file_bytes_locked(path: &Path, bytes: &[u8], lock: &UserWordsLock) -> Result<(), CoreError> {
    lock.assert_covers(path);
    let parent = lock_dir_for(path);
    let mut temporary = tempfile::NamedTempFile::new_in(parent)?;
    copy_existing_permissions(path, temporary.as_file())?;
    temporary.write_all(bytes)?;
    temporary.as_file().sync_all()?;
    temporary
        .persist(path)
        .map_err(|error| CoreError::Io(error.error))?;
    Ok(())
}

/// Merge entries present only in a detached runtime `keytao.user.dict.yaml` into the
/// control-root dictionary under `UserWordsLock`, without altering any existing root line.
pub(crate) fn merge_runtime_user_dictionary_into_root(
    control_root: &Path,
    runtime_bytes: &[u8],
) -> Result<usize, CoreError> {
    let runtime_dict = match Dictionary::parse(runtime_bytes) {
        Ok(dict) => dict,
        Err(error) => {
            tracing::warn!(%error, "Skipping merge from unreadable runtime user dictionary before healing");
            return Ok(0);
        }
    };
    let runtime_entries = runtime_dict.entries();
    if runtime_entries.is_empty() {
        return Ok(0);
    }
    let root_path = control_root.join(crate::account::USER_DICTIONARY);
    reject_quick_add_symlink(&root_path)?;
    fs::create_dir_all(control_root)?;
    let lock = lock_user_words(control_root)?;
    if !root_path.try_exists()? {
        let bytes = default_user_dict_bytes("keytao.user");
        Dictionary::parse(&bytes)?;
        let mut temporary = tempfile::NamedTempFile::new_in(control_root)?;
        temporary.write_all(&bytes)?;
        temporary.as_file().sync_all()?;
        match crate::package_fs::persist_new_file(temporary, &root_path) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(CoreError::Io(error)),
        }
    }
    let mut root_dict = Dictionary::parse(&fs::read(&root_path)?)?;
    let mut existing: HashSet<(String, String)> = root_dict
        .entries()
        .into_iter()
        .map(|entry| (entry.word, entry.code))
        .collect();
    let newline = root_dict.newline().to_owned();
    let mut added = 0usize;
    for entry in runtime_entries {
        if validate_input(&entry.word, &entry.code, entry.weight.as_deref()).is_err() {
            continue;
        }
        if existing.insert((entry.word.clone(), entry.code.clone())) {
            root_dict.append(&entry.word, &entry.code, entry.weight.as_deref(), &newline)?;
            added += 1;
        }
    }
    if added > 0 {
        root_dict.write(&root_path, &lock)?;
    }
    Ok(added)
}

/// Merge entries present only in a detached runtime `keytao.user.remove.txt` into the
/// control-root removals file under `UserWordsLock`, preserving all existing root entries.
pub(crate) fn merge_runtime_removals_into_root(
    control_root: &Path,
    runtime_bytes: &[u8],
) -> Result<usize, CoreError> {
    let Ok(source) = std::str::from_utf8(runtime_bytes) else {
        tracing::warn!("Skipping merge from non-UTF-8 runtime removals file before healing");
        return Ok(0);
    };
    let mut incoming = Vec::new();
    for line in source.lines() {
        let body = line.trim_end_matches('\r');
        if body.is_empty() {
            continue;
        }
        if let Some((word, code)) = body.split_once('\t')
            && validate_input(word, code, None).is_ok()
        {
            incoming.push((word.to_owned(), code.to_owned()));
        }
    }
    if incoming.is_empty() {
        return Ok(0);
    }
    removals_path(control_root)?;
    fs::create_dir_all(control_root)?;
    let lock = lock_user_words(control_root)?;
    let mut existing = read_user_word_removals(control_root)?;
    let mut seen: HashSet<(String, String)> = existing
        .iter()
        .map(|entry| (entry.word.clone(), entry.code.clone()))
        .collect();
    let mut added = 0usize;
    for (word, code) in incoming {
        if seen.insert((word.clone(), code.clone())) {
            existing.push(UserWord {
                id: 0,
                word,
                code,
                weight: None,
                remove: true,
            });
            added += 1;
        }
    }
    if added > 0 {
        write_user_word_removals(control_root, &existing, &lock)?;
    }
    Ok(added)
}

/// Fast IME-side quick add used by the native mobile popup (e.g. `ozz`) without
/// requiring a full Flutter engine or overlay window permission.
///
/// For KeyTao schemes, only the control-root dictionary is written (under one
/// `UserWordsLock` with a 1 s limit); deployment copies it into `runtime/<pkg>`
/// or refreshes `libjd` so runtime never diverges into a `runtime_overrides`
/// fork. Non-KeyTao schemes with both root and runtime files lock `root -> runtime`
/// under one shared 1 s deadline and roll back root if the runtime write fails.
pub fn quick_add_ime_user_word(
    root: &Path,
    package_key: Option<&str>,
    schema_id: Option<&str>,
    word: &str,
    code: &str,
) -> Result<QuickAddImeResult, CoreError> {
    let word = word.trim();
    let code = code.trim().to_ascii_lowercase();
    validate_input(word, &code, None)?;

    let pkg = package_key
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.strip_prefix("builtin/").unwrap_or(s));
    let schema = schema_id.map(str::trim).filter(|s| !s.is_empty());

    let runtime_user_dir = keytao_core::RuntimeDirs::resolve(root, root)
        .map(|dirs| dirs.user_data_dir)
        .unwrap_or_else(|_| root.to_path_buf());

    let is_keytao = matches!(pkg, Some("keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl"))
        || matches!(schema, Some("keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl"))
        || (pkg.is_none() && schema.is_none());

    let (primary_file, secondary_runtime_file, dict_name, primary_is_root) = if is_keytao {
        let control_file = root.join(crate::account::USER_DICTIONARY);
        (control_file, None, "keytao.user".to_string(), true)
    } else {
        let mut candidate_files: Vec<PathBuf> = Vec::new();
        if let Some(s) = schema {
            candidate_files.push(runtime_user_dir.join(format!("{s}.user.dict.yaml")));
        }
        if let Some(p) = pkg {
            candidate_files.push(runtime_user_dir.join(format!("{p}.user.dict.yaml")));
        }
        let target = candidate_files
            .into_iter()
            .find(|p| p.is_file())
            .or_else(|| {
                fs::read_dir(&runtime_user_dir)
                    .ok()?
                    .flatten()
                    .map(|e| e.path())
                    .find(|p| {
                        p.is_file()
                            && p.file_name()
                                .and_then(|n| n.to_str())
                                .is_some_and(|n| n.ends_with(".user.dict.yaml"))
                    })
            })
            .unwrap_or_else(|| {
                let stem = schema.or(pkg).unwrap_or("custom");
                runtime_user_dir.join(format!("{stem}.user.dict.yaml"))
            });
        let dict_name = target
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.strip_suffix(".dict.yaml"))
            .unwrap_or("custom.user")
            .to_string();
        if runtime_user_dir != root
            && let Some(file_name) = target.file_name()
        {
            let control_mirror = root.join(file_name);
            if control_mirror.is_file() {
                (control_mirror, Some(target), dict_name, true)
            } else {
                (target, None, dict_name, false)
            }
        } else {
            (target, None, dict_name, runtime_user_dir == root)
        }
    };

    reject_quick_add_symlink(&primary_file)?;
    if let Some(rt_path) = &secondary_runtime_file {
        reject_quick_add_symlink(rt_path)?;
    }

    // Acquire locks in strict global order (control root -> runtime) with one shared 1 s deadline.
    // Never create a missing runtime directory while waiting: only control root may be created.
    let deadline = std::time::Instant::now() + QUICK_ADD_IME_LOCK_TIMEOUT;
    let primary_parent = lock_dir_for(&primary_file);
    if primary_is_root {
        fs::create_dir_all(primary_parent)?;
    }
    let primary_lock = lock_user_words_until(primary_parent, deadline)?;
    let secondary_lock = if let Some(rt_path) = &secondary_runtime_file {
        Some(lock_user_words_until(lock_dir_for(rt_path), deadline)?)
    } else {
        None
    };

    let primary_backup = if secondary_runtime_file.is_some() {
        Some(fs::read(&primary_file)?)
    } else {
        None
    };

    let already_exists =
        append_quick_add_file_locked(&primary_file, &dict_name, word, &code, &primary_lock)?;
    if is_keytao {
        let _ = crate::account::ensure_user_dictionary_imports(root);
    }

    if let (Some(rt_path), Some(rt_lock)) = (&secondary_runtime_file, &secondary_lock)
        && let Err(error) = append_quick_add_file_locked(rt_path, &dict_name, word, &code, rt_lock)
    {
        if let Some(previous) = &primary_backup
            && let Err(restore_error) =
                restore_file_bytes_locked(&primary_file, previous, &primary_lock)
        {
            tracing::warn!(
                %restore_error,
                path = %primary_file.display(),
                "Failed to roll back control-root user dictionary after runtime quick-add failure"
            );
        }
        return Err(error);
    }

    let needs_deploy = !already_exists;
    if !already_exists && !is_keytao {
        let _ = keytao_core::ReloadStamp::write(root);
    }
    let message = if already_exists {
        format!("「{word}」({code}) 已在用户词库中")
    } else {
        format!("已添加「{word}」({code})")
    };
    Ok(QuickAddImeResult {
        word: word.to_string(),
        code,
        already_exists,
        message,
        needs_deploy,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AppEnv, EventSink, Platform};
    use std::sync::Arc;

    struct Sink;
    impl EventSink for Sink {
        fn emit(&self, _: crate::CoreEvent) {}
    }

    fn fixture() -> (tempfile::TempDir, Arc<Core>) {
        let dir = tempfile::tempdir().unwrap();
        let core = Core::new(
            AppEnv {
                data_dir: dir.path().join("data"),
                cache_dir: dir.path().join("cache"),
                resource_dir: dir.path().join("resources"),
                app_version: "test".into(),
                platform: Platform::MacOs,
            },
            Arc::new(Sink),
        )
        .unwrap();
        (dir, core)
    }

    #[test]
    fn keytao_variants_share_the_same_user_dictionary() {
        let (dir, core) = fixture();
        let root = dir.path().join("rime");
        fs::create_dir_all(&root).unwrap();
        for name in ["keytao", "keytao-dz", "keytao-bj", "xmjd6"] {
            fs::write(
                root.join(format!("{name}.extended.dict.yaml")),
                format!("name: {name}.extended\nimport_tables:\n  - {name}.phrase\n"),
            )
            .unwrap();
        }
        add_user_word(&core, "keytao-dz", &root, "自造词", "zici", None).unwrap();
        for name in ["keytao", "keytao-dz", "keytao-bj", "xmjd6"] {
            let content =
                fs::read_to_string(root.join(format!("{name}.extended.dict.yaml"))).unwrap();
            assert_eq!(content.contains("- keytao.user"), name != "xmjd6");
        }
        let words = list_user_words(&core, "keytao-bj", &root).unwrap();
        assert_eq!(words.len(), 1);
        assert_eq!(words[0].word, "自造词");
        assert_eq!(list_user_words(&core, "keytao", &root).unwrap(), words);
        delete_user_word(
            &core,
            "keytao-bj",
            &root,
            words[0].id,
            "自造词",
            "zici",
            words[0].weight.as_deref(),
            words[0].remove,
        )
        .unwrap();
        assert!(list_user_words(&core, "keytao-dz", &root).unwrap().is_empty());
    }

    #[test]
    fn quick_add_preserves_manual_runtime_rows_and_projects_only_new_confirmed_words() {
        let (dir, core) = fixture();
        let root = dir.path();
        let sources = std::collections::BTreeMap::from([
            ("keytao.schema.yaml".into(), b"schema: {schema_id: keytao, name: KeyTao}\ntranslator: {dictionary: keytao.extended}\n".to_vec()),
            ("keytao.extended.dict.yaml".into(), b"---\nname: keytao.extended\nimport_tables: [keytao.user]\n...\n".to_vec()),
        ]);
        let materialize = || crate::runtime_materialize::prepare_runtime_for_test(
            root, Path::new(""), "keytao", sources.clone(), None, None,
        ).unwrap();
        add_user_word(&core, "keytao", root, "old", "aa", None).unwrap();
        materialize();
        let target = root.join("runtime/keytao/keytao.user.dict.yaml");
        let initial = fs::read(&target).unwrap();
        let add = |pairs: &[(&str, &str)]| {
            let pairs: Vec<_> = pairs.iter().map(|&(w, c)| (w.to_owned(), c.to_owned())).collect();
            apply_quick_add_to_runtime(&core, "keytao", root, "keytao", &pairs).unwrap();
        };
        add_user_word(&core, "keytao", root, "managed", "bb", None).unwrap();
        add(&[("managed", "bb")]);
        assert_eq!(fs::read(&target).unwrap(), initial);
        materialize();
        assert!(fs::read_to_string(&target).unwrap().contains("managed\tbb"));

        let manual = "# keep\r\n---\r\nname: keytao.user\r\ncolumns: [code, text, weight, note]\r\n...\r\ncc\tmanual\t8\tprivate";
        fs::write(&target, manual).unwrap();
        add_user_word(&core, "keytao", root, "fresh", "dd", Some("24".into())).unwrap();
        let before = fs::read(root.join(crate::account::USER_DICTIONARY)).unwrap();
        for _ in 0..2 {
            add(&[("fresh", "dd"), ("missing", "zz"), ("fresh", "dd")]);
            materialize();
            assert_eq!(fs::read_to_string(&target).unwrap(), format!("{manual}\r\ndd\tfresh\t24"));
        }
        assert_eq!(fs::read(root.join(crate::account::USER_DICTIONARY)).unwrap(), before);
    }

    #[test]
    fn quick_add_projects_non_keytao_tables_and_rejects_other_packages() {
        let (dir, core) = fixture();
        let root = dir.path();
        let runtime = root.join("runtime/txjx");
        fs::create_dir_all(&runtime).unwrap();
        let path = runtime.join("txjx.user.dict.yaml");
        let original = "---\nname: txjx.user\n...\nlocal\tab\n";
        fs::write(&path, original).unwrap();
        add_user_word(&core, "txjx", root, "fresh", "xy", None).unwrap();
        let entries = [("fresh".into(), "xy".into())];
        assert!(apply_quick_add_to_runtime(&core, "keytao", root, "txjx", &entries).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), original);
        apply_quick_add_to_runtime(&core, "txjx", root, "txjx", &entries).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), format!("{original}fresh\txy\n"));
        #[cfg(unix)]
        {
            let outside = dir.path().join("outside.dict.yaml");
            fs::rename(&path, &outside).unwrap();
            std::os::unix::fs::symlink(&outside, &path).unwrap();
            assert!(apply_quick_add_to_runtime(&core, "txjx", root, "txjx", &entries).is_err());
            assert_eq!(fs::read_to_string(outside).unwrap(), format!("{original}fresh\txy\n"));
        }
    }

    fn package(core: &Core, scheme: &str, files: &[(&str, &str)]) {
        let mut archive = zip::ZipWriter::new(std::io::Cursor::new(Vec::new()));
        for (name, text) in files {
            archive
                .start_file(*name, zip::write::SimpleFileOptions::default())
                .unwrap();
            archive.write_all(text.as_bytes()).unwrap();
        }
        let bytes = archive.finish().unwrap().into_inner();
        crate::packages::store_cloud_archive(core, scheme, Some("v1"), "official", None, &bytes, &core.env().data_dir).unwrap();
    }

    #[test]
    fn quick_add_ime_user_word_appends_and_deduplicates() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let runtime_dir = root.join("runtime/keytao");
        fs::create_dir_all(&runtime_dir).unwrap();
        fs::write(
            runtime_dir.join("keytao.extended.dict.yaml"),
            "---\nname: keytao.extended\nimport_tables:\n  - keytao.user\n...\n",
        )
        .unwrap();

        let first =
            quick_add_ime_user_word(root, Some("keytao"), Some("keytao"), "键道自造", "jdzz")
                .unwrap();
        assert!(!first.already_exists);
        assert_eq!(first.word, "键道自造");
        assert_eq!(first.code, "jdzz");
        let saved = fs::read_to_string(root.join(crate::account::USER_DICTIONARY)).unwrap();
        assert!(saved.contains("键道自造\tjdzz"));

        let dup =
            quick_add_ime_user_word(root, Some("keytao"), Some("keytao"), "键道自造", "JDZZ")
                .unwrap();
        assert!(dup.already_exists);
    }

    #[test]
    fn removal_file_is_plain_word_code_pairs_and_validated_without_lua() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("keytao.user.remove.txt");
        assert!(read_user_word_removals(dir.path()).unwrap().is_empty());
        fs::write(&path, "词语\tciyu\r\n恢复\thuif").unwrap();
        let entries = read_user_word_removals(dir.path()).unwrap();
        assert_eq!(entries.len(), 2);
        assert!(
            entries
                .iter()
                .all(|entry| entry.remove && entry.weight.is_none())
        );
        assert_eq!(
            (&entries[0].word[..], &entries[0].code[..]),
            ("词语", "ciyu")
        );
        let lock = lock_user_words(dir.path()).unwrap();
        write_user_word_removals(dir.path(), &[entries.clone(), entries].concat(), &lock).unwrap();
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            "恢复\thuif\n词语\tciyu\n"
        );
        for invalid in ["word", "word\t", "\tcode", "word\ta b", "word\tcode\t1"] {
            fs::write(&path, invalid).unwrap();
            assert!(read_user_word_removals(dir.path()).is_err(), "{invalid:?}");
        }
    }

    #[test]
    fn removals_coexist_with_personal_words_and_can_be_restored_across_variants() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables: [keytao.user, keytao.phrase]\n...\n",
                ),
                (
                    "keytao.phrase.dict.yaml",
                    "---\nname: keytao.phrase\n...\nother\txyz\n",
                ),
            ],
        );
        add_user_word(&core, "keytao", dir.path(), "shared", "abc", None).unwrap();
        let dictionary = dir.path().join("keytao.user.dict.yaml");
        let before = fs::read(&dictionary).unwrap();
        set_user_word_removed(&core, "keytao-dz", dir.path(), "shared", "abc", true).unwrap();
        set_user_word_removed(&core, "keytao-bj", dir.path(), "shared", "abc", true).unwrap();
        let entries = list_user_words(&core, "keytao-bj", dir.path()).unwrap();
        assert_eq!(entries.len(), 2);
        assert!(!entries[0].remove);
        assert!(entries[1].remove);
        assert_eq!(entries[0].word, entries[1].word);
        assert_eq!(entries[0].code, entries[1].code);
        assert_eq!(fs::read(&dictionary).unwrap(), before);
        let comparisons = compare_user_words(&core, "keytao", dir.path()).unwrap();
        assert_eq!(comparisons[1].status, "removed");
        assert!(
            reconcile_user_words(&core, "keytao", dir.path(), true)
                .unwrap()
                .removed
                .is_empty()
        );
        assert_eq!(read_user_word_removals(dir.path()).unwrap().len(), 1);
        set_user_word_removed(&core, "keytao", dir.path(), "shared", "abc", false).unwrap();
        assert_eq!(
            list_user_words(&core, "keytao-dz", dir.path())
                .unwrap()
                .len(),
            1
        );
        assert_eq!(fs::read(&dictionary).unwrap(), before);
        assert_eq!(
            fs::read_to_string(dir.path().join("keytao.user.remove.txt")).unwrap(),
            ""
        );
    }

    #[test]
    fn removals_are_keytao_only_and_reject_invalid_input_without_writing() {
        let (dir, core) = fixture();
        for scheme in ["xmjd", "xmjd-feiding", "txjx", "local-example", "../keytao"] {
            assert!(set_user_word_removed(&core, scheme, dir.path(), "word", "abc", true).is_err());
        }
        for (word, code) in [("", "abc"), ("a\tb", "abc"), ("word", "a b")] {
            assert!(set_user_word_removed(&core, "keytao", dir.path(), word, code, true).is_err());
        }
        assert!(!dir.path().join("keytao.user.remove.txt").exists());
        assert!(!dir.path().join("keytao.user.dict.yaml").exists());
    }

    #[test]
    fn stock_search_uses_the_package_index_and_excludes_user_dictionary() {
        let (_dir, core) = fixture();
        let mut table = "---\nname: keytao.phrase\n...\n".to_owned();
        for row in (0..105).rev() {
            table.push_str(&format!("word{row:03}\tcode{row:03}\n"));
        }
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables: [keytao.user, keytao.phrase]\n...\n",
                ),
                ("keytao.phrase.dict.yaml", &table),
                (
                    "keytao.user.dict.yaml",
                    "---\nname: keytao.user\n...\npersonal\tprivate\n",
                ),
            ],
        );
        let entries = search_stock_words(&core, "keytao-dz", "word").unwrap();
        assert_eq!(entries.len(), 100);
        assert_eq!(entries.first().unwrap().word, "word000");
        assert_eq!(entries.last().unwrap().word, "word099");
        assert!(entries.iter().all(|entry| !entry.remove));
        assert_eq!(
            search_stock_words(&core, "keytao-bj", "code104").unwrap()[0].word,
            "word104"
        );
        assert!(
            search_stock_words(&core, "keytao", "personal")
                .unwrap()
                .is_empty()
        );
        assert!(search_stock_words(&core, "keytao", " ").unwrap().is_empty());
        assert!(search_stock_words(&core, "xmjd", "word").is_err());
    }

    #[test]
    fn reconciliation_and_comparison_match_lookup_without_caching_stock_entries() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables: [keytao.user, stock, extra]\n...\n",
                ),
                (
                    "nested/stock.dict.yaml",
                    "\u{feff}---\r\nname: stock\r\ncolumns: [code, weight, text]\r\n...\r\n  # comment\r\nab\t8\t目标\r\naz\t2\t目标\r\nab\t\talpha\r\nab\t\t\r\nsolo\t1\tunique",
                ),
                (
                    "extra.dict.yaml",
                    "---\nname: extra\nimport_tables: [nested/stock]\n...\n目标\tab\nthird\txaby\n",
                ),
            ],
        );
        fs::write(
            dir.path().join("keytao.user.dict.yaml"),
            "---\nname: keytao.user\n...\nunique\tsolo\n目标\tab\nnew\tab\n目标\tnew\n",
        )
        .unwrap();
        remember_reconciliation(&core, "keytao", dir.path(), true);
        let report = take_user_words_report(&core, "keytao").unwrap();
        assert_eq!(report.removed[0].word, "unique");
        assert!(core.user_words.lock().unwrap().packages.is_empty());

        let comparisons = compare_user_words(&core, "keytao-bj", dir.path()).unwrap();
        assert!(core.user_words.lock().unwrap().packages.is_empty());
        assert_eq!(comparisons[0].entry.id, 3);
        assert_eq!(comparisons[0].words, ["alpha"]);
        assert_eq!(comparisons[0].codes, ["az"]);
        assert_eq!(report.conflicts, comparisons[1..]);
        for mut comparison in comparisons {
            comparison.entry.id = 0;
            assert_eq!(
                lookup_user_word(
                    &core,
                    "keytao-dz",
                    &comparison.entry.word,
                    &comparison.entry.code
                )
                .unwrap(),
                comparison
            );
        }
        let results = search_stock_words(&core, "keytao", " ab ").unwrap();
        assert_eq!(
            results
                .iter()
                .map(|entry| entry.word.as_str())
                .collect::<Vec<_>>(),
            ["alpha", "third", "目标"]
        );
    }

    #[cfg(unix)]
    #[test]
    fn removal_file_rejects_symlinks() {
        let (dir, core) = fixture();
        let outside = dir.path().join("outside.txt");
        fs::write(&outside, "outside\tabc\n").unwrap();
        std::os::unix::fs::symlink(&outside, dir.path().join("keytao.user.remove.txt")).unwrap();
        assert!(set_user_word_removed(&core, "keytao", dir.path(), "word", "xyz", true).is_err());
        assert!(read_user_word_removals(dir.path()).is_err());
        assert_eq!(fs::read_to_string(outside).unwrap(), "outside\tabc\n");
    }

    #[test]
    fn header_only_main_dictionary_supports_comparison() {
        for scheme in ["xmjd", "xmjd-feiding"] {
            let (dir, core) = fixture();
            core.update_state(|state| state.active_scheme = Some(scheme.into()))
                .unwrap();
            package(
                &core,
                scheme,
                &[
                    (
                        "xmjd6.extended.dict.yaml",
                        "---\nname: xmjd6.extended\nsort: original\nimport_tables: [xmjd6.user, xmjd6.phrase]\n",
                    ),
                    (
                        "xmjd6.user.dict.yaml",
                        "---\nname: xmjd6.user\n...\nofficial\tabc\ncustom\tfresh\n",
                    ),
                    (
                        "xmjd6.phrase.dict.yaml",
                        "---\nname: xmjd6.phrase\n...\nofficial\tabc\n",
                    ),
                ],
            );
            let comparisons = compare_user_words(&core, scheme, dir.path()).unwrap();
            assert_eq!(comparisons.len(), 2);
            assert_eq!(comparisons[0].status, "identical");
            assert_eq!(comparisons[1].status, "none");
            assert_eq!(
                lookup_user_word(&core, scheme, "official", "abc")
                    .unwrap()
                    .status,
                "identical"
            );
            assert_eq!(
                reconcile_user_words(&core, scheme, dir.path(), true)
                    .unwrap()
                    .removed,
                [comparisons[0].entry.clone()]
            );
        }
    }

    #[test]
    fn header_only_user_dictionary_adds_separator_without_changing_header() {
        for (original, newline) in [
            (
                "# keep\n---\nname: keytao.user\ncolumns: [code, text, weight, note]\n",
                "\n",
            ),
            (
                "\u{feff}# keep\r\n---\r\nname: keytao.user\r\ncolumns: [code, text, weight, note]",
                "\r\n",
            ),
        ] {
            let (dir, core) = fixture();
            package(
                &core,
                "keytao",
                &[
                    (
                        "keytao.extended.dict.yaml",
                        "---\nname: keytao.extended\nimport_tables: [keytao.user]\n...\n",
                    ),
                    ("keytao.user.dict.yaml", original),
                ],
            );
            let path = dir.path().join("keytao.user.dict.yaml");
            assert!(
                list_user_words(&core, "keytao", dir.path())
                    .unwrap()
                    .is_empty()
            );
            assert_eq!(fs::read(&path).unwrap(), original.as_bytes());
            add_user_word(&core, "keytao", dir.path(), "新增", "abc", Some("8".into())).unwrap();
            let boundary = if original.ends_with('\n') {
                ""
            } else {
                newline
            };
            let ending = if original.ends_with('\n') {
                newline
            } else {
                ""
            };
            assert_eq!(
                fs::read(&path).unwrap(),
                format!("{original}{boundary}...{newline}abc\t新增\t8{ending}").as_bytes()
            );
            let entries = list_user_words(&core, "keytao", dir.path()).unwrap();
            assert_eq!(entries.len(), 1);
            assert_eq!(entries[0].word, "新增");
            assert_eq!(entries[0].code, "abc");
        }
    }

    #[test]
    fn reconciliation_preserves_identical_row_with_shared_package_code() {
        let (dir, core) = fixture();
        package(
            &core,
            "xmjd",
            &[
                (
                    "xmjd6.extended.dict.yaml",
                    "---\nname: xmjd6.extended\nsort: original\nimport_tables: [xmjd6.user, xmjd6.phrase]\n...\n",
                ),
                (
                    "xmjd6.phrase.dict.yaml",
                    "---\nname: xmjd6.phrase\n...\n林抠抠\tlkk\n洛可可\tlkk\n",
                ),
            ],
        );
        let path = dir.path().join("xmjd6.user.dict.yaml");
        let original = "---\nname: xmjd6.user\nsort: original\n...\n洛可可\tlkk\n";
        fs::write(&path, original).unwrap();

        let report = reconcile_user_words(&core, "xmjd", dir.path(), true).unwrap();
        assert!(report.removed.is_empty());
        assert_eq!(fs::read(&path).unwrap(), original.as_bytes());
        let comparisons = compare_user_words(&core, "xmjd", dir.path()).unwrap();
        assert_eq!(comparisons.len(), 1);
        assert_eq!(comparisons[0].entry.word, "洛可可");
        assert_eq!(comparisons[0].entry.code, "lkk");
        assert_eq!(comparisons[0].status, "identical");
        assert_eq!(comparisons[0].words, ["林抠抠"]);
    }

    #[test]
    fn reconciliation_preserves_identical_rows_with_shared_codes() {
        let (dir, core) = fixture();
        package(
            &core,
            "xmjd",
            &[
                (
                    "xmjd6.extended.dict.yaml",
                    "---\nname: xmjd6.extended\nsort: original\nimport_tables: [xmjd6.user, xmjd6.phrase]\n...\n",
                ),
                (
                    "xmjd6.phrase.dict.yaml",
                    "---\nname: xmjd6.phrase\n...\n洛可可\tlkk\nunique\txyz\n",
                ),
            ],
        );
        let path = dir.path().join("xmjd6.user.dict.yaml");
        let original = "---\nname: xmjd6.user\nsort: original\n...\n洛可可\tlkk\n林抠抠\tlkk\n";
        fs::write(&path, original).unwrap();
        assert!(reconcile_user_words(&core, "xmjd", dir.path(), true)
            .unwrap()
            .removed
            .is_empty());
        assert_eq!(fs::read(&path).unwrap(), original.as_bytes());
        assert_eq!(
            compare_user_words(&core, "xmjd", dir.path()).unwrap()[0].status,
            "identical"
        );
        fs::write(&path, format!("{original}unique\txyz\n")).unwrap();
        let report = reconcile_user_words(&core, "xmjd", dir.path(), true).unwrap();
        assert_eq!(report.removed.len(), 1);
        assert_eq!(report.removed[0].word, "unique");
        assert_eq!(fs::read(&path).unwrap(), original.as_bytes());
    }

    #[test]
    fn stale_delete_preserves_shifted_dictionary() {
        let (dir, core) = fixture();
        let path = dir.path().join("keytao.user.dict.yaml");
        let header = "---\nname: keytao.user\n...\n";
        fs::write(&path, format!("{header}old\tabc\nother\txyz\n")).unwrap();
        let entry = list_user_words(&core, "keytao", dir.path())
            .unwrap()
            .remove(0);

        // Inserted line before the target moves its id: delete finds the nearest full match.
        for inserted in ["other\tabc", "old\txyz"] {
            let shifted = format!("{header}{inserted}\nold\tabc\nother\txyz\n");
            fs::write(&path, &shifted).unwrap();
            delete_user_word(
                &core,
                "keytao",
                dir.path(),
                entry.id,
                &entry.word,
                &entry.code,
                entry.weight.as_deref(),
                entry.remove,
            )
            .unwrap();
            assert_eq!(
                fs::read_to_string(&path).unwrap(),
                format!("{header}{inserted}\nother\txyz\n")
            );
        }

        // Removed line before the target moves its id down: delete finds it without touching another weight.
        fs::write(
            &path,
            format!("{header}first\taaa\nsame\tcc\t100\nsame\tcc\t200\n"),
        )
        .unwrap();
        let listed = list_user_words(&core, "keytao", dir.path()).unwrap();
        let w100 = &listed[1];
        fs::write(&path, format!("{header}same\tcc\t100\nsame\tcc\t200\n")).unwrap();
        delete_user_word(
            &core,
            "keytao",
            dir.path(),
            w100.id,
            &w100.word,
            &w100.code,
            w100.weight.as_deref(),
            w100.remove,
        )
        .unwrap();
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            format!("{header}same\tcc\t200\n")
        );

        // Two fully equal lines: deleting one removes the nearest matching line and keeps the other.
        fs::write(&path, format!("{header}dup\tdd\t5\nmid\tmm\ndup\tdd\t5\n")).unwrap();
        let dup_list = list_user_words(&core, "keytao", dir.path()).unwrap();
        delete_user_word(
            &core,
            "keytao",
            dir.path(),
            dup_list[2].id,
            &dup_list[2].word,
            &dup_list[2].code,
            dup_list[2].weight.as_deref(),
            dup_list[2].remove,
        )
        .unwrap();
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            format!("{header}dup\tdd\t5\nmid\tmm\n")
        );

        // Nothing fits (different weight, different remove mark, or already gone): stale, file untouched.
        let untouched = format!("{header}same\tcc\t200\n-same\tcc\n");
        fs::write(&path, &untouched).unwrap();
        for (weight, remove) in [(Some("100"), false), (Some("200"), true), (None, false)] {
            let result = delete_user_word(
                &core,
                "keytao",
                dir.path(),
                3,
                "same",
                "cc",
                weight,
                remove,
            );
            assert!(result.unwrap_err().to_string().contains("Stale user word"));
            assert_eq!(fs::read_to_string(&path).unwrap(), untouched);
        }
    }

    #[test]
    fn stale_update_preserves_shifted_dictionary() {
        let (dir, core) = fixture();
        let path = dir.path().join("keytao.user.dict.yaml");
        let header = "---\nname: keytao.user\n...\n";
        fs::write(&path, format!("{header}old\tabc\nother\txyz\n")).unwrap();
        let entry = list_user_words(&core, "keytao", dir.path())
            .unwrap()
            .remove(0);

        // Inserted line before the target moves its id: update finds the nearest full match.
        for inserted in ["other\tabc", "old\txyz"] {
            let shifted = format!("{header}{inserted}\nold\tabc\nother\txyz\n");
            fs::write(&path, &shifted).unwrap();
            update_user_word(
                &core,
                "keytao",
                dir.path(),
                entry.id,
                &entry.word,
                &entry.code,
                entry.weight.as_deref(),
                entry.remove,
                "new",
                "def",
                None,
            )
            .unwrap();
            assert_eq!(
                fs::read_to_string(&path).unwrap(),
                format!("{header}{inserted}\nnew\tdef\nother\txyz\n")
            );
        }

        // Removed line before the target with two weights: update edits only the matching weight.
        fs::write(
            &path,
            format!("{header}first\taaa\nsame\tcc\t100\nsame\tcc\t200\n"),
        )
        .unwrap();
        let listed = list_user_words(&core, "keytao", dir.path()).unwrap();
        let w100 = &listed[1];
        fs::write(&path, format!("{header}same\tcc\t100\nsame\tcc\t200\n")).unwrap();
        update_user_word(
            &core,
            "keytao",
            dir.path(),
            w100.id,
            &w100.word,
            &w100.code,
            w100.weight.as_deref(),
            w100.remove,
            "edited",
            "ed",
            Some("100".into()),
        )
        .unwrap();
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            format!("{header}edited\ted\t100\nsame\tcc\t200\n")
        );

        // Two fully equal lines: updating one updates the nearest matching line and keeps the other.
        fs::write(&path, format!("{header}dup\tdd\t5\nmid\tmm\ndup\tdd\t5\n")).unwrap();
        let dup_list = list_user_words(&core, "keytao", dir.path()).unwrap();
        update_user_word(
            &core,
            "keytao",
            dir.path(),
            dup_list[2].id,
            &dup_list[2].word,
            &dup_list[2].code,
            dup_list[2].weight.as_deref(),
            dup_list[2].remove,
            "dup2",
            "dd",
            Some("5".into()),
        )
        .unwrap();
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            format!("{header}dup\tdd\t5\nmid\tmm\ndup2\tdd\t5\n")
        );

        // Nothing fits: stale, file untouched.
        let untouched = format!("{header}same\tcc\t200\n");
        fs::write(&path, &untouched).unwrap();
        for (weight, remove) in [(Some("100"), false), (Some("200"), true), (None, false)] {
            let result = update_user_word(
                &core,
                "keytao",
                dir.path(),
                3,
                "same",
                "cc",
                weight,
                remove,
                "new",
                "def",
                None,
            );
            assert!(result.unwrap_err().to_string().contains("Stale user word"));
            assert_eq!(fs::read_to_string(&path).unwrap(), untouched);
        }
    }

    #[test]
    fn in_place_edit_preserves_unaffected_bytes() {
        let (dir, core) = fixture();
        let path = dir.path().join("keytao.user.dict.yaml");
        fs::write(&path, b"# preserved\r\n---\r\nname: keytao.user\r\ncolumns: [text, code, weight, note]\r\n...\r\n# comment\r\n\r\nold\tabc\t20\tunknown\r\nother\txyz\t3\tkeep").unwrap();
        let entries = list_user_words(&core, "keytao", dir.path()).unwrap();
        assert_eq!(entries.len(), 2);
        update_user_word(
            &core,
            "keytao",
            dir.path(),
            entries[0].id,
            &entries[0].word,
            &entries[0].code,
            entries[0].weight.as_deref(),
            entries[0].remove,
            "new",
            "def",
            Some("30".into()),
        )
        .unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"# preserved\r\n---\r\nname: keytao.user\r\ncolumns: [text, code, weight, note]\r\n...\r\n# comment\r\n\r\nnew\tdef\t30\tunknown\r\nother\txyz\t3\tkeep");
    }

    #[test]
    fn additions_respect_xmjd_and_keytao_columns() {
        let (dir, core) = fixture();
        fs::write(
            dir.path().join("xmjd6.user.dict.yaml"),
            "---\nname: xmjd6.user\ncolumns: [text, code, stem, weight]\n...\n",
        )
        .unwrap();
        fs::write(
            dir.path().join("keytao.user.dict.yaml"),
            "---\nname: keytao.user\ncolumns: [code, weight, text]\n...\n",
        )
        .unwrap();
        add_user_word(&core, "xmjd", dir.path(), "新词", "abc", Some("25".into())).unwrap();
        add_user_word(
            &core,
            "keytao",
            dir.path(),
            "other",
            "xyz",
            Some("8".into()),
        )
        .unwrap();
        assert!(
            fs::read_to_string(dir.path().join("xmjd6.user.dict.yaml"))
                .unwrap()
                .ends_with("新词\tabc\t\t25\n")
        );
        assert!(
            fs::read_to_string(dir.path().join("keytao.user.dict.yaml"))
                .unwrap()
                .ends_with("xyz\t8\tother\n")
        );
    }

    #[test]
    fn invalid_inputs_never_change_the_dictionary() {
        let (dir, core) = fixture();
        let path = dir.path().join("keytao.user.dict.yaml");
        let original = "---\nname: keytao.user\n...\nold\tabc\n";
        fs::write(&path, original).unwrap();
        let id = list_user_words(&core, "keytao", dir.path()).unwrap()[0].id;
        for (word, code) in [
            ("", "abc"),
            ("a\tb", "abc"),
            ("a\nb", "abc"),
            ("word", ""),
            ("word", "a b"),
            ("word", "a\tb"),
            ("word", "a\rb"),
            ("word", "a\nb"),
            ("word", "a\u{2003}b"),
        ] {
            assert!(
                add_user_word(&core, "keytao", dir.path(), word, code, None).is_err(),
                "add accepted {word:?} {code:?}"
            );
            assert!(
                update_user_word(
                    &core,
                    "keytao",
                    dir.path(),
                    id,
                    "old",
                    "abc",
                    None,
                    false,
                    word,
                    code,
                    None
                )
                .is_err(),
                "update accepted {word:?} {code:?}"
            );
        }
        assert_eq!(fs::read_to_string(path).unwrap(), original);
    }

    #[test]
    fn resolves_user_dictionary_from_zip_imports_and_copies_template() {
        let (dir, core) = fixture();
        let template = "\u{feff}# template\r\n---\r\nname: custom.user\r\ncolumns: [code, text]\r\n...\r\nseed\t示例\r\n";
        package(
            &core,
            "keytao",
            &[
                (
                    "release/keytao.schema.yaml",
                    "schema: {schema_id: keytao}\ntranslator: {dictionary: unusual.main}\n",
                ),
                (
                    "release/unusual.main.dict.yaml",
                    "---\nname: unusual.main\nimport_tables: [custom.user]\n...\n",
                ),
                ("release/custom.user.dict.yaml", template),
            ],
        );
        let entries = list_user_words(&core, "keytao", dir.path()).unwrap();
        assert_eq!(entries[0].word, "示例");
        assert_eq!(
            fs::read(dir.path().join("custom.user.dict.yaml")).unwrap(),
            template.as_bytes()
        );
        add_user_word(&core, "keytao", dir.path(), "新增", "new", None).unwrap();
        assert!(
            fs::read_to_string(dir.path().join("custom.user.dict.yaml"))
                .unwrap()
                .ends_with("new\t新增\r\n")
        );
        assert!(!dir.path().join("keytao.user.dict.yaml").exists());
    }

    #[test]
    fn resolves_nested_dictionary_imports_inside_a_release_wrapper() {
        let (dir, core) = fixture();
        let template = "\u{feff}# nested template\n---\nname: custom.user\ncolumns: [code, text]\n...\nseed\t示例\n";
        package(
            &core,
            "keytao",
            &[
                (
                    "release/keytao.schema.yaml",
                    "schema: {schema_id: keytao}\ntranslator: {dictionary: unusual.main}\n",
                ),
                (
                    "release/unusual.main.dict.yaml",
                    "---\nname: unusual.main\nimport_tables: [custom.user, dicts/phrases]\n...\n",
                ),
                ("release/custom.user.dict.yaml", template),
                (
                    "release/dicts/phrases.dict.yaml",
                    "---\nname: dicts/phrases\n...\nofficial\tabc\n",
                ),
            ],
        );
        let entries = list_user_words(&core, "keytao", dir.path()).unwrap();
        assert_eq!(entries.len(), 1);
        assert_eq!(
            fs::read(dir.path().join("custom.user.dict.yaml")).unwrap(),
            template.as_bytes()
        );
        assert_eq!(
            lookup_user_word(&core, "keytao", "official", "abc")
                .unwrap()
                .status,
            "identical"
        );
    }

    #[test]
    fn nested_user_dictionary_is_rejected_before_creating_files() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[(
                "keytao.extended.dict.yaml",
                "---\nname: keytao.extended\nimport_tables: [dicts/custom.user]\n...\n",
            )],
        );
        assert!(list_user_words(&core, "keytao", dir.path()).is_err());
        assert!(!dir.path().join("dicts").exists());
    }

    #[test]
    fn ambiguous_imports_never_remove_user_entries() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables: [keytao.user, phrases]\n...\n",
                ),
                (
                    "a/phrases.dict.yaml",
                    "---\nname: phrases\n...\ncustom\tabc\n",
                ),
                (
                    "b/phrases.dict.yaml",
                    "---\nname: phrases\n...\ndifferent\txyz\n",
                ),
            ],
        );
        let path = dir.path().join("keytao.user.dict.yaml");
        let original = "---\nname: keytao.user\n...\ncustom\tabc\n";
        assert!(compare_user_words(&core, "keytao", dir.path()).is_err());
        assert!(!path.exists());
        fs::write(&path, original).unwrap();
        assert!(reconcile_user_words(&core, "keytao", dir.path(), true).is_err());
        assert_eq!(fs::read_to_string(path).unwrap(), original);
    }

    #[test]
    fn comparison_classifies_all_four_cases_and_two_column_imports() {
        let (dir, core) = fixture();
        core.update_state(|state| state.active_scheme = Some("xmjd".into()))
            .unwrap();
        package(
            &core,
            "xmjd",
            &[
                (
                    "xmjd6.extended.dict.yaml",
                    "---\nname: xmjd6.extended\ncolumns: [text, code, stem, weight]\nimport_tables: [xmjd6.user, xmjd6.two, xmjd6.reordered]\n...\n",
                ),
                (
                    "xmjd6.user.dict.yaml",
                    "---\nname: xmjd6.user\n...\nidentical\tone\nnew\ttaken\nknown\tnew-code\nnew-word\tunused\n",
                ),
                (
                    "xmjd6.two.dict.yaml",
                    "---\nname: xmjd6.two\ncolumns: [text, code]\n...\nidentical\tone\nother\ttaken\nknown\tofficial\n",
                ),
                (
                    "xmjd6.reordered.dict.yaml",
                    "---\nname: xmjd6.reordered\ncolumns: [weight, code, text]\n...\n9\tsecond\tknown\n",
                ),
                (
                    "not-imported.dict.yaml",
                    "---\nname: not-imported\n...\nnew-word\tunused\n",
                ),
            ],
        );
        let comparisons = compare_user_words(&core, "xmjd", dir.path()).unwrap();
        assert_eq!(
            comparisons
                .iter()
                .map(|item| item.status.as_str())
                .collect::<Vec<_>>(),
            ["identical", "code_taken", "word_has_code", "none"]
        );
        assert_eq!(comparisons[1].words, ["other"]);
        assert_eq!(comparisons[2].codes, ["official", "second"]);
        let both = lookup_user_word(&core, "xmjd", "known", "taken").unwrap();
        assert_eq!(both.status, "code_taken");
        assert_eq!(both.words, ["other"]);
        assert_eq!(both.codes, ["official", "second"]);
    }

    #[test]
    fn reconciliation_removes_only_identical_entries() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables: [keytao.user, keytao.phrase]\n...\n",
                ),
                (
                    "keytao.phrase.dict.yaml",
                    "---\nname: keytao.phrase\n...\nadopted\tone\nofficial\ttaken\nknown\told-code\n",
                ),
            ],
        );
        let path = dir.path().join("keytao.user.dict.yaml");
        fs::write(&path, "# keep header\n---\nname: keytao.user\n...\n# preserve\nadopted\tone\ncustom\ttaken\nknown\tnew-code\nunique\tfresh").unwrap();
        let report = reconcile_user_words(&core, "keytao", dir.path(), true).unwrap();
        assert_eq!(
            report
                .removed
                .iter()
                .map(|entry| entry.word.as_str())
                .collect::<Vec<_>>(),
            ["adopted"]
        );
        assert_eq!(
            report
                .conflicts
                .iter()
                .map(|entry| entry.status.as_str())
                .collect::<Vec<_>>(),
            ["code_taken", "word_has_code"]
        );
        assert_eq!(
            fs::read_to_string(path).unwrap(),
            "# keep header\n---\nname: keytao.user\n...\n# preserve\ncustom\ttaken\nknown\tnew-code\nunique\tfresh"
        );
    }

    #[test]
    fn comment_leading_rows_are_rejected_without_losing_words() {
        let (dir, core) = fixture();
        let path = dir.path().join("keytao.user.dict.yaml");
        let original = "---\nname: keytao.user\n...\nold\tabc\n";
        fs::write(&path, original).unwrap();
        let id = list_user_words(&core, "keytao", dir.path()).unwrap()[0].id;
        assert!(add_user_word(&core, "keytao", dir.path(), "#tag", "abc", None).is_err());
        assert!(
            update_user_word(
                &core,
                "keytao",
                dir.path(),
                id,
                "old",
                "abc",
                None,
                false,
                " #tag",
                "abc",
                None
            )
            .is_err()
        );
        assert_eq!(fs::read_to_string(&path).unwrap(), original);
        fs::write(
            &path,
            "---\nname: keytao.user\ncolumns: [code, text]\n...\n",
        )
        .unwrap();
        assert!(add_user_word(&core, "keytao", dir.path(), "word", "#abc", None).is_err());
        add_user_word(&core, "keytao", dir.path(), "#tag", "abc", None).unwrap();
        assert_eq!(
            list_user_words(&core, "keytao", dir.path()).unwrap()[0].word,
            "#tag"
        );
    }

    #[test]
    fn duplicate_add_and_delete_preserve_other_rows() {
        let (dir, core) = fixture();
        let path = dir.path().join("keytao.user.dict.yaml");
        let original = "---\nname: keytao.user\n...\n# keep\nold\tabc\nother\txyz";
        fs::write(&path, original).unwrap();
        assert!(
            add_user_word(&core, "keytao", dir.path(), "old", "abc", Some("9".into()))
                .unwrap()
                .already_exists
        );
        assert_eq!(fs::read_to_string(&path).unwrap(), original);
        let id = list_user_words(&core, "keytao", dir.path()).unwrap()[0].id;
        delete_user_word(&core, "keytao", dir.path(), id, "old", "abc", None, false).unwrap();
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            "---\nname: keytao.user\n...\n# keep\nother\txyz"
        );
    }

    #[test]
    fn add_and_delete_preserve_missing_final_newline() {
        for newline in ["\n", "\r\n"] {
            let (dir, core) = fixture();
            let path = dir.path().join("keytao.user.dict.yaml");
            let original = format!("---{newline}name: keytao.user{newline}...{newline}old\tabc");
            fs::write(&path, &original).unwrap();
            add_user_word(&core, "keytao", dir.path(), "new", "xyz", None).unwrap();
            let entry = list_user_words(&core, "keytao", dir.path())
                .unwrap()
                .pop()
                .unwrap();
            delete_user_word(
                &core,
                "keytao",
                dir.path(),
                entry.id,
                &entry.word,
                &entry.code,
                entry.weight.as_deref(),
                entry.remove,
            )
            .unwrap();
            assert_eq!(fs::read(&path).unwrap(), original.as_bytes());
        }
    }

    #[test]
    fn reconciliation_does_not_create_a_missing_user_dictionary() {
        let (dir, core) = fixture();
        assert_eq!(
            reconcile_user_words(&core, "keytao", dir.path(), true).unwrap(),
            UserWordsReport::default()
        );
        assert!(!dir.path().join("keytao.user.dict.yaml").exists());
    }

    #[test]
    fn reconciliation_skips_packages_without_a_user_dictionary() {
        for scheme in ["keydo", "keytao", "local-plain"] {
            let (dir, core) = fixture();
            package(
                &core,
                scheme,
                &[
                    (
                        &format!("{scheme}.schema.yaml"),
                        &format!(
                            "translator:\n  dictionary: {scheme}\n  enable_user_dict: false\n"
                        ),
                    ),
                    (
                        &format!("{scheme}.dict.yaml"),
                        &format!("---\nname: {scheme}\n...\nofficial\tabc\n"),
                    ),
                ],
            );
            let path = dir.path().join("keytao.user.dict.yaml");
            let original = "---\nname: keytao.user\n...\nofficial\tabc\n";
            fs::write(&path, original).unwrap();

            assert!(!supports_user_words(&core, scheme).unwrap());
            assert!(
                list_user_words(&core, scheme, dir.path())
                    .unwrap()
                    .is_empty()
            );
            assert!(
                compare_user_words(&core, scheme, dir.path())
                    .unwrap()
                    .is_empty()
            );
            for remove in [false, true] {
                assert_eq!(
                    reconcile_user_words(&core, scheme, dir.path(), remove).unwrap(),
                    UserWordsReport::default()
                );
                remember_reconciliation(&core, scheme, dir.path(), remove);
                assert_eq!(
                    take_user_words_report(&core, scheme).unwrap(),
                    UserWordsReport::default()
                );
                assert_eq!(fs::read(&path).unwrap(), original.as_bytes());
            }
            assert_eq!(
                add_user_word(&core, scheme, dir.path(), "custom", "xyz", None)
                    .unwrap_err()
                    .to_string(),
                "该方案不支持自造词"
            );
            assert_eq!(
                update_user_word(
                    &core,
                    scheme,
                    dir.path(),
                    4,
                    "official",
                    "abc",
                    None,
                    false,
                    "custom",
                    "xyz",
                    None,
                )
                .unwrap_err()
                .to_string(),
                "该方案不支持自造词"
            );
            assert_eq!(
                delete_user_word(
                    &core,
                    scheme,
                    dir.path(),
                    4,
                    "official",
                    "abc",
                    None,
                    false,
                )
                .unwrap_err()
                .to_string(),
                "该方案不支持自造词"
            );
            assert_eq!(fs::read(&path).unwrap(), original.as_bytes());
        }
    }

    #[test]
    fn reconciliation_skips_packages_without_a_main_dictionary() {
        let (dir, core) = fixture();
        let scheme = "local-mytest";
        package(
            &core,
            scheme,
            &[(
                "local-mytest.schema.yaml",
                "schema:\n  schema_id: local-mytest\n  name: My Test\n",
            )],
        );
        let path = dir.path().join("keytao.user.dict.yaml");
        let original = "---\nname: keytao.user\n...\ncustom\tabc\n";
        fs::write(&path, original).unwrap();

        for remove in [false, true] {
            remember_reconciliation(&core, scheme, dir.path(), remove);
            assert_eq!(
                take_user_words_report(&core, scheme).unwrap(),
                UserWordsReport::default()
            );
            assert_eq!(fs::read(&path).unwrap(), original.as_bytes());
        }
        assert!(!supports_user_words(&core, scheme).unwrap());
        assert!(
            compare_user_words(&core, scheme, dir.path())
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn cached_index_handles_124000_rows_and_same_version_package_replacement() {
        let (_dir, core) = fixture();
        let mut table = "---\nname: keytao.phrase\ncolumns: [text, code]\n...\n".to_owned();
        for row in 0..124_000 {
            table.push_str(&format!("word{row:06}\tcode{row:06}\n"));
        }
        let main = "---\nname: keytao.extended\nimport_tables: [keytao.user, keytao.phrase]\n...\n";
        package(
            &core,
            "keytao",
            &[
                ("keytao.extended.dict.yaml", main),
                ("keytao.phrase.dict.yaml", &table),
            ],
        );
        assert_eq!(
            lookup_user_word(&core, "keytao", "word123999", "code123999")
                .unwrap()
                .status,
            "identical"
        );
        let original = core.user_words.lock().unwrap().packages["keytao"]
            .data
            .clone();
        let original_index = original.index.get().unwrap().as_ref().unwrap() as *const PackageIndex;
        for _ in 0..20 {
            assert_eq!(
                lookup_user_word(&core, "keytao", "new", "code123999")
                    .unwrap()
                    .words,
                ["word123999"]
            );
        }
        let reused = core.user_words.lock().unwrap().packages["keytao"]
            .data
            .clone();
        assert!(Arc::ptr_eq(&original, &reused));
        assert_eq!(
            original_index,
            reused.index.get().unwrap().as_ref().unwrap() as *const PackageIndex
        );
        package(
            &core,
            "keytao",
            &[
                ("keytao.extended.dict.yaml", main),
                (
                    "keytao.phrase.dict.yaml",
                    "---\nname: keytao.phrase\n...\nreplacement\tnewcode\n",
                ),
            ],
        );
        assert_eq!(
            lookup_user_word(&core, "keytao", "replacement", "newcode")
                .unwrap()
                .status,
            "identical"
        );
        assert_eq!(
            lookup_user_word(&core, "keytao", "word123999", "code123999")
                .unwrap()
                .status,
            "none"
        );
        let replaced = core.user_words.lock().unwrap().packages["keytao"]
            .data
            .clone();
        assert!(!Arc::ptr_eq(&original, &replaced));
        core.release_user_words_stock_cache();
        assert!(core.user_words.lock().unwrap().packages.is_empty());
        assert_eq!(
            lookup_user_word(&core, "keytao", "replacement", "newcode")
                .unwrap()
                .status,
            "identical"
        );
    }

    #[test]
    fn parses_rime_dict_text_and_adds_user_words_batch() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.schema.yaml",
                    "schema:\n  schema_id: keytao\ntranslator:\n  dictionary: keytao.extended\n",
                ),
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables:\n  - keytao.user\n...\n",
                ),
                ("keytao.user.dict.yaml", "---\nname: keytao.user\n...\n"),
            ],
        );

        let text = "\u{feff}---\nname: import_sample\nversion: \"1\"\n...\n\n# comment line\n语句流\tyjlu\t100\n键道输入\tjdsr\n双拼加词 spjc 50\n语句流\tyjlu\nbad_only_one_token\n";
        let parsed_doc = parse_rime_dict_text(text).unwrap();
        let parsed = &parsed_doc.entries;
        let invalid = &parsed_doc.invalid_lines;
        assert_eq!(parsed.len(), 4);
        assert_eq!(
            parsed[0],
            ("语句流".into(), "yjlu".into(), Some("100".into()))
        );
        assert_eq!(parsed[1], ("键道输入".into(), "jdsr".into(), None));
        assert_eq!(
            parsed[2],
            ("双拼加词".into(), "spjc".into(), Some("50".into()))
        );
        assert_eq!(invalid.len(), 1);
        assert_eq!(parsed_doc.invalid_count, 1);

        let first = add_user_words_batch(&core, "keytao", dir.path(), text).unwrap();
        assert_eq!(first.added_count, 3);
        assert_eq!(first.duplicate_count, 1);
        assert_eq!(first.invalid_lines.len(), 1);
        assert_eq!(first.added_entries.len(), 3);

        let second = add_user_words_batch(&core, "keytao", dir.path(), text).unwrap();
        assert_eq!(second.added_count, 0);
        assert_eq!(second.duplicate_count, 4);

        let listed = list_user_words(&core, "keytao", dir.path()).unwrap();
        assert_eq!(listed.len(), 3);
        assert_eq!(listed[0].word, "语句流");
        assert_eq!(listed[0].weight.as_deref(), Some("100"));
        assert_eq!(listed[2].word, "双拼加词");
        assert_eq!(listed[2].weight.as_deref(), Some("50"));
    }

    #[test]
    fn parse_rime_dict_text_respects_code_text_columns() {
        let text = "---\nname: reversed\ncolumns:\n  - code\n  - text\n...\nyjlu\t语句流\njdsr 键道输入\n";
        let parsed = parse_rime_dict_text(text).unwrap();
        assert!(parsed.invalid_lines.is_empty(), "{:?}", parsed.invalid_lines);
        assert_eq!(parsed.invalid_count, 0);
        assert_eq!(
            parsed.entries,
            vec![
                ("语句流".into(), "yjlu".into(), None),
                ("键道输入".into(), "jdsr".into(), None),
            ]
        );
    }

    #[test]
    fn parse_rime_dict_text_respects_text_weight_code_columns() {
        let text = "---\nname: weighted\ncolumns: [text, weight, code]\n...\n语句流\t100\tyjlu\n键道输入\t\tjdsr\n双拼加词 50 spjc\n";
        let parsed = parse_rime_dict_text(text).unwrap();
        assert!(parsed.invalid_lines.is_empty(), "{:?}", parsed.invalid_lines);
        assert_eq!(
            parsed.entries,
            vec![
                ("语句流".into(), "yjlu".into(), Some("100".into())),
                ("键道输入".into(), "jdsr".into(), None),
                ("双拼加词".into(), "spjc".into(), Some("50".into())),
            ]
        );
    }

    #[test]
    fn parse_rime_dict_text_skips_stem_and_unknown_columns() {
        let text = "---\nname: extra\ncolumns: [note, text, stem, code, weight]\n...\nignored\t语句流\tst\tyjlu\t9\nignored 键道输入 st jdsr\n";
        let parsed = parse_rime_dict_text(text).unwrap();
        assert!(parsed.invalid_lines.is_empty(), "{:?}", parsed.invalid_lines);
        assert_eq!(
            parsed.entries,
            vec![
                ("语句流".into(), "yjlu".into(), Some("9".into())),
                ("键道输入".into(), "jdsr".into(), None),
            ]
        );
    }

    #[test]
    fn parse_rime_dict_text_supports_header_without_leading_dashes() {
        let text = "# Rime dictionary\n\nname: no_dashes\ncolumns: [code, text]\n...\nyjlu\t语句流\n";
        let parsed = parse_rime_dict_text(text).unwrap();
        assert!(parsed.invalid_lines.is_empty(), "{:?}", parsed.invalid_lines);
        assert_eq!(parsed.entries, vec![("语句流".into(), "yjlu".into(), None)]);
    }

    #[test]
    fn parse_rime_dict_text_handles_bom_and_crlf() {
        let text = "\u{feff}# heading\r\n---\r\nname: crlf_sample\r\ncolumns:\r\n  - code\r\n  - text\r\n  - weight\r\n...\r\nyjlu\t语句流\t42\r\nbad_only_one\r\n";
        let parsed = parse_rime_dict_text(text).unwrap();
        assert_eq!(
            parsed.entries,
            vec![("语句流".into(), "yjlu".into(), Some("42".into()))]
        );
        assert_eq!(parsed.invalid_lines, vec!["第 10 行：bad_only_one".to_string()]);
        assert_eq!(parsed.invalid_count, 1);
    }

    #[test]
    fn parse_rime_dict_text_keeps_plain_list_containing_dots_line() {
        let text = "语句流\tyjlu\n键道输入\tjdsr\n...\n双拼加词\tspjc\n";
        let parsed = parse_rime_dict_text(text).unwrap();
        assert_eq!(
            parsed.entries,
            vec![
                ("语句流".into(), "yjlu".into(), None),
                ("键道输入".into(), "jdsr".into(), None),
                ("双拼加词".into(), "spjc".into(), None),
            ]
        );
        assert_eq!(parsed.invalid_lines, vec!["第 3 行：...".to_string()]);
        assert_eq!(parsed.invalid_count, 1);

        let unrelated_mapping = "foo: bar\n...\n双拼加词\tspjc\n";
        let parsed_unrelated = parse_rime_dict_text(unrelated_mapping).unwrap();
        assert_eq!(
            parsed_unrelated.entries,
            vec![
                ("foo:".into(), "bar".into(), None),
                ("双拼加词".into(), "spjc".into(), None),
            ]
        );
        assert_eq!(parsed_unrelated.invalid_lines, vec!["第 2 行：...".to_string()]);
    }

    #[test]
    fn parse_rime_dict_text_handles_comments_and_no_comment_directive() {
        let text = "---\nname: sym\n...\n# skipped\n#\tskipped_before\n# no comment\n#井号\tjh\n#标签 bq 5\n";
        let parsed = parse_rime_dict_text(text).unwrap();
        assert!(parsed.invalid_lines.is_empty(), "{:?}", parsed.invalid_lines);
        assert_eq!(
            parsed.entries,
            vec![
                ("#井号".into(), "jh".into(), None),
                ("#标签".into(), "bq".into(), Some("5".into())),
            ]
        );
    }

    #[test]
    fn parse_rime_dict_text_rejects_columns_missing_text_or_code_and_imports_nothing() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.schema.yaml",
                    "schema:\n  schema_id: keytao\ntranslator:\n  dictionary: keytao.extended\n",
                ),
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables:\n  - keytao.user\n...\n",
                ),
                ("keytao.user.dict.yaml", "---\nname: keytao.user\n...\n"),
            ],
        );

        let no_code = "---\nname: missing_code\ncolumns: [text, weight]\n...\n语句流\t10\n";
        let err = add_user_words_batch(&core, "keytao", dir.path(), no_code).unwrap_err();
        assert!(err.to_string().contains("code"), "{err}");
        assert!(!dir.path().join("keytao.user.dict.yaml").exists());
        assert!(list_user_words(&core, "keytao", dir.path()).unwrap().is_empty());

        let no_text = "name: missing_text\ncolumns: [code, weight]\n...\nyjlu\t10\n";
        let err = parse_rime_dict_text(no_text).unwrap_err();
        assert!(err.to_string().contains("text"), "{err}");

        let unclosed = "---\nname: unclosed\ncolumns: [code, text]\nyjlu\t语句流\n";
        let err = parse_rime_dict_text(unclosed).unwrap_err();
        assert!(err.to_string().contains("..."), "{err}");
    }

    #[test]
    fn parse_rime_dict_text_counts_all_invalid_lines_beyond_sample_cap() {
        let mut text = String::from("语句流\tyjlu\n");
        for i in 0..25 {
            text.push_str(&format!("bad_{i}\n"));
        }
        let parsed = parse_rime_dict_text(&text).unwrap();
        assert_eq!(parsed.entries.len(), 1);
        assert_eq!(parsed.invalid_count, 25);
        assert_eq!(parsed.invalid_lines.len(), 20);
        assert_eq!(parsed.invalid_lines[0], "第 2 行：bad_0");
        assert_eq!(parsed.invalid_lines[19], "第 21 行：bad_19");
    }

    #[test]
    fn batch_import_with_code_text_columns_writes_right_word_and_code() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.schema.yaml",
                    "schema:\n  schema_id: keytao\ntranslator:\n  dictionary: keytao.extended\n",
                ),
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables:\n  - keytao.user\n...\n",
                ),
                ("keytao.user.dict.yaml", "---\nname: keytao.user\n...\n"),
            ],
        );

        let text = "name: reversed\ncolumns: [code, text]\n...\nyjlu\t语句流\njdsr\t键道输入\n";
        let res = add_user_words_batch(&core, "keytao", dir.path(), text).unwrap();
        assert_eq!(res.added_count, 2);
        assert!(res.invalid_lines.is_empty(), "{:?}", res.invalid_lines);

        let listed = list_user_words(&core, "keytao", dir.path()).unwrap();
        assert_eq!(listed.len(), 2);
        assert_eq!(listed[0].word, "语句流");
        assert_eq!(listed[0].code, "yjlu");
        assert_eq!(listed[1].word, "键道输入");
        assert_eq!(listed[1].code, "jdsr");

        let raw = fs::read_to_string(dir.path().join("keytao.user.dict.yaml")).unwrap();
        assert!(raw.contains("语句流\tyjlu"), "{raw}");
        assert!(raw.contains("键道输入\tjdsr"), "{raw}");
    }

    #[test]
    fn android_fchmod_tolerance_only_ignores_permission_and_unsupported_errors() {
        assert!(ignore_android_fchmod_error(&std::io::Error::from(
            std::io::ErrorKind::PermissionDenied
        )));
        assert!(ignore_android_fchmod_error(&std::io::Error::from(
            std::io::ErrorKind::Unsupported
        )));
        assert!(!ignore_android_fchmod_error(&std::io::Error::from(
            std::io::ErrorKind::NotFound
        )));
        assert!(!ignore_android_fchmod_error(&std::io::Error::from(
            std::io::ErrorKind::InvalidInput
        )));
    }

    #[test]
    fn list_user_words_creates_no_file_in_read_only_folder() {
        let (dir, core) = fixture();
        package(
            &core,
            "xmjd",
            &[(
                "xmjd6.extended.dict.yaml",
                "---\nname: xmjd6.extended\nimport_tables: [xmjd6.user]\n...\n",
            )],
        );
        package(
            &core,
            "keytao",
            &[(
                "keytao.extended.dict.yaml",
                "---\nname: keytao.extended\nimport_tables: [keytao.user]\n...\n",
            )],
        );
        let root = dir.path().join("readonly-root");
        fs::create_dir_all(&root).unwrap();

        #[cfg(unix)]
        struct RestoreMode(PathBuf);
        #[cfg(unix)]
        impl Drop for RestoreMode {
            fn drop(&mut self) {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(0o755));
            }
        }
        #[cfg(unix)]
        let _restore = {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&root, fs::Permissions::from_mode(0o555)).unwrap();
            RestoreMode(root.clone())
        };

        core.update_state(|state| state.active_scheme = Some("keytao".into()))
            .unwrap();
        assert!(list_user_words(&core, "xmjd", &root).unwrap().is_empty());
        assert!(!root.join("xmjd6.user.dict.yaml").exists());
        assert!(!root.join(USER_WORDS_LOCK_FILE).exists());

        core.update_state(|state| state.active_scheme = Some("xmjd".into()))
            .unwrap();
        assert!(list_user_words(&core, "keytao", &root).unwrap().is_empty());
        assert!(!root.join("keytao.user.dict.yaml").exists());
        assert!(!root.join(USER_WORDS_LOCK_FILE).exists());
    }

    #[test]
    fn update_and_delete_create_no_file_when_missing() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[(
                "keytao.extended.dict.yaml",
                "---\nname: keytao.extended\nimport_tables: [keytao.user]\n...\n",
            )],
        );
        let root = dir.path().join("readonly-missing");
        fs::create_dir_all(&root).unwrap();

        #[cfg(unix)]
        struct RestoreMode(PathBuf);
        #[cfg(unix)]
        impl Drop for RestoreMode {
            fn drop(&mut self) {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(0o755));
            }
        }
        #[cfg(unix)]
        let _restore = {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&root, fs::Permissions::from_mode(0o555)).unwrap();
            RestoreMode(root.clone())
        };

        let update_err = update_user_word(
            &core,
            "keytao",
            &root,
            0,
            "词1",
            "c1",
            None,
            false,
            "词2",
            "c2",
            None,
        )
        .unwrap_err()
        .to_string();
        assert!(update_err.contains("Stale user word"), "{update_err}");
        let delete_err = delete_user_word(&core, "keytao", &root, 0, "词1", "c1", None, false)
            .unwrap_err()
            .to_string();
        assert!(delete_err.contains("Stale user word"), "{delete_err}");
        assert!(!root.join("keytao.user.dict.yaml").exists());
        assert!(!root.join(USER_WORDS_LOCK_FILE).exists());
    }

    #[test]
    fn delete_returns_lock_error_when_lock_held_and_succeeds_after_release() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[(
                "keytao.extended.dict.yaml",
                "---\nname: keytao.extended\nimport_tables: [keytao.user]\n...\n",
            )],
        );
        let root = dir.path();
        let dict_path = root.join("keytao.user.dict.yaml");
        let initial = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n词1\tc1\n词2\tc2\n";
        fs::write(&dict_path, initial).unwrap();
        let words = list_user_words(&core, "keytao", root).unwrap();
        let target = &words[0];

        let held = crate::package_fs::file_lease(&root.join(USER_WORDS_LOCK_FILE), false).unwrap();
        let started = std::time::Instant::now();
        let err = delete_user_word(
            &core,
            "keytao",
            root,
            target.id,
            &target.word,
            &target.code,
            target.weight.as_deref(),
            target.remove,
        )
        .unwrap_err()
        .to_string();
        let elapsed = started.elapsed();
        assert!(
            err.contains("词库正被其他程序使用，请稍后重试"),
            "unexpected error: {err}"
        );
        assert!(
            elapsed >= std::time::Duration::from_secs(4)
                && elapsed < std::time::Duration::from_secs(9),
            "expected ~5s wait, got {elapsed:?}"
        );
        assert_eq!(fs::read_to_string(&dict_path).unwrap(), initial);

        drop(held);
        delete_user_word(
            &core,
            "keytao",
            root,
            target.id,
            &target.word,
            &target.code,
            target.weight.as_deref(),
            target.remove,
        )
        .unwrap();
        let remaining = list_user_words(&core, "keytao", root).unwrap();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].word, "词2");
    }

    #[test]
    fn compare_user_words_creates_no_file_for_inactive_scheme() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables: [keytao.user, keytao.stock]\n...\n",
                ),
                (
                    "keytao.stock.dict.yaml",
                    "---\nname: keytao.stock\n...\n测试\tcs\n",
                ),
            ],
        );
        package(
            &core,
            "xmjd",
            &[
                (
                    "xmjd6.dict.yaml",
                    "---\nname: xmjd6\nimport_tables: [xmjd6.user, xmjd6.stock]\n...\n",
                ),
                (
                    "xmjd6.stock.dict.yaml",
                    "---\nname: xmjd6.stock\n...\n星词\txc\n",
                ),
            ],
        );
        let readonly_root = dir.path().join("readonly-compare");
        fs::create_dir_all(&readonly_root).unwrap();

        #[cfg(unix)]
        struct RestoreMode(PathBuf);
        #[cfg(unix)]
        impl Drop for RestoreMode {
            fn drop(&mut self) {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(0o755));
            }
        }
        #[cfg(unix)]
        let _restore = {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&readonly_root, fs::Permissions::from_mode(0o555)).unwrap();
            RestoreMode(readonly_root.clone())
        };

        core.update_state(|state| state.active_scheme = Some("keytao".into()))
            .unwrap();
        assert!(
            compare_user_words(&core, "xmjd", &readonly_root)
                .unwrap()
                .is_empty()
        );
        assert!(!readonly_root.join("xmjd6.user.dict.yaml").exists());
        assert!(!readonly_root.join(USER_WORDS_LOCK_FILE).exists());

        // Active scheme still creates its user dictionary on purpose.
        let active_root = dir.path().join("active-compare");
        fs::create_dir_all(&active_root).unwrap();
        assert!(
            compare_user_words(&core, "keytao", &active_root)
                .unwrap()
                .is_empty()
        );
        assert!(active_root.join("keytao.user.dict.yaml").exists());
    }

    #[test]
    fn lock_user_words_returns_non_wouldblock_immediately() {
        let dir = tempfile::tempdir().unwrap();
        let missing_parent = dir.path().join("does-not-exist");
        let started = std::time::Instant::now();
        let err = lock_user_words(&missing_parent).unwrap_err();
        assert!(
            started.elapsed() < std::time::Duration::from_secs(1),
            "non-WouldBlock error should return immediately, took {:?}",
            started.elapsed()
        );
        assert!(matches!(err, CoreError::Io(_)), "unexpected error: {err:?}");
    }

    fn run_mixed_100_ops(core: &Core, root: &Path, prefix: &str) -> BTreeSet<(String, String, Option<String>)> {
        let mut expected = BTreeSet::new();
        // Seeds 0..40 belong exclusively to this process's prefix:
        // 0..15 will be updated, 15..20 stay untouched, 20..40 will be deleted.
        for i in 15..20 {
            expected.insert((
                format!("{prefix}_seed_{i}"),
                format!("{prefix}s{i}"),
                None,
            ));
        }
        // Interleave all 5 writer kinds (25 add + 25 quick_add + 15 update + 20 delete + 15 batch = 100 ops).
        let (mut ok_add, mut ok_quick, mut ok_update, mut ok_delete, mut ok_batch) =
            (0usize, 0usize, 0usize, 0usize, 0usize);
        for step in 0..25usize {
            // 1) add_user_word
            let word = format!("{prefix}_add_{step}");
            let code = format!("{prefix}a{step}");
            if add_user_word(core, "keytao", root, &word, &code, None).is_ok() {
                ok_add += 1;
                expected.insert((word, code, None));
            }
            // 2) quick_add_ime_user_word
            let qword = format!("{prefix}_qadd_{step}");
            let qcode = format!("{prefix}q{step}");
            if quick_add_ime_user_word(root, Some("keytao"), Some("keytao"), &qword, &qcode).is_ok()
            {
                ok_quick += 1;
                expected.insert((qword, qcode, None));
            }
            // 3) update_user_word (15 ops: step 0..15)
            if step < 15 {
                let old_word = format!("{prefix}_seed_{step}");
                let old_code = format!("{prefix}s{step}");
                let new_word = format!("{prefix}_upd_{step}");
                let new_code = format!("{prefix}u{step}");
                let new_weight = Some(format!("{}", 100 + step));
                if update_user_word(
                    core,
                    "keytao",
                    root,
                    0,
                    &old_word,
                    &old_code,
                    None,
                    false,
                    &new_word,
                    &new_code,
                    new_weight.clone(),
                )
                .is_ok()
                {
                    ok_update += 1;
                    expected.insert((new_word, new_code, new_weight));
                } else {
                    expected.insert((old_word, old_code, None));
                }
            }
            // 4) delete_user_word (20 ops: step 0..20 -> seed 20..40)
            if step < 20 {
                let seed_idx = 20 + step;
                let del_word = format!("{prefix}_seed_{seed_idx}");
                let del_code = format!("{prefix}s{seed_idx}");
                if delete_user_word(
                    core,
                    "keytao",
                    root,
                    0,
                    &del_word,
                    &del_code,
                    None,
                    false,
                )
                .is_ok()
                {
                    ok_delete += 1;
                } else {
                    expected.insert((del_word, del_code, None));
                }
            }
            // 5) add_user_words_batch (15 ops: step 0..15, 2 words each)
            if step < 15 {
                let w1 = format!("{prefix}_bat_{step}_a");
                let c1 = format!("{prefix}ba{step}");
                let w2 = format!("{prefix}_bat_{step}_b");
                let c2 = format!("{prefix}bb{step}");
                let text = format!("{w1}\t{c1}\n{w2}\t{c2}\n");
                if let Ok(res) = add_user_words_batch(core, "keytao", root, &text) {
                    ok_batch += 1;
                    for entry in res.added_entries {
                        expected.insert((entry.word, entry.code, entry.weight));
                    }
                }
            }
        }
        assert!(
            ok_add > 0 && ok_quick > 0 && ok_update > 0 && ok_delete > 0 && ok_batch > 0,
            "expected succeeded writes in every category for {prefix}: add={ok_add} quick={ok_quick} update={ok_update} delete={ok_delete} batch={ok_batch}"
        );
        expected
    }

    fn run_removal_ops(core: &Core, root: &Path, prefix: &str) -> BTreeSet<(String, String)> {
        let mut expected = BTreeSet::new();
        // Seeds 0..20 exist initially in keytao.user.remove.txt; 10..20 will be un-removed, 0..10 stay.
        for i in 0..10 {
            expected.insert((format!("{prefix}_rseed_{i}"), format!("{prefix}rs{i}")));
        }
        let (mut ok_add, mut ok_clear) = (0usize, 0usize);
        for i in 0..40 {
            let word = format!("{prefix}_rem_{i}");
            let code = format!("{prefix}r{i}");
            if set_user_word_removed(core, "keytao", root, &word, &code, true).is_ok() {
                ok_add += 1;
                expected.insert((word, code));
            }
            if i < 10 {
                let seed_idx = 10 + i;
                let sword = format!("{prefix}_rseed_{seed_idx}");
                let scode = format!("{prefix}rs{seed_idx}");
                if set_user_word_removed(core, "keytao", root, &sword, &scode, false).is_ok() {
                    ok_clear += 1;
                } else {
                    expected.insert((sword, scode));
                }
            }
        }
        assert!(
            ok_add > 0 && ok_clear > 0,
            "expected succeeded removal ops for {prefix}: add={ok_add} clear={ok_clear}"
        );
        expected
    }

    #[test]
    #[ignore = "child process entry point invoked by multiprocess user_words tests"]
    fn child_worker_entry() {
        use std::io::{BufRead, Write as _};
        let mode = std::env::var("KEYTAO_UW_CHILD_MODE").expect("KEYTAO_UW_CHILD_MODE");
        let root = PathBuf::from(std::env::var("KEYTAO_UW_ROOT").expect("KEYTAO_UW_ROOT"));
        match mode.as_str() {
            "mixed" => {
                let (_dir, core) = fixture();
                package(
                    &core,
                    "keytao",
                    &[(
                        "keytao.extended.dict.yaml",
                        "---\nname: keytao.extended\nimport_tables: [keytao.user]\n...\n",
                    )],
                );
                let out_path = PathBuf::from(
                    std::env::var("KEYTAO_UW_OUT").expect("KEYTAO_UW_OUT"),
                );
                println!("READY");
                let _ = std::io::stdout().flush();
                let mut line = String::new();
                let _ = std::io::stdin().lock().read_line(&mut line);
                let expected = run_mixed_100_ops(&core, &root, "c");
                let serialized: Vec<(String, String, Option<String>)> =
                    expected.into_iter().collect();
                fs::write(out_path, serde_json::to_vec(&serialized).unwrap()).unwrap();
            }
            "removals" => {
                let (_dir, core) = fixture();
                package(
                    &core,
                    "keytao",
                    &[(
                        "keytao.extended.dict.yaml",
                        "---\nname: keytao.extended\nimport_tables: [keytao.user]\n...\n",
                    )],
                );
                let out_path = PathBuf::from(
                    std::env::var("KEYTAO_UW_OUT").expect("KEYTAO_UW_OUT"),
                );
                println!("READY");
                let _ = std::io::stdout().flush();
                let mut line = String::new();
                let _ = std::io::stdin().lock().read_line(&mut line);
                let expected = run_removal_ops(&core, &root, "c");
                let serialized: Vec<(String, String)> = expected.into_iter().collect();
                fs::write(out_path, serde_json::to_vec(&serialized).unwrap()).unwrap();
            }
            "hold_lock" => {
                let lock_path = root.join(USER_WORDS_LOCK_FILE);
                let _lease = crate::package_fs::file_lease(&lock_path, false)
                    .expect("child failed to acquire user words lock");
                println!("LOCKED");
                let _ = std::io::stdout().flush();
                let mut line = String::new();
                let _ = std::io::stdin().lock().read_line(&mut line);
            }
            other => panic!("unknown KEYTAO_UW_CHILD_MODE: {other}"),
        }
    }

    fn spawn_child_worker(
        mode: &str,
        root: &Path,
        out_path: Option<&Path>,
    ) -> (
        std::process::Child,
        std::io::BufReader<std::process::ChildStdout>,
        std::process::ChildStdin,
    ) {
        use std::io::BufRead;
        let exe = std::env::current_exe().unwrap();
        let mut cmd = std::process::Command::new(exe);
        cmd.args([
            "--exact",
            "user_words::tests::child_worker_entry",
            "--ignored",
            "--nocapture",
        ])
        .env("KEYTAO_UW_CHILD_MODE", mode)
        .env("KEYTAO_UW_ROOT", root)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::inherit());
        if let Some(out) = out_path {
            cmd.env("KEYTAO_UW_OUT", out);
        }
        let mut child = cmd.spawn().expect("spawn child worker");
        let stdin = child.stdin.take().unwrap();
        let mut stdout = std::io::BufReader::new(child.stdout.take().unwrap());
        let expected_banner = if mode == "hold_lock" { "LOCKED" } else { "READY" };
        let mut line = String::new();
        loop {
            line.clear();
            let n = stdout.read_line(&mut line).expect("read child stdout");
            assert!(n > 0, "child exited before printing {expected_banner}");
            if line.trim() == expected_banner {
                break;
            }
        }
        (child, stdout, stdin)
    }

    #[test]
    fn two_processes_mixed_200_operations_preserve_exact_words() {
        use std::io::Write as _;
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[(
                "keytao.extended.dict.yaml",
                "---\nname: keytao.extended\nimport_tables: [keytao.user]\n...\n",
            )],
        );
        let root = dir.path().join("shared-root");
        fs::create_dir_all(&root).unwrap();
        let mut initial = String::from(
            "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n",
        );
        for prefix in ["p", "c"] {
            for i in 0..40 {
                initial.push_str(&format!("{prefix}_seed_{i}\t{prefix}s{i}\n"));
            }
        }
        fs::write(root.join("keytao.user.dict.yaml"), &initial).unwrap();

        let child_out = dir.path().join("child-mixed-expected.json");
        let (mut child, _stdout, mut stdin) = spawn_child_worker("mixed", &root, Some(&child_out));
        writeln!(stdin, "GO").unwrap();
        stdin.flush().unwrap();
        drop(stdin);

        let mut expected = run_mixed_100_ops(&core, &root, "p");
        let status = child.wait().unwrap();
        assert!(status.success(), "child process failed: {status}");
        let child_expected: Vec<(String, String, Option<String>)> =
            serde_json::from_slice(&fs::read(&child_out).unwrap()).unwrap();
        expected.extend(child_expected);

        let actual: BTreeSet<(String, String, Option<String>)> =
            list_user_words(&core, "keytao", &root)
                .unwrap()
                .into_iter()
                .filter(|w| !w.remove)
                .map(|w| (w.word, w.code, w.weight))
                .collect();
        let missing: Vec<_> = expected.difference(&actual).cloned().collect();
        let extra: Vec<_> = actual.difference(&expected).cloned().collect();
        assert_eq!(
            actual, expected,
            "multiprocess mismatch: missing={} ({missing:?}), extra={} ({extra:?})",
            missing.len(),
            extra.len()
        );
    }

    #[test]
    fn two_processes_concurrent_removals_preserve_exact_set() {
        use std::io::Write as _;
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[(
                "keytao.extended.dict.yaml",
                "---\nname: keytao.extended\nimport_tables: [keytao.user]\n...\n",
            )],
        );
        let root = dir.path().join("shared-removals-root");
        fs::create_dir_all(&root).unwrap();
        fs::write(
            root.join("keytao.user.dict.yaml"),
            "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n",
        )
        .unwrap();
        let mut initial_removals = String::new();
        for prefix in ["p", "c"] {
            for i in 0..20 {
                initial_removals.push_str(&format!("{prefix}_rseed_{i}\t{prefix}rs{i}\n"));
            }
        }
        fs::write(root.join("keytao.user.remove.txt"), &initial_removals).unwrap();

        let child_out = dir.path().join("child-removals-expected.json");
        let (mut child, _stdout, mut stdin) =
            spawn_child_worker("removals", &root, Some(&child_out));
        writeln!(stdin, "GO").unwrap();
        stdin.flush().unwrap();
        drop(stdin);

        let mut expected = run_removal_ops(&core, &root, "p");
        let status = child.wait().unwrap();
        assert!(status.success(), "child process failed: {status}");
        let child_expected: Vec<(String, String)> =
            serde_json::from_slice(&fs::read(&child_out).unwrap()).unwrap();
        expected.extend(child_expected);

        let actual: BTreeSet<(String, String)> = read_user_word_removals(&root)
            .unwrap()
            .into_iter()
            .map(|w| (w.word, w.code))
            .collect();
        let missing: Vec<_> = expected.difference(&actual).cloned().collect();
        let extra: Vec<_> = actual.difference(&expected).cloned().collect();
        assert_eq!(
            actual, expected,
            "multiprocess removals mismatch: missing={} ({missing:?}), extra={} ({extra:?})",
            missing.len(),
            extra.len()
        );
    }

    #[test]
    fn third_process_holding_lock_causes_every_writer_to_timeout_without_changes() {
        use std::io::Write as _;
        let (dir, _setup_core) = fixture();
        let root = dir.path().join("locked-root");
        fs::create_dir_all(&root).unwrap();
        let dict_path = root.join("keytao.user.dict.yaml");
        let initial_dict = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\nstock_dup\tsd\nkeep\tkp\n";
        fs::write(&dict_path, initial_dict).unwrap();
        let rem_path = root.join("keytao.user.remove.txt");
        let initial_rem = "rem0\tr0\n";
        fs::write(&rem_path, initial_rem).unwrap();

        // Also prepare an isolated runtime dir for apply_quick_add_to_runtime.
        let runtime_dir =
            keytao_core::RuntimeDirs::isolated_user_data_dir(&root, "keytao").unwrap();
        fs::create_dir_all(&runtime_dir).unwrap();
        let runtime_dict_path = runtime_dir.join("keytao.user.dict.yaml");
        let initial_runtime_dict = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n";
        fs::write(&runtime_dict_path, initial_runtime_dict).unwrap();

        let (mut root_holder, _stdout1, mut root_stdin) =
            spawn_child_worker("hold_lock", &root, None);
        let (mut rt_holder, _stdout2, mut rt_stdin) =
            spawn_child_worker("hold_lock", &runtime_dir, None);

        let make_core = || {
            let (d, c) = fixture();
            package(
                &c,
                "keytao",
                &[
                    (
                        "keytao.extended.dict.yaml",
                        "---\nname: keytao.extended\nimport_tables: [keytao.user, keytao.stock]\n...\n",
                    ),
                    (
                        "keytao.stock.dict.yaml",
                        "---\nname: keytao.stock\n...\nstock_dup\tsd\n",
                    ),
                ],
            );
            (d, c)
        };

        let results: Vec<(&str, std::time::Duration, Result<(), String>)> =
            std::thread::scope(|scope| {
                let root_ref = &root;
                let h_quick = scope.spawn(|| {
                    let started = std::time::Instant::now();
                    let res = quick_add_ime_user_word(
                        root_ref,
                        Some("keytao"),
                        Some("keytao"),
                        "快加词",
                        "kjc",
                    )
                    .map(|_| ())
                    .map_err(|e| e.to_string());
                    ("quick_add_ime_user_word", started.elapsed(), res)
                });
                let h_add = scope.spawn(|| {
                    let (_d, c) = make_core();
                    let started = std::time::Instant::now();
                    let res = add_user_word(&c, "keytao", root_ref, "新增词", "xzc", None)
                        .map(|_| ())
                        .map_err(|e| e.to_string());
                    ("add_user_word", started.elapsed(), res)
                });
                let h_batch = scope.spawn(|| {
                    let (_d, c) = make_core();
                    let started = std::time::Instant::now();
                    let res = add_user_words_batch(&c, "keytao", root_ref, "批量词\tplc\n")
                        .map(|_| ())
                        .map_err(|e| e.to_string());
                    ("add_user_words_batch", started.elapsed(), res)
                });
                let h_update = scope.spawn(|| {
                    let (_d, c) = make_core();
                    let started = std::time::Instant::now();
                    let res = update_user_word(
                        &c,
                        "keytao",
                        root_ref,
                        0,
                        "keep",
                        "kp",
                        None,
                        false,
                        "changed",
                        "ch",
                        None,
                    )
                    .map(|_| ())
                    .map_err(|e| e.to_string());
                    ("update_user_word", started.elapsed(), res)
                });
                let h_delete = scope.spawn(|| {
                    let (_d, c) = make_core();
                    let started = std::time::Instant::now();
                    let res = delete_user_word(
                        &c, "keytao", root_ref, 0, "keep", "kp", None, false,
                    )
                    .map_err(|e| e.to_string());
                    ("delete_user_word", started.elapsed(), res)
                });
                let h_remove = scope.spawn(|| {
                    let (_d, c) = make_core();
                    let started = std::time::Instant::now();
                    let res = set_user_word_removed(
                        &c, "keytao", root_ref, "stock_dup", "sd", true,
                    )
                    .map_err(|e| e.to_string());
                    ("set_user_word_removed", started.elapsed(), res)
                });
                let h_reconcile = scope.spawn(|| {
                    let (_d, c) = make_core();
                    let started = std::time::Instant::now();
                    let res = reconcile_user_words(&c, "keytao", root_ref, true)
                        .map(|_| ())
                        .map_err(|e| e.to_string());
                    ("reconcile_user_words", started.elapsed(), res)
                });
                let h_runtime = scope.spawn(|| {
                    let (_d, c) = make_core();
                    let started = std::time::Instant::now();
                    let res = apply_quick_add_to_runtime(
                        &c,
                        "keytao",
                        root_ref,
                        "keytao",
                        &[("keep".into(), "kp".into())],
                    )
                    .map_err(|e| e.to_string());
                    ("apply_quick_add_to_runtime", started.elapsed(), res)
                });

                vec![
                    h_quick.join().unwrap(),
                    h_add.join().unwrap(),
                    h_batch.join().unwrap(),
                    h_update.join().unwrap(),
                    h_delete.join().unwrap(),
                    h_remove.join().unwrap(),
                    h_reconcile.join().unwrap(),
                    h_runtime.join().unwrap(),
                ]
            });

        let _ = writeln!(root_stdin, "RELEASE");
        drop(root_stdin);
        let _ = root_holder.wait();
        let _ = writeln!(rt_stdin, "RELEASE");
        drop(rt_stdin);
        let _ = rt_holder.wait();

        for (name, elapsed, res) in results {
            let err = res.expect_err(&format!("{name} should have failed while lock held"));
            assert!(
                err.contains(USER_WORDS_LOCK_BUSY_MESSAGE),
                "{name} returned unexpected error: {err}"
            );
            if name == "quick_add_ime_user_word" {
                assert!(
                    elapsed >= std::time::Duration::from_millis(800)
                        && elapsed < std::time::Duration::from_secs(10),
                    "{name} expected ~1s wait, got {elapsed:?}"
                );
            } else {
                assert!(
                    elapsed >= std::time::Duration::from_secs(4)
                        && elapsed < std::time::Duration::from_secs(20),
                    "{name} expected ~5s wait, got {elapsed:?}"
                );
            }
        }

        assert_eq!(fs::read_to_string(&dict_path).unwrap(), initial_dict);
        assert_eq!(fs::read_to_string(&rem_path).unwrap(), initial_rem);
        assert_eq!(
            fs::read_to_string(&runtime_dict_path).unwrap(),
            initial_runtime_dict
        );

        // Once released, writers succeed again.
        let (_d, c) = make_core();
        add_user_word(&c, "keytao", &root, "解锁词", "jsc", None).unwrap();
        quick_add_ime_user_word(&root, Some("keytao"), Some("keytao"), "解锁快加", "jskj").unwrap();
        let words: HashSet<String> = list_user_words(&c, "keytao", &root)
            .unwrap()
            .into_iter()
            .map(|w| w.word)
            .collect();
        assert!(words.contains("解锁词"));
        assert!(words.contains("解锁快加"));
    }

    #[test]
    fn eight_threads_over_all_writers_no_deadlock() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables: [keytao.user, keytao.stock]\n...\n",
                ),
                (
                    "keytao.stock.dict.yaml",
                    "---\nname: keytao.stock\n...\nstock_only\tso\n",
                ),
            ],
        );
        let core = std::sync::Arc::new(core);
        let root = dir.path().join("threads-root");
        fs::create_dir_all(&root).unwrap();
        fs::write(
            root.join("keytao.user.dict.yaml"),
            "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n",
        )
        .unwrap();
        let runtime_dir =
            keytao_core::RuntimeDirs::isolated_user_data_dir(&root, "keytao").unwrap();
        fs::create_dir_all(&runtime_dir).unwrap();
        fs::write(
            runtime_dir.join("keytao.user.dict.yaml"),
            "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n",
        )
        .unwrap();

        let quick_added = std::sync::Mutex::new(Vec::<String>::new());
        let quick_busy = std::sync::Mutex::new(Vec::<String>::new());
        std::thread::scope(|scope| {
            let root_ref = &root;
            let quick_added_ref = &quick_added;
            let quick_busy_ref = &quick_busy;
            for tid in 0..8usize {
                let c = std::sync::Arc::clone(&core);
                scope.spawn(move || {
                    for i in 0..15usize {
                        match tid {
                            0 => {
                                add_user_word(
                                    &c,
                                    "keytao",
                                    root_ref,
                                    &format!("t0_{i}"),
                                    &format!("za{i}"),
                                    None,
                                )
                                .unwrap();
                            }
                            1 => {
                                let word = format!("t1_{i}");
                                match quick_add_ime_user_word(
                                    root_ref,
                                    Some("keytao"),
                                    Some("keytao"),
                                    &word,
                                    &format!("zb{i}"),
                                ) {
                                    Ok(_) => quick_added_ref.lock().unwrap().push(word),
                                    Err(err) => {
                                        assert!(
                                            err.to_string().contains(USER_WORDS_LOCK_BUSY_MESSAGE),
                                            "unexpected quick_add error: {err}"
                                        );
                                        quick_busy_ref.lock().unwrap().push(word);
                                    }
                                }
                            }
                            2 => {
                                add_user_words_batch(
                                    &c,
                                    "keytao",
                                    root_ref,
                                    &format!("t2_{i}\tzc{i}\n"),
                                )
                                .unwrap();
                            }
                            3 => {
                                let w = format!("t3_{i}");
                                let cd = format!("zd{i}");
                                add_user_word(&c, "keytao", root_ref, &w, &cd, None).unwrap();
                                update_user_word(
                                    &c,
                                    "keytao",
                                    root_ref,
                                    0,
                                    &w,
                                    &cd,
                                    None,
                                    false,
                                    &format!("t3u_{i}"),
                                    &format!("zdu{i}"),
                                    Some("10".into()),
                                )
                                .unwrap();
                            }
                            4 => {
                                let w = format!("t4_{i}");
                                let cd = format!("ze{i}");
                                add_user_word(&c, "keytao", root_ref, &w, &cd, None).unwrap();
                                delete_user_word(&c, "keytao", root_ref, 0, &w, &cd, None, false)
                                    .unwrap();
                            }
                            5 => {
                                set_user_word_removed(
                                    &c,
                                    "keytao",
                                    root_ref,
                                    &format!("t5_{i}"),
                                    &format!("zf{i}"),
                                    true,
                                )
                                .unwrap();
                            }
                            6 => {
                                let _ = reconcile_user_words(&c, "keytao", root_ref, true).unwrap();
                                let _ = list_user_words(&c, "keytao", root_ref).unwrap();
                                let _ = compare_user_words(&c, "keytao", root_ref).unwrap();
                            }
                            _ => {
                                let w = format!("t7_{i}");
                                let cd = format!("zg{i}");
                                add_user_word(&c, "keytao", root_ref, &w, &cd, None).unwrap();
                                apply_quick_add_to_runtime(
                                    &c,
                                    "keytao",
                                    root_ref,
                                    "keytao",
                                    &[(w, cd)],
                                )
                                .unwrap();
                            }
                        }
                    }
                });
            }
        });

        let words: HashSet<String> = list_user_words(&core, "keytao", &root)
            .unwrap()
            .into_iter()
            .filter(|w| !w.remove)
            .map(|w| w.word)
            .collect();
        for i in 0..15 {
            assert!(words.contains(&format!("t0_{i}")), "missing t0_{i}");
            assert!(words.contains(&format!("t2_{i}")), "missing t2_{i}");
            assert!(words.contains(&format!("t3u_{i}")), "missing t3u_{i}");
            assert!(!words.contains(&format!("t4_{i}")), "t4_{i} not deleted");
            assert!(words.contains(&format!("t7_{i}")), "missing t7_{i}");
        }
        for w in quick_added.into_inner().unwrap() {
            assert!(words.contains(&w), "missing quick-added {w}");
        }
        for w in quick_busy.into_inner().unwrap() {
            assert!(!words.contains(&w), "timed-out quick-add should not write {w}");
        }
        let removals: HashSet<String> = read_user_word_removals(&root)
            .unwrap()
            .into_iter()
            .map(|w| w.word)
            .collect();
        for i in 0..15 {
            assert!(removals.contains(&format!("t5_{i}")), "missing removal t5_{i}");
        }
    }

    #[test]
    fn canonical_scheme_strips_builtin_prefix() {
        assert_eq!(canonical_scheme("builtin/keytao"), "keytao");
        assert_eq!(canonical_scheme("builtin/keytao-dz"), "keytao");
        assert_eq!(canonical_scheme("builtin/xmjd-feiding"), "xmjd");
        assert_eq!(canonical_scheme("builtin/xmjd"), "xmjd");
        assert!(is_windows_sharing_violation(Some(32)));
        assert!(!is_windows_sharing_violation(Some(5)));
        assert!(!is_windows_sharing_violation(None));
        assert!(is_busy_lock_error(&std::io::Error::from(
            std::io::ErrorKind::WouldBlock
        )));
        assert!(!is_busy_lock_error(&std::io::Error::from(
            std::io::ErrorKind::PermissionDenied
        )));
    }

    fn setup_isolated_root(root: &Path, active_pkg: &str) -> PathBuf {
        fs::create_dir_all(root).unwrap();
        let marker = root.join(keytao_core::RuntimeDirs::MIGRATION_MARKER);
        if let Some(parent) = marker.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(
            &marker,
            serde_json::json!({
                "version": keytao_core::RuntimeDirs::MIGRATION_VERSION,
                "runtime_package": active_pkg,
            })
            .to_string(),
        )
        .unwrap();
        if !active_pkg.starts_with("builtin/") {
            fs::create_dir_all(
                root.join("scheme-packages")
                    .join("cloud")
                    .join(active_pkg)
                    .join("files"),
            )
            .unwrap();
        }
        let runtime_dir =
            keytao_core::RuntimeDirs::isolated_user_data_dir(root, active_pkg).unwrap();
        fs::create_dir_all(&runtime_dir).unwrap();
        let resolved = keytao_core::RuntimeDirs::resolve(root, root).unwrap();
        assert_eq!(resolved.user_data_dir, runtime_dir);
        runtime_dir
    }

    #[test]
    fn quick_add_ime_keytao_writes_root_only_and_non_keytao_rolls_back_on_runtime_failure() {
        use std::io::Write as _;
        let dir = tempfile::tempdir().unwrap();

        // Case 1 (keytao): writes ONLY control root (never touches runtime, even if runtime is locked
        // or corrupted) and always reports needs_deploy = true for a newly added word.
        let kt_root = dir.path().join("kt-root");
        let kt_rt = setup_isolated_root(&kt_root, "builtin/keytao");
        let kt_header = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n已有\tyy\n";
        fs::write(kt_root.join("keytao.user.dict.yaml"), kt_header).unwrap();
        fs::write(kt_rt.join("keytao.user.dict.yaml"), b"\xff\xfeinvalid").unwrap();

        // Holding runtime lock does NOT block keytao quick-add; holding root lock DOES (1 s).
        let (mut rt_holder, _out, mut rt_stdin) = spawn_child_worker("hold_lock", &kt_rt, None);
        let res = quick_add_ime_user_word(
            &kt_root,
            Some("builtin/keytao"),
            Some("keytao"),
            "新词",
            "xc",
        )
        .unwrap();
        assert!(!res.already_exists);
        assert!(res.needs_deploy);
        assert!(
            fs::read_to_string(kt_root.join("keytao.user.dict.yaml"))
                .unwrap()
                .contains("新词\txc")
        );
        // Runtime copy was untouched by quick_add_ime_user_word.
        assert_eq!(
            fs::read(kt_rt.join("keytao.user.dict.yaml")).unwrap(),
            b"\xff\xfeinvalid"
        );
        let _ = writeln!(rt_stdin, "RELEASE");
        drop(rt_stdin);
        let _ = rt_holder.wait();

        // Holding root lock causes keytao quick-add to fail after ~1s with root unchanged.
        let before_root = fs::read_to_string(kt_root.join("keytao.user.dict.yaml")).unwrap();
        let (mut root_holder, _out, mut root_stdin) =
            spawn_child_worker("hold_lock", &kt_root, None);
        let started = std::time::Instant::now();
        let err = quick_add_ime_user_word(
            &kt_root,
            Some("builtin/keytao"),
            Some("keytao"),
            "锁词",
            "sc",
        )
        .unwrap_err()
        .to_string();
        let elapsed = started.elapsed();
        let _ = writeln!(root_stdin, "RELEASE");
        drop(root_stdin);
        let _ = root_holder.wait();
        assert!(err.contains(USER_WORDS_LOCK_BUSY_MESSAGE), "{err}");
        assert!(elapsed >= std::time::Duration::from_millis(800));
        assert_eq!(
            fs::read_to_string(kt_root.join("keytao.user.dict.yaml")).unwrap(),
            before_root
        );

        // Case 2 (non-keytao txjx with root file): root lock held -> error, NEITHER file written.
        let tx_root = dir.path().join("tx-root");
        let tx_rt = setup_isolated_root(&tx_root, "txjx");
        let tx_header = "---\nname: txjx.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n原有\tyy\n";
        fs::write(tx_root.join("txjx.user.dict.yaml"), tx_header).unwrap();
        fs::write(tx_rt.join("txjx.user.dict.yaml"), tx_header).unwrap();

        let (mut holder, _out, mut stdin) = spawn_child_worker("hold_lock", &tx_root, None);
        let err = quick_add_ime_user_word(&tx_root, Some("txjx"), Some("txjx"), "星词", "xc")
            .unwrap_err()
            .to_string();
        let _ = writeln!(stdin, "RELEASE");
        drop(stdin);
        let _ = holder.wait();
        assert!(
            err.contains(USER_WORDS_LOCK_BUSY_MESSAGE),
            "expected busy lock error for txjx root, got {err}"
        );
        assert_eq!(
            fs::read_to_string(tx_root.join("txjx.user.dict.yaml")).unwrap(),
            tx_header
        );
        assert_eq!(
            fs::read_to_string(tx_rt.join("txjx.user.dict.yaml")).unwrap(),
            tx_header
        );

        // Case 3 (rev_probe_2b): non-keytao txjx with root + runtime file where runtime write fails
        // -> root is rolled back under lock and Err is returned (no false "added").
        fs::write(tx_rt.join("txjx.user.dict.yaml"), b"\xff\xfeinvalid").unwrap();
        let err = quick_add_ime_user_word(&tx_root, Some("txjx"), Some("txjx"), "回滚词", "hgc")
            .unwrap_err();
        assert!(!err.to_string().is_empty());
        assert_eq!(
            fs::read_to_string(tx_root.join("txjx.user.dict.yaml")).unwrap(),
            tx_header,
            "non-keytao root mirror must be rolled back when runtime write fails"
        );

        // Case 4: runtime-only scheme (no file in control root) writes only runtime file.
        let rt_only_root = dir.path().join("rtonly-root");
        let rt_only = setup_isolated_root(&rt_only_root, "txjx");
        fs::write(rt_only.join("txjx.user.dict.yaml"), tx_header).unwrap();
        let res = quick_add_ime_user_word(
            &rt_only_root,
            Some("txjx"),
            Some("txjx"),
            "仅运行词",
            "jyc",
        )
        .unwrap();
        assert!(!res.already_exists);
        assert!(!rt_only_root.join("txjx.user.dict.yaml").exists());
        assert!(
            fs::read_to_string(rt_only.join("txjx.user.dict.yaml"))
                .unwrap()
                .contains("仅运行词\tjyc")
        );
    }

    #[test]
    fn waiting_writer_never_recreates_removed_runtime_dir() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().join("removed-rt-root");
        let runtime_dir = setup_isolated_root(&root, "txjx");
        let header = "---\nname: txjx.user\n...\n原词\tyc\n";
        fs::write(root.join("txjx.user.dict.yaml"), header).unwrap();
        fs::write(runtime_dir.join("txjx.user.dict.yaml"), header).unwrap();

        let held =
            crate::package_fs::file_lease(&runtime_dir.join(USER_WORDS_LOCK_FILE), false).unwrap();
        let backup = dir.path().join("moved-runtime");
        #[cfg(windows)]
        {
            // On Windows, `file_lease` omits FILE_SHARE_DELETE so an active lease blocks
            // renaming the runtime directory; once released and moved, a writer still fails
            // without recreating the directory.
            assert_eq!(
                fs::rename(&runtime_dir, &backup).unwrap_err().kind(),
                std::io::ErrorKind::PermissionDenied
            );
            drop(held);
            fs::rename(&runtime_dir, &backup).unwrap();
            let result =
                quick_add_ime_user_word(&root, Some("txjx"), Some("txjx"), "不建半目录", "bjbml");
            assert!(
                result.is_err(),
                "quick_add must not succeed into a removed runtime dir: {result:?}"
            );
            assert!(
                !runtime_dir.exists(),
                "writer must never recreate a half runtime directory"
            );
            return;
        }
        #[cfg(not(windows))]
        {
            let root_clone = root.clone();
            let waiter = std::thread::spawn(move || {
                quick_add_ime_user_word(&root_clone, Some("txjx"), Some("txjx"), "不建半目录", "bjbml")
            });

            std::thread::sleep(std::time::Duration::from_millis(60));
            fs::rename(&runtime_dir, &backup).unwrap();
            drop(held);

            let result = waiter.join().unwrap();
            assert!(
                result.is_err(),
                "quick_add must not succeed into a removed runtime dir: {result:?}"
            );
            assert!(
                !runtime_dir.exists(),
                "waiting writer must never recreate a half runtime directory"
            );
        }
    }

    #[test]
    fn reconcile_user_words_scans_124k_stock_dictionary_before_locking() {
        let (dir, core) = fixture();
        let mut table = "---\nname: keytao.phrase\ncolumns: [text, code, weight]\n...\n".to_owned();
        for row in 0..124_000 {
            table.push_str(&format!("词条{row:06}\tcode{row:06}\t100\n"));
        }
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables: [keytao.user, keytao.phrase]\n...\n",
                ),
                ("keytao.phrase.dict.yaml", &table),
            ],
        );
        let root = dir.path();
        fs::write(
            root.join("keytao.user.dict.yaml"),
            "---\nname: keytao.user\n...\n词条000001\tcode000001\n自造词\tzzc\n",
        )
        .unwrap();
        let started = std::time::Instant::now();
        let report = reconcile_user_words(&core, "keytao", root, true).unwrap();
        let elapsed = started.elapsed();
        eprintln!(
            "reconcile_user_words on 124,000-row stock dictionary took {} ms",
            elapsed.as_millis()
        );
        assert_eq!(report.removed.len(), 1);
        assert_eq!(report.removed[0].word, "词条000001");
        let remaining = list_user_words(&core, "keytao", root).unwrap();
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].word, "自造词");
    }

    #[test]
    fn keytao_quick_add_never_detaches_runtime_from_app_edits() {
        let (dir, core) = fixture();
        package(
            &core,
            "keytao",
            &[
                (
                    "keytao.schema.yaml",
                    "schema:\n  schema_id: keytao\ntranslator:\n  dictionary: keytao.extended\n",
                ),
                (
                    "keytao.extended.dict.yaml",
                    "---\nname: keytao.extended\nimport_tables: [keytao.user]\n...\n",
                ),
            ],
        );
        let root = dir.path().join("root");
        let bundled = dir.path().join("bundled");
        fs::create_dir_all(&bundled).unwrap();
        let rt = setup_isolated_root(&root, "builtin/keytao");
        let sources = || {
            let mut m = std::collections::BTreeMap::new();
            m.insert(
                "keytao.schema.yaml".to_string(),
                b"schema:\n  schema_id: keytao\ntranslator:\n  dictionary: keytao.extended\n"
                    .to_vec(),
            );
            m.insert(
                "keytao.extended.dict.yaml".to_string(),
                b"---\nname: keytao.extended\nimport_tables:\n  - keytao.user\n...\n".to_vec(),
            );
            m
        };
        let initial = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n原词\tyc\n";
        fs::write(root.join("keytao.user.dict.yaml"), initial).unwrap();

        // 1. Materialize
        crate::runtime_materialize::prepare_runtime_for_test(
            &root,
            &bundled,
            "builtin/keytao",
            sources(),
            None,
            None,
        )
        .unwrap();

        // 2. Quick add A (IME popup writes control root only and requests deploy)
        let qa = quick_add_ime_user_word(&root, Some("builtin/keytao"), Some("keytao"), "词A", "ca")
            .unwrap();
        assert!(qa.needs_deploy);

        // 3. Materialize (deployment copies root into runtime without creating runtime_overrides)
        crate::runtime_materialize::prepare_runtime_for_test(
            &root,
            &bundled,
            "builtin/keytao",
            sources(),
            None,
            None,
        )
        .unwrap();
        assert!(
            fs::read_to_string(rt.join("keytao.user.dict.yaml"))
                .unwrap()
                .contains("词A\tca")
        );

        // 4. App adds B and deletes A
        add_user_word(&core, "keytao", &root, "词B", "cb", None).unwrap();
        let word_a = list_user_words(&core, "keytao", &root)
            .unwrap()
            .into_iter()
            .find(|w| w.word == "词A")
            .unwrap();
        delete_user_word(
            &core,
            "keytao",
            &root,
            word_a.id,
            &word_a.word,
            &word_a.code,
            word_a.weight.as_deref(),
            word_a.remove,
        )
        .unwrap();

        // 5. Materialize: B must be in runtime and A must NOT be in runtime.
        crate::runtime_materialize::prepare_runtime_for_test(
            &root,
            &bundled,
            "builtin/keytao",
            sources(),
            None,
            None,
        )
        .unwrap();
        let rt_text = fs::read_to_string(rt.join("keytao.user.dict.yaml")).unwrap();
        assert!(rt_text.contains("词B\tcb"), "B missing from runtime:\n{rt_text}");
        assert!(!rt_text.contains("词A\tca"), "A still in runtime:\n{rt_text}");
    }
}
