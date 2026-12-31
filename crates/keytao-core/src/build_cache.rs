//! Safe incremental build seeding, librime binary header checks, and durability flushing.
//! Seeded files are always CoW-cloned or copied (never hardlinked) so librime in-place writes
//! cannot corrupt the live build.

use crate::RuntimeDirs;
use serde::{Deserialize, Serialize};
use serde_yaml::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet, VecDeque},
    fs,
    io::{self, BufRead, BufReader, Read},
    path::{Component, Path, PathBuf},
    time::SystemTime,
};

thread_local! {
    static FAIL_NEXT_SYNC_DIR: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

#[doc(hidden)]
pub fn set_fail_next_sync_dir_for_test(fail: bool) {
    FAIL_NEXT_SYNC_DIR.with(|c| c.set(fail));
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
fn fsync_fd(fd: libc::c_int) -> io::Result<()> {
    loop {
        if unsafe { libc::fsync(fd) } == 0 {
            return Ok(());
        }
        let err = io::Error::last_os_error();
        if err.kind() != io::ErrorKind::Interrupted {
            return Err(err);
        }
    }
}

fn fsync_handle(file: &fs::File) -> io::Result<()> {
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    {
        use std::os::fd::AsRawFd;
        fsync_fd(file.as_raw_fd())
    }
    #[cfg(not(any(target_os = "macos", target_os = "ios")))]
    {
        file.sync_all()
    }
}

/// Flush a still-open handle (`libc::fsync` on macOS/iOS, `fsync` on Linux/Android, `FlushFileBuffers` on Windows).
pub fn sync_open_file(file: &fs::File) -> io::Result<()> {
    fsync_handle(file)
}

/// Flush a directory entry table (no-op on Windows).
pub fn sync_dir(dir: &Path) -> io::Result<()> {
    if FAIL_NEXT_SYNC_DIR.with(|c| c.replace(false)) {
        return Err(io::Error::other("injected sync_dir failure"));
    }
    #[cfg(target_os = "windows")]
    {
        let _ = dir;
        Ok(())
    }
    #[cfg(not(target_os = "windows"))]
    {
        fs::File::open(dir).and_then(|f| fsync_handle(&f))
    }
}

pub fn sync_dirs(dirs: impl IntoIterator<Item = PathBuf>) -> io::Result<()> {
    for dir in dirs.into_iter().collect::<BTreeSet<_>>() {
        sync_dir(&dir)?;
    }
    Ok(())
}

/// Record `path`'s parent and every ancestor up to `root` so newly created nested folders are flushed.
pub fn push_ancestor_dirs(dirs: &mut BTreeSet<PathBuf>, root: &Path, path: &Path) {
    let mut cur = path.parent();
    while let Some(dir) = cur {
        if !dirs.insert(dir.to_path_buf()) || dir == root {
            break;
        }
        cur = dir.parent();
    }
}

/// Shared durability order: flush target folders first, then write the completion note,
/// then flush `note_dir` and issue `fullsync_barrier`.
pub fn flush_and_commit_note<T, E>(
    pre_dirs: impl IntoIterator<Item = PathBuf>,
    note_dir: &Path,
    map_io: impl Fn(io::Error) -> E,
    commit_note: impl FnOnce() -> Result<T, E>,
) -> Result<T, E> {
    sync_dirs(pre_dirs).map_err(&map_io)?;
    let out = commit_note()?;
    sync_dir(note_dir).map_err(&map_io)?;
    fullsync_barrier(note_dir).map_err(&map_io)?;
    Ok(out)
}

/// Single drive-cache barrier at the end (`F_FULLFSYNC` on macOS/iOS; no-op elsewhere).
pub fn fullsync_barrier(dir: &Path) -> io::Result<()> {
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    {
        use std::os::fd::AsRawFd;
        let file = fs::File::open(dir)?;
        let fd = file.as_raw_fd();
        if unsafe { libc::fcntl(fd, libc::F_FULLFSYNC) } == 0 {
            return Ok(());
        }
        let err = io::Error::last_os_error();
        if matches!(err.raw_os_error(), Some(libc::ENOTSUP | libc::EINVAL | libc::ENOTTY)) {
            fsync_fd(fd)
        } else {
            Err(err)
        }
    }
    #[cfg(not(any(target_os = "macos", target_os = "ios")))]
    {
        let _ = dir;
        Ok(())
    }
}

/// Flush compiled librime files in the private stage build folder, then flush the folder.
pub(crate) fn sync_stage_build_dir(build_dir: &Path) -> io::Result<()> {
    for entry in fs::read_dir(build_dir)? {
        let entry = entry?;
        if !entry.file_type()?.is_file() {
            continue;
        }
        let path = entry.path();
        #[cfg(target_os = "windows")]
        crate::deployment_markers::retry_windows_build_io(|| {
            fs::File::options().write(true).open(&path)?.sync_all()
        })?;
        #[cfg(not(target_os = "windows"))]
        sync_open_file(&fs::File::open(&path)?)?;
    }
    sync_dir(build_dir)
}

pub(crate) const ARTIFACT_INDEX_FILE: &str = ".keytao-artifact-index.json";
const ARTIFACT_INDEX_VERSION: u32 = 1;

#[derive(Clone, Copy, PartialEq, Eq)]
enum RimeBinaryKind {
    Table,
    Reverse,
    Prism,
}

fn binary_header_matches(path: &Path, kind: RimeBinaryKind, librime_version: &str) -> bool {
    let mut parts = librime_version.split('.');
    let (Some(major), Some(minor)) = (
        parts.next().and_then(|s| s.parse::<u32>().ok()),
        parts.next().and_then(|s| s.parse::<u32>().ok()),
    ) else {
        return false;
    };
    let Ok(mut file) = fs::File::open(path) else { return false };
    let Ok(meta) = file.metadata() else { return false };
    let mut buf = [0u8; 48];
    if !meta.is_file() || meta.len() < 48 || file.read_exact(&mut buf).is_err() {
        return false;
    }
    let (prefix, expected): (&[u8], &str) = match kind {
        RimeBinaryKind::Table => (b"Rime::Table/", "4.0"),
        RimeBinaryKind::Reverse => (b"Rime::Reverse/", "3.1"),
        RimeBinaryKind::Prism => (
            b"Rime::Prism/",
            if (major, minor) >= (1, 18) { "5.0" } else if (major, minor) >= (1, 16) { "4.0" } else { "3.0" },
        ),
    };
    if !buf.starts_with(prefix) {
        return false;
    }
    let ver = &buf[prefix.len()..32];
    let Some(end) = ver.iter().position(|&b| b == 0) else { return false };
    std::str::from_utf8(&ver[..end]).ok() == Some(expected)
}

#[derive(Default, Clone, Deserialize, Serialize)]
pub(crate) struct ArtifactIndex {
    pub(crate) version: u32,
    pub(crate) librime_version: String,
    #[serde(default)]
    pub(crate) default_config_sha256: Option<[u8; 32]>,
    #[serde(default)]
    pub(crate) dicts: BTreeMap<String, [u8; 32]>,
}

impl ArtifactIndex {
    fn load(build_dir: &Path) -> Option<Self> {
        let path = build_dir.join(ARTIFACT_INDEX_FILE);
        if !fs::symlink_metadata(&path).ok()?.is_file() {
            return None;
        }
        let index: Self = serde_json::from_slice(&fs::read(&path).ok()?).ok()?;
        (index.version == ARTIFACT_INDEX_VERSION).then_some(index)
    }

    fn save(&self, build_dir: &Path) -> Result<(), String> {
        let bytes = serde_json::to_vec(self).map_err(|e| e.to_string())?;
        crate::write_file_atomic(&build_dir.join(ARTIFACT_INDEX_FILE), &bytes)
            .map_err(|e| format!("write artifact index: {e}"))
    }
}

/// CoW-clone (`fclonefileat` / `FICLONE`) or copy `src` to `dst` (never hardlinking), preserving `mtime`.
pub(crate) fn clone_or_copy_isolated(src: &Path, dst: &Path) -> io::Result<(u64, Option<SystemTime>)> {
    let src_meta = fs::symlink_metadata(src)?;
    if !src_meta.is_file() {
        return Err(io::Error::other("not a regular file"));
    }
    let src_mtime = src_meta.modified().ok();
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }
    let _ = fs::remove_file(dst);
    let mut cloned = false;
    #[cfg(target_os = "macos")]
    {
        use std::{ffi::CString, os::{fd::AsRawFd, unix::ffi::OsStrExt}};
        if let (Ok(input), Ok(dir), Some(fname)) = (
            fs::File::open(src),
            fs::File::open(dst.parent().unwrap()),
            dst.file_name().and_then(|n| CString::new(n.as_bytes()).ok()),
        ) {
            if unsafe { libc::fclonefileat(input.as_raw_fd(), dir.as_raw_fd(), fname.as_ptr(), 0x0002) } == 0 {
                cloned = true;
            }
        }
    }
    #[cfg(target_os = "linux")]
    {
        use std::os::fd::AsRawFd;
        if let (Ok(input), Ok(output)) = (fs::File::open(src), fs::File::create(dst)) {
            if unsafe { libc::ioctl(output.as_raw_fd(), 0x4004_9409 as _, input.as_raw_fd()) } == 0 {
                cloned = true;
            } else {
                drop(output);
                let _ = fs::remove_file(dst);
            }
        }
    }
    if !cloned {
        fs::copy(src, dst)?;
    }
    if let Some(mtime) = src_mtime {
        if let Ok(file) = fs::File::options().write(true).open(dst) {
            let _ = file.set_times(fs::FileTimes::new().set_modified(mtime));
        }
    }
    let dst_meta = fs::symlink_metadata(dst)?;
    Ok((dst_meta.len(), dst_meta.modified().ok()))
}

fn read_dict_header_yaml(path: &Path) -> Option<Value> {
    let mut reader = BufReader::new(fs::File::open(path).ok()?).take(1024 * 1024);
    let (mut header, mut line) = (String::new(), String::new());
    while reader.read_line(&mut line).ok()? > 0 {
        if line.trim() == "..." {
            break;
        }
        header.push_str(&line);
        if reader.limit() == 0 {
            return None;
        }
        line.clear();
    }
    serde_yaml::from_str(&header).ok()
}

fn resolve_data_file(user_dir: &Path, shared_dir: &Path, relative: &str) -> Option<PathBuf> {
    let rel = Path::new(relative);
    if relative.is_empty() || !rel.components().all(|c| matches!(c, Component::Normal(_))) {
        return None;
    }
    [user_dir, shared_dir]
        .into_iter()
        .map(|root| root.join(rel))
        .find(|p| fs::symlink_metadata(p).is_ok_and(|m| m.is_file()))
}

fn dict_source_closure(user_dir: &Path, shared_dir: &Path, dict_id: &str) -> Option<Vec<PathBuf>> {
    if !crate::valid_rime_build_id(dict_id) {
        return None;
    }
    let primary_path = resolve_data_file(user_dir, shared_dir, &format!("{dict_id}.dict.yaml"))?;
    let primary_header = read_dict_header_yaml(&primary_path)?;
    let primary_map = primary_header.as_mapping()?;
    let mut visited = BTreeSet::from([dict_id.to_owned()]);
    let mut files = vec![primary_path];
    let mut stack = Vec::new();
    let push_imports = |val: &Value, stack: &mut Vec<String>| -> Option<()> {
        if let Some(seq) = val.as_mapping()?.get(Value::String("import_tables".into())).and_then(Value::as_sequence) {
            for item in seq.iter().rev() {
                let table = item.as_str()?;
                if !table.is_empty() {
                    stack.push(table.to_owned());
                }
            }
        }
        Some(())
    };
    push_imports(&primary_header, &mut stack)?;
    while let Some(table) = stack.pop() {
        if !visited.insert(table.clone()) {
            continue;
        }
        let path = resolve_data_file(user_dir, shared_dir, &format!("{table}.dict.yaml"))?;
        let header = read_dict_header_yaml(&path)?;
        files.push(path);
        push_imports(&header, &mut stack)?;
    }
    let use_preset = primary_map.get(Value::String("use_preset_vocabulary".into())).is_some_and(|v| match v {
        Value::Bool(b) => *b,
        Value::String(s) => s.eq_ignore_ascii_case("true"),
        _ => false,
    });
    let vocab_file = primary_map
        .get(Value::String("vocabulary".into()))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(|v| if v.ends_with(".txt") { v.to_owned() } else { format!("{v}.txt") })
        .or_else(|| use_preset.then(|| "essay.txt".to_owned()));
    if let Some(fname) = vocab_file {
        if let Some(path) = resolve_data_file(user_dir, shared_dir, &fname) {
            files.push(path);
        }
    }
    Some(files)
}

fn compute_dict_closure_sha256(
    librime_version: &str,
    dict_id: &str,
    files: &[PathBuf],
    hash_file: &mut impl FnMut(&Path) -> io::Result<[u8; 32]>,
) -> Option<[u8; 32]> {
    let mut hash = Sha256::new();
    hash.update(b"keytao-dict-closure/v1\0");
    hash.update(librime_version.as_bytes());
    hash.update([0]);
    hash.update(dict_id.as_bytes());
    hash.update([0]);
    for path in files {
        let digest = hash_file(path).ok()?;
        let name = path.file_name()?.to_string_lossy();
        hash.update((name.len() as u64).to_le_bytes());
        hash.update(name.as_bytes());
        hash.update(digest);
    }
    Some(hash.finalize().into())
}

fn compute_default_config_sha256(
    user_dir: &Path,
    shared_dir: &Path,
    librime_version: &str,
    hash_file: &mut impl FnMut(&Path) -> io::Result<[u8; 32]>,
) -> Option<[u8; 32]> {
    let mut hash = Sha256::new();
    hash.update(b"keytao-default-config/v1\0");
    hash.update(librime_version.as_bytes());
    for name in ["default.yaml", "default.custom.yaml", "default-custom.yaml"] {
        hash.update(name.as_bytes());
        if let Some(path) = resolve_data_file(user_dir, shared_dir, name) {
            hash.update([1]);
            hash.update(hash_file(&path).ok()?);
        } else {
            hash.update([0]);
        }
    }
    Some(hash.finalize().into())
}

fn collect_staged_schemas_and_dicts(
    user_dir: &Path,
    shared_dir: &Path,
) -> (Vec<String>, BTreeSet<String>, BTreeMap<String, String>) {
    fn scan_dicts(value: &Value, dicts: &mut BTreeSet<String>) {
        match value {
            Value::Mapping(map) => {
                if let Some(d) = map.get(Value::String("dictionary".into())).and_then(Value::as_str).filter(|s| !s.is_empty() && crate::valid_rime_build_id(s)) {
                    dicts.insert(d.to_owned());
                }
                if let Some(packs) = map.get(Value::String("packs".into())).and_then(Value::as_sequence) {
                    dicts.extend(packs.iter().filter_map(Value::as_str).filter(|s| crate::valid_rime_build_id(s)).map(str::to_owned));
                }
                map.values().for_each(|v| scan_dicts(v, dicts));
            }
            Value::Sequence(items) => items.iter().for_each(|i| scan_dicts(i, dicts)),
            _ => {}
        }
    }

    let (mut schemas, mut visited, mut dicts, mut primary_dict) = (Vec::new(), BTreeSet::new(), BTreeSet::new(), BTreeMap::new());
    let mut pending = VecDeque::from(crate::rime::parse_schema_list_from_dir(user_dir));
    while let Some(id) = pending.pop_front() {
        if !crate::valid_rime_build_id(&id) || !visited.insert(id.clone()) {
            continue;
        }
        schemas.push(id.clone());
        for fname in [format!("{id}.schema.yaml"), format!("{id}.custom.yaml")] {
            let Some(yaml) = resolve_data_file(user_dir, shared_dir, &fname)
                .and_then(|p| fs::read(p).ok())
                .and_then(|b| serde_yaml::from_slice::<Value>(&b).ok())
            else {
                continue;
            };
            if fname.ends_with(".schema.yaml") {
                if let Some(d) = yaml.get("translator").and_then(|t| t.get("dictionary")).and_then(Value::as_str).filter(|s| !s.is_empty() && crate::valid_rime_build_id(s)) {
                    primary_dict.insert(id.clone(), d.to_owned());
                }
                if let Some(deps) = yaml.get("schema").and_then(|s| s.get("dependencies")).and_then(Value::as_sequence) {
                    pending.extend(deps.iter().filter_map(Value::as_str).map(str::to_owned));
                }
            }
            scan_dicts(&yaml, &mut dicts);
        }
    }
    (schemas, dicts, primary_dict)
}

/// Seed verified unchanged compiled artifacts from `previous_build` into `staged_dirs.staging_dir`.
pub(crate) fn seed_stage_build(
    staged_dirs: &RuntimeDirs,
    previous_build: &Path,
    previous_outputs: &BTreeMap<PathBuf, u64>,
    hash_file: &mut impl FnMut(&Path) -> io::Result<[u8; 32]>,
) {
    let Some(librime_version) = crate::librime_runtime_version() else { return };
    let Some(prev_index) = ArtifactIndex::load(previous_build).filter(|i| i.librime_version == librime_version) else {
        return;
    };
    let intact = |name: &str, path: &Path| {
        previous_outputs.get(Path::new(name)).is_some_and(|&len| {
            len > 0 && fs::symlink_metadata(path).is_ok_and(|m| m.is_file() && m.len() == len)
        })
    };
    let (user_dir, shared_dir) = (&staged_dirs.user_data_dir, &staged_dirs.shared_data_dir);
    let (schemas, mut dict_ids, schema_primary_dict) = collect_staged_schemas_and_dicts(user_dir, shared_dir);
    dict_ids.extend(prev_index.dicts.keys().cloned());

    let mut matched_dicts = BTreeSet::new();
    for dict_id in &dict_ids {
        let Some(closure) = dict_source_closure(user_dir, shared_dir, dict_id) else { continue };
        let Some(sha) = compute_dict_closure_sha256(&librime_version, dict_id, &closure, hash_file) else { continue };
        if prev_index.dicts.get(dict_id) != Some(&sha) {
            continue;
        }
        let table = format!("{dict_id}.table.bin");
        let prev_table = previous_build.join(&table);
        if intact(&table, &prev_table)
            && binary_header_matches(&prev_table, RimeBinaryKind::Table, &librime_version)
            && clone_or_copy_isolated(&prev_table, &staged_dirs.staging_dir.join(&table)).is_ok()
        {
            matched_dicts.insert(dict_id.clone());
            let rev = format!("{dict_id}.reverse.bin");
            let prev_rev = previous_build.join(&rev);
            if intact(&rev, &prev_rev) && binary_header_matches(&prev_rev, RimeBinaryKind::Reverse, &librime_version) {
                let _ = clone_or_copy_isolated(&prev_rev, &staged_dirs.staging_dir.join(&rev));
            }
        }
    }

    if let Some(expected_default) = prev_index.default_config_sha256 {
        if compute_default_config_sha256(user_dir, shared_dir, &librime_version, hash_file) == Some(expected_default)
            && intact("default.yaml", &previous_build.join("default.yaml"))
        {
            let _ = clone_or_copy_isolated(&previous_build.join("default.yaml"), &staged_dirs.staging_dir.join("default.yaml"));
        }
    }

    let prev_schema_receipt = crate::schema_inputs::read_receipt_from_build(previous_build);
    if prev_schema_receipt.is_empty() {
        return;
    }
    for id in &schemas {
        let schema = format!("{id}.schema.yaml");
        let prev_schema = previous_build.join(&schema);
        if !intact(&schema, &prev_schema)
            || !crate::schema_inputs::schema_config_matches_receipt(user_dir, previous_build, id, staged_dirs.package_shared(), &prev_schema_receipt)
            || clone_or_copy_isolated(&prev_schema, &staged_dirs.staging_dir.join(&schema)).is_err()
        {
            continue;
        }
        let primary_dict = schema_primary_dict.get(id);
        if primary_dict.is_none_or(|d| matched_dicts.contains(d)) {
            for prism_id in std::iter::once(id.as_str()).chain(primary_dict.map(String::as_str).filter(|d| *d != id.as_str())) {
                let prism = format!("{prism_id}.prism.bin");
                let prev_prism = previous_build.join(&prism);
                let dst = staged_dirs.staging_dir.join(&prism);
                if !dst.exists() && intact(&prism, &prev_prism) && binary_header_matches(&prev_prism, RimeBinaryKind::Prism, &librime_version) {
                    let _ = clone_or_copy_isolated(&prev_prism, &dst);
                }
            }
        }
    }
}

pub(crate) fn seed_all_for_validate_only(previous_build: &Path, stage_build: &Path) -> Result<(), String> {
    fs::create_dir_all(stage_build).map_err(|e| format!("create stage build: {e}"))?;
    for entry in fs::read_dir(previous_build).map_err(|e| format!("read previous build: {e}"))? {
        let entry = entry.map_err(|e| e.to_string())?;
        let name = entry.file_name();
        let Some(name_str) = name.to_str().filter(|n| !n.starts_with('.')) else { continue };
        let src = entry.path();
        if fs::symlink_metadata(&src).map_err(|e| e.to_string())?.is_file() {
            clone_or_copy_isolated(&src, &stage_build.join(name_str)).map_err(|e| format!("seed {name_str}: {e}"))?;
        }
    }
    Ok(())
}

pub(crate) fn record_stage_artifact_index(
    staged_dirs: &RuntimeDirs,
    hash_file: &mut impl FnMut(&Path) -> io::Result<[u8; 32]>,
) -> Option<ArtifactIndex> {
    let librime_version = crate::librime_runtime_version()?;
    let (user_dir, shared_dir) = (&staged_dirs.user_data_dir, &staged_dirs.shared_data_dir);
    let mut dicts = BTreeMap::new();
    if let Ok(entries) = fs::read_dir(&staged_dirs.staging_dir) {
        for entry in entries.flatten() {
            let fname = entry.file_name();
            let Some(dict_id) = fname.to_str().and_then(|n| n.strip_suffix(".table.bin")).filter(|id| crate::valid_rime_build_id(id)) else {
                continue;
            };
            if binary_header_matches(&entry.path(), RimeBinaryKind::Table, &librime_version) {
                if let Some(closure) = dict_source_closure(user_dir, shared_dir, dict_id) {
                    if let Some(sha) = compute_dict_closure_sha256(&librime_version, dict_id, &closure, hash_file) {
                        dicts.insert(dict_id.to_owned(), sha);
                    }
                }
            }
        }
    }
    let default_config_sha256 = compute_default_config_sha256(user_dir, shared_dir, &librime_version, hash_file);
    let index = ArtifactIndex { version: ARTIFACT_INDEX_VERSION, librime_version, default_config_sha256, dicts };
    let _ = index.save(&staged_dirs.staging_dir);
    Some(index)
}
