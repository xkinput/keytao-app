//! File-based mailbox (`<root>/.keytao-memory/`) between the App and the IME.
//!
//! Layout (owner-only, temp-name + atomic rename):
//! - `on`                                exists while 输入记忆词条 is on (App writes/removes)
//! - `clear`                             time of wished clear (App writes, IME removes)
//! - `<runtime key>/snapshot/`           finished copy of `*.userdb` folders (IME writes, App reads)
//! - `<runtime key>/in/NNNN.userdb.txt`  words to import, <= 250 each (App writes, IME removes)
//!
//! Privacy invariant: NEVER log dictionary words or file contents.

use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::Write as _,
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::{SystemTime, UNIX_EPOCH},
};

pub const MAILBOX_DIR: &str = ".keytao-memory";
pub const DEFAULT_RUNTIME_KEY: &str = "__default__";
const ON_FILE: &str = "on";
const CLEAR_FILE: &str = "clear";
const CLEAR_PENDING_FILE: &str = "clear-pending";
const SNAPSHOT_DIR: &str = "snapshot";
const SNAPSHOT_META_FILE: &str = ".meta";
const IN_DIR: &str = "in";
const FAILED_DIR: &str = "failed";
const FAILURES_FILE: &str = ".failures";
const SCRATCH_PREFIX: &str = ".scratch-";
const MAX_PART_FAILURES: u8 = 3;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SnapshotMeta {
    pub id: String,
    pub count: Option<u32>,
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn next_seq() -> u64 {
    TMP_SEQ.fetch_add(1, Ordering::Relaxed)
}

pub fn mailbox_root(root: &Path) -> PathBuf {
    root.join(MAILBOX_DIR)
}
pub fn runtime_key_for_active(active: Option<&str>) -> &str {
    active.unwrap_or(DEFAULT_RUNTIME_KEY)
}
pub fn snapshot_dir(root: &Path, key: &str) -> PathBuf {
    runtime_dir(root, key).join(SNAPSHOT_DIR)
}
pub fn in_dir(root: &Path, key: &str) -> PathBuf {
    runtime_dir(root, key).join(IN_DIR)
}
pub fn failed_dir(root: &Path, key: &str) -> PathBuf {
    runtime_dir(root, key).join(FAILED_DIR)
}
pub fn is_enabled(root: &Path) -> bool {
    mailbox_root(root).join(ON_FILE).is_file()
}
pub fn clear_exists(root: &Path) -> bool {
    mailbox_root(root).join(CLEAR_FILE).is_file()
}
pub fn has_pending_clear_dirs(root: &Path) -> bool {
    mailbox_root(root).join(CLEAR_PENDING_FILE).is_file()
}
pub fn has_import_parts(root: &Path, key: &str) -> bool {
    !list_import_parts(root, key).is_empty()
}

pub fn has_any_userdb_dir(runtime_root: &Path) -> bool {
    fs::read_dir(runtime_root)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .any(|entry| {
            entry
                .file_name()
                .to_str()
                .is_some_and(|n| n.ends_with(".userdb"))
                && entry.file_type().is_ok_and(|ft| ft.is_dir())
        })
}

/// Newest modification time of files in `runtime_root/*.userdb/` that carry
/// actual learned-word data (`.ldb` / `.sst` tables and non-empty `.log` WALs).
/// LevelDB open/close bookkeeping (`LOCK`, `LOG`, `LOG.old`, `CURRENT`,
/// `MANIFEST-*`, empty `.log`) is ignored so restarting without typing never
/// triggers endless snapshots.
pub fn newest_userdb_data_mtime(runtime_root: &Path) -> Option<SystemTime> {
    let mut newest: Option<SystemTime> = None;
    for entry in fs::read_dir(runtime_root).ok()?.flatten() {
        if !entry
            .file_name()
            .to_str()
            .is_some_and(|n| n.ends_with(".userdb"))
            || !entry.file_type().is_ok_and(|ft| ft.is_dir())
        {
            continue;
        }
        for file in fs::read_dir(entry.path()).ok().into_iter().flatten().flatten() {
            if !file.file_type().is_ok_and(|ft| ft.is_file()) {
                continue;
            }
            let Some(name) = file.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            let is_table = name.ends_with(".ldb") || name.ends_with(".sst");
            let is_wal = name.ends_with(".log");
            if !is_table && !is_wal {
                continue;
            }
            let Ok(meta) = file.metadata() else {
                continue;
            };
            if is_wal && meta.len() == 0 {
                continue;
            }
            if let Ok(mtime) = meta.modified() {
                newest = Some(newest.map_or(mtime, |prev| prev.max(mtime)));
            }
        }
    }
    newest
}

/// Resolve `<root>/.keytao-memory/<runtime_key>`, validating every path segment.
pub fn runtime_dir(root: &Path, runtime_key: &str) -> PathBuf {
    let mut path = mailbox_root(root);
    let safe = !runtime_key.is_empty()
        && runtime_key.split('/').all(|s| {
            !s.is_empty()
                && s != "."
                && s != ".."
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        });
    if safe {
        for seg in runtime_key.split('/') {
            path.push(seg);
        }
    } else {
        path.push(DEFAULT_RUNTIME_KEY);
    }
    path
}

/// Create `dir` (and parents) with owner-only `0700` permissions on Unix.
pub fn create_private_dir_all(dir: &Path) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| format!("create private dir: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
    }
    Ok(())
}

/// Atomically write `bytes` to `path` with owner-only `0600` permissions on Unix.
pub fn write_owner_only_atomic(path: &Path, bytes: &[u8]) -> Result<(), String> {
    let parent = path.parent().ok_or("missing parent directory")?;
    create_private_dir_all(parent)?;
    let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("file");
    let tmp = parent.join(format!(".{name}.tmp-{}-{}", std::process::id(), next_seq()));
    let mut opts = fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts
        .open(&tmp)
        .map_err(|e| format!("create temp file: {e}"))?;
    if let Err(e) = file.write_all(bytes).and_then(|()| file.sync_all()) {
        let _ = fs::remove_file(&tmp);
        return Err(format!("write temp file: {e}"));
    }
    drop(file);
    #[cfg(windows)]
    if path.exists() {
        let _ = fs::remove_file(path);
    }
    fs::rename(&tmp, path).map_err(|e| {
        let _ = fs::remove_file(&tmp);
        format!("rename temp file: {e}")
    })
}

fn swap_dir_atomic(tmp_dir: &Path, target_dir: &Path) -> Result<(), String> {
    let parent = target_dir.parent().ok_or("missing target parent")?;
    let name = target_dir
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("dir");
    let old_dir = parent.join(format!(".{name}-old-{}-{}", std::process::id(), next_seq()));
    let moved_old = match fs::rename(target_dir, &old_dir) {
        Ok(()) => true,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
        Err(e) => {
            let _ = fs::remove_dir_all(tmp_dir);
            return Err(format!("move previous {name}: {e}"));
        }
    };
    if let Err(e) = fs::rename(tmp_dir, target_dir) {
        if moved_old {
            let _ = fs::rename(&old_dir, target_dir);
        }
        let _ = fs::remove_dir_all(tmp_dir);
        return Err(format!("rename {name} into place: {e}"));
    }
    if moved_old {
        let _ = fs::remove_dir_all(&old_dir);
    }
    Ok(())
}

/// Switch mailbox on or off. Turning off empties all `snapshot/` and `in/` first.
pub fn set_enabled(root: &Path, enabled: bool) -> Result<(), String> {
    let on_path = mailbox_root(root).join(ON_FILE);
    if enabled {
        write_owner_only_atomic(&on_path, b"1\n")
    } else {
        empty_all_mailboxes(root);
        match fs::remove_file(&on_path) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(format!("remove mailbox on marker: {e}")),
        }
    }
}

pub fn read_clear_token(root: &Path) -> Option<String> {
    fs::read_to_string(mailbox_root(root).join(CLEAR_FILE))
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
}

/// Empty `snapshot/` and `in/` first, then write `clear` atomically.
pub fn request_clear(root: &Path) -> Result<(), String> {
    empty_all_mailboxes(root);
    write_owner_only_atomic(
        &mailbox_root(root).join(CLEAR_FILE),
        format!("{}\n", now_ms()).as_bytes(),
    )
}

pub fn remove_clear_if_matches(root: &Path, expected_token: &str) {
    if read_clear_token(root).as_deref() == Some(expected_token) {
        let _ = fs::remove_file(mailbox_root(root).join(CLEAR_FILE));
    }
}

fn encode_pending_dir(root: &Path, dir: &Path) -> Option<String> {
    if let Ok(rel) = dir.strip_prefix(root) {
        let s = rel.to_str()?;
        return Some(if s.is_empty() {
            ".".to_owned()
        } else {
            s.replace('\\', "/")
        });
    }
    dir.to_str().map(str::to_owned)
}

fn decode_pending_dir(root: &Path, line: &str) -> Option<PathBuf> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed == "." {
        return Some(root.to_path_buf());
    }
    let p = Path::new(trimmed);
    if p.is_absolute() {
        return Some(p.to_path_buf());
    }
    let mut out = root.to_path_buf();
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return None;
        }
        out.push(seg);
    }
    Some(out)
}

pub fn read_pending_clear_dirs(root: &Path) -> Vec<PathBuf> {
    let Ok(text) = fs::read_to_string(mailbox_root(root).join(CLEAR_PENDING_FILE)) else {
        return Vec::new();
    };
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    for line in text.lines() {
        if let Some(dir) = decode_pending_dir(root, line) {
            if seen.insert(dir.clone()) {
                out.push(dir);
            }
        }
    }
    out
}

pub fn write_pending_clear_dirs(root: &Path, dirs: &[PathBuf]) -> Result<(), String> {
    let path = mailbox_root(root).join(CLEAR_PENDING_FILE);
    let mut lines = BTreeSet::new();
    for dir in dirs {
        if let Some(encoded) = encode_pending_dir(root, dir) {
            lines.insert(encoded);
        }
    }
    if lines.is_empty() {
        match fs::remove_file(&path) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(format!("remove clear-pending file: {e}")),
        }
    } else {
        let mut body = String::new();
        for line in lines {
            body.push_str(&line);
            body.push('\n');
        }
        if fs::read(&path).ok().as_deref() == Some(body.as_bytes()) {
            return Ok(());
        }
        write_owner_only_atomic(&path, body.as_bytes())
    }
}

/// Remove only `*.userdb` directories inside `<root>/migrations/uninstalled/**`
/// and `<root>/migrations/repair-*`, leaving every other file and directory intact.
pub fn clear_migration_backup_userdbs(root: &Path) {
    fn remove_userdbs_recursive(dir: &Path, depth: usize) {
        if depth > 16 {
            return;
        }
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if !ft.is_dir() {
                continue;
            }
            let path = entry.path();
            if entry
                .file_name()
                .to_str()
                .is_some_and(|n| n.ends_with(".userdb"))
            {
                let _ = fs::remove_dir_all(&path);
            } else {
                remove_userdbs_recursive(&path, depth + 1);
            }
        }
    }
    let migrations = root.join("migrations");
    let uninstalled = migrations.join("uninstalled");
    if uninstalled.is_dir() {
        remove_userdbs_recursive(&uninstalled, 0);
    }
    if let Ok(entries) = fs::read_dir(&migrations) {
        for entry in entries.flatten() {
            if entry.file_type().is_ok_and(|ft| ft.is_dir())
                && entry
                    .file_name()
                    .to_str()
                    .is_some_and(|n| n.starts_with("repair-"))
            {
                remove_userdbs_recursive(&entry.path(), 0);
            }
        }
    }
}

pub fn empty_all_mailboxes(root: &Path) {
    fn clean(dir: &Path) {
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_dir() {
                continue;
            }
            let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            if matches!(name.as_str(), SNAPSHOT_DIR | IN_DIR | FAILED_DIR)
                || name.starts_with(".snapshot-")
                || name.starts_with(".in-")
            {
                let _ = fs::remove_dir_all(&path);
            } else if !name.starts_with(SCRATCH_PREFIX) {
                clean(&path);
            }
        }
    }
    clean(&mailbox_root(root));
}

/// Quick writability check (iOS keyboard extension without Full Access).
pub fn is_writable(root: &Path) -> bool {
    let mb = mailbox_root(root);
    let dir = if mb.is_dir() {
        mb
    } else if root.is_dir() {
        root.to_path_buf()
    } else {
        return false;
    };
    let probe = dir.join(format!(
        ".write-probe-{}-{}",
        std::process::id(),
        next_seq()
    ));
    fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&probe)
        .map(|f| {
            drop(f);
            let _ = fs::remove_file(&probe);
        })
        .is_ok()
}

pub fn read_snapshot_meta(root: &Path, key: &str) -> Option<SnapshotMeta> {
    let snap = snapshot_dir(root, key);
    if !snap.is_dir() {
        return None;
    }
    if let Ok(text) = fs::read_to_string(snap.join(SNAPSHOT_META_FILE)) {
        let (mut id, mut count) = (None, None);
        for line in text.lines() {
            if let Some(v) = line.strip_prefix("id=").filter(|v| !v.is_empty()) {
                id = Some(v.to_owned());
            } else if let Some(v) = line.strip_prefix("count=") {
                count = v.parse().ok();
            }
        }
        if let Some(id) = id {
            return Some(SnapshotMeta { id, count });
        }
    }
    let mtime = fs::metadata(&snap)
        .ok()
        .and_then(|m| m.modified().ok())
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_nanos());
    Some(SnapshotMeta {
        id: format!("dir-{mtime}"),
        count: None,
    })
}

pub fn snapshot_mtime(root: &Path, key: &str) -> Option<SystemTime> {
    let snap = snapshot_dir(root, key);
    fs::metadata(snap.join(SNAPSHOT_META_FILE))
        .or_else(|_| fs::metadata(&snap))
        .ok()
        .and_then(|m| m.modified().ok())
}

/// Ensure `snapshot/.meta`'s mtime is at least `at_least` (used right after
/// post-snapshot engine warm-up if LevelDB replayed its own pre-snapshot WAL
/// into an `.ldb` without any new word mutations). Keeps the snapshot `id`.
pub(crate) fn advance_snapshot_meta_mtime(root: &Path, key: &str, at_least: SystemTime) {
    let meta_path = snapshot_dir(root, key).join(SNAPSHOT_META_FILE);
    if let Ok(file) = fs::OpenOptions::new().write(true).open(&meta_path) {
        let _ = file.set_modified(at_least);
    }
}

pub(crate) fn write_snapshot(
    root: &Path,
    key: &str,
    runtime_root: &Path,
    count_hint: Option<u32>,
) -> Result<(), String> {
    if !is_enabled(root) || clear_exists(root) {
        return Ok(());
    }
    let rt_dir = runtime_dir(root, key);
    create_private_dir_all(&rt_dir)?;
    let tmp = rt_dir.join(format!(
        ".snapshot-tmp-{}-{}",
        std::process::id(),
        next_seq()
    ));
    create_private_dir_all(&tmp)?;
    let prep = (|| -> Result<(), String> {
        crate::rime::copy_userdb_dirs(runtime_root, &tmp, true)?;
        let mut meta = format!("id={}-{}-{}\n", now_ms(), std::process::id(), next_seq());
        if let Some(c) = count_hint {
            meta.push_str(&format!("count={c}\n"));
        }
        write_owner_only_atomic(&tmp.join(SNAPSHOT_META_FILE), meta.as_bytes())
    })();
    if let Err(e) = prep {
        let _ = fs::remove_dir_all(&tmp);
        return Err(e);
    }
    if !is_enabled(root) || clear_exists(root) {
        let _ = fs::remove_dir_all(&tmp);
        return Ok(());
    }
    swap_dir_atomic(&tmp, &rt_dir.join(SNAPSHOT_DIR))
}

/// Atomically replace `<mailbox>/<key>/in/` with `0000.userdb.txt`, `0001.userdb.txt`, ...
pub fn write_import_parts(root: &Path, key: &str, parts: &[String]) -> Result<(), String> {
    let rt_dir = runtime_dir(root, key);
    create_private_dir_all(&rt_dir)?;
    let tmp = rt_dir.join(format!(".in-tmp-{}-{}", std::process::id(), next_seq()));
    create_private_dir_all(&tmp)?;
    for (idx, content) in parts.iter().enumerate() {
        if let Err(e) = write_owner_only_atomic(
            &tmp.join(format!("{idx:04}.userdb.txt")),
            content.as_bytes(),
        ) {
            let _ = fs::remove_dir_all(&tmp);
            return Err(e);
        }
    }
    swap_dir_atomic(&tmp, &rt_dir.join(IN_DIR))
}

pub fn list_import_parts(root: &Path, key: &str) -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = fs::read_dir(in_dir(root, key))
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| {
            p.is_file()
                && p.file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.ends_with(".userdb.txt"))
        })
        .collect();
    files.sort();
    files
}

fn edit_failures(in_path: &Path, f: impl FnOnce(&mut BTreeMap<String, u8>)) {
    let file = in_path.join(FAILURES_FILE);
    let mut map: BTreeMap<String, u8> = fs::read_to_string(&file)
        .unwrap_or_default()
        .lines()
        .filter_map(|l| {
            l.split_once('\t')
                .and_then(|(k, v)| Some((k.to_owned(), v.parse().ok()?)))
        })
        .collect();
    f(&mut map);
    if map.is_empty() {
        let _ = fs::remove_file(&file);
    } else {
        let body: String = map.iter().map(|(k, v)| format!("{k}\t{v}\n")).collect();
        let _ = write_owner_only_atomic(&file, body.as_bytes());
    }
}

/// Record a genuine restore failure while the database is free. On the 3rd failure,
/// moves the part into `<runtime>/failed/` and logs without words.
pub(crate) fn record_part_failure(
    root: &Path,
    key: &str,
    part_path: &Path,
) -> Result<bool, String> {
    let Some(name) = part_path.file_name().and_then(|n| n.to_str()) else {
        return Ok(false);
    };
    let in_path = in_dir(root, key);
    let mut count = 0u8;
    edit_failures(&in_path, |map| {
        let entry = map.entry(name.to_owned()).or_insert(0);
        *entry = entry.saturating_add(1);
        count = *entry;
        if count >= MAX_PART_FAILURES {
            map.remove(name);
        }
    });
    if count >= MAX_PART_FAILURES {
        let fdir = failed_dir(root, key);
        create_private_dir_all(&fdir)?;
        let dst = fdir.join(format!("{}-{name}", now_ms()));
        let _ = fs::rename(part_path, &dst)
            .or_else(|_| fs::copy(part_path, &dst).and_then(|_| fs::remove_file(part_path)));
        crate::rt_log!(
            crate::Level::Info,
            "memory",
            "import_part_quarantined",
            file = name,
            attempts = count
        );
        eprintln!("KeyTao: memory import part {name} put aside after {count} failures");
        return Ok(true);
    }
    Ok(false)
}

pub(crate) fn clear_part_failure(root: &Path, key: &str, part_path: &Path) {
    if let Some(name) = part_path.file_name().and_then(|n| n.to_str()) {
        edit_failures(&in_dir(root, key), |map| {
            map.remove(name);
        });
    }
}

pub fn new_scratch_dir(root: &Path) -> Result<PathBuf, String> {
    let dir = mailbox_root(root).join(format!(
        "{SCRATCH_PREFIX}{}-{}",
        std::process::id(),
        next_seq()
    ));
    create_private_dir_all(&dir)?;
    Ok(dir)
}

#[cfg(unix)]
fn process_alive(pid: u32) -> bool {
    pid != 0
        && (unsafe { libc::kill(pid as libc::pid_t, 0) } == 0
            || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM))
}

#[cfg(windows)]
fn process_alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    extern "system" {
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> *mut std::ffi::c_void;
        fn GetExitCodeProcess(handle: *mut std::ffi::c_void, code: *mut u32) -> i32;
        fn CloseHandle(handle: *mut std::ffi::c_void) -> i32;
    }
    unsafe {
        let h = OpenProcess(0x1000, 0, pid);
        if h.is_null() {
            return false;
        }
        let mut code = 0u32;
        let ok = GetExitCodeProcess(h, &mut code) != 0;
        CloseHandle(h);
        ok && code == 259
    }
}

#[cfg(not(any(unix, windows)))]
fn process_alive(_pid: u32) -> bool {
    false
}

/// Remove leftover scratch and temp dirs of dead PIDs (and own PID when `include_own_pid` is true).
pub fn sweep_stale_dirs(root: &Path, include_own_pid: bool) {
    let my_pid = std::process::id();
    fn sweep(dir: &Path, my_pid: u32, include_own_pid: bool) {
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_dir() {
                continue;
            }
            let Some(name) = entry.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            let pid = [
                SCRATCH_PREFIX,
                ".snapshot-tmp-",
                ".snapshot-old-",
                ".in-tmp-",
                ".in-old-",
            ]
            .iter()
            .find_map(|p| name.strip_prefix(p)?.split('-').next()?.parse::<u32>().ok());
            if let Some(pid) = pid {
                if (include_own_pid && pid == my_pid) || (pid != my_pid && !process_alive(pid)) {
                    let _ = fs::remove_dir_all(&path);
                }
            } else if !matches!(name.as_str(), SNAPSHOT_DIR | IN_DIR | FAILED_DIR) {
                sweep(&path, my_pid, include_own_pid);
            }
        }
    }
    sweep(&mailbox_root(root), my_pid, include_own_pid);
}

pub(crate) fn discover_all_runtime_dirs(root: &Path, active: &Path) -> Vec<PathBuf> {
    let mut seen = BTreeSet::new();
    let mut out = Vec::new();
    let mut push = |p: PathBuf| {
        if seen.insert(p.clone()) {
            out.push(p);
        }
    };
    push(active.to_path_buf());
    for entry in fs::read_dir(root.join("runtime"))
        .ok()
        .into_iter()
        .flatten()
        .flatten()
    {
        let p = entry.path();
        if !p.is_dir() {
            continue;
        }
        if entry.file_name().to_str() == Some("builtin") {
            for sub in fs::read_dir(&p).ok().into_iter().flatten().flatten() {
                if sub.path().is_dir() {
                    push(sub.path());
                }
            }
        } else {
            push(p);
        }
    }
    if root.is_dir() {
        push(root.to_path_buf());
    }
    out
}

/// Non-destructive check whether another process holds a LevelDB `LOCK` in `runtime_root/*.userdb`.
/// Callers MUST have dropped own engines first (Unix `close()` releases same-process `fcntl` locks).
/// On Unix uses read-only `F_GETLK` — never acquires or holds a lock (safe for iOS suspension).
pub fn any_userdb_locked_by_other_process(runtime_root: &Path) -> bool {
    fs::read_dir(runtime_root)
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .any(|entry| {
            let p = entry.path();
            entry
                .file_name()
                .to_str()
                .is_some_and(|n| n.ends_with(".userdb"))
                && p.is_dir()
                && p.join("LOCK").is_file()
                && is_file_locked_by_other_process(&p.join("LOCK"))
        })
}

#[cfg(unix)]
fn is_file_locked_by_other_process(path: &Path) -> bool {
    use std::os::unix::io::AsRawFd;
    let Ok(file) = fs::OpenOptions::new().read(true).write(true).open(path) else {
        return false;
    };
    let mut fl: libc::flock = unsafe { std::mem::zeroed() };
    fl.l_type = libc::F_WRLCK as _;
    fl.l_whence = libc::SEEK_SET as _;
    unsafe {
        libc::fcntl(file.as_raw_fd(), libc::F_GETLK, &mut fl) == 0
            && fl.l_type != libc::F_UNLCK as libc::c_short
    }
}

#[cfg(windows)]
fn is_file_locked_by_other_process(path: &Path) -> bool {
    use std::os::windows::fs::OpenOptionsExt;
    matches!(
        fs::OpenOptions::new().read(true).write(true).share_mode(0).open(path),
        Err(e) if matches!(e.raw_os_error(), Some(32 | 33)) || e.kind() == std::io::ErrorKind::PermissionDenied
    )
}

#[cfg(not(any(unix, windows)))]
fn is_file_locked_by_other_process(_path: &Path) -> bool {
    false
}
