use super::{
    CoreError, DEFAULT_MAX_EXPANDED_BYTES, MAX_ARCHIVE_RAW_ENTRIES, is_macosx_path,
    oversized_local_error, safe_path, select_archive_entries, too_many_files_local_error,
    validate_archive_entry_path, write_archive_file,
};
use sevenz_rust2::{Archive, ArchiveEntry, BlockDecoder, Password};
use std::{
    collections::BTreeMap,
    fs::File,
    io::{BufReader, Cursor, Read, Seek, SeekFrom},
    path::Path,
};

// The parser also uses the header byte length as its cap on metadata counts.
// Keep this well below the dictionary budget, including for compressed headers.
const HEADER_MEMORY_KIB: usize = 1024;
const DECODER_MEMORY_KIB: usize = 128 * 1024;

fn read_7z_uint(input: &mut &[u8]) -> Option<u64> {
    let (first, rest) = input.split_first()?;
    *input = rest;
    let mut value = 0;
    for index in 0..8 {
        let mask = 0x80 >> index;
        if first & mask == 0 {
            return Some(value | u64::from(first & (mask - 1)) << (8 * index));
        }
        let (next, rest) = input.split_first()?;
        value |= u64::from(*next) << (8 * index);
        *input = rest;
    }
    Some(value)
}

// libarchive commonly writes even a tiny file list with an 8 MiB LZMA header
// dictionary. Retry only its standard single-stream header. Snapshot only that
// metadata and validate its declared output size before allowing the larger dictionary.
fn small_lzma_header(
    source: &mut BufReader<File>,
    password: &Password,
) -> Result<Option<Archive>, sevenz_rust2::Error> {
    source.rewind()?;
    let mut start = [0u8; 32];
    source.read_exact(&mut start)?;
    let offset = u64::from_le_bytes(start[12..20].try_into().unwrap());
    let size = u64::from_le_bytes(start[20..28].try_into().unwrap());
    if size > 64
        || crc32fast::hash(&start[12..]) != u32::from_le_bytes(start[8..12].try_into().unwrap())
    {
        return Ok(None);
    }
    let Some(offset) = offset.checked_add(32) else {
        return Ok(None);
    };
    source.seek(SeekFrom::Start(offset))?;
    let mut descriptor = [0u8; 64];
    let descriptor = &mut descriptor[..size as usize];
    source.read_exact(descriptor)?;
    if crc32fast::hash(descriptor) != u32::from_le_bytes(start[28..32].try_into().unwrap()) {
        return Err(sevenz_rust2::Error::NextHeaderCrcMismatch);
    }
    let Some(mut data) = descriptor.strip_prefix(&[0x17, 0x06]) else {
        return Ok(None);
    };
    let Some(packed_offset) = read_7z_uint(&mut data).and_then(|pos| pos.checked_add(32)) else {
        return Ok(None);
    };
    let descriptor_after_offset = data;
    let Some(mut data) = data.strip_prefix(&[1, 0x09]) else {
        return Ok(None);
    };
    let Some(packed_size) = read_7z_uint(&mut data) else {
        return Ok(None);
    };
    // End of pack info, one inline folder with a single LZMA coder and five properties.
    let Some(properties) = data.strip_prefix(&[0, 0x07, 0x0b, 1, 0, 1, 0x23, 3, 1, 1, 5]) else {
        return Ok(None);
    };
    let Some(mut decoded_size) = properties.get(5..).and_then(|s| s.strip_prefix(&[0x0c])) else {
        return Ok(None);
    };
    let header_limit = (HEADER_MEMORY_KIB * 1024) as u64;
    if !read_7z_uint(&mut decoded_size).is_some_and(|size| size <= header_limit)
        || packed_size > header_limit
        || packed_offset.checked_add(packed_size) != Some(offset)
    {
        return Ok(None);
    }
    // Move this directory stream to offset zero in the metadata-only snapshot.
    // The paths and original payload offsets inside the compressed file list are untouched.
    let mut new_descriptor = vec![0x17, 0x06, 0];
    new_descriptor.extend_from_slice(descriptor_after_offset);
    start[12..20].copy_from_slice(&packed_size.to_le_bytes());
    start[20..28].copy_from_slice(&(new_descriptor.len() as u64).to_le_bytes());
    start[28..32].copy_from_slice(&crc32fast::hash(&new_descriptor).to_le_bytes());
    let start_crc = crc32fast::hash(&start[12..]);
    start[8..12].copy_from_slice(&start_crc.to_le_bytes());
    let mut snapshot = start.to_vec();
    snapshot.resize(32 + packed_size as usize, 0);
    source.seek(SeekFrom::Start(packed_offset))?;
    source.read_exact(&mut snapshot[32..])?;
    snapshot.extend_from_slice(&new_descriptor);
    Archive::read_with_memory_limit(&mut Cursor::new(snapshot), password, 16 * 1024).map(Some)
}

fn is_link(entry: &ArchiveEntry) -> bool {
    let attrs = entry.windows_attributes;
    entry.has_windows_attributes && (attrs & 0x400 != 0 || (attrs >> 16) & 0o170000 == 0o120000)
}

pub(in crate::packages) fn extract_filtered_7z(
    file: File,
    dest: &Path,
    reject_symlinks: bool,
) -> Result<(), CoreError> {
    extract_with_limits(
        file,
        dest,
        reject_symlinks,
        DEFAULT_MAX_EXPANDED_BYTES,
        DECODER_MEMORY_KIB,
    )
}

pub(super) fn extract_with_limits(
    file: File,
    dest: &Path,
    reject_symlinks: bool,
    expanded_limit: u64,
    memory_kib: usize,
) -> Result<(), CoreError> {
    let archive_error = |error| CoreError::Other(format!("读取 7z 方案压缩包失败：{error}"));
    let mut source = BufReader::new(file);
    let password = Password::empty();
    let archive = match Archive::read_with_memory_limit(&mut source, &password, HEADER_MEMORY_KIB) {
        Ok(archive) => archive,
        Err(error @ sevenz_rust2::Error::MaxMemLimited { .. }) => {
            small_lzma_header(&mut source, &password)
                .map_err(archive_error)?
                .ok_or_else(|| archive_error(error))?
        }
        Err(error) => return Err(archive_error(error)),
    };
    if archive.files.len() > MAX_ARCHIVE_RAW_ENTRIES {
        return Err(too_many_files_local_error());
    }
    // Reaching the next file in a solid block can require decoding excluded entries too.
    // Bound every block and every declared member before opening any output files.
    let mut block_bytes = 0u64;
    for block in &archive.blocks {
        block_bytes = block_bytes.saturating_add(block.get_unpack_size());
        if block_bytes > expanded_limit {
            return Err(oversized_local_error("7z", block_bytes));
        }
    }
    let mut entries = Vec::new();
    let mut member_bytes = 0u64;
    for (index, entry) in archive.files.iter().enumerate() {
        member_bytes = member_bytes.saturating_add(entry.size);
        if member_bytes > expanded_limit {
            return Err(oversized_local_error(&entry.name, member_bytes));
        }
        if entry.is_anti_item {
            continue;
        }
        let is_dir = entry.is_directory || entry.name.ends_with('/');
        let is_symlink = is_link(entry);
        // Order: unsafe path -> symlink (even under excluded paths) -> directory -> excluded.
        let Some(relative) = validate_archive_entry_path(&entry.name, is_dir)? else {
            if is_symlink && reject_symlinks {
                return Err(CoreError::Other(format!(
                    "方案包不能包含符号链接：{}",
                    entry.name
                )));
            }
            continue;
        };
        if is_symlink {
            if reject_symlinks {
                return Err(CoreError::Other(format!(
                    "方案包不能包含符号链接：{relative}"
                )));
            }
            continue;
        }
        if is_dir {
            continue;
        }
        if is_macosx_path(&relative) {
            crate::generic_rime::log_skipped_file("local_7z", &relative, "excluded");
            continue;
        }
        entries.push((index, relative));
    }
    let selected_vec = select_archive_entries(entries)?;
    for (_, relative) in &selected_vec {
        safe_path(dest, relative).map_err(CoreError::Other)?;
    }
    let mut selected = selected_vec
        .into_iter()
        .map(|(index, relative)| (archive.files[index].name.clone(), relative))
        .collect::<BTreeMap<_, _>>();
    let mut extract = |entry: &ArchiveEntry, stream: &mut dyn Read| {
        if !entry.is_directory
            && !entry.is_anti_item
            && !is_link(entry)
            && let Some(relative) = selected.remove(&entry.name)
        {
            write_archive_file(stream, entry.size, dest, &relative)
                .map_err(|error| sevenz_rust2::Error::Other(error.to_string().into()))?;
        }
        Ok(true)
    };
    for (index, block) in archive.blocks.iter().enumerate() {
        // A filter chain can hold multiple dictionaries at the same time.
        let per_coder_kib = memory_kib / block.coders.len().max(1);
        BlockDecoder::new_with_memory_limit(
            1,
            per_coder_kib,
            index,
            &archive,
            &password,
            &mut source,
        )
        .for_each_entries(&mut extract)
        .map_err(archive_error)?;
    }
    for (entry, block) in archive
        .files
        .iter()
        .zip(&archive.stream_map.file_block_index)
    {
        if block.is_none() {
            extract(entry, &mut std::io::empty()).map_err(archive_error)?;
        }
    }
    if !selected.is_empty() {
        return Err(CoreError::Other("7z 方案压缩包缺少文件内容".into()));
    }
    Ok(())
}
