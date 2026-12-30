use std::{
    collections::{BTreeMap, HashSet},
    io::{Cursor, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::OnceLock,
};

use fontdb::{Database, ID, Language, Source, Style};
use keytao_core::runtime_log::AppOperation;
use keytao_theme::font_resolution::user_fonts_dir;
use ttf_parser::{Face, name_id};
#[cfg(test)]
use ttf_parser::{RawFace, Tag};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SystemFontFamily {
    pub family: String,
    pub display_name: String,
    pub weights: Vec<String>,
    pub imported: bool,
}

struct FamilyEntry {
    info: SystemFontFamily,
    preview_face: ID,
    preview_weight: u16,
}

struct FontCatalog {
    database: &'static Database,
    families: BTreeMap<String, FamilyEntry>,
}

static CATALOG: OnceLock<FontCatalog> = OnceLock::new();

#[cfg(test)]
thread_local! {
    static PREVIEW_BYTES_READ: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

pub(crate) const WEIGHTS: [&str; 9] = [
    "ultralight",
    "thin",
    "light",
    "regular",
    "medium",
    "semibold",
    "bold",
    "heavy",
    "black",
];

pub(crate) fn theme_weight(weight: u16) -> &'static str {
    WEIGHTS
        .iter()
        .enumerate()
        .min_by_key(|(index, _)| weight.abs_diff((*index as u16 + 1) * 100))
        .map(|(_, name)| *name)
        .unwrap()
}

fn supports_chinese(face: &Face<'_>) -> bool {
    face.glyph_index('中').is_some() && face.glyph_index('汉').is_some()
}

pub(crate) fn chinese_family_name(face: &Face<'_>) -> Option<String> {
    face.names()
        .into_iter()
        .filter_map(|name| {
            let language_rank = match name.language() {
                Language::Chinese_PeoplesRepublicOfChina => 0,
                Language::Chinese_Singapore => 1,
                Language::Chinese_Taiwan
                | Language::Chinese_HongKongSAR
                | Language::Chinese_MacaoSAR => 2,
                _ => return None,
            };
            let name_rank = match name.name_id {
                name_id::TYPOGRAPHIC_FAMILY => 0,
                name_id::FAMILY => 1,
                _ => return None,
            };
            let value = name.to_string().filter(|value| !value.is_empty())?;
            Some(((language_rank, name_rank), value))
        })
        .min_by_key(|(rank, _)| *rank)
        .map(|(_, value)| value)
}

fn system_font_database() -> &'static Database {
    static DATABASE: OnceLock<Database> = OnceLock::new();
    DATABASE.get_or_init(|| {
        let mut database = Database::new();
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
        database
    })
}

fn catalog() -> &'static FontCatalog {
    CATALOG.get_or_init(|| {
        let _operation = AppOperation::start("load_system_font_catalog");
        let database = system_font_database();
        let mut families = BTreeMap::<String, FamilyEntry>::new();
        for info in database.faces().filter(|info| info.style == Style::Normal) {
            let Some((family, _)) = info.families.first() else {
                continue;
            };
            // Hidden system faces (".SF…", ".LastResort") are not user-selectable.
            if family.starts_with('.') || family == "LastResort" {
                continue;
            }
            let Some(display_name) = database
                .with_face_data(info.id, |data, index| {
                    let face = Face::parse(data, index).ok()?;
                    supports_chinese(&face).then(|| chinese_family_name(&face))
                })
                .flatten()
            else {
                continue;
            };
            let weight = info.weight.0;
            let entry = families
                .entry(family.clone())
                .or_insert_with(|| FamilyEntry {
                    info: SystemFontFamily {
                        family: family.clone(),
                        display_name: display_name.clone().unwrap_or_else(|| family.clone()),
                        weights: Vec::new(),
                        imported: false,
                    },
                    preview_face: info.id,
                    preview_weight: weight,
                });
            if entry.info.display_name == entry.info.family {
                if let Some(display_name) = display_name {
                    entry.info.display_name = display_name;
                }
            }
            let mapped_weight = theme_weight(weight);
            if !entry
                .info
                .weights
                .iter()
                .any(|value| value == mapped_weight)
            {
                entry.info.weights.push(mapped_weight.to_owned());
            }
            if weight.abs_diff(400) < entry.preview_weight.abs_diff(400) {
                entry.preview_face = info.id;
                entry.preview_weight = weight;
            }
        }
        for entry in families.values_mut() {
            entry
                .info
                .weights
                .sort_by_key(|weight| WEIGHTS.iter().position(|value| value == weight).unwrap());
        }
        FontCatalog { database, families }
    })
}

fn default_fonts_dir() -> Option<PathBuf> {
    keytao_theme::default_user_theme_path().map(|path| user_fonts_dir(&path))
}

fn find_imported_entry(
    fonts_dir: Option<&Path>,
    family: &str,
) -> Option<crate::user_fonts::ImportedFontCatalogEntry> {
    let dir = fonts_dir?;
    let imported = crate::user_fonts::scan_imported_font_families(dir);
    imported
        .values()
        .filter(|entry| {
            entry.info.family.eq_ignore_ascii_case(family)
                || entry
                    .all_names
                    .iter()
                    .any(|alias| alias.eq_ignore_ascii_case(family))
        })
        .min_by(|left, right| {
            (
                !left.preview_normal_style,
                left.preview_weight.abs_diff(400),
                left.preview_weight,
                &left.preview_file,
                left.preview_index,
            )
                .cmp(&(
                    !right.preview_normal_style,
                    right.preview_weight.abs_diff(400),
                    right.preview_weight,
                    &right.preview_file,
                    right.preview_index,
                ))
        })
        .cloned()
}

pub fn list_system_font_families() -> Result<Vec<SystemFontFamily>, String> {
    list_system_font_families_in(default_fonts_dir().as_deref())
}

pub fn list_system_font_families_in(fonts_dir: Option<&Path>) -> Result<Vec<SystemFontFamily>, String> {
    let mut families: Vec<SystemFontFamily> = catalog()
        .families
        .values()
        .map(|entry| entry.info.clone())
        .collect();

    if let Some(dir) = fonts_dir {
        let imported = crate::user_fonts::scan_imported_font_families(dir);
        let imported_names: HashSet<String> = imported
            .values()
            .flat_map(|entry| {
                std::iter::once(entry.info.family.as_str())
                    .chain(entry.all_names.iter().map(String::as_str))
            })
            .map(str::to_ascii_lowercase)
            .collect();
        families.retain(|existing| !imported_names.contains(&existing.family.to_ascii_lowercase()));
        families.extend(imported.into_values().map(|entry| entry.info));
    }

    families.sort_by(|left, right| {
        (!left.imported)
            .cmp(&!right.imported)
            .then_with(|| left.display_name.cmp(&right.display_name))
            .then_with(|| left.family.cmp(&right.family))
    });
    Ok(families)
}

pub fn system_font_path(family: &str) -> Option<String> {
    system_font_path_in(default_fonts_dir().as_deref(), family)
}

pub fn system_font_path_in(fonts_dir: Option<&Path>, family: &str) -> Option<String> {
    if let Some(entry) = find_imported_entry(fonts_dir, family) {
        return entry.preview_file.to_str().map(str::to_owned);
    }
    let catalog = catalog();
    let face = catalog
        .database
        .face(catalog.families.get(family)?.preview_face)?;
    match &face.source {
        Source::File(path) | Source::SharedFile(path, _) => path.to_str().map(str::to_owned),
        Source::Binary(_) => None,
    }
}

pub fn load_system_font_bytes(family: String) -> Result<Vec<u8>, String> {
    load_system_font_bytes_in(default_fonts_dir().as_deref(), family)
}

pub fn load_system_font_bytes_in(
    fonts_dir: Option<&Path>,
    family: String,
) -> Result<Vec<u8>, String> {
    AppOperation::run("load_system_font_bytes", || {
        load_system_font_bytes_inner(fonts_dir, family)
    })
}

fn load_system_font_bytes_inner(
    fonts_dir: Option<&Path>,
    family: String,
) -> Result<Vec<u8>, String> {
    if let Some(entry) = find_imported_entry(fonts_dir, &family) {
        return standalone_face_from_file(
            &entry.preview_file,
            entry.preview_index,
            false,
            Some(crate::user_fonts::MAX_FONT_BYTES as u64),
        )
        .map_err(|reason| format!("Failed to read imported font family {family}: {reason}"));
    }
    let catalog = catalog();
    let entry = catalog
        .families
        .get(&family)
        .ok_or_else(|| format!("Unknown system font family: {family}"))?;
    if let Some(face) = catalog.database.face(entry.preview_face) {
        match &face.source {
            Source::File(path) | Source::SharedFile(path, _) => {
                return standalone_face_from_file(path, face.index, true, None)
                    .map_err(|reason| format!("Failed to read system font family {family}: {reason}"));
            }
            Source::Binary(_) => {}
        }
    }
    catalog
        .database
        .with_face_data(entry.preview_face, standalone_face)
        .ok_or_else(|| format!("Failed to read system font family: {family}"))?
}

fn checksum(data: &[u8]) -> u32 {
    data.chunks(4).fold(0u32, |sum, chunk| {
        let mut word = [0u8; 4];
        word[..chunk.len()].copy_from_slice(chunk);
        sum.wrapping_add(u32::from_be_bytes(word))
    })
}

fn read_exact_counted<R: Read>(reader: &mut R, buf: &mut [u8], bytes_read: &mut u64) -> Result<(), String> {
    let mut filled = 0usize;
    while filled < buf.len() {
        let n = reader
            .read(&mut buf[filled..])
            .map_err(|error| error.to_string())?;
        if n == 0 {
            return Err("Unexpected end of font file".to_owned());
        }
        filled += n;
        *bytes_read = bytes_read.saturating_add(n as u64);
    }
    Ok(())
}

fn standalone_face_from_file(
    path: &Path,
    index: u32,
    follow_symlinks: bool,
    max_file_bytes: Option<u64>,
) -> Result<Vec<u8>, String> {
    let mut file =
        crate::user_fonts::open_font_file_nonblocking(path, follow_symlinks, max_file_bytes)
            .map_err(str::to_owned)?;
    let file_len = file.metadata().map_err(|error| error.to_string())?.len();
    let (font, bytes_read) = standalone_face_from_reader(
        &mut file,
        file_len,
        index,
        crate::user_fonts::MAX_FONT_BYTES,
    )?;
    #[cfg(test)]
    PREVIEW_BYTES_READ.with(|c| c.set(bytes_read));
    let _ = bytes_read;
    Ok(font)
}

fn standalone_face(data: &[u8], index: u32) -> Result<Vec<u8>, String> {
    let mut cursor = Cursor::new(data);
    standalone_face_from_reader(
        &mut cursor,
        data.len() as u64,
        index,
        crate::user_fonts::MAX_FONT_BYTES,
    )
    .map(|(font, _)| font)
}

fn standalone_face_from_reader<R: Read + Seek>(
    reader: &mut R,
    file_len: u64,
    index: u32,
    max_bytes: usize,
) -> Result<(Vec<u8>, u64), String> {
    if file_len == 0 {
        return Err("Font file is empty".to_owned());
    }
    let mut bytes_read = 0u64;
    let header_len = (file_len as usize).min(12);
    let mut header = [0u8; 12];
    reader.seek(SeekFrom::Start(0)).map_err(|e| e.to_string())?;
    read_exact_counted(reader, &mut header[..header_len], &mut bytes_read)?;

    if header_len < 12 || &header[..4] != b"ttcf" {
        if file_len > max_bytes as u64 {
            return Err("Font is too large".to_owned());
        }
        let len = file_len as usize;
        let mut font = Vec::new();
        font.try_reserve_exact(len).map_err(|e| e.to_string())?;
        font.resize(len, 0);
        font[..header_len].copy_from_slice(&header[..header_len]);
        if len > header_len {
            read_exact_counted(reader, &mut font[header_len..], &mut bytes_read)?;
        }
        return Ok((font, bytes_read));
    }

    // FontLoader always uses face zero, so extract only the selected collection face
    // via positioned reads without loading the rest of the collection.
    let version = u32::from_be_bytes([header[4], header[5], header[6], header[7]]);
    if version != 0x0001_0000 && version != 0x0002_0000 {
        return Err("Invalid font collection header".to_owned());
    }
    let num_faces = u32::from_be_bytes([header[8], header[9], header[10], header[11]]);
    if index >= num_faces {
        return Err("Face index out of bounds".to_owned());
    }
    let offset_pos = 12u64
        .checked_add(u64::from(index) * 4)
        .filter(|pos| pos.checked_add(4).is_some_and(|end| end <= file_len))
        .ok_or_else(|| "Invalid font collection offset".to_owned())?;
    reader
        .seek(SeekFrom::Start(offset_pos))
        .map_err(|e| e.to_string())?;
    let mut face_off_bytes = [0u8; 4];
    read_exact_counted(reader, &mut face_off_bytes, &mut bytes_read)?;
    let face_offset = u64::from(u32::from_be_bytes(face_off_bytes));
    if face_offset.checked_add(12).is_none_or(|end| end > file_len) {
        return Err("Invalid font face offset".to_owned());
    }

    reader
        .seek(SeekFrom::Start(face_offset))
        .map_err(|e| e.to_string())?;
    let mut off_table = [0u8; 12];
    read_exact_counted(reader, &mut off_table, &mut bytes_read)?;
    if !matches!(&off_table[..4], b"\x00\x01\x00\x00" | b"true" | b"OTTO") {
        return Err("Invalid font sfnt flavor".to_owned());
    }
    let count = u16::from_be_bytes([off_table[4], off_table[5]]);
    if count == 0 {
        return Err("Font has no tables".to_owned());
    }
    if count > keytao_theme::font_resolution::metadata::MAX_TABLES_PER_FACE {
        return Err("Font has too many tables".to_owned());
    }
    let table_directory_size = count
        .checked_mul(16)
        .ok_or_else(|| "Font has too many tables".to_owned())?;
    let dir_end = face_offset
        .checked_add(12)
        .and_then(|start| start.checked_add(u64::from(table_directory_size)))
        .ok_or_else(|| "Invalid font table directory".to_owned())?;
    if dir_end > file_len {
        return Err("Invalid font table directory".to_owned());
    }
    let mut dir_bytes = vec![0u8; usize::from(table_directory_size)];
    read_exact_counted(reader, &mut dir_bytes, &mut bytes_read)?;

    #[derive(Clone, Copy)]
    struct RawTableRec {
        tag: [u8; 4],
        offset: u32,
        length: u32,
    }

    let directory_len = 12 + usize::from(table_directory_size);
    let mut font_len = directory_len;
    let mut records = Vec::with_capacity(usize::from(count));
    let mut intervals: Vec<(u64, u64)> = Vec::with_capacity(usize::from(count));
    let mut total_table_bytes = 0u64;
    let mut cff = false;

    for chunk in dir_bytes.chunks_exact(16) {
        let tag = [chunk[0], chunk[1], chunk[2], chunk[3]];
        let offset = u32::from_be_bytes([chunk[8], chunk[9], chunk[10], chunk[11]]);
        let length = u32::from_be_bytes([chunk[12], chunk[13], chunk[14], chunk[15]]);
        let start = u64::from(offset);
        let end = start
            .checked_add(u64::from(length))
            .filter(|end| *end <= file_len)
            .ok_or_else(|| "Invalid font table offset".to_owned())?;
        if length > 0 {
            intervals.push((start, end));
            total_table_bytes = total_table_bytes
                .checked_add(u64::from(length))
                .filter(|sum| *sum <= file_len)
                .ok_or_else(|| "Overlapping font tables".to_owned())?;
        }
        if &tag == b"CFF " || &tag == b"CFF2" {
            cff = true;
        }
        let table_len = usize::try_from(length).map_err(|_| "Font is too large".to_owned())?;
        font_len = table_len
            .checked_next_multiple_of(4)
            .and_then(|len| font_len.checked_add(len))
            .filter(|len| *len <= max_bytes && u32::try_from(*len).is_ok())
            .ok_or_else(|| "Font is too large".to_owned())?;
        records.push(RawTableRec {
            tag,
            offset,
            length,
        });
    }

    intervals.sort_unstable_by_key(|&(start, _)| start);
    for pair in intervals.windows(2) {
        if pair[0].1 > pair[1].0 {
            return Err("Overlapping font tables".to_owned());
        }
    }

    let mut font = Vec::new();
    font.try_reserve_exact(font_len)
        .map_err(|error| error.to_string())?;
    font.resize(directory_len, 0);
    font[..4].copy_from_slice(if cff { b"OTTO" } else { b"\0\x01\0\0" });
    let selector = (u16::BITS - 1 - count.leading_zeros()) as u16;
    let search_range = (1u16 << selector) * 16;
    font[4..6].copy_from_slice(&count.to_be_bytes());
    font[6..8].copy_from_slice(&search_range.to_be_bytes());
    font[8..10].copy_from_slice(&selector.to_be_bytes());
    font[10..12].copy_from_slice(&(table_directory_size - search_range).to_be_bytes());

    let mut head_offset = None;
    for (table_index, record) in records.into_iter().enumerate() {
        let offset = font.len();
        let table_len = record.length as usize;
        let padded_len = (table_len + 3) & !3;
        font.resize(offset + padded_len, 0);
        if table_len > 0 {
            reader
                .seek(SeekFrom::Start(u64::from(record.offset)))
                .map_err(|e| e.to_string())?;
            read_exact_counted(
                reader,
                &mut font[offset..offset + table_len],
                &mut bytes_read,
            )?;
        }
        if &record.tag == b"head" {
            if table_len < 12 {
                return Err("Invalid font head table".to_owned());
            }
            font[offset + 8..offset + 12].fill(0);
            head_offset = Some(offset);
        }
        let start = 12 + table_index * 16;
        let table_checksum = checksum(&font[offset..offset + table_len]);
        font[start..start + 4].copy_from_slice(&record.tag);
        font[start + 4..start + 8].copy_from_slice(&table_checksum.to_be_bytes());
        let offset = u32::try_from(offset).map_err(|error| error.to_string())?;
        font[start + 8..start + 12].copy_from_slice(&offset.to_be_bytes());
        font[start + 12..start + 16].copy_from_slice(&record.length.to_be_bytes());
    }
    if let Some(offset) = head_offset {
        let adjustment = 0xB1B0_AFBAu32.wrapping_sub(checksum(&font));
        font[offset + 8..offset + 12].copy_from_slice(&adjustment.to_be_bytes());
    }
    Ok((font, bytes_read))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn numeric_weights_map_to_nearest_theme_weight() {
        for (index, expected) in WEIGHTS.iter().enumerate() {
            assert_eq!(theme_weight((index as u16 + 1) * 100), *expected);
        }
        assert_eq!(theme_weight(0), "ultralight");
        assert_eq!(theme_weight(150), "ultralight");
        assert_eq!(theme_weight(151), "thin");
        assert_eq!(theme_weight(449), "regular");
        assert_eq!(theme_weight(450), "regular");
        assert_eq!(theme_weight(451), "medium");
        assert_eq!(theme_weight(u16::MAX), "black");
    }

    #[test]
    fn collection_preview_extracts_selected_face_and_rebuilds_checksum() {
        let mut collection = vec![0u8; 93];
        collection[..4].copy_from_slice(b"ttcf");
        collection[4..8].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        collection[8..12].copy_from_slice(&2u32.to_be_bytes());
        collection[12..16].copy_from_slice(&20u32.to_be_bytes());
        collection[16..20].copy_from_slice(&48u32.to_be_bytes());
        for offset in [20, 48] {
            collection[offset..offset + 4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
            collection[offset + 4..offset + 6].copy_from_slice(&1u16.to_be_bytes());
        }
        collection[32..36].copy_from_slice(b"name");
        collection[40..44].copy_from_slice(&76u32.to_be_bytes());
        collection[44..48].copy_from_slice(&4u32.to_be_bytes());
        collection[60..64].copy_from_slice(b"head");
        collection[68..72].copy_from_slice(&80u32.to_be_bytes());
        collection[72..76].copy_from_slice(&13u32.to_be_bytes());
        collection[80..84].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        collection[88..92].fill(0xff);
        collection[92] = 0x7f;

        let font = standalone_face(&collection, 1).unwrap();
        let raw = RawFace::parse(&font, 0).unwrap();
        assert!(ttf_parser::fonts_in_collection(&font).is_none());
        assert!(raw.table(Tag::from_bytes(b"name")).is_none());
        assert_eq!(
            raw.table(Tag::from_bytes(b"head")).unwrap()[..8],
            collection[80..88]
        );
        assert_eq!(font[40..], [0x7f, 0, 0, 0]);
        assert_eq!(checksum(&font), 0xB1B0_AFBA);
    }

    #[test]
    fn collection_preview_from_file_reads_only_selected_face_tables() {
        let dir = tempfile::tempdir().unwrap();
        let fonts_dir = dir.path().join("fonts");
        std::fs::create_dir_all(&fonts_dir).unwrap();

        // Build a 2-face TTC where face 0 carries a 4 MiB filler table and face 1 is small.
        let face0_name = {
            let text = "HugeFaceZero";
            let mut s = Vec::new();
            for u in text.encode_utf16() {
                s.extend_from_slice(&u.to_be_bytes());
            }
            let mut t = Vec::new();
            t.extend_from_slice(&0u16.to_be_bytes());
            t.extend_from_slice(&1u16.to_be_bytes());
            t.extend_from_slice(&18u16.to_be_bytes());
            t.extend_from_slice(&3u16.to_be_bytes());
            t.extend_from_slice(&1u16.to_be_bytes());
            t.extend_from_slice(&0x0409u16.to_be_bytes());
            t.extend_from_slice(&1u16.to_be_bytes());
            t.extend_from_slice(&(s.len() as u16).to_be_bytes());
            t.extend_from_slice(&0u16.to_be_bytes());
            t.extend_from_slice(&s);
            t
        };
        let face1_name = {
            let text = "SmallFaceOne";
            let mut s = Vec::new();
            for u in text.encode_utf16() {
                s.extend_from_slice(&u.to_be_bytes());
            }
            let mut t = Vec::new();
            t.extend_from_slice(&0u16.to_be_bytes());
            t.extend_from_slice(&1u16.to_be_bytes());
            t.extend_from_slice(&18u16.to_be_bytes());
            t.extend_from_slice(&3u16.to_be_bytes());
            t.extend_from_slice(&1u16.to_be_bytes());
            t.extend_from_slice(&0x0409u16.to_be_bytes());
            t.extend_from_slice(&1u16.to_be_bytes());
            t.extend_from_slice(&(s.len() as u16).to_be_bytes());
            t.extend_from_slice(&0u16.to_be_bytes());
            t.extend_from_slice(&s);
            t
        };
        let mut head = vec![0u8; 54];
        head[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        head[12..16].copy_from_slice(&0x5F0F_3CF5u32.to_be_bytes());
        head[18..20].copy_from_slice(&1000u16.to_be_bytes());
        let big_filler = vec![0x5Au8; 4 * 1024 * 1024];

        let face0_tables = vec![
            (*b"XDAT", big_filler),
            (*b"head", head.clone()),
            (*b"name", face0_name),
        ];
        let face1_tables = vec![(*b"head", head), (*b"name", face1_name)];
        let faces = [face0_tables, face1_tables];

        let mut ttc = Vec::new();
        ttc.extend_from_slice(b"ttcf");
        ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        ttc.extend_from_slice(&2u32.to_be_bytes());
        let off_pos = ttc.len();
        ttc.resize(off_pos + 8, 0);
        let mut dir_starts = Vec::new();
        for (i, tables) in faces.iter().enumerate() {
            let fo = ttc.len() as u32;
            ttc[off_pos + i * 4..off_pos + (i + 1) * 4].copy_from_slice(&fo.to_be_bytes());
            let c = tables.len() as u16;
            let sel = (u16::BITS - 1 - c.leading_zeros()) as u16;
            let sr = (1u16 << sel) * 16;
            ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
            ttc.extend_from_slice(&c.to_be_bytes());
            ttc.extend_from_slice(&sr.to_be_bytes());
            ttc.extend_from_slice(&sel.to_be_bytes());
            ttc.extend_from_slice(&(c * 16 - sr).to_be_bytes());
            dir_starts.push(ttc.len());
            ttc.resize(ttc.len() + tables.len() * 16, 0);
        }
        for (fi, tables) in faces.iter().enumerate() {
            let mut sorted = tables.clone();
            sorted.sort_by_key(|(tag, _)| *tag);
            for (ti, (tag, data)) in sorted.iter().enumerate() {
                let off = ttc.len() as u32;
                ttc.extend_from_slice(data);
                while ttc.len() % 4 != 0 {
                    ttc.push(0);
                }
                let e = dir_starts[fi] + ti * 16;
                ttc[e..e + 4].copy_from_slice(tag);
                ttc[e + 4..e + 8].copy_from_slice(&checksum(data).to_be_bytes());
                ttc[e + 8..e + 12].copy_from_slice(&off.to_be_bytes());
                ttc[e + 12..e + 16].copy_from_slice(&(data.len() as u32).to_be_bytes());
            }
        }
        std::fs::write(fonts_dir.join("0000000000000099.ttc"), &ttc).unwrap();

        PREVIEW_BYTES_READ.with(|c| c.set(0));
        let extracted =
            load_system_font_bytes_in(Some(&fonts_dir), "SmallFaceOne".to_owned()).unwrap();
        let bytes_read = PREVIEW_BYTES_READ.with(|c| c.get());
        assert!(
            bytes_read > 0 && bytes_read < 64 * 1024,
            "preview of small face in 4 MiB TTC must read only that face's tables, read {bytes_read} bytes"
        );
        let raw = RawFace::parse(&extracted, 0).unwrap();
        assert!(raw.table(Tag::from_bytes(b"XDAT")).is_none());
        assert!(raw.table(Tag::from_bytes(b"head")).is_some());
        assert!(raw.table(Tag::from_bytes(b"name")).is_some());
        assert_eq!(checksum(&extracted), 0xB1B0_AFBA);
    }
}
