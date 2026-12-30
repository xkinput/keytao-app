//! Resolve portable theme family choices against imported and system fonts.
#[path = "font_metadata.rs"]
pub mod metadata;
#[path = "system_font_lookup.rs"]
mod system_font_lookup;

use crate::FontTheme;
use std::{
    collections::HashMap,
    ffi::{OsStr, OsString},
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
    time::{SystemTime, UNIX_EPOCH},
};

const MAX_USER_FONT_BYTES: u64 = metadata::MAX_FONT_FILE_BYTES;
const MAX_CACHED_FONT_DIRS: usize = 64;

#[cfg(test)]
thread_local! {
    static USER_FONT_PARSE_COUNT: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    static USER_FONT_FILE_READ_COUNT: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    static USER_FONT_BYTES_READ: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

const EQUIVALENT_FAMILIES: &[&[&str]] = &[
    &[
        "PingFang SC",
        "Hiragino Sans GB",
        "Microsoft YaHei",
        "Microsoft YaHei UI",
        "Noto Sans CJK SC",
        "Noto Sans SC",
        "Source Han Sans SC",
        "HarmonyOS Sans SC",
        "Droid Sans Fallback",
        "苹方-简",
        "微软雅黑",
        "思源黑体",
    ],
    &[
        "Songti SC",
        "SimSun",
        "NSimSun",
        "Noto Serif CJK SC",
        "Noto Serif SC",
        "Source Han Serif SC",
        "宋体-简",
        "宋体",
        "新宋体",
        "思源宋体",
    ],
    &[
        "Kaiti SC",
        "STKaiti",
        "KaiTi",
        "AR PL UKai",
        "AR PL UKai CN",
        "楷体-简",
        "华文楷体",
        "楷体",
    ],
    &[
        "Heiti SC",
        "SimHei",
        "WenQuanYi Zen Hei",
        "黑体-简",
        "黑体",
        "文泉驿正黑",
    ],
    &[
        "Yuanti SC",
        "YouYuan",
        "STYuanti",
        "HarmonyOS Sans SC Round",
        "圆体-简",
        "幼圆",
        "华文圆体",
    ],
];

/// Imported fonts live in `fonts/` beside `user_theme_path`.
pub fn user_fonts_dir(user_theme_path: &Path) -> PathBuf {
    user_theme_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("fonts")
}

/// Equivalent fallback class containing `choice`, matched ASCII case-insensitively.
pub fn equivalent_font_families(choice: &str) -> Option<&'static [&'static str]> {
    EQUIVALENT_FAMILIES
        .iter()
        .copied()
        .find(|class| class.iter().any(|family| family.eq_ignore_ascii_case(choice)))
}

/// Explicit fallback choices precede equivalent families; no match uses the
/// supplied platform default (`None` means the platform's native system font).
pub fn resolve_font_family(
    family: Option<&str>,
    installed: &[String],
    platform_default: Option<&str>,
) -> Option<String> {
    let choices: Vec<_> = family
        .unwrap_or_default()
        .split(',')
        .map(str::trim)
        .filter(|family| !family.is_empty())
        .collect();
    let find = |choice: &str| {
        installed
            .iter()
            .find(|family| family.eq_ignore_ascii_case(choice))
            .cloned()
    };
    for choice in &choices {
        if let Some(family) = find(choice) {
            return Some(family);
        }
    }
    for choice in &choices {
        let Some(class) = equivalent_font_families(choice) else {
            continue;
        };
        for equivalent in class {
            if let Some(family) = find(equivalent) {
                return Some(family);
            }
        }
    }
    platform_default.map(str::to_owned)
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct DirEntryStamp {
    name: OsString,
    size: u64,
    modified: Option<SystemTime>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct UserFontFace {
    names: Arc<metadata::ParsedFaceNames>,
    file: Arc<Path>,
    index: u32,
    weight: u16,
    normal_style: bool,
}

struct CachedUserFonts {
    fingerprint: Vec<DirEntryStamp>,
    by_file: HashMap<DirEntryStamp, Vec<UserFontFace>>,
    faces: Arc<Vec<UserFontFace>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct ResolvedFontFace {
    family: String,
    file: Option<String>,
    index: u32,
}

/// Resolve a Windows system font family and CSS weight (100..=900) to its
/// local font file path and TTC face index via DirectWrite, without scanning
/// or retaining all system fonts in process memory.
#[cfg(target_os = "windows")]
pub fn find_system_font_file(family: &str, wanted_weight: u16) -> Option<(PathBuf, u32)> {
    system_font_lookup::windows_dwrite::find_font_file(family, wanted_weight)
}

fn is_dot_name(name: &OsStr) -> bool {
    name.to_str()
        .map_or_else(|| name.as_encoded_bytes().starts_with(b"."), |s| s.starts_with('.'))
}

fn scan_dir_fingerprint(dir: &Path) -> Option<Vec<DirEntryStamp>> {
    let entries = fs::read_dir(dir).ok()?;
    let mut stamps = Vec::new();
    for entry in entries.flatten() {
        let name = entry.file_name();
        if is_dot_name(&name) {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        stamps.push(DirEntryStamp {
            name,
            size: meta.len(),
            modified: meta.modified().ok(),
        });
    }
    stamps.sort_by(|left, right| left.name.cmp(&right.name));
    Some(stamps)
}

/// Single `stat` signature of `fonts/` (no directory listing) because
/// `ThemeResolver::current()` runs on hot input paths (e.g. every key press on
/// Linux). The App only adds, renames, or removes files inside `fonts/`, which
/// updates the directory's modification time.
pub(crate) fn user_fonts_dir_signature(dir: &Path) -> String {
    let Ok(meta) = fs::symlink_metadata(dir) else {
        return format!("{}:missing", dir.display());
    };
    if !meta.is_dir() {
        return format!("{}:missing", dir.display());
    }
    let nanos = meta
        .modified()
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map(|duration| duration.as_nanos())
        .unwrap_or_default();
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        return format!(
            "{}:{}:{}:{}:{}",
            dir.display(),
            meta.dev(),
            meta.ino(),
            meta.len(),
            nanos
        );
    }
    #[cfg(not(unix))]
    format!("{}:{}:{}", dir.display(), meta.len(), nanos)
}

fn user_fonts_cache() -> &'static Mutex<HashMap<PathBuf, CachedUserFonts>> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, CachedUserFonts>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn parse_single_user_font(dir: &Path, stamp: &DirEntryStamp) -> Vec<UserFontFace> {
    if stamp.size == 0 || stamp.size > MAX_USER_FONT_BYTES {
        return Vec::new();
    }
    let path = dir.join(&stamp.name);
    #[cfg(test)]
    USER_FONT_FILE_READ_COUNT.with(|c| c.set(c.get() + 1));
    let Ok(parsed) = metadata::parse_font_metadata_from_file(&path) else {
        return Vec::new();
    };
    #[cfg(test)]
    USER_FONT_BYTES_READ.with(|c| c.set(c.get() + parsed.bytes_read));
    let shared_path: Arc<Path> = Arc::from(path.as_path());
    parsed
        .faces
        .into_iter()
        .map(|face| UserFontFace {
            names: face.names,
            file: Arc::clone(&shared_path),
            index: face.index,
            weight: face.weight,
            normal_style: face.normal_style,
        })
        .collect()
}

fn cached_user_fonts(dir: &Path) -> Arc<Vec<UserFontFace>> {
    let Some(fingerprint) = scan_dir_fingerprint(dir) else {
        if let Ok(mut cache) = user_fonts_cache().lock() {
            cache.remove(dir);
        }
        return Arc::new(Vec::new());
    };
    let previous_by_file = if let Ok(cache) = user_fonts_cache().lock() {
        if let Some(entry) = cache.get(dir) {
            if entry.fingerprint == fingerprint {
                return Arc::clone(&entry.faces);
            }
            Some(entry.by_file.clone())
        } else {
            None
        }
    } else {
        None
    };

    #[cfg(test)]
    USER_FONT_PARSE_COUNT.with(|c| c.set(c.get() + 1));

    let mut old_by_file = previous_by_file.unwrap_or_default();
    let mut new_by_file = HashMap::with_capacity(fingerprint.len());
    let mut all_faces = Vec::new();
    for stamp in &fingerprint {
        let file_faces = match old_by_file.remove(stamp) {
            Some(cached) => cached,
            None => parse_single_user_font(dir, stamp),
        };
        all_faces.extend(file_faces.iter().cloned());
        new_by_file.insert(stamp.clone(), file_faces);
    }

    let faces = Arc::new(all_faces);
    if let Ok(mut cache) = user_fonts_cache().lock() {
        if cache.len() >= MAX_CACHED_FONT_DIRS && !cache.contains_key(dir) {
            cache.clear();
        }
        cache.insert(
            dir.to_path_buf(),
            CachedUserFonts {
                fingerprint,
                by_file: new_by_file,
                faces: Arc::clone(&faces),
            },
        );
    }
    faces
}

fn find_imported_face(choice: &str, imported: &[UserFontFace]) -> Option<ResolvedFontFace> {
    let face = imported
        .iter()
        .filter(|face| {
            face.names
                .families
                .iter()
                .any(|name| name.eq_ignore_ascii_case(choice))
        })
        .min_by(|left, right| {
            (
                !left.normal_style,
                left.weight.abs_diff(400),
                left.weight,
                &left.file,
                left.index,
            )
                .cmp(&(
                    !right.normal_style,
                    right.weight.abs_diff(400),
                    right.weight,
                    &right.file,
                    right.index,
                ))
        })?;
    let family = face
        .names
        .families
        .iter()
        .find(|name| name.eq_ignore_ascii_case(choice))?
        .clone();
    Some(ResolvedFontFace {
        family,
        file: Some(face.file.to_string_lossy().into_owned()),
        index: face.index,
    })
}

fn resolve_font_face(
    family: Option<&str>,
    imported: &[UserFontFace],
) -> Option<ResolvedFontFace> {
    let choices: Vec<_> = family
        .unwrap_or_default()
        .split(',')
        .map(str::trim)
        .filter(|family| !family.is_empty())
        .collect();
    let find = |choice: &str| {
        find_imported_face(choice, imported)
            .or_else(|| system_font_lookup::find_system_face(choice))
    };
    for choice in &choices {
        if let Some(face) = find(choice) {
            return Some(face);
        }
    }
    for choice in &choices {
        let Some(class) = equivalent_font_families(choice) else {
            continue;
        };
        for equivalent in class {
            if let Some(face) = find(equivalent) {
                return Some(face);
            }
        }
    }
    None
}

impl FontTheme {
    pub(crate) fn resolve_family_in(&mut self, user_fonts_dir: Option<&Path>) {
        if self
            .family
            .as_deref()
            .is_none_or(|family| family.trim().is_empty())
        {
            self.effective_family = None;
            self.effective_file = None;
            self.effective_index = 0;
            return;
        }
        let imported = user_fonts_dir.map(cached_user_fonts).unwrap_or_default();
        match resolve_font_face(self.family.as_deref(), &imported) {
            Some(face) => {
                self.effective_family = Some(face.family);
                self.effective_file = face.file;
                self.effective_index = face.index;
            }
            None => {
                self.effective_family = None;
                self.effective_file = None;
                self.effective_index = 0;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        resolve_theme_from_paths_with_system_scheme, resolved_theme_json, EffectiveColorScheme,
        ThemeResolver,
    };
    use std::collections::BTreeSet;
    use std::sync::atomic::{AtomicU64, Ordering};

    struct LegacyInstalledFonts {
        families: Vec<String>,
        database: fontdb::Database,
    }

    /// Test-only reference scan used solely to prove parity between the targeted
    /// per-platform lookup and the legacy full `fontdb` scan.
    fn installed_fonts() -> &'static LegacyInstalledFonts {
        static FONTS: OnceLock<LegacyInstalledFonts> = OnceLock::new();
        FONTS.get_or_init(|| {
            let mut database = fontdb::Database::new();
            database.load_system_fonts();
            #[cfg(target_os = "windows")]
            if let Some(local_app_data) = std::env::var_os("LOCALAPPDATA") {
                database.load_fonts_dir(
                    std::path::PathBuf::from(local_app_data).join("Microsoft/Windows/Fonts"),
                );
            }
            #[cfg(target_os = "android")]
            {
                database.load_fonts_dir("/system/fonts");
                database.load_fonts_dir("/product/fonts");
            }
            #[cfg(target_os = "ios")]
            database.load_fonts_dir("/System/Library/Fonts");
            let families = database
                .faces()
                .flat_map(|face| face.families.iter())
                .map(|(family, _)| family.clone())
                .collect::<BTreeSet<_>>()
                .into_iter()
                .collect();
            LegacyInstalledFonts { families, database }
        })
    }

    fn legacy_find_system_face(
        choice: &str,
        system: &LegacyInstalledFonts,
    ) -> Option<ResolvedFontFace> {
        let family = system
            .families
            .iter()
            .find(|family| family.eq_ignore_ascii_case(choice))?
            .clone();
        #[cfg(target_os = "android")]
        let (file, index) = system
            .database
            .faces()
            .filter(|face| {
                face.style == fontdb::Style::Normal
                    && face.families.iter().any(|(name, _)| name == &family)
            })
            .min_by_key(|face| face.weight.0.abs_diff(400))
            .map(|face| {
                let file = match &face.source {
                    fontdb::Source::File(path) | fontdb::Source::SharedFile(path, _) => {
                        Some(path.to_string_lossy().into_owned())
                    }
                    fontdb::Source::Binary(_) => None,
                };
                (file, face.index)
            })
            .unwrap_or((None, 0));
        #[cfg(not(target_os = "android"))]
        let (file, index) = (None, 0);
        Some(ResolvedFontFace {
            family,
            file,
            index,
        })
    }

    fn legacy_resolve_font_face(
        family: Option<&str>,
        system: &LegacyInstalledFonts,
    ) -> Option<ResolvedFontFace> {
        let choices: Vec<_> = family
            .unwrap_or_default()
            .split(',')
            .map(str::trim)
            .filter(|family| !family.is_empty())
            .collect();
        for choice in &choices {
            if let Some(face) = legacy_find_system_face(choice, system) {
                return Some(face);
            }
        }
        for choice in &choices {
            let Some(class) = equivalent_font_families(choice) else {
                continue;
            };
            for equivalent in class {
                if let Some(face) = legacy_find_system_face(equivalent, system) {
                    return Some(face);
                }
            }
        }
        None
    }

    fn unique_temp_dir(label: &str) -> PathBuf {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "keytao-font-res-{label}-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn sfnt_checksum(data: &[u8]) -> u32 {
        data.chunks(4).fold(0u32, |sum, chunk| {
            let mut word = [0u8; 4];
            word[..chunk.len()].copy_from_slice(chunk);
            sum.wrapping_add(u32::from_be_bytes(word))
        })
    }

    fn build_name_table(family: &str, style: &str, ps_name: &str) -> Vec<u8> {
        let records = [(1u16, family), (2u16, style), (6u16, ps_name)];
        let mut string_data = Vec::new();
        let mut entries = Vec::new();
        for (name_id, text) in records {
            let offset = string_data.len() as u16;
            for unit in text.encode_utf16() {
                string_data.extend_from_slice(&unit.to_be_bytes());
            }
            let len = (string_data.len() as u16) - offset;
            entries.push((name_id, len, offset));
        }
        let header_len = 6 + entries.len() * 12;
        let mut table = Vec::with_capacity(header_len + string_data.len());
        table.extend_from_slice(&0u16.to_be_bytes()); // format 0
        table.extend_from_slice(&(entries.len() as u16).to_be_bytes());
        table.extend_from_slice(&(header_len as u16).to_be_bytes());
        for (name_id, len, offset) in entries {
            table.extend_from_slice(&3u16.to_be_bytes()); // Windows
            table.extend_from_slice(&1u16.to_be_bytes()); // Unicode BMP
            table.extend_from_slice(&0x0409u16.to_be_bytes()); // en-US
            table.extend_from_slice(&name_id.to_be_bytes());
            table.extend_from_slice(&len.to_be_bytes());
            table.extend_from_slice(&offset.to_be_bytes());
        }
        table.extend_from_slice(&string_data);
        table
    }

    fn build_minimal_ttf_tables(family: &str, weight: u16, italic: bool) -> Vec<([u8; 4], Vec<u8>)> {
        let style = if italic { "Italic" } else { "Regular" };
        let ps_name: String = format!("{family}-{style}")
            .chars()
            .filter(|ch| ch.is_ascii_alphanumeric() || *ch == '-')
            .collect();

        // OS/2 version 4 (96 bytes)
        let mut os2 = vec![0u8; 96];
        os2[0..2].copy_from_slice(&4u16.to_be_bytes());
        os2[4..6].copy_from_slice(&weight.to_be_bytes());
        os2[6..8].copy_from_slice(&5u16.to_be_bytes()); // Normal width
        let fs_selection: u16 = if italic { 0x0001 } else { 0x0040 };
        os2[62..64].copy_from_slice(&fs_selection.to_be_bytes());
        os2[64..66].copy_from_slice(&0x0041u16.to_be_bytes());
        os2[66..68].copy_from_slice(&0x0041u16.to_be_bytes());
        os2[68..70].copy_from_slice(&800i16.to_be_bytes());
        os2[70..72].copy_from_slice(&(-200i16).to_be_bytes());

        // cmap format 4 mapping 'A' (0x41) -> glyph 1
        let mut cmap = Vec::new();
        cmap.extend_from_slice(&0u16.to_be_bytes()); // version
        cmap.extend_from_slice(&1u16.to_be_bytes()); // numTables
        cmap.extend_from_slice(&3u16.to_be_bytes()); // platformID Windows
        cmap.extend_from_slice(&1u16.to_be_bytes()); // encodingID Unicode BMP
        cmap.extend_from_slice(&12u32.to_be_bytes()); // subtable offset
        let mut sub = Vec::new();
        sub.extend_from_slice(&4u16.to_be_bytes()); // format 4
        sub.extend_from_slice(&32u16.to_be_bytes()); // length
        sub.extend_from_slice(&0u16.to_be_bytes()); // language
        sub.extend_from_slice(&4u16.to_be_bytes()); // segCountX2 = 2 * 2
        sub.extend_from_slice(&4u16.to_be_bytes()); // searchRange
        sub.extend_from_slice(&1u16.to_be_bytes()); // entrySelector
        sub.extend_from_slice(&0u16.to_be_bytes()); // rangeShift
        sub.extend_from_slice(&0x0041u16.to_be_bytes()); // endCode[0]
        sub.extend_from_slice(&0xFFFFu16.to_be_bytes()); // endCode[1]
        sub.extend_from_slice(&0u16.to_be_bytes()); // reservedPad
        sub.extend_from_slice(&0x0041u16.to_be_bytes()); // startCode[0]
        sub.extend_from_slice(&0xFFFFu16.to_be_bytes()); // startCode[1]
        sub.extend_from_slice(&(-64i16).to_be_bytes()); // idDelta[0]: 0x41 - 64 = 1
        sub.extend_from_slice(&1i16.to_be_bytes()); // idDelta[1]
        sub.extend_from_slice(&0u16.to_be_bytes()); // idRangeOffset[0]
        sub.extend_from_slice(&0u16.to_be_bytes()); // idRangeOffset[1]
        cmap.extend_from_slice(&sub);

        // Simple triangle glyph 1 in glyf (24 bytes)
        let mut glyf = Vec::new();
        glyf.extend_from_slice(&1i16.to_be_bytes()); // numberOfContours = 1
        glyf.extend_from_slice(&0i16.to_be_bytes()); // xMin
        glyf.extend_from_slice(&0i16.to_be_bytes()); // yMin
        glyf.extend_from_slice(&500i16.to_be_bytes()); // xMax
        glyf.extend_from_slice(&700i16.to_be_bytes()); // yMax
        glyf.extend_from_slice(&2u16.to_be_bytes()); // endPtsOfContours[0] = 2 (3 pts)
        glyf.extend_from_slice(&0u16.to_be_bytes()); // instructionLength = 0
        // flags: all on-curve (0x01), 2-byte signed deltas
        glyf.extend_from_slice(&[0x01, 0x01, 0x01]);
        // x deltas: (0, +500, -250)
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&500i16.to_be_bytes());
        glyf.extend_from_slice(&(-250i16).to_be_bytes());
        // y deltas: (0, 0, +700)
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&700i16.to_be_bytes());
        while glyf.len() % 4 != 0 {
            glyf.push(0);
        }

        // loca (short format: offsets divided by 2)
        let mut loca = Vec::new();
        loca.extend_from_slice(&0u16.to_be_bytes()); // glyph 0 start
        loca.extend_from_slice(&0u16.to_be_bytes()); // glyph 1 start
        loca.extend_from_slice(&((glyf.len() / 2) as u16).to_be_bytes()); // glyph 1 end

        // head (54 bytes)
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
        head[50..52].copy_from_slice(&0i16.to_be_bytes()); // short loca

        // hhea (36 bytes)
        let mut hhea = vec![0u8; 36];
        hhea[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        hhea[4..6].copy_from_slice(&800i16.to_be_bytes());
        hhea[6..8].copy_from_slice(&(-200i16).to_be_bytes());
        hhea[10..12].copy_from_slice(&500u16.to_be_bytes());
        hhea[34..36].copy_from_slice(&2u16.to_be_bytes()); // numberOfHMetrics = 2

        // hmtx (8 bytes)
        let mut hmtx = Vec::new();
        for _ in 0..2 {
            hmtx.extend_from_slice(&500u16.to_be_bytes());
            hmtx.extend_from_slice(&0i16.to_be_bytes());
        }

        // maxp version 1.0 (32 bytes)
        let mut maxp = vec![0u8; 32];
        maxp[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        maxp[4..6].copy_from_slice(&2u16.to_be_bytes()); // numGlyphs = 2
        maxp[6..8].copy_from_slice(&3u16.to_be_bytes()); // maxPoints = 3
        maxp[8..10].copy_from_slice(&1u16.to_be_bytes()); // maxContours = 1

        // post version 3.0 (32 bytes)
        let mut post = vec![0u8; 32];
        post[0..4].copy_from_slice(&0x0003_0000u32.to_be_bytes());

        let name = build_name_table(family, style, &ps_name);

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

    fn build_minimal_ttf(family: &str, weight: u16, italic: bool) -> Vec<u8> {
        let tables = build_minimal_ttf_tables(family, weight, italic);
        let count = tables.len() as u16;
        let selector = (u16::BITS - 1 - count.leading_zeros()) as u16;
        let search_range = (1u16 << selector) * 16;
        let range_shift = count * 16 - search_range;

        let mut font = Vec::new();
        font.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        font.extend_from_slice(&count.to_be_bytes());
        font.extend_from_slice(&search_range.to_be_bytes());
        font.extend_from_slice(&selector.to_be_bytes());
        font.extend_from_slice(&range_shift.to_be_bytes());
        let dir_start = font.len();
        font.resize(dir_start + tables.len() * 16, 0);

        let mut head_offset = None;
        for (index, (tag, data)) in tables.iter().enumerate() {
            let offset = font.len();
            font.extend_from_slice(data);
            while font.len() % 4 != 0 {
                font.push(0);
            }
            if tag == b"head" {
                head_offset = Some(offset);
            }
            let entry = dir_start + index * 16;
            font[entry..entry + 4].copy_from_slice(tag);
            font[entry + 4..entry + 8].copy_from_slice(&sfnt_checksum(data).to_be_bytes());
            font[entry + 8..entry + 12].copy_from_slice(&(offset as u32).to_be_bytes());
            font[entry + 12..entry + 16].copy_from_slice(&(data.len() as u32).to_be_bytes());
        }
        if let Some(offset) = head_offset {
            let adj = 0xB1B0_AFBAu32.wrapping_sub(sfnt_checksum(&font));
            font[offset + 8..offset + 12].copy_from_slice(&adj.to_be_bytes());
        }
        font
    }

    fn build_minimal_ttc(faces: &[(&str, u16, bool)]) -> Vec<u8> {
        let face_tables: Vec<_> = faces
            .iter()
            .map(|&(family, weight, italic)| build_minimal_ttf_tables(family, weight, italic))
            .collect();
        let mut ttc = Vec::new();
        ttc.extend_from_slice(b"ttcf");
        ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        ttc.extend_from_slice(&(faces.len() as u32).to_be_bytes());
        let offsets_pos = ttc.len();
        ttc.resize(offsets_pos + faces.len() * 4, 0);

        let mut dir_starts = Vec::new();
        for (i, tables) in face_tables.iter().enumerate() {
            let face_offset = ttc.len() as u32;
            ttc[offsets_pos + i * 4..offsets_pos + (i + 1) * 4]
                .copy_from_slice(&face_offset.to_be_bytes());
            let count = tables.len() as u16;
            let selector = (u16::BITS - 1 - count.leading_zeros()) as u16;
            let search_range = (1u16 << selector) * 16;
            let range_shift = count * 16 - search_range;
            ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
            ttc.extend_from_slice(&count.to_be_bytes());
            ttc.extend_from_slice(&search_range.to_be_bytes());
            ttc.extend_from_slice(&selector.to_be_bytes());
            ttc.extend_from_slice(&range_shift.to_be_bytes());
            let dir_start = ttc.len();
            dir_starts.push(dir_start);
            ttc.resize(dir_start + tables.len() * 16, 0);
        }

        for (face_idx, tables) in face_tables.iter().enumerate() {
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

    #[test]
    fn portable_families_use_installed_equivalents_and_platform_default() {
        let installed =
            ["Microsoft YaHei", "SimSun", "KaiTi", "SimHei", "YouYuan"].map(str::to_owned);
        for (choice, expected) in [
            ("PingFang SC", "Microsoft YaHei"),
            ("Songti SC", "SimSun"),
            ("STKaiti", "KaiTi"),
            ("Heiti SC", "SimHei"),
            ("Yuanti SC", "YouYuan"),
            ("MICROSOFT YAHEI", "Microsoft YaHei"),
            ("Unknown Family", "System"),
        ] {
            assert_eq!(
                resolve_font_family(Some(choice), &installed, Some("System")).as_deref(),
                Some(expected)
            );
        }
        assert_eq!(resolve_font_family(None, &installed, None), None);
        assert_eq!(resolve_font_family(Some("PingFang SC"), &[], None), None);
    }

    #[test]
    fn explicit_fallback_order_precedes_equivalence_mapping() {
        let installed = ["Microsoft YaHei", "KaiTi", "Custom Font"].map(str::to_owned);
        for (choice, expected) in [
            ("PingFang SC, Custom Font, KaiTi", "Custom Font"),
            ("PingFang SC, KaiTi, Custom Font", "KaiTi"),
            ("Microsoft YaHei, KaiTi", "Microsoft YaHei"),
        ] {
            assert_eq!(
                resolve_font_family(Some(choice), &installed, None).as_deref(),
                Some(expected)
            );
        }
    }

    #[test]
    fn later_comma_choices_map_to_installed_equivalents() {
        let installed = ["Noto Sans CJK SC", "SimSun"].map(str::to_owned);
        for (choice, expected) in [
            ("SF Pro, PingFang SC, Microsoft YaHei", "Noto Sans CJK SC"),
            ("LXGW WenKai, Songti SC", "SimSun"),
            ("Kaiti SC, PingFang SC", "Noto Sans CJK SC"),
        ] {
            assert_eq!(
                resolve_font_family(Some(choice), &installed, None).as_deref(),
                Some(expected)
            );
        }
    }

    #[test]
    fn imported_font_precedes_system_font_and_sets_effective_file() {
        let system_family = installed_fonts()
            .families
            .iter()
            .find(|name| !name.starts_with('.') && name.is_ascii())
            .cloned()
            .expect("host has at least one ASCII system font");

        let dir = unique_temp_dir("imported-before-system");
        let theme_path = dir.join("theme.yaml");
        fs::write(&theme_path, format!("font:\n  family: \"{system_family}\"\n")).unwrap();

        // Without imported fonts: system font wins, and non-Android omits effectiveFile.
        let system_only = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            system_only.font.effective_family.as_deref(),
            Some(system_family.as_str())
        );
        #[cfg(not(target_os = "android"))]
        {
            assert_eq!(system_only.font.effective_file, None);
            assert_eq!(system_only.font.effective_index, 0);
        }

        // Place an imported font with the exact same family name in fonts/.
        let fonts_dir = user_fonts_dir(&theme_path);
        fs::create_dir_all(&fonts_dir).unwrap();
        let imported_file = fonts_dir.join("0123456789abcdef.ttf");
        fs::write(&imported_file, build_minimal_ttf(&system_family, 400, false)).unwrap();

        let with_imported = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            with_imported.font.effective_family.as_deref(),
            Some(system_family.as_str())
        );
        assert_eq!(
            with_imported.font.effective_file.as_deref(),
            Some(imported_file.to_string_lossy().as_ref())
        );
        assert_eq!(with_imported.font.effective_index, 0);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn imported_font_picks_normal_style_and_weight_nearest_400() {
        let dir = unique_temp_dir("weights");
        let theme_path = dir.join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);
        fs::create_dir_all(&fonts_dir).unwrap();
        fs::write(&theme_path, "font:\n  family: \"KeyTao Weight Test\"\n").unwrap();

        let italic_400 = fonts_dir.join("a-italic.ttf");
        let bold_700 = fonts_dir.join("b-bold.ttf");
        fs::write(&italic_400, build_minimal_ttf("KeyTao Weight Test", 400, true)).unwrap();
        fs::write(&bold_700, build_minimal_ttf("KeyTao Weight Test", 700, false)).unwrap();

        let resolved = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            resolved.font.effective_file.as_deref(),
            Some(bold_700.to_string_lossy().as_ref()),
            "normal style must beat italic even when italic is weight 400"
        );

        let regular_400 = fonts_dir.join("c-regular.ttf");
        fs::write(&regular_400, build_minimal_ttf("KeyTao Weight Test", 400, false)).unwrap();

        let resolved = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            resolved.font.effective_file.as_deref(),
            Some(regular_400.to_string_lossy().as_ref()),
            "normal weight 400 must beat normal weight 700"
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn imported_ttc_with_two_families_resolves_face_indices_and_json() {
        let dir = unique_temp_dir("ttc-two-families");
        let theme_path = dir.join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);
        fs::create_dir_all(&fonts_dir).unwrap();
        let ttc_path = fonts_dir.join("hand-copied-collection.ttc");
        fs::write(
            &ttc_path,
            build_minimal_ttc(&[
                ("KeyTao First Face", 400, false),
                ("KeyTao Second Face", 400, false),
            ]),
        )
        .unwrap();

        fs::write(&theme_path, "font:\n  family: \"KeyTao First Face\"\n").unwrap();
        let first = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(first.font.effective_family.as_deref(), Some("KeyTao First Face"));
        assert_eq!(
            first.font.effective_file.as_deref(),
            Some(ttc_path.to_string_lossy().as_ref())
        );
        assert_eq!(first.font.effective_index, 0);
        let first_json: serde_json::Value =
            serde_json::from_str(&resolved_theme_json(&first).unwrap()).unwrap();
        assert_eq!(
            first_json["font"]["effectiveFile"].as_str(),
            Some(ttc_path.to_string_lossy().as_ref())
        );
        assert!(first_json["font"].get("effectiveIndex").is_none());

        fs::write(&theme_path, "font:\n  family: \"KeyTao Second Face\"\n").unwrap();
        let second = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            second.font.effective_family.as_deref(),
            Some("KeyTao Second Face")
        );
        assert_eq!(
            second.font.effective_file.as_deref(),
            Some(ttc_path.to_string_lossy().as_ref())
        );
        assert_eq!(second.font.effective_index, 1);
        let second_json: serde_json::Value =
            serde_json::from_str(&resolved_theme_json(&second).unwrap()).unwrap();
        assert_eq!(
            second_json["font"]["effectiveFile"].as_str(),
            Some(ttc_path.to_string_lossy().as_ref())
        );
        assert_eq!(second_json["font"]["effectiveIndex"].as_u64(), Some(1));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn dot_prefixed_files_are_ignored_and_directory_changes_reload_in_process() {
        let dir = unique_temp_dir("reload-in-process");
        let theme_path = dir.join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);
        fs::write(&theme_path, "font:\n  family: \"KeyTao Live Font\"\n").unwrap();

        let resolver = ThemeResolver::with_system_scheme(
            None,
            Some(theme_path.clone()),
            Some(EffectiveColorScheme::Light),
        );

        // Absent fonts/ directory: resolves to None without creating or caching files.
        let initial = resolver.current();
        assert_eq!(initial.font.effective_family, None);
        assert_eq!(initial.font.effective_file, None);

        // Dot-prefixed files (.trash-*, .hidden) must be ignored.
        fs::create_dir_all(&fonts_dir).unwrap();
        fs::write(
            fonts_dir.join(".trash-old.ttf"),
            build_minimal_ttf("KeyTao Live Font", 400, false),
        )
        .unwrap();
        let hidden_only = resolver.current();
        assert_eq!(hidden_only.font.effective_family, None);
        assert_eq!(hidden_only.font.effective_file, None);

        // Adding a visible font file is observed immediately by the same ThemeResolver.
        let sig_before_add = user_fonts_dir_signature(&fonts_dir);
        let live_file = fonts_dir.join("live.ttf");
        fs::write(&live_file, build_minimal_ttf("KeyTao Live Font", 400, false)).unwrap();
        if user_fonts_dir_signature(&fonts_dir) == sig_before_add {
            // Coarse-mtime filesystems (e.g. Linux ext4 ~4 ms ticks) may keep the
            // same directory mtime across sub-millisecond writes in a unit test.
            std::thread::sleep(std::time::Duration::from_millis(15));
            let tick = fonts_dir.join(".tick");
            let _ = fs::write(&tick, b"");
            let _ = fs::remove_file(&tick);
        }
        let after_add = resolver.current();
        assert_eq!(
            after_add.font.effective_family.as_deref(),
            Some("KeyTao Live Font")
        );
        assert_eq!(
            after_add.font.effective_file.as_deref(),
            Some(live_file.to_string_lossy().as_ref())
        );

        // Unchanged directory must NOT re-parse font files on subsequent resolution.
        let parses_before = USER_FONT_PARSE_COUNT.with(std::cell::Cell::get);
        let repeated = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        let parses_after = USER_FONT_PARSE_COUNT.with(std::cell::Cell::get);
        assert_eq!(parses_before, parses_after);
        assert_eq!(repeated.font.effective_file, after_add.font.effective_file);

        // Removing the font file is observed immediately without a new process.
        let sig_before_remove = user_fonts_dir_signature(&fonts_dir);
        fs::remove_file(&live_file).unwrap();
        if user_fonts_dir_signature(&fonts_dir) == sig_before_remove {
            std::thread::sleep(std::time::Duration::from_millis(15));
            let tick = fonts_dir.join(".tick");
            let _ = fs::write(&tick, b"");
            let _ = fs::remove_file(&tick);
        }
        let after_remove = resolver.current();
        assert_eq!(after_remove.font.effective_family, None);
        assert_eq!(after_remove.font.effective_file, None);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn resolves_font_without_postscript_name_and_rejects_invalid_names_and_excess_ttc_faces() {
        let dir = unique_temp_dir("metadata-limits");
        let theme_path = dir.join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);
        fs::create_dir_all(&fonts_dir).unwrap();

        // 1) Valid font without POST_SCRIPT_NAME (name ID 6) must still resolve.
        let mut no_ps_tables = build_minimal_ttf_tables("NoPsFamily", 400, false);
        let mut string_data = Vec::new();
        for unit in "NoPsFamily".encode_utf16() {
            string_data.extend_from_slice(&unit.to_be_bytes());
        }
        let mut name_no_ps = Vec::new();
        name_no_ps.extend_from_slice(&0u16.to_be_bytes());
        name_no_ps.extend_from_slice(&1u16.to_be_bytes());
        name_no_ps.extend_from_slice(&(6u16 + 12u16).to_be_bytes());
        name_no_ps.extend_from_slice(&3u16.to_be_bytes());
        name_no_ps.extend_from_slice(&1u16.to_be_bytes());
        name_no_ps.extend_from_slice(&0x0409u16.to_be_bytes());
        name_no_ps.extend_from_slice(&1u16.to_be_bytes());
        name_no_ps.extend_from_slice(&(string_data.len() as u16).to_be_bytes());
        name_no_ps.extend_from_slice(&0u16.to_be_bytes());
        name_no_ps.extend_from_slice(&string_data);
        for (tag, data) in &mut no_ps_tables {
            if tag == b"name" {
                *data = name_no_ps.clone();
            }
        }
        // Pack single SFNT without PS name.
        let count = no_ps_tables.len() as u16;
        let selector = (u16::BITS - 1 - count.leading_zeros()) as u16;
        let search_range = (1u16 << selector) * 16;
        let range_shift = count * 16 - search_range;
        let mut no_ps_font = Vec::new();
        no_ps_font.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        no_ps_font.extend_from_slice(&count.to_be_bytes());
        no_ps_font.extend_from_slice(&search_range.to_be_bytes());
        no_ps_font.extend_from_slice(&selector.to_be_bytes());
        no_ps_font.extend_from_slice(&range_shift.to_be_bytes());
        let dir_start = no_ps_font.len();
        no_ps_font.resize(dir_start + no_ps_tables.len() * 16, 0);
        for (idx, (tag, data)) in no_ps_tables.iter().enumerate() {
            let offset = no_ps_font.len();
            no_ps_font.extend_from_slice(data);
            while no_ps_font.len() % 4 != 0 {
                no_ps_font.push(0);
            }
            let entry = dir_start + idx * 16;
            no_ps_font[entry..entry + 4].copy_from_slice(tag);
            no_ps_font[entry + 4..entry + 8].copy_from_slice(&sfnt_checksum(data).to_be_bytes());
            no_ps_font[entry + 8..entry + 12].copy_from_slice(&(offset as u32).to_be_bytes());
            no_ps_font[entry + 12..entry + 16].copy_from_slice(&(data.len() as u32).to_be_bytes());
        }
        let no_ps_path = fonts_dir.join("no-ps.ttf");
        fs::write(&no_ps_path, &no_ps_font).unwrap();

        // 2) Fonts with invalid names (NUL, control char, >100 chars) must be ignored.
        let long_name = "L".repeat(101);
        fs::write(fonts_dir.join("nul.ttf"), build_minimal_ttf("Bad\0Name", 400, false)).unwrap();
        fs::write(fonts_dir.join("ctrl.ttf"), build_minimal_ttf("Bad\nName", 400, false)).unwrap();
        fs::write(fonts_dir.join("long.ttf"), build_minimal_ttf(&long_name, 400, false)).unwrap();

        // 3) TTC with duplicate/excessive face offsets (> 128 faces) must be ignored.
        let mut bad_ttc = Vec::new();
        let face_count: u32 = 200;
        bad_ttc.extend_from_slice(b"ttcf");
        bad_ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        bad_ttc.extend_from_slice(&face_count.to_be_bytes());
        let face_offset = 12 + face_count * 4;
        for _ in 0..face_count {
            bad_ttc.extend_from_slice(&face_offset.to_be_bytes());
        }
        let dup_tables = build_minimal_ttf_tables("DupOverLimitTTC", 400, false);
        let dcount = dup_tables.len() as u16;
        let dsel = (u16::BITS - 1 - dcount.leading_zeros()) as u16;
        let dsr = (1u16 << dsel) * 16;
        bad_ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        bad_ttc.extend_from_slice(&dcount.to_be_bytes());
        bad_ttc.extend_from_slice(&dsr.to_be_bytes());
        bad_ttc.extend_from_slice(&dsel.to_be_bytes());
        bad_ttc.extend_from_slice(&(dcount * 16 - dsr).to_be_bytes());
        let dstart = bad_ttc.len();
        bad_ttc.resize(dstart + dup_tables.len() * 16, 0);
        for (idx, (tag, data)) in dup_tables.iter().enumerate() {
            let offset = bad_ttc.len();
            bad_ttc.extend_from_slice(data);
            while bad_ttc.len() % 4 != 0 {
                bad_ttc.push(0);
            }
            let entry = dstart + idx * 16;
            bad_ttc[entry..entry + 4].copy_from_slice(tag);
            bad_ttc[entry + 4..entry + 8].copy_from_slice(&sfnt_checksum(data).to_be_bytes());
            bad_ttc[entry + 8..entry + 12].copy_from_slice(&(offset as u32).to_be_bytes());
            bad_ttc[entry + 12..entry + 16].copy_from_slice(&(data.len() as u32).to_be_bytes());
        }
        fs::write(fonts_dir.join("dup.ttc"), &bad_ttc).unwrap();

        fs::write(&theme_path, "font:\n  family: \"NoPsFamily\"\n").unwrap();
        let r_no_ps = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(r_no_ps.font.effective_family.as_deref(), Some("NoPsFamily"));
        assert_eq!(
            r_no_ps.font.effective_file.as_deref(),
            Some(no_ps_path.to_string_lossy().as_ref())
        );

        for rejected in ["Bad\0Name", "Bad\nName", long_name.as_str(), "DupOverLimitTTC"] {
            fs::write(
                &theme_path,
                format!("font:\n  family: {}\n", serde_json::to_string(rejected).unwrap()),
            )
            .unwrap();
            let r = resolve_theme_from_paths_with_system_scheme(
                None,
                Some(&theme_path),
                EffectiveColorScheme::Light,
            );
            assert_eq!(
                r.font.effective_file, None,
                "invalid font {rejected:?} must be ignored by resolver"
            );
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn large_100mb_font_reads_only_headers_and_per_file_cache_reads_only_new_file() {
        let dir = unique_temp_dir("bounded-and-per-file-cache");
        let theme_path = dir.join("theme.yaml");
        let fonts_dir = user_fonts_dir(&theme_path);
        fs::create_dir_all(&fonts_dir).unwrap();

        // 1) 100 MiB file (valid TTF header + tables at offset 0, extended to 100 MiB)
        //    must resolve while reading only a few kilobytes, never the whole file.
        let base_ttf = build_minimal_ttf("GiantSparseFont", 400, false);
        let giant_path = fonts_dir.join("0000000000000001.ttf");
        {
            let mut file = fs::File::create(&giant_path).unwrap();
            std::io::Write::write_all(&mut file, &base_ttf).unwrap();
            file.set_len(MAX_USER_FONT_BYTES).unwrap();
        }
        fs::write(&theme_path, "font:\n  family: \"GiantSparseFont\"\n").unwrap();

        let bytes_before = USER_FONT_BYTES_READ.with(std::cell::Cell::get);
        let resolved = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        let bytes_delta = USER_FONT_BYTES_READ.with(std::cell::Cell::get) - bytes_before;
        assert_eq!(resolved.font.effective_family.as_deref(), Some("GiantSparseFont"));
        assert!(
            bytes_delta > 0 && bytes_delta < 64 * 1024,
            "100 MiB font should read only headers/metadata, read {bytes_delta} bytes"
        );

        // 2) Per-file cache: populate 500 files, then add 1 new file -> only 1 file read!
        let dir500 = unique_temp_dir("per-file-cache-500");
        let theme500 = dir500.join("theme.yaml");
        let fonts500 = user_fonts_dir(&theme500);
        fs::create_dir_all(&fonts500).unwrap();
        for i in 0..500u32 {
            fs::write(
                fonts500.join(format!("{i:016x}.ttf")),
                build_minimal_ttf(&format!("PoolFont{i:03}"), 400, false),
            )
            .unwrap();
        }
        fs::write(&theme500, "font:\n  family: \"PoolFont499\"\n").unwrap();
        let r0 = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme500),
            EffectiveColorScheme::Light,
        );
        assert_eq!(r0.font.effective_family.as_deref(), Some("PoolFont499"));

        // Unchanged directory: 0 file reads.
        let reads_before_unchanged = USER_FONT_FILE_READ_COUNT.with(std::cell::Cell::get);
        let _ = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme500),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            USER_FONT_FILE_READ_COUNT.with(std::cell::Cell::get) - reads_before_unchanged,
            0,
            "unchanged 500-file dir must read 0 files"
        );

        // Add 1 new file among 500: exactly 1 file read!
        fs::write(
            fonts500.join("ffffffffffffffff.ttf"),
            build_minimal_ttf("PoolFont500", 400, false),
        )
        .unwrap();
        fs::write(&theme500, "font:\n  family: \"PoolFont500\"\n").unwrap();
        let reads_before_add = USER_FONT_FILE_READ_COUNT.with(std::cell::Cell::get);
        let r1 = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme500),
            EffectiveColorScheme::Light,
        );
        let reads_on_add = USER_FONT_FILE_READ_COUNT.with(std::cell::Cell::get) - reads_before_add;
        assert_eq!(r1.font.effective_family.as_deref(), Some("PoolFont500"));
        assert_eq!(
            reads_on_add, 1,
            "adding 1 file among 500 must read exactly 1 file, read {reads_on_add}"
        );

        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&dir500);
    }

    #[test]
    fn targeted_lookup_matches_legacy_fontdb_scan_for_all_installed_families() {
        let system = installed_fonts();
        let total_faces = system.database.len();

        // Collect each family's primary family name and source path from fontdb.
        let mut primary_families = BTreeSet::new();
        let mut family_sources: HashMap<&str, (&str, String)> = HashMap::new();
        for face in system.database.faces() {
            let Some((primary, _)) = face.families.first() else {
                continue;
            };
            primary_families.insert(primary.as_str());
            let src = match &face.source {
                fontdb::Source::File(p) | fontdb::Source::SharedFile(p, _) => {
                    p.display().to_string()
                }
                fontdb::Source::Binary(_) => "<bin>".to_owned(),
            };
            for (name, _) in &face.families {
                family_sources
                    .entry(name.as_str())
                    .or_insert((primary.as_str(), src.clone()));
            }
        }

        let mut total_user_families = 0usize;
        let mut primary_count = 0usize;
        let mut primary_matched = 0usize;
        let mut alias_count = 0usize;
        let mut alias_matched = 0usize;
        let mut dot_count = 0usize;
        let mut unexpected_primary_diffs = Vec::new();
        let mut alias_diffs = Vec::new();
        let mut case_diffs = Vec::new();

        for family in &system.families {
            if family.starts_with('.') {
                dot_count += 1;
                continue;
            }
            total_user_families += 1;
            let expected = legacy_find_system_face(family, system).map(|f| f.family);
            let actual = system_font_lookup::find_system_face(family).map(|f| f.family);
            let actual_uncached =
                system_font_lookup::find_system_face_uncached(family).map(|f| f.family);
            assert_eq!(
                actual, actual_uncached,
                "always_installed_family fast path diverged from OS query for {family:?}"
            );

            let is_primary = primary_families.contains(family.as_str());
            let (primary, src) = family_sources
                .get(family.as_str())
                .map(|(p, s)| (*p, s.as_str()))
                .unwrap_or(("", ""));
            if is_primary {
                primary_count += 1;
                if actual == expected {
                    primary_matched += 1;
                } else {
                    // On macOS, CoreText does not activate hidden System Font (SFNS.ttf)
                    // or Linux CBDT/CBLC bitmap emoji fonts (NotoColorEmoji.ttf).
                    let known_macos_unactivated = cfg!(target_os = "macos")
                        && (primary == "System Font"
                            || src.ends_with("SFNS.ttf")
                            || src.ends_with("NotoColorEmoji.ttf"));
                    if !known_macos_unactivated {
                        unexpected_primary_diffs.push((
                            family.clone(),
                            expected.clone(),
                            actual.clone(),
                            src.to_owned(),
                        ));
                    }
                }
            } else {
                alias_count += 1;
                if actual == expected {
                    alias_matched += 1;
                } else {
                    alias_diffs.push((
                        family.clone(),
                        primary.to_owned(),
                        expected.clone(),
                        actual.clone(),
                    ));
                }
            }

            // Whenever the targeted lookup matches an ASCII family, its upper/lowercase
            // forms must return the exact same canonical casing as fontdb.
            if actual.is_some() && family.is_ascii() {
                for variant in [family.to_ascii_lowercase(), family.to_ascii_uppercase()] {
                    let exp_var = legacy_find_system_face(&variant, system).map(|f| f.family);
                    let act_var = system_font_lookup::find_system_face(&variant).map(|f| f.family);
                    if act_var != exp_var {
                        case_diffs.push((variant, exp_var, act_var));
                    }
                }
            }
        }

        // All 13 built-in themes + explicit comma lists + localized CJK names + unknowns.
        let mut preset_and_comma_cases: Vec<String> = vec![
            "".to_owned(),
            "Noto Serif SC, Songti SC, STSong, SimSun, serif".to_owned(),
            "Menlo, SF Mono, Cascadia Mono, Consolas, Droid Sans Mono, DejaVu Sans Mono, Noto Sans Mono, Courier New".to_owned(),
            "Missing KeyTao Font, PingFang SC".to_owned(),
            "Missing KeyTao Font, 楷体-简".to_owned(),
            "Missing KeyTao Font, 宋体-简".to_owned(),
            "Missing KeyTao Font, 微软雅黑".to_owned(),
            "NoSuchKeyTaoFont, AnotherMissingFont".to_owned(),
        ];
        for class in EQUIVALENT_FAMILIES {
            for &name in *class {
                preset_and_comma_cases.push(name.to_owned());
                if name.is_ascii() {
                    preset_and_comma_cases.push(name.to_ascii_lowercase());
                    preset_and_comma_cases.push(name.to_ascii_uppercase());
                }
            }
        }

        let mut probe_diffs = Vec::new();
        for input in &preset_and_comma_cases {
            let expected = legacy_resolve_font_face(Some(input), system);
            let actual = resolve_font_face(Some(input), &[]);
            if actual != expected {
                // On macOS, CoreText cannot load third-party Chinese-only name records
                // (思源黑体 / 思源宋体 / 文泉驿正黑) directly by their Chinese string so
                // resolution falls through to the CoreText-loadable CJK equivalent; and
                // CoreText DOES resolve 华文楷体 directly (which fontdb misses due to
                // Mac-Chinese encoding).
                let known_macos_localized = cfg!(target_os = "macos")
                    && matches!(
                        input.as_str(),
                        "思源黑体" | "思源宋体" | "文泉驿正黑" | "华文楷体"
                    )
                    && actual.is_some();
                if !known_macos_localized {
                    probe_diffs.push((input.clone(), expected, actual));
                }
            }
        }

        eprintln!(
            "font_parity_table({}): faces={total_faces} user_families={total_user_families} \
             primary={primary_matched}/{primary_count} aliases={alias_matched}/{alias_count} \
             dot_skipped={dot_count} unexpected_primary_diffs={} case_diffs={} probe_diffs={}",
            std::env::consts::OS,
            unexpected_primary_diffs.len(),
            case_diffs.len(),
            probe_diffs.len(),
        );

        assert!(
            unexpected_primary_diffs.is_empty(),
            "unexpected primary family mismatches ({}): {:?}",
            unexpected_primary_diffs.len(),
            &unexpected_primary_diffs[..unexpected_primary_diffs.len().min(20)]
        );
        assert!(
            case_diffs.is_empty(),
            "case-insensitive mismatches ({}): {:?}",
            case_diffs.len(),
            &case_diffs[..case_diffs.len().min(20)]
        );
        assert!(
            probe_diffs.is_empty(),
            "preset/equivalent/comma/unknown mismatches: {probe_diffs:?}"
        );
        // On macOS, explicitly verify the core Apple CJK localized names resolve directly.
        #[cfg(target_os = "macos")]
        for localized in ["苹方-简", "宋体-简", "楷体-简", "黑体-简", "圆体-简"] {
            if legacy_find_system_face(localized, system).is_some() {
                assert_eq!(
                    resolve_font_face(Some(localized), &[]).map(|f| f.family),
                    Some(localized.to_owned()),
                    "macOS localized family {localized:?} must resolve directly"
                );
            }
        }
    }

    #[test]
    fn all_thirteen_built_in_themes_match_legacy_font_resolution() {
        let system = installed_fonts();
        let built_in_sources: &[(&str, &str)] = &[
            ("keytao.blank", include_str!("../presets/blank.json")),
            ("keytao.peach", include_str!("../presets/peach.json")),
            ("keytao.phosphor", include_str!("../presets/phosphor.json")),
            ("keytao.flow", include_str!("../presets/flow.json")),
            ("keytao.keycap", include_str!("../presets/keycap.json")),
            ("keytao.ridge", include_str!("../presets/ridge.json")),
            ("keytao.sky", include_str!("../presets/sky.json")),
            ("keytao.leaves", include_str!("../presets/leaves.json")),
            (
                "keytao.material-you",
                r#"{"version":3,"meta":{"id":"keytao.material-you","name":"Material You","appearance":"both"}}"#,
            ),
            (
                "keytao.liquid-glass",
                include_str!("../presets/liquid-glass.yaml"),
            ),
            ("keytao.macos", include_str!("../presets/macos.yaml")),
            ("keytao.windows", include_str!("../presets/windows.yaml")),
            ("keytao.gnome", include_str!("../presets/gnome.yaml")),
        ];
        assert_eq!(built_in_sources.len(), 13);
        for &(id, yaml) in built_in_sources {
            let source = crate::source::parse_theme_source_yaml(yaml).unwrap();
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let resolved = crate::source::resolve_theme_source(&source, scheme);
                let expected = legacy_resolve_font_face(resolved.font.family.as_deref(), system);
                assert_eq!(
                    resolved.font.effective_family,
                    expected.as_ref().map(|f| f.family.clone()),
                    "built-in theme {id} ({scheme:?}) effective_family mismatch"
                );
                assert_eq!(
                    resolved.font.effective_file,
                    expected.as_ref().and_then(|f| f.file.clone()),
                    "built-in theme {id} ({scheme:?}) effective_file mismatch"
                );
                assert_eq!(
                    resolved.font.effective_index,
                    expected.as_ref().map_or(0, |f| f.index),
                    "built-in theme {id} ({scheme:?}) effective_index mismatch"
                );
            }
        }
    }

    #[test]
    fn android_fonts_xml_resolves_only_candidate_files_with_exact_file_and_index() {
        let dir = unique_temp_dir("android-xml");
        let sys_fonts = dir.join("system_fonts");
        let prod_fonts = dir.join("product_fonts");
        fs::create_dir_all(&sys_fonts).unwrap();
        fs::create_dir_all(&prod_fonts).unwrap();

        let roboto_reg = sys_fonts.join("Roboto-Regular.ttf");
        let roboto_bold = sys_fonts.join("Roboto-Bold.ttf");
        let roboto_italic = sys_fonts.join("Roboto-Italic.ttf");
        let cjk_ttc = sys_fonts.join("NotoSansCJK-Regular.ttc");
        let mono_ttf = sys_fonts.join("DroidSansMono.ttf");
        let unrelated_ttf = sys_fonts.join("NotoSansArabic-Regular.ttf");
        let oem_ttf = prod_fonts.join("HarmonyOS_Sans_SC.ttf");

        fs::write(&roboto_reg, build_minimal_ttf("Roboto", 400, false)).unwrap();
        fs::write(&roboto_bold, build_minimal_ttf("Roboto", 700, false)).unwrap();
        fs::write(&roboto_italic, build_minimal_ttf("Roboto", 400, true)).unwrap();
        fs::write(
            &cjk_ttc,
            build_minimal_ttc(&[
                ("Noto Sans CJK JP", 400, false),
                ("Noto Sans CJK KR", 400, false),
                ("Noto Sans CJK SC", 400, false),
            ]),
        )
        .unwrap();
        fs::write(&mono_ttf, build_minimal_ttf("Droid Sans Mono", 400, false)).unwrap();
        fs::write(
            &unrelated_ttf,
            build_minimal_ttf("Noto Sans Arabic", 400, false),
        )
        .unwrap();
        fs::write(&oem_ttf, build_minimal_ttf("HarmonyOS Sans SC", 400, false)).unwrap();

        let xml = r#"<?xml version="1.0" encoding="utf-8"?>
<!-- Android fonts.xml fixture -->
<familyset version="23">
  <family name="sans-serif">
    <font weight="400" style="normal">Roboto-Regular.ttf
      <axis tag="wght" stylevalue="400" />
    </font>
    <font weight="700" style="normal">Roboto-Bold.ttf</font>
    <font weight="400" style="italic">Roboto-Italic.ttf</font>
  </family>
  <alias name="arial" to="sans-serif" />
  <family name="monospace">
    <font weight="400" style="normal">DroidSansMono.ttf</font>
  </family>
  <family lang="ar">
    <font weight="400" style="normal">NotoSansArabic-Regular.ttf</font>
  </family>
  <family lang="zh-Hans">
    <font weight="400" style="normal" index="2">NotoSansCJK-Regular.ttc</font>
    <font weight="400" style="normal">HarmonyOS_Sans_SC.ttf</font>
  </family>
</familyset>"#;

        let mut index = system_font_lookup::android::AndroidFontIndex::default();
        system_font_lookup::android::parse_android_fonts_xml(
            xml,
            &[sys_fonts.as_path(), prod_fonts.as_path()],
            &mut index,
        );
        let cache = Mutex::new(HashMap::new());

        let roboto = system_font_lookup::android::find_face_in_index("roboto", &index, &cache)
            .expect("Roboto resolved");
        assert_eq!(roboto.family, "Roboto");
        assert_eq!(
            roboto.file.as_deref(),
            Some(roboto_reg.to_string_lossy().as_ref())
        );
        assert_eq!(roboto.index, 0);

        let cjk =
            system_font_lookup::android::find_face_in_index("Noto Sans CJK SC", &index, &cache)
                .expect("Noto Sans CJK SC resolved");
        assert_eq!(cjk.family, "Noto Sans CJK SC");
        assert_eq!(
            cjk.file.as_deref(),
            Some(cjk_ttc.to_string_lossy().as_ref())
        );
        assert_eq!(cjk.index, 2);

        let mono =
            system_font_lookup::android::find_face_in_index("Droid Sans Mono", &index, &cache)
                .expect("Droid Sans Mono resolved");
        assert_eq!(mono.family, "Droid Sans Mono");
        assert_eq!(
            mono.file.as_deref(),
            Some(mono_ttf.to_string_lossy().as_ref())
        );
        assert_eq!(mono.index, 0);

        let oem =
            system_font_lookup::android::find_face_in_index("HarmonyOS Sans SC", &index, &cache)
                .expect("HarmonyOS Sans SC resolved");
        assert_eq!(oem.family, "HarmonyOS Sans SC");
        assert_eq!(
            oem.file.as_deref(),
            Some(oem_ttf.to_string_lossy().as_ref())
        );

        // Unrelated script font (Arabic) must never have been opened during the queries above.
        assert!(
            !cache.lock().unwrap().contains_key(&unrelated_ttf),
            "unrelated Arabic font must not be opened"
        );

        assert_eq!(
            system_font_lookup::android::find_face_in_index("Nonexistent Font", &index, &cache),
            None
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn disk_cached_scan_writes_atomically_ignores_corrupt_cache_and_invalidates_on_change() {
        let dir = unique_temp_dir("cached-scan");
        let fonts_dir = dir.join("sysfonts");
        let cache_file = dir.join("cache/system-fonts-v1.json");
        fs::create_dir_all(&fonts_dir).unwrap();
        fs::write(
            fonts_dir.join("a.ttf"),
            build_minimal_ttf("Alpha Sans", 400, false),
        )
        .unwrap();

        let found = system_font_lookup::cached_scan::find_family_in_dirs(
            "alpha sans",
            &[fonts_dir.clone()],
            Some(&cache_file),
        );
        assert_eq!(found.as_deref(), Some("Alpha Sans"));
        assert!(cache_file.is_file());

        // Corrupt cache file must be ignored cleanly and rebuilt.
        fs::write(&cache_file, b"{corrupt json").unwrap();
        let rebuilt = system_font_lookup::cached_scan::find_family_in_dirs(
            "ALPHA SANS",
            &[fonts_dir.clone()],
            Some(&cache_file),
        );
        assert_eq!(rebuilt.as_deref(), Some("Alpha Sans"));

        // Adding a font updates the directory stamp and invalidates the cache.
        std::thread::sleep(std::time::Duration::from_millis(15));
        fs::write(
            fonts_dir.join("b.ttf"),
            build_minimal_ttf("Beta Serif", 400, false),
        )
        .unwrap();
        let added = system_font_lookup::cached_scan::find_family_in_dirs(
            "beta serif",
            &[fonts_dir.clone()],
            Some(&cache_file),
        );
        assert_eq!(added.as_deref(), Some("Beta Serif"));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn css_face_selection_matches_fontdb_weight_and_style_rules() {
        use system_font_lookup::{FaceDescriptor, FaceStyle, select_best_face};
        let faces = [
            FaceDescriptor {
                stretch: 5,
                style: FaceStyle::Normal,
                weight: 300,
            },
            FaceDescriptor {
                stretch: 5,
                style: FaceStyle::Normal,
                weight: 400,
            },
            FaceDescriptor {
                stretch: 5,
                style: FaceStyle::Italic,
                weight: 400,
            },
            FaceDescriptor {
                stretch: 5,
                style: FaceStyle::Normal,
                weight: 700,
            },
        ];
        assert_eq!(select_best_face(&faces, 100, 5, FaceStyle::Normal), Some(0));
        assert_eq!(select_best_face(&faces, 300, 5, FaceStyle::Normal), Some(0));
        assert_eq!(select_best_face(&faces, 400, 5, FaceStyle::Normal), Some(1));
        assert_eq!(select_best_face(&faces, 500, 5, FaceStyle::Normal), Some(1));
        assert_eq!(select_best_face(&faces, 600, 5, FaceStyle::Normal), Some(3));
        assert_eq!(select_best_face(&faces, 700, 5, FaceStyle::Normal), Some(3));
        assert_eq!(select_best_face(&faces, 900, 5, FaceStyle::Normal), Some(3));
    }

    /// Failing proof for review finding #1 (Android):
    /// 1) Fonts present in `/system/fonts` or `/product/fonts` that are not listed
    ///    in `fonts.xml` / `fonts_customization.xml` (such as OEM / theme-store
    ///    fonts or Android 16's `RobotoStatic-Regular.ttf`) are listed by the App's
    ///    `fontdb` picker, yet `android::find_face_in_index` returns `None`.
    /// 2) Even fonts explicitly listed in `fonts.xml` return `None` when their
    ///    OpenType family name tokens do not appear verbatim in the filename stem
    ///    (e.g. `MiSans.ttf` -> `MiSans VF`, `MTLmr3m.ttf` -> `MotoyaLMaru`,
    ///    `SourceHanSerifCN-Regular.otf` -> `Source Han Serif SC`,
    ///    `NotoSansCJK-Regular.ttc` -> `Noto Sans Mono CJK SC`,
    ///    `FZLanTing.ttf` -> `方正兰亭黑`).
    #[test]
    fn android_lookup_matches_fontdb_for_unlisted_oem_fonts_and_mismatched_stems() {
        let dir = unique_temp_dir("android-proof-gaps");
        let sys_fonts = dir.join("system_fonts");
        let prod_fonts = dir.join("product_fonts");
        fs::create_dir_all(&sys_fonts).unwrap();
        fs::create_dir_all(&prod_fonts).unwrap();

        // Unlisted in fonts.xml (real Android 16 / OEM / product cases)
        fs::write(
            prod_fonts.join("OEMSansSC.ttf"),
            build_minimal_ttf("OEM Sans SC", 400, false),
        )
        .unwrap();
        fs::write(
            sys_fonts.join("RobotoStatic-Regular.ttf"),
            build_minimal_ttf("RobotoStatic", 400, false),
        )
        .unwrap();

        // Listed in fonts.xml, but OpenType family name does not match filename stem heuristic
        fs::write(
            sys_fonts.join("MiSans.ttf"),
            build_minimal_ttf("MiSans VF", 400, false),
        )
        .unwrap();
        fs::write(
            sys_fonts.join("MTLmr3m.ttf"),
            build_minimal_ttf("MotoyaLMaru", 400, false),
        )
        .unwrap();
        fs::write(
            sys_fonts.join("SourceHanSerifCN-Regular.otf"),
            build_minimal_ttf("Source Han Serif SC", 400, false),
        )
        .unwrap();
        fs::write(
            sys_fonts.join("NotoSansCJK-Regular.ttc"),
            build_minimal_ttc(&[
                ("Noto Sans CJK SC", 400, false),
                ("Noto Sans Mono CJK SC", 400, false),
            ]),
        )
        .unwrap();
        fs::write(
            prod_fonts.join("FZLanTing.ttf"),
            build_minimal_ttf("方正兰亭黑", 400, false),
        )
        .unwrap();

        let xml = r#"<?xml version="1.0" encoding="utf-8"?>
<familyset version="23">
  <family name="mi-sans">
    <font weight="400" style="normal">MiSans.ttf</font>
  </family>
  <family lang="ja">
    <font weight="400" style="normal">MTLmr3m.ttf</font>
  </family>
  <family lang="zh-Hans">
    <font weight="400" style="normal" index="0">NotoSansCJK-Regular.ttc</font>
    <font weight="400" style="normal">SourceHanSerifCN-Regular.otf</font>
  </family>
  <family name="oem-sans">
    <font weight="400" style="normal">FZLanTing.ttf</font>
  </family>
</familyset>"#;

        let mut db = fontdb::Database::new();
        db.load_fonts_dir(&sys_fonts);
        db.load_fonts_dir(&prod_fonts);

        let mut index = system_font_lookup::android::AndroidFontIndex::default();
        system_font_lookup::android::parse_android_fonts_xml(
            xml,
            &[sys_fonts.as_path(), prod_fonts.as_path()],
            &mut index,
        );
        let cache = Mutex::new(HashMap::new());

        let cases = [
            "OEM Sans SC",
            "RobotoStatic",
            "MiSans VF",
            "MotoyaLMaru",
            "Source Han Serif SC",
            "Noto Sans Mono CJK SC",
            "方正兰亭黑",
        ];
        let mut misses = Vec::new();
        for family in cases {
            let legacy_found = db.faces().any(|f| {
                f.style == fontdb::Style::Normal && f.families.iter().any(|(n, _)| n == family)
            });
            assert!(legacy_found, "legacy fontdb scan must find {family:?}");
            let actual = system_font_lookup::android::find_face_in_index(family, &index, &cache);
            if actual.as_ref().map(|f| f.family.as_str()) != Some(family) {
                misses.push((family, actual));
            }
        }
        let _ = fs::remove_dir_all(&dir);
        assert!(
            misses.is_empty(),
            "Android XML lookup missed {}/{} families found by fontdb/picker: {:?}",
            misses.len(),
            cases.len(),
            misses
        );
    }
}
