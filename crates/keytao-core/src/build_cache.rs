//! Safe incremental build seeding and librime binary header verification for
//! isolated Rime package deployments.
//!
//! Safety invariants:
//! - Files seeded into `stage/build/` BEFORE `librime` runs are NEVER hardlinked
//!   (always CoW-cloned or copied), because `ReverseDb::Build` resizes mapped files
//!   in-place and `Config::SaveToFile` truncates in-place.
//! - Seeding a `.schema.yaml` requires an exact SHA-256 match of its config closure
//!   against the trusted `.keytao-schema-inputs.json` receipt (never relies on mtime alone).
//! - Seeding a `.table.bin` / `.reverse.bin` from the previous live build of the same
//!   package requires an exact SHA-256 match of the dictionary's source closure, valid
//!   binary magic/format version, and matching non-zero recorded output size.

use crate::RuntimeDirs;
use serde::{Deserialize, Serialize};
use serde_yaml::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{self, BufRead, BufReader, Read},
    path::{Component, Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::{Instant, SystemTime},
};

static SYNC_BARRIER_NS: AtomicU64 = AtomicU64::new(0);
static SYNC_BARRIER_FILES: AtomicU64 = AtomicU64::new(0);

pub(crate) fn reset_sync_barrier_counters() {
    SYNC_BARRIER_NS.store(0, Ordering::Relaxed);
    SYNC_BARRIER_FILES.store(0, Ordering::Relaxed);
}

pub(crate) fn sync_barrier_counters() -> (u64, u64) {
    (
        SYNC_BARRIER_NS.load(Ordering::Relaxed),
        SYNC_BARRIER_FILES.load(Ordering::Relaxed),
    )
}

/// Flush a batch of newly written files with a single durability barrier before
/// publishing a receipt, manifest, or generation marker:
/// - Linux/Android: `syncfs` on `dir`, falling back to `fsync` per file if `syncfs` fails.
/// - macOS/iOS: plain `libc::fsync` per written file and one `F_FULLFSYNC` barrier at the end.
/// - Windows: `FlushFileBuffers` (`File::sync_all`) per written file.
pub fn sync_written_files(dir: &Path, files: &[PathBuf]) -> io::Result<()> {
    if files.is_empty() {
        return Ok(());
    }
    let started = Instant::now();
    let result = sync_written_files_platform(dir, files);
    let elapsed_ns = u64::try_from(started.elapsed().as_nanos()).unwrap_or(u64::MAX);
    SYNC_BARRIER_NS.fetch_add(elapsed_ns, Ordering::Relaxed);
    SYNC_BARRIER_FILES.fetch_add(files.len() as u64, Ordering::Relaxed);
    result
}

#[cfg(any(target_os = "linux", target_os = "android"))]
fn sync_written_files_platform(dir: &Path, files: &[PathBuf]) -> io::Result<()> {
    use std::os::fd::AsRawFd;
    if let Ok(dir_file) = fs::File::open(dir) {
        // SAFETY: `dir_file` is an open descriptor on the filesystem containing `dir`.
        if unsafe { libc::syscall(libc::SYS_syncfs, dir_file.as_raw_fd() as libc::c_long) } == 0 {
            return Ok(());
        }
    }
    for path in files {
        fs::File::open(path)?.sync_all()?;
    }
    if let Ok(dir_file) = fs::File::open(dir) {
        let _ = dir_file.sync_all();
    }
    Ok(())
}

#[cfg(any(target_os = "macos", target_os = "ios"))]
fn sync_written_files_platform(dir: &Path, files: &[PathBuf]) -> io::Result<()> {
    use std::os::fd::AsRawFd;
    fn fsync_fd(fd: libc::c_int) -> io::Result<()> {
        loop {
            // SAFETY: `fd` is a valid open file descriptor.
            if unsafe { libc::fsync(fd) } == 0 {
                return Ok(());
            }
            let err = io::Error::last_os_error();
            if err.kind() != io::ErrorKind::Interrupted {
                return Err(err);
            }
        }
    }
    let mut last_file = None;
    for path in files {
        let file = fs::File::open(path)?;
        fsync_fd(file.as_raw_fd())?;
        last_file = Some(file);
    }
    let mut fullsync_ok = false;
    for target in [fs::File::open(dir).ok(), last_file].into_iter().flatten() {
        let fd = target.as_raw_fd();
        // SAFETY: `fd` is a valid open file descriptor; F_FULLFSYNC flushes the drive cache.
        if unsafe { libc::fcntl(fd, libc::F_FULLFSYNC) } == 0 {
            fullsync_ok = true;
            break;
        }
        let err = io::Error::last_os_error();
        if !matches!(
            err.raw_os_error(),
            Some(libc::ENOTSUP | libc::EINVAL | libc::ENOTTY)
        ) {
            return Err(err);
        }
    }
    if !fullsync_ok {
        if let Ok(dir_file) = fs::File::open(dir) {
            fsync_fd(dir_file.as_raw_fd())?;
        }
    }
    Ok(())
}

#[cfg(target_os = "windows")]
fn sync_written_files_platform(_dir: &Path, files: &[PathBuf]) -> io::Result<()> {
    for path in files {
        // FlushFileBuffers requires write access on Windows.
        fs::File::options().write(true).open(path)?.sync_all()?;
    }
    Ok(())
}

pub(crate) const ARTIFACT_INDEX_FILE: &str = ".keytao-artifact-index.json";
const ARTIFACT_INDEX_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RimeBinaryKind {
    Table,
    Reverse,
    Prism,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RimeBinaryHeader {
    pub(crate) kind: RimeBinaryKind,
    pub(crate) format_version: String,
}

/// Inspect the binary header of a librime `.table.bin`, `.reverse.bin`, or `.prism.bin`.
pub(crate) fn read_rime_binary_header(path: &Path) -> Option<RimeBinaryHeader> {
    let mut file = fs::File::open(path).ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || meta.len() < 48 {
        return None;
    }
    let mut buf = [0u8; 48];
    file.read_exact(&mut buf).ok()?;

    let (kind, prefix) = if buf.starts_with(b"Rime::Table/") {
        (RimeBinaryKind::Table, b"Rime::Table/".as_slice())
    } else if buf.starts_with(b"Rime::Reverse/") {
        (RimeBinaryKind::Reverse, b"Rime::Reverse/".as_slice())
    } else if buf.starts_with(b"Rime::Prism/") {
        (RimeBinaryKind::Prism, b"Rime::Prism/".as_slice())
    } else {
        return None;
    };

    let ver_slice = &buf[prefix.len()..32];
    let end = ver_slice.iter().position(|&b| b == 0)?;
    if end == 0 {
        return None;
    }
    let format_version = std::str::from_utf8(&ver_slice[..end]).ok()?.to_owned();
    if !format_version
        .bytes()
        .all(|b| b.is_ascii_digit() || b == b'.')
    {
        return None;
    }
    Some(RimeBinaryHeader {
        kind,
        format_version,
    })
}

/// Parse a `major.minor` pair from a librime version string like `"1.19.0"`.
fn parse_major_minor(version: &str) -> Option<(u32, u32)> {
    let mut parts = version.split('.');
    let major = parts.next()?.parse().ok()?;
    let minor = parts.next()?.parse().ok()?;
    Some((major, minor))
}

/// Check whether a compiled binary's format version is accepted by the running librime.
pub(crate) fn binary_header_compatible(header: &RimeBinaryHeader, librime_version: &str) -> bool {
    let Some((major, minor)) = parse_major_minor(librime_version) else {
        return false;
    };
    match header.kind {
        RimeBinaryKind::Table => header.format_version == "4.0",
        RimeBinaryKind::Reverse => header.format_version == "3.1",
        RimeBinaryKind::Prism => {
            if (major, minor) >= (1, 18) {
                header.format_version == "5.0"
            } else if (major, minor) >= (1, 16) {
                header.format_version == "4.0"
            } else {
                header.format_version == "3.0"
            }
        }
    }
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
    pub(crate) fn load(build_dir: &Path) -> Option<Self> {
        let path = build_dir.join(ARTIFACT_INDEX_FILE);
        let meta = fs::symlink_metadata(&path).ok()?;
        if !meta.is_file() {
            return None;
        }
        let index: Self = serde_json::from_slice(&fs::read(&path).ok()?).ok()?;
        (index.version == ARTIFACT_INDEX_VERSION).then_some(index)
    }

    pub(crate) fn save(&self, build_dir: &Path) -> Result<(), String> {
        let bytes = serde_json::to_vec(self).map_err(|e| e.to_string())?;
        crate::write_file_atomic(&build_dir.join(ARTIFACT_INDEX_FILE), &bytes)
            .map_err(|e| format!("write artifact index: {e}"))
    }
}

/// CoW-clone (APFS `fclonefileat` / Linux `FICLONE`) or copy `src` to `dst`,
/// NEVER hardlinking so in-place writes during compile can never corrupt `src`.
/// Preserves `mtime` so post-compile inspection can verify untouched artifacts.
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
        use std::{
            ffi::CString,
            os::{fd::AsRawFd, unix::ffi::OsStrExt},
        };
        const CLONE_NOOWNERCOPY: u32 = 0x0002;
        if let (Ok(input), Ok(dir), Some(fname)) = (
            fs::File::open(src),
            fs::File::open(dst.parent().unwrap()),
            dst.file_name().and_then(|n| CString::new(n.as_bytes()).ok()),
        ) {
            if unsafe {
                libc::fclonefileat(
                    input.as_raw_fd(),
                    dir.as_raw_fd(),
                    fname.as_ptr(),
                    CLONE_NOOWNERCOPY,
                )
            } == 0
            {
                cloned = true;
            }
        }
    }

    #[cfg(target_os = "linux")]
    {
        use std::os::fd::AsRawFd;
        const FICLONE: libc::c_ulong = 0x4004_9409;
        if let (Ok(input), Ok(output)) = (fs::File::open(src), fs::File::create(dst)) {
            if unsafe { libc::ioctl(output.as_raw_fd(), FICLONE as _, input.as_raw_fd()) } == 0 {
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
    let mut header = String::new();
    let mut line = String::new();
    loop {
        line.clear();
        let n = reader.read_line(&mut line).ok()?;
        if n == 0 {
            break;
        }
        if line.trim() == "..." {
            break;
        }
        header.push_str(&line);
        if reader.limit() == 0 {
            return None;
        }
    }
    serde_yaml::from_str(&header).ok()
}

fn resolve_data_file(user_dir: &Path, shared_dir: &Path, relative: &str) -> Option<PathBuf> {
    let rel_path = Path::new(relative);
    if relative.is_empty()
        || !rel_path
            .components()
            .all(|c| matches!(c, Component::Normal(_)))
    {
        return None;
    }
    for root in [user_dir, shared_dir] {
        let candidate = root.join(rel_path);
        if fs::symlink_metadata(&candidate).is_ok_and(|m| m.is_file()) {
            return Some(candidate);
        }
    }
    None
}

/// Resolve the exact ordered list of source files that librime's `DictCompiler`
/// hashes for `dict_id` (DFS over `import_tables`, plus `essay.txt` / `<vocabulary>.txt`
/// when `use_preset_vocabulary` is enabled).
pub(crate) fn dict_source_closure(
    user_dir: &Path,
    shared_dir: &Path,
    dict_id: &str,
) -> Option<Vec<PathBuf>> {
    if !crate::valid_rime_build_id(dict_id) {
        return None;
    }
    let primary_path = resolve_data_file(user_dir, shared_dir, &format!("{dict_id}.dict.yaml"))?;
    let primary_header = read_dict_header_yaml(&primary_path)?;
    let primary_map = primary_header.as_mapping()?;

    let mut visited = BTreeSet::new();
    let mut files = Vec::new();
    visited.insert(dict_id.to_owned());
    files.push(primary_path);

    let mut stack = Vec::new();
    if let Some(imports) = primary_map
        .get(Value::String("import_tables".into()))
        .and_then(Value::as_sequence)
    {
        for item in imports.iter().rev() {
            let table = item.as_str()?;
            if !table.is_empty() {
                stack.push(table.to_owned());
            }
        }
    }

    while let Some(table) = stack.pop() {
        if !visited.insert(table.clone()) {
            continue;
        }
        let path = resolve_data_file(user_dir, shared_dir, &format!("{table}.dict.yaml"))?;
        let header = read_dict_header_yaml(&path)?;
        files.push(path);
        if let Some(imports) = header
            .as_mapping()
            .and_then(|m| m.get(Value::String("import_tables".into())))
            .and_then(Value::as_sequence)
        {
            for item in imports.iter().rev() {
                let sub = item.as_str()?;
                if !sub.is_empty() {
                    stack.push(sub.to_owned());
                }
            }
        }
    }

    let use_preset = primary_map
        .get(Value::String("use_preset_vocabulary".into()))
        .is_some_and(|v| match v {
            Value::Bool(b) => *b,
            Value::String(s) => s.eq_ignore_ascii_case("true"),
            _ => false,
        });
    let vocab_name = primary_map
        .get(Value::String("vocabulary".into()))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty());
    if let Some(vocab) = vocab_name {
        let fname = if vocab.ends_with(".txt") {
            vocab.to_owned()
        } else {
            format!("{vocab}.txt")
        };
        if let Some(path) = resolve_data_file(user_dir, shared_dir, &fname) {
            files.push(path);
        }
    } else if use_preset {
        if let Some(path) = resolve_data_file(user_dir, shared_dir, "essay.txt") {
            files.push(path);
        }
    }

    Some(files)
}

/// Compute a collision-resistant SHA-256 over a dictionary's source closure + librime version.
pub(crate) fn compute_dict_closure_sha256(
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

/// Compute SHA-256 over `default.yaml`, `default.custom.yaml`, `default-custom.yaml`
/// in the staged workspace so `build/default.yaml` is only seeded when identical.
pub(crate) fn compute_default_config_sha256(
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
            let digest = hash_file(&path).ok()?;
            hash.update([1]);
            hash.update(digest);
        } else {
            hash.update([0]);
        }
    }
    Some(hash.finalize().into())
}

/// Collect all dictionary IDs and `(schema_id -> primary_dict_id)` referenced by the
/// staged `default.custom.yaml` / `default.yaml` schema list (and transitive schema deps).
fn collect_staged_schemas_and_dicts(
    user_dir: &Path,
    shared_dir: &Path,
) -> (Vec<String>, BTreeSet<String>, BTreeMap<String, String>) {
    let initial = crate::rime::parse_schema_list_from_dir(user_dir);
    let mut schemas = Vec::new();
    let mut visited_schemas = BTreeSet::new();
    let mut pending = std::collections::VecDeque::from(initial);
    let mut dicts = BTreeSet::new();
    let mut schema_primary_dict = BTreeMap::new();

    fn scan_dicts(value: &Value, dicts: &mut BTreeSet<String>) {
        match value {
            Value::Mapping(map) => {
                if let Some(d) = map
                    .get(Value::String("dictionary".into()))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty() && crate::valid_rime_build_id(s))
                {
                    dicts.insert(d.to_owned());
                }
                if let Some(packs) = map
                    .get(Value::String("packs".into()))
                    .and_then(Value::as_sequence)
                {
                    for p in packs {
                        if let Some(s) = p.as_str().filter(|s| crate::valid_rime_build_id(s)) {
                            dicts.insert(s.to_owned());
                        }
                    }
                }
                for v in map.values() {
                    scan_dicts(v, dicts);
                }
            }
            Value::Sequence(items) => {
                for item in items {
                    scan_dicts(item, dicts);
                }
            }
            _ => {}
        }
    }

    while let Some(id) = pending.pop_front() {
        if !crate::valid_rime_build_id(&id) || !visited_schemas.insert(id.clone()) {
            continue;
        }
        schemas.push(id.clone());
        for fname in [format!("{id}.schema.yaml"), format!("{id}.custom.yaml")] {
            let Some(path) = resolve_data_file(user_dir, shared_dir, &fname) else {
                continue;
            };
            let Ok(bytes) = fs::read(&path) else {
                continue;
            };
            let Ok(yaml) = serde_yaml::from_slice::<Value>(&bytes) else {
                continue;
            };
            if fname.ends_with(".schema.yaml") {
                if let Some(primary) = yaml
                    .get("translator")
                    .and_then(|t| t.get("dictionary"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty() && crate::valid_rime_build_id(s))
                {
                    schema_primary_dict.insert(id.clone(), primary.to_owned());
                }
                if let Some(deps) = yaml
                    .get("schema")
                    .and_then(|s| s.get("dependencies"))
                    .and_then(Value::as_sequence)
                {
                    for dep in deps {
                        if let Some(dep_id) = dep.as_str() {
                            pending.push_back(dep_id.to_owned());
                        }
                    }
                }
            }
            scan_dicts(&yaml, &mut dicts);
        }
    }

    (schemas, dicts, schema_primary_dict)
}

/// Seed verified unchanged compiled artifacts from the previous live build of the same
/// package into `staged_dirs.staging_dir` BEFORE librime runs, using CoW clone or copy.
pub(crate) fn seed_stage_build(
    staged_dirs: &RuntimeDirs,
    previous_build: &Path,
    previous_outputs: &BTreeMap<PathBuf, u64>,
    hash_file: &mut impl FnMut(&Path) -> io::Result<[u8; 32]>,
) {
    let Some(librime_version) = crate::librime_runtime_version() else {
        return;
    };
    let Some(prev_index) = ArtifactIndex::load(previous_build)
        .filter(|idx| idx.librime_version == librime_version)
    else {
        return;
    };

    let expected_intact = |name: &str, path: &Path| -> bool {
        let Some(&recorded_len) = previous_outputs.get(Path::new(name)) else {
            return false;
        };
        if recorded_len == 0 {
            return false;
        }
        fs::symlink_metadata(path)
            .is_ok_and(|meta| meta.is_file() && meta.len() == recorded_len)
    };

    let user_dir = &staged_dirs.user_data_dir;
    let shared_dir = &staged_dirs.shared_data_dir;
    let (schemas, mut dict_ids, schema_primary_dict) =
        collect_staged_schemas_and_dicts(user_dir, shared_dir);
    dict_ids.extend(prev_index.dicts.keys().cloned());

    // 1. Seed verified `.table.bin` and `.reverse.bin` for every unchanged dictionary.
    let mut matched_dicts = BTreeSet::new();
    for dict_id in &dict_ids {
        let Some(closure) = dict_source_closure(user_dir, shared_dir, dict_id) else {
            continue;
        };
        let Some(closure_sha) =
            compute_dict_closure_sha256(&librime_version, dict_id, &closure, hash_file)
        else {
            continue;
        };
        if prev_index.dicts.get(dict_id) != Some(&closure_sha) {
            continue;
        }
        let table_name = format!("{dict_id}.table.bin");
        let prev_table = previous_build.join(&table_name);
        if expected_intact(&table_name, &prev_table)
            && read_rime_binary_header(&prev_table).is_some_and(|h| {
                h.kind == RimeBinaryKind::Table && binary_header_compatible(&h, &librime_version)
            })
            && clone_or_copy_isolated(&prev_table, &staged_dirs.staging_dir.join(&table_name))
                .is_ok()
        {
            matched_dicts.insert(dict_id.clone());
            let rev_name = format!("{dict_id}.reverse.bin");
            let prev_rev = previous_build.join(&rev_name);
            if expected_intact(&rev_name, &prev_rev)
                && read_rime_binary_header(&prev_rev).is_some_and(|h| {
                    h.kind == RimeBinaryKind::Reverse
                        && binary_header_compatible(&h, &librime_version)
                })
            {
                let _ = clone_or_copy_isolated(&prev_rev, &staged_dirs.staging_dir.join(&rev_name));
            }
        }
    }

    // 2. Seed `default.yaml` ONLY if default config source closure SHA-256 matches and intact.
    if let Some(expected_default) = prev_index.default_config_sha256 {
        let current_default =
            compute_default_config_sha256(user_dir, shared_dir, &librime_version, hash_file);
        if current_default == Some(expected_default) {
            let prev_default = previous_build.join("default.yaml");
            if expected_intact("default.yaml", &prev_default) {
                let _ = clone_or_copy_isolated(
                    &prev_default,
                    &staged_dirs.staging_dir.join("default.yaml"),
                );
            }
        }
    }

    // 3. Seed `<schema>.schema.yaml` (+ `<prism>.prism.bin` when its primary dict also matched)
    //    ONLY when the schema's full config closure SHA-256 matches the trusted schema receipt.
    let prev_schema_receipt = crate::schema_inputs::read_receipt_from_build(previous_build);
    if !prev_schema_receipt.is_empty() {
        for id in &schemas {
            let schema_name = format!("{id}.schema.yaml");
            let prev_schema = previous_build.join(&schema_name);
            if !expected_intact(&schema_name, &prev_schema)
                || !crate::schema_inputs::schema_config_matches_receipt(
                    user_dir,
                    previous_build,
                    id,
                    staged_dirs.package_shared(),
                    &prev_schema_receipt,
                )
            {
                continue;
            }
            if clone_or_copy_isolated(&prev_schema, &staged_dirs.staging_dir.join(&schema_name))
                .is_err()
            {
                continue;
            }
            let primary_dict = schema_primary_dict.get(id);
            let dict_ok = primary_dict.is_none_or(|d| matched_dicts.contains(d));
            if dict_ok {
                for prism_id in std::iter::once(id.as_str())
                    .chain(primary_dict.map(String::as_str).filter(|d| *d != id.as_str()))
                {
                    let prism_name = format!("{prism_id}.prism.bin");
                    let prev_prism = previous_build.join(&prism_name);
                    let dst = staged_dirs.staging_dir.join(&prism_name);
                    if !dst.exists()
                        && expected_intact(&prism_name, &prev_prism)
                        && read_rime_binary_header(&prev_prism).is_some_and(|h| {
                            h.kind == RimeBinaryKind::Prism
                                && binary_header_compatible(&h, &librime_version)
                        })
                    {
                        let _ = clone_or_copy_isolated(&prev_prism, &dst);
                    }
                }
            }
        }
    }
}

/// Seed ALL verified compiled outputs from `previous_build` into `stage_build` for
/// the validate-only fast path (when `compile_inputs` is unchanged, e.g. Lua-only edits).
pub(crate) fn seed_all_for_validate_only(
    previous_build: &Path,
    stage_build: &Path,
) -> Result<(), String> {
    fs::create_dir_all(stage_build).map_err(|e| format!("create stage build: {e}"))?;
    let entries =
        fs::read_dir(previous_build).map_err(|e| format!("read previous build: {e}"))?;
    for entry in entries {
        let entry = entry.map_err(|e| e.to_string())?;
        let name = entry.file_name();
        let Some(name_str) = name.to_str() else {
            continue;
        };
        if name_str == ".keytao-package-receipt.json"
            || name_str == ".keytao-schema-inputs.json"
            || name_str == ARTIFACT_INDEX_FILE
            || name_str == crate::DEPLOYED_FILE
            || name_str == crate::DEPLOYING_FILE
            || name_str.starts_with('.')
        {
            continue;
        }
        let src = entry.path();
        let meta = fs::symlink_metadata(&src).map_err(|e| e.to_string())?;
        if !meta.is_file() {
            continue;
        }
        clone_or_copy_isolated(&src, &stage_build.join(name_str))
            .map_err(|e| format!("seed {name_str}: {e}"))?;
    }
    Ok(())
}

/// Build an `ArtifactIndex` for a freshly compiled `stage_build` and save it inside `stage_build`.
pub(crate) fn record_stage_artifact_index(
    staged_dirs: &RuntimeDirs,
    hash_file: &mut impl FnMut(&Path) -> io::Result<[u8; 32]>,
) -> Option<ArtifactIndex> {
    let librime_version = crate::librime_runtime_version()?;
    let user_dir = &staged_dirs.user_data_dir;
    let shared_dir = &staged_dirs.shared_data_dir;
    let mut dicts = BTreeMap::new();
    if let Ok(entries) = fs::read_dir(&staged_dirs.staging_dir) {
        for entry in entries.flatten() {
            let fname = entry.file_name();
            let Some(dict_id) = fname
                .to_str()
                .and_then(|n| n.strip_suffix(".table.bin"))
                .filter(|id| crate::valid_rime_build_id(id))
            else {
                continue;
            };
            let table_path = entry.path();
            if !read_rime_binary_header(&table_path).is_some_and(|h| {
                h.kind == RimeBinaryKind::Table && binary_header_compatible(&h, &librime_version)
            }) {
                continue;
            }
            if let Some(closure) = dict_source_closure(user_dir, shared_dir, dict_id) {
                if let Some(sha) =
                    compute_dict_closure_sha256(&librime_version, dict_id, &closure, hash_file)
                {
                    dicts.insert(dict_id.to_owned(), sha);
                }
            }
        }
    }
    let default_config_sha256 =
        compute_default_config_sha256(user_dir, shared_dir, &librime_version, hash_file);
    let index = ArtifactIndex {
        version: ARTIFACT_INDEX_VERSION,
        librime_version,
        default_config_sha256,
        dicts,
    };
    let _ = index.save(&staged_dirs.staging_dir);
    Some(index)
}
