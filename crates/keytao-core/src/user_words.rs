//! Lightweight streaming user-word quick-add for memory-constrained IME processes (e.g. iOS keyboard extension).
//!
//! Uses O(1) heap memory (8 KB read/write buffers, single reused line buffer) regardless of
//! user dictionary size, while holding the same cross-process `.keytao-user-words.lock` lock
//! as `keytao-app-core`.

use std::{
    fs::{self, File, OpenOptions},
    io::{self, BufRead, BufReader, BufWriter, Write},
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::{Duration, Instant},
};

use serde::Serialize;

pub const USER_DICTIONARY: &str = "keytao.user.dict.yaml";
pub const USER_WORDS_LOCK_FILE: &str = ".keytao-user-words.lock";
pub const USER_WORDS_LOCK_BUSY_MESSAGE: &str = "词库正被其他程序使用，请稍后重试";
pub const QUICK_ADD_LOCK_TIMEOUT: Duration = Duration::from_secs(1);
pub const QUICK_ADD_LOCK_RETRY_STEP: Duration = Duration::from_millis(10);
pub const QUICK_ADD_MAX_WORD_BYTES: usize = 256;
pub const QUICK_ADD_MAX_CODE_BYTES: usize = 128;
pub const QUICK_ADD_MAX_PATH_BYTES: usize = 4096;

const IO_BUF_CAPACITY: usize = 8 * 1024;
static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct QuickAddImeResult {
    pub word: String,
    pub code: String,
    pub already_exists: bool,
    pub message: String,
    pub needs_deploy: bool,
}

struct UserWordsLock {
    _file: File,
}

fn lock_dir_for(path: &Path) -> &Path {
    path.parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."))
}

fn is_busy_lock_error(error: &io::Error) -> bool {
    if error.kind() == io::ErrorKind::WouldBlock {
        return true;
    }
    #[cfg(windows)]
    if error.raw_os_error() == Some(32) {
        return true;
    }
    false
}

fn acquire_lock_until(parent: &Path, deadline: Instant) -> Result<UserWordsLock, String> {
    let lock_path = parent.join(USER_WORDS_LOCK_FILE);
    loop {
        let opened = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(&lock_path);
        match opened {
            Ok(file) => match crate::lock_file(&file, false) {
                Ok(()) => return Ok(UserWordsLock { _file: file }),
                Err(error) if is_busy_lock_error(&error) => {
                    let now = Instant::now();
                    if now >= deadline {
                        return Err(USER_WORDS_LOCK_BUSY_MESSAGE.into());
                    }
                    std::thread::sleep((deadline - now).min(QUICK_ADD_LOCK_RETRY_STEP));
                }
                Err(error) => return Err(format!("锁定用户词典失败: {error}")),
            },
            Err(error) if is_busy_lock_error(&error) => {
                let now = Instant::now();
                if now >= deadline {
                    return Err(USER_WORDS_LOCK_BUSY_MESSAGE.into());
                }
                std::thread::sleep((deadline - now).min(QUICK_ADD_LOCK_RETRY_STEP));
            }
            Err(error) => return Err(format!("打开用户词典锁文件失败: {error}")),
        }
    }
}

fn reject_symlink(path: &Path) -> Result<(), String> {
    if fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_symlink()) {
        return Err("用户词典不能是符号链接".into());
    }
    Ok(())
}

fn validate_word_and_code(word: &str, code: &str) -> Result<(), String> {
    if word.trim().is_empty() || word.contains(['\t', '\r', '\n']) {
        return Err("Word must be nonempty and contain no tabs or newlines".into());
    }
    if word.len() > QUICK_ADD_MAX_WORD_BYTES {
        return Err("词条过长".into());
    }
    if code.is_empty() || code.chars().any(char::is_whitespace) {
        return Err("Code must be nonempty and contain no whitespace".into());
    }
    if code.len() > QUICK_ADD_MAX_CODE_BYTES {
        return Err("编码过长".into());
    }
    Ok(())
}

fn default_user_dict_header(name: &str) -> String {
    format!(
        "---\nname: {name}\nversion: \"1.0\"\nsort: original\ncolumns:\n  - text\n  - code\n  - weight\n...\n"
    )
}

fn next_temp_path(parent: &Path) -> PathBuf {
    let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    parent.join(format!(
        ".keytao-quick-add.{}.{seq}.tmp",
        std::process::id()
    ))
}

struct TempFileGuard {
    path: Option<PathBuf>,
}

impl TempFileGuard {
    fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    fn persist(mut self, target: &Path) -> io::Result<()> {
        let Some(tmp) = self.path.take() else {
            return Ok(());
        };
        #[cfg(windows)]
        {
            if target.exists() {
                let _ = fs::remove_file(target);
            }
        }
        if let Err(err) = fs::rename(&tmp, target) {
            let _ = fs::remove_file(&tmp);
            return Err(err);
        }
        Ok(())
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if let Some(tmp) = self.path.take() {
            let _ = fs::remove_file(tmp);
        }
    }
}

fn copy_existing_permissions(source: &Path, target: &File) {
    let Ok(meta) = fs::symlink_metadata(source) else {
        return;
    };
    if meta.file_type().is_symlink() {
        return;
    }
    let _ = target.set_permissions(meta.permissions());
}

fn parse_header_columns(header: &str) -> Result<(usize, usize), String> {
    let value: serde_yaml::Value =
        serde_yaml::from_str(header).map_err(|err| format!("用户词典表头无效: {err}"))?;
    let columns: Vec<String> = match value.get("columns") {
        Some(serde_yaml::Value::Sequence(items)) => items
            .iter()
            .map(|item| {
                item.as_str()
                    .map(str::to_owned)
                    .ok_or_else(|| "用户词典 columns 必须是字符串列表".to_string())
            })
            .collect::<Result<Vec<_>, _>>()?,
        Some(_) => return Err("用户词典 columns 格式无效".into()),
        None => vec!["text".into(), "code".into(), "weight".into()],
    };
    let text_col = columns
        .iter()
        .position(|c| c == "text")
        .ok_or_else(|| "Dictionary has no text column".to_string())?;
    let code_col = columns
        .iter()
        .position(|c| c == "code")
        .ok_or_else(|| "Dictionary has no code column".to_string())?;
    Ok((text_col, code_col))
}

fn format_entry_row(word: &str, code: &str, text_col: usize, code_col: usize, newline: &str) -> String {
    let width = text_col.max(code_col) + 1;
    let mut row = String::with_capacity(word.len() + code.len() + width + 2);
    for col in 0..width {
        if col > 0 {
            row.push('\t');
        }
        if col == text_col {
            row.push_str(word);
        } else if col == code_col {
            row.push_str(code);
        }
    }
    row.push_str(newline);
    row
}

fn append_quick_add_file_streaming(
    path: &Path,
    dict_name: &str,
    word: &str,
    code: &str,
    _lock: &UserWordsLock,
) -> Result<bool, String> {
    reject_symlink(path)?;
    let parent = lock_dir_for(path);

    if !path.try_exists().map_err(|e| format!("检查用户词典失败: {e}"))? {
        let tmp_path = next_temp_path(parent);
        let guard = TempFileGuard::new(tmp_path.clone());
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&tmp_path)
            .map_err(|e| format!("创建临时词典失败: {e}"))?;
        let mut writer = BufWriter::with_capacity(IO_BUF_CAPACITY, file);
        writer
            .write_all(default_user_dict_header(dict_name).as_bytes())
            .map_err(|e| format!("写入词典表头失败: {e}"))?;
        writer
            .write_all(format_entry_row(word, code, 0, 1, "\n").as_bytes())
            .map_err(|e| format!("写入词条失败: {e}"))?;
        writer.flush().map_err(|e| format!("刷新词典失败: {e}"))?;
        writer
            .into_inner()
            .map_err(|e| format!("刷新词典失败: {}", e.error()))?
            .sync_all()
            .map_err(|e| format!("同步词典失败: {e}"))?;
        guard
            .persist(path)
            .map_err(|e| format!("保存用户词典失败: {e}"))?;
        return Ok(false);
    }

    // Pass 1: stream-scan the file using a single reused line buffer (O(1) memory).
    let file = File::open(path).map_err(|e| format!("打开用户词典失败: {e}"))?;
    let mut reader = BufReader::with_capacity(IO_BUF_CAPACITY, file);
    let mut line = String::with_capacity(256);
    let mut header = String::new();
    let mut saw_header_end = false;
    let mut uses_crlf = false;
    let mut ends_with_newline = true;
    let mut text_col = 0usize;
    let mut code_col = 1usize;

    loop {
        line.clear();
        let read = reader
            .read_line(&mut line)
            .map_err(|e| format!("读取用户词典失败: {e}"))?;
        if read == 0 {
            break;
        }
        ends_with_newline = line.ends_with('\n');
        if line.ends_with("\r\n") {
            uses_crlf = true;
        }
        let body = line.trim_end_matches(['\r', '\n']);

        if !saw_header_end {
            if body == "..." {
                saw_header_end = true;
                (text_col, code_col) = parse_header_columns(&header)?;
                header.clear();
                header.shrink_to_fit();
            } else {
                if header.len() + line.len() > 64 * 1024 {
                    return Err("用户词典表头过大或缺少结束标记".into());
                }
                header.push_str(&line);
            }
            continue;
        }

        let trimmed = body.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut line_word: Option<&str> = None;
        let mut line_code: Option<&str> = None;
        for (idx, field) in body.split('\t').enumerate() {
            if idx == text_col {
                line_word = Some(field);
            } else if idx == code_col {
                line_code = Some(field);
            }
            if line_word.is_some() && line_code.is_some() {
                break;
            }
        }
        if line_word == Some(word) && line_code == Some(code) {
            return Ok(true);
        }
    }

    if !saw_header_end {
        return Err("用户词典缺少表头结束标记 ...".into());
    }
    drop(reader);

    // Pass 2: stream-copy existing bytes + append one new row atomically into temp file.
    let newline = if uses_crlf { "\r\n" } else { "\n" };
    let tmp_path = next_temp_path(parent);
    let guard = TempFileGuard::new(tmp_path.clone());
    let src = File::open(path).map_err(|e| format!("重开用户词典失败: {e}"))?;
    let dst = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&tmp_path)
        .map_err(|e| format!("创建临时词典失败: {e}"))?;
    copy_existing_permissions(path, &dst);

    let mut src_reader = BufReader::with_capacity(IO_BUF_CAPACITY, src);
    let mut dst_writer = BufWriter::with_capacity(IO_BUF_CAPACITY, dst);
    io::copy(&mut src_reader, &mut dst_writer).map_err(|e| format!("复制用户词典失败: {e}"))?;
    if !ends_with_newline {
        dst_writer
            .write_all(newline.as_bytes())
            .map_err(|e| format!("写入换行符失败: {e}"))?;
    }
    dst_writer
        .write_all(format_entry_row(word, code, text_col, code_col, newline).as_bytes())
        .map_err(|e| format!("追加词条失败: {e}"))?;
    dst_writer
        .flush()
        .map_err(|e| format!("刷新临时词典失败: {e}"))?;
    dst_writer
        .into_inner()
        .map_err(|e| format!("刷新临时词典失败: {}", e.error()))?
        .sync_all()
        .map_err(|e| format!("同步临时词典失败: {e}"))?;

    guard
        .persist(path)
        .map_err(|e| format!("替换用户词典失败: {e}"))?;
    Ok(false)
}

/// Fast, streaming, O(1)-memory IME quick-add that writes directly to the user dictionary
/// under `.keytao-user-words.lock` and invalidates the isolated deployment receipt so the
/// containing app automatically deploys the new entry on next launch.
pub fn quick_add_ime_user_word(
    root: &Path,
    package_key: Option<&str>,
    schema_id: Option<&str>,
    word: &str,
    code: &str,
) -> Result<QuickAddImeResult, String> {
    let word = word.trim();
    let code = code.trim().to_ascii_lowercase();
    validate_word_and_code(word, &code)?;

    let pkg = package_key
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| s.strip_prefix("builtin/").unwrap_or(s));
    let schema = schema_id.map(str::trim).filter(|s| !s.is_empty());

    let runtime_user_dir = crate::RuntimeDirs::resolve(root, root)
        .map(|dirs| dirs.user_data_dir)
        .unwrap_or_else(|_| root.to_path_buf());

    let is_keytao = matches!(pkg, Some("keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl"))
        || matches!(schema, Some("keytao" | "keytao-dz" | "keytao-bj" | "keytao-yjl"))
        || (pkg.is_none() && schema.is_none());

    let (primary_file, secondary_runtime_file, dict_name, primary_is_root) = if is_keytao {
        let control_file = root.join(USER_DICTIONARY);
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
        if runtime_user_dir != root {
            if let Some(file_name) = target.file_name() {
                let control_mirror = root.join(file_name);
                if control_mirror.is_file() {
                    (control_mirror, Some(target), dict_name, true)
                } else {
                    (target, None, dict_name, false)
                }
            } else {
                (target, None, dict_name, false)
            }
        } else {
            (target, None, dict_name, runtime_user_dir == root)
        }
    };

    reject_symlink(&primary_file)?;
    if let Some(rt_path) = &secondary_runtime_file {
        reject_symlink(rt_path)?;
    }

    let deadline = Instant::now() + QUICK_ADD_LOCK_TIMEOUT;
    let primary_parent = lock_dir_for(&primary_file);
    if primary_is_root {
        fs::create_dir_all(primary_parent).map_err(|e| format!("创建数据目录失败: {e}"))?;
    }
    let primary_lock = acquire_lock_until(primary_parent, deadline)?;
    let secondary_lock = if let Some(rt_path) = &secondary_runtime_file {
        Some(acquire_lock_until(lock_dir_for(rt_path), deadline)?)
    } else {
        None
    };

    // Snapshot primary size before appending so rollback is O(1) memory (truncate) if secondary fails.
    let primary_original_len = if secondary_runtime_file.is_some() {
        fs::metadata(&primary_file).ok().map(|m| m.len())
    } else {
        None
    };

    let already_exists =
        append_quick_add_file_streaming(&primary_file, &dict_name, word, &code, &primary_lock)?;

    if let (Some(rt_path), Some(rt_lock)) = (&secondary_runtime_file, &secondary_lock) {
        if let Err(error) =
            append_quick_add_file_streaming(rt_path, &dict_name, word, &code, rt_lock)
        {
            if !already_exists {
                if let Some(orig_len) = primary_original_len {
                    if let Ok(file) = OpenOptions::new().write(true).open(&primary_file) {
                        let _ = file.set_len(orig_len);
                        let _ = file.sync_all();
                    }
                }
            }
            return Err(error);
        }
    }

    let needs_deploy = !already_exists;
    if needs_deploy {
        #[cfg(any(
            target_os = "linux",
            target_os = "windows",
            target_os = "macos",
            target_os = "android",
            target_os = "ios"
        ))]
        crate::isolated_deploy::invalidate_package_receipt(root);
        if !is_keytao {
            let _ = crate::ReloadStamp::write(root);
        }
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
