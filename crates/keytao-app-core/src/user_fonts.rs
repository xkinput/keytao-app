//! User-imported font storage, format decoding, validation, and deletion.
use crate::{
    ime_host::ImeHost,
    system_fonts::{chinese_family_name, theme_weight, SystemFontFamily, WEIGHTS},
};
#[cfg(feature = "font-import")]
use crate::scheme_files::write_file_atomic;
use keytao_theme::{
    font_resolution::{equivalent_font_families, user_fonts_dir},
    resolve_theme_from_paths_with_system_scheme, EffectiveColorScheme,
};
#[cfg(feature = "font-import")]
use sha2::{Digest, Sha256};
#[cfg(feature = "font-import")]
use std::fmt::Write as _;
use std::{
    collections::BTreeMap,
    fs,
    io::{self, Read},
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
};
use ttf_parser::{name_id, Face, Language, Style};
#[cfg(feature = "font-import")]
use ttf_parser::{RawFace, Tag};

pub const MAX_FONT_BYTES: usize = 100 * 1024 * 1024;
pub const REASON_NOT_A_FONT: &str = "不是字体文件";
pub const REASON_UNSUPPORTED_FORMAT: &str = "格式不支持";
pub const REASON_CORRUPT: &str = "文件已损坏";
pub const REASON_TOO_LARGE: &str = "文件太大";
pub const REASON_NO_GLYPHS: &str = "没有可用的字形";
pub const REASON_READ_FAILED: &str = "读取失败";

const TRASH_PREFIX: &str = ".trash-";

#[cfg(feature = "font-import")]
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FontImportFailure {
    pub file_name: String,
    pub reason: String,
}

#[cfg(feature = "font-import")]
#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FontImportResult {
    pub imported: Vec<String>,
    pub failed: Vec<FontImportFailure>,
}

#[derive(Clone, Debug)]
pub(crate) struct ImportedFontCatalogEntry {
    pub info: SystemFontFamily,
    pub all_names: Vec<String>,
    pub preview_file: PathBuf,
    pub preview_index: u32,
    pub preview_weight: u16,
    pub preview_normal_style: bool,
}

#[cfg(feature = "font-import")]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum DetectedFormat {
    Ttf,
    Otf,
    Collection,
    Woff1,
    Woff2,
    Unsupported,
    NotAFont,
}

#[cfg(feature = "font-import")]
struct ValidatedFont {
    sfnt: Vec<u8>,
    extension: &'static str,
    primary_families: Vec<String>,
    all_family_names: Vec<String>,
}

/// Resolve the active `theme.yaml` path for `host` without leaking desktop tests
/// into the owner's real user data directory.
pub fn theme_path_for_host(host: &impl ImeHost) -> Result<PathBuf, String> {
    let root = host.user_root()?;
    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    {
        if keytao_core::default_user_data_dir().as_ref() == Some(&root) {
            if let Some(path) = keytao_theme::default_user_theme_path() {
                return Ok(path);
            }
        }
    }
    Ok(root.join("theme.yaml"))
}

pub fn fonts_dir_for_host(host: &impl ImeHost) -> Result<PathBuf, String> {
    Ok(user_fonts_dir(&theme_path_for_host(host)?))
}

/// Best-effort cleanup of `.trash-*` files left behind when a locked font file
/// could not be unlinked immediately (e.g. mapped on Windows).
pub fn cleanup_trashed_fonts(fonts_dir: &Path) {
    let Ok(entries) = fs::read_dir(fonts_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        if !name.starts_with(TRASH_PREFIX) {
            continue;
        }
        let path = entry.path();
        if fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file()) {
            let _ = fs::remove_file(&path);
        }
    }
}

pub fn cleanup_trashed_fonts_for_host(host: &impl ImeHost) {
    if let Ok(fonts_dir) = fonts_dir_for_host(host) {
        cleanup_trashed_fonts(&fonts_dir);
    }
}

#[cfg(feature = "font-import")]
pub fn import_fonts(host: &impl ImeHost, paths: &[PathBuf]) -> Result<FontImportResult, String> {
    let theme_path = theme_path_for_host(host)?;
    let root = host.user_root()?;
    import_fonts_at(&theme_path, paths, || {
        host.write_reload_stamp(&root).map(|_| ())
    })
}

#[cfg(feature = "font-import")]
pub fn import_fonts_at(
    theme_path: &Path,
    paths: &[PathBuf],
    write_reload_stamp: impl FnOnce() -> Result<(), String>,
) -> Result<FontImportResult, String> {
    let fonts_dir = user_fonts_dir(theme_path);
    cleanup_trashed_fonts(&fonts_dir);

    let mut imported = Vec::<String>::new();
    let mut imported_aliases = Vec::<String>::new();
    let mut failed = Vec::<FontImportFailure>::new();

    for path in paths {
        let file_name = display_file_name(path);
        match import_single_font(&fonts_dir, path) {
            Ok((families, aliases)) => {
                for family in families {
                    if !imported
                        .iter()
                        .any(|existing| existing.eq_ignore_ascii_case(&family))
                    {
                        imported.push(family);
                    }
                }
                for alias in aliases {
                    if !imported_aliases
                        .iter()
                        .any(|existing| existing.eq_ignore_ascii_case(&alias))
                    {
                        imported_aliases.push(alias);
                    }
                }
            }
            Err(reason) => failed.push(FontImportFailure {
                file_name,
                reason: reason.to_owned(),
            }),
        }
    }

    if !imported_aliases.is_empty() && theme_uses_any_family(theme_path, &imported_aliases) {
        write_reload_stamp()?;
    }

    Ok(FontImportResult { imported, failed })
}

pub fn delete_imported_font(host: &impl ImeHost, family: &str) -> Result<(), String> {
    let theme_path = theme_path_for_host(host)?;
    let root = host.user_root()?;
    delete_imported_font_at(&theme_path, family, || {
        host.write_reload_stamp(&root).map(|_| ())
    })
}

pub fn delete_imported_font_at(
    theme_path: &Path,
    family: &str,
    write_reload_stamp: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    delete_imported_font_with_remover(
        theme_path,
        family,
        |path| fs::remove_file(path),
        write_reload_stamp,
    )
}

fn delete_imported_font_with_remover(
    theme_path: &Path,
    family: &str,
    mut remove_file: impl FnMut(&Path) -> io::Result<()>,
    write_reload_stamp: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    let fonts_dir = user_fonts_dir(theme_path);
    cleanup_trashed_fonts(&fonts_dir);

    let target = family.trim();
    if target.is_empty() {
        return Ok(());
    }

    let entries = match fs::read_dir(&fonts_dir) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(format!("读取字体目录失败: {error}")),
    };

    let mut matched_files = Vec::new();
    let mut matched_aliases = vec![target.to_owned()];

    for entry in entries.flatten() {
        let name = entry.file_name();
        if is_dot_name(&name) {
            continue;
        }
        let path = entry.path();
        if !fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file()) {
            continue;
        }
        let Ok(bytes) = read_bounded_bytes(&path) else {
            continue;
        };
        let Ok(file_aliases) = extract_file_family_names(&bytes) else {
            continue;
        };
        if file_aliases
            .iter()
            .any(|alias| alias.eq_ignore_ascii_case(target))
        {
            matched_files.push(path);
            for alias in file_aliases {
                if !matched_aliases
                    .iter()
                    .any(|existing| existing.eq_ignore_ascii_case(&alias))
                {
                    matched_aliases.push(alias);
                }
            }
        }
    }

    if matched_files.is_empty() {
        return Ok(());
    }

    let used_by_theme = theme_uses_any_family(theme_path, &matched_aliases);
    for path in &matched_files {
        remove_or_trash_file(path, &mut remove_file)?;
    }

    if used_by_theme {
        write_reload_stamp()?;
    }
    Ok(())
}

fn remove_or_trash_file(
    path: &Path,
    remove_file: &mut impl FnMut(&Path) -> io::Result<()>,
) -> Result<(), String> {
    match remove_file(path) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(remove_error) => {
            let trash = unique_trash_path(path);
            fs::rename(path, &trash).map_err(|rename_error| {
                format!(
                    "删除字体失败 {}: {remove_error} (重命名至临时回收文件失败: {rename_error})",
                    path.display()
                )
            })
        }
    }
}

fn unique_trash_path(path: &Path) -> PathBuf {
    static TRASH_SEQ: AtomicU64 = AtomicU64::new(0);
    let seq = TRASH_SEQ.fetch_add(1, Ordering::Relaxed);
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("font");
    path.with_file_name(format!("{TRASH_PREFIX}{}-{seq}-{name}", std::process::id()))
}

pub(crate) fn scan_imported_font_families(
    fonts_dir: &Path,
) -> BTreeMap<String, ImportedFontCatalogEntry> {
    let mut families = BTreeMap::<String, ImportedFontCatalogEntry>::new();
    let Ok(entries) = fs::read_dir(fonts_dir) else {
        return families;
    };
    let mut files: Vec<PathBuf> = entries
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name();
            if is_dot_name(&name) {
                return None;
            }
            let path = entry.path();
            fs::symlink_metadata(&path)
                .ok()
                .filter(|meta| meta.is_file() && meta.len() > 0 && meta.len() <= MAX_FONT_BYTES as u64)
                .map(|_| path)
        })
        .collect();
    files.sort();

    for path in files {
        let Ok(bytes) = read_bounded_bytes(&path) else {
            continue;
        };
        let count = match collection_face_count(&bytes) {
            Ok(count) => count,
            Err(_) => continue,
        };
        for index in 0..count {
            let Ok(face) = Face::parse(&bytes, index) else {
                continue;
            };
            let Some((primary_family, all_names)) = extract_face_families(&face) else {
                continue;
            };
            let display_name =
                chinese_family_name(&face).unwrap_or_else(|| primary_family.clone());
            let weight = face.weight().to_number();
            let normal_style = face.style() == Style::Normal;
            let mapped_weight = theme_weight(weight);

            let key = families
                .keys()
                .find(|existing| existing.eq_ignore_ascii_case(&primary_family))
                .cloned()
                .unwrap_or_else(|| primary_family.clone());

            let entry = families.entry(key).or_insert_with(|| ImportedFontCatalogEntry {
                info: SystemFontFamily {
                    family: primary_family.clone(),
                    display_name: display_name.clone(),
                    weights: Vec::new(),
                    imported: true,
                },
                all_names: Vec::new(),
                preview_file: path.clone(),
                preview_index: index,
                preview_weight: weight,
                preview_normal_style: normal_style,
            });

            if entry.info.display_name == entry.info.family && display_name != primary_family {
                entry.info.display_name = display_name;
            }
            for alias in all_names {
                if !entry
                    .all_names
                    .iter()
                    .any(|existing| existing.eq_ignore_ascii_case(&alias))
                {
                    entry.all_names.push(alias);
                }
            }
            if !entry
                .info
                .weights
                .iter()
                .any(|existing| existing == mapped_weight)
            {
                entry.info.weights.push(mapped_weight.to_owned());
            }
            let candidate_rank = (!normal_style, weight.abs_diff(400), weight, &path, index);
            let current_rank = (
                !entry.preview_normal_style,
                entry.preview_weight.abs_diff(400),
                entry.preview_weight,
                &entry.preview_file,
                entry.preview_index,
            );
            if candidate_rank < current_rank {
                entry.preview_file = path.clone();
                entry.preview_index = index;
                entry.preview_weight = weight;
                entry.preview_normal_style = normal_style;
            }
        }
    }

    for entry in families.values_mut() {
        entry
            .info
            .weights
            .sort_by_key(|weight| WEIGHTS.iter().position(|value| value == weight).unwrap());
    }
    families
}

#[cfg(feature = "font-import")]
fn import_single_font(
    fonts_dir: &Path,
    path: &Path,
) -> Result<(Vec<String>, Vec<String>), &'static str> {
    let raw_bytes = read_bounded_bytes(path)?;
    let validated = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        decode_and_validate_font(&raw_bytes)
    }))
    .map_err(|_| REASON_CORRUPT)??;

    write_validated_font(fonts_dir, &validated)?;
    Ok((validated.primary_families, validated.all_family_names))
}

fn read_bounded_bytes(path: &Path) -> Result<Vec<u8>, &'static str> {
    let file = fs::File::open(path).map_err(|_| REASON_READ_FAILED)?;
    let meta = file.metadata().map_err(|_| REASON_READ_FAILED)?;
    if !meta.is_file() {
        return Err(REASON_READ_FAILED);
    }
    if meta.len() > MAX_FONT_BYTES as u64 {
        return Err(REASON_TOO_LARGE);
    }
    let mut bytes = Vec::with_capacity((meta.len() as usize).min(1024 * 1024));
    file.take(MAX_FONT_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| REASON_READ_FAILED)?;
    if bytes.len() > MAX_FONT_BYTES {
        return Err(REASON_TOO_LARGE);
    }
    Ok(bytes)
}

#[cfg(feature = "font-import")]
fn detect_format(bytes: &[u8]) -> DetectedFormat {
    if bytes.len() < 4 {
        return DetectedFormat::NotAFont;
    }
    match &bytes[..4] {
        b"\x00\x01\x00\x00" | b"true" => DetectedFormat::Ttf,
        b"OTTO" => DetectedFormat::Otf,
        b"ttcf" => DetectedFormat::Collection,
        b"wOFF" => DetectedFormat::Woff1,
        b"wOF2" => DetectedFormat::Woff2,
        b"typ1" | b"\x01fcp" => DetectedFormat::Unsupported,
        _ => {
            if bytes.starts_with(b"%!PS-AdobeFont")
                || bytes.starts_with(b"%!FontType1")
                || bytes.starts_with(b"STARTFONT ")
                || (bytes.len() >= 8 && bytes[0] == 0x80 && bytes[1] == 0x01 && bytes[6..].starts_with(b"%!"))
                || is_eot_magic(bytes)
            {
                DetectedFormat::Unsupported
            } else {
                DetectedFormat::NotAFont
            }
        }
    }
}

#[cfg(feature = "font-import")]
fn is_eot_magic(bytes: &[u8]) -> bool {
    if bytes.len() < 36 {
        return false;
    }
    let version = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]);
    let magic = u16::from_le_bytes([bytes[34], bytes[35]]);
    magic == 0x504C && matches!(version, 0x0001_0000 | 0x0002_0001 | 0x0002_0002)
}

#[cfg(feature = "font-import")]
fn decode_and_validate_font(raw_bytes: &[u8]) -> Result<ValidatedFont, &'static str> {
    let sfnt = match detect_format(raw_bytes) {
        DetectedFormat::Ttf | DetectedFormat::Otf | DetectedFormat::Collection => raw_bytes.to_vec(),
        DetectedFormat::Woff1 => decode_woff1_bounded(raw_bytes)?,
        DetectedFormat::Woff2 => decode_woff2_bounded(raw_bytes)?,
        DetectedFormat::Unsupported => return Err(REASON_UNSUPPORTED_FORMAT),
        DetectedFormat::NotAFont => return Err(REASON_NOT_A_FONT),
    };

    if sfnt.len() > MAX_FONT_BYTES {
        return Err(REASON_TOO_LARGE);
    }

    let extension = sfnt_extension(&sfnt)?;
    let count = collection_face_count(&sfnt)?;
    let mut primary_families = Vec::new();
    let mut all_family_names = Vec::new();

    for index in 0..count {
        let face = Face::parse(&sfnt, index).map_err(|_| REASON_CORRUPT)?;
        let (primary, names) = extract_face_families(&face).ok_or(REASON_CORRUPT)?;
        if !has_outline_or_bitmap_glyph(&face) {
            return Err(REASON_NO_GLYPHS);
        }
        if !primary_families
            .iter()
            .any(|existing: &String| existing.eq_ignore_ascii_case(&primary))
        {
            primary_families.push(primary);
        }
        for name in names {
            if !all_family_names
                .iter()
                .any(|existing: &String| existing.eq_ignore_ascii_case(&name))
            {
                all_family_names.push(name);
            }
        }
    }

    Ok(ValidatedFont {
        sfnt,
        extension,
        primary_families,
        all_family_names,
    })
}

#[cfg(feature = "font-import")]
fn decode_woff1_bounded(bytes: &[u8]) -> Result<Vec<u8>, &'static str> {
    if bytes.len() < 44 {
        return Err(REASON_CORRUPT);
    }
    let header_len = u32::from_be_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
    if header_len != bytes.len() {
        return Err(REASON_CORRUPT);
    }
    let num_tables = u16::from_be_bytes([bytes[12], bytes[13]]) as usize;
    let reserved = u16::from_be_bytes([bytes[14], bytes[15]]);
    if num_tables == 0 || reserved != 0 {
        return Err(REASON_CORRUPT);
    }
    let dir_end = 44usize
        .checked_add(num_tables.checked_mul(20).ok_or(REASON_CORRUPT)?)
        .ok_or(REASON_CORRUPT)?;
    if dir_end > bytes.len() {
        return Err(REASON_CORRUPT);
    }
    let total_sfnt_size = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]) as usize;
    if total_sfnt_size > MAX_FONT_BYTES {
        return Err(REASON_TOO_LARGE);
    }
    let mut declared_sfnt: usize = 12usize
        .checked_add(num_tables.checked_mul(16).ok_or(REASON_CORRUPT)?)
        .ok_or(REASON_CORRUPT)?;
    for idx in 0..num_tables {
        let entry = &bytes[44 + idx * 20..44 + (idx + 1) * 20];
        let comp_len = u32::from_be_bytes([entry[8], entry[9], entry[10], entry[11]]) as usize;
        let orig_len = u32::from_be_bytes([entry[12], entry[13], entry[14], entry[15]]) as usize;
        if comp_len > orig_len {
            return Err(REASON_CORRUPT);
        }
        let padded = orig_len.checked_next_multiple_of(4).ok_or(REASON_TOO_LARGE)?;
        declared_sfnt = declared_sfnt.checked_add(padded).ok_or(REASON_TOO_LARGE)?;
        if declared_sfnt > MAX_FONT_BYTES {
            return Err(REASON_TOO_LARGE);
        }
    }

    let mut decompressed_total: usize = 0;
    let mut too_large = false;
    let mut sfnt = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        wuff::decompress_woff1_with_custom_z(bytes, &mut |compressed, expected_len| {
            if expected_len > MAX_FONT_BYTES
                || decompressed_total.saturating_add(expected_len) > MAX_FONT_BYTES
            {
                too_large = true;
                return Err(io::Error::other("font exceeds size limit").into());
            }
            let remaining = MAX_FONT_BYTES - decompressed_total;
            let limit = expected_len.min(remaining);
            let mut decoder = flate2::read::ZlibDecoder::new(compressed).take((limit + 1) as u64);
            let initial_cap = compressed
                .len()
                .saturating_mul(4)
                .min(limit)
                .min(1024 * 1024);
            let mut out = Vec::with_capacity(initial_cap);
            let mut buf = [0u8; 16 * 1024];
            loop {
                let read = decoder.read(&mut buf)?;
                if read == 0 {
                    break;
                }
                if out.len().saturating_add(read) > remaining {
                    too_large = true;
                    return Err(io::Error::other("font exceeds size limit").into());
                }
                out.extend_from_slice(&buf[..read]);
                if out.len() > expected_len {
                    return Err(io::Error::other("woff1 table overflow").into());
                }
            }
            if out.len() != expected_len {
                return Err(io::Error::other("woff1 table size mismatch").into());
            }
            decompressed_total += out.len();
            Ok(out)
        })
    }))
    .map_err(|_| REASON_CORRUPT)?
    .map_err(|_| {
        if too_large {
            REASON_TOO_LARGE
        } else {
            REASON_CORRUPT
        }
    })?;

    if too_large || sfnt.len() > MAX_FONT_BYTES {
        return Err(REASON_TOO_LARGE);
    }
    fix_sfnt_head_checksum(&mut sfnt);
    Ok(sfnt)
}

#[cfg(feature = "font-import")]
fn decode_woff2_bounded(bytes: &[u8]) -> Result<Vec<u8>, &'static str> {
    if bytes.len() < 48 {
        return Err(REASON_CORRUPT);
    }
    let header_len = u32::from_be_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
    if header_len != bytes.len() {
        return Err(REASON_CORRUPT);
    }
    let num_tables = u16::from_be_bytes([bytes[12], bytes[13]]) as usize;
    let reserved = u16::from_be_bytes([bytes[14], bytes[15]]);
    let total_compressed = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]) as usize;
    if num_tables == 0 || reserved != 0 || total_compressed > bytes.len() - 48 {
        return Err(REASON_CORRUPT);
    }
    let total_sfnt_size = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]) as usize;
    if total_sfnt_size > MAX_FONT_BYTES {
        return Err(REASON_TOO_LARGE);
    }

    let mut too_large = false;
    let sfnt = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        wuff::decompress_woff2_with_custom_brotli(bytes, &mut |compressed, expected_len| {
            if expected_len > MAX_FONT_BYTES {
                too_large = true;
                return Err(io::Error::other("font exceeds size limit").into());
            }
            let limit = expected_len.min(MAX_FONT_BYTES);
            let mut decoder =
                brotli_decompressor::Decompressor::new(compressed, 4096).take((limit + 1) as u64);
            let initial_cap = compressed
                .len()
                .saturating_mul(4)
                .min(limit)
                .min(1024 * 1024);
            let mut out = Vec::with_capacity(initial_cap);
            let mut buf = [0u8; 16 * 1024];
            loop {
                let read = decoder.read(&mut buf)?;
                if read == 0 {
                    break;
                }
                if out.len().saturating_add(read) > MAX_FONT_BYTES {
                    too_large = true;
                    return Err(io::Error::other("font exceeds size limit").into());
                }
                out.extend_from_slice(&buf[..read]);
                if out.len() > expected_len {
                    return Err(io::Error::other("woff2 stream overflow").into());
                }
            }
            if out.len() != expected_len {
                return Err(io::Error::other("woff2 stream size mismatch").into());
            }
            Ok(out)
        })
    }))
    .map_err(|_| REASON_CORRUPT)?
    .map_err(|_| {
        if too_large {
            REASON_TOO_LARGE
        } else {
            REASON_CORRUPT
        }
    })?;

    if too_large || sfnt.len() > MAX_FONT_BYTES {
        return Err(REASON_TOO_LARGE);
    }
    Ok(sfnt)
}

#[cfg(feature = "font-import")]
fn sfnt_checksum(data: &[u8]) -> u32 {
    data.chunks(4).fold(0u32, |sum, chunk| {
        let mut word = [0u8; 4];
        word[..chunk.len()].copy_from_slice(chunk);
        sum.wrapping_add(u32::from_be_bytes(word))
    })
}

#[cfg(feature = "font-import")]
fn fix_sfnt_head_checksum(sfnt: &mut [u8]) {
    if sfnt.len() < 12 || sfnt.starts_with(b"ttcf") {
        return;
    }
    let num_tables = u16::from_be_bytes([sfnt[4], sfnt[5]]) as usize;
    let Some(dir_end) = 12usize.checked_add(num_tables.saturating_mul(16)) else {
        return;
    };
    if dir_end > sfnt.len() {
        return;
    }
    let mut head_info = None;
    for idx in 0..num_tables {
        let start = 12 + idx * 16;
        if &sfnt[start..start + 4] == b"head" {
            let offset =
                u32::from_be_bytes([sfnt[start + 8], sfnt[start + 9], sfnt[start + 10], sfnt[start + 11]])
                    as usize;
            let len =
                u32::from_be_bytes([sfnt[start + 12], sfnt[start + 13], sfnt[start + 14], sfnt[start + 15]])
                    as usize;
            head_info = Some((start, offset, len));
            break;
        }
    }
    let Some((dir_entry, offset, len)) = head_info else {
        return;
    };
    if len < 12 || offset.checked_add(len).is_none_or(|end| end > sfnt.len()) {
        return;
    }
    sfnt[offset + 8..offset + 12].fill(0);
    let head_sum = sfnt_checksum(&sfnt[offset..offset + len]);
    sfnt[dir_entry + 4..dir_entry + 8].copy_from_slice(&head_sum.to_be_bytes());
    let adjustment = 0xB1B0_AFBAu32.wrapping_sub(sfnt_checksum(sfnt));
    sfnt[offset + 8..offset + 12].copy_from_slice(&adjustment.to_be_bytes());
}

#[cfg(feature = "font-import")]
fn sfnt_extension(sfnt: &[u8]) -> Result<&'static str, &'static str> {
    if sfnt.len() < 4 {
        return Err(REASON_CORRUPT);
    }
    match &sfnt[..4] {
        b"\x00\x01\x00\x00" | b"true" => Ok("ttf"),
        b"OTTO" => Ok("otf"),
        b"ttcf" => {
            let raw = RawFace::parse(sfnt, 0).map_err(|_| REASON_CORRUPT)?;
            let is_cff = raw.table(Tag::from_bytes(b"CFF ")).is_some()
                || raw.table(Tag::from_bytes(b"CFF2")).is_some();
            Ok(if is_cff { "otc" } else { "ttc" })
        }
        _ => Err(REASON_CORRUPT),
    }
}

fn collection_face_count(sfnt: &[u8]) -> Result<u32, &'static str> {
    if sfnt.starts_with(b"ttcf") {
        let count = ttf_parser::fonts_in_collection(sfnt).ok_or(REASON_CORRUPT)?;
        if count == 0 {
            return Err(REASON_CORRUPT);
        }
        let header_bytes = (count as u64)
            .checked_mul(4)
            .and_then(|n| n.checked_add(12))
            .ok_or(REASON_CORRUPT)?;
        if header_bytes > sfnt.len() as u64 {
            return Err(REASON_CORRUPT);
        }
        Ok(count)
    } else {
        Ok(1)
    }
}

fn extract_face_families(face: &Face<'_>) -> Option<(String, Vec<String>)> {
    let collect = |target_id: u16| {
        let mut names = Vec::<(String, Language)>::new();
        for name in face.names() {
            if name.name_id != target_id || !name.is_unicode() {
                continue;
            }
            let Some(value) = name.to_string() else {
                continue;
            };
            let trimmed = value.trim();
            if trimmed.is_empty() || trimmed.starts_with('.') {
                continue;
            }
            names.push((trimmed.to_owned(), name.language()));
        }
        if !names
            .iter()
            .any(|(_, lang)| *lang == Language::English_UnitedStates)
        {
            for name in face.names() {
                if name.name_id != target_id || name.platform_id != ttf_parser::PlatformId::Macintosh
                {
                    continue;
                }
                if let Ok(text) = std::str::from_utf8(name.name) {
                    let trimmed = text.trim();
                    if !trimmed.is_empty() && !trimmed.starts_with('.') {
                        names.push((trimmed.to_owned(), name.language()));
                        break;
                    }
                }
            }
        }
        names
    };

    let mut families = collect(name_id::TYPOGRAPHIC_FAMILY);
    if families.is_empty() {
        families = collect(name_id::FAMILY);
    }
    if families.is_empty() {
        return None;
    }
    if let Some(index) = families
        .iter()
        .position(|(_, lang)| *lang == Language::English_UnitedStates)
    {
        if index != 0 {
            families.swap(0, index);
        }
    }
    let primary = families[0].0.clone();
    let mut all = Vec::new();
    for (name, _) in families {
        if !all
            .iter()
            .any(|existing: &String| existing.eq_ignore_ascii_case(&name))
        {
            all.push(name);
        }
    }
    Some((primary, all))
}

fn extract_file_family_names(bytes: &[u8]) -> Result<Vec<String>, &'static str> {
    let count = collection_face_count(bytes)?;
    let mut all = Vec::new();
    for index in 0..count {
        let Ok(face) = Face::parse(bytes, index) else {
            continue;
        };
        let Some((_, names)) = extract_face_families(&face) else {
            continue;
        };
        for name in names {
            if !all
                .iter()
                .any(|existing: &String| existing.eq_ignore_ascii_case(&name))
            {
                all.push(name);
            }
        }
    }
    Ok(all)
}

#[cfg(feature = "font-import")]
fn has_outline_or_bitmap_glyph(face: &Face<'_>) -> bool {
    (0..face.number_of_glyphs()).any(|id| {
        let gid = ttf_parser::GlyphId(id);
        face.glyph_bounding_box(gid).is_some()
            || face.glyph_raster_image(gid, u16::MAX).is_some()
    })
}

#[cfg(feature = "font-import")]
fn write_validated_font(fonts_dir: &Path, font: &ValidatedFont) -> Result<PathBuf, &'static str> {
    if let Ok(meta) = fs::symlink_metadata(fonts_dir) {
        if !meta.is_dir() {
            return Err(REASON_READ_FAILED);
        }
    } else {
        fs::create_dir_all(fonts_dir).map_err(|_| REASON_READ_FAILED)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(fonts_dir, fs::Permissions::from_mode(0o700));
        }
    }

    let digest = Sha256::digest(&font.sfnt);
    let mut hex = String::with_capacity(16);
    for byte in &digest[..8] {
        let _ = write!(&mut hex, "{byte:02x}");
    }
    let dest = fonts_dir.join(format!("{hex}.{}", font.extension));

    if let Ok(meta) = fs::symlink_metadata(&dest) {
        if !meta.is_file() {
            return Err(REASON_READ_FAILED);
        }
    }

    write_file_atomic(&dest, &font.sfnt).map_err(|_| REASON_READ_FAILED)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&dest, fs::Permissions::from_mode(0o600))
            .map_err(|_| REASON_READ_FAILED)?;
    }
    Ok(dest)
}

fn theme_uses_any_family(theme_path: &Path, target_families: &[String]) -> bool {
    if target_families.is_empty() {
        return false;
    }
    for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
        let resolved = resolve_theme_from_paths_with_system_scheme(None, Some(theme_path), scheme);
        if let Some(effective) = resolved.font.effective_family.as_deref() {
            if target_families
                .iter()
                .any(|family| family.eq_ignore_ascii_case(effective))
            {
                return true;
            }
        }
        if let Some(configured) = resolved.font.family.as_deref() {
            for choice in configured
                .split(',')
                .map(str::trim)
                .filter(|choice| !choice.is_empty())
            {
                if target_families
                    .iter()
                    .any(|family| family.eq_ignore_ascii_case(choice))
                {
                    return true;
                }
                if let Some(class) = equivalent_font_families(choice) {
                    if class.iter().any(|eq| {
                        target_families
                            .iter()
                            .any(|family| family.eq_ignore_ascii_case(eq))
                    }) {
                        return true;
                    }
                }
            }
        }
    }
    false
}

#[cfg(feature = "font-import")]
fn display_file_name(path: &Path) -> String {
    path.file_name()
        .and_then(|name| name.to_str())
        .filter(|name| !name.is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| path.to_string_lossy().into_owned())
}

fn is_dot_name(name: &std::ffi::OsStr) -> bool {
    name.to_str()
        .map_or_else(|| name.as_encoded_bytes().starts_with(b"."), |s| s.starts_with('.'))
}

#[cfg(all(test, feature = "font-import"))]
mod tests {
    use super::*;
    use crate::system_fonts::{
        list_system_font_families_in, load_system_font_bytes_in, system_font_path_in,
    };
    use flate2::{write::ZlibEncoder, Compression};
    use std::io::Write;

    fn build_name_table(family: &str, style: &str, ps_name: &str) -> Vec<u8> {
        let records = [(1u16, family), (2u16, style), (6u16, ps_name)];
        let mut string_data = Vec::new();
        let mut entries = Vec::new();
        for (id, text) in records {
            let offset = string_data.len() as u16;
            for unit in text.encode_utf16() {
                string_data.extend_from_slice(&unit.to_be_bytes());
            }
            let len = (string_data.len() as u16) - offset;
            entries.push((id, len, offset));
        }
        let header_len = 6 + entries.len() * 12;
        let mut table = Vec::with_capacity(header_len + string_data.len());
        table.extend_from_slice(&0u16.to_be_bytes());
        table.extend_from_slice(&(entries.len() as u16).to_be_bytes());
        table.extend_from_slice(&(header_len as u16).to_be_bytes());
        for (id, len, offset) in entries {
            table.extend_from_slice(&3u16.to_be_bytes());
            table.extend_from_slice(&1u16.to_be_bytes());
            table.extend_from_slice(&0x0409u16.to_be_bytes());
            table.extend_from_slice(&id.to_be_bytes());
            table.extend_from_slice(&len.to_be_bytes());
            table.extend_from_slice(&offset.to_be_bytes());
        }
        table.extend_from_slice(&string_data);
        table
    }

    fn build_common_tables(family: &str, weight: u16, italic: bool) -> (Vec<u8>, Vec<u8>, Vec<u8>, Vec<u8>, Vec<u8>, Vec<u8>, Vec<u8>) {
        let style = if italic { "Italic" } else { "Regular" };
        let ps_name: String = format!("{family}-{style}")
            .chars()
            .filter(|ch| ch.is_ascii_alphanumeric() || *ch == '-')
            .collect();

        let mut os2 = vec![0u8; 96];
        os2[0..2].copy_from_slice(&4u16.to_be_bytes());
        os2[4..6].copy_from_slice(&weight.to_be_bytes());
        os2[6..8].copy_from_slice(&5u16.to_be_bytes());
        let fs_selection: u16 = if italic { 0x0001 } else { 0x0040 };
        os2[62..64].copy_from_slice(&fs_selection.to_be_bytes());
        os2[64..66].copy_from_slice(&0x0041u16.to_be_bytes());
        os2[66..68].copy_from_slice(&0x0041u16.to_be_bytes());
        os2[68..70].copy_from_slice(&800i16.to_be_bytes());
        os2[70..72].copy_from_slice(&(-200i16).to_be_bytes());

        let mut cmap = Vec::new();
        cmap.extend_from_slice(&0u16.to_be_bytes());
        cmap.extend_from_slice(&1u16.to_be_bytes());
        cmap.extend_from_slice(&3u16.to_be_bytes());
        cmap.extend_from_slice(&1u16.to_be_bytes());
        cmap.extend_from_slice(&12u32.to_be_bytes());
        cmap.extend_from_slice(&4u16.to_be_bytes());
        cmap.extend_from_slice(&32u16.to_be_bytes());
        cmap.extend_from_slice(&0u16.to_be_bytes());
        cmap.extend_from_slice(&4u16.to_be_bytes());
        cmap.extend_from_slice(&4u16.to_be_bytes());
        cmap.extend_from_slice(&1u16.to_be_bytes());
        cmap.extend_from_slice(&0u16.to_be_bytes());
        cmap.extend_from_slice(&0x0041u16.to_be_bytes());
        cmap.extend_from_slice(&0xFFFFu16.to_be_bytes());
        cmap.extend_from_slice(&0u16.to_be_bytes());
        cmap.extend_from_slice(&0x0041u16.to_be_bytes());
        cmap.extend_from_slice(&0xFFFFu16.to_be_bytes());
        cmap.extend_from_slice(&(-64i16).to_be_bytes());
        cmap.extend_from_slice(&1i16.to_be_bytes());
        cmap.extend_from_slice(&0u16.to_be_bytes());
        cmap.extend_from_slice(&0u16.to_be_bytes());

        let mut head = vec![0u8; 54];
        head[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        head[12..16].copy_from_slice(&0x5F0F_3CF5u32.to_be_bytes());
        head[18..20].copy_from_slice(&1000u16.to_be_bytes());
        head[40..42].copy_from_slice(&500i16.to_be_bytes());
        head[42..44].copy_from_slice(&700i16.to_be_bytes());
        if italic {
            head[44..46].copy_from_slice(&0x0002u16.to_be_bytes());
        }
        head[46..48].copy_from_slice(&8u16.to_be_bytes());
        head[48..50].copy_from_slice(&2i16.to_be_bytes());
        head[50..52].copy_from_slice(&0i16.to_be_bytes());

        let mut hhea = vec![0u8; 36];
        hhea[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        hhea[4..6].copy_from_slice(&800i16.to_be_bytes());
        hhea[6..8].copy_from_slice(&(-200i16).to_be_bytes());
        hhea[10..12].copy_from_slice(&500u16.to_be_bytes());
        hhea[34..36].copy_from_slice(&2u16.to_be_bytes());

        let mut hmtx = Vec::new();
        for _ in 0..2 {
            hmtx.extend_from_slice(&500u16.to_be_bytes());
            hmtx.extend_from_slice(&0i16.to_be_bytes());
        }

        let mut post = vec![0u8; 32];
        post[0..4].copy_from_slice(&0x0003_0000u32.to_be_bytes());

        let name = build_name_table(family, style, &ps_name);
        (os2, cmap, head, hhea, hmtx, name, post)
    }

    fn build_minimal_ttf_tables(
        family: &str,
        weight: u16,
        italic: bool,
        with_glyph: bool,
    ) -> Vec<([u8; 4], Vec<u8>)> {
        let (os2, cmap, head, hhea, hmtx, name, post) = build_common_tables(family, weight, italic);

        let mut glyf = Vec::new();
        if with_glyph {
            glyf.extend_from_slice(&1i16.to_be_bytes());
            glyf.extend_from_slice(&0i16.to_be_bytes());
            glyf.extend_from_slice(&0i16.to_be_bytes());
            glyf.extend_from_slice(&500i16.to_be_bytes());
            glyf.extend_from_slice(&700i16.to_be_bytes());
            glyf.extend_from_slice(&2u16.to_be_bytes());
            glyf.extend_from_slice(&0u16.to_be_bytes());
            glyf.extend_from_slice(&[0x01, 0x01, 0x01]);
            glyf.extend_from_slice(&0i16.to_be_bytes());
            glyf.extend_from_slice(&500i16.to_be_bytes());
            glyf.extend_from_slice(&(-250i16).to_be_bytes());
            glyf.extend_from_slice(&0i16.to_be_bytes());
            glyf.extend_from_slice(&0i16.to_be_bytes());
            glyf.extend_from_slice(&700i16.to_be_bytes());
            while glyf.len() % 4 != 0 {
                glyf.push(0);
            }
        }

        let mut loca = Vec::new();
        loca.extend_from_slice(&0u16.to_be_bytes());
        loca.extend_from_slice(&0u16.to_be_bytes());
        loca.extend_from_slice(&((glyf.len() / 2) as u16).to_be_bytes());

        let mut maxp = vec![0u8; 32];
        maxp[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        maxp[4..6].copy_from_slice(&2u16.to_be_bytes());
        maxp[6..8].copy_from_slice(&3u16.to_be_bytes());
        maxp[8..10].copy_from_slice(&1u16.to_be_bytes());

        let mut tables = vec![
            (*b"OS/2", os2),
            (*b"cmap", cmap),
            (*b"glyf", glyf),
            (*b"head", head),
            (*b"hhea", hhea),
            (*b"hmtx", hmtx),
            (*b"loca", loca),
            (*b"maxp", maxp),
            (*b"name", name),
            (*b"post", post),
        ];
        tables.sort_by_key(|(tag, _)| *tag);
        tables
    }

    fn cff_index(items: &[&[u8]]) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(&(items.len() as u16).to_be_bytes());
        if items.is_empty() {
            return out;
        }
        out.push(2); // offSize = 2
        let mut offset: u16 = 1;
        out.extend_from_slice(&offset.to_be_bytes());
        for item in items {
            offset = offset.checked_add(item.len() as u16).unwrap();
            out.extend_from_slice(&offset.to_be_bytes());
        }
        for item in items {
            out.extend_from_slice(item);
        }
        out
    }

    fn cff_encode_int(value: i32) -> Vec<u8> {
        if (-107..=107).contains(&value) {
            vec![(value + 139) as u8]
        } else if (108..=1131).contains(&value) {
            let v = value - 108;
            vec![((v >> 8) + 247) as u8, (v & 0xff) as u8]
        } else {
            let mut out = vec![29];
            out.extend_from_slice(&value.to_be_bytes());
            out
        }
    }

    fn build_minimal_cff_table() -> Vec<u8> {
        let header = [1u8, 0, 4, 1];
        let name_index = cff_index(&[b"MinOTF"]);
        let string_index = cff_index(&[]);
        let global_subr_index = cff_index(&[]);

        // CharString 0: empty endchar
        let cs0 = vec![14u8];
        // CharString 1: triangle rmoveto(0,0) rlineto(100,0) rlineto(-50,100) endchar
        let mut cs1 = Vec::new();
        cs1.extend_from_slice(&cff_encode_int(0));
        cs1.extend_from_slice(&cff_encode_int(0));
        cs1.push(21); // rmoveto
        cs1.extend_from_slice(&cff_encode_int(100));
        cs1.extend_from_slice(&cff_encode_int(0));
        cs1.push(5); // rlineto
        cs1.extend_from_slice(&cff_encode_int(-50));
        cs1.extend_from_slice(&cff_encode_int(100));
        cs1.push(5); // rlineto
        cs1.push(14); // endchar
        let charstrings_index = cff_index(&[&cs0, &cs1]);

        let private_dict = vec![139u8, 20]; // defaultWidthX = 0
        // Charset format 0 for 2 glyphs (glyph 1 -> SID 1)
        let charset = [0u8, 0, 1];

        // Build Top DICT with fixed 5-byte int offsets so offsets don't shift.
        let make_top_dict = |charset_off: i32, charstrings_off: i32, private_off: i32| {
            let mut dict = Vec::new();
            dict.push(29);
            dict.extend_from_slice(&charset_off.to_be_bytes());
            dict.push(15); // charset
            dict.push(29);
            dict.extend_from_slice(&charstrings_off.to_be_bytes());
            dict.push(17); // CharStrings
            dict.push(29);
            dict.extend_from_slice(&(private_dict.len() as i32).to_be_bytes());
            dict.push(29);
            dict.extend_from_slice(&private_off.to_be_bytes());
            dict.push(18); // Private
            dict
        };

        let dummy_top = cff_index(&[&make_top_dict(0, 0, 0)]);
        let charset_off =
            (header.len() + name_index.len() + dummy_top.len() + string_index.len() + global_subr_index.len())
                as i32;
        let charstrings_off = charset_off + charset.len() as i32;
        let private_off = charstrings_off + charstrings_index.len() as i32;
        let top_index = cff_index(&[&make_top_dict(charset_off, charstrings_off, private_off)]);

        let mut cff = Vec::new();
        cff.extend_from_slice(&header);
        cff.extend_from_slice(&name_index);
        cff.extend_from_slice(&top_index);
        cff.extend_from_slice(&string_index);
        cff.extend_from_slice(&global_subr_index);
        cff.extend_from_slice(&charset);
        cff.extend_from_slice(&charstrings_index);
        cff.extend_from_slice(&private_dict);
        cff
    }

    fn build_minimal_otf_tables(family: &str, weight: u16, italic: bool) -> Vec<([u8; 4], Vec<u8>)> {
        let (os2, cmap, head, hhea, hmtx, name, post) = build_common_tables(family, weight, italic);
        let mut maxp = vec![0u8; 6];
        maxp[0..4].copy_from_slice(&0x0000_5000u32.to_be_bytes());
        maxp[4..6].copy_from_slice(&2u16.to_be_bytes());
        let cff = build_minimal_cff_table();
        let mut tables = vec![
            (*b"CFF ", cff),
            (*b"OS/2", os2),
            (*b"cmap", cmap),
            (*b"head", head),
            (*b"hhea", hhea),
            (*b"hmtx", hmtx),
            (*b"maxp", maxp),
            (*b"name", name),
            (*b"post", post),
        ];
        tables.sort_by_key(|(tag, _)| *tag);
        tables
    }

    fn pack_sfnt(flavor: [u8; 4], tables: &[([u8; 4], Vec<u8>)]) -> Vec<u8> {
        let count = tables.len() as u16;
        let selector = (u16::BITS - 1 - count.leading_zeros()) as u16;
        let search_range = (1u16 << selector) * 16;
        let range_shift = count * 16 - search_range;
        let mut font = Vec::new();
        font.extend_from_slice(&flavor);
        font.extend_from_slice(&count.to_be_bytes());
        font.extend_from_slice(&search_range.to_be_bytes());
        font.extend_from_slice(&selector.to_be_bytes());
        font.extend_from_slice(&range_shift.to_be_bytes());
        let dir_start = font.len();
        font.resize(dir_start + tables.len() * 16, 0);
        for (idx, (tag, data)) in tables.iter().enumerate() {
            let offset = font.len();
            font.extend_from_slice(data);
            while font.len() % 4 != 0 {
                font.push(0);
            }
            let entry = dir_start + idx * 16;
            font[entry..entry + 4].copy_from_slice(tag);
            font[entry + 4..entry + 8].copy_from_slice(&sfnt_checksum(data).to_be_bytes());
            font[entry + 8..entry + 12].copy_from_slice(&(offset as u32).to_be_bytes());
            font[entry + 12..entry + 16].copy_from_slice(&(data.len() as u32).to_be_bytes());
        }
        fix_sfnt_head_checksum(&mut font);
        font
    }

    fn build_minimal_ttf(family: &str, weight: u16, italic: bool) -> Vec<u8> {
        pack_sfnt(
            *b"\x00\x01\x00\x00",
            &build_minimal_ttf_tables(family, weight, italic, true),
        )
    }

    fn build_minimal_ttf_no_glyphs(family: &str) -> Vec<u8> {
        pack_sfnt(
            *b"\x00\x01\x00\x00",
            &build_minimal_ttf_tables(family, 400, false, false),
        )
    }

    fn build_minimal_otf(family: &str, weight: u16, italic: bool) -> Vec<u8> {
        pack_sfnt(*b"OTTO", &build_minimal_otf_tables(family, weight, italic))
    }

    fn build_collection(faces: &[([u8; 4], Vec<([u8; 4], Vec<u8>)>)]) -> Vec<u8> {
        let mut ttc = Vec::new();
        ttc.extend_from_slice(b"ttcf");
        ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        ttc.extend_from_slice(&(faces.len() as u32).to_be_bytes());
        let offsets_pos = ttc.len();
        ttc.resize(offsets_pos + faces.len() * 4, 0);
        let mut dir_starts = Vec::new();
        for (i, (flavor, tables)) in faces.iter().enumerate() {
            let face_offset = ttc.len() as u32;
            ttc[offsets_pos + i * 4..offsets_pos + (i + 1) * 4]
                .copy_from_slice(&face_offset.to_be_bytes());
            let count = tables.len() as u16;
            let selector = (u16::BITS - 1 - count.leading_zeros()) as u16;
            let search_range = (1u16 << selector) * 16;
            let range_shift = count * 16 - search_range;
            ttc.extend_from_slice(flavor);
            ttc.extend_from_slice(&count.to_be_bytes());
            ttc.extend_from_slice(&search_range.to_be_bytes());
            ttc.extend_from_slice(&selector.to_be_bytes());
            ttc.extend_from_slice(&range_shift.to_be_bytes());
            let dir_start = ttc.len();
            dir_starts.push(dir_start);
            ttc.resize(dir_start + tables.len() * 16, 0);
        }
        for (face_idx, (_, tables)) in faces.iter().enumerate() {
            let dir_start = dir_starts[face_idx];
            for (table_idx, (tag, data)) in tables.iter().enumerate() {
                let offset = ttc.len();
                ttc.extend_from_slice(data);
                while ttc.len() % 4 != 0 {
                    ttc.push(0);
                }
                let entry = dir_start + table_idx * 16;
                ttc[entry..entry + 4].copy_from_slice(tag);
                ttc[entry + 4..entry + 8].copy_from_slice(&sfnt_checksum(data).to_be_bytes());
                ttc[entry + 8..entry + 12].copy_from_slice(&(offset as u32).to_be_bytes());
                ttc[entry + 12..entry + 16].copy_from_slice(&(data.len() as u32).to_be_bytes());
            }
        }
        ttc
    }

    fn encode_woff1_from_sfnt(sfnt: &[u8]) -> Vec<u8> {
        let flavor = &sfnt[0..4];
        let num_tables = u16::from_be_bytes([sfnt[4], sfnt[5]]) as usize;
        let mut compressed_tables = Vec::new();
        for idx in 0..num_tables {
            let entry = &sfnt[12 + idx * 16..12 + (idx + 1) * 16];
            let tag = [entry[0], entry[1], entry[2], entry[3]];
            let checksum = u32::from_be_bytes([entry[4], entry[5], entry[6], entry[7]]);
            let offset = u32::from_be_bytes([entry[8], entry[9], entry[10], entry[11]]) as usize;
            let orig_len = u32::from_be_bytes([entry[12], entry[13], entry[14], entry[15]]) as usize;
            let orig = &sfnt[offset..offset + orig_len];
            let mut enc = ZlibEncoder::new(Vec::new(), Compression::default());
            enc.write_all(orig).unwrap();
            let comp = enc.finish().unwrap();
            let stored = if comp.len() < orig.len() {
                comp
            } else {
                orig.to_vec()
            };
            compressed_tables.push((tag, checksum, orig_len as u32, stored));
        }
        let mut woff = vec![0u8; 44 + num_tables * 20];
        woff[0..4].copy_from_slice(b"wOFF");
        woff[4..8].copy_from_slice(flavor);
        woff[12..14].copy_from_slice(&(num_tables as u16).to_be_bytes());
        woff[16..20].copy_from_slice(&(sfnt.len() as u32).to_be_bytes());
        woff[20..22].copy_from_slice(&1u16.to_be_bytes());
        for (idx, (tag, checksum, orig_len, data)) in compressed_tables.into_iter().enumerate() {
            let offset = woff.len() as u32;
            let comp_len = data.len() as u32;
            woff.extend_from_slice(&data);
            while woff.len() % 4 != 0 {
                woff.push(0);
            }
            let pos = 44 + idx * 20;
            woff[pos..pos + 4].copy_from_slice(&tag);
            woff[pos + 4..pos + 8].copy_from_slice(&offset.to_be_bytes());
            woff[pos + 8..pos + 12].copy_from_slice(&comp_len.to_be_bytes());
            woff[pos + 12..pos + 16].copy_from_slice(&orig_len.to_be_bytes());
            woff[pos + 16..pos + 20].copy_from_slice(&checksum.to_be_bytes());
        }
        let total_len = woff.len() as u32;
        woff[8..12].copy_from_slice(&total_len.to_be_bytes());
        woff
    }

    fn encode_uint_base128(mut value: u32, out: &mut Vec<u8>) {
        let mut parts = [0u8; 5];
        let mut len = 0;
        loop {
            parts[len] = (value & 0x7f) as u8;
            value >>= 7;
            len += 1;
            if value == 0 {
                break;
            }
        }
        for i in (0..len).rev() {
            let byte = if i == 0 { parts[i] } else { parts[i] | 0x80 };
            out.push(byte);
        }
    }

    struct BitWriter {
        bytes: Vec<u8>,
        cur: u8,
        bits: u8,
    }

    impl BitWriter {
        fn new() -> Self {
            Self {
                bytes: Vec::new(),
                cur: 0,
                bits: 0,
            }
        }
        fn push_bits(&mut self, value: u32, count: u8) {
            for i in 0..count {
                let bit = ((value >> i) & 1) as u8;
                self.cur |= bit << self.bits;
                self.bits += 1;
                if self.bits == 8 {
                    self.bytes.push(self.cur);
                    self.cur = 0;
                    self.bits = 0;
                }
            }
        }
        fn align_byte(&mut self) {
            if self.bits > 0 {
                self.bytes.push(self.cur);
                self.cur = 0;
                self.bits = 0;
            }
        }
        fn finish(mut self) -> Vec<u8> {
            self.align_byte();
            self.bytes
        }
    }

    /// Encode arbitrary bytes as a valid RFC 7932 uncompressed Brotli stream.
    fn encode_uncompressed_brotli(data: &[u8]) -> Vec<u8> {
        let mut writer = BitWriter::new();
        writer.push_bits(0, 1); // WBITS = 16
        for chunk in data.chunks(65536) {
            writer.push_bits(0, 1); // ISLAST = 0
            writer.push_bits(0, 2); // MNIBBLES = 4
            writer.push_bits((chunk.len() - 1) as u32, 16); // MLEN - 1
            writer.push_bits(1, 1); // ISUNCOMPRESSED = 1
            writer.align_byte();
            writer.bytes.extend_from_slice(chunk);
        }
        writer.push_bits(1, 1); // ISLAST = 1
        writer.push_bits(1, 1); // ISLASTEMPTY = 1
        writer.finish()
    }

    /// Encode a tiny (~20 byte) valid RFC 7932 Brotli stream that decompresses to
    /// `repeat_chunks * (1 << 20)` bytes (1 MiB per chunk) using LZ77 distance=1 copy.
    fn encode_brotli_bomb(megabytes: usize) -> Vec<u8> {
        let mut w = BitWriter::new();
        w.push_bits(0, 1); // WBITS = 16
        for _ in 0..megabytes {
            // Emit one 1 MiB compressed meta-block: 1 literal ('A') + 1 copy of 1 MiB - 1 bytes at dist=1.
            // MLEN = 1_048_576 -> MLEN - 1 = 0xFFFFF (20 bits -> MNIBBLES = 5 -> bits 01)
            let mlen: u32 = 1 << 20;
            w.push_bits(0, 1); // ISLAST = 0
            w.push_bits(1, 2); // MNIBBLES = 5
            w.push_bits(mlen - 1, 20);
            w.push_bits(0, 1); // ISUNCOMPRESSED = 0
            // NBLTYPESL = 1 (bit 0), NBLTYPESI = 1 (bit 0), NBLTYPESD = 1 (bit 0)
            w.push_bits(0, 1);
            w.push_bits(0, 1);
            w.push_bits(0, 1);
            // NPOSTFIX = 0 (2 bits), NDIRECT = 0 (4 bits)
            w.push_bits(0, 2);
            w.push_bits(0, 4);
            // Literal context mode = 0 (2 bits)
            w.push_bits(0, 2);
            // NTREESL = 1 (bit 0), NTREESD = 1 (bit 0)
            w.push_bits(0, 1);
            w.push_bits(0, 1);
            // Literal prefix code: simple 1-symbol tree (HSKIP=1 -> 2 bits `01`, NSYM=1 -> 2 bits `00`, sym=b'A' -> 8 bits)
            w.push_bits(1, 2);
            w.push_bits(0, 2);
            w.push_bits(b'A' as u32, 8);
            // Insert-and-copy prefix code: simple 1-symbol tree.
            // Symbol 191 = insert_code=1 (insert 1 literal), copy_code=23 (base 2118 + 24 extra bits).
            // Check RFC 7932 Table 4: symbols 128..191 have insert_code 0..7 (groups of 8), copy_code 16..23:
            // Actually symbols 128..191: row = (sym - 128) / 8 (insert 0..7), col = (sym - 128) % 8 (copy 16..23) ->
            // insert_code=1, copy_code=23 is sym = 128 + 1*8 + 7 = 143! (Uses explicit distance code, since < 128 is implicit dist 0).
            // Wait: RFC 7932 section 5:
            //   0..63:   insert 0..7,  copy 0..7,  implicit dist 0
            //   64..127: insert 0..7,  copy 8..15, implicit dist 0
            //   128..191: insert 0..7, copy 0..7,  explicit dist
            //   192..255: insert 0..7, copy 8..15, explicit dist
            //   256..319: insert 8..15, copy 0..7, explicit dist
            //   320..383: insert 8..15, copy 8..15, explicit dist
            //   384..447: insert 0..7, copy 16..23, explicit dist -> insert=1, copy=23 => 384 + 1*8 + 7 = 399!
            // With 10-bit symbol alphabet (704 symbols -> 10 bits for simple tree):
            w.push_bits(1, 2);
            w.push_bits(0, 2);
            w.push_bits(399, 10);
            // Distance prefix code: simple 1-symbol tree. Symbol 16 = distance 1 (0 extra bits when NPOSTFIX=0, NDIRECT=0 -> sym 16 = dist 1? Wait: sym 0..15 are ring buffer; sym 16 has ndistbits=1, offset=1 -> dist=1+bit! Even simpler: sym 4 = last_dist - 1, wait initial ring buffer is [4,11,15,16], so sym 16 with extra bit 0 gives distance = 1!).
            // Alphabet size for distances = 16 + NDIRECT + (48 << NPOSTFIX) = 64 -> 6 bits!
            w.push_bits(1, 2);
            w.push_bits(0, 2);
            w.push_bits(16, 6);
            // Now emit the command:
            // - Insert-and-copy code (0 bits, 1-symbol tree), insert extra (0 bits for insert=1),
            // - Copy extra (24 bits for copy_code=23, base=2118): we need copy_len = mlen - 1 = 1_048_575 => extra = 1_048_575 - 2118 = 1_046_457
            w.push_bits((mlen - 1) - 2118, 24);
            // - 1 literal (0 bits, 1-symbol tree)
            // - Distance code (0 bits, 1-symbol tree), 1 extra bit = 0 -> distance = 1!
            w.push_bits(0, 1);
        }
        w.push_bits(1, 1); // ISLAST = 1
        w.push_bits(1, 1); // ISLASTEMPTY = 1
        w.finish()
    }

    fn known_woff2_tag_index(tag: &[u8; 4]) -> Option<u8> {
        match tag {
            b"cmap" => Some(0),
            b"head" => Some(1),
            b"hhea" => Some(2),
            b"hmtx" => Some(3),
            b"maxp" => Some(4),
            b"name" => Some(5),
            b"OS/2" => Some(6),
            b"post" => Some(7),
            b"glyf" => Some(10),
            b"loca" => Some(11),
            b"CFF " => Some(13),
            _ => None,
        }
    }

    /// Encode a single-face SFNT as a valid WOFF2 using null transforms and uncompressed Brotli.
    fn encode_woff2_from_sfnt(sfnt: &[u8]) -> Vec<u8> {
        let flavor = &sfnt[0..4];
        let num_tables = u16::from_be_bytes([sfnt[4], sfnt[5]]) as usize;
        let mut dir = Vec::new();
        let mut stream = Vec::new();
        for idx in 0..num_tables {
            let entry = &sfnt[12 + idx * 16..12 + (idx + 1) * 16];
            let tag = [entry[0], entry[1], entry[2], entry[3]];
            let offset = u32::from_be_bytes([entry[8], entry[9], entry[10], entry[11]]) as usize;
            let orig_len = u32::from_be_bytes([entry[12], entry[13], entry[14], entry[15]]) as usize;
            let table_bytes = &sfnt[offset..offset + orig_len];
            let transform = if &tag == b"glyf" || &tag == b"loca" {
                3u8 << 6 // null transform for glyf/loca
            } else {
                0u8
            };
            if let Some(known) = known_woff2_tag_index(&tag) {
                dir.push(transform | known);
            } else {
                dir.push(transform | 63);
                dir.extend_from_slice(&tag);
            }
            encode_uint_base128(orig_len as u32, &mut dir);
            stream.extend_from_slice(table_bytes);
        }
        let compressed = encode_uncompressed_brotli(&stream);
        let mut woff2 = vec![0u8; 48];
        woff2[0..4].copy_from_slice(b"wOF2");
        woff2[4..8].copy_from_slice(flavor);
        woff2[12..14].copy_from_slice(&(num_tables as u16).to_be_bytes());
        woff2[16..20].copy_from_slice(&(sfnt.len() as u32).to_be_bytes());
        woff2[20..24].copy_from_slice(&(compressed.len() as u32).to_be_bytes());
        woff2[24..26].copy_from_slice(&1u16.to_be_bytes());
        woff2.extend_from_slice(&dir);
        woff2.extend_from_slice(&compressed);
        while woff2.len() % 4 != 0 {
            woff2.push(0);
        }
        let total_len = woff2.len() as u32;
        woff2[8..12].copy_from_slice(&total_len.to_be_bytes());
        woff2
    }

    #[test]
    fn imports_all_six_formats_by_content_ignoring_wrong_file_names() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");

        let ttf = build_minimal_ttf("FmtTTF", 400, false);
        let otf = build_minimal_otf("FmtOTF", 400, false);
        let ttc = build_collection(&[
            (*b"\x00\x01\x00\x00", build_minimal_ttf_tables("FmtTTC", 400, false, true)),
        ]);
        let otc = build_collection(&[
            (*b"OTTO", build_minimal_otf_tables("FmtOTC", 400, false)),
        ]);
        let woff1 = encode_woff1_from_sfnt(&build_minimal_ttf("FmtWOFF1", 400, false));
        let woff2 = encode_woff2_from_sfnt(&build_minimal_ttf("FmtWOFF2", 400, false));

        // Deliberately give every file a wrong extension so content magic decides.
        let inputs = [
            ("wrong_ttf.txt", ttf, "ttf"),
            ("wrong_otf.bin", otf, "otf"),
            ("wrong_ttc.woff2", ttc, "ttc"),
            ("wrong_otc.dat", otc, "otc"),
            ("wrong_woff1.jpg", woff1, "ttf"),
            ("wrong_woff2.png", woff2, "ttf"),
        ];
        let mut paths = Vec::new();
        for (name, bytes, _) in &inputs {
            let p = src.join(name);
            fs::write(&p, bytes).unwrap();
            paths.push(p);
        }

        // Also import the repository's bundled icon font (raw + WOFF1 + WOFF2).
        let repo_font = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
            .join("../../flutter_app/assets/fonts/keytao_icons.ttf");
        if repo_font.is_file() {
            let repo_bytes = fs::read(&repo_font).unwrap();
            let w1_path = src.join("icons_as_woff1.bin");
            let w2_path = src.join("icons_as_woff2.bin");
            fs::write(&w1_path, encode_woff1_from_sfnt(&repo_bytes)).unwrap();
            fs::write(&w2_path, encode_woff2_from_sfnt(&repo_bytes)).unwrap();
            paths.push(w1_path);
            paths.push(w2_path);
        }

        let result = import_fonts_at(&theme_path, &paths, || Ok(())).unwrap();
        assert!(result.failed.is_empty(), "unexpected failures: {:?}", result.failed);
        for expected in ["FmtTTF", "FmtOTF", "FmtTTC", "FmtOTC", "FmtWOFF1", "FmtWOFF2"] {
            assert!(
                result.imported.iter().any(|f| f == expected),
                "missing {expected} in {:?}",
                result.imported
            );
        }

        let fonts_dir = user_fonts_dir(&theme_path);
        let stored: Vec<PathBuf> = fs::read_dir(&fonts_dir)
            .unwrap()
            .map(|e| e.unwrap().path())
            .collect();
        assert!(stored.len() >= 6);
        for file in &stored {
            let stem = file.file_stem().unwrap().to_str().unwrap();
            assert_eq!(stem.len(), 16, "filename must be 16 hex chars: {file:?}");
            assert!(stem.chars().all(|c| c.is_ascii_hexdigit()));
            let ext = file.extension().unwrap().to_str().unwrap();
            assert!(matches!(ext, "ttf" | "otf" | "ttc" | "otc"), "unexpected ext: {ext}");
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let mode = fs::metadata(file).unwrap().permissions().mode() & 0o777;
                assert_eq!(mode, 0o600, "font file must be 0600 on Unix: {file:?}");
            }
            let data = fs::read(file).unwrap();
            Face::parse(&data, 0).expect("stored file must parse as valid sfnt");
        }
    }

    #[test]
    fn rejects_broken_and_truncated_files_for_every_format_and_non_fonts() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");

        let valid_ttf = build_minimal_ttf("GoodBatchFont", 400, false);
        let valid_otf = build_minimal_otf("BrokenOTF", 400, false);
        let valid_ttc = build_collection(&[
            (*b"\x00\x01\x00\x00", build_minimal_ttf_tables("BrokenTTC", 400, false, true)),
        ]);
        let valid_otc = build_collection(&[
            (*b"OTTO", build_minimal_otf_tables("BrokenOTC", 400, false)),
        ]);
        let valid_woff1 = encode_woff1_from_sfnt(&valid_ttf);
        let valid_woff2 = encode_woff2_from_sfnt(&valid_ttf);

        let mut cases: Vec<(&str, Vec<u8>, &str)> = Vec::new();
        for (label, valid) in [
            ("ttf", &valid_ttf),
            ("otf", &valid_otf),
            ("ttc", &valid_ttc),
            ("otc", &valid_otc),
            ("woff1", &valid_woff1),
            ("woff2", &valid_woff2),
        ] {
            let cut = valid[..valid.len() / 2].to_vec();
            let mut broken = valid[..4].to_vec();
            broken.extend_from_slice(&[0xFF; 64]);
            cases.push((Box::leak(format!("cut_{label}.font").into_boxed_str()), cut, REASON_CORRUPT));
            cases.push((
                Box::leak(format!("broken_{label}.font").into_boxed_str()),
                broken,
                REASON_CORRUPT,
            ));
        }

        cases.push(("not_a_font.ttf", b"hello world not a font".to_vec(), REASON_NOT_A_FONT));
        cases.push(("type1.pfb", b"%!PS-AdobeFont-1.0: Foo".to_vec(), REASON_UNSUPPORTED_FORMAT));
        cases.push(("bdf.bdf", b"STARTFONT 2.1\nFONT foo\n".to_vec(), REASON_UNSUPPORTED_FORMAT));
        cases.push(("empty_glyphs.ttf", build_minimal_ttf_no_glyphs("NoGlyphs"), REASON_NO_GLYPHS));

        let good_path = src.join("good.ttf");
        fs::write(&good_path, &valid_ttf).unwrap();

        let mut paths = vec![good_path];
        for (name, bytes, _) in &cases {
            let p = src.join(name);
            fs::write(&p, bytes).unwrap();
            paths.push(p);
        }
        let missing_path = src.join("does_not_exist.ttf");
        paths.push(missing_path);

        let result = import_fonts_at(&theme_path, &paths, || Ok(())).unwrap();
        // One bad file must not stop the good one.
        assert_eq!(result.imported, vec!["GoodBatchFont".to_owned()]);
        assert_eq!(result.failed.len(), cases.len() + 1);

        for (name, _, expected_reason) in &cases {
            let failure = result
                .failed
                .iter()
                .find(|f| f.file_name == *name)
                .unwrap_or_else(|| panic!("missing failure for {name}: {:?}", result.failed));
            assert_eq!(failure.reason, *expected_reason, "wrong reason for {name}");
        }
        let missing_failure = result
            .failed
            .iter()
            .find(|f| f.file_name == "does_not_exist.ttf")
            .unwrap();
        assert_eq!(missing_failure.reason, REASON_READ_FAILED);
    }

    #[test]
    fn rejects_woff2_decompression_bomb_and_declared_oversize_without_oom() {
        // First prove our 105 MiB Brotli bomb is genuinely a tiny valid Brotli stream.
        let bomb_stream = encode_brotli_bomb(105);
        assert!(
            bomb_stream.len() < 4096,
            "bomb stream should be tiny, got {} bytes",
            bomb_stream.len()
        );
        {
            // Read the first 64 bytes from the bomb to prove it really decompresses to 'A's.
            let mut probe = brotli_decompressor::Decompressor::new(bomb_stream.as_slice(), 4096);
            let mut sample = [0u8; 64];
            probe.read_exact(&mut sample).unwrap();
            assert_eq!(sample, [b'A'; 64]);
        }

        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");

        // 1) WOFF2 declaring totalSfntSize = 200 MiB -> REASON_TOO_LARGE immediately.
        let mut declared_oversize_woff2 = encode_woff2_from_sfnt(&build_minimal_ttf("Big", 400, false));
        declared_oversize_woff2[16..20]
            .copy_from_slice(&((200 * 1024 * 1024) as u32).to_be_bytes());
        let p1 = src.join("declared_big.woff2");
        fs::write(&p1, &declared_oversize_woff2).unwrap();

        // 2) WOFF1 declaring totalSfntSize = 200 MiB -> REASON_TOO_LARGE immediately.
        let mut declared_oversize_woff1 = encode_woff1_from_sfnt(&build_minimal_ttf("Big1", 400, false));
        declared_oversize_woff1[16..20]
            .copy_from_slice(&((200 * 1024 * 1024) as u32).to_be_bytes());
        let p2 = src.join("declared_big.woff");
        fs::write(&p2, &declared_oversize_woff1).unwrap();

        // 3) WOFF2 bomb: small declared size (1000), but actual Brotli stream expands to 105 MiB!
        let mut bomb_dir = Vec::new();
        bomb_dir.push(1); // head table (index 1, transform 0)
        encode_uint_base128(1000, &mut bomb_dir);
        let mut bomb_woff2 = vec![0u8; 48];
        bomb_woff2[0..4].copy_from_slice(b"wOF2");
        bomb_woff2[4..8].copy_from_slice(b"\x00\x01\x00\x00");
        bomb_woff2[12..14].copy_from_slice(&1u16.to_be_bytes());
        bomb_woff2[16..20].copy_from_slice(&1028u32.to_be_bytes());
        bomb_woff2[20..24].copy_from_slice(&(bomb_stream.len() as u32).to_be_bytes());
        bomb_woff2[24..26].copy_from_slice(&1u16.to_be_bytes());
        bomb_woff2.extend_from_slice(&bomb_dir);
        bomb_woff2.extend_from_slice(&bomb_stream);
        while bomb_woff2.len() % 4 != 0 {
            bomb_woff2.push(0);
        }
        let len = bomb_woff2.len() as u32;
        bomb_woff2[8..12].copy_from_slice(&len.to_be_bytes());
        let p3 = src.join("bomb.woff2");
        fs::write(&p3, &bomb_woff2).unwrap();

        let result = import_fonts_at(&theme_path, &[p1, p2, p3], || Ok(())).unwrap();
        assert!(result.imported.is_empty());
        assert_eq!(result.failed.len(), 3);
        assert_eq!(result.failed[0].reason, REASON_TOO_LARGE);
        assert_eq!(result.failed[1].reason, REASON_TOO_LARGE);
        assert!(
            matches!(
                result.failed[2].reason.as_str(),
                REASON_TOO_LARGE | REASON_CORRUPT
            ),
            "unexpected bomb reason: {:?}",
            result.failed[2]
        );
    }

    #[test]
    fn ttc_with_two_families_lists_both_and_previews_standalone_faces() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);

        let ttc = build_collection(&[
            (*b"\x00\x01\x00\x00", build_minimal_ttf_tables("AlphaOnlyLatin", 400, false, true)),
            (*b"\x00\x01\x00\x00", build_minimal_ttf_tables("BetaOnlyLatin", 700, false, true)),
        ]);
        let ttc_path = src.join("pair.ttc");
        fs::write(&ttc_path, &ttc).unwrap();

        let result = import_fonts_at(&theme_path, &[ttc_path], || Ok(())).unwrap();
        assert!(result.failed.is_empty());
        assert_eq!(result.imported, vec!["AlphaOnlyLatin", "BetaOnlyLatin"]);

        // Imported families appear in picker even without Chinese glyphs.
        let list = list_system_font_families_in(Some(&fonts_dir)).unwrap();
        let alpha = list.iter().find(|f| f.family == "AlphaOnlyLatin").unwrap();
        let beta = list.iter().find(|f| f.family == "BetaOnlyLatin").unwrap();
        assert!(alpha.imported);
        assert!(beta.imported);
        assert_eq!(alpha.weights, vec!["regular"]);
        assert_eq!(beta.weights, vec!["bold"]);

        // Path and preview bytes work for both faces in the collection.
        let alpha_path = system_font_path_in(Some(&fonts_dir), "AlphaOnlyLatin").unwrap();
        let beta_path = system_font_path_in(Some(&fonts_dir), "BetaOnlyLatin").unwrap();
        assert_eq!(alpha_path, beta_path);
        assert!(alpha_path.ends_with(".ttc"));

        let alpha_bytes = load_system_font_bytes_in(Some(&fonts_dir), "AlphaOnlyLatin".into()).unwrap();
        let beta_bytes = load_system_font_bytes_in(Some(&fonts_dir), "BetaOnlyLatin".into()).unwrap();
        assert!(ttf_parser::fonts_in_collection(&alpha_bytes).is_none());
        assert!(ttf_parser::fonts_in_collection(&beta_bytes).is_none());
        let alpha_face = Face::parse(&alpha_bytes, 0).unwrap();
        let beta_face = Face::parse(&beta_bytes, 0).unwrap();
        assert_eq!(extract_face_families(&alpha_face).unwrap().0, "AlphaOnlyLatin");
        assert_eq!(extract_face_families(&beta_face).unwrap().0, "BetaOnlyLatin");
    }

    #[test]
    fn importing_same_file_twice_is_idempotent_and_merges_multiple_weights() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);

        let light = build_minimal_ttf("DualWeight", 300, false);
        let bold = build_minimal_ttf("DualWeight", 700, false);
        let p_light_1 = src.join("light_1.ttf");
        let p_light_2 = src.join("light_copy.ttf");
        let p_bold = src.join("bold.ttf");
        fs::write(&p_light_1, &light).unwrap();
        fs::write(&p_light_2, &light).unwrap();
        fs::write(&p_bold, &bold).unwrap();

        let first = import_fonts_at(&theme_path, &[p_light_1, p_light_2], || Ok(())).unwrap();
        assert!(first.failed.is_empty());
        assert_eq!(first.imported, vec!["DualWeight"]);
        assert_eq!(fs::read_dir(&fonts_dir).unwrap().count(), 1);

        let second = import_fonts_at(&theme_path, &[p_bold], || Ok(())).unwrap();
        assert!(second.failed.is_empty());
        assert_eq!(second.imported, vec!["DualWeight"]);
        assert_eq!(fs::read_dir(&fonts_dir).unwrap().count(), 2);

        let list = list_system_font_families_in(Some(&fonts_dir)).unwrap();
        let matches: Vec<_> = list.iter().filter(|f| f.family == "DualWeight").collect();
        assert_eq!(matches.len(), 1);
        assert!(matches[0].imported);
        assert_eq!(matches[0].weights, vec!["light", "bold"]);
    }

    #[test]
    fn imported_family_deduplicates_system_family_and_marks_imported() {
        let system_only = list_system_font_families_in(None).unwrap();
        let Some(existing) = system_only.iter().find(|f| !f.imported) else {
            return;
        };

        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);

        let custom = src.join("override.ttf");
        fs::write(&custom, build_minimal_ttf(&existing.family, 400, false)).unwrap();
        let imported = import_fonts_at(&theme_path, &[custom], || Ok(())).unwrap();
        assert!(imported.failed.is_empty());

        let merged = list_system_font_families_in(Some(&fonts_dir)).unwrap();
        let hits: Vec<_> = merged
            .iter()
            .filter(|f| f.family.eq_ignore_ascii_case(&existing.family))
            .collect();
        assert_eq!(hits.len(), 1, "family must appear once when in both system and imported");
        assert!(hits[0].imported);
        let path = system_font_path_in(Some(&fonts_dir), &existing.family).unwrap();
        assert!(
            Path::new(&path).starts_with(&fonts_dir),
            "path must point to imported font, got {path}"
        );
    }

    #[test]
    fn delete_while_in_use_writes_reload_stamp_and_trashes_locked_files() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);
        fs::write(&theme_path, "font:\n  family: \"ActiveThemeFont\"\n").unwrap();

        let active_src = src.join("active.ttf");
        let unused_src = src.join("unused.ttf");
        fs::write(&active_src, build_minimal_ttf("ActiveThemeFont", 400, false)).unwrap();
        fs::write(&unused_src, build_minimal_ttf("UnusedFont", 400, false)).unwrap();

        // Importing an unused font does NOT write the reload stamp.
        let mut stamps = 0usize;
        import_fonts_at(&theme_path, &[unused_src], || {
            stamps += 1;
            Ok(())
        })
        .unwrap();
        assert_eq!(stamps, 0);

        // Importing the family used by the current theme writes the reload stamp.
        import_fonts_at(&theme_path, &[active_src], || {
            stamps += 1;
            Ok(())
        })
        .unwrap();
        assert_eq!(stamps, 1);

        let before_delete = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            before_delete.font.effective_family.as_deref(),
            Some("ActiveThemeFont")
        );
        assert!(before_delete.font.effective_file.is_some());

        // Simulate Windows file-in-use lock where fs::remove_file fails with PermissionDenied.
        delete_imported_font_with_remover(
            &theme_path,
            "ActiveThemeFont",
            |_| Err(io::Error::new(io::ErrorKind::PermissionDenied, "mapped in use")),
            || {
                stamps += 1;
                Ok(())
            },
        )
        .unwrap();
        assert_eq!(stamps, 2, "deleting active theme font must write reload stamp");

        // File was renamed to .trash-* so it is immediately invisible to resolver and picker.
        let trashed: Vec<_> = fs::read_dir(&fonts_dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .filter(|name| name.starts_with(TRASH_PREFIX))
            .collect();
        assert_eq!(trashed.len(), 1);

        let after_delete = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(after_delete.font.effective_family, None);
        assert_eq!(after_delete.font.effective_file, None);

        let list = list_system_font_families_in(Some(&fonts_dir)).unwrap();
        assert!(!list.iter().any(|f| f.family == "ActiveThemeFont"));
        assert!(list.iter().any(|f| f.family == "UnusedFont"));

        // Next delete/import/startup cleans .trash-*.
        delete_imported_font_at(&theme_path, "UnusedFont", || {
            stamps += 1;
            Ok(())
        })
        .unwrap();
        assert_eq!(stamps, 2, "deleting unused font must not write reload stamp");
        assert_eq!(fs::read_dir(&fonts_dir).unwrap().count(), 0);
    }

    #[test]
    fn mutated_woff1_and_woff2_variants_never_panic() {
        let base_ttf = build_minimal_ttf("MutateTarget", 400, false);
        let base_woff1 = encode_woff1_from_sfnt(&base_ttf);
        let base_woff2 = encode_woff2_from_sfnt(&base_ttf);

        let mut seed: u64 = 0x5EED_F047_2026_1228;
        let mut next_u64 = || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };

        for (label, base) in [("woff1", &base_woff1), ("woff2", &base_woff2)] {
            // 100 cuts across the entire file length + 250 bit-flipped variants each (700 total).
            for idx in 0..350usize {
                let mut mutated = base.clone();
                if idx < 100 {
                    let cut_len = (next_u64() as usize) % base.len().max(1);
                    mutated.truncate(cut_len);
                } else {
                    let flips = 1 + ((next_u64() as usize) % 6);
                    for _ in 0..flips {
                        // Keep magic intact on most variants so the decoder body is exercised.
                        let start = if idx < 300 { 4 } else { 0 };
                        let span = mutated.len().saturating_sub(start).max(1);
                        let pos = start + ((next_u64() as usize) % span);
                        let bit = 1u8 << ((next_u64() as u8) % 8);
                        mutated[pos] ^= bit;
                    }
                    // Also occasionally keep header.length synchronized so mutations reach deeper.
                    if idx % 3 == 0 && mutated.len() >= 12 {
                        let len = mutated.len() as u32;
                        mutated[8..12].copy_from_slice(&len.to_be_bytes());
                    }
                }
                let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    decode_and_validate_font(&mutated)
                }));
                let result = outcome.unwrap_or_else(|_| {
                    panic!("decoder panicked on {label} mutated variant {idx}")
                });
                if let Err(reason) = result {
                    assert!(
                        matches!(
                            reason,
                            REASON_NOT_A_FONT
                                | REASON_UNSUPPORTED_FORMAT
                                | REASON_CORRUPT
                                | REASON_TOO_LARGE
                                | REASON_NO_GLYPHS
                        ),
                        "unexpected error reason for {label} variant {idx}: {reason}"
                    );
                }
            }
        }
    }
}
