//! Packing, unpacking, and strict archive/image validation for cloud themes and keyboards.

use super::CloudItemKind;
use crate::{CoreError, market};
use keytao_theme::{
    THEME_SOURCE_VERSION, is_builtin_theme_background, is_theme_background_id, keyboard_store,
    mobile_layout::KEYBOARD_SOURCE_VERSION,
    share::{canonical_json, export_theme_source_json, validate_nfc_unique_keys},
    source::{MAX_THEME_SOURCE_BYTES, parse_theme_source_json, validate_theme_id},
    theme_store,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::{Cursor, Read, Write},
    path::{Component, Path, PathBuf},
    time::UNIX_EPOCH,
};
use zip::{CompressionMethod, DateTime, ZipArchive, ZipWriter, write::SimpleFileOptions};

/// Contract 4 payload limits.
pub const MAX_THEME_CLOUD_BYTES: usize = 12 * 1024 * 1024;
pub const MAX_KEYBOARD_CLOUD_BYTES: usize = 1024 * 1024;
pub(crate) const LOCAL_CACHE_VERSION: u32 = 1;
const MAX_THEME_ZIP_ENTRIES: usize = 8;
// Bounded by both the App's background import limit (24 MiB) and the cloud theme cap (12 MiB).
const MAX_THEME_IMAGE_BYTES: usize = MAX_THEME_CLOUD_BYTES;
const MAX_IMAGE_EDGE: u32 = 4096;
const MAX_JSON_DEPTH: usize = 12;
// 3.0.4 keyboards with `inheritsDefaultLayers: false` inline all symbol layers (~308 rows, ~2,752 keys).
const MAX_KEYBOARD_ROWS: usize = 1000;
const MAX_KEYBOARD_KEYS: usize = 10_000;

/// Metadata-only view of a local item (never holds image/ZIP bytes in memory).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct LocalItemMeta {
    pub(crate) key: String,
    pub(crate) name: String,
    pub(crate) size: u64,
    pub(crate) sha256: String,
    pub(crate) has_image: bool,
    pub(crate) modified_epoch_ms: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct FileStamp {
    pub(crate) path: String,
    pub(crate) exists: bool,
    pub(crate) size: u64,
    pub(crate) mtime_secs: i64,
    pub(crate) mtime_nanos: u32,
    #[serde(default)]
    pub(crate) ino: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct CachedLocalItem {
    pub(crate) meta: LocalItemMeta,
    pub(crate) files: Vec<FileStamp>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct LocalScanCache {
    #[serde(default)]
    pub(crate) version: u32,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub(crate) themes: BTreeMap<String, CachedLocalItem>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) keyboard_files: Vec<FileStamp>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub(crate) keyboards: BTreeMap<String, LocalItemMeta>,
}

#[derive(Clone, Debug)]
pub(crate) struct PackedLocalItem {
    pub(crate) key: String,
    pub(crate) name: String,
    pub(crate) bytes: Vec<u8>,
    pub(crate) sha256: String,
    pub(crate) has_image: bool,
    pub(crate) modified_epoch_ms: u64,
}

impl PackedLocalItem {
    pub(crate) fn meta(&self) -> LocalItemMeta {
        LocalItemMeta {
            key: self.key.clone(),
            name: self.name.clone(),
            size: self.bytes.len() as u64,
            sha256: self.sha256.clone(),
            has_image: self.has_image,
            modified_epoch_ms: self.modified_epoch_ms,
        }
    }

    pub(crate) fn into_meta(self) -> LocalItemMeta {
        LocalItemMeta {
            key: self.key,
            name: self.name,
            size: self.bytes.len() as u64,
            sha256: self.sha256,
            has_image: self.has_image,
            modified_epoch_ms: self.modified_epoch_ms,
        }
    }
}

#[derive(Clone, Debug)]
pub(crate) struct UnpackedTheme {
    pub(crate) source_json: String,
    pub(crate) images: Vec<(String, String, Vec<u8>)>,
}

#[derive(Clone, Debug)]
pub(crate) enum ValidatedCloudPayload {
    Theme(UnpackedTheme),
    Keyboard(String),
}

pub(crate) fn validate_item_key(kind: CloudItemKind, key: &str) -> Result<(), CoreError> {
    match kind {
        CloudItemKind::Theme => {
            if theme_store::is_built_in_theme_id(key) {
                return Err(CoreError::Other("内置主题不参与云端条目同步".into()));
            }
            validate_theme_id(key).map_err(CoreError::Other)
        }
        CloudItemKind::Keyboard => {
            if keyboard_store::is_built_in_keyboard_id(key) {
                return Err(CoreError::Other("内置键盘不参与云端条目同步".into()));
            }
            if keyboard_store::validate_keyboard_id(key).map_err(CoreError::Other)? != key {
                return Err(CoreError::Other("键盘标识不能包含首尾空白".into()));
            }
            Ok(())
        }
    }
}

pub(crate) fn validate_image_bytes(ext: &str, bytes: &[u8]) -> bool {
    if bytes.len() < 24 || bytes.len() > MAX_THEME_IMAGE_BYTES {
        return false;
    }
    match ext {
        "png" => validate_png(bytes),
        "jpg" => validate_jpeg(bytes),
        _ => false,
    }
}

fn validate_png(bytes: &[u8]) -> bool {
    if bytes.get(..8) != Some(b"\x89PNG\r\n\x1a\n".as_slice()) {
        return false;
    }
    let (mut pos, mut saw_ihdr, mut saw_idat, mut saw_iend) = (8usize, false, false, false);
    while pos + 12 <= bytes.len() {
        let len = u32::from_be_bytes(bytes[pos..pos + 4].try_into().unwrap()) as usize;
        let Some(data_end) = pos.checked_add(8).and_then(|v| v.checked_add(len)) else {
            return false;
        };
        let Some(chunk_end) = data_end.checked_add(4) else {
            return false;
        };
        if chunk_end > bytes.len() {
            return false;
        }
        let crc = u32::from_be_bytes(bytes[data_end..chunk_end].try_into().unwrap());
        if crc32fast::hash(&bytes[pos + 4..data_end]) != crc {
            return false;
        }
        let (ctype, data) = (&bytes[pos + 4..pos + 8], &bytes[pos + 8..data_end]);
        if !saw_ihdr {
            if ctype != b"IHDR" || len != 13 {
                return false;
            }
            let width = u32::from_be_bytes(data[0..4].try_into().unwrap());
            let height = u32::from_be_bytes(data[4..8].try_into().unwrap());
            let (depth, color, comp, filt, inter) =
                (data[8], data[9], data[10], data[11], data[12]);
            let depth_ok = match color {
                0 => matches!(depth, 1 | 2 | 4 | 8 | 16),
                2 | 4 | 6 => matches!(depth, 8 | 16),
                3 => matches!(depth, 1 | 2 | 4 | 8),
                _ => false,
            };
            if !(1..=MAX_IMAGE_EDGE).contains(&width)
                || !(1..=MAX_IMAGE_EDGE).contains(&height)
                || !depth_ok
                || comp != 0
                || filt != 0
                || inter > 1
            {
                return false;
            }
            saw_ihdr = true;
        } else if ctype == b"IHDR" {
            return false;
        } else if ctype == b"IDAT" {
            saw_idat |= len > 0;
        } else if ctype == b"IEND" {
            saw_iend = len == 0 && chunk_end == bytes.len();
            break;
        }
        pos = chunk_end;
    }
    saw_ihdr && saw_idat && saw_iend
}

fn validate_jpeg(bytes: &[u8]) -> bool {
    if bytes.get(..2) != Some(&[0xFF, 0xD8]) {
        return false;
    }
    let (mut pos, mut saw_sof, mut saw_sos) = (2usize, false, false);
    while pos < bytes.len() {
        if bytes[pos] != 0xFF {
            return false;
        }
        while pos < bytes.len() && bytes[pos] == 0xFF {
            pos += 1;
        }
        if pos >= bytes.len() {
            return false;
        }
        let marker = bytes[pos];
        pos += 1;
        if marker == 0x00 || marker == 0xD8 {
            return false;
        }
        if marker == 0xD9 {
            return saw_sof && saw_sos;
        }
        if matches!(marker, 0xD0..=0xD7 | 0x01) {
            continue;
        }
        if pos + 2 > bytes.len() {
            return false;
        }
        let seg_len = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]) as usize;
        if seg_len < 2 || pos + seg_len > bytes.len() {
            return false;
        }
        if matches!(marker, 0xC0..=0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF) {
            if seg_len < 8 {
                return false;
            }
            let (prec, comps) = (bytes[pos + 2], bytes[pos + 7]);
            let height = u32::from(u16::from_be_bytes([bytes[pos + 3], bytes[pos + 4]]));
            let width = u32::from(u16::from_be_bytes([bytes[pos + 5], bytes[pos + 6]]));
            if !matches!(prec, 8 | 12)
                || !matches!(comps, 1 | 3 | 4)
                || seg_len != 8 + 3 * usize::from(comps)
                || !(1..=MAX_IMAGE_EDGE).contains(&width)
                || !(1..=MAX_IMAGE_EDGE).contains(&height)
            {
                return false;
            }
            saw_sof = true;
        }
        pos += seg_len;
        if marker == 0xDA {
            if !saw_sof {
                return false;
            }
            let scan_start = pos;
            while pos < bytes.len() {
                if bytes[pos] != 0xFF {
                    pos += 1;
                    continue;
                }
                let ff_start = pos;
                while pos < bytes.len() && bytes[pos] == 0xFF {
                    pos += 1;
                }
                if pos >= bytes.len() {
                    return false;
                }
                if bytes[pos] == 0x00 || matches!(bytes[pos], 0xD0..=0xD7) {
                    pos += 1;
                } else {
                    pos = ff_start;
                    break;
                }
            }
            if pos <= scan_start {
                return false;
            }
            saw_sos = true;
        }
    }
    false
}

pub(crate) fn custom_image_hash_matches(img_id: &str, bytes: &[u8]) -> bool {
    img_id
        .strip_prefix("custom-")
        .is_none_or(|hex| format!("{:x}", Sha256::digest(bytes)).eq_ignore_ascii_case(hex))
}

pub(crate) fn check_no_symlinks_to(base: &Path, path: &Path) -> Result<(), CoreError> {
    for ancestor in path.ancestors().take_while(|a| *a != base) {
        match fs::symlink_metadata(ancestor) {
            Ok(meta) if meta.file_type().is_symlink() => {
                return Err(CoreError::Other("主题目录包含符号链接，已拒绝访问".into()));
            }
            Ok(_) => (),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => (),
            Err(err) => return Err(CoreError::Io(err)),
        }
    }
    Ok(())
}

pub(crate) fn read_local_background_image(
    theme_path: &Path,
    img_id: &str,
) -> Result<Option<(String, Vec<u8>)>, CoreError> {
    if !is_theme_background_id(img_id) || is_builtin_theme_background(img_id) {
        return Ok(None);
    }
    let parent = theme_path.parent().unwrap_or_else(|| Path::new("."));
    let bg_dir = theme_path.with_file_name("theme-backgrounds");
    check_no_symlinks_to(parent, &bg_dir)?;
    if !fs::symlink_metadata(&bg_dir).is_ok_and(|m| m.is_dir()) {
        return Ok(None);
    }
    for ext in ["jpg", "png"] {
        let candidate = bg_dir.join(format!("{img_id}.{ext}"));
        let Ok(meta) = fs::symlink_metadata(&candidate) else {
            continue;
        };
        if !meta.is_file() || meta.len() > MAX_THEME_IMAGE_BYTES as u64 {
            continue;
        }
        let mut bytes = Vec::with_capacity(meta.len() as usize);
        fs::File::open(&candidate)?
            .take(MAX_THEME_IMAGE_BYTES as u64 + 1)
            .read_to_end(&mut bytes)?;
        if validate_image_bytes(ext, &bytes) && custom_image_hash_matches(img_id, &bytes) {
            return Ok(Some((ext.to_owned(), bytes)));
        }
    }
    Ok(None)
}

fn pack_theme_item(
    theme_path: &Path,
    entry: theme_store::OwnThemeEntry,
) -> Result<PackedLocalItem, CoreError> {
    let mut sorted_ids = entry.background_images;
    sorted_ids.sort();
    sorted_ids.dedup();
    let mut images = Vec::new();
    for img_id in &sorted_ids {
        if let Some((ext, img_bytes)) = read_local_background_image(theme_path, img_id)? {
            images.push((format!("images/{img_id}.{ext}"), img_bytes));
        }
    }
    let (bytes, has_image) = if images.is_empty() {
        let bytes = entry.export_json.into_bytes();
        if bytes.len() > MAX_THEME_SOURCE_BYTES {
            return Err(CoreError::Other("主题文件超过 64 KiB 上限".into()));
        }
        (bytes, false)
    } else {
        let mut cursor = Cursor::new(Vec::new());
        {
            let mut zip = ZipWriter::new(&mut cursor);
            let base_opts = SimpleFileOptions::default()
                .last_modified_time(DateTime::default())
                .unix_permissions(0o644);
            zip.start_file(
                "theme.json",
                base_opts.compression_method(CompressionMethod::Deflated),
            )
            .map_err(|e| CoreError::Other(format!("打包主题失败: {e}")))?;
            zip.write_all(entry.export_json.as_bytes())?;
            images.sort_by(|a, b| a.0.cmp(&b.0));
            for (path, data) in &images {
                zip.start_file(
                    path,
                    base_opts.compression_method(CompressionMethod::Stored),
                )
                .map_err(|e| CoreError::Other(format!("打包主题图片失败: {e}")))?;
                zip.write_all(data)?;
            }
            zip.finish()
                .map_err(|e| CoreError::Other(format!("完成主题打包失败: {e}")))?;
        }
        let zip_bytes = cursor.into_inner();
        if zip_bytes.len() > MAX_THEME_CLOUD_BYTES {
            return Err(CoreError::Other("主题包不能超过 12 MiB".into()));
        }
        (zip_bytes, true)
    };
    let sha256 = format!("{:x}", Sha256::digest(&bytes));
    Ok(PackedLocalItem {
        key: entry.id,
        name: entry.name,
        bytes,
        sha256,
        has_image,
        modified_epoch_ms: entry.modified_epoch_ms,
    })
}

fn pack_keyboard_item(
    entry: keyboard_store::OwnKeyboardEntry,
) -> Result<PackedLocalItem, CoreError> {
    let bytes = entry.export_json.into_bytes();
    if bytes.len() > MAX_KEYBOARD_CLOUD_BYTES
        || bytes.len() > keyboard_store::MAX_KEYBOARD_SOURCE_BYTES
    {
        return Err(CoreError::Other("键盘配置超出体积上限".into()));
    }
    let sha256 = format!("{:x}", Sha256::digest(&bytes));
    Ok(PackedLocalItem {
        key: entry.id,
        name: entry.name,
        bytes,
        sha256,
        has_image: false,
        modified_epoch_ms: entry.modified_epoch_ms,
    })
}

fn stat_file_stamp(base: &Path, rel: &str) -> Option<FileStamp> {
    let path = base.join(rel);
    match fs::symlink_metadata(&path) {
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Some(FileStamp {
            path: rel.to_owned(),
            exists: false,
            size: 0,
            mtime_secs: 0,
            mtime_nanos: 0,
            ino: 0,
        }),
        Ok(meta) if meta.is_file() => {
            let dur = meta.modified().ok()?.duration_since(UNIX_EPOCH).ok()?;
            let mtime_secs = i64::try_from(dur.as_secs()).ok()?;
            let mtime_nanos = dur.subsec_nanos();
            if mtime_secs == 0 && mtime_nanos == 0 {
                return None;
            }
            #[cfg(unix)]
            let ino = std::os::unix::fs::MetadataExt::ino(&meta);
            #[cfg(not(unix))]
            let ino = 0;
            Some(FileStamp {
                path: rel.to_owned(),
                exists: true,
                size: meta.len(),
                mtime_secs,
                mtime_nanos,
                ino,
            })
        }
        _ => None,
    }
}

fn stamps_match(base: &Path, stamps: &[FileStamp]) -> bool {
    !stamps.is_empty()
        && stamps
            .iter()
            .all(|expected| stat_file_stamp(base, &expected.path).as_ref() == Some(expected))
}

fn theme_base_stamps(base: &Path, id: &str) -> Option<Vec<FileStamp>> {
    Some(vec![
        stat_file_stamp(base, &format!("themes/{id}.yaml"))?,
        stat_file_stamp(base, "themes/.theme-adjustments.json")?,
    ])
}

fn theme_image_stamps(base: &Path, bg_images: &[String]) -> Option<Vec<FileStamp>> {
    let mut sorted_ids = bg_images.to_vec();
    sorted_ids.sort();
    sorted_ids.dedup();
    let mut stamps = Vec::with_capacity(sorted_ids.len() * 2);
    for img_id in &sorted_ids {
        if is_theme_background_id(img_id) && !is_builtin_theme_background(img_id) {
            stamps.push(stat_file_stamp(
                base,
                &format!("theme-backgrounds/{img_id}.jpg"),
            )?);
            stamps.push(stat_file_stamp(
                base,
                &format!("theme-backgrounds/{img_id}.png"),
            )?);
        }
    }
    Some(stamps)
}

fn keyboard_dir_stamps(keyboard_path: &Path) -> Option<Vec<FileStamp>> {
    let base = keyboard_path.parent().unwrap_or_else(|| Path::new("."));
    let kb_dir = keyboard_path.with_file_name("keyboards");
    if check_no_symlinks_to(base, &kb_dir).is_err() {
        return None;
    }
    let entries = match fs::read_dir(&kb_dir) {
        Ok(e) => e,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Some(Vec::new()),
        Err(_) => return None,
    };
    let mut names = Vec::new();
    for entry in entries {
        let entry = entry.ok()?;
        let fname = entry.file_name().into_string().ok()?;
        if fname.starts_with('.') {
            continue;
        }
        let lower = fname.to_ascii_lowercase();
        if lower.ends_with(".yaml") || lower.ends_with(".yml") || lower.ends_with(".json") {
            names.push(fname);
        }
    }
    names.sort();
    let mut stamps = Vec::with_capacity(names.len());
    for fname in names {
        stamps.push(stat_file_stamp(base, &format!("keyboards/{fname}"))?);
    }
    Some(stamps)
}

/// Scan local item metadata using a persistent stat cache so warm starts reuse
/// stored hashes without reading or hashing photos, and pack at most one item in
/// memory at a time when re-reading.
pub(crate) fn scan_local_items_meta_cached(
    kind: CloudItemKind,
    theme_path: &Path,
    keyboard_path: &Path,
    cache: &mut LocalScanCache,
) -> Result<(BTreeMap<String, LocalItemMeta>, bool), CoreError> {
    scan_local_items_meta_cached_inner(kind, theme_path, keyboard_path, cache, |_| {}, |_| {})
}

#[cfg(test)]
pub(crate) fn scan_local_items_meta_cached_with_hooks(
    kind: CloudItemKind,
    theme_path: &Path,
    keyboard_path: &Path,
    cache: &mut LocalScanCache,
    on_after_theme_read: impl FnMut(&str),
    on_before_theme_pack: impl FnMut(&str),
) -> Result<(BTreeMap<String, LocalItemMeta>, bool), CoreError> {
    scan_local_items_meta_cached_inner(
        kind,
        theme_path,
        keyboard_path,
        cache,
        on_after_theme_read,
        on_before_theme_pack,
    )
}

fn scan_local_items_meta_cached_inner(
    kind: CloudItemKind,
    theme_path: &Path,
    keyboard_path: &Path,
    cache: &mut LocalScanCache,
    mut on_after_theme_read: impl FnMut(&str),
    mut on_before_theme_pack: impl FnMut(&str),
) -> Result<(BTreeMap<String, LocalItemMeta>, bool), CoreError> {
    let mut dirty = false;
    if cache.version != LOCAL_CACHE_VERSION {
        *cache = LocalScanCache {
            version: LOCAL_CACHE_VERSION,
            ..Default::default()
        };
        dirty = true;
    }
    match kind {
        CloudItemKind::Theme => {
            let ids = theme_store::list_own_theme_ids(theme_path).map_err(CoreError::Other)?;
            let base = theme_path.parent().unwrap_or_else(|| Path::new("."));
            let dirs_clean = check_no_symlinks_to(base, &theme_path.with_file_name("themes"))
                .is_ok()
                && check_no_symlinks_to(base, &theme_path.with_file_name("theme-backgrounds"))
                    .is_ok();
            let id_set: BTreeSet<&str> = ids.iter().map(String::as_str).collect();
            let before_len = cache.themes.len();
            cache.themes.retain(|k, _| id_set.contains(k.as_str()));
            if cache.themes.len() != before_len {
                dirty = true;
            }
            let mut map = BTreeMap::new();
            for id in ids {
                if dirs_clean
                    && let Some(cached) = cache.themes.get(&id)
                    && stamps_match(base, &cached.files)
                {
                    map.insert(id, cached.meta.clone());
                    continue;
                }
                let base_stamps = dirs_clean.then(|| theme_base_stamps(base, &id)).flatten();
                let Some(entry) = theme_store::read_own_theme_for_cloud(theme_path, &id)
                    .map_err(CoreError::Other)?
                else {
                    if cache.themes.remove(&id).is_some() {
                        dirty = true;
                    }
                    continue;
                };
                on_after_theme_read(&id);
                let stamps = base_stamps.and_then(|mut files| {
                    files.extend(theme_image_stamps(base, &entry.background_images)?);
                    Some(files)
                });
                on_before_theme_pack(&id);
                match pack_theme_item(theme_path, entry) {
                    Ok(packed) => {
                        let meta = packed.into_meta();
                        let still_same = stamps
                            .as_deref()
                            .is_some_and(|files| stamps_match(base, files));
                        if let Some(files) = stamps.filter(|_| still_same) {
                            cache.themes.insert(
                                id.clone(),
                                CachedLocalItem {
                                    meta: meta.clone(),
                                    files,
                                },
                            );
                            dirty = true;
                        } else if cache.themes.remove(&id).is_some() {
                            dirty = true;
                        }
                        map.insert(id, meta);
                    }
                    Err(error) => {
                        tracing::warn!(%error, %id, "Skipping local theme that cannot be packed for cloud sync");
                        if cache.themes.remove(&id).is_some() {
                            dirty = true;
                        }
                    }
                }
            }
            Ok((map, dirty))
        }
        CloudItemKind::Keyboard => {
            let current_stamps = keyboard_dir_stamps(keyboard_path);
            if let Some(ref stamps) = current_stamps {
                if stamps.is_empty() {
                    if !cache.keyboard_files.is_empty() || !cache.keyboards.is_empty() {
                        cache.keyboard_files.clear();
                        cache.keyboards.clear();
                        dirty = true;
                    }
                    return Ok((BTreeMap::new(), dirty));
                }
                if stamps == &cache.keyboard_files && !cache.keyboards.is_empty() {
                    return Ok((cache.keyboards.clone(), dirty));
                }
            }
            let mut map = BTreeMap::new();
            for entry in keyboard_store::list_own_keyboards_for_cloud(keyboard_path)
                .map_err(CoreError::Other)?
            {
                match pack_keyboard_item(entry) {
                    Ok(packed) => {
                        let meta = packed.into_meta();
                        map.insert(meta.key.clone(), meta);
                    }
                    Err(error) => {
                        tracing::warn!(%error, "Skipping local keyboard that cannot be packed for cloud sync");
                    }
                }
            }
            let still_same = current_stamps
                .as_ref()
                .is_some_and(|stamps| keyboard_dir_stamps(keyboard_path).as_ref() == Some(stamps));
            if let Some(stamps) = current_stamps.filter(|_| still_same) {
                cache.keyboard_files = stamps;
                cache.keyboards = map.clone();
                dirty = true;
            } else if !cache.keyboard_files.is_empty() || !cache.keyboards.is_empty() {
                cache.keyboard_files.clear();
                cache.keyboards.clear();
                dirty = true;
            }
            Ok((map, dirty))
        }
    }
}

/// Pack a single local item into bytes on demand (so at most one item is in memory during upload).
pub(crate) fn pack_single_local_item(
    kind: CloudItemKind,
    key: &str,
    theme_path: &Path,
    keyboard_path: &Path,
) -> Result<Option<PackedLocalItem>, CoreError> {
    match kind {
        CloudItemKind::Theme => {
            let Some(entry) =
                theme_store::read_own_theme_for_cloud(theme_path, key).map_err(CoreError::Other)?
            else {
                return Ok(None);
            };
            pack_theme_item(theme_path, entry).map(Some)
        }
        CloudItemKind::Keyboard => {
            let Some(entry) = keyboard_store::read_own_keyboard_for_cloud(keyboard_path, key)
                .map_err(CoreError::Other)?
            else {
                return Ok(None);
            };
            pack_keyboard_item(entry).map(Some)
        }
    }
}

pub(crate) fn compute_local_fingerprint_from_maps(
    themes: &BTreeMap<String, LocalItemMeta>,
    keyboards: &BTreeMap<String, LocalItemMeta>,
) -> String {
    let mut hasher = Sha256::new();
    for (kind, items) in [
        (CloudItemKind::Theme, themes),
        (CloudItemKind::Keyboard, keyboards),
    ] {
        hasher.update(kind.as_str().as_bytes());
        hasher.update(b":");
        for (key, item) in items {
            hasher.update(key.as_bytes());
            hasher.update(b"=");
            hasher.update(item.sha256.as_bytes());
            hasher.update(b"\n");
        }
    }
    format!("{:x}", hasher.finalize())
}

fn validate_cloud_theme_json(expected_key: &str, text: &str) -> Result<String, CoreError> {
    if text.len() > MAX_THEME_SOURCE_BYTES {
        return Err(CoreError::Other("主题文件超过 64 KiB 上限".into()));
    }
    let value: Value = serde_json::from_str(text)
        .map_err(|_| CoreError::Other("云端主题不是有效的 JSON".into()))?;
    let object = value
        .as_object()
        .ok_or_else(|| CoreError::Other("云端主题根节点必须是 JSON 对象".into()))?;
    if market::json_container_depth(&value) > MAX_JSON_DEPTH {
        return Err(CoreError::Other("云端主题 JSON 嵌套层数超出限制".into()));
    }
    validate_nfc_unique_keys(&value).map_err(CoreError::Other)?;
    let version = object
        .get("version")
        .and_then(Value::as_u64)
        .ok_or_else(|| CoreError::Other("云端主题缺少版本号".into()))?;
    if version > u64::from(THEME_SOURCE_VERSION) {
        return Err(CoreError::Other("该主题需要更新版 KeyTao 才能读取".into()));
    }
    if version != u64::from(THEME_SOURCE_VERSION) {
        return Err(CoreError::Other("不支持的云端主题格式版本".into()));
    }
    let meta_id = object
        .get("meta")
        .and_then(|m| m.get("id"))
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::Other("云端主题缺少 meta.id".into()))?;
    validate_item_key(CloudItemKind::Theme, meta_id)?;
    if meta_id != expected_key {
        return Err(CoreError::Other("云端主题标识与内容 meta.id 不匹配".into()));
    }
    let canonical = canonical_json(&value).map_err(CoreError::Other)?;
    let parsed = parse_theme_source_json(&canonical).map_err(CoreError::Other)?;
    export_theme_source_json(&parsed).map_err(CoreError::Other)
}

fn validate_safe_zip_path(name: &str) -> Result<(), CoreError> {
    if name.is_empty()
        || name.starts_with(['/', '\\'])
        || name.contains(['\\', ':', '\0'])
        || !Path::new(name)
            .components()
            .all(|c| matches!(c, Component::Normal(_)))
    {
        return Err(CoreError::Other("云端主题包包含非法或越界路径".into()));
    }
    Ok(())
}

pub(crate) fn unpack_and_validate_theme(
    expected_key: &str,
    bytes: &[u8],
) -> Result<UnpackedTheme, CoreError> {
    validate_item_key(CloudItemKind::Theme, expected_key)?;
    if bytes.is_empty() || bytes.len() > MAX_THEME_CLOUD_BYTES {
        return Err(CoreError::Other("云端主题包大小无效".into()));
    }
    if bytes.starts_with(b"PK\x03\x04") {
        let mut archive = ZipArchive::new(Cursor::new(bytes))
            .map_err(|_| CoreError::Other("云端主题压缩包已损坏".into()))?;
        if archive.is_empty() || archive.len() > MAX_THEME_ZIP_ENTRIES {
            return Err(CoreError::Other("云端主题压缩包条目数超出限制".into()));
        }
        let (mut seen, mut total_uncompressed, mut theme_json, mut images) =
            (BTreeSet::new(), 0usize, None, Vec::new());
        for index in 0..archive.len() {
            let entry = archive
                .by_index(index)
                .map_err(|_| CoreError::Other("云端主题压缩包条目损坏或已加密".into()))?;
            if entry.encrypted() || entry.is_dir() {
                return Err(CoreError::Other(
                    "云端主题压缩包包含不允许的条目类型".into(),
                ));
            }
            if entry
                .unix_mode()
                .is_some_and(|mode| (mode & 0o170000) == 0o120000)
            {
                return Err(CoreError::Other("云端主题压缩包不允许包含符号链接".into()));
            }
            let name = entry.name().to_owned();
            validate_safe_zip_path(&name)?;
            if !seen.insert(name.clone()) {
                return Err(CoreError::Other("云端主题压缩包包含重复条目".into()));
            }
            if name == "theme.json" {
                let mut buf = Vec::new();
                entry
                    .take(MAX_THEME_SOURCE_BYTES as u64 + 1)
                    .read_to_end(&mut buf)
                    .map_err(|_| CoreError::Other("读取云端主题 JSON 失败".into()))?;
                if buf.len() > MAX_THEME_SOURCE_BYTES {
                    return Err(CoreError::Other("云端主题 JSON 超过 64 KiB 上限".into()));
                }
                total_uncompressed = total_uncompressed
                    .checked_add(buf.len())
                    .filter(|&sum| sum <= MAX_THEME_CLOUD_BYTES)
                    .ok_or_else(|| CoreError::Other("云端主题解压体积超出限制".into()))?;
                theme_json = Some(
                    String::from_utf8(buf)
                        .map_err(|_| CoreError::Other("云端主题 JSON 不是有效的 UTF-8".into()))?,
                );
            } else if let Some(rest) = name.strip_prefix("images/") {
                if rest.contains('/') {
                    return Err(CoreError::Other("云端主题图片路径不能嵌套子目录".into()));
                }
                let Some((img_id, ext)) = rest.rsplit_once('.') else {
                    return Err(CoreError::Other("云端主题图片缺少扩展名".into()));
                };
                if !matches!(ext, "png" | "jpg")
                    || !is_theme_background_id(img_id)
                    || is_builtin_theme_background(img_id)
                {
                    return Err(CoreError::Other("云端主题图片名称或格式不受支持".into()));
                }
                let mut buf = Vec::new();
                entry
                    .take(MAX_THEME_IMAGE_BYTES as u64 + 1)
                    .read_to_end(&mut buf)
                    .map_err(|_| CoreError::Other("读取云端主题图片失败".into()))?;
                if buf.len() > MAX_THEME_IMAGE_BYTES
                    || !validate_image_bytes(ext, &buf)
                    || !custom_image_hash_matches(img_id, &buf)
                {
                    return Err(CoreError::Other(
                        "云端主题图片已损坏、尺寸超限或校验不匹配".into(),
                    ));
                }
                total_uncompressed = total_uncompressed
                    .checked_add(buf.len())
                    .filter(|&sum| sum <= MAX_THEME_CLOUD_BYTES)
                    .ok_or_else(|| CoreError::Other("云端主题解压体积超出限制".into()))?;
                images.push((img_id.to_owned(), ext.to_owned(), buf));
            } else {
                return Err(CoreError::Other("云端主题压缩包包含不允许的文件".into()));
            }
        }
        let raw_json =
            theme_json.ok_or_else(|| CoreError::Other("云端主题包缺少 theme.json".into()))?;
        let source_json = validate_cloud_theme_json(expected_key, &raw_json)?;
        let parsed_val: Value = serde_json::from_str(&source_json)?;
        let referenced: BTreeSet<String> =
            theme_store::extract_non_bundled_background_images(&parsed_val)
                .into_iter()
                .collect();
        if images
            .iter()
            .any(|(img_id, _, _)| !referenced.contains(img_id))
        {
            return Err(CoreError::Other("云端主题压缩包包含未被引用的图片".into()));
        }
        return Ok(UnpackedTheme {
            source_json,
            images,
        });
    }
    if bytes.iter().copied().find(|b| !b.is_ascii_whitespace()) == Some(b'{') {
        if bytes.len() > MAX_THEME_SOURCE_BYTES {
            return Err(CoreError::Other("云端主题文件超过 64 KiB 上限".into()));
        }
        let text = std::str::from_utf8(bytes)
            .map_err(|_| CoreError::Other("云端主题不是有效的 UTF-8".into()))?;
        return Ok(UnpackedTheme {
            source_json: validate_cloud_theme_json(expected_key, text)?,
            images: Vec::new(),
        });
    }
    Err(CoreError::Other("云端主题包已损坏或格式不支持".into()))
}

pub(crate) fn validate_cloud_keyboard_bytes(
    expected_key: &str,
    bytes: &[u8],
) -> Result<String, CoreError> {
    validate_item_key(CloudItemKind::Keyboard, expected_key)?;
    if bytes.is_empty()
        || bytes.len() > MAX_KEYBOARD_CLOUD_BYTES
        || bytes.len() > keyboard_store::MAX_KEYBOARD_SOURCE_BYTES
    {
        return Err(CoreError::Other("云端键盘配置大小无效".into()));
    }
    let text = std::str::from_utf8(bytes)
        .map_err(|_| CoreError::Other("云端键盘不是有效的 UTF-8 文本".into()))?;
    let value: Value = serde_json::from_str(text)
        .map_err(|_| CoreError::Other("云端键盘不是有效的 JSON".into()))?;
    let object = value
        .as_object()
        .ok_or_else(|| CoreError::Other("云端键盘根节点必须是 JSON 对象".into()))?;
    if market::json_container_depth(&value) > MAX_JSON_DEPTH {
        return Err(CoreError::Other(
            "该键盘配置结构较新，需要更新版 KeyTao 才能读取".into(),
        ));
    }
    validate_nfc_unique_keys(&value).map_err(CoreError::Other)?;
    if let Some(version) = object.get("version").and_then(Value::as_u64) {
        if version > u64::from(KEYBOARD_SOURCE_VERSION) {
            return Err(CoreError::Other(
                "该键盘配置需要更新版 KeyTao 才能读取".into(),
            ));
        }
        if version == 0 {
            return Err(CoreError::Other("不支持的键盘格式版本".into()));
        }
    }
    let meta_id = object
        .get("meta")
        .and_then(|m| m.get("id"))
        .and_then(Value::as_str)
        .ok_or_else(|| CoreError::Other("云端键盘缺少 meta.id".into()))?;
    validate_item_key(CloudItemKind::Keyboard, meta_id)?;
    if meta_id != expected_key {
        return Err(CoreError::Other("云端键盘标识与内容 meta.id 不匹配".into()));
    }
    market::validate_keyboard_rows_layers_variants(
        &value,
        MAX_KEYBOARD_ROWS,
        MAX_KEYBOARD_KEYS,
        false,
    )
    .map_err(|e| CoreError::Other(e.message))?;
    keyboard_store::canonical_keyboard_json(&value).map_err(CoreError::Other)
}

pub(crate) fn validate_downloaded_payload(
    kind: CloudItemKind,
    key: &str,
    bytes: &[u8],
) -> Result<ValidatedCloudPayload, CoreError> {
    match kind {
        CloudItemKind::Theme => Ok(ValidatedCloudPayload::Theme(unpack_and_validate_theme(
            key, bytes,
        )?)),
        CloudItemKind::Keyboard => Ok(ValidatedCloudPayload::Keyboard(
            validate_cloud_keyboard_bytes(key, bytes)?,
        )),
    }
}

fn remove_mismatched_sibling_image(bg_dir: &Path, img_id: &str, ext: &str) {
    if !img_id.starts_with("custom-") {
        return;
    }
    let other_ext = if ext == "jpg" { "png" } else { "jpg" };
    let sibling = bg_dir.join(format!("{img_id}.{other_ext}"));
    if fs::symlink_metadata(&sibling).is_ok_and(|meta| meta.is_file())
        && !fs::read(&sibling)
            .ok()
            .is_some_and(|bytes| custom_image_hash_matches(img_id, &bytes))
    {
        let _ = fs::remove_file(&sibling);
    }
}

pub(crate) fn remove_created_theme_images(paths: &[PathBuf]) {
    for path in paths {
        let _ = fs::remove_file(path);
    }
}

pub(crate) fn install_theme_images(
    theme_path: &Path,
    images: &[(String, String, Vec<u8>)],
) -> Result<Vec<PathBuf>, CoreError> {
    if images.is_empty() {
        return Ok(Vec::new());
    }
    let parent = theme_path.parent().unwrap_or_else(|| Path::new("."));
    let bg_dir = theme_path.with_file_name("theme-backgrounds");
    check_no_symlinks_to(parent, &bg_dir)?;
    fs::create_dir_all(&bg_dir)?;
    if !fs::symlink_metadata(&bg_dir).is_ok_and(|m| m.is_dir()) {
        return Err(CoreError::Other("主题背景目录无效".into()));
    }
    for (img_id, ext, bytes) in images {
        if !is_theme_background_id(img_id)
            || !matches!(ext.as_str(), "png" | "jpg")
            || !validate_image_bytes(ext, bytes)
            || !custom_image_hash_matches(img_id, bytes)
        {
            return Err(CoreError::Other("云端主题图片无效或校验失败".into()));
        }
    }
    let mut created = Vec::new();
    for (img_id, ext, bytes) in images {
        let target = bg_dir.join(format!("{img_id}.{ext}"));
        let existed_before = match fs::symlink_metadata(&target) {
            Ok(meta) if !meta.is_file() => {
                remove_created_theme_images(&created);
                return Err(CoreError::Other("主题图片路径不是常规文件".into()));
            }
            Ok(meta)
                if meta.len() == bytes.len() as u64
                    && fs::read(&target).ok().as_deref() == Some(bytes.as_slice()) =>
            {
                remove_mismatched_sibling_image(&bg_dir, img_id, ext);
                continue;
            }
            Ok(_) => true,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => false,
            Err(err) => {
                remove_created_theme_images(&created);
                return Err(CoreError::Io(err));
            }
        };
        if let Err(err) = keytao_core::write_file_atomic(&target, bytes) {
            remove_created_theme_images(&created);
            return Err(CoreError::Io(err));
        }
        if !existed_before {
            created.push(target);
        }
        remove_mismatched_sibling_image(&bg_dir, img_id, ext);
    }
    Ok(created)
}

pub(crate) enum InstallOutcome {
    Installed { has_image: bool },
    LocalChanged,
}

pub(crate) fn install_validated_payload(
    key: &str,
    payload: &ValidatedCloudPayload,
    theme_path: &Path,
    keyboard_path: &Path,
    expected_local_sha256: Option<&str>,
) -> Result<InstallOutcome, CoreError> {
    match payload {
        ValidatedCloudPayload::Theme(unpacked) => {
            if let Some(expected_sha) = expected_local_sha256 {
                // Re-check right before writing: if quick settings or images changed during download,
                // escalate to the conflict rule instead of dropping local edits!
                let Some(entry) = theme_store::read_own_theme_for_cloud(theme_path, key)
                    .map_err(CoreError::Other)?
                else {
                    // Deleted locally during download; proceed to install cleanly or check below.
                    let created = install_theme_images(theme_path, &unpacked.images)?;
                    if let Err(err) =
                        theme_store::save_cloud_theme(theme_path, key, &unpacked.source_json)
                    {
                        remove_created_theme_images(&created);
                        return Err(CoreError::Other(err));
                    }
                    return Ok(InstallOutcome::Installed {
                        has_image: !unpacked.images.is_empty(),
                    });
                };
                let expected_export = entry.export_json.clone();
                let current_packed = pack_theme_item(theme_path, entry)?;
                if !current_packed.sha256.eq_ignore_ascii_case(expected_sha) {
                    return Ok(InstallOutcome::LocalChanged);
                }
                let created = install_theme_images(theme_path, &unpacked.images)?;
                match theme_store::save_cloud_theme_if_unchanged(
                    theme_path,
                    key,
                    &unpacked.source_json,
                    &expected_export,
                ) {
                    Ok(theme_store::CloudThemeSaveOutcome::Saved(_)) => {
                        Ok(InstallOutcome::Installed {
                            has_image: !unpacked.images.is_empty(),
                        })
                    }
                    Ok(theme_store::CloudThemeSaveOutcome::LocalChanged) => {
                        remove_created_theme_images(&created);
                        Ok(InstallOutcome::LocalChanged)
                    }
                    Err(err) => {
                        remove_created_theme_images(&created);
                        Err(CoreError::Other(err))
                    }
                }
            } else {
                let created = install_theme_images(theme_path, &unpacked.images)?;
                if let Err(err) =
                    theme_store::save_cloud_theme(theme_path, key, &unpacked.source_json)
                {
                    remove_created_theme_images(&created);
                    return Err(CoreError::Other(err));
                }
                Ok(InstallOutcome::Installed {
                    has_image: !unpacked.images.is_empty(),
                })
            }
        }
        ValidatedCloudPayload::Keyboard(canonical) => {
            if let Some(expected_sha) = expected_local_sha256
                && let Some(packed) =
                    pack_single_local_item(CloudItemKind::Keyboard, key, theme_path, keyboard_path)?
                && !packed.sha256.eq_ignore_ascii_case(expected_sha)
            {
                return Ok(InstallOutcome::LocalChanged);
            }
            keyboard_store::save_cloud_keyboard(keyboard_path, key, canonical)
                .map_err(CoreError::Other)?;
            Ok(InstallOutcome::Installed { has_image: false })
        }
    }
}
