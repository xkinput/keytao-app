//! User-imported font storage, format decoding, validation, and deletion.
use crate::{
    ime_host::ImeHost,
    system_fonts::{theme_weight, SystemFontFamily, WEIGHTS},
};
use keytao_theme::{
    font_resolution::{
        equivalent_font_families,
        metadata::{parse_font_metadata_from_file, MAX_FONT_FILE_BYTES},
        user_fonts_dir,
    },
    resolve_theme_from_paths_with_system_scheme, EffectiveColorScheme,
};
#[cfg(feature = "font-import")]
use keytao_theme::font_resolution::metadata::{
    parse_font_metadata_from_bytes, FontMetadataError, MAX_FACES_PER_FILE, MAX_TABLES_PER_FACE,
    MAX_UNITS_PER_EM, MIN_UNITS_PER_EM,
};
#[cfg(feature = "font-import")]
use sha2::{Digest, Sha256};
#[cfg(feature = "font-import")]
use std::{
    fmt::Write as _,
    io::{Read, Write},
};
use std::{
    collections::{BTreeMap, HashSet},
    fs, io,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, MutexGuard,
    },
};
#[cfg(feature = "font-import")]
use ttf_parser::{Face, RawFace, Tag};

pub const MAX_FONT_BYTES: usize = MAX_FONT_FILE_BYTES as usize;
pub const REASON_NOT_A_FONT: &str = "不是字体文件";
pub const REASON_UNSUPPORTED_FORMAT: &str = "格式不支持";
pub const REASON_CORRUPT: &str = "文件已损坏";
pub const REASON_TOO_LARGE: &str = "文件太大";
pub const REASON_NO_GLYPHS: &str = "没有可用的字形";
pub const REASON_NO_FAMILY_NAME: &str = "没有可用的字体名称";
pub const REASON_READ_FAILED: &str = "读取失败";

const TRASH_PREFIX: &str = ".trash-";
const MAX_TRASH_FILENAME_BYTES: usize = 255;
#[cfg(feature = "font-import")]
const MAX_COMPOSITE_PARTS: u32 = 1_000;
#[cfg(feature = "font-import")]
const MAX_COMPOSITE_DEPTH: u16 = 16;
/// Upstream `wuff` (0.2.10) hard-caps WOFF2 decoded output at 128 MiB.
/// Use the smaller of `MAX_FONT_BYTES` and `wuff`'s own cap so oversized WOFF2
/// files always report `REASON_TOO_LARGE` (`文件太大`) instead of `文件已损坏`.
#[cfg(feature = "font-import")]
const WUFF_WOFF2_MAX_OUTPUT_BYTES: usize = 128 * 1024 * 1024;

#[cfg(feature = "font-import")]
const fn max_woff2_decoded_bytes(max_font_bytes: usize) -> usize {
    if max_font_bytes < WUFF_WOFF2_MAX_OUTPUT_BYTES {
        max_font_bytes
    } else {
        WUFF_WOFF2_MAX_OUTPUT_BYTES
    }
}

static USER_FONTS_LOCK: Mutex<()> = Mutex::new(());

fn lock_user_fonts() -> MutexGuard<'static, ()> {
    USER_FONTS_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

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
    let _lock = lock_user_fonts();
    cleanup_trashed_fonts_unlocked(fonts_dir);
}

fn cleanup_trashed_fonts_unlocked(fonts_dir: &Path) {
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
    let _lock = lock_user_fonts();
    let fonts_dir = user_fonts_dir(theme_path);
    cleanup_trashed_fonts_unlocked(&fonts_dir);

    let mut imported = Vec::<String>::new();
    let mut seen_imported = HashSet::<String>::new();
    let mut imported_aliases = Vec::<String>::new();
    let mut seen_aliases = HashSet::<String>::new();
    let mut failed = Vec::<FontImportFailure>::new();

    for path in paths {
        let file_name = display_file_name(path);
        match import_single_font(&fonts_dir, path) {
            Ok((families, aliases)) => {
                for family in families {
                    if seen_imported.insert(family.to_ascii_lowercase()) {
                        imported.push(family);
                    }
                }
                for alias in aliases {
                    if seen_aliases.insert(alias.to_ascii_lowercase()) {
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
    let _lock = lock_user_fonts();
    let fonts_dir = user_fonts_dir(theme_path);
    cleanup_trashed_fonts_unlocked(&fonts_dir);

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
    let mut seen_matched = HashSet::from([target.to_ascii_lowercase()]);

    for entry in entries.flatten() {
        let name = entry.file_name();
        if is_dot_name(&name) {
            continue;
        }
        let path = entry.path();
        let Ok(parsed) = parse_font_metadata_from_file(&path) else {
            continue;
        };
        let mut file_aliases = Vec::new();
        let mut seen_file_aliases = HashSet::new();
        let mut seen_name_ptrs = HashSet::new();
        for face in &parsed.faces {
            if !seen_name_ptrs.insert(Arc::as_ptr(&face.names) as usize) {
                continue;
            }
            for alias in &face.names.families {
                if seen_file_aliases.insert(alias.to_ascii_lowercase()) {
                    file_aliases.push(alias.clone());
                }
            }
        }
        if seen_file_aliases.contains(&target.to_ascii_lowercase()) {
            matched_files.push(path);
            for alias in file_aliases {
                if seen_matched.insert(alias.to_ascii_lowercase()) {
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

fn truncate_utf8_bytes(text: &str, max_bytes: usize) -> &str {
    if text.len() <= max_bytes {
        return text;
    }
    let mut end = max_bytes;
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    &text[..end]
}

fn unique_trash_path(path: &Path) -> PathBuf {
    static TRASH_SEQ: AtomicU64 = AtomicU64::new(0);
    let seq = TRASH_SEQ.fetch_add(1, Ordering::Relaxed);
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("font");
    let prefix = format!("{TRASH_PREFIX}{}-{seq}-", std::process::id());
    let max_suffix = MAX_TRASH_FILENAME_BYTES.saturating_sub(prefix.len());
    let suffix = truncate_utf8_bytes(name, max_suffix);
    path.with_file_name(format!("{prefix}{suffix}"))
}

pub(crate) fn scan_imported_font_families(
    fonts_dir: &Path,
) -> BTreeMap<String, ImportedFontCatalogEntry> {
    let mut families = BTreeMap::<String, ImportedFontCatalogEntry>::new();
    let mut entry_aliases = BTreeMap::<String, HashSet<String>>::new();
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
        let Ok(parsed) = parse_font_metadata_from_file(&path) else {
            continue;
        };
        let mut merged_name_ptrs = HashSet::<(String, usize)>::new();
        for face in parsed.faces {
            let primary_family = &face.names.primary_family;
            let display_name = &face.names.display_name;
            let weight = face.weight;
            let normal_style = face.normal_style;
            let mapped_weight = theme_weight(weight);

            let key = families
                .keys()
                .find(|existing| existing.eq_ignore_ascii_case(primary_family))
                .cloned()
                .unwrap_or_else(|| primary_family.clone());

            let entry = families.entry(key.clone()).or_insert_with(|| ImportedFontCatalogEntry {
                info: SystemFontFamily {
                    family: primary_family.clone(),
                    display_name: display_name.clone(),
                    weights: Vec::new(),
                    imported: true,
                },
                all_names: Vec::new(),
                preview_file: path.clone(),
                preview_index: face.index,
                preview_weight: weight,
                preview_normal_style: normal_style,
            });

            if entry.info.display_name == entry.info.family && display_name != primary_family {
                entry.info.display_name = display_name.clone();
            }
            if merged_name_ptrs.insert((key.clone(), Arc::as_ptr(&face.names) as usize)) {
                let seen = entry_aliases.entry(key).or_default();
                for alias in &face.names.families {
                    if seen.insert(alias.to_ascii_lowercase()) {
                        entry.all_names.push(alias.clone());
                    }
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
            let candidate_rank = (!normal_style, weight.abs_diff(400), weight, &path, face.index);
            let current_rank = (
                !entry.preview_normal_style,
                entry.preview_weight.abs_diff(400),
                entry.preview_weight,
                &entry.preview_file,
                entry.preview_index,
            );
            if candidate_rank < current_rank {
                entry.preview_file = path.clone();
                entry.preview_index = face.index;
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
        decode_and_validate_font(raw_bytes)
    }))
    .map_err(|_| REASON_CORRUPT)??;

    write_validated_font(fonts_dir, &validated)?;
    Ok((validated.primary_families, validated.all_family_names))
}

pub(crate) fn open_font_file_nonblocking(
    path: &Path,
    follow_symlinks: bool,
    max_file_bytes: Option<u64>,
) -> Result<fs::File, &'static str> {
    let pre_meta = if follow_symlinks {
        fs::metadata(path)
    } else {
        fs::symlink_metadata(path)
    }
    .map_err(|_| REASON_READ_FAILED)?;
    if !pre_meta.is_file() {
        return Err(REASON_READ_FAILED);
    }
    if max_file_bytes.is_some_and(|limit| pre_meta.len() > limit) {
        return Err(REASON_TOO_LARGE);
    }

    let mut options = fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let flags = if follow_symlinks {
            libc::O_NONBLOCK
        } else {
            libc::O_NONBLOCK | libc::O_NOFOLLOW
        };
        options.custom_flags(flags);
    }
    let file = options.open(path).map_err(|_| REASON_READ_FAILED)?;
    let handle_meta = file.metadata().map_err(|_| REASON_READ_FAILED)?;
    if !handle_meta.is_file() {
        return Err(REASON_READ_FAILED);
    }
    if max_file_bytes.is_some_and(|limit| handle_meta.len() > limit) {
        return Err(REASON_TOO_LARGE);
    }
    Ok(file)
}

#[cfg(feature = "font-import")]
fn read_handle_bounded(mut file: fs::File) -> Result<Vec<u8>, &'static str> {
    let file_len = file
        .metadata()
        .ok()
        .and_then(|meta| usize::try_from(meta.len()).ok())
        .unwrap_or(0);
    if file_len > MAX_FONT_BYTES {
        return Err(REASON_TOO_LARGE);
    }
    let mut bytes = Vec::new();
    bytes
        .try_reserve_exact(file_len)
        .map_err(|_| REASON_READ_FAILED)?;
    bytes.resize(file_len, 0);
    let mut filled = 0usize;
    while filled < file_len {
        let n = file
            .read(&mut bytes[filled..])
            .map_err(|_| REASON_READ_FAILED)?;
        if n == 0 {
            bytes.truncate(filled);
            return Ok(bytes);
        }
        filled += n;
    }
    // Probe EOF on a stack buffer so exact-sized files never trigger Vec doubling.
    let mut extra = [0u8; 64 * 1024];
    loop {
        let n = file.read(&mut extra).map_err(|_| REASON_READ_FAILED)?;
        if n == 0 {
            break;
        }
        if bytes.len().saturating_add(n) > MAX_FONT_BYTES {
            return Err(REASON_TOO_LARGE);
        }
        bytes.extend_from_slice(&extra[..n]);
    }
    Ok(bytes)
}

#[cfg(feature = "font-import")]
fn read_bounded_bytes(path: &Path) -> Result<Vec<u8>, &'static str> {
    let file = open_font_file_nonblocking(path, true, Some(MAX_FONT_BYTES as u64))?;
    read_handle_bounded(file)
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
fn decode_and_validate_font(raw_bytes: Vec<u8>) -> Result<ValidatedFont, &'static str> {
    let sfnt = match detect_format(&raw_bytes) {
        DetectedFormat::Ttf | DetectedFormat::Otf | DetectedFormat::Collection => raw_bytes,
        DetectedFormat::Woff1 => {
            let decoded = decode_woff1_bounded(&raw_bytes)?;
            drop(raw_bytes);
            decoded
        }
        DetectedFormat::Woff2 => {
            let decoded = decode_woff2_bounded(&raw_bytes)?;
            drop(raw_bytes);
            decoded
        }
        DetectedFormat::Unsupported => return Err(REASON_UNSUPPORTED_FORMAT),
        DetectedFormat::NotAFont => return Err(REASON_NOT_A_FONT),
    };

    if sfnt.len() > MAX_FONT_BYTES {
        return Err(REASON_TOO_LARGE);
    }

    let parsed = parse_font_metadata_from_bytes(&sfnt).map_err(|err| match err {
        FontMetadataError::TooLarge => REASON_TOO_LARGE,
        FontMetadataError::NoUsableFamilyName => REASON_NO_FAMILY_NAME,
        FontMetadataError::Corrupt | FontMetadataError::ReadFailed => REASON_CORRUPT,
    })?;
    let extension = if parsed.is_collection {
        if parsed.faces.first().is_some_and(|face| face.is_cff) {
            "otc"
        } else {
            "ttc"
        }
    } else if &sfnt[..4] == b"OTTO" {
        "otf"
    } else {
        "ttf"
    };

    let mut primary_families = Vec::new();
    let mut all_family_names = Vec::new();
    let mut checked_glyph_tables: HashSet<GlyphTableKey> = HashSet::new();
    let mut checked_composite_tables: HashSet<CompositeTableKey> = HashSet::new();

    for face_index in 0..parsed.face_count {
        let raw_face = RawFace::parse(&sfnt, face_index).map_err(|_| REASON_CORRUPT)?;
        let face = Face::parse(&sfnt, face_index).map_err(|_| REASON_CORRUPT)?;
        let head = raw_face
            .table(Tag::from_bytes(b"head"))
            .filter(|h| h.len() >= 54)
            .ok_or(REASON_CORRUPT)?;
        let head_magic = u32::from_be_bytes([head[12], head[13], head[14], head[15]]);
        let units_per_em = u16::from_be_bytes([head[18], head[19]]);
        let index_to_loc_format = i16::from_be_bytes([head[50], head[51]]);
        if head_magic != 0x5F0F_3CF5
            || !(MIN_UNITS_PER_EM..=MAX_UNITS_PER_EM).contains(&units_per_em)
            || !matches!(index_to_loc_format, 0 | 1)
        {
            return Err(REASON_CORRUPT);
        }

        if let (Some(glyf), Some(loca)) = (
            raw_face.table(Tag::from_bytes(b"glyf")),
            raw_face.table(Tag::from_bytes(b"loca")),
        ) {
            let num_glyphs = face.number_of_glyphs();
            let comp_key = (
                slice_span(&sfnt, glyf),
                slice_span(&sfnt, loca),
                index_to_loc_format,
                num_glyphs,
            );
            if checked_composite_tables.insert(comp_key) {
                validate_glyf_composites(glyf, loca, index_to_loc_format, num_glyphs)?;
            }
        }

        let glyph_key = glyph_table_key(&sfnt, &raw_face, face.number_of_glyphs());
        if checked_glyph_tables.insert(glyph_key) && !has_outline_or_bitmap_glyph(&face) {
            return Err(REASON_NO_GLYPHS);
        }
    }

    let mut seen_primary = HashSet::new();
    let mut seen_all = HashSet::new();
    let mut seen_name_ptrs = HashSet::new();
    for meta in &parsed.faces {
        if !meta.has_valid_head
            || !(MIN_UNITS_PER_EM..=MAX_UNITS_PER_EM).contains(&meta.units_per_em)
        {
            return Err(REASON_CORRUPT);
        }
        if !seen_name_ptrs.insert(Arc::as_ptr(&meta.names) as usize) {
            continue;
        }
        if seen_primary.insert(meta.names.primary_family.to_ascii_lowercase()) {
            primary_families.push(meta.names.primary_family.clone());
        }
        for name in &meta.names.families {
            if seen_all.insert(name.to_ascii_lowercase()) {
                all_family_names.push(name.clone());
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
type TableSliceSpan = (usize, usize);

#[cfg(feature = "font-import")]
type CompositeTableKey = (TableSliceSpan, TableSliceSpan, i16, u16);

#[cfg(feature = "font-import")]
#[derive(Clone, PartialEq, Eq, Hash)]
struct GlyphTableKey {
    num_glyphs: u16,
    spans: [Option<TableSliceSpan>; 8],
}

#[cfg(feature = "font-import")]
fn slice_span(container: &[u8], sub: &[u8]) -> TableSliceSpan {
    let base = container.as_ptr() as usize;
    let ptr = sub.as_ptr() as usize;
    (ptr.saturating_sub(base), sub.len())
}

#[cfg(feature = "font-import")]
fn glyph_table_key(sfnt: &[u8], raw: &RawFace<'_>, num_glyphs: u16) -> GlyphTableKey {
    const TAGS: [[u8; 4]; 8] = [
        *b"glyf", *b"loca", *b"CFF ", *b"CFF2", *b"EBDT", *b"CBDT", *b"sbix", *b"bdat",
    ];
    let mut spans = [None; 8];
    for (slot, tag) in spans.iter_mut().zip(TAGS.iter()) {
        if let Some(table) = raw.table(Tag::from_bytes(tag)) {
            *slot = Some(slice_span(sfnt, table));
        }
    }
    GlyphTableKey { num_glyphs, spans }
}

#[cfg(feature = "font-import")]
#[derive(Clone, Copy)]
enum CompositeVisit {
    Unvisited,
    Visiting,
    Done { parts: u32, depth: u16 },
}

#[cfg(feature = "font-import")]
fn loca_glyph_slice<'a>(
    glyf: &'a [u8],
    loca: &[u8],
    long_loca: bool,
    gid: u16,
) -> Result<&'a [u8], &'static str> {
    let idx = gid as usize;
    let (start, end) = if long_loca {
        let base = idx * 4;
        if base + 8 > loca.len() {
            return Err(REASON_CORRUPT);
        }
        let s = u32::from_be_bytes([loca[base], loca[base + 1], loca[base + 2], loca[base + 3]])
            as usize;
        let e = u32::from_be_bytes([
            loca[base + 4],
            loca[base + 5],
            loca[base + 6],
            loca[base + 7],
        ]) as usize;
        (s, e)
    } else {
        let base = idx * 2;
        if base + 4 > loca.len() {
            return Err(REASON_CORRUPT);
        }
        let s = (u16::from_be_bytes([loca[base], loca[base + 1]]) as usize) * 2;
        let e = (u16::from_be_bytes([loca[base + 2], loca[base + 3]]) as usize) * 2;
        (s, e)
    };
    if start > end || end > glyf.len() {
        return Err(REASON_CORRUPT);
    }
    Ok(&glyf[start..end])
}

#[cfg(feature = "font-import")]
fn visit_glyf_composite(
    gid: u16,
    glyf: &[u8],
    loca: &[u8],
    long_loca: bool,
    num_glyphs: u16,
    states: &mut [CompositeVisit],
    call_depth: u16,
) -> Result<(u32, u16), &'static str> {
    if gid >= num_glyphs {
        return Err(REASON_CORRUPT);
    }
    match states[gid as usize] {
        CompositeVisit::Done { parts, depth } => {
            if call_depth.saturating_add(depth) > MAX_COMPOSITE_DEPTH {
                return Err(REASON_CORRUPT);
            }
            return Ok((parts, depth));
        }
        CompositeVisit::Visiting => return Err(REASON_CORRUPT),
        CompositeVisit::Unvisited => {}
    }

    let slice = loca_glyph_slice(glyf, loca, long_loca, gid)?;
    if slice.is_empty() {
        states[gid as usize] = CompositeVisit::Done { parts: 0, depth: 0 };
        return Ok((0, 0));
    }
    if slice.len() < 10 {
        return Err(REASON_CORRUPT);
    }
    let contours = i16::from_be_bytes([slice[0], slice[1]]);
    if contours >= 0 {
        states[gid as usize] = CompositeVisit::Done { parts: 1, depth: 0 };
        return Ok((1, 0));
    }

    if call_depth >= MAX_COMPOSITE_DEPTH {
        return Err(REASON_CORRUPT);
    }
    states[gid as usize] = CompositeVisit::Visiting;

    const ARG_1_AND_2_ARE_WORDS: u16 = 0x0001;
    const WE_HAVE_A_SCALE: u16 = 0x0008;
    const MORE_COMPONENTS: u16 = 0x0020;
    const WE_HAVE_AN_X_AND_Y_SCALE: u16 = 0x0040;
    const WE_HAVE_A_TWO_BY_TWO: u16 = 0x0080;

    let mut pos = 10usize;
    let mut total_parts = 0u32;
    let mut max_child_depth = 0u16;
    loop {
        if pos.checked_add(4).is_none_or(|end| end > slice.len()) {
            return Err(REASON_CORRUPT);
        }
        let flags = u16::from_be_bytes([slice[pos], slice[pos + 1]]);
        let comp_gid = u16::from_be_bytes([slice[pos + 2], slice[pos + 3]]);
        pos += 4;
        let arg_bytes = if (flags & ARG_1_AND_2_ARE_WORDS) != 0 {
            4
        } else {
            2
        };
        let transform_bytes = if (flags & WE_HAVE_A_SCALE) != 0 {
            2
        } else if (flags & WE_HAVE_AN_X_AND_Y_SCALE) != 0 {
            4
        } else if (flags & WE_HAVE_A_TWO_BY_TWO) != 0 {
            8
        } else {
            0
        };
        pos = pos
            .checked_add(arg_bytes + transform_bytes)
            .filter(|end| *end <= slice.len())
            .ok_or(REASON_CORRUPT)?;

        let (child_parts, child_depth) = visit_glyf_composite(
            comp_gid,
            glyf,
            loca,
            long_loca,
            num_glyphs,
            states,
            call_depth + 1,
        )?;
        total_parts = total_parts.saturating_add(child_parts.max(1));
        if total_parts > MAX_COMPOSITE_PARTS {
            return Err(REASON_CORRUPT);
        }
        if child_depth > max_child_depth {
            max_child_depth = child_depth;
        }
        if (flags & MORE_COMPONENTS) == 0 {
            break;
        }
    }

    let depth = max_child_depth.saturating_add(1);
    if depth > MAX_COMPOSITE_DEPTH {
        return Err(REASON_CORRUPT);
    }
    states[gid as usize] = CompositeVisit::Done {
        parts: total_parts,
        depth,
    };
    Ok((total_parts, depth))
}

#[cfg(feature = "font-import")]
fn validate_glyf_composites(
    glyf: &[u8],
    loca: &[u8],
    index_to_loc_format: i16,
    num_glyphs: u16,
) -> Result<(), &'static str> {
    let long_loca = match index_to_loc_format {
        0 => false,
        1 => true,
        _ => return Err(REASON_CORRUPT),
    };
    let entry_size = if long_loca { 4usize } else { 2usize };
    let needed_loca = (num_glyphs as usize + 1)
        .checked_mul(entry_size)
        .ok_or(REASON_CORRUPT)?;
    if loca.len() < needed_loca {
        return Err(REASON_CORRUPT);
    }
    let mut states = vec![CompositeVisit::Unvisited; num_glyphs as usize];
    for gid in 0..num_glyphs {
        if matches!(states[gid as usize], CompositeVisit::Unvisited) {
            visit_glyf_composite(gid, glyf, loca, long_loca, num_glyphs, &mut states, 0)?;
        }
    }
    Ok(())
}

#[cfg(feature = "font-import")]
fn decode_woff1_bounded(bytes: &[u8]) -> Result<Vec<u8>, &'static str> {
    if bytes.len() < 44 {
        return Err(REASON_CORRUPT);
    }
    let flavor = &bytes[4..8];
    if !matches!(flavor, b"\x00\x01\x00\x00" | b"true" | b"OTTO") {
        return Err(REASON_CORRUPT);
    }
    let header_len = u32::from_be_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
    if header_len != bytes.len() {
        return Err(REASON_CORRUPT);
    }
    let num_tables = u16::from_be_bytes([bytes[12], bytes[13]]) as usize;
    let reserved = u16::from_be_bytes([bytes[14], bytes[15]]);
    if num_tables == 0 || num_tables > usize::from(MAX_TABLES_PER_FACE) || reserved != 0 {
        return Err(REASON_CORRUPT);
    }
    let dir_end = 44usize
        .checked_add(num_tables.checked_mul(20).ok_or(REASON_CORRUPT)?)
        .ok_or(REASON_CORRUPT)?;
    if dir_end > bytes.len() {
        return Err(REASON_CORRUPT);
    }
    let total_sfnt_size = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]) as usize;
    if total_sfnt_size == 0 {
        return Err(REASON_CORRUPT);
    }
    if total_sfnt_size > MAX_FONT_BYTES {
        return Err(REASON_TOO_LARGE);
    }
    let mut declared_sfnt: usize = 12usize
        .checked_add(num_tables.checked_mul(16).ok_or(REASON_CORRUPT)?)
        .ok_or(REASON_CORRUPT)?;
    for idx in 0..num_tables {
        let entry = &bytes[44 + idx * 20..44 + (idx + 1) * 20];
        let woff_offset = u32::from_be_bytes([entry[4], entry[5], entry[6], entry[7]]) as usize;
        let comp_len = u32::from_be_bytes([entry[8], entry[9], entry[10], entry[11]]) as usize;
        let orig_len = u32::from_be_bytes([entry[12], entry[13], entry[14], entry[15]]) as usize;
        if comp_len > orig_len
            || woff_offset
                .checked_add(comp_len)
                .is_none_or(|end| end > bytes.len())
        {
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
fn read_woff2_u8(input: &mut &[u8]) -> Result<u8, &'static str> {
    let (&b, rest) = input.split_first().ok_or(REASON_CORRUPT)?;
    *input = rest;
    Ok(b)
}

#[cfg(feature = "font-import")]
fn read_woff2_u16(input: &mut &[u8]) -> Result<u16, &'static str> {
    if input.len() < 2 {
        return Err(REASON_CORRUPT);
    }
    let val = u16::from_be_bytes([input[0], input[1]]);
    *input = &input[2..];
    Ok(val)
}

#[cfg(feature = "font-import")]
fn read_woff2_u32(input: &mut &[u8]) -> Result<u32, &'static str> {
    if input.len() < 4 {
        return Err(REASON_CORRUPT);
    }
    let val = u32::from_be_bytes([input[0], input[1], input[2], input[3]]);
    *input = &input[4..];
    Ok(val)
}

#[cfg(feature = "font-import")]
fn read_woff2_uint_base128(input: &mut &[u8]) -> Result<u32, &'static str> {
    let mut result = 0u32;
    for i in 0..5 {
        let code = read_woff2_u8(input)?;
        if i == 0 && code == 0x80 {
            return Err(REASON_CORRUPT);
        }
        if (result & 0xfe00_0000) != 0 {
            return Err(REASON_CORRUPT);
        }
        result = (result << 7) | u32::from(code & 0x7f);
        if (code & 0x80) == 0 {
            return Ok(result);
        }
    }
    Err(REASON_CORRUPT)
}

#[cfg(feature = "font-import")]
fn read_woff2_255_uint16(input: &mut &[u8]) -> Result<u16, &'static str> {
    let code = read_woff2_u8(input)?;
    match code {
        253 => read_woff2_u16(input),
        255 => Ok(u16::from(read_woff2_u8(input)?) + 253),
        254 => Ok(u16::from(read_woff2_u8(input)?) + 506),
        _ => Ok(u16::from(code)),
    }
}

/// Validate WOFF2 header, table directory, and collection directory BEFORE
/// handing untrusted bytes to `wuff`, preventing collection-header memory bombs.
#[cfg(all(test, feature = "font-import"))]
fn prevalidate_woff2_header(bytes: &[u8]) -> Result<(), &'static str> {
    prevalidate_woff2_header_with_limit(bytes, MAX_FONT_BYTES)
}

#[cfg(feature = "font-import")]
fn prevalidate_woff2_header_with_limit(
    bytes: &[u8],
    max_font_bytes: usize,
) -> Result<(), &'static str> {
    let max_decoded = max_woff2_decoded_bytes(max_font_bytes);
    if bytes.len() < 48 {
        return Err(REASON_CORRUPT);
    }
    let flavor = &bytes[4..8];
    let is_collection = match flavor {
        b"\x00\x01\x00\x00" | b"true" | b"OTTO" => false,
        b"ttcf" => true,
        _ => return Err(REASON_CORRUPT),
    };
    let header_len = u32::from_be_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
    if header_len != bytes.len() {
        return Err(REASON_CORRUPT);
    }
    let num_tables = u16::from_be_bytes([bytes[12], bytes[13]]) as usize;
    let reserved = u16::from_be_bytes([bytes[14], bytes[15]]);
    let total_sfnt_size = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]) as usize;
    let total_compressed = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]) as usize;

    let max_total_tables = if is_collection {
        (MAX_FACES_PER_FILE as usize).saturating_mul(usize::from(MAX_TABLES_PER_FACE))
    } else {
        usize::from(MAX_TABLES_PER_FACE)
    };
    if num_tables == 0
        || num_tables > max_total_tables
        || reserved != 0
        || total_sfnt_size == 0
        || total_compressed > bytes.len() - 48
    {
        return Err(REASON_CORRUPT);
    }
    if total_sfnt_size > max_decoded {
        return Err(REASON_TOO_LARGE);
    }

    let mut cursor = &bytes[48..];
    let mut uncompressed_sum = 0usize;
    let mut padded_orig_sum = 0usize;

    for _ in 0..num_tables {
        let flags = read_woff2_u8(&mut cursor)?;
        let tag_index = flags & 0x3f;
        let format = flags >> 6;
        let is_glyf_or_loca = if tag_index == 63 {
            let custom = read_woff2_u32(&mut cursor)?.to_be_bytes();
            &custom == b"glyf" || &custom == b"loca"
        } else {
            tag_index == 10 || tag_index == 11
        };
        let is_loca = if tag_index == 63 {
            false
        } else {
            tag_index == 11
        };
        let transformed = if is_glyf_or_loca {
            format == 0
        } else {
            format != 0
        };
        let orig_len = read_woff2_uint_base128(&mut cursor)? as usize;
        if orig_len > max_decoded {
            return Err(REASON_TOO_LARGE);
        }
        let woff_len = if transformed {
            let tlen = read_woff2_uint_base128(&mut cursor)? as usize;
            if is_loca && tlen != 0 {
                return Err(REASON_CORRUPT);
            }
            if tlen > max_decoded {
                return Err(REASON_TOO_LARGE);
            }
            tlen
        } else {
            orig_len
        };
        uncompressed_sum = uncompressed_sum
            .checked_add(woff_len)
            .ok_or(REASON_TOO_LARGE)?;
        if uncompressed_sum > max_decoded {
            return Err(REASON_TOO_LARGE);
        }
        let padded = orig_len.checked_next_multiple_of(4).ok_or(REASON_TOO_LARGE)?;
        padded_orig_sum = padded_orig_sum
            .checked_add(padded)
            .ok_or(REASON_TOO_LARGE)?;
        if padded_orig_sum > max_decoded {
            return Err(REASON_TOO_LARGE);
        }
    }

    let mut output_header_size = if is_collection {
        let version = read_woff2_u32(&mut cursor)?;
        if version != 0x0001_0000 && version != 0x0002_0000 {
            return Err(REASON_CORRUPT);
        }
        let num_fonts = read_woff2_255_uint16(&mut cursor)? as u32;
        if num_fonts == 0 || num_fonts > MAX_FACES_PER_FILE {
            return Err(REASON_CORRUPT);
        }
        let mut hdr = 12usize + (num_fonts as usize) * 4 + if version == 0x0002_0000 { 12 } else { 0 };
        for _ in 0..num_fonts {
            let font_tables = read_woff2_255_uint16(&mut cursor)?;
            if font_tables == 0 || font_tables > MAX_TABLES_PER_FACE {
                return Err(REASON_CORRUPT);
            }
            let _font_flavor = read_woff2_u32(&mut cursor)?;
            for _ in 0..font_tables {
                let table_idx = read_woff2_255_uint16(&mut cursor)? as usize;
                if table_idx >= num_tables {
                    return Err(REASON_CORRUPT);
                }
            }
            hdr = hdr
                .checked_add(12 + usize::from(font_tables) * 16)
                .ok_or(REASON_TOO_LARGE)?;
            if hdr > max_decoded {
                return Err(REASON_TOO_LARGE);
            }
        }
        hdr
    } else {
        12 + num_tables * 16
    };

    output_header_size = output_header_size
        .checked_add(padded_orig_sum)
        .ok_or(REASON_TOO_LARGE)?;
    if output_header_size > max_decoded {
        return Err(REASON_TOO_LARGE);
    }

    let compressed_offset = bytes.len() - cursor.len();
    let compressed_end = compressed_offset
        .checked_add(total_compressed)
        .ok_or(REASON_CORRUPT)?;
    if compressed_end > bytes.len() {
        return Err(REASON_CORRUPT);
    }
    Ok(())
}

#[cfg(feature = "font-import")]
fn decode_woff2_bounded(bytes: &[u8]) -> Result<Vec<u8>, &'static str> {
    decode_woff2_with_limit(bytes, MAX_FONT_BYTES)
}

#[cfg(feature = "font-import")]
fn decode_woff2_with_limit(bytes: &[u8], max_font_bytes: usize) -> Result<Vec<u8>, &'static str> {
    let max_decoded = max_woff2_decoded_bytes(max_font_bytes);
    prevalidate_woff2_header_with_limit(bytes, max_font_bytes)?;

    let mut too_large = false;
    let sfnt = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        wuff::decompress_woff2_with_custom_brotli(bytes, &mut |compressed, expected_len| {
            if expected_len > max_decoded {
                too_large = true;
                return Err(io::Error::other("font exceeds size limit").into());
            }
            let limit = expected_len.min(max_decoded);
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
                if out.len().saturating_add(read) > max_decoded {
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

    if too_large || sfnt.len() > max_decoded {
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
fn has_outline_or_bitmap_glyph(face: &Face<'_>) -> bool {
    (0..face.number_of_glyphs()).any(|id| {
        let gid = ttf_parser::GlyphId(id);
        face.glyph_bounding_box(gid).is_some()
            || face.glyph_raster_image(gid, u16::MAX).is_some()
    })
}

#[cfg(feature = "font-import")]
fn file_matches_bytes(path: &Path, content: &[u8]) -> bool {
    let Ok(mut file) = open_font_file_nonblocking(path, false, Some(MAX_FONT_BYTES as u64)) else {
        return false;
    };
    let Ok(meta) = file.metadata() else {
        return false;
    };
    if meta.len() != content.len() as u64 {
        return false;
    }
    let mut buf = [0u8; 64 * 1024];
    let mut offset = 0usize;
    while offset < content.len() {
        let to_read = buf.len().min(content.len() - offset);
        let Ok(n) = file.read(&mut buf[..to_read]) else {
            return false;
        };
        if n == 0 || buf[..n] != content[offset..offset + n] {
            return false;
        }
        offset += n;
    }
    let mut trailing = [0u8; 1];
    matches!(file.read(&mut trailing), Ok(0))
}

/// Write `content` atomically to `dest`, creating the temporary file with final
/// `0o600` permissions on Unix instead of changing permissions after rename.
#[cfg(feature = "font-import")]
fn write_font_file_atomic(dest: &Path, content: &[u8]) -> io::Result<()> {
    if let Ok(meta) = fs::symlink_metadata(dest) {
        if !meta.is_file() {
            return Err(io::Error::other("font destination is not a regular file"));
        }
        let mode_ok = {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                (meta.permissions().mode() & 0o777) == 0o600
            }
            #[cfg(not(unix))]
            {
                true
            }
        };
        if mode_ok && meta.len() == content.len() as u64 && file_matches_bytes(dest, content) {
            return Ok(());
        }
    }

    static TEMP_SEQ: AtomicU64 = AtomicU64::new(0);
    let dir = dest.parent().unwrap_or_else(|| Path::new("."));
    let name = dest
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("font");

    crate::package_fs::retry_windows(|| {
        #[cfg(target_os = "windows")]
        crate::package_fs::clear_readonly(dest)?;
        let tmp = dir.join(format!(
            ".{name}.{}.{}.tmp",
            std::process::id(),
            TEMP_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let outcome = options
            .open(&tmp)
            .and_then(|mut file| {
                file.write_all(content)?;
                file.sync_all()
            })
            .and_then(|()| fs::rename(&tmp, dest));
        if outcome.is_err() {
            let _ = fs::remove_file(&tmp);
        }
        outcome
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

    write_font_file_atomic(&dest, &font.sfnt).map_err(|_| REASON_READ_FAILED)?;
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

        // 1) WOFF2 declaring one byte more than the limit -> REASON_TOO_LARGE immediately.
        let mut declared_oversize_woff2 = encode_woff2_from_sfnt(&build_minimal_ttf("Big", 400, false));
        declared_oversize_woff2[16..20]
            .copy_from_slice(&(MAX_FONT_BYTES as u32 + 1).to_be_bytes());
        let p1 = src.join("declared_big.woff2");
        fs::write(&p1, &declared_oversize_woff2).unwrap();

        // 2) WOFF1 declaring one byte more than the limit -> REASON_TOO_LARGE immediately.
        let mut declared_oversize_woff1 = encode_woff1_from_sfnt(&build_minimal_ttf("Big1", 400, false));
        declared_oversize_woff1[16..20]
            .copy_from_slice(&(MAX_FONT_BYTES as u32 + 1).to_be_bytes());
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
        let alpha_meta = parse_font_metadata_from_bytes(&alpha_bytes).unwrap();
        let beta_meta = parse_font_metadata_from_bytes(&beta_bytes).unwrap();
        assert_eq!(alpha_meta.faces[0].names.primary_family, "AlphaOnlyLatin");
        assert_eq!(beta_meta.faces[0].names.primary_family, "BetaOnlyLatin");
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
                    decode_and_validate_font(mutated)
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
                                | REASON_NO_FAMILY_NAME
                        ),
                        "unexpected error reason for {label} variant {idx}: {reason}"
                    );
                }
            }
        }
    }

    #[test]
    fn rejects_overlapping_ttc_faces_aliased_tables_bad_names_and_fifo_without_blocking() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);

        // 1) Duplicate/excessive TTC face offsets rejected immediately.
        let dup_tables = build_minimal_ttf_tables("DupTTC", 400, false, true);
        let mut dup_ttc = Vec::new();
        let n_faces: u32 = 200;
        dup_ttc.extend_from_slice(b"ttcf");
        dup_ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        dup_ttc.extend_from_slice(&n_faces.to_be_bytes());
        let face_offset = 12 + n_faces * 4;
        for _ in 0..n_faces {
            dup_ttc.extend_from_slice(&face_offset.to_be_bytes());
        }
        let fcount = dup_tables.len() as u16;
        let fsel = (u16::BITS - 1 - fcount.leading_zeros()) as u16;
        let fsr = (1u16 << fsel) * 16;
        dup_ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        dup_ttc.extend_from_slice(&fcount.to_be_bytes());
        dup_ttc.extend_from_slice(&fsr.to_be_bytes());
        dup_ttc.extend_from_slice(&fsel.to_be_bytes());
        dup_ttc.extend_from_slice(&(fcount * 16 - fsr).to_be_bytes());
        let fstart = dup_ttc.len();
        dup_ttc.resize(fstart + dup_tables.len() * 16, 0);
        for (idx, (tag, data)) in dup_tables.iter().enumerate() {
            let offset = dup_ttc.len();
            dup_ttc.extend_from_slice(data);
            while dup_ttc.len() % 4 != 0 {
                dup_ttc.push(0);
            }
            let entry = fstart + idx * 16;
            dup_ttc[entry..entry + 4].copy_from_slice(tag);
            dup_ttc[entry + 4..entry + 8].copy_from_slice(&sfnt_checksum(data).to_be_bytes());
            dup_ttc[entry + 8..entry + 12].copy_from_slice(&(offset as u32).to_be_bytes());
            dup_ttc[entry + 12..entry + 16].copy_from_slice(&(data.len() as u32).to_be_bytes());
        }
        let dup_path = src.join("dup.ttc");
        fs::write(&dup_path, &dup_ttc).unwrap();

        // 2) TTC with aliased/overlapping table offsets inside one face must be rejected.
        let base_tables = build_minimal_ttf_tables("AliasedTTC", 400, false, true);
        let mut records: Vec<([u8; 4], Option<usize>)> = base_tables
            .iter()
            .enumerate()
            .map(|(i, (tag, _))| (*tag, Some(i)))
            .collect();
        for i in 0..8usize {
            records.push(([b'Z', b'0', b'0', b'0' + i as u8], None));
        }
        records.sort_by_key(|(tag, _)| *tag);
        let mut alias_ttc = Vec::new();
        alias_ttc.extend_from_slice(b"ttcf");
        alias_ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        alias_ttc.extend_from_slice(&1u32.to_be_bytes());
        alias_ttc.extend_from_slice(&16u32.to_be_bytes());
        let acount = records.len() as u16;
        let asel = (u16::BITS - 1 - acount.leading_zeros()) as u16;
        let asr = (1u16 << asel) * 16;
        alias_ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        alias_ttc.extend_from_slice(&acount.to_be_bytes());
        alias_ttc.extend_from_slice(&asr.to_be_bytes());
        alias_ttc.extend_from_slice(&asel.to_be_bytes());
        alias_ttc.extend_from_slice(&(acount * 16 - asr).to_be_bytes());
        let astart = alias_ttc.len();
        alias_ttc.resize(astart + records.len() * 16, 0);
        let mut base_offsets = vec![0usize; base_tables.len()];
        for (i, (_, data)) in base_tables.iter().enumerate() {
            base_offsets[i] = alias_ttc.len();
            alias_ttc.extend_from_slice(data);
            while alias_ttc.len() % 4 != 0 {
                alias_ttc.push(0);
            }
        }
        let blob_off = alias_ttc.len();
        alias_ttc.resize(blob_off + 4096, 0x41);
        for (idx, (tag, bidx)) in records.iter().enumerate() {
            let (off, len, csum) = match bidx {
                Some(i) => (
                    base_offsets[*i] as u32,
                    base_tables[*i].1.len() as u32,
                    sfnt_checksum(&base_tables[*i].1),
                ),
                None => (blob_off as u32, 4096u32, 0u32),
            };
            let entry = astart + idx * 16;
            alias_ttc[entry..entry + 4].copy_from_slice(tag);
            alias_ttc[entry + 4..entry + 8].copy_from_slice(&csum.to_be_bytes());
            alias_ttc[entry + 8..entry + 12].copy_from_slice(&off.to_be_bytes());
            alias_ttc[entry + 12..entry + 16].copy_from_slice(&len.to_be_bytes());
        }
        let alias_path = src.join("alias.ttc");
        fs::write(&alias_path, &alias_ttc).unwrap();

        // 3) Bad family names (NUL, control char, comma, >100 chars) rejected with 没有可用的字体名称.
        let bad_names = [
            ("nul.ttf", "Null\0Name".to_owned()),
            ("ctrl.ttf", "Ctrl\nName".to_owned()),
            ("comma.ttf", "Comma, Name".to_owned()),
            ("long101.ttf", "X".repeat(101)),
        ];
        let mut paths = vec![dup_path, alias_path];
        for (fname, fam) in &bad_names {
            let p = src.join(fname);
            fs::write(&p, build_minimal_ttf(fam, 400, false)).unwrap();
            paths.push(p);
        }

        let res = import_fonts_at(&theme_path, &paths, || Ok(())).unwrap();
        assert!(res.imported.is_empty(), "none of these invalid fonts may import: {:?}", res);
        assert_eq!(res.failed.len(), paths.len());
        assert_eq!(res.failed[0].reason, REASON_CORRUPT);
        assert_eq!(res.failed[1].reason, REASON_CORRUPT);
        for f in &res.failed[2..] {
            assert_eq!(f.reason, "没有可用的字体名称", "wrong reason for {:?}", f);
        }

        // 4) Hand-copied aliased TTC in fonts/ must also be rejected by preview loader.
        fs::create_dir_all(&fonts_dir).unwrap();
        fs::write(fonts_dir.join("hand-alias.ttc"), &alias_ttc).unwrap();
        assert!(
            load_system_font_bytes_in(Some(&fonts_dir), "AliasedTTC".into()).is_err(),
            "aliased TTC preview must fail"
        );

        // 5) FIFO input must fail immediately with REASON_READ_FAILED without blocking.
        #[cfg(unix)]
        {
            let fifo = src.join("pipe.ttf");
            let cpath = std::ffi::CString::new(fifo.to_str().unwrap()).unwrap();
            assert_eq!(unsafe { libc::mkfifo(cpath.as_ptr(), 0o600) }, 0);
            let theme_clone = theme_path.clone();
            let fifo_clone = fifo.clone();
            let (tx, rx) = std::sync::mpsc::channel();
            std::thread::spawn(move || {
                let r = import_fonts_at(&theme_clone, &[fifo_clone], || Ok(()));
                let _ = tx.send(r);
            });
            let r = rx
                .recv_timeout(std::time::Duration::from_secs(2))
                .expect("FIFO import must not block")
                .unwrap();
            assert!(r.imported.is_empty());
            assert_eq!(r.failed.len(), 1);
            assert_eq!(r.failed[0].reason, REASON_READ_FAILED);
        }

        // 6) Trash name length must never exceed 255 bytes even for a 249-byte manually copied file.
        let long_name = format!("{}.ttf", "a".repeat(245));
        let trash = unique_trash_path(&fonts_dir.join(&long_name));
        let trash_name = trash.file_name().unwrap().to_str().unwrap();
        assert!(
            trash_name.len() <= 255,
            "trash filename exceeded 255 bytes: len={}",
            trash_name.len()
        );
    }

    fn encode_255uint16(value: u16, out: &mut Vec<u8>) {
        if value < 253 {
            out.push(value as u8);
        } else if value < 506 {
            out.push(255);
            out.push((value - 253) as u8);
        } else if value < 762 {
            out.push(254);
            out.push((value - 506) as u8);
        } else {
            out.push(253);
            out.extend_from_slice(&value.to_be_bytes());
        }
    }

    fn build_composite_glyph_record(components: &[u16]) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(&(-1i16).to_be_bytes()); // composite
        out.extend_from_slice(&0i16.to_be_bytes()); // xMin
        out.extend_from_slice(&0i16.to_be_bytes()); // yMin
        out.extend_from_slice(&500i16.to_be_bytes()); // xMax
        out.extend_from_slice(&700i16.to_be_bytes()); // yMax
        for (idx, &gid) in components.iter().enumerate() {
            let flags: u16 = if idx + 1 < components.len() { 0x0020 } else { 0 };
            out.extend_from_slice(&flags.to_be_bytes());
            out.extend_from_slice(&gid.to_be_bytes());
            out.extend_from_slice(&[0u8, 0u8]); // 2-byte args
        }
        while out.len() % 4 != 0 {
            out.push(0);
        }
        out
    }

    fn build_simple_triangle_glyph() -> Vec<u8> {
        let mut glyf = Vec::new();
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
        glyf
    }

    fn build_custom_glyf_ttf(
        family: &str,
        glyphs: &[Vec<u8>],
        units_per_em: u16,
    ) -> Vec<u8> {
        let num_glyphs = glyphs.len() as u16;
        let (os2, cmap, mut head, mut hhea, _hmtx, name, post) =
            build_common_tables(family, 400, false);
        head[18..20].copy_from_slice(&units_per_em.to_be_bytes());
        head[50..52].copy_from_slice(&1i16.to_be_bytes()); // long loca
        hhea[34..36].copy_from_slice(&1u16.to_be_bytes());

        let mut hmtx = Vec::with_capacity(4 + (num_glyphs as usize).saturating_sub(1) * 2);
        hmtx.extend_from_slice(&500u16.to_be_bytes());
        hmtx.extend_from_slice(&0i16.to_be_bytes());
        for _ in 1..num_glyphs {
            hmtx.extend_from_slice(&0i16.to_be_bytes());
        }

        let mut glyf = Vec::new();
        let mut loca = Vec::with_capacity((num_glyphs as usize + 1) * 4);
        for g in glyphs {
            loca.extend_from_slice(&(glyf.len() as u32).to_be_bytes());
            glyf.extend_from_slice(g);
        }
        loca.extend_from_slice(&(glyf.len() as u32).to_be_bytes());

        let mut maxp = vec![0u8; 32];
        maxp[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        maxp[4..6].copy_from_slice(&num_glyphs.to_be_bytes());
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
        pack_sfnt(*b"\x00\x01\x00\x00", &tables)
    }

    #[test]
    fn rejects_woff2_ttc_header_bomb_composite_explosions_and_invalid_head() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");

        // 1) WOFF2 TTC collection declaring 10,000 fonts x 200 tables (lying totalSfntSize=4096)
        //    must be rejected in prevalidate_woff2_header before wuff allocates anything.
        let mut table_dir = Vec::new();
        let mut stream = Vec::new();
        let tables_per_font: u16 = 200;
        for i in 0..tables_per_font {
            table_dir.push(63);
            table_dir.extend_from_slice(&[
                b'X',
                b'0' + ((i / 100) % 10) as u8,
                b'0' + ((i / 10) % 10) as u8,
                b'0' + (i % 10) as u8,
            ]);
            encode_uint_base128(12, &mut table_dir);
            stream.extend_from_slice(&[0u8; 12]);
        }
        let mut coll_dir = Vec::new();
        coll_dir.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        encode_255uint16(10_000, &mut coll_dir);
        for _ in 0..10_000u16 {
            encode_255uint16(tables_per_font, &mut coll_dir);
            coll_dir.extend_from_slice(&0x0001_0000u32.to_be_bytes());
            for t in 0..tables_per_font {
                encode_255uint16(t, &mut coll_dir);
            }
        }
        let compressed = encode_uncompressed_brotli(&stream);
        let mut woff2_bomb = vec![0u8; 48];
        woff2_bomb[0..4].copy_from_slice(b"wOF2");
        woff2_bomb[4..8].copy_from_slice(b"ttcf");
        woff2_bomb[12..14].copy_from_slice(&tables_per_font.to_be_bytes());
        woff2_bomb[16..20].copy_from_slice(&4096u32.to_be_bytes());
        woff2_bomb[20..24].copy_from_slice(&(compressed.len() as u32).to_be_bytes());
        woff2_bomb[24..26].copy_from_slice(&1u16.to_be_bytes());
        woff2_bomb.extend_from_slice(&table_dir);
        woff2_bomb.extend_from_slice(&coll_dir);
        woff2_bomb.extend_from_slice(&compressed);
        while woff2_bomb.len() % 4 != 0 {
            woff2_bomb.push(0);
        }
        let wlen = woff2_bomb.len() as u32;
        woff2_bomb[8..12].copy_from_slice(&wlen.to_be_bytes());
        assert_eq!(prevalidate_woff2_header(&woff2_bomb), Err(REASON_CORRUPT));

        // 2) Composite glyph DAG bomb: 2^10 = 1024 simple parts (> 1000) -> REASON_CORRUPT.
        let mut dag_glyphs = vec![Vec::new(), build_simple_triangle_glyph()];
        for level in 2..=12u16 {
            dag_glyphs.push(build_composite_glyph_record(&[level - 1, level - 1]));
        }
        let dag_ttf = build_custom_glyf_ttf("CompDagBomb", &dag_glyphs, 1000);

        // 3) Composite depth > 16 (chain of 17 composites) -> REASON_CORRUPT.
        let mut deep_glyphs = vec![Vec::new(), build_simple_triangle_glyph()];
        for level in 2..=18u16 {
            deep_glyphs.push(build_composite_glyph_record(&[level - 1]));
        }
        let deep_ttf = build_custom_glyf_ttf("CompDeepBomb", &deep_glyphs, 1000);

        // 4) Composite cycle (glyph 2 -> glyph 3 -> glyph 2) -> REASON_CORRUPT.
        let cycle_glyphs = vec![
            Vec::new(),
            build_simple_triangle_glyph(),
            build_composite_glyph_record(&[3]),
            build_composite_glyph_record(&[2]),
        ];
        let cycle_ttf = build_custom_glyf_ttf("CompCycle", &cycle_glyphs, 1000);

        // 5) unitsPerEm outside 16..=16384 -> REASON_CORRUPT.
        let low_upem = build_custom_glyf_ttf("LowUpem", &[Vec::new(), build_simple_triangle_glyph()], 15);
        let high_upem = build_custom_glyf_ttf("HighUpem", &[Vec::new(), build_simple_triangle_glyph()], 16385);

        // 6) Valid 60,000-glyph font with valid composites must import cleanly and quickly.
        let mut big60k = Vec::with_capacity(60_000);
        big60k.push(Vec::new());
        big60k.push(build_simple_triangle_glyph());
        big60k.push(build_composite_glyph_record(&[1, 1]));
        big60k.resize(60_000, Vec::new());
        let valid_60k = build_custom_glyf_ttf("Valid60kGlyphs", &big60k, 1000);

        let files = [
            ("bomb.woff2", woff2_bomb, false),
            ("dag.ttf", dag_ttf, false),
            ("deep.ttf", deep_ttf, false),
            ("cycle.ttf", cycle_ttf, false),
            ("low_upem.ttf", low_upem, false),
            ("high_upem.ttf", high_upem, false),
            ("valid_60k.ttf", valid_60k, true),
        ];
        let mut paths = Vec::new();
        for (name, bytes, _) in &files {
            let p = src.join(name);
            fs::write(&p, bytes).unwrap();
            paths.push(p);
        }
        let res = import_fonts_at(&theme_path, &paths, || Ok(())).unwrap();
        assert_eq!(res.imported, vec!["Valid60kGlyphs"]);
        assert_eq!(res.failed.len(), 6);
        for fail in &res.failed {
            assert_eq!(fail.reason, REASON_CORRUPT, "wrong reason for {:?}", fail);
        }
    }

    #[test]
    fn concurrent_import_and_delete_never_fails_and_ttc_delete_reloads_sibling_family() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");

        // 1) Concurrent import during delete of the same family must produce 0 errors.
        let race_src = src.join("race.ttf");
        fs::write(&race_src, build_minimal_ttf("ConcurrentFont", 400, false)).unwrap();
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let mut deleters = Vec::new();
        for _ in 0..3 {
            let stop = std::sync::Arc::clone(&stop);
            let theme = theme_path.clone();
            deleters.push(std::thread::spawn(move || {
                while !stop.load(Ordering::Relaxed) {
                    delete_imported_font_at(&theme, "ConcurrentFont", || Ok(())).unwrap();
                }
            }));
        }
        let mut importers = Vec::new();
        for _ in 0..2 {
            let theme = theme_path.clone();
            let path = race_src.clone();
            importers.push(std::thread::spawn(move || {
                for _ in 0..50 {
                    let r = import_fonts_at(&theme, &[path.clone()], || Ok(())).unwrap();
                    assert!(r.failed.is_empty(), "concurrent import failed: {:?}", r.failed);
                    assert_eq!(r.imported, vec!["ConcurrentFont"]);
                }
            }));
        }
        for h in importers {
            h.join().unwrap();
        }
        stop.store(true, Ordering::Relaxed);
        for h in deleters {
            h.join().unwrap();
        }

        // 2) Deleting family A of a 2-family TTC (A, B) removes the TTC and writes the
        //    reload stamp when the active theme uses sibling family B.
        let ttc_path = src.join("siblings.ttc");
        fs::write(
            &ttc_path,
            build_collection(&[
                (*b"\x00\x01\x00\x00", build_minimal_ttf_tables("SiblingAlpha", 400, false, true)),
                (*b"\x00\x01\x00\x00", build_minimal_ttf_tables("SiblingBeta", 400, false, true)),
            ]),
        )
        .unwrap();
        fs::write(&theme_path, "font:\n  family: \"SiblingBeta\"\n").unwrap();
        let mut stamps = 0usize;
        import_fonts_at(&theme_path, &[ttc_path], || {
            stamps += 1;
            Ok(())
        })
        .unwrap();
        assert_eq!(stamps, 1);

        delete_imported_font_at(&theme_path, "SiblingAlpha", || {
            stamps += 1;
            Ok(())
        })
        .unwrap();
        assert_eq!(stamps, 2, "deleting SiblingAlpha removes TTC and must reload theme using SiblingBeta");

        // 3) Font without POST_SCRIPT_NAME imports, lists, and resolves identically.
        let mut no_ps_tables = build_minimal_ttf_tables("NoPsEndToEnd", 400, false, true);
        let mut str_bytes = Vec::new();
        for unit in "NoPsEndToEnd".encode_utf16() {
            str_bytes.extend_from_slice(&unit.to_be_bytes());
        }
        let mut name_no_ps = Vec::new();
        name_no_ps.extend_from_slice(&0u16.to_be_bytes());
        name_no_ps.extend_from_slice(&1u16.to_be_bytes());
        name_no_ps.extend_from_slice(&(6u16 + 12u16).to_be_bytes());
        name_no_ps.extend_from_slice(&3u16.to_be_bytes());
        name_no_ps.extend_from_slice(&1u16.to_be_bytes());
        name_no_ps.extend_from_slice(&0x0409u16.to_be_bytes());
        name_no_ps.extend_from_slice(&1u16.to_be_bytes());
        name_no_ps.extend_from_slice(&(str_bytes.len() as u16).to_be_bytes());
        name_no_ps.extend_from_slice(&0u16.to_be_bytes());
        name_no_ps.extend_from_slice(&str_bytes);
        for (tag, data) in &mut no_ps_tables {
            if tag == b"name" {
                *data = name_no_ps.clone();
            }
        }
        let no_ps_path = src.join("no_ps.ttf");
        fs::write(&no_ps_path, pack_sfnt(*b"\x00\x01\x00\x00", &no_ps_tables)).unwrap();
        let r = import_fonts_at(&theme_path, &[no_ps_path], || Ok(())).unwrap();
        assert_eq!(r.imported, vec!["NoPsEndToEnd"]);
        assert!(r.failed.is_empty());
        fs::write(&theme_path, "font:\n  family: \"NoPsEndToEnd\"\n").unwrap();
        let resolved = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(resolved.font.effective_family.as_deref(), Some("NoPsEndToEnd"));
        assert!(resolved.font.effective_file.is_some());

        // 4) TTC containing a visible face alongside a dot-prefixed hidden UI face
        //    (like macOS Hiragino Sans GB.ttc) imports and resolves the visible face.
        let mixed_ttc = build_collection(&[
            (*b"\x00\x01\x00\x00", build_minimal_ttf_tables("VisibleCollectionFam", 400, false, true)),
            (*b"\x00\x01\x00\x00", build_minimal_ttf_tables(".HiddenSystemUIFace", 400, false, true)),
        ]);
        let mixed_path = src.join("mixed_hidden.ttc");
        fs::write(&mixed_path, &mixed_ttc).unwrap();
        let r_mixed = import_fonts_at(&theme_path, &[mixed_path], || Ok(())).unwrap();
        assert_eq!(r_mixed.imported, vec!["VisibleCollectionFam"]);
        assert!(r_mixed.failed.is_empty());
        fs::write(&theme_path, "font:\n  family: \"VisibleCollectionFam\"\n").unwrap();
        let resolved_mixed = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            resolved_mixed.font.effective_family.as_deref(),
            Some("VisibleCollectionFam")
        );
        assert!(resolved_mixed.font.effective_file.is_some());
    }

    #[test]
    fn hostile_5460_name_128_face_ttc_imports_and_resolves_within_bounds() {
        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");

        // Build a 128-face TTC sharing one name table with 5,460 distinct 100-char names.
        let num_names = 5_460usize;
        let name_chars = 100usize;
        let storage_chars = name_chars + num_names;
        let mut string_data = Vec::with_capacity(storage_chars * 2);
        let mut state: u32 = 0x1234_5678;
        let mut chars = Vec::with_capacity(storage_chars);
        for _ in 0..storage_chars {
            state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            let ch = (b'A' + ((state >> 24) % 26) as u8) as char;
            chars.push(ch);
            string_data.extend_from_slice(&(ch as u16).to_be_bytes());
        }
        let first_family: String = chars[..name_chars].iter().collect();

        let header_len = 6 + num_names * 12;
        let mut hostile_name = Vec::with_capacity(header_len + string_data.len());
        hostile_name.extend_from_slice(&0u16.to_be_bytes());
        hostile_name.extend_from_slice(&(num_names as u16).to_be_bytes());
        hostile_name.extend_from_slice(&(header_len as u16).to_be_bytes());
        let byte_len = (name_chars * 2) as u16;
        for i in 0..num_names {
            let byte_off = (i * 2) as u16;
            hostile_name.extend_from_slice(&3u16.to_be_bytes());
            hostile_name.extend_from_slice(&1u16.to_be_bytes());
            hostile_name.extend_from_slice(&0x0409u16.to_be_bytes());
            hostile_name.extend_from_slice(&1u16.to_be_bytes());
            hostile_name.extend_from_slice(&byte_len.to_be_bytes());
            hostile_name.extend_from_slice(&byte_off.to_be_bytes());
        }
        hostile_name.extend_from_slice(&string_data);

        let mut shared_tables = build_minimal_ttf_tables("Placeholder", 400, false, true);
        for (tag, data) in &mut shared_tables {
            if tag == b"name" {
                *data = hostile_name.clone();
            }
        }
        let num_faces = 128usize;
        let mut ttc = Vec::new();
        ttc.extend_from_slice(b"ttcf");
        ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        ttc.extend_from_slice(&(num_faces as u32).to_be_bytes());
        let offsets_pos = ttc.len();
        ttc.resize(offsets_pos + num_faces * 4, 0);
        let count = shared_tables.len() as u16;
        let selector = (u16::BITS - 1 - count.leading_zeros()) as u16;
        let search_range = (1u16 << selector) * 16;
        let range_shift = count * 16 - search_range;
        let mut dir_starts = Vec::with_capacity(num_faces);
        for i in 0..num_faces {
            let face_off = ttc.len() as u32;
            ttc[offsets_pos + i * 4..offsets_pos + (i + 1) * 4]
                .copy_from_slice(&face_off.to_be_bytes());
            ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
            ttc.extend_from_slice(&count.to_be_bytes());
            ttc.extend_from_slice(&search_range.to_be_bytes());
            ttc.extend_from_slice(&selector.to_be_bytes());
            ttc.extend_from_slice(&range_shift.to_be_bytes());
            dir_starts.push(ttc.len());
            ttc.resize(ttc.len() + shared_tables.len() * 16, 0);
        }
        let mut table_locs = Vec::with_capacity(shared_tables.len());
        for (tag, data) in &shared_tables {
            let offset = ttc.len() as u32;
            let len = data.len() as u32;
            let sum = sfnt_checksum(data);
            ttc.extend_from_slice(data);
            while ttc.len() % 4 != 0 {
                ttc.push(0);
            }
            table_locs.push((*tag, sum, offset, len));
        }
        for dir_start in dir_starts {
            for (idx, (tag, sum, offset, len)) in table_locs.iter().enumerate() {
                let entry = dir_start + idx * 16;
                ttc[entry..entry + 4].copy_from_slice(tag);
                ttc[entry + 4..entry + 8].copy_from_slice(&sum.to_be_bytes());
                ttc[entry + 8..entry + 12].copy_from_slice(&offset.to_be_bytes());
                ttc[entry + 12..entry + 16].copy_from_slice(&len.to_be_bytes());
            }
        }

        let hostile_path = src.join("hostile_names.ttc");
        fs::write(&hostile_path, &ttc).unwrap();

        let started = std::time::Instant::now();
        let res = import_fonts_at(&theme_path, &[hostile_path], || Ok(())).unwrap();
        assert!(
            started.elapsed() < std::time::Duration::from_secs(5),
            "importing hostile 5460-name TTC took too long: {:?}",
            started.elapsed()
        );
        assert!(res.failed.is_empty(), "expected usable import, got {:?}", res.failed);
        assert_eq!(res.imported, vec![first_family.clone()]);

        fs::write(&theme_path, format!("font:\n  family: \"{first_family}\"\n")).unwrap();
        let resolved = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(resolved.font.effective_family.as_deref(), Some(first_family.as_str()));
        assert!(resolved.font.effective_file.is_some());
    }

    #[test]
    fn decode_and_validate_font_reuses_sfnt_buffer_without_copy() {
        let raw = build_minimal_ttf("ZeroCopyFamily", 400, false);
        let orig_ptr = raw.as_ptr();
        let validated = decode_and_validate_font(raw).unwrap();
        assert_eq!(
            validated.sfnt.as_ptr(),
            orig_ptr,
            "import must move raw_bytes into sfnt without a second full copy"
        );
    }

    #[test]
    fn file_matches_bytes_compares_in_blocks_and_detects_diffs() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("block.bin");
        let mut data = vec![0xA5u8; 200 * 1024 + 17];
        data[0] = 0x11;
        data[131_072] = 0x22;
        *data.last_mut().unwrap() = 0x33;
        fs::write(&path, &data).unwrap();
        assert!(file_matches_bytes(&path, &data));

        let mut changed = data.clone();
        *changed.last_mut().unwrap() ^= 0xFF;
        assert!(!file_matches_bytes(&path, &changed));
        assert!(!file_matches_bytes(&path, &data[..data.len() - 1]));

        let mut extended = data.clone();
        extended.push(0);
        assert!(!file_matches_bytes(&path, &extended));
    }

    #[test]
    fn woff2_above_decoder_limit_reports_too_large_not_corrupt() {
        assert_eq!(
            max_woff2_decoded_bytes(100 * 1024 * 1024),
            100 * 1024 * 1024
        );
        assert_eq!(
            max_woff2_decoded_bytes(200 * 1024 * 1024),
            WUFF_WOFF2_MAX_OUTPUT_BYTES
        );

        // Build a WOFF2 whose decoded output is 130 MiB (above wuff's 128 MiB cap).
        let big_size: u32 = 130 * 1024 * 1024;
        let mut woff2_130m = encode_woff2_from_sfnt(&build_minimal_ttf("BigWoff2", 400, false));
        woff2_130m[16..20].copy_from_slice(&big_size.to_be_bytes());
        assert_eq!(decode_woff2_bounded(&woff2_130m), Err(REASON_TOO_LARGE));
        assert_eq!(
            decode_woff2_with_limit(&woff2_130m, 200 * 1024 * 1024),
            Err(REASON_TOO_LARGE),
            "WOFF2 exceeding wuff's 128 MiB cap must still say 文件太大, not 文件已损坏"
        );

        // Lying totalSfntSize (50 MiB) with table origLength = 130 MiB also says 文件太大.
        let mut lying_dir = Vec::new();
        lying_dir.push(63u8); // custom tag, untransformed
        lying_dir.extend_from_slice(b"XDAT");
        encode_uint_base128(big_size, &mut lying_dir);
        let compressed = [0x06u8]; // minimal placeholder compressed stream
        let mut lying_woff2 = vec![0u8; 48];
        lying_woff2[0..4].copy_from_slice(b"wOF2");
        lying_woff2[4..8].copy_from_slice(b"\x00\x01\x00\x00");
        lying_woff2[12..14].copy_from_slice(&1u16.to_be_bytes());
        lying_woff2[16..20].copy_from_slice(&(50 * 1024 * 1024u32).to_be_bytes());
        lying_woff2[20..24].copy_from_slice(&(compressed.len() as u32).to_be_bytes());
        lying_woff2[24..26].copy_from_slice(&1u16.to_be_bytes());
        lying_woff2.extend_from_slice(&lying_dir);
        lying_woff2.extend_from_slice(&compressed);
        while lying_woff2.len() % 4 != 0 {
            lying_woff2.push(0);
        }
        let wlen = lying_woff2.len() as u32;
        lying_woff2[8..12].copy_from_slice(&wlen.to_be_bytes());
        assert_eq!(
            decode_woff2_with_limit(&lying_woff2, 200 * 1024 * 1024),
            Err(REASON_TOO_LARGE)
        );
    }

    #[test]
    fn imported_alias_hiding_system_family_is_not_listed_twice_and_agrees_with_preview_and_theme() {
        let system_only = list_system_font_families_in(None).unwrap();
        let Some(existing) = system_only.iter().find(|f| !f.imported) else {
            return;
        };

        let dir = tempfile::tempdir().unwrap();
        let src = dir.path().join("src");
        fs::create_dir_all(&src).unwrap();
        let theme_path = dir.path().join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);

        // Build an imported font whose en-US primary is CustomAliasShadowPrimary
        // and whose secondary zh-CN alias matches the system family name.
        let mut tables = build_minimal_ttf_tables("CustomAliasShadowPrimary", 400, false, true);
        let records: [(u16, u16, &str); 3] = [
            (0x0409, 1, "CustomAliasShadowPrimary"),
            (0x0804, 1, existing.family.as_str()),
            (0x0409, 2, "Regular"),
        ];
        let mut string_data = Vec::new();
        let mut entries = Vec::new();
        for (lang, id, text) in records {
            let offset = string_data.len() as u16;
            for unit in text.encode_utf16() {
                string_data.extend_from_slice(&unit.to_be_bytes());
            }
            let len = (string_data.len() as u16) - offset;
            entries.push((lang, id, len, offset));
        }
        let header_len = 6 + entries.len() * 12;
        let mut name_table = Vec::with_capacity(header_len + string_data.len());
        name_table.extend_from_slice(&0u16.to_be_bytes());
        name_table.extend_from_slice(&(entries.len() as u16).to_be_bytes());
        name_table.extend_from_slice(&(header_len as u16).to_be_bytes());
        for (lang, id, len, offset) in entries {
            name_table.extend_from_slice(&3u16.to_be_bytes());
            name_table.extend_from_slice(&1u16.to_be_bytes());
            name_table.extend_from_slice(&lang.to_be_bytes());
            name_table.extend_from_slice(&id.to_be_bytes());
            name_table.extend_from_slice(&len.to_be_bytes());
            name_table.extend_from_slice(&offset.to_be_bytes());
        }
        name_table.extend_from_slice(&string_data);
        for (tag, data) in &mut tables {
            if tag == b"name" {
                *data = name_table.clone();
            }
        }
        let font_bytes = pack_sfnt(*b"\x00\x01\x00\x00", &tables);
        let custom = src.join("alias_shadow.ttf");
        fs::write(&custom, &font_bytes).unwrap();

        let imported = import_fonts_at(&theme_path, &[custom], || Ok(())).unwrap();
        assert!(imported.failed.is_empty());
        assert_eq!(imported.imported, vec!["CustomAliasShadowPrimary"]);

        // 1) List must include the imported primary and must NOT also list the shadowed system family.
        let merged = list_system_font_families_in(Some(&fonts_dir)).unwrap();
        assert!(
            merged
                .iter()
                .any(|f| f.imported && f.family == "CustomAliasShadowPrimary"),
            "imported primary family must be listed"
        );
        assert!(
            !merged
                .iter()
                .any(|f| !f.imported && f.family.eq_ignore_ascii_case(&existing.family)),
            "system family {:?} hidden by imported alias must not also appear in list",
            existing.family
        );

        // 2) Preview and theme must agree on the imported file for both primary and alias.
        let preview_primary =
            system_font_path_in(Some(&fonts_dir), "CustomAliasShadowPrimary").unwrap();
        let preview_alias = system_font_path_in(Some(&fonts_dir), &existing.family).unwrap();
        assert_eq!(preview_primary, preview_alias);
        assert!(Path::new(&preview_alias).starts_with(&fonts_dir));

        let bytes_primary =
            load_system_font_bytes_in(Some(&fonts_dir), "CustomAliasShadowPrimary".to_owned())
                .unwrap();
        let bytes_alias =
            load_system_font_bytes_in(Some(&fonts_dir), existing.family.clone()).unwrap();
        assert_eq!(bytes_primary, bytes_alias);

        for choice in ["CustomAliasShadowPrimary", existing.family.as_str()] {
            fs::write(
                &theme_path,
                format!("font:\n  family: {}\n", serde_json::to_string(choice).unwrap()),
            )
            .unwrap();
            let resolved = resolve_theme_from_paths_with_system_scheme(
                None,
                Some(&theme_path),
                EffectiveColorScheme::Light,
            );
            assert_eq!(
                resolved.font.effective_file.as_deref(),
                Some(preview_primary.as_str()),
                "theme resolution for {choice:?} must agree with preview"
            );
        }
    }
}
