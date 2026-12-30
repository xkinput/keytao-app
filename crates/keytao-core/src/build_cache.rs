//! Safe incremental build seeding, librime binary header verification, and bounded
//! content-addressed artifact cache for isolated Rime package deployments.
//!
//! Safety invariants:
//! - Files seeded into `stage/build/` BEFORE `librime` runs are NEVER hardlinked
//!   (always CoW-cloned or copied), because `ReverseDb::Build` resizes mapped files
//!   in-place and `Config::SaveToFile` truncates in-place.
//! - After compilation succeeds, seeded files whose `(len, mtime)` were not modified
//!   by librime may be replaced with hardlinks to their verified origin to avoid
//!   duplicate disk blocks on non-CoW filesystems and preserve untouched build stamps.
//! - Seeding a `.schema.yaml` requires an exact SHA-256 match of its config closure
//!   against the trusted `.keytao-schema-inputs.json` receipt (never relies on mtime alone).
//! - Seeding a `.table.bin` / `.reverse.bin` from previous builds or `.artifact-cache/`
//!   requires an exact SHA-256 match of the dictionary's source closure AND valid binary
//!   magic/format version.

use crate::RuntimeDirs;
use serde::{Deserialize, Serialize};
use serde_yaml::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{self, BufRead, BufReader, Read},
    path::{Component, Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};

pub(crate) const ARTIFACT_INDEX_FILE: &str = ".keytao-artifact-index.json";
const ARTIFACT_INDEX_VERSION: u32 = 1;
const ARTIFACT_CACHE_DIR: &str = "runtime/.artifact-cache";
const ARTIFACT_CACHE_LOCK: &str = ".lock";
const MAX_ARTIFACT_CACHE_BYTES: u64 = 256 * 1024 * 1024;
const MAX_ARTIFACT_CACHE_ENTRIES: usize = 32;

/// Standard IEEE 802.3 CRC-32 matching `boost::crc_32_type` used by librime's `DictCompiler`.
pub struct Crc32 {
    state: u32,
}

impl Default for Crc32 {
    fn default() -> Self {
        Self::new()
    }
}

impl Crc32 {
    const TABLE: [u32; 256] = {
        let mut table = [0u32; 256];
        let mut i = 0u32;
        while i < 256 {
            let mut c = i;
            let mut j = 0;
            while j < 8 {
                if c & 1 != 0 {
                    c = 0xEDB8_8320 ^ (c >> 1);
                } else {
                    c >>= 1;
                }
                j += 1;
            }
            table[i as usize] = c;
            i += 1;
        }
        table
    };

    /// Create a CRC-32 hasher matching librime's `ChecksumComputer(0)` (`boost::crc_32_type(0)`),
    /// which overrides the default `0xFFFF_FFFF` initial remainder with `0` and still XORs the
    /// final value with `0xFFFF_FFFF`.
    pub const fn new() -> Self {
        Self { state: 0 }
    }

    pub fn update(&mut self, bytes: &[u8]) {
        let mut crc = self.state;
        for &b in bytes {
            let idx = ((crc ^ u32::from(b)) & 0xFF) as usize;
            crc = Self::TABLE[idx] ^ (crc >> 8);
        }
        self.state = crc;
    }

    pub fn update_file(&mut self, path: &Path) -> io::Result<()> {
        let mut file = fs::File::open(path)?;
        let mut buf = [0u8; 64 * 1024];
        loop {
            let n = file.read(&mut buf)?;
            if n == 0 {
                break;
            }
            self.update(&buf[..n]);
        }
        Ok(())
    }

    pub const fn finalize(self) -> u32 {
        !self.state
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RimeBinaryKind {
    Table,
    Reverse,
    Prism,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RimeBinaryHeader {
    pub kind: RimeBinaryKind,
    pub format_version: String,
    pub dict_file_checksum: u32,
    pub schema_file_checksum: Option<u32>,
}

/// Inspect the binary header of a librime `.table.bin`, `.reverse.bin`, or `.prism.bin`.
pub fn read_rime_binary_header(path: &Path) -> Option<RimeBinaryHeader> {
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
    let dict_file_checksum = u32::from_le_bytes(buf[32..36].try_into().ok()?);
    let schema_file_checksum = (kind == RimeBinaryKind::Prism)
        .then(|| u32::from_le_bytes(buf[36..40].try_into().unwrap()));
    Some(RimeBinaryHeader {
        kind,
        format_version,
        dict_file_checksum,
        schema_file_checksum,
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
pub fn binary_header_compatible(header: &RimeBinaryHeader, librime_version: &str) -> bool {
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

#[derive(Clone)]
pub(crate) struct SeededFile {
    pub(crate) name: String,
    pub(crate) origin: PathBuf,
    pub(crate) len: u64,
    pub(crate) mtime: Option<SystemTime>,
}

/// CoW-clone (APFS `fclonefileat` / Linux `FICLONE`) or copy `src` to `dst`,
/// NEVER hardlinking so in-place writes during compile can never corrupt `src`.
/// Preserves `mtime` so post-compile inspection can verify the file stayed untouched.
pub(crate) fn clone_or_copy_isolated(src: &Path, dst: &Path) -> io::Result<(u64, Option<SystemTime>)> {
    let src_meta = fs::symlink_metadata(src)?;
    if !src_meta.is_file() {
        return Err(io::Error::other("not a regular file"));
    }
    let _src_len = src_meta.len();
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
            os::{
                fd::AsRawFd,
                unix::ffi::OsStrExt,
            },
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

/// After compilation finishes, replace any seeded file in `stage_build` whose `(len, mtime)`
/// was NOT touched by librime with a hardlink to its verified `origin`.
pub(crate) fn deduplicate_unchanged_seeded_files(stage_build: &Path, seeded: &[SeededFile]) {
    let nonce = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    for (idx, item) in seeded.iter().enumerate() {
        let dst = stage_build.join(&item.name);
        let Ok(cur) = fs::symlink_metadata(&dst) else {
            continue;
        };
        if !cur.is_file() || cur.len() != item.len || cur.modified().ok() != item.mtime {
            continue;
        }
        let Ok(orig) = fs::symlink_metadata(&item.origin) else {
            continue;
        };
        if !orig.is_file() || orig.len() != item.len || orig.modified().ok() != item.mtime {
            continue;
        }
        let tmp = stage_build.join(format!(
            ".keytao-dedup-{}-{nonce}-{idx}",
            std::process::id()
        ));
        let _ = fs::remove_file(&tmp);
        if fs::hard_link(&item.origin, &tmp).is_ok() {
            if fs::rename(&tmp, &dst).is_err() {
                let _ = fs::remove_file(&tmp);
            }
        }
    }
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
/// hashes into `dict_file_checksum` for `dict_id` (DFS over `import_tables`,
/// plus `essay.txt` / `<vocabulary>.txt` when `use_preset_vocabulary` is enabled).
pub fn dict_source_closure(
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

/// Compute CRC-32 matching librime's `DictCompiler::dict_file_checksum` for a resolved closure.
pub fn compute_dict_closure_crc32(files: &[PathBuf]) -> io::Result<u32> {
    let mut crc = Crc32::new();
    for path in files {
        crc.update_file(path)?;
    }
    Ok(crc.finalize())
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

#[derive(Deserialize, Serialize)]
struct CacheEntryMeta {
    dict_id: String,
    librime_version: String,
    last_used_secs: i64,
    bytes: u64,
}

fn hex_sha256(bytes: &[u8; 32]) -> String {
    let mut s = String::with_capacity(64);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(&mut s, "{b:02x}");
    }
    s
}

fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|d| i64::try_from(d.as_secs()).ok())
        .unwrap_or(0)
}

fn artifact_cache_root(control_root: &Path) -> PathBuf {
    control_root.join(ARTIFACT_CACHE_DIR)
}

fn lock_artifact_cache(cache_root: &Path) -> Option<fs::File> {
    fs::create_dir_all(cache_root).ok()?;
    let lock_file = fs::File::options()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(cache_root.join(ARTIFACT_CACHE_LOCK))
        .ok()?;
    crate::lock_file(&lock_file, false).ok()?;
    Some(lock_file)
}

/// Seed verified unchanged compiled artifacts from `previous_build` and/or
/// `control_root/runtime/.artifact-cache/` into `stage_dirs.staging_dir` BEFORE librime runs.
/// Returns the list of seeded files for post-compile deduplication.
pub(crate) fn seed_stage_build(
    control_root: &Path,
    staged_dirs: &RuntimeDirs,
    previous_build: Option<&Path>,
    hash_file: &mut impl FnMut(&Path) -> io::Result<[u8; 32]>,
) -> Vec<SeededFile> {
    let mut seeded = Vec::new();
    let Some(librime_version) = crate::librime_runtime_version() else {
        return seeded;
    };

    let user_dir = &staged_dirs.user_data_dir;
    let shared_dir = &staged_dirs.shared_data_dir;
    let (schemas, mut dict_ids, schema_primary_dict) =
        collect_staged_schemas_and_dicts(user_dir, shared_dir);

    let prev_index = previous_build.and_then(ArtifactIndex::load).filter(|idx| {
        idx.librime_version == librime_version
    });
    if let Some(ref idx) = prev_index {
        dict_ids.extend(idx.dicts.keys().cloned());
    }

    // 1. Seed verified `.table.bin` and `.reverse.bin` for every unchanged dictionary.
    let cache_root = artifact_cache_root(control_root);
    let _cache_lock = cache_root.is_dir().then(|| lock_artifact_cache(&cache_root)).flatten();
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

        let mut seeded_table = false;
        // Prefer previous_build if its ArtifactIndex matches this exact dict closure SHA-256.
        if let (Some(prev_build), Some(ref idx)) = (previous_build, &prev_index) {
            if idx.dicts.get(dict_id) == Some(&closure_sha) {
                let table_name = format!("{dict_id}.table.bin");
                let prev_table = prev_build.join(&table_name);
                if read_rime_binary_header(&prev_table)
                    .is_some_and(|h| h.kind == RimeBinaryKind::Table && binary_header_compatible(&h, &librime_version))
                {
                    if let Ok((len, mtime)) =
                        clone_or_copy_isolated(&prev_table, &staged_dirs.staging_dir.join(&table_name))
                    {
                        seeded.push(SeededFile {
                            name: table_name,
                            origin: prev_table,
                            len,
                            mtime,
                        });
                        seeded_table = true;
                        let rev_name = format!("{dict_id}.reverse.bin");
                        let prev_rev = prev_build.join(&rev_name);
                        if read_rime_binary_header(&prev_rev).is_some_and(|h| {
                            h.kind == RimeBinaryKind::Reverse
                                && binary_header_compatible(&h, &librime_version)
                        }) {
                            if let Ok((len, mtime)) = clone_or_copy_isolated(
                                &prev_rev,
                                &staged_dirs.staging_dir.join(&rev_name),
                            ) {
                                seeded.push(SeededFile {
                                    name: rev_name,
                                    origin: prev_rev,
                                    len,
                                    mtime,
                                });
                            }
                        }
                    }
                }
            }
        }

        // Fall back to bounded content-addressed artifact cache (e.g. reinstall / dict revert / cross-package shared dict).
        if !seeded_table && _cache_lock.is_some() {
            let entry_dir = cache_root.join(hex_sha256(&closure_sha));
            let cached_table = entry_dir.join("table.bin");
            if read_rime_binary_header(&cached_table)
                .is_some_and(|h| h.kind == RimeBinaryKind::Table && binary_header_compatible(&h, &librime_version))
            {
                let table_name = format!("{dict_id}.table.bin");
                if let Ok((len, mtime)) =
                    clone_or_copy_isolated(&cached_table, &staged_dirs.staging_dir.join(&table_name))
                {
                    seeded.push(SeededFile {
                        name: table_name,
                        origin: cached_table,
                        len,
                        mtime,
                    });
                    seeded_table = true;
                    let cached_rev = entry_dir.join("reverse.bin");
                    let rev_name = format!("{dict_id}.reverse.bin");
                    if read_rime_binary_header(&cached_rev).is_some_and(|h| {
                        h.kind == RimeBinaryKind::Reverse
                            && binary_header_compatible(&h, &librime_version)
                    }) {
                        if let Ok((len, mtime)) = clone_or_copy_isolated(
                            &cached_rev,
                            &staged_dirs.staging_dir.join(&rev_name),
                        ) {
                            seeded.push(SeededFile {
                                name: rev_name,
                                origin: cached_rev,
                                len,
                                mtime,
                            });
                        }
                    }
                    // Refresh LRU timestamp.
                    let meta_path = entry_dir.join("meta.json");
                    if let Ok(bytes) = fs::read(&meta_path) {
                        if let Ok(mut meta) = serde_json::from_slice::<CacheEntryMeta>(&bytes) {
                            meta.last_used_secs = now_secs();
                            if let Ok(updated) = serde_json::to_vec(&meta) {
                                let _ = crate::write_file_atomic(&meta_path, &updated);
                            }
                        }
                    }
                }
            }
        }

        if seeded_table {
            matched_dicts.insert(dict_id.clone());
        }
    }

    // 2. Seed `default.yaml` ONLY if default config source closure SHA-256 matches.
    if let (Some(prev_build), Some(ref idx)) = (previous_build, &prev_index) {
        if let Some(expected_default) = idx.default_config_sha256 {
            let current_default =
                compute_default_config_sha256(user_dir, shared_dir, &librime_version, hash_file);
            if current_default == Some(expected_default) {
                let prev_default = prev_build.join("default.yaml");
                if prev_default.is_file() {
                    if let Ok((len, mtime)) = clone_or_copy_isolated(
                        &prev_default,
                        &staged_dirs.staging_dir.join("default.yaml"),
                    ) {
                        seeded.push(SeededFile {
                            name: "default.yaml".into(),
                            origin: prev_default,
                            len,
                            mtime,
                        });
                    }
                }
            }
        }

        // 3. Seed `<schema>.schema.yaml` (+ `<prism>.prism.bin` when its primary dict also matched)
        //    ONLY when the schema's full config closure SHA-256 matches the trusted schema receipt.
        let prev_schema_receipt =
            crate::schema_inputs::read_receipt_from_build(prev_build);
        if !prev_schema_receipt.is_empty() {
            for id in &schemas {
                if !crate::schema_inputs::schema_config_matches_receipt(
                    user_dir,
                    prev_build,
                    id,
                    staged_dirs.package_shared(),
                    &prev_schema_receipt,
                ) {
                    continue;
                }
                let schema_name = format!("{id}.schema.yaml");
                let prev_schema = prev_build.join(&schema_name);
                if let Ok((len, mtime)) = clone_or_copy_isolated(
                    &prev_schema,
                    &staged_dirs.staging_dir.join(&schema_name),
                ) {
                    seeded.push(SeededFile {
                        name: schema_name,
                        origin: prev_schema,
                        len,
                        mtime,
                    });
                }
                // Seed `<id>.prism.bin` (and `<primary_dict>.prism.bin` if different) when primary dict is unchanged.
                let primary_dict = schema_primary_dict.get(id);
                let dict_ok = primary_dict.is_none_or(|d| matched_dicts.contains(d));
                if dict_ok {
                    for prism_id in std::iter::once(id.as_str())
                        .chain(primary_dict.map(String::as_str).filter(|d| *d != id.as_str()))
                    {
                        let prism_name = format!("{prism_id}.prism.bin");
                        let prev_prism = prev_build.join(&prism_name);
                        if read_rime_binary_header(&prev_prism).is_some_and(|h| {
                            h.kind == RimeBinaryKind::Prism
                                && binary_header_compatible(&h, &librime_version)
                        }) {
                            let dst = staged_dirs.staging_dir.join(&prism_name);
                            if !dst.exists() {
                                if let Ok((len, mtime)) = clone_or_copy_isolated(&prev_prism, &dst) {
                                    seeded.push(SeededFile {
                                        name: prism_name,
                                        origin: prev_prism,
                                        len,
                                        mtime,
                                    });
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    seeded
}

/// Seed ALL verified compiled outputs from `previous_build` into `stage_build` for
/// the validate-only fast path (when `compile_inputs` is unchanged, e.g. Lua-only edits).
pub(crate) fn seed_all_for_validate_only(
    previous_build: &Path,
    stage_build: &Path,
) -> Result<Vec<SeededFile>, String> {
    fs::create_dir_all(stage_build).map_err(|e| format!("create stage build: {e}"))?;
    let mut seeded = Vec::new();
    let entries = fs::read_dir(previous_build)
        .map_err(|e| format!("read previous build: {e}"))?;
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
        let (len, mtime) = clone_or_copy_isolated(&src, &stage_build.join(name_str))
            .map_err(|e| format!("seed {name_str}: {e}"))?;
        seeded.push(SeededFile {
            name: name_str.to_owned(),
            origin: src,
            len,
            mtime,
        });
    }
    Ok(seeded)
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
            if !read_rime_binary_header(&table_path)
                .is_some_and(|h| h.kind == RimeBinaryKind::Table && binary_header_compatible(&h, &librime_version))
            {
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

/// Store compiled `.table.bin` and `.reverse.bin` from the promoted `final_build` into the
/// bounded LRU content-addressed artifact cache (using hardlinks to avoid extra disk space).
pub(crate) fn store_in_artifact_cache(
    control_root: &Path,
    final_build: &Path,
    index: &ArtifactIndex,
) {
    if index.dicts.is_empty() {
        return;
    }
    let cache_root = artifact_cache_root(control_root);
    let Some(_lock) = lock_artifact_cache(&cache_root) else {
        return;
    };
    let now = now_secs();
    for (dict_id, sha) in &index.dicts {
        let table_src = final_build.join(format!("{dict_id}.table.bin"));
        let Ok(table_meta) = fs::symlink_metadata(&table_src) else {
            continue;
        };
        if !table_meta.is_file() {
            continue;
        }
        let rev_src = final_build.join(format!("{dict_id}.reverse.bin"));
        let rev_meta = fs::symlink_metadata(&rev_src).ok().filter(|m| m.is_file());
        let entry_bytes = table_meta.len() + rev_meta.as_ref().map_or(0, fs::Metadata::len);
        if entry_bytes > MAX_ARTIFACT_CACHE_BYTES / 2 {
            // Never let a single giant dictionary wipe out the cache budget.
            continue;
        }

        let entry_dir = cache_root.join(hex_sha256(sha));
        let meta_path = entry_dir.join("meta.json");
        if entry_dir.join("table.bin").is_file() && meta_path.is_file() {
            if let Ok(bytes) = fs::read(&meta_path) {
                if let Ok(mut meta) = serde_json::from_slice::<CacheEntryMeta>(&bytes) {
                    meta.last_used_secs = now;
                    if let Ok(updated) = serde_json::to_vec(&meta) {
                        let _ = crate::write_file_atomic(&meta_path, &updated);
                    }
                }
            }
            continue;
        }

        let tmp_dir = cache_root.join(format!(".tmp-{}-{now}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        if fs::create_dir_all(&tmp_dir).is_err() {
            continue;
        }
        let link_or_copy = |src: &Path, dst: &Path| -> io::Result<()> {
            fs::hard_link(src, dst).or_else(|_| clone_or_copy_isolated(src, dst).map(|_| ()))
        };
        let ok = link_or_copy(&table_src, &tmp_dir.join("table.bin")).is_ok()
            && rev_meta
                .is_none_or(|_| link_or_copy(&rev_src, &tmp_dir.join("reverse.bin")).is_ok());
        if ok {
            let meta = CacheEntryMeta {
                dict_id: dict_id.clone(),
                librime_version: index.librime_version.clone(),
                last_used_secs: now,
                bytes: entry_bytes,
            };
            if let Ok(meta_bytes) = serde_json::to_vec(&meta) {
                if crate::write_file_atomic(&tmp_dir.join("meta.json"), &meta_bytes).is_ok() {
                    let _ = fs::remove_dir_all(&entry_dir);
                    if fs::rename(&tmp_dir, &entry_dir).is_ok() {
                        continue;
                    }
                }
            }
        }
        let _ = fs::remove_dir_all(&tmp_dir);
    }

    evict_artifact_cache_lru(&cache_root);
}

fn evict_artifact_cache_lru(cache_root: &Path) {
    let Ok(entries) = fs::read_dir(cache_root) else {
        return;
    };
    let mut items: Vec<(i64, u64, PathBuf)> = Vec::new();
    let mut total_bytes = 0u64;
    for entry in entries.flatten() {
        let path = entry.path();
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        if name.starts_with('.') {
            continue;
        }
        if !entry.file_type().is_ok_and(|ft| ft.is_dir()) {
            continue;
        }
        let meta = fs::read(path.join("meta.json"))
            .ok()
            .and_then(|b| serde_json::from_slice::<CacheEntryMeta>(&b).ok());
        let (last_used, bytes) = match meta {
            Some(m) => (m.last_used_secs, m.bytes),
            None => (0, 0),
        };
        total_bytes = total_bytes.saturating_add(bytes);
        items.push((last_used, bytes, path));
    }
    if items.len() <= MAX_ARTIFACT_CACHE_ENTRIES && total_bytes <= MAX_ARTIFACT_CACHE_BYTES {
        return;
    }
    items.sort_by_key(|(last_used, _, _)| *last_used);
    let mut remaining = items.len();
    for (_, bytes, path) in items {
        if remaining <= MAX_ARTIFACT_CACHE_ENTRIES && total_bytes <= MAX_ARTIFACT_CACHE_BYTES {
            break;
        }
        if fs::remove_dir_all(&path).is_ok() {
            remaining -= 1;
            total_bytes = total_bytes.saturating_sub(bytes);
        }
    }
}

/// Return files inside `runtime/.artifact-cache/` that are exclusively hardlinked to
/// `build_files` (no other package holds a link to the same inode), so `cache_sizes`
/// reports reclaimable bytes accurately and `release_rime_build_cache` frees disk space.
pub(crate) fn exclusive_artifact_cache_files(
    control_root: &Path,
    build_files: &[PathBuf],
) -> Vec<PathBuf> {
    #[cfg(not(unix))]
    {
        let _ = (control_root, build_files);
        Vec::new()
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let cache_root = artifact_cache_root(control_root);
        let Ok(entries) = fs::read_dir(&cache_root) else {
            return Vec::new();
        };
        let mut build_inodes: std::collections::HashMap<(u64, u64), u64> =
            std::collections::HashMap::new();
        for file in build_files {
            if let Ok(meta) = fs::symlink_metadata(file) {
                if meta.is_file() {
                    *build_inodes.entry((meta.dev(), meta.ino())).or_insert(0) += 1;
                }
            }
        }
        if build_inodes.is_empty() {
            return Vec::new();
        }
        let mut exclusive = Vec::new();
        for entry in entries.flatten() {
            let name = entry.file_name();
            if name.to_str().is_none_or(|s| s.starts_with('.')) {
                continue;
            }
            if !entry.file_type().is_ok_and(|ft| ft.is_dir()) {
                continue;
            }
            let dir = entry.path();
            let table = dir.join("table.bin");
            let Ok(table_meta) = fs::symlink_metadata(&table) else {
                continue;
            };
            if !table_meta.is_file() {
                continue;
            }
            let table_links = build_inodes
                .get(&(table_meta.dev(), table_meta.ino()))
                .copied()
                .unwrap_or(0);
            if table_links == 0 || table_links + 1 != table_meta.nlink() {
                continue;
            }
            let rev = dir.join("reverse.bin");
            let rev_meta = fs::symlink_metadata(&rev).ok().filter(|m| m.is_file());
            if let Some(rm) = &rev_meta {
                let rev_links = build_inodes
                    .get(&(rm.dev(), rm.ino()))
                    .copied()
                    .unwrap_or(0);
                if rev_links == 0 || rev_links + 1 != rm.nlink() {
                    continue;
                }
            }
            exclusive.push(table);
            if rev_meta.is_some() {
                exclusive.push(rev);
            }
            let meta_path = dir.join("meta.json");
            if fs::symlink_metadata(&meta_path).is_ok_and(|m| m.is_file()) {
                exclusive.push(meta_path);
            }
        }
        exclusive
    }
}

/// Remove empty or incomplete entry directories under `runtime/.artifact-cache/`
/// after `release_rime_build_cache` deletes their files.
pub(crate) fn prune_empty_artifact_cache_entries(control_root: &Path) {
    let cache_root = artifact_cache_root(control_root);
    let Some(_lock) = lock_artifact_cache(&cache_root) else {
        return;
    };
    let Ok(entries) = fs::read_dir(&cache_root) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if name.to_str().is_none_or(|s| s.starts_with('.')) {
            continue;
        }
        if !entry.file_type().is_ok_and(|ft| ft.is_dir()) {
            continue;
        }
        let dir = entry.path();
        if !dir.join("table.bin").exists() {
            let _ = fs::remove_dir_all(&dir);
        }
    }
}

/// Optional `prebuilt/manifest.json` shipped by a CDN/local package alongside
/// `prebuilt/*.table.bin` and `prebuilt/*.reverse.bin`.
#[derive(Deserialize, Serialize)]
pub struct PrebuiltManifest {
    pub version: u32,
    /// Map of filename (e.g. `"wanxiang.table.bin"`) -> lowercase hex SHA-256.
    pub sha256: BTreeMap<String, String>,
}

/// Seed prebuilt `.table.bin` / `.reverse.bin` shipped inside a package's `prebuilt/`
/// (or `prebuilt_data_dir`) after validating optional `manifest.json` SHA-256, binary
/// header magic/format version, and exact CRC-32 `dict_file_checksum` against the
/// package's `.dict.yaml` source closure. Returns seeded entries for post-compile
/// deduplication.
pub(crate) fn seed_verified_prebuilt_binaries(
    staged_dirs: &RuntimeDirs,
    prebuilt_dir: &Path,
) -> Vec<SeededFile> {
    let mut seeded = Vec::new();
    if !prebuilt_dir.is_dir() {
        return seeded;
    }
    let Some(librime_version) = crate::librime_runtime_version() else {
        return seeded;
    };
    let manifest: Option<PrebuiltManifest> = fs::read(prebuilt_dir.join("manifest.json"))
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .filter(|m: &PrebuiltManifest| m.version == 1);
    let user_dir = &staged_dirs.user_data_dir;
    let shared_dir = &staged_dirs.shared_data_dir;
    let mut crc_cache: BTreeMap<String, Option<u32>> = BTreeMap::new();

    let Ok(entries) = fs::read_dir(prebuilt_dir) else {
        return seeded;
    };
    for entry in entries.flatten() {
        let src = entry.path();
        if !entry.file_type().is_ok_and(|ft| ft.is_file()) {
            continue;
        }
        let fname = entry.file_name();
        let Some(name) = fname.to_str() else {
            continue;
        };
        let Some(dict_id) = name
            .strip_suffix(".table.bin")
            .or_else(|| name.strip_suffix(".reverse.bin"))
        else {
            continue;
        };
        if !crate::valid_rime_build_id(dict_id) {
            continue;
        }
        let dst = staged_dirs.staging_dir.join(name);
        if dst.exists() {
            continue;
        }
        if let Some(ref manifest) = manifest {
            let Some(expected_sha) = manifest.sha256.get(name) else {
                continue;
            };
            let Ok(mut file) = fs::File::open(&src) else {
                continue;
            };
            let mut hasher = Sha256::new();
            if io::copy(&mut file, &mut hasher).is_err() {
                continue;
            }
            let actual_sha = hex_sha256(&hasher.finalize().into());
            if actual_sha != *expected_sha {
                continue;
            }
        }
        let Some(header) = read_rime_binary_header(&src) else {
            continue;
        };
        let expected_kind = if name.ends_with(".table.bin") {
            RimeBinaryKind::Table
        } else {
            RimeBinaryKind::Reverse
        };
        if header.kind != expected_kind || !binary_header_compatible(&header, &librime_version) {
            continue;
        }
        let expected_crc = *crc_cache.entry(dict_id.to_owned()).or_insert_with(|| {
            let closure = dict_source_closure(user_dir, shared_dir, dict_id)?;
            compute_dict_closure_crc32(&closure).ok()
        });
        if expected_crc != Some(header.dict_file_checksum) {
            continue;
        }
        if let Ok((len, mtime)) = clone_or_copy_isolated(&src, &dst) {
            seeded.push(SeededFile {
                name: name.to_owned(),
                origin: src,
                len,
                mtime,
            });
        }
    }
    seeded
}
