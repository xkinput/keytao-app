use crate::{
    Core, CoreError,
    package_store::{PackageFile, PackageStore, StoredPackage},
    packages::{safe_path, sha256_reader},
    runtime_materialize::{self, backup_source_overrides, commit_converted_source},
};
use keytao_core::{RuntimeDirs, libjd::MAX_DICTIONARY_TEXT_BYTES};
use serde_yaml::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File},
    io::{BufRead, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
};

const MAX_CONFIG_BYTES: u64 = 1024 * 1024;
const MAX_SCHEMA_SET_BYTES: usize = 16 * 1024 * 1024;
const MAX_DICTIONARY_BYTES: u64 = 512 * 1024 * 1024;
const MAX_ROW_BYTES: u64 = 64 * 1024;

pub(crate) struct ConvertedDictionary {
    pub(crate) schema_id: String,
    pub(crate) schema_name: String,
    pub(crate) text: Vec<u8>,
    pub(crate) skipped: usize,
}

#[derive(Clone)]
struct Source<'a> {
    path: PathBuf,
    manifest: Option<&'a PackageFile>,
}

impl Source<'_> {
    fn open(&self, limit: u64) -> Result<File, CoreError> {
        let metadata = fs::symlink_metadata(&self.path)?;
        if !metadata.is_file() || metadata.len() > limit {
            return Err(CoreError::Other(format!(
                "Rime 文件无效或过大：{}",
                self.path.display()
            )));
        }
        Ok(File::open(&self.path)?)
    }

    fn verify(&self, input: &mut File) -> Result<(), CoreError> {
        if let Some(manifest) = self.manifest {
            if input.metadata()?.len() != manifest.size
                || sha256_reader((&mut *input).take(manifest.size + 1))? != manifest.sha256
            {
                return Err(CoreError::Other(format!(
                    "Rime 文件校验失败：{}",
                    manifest.path
                )));
            }
            input.rewind()?;
        }
        Ok(())
    }

    fn config(&self) -> Result<Vec<u8>, CoreError> {
        let mut input = self.open(MAX_CONFIG_BYTES)?;
        self.verify(&mut input)?;
        let mut bytes = Vec::new();
        input.take(MAX_CONFIG_BYTES + 1).read_to_end(&mut bytes)?;
        if bytes.len() as u64 > MAX_CONFIG_BYTES {
            return Err(CoreError::Other("Rime 配置文件过大".into()));
        }
        Ok(bytes)
    }
}

fn runtime_source(root: &Path, relative: &str) -> Result<Option<Source<'static>>, CoreError> {
    let path = safe_path(root, relative).map_err(CoreError::Other)?;
    match fs::symlink_metadata(&path) {
        Ok(metadata) if metadata.is_file() => Ok(Some(Source {
            path,
            manifest: None,
        })),
        Ok(_) => Err(CoreError::Other(format!("Rime 文件无效：{relative}"))),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn runtime_yaml(root: &Path, relative: &str) -> Result<Option<Value>, CoreError> {
    runtime_source(root, relative)?
        .map(|source| yaml(&source.config()?, relative))
        .transpose()
}

fn yaml(bytes: &[u8], name: &str) -> Result<Value, CoreError> {
    serde_yaml::from_slice(bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes))
        .map_err(|error| CoreError::Other(format!("无法读取 Rime 配置 {name}：{error}")))
}

pub(crate) fn convert(
    core: &Core,
    root: &Path,
    package: &str,
    schema_id: Option<&str>,
    mut progress: impl FnMut(usize, usize),
) -> Result<ConvertedDictionary, CoreError> {
    if package == crate::addon::EASY_EN_ADDON_ID {
        return Err(CoreError::Unsupported(
            "Easy English 不是独立输入方案".into(),
        ));
    }
    let _store_guard = core
        .pending_package
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let store = PackageStore::new(core);
    let (meta, paths) = if crate::package_schemas::is_addon_package_key(package) {
        addon_inventory(&store, package)?
    } else {
        let main = store.checked_package_path(package)?;
        if main.try_exists()? {
            PackageStore::file_inventory_at(&main, package, false)?
        } else if package == "snow_jiandao" {
            addon_inventory(&store, package)?
        } else {
            return Err(CoreError::Other("请先下载或导入此 Rime 方案".into()));
        }
    };
    let files: BTreeMap<_, _> = meta
        .files
        .iter()
        .zip(paths)
        .map(|(file, path)| {
            (
                file.path.clone(),
                Source {
                    path,
                    manifest: Some(file),
                },
            )
        })
        .collect();
    let runtime = RuntimeDirs::isolated_user_data_dir(root, package)
        .ok_or_else(|| CoreError::Other("Rime 方案目录无效".into()))?;
    safe_path(root, &format!("runtime/{package}")).map_err(CoreError::Other)?;
    if meta.import_id.is_some() {
        fs::create_dir_all(&runtime)?;
    }
    let _runtime_guard = runtime
        .is_dir()
        .then(|| runtime_materialize::lock_runtime(&runtime, true))
        .transpose()?;
    let manifest = runtime_materialize::current_manifest(&runtime, package)?;
    let resets = backup_source_overrides(
        root,
        &runtime,
        package,
        files.keys(),
        meta.import_id.as_deref(),
        &manifest,
    )?;
    let runtime_input = |relative: &str| {
        if resets.contains_key(relative) {
            Ok(files.get(relative).cloned())
        } else {
            runtime_source(&runtime, relative)
        }
    };
    let mut configs = Vec::new();
    let mut config_bytes = 0;
    for (name, source) in files.iter().filter(|(path, _)| {
        !path.contains('/')
            && (path.ends_with(".schema.yaml")
                || matches!(
                    path.as_str(),
                    "default.yaml" | "default.custom.yaml" | "default-custom.yaml"
                ))
    }) {
        let config = source.config()?;
        config_bytes += config.len();
        if config_bytes > MAX_SCHEMA_SET_BYTES {
            return Err(CoreError::Other("Rime 方案配置总量过大".into()));
        }
        configs.push((name.clone(), config));
    }
    let schemas =
        crate::package_schemas::enumerate(package, &configs, meta.selected_schemas.as_deref())?;
    let schema = match schema_id {
        Some(id) => schemas
            .iter()
            .find(|schema| schema.id == id)
            .ok_or_else(|| CoreError::Other(format!("找不到 Rime 子方案：{id}")))?,
        None => schemas
            .iter()
            .find(|schema| schema.selected)
            .or_else(|| schemas.first())
            .ok_or_else(|| CoreError::Other("Rime 方案没有可导入的配置".into()))?,
    };
    let id = &schema.id;
    let filename = format!("{id}.schema.yaml");
    let (_, bytes) = configs
        .iter()
        .find(|(name, _)| name == &filename)
        .ok_or_else(|| CoreError::Other(format!("缺少 Rime 方案配置：{filename}")))?;
    let config = yaml(bytes, &filename)?;
    let name = config["schema"]["name"].as_str().unwrap_or(&schema.name);
    let shared = crate::deploy::deploy_shared_data_dir(core, root);
    let compiled = RuntimeDirs::for_package_in_store(root, &shared, &core.env().data_dir, package)
        .filter(|_| resets.is_empty())
        .filter(|dirs| keytao_core::isolated_deploy::rime_package_build_ready(root, dirs))
        .and_then(|dirs| {
            dirs.staging_dir
                .strip_prefix(&runtime)
                .ok()
                .map(Path::to_owned)
        })
        .map(|path| format!("{}/{filename}", path.to_string_lossy().replace('\\', "/")))
        .map(|path| runtime_yaml(&runtime, &path))
        .transpose()?
        .flatten();
    let dictionary = match compiled
        .as_ref()
        .and_then(translator_dictionary)
        .filter(|name| *name != crate::dictionary_editor::projected_name(id))
    {
        Some(dictionary) => dictionary.to_owned(),
        None => {
            let live = runtime_input(&filename)?.map(|s| s.config()).transpose()?;
            let custom = runtime_input(&format!("{id}.custom.yaml"))?
                .map(|s| s.config()).transpose()?.unwrap_or_default();
            crate::dictionary_editor::schema_dictionary(
                live.as_deref().unwrap_or(bytes),
                std::str::from_utf8(&custom).map_err(|e| CoreError::Other(e.to_string()))?,
                |relative| {
                    runtime_input(relative)?
                        .or_else(|| files.get(relative).cloned())
                        .ok_or_else(|| CoreError::Other(format!("缺少 Rime 配置：{relative}")))?
                        .config()
                },
            )?
            .1
        }
    };

    let account_files_follow_control_root = matches!(
        core.env().platform,
        crate::Platform::Android | crate::Platform::Ios
    );
    let dictionaries = collect_tables(
        &dictionary,
        &files,
        &runtime,
        root,
        &manifest,
        &resets,
        account_files_follow_control_root,
    )?;
    let removals: BTreeSet<(String, String)> =
        if matches!(id.as_str(), "keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl") {
            crate::user_words::read_user_word_removals(root)?
                .into_iter()
                .map(|entry| (entry.word, entry.code))
                .collect()
        } else {
            BTreeSet::new()
        };
    let total = dictionaries.len();
    let mut converted = ConvertedDictionary {
        schema_id: id.clone(),
        schema_name: name.into(),
        text: Vec::new(),
        skipped: 0,
    };
    let overlay = crate::dictionary_editor::Overlay::load(&runtime, id)?;
    for row in &overlay.rows {
        append_pair(
            row.word.as_bytes(),
            row.code.as_bytes(),
            &mut converted.text,
            &mut converted.skipped,
        )?;
    }
    for (index, table) in dictionaries.into_iter().enumerate() {
        progress(index + 1, total);
        let filter = if table.is_user { None } else { Some(&removals) };
        append_rows(
            &table,
            filter,
            &overlay,
            &mut converted.text,
            &mut converted.skipped,
        )?;
    }
    if converted.text.is_empty() {
        return Err(CoreError::Unsupported(format!(
            "{name} 没有可导入的词条，ime-jd 支持 1 至 6 位小写字母编码及前置分号",
        )));
    }
    if let Some(generation) = meta.import_id
        && manifest.source_generation.as_deref() != Some(generation.as_str())
    {
        commit_converted_source(
            &runtime,
            package,
            manifest,
            generation,
            &resets,
            |relative| {
                let source = &files[relative];
                (&source.path, source.manifest.unwrap())
            },
        )?;
    }
    Ok(converted)
}

fn addon_inventory(
    store: &PackageStore<'_>,
    package: &str,
) -> Result<(StoredPackage, Vec<PathBuf>), CoreError> {
    let directory = store.checked_addon_path(package)?;
    if !directory.try_exists()? {
        return Err(CoreError::Other("请先下载或导入此 Rime 方案".into()));
    }
    crate::addon_store::validate_directory(&directory, package)?;
    let manifest = runtime_source(&directory, "package.json")?
        .ok_or_else(|| CoreError::Other("附加方案缺少词库清单".into()))?;
    let meta: StoredPackage = serde_json::from_slice(&manifest.config()?)?;
    let files = safe_path(&directory, "files").map_err(CoreError::Other)?;
    let paths = meta
        .files
        .iter()
        .map(|file| safe_path(&files, &file.path))
        .collect::<Result<Vec<_>, _>>()
        .map_err(CoreError::Other)?;
    Ok((meta, paths))
}

fn translator_dictionary(schema: &Value) -> Option<&str> {
    dictionary_namespace(schema).and_then(|namespace| schema[namespace]["dictionary"].as_str())
}

pub(crate) fn dictionary_namespace(schema: &Value) -> Option<&str> {
    if schema["translator"]["dictionary"]
        .as_str()
        .is_some_and(|name| !name.is_empty())
    {
        return Some("translator");
    }
    if let Some(translators) = schema["engine"]["translators"].as_sequence() {
        for component in translators.iter().filter_map(Value::as_str) {
            let (name, namespace) = component
                .split_once('@')
                .unwrap_or((component, "translator"));
            if matches!(name, "table_translator" | "script_translator")
                && schema[namespace.trim_start_matches('~')]["dictionary"]
                    .as_str()
                    .is_some_and(|name| !name.is_empty())
            {
                return Some(namespace.trim_start_matches('~'));
            }
        }
    }
    None
}

struct Table<'a> {
    source: Source<'a>,
    text_column: usize,
    code_column: Option<usize>,
    data_offset: u64,
    is_user: bool,
}

fn collect_tables<'a>(
    dictionary: &str,
    files: &BTreeMap<String, Source<'a>>,
    runtime: &Path,
    control_root: &Path,
    manifest: &crate::runtime_materialize::Manifest,
    resets: &BTreeMap<String, String>,
    account_files_follow_control_root: bool,
) -> Result<Vec<Table<'a>>, CoreError> {
    let mut all = Vec::new();
    let mut completed = BTreeSet::new();
    let mut visiting = BTreeSet::new();
    let mut pending = vec![(dictionary.to_owned(), false)];
    let mut total_bytes = 0u64;
    while let Some((name, leave)) = pending.pop() {
        if leave {
            visiting.remove(&name);
            completed.insert(name);
            continue;
        }
        if completed.contains(&name) {
            continue;
        }
        if !visiting.insert(name.clone()) {
            return Err(CoreError::Other(format!("Rime 词库引用形成循环：{name}")));
        }
        let relative = format!("{name}.dict.yaml");
        crate::packages::validate_relative(&relative).map_err(CoreError::Other)?;
        let stored = files.get(&relative);
        let is_user = name.ends_with(".user");
        let mut live = if resets.contains_key(&relative) {
            None
        } else {
            runtime_source(runtime, &relative)?
        };
        // A materialized copy may predate a package upgrade.
        let tracked = manifest.fingerprint(&relative);
        let modified = manifest.manually_edited(&relative) || match (&live, tracked) {
            (Some(live), Some(hash)) => sha256_reader(live.open(MAX_DICTIONARY_BYTES)?)? != *hash,
            _ => false,
        };
        if account_files_follow_control_root && relative == crate::account::USER_DICTIONARY {
            if let Some(root_source) = runtime_source(control_root, &relative)? {
                live = Some(root_source);
            }
        } else if !modified {
            if is_user {
                live = runtime_source(control_root, &relative)?.or(live);
            } else if stored.is_some()
                && tracked.is_some()
                && !manifest.generated.contains_key(&relative)
            {
                live = None;
            }
        }
        let source = live
            .or_else(|| stored.cloned())
            .ok_or_else(|| CoreError::Other(format!("缺少 Rime 词库：{name}")))?;
        let input = source.open(MAX_DICTIONARY_BYTES)?;
        total_bytes = total_bytes.saturating_add(input.metadata()?.len());
        if total_bytes > MAX_DICTIONARY_BYTES || all.len() >= 10_000 {
            return Err(CoreError::Other("待转换的 Rime 词库过大".into()));
        }
        let (config, data_offset) = read_header(BufReader::new(input), &name)?;
        let (text_column, code_column) = dictionary_columns(&config, &name)?;
        all.push(Table {
            source,
            text_column,
            code_column,
            data_offset,
            is_user,
        });
        pending.push((name, true));
        if let Some(imports) = config.get("import_tables").filter(|value| !value.is_null()) {
            let imports = imports
                .as_sequence()
                .ok_or_else(|| CoreError::Other("Rime 词库 import_tables 必须为列表".into()))?;
            if imports.len() > 10_000 || pending.len() + imports.len() > 20_000 {
                return Err(CoreError::Other("Rime 词库引用过多".into()));
            }
            for child in imports.iter().rev() {
                let child = child
                    .as_str()
                    .filter(|child| !child.is_empty())
                    .ok_or_else(|| CoreError::Other("Rime 词库引用无效".into()))?;
                pending.push((child.to_owned(), false));
            }
        }
    }
    Ok(all)
}

fn read_header(mut input: impl BufRead, name: &str) -> Result<(Value, u64), CoreError> {
    let mut header = Vec::new();
    let mut line = Vec::new();
    let mut data_offset = 0;
    loop {
        line.clear();
        let read = (&mut input)
            .take(MAX_CONFIG_BYTES + 1 - data_offset)
            .read_until(b'\n', &mut line)?;
        if read == 0 {
            break;
        }
        data_offset += read as u64;
        if data_offset > MAX_CONFIG_BYTES {
            return Err(CoreError::Other(format!("Rime 词库表头过大：{name}")));
        }
        // Match librime's header trimming without changing the TSV byte offset.
        let content = line.trim_ascii_end();
        header.extend_from_slice(content);
        header.push(b'\n');
        if content.trim_ascii_start() == b"..." {
            break;
        }
    }
    Ok((yaml(&header, name)?, data_offset))
}

fn dictionary_columns(config: &Value, name: &str) -> Result<(usize, Option<usize>), CoreError> {
    let Some(columns) = config.get("columns") else {
        return Ok((0, Some(1)));
    };
    let columns = columns
        .as_sequence()
        .ok_or_else(|| CoreError::Other(format!("Rime 词库列格式无效：{name}")))?;
    let position = |key| {
        columns
            .iter()
            .position(|column| column.as_str() == Some(key))
    };
    let text =
        position("text").ok_or_else(|| CoreError::Other(format!("Rime 词库缺少文本列：{name}")))?;
    Ok((text, position("code")))
}

fn append_rows(
    table: &Table<'_>,
    removals: Option<&BTreeSet<(String, String)>>,
    overlay: &crate::dictionary_editor::Overlay,
    output: &mut Vec<u8>,
    skipped: &mut usize,
) -> Result<(), CoreError> {
    let mut input = table.source.open(MAX_DICTIONARY_BYTES)?;
    table.source.verify(&mut input)?;
    input.seek(SeekFrom::Start(table.data_offset))?;
    let mut reader = BufReader::new(input.take(MAX_DICTIONARY_BYTES));
    let mut line = Vec::new();
    let mut comments = true;
    loop {
        line.clear();
        if (&mut reader)
            .take(MAX_ROW_BYTES + 1)
            .read_until(b'\n', &mut line)?
            == 0
        {
            break;
        }
        if line.len() as u64 > MAX_ROW_BYTES {
            return Err(CoreError::Other("Rime 词库中有过长的词条".into()));
        }
        let line = line.strip_suffix(b"\n").unwrap_or(&line);
        let line = line.strip_suffix(b"\r").unwrap_or(line);
        if line.iter().all(u8::is_ascii_whitespace) {
            continue;
        }
        if comments && line.starts_with(b"#") {
            comments = line != b"# no comment";
            continue;
        }
        let (Some(word), Some(code)) = (
            line.split(|&byte| byte == b'\t').nth(table.text_column),
            table
                .code_column
                .and_then(|column| line.split(|&byte| byte == b'\t').nth(column)),
        ) else {
            *skipped += 1;
            continue;
        };
        let word = trim_spaces(word);
        let code = trim_spaces(code);
        if (!overlay.is_empty() || removals.is_some_and(|set| !set.is_empty()))
            && let (Ok(word_str), Ok(code_str)) =
                (std::str::from_utf8(word), std::str::from_utf8(code))
            && (overlay.suppresses(word_str, code_str)
                || removals.is_some_and(|set| set.contains(&(word_str.into(), code_str.into()))))
        {
            continue;
        }
        append_pair(word, code, output, skipped)?;
    }
    Ok(())
}

fn append_pair(word: &[u8], code: &[u8], output: &mut Vec<u8>, skipped: &mut usize) -> Result<(), CoreError> {
        if !compatible(word, code) { *skipped += 1; return Ok(()); }
        if output.len() + word.len() + code.len() + 2 > MAX_DICTIONARY_TEXT_BYTES {
            return Err(CoreError::Other("转换后的 ime-jd 词库超过 64 MiB".into()));
        }
        output.extend_from_slice(word);
        output.push(b'\t');
        output.extend_from_slice(code);
        output.push(b'\n');
    Ok(())
}

fn trim_spaces(mut bytes: &[u8]) -> &[u8] {
    while let Some(rest) = bytes.strip_prefix(b" ") {
        bytes = rest;
    }
    while let Some(rest) = bytes.strip_suffix(b" ") {
        bytes = rest;
    }
    bytes
}

fn compatible(word: &[u8], code: &[u8]) -> bool {
    let mut keys = code.iter().copied().skip_while(|&key| key == b';');
    !word.is_empty()
        && word.len() <= 1023
        && !word.starts_with(b"#")
        && !word.iter().any(u8::is_ascii_control)
        && std::str::from_utf8(word).is_ok()
        && (1..=6).contains(&code.len())
        && keys.all(|key| key.is_ascii_lowercase())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AppEnv, CoreEvent, EventSink, Platform, packages};
    use std::sync::Arc;

    struct Sink;
    impl EventSink for Sink {
        fn emit(&self, _: CoreEvent) {}
    }

    fn core_for_platform(root: &Path, platform: Platform) -> Arc<Core> {
        Core::new(
            AppEnv {
                data_dir: root.join("app"),
                cache_dir: root.join("cache"),
                resource_dir: root.join("resources"),
                app_version: "test".into(),
                platform,
            },
            Arc::new(Sink),
        )
        .unwrap()
    }

    fn core(root: &Path) -> Arc<Core> {
        core_for_platform(root, Platform::Android)
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    #[ignore = "requires the bundled ime-jd engine"]
    async fn refreshing_an_inactive_dictionary_keeps_the_selected_package() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let core = core(root);
        crate::package_migration::ensure_before_write(&core, root).await.unwrap();
        crate::libjd::set_input_engine(&core, root, "libjd_engine").unwrap();
        let original = "name: fixture\nversion: '1'\nsort: original\n...\n旧\tf\n";
        for key in ["keytao", "xmjd"] {
            let files = [
                (format!("{key}.schema.yaml"), format!("schema: {{schema_id: {key}, name: {key}}}\ntranslator: {{dictionary: fixture}}\n").into_bytes()),
                ("fixture.dict.yaml".to_owned(), original.as_bytes().to_vec()),
            ];
            let archive = packages::archive_from_files(&files).unwrap();
            packages::store_cloud_archive(&core, key, None, "official", None, &archive, root).unwrap();
            crate::dictionary_editor::ensure_runtime(&core, root, key).unwrap();
            crate::libjd::import_package(&core, root, key, Some(key)).await.unwrap();
        }
        let library = keytao_core::libjd::bundled_engine_library().unwrap();
        let stamp = keytao_core::ReloadStamp::path(root);
        for (engine, word) in [("libjd_engine", "新"), ("rime", "改")] {
            crate::libjd::set_input_engine(&core, root, engine).unwrap();
            let previous = fs::read(&stamp).unwrap();
            fs::write(root.join("runtime/keytao/fixture.dict.yaml"), original.replace('旧', word)).unwrap();
            assert_eq!(crate::libjd::refresh_package(&core, root, "keytao", Some("keytao-yjl")).await.unwrap(), None);
            assert_eq!(crate::libjd::refresh_package(&core, root, "keytao", Some("keytao")).await.unwrap(), Some(0));
            assert_eq!(RuntimeDirs::active_package_key(root).as_deref(), Some("xmjd"));
            assert_eq!(fs::read(&stamp).unwrap(), previous);
            for (key, expected) in [("keytao", word), ("xmjd", "旧")] {
                let (dict, schema) = keytao_core::libjd::imported_dictionary(&core.env().data_dir, key).unwrap();
                let preview = unsafe { keytao_core::jd_backend::JdBackend::load_dictionary(&library, &dict, 5, schema) }
                    .unwrap().preview_candidates();
                assert_eq!(preview.candidates[0].text, expected);
            }
        }
    }

    #[test]
    fn converts_selected_schema_in_import_order_with_runtime_user_words() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let core = core(root);
        let files: Vec<_> = [
            ("default.yaml", "schema_list: [{schema: main}, {schema: other}]\n"),
            ("default.custom.yaml", "patch: {schema_list: [{schema: other}, {schema: main}]}\n"),
            ("other.schema.yaml", "schema: {schema_id: other, name: 另一方案}\ntranslator: {dictionary: other}\n"),
            ("other.dict.yaml", "name: other\n...\n另\tbc\n"),
            ("main.schema.yaml", "schema: {schema_id: main, name: 测试}\ntranslator: {dictionary: main}\n"),
            ("main.dict.yaml", "---\nname: main\ncolumns: [code, text, weight]\nimport_tables: [dicts/first, dicts/last, main.user]\n...\r\nab\t主\t50\r\nabcdefgh\t长\t0\r\n"),
            ("dicts/first.dict.yaml", "name: first\nimport_tables: [dicts/shared]\n...\n一\tab\n"),
            ("dicts/shared.dict.yaml", "name: shared\n...\n共享\tab\n拼音\tni hao\n"),
            ("dicts/last.dict.yaml", "# Dictionary\t\r\n\t\r\n---\t\r\nname: last\t\r\ncolumns: [code, text]\t\r\nimport_tables: [dicts/shared]\t# Shared entries\r\n...\t\r\n;;a\t末\r\n"),
            ("main.user.dict.yaml", "name: main.user\n...\n旧\tab\n"),
        ].into_iter().map(|(name, content)| (name.into(), content.as_bytes().to_vec())).collect();
        let archive = packages::archive_from_files(&files).unwrap();
        packages::store_cloud_archive(
            &core,
            "keytao",
            Some("test"),
            "official",
            None,
            &archive,
            root,
        )
        .unwrap();
        let runtime = root.join("runtime/keytao");
        fs::create_dir_all(&runtime).unwrap();
        fs::write(runtime.join(".keytao-current-schema"), "main\n").unwrap();
        fs::write(
            runtime.join("user.yaml"),
            "var: {previously_selected_schema: main}\n",
        )
        .unwrap();
        fs::write(
            runtime.join("main.user.dict.yaml"),
            "name: main.user\n...\n新\tab\n",
        )
        .unwrap();

        let shared = crate::deploy::deploy_shared_data_dir(&core, root);
        let dirs = RuntimeDirs::for_package_in_store(root, &shared, &core.env().data_dir, "keytao")
            .unwrap();
        fs::create_dir_all(&dirs.staging_dir).unwrap();
        fs::write(
            dirs.staging_dir.join("main.schema.yaml"),
            "translator: {dictionary: obsolete}\n",
        )
        .unwrap();

        let default = convert(&core, root, "keytao", None, |_, _| {}).unwrap();
        assert_eq!(default.schema_id, "other");
        assert_eq!(default.schema_name, "另一方案");
        assert_eq!(default.text, "另\tbc\n".as_bytes());

        crate::package_schemas::set_package_schemas(&core, "keytao", &["other".into()]).unwrap();
        let mut progress = Vec::new();
        let result = convert(&core, root, "keytao", Some("main"), |i, n| {
            progress.push((i, n));
        })
        .unwrap();
        assert_eq!(result.schema_id, "main");
        assert_eq!(result.schema_name, "测试");
        assert_eq!(
            result.text,
            "主\tab\n一\tab\n共享\tab\n末\t;;a\n新\tab\n".as_bytes()
        );
        assert_eq!(result.skipped, 2);
        assert_eq!(progress, [(1, 5), (2, 5), (3, 5), (4, 5), (5, 5)]);
        let error = convert(
            &core,
            root,
            "keytao",
            Some("missing"),
            |_, _| unreachable!(),
        )
        .err()
        .unwrap();
        assert!(error.to_string().contains("找不到 Rime 子方案：missing"));
    }

    #[test]
    fn converted_package_materializes_for_dictionary_browsing() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let core = core(root);
        let archive = packages::archive_from_files(&[
            (
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}\ntranslator: {dictionary: fixture}\n".to_vec(),
            ),
            (
                "fixture.dict.yaml".into(),
                "name: fixture\n...\n词\ta\n".as_bytes().to_vec(),
            ),
        ])
        .unwrap();
        packages::store_cloud_archive_reader(
            &core,
            "keytao",
            Some("v1"),
            "official",
            None,
            std::io::Cursor::new(&archive),
            root,
            None,
        )
        .unwrap();

        let converted = convert(&core, root, "keytao", None, |_, _| {}).unwrap();
        assert_eq!(converted.text, "词\ta\n".as_bytes());
        let runtime = root.join("runtime/keytao");
        assert!(
            runtime_materialize::current_manifest(&runtime, "keytao")
                .unwrap()
                .source_generation
                .is_some()
        );

        crate::dictionary_editor::ensure_runtime(&core, root, "keytao").unwrap();
        let page =
            crate::dictionary_editor::browse(root, "keytao", "keytao", "", false, 0, 10).unwrap();
        assert_eq!(page.total, 1);
        assert_eq!(page.rows[0].word, "词");
    }

    #[test]
    fn reimport_generation_converts_source_dictionary_and_backs_up_edit() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let core = core(root);
        let dictionary = "fixture.dict.yaml";
        let original = "name: fixture\n...\n旧\ta\n";
        let edit = "name: fixture\n...\n新\tb\n";
        let archive = packages::archive_from_files(&[
            (
                "keytao.schema.yaml".into(),
                b"schema: {schema_id: keytao}\ntranslator: {dictionary: fixture}\n".to_vec(),
            ),
            (dictionary.into(), original.as_bytes().to_vec()),
        ])
        .unwrap();
        let import = || {
            packages::store_cloud_archive_reader(
                &core,
                "keytao",
                Some("v1"),
                "official",
                None,
                std::io::Cursor::new(&archive),
                root,
                None,
            )
            .unwrap()
        };
        import();
        crate::dictionary_editor::ensure_runtime(&core, root, "keytao").unwrap();
        let runtime = root.join("runtime/keytao");
        fs::write(runtime.join(dictionary), edit).unwrap();
        assert_eq!(
            convert(&core, root, "keytao", None, |_, _| {})
                .unwrap()
                .text,
            "新\tb\n".as_bytes()
        );

        import();
        let converted = convert(&core, root, "keytao", None, |_, _| {}).unwrap();
        assert_eq!(converted.text, "旧\ta\n".as_bytes());
        assert_eq!(
            fs::read_to_string(runtime.join(dictionary)).unwrap(),
            original
        );
        let backup = fs::read_dir(root.join("migrations"))
            .unwrap()
            .map(|entry| entry.unwrap())
            .find(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with("removed-keytao-")
            })
            .unwrap();
        assert_eq!(
            fs::read_to_string(backup.path().join(dictionary)).unwrap(),
            edit
        );
        assert_eq!(
            convert(&core, root, "keytao", None, |_, _| {})
                .unwrap()
                .text,
            converted.text
        );
    }

    #[test]
    fn converts_an_unmaterialized_addon_from_the_addon_store() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let core = core(root);
        let source = tempfile::tempdir().unwrap();
        let files = [
            (
                "rime_ice.schema.yaml",
                "schema: {schema_id: rime_ice}\ntranslator: {dictionary: rime_ice}\n",
            ),
            ("rime_ice.dict.yaml", "name: rime_ice\n...\n冰\tbing\n"),
        ]
        .into_iter()
        .map(|(path, text)| {
            fs::write(source.path().join(path), text).unwrap();
            serde_json::json!({
                "path": path,
                "sha256": sha256_reader(text.as_bytes()).unwrap(),
                "size": text.len(),
            })
        })
        .collect::<Vec<_>>();
        let manifest = serde_json::json!({
            "format": 1,
            "version": "test",
            "source": "official",
            "archive_sha256": "a".repeat(64),
            "files": files,
        });
        crate::addon_store::AddonStore::new(&core, root, "rime_ice")
            .unwrap()
            .commit_isolated(source.path(), &serde_json::to_vec(&manifest).unwrap())
            .unwrap();

        let mut progress = Vec::new();
        let result = convert(&core, root, "rime_ice", Some("rime_ice"), |i, n| {
            progress.push((i, n))
        })
        .unwrap();
        assert_eq!(result.schema_id, "rime_ice");
        assert_eq!(result.text, "冰\tbing\n".as_bytes());
        assert_eq!(progress, [(1, 1)]);
    }

    #[test]
    fn refuses_cycles_and_import_paths_outside_the_runtime() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        for import in ["main", "../external"] {
            fs::write(
                root.join("main.dict.yaml"),
                format!("name: main\nimport_tables: ['{import}']\n...\n"),
            )
            .unwrap();
            assert!(
                collect_tables(
                    "main",
                    &BTreeMap::new(),
                    root,
                    root,
                    &Default::default(),
                    &BTreeMap::new(),
                    false,
                )
                .is_err()
            );
        }
    }

    #[test]
    fn convert_includes_control_root_user_dict_and_honors_removals() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let core = core(root);
        let files: Vec<_> = [
            (
                "keytao.schema.yaml",
                "schema: {schema_id: keytao}\ntranslator: {dictionary: keytao.extended}\n",
            ),
            (
                "keytao.extended.dict.yaml",
                "---\nname: keytao.extended\nimport_tables:\n  - keytao.base\n  - keytao.user\n...\n",
            ),
            (
                "keytao.base.dict.yaml",
                "---\nname: keytao.base\n...\n保留词\tblci\n移除词\tycci\n",
            ),
            (
                "keytao.user.dict.yaml",
                "---\nname: keytao.user\n...\n旧词\tjuci\n",
            ),
        ]
        .into_iter()
        .map(|(name, content)| (name.into(), content.as_bytes().to_vec()))
        .collect();
        let archive = packages::archive_from_files(&files).unwrap();
        packages::store_cloud_archive(
            &core,
            "keytao",
            Some("test"),
            "official",
            None,
            &archive,
            root,
        )
        .unwrap();
        // Control-root user dict takes precedence over stored/runtime copies.
        fs::write(
            root.join("keytao.user.dict.yaml"),
            "---\nname: keytao.user\n...\n新自造词\txzzc\n",
        )
        .unwrap();
        // Stock removal list filters out matching entries.
        fs::write(root.join("keytao.user.remove.txt"), "移除词\tycci\n").unwrap();

        let result = convert(&core, root, "keytao", Some("keytao"), |_, _| {}).unwrap();
        let text = String::from_utf8(result.text).unwrap();
        assert!(text.contains("保留词\tblci\n"));
        assert!(text.contains("新自造词\txzzc\n"));
        assert!(!text.contains("移除词\tycci\n"));
        assert!(!text.contains("旧词\tjuci\n"));
    }

    #[test]
    fn dictionary_editor_converts_live_rows_and_preserves_scheme_order() {
        use crate::dictionary_editor::{browse, edit, ensure_runtime};
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let core = core(root);
        let dictionary = "name: sample\nversion: '1'\nsort: original\n...\n甲\tf\n乙\tf\n丙\tf\n";
        let files = [
            (
                "keytao.schema.yaml",
                "schema: {schema_id: keytao}\ntranslator: {dictionary: sample}\n",
            ),
            ("sample.dict.yaml", dictionary),
            (
                "keytao-yjl.schema.yaml",
                "schema: {schema_id: keytao-yjl}\ntranslator: {dictionary: sample}\n",
            ),
        ]
        .into_iter()
        .map(|(name, text)| (name.into(), text.as_bytes().to_vec()))
        .collect::<Vec<_>>();
        let archive = packages::archive_from_files(&files).unwrap();
        packages::store_cloud_archive(&core, "keytao", None, "official", None, &archive, root)
            .unwrap();
        ensure_runtime(&core, root, "keytao").unwrap();
        let words = ["甲", "乙", "丙"].map(String::from);
        let order = ["乙", "甲"].map(String::from);
        edit(
            &core,
            None,
            root,
            "keytao",
            "keytao",
            "f",
            &words,
            &order,
            Some(("丙", "g", "丙")),
            false,
        )
        .unwrap();
        fs::write(
            root.join("runtime/keytao/sample.dict.yaml"),
            format!("{dictionary}丁\tf\n"),
        )
        .unwrap();
        let other = browse(root, "keytao", "keytao-yjl", "f", true, 0, 10).unwrap();
        assert_eq!(
            other
                .rows
                .iter()
                .map(|r| r.word.as_str())
                .collect::<Vec<_>>(),
            ["甲", "乙", "丙", "丁"]
        );
        let converted = convert(&core, root, "keytao", Some("keytao"), |_, _| {}).unwrap();
        assert_eq!(converted.text, "乙\tf\n甲\tf\n丙\tg\n丁\tf\n".as_bytes());
        #[cfg(target_os = "macos")]
        if let Some(library) = std::env::var_os("LIBJD_TEST_ENGINE_LIBRARY") {
            let library = Path::new(&library);
            let dictionary = root.join("test.bin");
            let schema = keytao_core::SchemaInfo {
                id: "keytao".into(),
                name: "Fixture".into(),
            };
            let preview = unsafe {
                keytao_core::jd_backend::JdBackend::build_dictionary(
                    library,
                    &converted.text,
                    &dictionary,
                )
                .unwrap();
                keytao_core::jd_backend::JdBackend::load_dictionary(library, &dictionary, 5, schema)
                    .unwrap()
                    .preview_candidates()
            };
            assert_eq!(
                preview
                    .candidates
                    .iter()
                    .map(|c| c.text.as_str())
                    .collect::<Vec<_>>(),
                ["乙", "甲", "丁"]
            );
        }
    }

    #[test]
    fn phone_detached_runtime_user_dict_reads_control_root_without_healing_while_desktop_keeps_manual_edit()
     {
        for phone in [Platform::Android, Platform::Ios] {
            check_detached_runtime_user_dict(phone);
        }
    }

    fn check_detached_runtime_user_dict(phone: Platform) {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let phone_core = core_for_platform(root, phone);
        let bundled = root.join("bundled");
        fs::create_dir_all(&bundled).unwrap();

        let schema = "schema: {schema_id: keytao}\ntranslator: {dictionary: keytao.extended}\n";
        let extended = "---\nname: keytao.extended\nimport_tables:\n  - keytao.base\n  - keytao.user\n...\n";
        let base = "---\nname: keytao.base\n...\n保留基词\tbljc\n已删基词\tysjc\n";
        let files: Vec<_> = [
            ("keytao.schema.yaml", schema),
            ("keytao.extended.dict.yaml", extended),
            ("keytao.base.dict.yaml", base),
        ]
        .into_iter()
        .map(|(name, content)| (name.into(), content.as_bytes().to_vec()))
        .collect();
        let archive = packages::archive_from_files(&files).unwrap();
        packages::store_cloud_archive(
            &phone_core,
            "keytao",
            Some("v1"),
            "official",
            None,
            &archive,
            root,
        )
        .unwrap();

        let initial_dict = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n保留词\tblc\n已删词\tysc\n";
        fs::write(root.join(crate::account::USER_DICTIONARY), initial_dict).unwrap();
        fs::write(root.join(crate::account::USER_WORD_REMOVALS), "已删基词\tysjc\n").unwrap();

        // Create a detached runtime copy (recorded as runtime_overrides, like a broken v3.0.4 Android device).
        let desktop_core = core_for_platform(root, Platform::MacOs);
        runtime_materialize::materialize_installed_package(&desktop_core, root, &bundled, "keytao")
            .unwrap();
        let runtime = RuntimeDirs::isolated_user_data_dir(root, "keytao").unwrap();
        let detached_runtime_dict = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n已删词\tysc\n手改词\tsgc\n";
        fs::write(
            runtime.join(crate::account::USER_DICTIONARY),
            detached_runtime_dict,
        )
        .unwrap();
        runtime_materialize::materialize_installed_package(&desktop_core, root, &bundled, "keytao")
            .unwrap();
        assert!(
            runtime_materialize::current_manifest(&runtime, "keytao")
                .unwrap()
                .manually_edited(crate::account::USER_DICTIONARY)
        );

        // App deletes 已删词 from control root; IME popup adds 弹窗新词 (root-only).
        let after_app_delete = "---\nname: keytao.user\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n保留词\tblc\n";
        fs::write(root.join(crate::account::USER_DICTIONARY), after_app_delete).unwrap();
        crate::user_words::quick_add_ime_user_word(
            root,
            Some("keytao"),
            Some("keytao"),
            "弹窗新词",
            "tcxc",
        )
        .unwrap();

        // Android ime-jd convert (and a second refresh) must read control root, leave runtime untouched,
        // and never resurrect 已删词 or merge 手改词 into control root.
        for _ in 0..2 {
            let converted =
                convert(&phone_core, root, "keytao", Some("keytao"), |_, _| {}).unwrap();
            let text = String::from_utf8(converted.text).unwrap();
            assert!(text.contains("弹窗新词\ttcxc\n"), "missing popup word:\n{text}");
            assert!(text.contains("保留词\tblc\n"), "missing kept word:\n{text}");
            assert!(!text.contains("已删词\tysc\n"), "deleted word leaked:\n{text}");
            assert!(!text.contains("已删基词\tysjc\n"), "removed stock word leaked:\n{text}");
            assert!(!text.contains("手改词\tsgc\n"), "detached runtime word leaked:\n{text}");
            assert_eq!(
                fs::read_to_string(runtime.join(crate::account::USER_DICTIONARY)).unwrap(),
                detached_runtime_dict
            );
            assert!(
                !fs::read_to_string(root.join(crate::account::USER_DICTIONARY))
                    .unwrap()
                    .contains("已删词")
            );
        }

        // Windows, macOS, and Linux still honor the hand-edited runtime file.
        for platform in [Platform::Windows, Platform::MacOs, Platform::Linux] {
            let core = core_for_platform(root, platform);
            let converted = convert(&core, root, "keytao", Some("keytao"), |_, _| {}).unwrap();
            let text = String::from_utf8(converted.text).unwrap();
            assert!(
                text.contains("手改词\tsgc\n"),
                "{platform:?} should keep hand-edited runtime dictionary:\n{text}"
            );
            assert!(!text.contains("弹窗新词\ttcxc\n"));
        }
    }
}
