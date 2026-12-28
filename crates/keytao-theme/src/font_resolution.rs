//! Resolve portable theme family choices against imported and system fonts.
use crate::FontTheme;
use std::{
    collections::{BTreeSet, HashMap},
    ffi::{OsStr, OsString},
    fs,
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
    time::{SystemTime, UNIX_EPOCH},
};

const MAX_USER_FONT_BYTES: u64 = 100 * 1024 * 1024;
const MAX_CACHED_FONT_DIRS: usize = 64;

#[cfg(test)]
static USER_FONT_PARSE_COUNT: std::sync::atomic::AtomicUsize =
    std::sync::atomic::AtomicUsize::new(0);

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

struct InstalledFonts {
    families: Vec<String>,
    database: fontdb::Database,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct DirEntryStamp {
    name: OsString,
    size: u64,
    modified: Option<SystemTime>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct UserFontFace {
    families: Vec<String>,
    file: PathBuf,
    index: u32,
    weight: u16,
    normal_style: bool,
}

struct CachedUserFonts {
    fingerprint: Vec<DirEntryStamp>,
    faces: Arc<Vec<UserFontFace>>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct ResolvedFontFace {
    family: String,
    file: Option<String>,
    index: u32,
}

pub fn system_font_database() -> &'static fontdb::Database {
    &installed_fonts().database
}

fn installed_fonts() -> &'static InstalledFonts {
    static FONTS: OnceLock<InstalledFonts> = OnceLock::new();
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
        InstalledFonts {
            families,
            database,
        }
    })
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

pub(crate) fn user_fonts_dir_signature(dir: &Path) -> String {
    let Some(stamps) = scan_dir_fingerprint(dir) else {
        return format!("{}:missing", dir.display());
    };
    let mut signature = format!("{}:", dir.display());
    for stamp in stamps {
        let nanos = stamp
            .modified
            .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map(|duration| duration.as_nanos())
            .unwrap_or_default();
        signature.push_str(&stamp.name.to_string_lossy());
        signature.push(':');
        signature.push_str(&stamp.size.to_string());
        signature.push(':');
        signature.push_str(&nanos.to_string());
        signature.push(';');
    }
    signature
}

fn user_fonts_cache() -> &'static Mutex<HashMap<PathBuf, CachedUserFonts>> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, CachedUserFonts>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn parse_user_fonts(dir: &Path, stamps: &[DirEntryStamp]) -> Vec<UserFontFace> {
    #[cfg(test)]
    USER_FONT_PARSE_COUNT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let mut faces = Vec::new();
    for stamp in stamps {
        if stamp.size == 0 || stamp.size > MAX_USER_FONT_BYTES {
            continue;
        }
        let path = dir.join(&stamp.name);
        let Ok(bytes) = fs::read(&path) else {
            continue;
        };
        if bytes.is_empty() || bytes.len() as u64 > MAX_USER_FONT_BYTES {
            continue;
        }
        let mut db = fontdb::Database::new();
        db.load_font_data(bytes);
        for face in db.faces() {
            let families: Vec<String> = face
                .families
                .iter()
                .map(|(name, _)| name.trim())
                .filter(|name| !name.is_empty() && !name.starts_with('.'))
                .map(str::to_owned)
                .collect();
            if families.is_empty() {
                continue;
            }
            faces.push(UserFontFace {
                families,
                file: path.clone(),
                index: face.index,
                weight: face.weight.0,
                normal_style: face.style == fontdb::Style::Normal,
            });
        }
    }
    faces
}

fn cached_user_fonts(dir: &Path) -> Arc<Vec<UserFontFace>> {
    let Some(fingerprint) = scan_dir_fingerprint(dir) else {
        if let Ok(mut cache) = user_fonts_cache().lock() {
            cache.remove(dir);
        }
        return Arc::new(Vec::new());
    };
    if let Ok(cache) = user_fonts_cache().lock() {
        if let Some(entry) = cache.get(dir) {
            if entry.fingerprint == fingerprint {
                return Arc::clone(&entry.faces);
            }
        }
    }
    let faces = Arc::new(parse_user_fonts(dir, &fingerprint));
    if let Ok(mut cache) = user_fonts_cache().lock() {
        if cache.len() >= MAX_CACHED_FONT_DIRS && !cache.contains_key(dir) {
            cache.clear();
        }
        cache.insert(
            dir.to_path_buf(),
            CachedUserFonts {
                fingerprint,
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
            face.families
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

fn find_system_face(choice: &str, system: &InstalledFonts) -> Option<ResolvedFontFace> {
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

fn resolve_font_face(
    family: Option<&str>,
    imported: &[UserFontFace],
    system: &InstalledFonts,
) -> Option<ResolvedFontFace> {
    let choices: Vec<_> = family
        .unwrap_or_default()
        .split(',')
        .map(str::trim)
        .filter(|family| !family.is_empty())
        .collect();
    let find = |choice: &str| {
        find_imported_face(choice, imported).or_else(|| find_system_face(choice, system))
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
        let system = installed_fonts();
        match resolve_font_face(self.family.as_deref(), &imported, system) {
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
    use std::sync::atomic::{AtomicU64, Ordering};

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
        let live_file = fonts_dir.join("live.ttf");
        fs::write(&live_file, build_minimal_ttf("KeyTao Live Font", 400, false)).unwrap();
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
        let parses_before = USER_FONT_PARSE_COUNT.load(Ordering::Relaxed);
        let repeated = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&theme_path),
            EffectiveColorScheme::Light,
        );
        let parses_after = USER_FONT_PARSE_COUNT.load(Ordering::Relaxed);
        assert_eq!(parses_before, parses_after);
        assert_eq!(repeated.font.effective_file, after_add.font.effective_file);

        // Removing the font file is observed immediately without a new process.
        fs::remove_file(&live_file).unwrap();
        let after_remove = resolver.current();
        assert_eq!(after_remove.font.effective_family, None);
        assert_eq!(after_remove.font.effective_file, None);

        let _ = fs::remove_dir_all(&dir);
    }
}
