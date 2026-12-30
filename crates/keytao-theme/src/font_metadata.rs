//! Bounded, positioned OpenType/TrueType metadata reader shared by keyboard
//! font resolution, import validation, and the App font picker.
//!
//! Reads only the TTC header, offset tables, table directories, and small
//! metadata tables (`name`, `OS/2`, `head`, `post`) via positioned seeks so a
//! large font costs only a few kilobytes of I/O and memory.

use std::{
    collections::{HashMap, HashSet},
    fs,
    io::{Cursor, Read, Seek, SeekFrom},
    path::Path,
    sync::Arc,
};

pub const MAX_FONT_FILE_BYTES: u64 = 100 * 1024 * 1024;
/// Raised from 32 to 128 so real CJK/UI collections (Sarasa Gothic 48 faces,
/// Inter 36, Source Han Sans 45, Source Han Serif 35, Source Han Mono 70) work.
pub const MAX_FACES_PER_FILE: u32 = 128;
pub const MAX_TABLES_PER_FACE: u16 = 256;
pub const MAX_NAME_TABLE_BYTES: u32 = 1024 * 1024;
pub const MAX_FAMILY_NAME_CHARS: usize = 100;
/// Maximum byte length of a single family `name` record before decoding
/// (at most 4 bytes per Unicode scalar value in UTF-16).
pub const MAX_FAMILY_NAME_RECORD_BYTES: usize = MAX_FAMILY_NAME_CHARS * 4;
/// Maximum family `name` records kept per `name` table in file order.
pub const MAX_FAMILY_NAME_RECORDS_PER_TABLE: usize = 1024;
/// Maximum distinct family names kept per face (largest observed across real
/// fonts on this computer: 32). Names above this bound are ignored so a hostile
/// `name` table cannot grow memory or CPU while keeping the font usable.
pub const MAX_FAMILY_NAMES_PER_FACE: usize = 128;
/// Maximum distinct family names kept in total across all faces in one file
/// (largest observed across real font collections on this computer: 140).
pub const MAX_FAMILY_NAMES_PER_FILE: usize = 512;
pub const MIN_UNITS_PER_EM: u16 = 16;
pub const MAX_UNITS_PER_EM: u16 = 16_384;

const SFNT_HEAD_MAGIC: u32 = 0x5F0F_3CF5;
const NAME_ID_FAMILY: u16 = 1;
const NAME_ID_TYPOGRAPHIC_FAMILY: u16 = 16;

const PLATFORM_UNICODE: u16 = 0;
const PLATFORM_MACINTOSH: u16 = 1;
const PLATFORM_WINDOWS: u16 = 3;

const WIN_LANG_EN_US: u16 = 0x0409;
const WIN_LANG_ZH_CN: u16 = 0x0804;
const WIN_LANG_ZH_SG: u16 = 0x1004;
const WIN_LANG_ZH_TW: u16 = 0x0404;
const WIN_LANG_ZH_HK: u16 = 0x0C04;
const WIN_LANG_ZH_MO: u16 = 0x1404;

const MAC_LANG_ENGLISH: u16 = 0;
const MAC_LANG_ZH_TRAD: u16 = 19;
const MAC_LANG_ZH_SIMP: u16 = 33;

/// High-byte (0x80..=0xFF) MacRoman to Unicode table, matching `fontdb`.
const MAC_ROMAN_HIGH: [u16; 128] = [
    0x00C4, 0x00C5, 0x00C7, 0x00C9, 0x00D1, 0x00D6, 0x00DC, 0x00E1,
    0x00E0, 0x00E2, 0x00E4, 0x00E3, 0x00E5, 0x00E7, 0x00E9, 0x00E8,
    0x00EA, 0x00EB, 0x00ED, 0x00EC, 0x00EE, 0x00EF, 0x00F1, 0x00F3,
    0x00F2, 0x00F4, 0x00F6, 0x00F5, 0x00FA, 0x00F9, 0x00FB, 0x00FC,
    0x2020, 0x00B0, 0x00A2, 0x00A3, 0x00A7, 0x2022, 0x00B6, 0x00DF,
    0x00AE, 0x00A9, 0x2122, 0x00B4, 0x00A8, 0x2260, 0x00C6, 0x00D8,
    0x221E, 0x00B1, 0x2264, 0x2265, 0x00A5, 0x00B5, 0x2202, 0x2211,
    0x220F, 0x03C0, 0x222B, 0x00AA, 0x00BA, 0x03A9, 0x00E6, 0x00F8,
    0x00BF, 0x00A1, 0x00AC, 0x221A, 0x0192, 0x2248, 0x2206, 0x00AB,
    0x00BB, 0x2026, 0x00A0, 0x00C0, 0x00C3, 0x00D5, 0x0152, 0x0153,
    0x2013, 0x2014, 0x201C, 0x201D, 0x2018, 0x2019, 0x00F7, 0x25CA,
    0x00FF, 0x0178, 0x2044, 0x20AC, 0x2039, 0x203A, 0xFB01, 0xFB02,
    0x2021, 0x00B7, 0x201A, 0x201E, 0x2030, 0x00C2, 0x00CA, 0x00C1,
    0x00CB, 0x00C8, 0x00CD, 0x00CE, 0x00CF, 0x00CC, 0x00D3, 0x00D4,
    0xF8FF, 0x00D2, 0x00DA, 0x00DB, 0x00D9, 0x0131, 0x02C6, 0x02DC,
    0x00AF, 0x02D8, 0x02D9, 0x02DA, 0x00B8, 0x02DD, 0x02DB, 0x02C7,
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FontMetadataError {
    ReadFailed,
    TooLarge,
    Corrupt,
    NoUsableFamilyName,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedFaceNames {
    pub primary_family: String,
    pub display_name: String,
    pub families: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedFaceMetadata {
    pub index: u32,
    pub names: Arc<ParsedFaceNames>,
    pub weight: u16,
    pub normal_style: bool,
    pub units_per_em: u16,
    pub has_valid_head: bool,
    pub is_cff: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedFontFile {
    pub is_collection: bool,
    pub face_count: u32,
    pub faces: Vec<ParsedFaceMetadata>,
    pub bytes_read: u64,
}

/// Validate a family name: 1..=100 Unicode chars, no leading dot, no control
/// characters, and no comma (commas separate choices in theme.yaml).
pub fn sanitize_family_name(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.starts_with('.') {
        return None;
    }
    let mut chars = 0usize;
    for ch in trimmed.chars() {
        if ch.is_control() || ch == ',' {
            return None;
        }
        chars += 1;
        if chars > MAX_FAMILY_NAME_CHARS {
            return None;
        }
    }
    Some(trimmed.to_owned())
}

pub fn parse_font_metadata_from_bytes(bytes: &[u8]) -> Result<ParsedFontFile, FontMetadataError> {
    let len = bytes.len() as u64;
    if len == 0 {
        return Err(FontMetadataError::Corrupt);
    }
    if len > MAX_FONT_FILE_BYTES {
        return Err(FontMetadataError::TooLarge);
    }
    let mut cursor = Cursor::new(bytes);
    parse_font_metadata_from_reader(&mut cursor, len)
}

/// Read metadata from a regular file inside `fonts/` using bounded positioned
/// reads. Rejects symlinks, FIFOs, directories, and oversized files without
/// reading the whole file into memory.
pub fn parse_font_metadata_from_file(path: &Path) -> Result<ParsedFontFile, FontMetadataError> {
    let link_meta = fs::symlink_metadata(path).map_err(|_| FontMetadataError::ReadFailed)?;
    if !link_meta.is_file() {
        return Err(FontMetadataError::ReadFailed);
    }
    if link_meta.len() > MAX_FONT_FILE_BYTES {
        return Err(FontMetadataError::TooLarge);
    }
    let mut file = fs::File::open(path).map_err(|_| FontMetadataError::ReadFailed)?;
    let handle_meta = file.metadata().map_err(|_| FontMetadataError::ReadFailed)?;
    if !handle_meta.is_file() {
        return Err(FontMetadataError::ReadFailed);
    }
    let file_len = handle_meta.len();
    if file_len == 0 {
        return Err(FontMetadataError::Corrupt);
    }
    if file_len > MAX_FONT_FILE_BYTES {
        return Err(FontMetadataError::TooLarge);
    }
    parse_font_metadata_from_reader(&mut file, file_len)
}

/// Read metadata from an OS-installed font file using bounded positioned reads.
/// Follows symlinks (common in `/system/fonts`, `/usr/share/fonts`, and
/// `/Library/Fonts`) while still rejecting non-files and oversized files.
#[cfg_attr(target_os = "windows", allow(dead_code))]
pub(crate) fn parse_system_font_metadata_from_file(
    path: &Path,
) -> Result<ParsedFontFile, FontMetadataError> {
    let mut file = fs::File::open(path).map_err(|_| FontMetadataError::ReadFailed)?;
    let handle_meta = file.metadata().map_err(|_| FontMetadataError::ReadFailed)?;
    if !handle_meta.is_file() {
        return Err(FontMetadataError::ReadFailed);
    }
    let file_len = handle_meta.len();
    if file_len == 0 {
        return Err(FontMetadataError::Corrupt);
    }
    if file_len > MAX_FONT_FILE_BYTES {
        return Err(FontMetadataError::TooLarge);
    }
    parse_font_metadata_from_reader(&mut file, file_len)
}

struct PositionedReader<'a, R: Read + Seek> {
    inner: &'a mut R,
    file_len: u64,
    bytes_read: u64,
}

impl<'a, R: Read + Seek> PositionedReader<'a, R> {
    fn new(inner: &'a mut R, file_len: u64) -> Self {
        Self {
            inner,
            file_len,
            bytes_read: 0,
        }
    }

    fn read_exact_at(&mut self, offset: u64, len: usize) -> Result<Vec<u8>, FontMetadataError> {
        let end = offset
            .checked_add(len as u64)
            .ok_or(FontMetadataError::Corrupt)?;
        if end > self.file_len {
            return Err(FontMetadataError::Corrupt);
        }
        self.inner
            .seek(SeekFrom::Start(offset))
            .map_err(|_| FontMetadataError::ReadFailed)?;
        let mut buf = vec![0u8; len];
        let mut read_total = 0usize;
        while read_total < len {
            let n = self
                .inner
                .read(&mut buf[read_total..])
                .map_err(|_| FontMetadataError::ReadFailed)?;
            if n == 0 {
                return Err(FontMetadataError::Corrupt);
            }
            read_total += n;
            self.bytes_read = self.bytes_read.saturating_add(n as u64);
        }
        Ok(buf)
    }

    fn read_array_at<const N: usize>(&mut self, offset: u64) -> Result<[u8; N], FontMetadataError> {
        let end = offset
            .checked_add(N as u64)
            .ok_or(FontMetadataError::Corrupt)?;
        if end > self.file_len {
            return Err(FontMetadataError::Corrupt);
        }
        self.inner
            .seek(SeekFrom::Start(offset))
            .map_err(|_| FontMetadataError::ReadFailed)?;
        let mut buf = [0u8; N];
        let mut read_total = 0usize;
        while read_total < N {
            let n = self
                .inner
                .read(&mut buf[read_total..])
                .map_err(|_| FontMetadataError::ReadFailed)?;
            if n == 0 {
                return Err(FontMetadataError::Corrupt);
            }
            read_total += n;
            self.bytes_read = self.bytes_read.saturating_add(n as u64);
        }
        Ok(buf)
    }
}

fn is_sfnt_flavor(tag: &[u8]) -> bool {
    matches!(tag, b"\x00\x01\x00\x00" | b"true" | b"OTTO")
}

#[derive(Clone, Copy)]
struct TableSpan {
    offset: u32,
    length: u32,
}

fn parse_font_metadata_from_reader<R: Read + Seek>(
    reader: &mut R,
    file_len: u64,
) -> Result<ParsedFontFile, FontMetadataError> {
    let mut pr = PositionedReader::new(reader, file_len);
    let header = pr.read_array_at::<12>(0)?;
    let (is_collection, face_offsets) = if &header[0..4] == b"ttcf" {
        let version = u32::from_be_bytes([header[4], header[5], header[6], header[7]]);
        if version != 0x0001_0000 && version != 0x0002_0000 {
            return Err(FontMetadataError::Corrupt);
        }
        let num_faces = u32::from_be_bytes([header[8], header[9], header[10], header[11]]);
        if num_faces == 0 || num_faces > MAX_FACES_PER_FILE {
            return Err(FontMetadataError::Corrupt);
        }
        let offsets_bytes = pr.read_exact_at(12, (num_faces as usize) * 4)?;
        let mut offsets = Vec::with_capacity(num_faces as usize);
        let mut seen = HashSet::with_capacity(num_faces as usize);
        for chunk in offsets_bytes.chunks_exact(4) {
            let off = u32::from_be_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
            if !seen.insert(off) {
                return Err(FontMetadataError::Corrupt);
            }
            if (off as u64).checked_add(12).is_none_or(|end| end > file_len) {
                return Err(FontMetadataError::Corrupt);
            }
            offsets.push(off);
        }
        (true, offsets)
    } else if is_sfnt_flavor(&header[0..4]) {
        (false, vec![0u32])
    } else {
        return Err(FontMetadataError::Corrupt);
    };

    // Cache decoded shared tables by (offset, length) across faces in a TTC so
    // faces sharing a `name` table share one `Arc<ParsedFaceNames>` without copying.
    let mut name_cache: HashMap<
        (u32, u32),
        Result<Option<Arc<ParsedFaceNames>>, FontMetadataError>,
    > = HashMap::new();
    let mut file_seen_names: HashSet<String> = HashSet::new();
    let mut os2_cache: HashMap<(u32, u32), Option<(u16, bool)>> = HashMap::new();
    let mut head_cache: HashMap<(u32, u32), Option<HeadInfo>> = HashMap::new();
    let mut post_cache: HashMap<(u32, u32), bool> = HashMap::new();

    let face_count = face_offsets.len() as u32;
    let mut faces = Vec::with_capacity(face_offsets.len());
    let mut saw_no_usable_name = false;
    for (index, face_offset) in face_offsets.into_iter().enumerate() {
        let off_table = pr.read_array_at::<12>(face_offset as u64)?;
        if !is_sfnt_flavor(&off_table[0..4]) {
            return Err(FontMetadataError::Corrupt);
        }
        let num_tables = u16::from_be_bytes([off_table[4], off_table[5]]);
        if num_tables == 0 || num_tables > MAX_TABLES_PER_FACE {
            return Err(FontMetadataError::Corrupt);
        }
        let dir_offset = (face_offset as u64)
            .checked_add(12)
            .ok_or(FontMetadataError::Corrupt)?;
        let dir_bytes = pr.read_exact_at(dir_offset, (num_tables as usize) * 16)?;

        let mut intervals: Vec<(u64, u64)> = Vec::with_capacity(num_tables as usize);
        let mut total_table_bytes: u64 = 0;
        let mut name_span: Option<TableSpan> = None;
        let mut os2_span: Option<TableSpan> = None;
        let mut head_span: Option<TableSpan> = None;
        let mut post_span: Option<TableSpan> = None;
        let mut is_cff = false;

        for rec in dir_bytes.chunks_exact(16) {
            let tag = [rec[0], rec[1], rec[2], rec[3]];
            let offset = u32::from_be_bytes([rec[8], rec[9], rec[10], rec[11]]);
            let length = u32::from_be_bytes([rec[12], rec[13], rec[14], rec[15]]);
            let end = (offset as u64)
                .checked_add(length as u64)
                .ok_or(FontMetadataError::Corrupt)?;
            if end > file_len {
                return Err(FontMetadataError::Corrupt);
            }
            if length > 0 {
                intervals.push((offset as u64, end));
                total_table_bytes = total_table_bytes
                    .checked_add(length as u64)
                    .ok_or(FontMetadataError::Corrupt)?;
                if total_table_bytes > file_len {
                    return Err(FontMetadataError::Corrupt);
                }
            }
            let span = TableSpan { offset, length };
            match &tag {
                b"name" => name_span = Some(span),
                b"OS/2" => os2_span = Some(span),
                b"head" => head_span = Some(span),
                b"post" => post_span = Some(span),
                b"CFF " | b"CFF2" => is_cff = true,
                _ => {}
            }
        }

        // Tables within a single face must never overlap.
        intervals.sort_unstable_by_key(|&(start, _)| start);
        for pair in intervals.windows(2) {
            if pair[0].1 > pair[1].0 {
                return Err(FontMetadataError::Corrupt);
            }
        }

        let name_span = name_span.ok_or(FontMetadataError::Corrupt)?;
        if name_span.length < 6 || name_span.length > MAX_NAME_TABLE_BYTES {
            return Err(FontMetadataError::Corrupt);
        }
        let parsed_name = match name_cache.get(&(name_span.offset, name_span.length)) {
            Some(cached) => cached.clone(),
            None => {
                let raw = pr.read_exact_at(name_span.offset as u64, name_span.length as usize)?;
                let parsed = parse_name_table(&raw).map(|table| {
                    let mut kept = Vec::new();
                    for name in table.families {
                        let key = name.to_ascii_lowercase();
                        if file_seen_names.contains(&key) {
                            kept.push(name);
                        } else if file_seen_names.len() < MAX_FAMILY_NAMES_PER_FILE {
                            file_seen_names.insert(key);
                            kept.push(name);
                        }
                    }
                    if kept.is_empty() {
                        return None;
                    }
                    let display_is_primary = table.display_name == table.primary_family;
                    let primary_family = if kept[0].eq_ignore_ascii_case(&table.primary_family) {
                        table.primary_family
                    } else {
                        kept[0].clone()
                    };
                    let display_name = if display_is_primary {
                        primary_family.clone()
                    } else {
                        table.display_name
                    };
                    Some(Arc::new(ParsedFaceNames {
                        primary_family,
                        display_name,
                        families: kept,
                    }))
                });
                name_cache.insert((name_span.offset, name_span.length), parsed.clone());
                parsed
            }
        };
        let parsed_name = match parsed_name {
            Ok(parsed) => parsed,
            Err(FontMetadataError::NoUsableFamilyName) if is_collection => {
                saw_no_usable_name = true;
                None
            }
            Err(err) => return Err(err),
        };

        let head_info = match head_span {
            Some(span) if span.length >= 54 => {
                let key = (span.offset, 54);
                match head_cache.get(&key) {
                    Some(cached) => *cached,
                    None => {
                        let raw = pr.read_array_at::<54>(span.offset as u64)?;
                        let info = parse_head_table(&raw);
                        head_cache.insert(key, info);
                        info
                    }
                }
            }
            _ => None,
        };

        let os2_info = match os2_span {
            Some(span) if span.length >= 64 => {
                let read_len = (span.length as usize).min(64);
                let key = (span.offset, read_len as u32);
                match os2_cache.get(&key) {
                    Some(cached) => *cached,
                    None => {
                        let raw = pr.read_exact_at(span.offset as u64, read_len)?;
                        let info = parse_os2_table(&raw);
                        os2_cache.insert(key, info);
                        info
                    }
                }
            }
            _ => None,
        };

        let post_italic = match post_span {
            Some(span) if span.length >= 8 => {
                let key = (span.offset, 8);
                match post_cache.get(&key) {
                    Some(cached) => *cached,
                    None => {
                        let raw = pr.read_array_at::<8>(span.offset as u64)?;
                        let italic = raw[4..8] != [0, 0, 0, 0];
                        post_cache.insert(key, italic);
                        italic
                    }
                }
            }
            _ => false,
        };

        let (weight, mut normal_style) = match os2_info {
            Some((weight, normal)) => (weight, normal),
            None => match head_info {
                Some(head) => (if head.bold { 700 } else { 400 }, !head.italic),
                None => (400, true),
            },
        };
        if normal_style && post_italic {
            normal_style = false;
        }

        let Some(parsed_name) = parsed_name else {
            continue;
        };

        faces.push(ParsedFaceMetadata {
            index: index as u32,
            names: parsed_name,
            weight,
            normal_style,
            units_per_em: head_info.map_or(0, |h| h.units_per_em),
            has_valid_head: head_info.is_some(),
            is_cff,
        });
    }

    if faces.is_empty() {
        return Err(if saw_no_usable_name {
            FontMetadataError::NoUsableFamilyName
        } else {
            FontMetadataError::Corrupt
        });
    }

    Ok(ParsedFontFile {
        is_collection,
        face_count,
        faces,
        bytes_read: pr.bytes_read,
    })
}

#[derive(Clone, Copy)]
struct HeadInfo {
    units_per_em: u16,
    bold: bool,
    italic: bool,
}

fn parse_head_table(data: &[u8; 54]) -> Option<HeadInfo> {
    let magic = u32::from_be_bytes([data[12], data[13], data[14], data[15]]);
    if magic != SFNT_HEAD_MAGIC {
        return None;
    }
    let units_per_em = u16::from_be_bytes([data[18], data[19]]);
    let mac_style = u16::from_be_bytes([data[44], data[45]]);
    let index_to_loc_format = i16::from_be_bytes([data[50], data[51]]);
    if !matches!(index_to_loc_format, 0 | 1) {
        return None;
    }
    Some(HeadInfo {
        units_per_em,
        bold: (mac_style & 0x0001) != 0,
        italic: (mac_style & 0x0002) != 0,
    })
}

fn parse_os2_table(data: &[u8]) -> Option<(u16, bool)> {
    if data.len() < 64 {
        return None;
    }
    let version = u16::from_be_bytes([data[0], data[1]]);
    let raw_weight = u16::from_be_bytes([data[4], data[5]]);
    let weight = if raw_weight == 0 { 400 } else { raw_weight };
    let fs_selection = u16::from_be_bytes([data[62], data[63]]);
    let italic = (fs_selection & 0x0001) != 0;
    let oblique = version >= 4 && (fs_selection & 0x0200) != 0;
    Some((weight, !italic && !oblique))
}

#[derive(Clone)]
struct ParsedNameTable {
    primary_family: String,
    display_name: String,
    families: Vec<String>,
}

struct NameRecord<'a> {
    platform_id: u16,
    encoding_id: u16,
    language_id: u16,
    name_id: u16,
    raw: &'a [u8],
}

impl NameRecord<'_> {
    fn is_unicode(&self) -> bool {
        self.platform_id == PLATFORM_UNICODE
            || (self.platform_id == PLATFORM_WINDOWS
                && matches!(self.encoding_id, 0 | 1 | 10))
    }

    fn is_mac_roman(&self) -> bool {
        self.platform_id == PLATFORM_MACINTOSH && self.encoding_id == 0
    }

    fn is_english_us(&self) -> bool {
        (self.platform_id == PLATFORM_WINDOWS && self.language_id == WIN_LANG_EN_US)
            || (self.platform_id == PLATFORM_MACINTOSH && self.language_id == MAC_LANG_ENGLISH)
    }

    fn chinese_rank(&self) -> Option<u8> {
        match (self.platform_id, self.language_id) {
            (PLATFORM_WINDOWS, WIN_LANG_ZH_CN) | (PLATFORM_MACINTOSH, MAC_LANG_ZH_SIMP) => Some(0),
            (PLATFORM_WINDOWS, WIN_LANG_ZH_SG) => Some(1),
            (PLATFORM_WINDOWS, WIN_LANG_ZH_TW | WIN_LANG_ZH_HK | WIN_LANG_ZH_MO)
            | (PLATFORM_MACINTOSH, MAC_LANG_ZH_TRAD) => Some(2),
            _ => None,
        }
    }

    fn decode(&self) -> Option<String> {
        if self.is_unicode() {
            if self.raw.len() % 2 != 0 {
                return None;
            }
            let units: Vec<u16> = self
                .raw
                .chunks_exact(2)
                .map(|c| u16::from_be_bytes([c[0], c[1]]))
                .collect();
            String::from_utf16(&units).ok()
        } else if self.is_mac_roman() {
            let units: Vec<u16> = self
                .raw
                .iter()
                .map(|&b| {
                    if b < 0x80 {
                        u16::from(b)
                    } else {
                        MAC_ROMAN_HIGH[(b - 0x80) as usize]
                    }
                })
                .collect();
            String::from_utf16(&units).ok()
        } else {
            None
        }
    }
}

/// Parse raw OpenType `name` table bytes and return `fontdb`-compatible family
/// names (name ID 16 `TYPOGRAPHIC_FAMILY` when present, otherwise name ID 1
/// `FAMILY`). Used by Windows DirectWrite fallback to match `fontdb` parity.
#[cfg(any(target_os = "windows", test))]
pub(crate) fn parse_name_table_families(data: &[u8]) -> Result<Vec<String>, FontMetadataError> {
    parse_name_table(data).map(|table| table.families)
}

fn parse_name_table(data: &[u8]) -> Result<ParsedNameTable, FontMetadataError> {
    if data.len() < 6 {
        return Err(FontMetadataError::Corrupt);
    }
    let format = u16::from_be_bytes([data[0], data[1]]);
    if format > 1 {
        return Err(FontMetadataError::Corrupt);
    }
    let count = u16::from_be_bytes([data[2], data[3]]) as usize;
    let string_offset = u16::from_be_bytes([data[4], data[5]]) as usize;
    let records_end = 6usize
        .checked_add(count.checked_mul(12).ok_or(FontMetadataError::Corrupt)?)
        .ok_or(FontMetadataError::Corrupt)?;
    if records_end > data.len() || string_offset > data.len() {
        return Err(FontMetadataError::Corrupt);
    }

    let mut records = Vec::new();
    for i in 0..count {
        let base = 6 + i * 12;
        let name_id = u16::from_be_bytes([data[base + 6], data[base + 7]]);
        if name_id != NAME_ID_FAMILY && name_id != NAME_ID_TYPOGRAPHIC_FAMILY {
            continue;
        }
        let length = u16::from_be_bytes([data[base + 8], data[base + 9]]) as usize;
        if length > MAX_FAMILY_NAME_RECORD_BYTES {
            continue;
        }
        let offset = u16::from_be_bytes([data[base + 10], data[base + 11]]) as usize;
        let Some(start) = string_offset.checked_add(offset) else {
            continue;
        };
        let Some(end) = start.checked_add(length) else {
            continue;
        };
        if end > data.len() {
            continue;
        }
        let platform_id = u16::from_be_bytes([data[base], data[base + 1]]);
        let encoding_id = u16::from_be_bytes([data[base + 2], data[base + 3]]);
        let language_id = u16::from_be_bytes([data[base + 4], data[base + 5]]);
        records.push(NameRecord {
            platform_id,
            encoding_id,
            language_id,
            name_id,
            raw: &data[start..end],
        });
        if records.len() >= MAX_FAMILY_NAME_RECORDS_PER_TABLE {
            break;
        }
    }

    let collect_target = |target_id: u16| -> Vec<String> {
        let mut families = Vec::new();
        let mut seen = HashSet::new();
        let mut has_en_us = false;
        // Prefer the first valid Unicode en-US record so primary_family stays
        // English even when many other locales precede it in a hostile table.
        for rec in &records {
            if rec.name_id != target_id || !rec.is_unicode() || !rec.is_english_us() {
                continue;
            }
            if let Some(decoded) = rec.decode().and_then(|s| sanitize_family_name(&s)) {
                seen.insert(decoded.to_ascii_lowercase());
                families.push(decoded);
                has_en_us = true;
                break;
            }
        }
        for rec in &records {
            if families.len() >= MAX_FAMILY_NAMES_PER_FACE {
                break;
            }
            if rec.name_id != target_id || !rec.is_unicode() {
                continue;
            }
            if let Some(decoded) = rec.decode().and_then(|s| sanitize_family_name(&s)) {
                let key = decoded.to_ascii_lowercase();
                if seen.insert(key) {
                    families.push(decoded);
                }
            }
        }
        if !has_en_us {
            for rec in &records {
                if rec.name_id != target_id || !rec.is_mac_roman() {
                    continue;
                }
                if let Some(decoded) = rec.decode().and_then(|s| sanitize_family_name(&s)) {
                    let key = decoded.to_ascii_lowercase();
                    if rec.is_english_us() {
                        if let Some(pos) = families
                            .iter()
                            .position(|existing| existing.eq_ignore_ascii_case(&decoded))
                        {
                            families.swap(0, pos);
                        } else {
                            if families.len() >= MAX_FAMILY_NAMES_PER_FACE {
                                families.pop();
                            }
                            families.insert(0, decoded);
                        }
                    } else if families.len() < MAX_FAMILY_NAMES_PER_FACE && seen.insert(key) {
                        families.push(decoded);
                    }
                    break;
                }
            }
        }
        families
    };

    let mut families = collect_target(NAME_ID_TYPOGRAPHIC_FAMILY);
    if families.is_empty() {
        families = collect_target(NAME_ID_FAMILY);
    }
    if families.is_empty() {
        return Err(FontMetadataError::NoUsableFamilyName);
    }

    let primary_family = families[0].clone();

    let mut best_chinese: Option<((u8, u8), String)> = None;
    for rec in &records {
        let Some(lang_rank) = rec.chinese_rank() else {
            continue;
        };
        let name_rank = if rec.name_id == NAME_ID_TYPOGRAPHIC_FAMILY {
            0u8
        } else {
            1u8
        };
        let rank = (lang_rank, name_rank);
        if best_chinese
            .as_ref()
            .is_some_and(|(best_rank, _)| rank >= *best_rank)
        {
            continue;
        }
        if let Some(value) = rec.decode().and_then(|s| sanitize_family_name(&s)) {
            best_chinese = Some((rank, value));
            if rank == (0, 0) {
                break;
            }
        }
    }

    let display_name = best_chinese
        .map(|(_, value)| value)
        .unwrap_or_else(|| primary_family.clone());

    Ok(ParsedNameTable {
        primary_family,
        display_name,
        families,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    fn build_valid_head_table() -> Vec<u8> {
        let mut head = vec![0u8; 54];
        head[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        head[12..16].copy_from_slice(&SFNT_HEAD_MAGIC.to_be_bytes());
        head[18..20].copy_from_slice(&1000u16.to_be_bytes());
        head
    }

    fn build_overlapping_name_table(record_count: u16, record_len: u16) -> Vec<u8> {
        let mut table = Vec::with_capacity(6 + (record_count as usize) * 12);
        table.extend_from_slice(&0u16.to_be_bytes());
        table.extend_from_slice(&record_count.to_be_bytes());
        // string_offset = 6 points right into the NameRecord array so all
        // records overlap the table itself without growing the file size.
        table.extend_from_slice(&6u16.to_be_bytes());
        for _ in 0..record_count {
            table.extend_from_slice(&PLATFORM_WINDOWS.to_be_bytes());
            table.extend_from_slice(&1u16.to_be_bytes());
            table.extend_from_slice(&WIN_LANG_EN_US.to_be_bytes());
            table.extend_from_slice(&NAME_ID_FAMILY.to_be_bytes());
            table.extend_from_slice(&record_len.to_be_bytes());
            table.extend_from_slice(&0u16.to_be_bytes());
        }
        table
    }

    fn pack_single_face_ttf(name_table: &[u8]) -> Vec<u8> {
        let head = build_valid_head_table();
        let mut ttf = Vec::with_capacity(128 + name_table.len());
        ttf.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        ttf.extend_from_slice(&2u16.to_be_bytes());
        ttf.extend_from_slice(&32u16.to_be_bytes());
        ttf.extend_from_slice(&1u16.to_be_bytes());
        ttf.extend_from_slice(&0u16.to_be_bytes());
        let dir_start = ttf.len();
        ttf.resize(dir_start + 32, 0);

        let head_off = ttf.len() as u32;
        ttf.extend_from_slice(&head);
        while ttf.len() % 4 != 0 {
            ttf.push(0);
        }

        let name_off = ttf.len() as u32;
        ttf.extend_from_slice(name_table);
        while ttf.len() % 4 != 0 {
            ttf.push(0);
        }

        ttf[dir_start..dir_start + 4].copy_from_slice(b"head");
        ttf[dir_start + 8..dir_start + 12].copy_from_slice(&head_off.to_be_bytes());
        ttf[dir_start + 12..dir_start + 16].copy_from_slice(&(head.len() as u32).to_be_bytes());

        ttf[dir_start + 16..dir_start + 20].copy_from_slice(b"name");
        ttf[dir_start + 24..dir_start + 28].copy_from_slice(&name_off.to_be_bytes());
        ttf[dir_start + 28..dir_start + 32]
            .copy_from_slice(&(name_table.len() as u32).to_be_bytes());
        ttf
    }

    fn pack_ttc_varying_name_lengths(base_name_table: &[u8], num_faces: usize) -> Vec<u8> {
        let head = build_valid_head_table();
        let mut ttc = Vec::new();
        ttc.extend_from_slice(b"ttcf");
        ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        ttc.extend_from_slice(&(num_faces as u32).to_be_bytes());
        let offsets_pos = ttc.len();
        ttc.resize(offsets_pos + num_faces * 4, 0);

        let mut dir_starts = Vec::with_capacity(num_faces);
        for i in 0..num_faces {
            let face_off = ttc.len() as u32;
            ttc[offsets_pos + i * 4..offsets_pos + (i + 1) * 4]
                .copy_from_slice(&face_off.to_be_bytes());
            ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
            ttc.extend_from_slice(&2u16.to_be_bytes());
            ttc.extend_from_slice(&32u16.to_be_bytes());
            ttc.extend_from_slice(&1u16.to_be_bytes());
            ttc.extend_from_slice(&0u16.to_be_bytes());
            dir_starts.push(ttc.len());
            ttc.resize(ttc.len() + 32, 0);
        }

        let head_off = ttc.len() as u32;
        ttc.extend_from_slice(&head);
        while ttc.len() % 4 != 0 {
            ttc.push(0);
        }

        let name_off = ttc.len() as u32;
        let base_len = base_name_table.len() as u32;
        ttc.extend_from_slice(base_name_table);
        ttc.resize(ttc.len() + num_faces.saturating_sub(1) * 4, 0);
        while ttc.len() % 4 != 0 {
            ttc.push(0);
        }

        for (face_idx, &dir) in dir_starts.iter().enumerate() {
            ttc[dir..dir + 4].copy_from_slice(b"head");
            ttc[dir + 8..dir + 12].copy_from_slice(&head_off.to_be_bytes());
            ttc[dir + 12..dir + 16].copy_from_slice(&(head.len() as u32).to_be_bytes());

            let name_len = base_len + (face_idx as u32) * 4;
            ttc[dir + 16..dir + 20].copy_from_slice(b"name");
            ttc[dir + 24..dir + 28].copy_from_slice(&name_off.to_be_bytes());
            ttc[dir + 28..dir + 32].copy_from_slice(&name_len.to_be_bytes());
        }
        ttc
    }

    fn build_custom_name_table(records: &[(u16, u16, u16, u16, &str)]) -> Vec<u8> {
        let mut string_data = Vec::new();
        let mut entries = Vec::with_capacity(records.len());
        for &(platform_id, encoding_id, language_id, name_id, text) in records {
            let offset = string_data.len() as u16;
            for unit in text.encode_utf16() {
                string_data.extend_from_slice(&unit.to_be_bytes());
            }
            let len = (string_data.len() as u16) - offset;
            entries.push((platform_id, encoding_id, language_id, name_id, len, offset));
        }
        let header_len = 6 + entries.len() * 12;
        let mut table = Vec::with_capacity(header_len + string_data.len());
        table.extend_from_slice(&0u16.to_be_bytes());
        table.extend_from_slice(&(entries.len() as u16).to_be_bytes());
        table.extend_from_slice(&(header_len as u16).to_be_bytes());
        for (platform_id, encoding_id, language_id, name_id, len, offset) in entries {
            table.extend_from_slice(&platform_id.to_be_bytes());
            table.extend_from_slice(&encoding_id.to_be_bytes());
            table.extend_from_slice(&language_id.to_be_bytes());
            table.extend_from_slice(&name_id.to_be_bytes());
            table.extend_from_slice(&len.to_be_bytes());
            table.extend_from_slice(&offset.to_be_bytes());
        }
        table.extend_from_slice(&string_data);
        table
    }

    fn build_multi_name_table(names: &[String]) -> Vec<u8> {
        let mut string_data = Vec::new();
        let mut entries = Vec::with_capacity(names.len());
        for text in names {
            let offset = string_data.len() as u16;
            for unit in text.encode_utf16() {
                string_data.extend_from_slice(&unit.to_be_bytes());
            }
            let len = (string_data.len() as u16) - offset;
            entries.push((len, offset));
        }
        let header_len = 6 + entries.len() * 12;
        let mut table = Vec::with_capacity(header_len + string_data.len());
        table.extend_from_slice(&0u16.to_be_bytes());
        table.extend_from_slice(&(entries.len() as u16).to_be_bytes());
        table.extend_from_slice(&(header_len as u16).to_be_bytes());
        for (len, offset) in entries {
            table.extend_from_slice(&3u16.to_be_bytes());
            table.extend_from_slice(&1u16.to_be_bytes());
            table.extend_from_slice(&0x0409u16.to_be_bytes());
            table.extend_from_slice(&NAME_ID_FAMILY.to_be_bytes());
            table.extend_from_slice(&len.to_be_bytes());
            table.extend_from_slice(&offset.to_be_bytes());
        }
        table.extend_from_slice(&string_data);
        table
    }

    fn pack_ttc_with_name_tables(name_tables: &[Vec<u8>], face_name_indices: &[usize]) -> Vec<u8> {
        let mut head = vec![0u8; 54];
        head[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        head[12..16].copy_from_slice(&SFNT_HEAD_MAGIC.to_be_bytes());
        head[18..20].copy_from_slice(&1000u16.to_be_bytes());

        let num_faces = face_name_indices.len();
        let mut ttc = Vec::new();
        ttc.extend_from_slice(b"ttcf");
        ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        ttc.extend_from_slice(&(num_faces as u32).to_be_bytes());
        let offsets_pos = ttc.len();
        ttc.resize(offsets_pos + num_faces * 4, 0);

        let mut dir_starts = Vec::with_capacity(num_faces);
        for i in 0..num_faces {
            let face_off = ttc.len() as u32;
            ttc[offsets_pos + i * 4..offsets_pos + (i + 1) * 4]
                .copy_from_slice(&face_off.to_be_bytes());
            ttc.extend_from_slice(&0x0001_0000u32.to_be_bytes());
            ttc.extend_from_slice(&2u16.to_be_bytes());
            ttc.extend_from_slice(&32u16.to_be_bytes());
            ttc.extend_from_slice(&1u16.to_be_bytes());
            ttc.extend_from_slice(&0u16.to_be_bytes());
            dir_starts.push(ttc.len());
            ttc.resize(ttc.len() + 32, 0);
        }

        let head_off = ttc.len() as u32;
        ttc.extend_from_slice(&head);
        while ttc.len() % 4 != 0 {
            ttc.push(0);
        }

        let mut name_locs = Vec::with_capacity(name_tables.len());
        for table in name_tables {
            let off = ttc.len() as u32;
            ttc.extend_from_slice(table);
            while ttc.len() % 4 != 0 {
                ttc.push(0);
            }
            name_locs.push((off, table.len() as u32));
        }

        for (face_idx, &name_idx) in face_name_indices.iter().enumerate() {
            let dir = dir_starts[face_idx];
            ttc[dir..dir + 4].copy_from_slice(b"head");
            ttc[dir + 8..dir + 12].copy_from_slice(&head_off.to_be_bytes());
            ttc[dir + 12..dir + 16].copy_from_slice(&(head.len() as u32).to_be_bytes());

            let (name_off, name_len) = name_locs[name_idx];
            ttc[dir + 16..dir + 20].copy_from_slice(b"name");
            ttc[dir + 24..dir + 28].copy_from_slice(&name_off.to_be_bytes());
            ttc[dir + 28..dir + 32].copy_from_slice(&name_len.to_be_bytes());
        }
        ttc
    }

    #[test]
    fn family_names_are_bounded_per_face_and_per_file_and_shared_tables_do_not_copy() {
        // 1) Shared name table with 500 distinct names across 16 faces:
        //    per-face names are capped, font stays usable, and faces share storage.
        let shared_names: Vec<String> = (0..500).map(|i| format!("SharedFamily{i:04}")).collect();
        let shared_ttc = pack_ttc_with_name_tables(&[build_multi_name_table(&shared_names)], &[0; 16]);
        let parsed = parse_font_metadata_from_bytes(&shared_ttc).expect("shared hostile name table remains usable");
        assert_eq!(parsed.faces.len(), 16);
        assert_eq!(parsed.faces[0].names.families.len(), MAX_FAMILY_NAMES_PER_FACE);
        assert_eq!(parsed.faces[0].names.families[0], "SharedFamily0000");
        assert!(
            Arc::ptr_eq(&parsed.faces[0].names, &parsed.faces[1].names),
            "faces sharing one name table must not keep separate copies"
        );

        // 2) Distinct name tables across 10 faces (80 names each = 800 total):
        //    total distinct names across the file are bounded at MAX_FAMILY_NAMES_PER_FILE.
        let tables: Vec<Vec<u8>> = (0..10)
            .map(|f| {
                let names: Vec<String> = (0..80)
                    .map(|i| format!("DistinctF{f:02}N{i:03}"))
                    .collect();
                build_multi_name_table(&names)
            })
            .collect();
        let face_indices: Vec<usize> = (0..10).collect();
        let distinct_ttc = pack_ttc_with_name_tables(&tables, &face_indices);
        let parsed = parse_font_metadata_from_bytes(&distinct_ttc).expect("distinct multi-name TTC remains usable");
        let total_distinct: HashSet<String> = parsed
            .faces
            .iter()
            .flat_map(|face| face.names.families.iter().map(|n| n.to_ascii_lowercase()))
            .collect();
        assert_eq!(
            total_distinct.len(),
            MAX_FAMILY_NAMES_PER_FILE,
            "total family names per file must be bounded at MAX_FAMILY_NAMES_PER_FILE"
        );
        assert!(total_distinct.contains("distinctf00n000"));
    }

    #[test]
    fn max_font_file_bytes_is_100_mib() {
        assert_eq!(MAX_FONT_FILE_BYTES, 100 * 1024 * 1024);
    }

    #[test]
    fn sanitize_family_name_enforces_length_control_comma_and_dot_rules() {
        assert_eq!(sanitize_family_name("  Noto Sans SC  ").as_deref(), Some("Noto Sans SC"));
        assert_eq!(sanitize_family_name("A".repeat(100).as_str()).map(|s| s.len()), Some(100));
        assert_eq!(sanitize_family_name("A".repeat(101).as_str()), None);
        assert_eq!(sanitize_family_name(""), None);
        assert_eq!(sanitize_family_name("   "), None);
        assert_eq!(sanitize_family_name(".SF NS"), None);
        assert_eq!(sanitize_family_name(".."), None);
        assert_eq!(sanitize_family_name("Null\0Name"), None);
        assert_eq!(sanitize_family_name("Line\nBreak"), None);
        assert_eq!(sanitize_family_name("Tab\tName"), None);
        assert_eq!(sanitize_family_name("Comma, Name"), None);
    }

    #[test]
    fn overlapping_single_face_name_records_do_not_hang() {
        let name_table = build_overlapping_name_table(65_534, 65_534);
        let ttf = pack_single_face_ttf(&name_table);

        let started = Instant::now();
        let result = parse_font_metadata_from_bytes(&ttf);
        let elapsed = started.elapsed();

        assert_eq!(result, Err(FontMetadataError::NoUsableFamilyName));
        assert!(
            elapsed < Duration::from_secs(2),
            "single-face overlapping name records took {elapsed:?}"
        );
    }

    #[test]
    fn overlapping_128_face_ttc_name_records_do_not_hang() {
        let name_table = build_overlapping_name_table(65_534, 65_534);
        let ttc = pack_ttc_varying_name_lengths(&name_table, 128);

        let started = Instant::now();
        let result = parse_font_metadata_from_bytes(&ttc);
        let elapsed = started.elapsed();

        assert_eq!(result, Err(FontMetadataError::NoUsableFamilyName));
        assert!(
            elapsed < Duration::from_secs(2),
            "128-face TTC overlapping name records took {elapsed:?}"
        );
    }

    #[test]
    fn font_with_300_valid_name_records_keeps_its_names() {
        let legacy_names: Vec<String> = (0..200).map(|i| format!("LegacyFam{i:03}")).collect();
        let typo_names: Vec<String> = (0..98).map(|i| format!("TypoAlias{i:03}")).collect();
        let mut entries: Vec<(u16, u16, u16, u16, &str)> = Vec::with_capacity(300);
        for name in &legacy_names {
            entries.push((PLATFORM_WINDOWS, 1, 0x0407, NAME_ID_FAMILY, name.as_str()));
        }
        for name in &typo_names {
            entries.push((
                PLATFORM_WINDOWS,
                1,
                0x0407,
                NAME_ID_TYPOGRAPHIC_FAMILY,
                name.as_str(),
            ));
        }
        entries.push((
            PLATFORM_WINDOWS,
            1,
            WIN_LANG_EN_US,
            NAME_ID_TYPOGRAPHIC_FAMILY,
            "Primary300",
        ));
        entries.push((
            PLATFORM_WINDOWS,
            1,
            WIN_LANG_ZH_CN,
            NAME_ID_TYPOGRAPHIC_FAMILY,
            "三百记录字体",
        ));
        assert_eq!(entries.len(), 300);

        let name_table = build_custom_name_table(&entries);
        let ttf = pack_single_face_ttf(&name_table);
        let parsed =
            parse_font_metadata_from_bytes(&ttf).expect("font with 300 valid records must parse");
        assert_eq!(parsed.faces.len(), 1);
        let names = &parsed.faces[0].names;
        assert_eq!(names.primary_family, "Primary300");
        assert_eq!(names.display_name, "三百记录字体");
        assert_eq!(names.families.len(), 100);
        assert_eq!(names.families[0], "Primary300");
        assert!(names.families.iter().any(|n| n == "TypoAlias000"));
        assert!(names.families.iter().any(|n| n == "TypoAlias097"));
        assert!(names.families.iter().any(|n| n == "三百记录字体"));
    }
}
