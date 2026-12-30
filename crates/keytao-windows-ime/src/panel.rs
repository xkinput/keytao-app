//! Candidate panel renderer — direct port of keytao-linux-ime/src/panel.rs.
//!
//! Renders to a raw BGRA pixel buffer.  On Windows this buffer is fed to
//! UpdateLayeredWindow; on Linux to wl_shm / XCB image upload.
//!
use keytao_core::ImeState;
use keytao_theme::{
    ai_card::{self, AiCardLayout, AiFocus, CorrectionPiece},
    panel_hit::{fit_candidate_widths, layout, PanelClick, PanelGeometry, PanelHitAreas, PanelRect},
    resolved_panel_shadow, scaled_candidate_panel, CandidateOptionModel, CandidatePanelInput,
    CandidatePanelModel, CommentPosition, FontWeight, PanelOrientation, PanelShadow,
    ResolvedImeTheme, RgbaColor, ThemeCandidate, ThemeResolver, UiCapabilities,
};
use std::{
    borrow::Cow,
    cell::{Cell, RefCell},
    collections::{hash_map::DefaultHasher, HashMap},
    fmt::{self, Debug, Write as _},
    hash::{Hash, Hasher},
    io::Read,
    os::windows::{fs::OpenOptionsExt, io::AsRawHandle},
    path::{Path, PathBuf},
    sync::{Arc, Mutex, OnceLock},
};
use tiny_skia::*;
use windows::{
    core::PCWSTR,
    Win32::{
        Foundation::HANDLE,
        Storage::FileSystem::{
            GetDriveTypeW, GetFinalPathNameByHandleW, GetVolumePathNameW, FILE_SHARE_DELETE,
            FILE_SHARE_READ, VOLUME_NAME_DOS,
        },
    },
};

#[allow(dead_code)]
#[path = "../../keytao-theme/src/ai_sparkle.rs"]
mod ai_sparkle;
#[allow(dead_code)]
#[path = "../../keytao-theme/src/panel_background.rs"]
mod panel_background;
use panel_background::{
    correction_arrow_slot_width, draw_correction_arrow, draw_finished_rect, draw_nav_chevron,
    draw_rounded_rect, mode_hint_background_image, mode_hint_material, shadow_backdrop, Finish,
    PanelBackground,
};

pub(crate) fn ai_focus_from_state(state: &ImeState) -> AiFocus {
    AiFocus {
        prediction: state.prediction,
        cloud_start: state.cloud_start,
        cloud_focused: state.cloud_focused,
        loading: state.prediction_loading,
        habit_only: state.prediction_source == Some(keytao_core::PredictionSource::Habit),
    }
}

use crate::{
    color_emoji::{
        composite_premultiplied_rgba, text_clusters, ColorEmojiGlyph, ColorEmojiRasterizer,
    },
    outline_font::{select_collection_face, FontData, Metrics, OutlineFont},
};

pub(crate) fn css_weight(weight: FontWeight) -> u16 {
    match weight {
        FontWeight::UltraLight => 100,
        FontWeight::Thin => 200,
        FontWeight::Light => 300,
        FontWeight::Regular => 400,
        FontWeight::Medium => 500,
        FontWeight::SemiBold => 600,
        FontWeight::Bold => 700,
        FontWeight::Heavy => 800,
        FontWeight::Black => 900,
    }
}

#[allow(dead_code)]
pub(crate) fn lighter_weight(weight: FontWeight) -> FontWeight {
    match weight {
        FontWeight::Black | FontWeight::Heavy | FontWeight::Bold => FontWeight::Regular,
        FontWeight::SemiBold | FontWeight::Medium | FontWeight::Regular => FontWeight::Light,
        FontWeight::Light | FontWeight::Thin | FontWeight::UltraLight => FontWeight::Thin,
    }
}

#[allow(dead_code)]
pub(crate) fn emphasized_weight(weight: FontWeight) -> FontWeight {
    match weight {
        FontWeight::UltraLight
        | FontWeight::Thin
        | FontWeight::Light
        | FontWeight::Regular
        | FontWeight::Medium => FontWeight::SemiBold,
        FontWeight::SemiBold | FontWeight::Bold | FontWeight::Heavy | FontWeight::Black => weight,
    }
}

// ── Font loader ───────────────────────────────────────────────────────────────

const FONT_PROBE_SIZE: f32 = 24.0;
const DRIVE_FIXED: u32 = 3;
const MAX_GLYPH_EXTENT_FACTOR: f32 = 8.0;
const MIN_GLYPH_EXTENT_PX: f32 = 64.0;
const MAX_PIXMAP_WIDTH: u32 = 4096;
const MAX_PIXMAP_HEIGHT: u32 = 2160;

fn clamp_pixmap_size(width: f32, height: f32, max_width: f32, max_height: f32) -> (u32, u32) {
    let max_w = if max_width.is_finite() && max_width >= 1.0 {
        (max_width.floor() as u32).clamp(1, MAX_PIXMAP_WIDTH)
    } else {
        MAX_PIXMAP_WIDTH
    };
    let max_h = if max_height.is_finite() && max_height >= 1.0 {
        (max_height.floor() as u32).clamp(1, MAX_PIXMAP_HEIGHT)
    } else {
        MAX_PIXMAP_HEIGHT
    };
    let w = if width.is_finite() && width > 0.0 {
        (width.ceil() as u32).clamp(1, max_w)
    } else {
        1
    };
    let h = if height.is_finite() && height > 0.0 {
        (height.ceil() as u32).clamp(1, max_h)
    } else {
        1
    };
    (w, h)
}

fn allocate_panel_pixmap(
    width: f32,
    height: f32,
    max_width: f32,
    max_height: f32,
) -> Option<Pixmap> {
    let (width, height) = clamp_pixmap_size(width, height, max_width, max_height);
    Pixmap::new(width, height)
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct FontCacheKey {
    family: String,
    file: Option<String>,
    index: u32,
}

impl FontCacheKey {
    fn new(family: Option<&str>, file: Option<&str>, index: u32) -> Self {
        let family = family.unwrap_or("").trim().to_owned();
        let file = file
            .map(str::trim)
            .filter(|path| !path.is_empty())
            .map(str::to_owned);
        let index = if file.is_some() { index } else { 0 };
        Self {
            family,
            file,
            index,
        }
    }
}

pub struct FontSet {
    key: FontCacheKey,
    imported_loaded: bool,
    imported_data: Option<FontData>,
    primary_weight: u16,
    fonts: Vec<Arc<OutlineFont>>,
    secondary: Mutex<HashMap<u16, Arc<[Arc<OutlineFont>]>>>,
    allow_lazy_load: bool,
}

impl FontSet {
    #[cfg(test)]
    fn empty() -> Self {
        Self {
            key: FontCacheKey::default(),
            imported_loaded: true,
            imported_data: None,
            primary_weight: 400,
            fonts: Vec::new(),
            secondary: Mutex::new(HashMap::new()),
            allow_lazy_load: false,
        }
    }

    pub(crate) fn imported_loaded(&self) -> bool {
        self.imported_loaded
    }

    #[cfg(test)]
    pub(crate) fn loaded_weight_count(&self) -> usize {
        let secondary = self
            .secondary
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .len();
        usize::from(!self.fonts.is_empty()) + secondary
    }

    /// First visible glyph in fallback order at the set's primary weight.
    pub fn rasterize(&self, ch: char, size: f32) -> Option<(Metrics, Vec<u8>)> {
        rasterize_from_faces(&self.fonts, ch, size)
    }

    /// First visible glyph in fallback order at `weight`, loading a secondary
    /// weight stack only on first request.
    pub fn rasterize_weighted(
        &self,
        ch: char,
        size: f32,
        weight: FontWeight,
    ) -> Option<(Metrics, Vec<u8>)> {
        let wanted = css_weight(weight);
        if wanted == self.primary_weight || !self.allow_lazy_load {
            return rasterize_from_faces(&self.fonts, ch, size);
        }
        let faces = self.secondary_faces(wanted);
        rasterize_from_faces(&faces, ch, size)
    }

    fn line_advance(&self, size: f32, weight: FontWeight) -> f32 {
        let wanted = css_weight(weight);
        let compute = |faces: &[Arc<OutlineFont>]| {
            faces
                .iter()
                .filter_map(|font| {
                    let line = font.horizontal_line_metrics(size).new_line_size;
                    line.is_finite().then_some(line)
                })
                .fold(size * 1.25, f32::max)
        };
        if wanted == self.primary_weight || !self.allow_lazy_load {
            compute(&self.fonts)
        } else {
            let faces = self.secondary_faces(wanted);
            compute(&faces)
        }
    }

    fn secondary_faces(&self, wanted: u16) -> Arc<[Arc<OutlineFont>]> {
        if let Some(existing) = self
            .secondary
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .get(&wanted)
            .cloned()
        {
            return existing;
        }
        let mut loaded = if let Some(data) = self.imported_data.as_ref() {
            load_imported_font_from_data(data, &self.key.family, self.key.index, wanted)
                .map(|font| vec![Arc::new(font)])
                .unwrap_or_default()
        } else {
            load_family_fonts(&self.key.family, wanted)
        };
        loaded.extend(default_faces_for_weight(wanted));
        let faces: Arc<[Arc<OutlineFont>]> = Arc::from(loaded);
        let mut cache = self
            .secondary
            .lock()
            .unwrap_or_else(|error| error.into_inner());
        Arc::clone(cache.entry(wanted).or_insert_with(|| Arc::clone(&faces)))
    }
}

fn rasterize_from_faces(
    faces: &[Arc<OutlineFont>],
    ch: char,
    size: f32,
) -> Option<(Metrics, Vec<u8>)> {
    if !size.is_finite() || size <= 0.0 {
        return None;
    }
    let max_extent = (size * MAX_GLYPH_EXTENT_FACTOR).max(MIN_GLYPH_EXTENT_PX);
    faces.iter().find_map(|font| {
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if !font.has_glyph(ch) {
                return None;
            }
            let (metrics, bitmap) = font.rasterize(ch, size);
            let sane_advance = metrics.advance_width.is_finite()
                && metrics.advance_width >= 0.0
                && metrics.advance_width <= max_extent;
            let sane_bitmap = (metrics.width as f32) <= max_extent
                && (metrics.height as f32) <= max_extent
                && (metrics.xmin as f32).abs() <= max_extent
                && (metrics.ymin as f32).abs() <= max_extent;
            let visible = if ch.is_whitespace() {
                metrics.advance_width > 0.0
            } else {
                metrics.width > 0
                    && metrics.height > 0
                    && bitmap.iter().any(|alpha| *alpha != 0)
            };
            (sane_advance && sane_bitmap && visible).then_some((metrics, bitmap))
        }))
        .ok()
        .flatten()
    })
}

fn open_shared_read(path: &Path) -> Option<std::fs::File> {
    // Do not share for writing so no process can overwrite mapped bytes in place;
    // FILE_SHARE_DELETE still lets the App rename an in-use font to `.trash-*`.
    let share = (FILE_SHARE_READ | FILE_SHARE_DELETE).0;
    std::fs::OpenOptions::new()
        .read(true)
        .share_mode(share)
        .open(path)
        .ok()
}

fn is_on_fixed_drive(file: &std::fs::File) -> bool {
    let handle = HANDLE(file.as_raw_handle());
    let mut path_buf = vec![0u16; 260];
    let len = loop {
        let written = unsafe { GetFinalPathNameByHandleW(handle, &mut path_buf, VOLUME_NAME_DOS) };
        if written == 0 {
            return false;
        }
        let needed = written as usize;
        if needed < path_buf.len() {
            break needed;
        }
        if needed > 32_768 {
            return false;
        }
        path_buf.resize(needed + 1, 0);
    };
    let mut slice = &path_buf[..len];
    let ascii_eq = |word: u16, ch: u8| word < 128 && (word as u8).eq_ignore_ascii_case(&ch);
    let prefix = [b'\\' as u16, b'\\' as u16, b'?' as u16, b'\\' as u16];
    if slice.len() >= 8
        && slice[..4] == prefix
        && ascii_eq(slice[4], b'u')
        && ascii_eq(slice[5], b'n')
        && ascii_eq(slice[6], b'c')
        && slice[7] == b'\\' as u16
    {
        return false;
    }
    if slice.len() >= 7
        && slice[..4] == prefix
        && slice[4] < 128
        && (slice[4] as u8).is_ascii_alphabetic()
        && slice[5] == b':' as u16
        && slice[6] == b'\\' as u16
    {
        slice = &slice[4..];
    }
    let mut wide = Vec::with_capacity(slice.len() + 1);
    wide.extend_from_slice(slice);
    wide.push(0);
    let mut volume = vec![0u16; wide.len().max(260)];
    if unsafe { GetVolumePathNameW(PCWSTR(wide.as_ptr()), &mut volume) }.is_err() {
        return false;
    }
    unsafe { GetDriveTypeW(PCWSTR(volume.as_ptr())) == DRIVE_FIXED }
}

fn read_bounded_font(file: std::fs::File, max_bytes: u64) -> Option<FontData> {
    let mut buf = Vec::new();
    file.take(max_bytes.saturating_add(1))
        .read_to_end(&mut buf)
        .ok()?;
    if buf.is_empty() || buf.len() as u64 > max_bytes {
        return None;
    }
    Some(Arc::new(buf))
}

/// Mapped pages are shared with GDI and other hosts instead of private memory.
fn map_font(path: &Path) -> Option<FontData> {
    let file = open_shared_read(path)?;
    let meta = file.metadata().ok()?;
    if !meta.is_file() || meta.len() == 0 {
        return None;
    }
    // SAFETY: callers pass system fonts only, opened without FILE_SHARE_WRITE,
    // and Windows refuses to truncate a mapped file.
    let data = unsafe { memmap2::Mmap::map(&file) }.ok()?;
    Some(Arc::new(data))
}

/// Share each system font file mapping process-wide so loading multiple weights
/// or reloading themes never duplicates mapped views or copies bytes.
fn map_system_font(path: &Path) -> Option<FontData> {
    static MAPS: OnceLock<Mutex<HashMap<PathBuf, FontData>>> = OnceLock::new();
    let cache = MAPS.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some(existing) = cache
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .get(path)
        .cloned()
    {
        return Some(existing);
    }
    let mapped = map_font(path)?;
    let mut guard = cache.lock().unwrap_or_else(|error| error.into_inner());
    let entry = guard
        .entry(path.to_path_buf())
        .or_insert_with(|| Arc::clone(&mapped));
    Some(Arc::clone(entry))
}

/// Map an imported font from a fixed local drive instead of copying it into
/// private memory; read from network/removable volumes instead of mapping to
/// avoid SEH EXCEPTION_IN_PAGE_ERROR when the volume disconnects.
fn load_imported_font_data(path: &Path) -> Option<FontData> {
    let file = open_shared_read(path)?;
    let meta = file.metadata().ok()?;
    let limit = keytao_theme::font_resolution::metadata::MAX_FONT_FILE_BYTES;
    if !meta.is_file() || meta.len() == 0 || meta.len() > limit {
        return None;
    }
    if is_on_fixed_drive(&file) {
        // SAFETY: the file lives on a fixed local volume, is opened without
        // FILE_SHARE_WRITE, Windows refuses to truncate a mapped file, and
        // FILE_SHARE_DELETE lets the App rename an in-use file to `.trash-*`.
        let data = unsafe { memmap2::Mmap::map(&file) }.ok()?;
        Some(Arc::new(data))
    } else {
        read_bounded_font(file, limit)
    }
}

fn load_imported_font_from_data(
    data: &FontData,
    family: &str,
    index: u32,
    wanted_weight: u16,
) -> Option<OutlineFont> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let selected_index = select_collection_face(
            (**data).as_ref(),
            (!family.is_empty()).then_some(family),
            index,
            wanted_weight,
        )?;
        let face = ttf_parser::Face::parse((**data).as_ref(), selected_index).ok()?;
        if face.units_per_em() == 0 || face.number_of_glyphs() == 0 {
            return None;
        }
        let font = OutlineFont::with_weight(Arc::clone(data), selected_index, wanted_weight, false)?;
        font.horizontal_line_metrics(FONT_PROBE_SIZE)
            .new_line_size
            .is_finite()
            .then_some(font)
    }))
    .ok()
    .flatten()
}

fn load_imported_font(
    path: &Path,
    family: &str,
    index: u32,
    wanted_weight: u16,
) -> Option<(FontData, OutlineFont)> {
    let data = load_imported_font_data(path)?;
    let font = load_imported_font_from_data(&data, family, index, wanted_weight)?;
    Some((data, font))
}

/// A mapping would block uninstalling or replacing a font that the user installed.
fn read_font(path: &Path) -> Option<FontData> {
    Some(Arc::new(std::fs::read(path).ok()?))
}

fn is_system_font(path: &Path) -> bool {
    let root = std::env::var_os("SystemRoot").unwrap_or_else(|| r"C:\Windows".into());
    path.parent().is_some_and(|dir| {
        dir.as_os_str()
            .eq_ignore_ascii_case(Path::new(&root).join("Fonts"))
    })
}

fn has_visible_sample(font: &OutlineFont, samples: &[char]) -> bool {
    samples.iter().any(|sample| {
        if !font.has_glyph(*sample) {
            return false;
        }
        let (metrics, bitmap) = font.rasterize(*sample, FONT_PROBE_SIZE);
        metrics.width > 0 && metrics.height > 0 && bitmap.iter().any(|alpha| *alpha != 0)
    })
}

fn load_font_with_samples(
    path: &str,
    samples: &[char],
    wanted_weight: u16,
    allow_synthetic_bold: bool,
) -> Option<OutlineFont> {
    let data = map_system_font(Path::new(path))?;
    for collection_index in 0..16 {
        let Some(font) = OutlineFont::with_weight(
            Arc::clone(&data),
            collection_index,
            wanted_weight,
            allow_synthetic_bold,
        ) else {
            if collection_index == 0 {
                tracing::debug!("rejected unreadable font: {path}");
            }
            break;
        };
        if has_visible_sample(&font, samples) {
            tracing::info!("loaded font: {path} (collection index {collection_index})");
            return Some(font);
        }
    }
    None
}

#[cfg(any(test, not(target_os = "windows")))]
fn font_database() -> &'static fontdb::Database {
    static DATABASE: OnceLock<fontdb::Database> = OnceLock::new();
    DATABASE.get_or_init(|| {
        let mut database = fontdb::Database::new();
        database.load_system_fonts();
        #[cfg(target_os = "windows")]
        if let Some(local_app_data) = std::env::var_os("LOCALAPPDATA") {
            database.load_fonts_dir(
                std::path::PathBuf::from(local_app_data).join("Microsoft/Windows/Fonts"),
            );
        }
        database
    })
}

fn lookup_system_font_file(name: &str, wanted_weight: u16) -> Option<(PathBuf, u32)> {
    #[cfg(target_os = "windows")]
    {
        keytao_theme::font_resolution::find_system_font_file(name, wanted_weight)
    }
    #[cfg(not(target_os = "windows"))]
    {
        let database = font_database();
        let id = database.query(&fontdb::Query {
            families: &[fontdb::Family::Name(name)],
            weight: fontdb::Weight(wanted_weight),
            stretch: fontdb::Stretch::Normal,
            style: fontdb::Style::Normal,
        })?;
        let (fontdb::Source::File(path), index) = database.face_source(id)? else {
            return None;
        };
        Some((path, index))
    }
}

fn font_cache() -> &'static Mutex<Option<Arc<FontSet>>> {
    static FONTS: Mutex<Option<Arc<FontSet>>> = Mutex::new(None);
    &FONTS
}

/// Drop the process-wide cached `FontSet` so any imported-font mapping is
/// released and a later re-import at the same path loads fresh.
pub fn clear_font_cache() {
    let mut cached = font_cache()
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    *cached = None;
}

pub(crate) fn drop_font_cache_if_stale(family: Option<&str>, file: Option<&str>, index: u32) {
    let key = FontCacheKey::new(family, file, index);
    let mut cached = font_cache()
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    if cached.as_ref().is_some_and(|fonts| fonts.key != key) {
        *cached = None;
    }
}

fn query_family_face(
    name: &str,
    wanted_weight: u16,
    allow_synthetic_bold: bool,
) -> Option<OutlineFont> {
    let (path, index) = lookup_system_font_file(name, wanted_weight)?;
    let data = if is_system_font(&path) {
        map_system_font(&path)?
    } else {
        read_font(&path)?
    };
    OutlineFont::with_weight(data, index, wanted_weight, allow_synthetic_bold)
}

fn load_family_fonts(family: &str, wanted_weight: u16) -> Vec<Arc<OutlineFont>> {
    let mut fonts = Vec::new();
    for name in family
        .split(',')
        .map(str::trim)
        .filter(|name| !name.is_empty())
    {
        if let Some(font) = query_family_face(name, wanted_weight, true) {
            fonts.push(Arc::new(font));
        }
    }
    fonts
}

/// Share the active theme's faces and the default CJK/emoji fallbacks process-wide.
/// Failed imported-font loads are never cached as successes in the static cache.
pub fn load_font(
    family: Option<&str>,
    file: Option<&str>,
    index: u32,
) -> Option<Arc<FontSet>> {
    load_font_with_weight(family, file, index, FontWeight::Regular)
}

pub(crate) fn load_font_with_weight(
    family: Option<&str>,
    file: Option<&str>,
    index: u32,
    weight: FontWeight,
) -> Option<Arc<FontSet>> {
    let wanted = css_weight(weight);
    let key = FontCacheKey::new(family, file, index);
    let mut cached = font_cache()
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    if let Some(fonts) = cached
        .as_ref()
        .filter(|fonts| fonts.key == key && fonts.primary_weight == wanted)
    {
        return Some(Arc::clone(fonts));
    }
    // Release the previous mapping before opening the next one.
    *cached = None;
    let (mut fonts, imported_data, imported_loaded) = if let Some(path) = key.file.as_deref() {
        if let Some((data, font)) = load_imported_font(Path::new(path), &key.family, key.index, wanted)
        {
            (vec![Arc::new(font)], Some(data), true)
        } else {
            tracing::warn!(
                "failed to load imported font {path} (index {}); falling back",
                key.index
            );
            (load_family_fonts(&key.family, wanted), None, false)
        }
    } else {
        (load_family_fonts(&key.family, wanted), None, true)
    };
    fonts.extend(default_faces_for_weight(wanted));
    if fonts.is_empty() {
        return None;
    }
    let fonts = Arc::new(FontSet {
        key,
        imported_loaded,
        imported_data,
        primary_weight: wanted,
        fonts,
        secondary: Mutex::new(HashMap::new()),
        allow_lazy_load: true,
    });
    if imported_loaded {
        *cached = Some(Arc::clone(&fonts));
    }
    Some(fonts)
}

fn symbol_fallback_faces() -> &'static [Arc<OutlineFont>] {
    static SYMBOLS: OnceLock<Vec<Arc<OutlineFont>>> = OnceLock::new();
    SYMBOLS.get_or_init(|| {
        const SYMBOL_PATHS: &[&str] = &[
            r"C:\Windows\Fonts\seguiemj.ttf", // Segoe UI Emoji
            r"C:\Windows\Fonts\seguisym.ttf", // Segoe UI Symbol
        ];
        let fallback_samples = ['🚫', '😀', '⚠', '♥', '✓', '☯'];
        SYMBOL_PATHS
            .iter()
            .filter_map(|path| load_font_with_samples(path, &fallback_samples, 400, false))
            .map(Arc::new)
            .collect()
    })
}

fn default_faces_for_weight(wanted_weight: u16) -> Vec<Arc<OutlineFont>> {
    static BY_WEIGHT: OnceLock<Mutex<HashMap<u16, Vec<Arc<OutlineFont>>>>> = OnceLock::new();
    let cache = BY_WEIGHT.get_or_init(|| Mutex::new(HashMap::new()));
    if let Some(faces) = cache
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .get(&wanted_weight)
        .cloned()
    {
        return faces;
    }
    let loaded = load_default_faces(wanted_weight);
    if !loaded.is_empty() {
        cache
            .lock()
            .unwrap_or_else(|error| error.into_inner())
            .insert(wanted_weight, loaded.clone());
    }
    loaded
}

fn load_default_faces(wanted_weight: u16) -> Vec<Arc<OutlineFont>> {
    const DEFAULT_CJK_FAMILIES: &[&str] = &[
        "Microsoft YaHei",
        "Microsoft YaHei UI",
        "SimSun",
        "SimHei",
        "STZhongsong",
        "Noto Sans CJK SC",
    ];
    let cjk_samples = ['中', '候'];
    let mut fonts = Vec::new();
    for family in DEFAULT_CJK_FAMILIES {
        if let Some(font) = query_family_face(family, wanted_weight, true)
            .filter(|font| has_visible_sample(font, &cjk_samples))
        {
            fonts.push(Arc::new(font));
            break;
        }
    }
    if fonts.is_empty() {
        let text_paths: &[&str] = if wanted_weight <= 350 {
            &[
                r"C:\Windows\Fonts\msyhl.ttc",
                r"C:\Windows\Fonts\msyh.ttc",
                r"C:\Windows\Fonts\msyhbd.ttc",
                r"C:\Windows\Fonts\simsun.ttc",
                r"C:\Windows\Fonts\simhei.ttf",
                r"C:\Windows\Fonts\STZHONGS.TTF",
                r"C:\Windows\Fonts\NotoSansCJK-Regular.ttc",
            ]
        } else if wanted_weight >= 600 {
            &[
                r"C:\Windows\Fonts\msyhbd.ttc",
                r"C:\Windows\Fonts\msyh.ttc",
                r"C:\Windows\Fonts\simsun.ttc",
                r"C:\Windows\Fonts\simhei.ttf",
                r"C:\Windows\Fonts\STZHONGS.TTF",
                r"C:\Windows\Fonts\NotoSansCJK-Regular.ttc",
            ]
        } else {
            &[
                r"C:\Windows\Fonts\msyh.ttc",
                r"C:\Windows\Fonts\msyhbd.ttc",
                r"C:\Windows\Fonts\simsun.ttc",
                r"C:\Windows\Fonts\simhei.ttf",
                r"C:\Windows\Fonts\STZHONGS.TTF",
                r"C:\Windows\Fonts\NotoSansCJK-Regular.ttc",
            ]
        };
        for path in text_paths {
            if let Some(font) = load_font_with_samples(path, &cjk_samples, wanted_weight, true) {
                fonts.push(Arc::new(font));
                break;
            }
        }
    }
    if fonts.is_empty() {
        tracing::warn!("no CJK font found; candidate text may be blank");
        return fonts;
    }

    fonts.extend(symbol_fallback_faces().iter().cloned());

    let latin_samples = ['A', '‹', '›', '→', '✓'];
    if let Some(font) = query_family_face("Segoe UI", wanted_weight, true)
        .filter(|font| has_visible_sample(font, &latin_samples))
    {
        fonts.push(Arc::new(font));
    } else {
        let segoe_paths: &[&str] = if wanted_weight <= 350 {
            &[
                r"C:\Windows\Fonts\segoeuil.ttf",
                r"C:\Windows\Fonts\segoeui.ttf",
            ]
        } else if wanted_weight >= 650 {
            &[
                r"C:\Windows\Fonts\segoeuib.ttf",
                r"C:\Windows\Fonts\seguisb.ttf",
                r"C:\Windows\Fonts\segoeui.ttf",
            ]
        } else if wanted_weight >= 550 {
            &[
                r"C:\Windows\Fonts\seguisb.ttf",
                r"C:\Windows\Fonts\segoeuib.ttf",
                r"C:\Windows\Fonts\segoeui.ttf",
            ]
        } else {
            &[r"C:\Windows\Fonts\segoeui.ttf"]
        };
        for path in segoe_paths {
            if let Some(font) = load_font_with_samples(path, &latin_samples, wanted_weight, true) {
                fonts.push(Arc::new(font));
                break;
            }
        }
    }
    if fonts.len() == 1 {
        tracing::warn!("no Windows emoji or symbol fallback font found");
    }

    fonts
}

// ── Renderer ──────────────────────────────────────────────────────────────────

type RasterizedGlyph = (Metrics, Arc<[u8]>);

const MAX_MONO_GLYPHS: usize = 512;
const MAX_COLOR_GLYPHS: usize = 128;
const MAX_TEXT_WIDTH_ENTRIES: usize = 256;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) struct RenderStats {
    pub(crate) full_repaints: u64,
    pub(crate) incremental_repaints: u64,
    pub(crate) painted_pixels: u64,
}

struct NativeFrameCache {
    width: u32,
    height: u32,
    theme_key: u64,
    background_rev: u64,
    preedit_key: (Option<String>, Option<usize>),
    nav_key: (bool, bool, Option<PanelClick>),
    backdrop: Pixmap,
    pixmap: Pixmap,
    slots: Vec<(PanelRect, u64)>,
}

struct CompositeCache {
    width: u32,
    height: u32,
    inset: u32,
    shadow_key: Option<ShadowCacheKey>,
    bgra: Vec<u8>,
}

fn debug_hash(value: &impl Debug) -> u64 {
    struct HashWriter(DefaultHasher);
    impl fmt::Write for HashWriter {
        fn write_str(&mut self, s: &str) -> fmt::Result {
            self.0.write(s.as_bytes());
            Ok(())
        }
    }
    let mut w = HashWriter(DefaultHasher::new());
    let _ = write!(&mut w, "{value:?}");
    w.0.finish()
}

fn text_width_hash(text: &str, size_bits: u32, weight: u16) -> u64 {
    let mut hasher = DefaultHasher::new();
    text.hash(&mut hasher);
    size_bits.hash(&mut hasher);
    weight.hash(&mut hasher);
    hasher.finish()
}

fn rect_to_pixel_bounds(rect: PanelRect, pad: f32, max_w: u32, max_h: u32) -> (u32, u32, u32, u32) {
    let x0 = (rect.x - pad).floor().max(0.0) as u32;
    let y0 = (rect.y - pad).floor().max(0.0) as u32;
    let x1 = ((rect.x + rect.width + pad).ceil().max(0.0) as u32).min(max_w);
    let y1 = ((rect.y + rect.height + pad).ceil().max(0.0) as u32).min(max_h);
    (x0.min(max_w), y0.min(max_h), x1, y1)
}

fn rects_intersect(a: (u32, u32, u32, u32), b: (u32, u32, u32, u32)) -> bool {
    a.0 < b.2 && b.0 < a.2 && a.1 < b.3 && b.1 < a.3
}

fn copy_pixmap_region(dst: &mut Pixmap, src: &Pixmap, bounds: (u32, u32, u32, u32)) {
    let (x0, y0, x1, y1) = bounds;
    if x0 >= x1 || y0 >= y1 || dst.width() != src.width() || dst.height() != src.height() {
        return;
    }
    let stride = dst.width() as usize * 4;
    let row_start = x0 as usize * 4;
    let row_len = (x1 - x0) as usize * 4;
    let src_data = src.data();
    let dst_data = dst.data_mut();
    for y in y0 as usize..y1 as usize {
        let off = y * stride + row_start;
        dst_data[off..off + row_len].copy_from_slice(&src_data[off..off + row_len]);
    }
}

fn composite_rgba_over_shadow_to_bgra(
    dst_bgra: &mut [u8],
    dst_w: u32,
    shadow_rgba: Option<&[u8]>,
    src_rgba: &[u8],
    src_w: u32,
    dst_ox: u32,
    dst_oy: u32,
    src_bounds: (u32, u32, u32, u32),
) {
    let (x0, y0, x1, y1) = src_bounds;
    if x0 >= x1 || y0 >= y1 {
        return;
    }
    let src_stride = src_w as usize * 4;
    let dst_stride = dst_w as usize * 4;
    for y in y0..y1 {
        let s_row = y as usize * src_stride;
        let d_row = (dst_oy + y) as usize * dst_stride;
        for x in x0..x1 {
            let si = s_row + x as usize * 4;
            let di = d_row + (dst_ox + x) as usize * 4;
            let sr = src_rgba[si];
            let sg = src_rgba[si + 1];
            let sb = src_rgba[si + 2];
            let sa = src_rgba[si + 3];
            let (r, g, b, a) = match shadow_rgba {
                Some(sh) if sh[di + 3] != 0 && sa != 255 => {
                    let inv = 255u32 - sa as u32;
                    let blend = |s: u8, d: u8| -> u8 {
                        (s as u32 + ((d as u32 * inv + 127) / 255)).min(255) as u8
                    };
                    (
                        blend(sr, sh[di]),
                        blend(sg, sh[di + 1]),
                        blend(sb, sh[di + 2]),
                        blend(sa, sh[di + 3]),
                    )
                }
                _ => (sr, sg, sb, sa),
            };
            dst_bgra[di] = b;
            dst_bgra[di + 1] = g;
            dst_bgra[di + 2] = r;
            dst_bgra[di + 3] = a;
        }
    }
}

enum ColorEmojiBackend {
    Uninitialized,
    Ready(ColorEmojiRasterizer),
    Unavailable,
}

type ShadowCacheKey = (u32, u32, f32, f32, PanelShadow);

struct CandidateMeasurements {
    width: f32,
    label_width: f32,
    wrong_width: f32,
    text_width: f32,
    text_extra_height: f32,
    content_height: f32,
}

struct CorrectionSpan {
    text: String,
    size: f32,
    weight: FontWeight,
    opacity: f32,
    baseline_shift: f32,
    is_wrong: bool,
    arrow_whole_word: Option<bool>,
}

struct CardOptionMeasure {
    width: f32,
    height: f32,
    label_width: f32,
    text_width: f32,
    correction_lines: Option<Vec<Vec<CorrectionSpan>>>,
}

pub struct PanelRenderer {
    fonts: Arc<FontSet>,
    background: RefCell<PanelBackground>,
    glyph_cache: RefCell<HashMap<(char, u32, u16), Option<RasterizedGlyph>>>,
    text_width_cache: RefCell<HashMap<u64, (String, u32, u16, f32)>>,
    ink_metrics_cache: RefCell<HashMap<(u32, u16), keytao_theme::text_metrics::InkMetrics>>,
    color_glyph_cache: RefCell<HashMap<u32, HashMap<String, Option<ColorEmojiGlyph>>>>,
    color_emoji: RefCell<ColorEmojiBackend>,
    shadow_cache: RefCell<Option<(ShadowCacheKey, Pixmap, u32)>>,
    card_shadow_cache: RefCell<Option<(ShadowCacheKey, Pixmap, u32)>>,
    native_frame_cache: RefCell<Option<NativeFrameCache>>,
    composite_cache: RefCell<Option<CompositeCache>>,
    voice_background: RefCell<crate::voice_bar_paint::VoiceBarBackground>,
    render_stats: Cell<RenderStats>,
}

pub struct RenderedPanel {
    pub pixels: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub shadow_inset: u32,
    pub native_x: i32,
    /// When set, only `(x, y, width, height)` inside `pixels` changed relative
    /// to the previous frame of the same `(width, height)`.
    pub dirty_rect: Option<(u32, u32, u32, u32)>,
    pub hit_areas: PanelHitAreas,
    pub interactive_rects: Vec<(f32, f32, f32, f32)>,
    pub shows_card: bool,
    pub shows_native: bool,
    pub loading_only: bool,
}

impl RenderedPanel {
    fn empty() -> Self {
        Self {
            pixels: Vec::new(),
            width: 0,
            height: 0,
            shadow_inset: 0,
            native_x: 0,
            dirty_rect: None,
            hit_areas: PanelHitAreas::default(),
            interactive_rects: Vec::new(),
            shows_card: false,
            shows_native: false,
            loading_only: false,
        }
    }
}

impl PanelRenderer {
    pub fn new(fonts: Arc<FontSet>) -> Self {
        Self {
            fonts,
            background: RefCell::default(),
            glyph_cache: RefCell::new(HashMap::new()),
            text_width_cache: RefCell::new(HashMap::new()),
            ink_metrics_cache: RefCell::new(HashMap::new()),
            color_glyph_cache: RefCell::new(HashMap::new()),
            color_emoji: RefCell::new(ColorEmojiBackend::Uninitialized),
            shadow_cache: RefCell::new(None),
            card_shadow_cache: RefCell::new(None),
            native_frame_cache: RefCell::new(None),
            composite_cache: RefCell::new(None),
            voice_background: RefCell::default(),
            render_stats: Cell::new(RenderStats::default()),
        }
    }

    /// Release all heap-backed caches (glyph bitmaps, decoded background image,
    /// shadow/frame pixmaps, and D2D/DWrite color-emoji factories) while keeping
    /// the read-only mmap-backed `FontSet` intact for fast next-panel wakeup.
    pub(crate) fn trim_idle_caches(&self) {
        let mut glyphs = self.glyph_cache.borrow_mut();
        glyphs.clear();
        glyphs.shrink_to_fit();
        drop(glyphs);

        let mut widths = self.text_width_cache.borrow_mut();
        widths.clear();
        widths.shrink_to_fit();
        drop(widths);

        let mut color = self.color_glyph_cache.borrow_mut();
        color.clear();
        color.shrink_to_fit();
        drop(color);

        *self.color_emoji.borrow_mut() = ColorEmojiBackend::Uninitialized;
        *self.shadow_cache.borrow_mut() = None;
        *self.card_shadow_cache.borrow_mut() = None;
        *self.native_frame_cache.borrow_mut() = None;
        *self.composite_cache.borrow_mut() = None;
        self.background.borrow_mut().clear();
        self.voice_background.borrow_mut().clear();
    }

    #[cfg(test)]
    pub(crate) fn render_stats(&self) -> RenderStats {
        self.render_stats.get()
    }

    #[cfg(test)]
    pub(crate) fn reset_render_stats(&self) {
        self.render_stats.set(RenderStats::default());
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn render_voice_bar(
        &self,
        theme: &ResolvedImeTheme,
        scale: f32,
        phase: keytao_theme::voice_bar::VoiceBarPhase,
        text: &str,
        level: f32,
        time: std::time::Duration,
        reduce_motion: bool,
    ) -> Option<crate::voice_bar_paint::RenderedVoiceBar> {
        let mut bg = self.voice_background.borrow_mut();
        crate::voice_bar_paint::render_voice_bar(
            self,
            &mut bg,
            theme,
            scale,
            phase,
            text,
            level,
            time,
            reduce_motion,
        )
    }
}

impl crate::voice_bar_paint::VoiceTextPainter for PanelRenderer {
    fn text_width(&self, text: &str, size: f32, weight: FontWeight) -> f32 {
        PanelRenderer::text_width(self, text, size, weight)
    }

    fn text_bounds(&self, text: &str, size: f32, weight: FontWeight) -> (f32, f32, f32, f32) {
        PanelRenderer::text_bounds(self, text, size, weight)
    }

    fn draw_text(
        &self,
        pm: &mut Pixmap,
        text: &str,
        x: f32,
        baseline: f32,
        color_bgra: [u8; 4],
        size: f32,
        weight: FontWeight,
    ) {
        PanelRenderer::draw_text(self, pm, text, x, baseline, color_bgra, size, weight);
    }
}

impl PanelRenderer {

    pub(crate) fn matches_font(&self, family: Option<&str>, file: Option<&str>, index: u32) -> bool {
        self.fonts.key == FontCacheKey::new(family, file, index)
    }

    pub(crate) fn imported_loaded(&self) -> bool {
        self.fonts.imported_loaded()
    }

    #[cfg(test)]
    pub(crate) fn fonts(&self) -> &Arc<FontSet> {
        &self.fonts
    }

    /// Render panel to a premultiplied BGRA byte buffer plus the hit areas the
    /// window needs for mouse selection.
    #[cfg(test)]
    pub fn render(
        &self,
        model: &CandidatePanelModel,
        scale: f32,
        theme: ResolvedImeTheme,
        available_width: f32,
        preedit_caret: Option<usize>,
    ) -> RenderedPanel {
        self.render_with_pointer(
            model,
            scale,
            &theme,
            available_width,
            MAX_PIXMAP_HEIGHT as f32,
            preedit_caret,
            None,
            None,
            AiFocus::default(),
            None,
        )
    }

    #[cfg(test)]
    #[allow(clippy::too_many_arguments)]
    pub fn render_with_pointer(
        &self,
        model: &CandidatePanelModel,
        scale: f32,
        theme: &ResolvedImeTheme,
        available_width: f32,
        available_height: f32,
        preedit_caret: Option<usize>,
        hovered: Option<PanelClick>,
        pressed: Option<PanelClick>,
        ai_focus: AiFocus,
        card_entrance: Option<(f32, f32)>,
    ) -> RenderedPanel {
        self.render_with_pointer_and_motion(
            model,
            scale,
            theme,
            available_width,
            available_height,
            preedit_caret,
            hovered,
            pressed,
            ai_focus,
            card_entrance,
            true,
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn render_with_pointer_and_motion(
        &self,
        model: &CandidatePanelModel,
        scale: f32,
        theme: &ResolvedImeTheme,
        available_width: f32,
        available_height: f32,
        preedit_caret: Option<usize>,
        hovered: Option<PanelClick>,
        pressed: Option<PanelClick>,
        ai_focus: AiFocus,
        card_entrance: Option<(f32, f32)>,
        animations_enabled: bool,
    ) -> RenderedPanel {
        let mut theme = scaled_candidate_panel(theme);
        let scale = scale_candidate_ui_metrics(&mut theme, scale);
        let parts = ai_card::split_panel(model, ai_focus);
        let shadow = resolved_panel_shadow(theme.panel.shadow, &theme.panel.shadow_layers);
        let shadow_inset = shadow.map_or(0u32, |s| (s.margin * scale).ceil() as u32);
        let screen_max_width = (available_width - shadow_inset as f32 * 2.0)
            .floor()
            .max(1.0);
        let width_limit = theme
            .ui
            .candidate_panel_max_width
            .unwrap_or(keytao_theme::DEFAULT_CANDIDATE_PANEL_MAX_WIDTH);
        let max_width = screen_max_width.min((width_limit * scale).floor().max(1.0));
        let screen_max_height = (available_height - shadow_inset as f32 * 2.0)
            .floor()
            .max(1.0);

        // Preserve empty-panel rendering for tests that pass an empty non-prediction model.
        let render_native = parts.shows_native || (!parts.shows_card && !ai_focus.prediction);
        let card_rendered = if parts.shows_card {
            self.render_card_panel(
                &parts,
                max_width,
                scale,
                &theme,
                hovered,
                pressed,
                animations_enabled,
            )
        } else {
            None
        };
        let card_dims = card_rendered
            .as_ref()
            .map(|(pm, _)| (pm.width() as f32, pm.height() as f32));
        let card_gap = if card_dims.is_some() && render_native {
            4.0 * scale
        } else {
            0.0
        };
        let native_max_height = theme
            .panel
            .max_height
            .min((screen_max_height - card_dims.map_or(0.0, |(_, h)| h) - card_gap).max(1.0));
        let native_rendered = if render_native {
            self.render_native_panel(
                model,
                &parts.native,
                parts.native_opacity,
                max_width,
                native_max_height,
                scale,
                &theme,
                preedit_caret,
                hovered,
                pressed,
            )
        } else {
            None
        };
        let native_dims = native_rendered
            .as_ref()
            .map(|(pm, _, _)| (pm.width() as f32, pm.height() as f32));

        if native_dims.is_none() && card_dims.is_none() {
            return RenderedPanel::empty();
        }

        let placement = ai_card::stack(native_dims, card_dims, scale, false);
        let native_x = placement.native_x.round() as i32;
        let native_y = placement.native_y.round() as i32;
        let card_x = placement.card_x.round() as i32;
        let card_y = placement.card_y.round() as i32;

        let max_index = parts
            .native
            .iter()
            .chain(parts.card.iter())
            .map(|candidate| candidate.index)
            .max();
        let mut hit_areas = PanelHitAreas {
            candidates: vec![
                PanelRect {
                    x: 0.0,
                    y: 0.0,
                    width: 0.0,
                    height: 0.0,
                };
                max_index.map_or(0, |index| index + 1)
            ],
            previous_page: None,
            next_page: None,
        };
        let snap_rect = |rect: PanelRect, ox: f32, oy: f32| PanelRect {
            x: (rect.x + ox).floor() as i32 as f32,
            y: (rect.y + oy).floor() as i32 as f32,
            width: rect.width.ceil() as i32 as f32,
            height: rect.height.ceil() as i32 as f32,
        };

        // Only clickable controls (native candidates/paging buttons and card options)
        // belong in interactive_rects; card header (sparkle/Tab/divider), loading-only
        // pill, inter-box gap, shadow halo, and empty space let clicks pass through.
        let mut interactive_rects = Vec::new();
        let inset_f = shadow_inset as f32;
        if let Some((ref _native_pm, ref native_hit, _)) = native_rendered {
            let ox = inset_f + native_x as f32;
            let oy = inset_f + native_y as f32;
            for (candidate, &rect) in parts.native.iter().zip(native_hit.candidates.iter()) {
                if rect.width > 0.0 && rect.height > 0.0 {
                    let snapped = snap_rect(rect, ox, oy);
                    hit_areas.candidates[candidate.index] = snapped;
                    interactive_rects.push((snapped.x, snapped.y, snapped.width, snapped.height));
                }
            }
            hit_areas.previous_page = native_hit
                .previous_page
                .map(|rect| snap_rect(rect, ox, oy));
            hit_areas.next_page = native_hit.next_page.map(|rect| snap_rect(rect, ox, oy));
            for rect in hit_areas
                .previous_page
                .iter()
                .chain(hit_areas.next_page.iter())
            {
                if rect.width > 0.0 && rect.height > 0.0 {
                    interactive_rects.push((rect.x, rect.y, rect.width, rect.height));
                }
            }
        }
        if let Some((ref _card_pm, ref card_layout)) = card_rendered {
            let ox = inset_f + card_x as f32;
            let oy = inset_f + card_y as f32;
            for (candidate, opt) in parts.card.iter().zip(card_layout.options.iter()) {
                if opt.width > 0.0 && opt.height > 0.0 {
                    let snapped = snap_rect(
                        PanelRect {
                            x: opt.x,
                            y: opt.y,
                            width: opt.width,
                            height: opt.height,
                        },
                        ox,
                        oy,
                    );
                    hit_areas.candidates[candidate.index] = snapped;
                    interactive_rects.push((snapped.x, snapped.y, snapped.width, snapped.height));
                }
            }
        }

        // Fast incremental composite path for native-only panels when only a
        // subset of interior candidate slots changed.
        if card_rendered.is_none() {
            if let Some((ref native_pm, _, Some(native_dirty))) = native_rendered {
                let shadow_key = shadow.map(|s| {
                    (
                        native_pm.width(),
                        native_pm.height(),
                        theme.panel.corner_radius,
                        scale,
                        s,
                    )
                });
                let mut comp = self.composite_cache.borrow_mut();
                if let Some(cached) = comp.as_mut().filter(|c| {
                    c.shadow_key == shadow_key
                        && c.width == native_pm.width() + c.inset * 2
                        && c.height == native_pm.height() + c.inset * 2
                }) {
                    let shadow_ref = self.shadow_cache.borrow();
                    let shadow_data = shadow_key.and_then(|sk| {
                        shadow_ref
                            .as_ref()
                            .filter(|(k, ..)| *k == sk)
                            .map(|(_, pm, _)| pm.data())
                    });
                    if shadow_key.is_none() || shadow_data.is_some() {
                        composite_rgba_over_shadow_to_bgra(
                            &mut cached.bgra,
                            cached.width,
                            shadow_data,
                            native_pm.data(),
                            native_pm.width(),
                            cached.inset,
                            cached.inset,
                            native_dirty,
                        );
                        let dirty_rect = Some((
                            cached.inset + native_dirty.0,
                            cached.inset + native_dirty.1,
                            native_dirty.2 - native_dirty.0,
                            native_dirty.3 - native_dirty.1,
                        ));
                        return RenderedPanel {
                            pixels: cached.bgra.clone(),
                            width: cached.width,
                            height: cached.height,
                            shadow_inset: cached.inset,
                            native_x,
                            dirty_rect,
                            hit_areas,
                            interactive_rects,
                            shows_card: parts.shows_card,
                            shows_native: parts.shows_native,
                            loading_only: parts.loading_only,
                        };
                    }
                }
            }
        }

        let native_shadow_key = if card_rendered.is_none() {
            native_rendered.as_ref().and_then(|(pm, _, _)| {
                shadow.map(|s| (pm.width(), pm.height(), theme.panel.corner_radius, scale, s))
            })
        } else {
            None
        };
        let is_native_only = card_rendered.is_none() && native_rendered.is_some();

        let Some((pm, actual_inset)) = self.compose_stack(
            placement,
            native_rendered.map(|(pm, _, _)| (pm, theme.panel.corner_radius, native_x, native_y)),
            card_rendered.map(|(pm, layout)| (pm, layout.radius, card_x, card_y)),
            shadow,
            scale,
            card_entrance,
        ) else {
            return RenderedPanel::empty();
        };
        let (width, height) = (pm.width(), pm.height());
        let mut out: Vec<u8> = pm.data().to_vec();
        for px in out.chunks_exact_mut(4) {
            px.swap(0, 2); // R <-> B
        }
        if is_native_only {
            *self.composite_cache.borrow_mut() = Some(CompositeCache {
                width,
                height,
                inset: actual_inset,
                shadow_key: native_shadow_key,
                bgra: out.clone(),
            });
        } else {
            *self.composite_cache.borrow_mut() = None;
        }

        RenderedPanel {
            pixels: out,
            width,
            height,
            shadow_inset: actual_inset,
            native_x: if native_dims.is_some() { native_x } else { card_x },
            dirty_rect: None,
            hit_areas,
            interactive_rects,
            shows_card: parts.shows_card,
            shows_native: parts.shows_native,
            loading_only: parts.loading_only,
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn render_native_panel(
        &self,
        model: &CandidatePanelModel,
        candidates: &[CandidateOptionModel],
        native_opacity: f32,
        max_width: f32,
        max_height: f32,
        scale: f32,
        theme: &ResolvedImeTheme,
        preedit_caret: Option<usize>,
        hovered: Option<PanelClick>,
        pressed: Option<PanelClick>,
    ) -> Option<(Pixmap, PanelHitAreas, Option<(u32, u32, u32, u32)>)> {
        let font_size = theme.font.size;
        let label_size = theme.font.label_size;
        let comment_size = theme.font.comment_size;
        let preedit_size = theme.font.preedit_size;
        let font_weight = theme.font.weight;
        let panel_pad_left = theme.panel.padding_left;
        let panel_pad_right = theme.panel.padding_right;
        let panel_pad_top = theme.panel.padding_top;
        let panel_pad_bottom = theme.panel.padding_bottom;
        let panel_gap = theme.panel.gap;
        let option_pad_x = theme.candidate.padding_x;
        let option_pad_y = theme.candidate.padding_y;
        let inline_gap = theme.candidate.inline_gap;
        let comment_below = theme.candidate.comment_position == CommentPosition::Below;
        let align_stacked_row = comment_below
            && model.orientation == PanelOrientation::Horizontal
            && candidates.iter().any(|candidate| candidate.comment.is_some());
        let preedit_ink = self.ink_metrics(preedit_size, font_weight);
        let mut cand_ink = self
            .ink_metrics(font_size, font_weight)
            .merge_envelope(self.ink_metrics(label_size, font_weight));
        if !comment_below {
            cand_ink = cand_ink.merge_envelope(self.ink_metrics(comment_size, font_weight));
        }
        let comment_ink = self.ink_metrics(comment_size, font_weight);
        let single_line_height = cand_ink.line_height();
        let measurements: Vec<_> = candidates
            .iter()
            .map(|candidate| {
                let label_width = self.text_width(&candidate.label, label_size, font_weight);
                let wrong_width = candidate
                    .replace
                    .as_deref()
                    .filter(|s| !s.is_empty())
                    .map_or(0.0, |wrong| {
                        self.text_width(wrong, font_size, font_weight) + inline_gap * 0.6
                    });
                let (text_width, text_extra_height) =
                    self.text_block_dimensions(&candidate.text, font_size, font_weight);
                let combined_text_width = wrong_width + text_width;
                let (word_width, extra_height) = match candidate.comment.as_deref() {
                    Some(comment) => {
                        let (comment_width, comment_extra_height) =
                            self.text_block_dimensions(comment, comment_size, font_weight);
                        if comment_below {
                            (
                                combined_text_width.max(comment_width),
                                text_extra_height
                                    + inline_gap * 0.5
                                    + comment_ink.line_height()
                                    + comment_extra_height,
                            )
                        } else {
                            (
                                combined_text_width + inline_gap + comment_width,
                                text_extra_height.max(comment_extra_height),
                            )
                        }
                    }
                    None => (combined_text_width, text_extra_height),
                };
                CandidateMeasurements {
                    width: option_pad_x * 2.0 + label_width + inline_gap + word_width,
                    label_width,
                    wrong_width,
                    text_width,
                    text_extra_height,
                    content_height: single_line_height + extra_height,
                }
            })
            .collect();
        let row_content_height = measurements
            .iter()
            .map(|measure| measure.content_height)
            .fold(single_line_height, f32::max);
        let padded_height = |content_height| {
            theme
                .candidate
                .min_height
                .max(content_height + option_pad_y * 2.0)
        };
        let option_height = padded_height(row_content_height);
        let option_heights = (model.orientation == PanelOrientation::Vertical).then(|| {
            measurements
                .iter()
                .map(|measure| padded_height(measure.content_height))
                .collect::<Vec<_>>()
        });
        let nav_font_size = font_size * 1.3;
        let nav_count = usize::from(model.navigation.can_go_previous)
            + usize::from(model.navigation.can_go_next);
        let nav_button = if nav_count > 0 {
            theme.navigation.button_size.max(nav_font_size)
        } else {
            theme.navigation.button_size
        };
        let nav_width = if nav_count == 0 {
            0.0
        } else {
            nav_count as f32 * nav_button + nav_count.saturating_sub(1) as f32 * panel_gap
        };
        let has_preedit = model.preedit.is_some();
        let nav_in_header =
            model.orientation == PanelOrientation::Vertical && has_preedit && nav_count > 0;
        let preedit_padding = theme.panel.preedit_padding_x.unwrap_or(0.0);
        let inner_width = (max_width - panel_pad_left - panel_pad_right).max(0.0);
        let navigation_space = |candidate_count| {
            if nav_count == 0 {
                0.0
            } else {
                nav_width + panel_gap * if candidate_count == 0 { 1.0 } else { 2.0 }
            }
        };
        let preedit_width = model
            .preedit
            .as_ref()
            .map(|preedit| {
                self.text_width(preedit, preedit_size, font_weight) + 2.0 * preedit_padding
            })
            .unwrap_or(0.0);
        let natural_widths: Vec<_> = measurements.iter().map(|measure| measure.width).collect();
        let selected = candidates
            .iter()
            .position(|option| option.selected)
            .unwrap_or(0);
        let header_row_height = if has_preedit {
            let line = preedit_ink
                .line_height()
                .max(preedit_size)
                .max(theme.panel.preedit_min_height.unwrap_or(0.0));
            if nav_in_header {
                line.max(nav_button)
            } else {
                line
            }
        } else {
            0.0
        };
        let has_body = !candidates.is_empty() || (!nav_in_header && nav_count > 0);
        let preedit_height = if has_preedit {
            header_row_height + if has_body { theme.panel.preedit_gap } else { 0.0 }
        } else {
            0.0
        };
        let option_widths = if model.orientation == PanelOrientation::Horizontal {
            let count = natural_widths.len();
            let budget = inner_width
                - navigation_space(count)
                - count.saturating_sub(1) as f32 * panel_gap;
            if natural_widths.iter().sum::<f32>() <= budget {
                natural_widths
            } else {
                let ellipsis_width = self.char_advance('…', font_size, font_weight);
                let minimum_widths: Vec<f32> = candidates
                    .iter()
                    .zip(&measurements)
                    .enumerate()
                    .map(|(index, (candidate, measure))| {
                        let leading_width = if index.abs_diff(selected) <= 1 {
                            candidate
                                .text
                                .chars()
                                .next()
                                .map_or(0.0, |ch| self.char_advance(ch, font_size, font_weight))
                        } else {
                            0.0
                        };
                        option_pad_x * 2.0
                            + measure.label_width
                            + inline_gap
                            + leading_width
                            + ellipsis_width
                    })
                    .collect();
                fit_candidate_widths(&natural_widths, &minimum_widths, selected, budget)
            }
        } else {
            let mut widths: Vec<_> = natural_widths
                .into_iter()
                .map(|width| width.min(inner_width))
                .collect();
            if theme.candidate.vertical_full_width {
                let max_option_width = widths.iter().copied().fold(0.0, f32::max);
                widths.fill(max_option_width);
            }
            widths
        };
        let header_width = if has_preedit {
            if nav_in_header {
                preedit_width + panel_gap + nav_width
            } else {
                preedit_width
            }
        } else {
            0.0
        };
        let (content_width, content_height) = if model.orientation == PanelOrientation::Vertical {
            let max_option_width = option_widths.iter().copied().fold(0.0, f32::max);
            let candidate_height = option_heights
                .as_ref()
                .map_or(candidates.len() as f32 * option_height, |heights| {
                    heights.iter().sum()
                })
                + candidates.len().saturating_sub(1) as f32 * panel_gap;
            (
                max_option_width.max(if nav_in_header { 0.0 } else { nav_width }),
                preedit_height
                    + candidate_height
                    + if !nav_in_header && nav_count > 0 {
                        panel_gap + nav_button
                    } else {
                        0.0
                    },
            )
        } else {
            let count = option_widths.iter().filter(|width| **width > 0.0).count();
            let candidate_width =
                option_widths.iter().sum::<f32>() + count.saturating_sub(1) as f32 * panel_gap;
            let body_h = if has_body || !has_preedit {
                option_height.max(if nav_count > 0 { nav_button } else { 0.0 })
            } else {
                0.0
            };
            (
                candidate_width + navigation_space(count),
                preedit_height + body_h,
            )
        };
        let width_f = theme
            .panel
            .min_width
            .max(content_width.max(header_width) + panel_pad_left + panel_pad_right);
        let height_f = (content_height + panel_pad_top + panel_pad_bottom).min(max_height);

        let (target_w, target_h) =
            clamp_pixmap_size(width_f, height_f, max_width, MAX_PIXMAP_HEIGHT as f32);
        let y_candidates = if model.preedit.is_some() {
            panel_pad_top + preedit_height
        } else {
            panel_pad_top
        };
        let header_right_x = panel_pad_left
            + content_width
                .max(header_width)
                .max((theme.panel.min_width - panel_pad_left - panel_pad_right).max(0.0))
                .min(inner_width);
        let hit_areas = layout(&PanelGeometry {
            vertical: model.orientation == PanelOrientation::Vertical,
            pad_x: panel_pad_left,
            top: y_candidates,
            gap: panel_gap,
            option_widths: &option_widths,
            option_height,
            option_heights: option_heights.as_deref(),
            nav_button,
            can_go_previous: model.navigation.can_go_previous,
            can_go_next: model.navigation.can_go_next,
            header_nav: nav_in_header
                .then_some((header_right_x, panel_pad_top + header_row_height * 0.5)),
        });

        let theme_key = debug_hash(&(theme, scale.to_bits(), native_opacity.to_bits()));
        let bg_rev = self
            .background
            .borrow_mut()
            .image_revision(theme.panel.background_image.as_deref());
        let nav_hover = match hovered {
            Some(PanelClick::PreviousPage) | Some(PanelClick::NextPage) => hovered,
            _ => None,
        };
        let nav_key = (
            model.navigation.can_go_previous,
            model.navigation.can_go_next,
            nav_hover,
        );
        let preedit_key = (model.preedit.clone(), preedit_caret);
        let slot_sigs: Vec<(PanelRect, u64)> = candidates
            .iter()
            .zip(hit_areas.candidates.iter())
            .map(|(candidate, &rect)| {
                let sig = debug_hash(&(
                    candidate,
                    hovered == Some(PanelClick::Candidate(candidate.index)),
                    pressed == Some(PanelClick::Candidate(candidate.index)),
                    align_stacked_row,
                ));
                (rect, sig)
            })
            .collect();

        // Incremental candidate-only repaint: when dimensions, theme, preedit,
        // navigation, and slot rects all match the cached frame and only a
        // subset of non-overlapping candidate slots changed, restore just those
        // slots from the clean backdrop and repaint only the changed candidates.
        if native_opacity >= 0.999 && !theme.candidate.separator_visible {
            let mut frame_slot = self.native_frame_cache.borrow_mut();
            if let Some(cache) = frame_slot.as_mut().filter(|c| {
                c.width == target_w
                    && c.height == target_h
                    && c.theme_key == theme_key
                    && c.background_rev == bg_rev
                    && c.preedit_key == preedit_key
                    && c.nav_key == nav_key
                    && c.slots.len() == slot_sigs.len()
                    && c.slots
                        .iter()
                        .zip(slot_sigs.iter())
                        .all(|((old_r, _), (new_r, _))| *old_r == *new_r)
            }) {
                let pad = if theme.candidate.border_width > 0.0 {
                    (theme.candidate.border_width * 0.5).ceil() + 1.0
                } else {
                    (panel_gap * 0.5).floor().clamp(0.0, 1.0)
                };
                let changed_indices: Vec<usize> = cache
                    .slots
                    .iter()
                    .zip(slot_sigs.iter())
                    .enumerate()
                    .filter_map(|(i, ((_, old_s), (_, new_s)))| (*old_s != *new_s).then_some(i))
                    .collect();
                let mut bounds_ok = !changed_indices.is_empty();
                let slot_pixel_bounds: Vec<(u32, u32, u32, u32)> = slot_sigs
                    .iter()
                    .map(|(r, _)| rect_to_pixel_bounds(*r, pad, target_w, target_h))
                    .collect();
                if bounds_ok {
                    for &ci in &changed_indices {
                        let cb = slot_pixel_bounds[ci];
                        if slot_pixel_bounds
                            .iter()
                            .enumerate()
                            .any(|(j, &ob)| j != ci && !changed_indices.contains(&j) && rects_intersect(cb, ob))
                        {
                            bounds_ok = false;
                            break;
                        }
                    }
                }
                if bounds_ok {
                    let mut union: Option<(u32, u32, u32, u32)> = None;
                    let mut painted_px = 0u64;
                    for &ci in &changed_indices {
                        let b = slot_pixel_bounds[ci];
                        copy_pixmap_region(&mut cache.pixmap, &cache.backdrop, b);
                        painted_px += (b.2 - b.0) as u64 * (b.3 - b.1) as u64;
                        union = Some(match union {
                            None => b,
                            Some((ux0, uy0, ux1, uy1)) => {
                                (ux0.min(b.0), uy0.min(b.1), ux1.max(b.2), uy1.max(b.3))
                            }
                        });
                    }
                    for &ci in &changed_indices {
                        let rect = hit_areas.candidates[ci];
                        if rect.width <= 0.0 {
                            continue;
                        }
                        let candidate = &candidates[ci];
                        self.draw_candidate_option(
                            &mut cache.pixmap,
                            candidate,
                            rect,
                            &measurements[ci],
                            single_line_height,
                            scale,
                            theme,
                            align_stacked_row,
                            hovered == Some(PanelClick::Candidate(candidate.index)),
                            pressed == Some(PanelClick::Candidate(candidate.index)),
                        );
                        cache.slots[ci].1 = slot_sigs[ci].1;
                    }
                    let mut stats = self.render_stats.get();
                    stats.incremental_repaints += 1;
                    stats.painted_pixels += painted_px;
                    self.render_stats.set(stats);
                    return Some((cache.pixmap.clone(), hit_areas, union));
                }
            }
        }

        let mut pm = allocate_panel_pixmap(width_f, height_f, max_width, MAX_PIXMAP_HEIGHT as f32)?;
        pm.fill(Color::from_rgba8(0, 0, 0, 0));
        self.background.borrow_mut().draw(
            &mut pm,
            theme.panel.background_image.as_deref(),
            theme.panel.corner_radius,
            theme.panel.background,
            theme.panel.border_color,
            theme.panel.border_width,
            None,
            theme.panel.material,
            Finish::panel(theme, scale),
        );
        let backdrop_snapshot =
            (native_opacity >= 0.999 && !theme.candidate.separator_visible).then(|| pm.clone());
        let bg_rev_after = self
            .background
            .borrow_mut()
            .image_revision(theme.panel.background_image.as_deref());

        let mut y = panel_pad_top;
        if let Some(preedit) = model.preedit.as_ref() {
            let preedit_baseline = preedit_ink.centered_baseline(y, header_row_height);
            self.draw_text_with_caret(
                &mut pm,
                preedit,
                panel_pad_left + preedit_padding,
                preedit_baseline,
                bgra(theme.candidate.foreground),
                preedit_size,
                font_weight,
                preedit_caret.map(|index| {
                    (
                        index,
                        bgra(ai_card::effective_preedit_caret_color(
                            theme.candidate.foreground,
                        )),
                    )
                }),
            );
            y += preedit_height;
        }
        let _ = y;
        let last_visible = option_widths.iter().rposition(|width| *width > 0.0);

        let mut dimmed_layer = if native_opacity < 0.999 {
            Pixmap::new(pm.width(), pm.height())
        } else {
            None
        };
        let candidate_target = dimmed_layer.as_mut().unwrap_or(&mut pm);
        for (pos, ((candidate, measure), rect)) in candidates
            .iter()
            .zip(measurements.iter())
            .zip(hit_areas.candidates.iter())
            .enumerate()
        {
            if rect.width <= 0.0 {
                continue;
            }
            self.draw_candidate_option(
                candidate_target,
                candidate,
                *rect,
                measure,
                single_line_height,
                scale,
                theme,
                align_stacked_row,
                hovered == Some(PanelClick::Candidate(candidate.index)),
                pressed == Some(PanelClick::Candidate(candidate.index)),
            );
            if theme.candidate.separator_visible && last_visible.is_some_and(|last| pos < last) {
                let (sx, sy, sw, sh) = if model.orientation == PanelOrientation::Vertical {
                    (
                        rect.x,
                        rect.y + rect.height + panel_gap * 0.5,
                        rect.width,
                        scale,
                    )
                } else {
                    (
                        rect.x + rect.width + panel_gap * 0.5,
                        rect.y,
                        scale,
                        rect.height,
                    )
                };
                draw_rounded_rect(
                    candidate_target,
                    sx,
                    sy,
                    sw,
                    sh,
                    0.0,
                    theme.candidate.separator_color,
                    theme.candidate.separator_color,
                    0.0,
                );
            }
        }
        if let Some(layer) = dimmed_layer {
            let paint = PixmapPaint {
                opacity: native_opacity.clamp(0.0, 1.0),
                ..PixmapPaint::default()
            };
            pm.draw_pixmap(0, 0, layer.as_ref(), &paint, Transform::identity(), None);
        }

        for (rect, is_next, target) in [
            (hit_areas.previous_page, false, PanelClick::PreviousPage),
            (hit_areas.next_page, true, PanelClick::NextPage),
        ] {
            if let Some(rect) = rect {
                if hovered == Some(target) {
                    draw_rounded_rect(
                        &mut pm,
                        rect.x,
                        rect.y,
                        rect.width,
                        rect.height,
                        theme.navigation.corner_radius,
                        theme.navigation.hover_background,
                        theme.navigation.hover_background,
                        0.0,
                    );
                }
                draw_nav_chevron(
                    &mut pm,
                    rect.x,
                    rect.y,
                    rect.width,
                    rect.height,
                    font_size,
                    !is_next,
                    theme.navigation.foreground,
                );
            }
        }
        let mut stats = self.render_stats.get();
        stats.full_repaints += 1;
        stats.painted_pixels += pm.width() as u64 * pm.height() as u64;
        self.render_stats.set(stats);
        if let Some(backdrop) = backdrop_snapshot {
            *self.native_frame_cache.borrow_mut() = Some(NativeFrameCache {
                width: pm.width(),
                height: pm.height(),
                theme_key,
                background_rev: bg_rev_after,
                preedit_key,
                nav_key,
                backdrop,
                pixmap: pm.clone(),
                slots: slot_sigs,
            });
        } else {
            *self.native_frame_cache.borrow_mut() = None;
        }
        Some((pm, hit_areas, None))
    }

    #[allow(clippy::too_many_arguments)]
    fn render_card_panel(
        &self,
        parts: &ai_card::PanelParts,
        max_width: f32,
        scale: f32,
        theme: &ResolvedImeTheme,
        hovered: Option<PanelClick>,
        pressed: Option<PanelClick>,
        animations_enabled: bool,
    ) -> Option<(Pixmap, AiCardLayout)> {
        let candidates = &parts.card;
        let loading_only = parts.loading_only;
        let mut c_theme = ai_card::card_theme(theme, scale);
        let icon_size = ai_card::card_icon_size(c_theme.font.size, scale);
        let ai_color = keytao_theme::voice_bar::panel_accent_color(theme);

        if loading_only || candidates.is_empty() {
            let card_layout = ai_card::layout_loading_pill(icon_size, max_width, scale);
            let mut pm = allocate_panel_pixmap(
                card_layout.width,
                card_layout.height,
                max_width,
                MAX_PIXMAP_HEIGHT as f32,
            )?;
            pm.fill(Color::from_rgba8(0, 0, 0, 0));
            self.background.borrow_mut().draw(
                &mut pm,
                theme.panel.background_image.as_deref(),
                card_layout.radius,
                theme.panel.background,
                theme.panel.border_color,
                theme.panel.border_width,
                None,
                theme.panel.material,
                Finish::panel(theme, scale),
            );
            ai_sparkle::draw_ai_sparkle(
                &mut pm,
                card_layout.icon.x + card_layout.icon.width * 0.5,
                card_layout.icon.y + card_layout.icon.height * 0.5,
                card_layout.icon.width,
                ai_color,
                animations_enabled.then(ai_sparkle::ai_sparkle_phase),
            );
            return Some((pm, card_layout));
        }

        let tab_font_size = c_theme.font.label_size.max(9.0 * scale);
        let tab_weight = c_theme.font.weight;
        let (tab_left, tab_bottom, tab_right, tab_top) =
            self.text_bounds("Tab", tab_font_size, tab_weight);
        let tab_text_w =
            (tab_right - tab_left).max(self.text_width("Tab", tab_font_size, tab_weight));
        let tab_text_h = (tab_top - tab_bottom).max(tab_font_size);
        let tab_w = tab_text_w.ceil() + 10.0 * scale;
        let tab_h = tab_text_h.ceil() + 4.0 * scale;

        let card_inner_width = (max_width.min(540.0 * scale) - 20.0 * scale).max(1.0);
        let font_size = c_theme.font.size;
        let label_size = c_theme.font.label_size;
        let font_weight = c_theme.font.weight;
        let card_ink = self
            .ink_metrics(font_size, font_weight)
            .merge_envelope(self.ink_metrics(label_size, font_weight));
        let single_line_height = card_ink.line_height();
        let pad_x = c_theme.candidate.padding_x;
        let pad_y = c_theme.candidate.padding_y;
        let inline_gap = c_theme.candidate.inline_gap;

        let measures: Vec<CardOptionMeasure> = candidates
            .iter()
            .map(|candidate| {
                let label_width = self.text_width(&candidate.label, label_size, font_weight);
                let label_slot = if parts.compact_unlabeled_card && candidate.label.is_empty() {
                    0.0
                } else {
                    label_width + inline_gap
                };
                if let Some(wrong) = candidate.replace.as_deref() {
                    let max_text_w =
                        (card_inner_width - pad_x * 2.0 - label_slot).max(1.0);
                    let (lines, text_w, extra_h) = self.measure_correction_lines(
                        wrong,
                        &candidate.text,
                        candidate.replace_tail.as_deref(),
                        &c_theme.font,
                        scale,
                        max_text_w,
                    );
                    let content_h = single_line_height + extra_h;
                    let width = (pad_x * 2.0 + label_slot + text_w)
                        .min(card_inner_width);
                    let height = c_theme.candidate.min_height.max(content_h + pad_y * 2.0);
                    CardOptionMeasure {
                        width,
                        height,
                        label_width,
                        text_width: text_w,
                        correction_lines: Some(lines),
                    }
                } else {
                    let (text_w, extra_h) =
                        self.text_block_dimensions(&candidate.text, font_size, font_weight);
                    let content_h = single_line_height + extra_h;
                    let width = pad_x * 2.0 + label_slot + text_w;
                    let height = c_theme.candidate.min_height.max(content_h + pad_y * 2.0);
                    CardOptionMeasure {
                        width,
                        height,
                        label_width,
                        text_width: text_w,
                        correction_lines: None,
                    }
                }
            })
            .collect();

        let option_widths: Vec<f32> = measures.iter().map(|m| m.width).collect();
        let max_opt_h = measures.iter().map(|m| m.height).fold(0.0_f32, f32::max);
        let row_height = icon_size.max(tab_h).max(max_opt_h).ceil();

        let card_layout = ai_card::layout_card(
            &option_widths,
            max_width,
            icon_size,
            (tab_w, tab_h),
            row_height,
            &c_theme,
            scale,
        );
        c_theme.candidate.corner_radius = card_layout.option_radius;

        let mut pm = allocate_panel_pixmap(
            card_layout.width,
            card_layout.height,
            max_width,
            MAX_PIXMAP_HEIGHT as f32,
        )?;
        pm.fill(Color::from_rgba8(0, 0, 0, 0));
        self.background.borrow_mut().draw(
            &mut pm,
            theme.panel.background_image.as_deref(),
            card_layout.radius,
            theme.panel.background,
            theme.panel.border_color,
            theme.panel.border_width,
            None,
            theme.panel.material,
            Finish::panel(theme, scale),
        );

        match parts.card_icon {
            ai_card::CardIcon::Sparkle => ai_sparkle::draw_ai_sparkle(
                &mut pm,
                card_layout.icon.x + card_layout.icon.width * 0.5,
                card_layout.icon.y + card_layout.icon.height * 0.5,
                card_layout.icon.width,
                ai_color,
                None,
            ),
            ai_card::CardIcon::History => ai_sparkle::draw_habit_history(
                &mut pm,
                card_layout.icon.x + card_layout.icon.width * 0.5,
                card_layout.icon.y + card_layout.icon.height * 0.5,
                card_layout.icon.width,
                ai_color,
            ),
        }

        let fg = theme.candidate.foreground;
        if let Some(tab_rect) = card_layout.tab {
            let tab_bg = RgbaColor {
                red: fg.red,
                green: fg.green,
                blue: fg.blue,
                alpha: ((fg.alpha as f32) * 0.08).round() as u8,
            };
            let tab_border = RgbaColor {
                red: fg.red,
                green: fg.green,
                blue: fg.blue,
                alpha: ((fg.alpha as f32) * 0.18).round() as u8,
            };
            draw_rounded_rect(
                &mut pm,
                tab_rect.x,
                tab_rect.y,
                tab_rect.width,
                tab_rect.height,
                5.0 * scale,
                tab_bg,
                tab_border,
                (0.5 * scale).max(0.5),
            );
            let text_x = tab_rect.x + (tab_rect.width - (tab_right - tab_left)) * 0.5 - tab_left;
            let text_baseline = tab_rect.y + (tab_rect.height + tab_top + tab_bottom) * 0.5;
            self.draw_text(
                &mut pm,
                "Tab",
                text_x,
                text_baseline,
                bgra(ai_color),
                tab_font_size,
                tab_weight,
            );
        }

        if card_layout.divider.width > 0.0 && card_layout.divider.height > 0.0 {
            let divider_color = RgbaColor {
                red: fg.red,
                green: fg.green,
                blue: fg.blue,
                alpha: ((fg.alpha as f32) * 0.14).round() as u8,
            };
            draw_rounded_rect(
                &mut pm,
                card_layout.divider.x,
                card_layout.divider.y,
                card_layout.divider.width,
                card_layout.divider.height,
                0.0,
                divider_color,
                divider_color,
                0.0,
            );
        }

        let soft_first_colors = parts
            .soft_first_option
            .then(|| ai_card::habit_first_option_colors(theme));

        for (opt_idx, ((candidate, measure), opt_rect)) in candidates
            .iter()
            .zip(measures.iter())
            .zip(card_layout.options.iter())
            .enumerate()
        {
            if opt_rect.width <= 0.0 || opt_rect.height <= 0.0 {
                continue;
            }
            let rect = PanelRect {
                x: opt_rect.x,
                y: opt_rect.y,
                width: opt_rect.width,
                height: opt_rect.height,
            };
            self.draw_card_option(
                &mut pm,
                candidate,
                rect,
                measure,
                scale,
                &c_theme,
                hovered == Some(PanelClick::Candidate(candidate.index)),
                pressed == Some(PanelClick::Candidate(candidate.index)),
                soft_first_colors.filter(|_| opt_idx == 0),
                parts.compact_unlabeled_card && candidate.label.is_empty(),
            );
        }

        Some((pm, card_layout))
    }

    fn measure_correction_lines(
        &self,
        replace: &str,
        text: &str,
        replace_tail: Option<&str>,
        font: &keytao_theme::FontTheme,
        scale: f32,
        max_text_width: f32,
    ) -> (Vec<Vec<CorrectionSpan>>, f32, f32) {
        let pieces = ai_card::correction_pieces(replace, text, replace_tail);
        let styles = ai_card::correction_styles(font, scale);
        // Microsoft YaHei Light (290) is far thinner than macOS PingFang/SF Light;
        // clamp lighter correction spans to Regular (400) and match macOS's
        // rendered contrast (effective alpha 1 - (1 - a)^2) in both light and dark.
        let muted_weight = |weight: FontWeight| {
            if css_weight(weight) < 400 {
                FontWeight::Regular
            } else {
                weight
            }
        };
        let mut flat = Vec::new();
        for piece in pieces {
            match piece {
                CorrectionPiece::Context(ctx) if !ctx.is_empty() => flat.push(CorrectionSpan {
                    text: ctx,
                    size: styles.context.size,
                    weight: muted_weight(styles.context.weight),
                    opacity: ai_card::muted_span_opacity(styles.context.opacity),
                    baseline_shift: 0.5 * scale,
                    is_wrong: false,
                    arrow_whole_word: None,
                }),
                CorrectionPiece::Context(_) => {}
                CorrectionPiece::Change {
                    wrong,
                    fixed,
                    whole_word,
                } => {
                    if !wrong.is_empty() {
                        flat.push(CorrectionSpan {
                            text: wrong.clone(),
                            size: styles.wrong.size,
                            weight: muted_weight(styles.wrong.weight),
                            opacity: ai_card::muted_span_opacity(styles.wrong.opacity),
                            baseline_shift: 0.3 * scale,
                            is_wrong: true,
                            arrow_whole_word: None,
                        });
                    }
                    if !wrong.is_empty() && !fixed.is_empty() {
                        flat.push(CorrectionSpan {
                            text: String::new(),
                            size: styles.arrow.size,
                            weight: styles.arrow.weight,
                            opacity: ai_card::muted_span_opacity(styles.arrow.opacity),
                            baseline_shift: 0.8 * scale,
                            is_wrong: false,
                            arrow_whole_word: Some(whole_word),
                        });
                    }
                    if !fixed.is_empty() {
                        flat.push(CorrectionSpan {
                            text: fixed,
                            size: styles.fixed.size,
                            weight: styles.fixed.weight,
                            opacity: styles.fixed.opacity,
                            baseline_shift: 0.0,
                            is_wrong: false,
                            arrow_whole_word: None,
                        });
                    }
                }
            }
        }

        let span_advance = |span: &CorrectionSpan| match span.arrow_whole_word {
            Some(whole_word) => correction_arrow_slot_width(span.size, whole_word),
            None => self.text_width(&span.text, span.size, span.weight),
        };
        let natural_w: f32 = flat.iter().map(span_advance).sum();
        if natural_w <= max_text_width + 0.01 {
            return (vec![flat], natural_w, 0.0);
        }

        // Wrap character-by-character when a correction exceeds the card's inner width.
        let mut lines: Vec<Vec<CorrectionSpan>> = vec![Vec::new()];
        let mut cur_w = 0.0_f32;
        let mut max_line_w = 0.0_f32;
        for span in flat {
            if let Some(whole_word) = span.arrow_whole_word {
                let aw = correction_arrow_slot_width(span.size, whole_word);
                if cur_w > 0.0 && cur_w + aw > max_text_width {
                    max_line_w = max_line_w.max(cur_w);
                    lines.push(Vec::new());
                    cur_w = 0.0;
                }
                lines.last_mut().expect("non-empty lines").push(span);
                cur_w += aw;
                continue;
            }
            for cluster in text_clusters(&span.text) {
                let cw = self.cluster_advance(&cluster, span.size, span.weight);
                if cur_w > 0.0 && cur_w + cw > max_text_width {
                    max_line_w = max_line_w.max(cur_w);
                    lines.push(Vec::new());
                    cur_w = 0.0;
                }
                let line = lines.last_mut().expect("non-empty lines");
                let same_style = line.last().is_some_and(|prev| {
                    prev.arrow_whole_word.is_none()
                        && prev.size.to_bits() == span.size.to_bits()
                        && prev.weight == span.weight
                        && prev.opacity.to_bits() == span.opacity.to_bits()
                        && prev.is_wrong == span.is_wrong
                });
                if same_style {
                    line.last_mut().unwrap().text.push_str(cluster.text);
                } else {
                    line.push(CorrectionSpan {
                        text: cluster.text.to_owned(),
                        size: span.size,
                        weight: span.weight,
                        opacity: span.opacity,
                        baseline_shift: span.baseline_shift,
                        is_wrong: span.is_wrong,
                        arrow_whole_word: None,
                    });
                }
                cur_w += cw;
            }
        }
        max_line_w = max_line_w.max(cur_w);
        let extra_h = if lines.len() <= 1 {
            0.0
        } else {
            (lines.len() - 1) as f32 * self.line_advance(font.size, font.weight)
        };
        (lines, max_line_w, extra_h)
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_card_option(
        &self,
        pm: &mut Pixmap,
        candidate: &CandidateOptionModel,
        rect: PanelRect,
        measure: &CardOptionMeasure,
        scale: f32,
        c_theme: &ResolvedImeTheme,
        hovered: bool,
        pressed: bool,
        soft_first: Option<(RgbaColor, RgbaColor)>,
        compact_unlabeled: bool,
    ) {
        let option = &c_theme.candidate;
        let PanelRect {
            x,
            y,
            width,
            height,
        } = rect;
        let label_size = c_theme.font.label_size;
        let font_size = c_theme.font.size;
        let font_weight = c_theme.font.weight;
        let background = if pressed {
            option.pressed_background
        } else if candidate.selected {
            option.selected_background
        } else if hovered {
            option.hover_background
        } else if let Some((soft_bg, _)) = soft_first {
            soft_bg
        } else {
            option.background
        };
        let border = if candidate.selected {
            option.selected_border_color
        } else {
            option.border_color
        };
        let finish = if candidate.selected && !pressed {
            Finish::selection(c_theme)
        } else {
            Finish::default()
        };
        draw_finished_rect(
            pm,
            x,
            y,
            width,
            height,
            option.corner_radius,
            background,
            border,
            option.border_width,
            finish,
        );

        let label_x = x + option.padding_x;
        let text_x = if compact_unlabeled {
            label_x
        } else {
            label_x + measure.label_width + option.inline_gap
        };
        let text_area = (x + width - option.padding_x - text_x).max(0.0);
        let card_ink = self
            .ink_metrics(font_size, font_weight)
            .merge_envelope(self.ink_metrics(label_size, font_weight));
        let line_step = self.line_advance(font_size, font_weight);
        let line_count = measure.correction_lines.as_ref().map_or(1, Vec::len);
        let baseline =
            card_ink.centered_multiline_first_baseline(y, height, line_count, line_step);
        let label_color = if candidate.selected {
            option.selected_label_color
        } else {
            option.label_color
        };
        let text_color = if pressed {
            option.pressed_foreground
        } else if candidate.selected {
            option.selected_foreground
        } else if let Some((_, soft_fg)) = soft_first {
            soft_fg
        } else {
            option.foreground
        };
        if !candidate.label.is_empty() {
            self.draw_text(
                pm,
                &candidate.label,
                label_x,
                baseline,
                bgra(label_color),
                label_size,
                font_weight,
            );
        }
        if let Some(lines) = measure.correction_lines.as_ref() {
            let line_step = self.line_advance(font_size, font_weight);
            let strike_color = ai_card::CORRECTION_STRIKE_COLOR;
            for (line_idx, line) in lines.iter().enumerate() {
                let mut draw_x = text_x;
                let line_baseline = baseline + line_idx as f32 * line_step;
                for span in line {
                    let span_color = RgbaColor {
                        alpha: ((text_color.alpha as f32) * span.opacity).round() as u8,
                        ..text_color
                    };
                    let span_baseline = line_baseline - span.baseline_shift;
                    if let Some(whole_word) = span.arrow_whole_word {
                        let cy = span_baseline - span.size * 0.34;
                        draw_correction_arrow(
                            pm,
                            draw_x,
                            cy,
                            span.size,
                            whole_word,
                            span_color,
                        );
                        draw_x += correction_arrow_slot_width(span.size, whole_word);
                        continue;
                    }
                    let span_w = self.text_width(&span.text, span.size, span.weight);
                    self.draw_text(
                        pm,
                        &span.text,
                        draw_x,
                        span_baseline,
                        bgra(span_color),
                        span.size,
                        span.weight,
                    );
                    if span.is_wrong {
                        let strike_h = (1.25 * scale).max(1.0);
                        let strike_y = span_baseline - span.size * 0.34;
                        draw_rounded_rect(
                            pm,
                            draw_x,
                            strike_y,
                            span_w.max(1.0),
                            strike_h,
                            0.0,
                            strike_color,
                            strike_color,
                            0.0,
                        );
                    }
                    draw_x += span_w;
                }
            }
        } else {
            let _ = measure.text_width;
            self.draw_text_block(
                pm,
                &candidate.text,
                text_x,
                baseline,
                bgra(text_color),
                font_size,
                font_weight,
                text_area,
            );
        }
    }

    fn compose_stack(
        &self,
        placement: ai_card::StackPlacement,
        native: Option<(Pixmap, f32, i32, i32)>,
        card: Option<(Pixmap, f32, i32, i32)>,
        shadow: Option<PanelShadow>,
        scale: f32,
        card_entrance: Option<(f32, f32)>,
    ) -> Option<(Pixmap, u32)> {
        let (ent_y, ent_alpha) = card_entrance.unwrap_or((0.0, 1.0));
        let ent_alpha = ent_alpha.clamp(0.0, 1.0);
        let ent_y_px = ent_y.round() as i32;

        match (native, card) {
            (Some((native_pm, radius, _, _)), None) => {
                Some(self.with_panel_shadow(native_pm, radius, shadow, scale))
            }
            (None, Some((card_pm, radius, _, _))) => {
                Some(self.with_cached_shadow(&self.card_shadow_cache, card_pm, radius, shadow, scale))
            }
            (
                Some((native_pm, native_radius, native_x, native_y)),
                Some((card_pm, card_radius, card_x, card_y)),
            ) => {
                let inset = shadow.map_or(0u32, |s| (s.margin * scale).ceil() as u32);
                let total_w = placement.width.ceil().max(1.0) as u32 + inset * 2;
                let total_h = placement.height.ceil().max(1.0) as u32 + inset * 2;
                let mut canvas = allocate_panel_pixmap(
                    total_w as f32,
                    total_h as f32,
                    MAX_PIXMAP_WIDTH as f32,
                    MAX_PIXMAP_HEIGHT as f32,
                )?;
                canvas.fill(Color::from_rgba8(0, 0, 0, 0));

                let inset_i = inset as i32;
                let card_paint = PixmapPaint {
                    opacity: ent_alpha,
                    ..PixmapPaint::default()
                };

                if let Some(shadow) = shadow {
                    if let Some((card_shadow, _)) = self.cached_shadow_backdrop(
                        &self.card_shadow_cache,
                        card_pm.width(),
                        card_pm.height(),
                        card_radius,
                        shadow,
                        scale,
                    ) {
                        canvas.draw_pixmap(
                            card_x,
                            card_y + ent_y_px,
                            card_shadow.as_ref(),
                            &card_paint,
                            Transform::identity(),
                            None,
                        );
                    }
                    if let Some((native_shadow, _)) = self.cached_shadow_backdrop(
                        &self.shadow_cache,
                        native_pm.width(),
                        native_pm.height(),
                        native_radius,
                        shadow,
                        scale,
                    ) {
                        canvas.draw_pixmap(
                            native_x,
                            native_y,
                            native_shadow.as_ref(),
                            &PixmapPaint::default(),
                            Transform::identity(),
                            None,
                        );
                    }
                }

                // Clear each box interior before drawing its body so one box's
                // drop shadow never tints the other box's translucent surface.
                clear_rounded_rect(
                    &mut canvas,
                    (inset_i + native_x) as f32,
                    (inset_i + native_y) as f32,
                    native_pm.width() as f32,
                    native_pm.height() as f32,
                    native_radius,
                );
                canvas.draw_pixmap(
                    inset_i + native_x,
                    inset_i + native_y,
                    native_pm.as_ref(),
                    &PixmapPaint::default(),
                    Transform::identity(),
                    None,
                );

                if ent_alpha >= 0.999 {
                    clear_rounded_rect(
                        &mut canvas,
                        (inset_i + card_x) as f32,
                        (inset_i + card_y + ent_y_px) as f32,
                        card_pm.width() as f32,
                        card_pm.height() as f32,
                        card_radius,
                    );
                }
                canvas.draw_pixmap(
                    inset_i + card_x,
                    inset_i + card_y + ent_y_px,
                    card_pm.as_ref(),
                    &card_paint,
                    Transform::identity(),
                    None,
                );
                Some((canvas, inset))
            }
            (None, None) => None,
        }
    }

    pub fn render_mode_hint(
        &self,
        ascii_mode: bool,
        scale: f32,
        mut theme: ResolvedImeTheme,
        switch_hint: Option<&str>,
    ) -> RenderedPanel {
        scale_candidate_ui_metrics(&mut theme, scale);
        let model = theme.mode_hint_model(ascii_mode);
        let font_size = theme.mode_hint.font_size;
        let font_weight = theme.font.weight;
        let padding = font_size / 6.0;
        let label = switch_hint.unwrap_or(&model.text);
        let (text_left, text_bottom, text_right, text_top) =
            self.text_bounds(label, font_size, font_weight);
        let text_width = text_right - text_left;
        let text_height = text_top - text_bottom;
        let width_f = theme.mode_hint.width.max(text_width + padding * 2.0);
        let height_f = theme.mode_hint.height.max(text_height + padding * 2.0);

        let Some(mut pm) = allocate_panel_pixmap(
            width_f,
            height_f,
            MAX_PIXMAP_WIDTH as f32,
            MAX_PIXMAP_HEIGHT as f32,
        ) else {
            tracing::warn!("mode hint: failed to allocate pixmap {width_f}x{height_f}");
            return RenderedPanel::empty();
        };
        let (width, height) = (pm.width(), pm.height());
        self.background.borrow_mut().draw(
            &mut pm,
            mode_hint_background_image(&theme),
            theme.mode_hint.corner_radius.min(height as f32 / 2.0),
            theme.mode_hint.background,
            theme.mode_hint.border_color,
            theme.mode_hint.border_width,
            Some(scale),
            mode_hint_material(&theme),
            Finish::mode_hint(&theme, scale),
        );

        let x = (width as f32 - text_width) * 0.5 - text_left;
        let baseline = (height as f32 - text_height) * 0.5 + text_top;
        let outline = theme.mode_hint_outline_color();
        let offset = (font_size * 0.04).max(1.0);
        for (dx, dy) in [(0.0, -offset), (-offset, 0.0), (offset, 0.0), (0.0, offset)] {
            self.draw_text(
                &mut pm,
                label,
                x + dx,
                baseline + dy,
                bgra(outline),
                font_size,
                font_weight,
            );
        }
        self.draw_text(
            &mut pm,
            label,
            x,
            baseline,
            bgra(theme.mode_hint.foreground),
            font_size,
            font_weight,
        );

        let (pm, shadow_inset) = self.with_panel_shadow(
            pm,
            theme.mode_hint.corner_radius,
            resolved_panel_shadow(theme.mode_hint.shadow, &theme.panel.shadow_layers),
            scale,
        );
        let (width, height) = (pm.width(), pm.height());
        let mut out: Vec<u8> = pm.data().to_vec();
        for px in out.chunks_exact_mut(4) {
            px.swap(0, 2);
        }

        RenderedPanel {
            pixels: out,
            width,
            height,
            shadow_inset,
            native_x: 0,
            dirty_rect: None,
            hit_areas: PanelHitAreas::default(),
            interactive_rects: Vec::new(),
            shows_card: false,
            shows_native: false,
            loading_only: false,
        }
    }

    pub fn mode_hint_duration_ms(theme: &ResolvedImeTheme) -> u32 {
        (theme.mode_hint.duration * 1000.0)
            .round()
            .clamp(150.0, 4000.0) as u32
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_candidate_option(
        &self,
        pm: &mut Pixmap,
        candidate: &keytao_theme::CandidateOptionModel,
        rect: PanelRect,
        measure: &CandidateMeasurements,
        single_line_height: f32,
        scale: f32,
        theme: &keytao_theme::ResolvedImeTheme,
        align_stacked_row: bool,
        hovered: bool,
        pressed: bool,
    ) {
        let option = &theme.candidate;
        let PanelRect {
            x,
            y,
            width,
            height,
        } = rect;
        let label_size = theme.font.label_size;
        let font_size = theme.font.size;
        let comment_size = theme.font.comment_size;
        let font_weight = theme.font.weight;
        let background = if pressed {
            option.pressed_background
        } else if candidate.selected {
            option.selected_background
        } else if hovered {
            option.hover_background
        } else {
            option.background
        };
        let border = if candidate.selected {
            option.selected_border_color
        } else {
            option.border_color
        };
        let finish = if candidate.selected && !pressed {
            Finish::selection(theme)
        } else {
            Finish::default()
        };
        draw_finished_rect(
            pm,
            x,
            y,
            width,
            height,
            option.corner_radius,
            background,
            border,
            option.border_width,
            finish,
        );

        let label_x = x + option.padding_x;
        let text_x = label_x + measure.label_width + option.inline_gap;
        let text_area = x + width - option.padding_x - text_x;
        let comment_below =
            option.comment_position == CommentPosition::Below && candidate.comment.is_some();
        let comment_gap = option.inline_gap * 0.5;
        let mut cand_ink = self
            .ink_metrics(font_size, font_weight)
            .merge_envelope(self.ink_metrics(label_size, font_weight));
        if !comment_below && candidate.comment.is_some() {
            cand_ink = cand_ink.merge_envelope(self.ink_metrics(comment_size, font_weight));
        }
        let comment_ink = self.ink_metrics(comment_size, font_weight);
        let baseline = if comment_below || align_stacked_row {
            let row1_y = if align_stacked_row {
                y + option.padding_y
            } else {
                y + ((height - measure.content_height) * 0.5).max(option.padding_y)
            };
            cand_ink.centered_baseline(row1_y, single_line_height)
        } else {
            // Center the whole block: further lines of the text or comment follow below the first.
            let extra_height = measure.content_height - single_line_height;
            cand_ink.centered_baseline(y, height - extra_height)
        };
        let label_color = if candidate.selected {
            option.selected_label_color
        } else {
            option.label_color
        };
        let text_color = if pressed {
            option.pressed_foreground
        } else if candidate.selected {
            option.selected_foreground
        } else {
            option.foreground
        };
        let comment_color = if candidate.selected {
            option.selected_comment_color
        } else {
            option.comment_color
        };
        let ellipsis_width = self.char_advance('…', font_size, font_weight);
        if text_area < measure.text_width.min(ellipsis_width) - 0.01 {
            if width >= ellipsis_width {
                let line = text_block_lines(&candidate.text).next().unwrap_or_default();
                let text = self.ellipsize(line.trim(), font_size, width - 0.01, font_weight);
                let text = if text.is_empty() { "…" } else { &text };
                self.draw_text(
                    pm,
                    text,
                    x + (width - self.text_width(text, font_size, font_weight)) * 0.5,
                    baseline,
                    bgra(text_color),
                    font_size,
                    font_weight,
                );
            }
            return;
        }
        if let Some(color) = option
            .selected_indicator_color
            .filter(|color| candidate.selected && color.alpha > 0)
        {
            let indicator_width = (3.0 * scale).min(option.padding_x / 3.0).min(width / 3.0);
            let indicator_height = (20.0 * scale).min(height * 0.55);
            if indicator_width >= 1.0 && indicator_height >= 1.0 {
                draw_rounded_rect(
                    pm,
                    x + indicator_width,
                    y + (height - indicator_height) * 0.5,
                    indicator_width,
                    indicator_height,
                    indicator_width * 0.5,
                    color,
                    color,
                    0.0,
                );
            }
        }
        self.draw_text(
            pm,
            &candidate.label,
            label_x,
            baseline,
            bgra(label_color),
            label_size,
            font_weight,
        );
        let mut word_draw_x = text_x;
        let mut word_area = text_area;
        if let Some(wrong) = candidate.replace.as_deref().filter(|s| !s.is_empty()) {
            let strike_color = RgbaColor {
                red: 221,
                green: 85,
                blue: 85,
                alpha: 220,
            };
            let wrong_text_w = self.text_width(wrong, font_size, font_weight);
            self.draw_text(
                pm,
                wrong,
                word_draw_x,
                baseline,
                bgra(strike_color),
                font_size,
                font_weight,
            );
            let strike_h = (1.5 * scale).max(1.0);
            let strike_y = baseline - font_size * 0.34;
            draw_rounded_rect(
                pm,
                word_draw_x,
                strike_y,
                wrong_text_w.min(word_area.max(0.0)),
                strike_h,
                0.0,
                strike_color,
                strike_color,
                0.0,
            );
            word_draw_x += measure.wrong_width;
            word_area = (word_area - measure.wrong_width).max(0.0);
        }
        self.draw_text_block(
            pm,
            &candidate.text,
            word_draw_x,
            baseline,
            bgra(text_color),
            font_size,
            font_weight,
            word_area,
        );
        if let Some(comment) = candidate.comment.as_ref() {
            let (comment_x, comment_baseline) = if comment_below {
                let comment_top = baseline + measure.text_extra_height + cand_ink.ink_bottom + comment_gap;
                (
                    text_x,
                    comment_ink.centered_baseline(comment_top, comment_ink.line_height()),
                )
            } else {
                (
                    text_x + measure.wrong_width + measure.text_width + option.inline_gap,
                    baseline,
                )
            };
            self.draw_text_block(
                pm,
                comment,
                comment_x,
                comment_baseline,
                bgra(comment_color),
                comment_size,
                font_weight,
                x + width - option.padding_x - comment_x,
            );
        }
    }

    fn text_block_dimensions(&self, text: &str, size: f32, weight: FontWeight) -> (f32, f32) {
        let mut width = 0.0_f32;
        let mut extra_lines = 0;
        for (index, line) in text_block_lines(text).enumerate() {
            width = width.max(self.text_width(line, size, weight));
            extra_lines = index;
        }
        let extra_height = if extra_lines == 0 {
            0.0
        } else {
            extra_lines as f32 * self.line_advance(size, weight)
        };
        (width, extra_height)
    }

    fn ink_metrics(&self, size: f32, weight: FontWeight) -> keytao_theme::text_metrics::InkMetrics {
        let key = (size.to_bits(), css_weight(weight));
        if let Some(cached) = self.ink_metrics_cache.borrow().get(&key).copied() {
            return cached;
        }
        let (_, rb, _, rt) =
            self.text_bounds(keytao_theme::text_metrics::CENTER_REF, size, weight);
        let (_, eb, _, et) =
            self.text_bounds(keytao_theme::text_metrics::ENVELOPE_REF, size, weight);
        let metrics =
            keytao_theme::text_metrics::InkMetrics::from_bottom_up(size, (rb, rt), (eb, et));
        let mut cache = self.ink_metrics_cache.borrow_mut();
        if cache.len() >= 128 {
            cache.clear();
        }
        cache.insert(key, metrics);
        metrics
    }

    fn line_advance(&self, size: f32, weight: FontWeight) -> f32 {
        self.ink_metrics(size, weight).line_advance()
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_text_block(
        &self,
        pm: &mut Pixmap,
        text: &str,
        x: f32,
        baseline: f32,
        color: [u8; 4],
        size: f32,
        weight: FontWeight,
        width: f32,
    ) {
        if width <= 0.0 {
            return;
        }
        let step = if text.contains('\n') {
            self.line_advance(size, weight)
        } else {
            0.0
        };
        for (index, line) in text_block_lines(text).enumerate() {
            let text = self.ellipsize(line, size, width, weight);
            self.draw_text(
                pm,
                &text,
                x,
                baseline + index as f32 * step,
                color,
                size,
                weight,
            );
        }
    }

    fn ellipsize<'a>(
        &self,
        text: &'a str,
        size: f32,
        width: f32,
        weight: FontWeight,
    ) -> Cow<'a, str> {
        let ellipsis_width = self.char_advance('…', size, weight);
        let mut remaining = width + 0.01;
        let mut end = 0;
        for cluster in text_clusters(text) {
            remaining -= self.cluster_advance(&cluster, size, weight);
            if remaining < 0.0 {
                return if ellipsis_width <= width {
                    format!("{}…", &text[..end]).into()
                } else {
                    "".into()
                };
            }
            if remaining >= ellipsis_width {
                end = cluster.byte_end;
            }
        }
        text.into()
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_text(
        &self,
        pm: &mut Pixmap,
        text: &str,
        x: f32,
        baseline: f32,
        color: [u8; 4],
        size: f32,
        weight: FontWeight,
    ) {
        self.draw_text_with_caret(pm, text, x, baseline, color, size, weight, None);
    }

    #[allow(clippy::too_many_arguments)]
    fn draw_text_with_caret(
        &self,
        pm: &mut Pixmap,
        text: &str,
        mut x: f32,
        baseline: f32,
        color: [u8; 4],
        size: f32,
        weight: FontWeight,
        caret: Option<(usize, [u8; 4])>,
    ) {
        for cluster in text_clusters(text) {
            if let Some((caret_index, caret_color)) = caret {
                if caret_index == cluster.char_start && cluster.text == "|" {
                    let advance = self.char_advance('|', size, weight);
                    let (cx, cy, cw, ch) = ai_card::preedit_caret_rect(x, advance, baseline, size);
                    let rgba = RgbaColor {
                        red: caret_color[2],
                        green: caret_color[1],
                        blue: caret_color[0],
                        alpha: caret_color[3],
                    };
                    draw_rounded_rect(pm, cx, cy, cw, ch, 0.0, rgba, rgba, 0.0);
                    x += advance;
                    continue;
                }
            }
            let draw_color = match caret {
                Some((caret_index, caret_color)) if caret_index == cluster.char_start => {
                    caret_color
                }
                _ => color,
            };
            if cluster.is_emoji {
                if let Some(glyph) = self.rasterize_color_emoji(cluster.text, size) {
                    let gx = (x + glyph.xmin as f32) as i32;
                    let gy = (baseline - glyph.height as f32 - glyph.ymin as f32) as i32;
                    composite_premultiplied_rgba(
                        pm,
                        gx,
                        gy,
                        glyph.width,
                        glyph.height,
                        &glyph.rgba,
                        draw_color[3],
                    );
                    x += glyph.advance_width;
                    continue;
                }
            }
            for ch in cluster.text.chars() {
                if is_zero_width_emoji_component(ch) {
                    continue;
                }
                let Some((metrics, bitmap)) = self.rasterize_char(ch, size, weight) else {
                    x += fallback_char_advance(ch, size);
                    continue;
                };
                let gx = (x + metrics.xmin as f32) as i32;
                let gy = (baseline - metrics.height as f32 - metrics.ymin as f32) as i32;
                let pm_w = pm.width() as i32;
                let pm_h = pm.height() as i32;
                let row_start = (-gy).max(0) as usize;
                let row_end = ((pm_h - gy).max(0) as usize).min(metrics.height);
                let col_start = (-gx).max(0) as usize;
                let col_end = ((pm_w - gx).max(0) as usize).min(metrics.width);
                if row_start < row_end && col_start < col_end {
                    let stride = pm_w as usize;
                    let draw_r = draw_color[2];
                    let draw_g = draw_color[1];
                    let draw_b = draw_color[0];
                    let draw_a = draw_color[3] as f32 / 255.0;
                    let d = pm.data_mut();
                    for row in row_start..row_end {
                        let bm_row = row * metrics.width;
                        let py_row = (gy + row as i32) as usize * stride;
                        for col in col_start..col_end {
                            let alpha = bitmap[bm_row + col];
                            if alpha == 0 {
                                continue;
                            }
                            let a = (alpha as f32 / 255.0) * draw_a;
                            let off = (py_row + (gx + col as i32) as usize) * 4;
                            d[off] = lerp(d[off], draw_r, a); // R
                            d[off + 1] = lerp(d[off + 1], draw_g, a); // G
                            d[off + 2] = lerp(d[off + 2], draw_b, a); // B
                            d[off + 3] = (255.0 * a + d[off + 3] as f32 * (1.0 - a)).round() as u8;
                        }
                    }
                }
                x += metrics.advance_width;
            }
        }
    }

    fn text_width(&self, text: &str, size: f32, weight: FontWeight) -> f32 {
        if text.is_empty() {
            return 0.0;
        }
        let size_bits = size.to_bits();
        let weight_u16 = css_weight(weight);
        let hash = text_width_hash(text, size_bits, weight_u16);
        if let Some((cached_text, cached_size, cached_weight, width)) =
            self.text_width_cache.borrow().get(&hash)
        {
            if *cached_size == size_bits && *cached_weight == weight_u16 && cached_text == text {
                return *width;
            }
        }
        let width: f32 = text_clusters(text)
            .map(|cluster| self.cluster_advance(&cluster, size, weight))
            .sum();
        if text.len() <= 128 {
            let mut cache = self.text_width_cache.borrow_mut();
            if cache.len() >= MAX_TEXT_WIDTH_ENTRIES {
                cache.clear();
            }
            cache.insert(hash, (text.to_owned(), size_bits, weight_u16, width));
        }
        width
    }

    fn cluster_advance(
        &self,
        cluster: &crate::color_emoji::TextCluster<'_>,
        size: f32,
        weight: FontWeight,
    ) -> f32 {
        if cluster.is_emoji {
            if let Some(glyph) = self.rasterize_color_emoji(cluster.text, size) {
                return glyph.advance_width;
            }
        }
        cluster
            .text
            .chars()
            .map(|ch| self.char_advance(ch, size, weight))
            .sum()
    }

    fn char_advance(&self, ch: char, size: f32, weight: FontWeight) -> f32 {
        if is_zero_width_emoji_component(ch) {
            0.0
        } else {
            self.rasterize_char(ch, size, weight)
                .map_or_else(|| fallback_char_advance(ch, size), |(metrics, _)| metrics.advance_width)
        }
    }

    fn text_bounds(&self, text: &str, size: f32, weight: FontWeight) -> (f32, f32, f32, f32) {
        let mut advance = 0.0;
        let mut left = 0.0_f32;
        let mut right = 0.0_f32;
        let mut bottom = f32::INFINITY;
        let mut top = f32::NEG_INFINITY;
        for cluster in text_clusters(text) {
            if cluster.is_emoji {
                if let Some(glyph) = self.rasterize_color_emoji(cluster.text, size) {
                    if glyph.width > 0 && glyph.height > 0 {
                        left = left.min(advance + glyph.xmin as f32);
                        right = right.max(advance + glyph.xmin as f32 + glyph.width as f32);
                        bottom = bottom.min(glyph.ymin as f32);
                        top = top.max(glyph.ymin as f32 + glyph.height as f32);
                    }
                    advance += glyph.advance_width;
                    continue;
                }
            }
            for ch in cluster.text.chars() {
                if is_zero_width_emoji_component(ch) {
                    continue;
                }
                if let Some((metrics, _)) = self.rasterize_char(ch, size, weight) {
                    if metrics.width > 0 && metrics.height > 0 {
                        left = left.min(advance + metrics.xmin as f32);
                        right = right.max(advance + metrics.xmin as f32 + metrics.width as f32);
                        bottom = bottom.min(metrics.ymin as f32);
                        top = top.max(metrics.ymin as f32 + metrics.height as f32);
                    }
                    advance += metrics.advance_width;
                } else {
                    advance += fallback_char_advance(ch, size);
                }
            }
        }
        if !bottom.is_finite() {
            bottom = 0.0;
            top = size;
        }
        (left, bottom, right.max(advance), top)
    }

    fn rasterize_color_emoji(&self, cluster: &str, size: f32) -> Option<ColorEmojiGlyph> {
        if self.fonts.fonts.is_empty() {
            return None;
        }
        let size_bits = size.to_bits();
        if let Some(cached) = self
            .color_glyph_cache
            .borrow()
            .get(&size_bits)
            .and_then(|bucket| bucket.get(cluster))
        {
            return cached.clone();
        }
        let glyph = {
            let mut backend = self.color_emoji.borrow_mut();
            if matches!(*backend, ColorEmojiBackend::Uninitialized) {
                *backend = match ColorEmojiRasterizer::new() {
                    Some(rasterizer) => ColorEmojiBackend::Ready(rasterizer),
                    None => ColorEmojiBackend::Unavailable,
                };
            }
            match &mut *backend {
                ColorEmojiBackend::Ready(rasterizer) => rasterizer.rasterize(cluster, size),
                ColorEmojiBackend::Uninitialized | ColorEmojiBackend::Unavailable => None,
            }
        };
        let mut cache = self.color_glyph_cache.borrow_mut();
        let total: usize = cache.values().map(HashMap::len).sum();
        if total >= MAX_COLOR_GLYPHS {
            cache.clear();
        }
        cache
            .entry(size_bits)
            .or_default()
            .insert(cluster.to_owned(), glyph.clone());
        glyph
    }

    fn rasterize_char(
        &self,
        ch: char,
        size: f32,
        weight: FontWeight,
    ) -> Option<RasterizedGlyph> {
        let key = (ch, size.to_bits(), css_weight(weight));
        if let Some(cached) = self.glyph_cache.borrow().get(&key) {
            return cached.clone();
        }
        let glyph = self
            .fonts
            .rasterize_weighted(ch, size, weight)
            .map(|(metrics, bitmap)| (metrics, Arc::from(bitmap)));
        let mut cache = self.glyph_cache.borrow_mut();
        if cache.len() >= MAX_MONO_GLYPHS {
            cache.clear();
        }
        cache.insert(key, glyph.clone());
        glyph
    }

    fn cached_shadow_backdrop(
        &self,
        slot: &RefCell<Option<(ShadowCacheKey, Pixmap, u32)>>,
        width: u32,
        height: u32,
        radius: f32,
        shadow: PanelShadow,
        scale: f32,
    ) -> Option<(Pixmap, u32)> {
        let key = (width, height, radius, scale, shadow);
        let mut cache = slot.borrow_mut();
        if cache.as_ref().is_none_or(|(cached, ..)| *cached != key) {
            // The old one goes first: a host process never holds two.
            *cache = None;
            *cache = shadow_backdrop(width, height, radius, &shadow, scale)
                .map(|(backdrop, inset)| (key, backdrop, inset));
        }
        cache
            .as_ref()
            .map(|(_, backdrop, inset)| (backdrop.clone(), *inset))
    }

    fn with_cached_shadow(
        &self,
        slot: &RefCell<Option<(ShadowCacheKey, Pixmap, u32)>>,
        body: Pixmap,
        radius: f32,
        shadow: Option<PanelShadow>,
        scale: f32,
    ) -> (Pixmap, u32) {
        let Some(shadow) = shadow else {
            return (body, 0);
        };
        let Some((mut result, inset)) =
            self.cached_shadow_backdrop(slot, body.width(), body.height(), radius, shadow, scale)
        else {
            return (body, 0);
        };
        result.draw_pixmap(
            inset as i32,
            inset as i32,
            body.as_ref(),
            &PixmapPaint::default(),
            Transform::identity(),
            None,
        );
        (result, inset)
    }

    fn with_panel_shadow(
        &self,
        body: Pixmap,
        radius: f32,
        shadow: Option<PanelShadow>,
        scale: f32,
    ) -> (Pixmap, u32) {
        self.with_cached_shadow(&self.shadow_cache, body, radius, shadow, scale)
    }
}

fn fallback_char_advance(ch: char, size: f32) -> f32 {
    if ch == '\u{200A}' {
        size * 0.14
    } else {
        size * 0.5
    }
}

fn clear_rounded_rect(pm: &mut Pixmap, x: f32, y: f32, w: f32, h: f32, r: f32) {
    if w <= 0.0 || h <= 0.0 {
        return;
    }
    let r = r.min(w * 0.5).min(h * 0.5).max(0.0);
    let k = r * 0.5523;
    let mut pb = PathBuilder::new();
    pb.move_to(x + r, y);
    pb.line_to(x + w - r, y);
    pb.cubic_to(x + w - r + k, y, x + w, y + r - k, x + w, y + r);
    pb.line_to(x + w, y + h - r);
    pb.cubic_to(x + w, y + h - r + k, x + w - r + k, y + h, x + w - r, y + h);
    pb.line_to(x + r, y + h);
    pb.cubic_to(x + r - k, y + h, x, y + h - r + k, x, y + h - r);
    pb.line_to(x, y + r);
    pb.cubic_to(x, y + r - k, x + r - k, y, x + r, y);
    pb.close();
    if let Some(path) = pb.finish() {
        let mut paint = Paint::default();
        paint.anti_alias = true;
        paint.blend_mode = BlendMode::Clear;
        pm.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), None);
    }
}

fn text_block_lines(text: &str) -> impl Iterator<Item = &str> {
    text.split('\n')
        .map(|line| line.strip_suffix('\r').unwrap_or(line))
}

// Emoji sequences are not shaped here; isolated modifiers render as missing-glyph boxes.
fn is_zero_width_emoji_component(ch: char) -> bool {
    matches!(
        ch,
        '\u{fe0e}' | '\u{fe0f}' | '\u{200d}' | '\u{1f3fb}'..='\u{1f3ff}'
    )
}

fn scale_candidate_ui_metrics(theme: &mut ResolvedImeTheme, scale: f32) -> f32 {
    let scale = scale.clamp(0.5, 3.0);

    theme.font.size *= scale;
    theme.font.label_size *= scale;
    theme.font.comment_size *= scale;
    theme.font.preedit_size *= scale;

    theme.panel.border_width *= scale;
    theme.panel.corner_radius *= scale;
    theme.panel.padding_x *= scale;
    theme.panel.padding_y *= scale;
    theme.panel.padding_top *= scale;
    theme.panel.padding_right *= scale;
    theme.panel.padding_bottom *= scale;
    theme.panel.padding_left *= scale;
    theme.panel.gap *= scale;
    theme.panel.preedit_gap *= scale;
    theme.panel.scale_preedit(scale);
    theme.panel.min_width *= scale;
    theme.panel.max_height *= scale;
    theme.panel.screen_margin *= scale;

    theme.candidate.border_width *= scale;
    theme.candidate.corner_radius *= scale;
    theme.candidate.padding_x *= scale;
    theme.candidate.padding_y *= scale;
    theme.candidate.inline_gap *= scale;
    theme.candidate.min_height *= scale;

    theme.navigation.button_size *= scale;
    theme.navigation.corner_radius *= scale;

    theme.mode_hint.border_width *= scale;
    theme.mode_hint.corner_radius *= scale;
    theme.mode_hint.font_size *= scale;
    theme.mode_hint.width *= scale;
    theme.mode_hint.height *= scale;

    scale
}

fn env_bundled_default_theme_path() -> Option<PathBuf> {
    std::env::var("KEYTAO_IME_DEFAULT_THEME_PATH")
        .ok()
        .map(|value| value.trim().to_owned())
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
}

pub(crate) fn windows_theme_resolver() -> ThemeResolver {
    ThemeResolver::new(
        env_bundled_default_theme_path(),
        keytao_theme::default_user_theme_path(),
    )
}

#[inline]
fn lerp(a: u8, b: u8, t: f32) -> u8 {
    (a as f32 + (b as f32 - a as f32) * t).round() as u8
}

pub(crate) fn candidate_panel_model(
    state: &ImeState,
    embedded: bool,
    theme: &ResolvedImeTheme,
) -> CandidatePanelModel {
    theme.candidate_panel_model(
        state_to_panel_input(state, embedded),
        &UiCapabilities::full_custom(),
    )
}

fn state_to_panel_input(state: &ImeState, embedded: bool) -> CandidatePanelInput {
    let cloud_start = if state.prediction {
        Some(0)
    } else {
        state.cloud_start
    };
    let candidates: Vec<ThemeCandidate> = state
        .candidates
        .iter()
        .map(|candidate| ThemeCandidate {
            text: candidate.text.clone(),
            comment: candidate.comment.clone(),
            replace: candidate.replace.clone(),
            delete_chars: candidate.delete_chars,
            replace_tail: candidate.replace_tail.clone(),
        })
        .collect();
    let loading_only = state.prediction_loading && cloud_start.is_none() && state.candidates.is_empty();
    CandidatePanelInput {
        preedit: if embedded {
            String::new()
        } else {
            preedit_with_caret(state)
        },
        candidates,
        highlighted_candidate_index: state.highlighted_candidate_index,
        page: if loading_only { 0 } else { state.page },
        is_last_page: loading_only || state.is_last_page,
        select_keys: state.select_keys.clone(),
    }
}

/// `ImeState::cursor` counts Unicode scalar values.
fn preedit_with_caret(state: &ImeState) -> String {
    if state.preedit.is_empty() {
        return String::new();
    }
    let mut text = state.preedit.clone();
    let byte = state
        .preedit
        .char_indices()
        .nth(state.cursor)
        .map_or(text.len(), |(index, _)| index);
    text.insert(byte, '|');
    text
}

fn bgra(color: RgbaColor) -> [u8; 4] {
    [color.blue, color.green, color.red, color.alpha]
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::{
        ai_focus_from_state, clear_font_cache, is_zero_width_emoji_component, load_font,
        load_font_with_weight, state_to_panel_input, FontSet, PanelRenderer,
    };
    use keytao_core::ImeState;
    use keytao_theme::{
        CandidatePanelInput, CommentPosition, FontWeight, PanelOrientation, ResolvedImeTheme,
        ThemeCandidate, UiCapabilities,
    };

    #[test]
    fn selected_indicator_paints_only_in_the_selected_gutter() {
        let renderer = PanelRenderer::new(Arc::new(FontSet::empty()));
        let mut theme = ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.candidate.padding_x = 12.0;
        let model = theme.candidate_panel_model(
            CandidatePanelInput {
                preedit: String::new(),
                candidates: (0..2)
                    .map(|_| ThemeCandidate {
                        text: "word".into(),
                        comment: None,
                        ..ThemeCandidate::default()
                    })
                    .collect(),
                highlighted_candidate_index: 1,
                page: 0,
                is_last_page: true,
                select_keys: None,
            },
            &UiCapabilities::full_custom(),
        );
        let baseline = renderer.render(&model, 2.0, theme.clone(), 1920.0, None);
        theme.candidate.selected_indicator_color = Some(keytao_theme::RgbaColor {
            red: 20,
            green: 140,
            blue: 135,
            alpha: 255,
        });
        let marked = renderer.render(&model, 2.0, theme, 1920.0, None);
        assert_eq!(marked.hit_areas, baseline.hit_areas);
        let selected = marked.hit_areas.candidates[1];
        let mut visible = false;
        for (index, (before, after)) in baseline
            .pixels
            .chunks_exact(4)
            .zip(marked.pixels.chunks_exact(4))
            .enumerate()
        {
            if before != after {
                let x = (index % marked.width as usize) as f32;
                let y = (index / marked.width as usize) as f32;
                assert!(selected.contains(x.into(), y.into()));
                assert!(x < selected.x + 24.0);
                visible |= after == [135, 140, 20, 255];
            }
        }
        assert!(visible);
    }

    #[test]
    fn below_comments_use_their_own_line_and_fit_the_candidate_hit_area() {
        let renderer = PanelRenderer::new(Arc::new(FontSet::empty()));
        for orientation in [PanelOrientation::Horizontal, PanelOrientation::Vertical] {
            let mut theme = ResolvedImeTheme::default();
            theme.panel.orientation = orientation;
            theme.panel.shadow = false;
            let mut model = theme.candidate_panel_model(
                CandidatePanelInput {
                    preedit: String::new(),
                    candidates: vec![
                        ThemeCandidate {
                            text: "word".into(),
                            comment: Some("reverse lookup".into()),
                            ..ThemeCandidate::default()
                        },
                        ThemeCandidate {
                            text: "word".into(),
                            comment: None,
                            ..ThemeCandidate::default()
                        },
                    ],
                    highlighted_candidate_index: 0,
                    page: 0,
                    is_last_page: true,
                    select_keys: None,
                },
                &UiCapabilities::full_custom(),
            );
            let inline = renderer.render(&model, 1.0, theme.clone(), 1920.0, None);
            theme.candidate.comment_position = CommentPosition::Below;
            let stacked = renderer.render(&model, 1.0, theme.clone(), 1920.0, None);
            let first = stacked.hit_areas.candidates[0];
            let second = stacked.hit_areas.candidates[1];
            assert!(first.width < inline.hit_areas.candidates[0].width);
            assert!(first.height > inline.hit_areas.candidates[0].height);
            assert_eq!(
                stacked.hit_areas.click_at(
                    (first.x + 1.0).into(),
                    (first.y + first.height - 1.0).into()
                ),
                Some(keytao_theme::panel_hit::PanelClick::Candidate(0))
            );
            if orientation == PanelOrientation::Vertical {
                assert_eq!(second.height, inline.hit_areas.candidates[1].height);
                assert!(second.y > inline.hit_areas.candidates[1].y);
            } else {
                assert_eq!(second.height, first.height);
            }
            model.candidates[0].comment = None;
            let unannotated = renderer.render(&model, 1.0, theme, 1920.0, None);
            assert_eq!(
                unannotated.hit_areas.candidates[0].height,
                inline.hit_areas.candidates[0].height
            );
        }
    }

    #[test]
    fn multiline_candidate_text_and_comments_preserve_lines_and_hit_areas() {
        let renderer = PanelRenderer::new(
            load_font(Some("Consolas, Menlo, DejaVu Sans Mono"), None, 0)
                .expect("load a test font"),
        );
        let report = "AA\r\n\r\n  BB\nCC";
        for orientation in [PanelOrientation::Horizontal, PanelOrientation::Vertical] {
            for comment_position in [
                None,
                Some(CommentPosition::Inline),
                Some(CommentPosition::Below),
            ] {
                let mut theme = ResolvedImeTheme::default();
                theme.panel.orientation = orientation;
                theme.panel.shadow = false;
                let green = keytao_theme::RgbaColor {
                    red: 0,
                    green: 255,
                    blue: 0,
                    alpha: 255,
                };
                if let Some(position) = comment_position {
                    theme.candidate.comment_position = position;
                    theme.candidate.selected_comment_color = green;
                } else {
                    theme.candidate.selected_foreground = green;
                }
                let render = |text: &str| {
                    let candidate = if comment_position.is_some() {
                        ThemeCandidate {
                            text: "word".into(),
                            comment: Some(text.into()),
                            ..ThemeCandidate::default()
                        }
                    } else {
                        ThemeCandidate {
                            text: text.into(),
                            comment: None,
                            ..ThemeCandidate::default()
                        }
                    };
                    let model = theme.candidate_panel_model(
                        CandidatePanelInput {
                            preedit: String::new(),
                            candidates: vec![candidate],
                            highlighted_candidate_index: 0,
                            page: 0,
                            is_last_page: true,
                            select_keys: None,
                        },
                        &UiCapabilities::full_custom(),
                    );
                    renderer.render(&model, 1.0, theme.clone(), 1920.0, None)
                };
                let panel = render(report);
                let single = render("  BB");
                let rect = panel.hit_areas.candidates[0];
                assert_eq!(rect.width, single.hit_areas.candidates[0].width);
                assert!(rect.height > single.hit_areas.candidates[0].height);
                assert_eq!(
                    panel
                        .hit_areas
                        .click_at((rect.x + 1.0).into(), (rect.y + rect.height - 1.0).into(),),
                    Some(super::PanelClick::Candidate(0))
                );
                let mut bands = Vec::new();
                let mut inside_band = false;
                for (y, row) in panel
                    .pixels
                    .chunks_exact(panel.width as usize * 4)
                    .enumerate()
                {
                    if let Some(x) = row.chunks_exact(4).position(|p| p[1] > p[0] && p[1] > p[2]) {
                        if !inside_band {
                            bands.push((x, y));
                        }
                        inside_band = true;
                    } else {
                        inside_band = false;
                    }
                }
                assert_eq!(bands.len(), 3);
                assert!(bands[1].0 > bands[0].0 && bands[1].0 > bands[2].0);
                assert!(bands[1].1 - bands[0].1 > bands[2].1 - bands[1].1);
                let lf = render(&report.replace("\r\n", "\n"));
                assert_eq!(panel.pixels, lf.pixels);
                assert_eq!(panel.hit_areas, lf.hit_areas);
            }
        }
    }

    #[test]
    fn long_candidates_and_comments_respect_panel_and_screen_widths() {
        let renderer = PanelRenderer::new(Arc::new(FontSet::empty()));
        for orientation in [PanelOrientation::Horizontal, PanelOrientation::Vertical] {
            let mut theme = ResolvedImeTheme::default();
            theme.panel.orientation = orientation;
            for candidate in [
                ThemeCandidate {
                    text: "long candidate ".repeat(6),
                    comment: None,
                    ..ThemeCandidate::default()
                },
                ThemeCandidate {
                    text: "word".into(),
                    comment: Some("reverse_lookup_code ".repeat(6)),
                    ..ThemeCandidate::default()
                },
            ] {
                let model = theme.candidate_panel_model(
                    CandidatePanelInput {
                        preedit: String::new(),
                        candidates: vec![candidate],
                        highlighted_candidate_index: 0,
                        page: 0,
                        is_last_page: true,
                        select_keys: None,
                    },
                    &UiCapabilities::full_custom(),
                );
                for scale in [1.0, 2.0] {
                    let panel = renderer.render(&model, scale, theme.clone(), 1920.0, None);
                    let body_width = panel.width - 2 * panel.shadow_inset;
                    assert!(body_width > 320);
                    assert!(
                        body_width as f32
                            <= keytao_theme::DEFAULT_CANDIDATE_PANEL_MAX_WIDTH * scale
                    );
                    assert_eq!(
                        panel.pixels.len(),
                        (panel.width * panel.height * 4) as usize
                    );
                    let offset = ((panel.height / 2 * panel.width + 321) * 4) as usize;
                    assert!(panel.pixels[offset + 3] > 0);
                    let constrained = renderer.render(&model, scale, theme.clone(), 480.0, None);
                    assert_eq!(constrained.width, 480);
                }
            }
        }
    }

    #[test]
    fn horizontal_overflow_keeps_selected_neighbors_and_paging_inside_the_panel() {
        use keytao_theme::panel_hit::PanelClick;

        let renderer = PanelRenderer::new(Arc::new(FontSet::empty()));
        let mut theme = ResolvedImeTheme::default();
        theme.panel.orientation = PanelOrientation::Horizontal;
        theme.panel.shadow = false;
        let model = theme.candidate_panel_model(
            CandidatePanelInput {
                preedit: String::new(),
                candidates: (0..6)
                    .map(|i| ThemeCandidate {
                        text: format!("{i} ").repeat(90),
                        comment: None,
                        ..ThemeCandidate::default()
                    })
                    .collect(),
                highlighted_candidate_index: 3,
                page: 1,
                is_last_page: false,
                select_keys: None,
            },
            &UiCapabilities::full_custom(),
        );
        let panel = renderer.render(&model, 1.0, theme, 400.0, None);
        assert_eq!(
            renderer.ellipsize("候选词条", 20.0, 30.0, FontWeight::Regular),
            "候选…"
        );
        let areas = &panel.hit_areas;
        assert_eq!(areas.candidates.len(), 6);
        for (index, rect) in areas.candidates.iter().enumerate() {
            assert!(rect.x + rect.width <= panel.width as f32);
            if rect.width > 0.0 {
                assert_eq!(
                    areas.click_at(
                        f64::from(rect.x + rect.width * 0.5),
                        f64::from(rect.y + rect.height * 0.5),
                    ),
                    Some(PanelClick::Candidate(index)),
                );
            }
        }
        for rect in &areas.candidates[2..=4] {
            assert!(rect.width > areas.candidates[0].width);
        }
        for rect in [areas.previous_page.unwrap(), areas.next_page.unwrap()] {
            assert!(rect.x + rect.width <= panel.width as f32);
        }
    }

    #[test]
    fn candidate_hit_areas_scale_with_font_size_and_dpi_in_both_orientations() {
        let renderer = PanelRenderer::new(Arc::new(FontSet::empty()));
        let default_theme = ResolvedImeTheme::default();
        for orientation in [PanelOrientation::Horizontal, PanelOrientation::Vertical] {
            let mut theme = default_theme.clone();
            theme.panel.shadow = false;
            theme.panel.orientation = orientation;
            let model = theme.candidate_panel_model(
                CandidatePanelInput {
                    preedit: "ni".into(),
                    candidates: vec![
                        ThemeCandidate {
                            text: "one".into(),
                            comment: Some("first".into()),
                            ..ThemeCandidate::default()
                        },
                        ThemeCandidate {
                            text: "two".into(),
                            comment: Some("second".into()),
                            ..ThemeCandidate::default()
                        },
                    ],
                    highlighted_candidate_index: 0,
                    page: 1,
                    is_last_page: false,
                    select_keys: None,
                },
                &UiCapabilities::full_custom(),
            );
            // Rows and hit areas snap to whole pixels, in the baseline as well: allow one pixel
            // for the resized panel and one scaled pixel for the baseline.
            let baseline_scale = 2.0;
            let baseline = renderer.render(&model, baseline_scale, theme.clone(), 1920.0, None);
            for font_size in [10.0, 20.0, 36.0] {
                for dpi_scale in [1.0, 2.0] {
                    theme.font.size = font_size;
                    let rendered = renderer.render(&model, dpi_scale, theme.clone(), 1920.0, None);
                    let ratio = font_size / default_theme.font.size * dpi_scale / baseline_scale;
                    let original = baseline
                        .hit_areas
                        .candidates
                        .iter()
                        .chain(baseline.hit_areas.previous_page.iter())
                        .chain(baseline.hit_areas.next_page.iter());
                    let resized = rendered
                        .hit_areas
                        .candidates
                        .iter()
                        .chain(rendered.hit_areas.previous_page.iter())
                        .chain(rendered.hit_areas.next_page.iter());
                    for (rect_idx, (original, resized)) in original.zip(resized).enumerate() {
                        for (field, expected, actual) in [
                            ("x", original.x, resized.x),
                            ("y", original.y, resized.y),
                            ("width", original.width, resized.width),
                            ("height", original.height, resized.height),
                        ] {
                            let scaled = expected * ratio;
                            let diff = (actual - scaled).abs();
                            assert!(
                                diff <= 1.0 + ratio,
                                "orientation={orientation:?} font_size={font_size} dpi_scale={dpi_scale} rect={rect_idx} {field}: expected={expected} * ratio={ratio:.6} ({scaled:.3}) vs actual={actual} (diff={diff:.3})"
                            );
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn appearance_file_updates_reach_panel_pixels_without_engine_transport() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("theme.yaml");
        keytao_theme::theme_store::apply_theme(&path, "keytao.keycap").unwrap();
        let resolver = keytao_theme::ThemeResolver::with_system_scheme(
            None,
            Some(path.clone()),
            Some(keytao_theme::EffectiveColorScheme::Light),
        );
        let initial_font_size = resolver.current().font.size;
        let renderer = PanelRenderer::new(Arc::new(FontSet::empty()));
        let render = || {
            let mut theme = resolver.current();
            theme.panel.shadow = false;
            let model = theme.candidate_panel_model(
                CandidatePanelInput {
                    preedit: String::new(),
                    candidates: Vec::new(),
                    highlighted_candidate_index: 0,
                    page: 0,
                    is_last_page: true,
                    select_keys: None,
                },
                &UiCapabilities::full_custom(),
            );
            renderer.render(&model, 1.0, theme, 1920.0, None)
        };
        let rounded = render();
        keytao_theme::write_ime_ui_settings_to_path(
            &path,
            keytao_theme::UiColorScheme::Light,
            PanelOrientation::Horizontal,
            Some("#4A8DF6".into()),
            initial_font_size,
            Some(0.0),
            "#2468AC".into(),
        )
        .unwrap();
        let square = render();
        assert_eq!(
            (rounded.width, rounded.height),
            (square.width, square.height)
        );
        let pixel = |panel: &super::RenderedPanel, x: u32, y: u32| {
            let offset = ((y * panel.width + x) * 4) as usize;
            <[u8; 4]>::try_from(&panel.pixels[offset..offset + 4]).unwrap()
        };
        // An empty panel is only as wide as its padding, which caps the corner radius.
        assert_eq!(pixel(&rounded, 1, 1)[3], 0);
        assert!(pixel(&square, 1, 1)[3] > 0);
        let background = pixel(&square, square.width / 2, 3);
        assert_eq!(background[3], 0xFF);
        for (actual, channel) in background[..3].iter().zip([0xACu16, 0x68, 0x24]) {
            assert!((*actual as i32 - channel as i32).abs() <= 1);
        }
    }

    #[test]
    fn first_look_without_theme_file_uses_windows_default_and_mode_hint_follows_panel_rule() {
        let dir = tempfile::tempdir().unwrap();
        let missing = dir.path().join("theme.yaml");
        let unreadable = dir.path().join("broken.yaml");
        std::fs::write(&unreadable, ":::not valid yaml[[[").unwrap();
        let expected_id = keytao_theme::theme_store::default_theme_id(None);
        assert_eq!(expected_id, "keytao.windows");
        for scheme in [
            keytao_theme::EffectiveColorScheme::Light,
            keytao_theme::EffectiveColorScheme::Dark,
        ] {
            let compiled_dir = tempfile::tempdir().unwrap();
            let compiled = compiled_dir.path().join("theme.yaml");
            keytao_theme::theme_store::apply_theme(&compiled, expected_id).unwrap();
            let expected = keytao_theme::resolve_theme_from_paths_with_system_scheme(
                None,
                Some(&compiled),
                scheme,
            );
            for path in [&missing, &unreadable] {
                let resolver = keytao_theme::ThemeResolver::with_system_scheme(
                    None,
                    Some(path.clone()),
                    Some(scheme),
                );
                let actual = resolver.current();
                assert_eq!(actual.panel.background, expected.panel.background);
                assert_eq!(actual.candidate.selected_indicator_color, expected.candidate.selected_indicator_color);
            }
        }

        // Mode hint takes panel picture only when mode_hint_follows_panel() is true.
        let bg_dir = dir.path().join("theme-backgrounds");
        std::fs::create_dir_all(&bg_dir).unwrap();
        let mut green = tiny_skia::Pixmap::new(8, 8).unwrap();
        green.fill(tiny_skia::Color::from_rgba8(10, 230, 30, 255));
        let png = green.encode_png().unwrap();
        std::fs::write(bg_dir.join("ridge-day-panel.png"), &png).unwrap();
        std::fs::write(bg_dir.join("sky-day-panel.png"), &png).unwrap();

        let prev_env = std::env::var_os("KEYTAO_IME_THEME_PATH");
        std::env::set_var("KEYTAO_IME_THEME_PATH", &missing);
        let renderer = PanelRenderer::new(Arc::new(FontSet::empty()));

        keytao_theme::theme_store::apply_theme(&missing, "keytao.ridge").unwrap();
        let mut ridge = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&missing),
            keytao_theme::EffectiveColorScheme::Light,
        );
        ridge.mode_hint.shadow = false;
        let ridge_hint = renderer.render_mode_hint(false, 1.0, ridge.clone(), Some(""));
        let center = ((ridge_hint.height / 2 * ridge_hint.width + ridge_hint.width / 2) * 4) as usize;
        // BGRA: ridge light modeHint is cinnabar #A92C1D, NOT the bright green PNG.
        assert!(
            ridge_hint.pixels[center + 2] > 140 && ridge_hint.pixels[center + 1] < 80,
            "ridge mode hint must stay solid cinnabar, got BGRA {:?}",
            &ridge_hint.pixels[center..center + 4]
        );

        keytao_theme::theme_store::apply_theme(&missing, "keytao.sky").unwrap();
        let mut sky = keytao_theme::resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&missing),
            keytao_theme::EffectiveColorScheme::Light,
        );
        sky.mode_hint.shadow = false;
        let sky_hint = renderer.render_mode_hint(false, 1.0, sky, Some(""));
        let center = ((sky_hint.height / 2 * sky_hint.width + sky_hint.width / 2) * 4) as usize;
        assert!(
            sky_hint.pixels[center + 1] > 200 && sky_hint.pixels[center + 2] < 40,
            "sky mode hint follows panel and must draw sky-day-panel, got BGRA {:?}",
            &sky_hint.pixels[center..center + 4]
        );

        if let Some(value) = prev_env {
            std::env::set_var("KEYTAO_IME_THEME_PATH", value);
        } else {
            std::env::remove_var("KEYTAO_IME_THEME_PATH");
        }
    }

    #[test]
    fn mode_hint_uses_resolved_font_and_box_fields() {
        let renderer = PanelRenderer::new(Arc::new(FontSet::empty()));
        let mut theme = ResolvedImeTheme::default();
        theme.mode_hint.shadow = false;
        let default = renderer.render_mode_hint(false, 1.0, theme.clone(), None);
        assert_eq!(
            (default.width, default.height),
            (theme.mode_hint.width as u32, theme.mode_hint.height as u32)
        );
        theme.mode_hint.english_text = "English".into();
        theme.mode_hint.font_size = 26.0;
        theme.mode_hint.width = 96.0;
        theme.mode_hint.height = 60.0;
        for font_size in [10.0, 20.0, 36.0] {
            for dpi_scale in [1.0, 2.0] {
                theme.font.size = font_size;
                for ascii_mode in [false, true] {
                    let rendered = renderer.render_mode_hint(ascii_mode, dpi_scale, theme.clone(), None);
                    let (width, height) = (rendered.width, rendered.height);
                    let font_size = theme.mode_hint.font_size * dpi_scale;
                    let label = theme.mode_hint_model(ascii_mode).text;
                    let text_width = label.chars().count() as f32 * font_size * 0.5;
                    assert_eq!(
                        width,
                        (theme.mode_hint.width * dpi_scale)
                            .max(text_width + font_size / 3.0)
                            .ceil() as u32
                    );
                    assert_eq!(
                        height,
                        (theme.mode_hint.height * dpi_scale)
                            .max(font_size + font_size / 3.0)
                            .ceil() as u32
                    );
                }
            }
        }
    }

    #[test]
    fn candidate_panel_does_not_duplicate_inline_preedit() {
        let mut state = ImeState::empty();
        state.preedit = "f".to_owned();

        assert!(state_to_panel_input(&state, true).preedit.is_empty());
    }

    #[test]
    fn panel_shows_preedit_when_not_embedded() {
        let mut state = ImeState::empty();
        state.preedit = "ni".to_owned();
        state.cursor = 1;

        assert_eq!(state_to_panel_input(&state, false).preedit, "n|i");
    }

    #[test]
    fn preedit_caret_lands_at_end_when_cursor_past_len() {
        let mut state = ImeState::empty();
        state.preedit = "ni".to_owned();
        state.cursor = 10;

        assert_eq!(state_to_panel_input(&state, false).preedit, "ni|");
    }

    #[test]
    fn loading_only_state_leaves_preedit_empty_when_not_embedded() {
        let mut state = ImeState::empty();
        state.prediction_loading = true;

        let input = state_to_panel_input(&state, false);
        assert!(input.preedit.is_empty());
        assert!(input.candidates.is_empty());
        assert!(input.is_last_page);
    }

    #[test]
    fn ai_card_renders_above_native_panel_with_exact_hit_areas_and_no_fake_candidate() {
        let mut correction = ImeState::empty();
        correction.prediction = true;
        correction.candidates = vec![keytao_core::Candidate {
            text: "格式".into(),
            replace: Some("格试".into()),
            replace_tail: Some("格试文本".into()),
            ..keytao_core::Candidate::default()
        }];
        let correction_input = state_to_panel_input(&correction, true);
        assert_eq!(correction_input.candidates.len(), 1);
        assert_eq!(correction_input.candidates[0].comment, None);

        let renderer = PanelRenderer::new(Arc::new(FontSet::empty()));
        let mut theme = ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.panel.orientation = PanelOrientation::Horizontal;

        // 1) Composing with AI suggestions: card floats above native panel, right edges aligned.
        let mut composing = ImeState::empty();
        composing.preedit = "nihk".into();
        composing.cursor = 4;
        composing.cloud_start = Some(2);
        composing.candidates = vec![
            keytao_core::Candidate { text: "你好".into(), ..Default::default() },
            keytao_core::Candidate { text: "您好".into(), ..Default::default() },
            keytao_core::Candidate { text: "你好世界欢迎来到键道".into(), ..Default::default() },
            keytao_core::Candidate { text: "你好朋友今天过得怎么样".into(), ..Default::default() },
        ];
        let model = super::candidate_panel_model(&composing, false, &theme);
        let focus = ai_focus_from_state(&composing);
        let rendered = renderer.render_with_pointer(
            &model,
            1.0,
            &theme,
            1920.0,
            1080.0,
            Some(4),
            None,
            None,
            focus,
            None,
        );
        assert!(rendered.shows_card && rendered.shows_native && !rendered.loading_only);
        // Only clickable candidate options (2 native + 2 card) are in interactive_rects;
        // card header (sparkle/Tab/divider), gap, and empty areas pass clicks through.
        assert_eq!(rendered.interactive_rects.len(), 4);
        let n0 = rendered.hit_areas.candidates[0];
        let c2 = rendered.hit_areas.candidates[2];
        let c3 = rendered.hit_areas.candidates[3];
        // Card sits above native panel; card options are in the top box, native options below.
        assert!(c2.y + c2.height < n0.y);
        assert_eq!(
            rendered.hit_areas.click_at((c2.x + 2.0).into(), (c2.y + 2.0).into()),
            Some(super::PanelClick::Candidate(2))
        );
        assert_eq!(
            rendered.hit_areas.click_at((n0.x + 2.0).into(), (n0.y + 2.0).into()),
            Some(super::PanelClick::Candidate(0))
        );
        assert!(crate::panel_placement::point_in_boxes(
            &rendered.interactive_rects,
            (c2.x + 2.0).into(),
            (c2.y + 2.0).into(),
        ));
        assert!(crate::panel_placement::point_in_boxes(
            &rendered.interactive_rects,
            (c3.x + 2.0).into(),
            (c3.y + 2.0).into(),
        ));
        // Card header (left of first card option c2) and gap between card & native pass clicks through.
        assert!(c2.x > 10.0, "card header must sit left of first card option");
        assert_eq!(
            rendered.hit_areas.click_at(4.0, (c2.y + c2.height * 0.5).into()),
            None
        );
        assert!(!crate::panel_placement::point_in_boxes(
            &rendered.interactive_rects,
            4.0,
            (c2.y + c2.height * 0.5).into(),
        ));
        let gap_y = c2.y + c2.height + 8.0;
        assert!(!crate::panel_placement::point_in_boxes(
            &rendered.interactive_rects,
            (n0.x + 4.0).into(),
            gap_y.into(),
        ));

        // 2) Vertical native panel still keeps the AI card horizontal.
        let mut vertical_theme = theme.clone();
        vertical_theme.panel.orientation = PanelOrientation::Vertical;
        let vertical_model = super::candidate_panel_model(&composing, false, &vertical_theme);
        let vertical = renderer.render_with_pointer(
            &vertical_model,
            1.0,
            &vertical_theme,
            1920.0,
            1080.0,
            Some(4),
            None,
            None,
            focus,
            None,
        );
        assert_eq!(
            vertical.hit_areas.candidates[2].y,
            vertical.hit_areas.candidates[3].y
        );
        assert!(vertical.hit_areas.candidates[0].y < vertical.hit_areas.candidates[1].y);

        // 3) Results always win over loading (rule 6).
        let mut results_with_loading = focus;
        results_with_loading.loading = true;
        let with_loading = renderer.render_with_pointer(
            &model,
            1.0,
            &theme,
            1920.0,
            1080.0,
            Some(4),
            None,
            None,
            results_with_loading,
            None,
        );
        assert!(!with_loading.loading_only);
        assert!(with_loading.hit_areas.candidates[2].width > 0.0);

        // 4) Cloud focused dims native candidates (rule 8) and highlights card item (rule 7).
        let mut focused_state = composing.clone();
        focused_state.cloud_focused = true;
        focused_state.highlighted_candidate_index = 2;
        let focused_model = super::candidate_panel_model(&focused_state, false, &theme);
        let focused_render = renderer.render_with_pointer(
            &focused_model,
            1.0,
            &theme,
            1920.0,
            1080.0,
            Some(4),
            None,
            None,
            ai_focus_from_state(&focused_state),
            None,
        );
        assert_ne!(focused_render.pixels, rendered.pixels);

        // 5) Loading alone shows a small pill with no candidates and lets clicks pass through.
        let mut loading_only_state = ImeState::empty();
        loading_only_state.prediction = true;
        loading_only_state.prediction_loading = true;
        let loading_model = super::candidate_panel_model(&loading_only_state, true, &theme);
        let pill = renderer.render_with_pointer_and_motion(
            &loading_model,
            1.0,
            &theme,
            1920.0,
            1080.0,
            None,
            None,
            None,
            ai_focus_from_state(&loading_only_state),
            None,
            false,
        );
        assert!(pill.shows_card && !pill.shows_native && pill.loading_only);
        assert!(pill.hit_areas.candidates.is_empty());
        assert!(pill.interactive_rects.is_empty());
        assert!(!crate::panel_placement::point_in_boxes(
            &pill.interactive_rects,
            (pill.width as f64) * 0.5,
            (pill.height as f64) * 0.5,
        ));
        // Reduced motion keeps the loading sparkle static across repeated renders.
        let pill_again = renderer.render_with_pointer_and_motion(
            &loading_model,
            1.0,
            &theme,
            1920.0,
            1080.0,
            None,
            None,
            None,
            ai_focus_from_state(&loading_only_state),
            None,
            false,
        );
        assert_eq!(pill.pixels, pill_again.pixels);

        // 6) Rule 10 inline correction draws red strikethrough, vector arrow, and wraps when wide.
        let mut correction = ImeState::empty();
        correction.prediction = true;
        correction.candidates = vec![keytao_core::Candidate {
            text: "我们明天去吃饭".into(),
            replace: Some("我门明天去吃反".into()),
            replace_tail: Some("我门明天去吃反".into()),
            ..Default::default()
        }];
        let corr_model = super::candidate_panel_model(&correction, true, &theme);
        let corr = renderer.render_with_pointer(
            &corr_model,
            2.0,
            &theme,
            1920.0 * 2.0,
            1080.0 * 2.0,
            None,
            None,
            None,
            ai_focus_from_state(&correction),
            None,
        );
        assert!(corr.shows_card && !corr.shows_native);
        // Pixels are BGRA: red strikethrough has high R (px[2]) and low B (px[0]).
        let has_red_strike = corr
            .pixels
            .chunks_exact(4)
            .any(|px| px[3] > 180 && px[2] > 200 && px[0] < 100);
        assert!(has_red_strike, "correction must render red strikethrough");
        let corr_wrapped = renderer.render_with_pointer(
            &corr_model,
            2.0,
            &theme,
            90.0 * 2.0,
            1080.0 * 2.0,
            None,
            None,
            None,
            ai_focus_from_state(&correction),
            None,
        );
        assert!(
            corr_wrapped.height > corr.height,
            "narrow width must wrap correction option vertically"
        );
    }

    #[test]
    fn preedit_caret_mutes_only_its_glyph_without_moving_letters() {
        let renderer =
            PanelRenderer::new(load_font(None, None, 0).expect("load Windows candidate fonts"));
        for (background, foreground) in [
            ([252, 253, 254, 255], [22, 29, 46, 255]),
            ([36, 46, 71, 255], [242, 245, 253, 255]),
        ] {
            let fg_rgba = keytao_theme::RgbaColor {
                red: foreground[0],
                green: foreground[1],
                blue: foreground[2],
                alpha: foreground[3],
            };
            let base_caret = keytao_theme::preedit_caret_color(fg_rgba);
            let caret_rgba = keytao_theme::RgbaColor {
                alpha: crate::panel_placement::effective_appkit_alpha(base_caret.alpha),
                ..base_caret
            };
            for (text, caret_index) in [
                ("|ab", 0),
                ("a||b", 1),
                ("a||b", 2),
                ("ab|", 2),
                ("中|文", 1),
                ("a😀|b", 2),
            ] {
                let width = 200usize;
                let height = 40usize;
                let mut original = tiny_skia::Pixmap::new(width as u32, height as u32).unwrap();
                original.fill(tiny_skia::Color::from_rgba8(
                    background[0],
                    background[1],
                    background[2],
                    background[3],
                ));
                let mut muted = original.clone();
                let mut mask = original.clone();
                renderer.draw_text(
                    &mut original,
                    text,
                    4.0,
                    30.0,
                    super::bgra(fg_rgba),
                    24.0,
                    FontWeight::Regular,
                );
                renderer.draw_text_with_caret(
                    &mut muted,
                    text,
                    4.0,
                    30.0,
                    super::bgra(fg_rgba),
                    24.0,
                    FontWeight::Regular,
                    Some((caret_index, super::bgra(caret_rgba))),
                );
                let prefix: String = text.chars().take(caret_index).collect();
                let caret_x0 = 4.0 + renderer.text_width(&prefix, 24.0, FontWeight::Regular);
                let pipe_adv = renderer.char_advance('|', 24.0, FontWeight::Regular);
                let (cx, cy, cw, ch) =
                    crate::panel_placement::preedit_caret_rect(caret_x0, pipe_adv, 30.0, 24.0);
                renderer.draw_text(
                    &mut mask,
                    "|",
                    caret_x0,
                    30.0,
                    super::bgra(fg_rgba),
                    24.0,
                    FontWeight::Regular,
                );
                let cx0 = cx.floor().max(0.0) as usize;
                let cx1 = (cx + cw).ceil().min(width as f32) as usize;
                let cy0 = cy.floor().max(0.0) as usize;
                let cy1 = (cy + ch).ceil().min(height as f32) as usize;
                for y in 0..height {
                    for x in 0..width {
                        let off = (y * width + x) * 4;
                        let orig_px = &original.data()[off..off + 4];
                        let mut_px = &muted.data()[off..off + 4];
                        let mask_px = &mask.data()[off..off + 4];
                        let in_bar = x >= cx0 && x < cx1 && y >= cy0 && y < cy1;
                        assert_eq!(orig_px[3], mut_px[3]);
                        if mask_px == background && !in_bar {
                            assert_eq!(
                                orig_px, mut_px,
                                "letters moved or changed color at ({x},{y}): {text}"
                            );
                        }
                    }
                }
                let mid_x = (cx + cw * 0.5).floor() as usize;
                let mid_y = (cy + ch * 0.5).floor() as usize;
                let mid_off = (mid_y * width + mid_x) * 4;
                let center_px = &muted.data()[mid_off..mid_off + 4];
                for channel in 0..3 {
                    let expected = super::lerp(
                        background[channel],
                        foreground[channel],
                        caret_rgba.alpha as f32 / 255.0,
                    );
                    assert!(
                        (center_px[channel] as i16 - expected as i16).abs() <= 1,
                        "caret center channel {channel} mismatch for {text}: got {}, want {expected}",
                        center_px[channel]
                    );
                }
            }
        }
    }

    #[test]
    fn windows_system_fonts_cover_common_emoji_and_symbols() {
        let fonts = load_font(None, None, 0).expect("load Windows candidate fonts");
        let renderer = PanelRenderer::new(fonts);

        for ch in ['🚫', '😀', '⚠', '♥'] {
            let (metrics, bitmap) = renderer
                .rasterize_char(ch, 24.0, FontWeight::Regular)
                .unwrap_or_else(|| panic!("missing visible glyph for {ch}"));
            assert!(metrics.width > 0 && metrics.height > 0);
            assert!(bitmap.iter().any(|alpha| *alpha != 0));
        }
    }

    #[test]
    fn theme_family_selects_its_collection_face_and_shares_default_fallbacks() {
        let defaults = load_font(None, None, 0).expect("load Windows candidate fonts");
        let database = super::font_database();
        let mut checked = 0;
        for family in ["SimSun", "宋体", "NSimSun", "新宋体", "SimHei", "黑体"] {
            let Some(id) = database.query(&fontdb::Query {
                families: &[fontdb::Family::Name(family)],
                ..Default::default()
            }) else {
                continue;
            };
            let (source, index) = database.face_source(id).expect("selected face source");
            let fontdb::Source::File(path) = source else {
                panic!("system face without a file: {family}");
            };
            assert!(super::is_system_font(&path), "{}", path.display());
            let expected = super::read_font(&path)
                .and_then(|data| super::OutlineFont::new(data, index))
                .expect("load selected Windows face");
            assert!(super::has_visible_sample(&expected, &['中', '候']));
            let requested = format!("Missing KeyTao Font, {family}");
            let selected = load_font(Some(&requested), None, 0).expect("load theme font family");
            assert_eq!(selected.key.family, requested);
            assert_eq!(selected.fonts.len(), defaults.fonts.len() + 1);
            assert_eq!(
                selected.fonts[0].rasterize('中', 24.0),
                expected.rasterize('中', 24.0)
            );
            for (selected, default) in selected.fonts[1..].iter().zip(&defaults.fonts) {
                assert!(Arc::ptr_eq(selected, default));
            }
            checked += 1;
        }
        assert!(checked > 0, "no Windows CJK test family installed");
        let missing =
            load_font(Some("Missing KeyTao Font"), None, 0).expect("fallback to default fonts");
        assert_eq!(missing.fonts.len(), defaults.fonts.len());
        for (missing, default) in missing.fonts.iter().zip(&defaults.fonts) {
            assert!(Arc::ptr_eq(missing, default));
        }
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn directwrite_family_and_weight_selection_matches_fontdb() {
        let database = super::font_database();
        let weights = [100u16, 200, 300, 400, 500, 600, 700, 800, 900];
        let mut checked = 0usize;
        let mut diffs = Vec::new();
        for family in [
            "Microsoft YaHei",
            "Microsoft YaHei UI",
            "Segoe UI",
            "SimSun",
            "宋体",
            "NSimSun",
            "新宋体",
            "SimHei",
            "黑体",
            "Consolas",
            "Courier New",
            "Arial",
        ] {
            for &weight in &weights {
                let expected = database
                    .query(&fontdb::Query {
                        families: &[fontdb::Family::Name(family)],
                        weight: fontdb::Weight(weight),
                        stretch: fontdb::Stretch::Normal,
                        style: fontdb::Style::Normal,
                    })
                    .and_then(|id| match database.face_source(id)? {
                        (fontdb::Source::File(path), idx) => Some((path, idx)),
                        _ => None,
                    });
                let actual = keytao_theme::font_resolution::find_system_font_file(family, weight);
                checked += 1;
                let same = match (&expected, &actual) {
                    (None, None) => true,
                    (Some((ep, ei)), Some((ap, ai))) => {
                        ei == ai && ep.as_os_str().eq_ignore_ascii_case(ap.as_os_str())
                    }
                    _ => false,
                };
                if !same {
                    diffs.push((family, weight, expected, actual));
                }
            }
        }
        assert!(checked > 0);
        assert!(
            diffs.is_empty(),
            "DirectWrite vs fontdb mismatches ({}/{checked}): {diffs:?}",
            diffs.len()
        );
    }

    #[cfg(target_os = "windows")]
    #[test]
    fn directwrite_theme_resolution_matches_fontdb_for_all_installed_families() {
        use std::collections::BTreeSet;
        let database = super::font_database();
        let all_families: Vec<String> = database
            .faces()
            .flat_map(|face| face.families.iter())
            .map(|(name, _)| name.clone())
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect();
        let dir = tempfile::tempdir().unwrap();
        let theme_path = dir.path().join("theme.yaml");
        let mut diffs = Vec::new();
        for family in &all_families {
            if family.starts_with('.') || family.contains(',') {
                continue;
            }
            let expected = all_families
                .iter()
                .find(|candidate| candidate.eq_ignore_ascii_case(family))
                .cloned();
            std::fs::write(
                &theme_path,
                format!(
                    "font:\n  family: {}\n",
                    serde_yaml::to_string(family).unwrap().trim()
                ),
            )
            .unwrap();
            let resolved = keytao_theme::resolve_theme_from_paths_with_system_scheme(
                None,
                Some(&theme_path),
                keytao_theme::EffectiveColorScheme::Light,
            );
            if resolved.font.effective_family != expected {
                diffs.push((family.clone(), expected, resolved.font.effective_family));
            }
        }
        eprintln!(
            "windows_font_parity_table: faces={} families={} diffs={}",
            database.len(),
            all_families.len(),
            diffs.len()
        );
        assert!(
            diffs.is_empty(),
            "Windows DirectWrite theme resolution diffs ({}/{}): {:?}",
            diffs.len(),
            all_families.len(),
            &diffs[..diffs.len().min(20)]
        );
    }

    #[test]
    fn unshaped_emoji_components_do_not_consume_layout_width() {
        for ch in [
            '\u{fe0e}',
            '\u{fe0f}',
            '\u{200d}',
            '\u{1f3fb}',
            '\u{1f3fc}',
            '\u{1f3fd}',
            '\u{1f3fe}',
            '\u{1f3ff}',
        ] {
            assert!(is_zero_width_emoji_component(ch));
        }
        assert!(!is_zero_width_emoji_component('👍'));
    }

    fn sfnt_checksum(data: &[u8]) -> u32 {
        data.chunks(4).fold(0u32, |sum, chunk| {
            let mut word = [0u8; 4];
            word[..chunk.len()].copy_from_slice(chunk);
            sum.wrapping_add(u32::from_be_bytes(word))
        })
    }

    fn build_test_name_table(family: &str) -> Vec<u8> {
        let ps_name: String = family
            .chars()
            .filter(|ch| ch.is_ascii_alphanumeric() || *ch == '-')
            .collect();
        let records = [
            (1u16, family),
            (2u16, "Regular"),
            (4u16, family),
            (6u16, ps_name.as_str()),
        ];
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
        table.extend_from_slice(&0u16.to_be_bytes());
        table.extend_from_slice(&(entries.len() as u16).to_be_bytes());
        table.extend_from_slice(&(header_len as u16).to_be_bytes());
        for (name_id, len, offset) in entries {
            table.extend_from_slice(&3u16.to_be_bytes());
            table.extend_from_slice(&1u16.to_be_bytes());
            table.extend_from_slice(&0x0409u16.to_be_bytes());
            table.extend_from_slice(&name_id.to_be_bytes());
            table.extend_from_slice(&len.to_be_bytes());
            table.extend_from_slice(&offset.to_be_bytes());
        }
        table.extend_from_slice(&string_data);
        table
    }

    fn build_test_ttf_tables(
        family: &str,
        advance: u16,
        x_min: i16,
        x_max: i16,
    ) -> Vec<([u8; 4], Vec<u8>)> {
        let mut os2 = vec![0u8; 96];
        os2[0..2].copy_from_slice(&4u16.to_be_bytes());
        os2[4..6].copy_from_slice(&400u16.to_be_bytes());
        os2[6..8].copy_from_slice(&5u16.to_be_bytes());
        os2[62..64].copy_from_slice(&0x0040u16.to_be_bytes());
        os2[64..66].copy_from_slice(&0x0031u16.to_be_bytes());
        os2[66..68].copy_from_slice(&0x0062u16.to_be_bytes());
        os2[68..70].copy_from_slice(&800i16.to_be_bytes());
        os2[70..72].copy_from_slice(&(-200i16).to_be_bytes());
        os2[74..76].copy_from_slice(&800u16.to_be_bytes());
        os2[76..78].copy_from_slice(&200u16.to_be_bytes());

        // Map '1', 'A', 'T', 'a', 'b' -> glyph 1 (deliberately omitting CJK).
        let chars: &[u16] = &[0x0031, 0x0041, 0x0054, 0x0061, 0x0062];
        let seg_count = (chars.len() + 1) as u16;
        let seg_count_x2 = seg_count * 2;
        let entry_selector = (seg_count as u32).ilog2() as u16;
        let search_range = 2 * (1u16 << entry_selector);
        let range_shift = seg_count_x2 - search_range;
        let sub_len = 16 + seg_count_x2 * 4;

        let mut cmap = Vec::new();
        cmap.extend_from_slice(&0u16.to_be_bytes());
        cmap.extend_from_slice(&1u16.to_be_bytes());
        cmap.extend_from_slice(&3u16.to_be_bytes());
        cmap.extend_from_slice(&1u16.to_be_bytes());
        cmap.extend_from_slice(&12u32.to_be_bytes());
        cmap.extend_from_slice(&4u16.to_be_bytes());
        cmap.extend_from_slice(&sub_len.to_be_bytes());
        cmap.extend_from_slice(&0u16.to_be_bytes());
        cmap.extend_from_slice(&seg_count_x2.to_be_bytes());
        cmap.extend_from_slice(&search_range.to_be_bytes());
        cmap.extend_from_slice(&entry_selector.to_be_bytes());
        cmap.extend_from_slice(&range_shift.to_be_bytes());
        for &code in chars {
            cmap.extend_from_slice(&code.to_be_bytes());
        }
        cmap.extend_from_slice(&0xFFFFu16.to_be_bytes());
        cmap.extend_from_slice(&0u16.to_be_bytes());
        for &code in chars {
            cmap.extend_from_slice(&code.to_be_bytes());
        }
        cmap.extend_from_slice(&0xFFFFu16.to_be_bytes());
        for &code in chars {
            let delta = 1i16.wrapping_sub(code as i16);
            cmap.extend_from_slice(&delta.to_be_bytes());
        }
        cmap.extend_from_slice(&1i16.to_be_bytes());
        for _ in 0..seg_count {
            cmap.extend_from_slice(&0u16.to_be_bytes());
        }

        // Solid clockwise rectangle (x_min, 0) -> (x_min, 700) -> (x_max, 700) -> (x_max, 0).
        let mut glyf = Vec::new();
        glyf.extend_from_slice(&1i16.to_be_bytes());
        glyf.extend_from_slice(&x_min.to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&x_max.to_be_bytes());
        glyf.extend_from_slice(&700i16.to_be_bytes());
        glyf.extend_from_slice(&3u16.to_be_bytes());
        glyf.extend_from_slice(&0u16.to_be_bytes());
        glyf.extend_from_slice(&[0x01, 0x01, 0x01, 0x01]);
        glyf.extend_from_slice(&x_min.to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&(x_max - x_min).to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&700i16.to_be_bytes());
        glyf.extend_from_slice(&0i16.to_be_bytes());
        glyf.extend_from_slice(&(-700i16).to_be_bytes());
        while glyf.len() % 4 != 0 {
            glyf.push(0);
        }

        let mut loca = Vec::new();
        loca.extend_from_slice(&0u16.to_be_bytes());
        loca.extend_from_slice(&0u16.to_be_bytes());
        loca.extend_from_slice(&((glyf.len() / 2) as u16).to_be_bytes());

        let mut head = vec![0u8; 54];
        head[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        head[12..16].copy_from_slice(&0x5F0F_3CF5u32.to_be_bytes());
        head[16..18].copy_from_slice(&0x000Bu16.to_be_bytes());
        head[18..20].copy_from_slice(&1000u16.to_be_bytes());
        head[36..38].copy_from_slice(&x_min.to_be_bytes());
        head[38..40].copy_from_slice(&0i16.to_be_bytes());
        head[40..42].copy_from_slice(&x_max.to_be_bytes());
        head[42..44].copy_from_slice(&700i16.to_be_bytes());
        head[46..48].copy_from_slice(&8u16.to_be_bytes());
        head[48..50].copy_from_slice(&2i16.to_be_bytes());
        head[50..52].copy_from_slice(&0i16.to_be_bytes());

        let mut hhea = vec![0u8; 36];
        hhea[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        hhea[4..6].copy_from_slice(&800i16.to_be_bytes());
        hhea[6..8].copy_from_slice(&(-200i16).to_be_bytes());
        hhea[10..12].copy_from_slice(&advance.max(500).to_be_bytes());
        hhea[34..36].copy_from_slice(&2u16.to_be_bytes());

        let mut hmtx = Vec::new();
        hmtx.extend_from_slice(&500u16.to_be_bytes());
        hmtx.extend_from_slice(&0i16.to_be_bytes());
        hmtx.extend_from_slice(&advance.to_be_bytes());
        hmtx.extend_from_slice(&x_min.to_be_bytes());

        let mut maxp = vec![0u8; 32];
        maxp[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        maxp[4..6].copy_from_slice(&2u16.to_be_bytes());
        maxp[6..8].copy_from_slice(&4u16.to_be_bytes());
        maxp[8..10].copy_from_slice(&1u16.to_be_bytes());

        let mut post = vec![0u8; 32];
        post[0..4].copy_from_slice(&0x0003_0000u32.to_be_bytes());

        let mut tables = vec![
            (*b"OS/2", os2),
            (*b"cmap", cmap),
            (*b"glyf", glyf),
            (*b"head", head),
            (*b"hhea", hhea),
            (*b"hmtx", hmtx),
            (*b"loca", loca),
            (*b"maxp", maxp),
            (*b"name", build_test_name_table(family)),
            (*b"post", post),
        ];
        tables.sort_by_key(|(tag, _)| *tag);
        tables
    }

    fn write_sfnt_directory(
        out: &mut Vec<u8>,
        tables: &[([u8; 4], Vec<u8>)],
        table_offsets: &[u32],
    ) {
        let num_tables = tables.len() as u16;
        let entry_selector = (num_tables as u32).ilog2() as u16;
        let search_range = 16 * (1u16 << entry_selector);
        let range_shift = num_tables * 16 - search_range;
        out.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        out.extend_from_slice(&num_tables.to_be_bytes());
        out.extend_from_slice(&search_range.to_be_bytes());
        out.extend_from_slice(&entry_selector.to_be_bytes());
        out.extend_from_slice(&range_shift.to_be_bytes());
        for ((tag, data), &offset) in tables.iter().zip(table_offsets) {
            out.extend_from_slice(tag);
            out.extend_from_slice(&sfnt_checksum(data).to_be_bytes());
            out.extend_from_slice(&offset.to_be_bytes());
            out.extend_from_slice(&(data.len() as u32).to_be_bytes());
        }
    }

    fn build_test_ttf(family: &str, advance: u16, x_min: i16, x_max: i16) -> Vec<u8> {
        let tables = build_test_ttf_tables(family, advance, x_min, x_max);
        let mut offset = (12 + tables.len() * 16) as u32;
        let mut offsets = Vec::with_capacity(tables.len());
        for (_, data) in &tables {
            offsets.push(offset);
            offset += ((data.len() + 3) & !3) as u32;
        }
        let mut out = Vec::with_capacity(offset as usize);
        write_sfnt_directory(&mut out, &tables, &offsets);
        for (_, data) in &tables {
            out.extend_from_slice(data);
            while out.len() % 4 != 0 {
                out.push(0);
            }
        }
        out
    }

    fn build_test_ttc(faces: &[(&str, u16, i16, i16)]) -> Vec<u8> {
        let table_sets: Vec<_> = faces
            .iter()
            .map(|&(family, advance, x_min, x_max)| {
                build_test_ttf_tables(family, advance, x_min, x_max)
            })
            .collect();
        let header_len = 12 + table_sets.len() * 4;
        let mut dir_offsets = Vec::with_capacity(table_sets.len());
        let mut cursor = header_len as u32;
        for tables in &table_sets {
            dir_offsets.push(cursor);
            cursor += (12 + tables.len() * 16) as u32;
        }
        let mut all_table_offsets = Vec::with_capacity(table_sets.len());
        for tables in &table_sets {
            let mut offsets = Vec::with_capacity(tables.len());
            for (_, data) in tables {
                offsets.push(cursor);
                cursor += ((data.len() + 3) & !3) as u32;
            }
            all_table_offsets.push(offsets);
        }
        let mut out = Vec::with_capacity(cursor as usize);
        out.extend_from_slice(b"ttcf");
        out.extend_from_slice(&1u16.to_be_bytes());
        out.extend_from_slice(&0u16.to_be_bytes());
        out.extend_from_slice(&(table_sets.len() as u32).to_be_bytes());
        for &dir_offset in &dir_offsets {
            out.extend_from_slice(&dir_offset.to_be_bytes());
        }
        for (tables, offsets) in table_sets.iter().zip(&all_table_offsets) {
            write_sfnt_directory(&mut out, tables, offsets);
        }
        for tables in &table_sets {
            for (_, data) in tables {
                out.extend_from_slice(data);
                while out.len() % 4 != 0 {
                    out.push(0);
                }
            }
        }
        out
    }

    #[test]
    fn imported_font_draws_unregistered_family_and_falls_back_for_missing_glyphs() {
        let dir = tempfile::tempdir().expect("create temp font dir");
        let narrow_path = dir.path().join("narrow.ttf");
        let wide_path = dir.path().join("wide.ttf");
        let ttc_path = dir.path().join("pair.ttc");
        std::fs::write(
            &narrow_path,
            build_test_ttf("KeyTaoUnregisteredTestFont", 360, 40, 220),
        )
        .expect("write narrow font");
        std::fs::write(
            &wide_path,
            build_test_ttf("KeyTaoUnregisteredTestFont", 920, 20, 880),
        )
        .expect("write wide font");
        std::fs::write(
            &ttc_path,
            build_test_ttc(&[
                ("KeyTaoUnregisteredTestFont", 360, 40, 220),
                ("KeyTaoUnregisteredTestFont", 920, 20, 880),
            ]),
        )
        .expect("write ttc font");

        let defaults = load_font(None, None, 0).expect("load default Windows fonts");
        let narrow = load_font(
            Some("KeyTaoUnregisteredTestFont"),
            narrow_path.to_str(),
            0,
        )
        .expect("load narrow imported font");
        let wide = load_font(Some("KeyTaoUnregisteredTestFont"), wide_path.to_str(), 0)
            .expect("load wide imported font");

        // Unregistered family is drawn from the imported file, and changing only
        // the file changes the drawn glyph.
        let narrow_a = narrow.rasterize('A', 24.0).expect("narrow A");
        let wide_a = wide.rasterize('A', 24.0).expect("wide A");
        let default_a = defaults.rasterize('A', 24.0).expect("default A");
        assert_ne!(narrow_a, wide_a);
        assert_ne!(narrow_a, default_a);
        assert!(wide_a.0.advance_width > narrow_a.0.advance_width);

        // Missing CJK glyphs still come from the default fallback faces.
        assert_eq!(narrow.rasterize('中', 24.0), defaults.rasterize('中', 24.0));

        // Collection index is part of the cache key and selects the right face.
        let ttc_0 = load_font(Some("KeyTaoUnregisteredTestFont"), ttc_path.to_str(), 0)
            .expect("load ttc index 0");
        let ttc_1 = load_font(Some("KeyTaoUnregisteredTestFont"), ttc_path.to_str(), 1)
            .expect("load ttc index 1");
        assert_eq!(ttc_0.rasterize('A', 24.0), Some(narrow_a.clone()));
        assert_eq!(ttc_1.rasterize('A', 24.0), Some(wide_a.clone()));

        // Digits, preedit, comments, cloud bar (replace + Tab keycap), and mode hint
        // all reflect the active imported font.
        let mut theme = ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.mode_hint.shadow = false;
        theme.mode_hint.english_text = "A".into();
        let mut state = ImeState::empty();
        state.preedit = "ab".into();
        state.cloud_start = Some(0);
        state.candidates = vec![keytao_core::Candidate {
            text: "A中".into(),
            comment: None,
            replace: Some("a".into()),
            ..keytao_core::Candidate::default()
        }];
        let model = super::candidate_panel_model(&state, false, &theme);
        let focus = ai_focus_from_state(&state);
        let narrow_renderer = PanelRenderer::new(narrow);
        let wide_renderer = PanelRenderer::new(wide);
        let narrow_panel = narrow_renderer.render_with_pointer(
            &model, 1.0, &theme, 1920.0, 1080.0, None, None, None, focus, None,
        );
        let wide_panel = wide_renderer.render_with_pointer(
            &model, 1.0, &theme, 1920.0, 1080.0, None, None, None, focus, None,
        );
        assert_ne!(narrow_panel.pixels, wide_panel.pixels);
        assert!(wide_panel.width > narrow_panel.width);

        let narrow_hint = narrow_renderer.render_mode_hint(true, 1.0, theme.clone(), None);
        let wide_hint = wide_renderer.render_mode_hint(true, 1.0, theme, None);
        assert_ne!(narrow_hint.pixels, wide_hint.pixels);

        let _ = load_font(None, None, 0);
    }

    #[test]
    fn imported_font_mapping_blocks_write_allows_rename_and_drops_handle_on_clear() {
        let dir = tempfile::tempdir().expect("create temp font dir");
        let path = dir.path().join("in-use.ttf");
        let renamed = dir.path().join(".trash-in-use.ttf");
        std::fs::write(
            &path,
            build_test_ttf("KeyTaoRenameableFont", 480, 40, 400),
        )
        .expect("write font");

        let loaded = load_font(Some("KeyTaoRenameableFont"), path.to_str(), 0)
            .expect("load mapped imported font");
        assert!(loaded.imported_loaded());
        // No FILE_SHARE_WRITE: another writer cannot mutate a mapped font in place.
        assert!(
            std::fs::OpenOptions::new().write(true).open(&path).is_err(),
            "mapped imported font must not allow concurrent write sharing"
        );
        // FILE_SHARE_DELETE allows the App to rename a mapped font to .trash-*.
        std::fs::rename(&path, &renamed).expect("rename mapped imported font");

        // Clearing the cache + dropping local references releases every handle immediately.
        clear_font_cache();
        drop(loaded);
        std::fs::remove_file(&renamed).expect("delete unmapped font after leaving it");
    }

    #[test]
    fn missing_and_broken_imported_files_fall_back_and_retry_when_good_file_arrives() {
        let dir = tempfile::tempdir().expect("create temp font dir");
        let missing = dir.path().join("missing.ttf");
        let empty = dir.path().join("empty.ttf");
        let garbage = dir.path().join("garbage.ttf");
        let truncated = dir.path().join("truncated.ttf");
        let valid = dir.path().join("valid.ttf");
        let valid_bytes = build_test_ttf("KeyTaoValidForBadIndex", 500, 40, 420);
        std::fs::write(&empty, b"").expect("write empty");
        std::fs::write(&garbage, b"not a valid sfnt font file").expect("write garbage");
        std::fs::write(&truncated, &valid_bytes[..64]).expect("write truncated");
        std::fs::write(&valid, &valid_bytes).expect("write valid");

        let defaults = load_font(None, None, 0).expect("load default Windows fonts");
        let default_renderer = PanelRenderer::new(Arc::clone(&defaults));
        let mut theme = ResolvedImeTheme::default();
        theme.panel.shadow = false;
        let mut state = ImeState::empty();
        state.preedit = "ab".into();
        state.candidates = vec![keytao_core::Candidate {
            text: "A中".into(),
            comment: Some("ab".into()),
            ..keytao_core::Candidate::default()
        }];
        let model = super::candidate_panel_model(&state, false, &theme);
        let baseline = default_renderer.render(&model, 1.0, theme.clone(), 1920.0, None);

        for (path, index) in [
            (&missing, 0),
            (&empty, 0),
            (&garbage, 0),
            (&truncated, 0),
            (&valid, 99),
        ] {
            let fallback = load_font(Some("KeyTaoUnregisteredTestFont"), path.to_str(), index)
                .expect("fall back to default fonts");
            assert!(!fallback.imported_loaded());
            let renderer = PanelRenderer::new(Arc::clone(&fallback));
            assert!(renderer.matches_font(
                Some("KeyTaoUnregisteredTestFont"),
                path.to_str(),
                index
            ));
            let rendered = renderer.render(&model, 1.0, theme.clone(), 1920.0, None);
            assert_eq!(rendered.pixels, baseline.pixels);
        }

        // Failed load is NOT cached as a success: writing a valid font to the SAME path
        // lets the next load_font pick it up immediately.
        let repaired = dir.path().join("repaired.ttf");
        let failed = load_font(Some("KeyTaoRepairedFont"), repaired.to_str(), 0)
            .expect("fallback on missing path");
        assert!(!failed.imported_loaded());
        std::fs::write(
            &repaired,
            build_test_ttf("KeyTaoRepairedFont", 920, 20, 880),
        )
        .expect("write repaired font at same path");
        let recovered = load_font(Some("KeyTaoRepairedFont"), repaired.to_str(), 0)
            .expect("load good file at same path");
        assert!(recovered.imported_loaded());
        assert_ne!(
            recovered.rasterize('A', 24.0),
            defaults.rasterize('A', 24.0)
        );
        clear_font_cache();
        drop(recovered);
        std::fs::remove_file(&repaired).expect("no handle open after clearing cache");

        // Without an imported file, pixels stay identical to the baseline.
        let plain = load_font(None, None, 0).expect("plain default fonts");
        let plain_rendered =
            PanelRenderer::new(plain).render(&model, 1.0, theme, 1920.0, None);
        assert_eq!(plain_rendered.pixels, baseline.pixels);
    }

    #[test]
    fn hostile_extreme_metrics_and_composite_bomb_fall_back_with_bounded_pixmaps() {
        let dir = tempfile::tempdir().expect("create temp font dir");
        // Hostile extreme-metrics font: units_per_em=16, advance=65535 (~98,302 px at 24px).
        let mut head = vec![0u8; 54];
        head[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        head[12..16].copy_from_slice(&0x5F0F_3CF5u32.to_be_bytes());
        head[16..18].copy_from_slice(&0x000Bu16.to_be_bytes());
        head[18..20].copy_from_slice(&16u16.to_be_bytes());
        head[40..42].copy_from_slice(&12i16.to_be_bytes());
        head[42..44].copy_from_slice(&12i16.to_be_bytes());
        head[46..48].copy_from_slice(&8u16.to_be_bytes());
        head[48..50].copy_from_slice(&2i16.to_be_bytes());

        let mut hhea = vec![0u8; 36];
        hhea[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        hhea[4..6].copy_from_slice(&16i16.to_be_bytes());
        hhea[6..8].copy_from_slice(&(-4i16).to_be_bytes());
        hhea[10..12].copy_from_slice(&65535u16.to_be_bytes());
        hhea[34..36].copy_from_slice(&2u16.to_be_bytes());

        let mut hmtx = Vec::new();
        hmtx.extend_from_slice(&16u16.to_be_bytes());
        hmtx.extend_from_slice(&0i16.to_be_bytes());
        hmtx.extend_from_slice(&65535u16.to_be_bytes());
        hmtx.extend_from_slice(&0i16.to_be_bytes());

        let mut tables = build_test_ttf_tables("KeyTaoHostileMetrics", 65535, 0, 12);
        for (tag, data) in &mut tables {
            match &*tag {
                b"head" => *data = head.clone(),
                b"hhea" => *data = hhea.clone(),
                b"hmtx" => *data = hmtx.clone(),
                _ => {}
            }
        }
        let mut offset = (12 + tables.len() * 16) as u32;
        let mut offsets = Vec::with_capacity(tables.len());
        for (_, data) in &tables {
            offsets.push(offset);
            offset += ((data.len() + 3) & !3) as u32;
        }
        let mut hostile_bytes = Vec::with_capacity(offset as usize);
        write_sfnt_directory(&mut hostile_bytes, &tables, &offsets);
        for (_, data) in &tables {
            hostile_bytes.extend_from_slice(data);
            while hostile_bytes.len() % 4 != 0 {
                hostile_bytes.push(0);
            }
        }
        let hostile_path = dir.path().join("hostile-metrics.ttf");
        std::fs::write(&hostile_path, &hostile_bytes).expect("write hostile metrics font");

        let defaults = load_font(None, None, 0).expect("default fonts");
        let loaded = load_font(Some("KeyTaoHostileMetrics"), hostile_path.to_str(), 0)
            .expect("load hostile font");
        // Hostile advance (> 8x font size) counts as missing in imported face -> falls back.
        assert_eq!(loaded.rasterize('A', 24.0), defaults.rasterize('A', 24.0));

        let renderer = PanelRenderer::new(loaded);
        let mut theme = ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.mode_hint.shadow = false;
        theme.mode_hint.english_text = "A".repeat(40);
        let hint = renderer.render_mode_hint(true, 1.0, theme.clone(), None);
        assert!(hint.width > 0 && hint.width <= super::MAX_PIXMAP_WIDTH);
        assert!(hint.height > 0 && hint.height <= super::MAX_PIXMAP_HEIGHT);

        let clamped = super::clamp_pixmap_size(999_999.0, f32::INFINITY, 1920.0, 1080.0);
        assert_eq!(clamped, (1920, 1));
        clear_font_cache();
        drop(renderer);
        std::fs::remove_file(&hostile_path).expect("delete hostile font after clear");
    }

    #[test]
    fn theme_weight_selects_real_faces_lazily_and_arrows_use_regular_1_3x() {
        clear_font_cache();
        let fonts = load_font_with_weight(None, None, 0, FontWeight::SemiBold)
            .expect("load default Windows fonts at SemiBold");
        assert_eq!(fonts.loaded_weight_count(), 1);
        let renderer = PanelRenderer::new(Arc::clone(&fonts));

        let mut theme = ResolvedImeTheme::default();
        theme.panel.shadow = false;
        theme.font.weight = FontWeight::SemiBold;
        let single_page = theme.candidate_panel_model(
            CandidatePanelInput {
                preedit: "nihk".into(),
                candidates: vec![ThemeCandidate {
                    text: "你好".into(),
                    ..ThemeCandidate::default()
                }],
                highlighted_candidate_index: 0,
                page: 0,
                is_last_page: true,
                select_keys: None,
            },
            &UiCapabilities::full_custom(),
        );
        let semi_panel = renderer.render(&single_page, 1.0, theme.clone(), 1920.0, None);
        // No arrows or corrections: only the initial theme weight is loaded.
        assert_eq!(fonts.loaded_weight_count(), 1);

        // Regular theme weight renders thinner glyphs than SemiBold on default Windows fonts.
        let mut regular_theme = theme.clone();
        regular_theme.font.weight = FontWeight::Regular;
        let regular_panel = renderer.render(&single_page, 1.0, regular_theme, 1920.0, None);
        assert_eq!(fonts.loaded_weight_count(), 2);
        assert_ne!(semi_panel.pixels, regular_panel.pixels);

        let ink = |weight: FontWeight| -> u64 {
            fonts
                .rasterize_weighted('好', 28.0, weight)
                .expect("glyph")
                .1
                .iter()
                .map(|&a| u64::from(a))
                .sum()
        };
        assert!(ink(FontWeight::Light) < ink(FontWeight::Regular));
        assert!(ink(FontWeight::Regular) < ink(FontWeight::Medium));
        assert!(ink(FontWeight::Medium) < ink(FontWeight::SemiBold));
        assert_eq!(fonts.loaded_weight_count(), 4);

        // Page arrows use 1.3x text size, regular weight, and button >= arrow height.
        let mut paged_theme = theme.clone();
        paged_theme.navigation.button_size = 10.0;
        let paged = paged_theme.candidate_panel_model(
            CandidatePanelInput {
                preedit: String::new(),
                candidates: vec![ThemeCandidate {
                    text: "你好".into(),
                    ..ThemeCandidate::default()
                }],
                highlighted_candidate_index: 0,
                page: 1,
                is_last_page: false,
                select_keys: None,
            },
            &UiCapabilities::full_custom(),
        );
        let paged_panel = renderer.render(&paged, 1.0, paged_theme.clone(), 1920.0, None);
        let prev = paged_panel.hit_areas.previous_page.expect("prev arrow");
        let next = paged_panel.hit_areas.next_page.expect("next arrow");
        let expected_arrow_h = paged_theme.font.size * 1.3;
        assert!(
            prev.height >= expected_arrow_h.floor(),
            "arrow button {} < arrow height {}",
            prev.height,
            expected_arrow_h
        );
        assert_eq!(prev.width, next.width);
        assert_eq!(prev.height, next.height);
        clear_font_cache();
    }

    #[test]
    fn imported_ttc_selects_matching_weight_face_without_embolden() {
        let dir = tempfile::tempdir().expect("create temp font dir");
        let mut reg_tables = build_test_ttf_tables("KeyTaoWeightedCol", 360, 40, 220);
        let mut bold_tables = build_test_ttf_tables("KeyTaoWeightedCol", 820, 20, 780);
        for (tag, data) in &mut bold_tables {
            if tag == b"OS/2" {
                data[4..6].copy_from_slice(&700u16.to_be_bytes());
                data[62..64].copy_from_slice(&0x0020u16.to_be_bytes());
            }
        }
        // Pack both faces into a TTC.
        let table_sets = [reg_tables.split_off(0), bold_tables];
        let header_len = 12 + table_sets.len() * 4;
        let mut dir_offsets = Vec::with_capacity(table_sets.len());
        let mut cursor = header_len as u32;
        for tables in &table_sets {
            dir_offsets.push(cursor);
            cursor += (12 + tables.len() * 16) as u32;
        }
        let mut all_offsets = Vec::with_capacity(table_sets.len());
        for tables in &table_sets {
            let mut offsets = Vec::with_capacity(tables.len());
            for (_, data) in tables {
                offsets.push(cursor);
                cursor += ((data.len() + 3) & !3) as u32;
            }
            all_offsets.push(offsets);
        }
        let mut ttc = Vec::with_capacity(cursor as usize);
        ttc.extend_from_slice(b"ttcf");
        ttc.extend_from_slice(&1u16.to_be_bytes());
        ttc.extend_from_slice(&0u16.to_be_bytes());
        ttc.extend_from_slice(&(table_sets.len() as u32).to_be_bytes());
        for &off in &dir_offsets {
            ttc.extend_from_slice(&off.to_be_bytes());
        }
        for (tables, offsets) in table_sets.iter().zip(&all_offsets) {
            write_sfnt_directory(&mut ttc, tables, offsets);
        }
        for tables in &table_sets {
            for (_, data) in tables {
                ttc.extend_from_slice(data);
                while ttc.len() % 4 != 0 {
                    ttc.push(0);
                }
            }
        }
        let path = dir.path().join("weighted.ttc");
        std::fs::write(&path, &ttc).expect("write weighted ttc");

        let fonts = load_font_with_weight(
            Some("KeyTaoWeightedCol"),
            path.to_str(),
            0,
            FontWeight::Regular,
        )
        .expect("load weighted imported ttc");
        let reg = fonts.rasterize_weighted('A', 24.0, FontWeight::Regular).unwrap();
        let bold = fonts.rasterize_weighted('A', 24.0, FontWeight::SemiBold).unwrap();
        assert!(bold.0.advance_width > reg.0.advance_width);
        clear_font_cache();
        drop(fonts);
        std::fs::remove_file(&path).expect("unmapped imported ttc removable");
    }

    #[test]
    fn panel_pictures() {
        let Some(out_dir) = std::env::var_os("KEYTAO_PANEL_SHOTS")
            .filter(|value| !value.is_empty())
            .map(std::path::PathBuf::from)
        else {
            return;
        };
        std::fs::create_dir_all(&out_dir).expect("create KEYTAO_PANEL_SHOTS directory");
        let raw: serde_yaml::Value = serde_yaml::from_str(include_str!(
            "../../keytao-theme/fixtures/panel_scenes.json"
        ))
        .expect("parse panel_scenes.json");
        let scenes = raw.as_sequence().expect("panel_scenes.json array");
        clear_font_cache();
        for (scheme_name, scheme) in [
            ("light", keytao_theme::EffectiveColorScheme::Light),
            ("dark", keytao_theme::EffectiveColorScheme::Dark),
        ] {
            let base_theme =
                keytao_theme::resolve_theme_from_paths_with_system_scheme(None, None, scheme);
            let fonts = load_font_with_weight(
                base_theme.font.effective_family.as_deref(),
                base_theme.font.effective_file.as_deref(),
                base_theme.font.effective_index,
                base_theme.font.weight,
            )
            .expect("load real Windows system font");
            if scheme_name == "light" {
                println!(
                    "panel_pictures theme font: family={:?} effective_family={:?} weight={:?} size={}",
                    base_theme.font.family,
                    base_theme.font.effective_family,
                    base_theme.font.weight,
                    base_theme.font.size,
                );
                let db = super::font_database();
                for family in ["Microsoft YaHei", "Microsoft YaHei UI", "Segoe UI"] {
                    for weight in [
                        FontWeight::Light,
                        FontWeight::Regular,
                        FontWeight::Medium,
                        FontWeight::SemiBold,
                        FontWeight::Bold,
                    ] {
                        let w = super::css_weight(weight);
                        let resolved = db.query(&fontdb::Query {
                            families: &[fontdb::Family::Name(family)],
                            weight: fontdb::Weight(w),
                            stretch: fontdb::Stretch::Normal,
                            style: fontdb::Style::Normal,
                        });
                        if let Some(id) = resolved {
                            let face = db.face(id);
                            let src = db.face_source(id);
                            println!(
                                "  fontdb({family}, {weight:?}={w}) -> face_w={:?} src={:?}",
                                face.map(|f| f.weight.0),
                                src.map(|(s, idx)| match s {
                                    fontdb::Source::File(p) => format!("{}#{idx}", p.display()),
                                    _ => format!("binary#{idx}"),
                                }),
                            );
                        } else {
                            println!("  fontdb({family}, {weight:?}={w}) -> None");
                        }
                    }
                }
                for weight in [
                    FontWeight::Light,
                    FontWeight::Regular,
                    FontWeight::Medium,
                    FontWeight::SemiBold,
                    FontWeight::Bold,
                ] {
                    let w = super::css_weight(weight);
                    let faces = if w == fonts.primary_weight {
                        fonts.fonts.clone()
                    } else {
                        fonts.secondary_faces(w).to_vec()
                    };
                    let summary: Vec<String> = faces
                        .iter()
                        .map(|f| {
                            format!(
                                "idx={} eff_w={} embolden={:.2}",
                                f.collection_index(),
                                f.effective_weight(),
                                f.embolden_strength()
                            )
                        })
                        .collect();
                    let ink: u64 = fonts
                        .rasterize_weighted('好', 34.0, weight)
                        .map_or(0, |(_, bm)| bm.iter().map(|&a| u64::from(a)).sum());
                    println!("  loaded({weight:?}={w}): [{}] ink('好'@34px)={ink}", summary.join(", "));
                }
            }
            let renderer = PanelRenderer::new(fonts);
            for (orientation_name, orientation) in [
                ("horizontal", PanelOrientation::Horizontal),
                ("vertical", PanelOrientation::Vertical),
            ] {
                let mut theme = base_theme.clone();
                theme.panel.orientation = orientation;
                for scene in scenes {
                    let name = scene
                        .get("name")
                        .and_then(serde_yaml::Value::as_str)
                        .expect("scene name");
                    let state: ImeState = serde_yaml::from_value(
                        scene.get("state").expect("scene state").clone(),
                    )
                    .expect("deserialize ImeState");
                    let model = super::candidate_panel_model(&state, false, &theme);
                    let preedit_caret = model.preedit.as_ref().map(|preedit| {
                        state
                            .cursor
                            .min(preedit.chars().count().saturating_sub(1))
                    });
                    let focus = ai_focus_from_state(&state);
                    let rendered = renderer.render_with_pointer(
                        &model,
                        2.0,
                        &theme,
                        1920.0 * 2.0,
                        1080.0 * 2.0,
                        preedit_caret,
                        None,
                        None,
                        focus,
                        None,
                    );
                    assert!(
                        rendered.width > 0 && rendered.height > 0,
                        "empty render for {name}-{orientation_name}-{scheme_name}"
                    );
                    let mut rgba = rendered.pixels;
                    for px in rgba.chunks_exact_mut(4) {
                        px.swap(0, 2);
                    }
                    let pixmap = tiny_skia::Pixmap::from_vec(
                        rgba,
                        tiny_skia::IntSize::from_wh(rendered.width, rendered.height)
                            .expect("non-zero pixmap size"),
                    )
                    .expect("construct pixmap from rendered panel");
                    let path = out_dir.join(format!("{name}-{orientation_name}-{scheme_name}.png"));
                    pixmap.save_png(&path).expect("write panel screenshot PNG");
                }
            }
        }
        clear_font_cache();
    }

    #[test]
    fn habit_panel_pictures() {
        let out_dir = std::env::var_os("KEYTAO_HABIT_PANEL_SHOTS")
            .filter(|value| !value.is_empty())
            .map(std::path::PathBuf::from);
        if let Some(dir) = &out_dir {
            std::fs::create_dir_all(dir).expect("create KEYTAO_HABIT_PANEL_SHOTS directory");
        }
        let mut unfocused_state = ImeState::empty();
        unfocused_state.prediction = true;
        unfocused_state.prediction_source = Some(keytao_core::PredictionSource::Habit);
        unfocused_state.cloud_focused = false;
        unfocused_state.candidates = ["下午", "开会", "见"]
            .into_iter()
            .map(|text| keytao_core::Candidate {
                text: text.into(),
                ..keytao_core::Candidate::default()
            })
            .collect();
        unfocused_state.page_size = unfocused_state.candidates.len();

        let mut focused_state = unfocused_state.clone();
        focused_state.cloud_focused = true;
        focused_state.select_keys = Some("123".into());

        clear_font_cache();
        let theme_dir = tempfile::tempdir().expect("tempdir for windows theme");
        let theme_file = theme_dir.path().join("theme.yaml");
        keytao_theme::theme_store::apply_theme(
            &theme_file,
            keytao_theme::theme_store::WINDOWS_THEME_ID,
        )
        .expect("apply keytao.windows theme");
        for (scheme_name, scheme) in [
            ("light", keytao_theme::EffectiveColorScheme::Light),
            ("dark", keytao_theme::EffectiveColorScheme::Dark),
        ] {
            let base_theme = keytao_theme::resolve_theme_from_paths_with_system_scheme(
                None,
                Some(&theme_file),
                scheme,
            );
            let fonts = load_font_with_weight(
                base_theme.font.effective_family.as_deref(),
                base_theme.font.effective_file.as_deref(),
                base_theme.font.effective_index,
                base_theme.font.weight,
            )
            .expect("load font for habit_panel_pictures");
            let renderer = PanelRenderer::new(fonts);
            for (orient_name, orientation) in [
                ("horizontal", PanelOrientation::Horizontal),
                ("vertical", PanelOrientation::Vertical),
            ] {
                let mut theme = base_theme.clone();
                theme.panel.orientation = orientation;
                let render_one = |state: &ImeState| {
                    let model = super::candidate_panel_model(state, false, &theme);
                    let focus = ai_focus_from_state(state);
                    renderer.render_with_pointer(
                        &model,
                        2.0,
                        &theme,
                        1920.0 * 2.0,
                        1080.0 * 2.0,
                        None,
                        None,
                        None,
                        focus,
                        None,
                    )
                };
                let unfocused = render_one(&unfocused_state);
                let focused = render_one(&focused_state);
                assert!(unfocused.width > 0 && unfocused.height > 0);
                assert!(focused.width > 0 && focused.height > 0);
                assert_ne!(
                    unfocused.pixels, focused.pixels,
                    "unfocused and focused habit panel must differ ({orient_name}-{scheme_name})"
                );
                if let Some(dir) = &out_dir {
                    for (tag, rendered) in [("unfocused", unfocused), ("focused", focused)] {
                        let mut rgba = rendered.pixels;
                        for px in rgba.chunks_exact_mut(4) {
                            px.swap(0, 2);
                        }
                        let pixmap = tiny_skia::Pixmap::from_vec(
                            rgba,
                            tiny_skia::IntSize::from_wh(rendered.width, rendered.height)
                                .expect("non-zero pixmap size"),
                        )
                        .expect("construct pixmap");
                        let path = dir.join(format!(
                            "windows-habit-{tag}-{orient_name}-{scheme_name}.png"
                        ));
                        pixmap.save_png(&path).expect("save Windows habit PNG");
                    }
                }
            }
        }
        clear_font_cache();
    }

    #[test]
    fn incremental_candidate_highlight_matches_full_render_and_paints_only_changed_slots() {
        let Some(fonts) = load_font(None, None, 0) else {
            return;
        };
        let renderer = PanelRenderer::new(Arc::clone(&fonts));
        let fresh_renderer = PanelRenderer::new(fonts);
        let mut base_theme = ResolvedImeTheme::default();
        base_theme.panel.shadow = true;

        let mut state = ImeState::empty();
        state.preedit = "ceshi".into();
        state.cursor = 5;
        state.candidates = ["测试", "性能", "面板", "候选", "输入", "窗口"]
            .into_iter()
            .map(|t| keytao_core::Candidate {
                text: t.into(),
                comment: Some("cs".into()),
                ..Default::default()
            })
            .collect();

        for orientation in [PanelOrientation::Horizontal, PanelOrientation::Vertical] {
            let mut theme = base_theme.clone();
            theme.panel.orientation = orientation;
            theme.candidate.separator_visible = false;

            renderer.reset_render_stats();
            state.highlighted_candidate_index = 0;
            let model0 = super::candidate_panel_model(&state, false, &theme);
            let r0 = renderer.render(&model0, 1.5, theme.clone(), 1200.0, Some(5));
            assert_eq!(renderer.render_stats().full_repaints, 1);
            assert_eq!(renderer.render_stats().incremental_repaints, 0);
            let full_px = r0.width as u64 * r0.height as u64;

            renderer.reset_render_stats();
            state.highlighted_candidate_index = 1;
            let model1 = super::candidate_panel_model(&state, false, &theme);
            let r1_inc = renderer.render(&model1, 1.5, theme.clone(), 1200.0, Some(5));
            let stats = renderer.render_stats();
            assert_eq!(stats.full_repaints, 0, "selection move should use incremental path");
            assert_eq!(stats.incremental_repaints, 1);
            assert!(
                r1_inc.dirty_rect.is_some(),
                "incremental selection move should report a tight dirty_rect"
            );
            assert!(
                stats.painted_pixels < full_px,
                "incremental painted {} px should be less than full {} px",
                stats.painted_pixels,
                full_px
            );

            let r1_fresh = fresh_renderer.render(&model1, 1.5, theme.clone(), 1200.0, Some(5));
            assert_eq!((r1_inc.width, r1_inc.height), (r1_fresh.width, r1_fresh.height));
            assert_eq!(
                r1_inc.pixels, r1_fresh.pixels,
                "incremental selection repaint must be bit-for-bit identical ({orientation:?})"
            );
        }

        renderer.trim_idle_caches();
        assert!(renderer.glyph_cache.borrow().is_empty());
        assert!(renderer.text_width_cache.borrow().is_empty());
        assert!(renderer.shadow_cache.borrow().is_none());
        assert!(renderer.native_frame_cache.borrow().is_none());
        assert!(renderer.composite_cache.borrow().is_none());
        clear_font_cache();
    }
}
