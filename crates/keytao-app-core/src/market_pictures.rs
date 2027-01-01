//! Own background picture preparation, validation, download, and 32 MiB cache for market themes.

use crate::{
    Core,
    cloud_items::archive::{
        custom_image_hash_matches, read_local_background_image, validate_image_bytes,
    },
    scheme::build_client_with_redirects,
};
use image::{
    DynamicImage, ImageDecoder, ImageFormat, ImageReader, Limits, Rgb, RgbImage,
    codecs::jpeg::JpegEncoder, metadata::Orientation,
};
use keytao_theme::editor::resolve_theme_editor_preview;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet, HashMap},
    fs,
    io::Cursor,
    path::{Path, PathBuf},
    sync::{Arc, LazyLock, Mutex, Weak},
    time::SystemTime,
};

use super::{
    MarketError, MarketErrorCode, MarketPicture, REQUEST_TIMEOUT, parse_error_response,
    read_body_limited,
};

pub(super) const MARKET_PICTURE_CACHE_DIR: &str = "market-pictures";
pub(super) const MAX_MARKET_PREVIEW_PICTURE_CACHE_BYTES: u64 = 8 * 1024 * 1024;
pub(super) const MAX_MARKET_FULL_PICTURE_CACHE_BYTES: u64 = 24 * 1024 * 1024;
pub(super) const MAX_MARKET_PICTURE_BYTES: usize = 1024 * 1024;
pub(super) const MAX_MARKET_PREVIEW_PICTURE_BYTES: usize = 256 * 1024;
pub(super) const MAX_MARKET_PICTURE_LONG_SIDE: u32 = 1600;
pub(super) const MAX_MARKET_PREVIEW_PICTURE_LONG_SIDE: u32 = 480;
pub(super) const MIN_MARKET_PICTURE_SHORT_SIDE: u32 = 16;
pub(super) const MAX_MARKET_THEME_PICTURES: usize = 4;
const MAX_LOCAL_DECODE_EDGE: u32 = 4096;
const MAX_LOCAL_DECODE_ALLOC: u64 = 128 * 1024 * 1024;

type PictureDownloadLocks =
    HashMap<(PathBuf, &'static str, String), Weak<tokio::sync::Mutex<()>>>;

static PICTURE_CACHE_LOCK: Mutex<()> = Mutex::new(());
static PICTURE_DOWNLOAD_LOCKS: LazyLock<Mutex<PictureDownloadLocks>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn picture_download_lock(
    cache_root: &Path,
    subdir: &'static str,
    id: &str,
) -> Arc<tokio::sync::Mutex<()>> {
    let mut map = PICTURE_DOWNLOAD_LOCKS
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let key = (cache_root.to_path_buf(), subdir, id.to_owned());
    if let Some(existing) = map.get(&key).and_then(Weak::upgrade) {
        return existing;
    }
    map.retain(|_, v| v.strong_count() > 0);
    let lock = Arc::new(tokio::sync::Mutex::new(()));
    map.insert(key, Arc::downgrade(&lock));
    lock
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct PreparedPicture {
    pub(super) id: String,
    pub(super) content_type: &'static str,
    pub(super) bytes: Vec<u8>,
}

pub(super) fn is_custom_picture_id(id: &str) -> bool {
    id.strip_prefix("custom-").is_some_and(|hex| {
        hex.len() == 64
            && hex
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    })
}

pub(super) fn picture_cache_dir_for(core: &Core) -> PathBuf {
    core.env().cache_dir.join(MARKET_PICTURE_CACHE_DIR)
}

pub(super) fn preview_picture_cache_dir_for(core: &Core) -> PathBuf {
    picture_cache_dir_for(core).join("preview")
}

pub(super) fn full_picture_cache_dir_for(core: &Core) -> PathBuf {
    picture_cache_dir_for(core).join("full")
}

pub(super) fn collect_custom_picture_ids_in_value(value: &Value, out: &mut Vec<String>) {
    fn walk(value: &Value, seen: &mut BTreeSet<String>, out: &mut Vec<String>) {
        match value {
            Value::String(s) => {
                if is_custom_picture_id(s) && seen.insert(s.clone()) {
                    out.push(s.clone());
                }
            }
            Value::Object(map) => {
                for v in map.values() {
                    walk(v, seen, out);
                }
            }
            Value::Array(items) => {
                for item in items {
                    walk(item, seen, out);
                }
            }
            _ => {}
        }
    }
    let mut seen: BTreeSet<String> = out.iter().cloned().collect();
    walk(value, &mut seen, out);
}

pub(super) fn rewrite_picture_ids_in_value(value: &mut Value, map: &BTreeMap<String, String>) {
    if map.is_empty() {
        return;
    }
    match value {
        Value::String(s) => {
            if let Some(new_id) = map.get(s.as_str()) {
                *s = new_id.clone();
            }
        }
        Value::Object(obj) => {
            for v in obj.values_mut() {
                rewrite_picture_ids_in_value(v, map);
            }
        }
        Value::Array(items) => {
            for item in items {
                rewrite_picture_ids_in_value(item, map);
            }
        }
        _ => {}
    }
}

fn parse_rgb_object(val: Option<&Value>) -> Option<[u8; 3]> {
    let obj = val?.as_object()?;
    let r = u8::try_from(obj.get("red")?.as_u64()?).ok()?;
    let g = u8::try_from(obj.get("green")?.as_u64()?).ok()?;
    let b = u8::try_from(obj.get("blue")?.as_u64()?).ok()?;
    Some([r, g, b])
}

pub(super) fn slot_background_rgb_for_id(
    canonical_theme_json: &str,
    theme_val: &Value,
    target_id: &str,
) -> [u8; 3] {
    let light_resolved: Option<Value> = resolve_theme_editor_preview(canonical_theme_json, false)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok());
    let dark_resolved: Option<Value> = resolve_theme_editor_preview(canonical_theme_json, true)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok());

    let slots: [(&str, bool, &str); 6] = [
        ("/light/pc/panel/backgroundImage", false, "/panel/background"),
        (
            "/light/mobile/keyboard/backgroundImage",
            false,
            "/mobile/keyboard/background",
        ),
        ("/dark/pc/panel/backgroundImage", true, "/panel/background"),
        (
            "/dark/mobile/keyboard/backgroundImage",
            true,
            "/mobile/keyboard/background",
        ),
        ("/pc/panel/backgroundImage", false, "/panel/background"),
        (
            "/mobile/keyboard/backgroundImage",
            false,
            "/mobile/keyboard/background",
        ),
    ];

    for (img_ptr, is_dark, bg_ptr) in slots {
        if theme_val.pointer(img_ptr).and_then(Value::as_str) == Some(target_id) {
            let resolved = if is_dark {
                dark_resolved.as_ref()
            } else {
                light_resolved.as_ref()
            };
            if let Some(rgb) = parse_rgb_object(resolved.and_then(|r| r.pointer(bg_ptr))) {
                return rgb;
            }
        }
    }
    parse_rgb_object(
        light_resolved
            .as_ref()
            .and_then(|r| r.pointer("/panel/background")),
    )
    .unwrap_or([255, 255, 255])
}

/// Extract (width, height) from PNG IHDR.
fn png_dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    if bytes.len() < 33 || bytes.get(..16) != Some(b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".as_slice()) {
        return None;
    }
    let w = u32::from_be_bytes(bytes[16..20].try_into().ok()?);
    let h = u32::from_be_bytes(bytes[20..24].try_into().ok()?);
    Some((w, h))
}

/// Parse TIFF IFD0 orientation tag (0x0112) from a PNG `eXIf` chunk payload.
fn parse_exif_orientation(raw: &[u8]) -> Option<Orientation> {
    let tiff = raw.strip_prefix(b"Exif\0\0").unwrap_or(raw);
    if tiff.len() < 8 {
        return None;
    }
    let little = match &tiff[..4] {
        b"II\x2a\x00" => true,
        b"MM\x00\x2a" => false,
        _ => return None,
    };
    let read_u16 = |off: usize| -> Option<u16> {
        let pair: [u8; 2] = tiff.get(off..off + 2)?.try_into().ok()?;
        Some(if little {
            u16::from_le_bytes(pair)
        } else {
            u16::from_be_bytes(pair)
        })
    };
    let read_u32 = |off: usize| -> Option<u32> {
        let quad: [u8; 4] = tiff.get(off..off + 4)?.try_into().ok()?;
        Some(if little {
            u32::from_le_bytes(quad)
        } else {
            u32::from_be_bytes(quad)
        })
    };
    let ifd_offset = usize::try_from(read_u32(4)?).ok()?;
    let count = usize::from(read_u16(ifd_offset)?);
    let mut entry_off = ifd_offset.checked_add(2)?;
    for _ in 0..count {
        let tag = read_u16(entry_off)?;
        let fmt = read_u16(entry_off + 2)?;
        let cnt = read_u32(entry_off + 4)?;
        let val = read_u16(entry_off + 8)?;
        if tag == 0x0112 && fmt == 3 && cnt == 1 {
            return Orientation::from_exif(val.min(255) as u8);
        }
        entry_off = entry_off.checked_add(12)?;
    }
    None
}

fn png_exif_orientation(bytes: &[u8]) -> Option<Orientation> {
    if bytes.len() < 33 || bytes.get(..8) != Some(b"\x89PNG\r\n\x1a\n".as_slice()) {
        return None;
    }
    let mut pos = 8usize;
    while pos + 12 <= bytes.len() {
        let len = u32::from_be_bytes(bytes[pos..pos + 4].try_into().ok()?) as usize;
        let data_end = pos.checked_add(8)?.checked_add(len)?;
        let chunk_end = data_end.checked_add(4)?;
        if chunk_end > bytes.len() {
            return None;
        }
        let ctype = &bytes[pos + 4..pos + 8];
        if ctype == b"eXIf" {
            return parse_exif_orientation(&bytes[pos + 8..data_end]);
        }
        if ctype == b"IEND" {
            break;
        }
        pos = chunk_end;
    }
    None
}

/// Allowed PNG chunks matching server whitelist.
fn is_allowed_png_chunk(ctype: &[u8]) -> bool {
    matches!(
        ctype,
        b"IHDR" | b"PLTE" | b"tRNS" | b"sRGB" | b"gAMA" | b"cHRM" | b"IDAT" | b"IEND"
    )
}

/// Losslessly strip a PNG to the allowed chunk whitelist (`IHDR`, `PLTE`, `tRNS`,
/// `sRGB`, `gAMA`, `cHRM`, `IDAT`, `IEND`), preserving transparency.
/// Returns `None` if the PNG is animated (`acTL`), has EXIF orientation != 1,
/// exceeds `16..=1600` px, or is still over 1 MiB after stripping.
pub(super) fn strip_png_for_upload(bytes: &[u8]) -> Option<Vec<u8>> {
    if !validate_image_bytes("png", bytes) {
        return None;
    }
    if png_exif_orientation(bytes).is_some_and(|o| o != Orientation::NoTransforms) {
        return None;
    }
    let mut pos = 8usize;
    let mut dims = None;
    let mut out = Vec::with_capacity(bytes.len().min(MAX_MARKET_PICTURE_BYTES));
    out.extend_from_slice(b"\x89PNG\r\n\x1a\n");
    while pos + 12 <= bytes.len() {
        let len = u32::from_be_bytes(bytes[pos..pos + 4].try_into().ok()?) as usize;
        let data_end = pos.checked_add(8)?.checked_add(len)?;
        let chunk_end = data_end.checked_add(4)?;
        if chunk_end > bytes.len() {
            return None;
        }
        let ctype = &bytes[pos + 4..pos + 8];
        if ctype == b"acTL" {
            return None;
        }
        if ctype == b"IHDR" && len == 13 {
            let w = u32::from_be_bytes(bytes[pos + 8..pos + 12].try_into().ok()?);
            let h = u32::from_be_bytes(bytes[pos + 12..pos + 16].try_into().ok()?);
            dims = Some((w, h));
        }
        if is_allowed_png_chunk(ctype) {
            if out.len().saturating_add(chunk_end - pos) > MAX_MARKET_PICTURE_BYTES {
                return None;
            }
            out.extend_from_slice(&bytes[pos..chunk_end]);
        }
        if ctype == b"IEND" {
            if chunk_end != bytes.len() {
                return None;
            }
            break;
        }
        pos = chunk_end;
    }
    let (w, h) = dims?;
    if w.max(h) > MAX_MARKET_PICTURE_LONG_SIDE || w.min(h) < MIN_MARKET_PICTURE_SHORT_SIDE {
        return None;
    }
    if out.len() > MAX_MARKET_PICTURE_BYTES || !validate_image_bytes("png", &out) {
        return None;
    }
    decode_image_bounded("png", &out).ok()?;
    Some(out)
}

/// Strict JPEG marker walk verifying no trailing bytes after EOI, optional metadata
/// rejection (APP1..APP15, COM), and whether the Windows/Linux panel baseline decoder
/// (`crates/keytao-theme/src/panel_background.rs::decode_baseline_jpeg`) can draw it as-is.
pub(super) fn inspect_jpeg_strict(bytes: &[u8], reject_metadata: bool) -> Option<(u32, u32, bool)> {
    if bytes.get(..2) != Some(&[0xFF, 0xD8]) {
        return None;
    }
    let mut pos = 2usize;
    let mut dims: Option<(u32, u32)> = None;
    let mut sof_count = 0usize;
    let mut sos_count = 0usize;
    let mut panel_ok = true;
    let mut ncomp = 0usize;
    let mut comp_ids = [0u8; 3];
    let mut comp_q = [0usize; 3];
    let mut qdefined = [false; 4];
    let mut dc_defined = [false; 4];
    let mut ac_defined = [false; 4];

    while pos < bytes.len() {
        if bytes[pos] != 0xFF {
            return None;
        }
        while pos < bytes.len() && bytes[pos] == 0xFF {
            pos += 1;
        }
        if pos >= bytes.len() {
            return None;
        }
        let marker = bytes[pos];
        pos += 1;
        if marker == 0x00 || marker == 0xD8 {
            return None;
        }
        if marker == 0xD9 {
            // Exact EOF after EOI: no trailing bytes allowed.
            if pos != bytes.len() || sos_count == 0 {
                return None;
            }
            let (w, h) = dims?;
            let is_panel_baseline = panel_ok && sof_count == 1 && sos_count == 1 && ncomp > 0;
            return Some((w, h, is_panel_baseline));
        }
        if matches!(marker, 0xD0..=0xD7 | 0x01) {
            panel_ok = false;
            continue;
        }
        if pos + 2 > bytes.len() {
            return None;
        }
        let seg_len = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]) as usize;
        if seg_len < 2 || pos + seg_len > bytes.len() {
            return None;
        }
        let payload = &bytes[pos + 2..pos + seg_len];
        if reject_metadata && matches!(marker, 0xE1..=0xEF | 0xFE) {
            return None;
        }
        match marker {
            // Adobe APP14 can signal RGB/YCCK instead of YCbCr; panel decoder assumes YCbCr.
            0xEE => {
                panel_ok = false;
            }
            // Restart interval (DRI): panel decoder has edge cases with restart markers -> re-encode.
            0xDD => {
                panel_ok = false;
            }
            // DQT: check precision/table index limits matching decode_baseline_jpeg.
            0xDB => {
                let mut i = 0usize;
                while i < payload.len() {
                    let info = payload[i];
                    i += 1;
                    let pq = info >> 4;
                    let tq = usize::from(info & 0x0F);
                    if tq >= 4 || pq > 1 {
                        panel_ok = false;
                        break;
                    }
                    let step = if pq == 0 { 64 } else { 128 };
                    if i + step > payload.len() {
                        panel_ok = false;
                        break;
                    }
                    qdefined[tq] = true;
                    i += step;
                }
            }
            // DHT: check class/id/count limits matching decode_baseline_jpeg.
            0xC4 => {
                let mut i = 0usize;
                while i < payload.len() {
                    let info = payload[i];
                    i += 1;
                    let tc = info >> 4;
                    let th = usize::from(info & 0x0F);
                    if tc > 1 || th >= 4 || i + 16 > payload.len() {
                        panel_ok = false;
                        break;
                    }
                    let total: usize = payload[i..i + 16].iter().map(|&c| usize::from(c)).sum();
                    i += 16;
                    if total > 256 || i + total > payload.len() {
                        panel_ok = false;
                        break;
                    }
                    if tc == 0 {
                        dc_defined[th] = true;
                    } else {
                        ac_defined[th] = true;
                    }
                    i += total;
                }
            }
            0xC0..=0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF => {
                if payload.len() < 6 {
                    return None;
                }
                sof_count += 1;
                let prec = payload[0];
                let height = u32::from(u16::from_be_bytes([payload[1], payload[2]]));
                let width = u32::from(u16::from_be_bytes([payload[3], payload[4]]));
                let comps = usize::from(payload[5]);
                dims = Some((width, height));
                if marker != 0xC0
                    || sof_count != 1
                    || prec != 8
                    || (comps != 1 && comps != 3)
                    || payload.len() != 6 + 3 * comps
                {
                    panel_ok = false;
                } else {
                    ncomp = comps;
                    let mut total_blocks = 0usize;
                    for c in 0..comps {
                        let id = payload[6 + 3 * c];
                        let hv = payload[7 + 3 * c];
                        let q = usize::from(payload[8 + 3 * c]);
                        let h = usize::from(hv >> 4);
                        let v = usize::from(hv & 0x0F);
                        if !(1..=4).contains(&h) || !(1..=4).contains(&v) || q >= 4 {
                            panel_ok = false;
                            break;
                        }
                        comp_ids[c] = id;
                        comp_q[c] = q;
                        total_blocks += h * v;
                    }
                    // Standard Y (1) or Y,Cb,Cr (1,2,3) in order and <= 10 blocks per MCU.
                    let ids_ok = if comps == 1 {
                        comp_ids[0] == 1
                    } else {
                        comp_ids == [1, 2, 3]
                    };
                    if !ids_ok || total_blocks > 10 {
                        panel_ok = false;
                    }
                }
            }
            0xDA => {
                dims?;
                sos_count += 1;
                if sos_count != 1
                    || ncomp == 0
                    || payload.len() != 1 + 2 * ncomp + 3
                    || usize::from(payload[0]) != ncomp
                    || payload[1 + 2 * ncomp] != 0
                    || payload[2 + 2 * ncomp] != 63
                    || payload[3 + 2 * ncomp] != 0
                {
                    panel_ok = false;
                } else {
                    for s in 0..ncomp {
                        let sel = payload[1 + 2 * s];
                        let td_ta = payload[2 + 2 * s];
                        let td = usize::from(td_ta >> 4);
                        let ta = usize::from(td_ta & 0x0F);
                        if sel != comp_ids[s]
                            || td >= 4
                            || ta >= 4
                            || !qdefined[comp_q[s]]
                            || !dc_defined[td]
                            || !ac_defined[ta]
                        {
                            panel_ok = false;
                            break;
                        }
                    }
                }
            }
            0xE0 => {}
            _ => {
                panel_ok = false;
            }
        }
        pos += seg_len;
        if marker == 0xDA {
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
                    return None;
                }
                if bytes[pos] == 0x00 {
                    pos += 1;
                } else if matches!(bytes[pos], 0xD0..=0xD7) {
                    // Restart marker inside entropy scan -> do not pass through as-is.
                    panel_ok = false;
                    pos += 1;
                } else {
                    pos = ff_start;
                    break;
                }
            }
            if pos <= scan_start {
                return None;
            }
        }
    }
    None
}

fn decode_image_bounded(ext: &str, bytes: &[u8]) -> Result<DynamicImage, MarketError> {
    let format = match ext {
        "png" => ImageFormat::Png,
        "jpg" => ImageFormat::Jpeg,
        _ => return Err(MarketError::invalid("仅支持 PNG 或 JPEG 格式的主题图片")),
    };
    let mut reader = ImageReader::with_format(Cursor::new(bytes), format);
    let mut limits = Limits::default();
    limits.max_image_width = Some(MAX_LOCAL_DECODE_EDGE);
    limits.max_image_height = Some(MAX_LOCAL_DECODE_EDGE);
    limits.max_alloc = Some(MAX_LOCAL_DECODE_ALLOC);
    reader.limits(limits);
    let mut decoder = reader
        .into_decoder()
        .map_err(|_| MarketError::invalid("无法解码主题背景图片"))?;
    let orientation = match ext {
        "png" => png_exif_orientation(bytes).unwrap_or(Orientation::NoTransforms),
        _ => decoder.orientation().unwrap_or(Orientation::NoTransforms),
    };
    let mut img = DynamicImage::from_decoder(decoder)
        .map_err(|_| MarketError::invalid("无法解码主题背景图片"))?;
    img.apply_orientation(orientation);
    Ok(img)
}

fn encode_jpeg(rgb: &RgbImage, quality: u8) -> Result<Vec<u8>, MarketError> {
    let mut out = Vec::new();
    let mut encoder = JpegEncoder::new_with_quality(&mut out, quality);
    encoder
        .encode_image(rgb)
        .map_err(|_| MarketError::invalid("压缩主题背景图片失败"))?;
    Ok(out)
}

fn can_pass_through_jpeg(bytes: &[u8]) -> bool {
    if bytes.len() > MAX_MARKET_PICTURE_BYTES || !validate_image_bytes("jpg", bytes) {
        return false;
    }
    let Some((w, h, is_baseline)) = inspect_jpeg_strict(bytes, true) else {
        return false;
    };
    if !is_baseline
        || w.max(h) > MAX_MARKET_PICTURE_LONG_SIDE
        || w.min(h) < MIN_MARKET_PICTURE_SHORT_SIDE
    {
        return false;
    }
    decode_image_bounded("jpg", bytes).is_ok()
}

/// Prepare one local theme picture for market upload per contract:
/// 1. PNG -> copy only allowed chunks (lossless, transparency stays); upload as PNG
///    when <= 1 MiB, sides in 16..=1600, not animated, and EXIF orientation == 1.
///    JPEG -> pass through as-is when <= 1 MiB, sides in 16..=1600, baseline panel-compatible,
///    and without metadata (no COM, no APP1..APP15).
/// 2. Otherwise decode (applying EXIF orientation), flatten transparency over `slot_bg`,
///    longest side <= 1600, JPEG quality 85 -> 75 -> 65 -> sides * 0.85 per step until <= 1 MiB.
pub(super) fn prepare_picture_for_upload(
    ext: &str,
    bytes: &[u8],
    slot_bg: [u8; 3],
) -> Result<PreparedPicture, MarketError> {
    if ext == "png"
        && let Some(clean_png) = strip_png_for_upload(bytes)
    {
        let id = format!("custom-{:x}", Sha256::digest(&clean_png));
        return Ok(PreparedPicture {
            id,
            content_type: "image/png",
            bytes: clean_png,
        });
    }
    if ext == "jpg" && can_pass_through_jpeg(bytes) {
        let id = format!("custom-{:x}", Sha256::digest(bytes));
        return Ok(PreparedPicture {
            id,
            content_type: "image/jpeg",
            bytes: bytes.to_vec(),
        });
    }

    let img = decode_image_bounded(ext, bytes)?;
    let (orig_w, orig_h) = (img.width(), img.height());
    if orig_w.min(orig_h) < MIN_MARKET_PICTURE_SHORT_SIDE {
        return Err(MarketError::invalid(
            "主题背景图片尺寸过小，最短边不能小于 16 像素",
        ));
    }

    let rgba = img.to_rgba8();
    let mut flat = RgbImage::new(orig_w, orig_h);
    for (dst, src) in flat.pixels_mut().zip(rgba.pixels()) {
        let a = u32::from(src[3]);
        if a == 255 {
            *dst = Rgb([src[0], src[1], src[2]]);
        } else if a == 0 {
            *dst = Rgb(slot_bg);
        } else {
            let inv = 255 - a;
            *dst = Rgb([
                ((u32::from(src[0]) * a + u32::from(slot_bg[0]) * inv + 127) / 255) as u8,
                ((u32::from(src[1]) * a + u32::from(slot_bg[1]) * inv + 127) / 255) as u8,
                ((u32::from(src[2]) * a + u32::from(slot_bg[2]) * inv + 127) / 255) as u8,
            ]);
        }
    }

    let base = if orig_w.max(orig_h) > MAX_MARKET_PICTURE_LONG_SIDE {
        let scale = f64::from(MAX_MARKET_PICTURE_LONG_SIDE) / f64::from(orig_w.max(orig_h));
        let nw =
            ((f64::from(orig_w) * scale).round() as u32).clamp(1, MAX_MARKET_PICTURE_LONG_SIDE);
        let nh =
            ((f64::from(orig_h) * scale).round() as u32).clamp(1, MAX_MARKET_PICTURE_LONG_SIDE);
        if nw.min(nh) < MIN_MARKET_PICTURE_SHORT_SIDE {
            return Err(MarketError::invalid("主题背景图片比例过于细长，无法上传"));
        }
        image::imageops::resize(&flat, nw, nh, image::imageops::FilterType::CatmullRom)
    } else {
        flat
    };

    for quality in [85u8, 75, 65] {
        let encoded = encode_jpeg(&base, quality)?;
        if encoded.len() <= MAX_MARKET_PICTURE_BYTES {
            let id = format!("custom-{:x}", Sha256::digest(&encoded));
            return Ok(PreparedPicture {
                id,
                content_type: "image/jpeg",
                bytes: encoded,
            });
        }
    }

    let (mut cw, mut ch) = base.dimensions();
    loop {
        let nw = ((f64::from(cw) * 0.85).round() as u32).min(cw.saturating_sub(1));
        let nh = ((f64::from(ch) * 0.85).round() as u32).min(ch.saturating_sub(1));
        if nw.min(nh) < MIN_MARKET_PICTURE_SHORT_SIDE {
            return Err(MarketError::too_large(
                "主题背景图片体积过大，压缩后仍超过 1 MB 上限",
            ));
        }
        cw = nw;
        ch = nh;
        let resized =
            image::imageops::resize(&base, cw, ch, image::imageops::FilterType::CatmullRom);
        let encoded = encode_jpeg(&resized, 65)?;
        if encoded.len() <= MAX_MARKET_PICTURE_BYTES {
            let id = format!("custom-{:x}", Sha256::digest(&encoded));
            return Ok(PreparedPicture {
                id,
                content_type: "image/jpeg",
                bytes: encoded,
            });
        }
    }
}

/// Validate a picture CDN URL against `cdn_base` (`https` in prod, `market/pictures/<file>`).
pub(super) fn validate_market_picture_url(
    raw_url: Option<&str>,
    cdn_base: &str,
) -> Result<(reqwest::Url, &'static str), MarketError> {
    let raw = raw_url
        .map(str::trim)
        .filter(|u| !u.is_empty())
        .ok_or_else(|| MarketError::new(MarketErrorCode::NotFound, "主题图片暂无可下载地址"))?;
    let base_trimmed = cdn_base.trim().trim_end_matches('/');
    let expected_prefix = format!("{base_trimmed}/market/pictures/");
    if !raw.starts_with(&expected_prefix) {
        return Err(MarketError::invalid("图片下载地址不在允许的 CDN 范围内"));
    }
    let base = reqwest::Url::parse(base_trimmed)
        .map_err(|_| MarketError::invalid("市场 CDN 地址配置无效"))?;
    let url =
        reqwest::Url::parse(raw).map_err(|_| MarketError::invalid("图片下载地址格式无效"))?;
    #[cfg(test)]
    let scheme_ok = url.scheme() == "https"
        || (url.scheme() == "http" && matches!(url.host_str(), Some("127.0.0.1" | "localhost")));
    #[cfg(not(test))]
    let scheme_ok = url.scheme() == "https";
    if !scheme_ok
        || url.scheme() != base.scheme()
        || url.host_str() != base.host_str()
        || url.port_or_known_default() != base.port_or_known_default()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || url.path().contains("..")
        || url.path().contains('\\')
    {
        return Err(MarketError::invalid("图片下载地址不在允许的 CDN 范围内"));
    }
    let Some(filename) = url.path().strip_prefix("/market/pictures/") else {
        return Err(MarketError::invalid("图片下载地址不在允许的 CDN 范围内"));
    };
    if filename.is_empty()
        || filename.contains('/')
        || !filename
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    {
        return Err(MarketError::invalid("图片下载地址格式无效"));
    }
    let ext = if filename.ends_with(".jpg") {
        "jpg"
    } else if filename.ends_with(".png") {
        "png"
    } else {
        return Err(MarketError::invalid("图片下载地址格式不受支持"));
    };
    Ok((url, ext))
}

pub(super) fn verify_full_picture_bytes(
    id: &str,
    expected_ext: Option<&str>,
    bytes: &[u8],
) -> Result<&'static str, MarketError> {
    if !is_custom_picture_id(id) {
        return Err(MarketError::invalid("主题图片标识无效"));
    }
    if bytes.len() > MAX_MARKET_PICTURE_BYTES {
        return Err(MarketError::too_large("主题图片超过 1 MB 上限"));
    }
    let ext = if bytes.get(..8) == Some(b"\x89PNG\r\n\x1a\n".as_slice()) {
        "png"
    } else if bytes.get(..2) == Some(&[0xFF, 0xD8]) {
        "jpg"
    } else {
        return Err(MarketError::invalid("主题图片格式无效"));
    };
    if let Some(expected) = expected_ext
        && expected != ext
    {
        return Err(MarketError::invalid("主题图片格式与链接不匹配"));
    }
    if !validate_image_bytes(ext, bytes) {
        return Err(MarketError::invalid("主题图片已损坏或格式无效"));
    }
    let (w, h) = match ext {
        "png" => png_dimensions(bytes)
            .ok_or_else(|| MarketError::invalid("主题图片已损坏或格式无效"))?,
        "jpg" => {
            let (w, h, _) = inspect_jpeg_strict(bytes, false)
                .ok_or_else(|| MarketError::invalid("主题图片已损坏或包含无效数据"))?;
            (w, h)
        }
        _ => unreachable!(),
    };
    if w.min(h) < MIN_MARKET_PICTURE_SHORT_SIDE || w.max(h) > MAX_MARKET_PICTURE_LONG_SIDE {
        return Err(MarketError::invalid("主题图片尺寸超出允许范围"));
    }
    if !custom_image_hash_matches(id, bytes) {
        return Err(MarketError::invalid("主题图片校验失败，哈希不匹配"));
    }
    Ok(ext)
}

pub(super) fn verify_preview_picture_bytes(
    expected_ext: &str,
    bytes: &[u8],
) -> Result<(), MarketError> {
    if bytes.len() > MAX_MARKET_PREVIEW_PICTURE_BYTES {
        return Err(MarketError::too_large("主题预览图超过 256 KB 上限"));
    }
    let real_ext = if bytes.get(..8) == Some(b"\x89PNG\r\n\x1a\n".as_slice()) {
        "png"
    } else if bytes.get(..2) == Some(&[0xFF, 0xD8]) {
        "jpg"
    } else {
        return Err(MarketError::invalid("主题预览图格式无效"));
    };
    if real_ext != expected_ext {
        return Err(MarketError::invalid("主题预览图格式与链接不匹配"));
    }
    if !validate_image_bytes(real_ext, bytes) {
        return Err(MarketError::invalid("主题预览图格式无效"));
    }
    let (w, h) = match real_ext {
        "png" => png_dimensions(bytes)
            .ok_or_else(|| MarketError::invalid("主题预览图格式无效"))?,
        "jpg" => {
            let (w, h, _) = inspect_jpeg_strict(bytes, false)
                .ok_or_else(|| MarketError::invalid("主题预览图格式无效"))?;
            (w, h)
        }
        _ => unreachable!(),
    };
    if w == 0 || h == 0 || w.max(h) > MAX_MARKET_PREVIEW_PICTURE_LONG_SIDE {
        return Err(MarketError::invalid("主题预览图尺寸超出允许范围"));
    }
    Ok(())
}

fn touch_mtime_best_effort(path: &Path) {
    if let Ok(file) = fs::OpenOptions::new().write(true).open(path) {
        let _ = file.set_modified(SystemTime::now());
    }
}

pub(super) fn read_cached_preview_picture(
    cache_root: &Path,
    id: &str,
    expected_ext: &str,
) -> Option<PathBuf> {
    if !is_custom_picture_id(id) || !matches!(expected_ext, "jpg" | "png") {
        return None;
    }
    let path = cache_root
        .join("preview")
        .join(format!("{id}.{expected_ext}"));
    let meta = fs::symlink_metadata(&path).ok()?;
    if !meta.is_file() || meta.len() > MAX_MARKET_PREVIEW_PICTURE_BYTES as u64 {
        let _ = fs::remove_file(&path);
        return None;
    }
    let bytes = fs::read(&path).ok()?;
    if verify_preview_picture_bytes(expected_ext, &bytes).is_err() {
        let _ = fs::remove_file(&path);
        return None;
    }
    touch_mtime_best_effort(&path);
    Some(path)
}

pub(super) fn read_cached_full_picture(
    cache_root: &Path,
    id: &str,
) -> Option<(&'static str, Vec<u8>)> {
    if !is_custom_picture_id(id) {
        return None;
    }
    let dir = cache_root.join("full");
    for ext in ["jpg", "png"] {
        let path = dir.join(format!("{id}.{ext}"));
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_file() || meta.len() > MAX_MARKET_PICTURE_BYTES as u64 {
            let _ = fs::remove_file(&path);
            continue;
        }
        let Ok(bytes) = fs::read(&path) else {
            continue;
        };
        if verify_full_picture_bytes(id, Some(ext), &bytes).is_ok() {
            touch_mtime_best_effort(&path);
            return Some((ext, bytes));
        }
        let _ = fs::remove_file(&path);
    }
    None
}

pub(super) fn write_cached_picture(
    cache_root: &Path,
    subdir: &str,
    id: &str,
    ext: &str,
    bytes: &[u8],
) -> bool {
    let _guard = PICTURE_CACHE_LOCK
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let dir = cache_root.join(subdir);
    if fs::create_dir_all(&dir).is_err() {
        return false;
    }
    let max_bytes = match subdir {
        "preview" => MAX_MARKET_PREVIEW_PICTURE_CACHE_BYTES,
        _ => MAX_MARKET_FULL_PICTURE_CACHE_BYTES,
    };
    let target = dir.join(format!("{id}.{ext}"));
    // Replacing an existing valid file is never necessary: same id = same bytes for full,
    // and for previews keep the existing valid file.
    if let Ok(meta) = fs::symlink_metadata(&target)
        && meta.is_file()
    {
        let existing_valid = match subdir {
            "preview" => {
                meta.len() <= MAX_MARKET_PREVIEW_PICTURE_BYTES as u64
                    && fs::read(&target)
                        .ok()
                        .is_some_and(|b| verify_preview_picture_bytes(ext, &b).is_ok())
            }
            _ => {
                meta.len() <= MAX_MARKET_PICTURE_BYTES as u64
                    && fs::read(&target)
                        .ok()
                        .is_some_and(|b| verify_full_picture_bytes(id, Some(ext), &b).is_ok())
            }
        };
        if existing_valid {
            touch_mtime_best_effort(&target);
            prune_picture_dir_to(&dir, max_bytes, Some(&target));
            return true;
        }
    }
    if keytao_core::write_file_atomic(&target, bytes).is_err() {
        return false;
    }
    if subdir == "preview" {
        let other_ext = if ext == "jpg" { "png" } else { "jpg" };
        let sibling = dir.join(format!("{id}.{other_ext}"));
        if fs::symlink_metadata(&sibling).is_ok_and(|m| m.is_file()) {
            let _ = fs::remove_file(&sibling);
        }
    }
    prune_picture_dir_to(&dir, max_bytes, Some(&target));
    true
}

pub(super) fn prune_picture_dir_to(dir: &Path, max_bytes: u64, keep_path: Option<&Path>) {
    let mut files = Vec::new();
    let mut total: u64 = 0;
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        let Some(name) = entry.file_name().into_string().ok() else {
            continue;
        };
        if name.starts_with('.') || !(name.ends_with(".jpg") || name.ends_with(".png")) {
            continue;
        }
        let size = meta.len();
        let modified = meta.modified().unwrap_or(SystemTime::UNIX_EPOCH);
        total = total.saturating_add(size);
        files.push((modified, path, size));
    }
    if total <= max_bytes {
        return;
    }
    files.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
    for (_, path, size) in files {
        if total <= max_bytes {
            break;
        }
        if keep_path == Some(path.as_path()) {
            continue;
        }
        if fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(size);
        }
    }
}

pub(super) async fn download_picture_bytes(
    core: &Core,
    url: reqwest::Url,
    max_bytes: usize,
) -> Result<Vec<u8>, MarketError> {
    let client = build_client_with_redirects(core, false).map_err(MarketError::invalid)?;
    let mut response = client
        .get(url)
        .timeout(REQUEST_TIMEOUT)
        .send()
        .await
        .map_err(|_| MarketError::offline("网络不可用，请检查网络连接"))?;
    if response.status().is_redirection() {
        return Err(MarketError::invalid("图片下载地址不允许重定向"));
    }
    if !response.status().is_success() {
        return Err(parse_error_response(response).await);
    }
    let (bytes, _) = read_body_limited(&mut response, max_bytes).await?;
    Ok(bytes)
}

/// Fetch and verify one full picture for installation or detail view, reusing
/// local `theme-backgrounds/` (when `theme_path` is supplied) or the market
/// picture cache before hitting the CDN. Returns `(ext, bytes, changed)` where
/// `changed` is true when the cache file was written during this call.
pub(super) async fn fetch_verified_full_picture(
    core: &Core,
    cdn_base: &str,
    theme_path: Option<&Path>,
    pic: &MarketPicture,
) -> Result<(String, Vec<u8>, bool), MarketError> {
    let (url, url_ext) = validate_market_picture_url(pic.url.as_deref(), cdn_base)?;
    if pic.bytes > MAX_MARKET_PICTURE_BYTES as u64 {
        return Err(MarketError::too_large("主题图片超过 1 MB 上限"));
    }
    if let Some(tp) = theme_path
        && let Ok(Some((ext, bytes))) = read_local_background_image(tp, &pic.id)
        && verify_full_picture_bytes(&pic.id, Some(url_ext), &bytes).is_ok()
    {
        return Ok((ext, bytes, false));
    }
    let cache_root = picture_cache_dir_for(core);
    if let Some((ext, bytes)) = read_cached_full_picture(&cache_root, &pic.id)
        && ext == url_ext
        && (pic.bytes == 0 || bytes.len() as u64 == pic.bytes)
    {
        return Ok((ext.to_owned(), bytes, false));
    }
    let slot = picture_download_lock(&cache_root, "full", &pic.id);
    let _slot_guard = slot.lock().await;
    // Second look into the cache after waiting for the download slot.
    if let Some((ext, bytes)) = read_cached_full_picture(&cache_root, &pic.id)
        && ext == url_ext
        && (pic.bytes == 0 || bytes.len() as u64 == pic.bytes)
    {
        return Ok((ext.to_owned(), bytes, true));
    }
    let bytes = download_picture_bytes(core, url, MAX_MARKET_PICTURE_BYTES).await?;
    if pic.bytes > 0 && bytes.len() as u64 != pic.bytes {
        return Err(MarketError::invalid("主题图片校验失败，大小不匹配"));
    }
    let ext = verify_full_picture_bytes(&pic.id, Some(url_ext), &bytes)?;
    let cached = write_cached_picture(&cache_root, "full", &pic.id, ext, &bytes);
    if theme_path.is_none() && !cached {
        return Err(MarketError::invalid("写入主题图片缓存失败"));
    }
    Ok((ext.to_owned(), bytes, cached))
}

/// Fetch and verify one preview picture into `market-pictures/preview/<id>.jpg|png`.
/// Returns `(path, changed)` where `changed` is true when the cache file was
/// written during this call.
pub(super) async fn fetch_verified_preview_picture(
    core: &Core,
    cdn_base: &str,
    pic: &MarketPicture,
) -> Result<(PathBuf, bool), MarketError> {
    if !is_custom_picture_id(&pic.id) {
        return Err(MarketError::invalid("主题图片标识无效"));
    }
    let (url, url_ext) = validate_market_picture_url(pic.preview_url.as_deref(), cdn_base)?;
    let cache_root = picture_cache_dir_for(core);
    if let Some(existing) = read_cached_preview_picture(&cache_root, &pic.id, url_ext) {
        return Ok((existing, false));
    }
    let slot = picture_download_lock(&cache_root, "preview", &pic.id);
    let _slot_guard = slot.lock().await;
    // Second look into the cache after waiting for the download slot.
    if let Some(existing) = read_cached_preview_picture(&cache_root, &pic.id, url_ext) {
        return Ok((existing, true));
    }
    let bytes = download_picture_bytes(core, url, MAX_MARKET_PREVIEW_PICTURE_BYTES).await?;
    verify_preview_picture_bytes(url_ext, &bytes)?;
    if !write_cached_picture(&cache_root, "preview", &pic.id, url_ext, &bytes) {
        return Err(MarketError::invalid("写入主题预览图缓存失败"));
    }
    Ok((
        cache_root
            .join("preview")
            .join(format!("{}.{url_ext}", pic.id)),
        true,
    ))
}
