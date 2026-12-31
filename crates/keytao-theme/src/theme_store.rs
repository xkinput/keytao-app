//! Source-file storage and lossless migration for App and later bridge callers.
//! All paths are explicit: these APIs never select or access a real IME directory.

use crate::{
    material_you::{material_you_source, normalize_palette, MAX_PALETTE_BYTES, SYSTEM_THEME_ID},
    mobile_theme::{composite_over, relative_luminance, rgba_value},
    share::{
        canonical_source_json, decode_theme_share, encode_theme_share, export_theme_source_json,
        resolve_import_conflict, ThemeImportDisposition, ThemeImportResolution,
        THEME_SHARE_FILE_THRESHOLD,
    },
    source::{
        compile_theme, merge, parse_local_theme_source, parse_theme_source_yaml,
        resolve_theme_source, resolved_to_flat, ThemeSource,
    },
    EffectiveColorScheme, ResolvedImeTheme, UiColorScheme,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::{
    collections::BTreeMap,
    fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard, OnceLock},
};
use unicode_segmentation::UnicodeSegmentation;

/// The first v2 migration always uses this editable source identity.
pub const CURRENT_THEME_ID: &str = "my.current";
const MIGRATED_THEME_NAME: &str = "Current theme";
pub const BLANK_THEME_ID: &str = "keytao.blank";
pub const FLOW_THEME_ID: &str = "keytao.flow";
pub const LIQUID_GLASS_THEME_ID: &str = "keytao.liquid-glass";
pub const MACOS_THEME_ID: &str = "keytao.macos";
pub const WINDOWS_THEME_ID: &str = "keytao.windows";
pub const GNOME_THEME_ID: &str = "keytao.gnome";
pub const DEFAULT_THEME_ID: &str = BLANK_THEME_ID;
pub const DEFAULT_ADJUSTMENTS_KEY: &str = "default";
const MAX_ADJUSTMENTS_BYTES: usize = 64 * 1024;
pub use crate::default_look::DEFAULT_ACCENT;
const OLD_STANDARD_THEME_ID: &str = crate::default_look::OLD_DEFAULT_THEME_ID;
const OLD_SYSTEM_DEFAULT_THEME_ID: &str = "keytao.system";

const BUILT_IN_THEMES: &[(&str, &str)] = &[
    (BLANK_THEME_ID, include_str!("../presets/blank.json")),
    ("keytao.peach", include_str!("../presets/peach.json")),
    ("keytao.phosphor", include_str!("../presets/phosphor.json")),
    (FLOW_THEME_ID, include_str!("../presets/flow.json")),
    ("keytao.keycap", include_str!("../presets/keycap.json")),
    ("keytao.ridge", include_str!("../presets/ridge.json")),
    ("keytao.sky", include_str!("../presets/sky.json")),
    ("keytao.leaves", include_str!("../presets/leaves.json")),
    (
        SYSTEM_THEME_ID,
        r#"{"version":3,"meta":{"id":"keytao.material-you","name":"Material You","appearance":"both"}}"#,
    ),
    (
        LIQUID_GLASS_THEME_ID,
        include_str!("../presets/liquid-glass.yaml"),
    ),
    (MACOS_THEME_ID, include_str!("../presets/macos.yaml")),
    (WINDOWS_THEME_ID, include_str!("../presets/windows.yaml")),
    (GNOME_THEME_ID, include_str!("../presets/gnome.yaml")),
];

const SOLID_BUILT_IN_IDS: &[&str] = &[BLANK_THEME_ID, "keytao.peach", "keytao.phosphor"];

/// Retired built-in theme sources kept solely to migrate existing installs losslessly.
const RETIRED_THEMES_JSON: &str = include_str!("../presets/retired.json");

static STORE_LOCK: Mutex<()> = Mutex::new(());
const STORE_LOCK_FILE: &str = ".theme-store.lock";
const STORE_LOCK_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(2);
const STORE_LOCK_POLL: std::time::Duration = std::time::Duration::from_millis(5);

struct StoreLock {
    _file: Option<fs::File>,
    _in_process: MutexGuard<'static, ()>,
}

fn store_lock_path(theme_path: &Path) -> PathBuf {
    theme_path.with_file_name(STORE_LOCK_FILE)
}

#[cfg(test)]
std::thread_local! {
    static INJECTED_LOCK_ERROR: std::cell::Cell<Option<io::ErrorKind>> =
        const { std::cell::Cell::new(None) };
}

fn try_lock_store_file(file: &fs::File) -> io::Result<()> {
    #[cfg(test)]
    if let Some(kind) = INJECTED_LOCK_ERROR.with(std::cell::Cell::get) {
        return Err(io::Error::new(kind, "injected store lock error"));
    }
    crate::file_lock::lock_file(file, false)
}

fn lock_store_at(theme_path: &Path, create_dir: bool) -> Result<StoreLock, String> {
    let in_process = STORE_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let lock_path = store_lock_path(theme_path);
    if check_store_path(theme_path, &lock_path).is_err() {
        return Ok(StoreLock {
            _file: None,
            _in_process: in_process,
        });
    }
    let dir = lock_path.parent().unwrap_or_else(|| Path::new("."));
    let dir_exists = match fs::symlink_metadata(dir) {
        Ok(meta) if meta.is_dir() => true,
        Ok(_) => {
            return Ok(StoreLock {
                _file: None,
                _in_process: in_process,
            });
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => false,
        Err(_) => {
            return Ok(StoreLock {
                _file: None,
                _in_process: in_process,
            });
        }
    };
    if !dir_exists && (!create_dir || fs::create_dir_all(dir).is_err()) {
        return Ok(StoreLock {
            _file: None,
            _in_process: in_process,
        });
    }
    if fs::symlink_metadata(&lock_path).is_ok_and(|meta| !meta.is_file()) {
        return Ok(StoreLock {
            _file: None,
            _in_process: in_process,
        });
    }
    let file = match fs::OpenOptions::new()
        .write(true)
        .create(create_dir)
        .truncate(false)
        .open(&lock_path)
    {
        Ok(file) => file,
        Err(_) => {
            return Ok(StoreLock {
                _file: None,
                _in_process: in_process,
            });
        }
    };
    let deadline = std::time::Instant::now() + STORE_LOCK_TIMEOUT;
    loop {
        match try_lock_store_file(&file) {
            Ok(()) => {
                return Ok(StoreLock {
                    _file: Some(file),
                    _in_process: in_process,
                });
            }
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                if std::time::Instant::now() >= deadline {
                    return Err(format!(
                        "Theme store lock timed out: {}",
                        lock_path.display()
                    ));
                }
                std::thread::sleep(STORE_LOCK_POLL);
            }
            Err(_) => {
                return Ok(StoreLock {
                    _file: None,
                    _in_process: in_process,
                });
            }
        }
    }
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ThemePreviewColors {
    pub background: String,
    pub foreground: String,
    pub accent: String,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ThemeSummary {
    pub id: String,
    pub name: String,
    pub built_in: bool,
    pub category: String,
    pub current: bool,
    pub light: ThemePreviewColors,
    pub dark: ThemePreviewColors,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ThemeExport {
    pub id: String,
    pub file_name: String,
    pub json: String,
    pub share_string: String,
    pub use_file: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ThemeImportResult {
    pub id: String,
    pub name: String,
    pub disposition: String,
    pub renamed_from: Option<String>,
    pub dropped: Vec<String>,
    pub clamped: Vec<String>,
    pub unknown: Vec<String>,
    pub warnings: Vec<String>,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ThemeImportPreview {
    pub id: String,
    pub name: String,
    pub can_overwrite: bool,
    pub conflict: bool,
}

/// The single rule deciding the default theme for a platform and palette availability.
/// Linux uses GNOME regardless of desktop environment (including KDE).
pub fn default_theme_id_for(os: &str, has_system_palette: bool) -> &'static str {
    match os {
        "android" if has_system_palette => SYSTEM_THEME_ID,
        "android" => FLOW_THEME_ID,
        "ios" => LIQUID_GLASS_THEME_ID,
        "macos" => MACOS_THEME_ID,
        "windows" => WINDOWS_THEME_ID,
        "linux" => GNOME_THEME_ID,
        _ => BLANK_THEME_ID,
    }
}

/// The single rule deciding whether a built-in theme is offered in the library on `os`.
/// Each PC system theme is offered only on its own platform unless it is the current theme.
pub fn is_theme_offered_for(
    id: &str,
    os: &str,
    has_system_palette: bool,
    current_id: Option<&str>,
) -> bool {
    match id {
        SYSTEM_THEME_ID => has_system_palette,
        MACOS_THEME_ID => os == "macos" || current_id == Some(id),
        WINDOWS_THEME_ID => os == "windows" || current_id == Some(id),
        GNOME_THEME_ID => os == "linux" || current_id == Some(id),
        _ => true,
    }
}

/// The default theme for the current platform at `theme_path`.
pub fn default_theme_id(theme_path: Option<&Path>) -> &'static str {
    let has_palette = std::env::consts::OS == "android"
        && theme_path.is_some_and(|path| system_source(path).is_some());
    default_theme_id_for(std::env::consts::OS, has_palette)
}

fn default_theme_source_for(theme_path: Option<&Path>, os: &str) -> ThemeSource {
    let palette = if os == "android" {
        theme_path.and_then(system_source)
    } else {
        None
    };
    match default_theme_id_for(os, palette.is_some()) {
        SYSTEM_THEME_ID => palette.expect("system palette checked"),
        id => parse_built_in_theme(id, built_in_yaml(id).expect("default theme is built in")),
    }
}

fn default_theme_source(theme_path: Option<&Path>) -> ThemeSource {
    default_theme_source_for(theme_path, std::env::consts::OS)
}

fn retired_sources_map() -> &'static Map<String, Value> {
    static MAP: OnceLock<Map<String, Value>> = OnceLock::new();
    MAP.get_or_init(|| {
        let value: Value =
            serde_json::from_str(RETIRED_THEMES_JSON).expect("retired themes JSON is valid");
        value
            .as_object()
            .cloned()
            .expect("retired themes JSON is an object")
    })
}

fn retired_theme_source(id: &str) -> Option<ThemeSource> {
    let value = retired_sources_map().get(id)?.clone();
    parse_source_value(value).ok()
}

/// Whether `id` is a retired built-in theme id removed in the ten-theme set.
pub fn is_retired_built_in_theme(id: &str) -> bool {
    id == OLD_STANDARD_THEME_ID
        || id == OLD_SYSTEM_DEFAULT_THEME_ID
        || retired_sources_map().contains_key(id)
}

/// What a theme draws in both appearances, without the local settings.
#[cfg(test)]
fn look(source: &ThemeSource) -> [Value; 2] {
    [EffectiveColorScheme::Light, EffectiveColorScheme::Dark].map(|scheme| {
        let theme = resolve_theme_source(source, scheme);
        json!([resolved_to_flat(&theme), theme.mobile, theme.ui.effective_color_scheme])
    })
}

fn has_compiled_manual_edits(base: &Value) -> Result<bool, String> {
    if ["accentColor", "cornerRadius", "backgroundColor"]
        .iter()
        .any(|key| base["ui"].get(*key).is_some())
    {
        return Ok(true);
    }
    if let Some(hash) = base.get("compiledHash").and_then(Value::as_str) {
        return Ok(hash != crate::source::compiled_appearance_hash(base)?);
    }
    Ok(false)
}

/// Whether nobody chose a theme yet: there is no theme id (and either an untouched compiled
/// default or an untouched legacy default), or only the untouched `my.current` source that an
/// earlier version wrote on first start.
fn is_unchosen(theme_path: &Path, base: &Value) -> Result<bool, String> {
    if base.as_object().is_some_and(Map::is_empty) {
        return Ok(true);
    }
    let yaml = value_yaml(base)?;
    match base.get("themeId").and_then(Value::as_str) {
        None => {
            if base.get("compiledHash").is_some() {
                return Ok(!has_compiled_manual_edits(base)?);
            }
        }
        Some(CURRENT_THEME_ID) => {
            if let Ok(source) = read_drawn_source(theme_path, CURRENT_THEME_ID) {
                return Ok(read_adjustments_for(theme_path, CURRENT_THEME_ID).is_empty()
                    && looks_untouched(&source)
                    && !compiled_theme_has_manual_edits(&source, &yaml)?);
            }
        }
        Some(_) => return Ok(false),
    }
    Ok(draws_old_default(|scheme| crate::resolve_compiled_theme_yaml(&yaml, scheme)))
}

/// Public check for whether `theme_path` is in the unchosen platform-default state.
pub fn is_theme_unchosen(theme_path: &Path) -> Result<bool, String> {
    let _lock = lock_store_at(theme_path, false)?;
    check_store_path(theme_path, theme_path)?;
    let base = read_base(theme_path)?;
    is_unchosen(theme_path, &base)
}

fn looks_untouched(source: &ThemeSource) -> bool {
    source.name() == MIGRATED_THEME_NAME
        && draws_old_default(|scheme| resolve_theme_source(source, scheme))
}

/// A fixed light or dark setting of then was written into both appearances.
fn draws_old_default(draw: impl Fn(EffectiveColorScheme) -> ResolvedImeTheme) -> bool {
    const SCHEMES: [EffectiveColorScheme; 2] = [EffectiveColorScheme::Light, EffectiveColorScheme::Dark];
    let colors = |mut theme: ResolvedImeTheme| {
        // The only field that stays with the appearance.
        theme.mobile["isDark"].take();
        json!([resolved_to_flat(&theme), theme.mobile])
    };
    static OLD_DEFAULT: OnceLock<[Value; 2]> = OnceLock::new();
    let old = OLD_DEFAULT
        .get_or_init(|| SCHEMES.map(|scheme| colors(crate::default_legacy_theme(scheme).clone())));
    SCHEMES
        .into_iter()
        .all(|scheme| old.contains(&colors(draw(scheme))))
}

/// The default look while nobody chose a theme. An unreadable store counts as a choice.
pub(crate) fn unchosen_theme(
    theme_path: Option<&Path>,
    base: &Value,
    system_scheme: EffectiveColorScheme,
) -> Option<ResolvedImeTheme> {
    let unchosen = theme_path.map_or(Ok(true), |path| is_unchosen(path, base));
    if !unchosen.unwrap_or(false) {
        return None;
    }
    let local = crate::resolve_local_ui_from_json(base, system_scheme);
    let source = drawn_default_source(theme_path).ok()?;
    let mut theme = resolve_theme_source(&source, local.effective_color_scheme);
    if let Some(path) = theme_path {
        theme
            .font
            .resolve_family_in(Some(&crate::font_resolution::user_fonts_dir(path)));
    }
    let crate::UiTheme { accent_color, corner_radius, background_color, .. } = theme.ui;
    theme.ui = crate::UiTheme { accent_color, corner_radius, background_color, ..local };
    Some(theme)
}

static BUILT_IN_SLOTS: [OnceLock<ThemeSource>; BUILT_IN_THEMES.len()] =
    [const { OnceLock::new() }; BUILT_IN_THEMES.len()];

/// Number of built-in theme presets parsed so far in this process (diagnostic / work-count check).
#[doc(hidden)]
pub fn built_in_presets_parsed_count() -> usize {
    BUILT_IN_SLOTS
        .iter()
        .filter(|slot| slot.get().is_some())
        .count()
}

fn parse_built_in_theme(id: &str, yaml: &str) -> ThemeSource {
    // Parse each built-in preset lazily on demand so a new process (including
    // the 60 MB iPhone keyboard) only parses and retains the one theme it uses.
    if let Some(index) = BUILT_IN_THEMES.iter().position(|(k, _)| *k == id) {
        return BUILT_IN_SLOTS[index]
            .get_or_init(|| {
                let source = crate::source::parse_built_in_theme_source(yaml)
                    .expect("built-in theme source is valid");
                assert_eq!(source.id(), id);
                source
            })
            .clone();
    }
    let source =
        crate::source::parse_built_in_theme_source(yaml).expect("built-in theme source is valid");
    assert_eq!(source.id(), id);
    source
}

fn built_in_yaml(id: &str) -> Option<&'static str> {
    BUILT_IN_THEMES.iter().find(|(key, _)| *key == id).map(|(_, yaml)| *yaml)
}

fn is_built_in(id: &str) -> bool {
    id.starts_with("keytao.")
}

fn check_store_path(theme_path: &Path, path: &Path) -> Result<(), String> {
    for ancestor in path
        .ancestors()
        .take_while(|ancestor| Some(*ancestor) != theme_path.parent())
    {
        match fs::symlink_metadata(ancestor) {
            Ok(metadata) if metadata.file_type().is_symlink() => {
                return Err(format!(
                    "Theme paths cannot contain symlinks: {}",
                    ancestor.display()
                ));
            }
            Ok(_) => (),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => (),
            Err(error) => {
                return Err(format!(
                    "Inspect theme path {}: {error}",
                    ancestor.display()
                ))
            }
        }
    }
    Ok(())
}

fn system_palette_path(theme_path: &Path) -> PathBuf {
    source_path(theme_path, SYSTEM_THEME_ID).with_file_name(".system-palette.json")
}

fn read_system_palette(path: &Path) -> Result<Option<Vec<u8>>, String> {
    let read = || {
        if !fs::metadata(path)?.is_file() {
            return Err(io::Error::other("expected a regular file"));
        }
        let mut bytes = Vec::new();
        fs::File::open(path)?
            .take(MAX_PALETTE_BYTES as u64)
            .read_to_end(&mut bytes)?;
        Ok(bytes)
    };
    match read() {
        Ok(bytes) => Ok(Some(bytes)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(format!("Read system palette {}: {error}", path.display())),
    }
}

fn system_source(theme_path: &Path) -> Option<ThemeSource> {
    let path = system_palette_path(theme_path);
    let read = || {
        check_store_path(theme_path, &path)?;
        read_system_palette(&path)?
            .map(|bytes| {
                let json = std::str::from_utf8(&bytes).map_err(|error| error.to_string())?;
                material_you_source(json)
            })
            .transpose()
    };
    match read() {
        Ok(source) => source,
        Err(error) => {
            eprintln!("Warning: invalid system palette: {error}");
            None
        }
    }
}

fn read_source(theme_path: &Path, id: &str) -> Result<ThemeSource, String> {
    crate::source::validate_theme_id(id)?;
    if id == SYSTEM_THEME_ID {
        return system_source(theme_path).ok_or("System palette unavailable".into());
    }
    if let Some(yaml) = built_in_yaml(id) {
        return Ok(parse_built_in_theme(id, yaml));
    }
    if is_built_in(id) {
        return Err("Unknown built-in theme".into());
    }
    let path = source_path(theme_path, id);
    check_store_path(theme_path, &path)?;
    let metadata = fs::metadata(&path)
        .map_err(|error| format!("Read theme source {}: {error}", path.display()))?;
    if metadata.len() > crate::source::MAX_THEME_SOURCE_BYTES as u64 {
        return Err("Theme source exceeds 64 KiB".into());
    }
    let source =
        parse_theme_source_yaml(&fs::read_to_string(&path).map_err(|error| error.to_string())?)?;
    if source.id() != id {
        return Err(format!(
            "Theme id does not match filename: {}",
            path.display()
        ));
    }
    Ok(source)
}

fn installed_sources(theme_path: &Path) -> Result<Vec<ThemeSource>, String> {
    let directory = source_path(theme_path, DEFAULT_THEME_ID)
        .parent()
        .unwrap()
        .to_owned();
    check_store_path(theme_path, &directory)?;
    let mut sources: Vec<_> = BUILT_IN_THEMES.iter()
        .filter_map(|&(id, yaml)| {
            if id == SYSTEM_THEME_ID {
                system_source(theme_path)
            } else {
                Some(parse_built_in_theme(id, yaml))
            }
        })
        .collect();
    let entries = match fs::read_dir(&directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(sources),
        Err(error) => return Err(format!("List themes {}: {error}", directory.display())),
    };
    let mut ids = Vec::new();
    for entry in entries {
        let path = entry.map_err(|error| error.to_string())?.path();
        if path.extension().and_then(|extension| extension.to_str()) != Some("yaml") {
            continue;
        }
        let Some(id) = path.file_stem().and_then(|stem| stem.to_str()) else {
            continue;
        };
        if !is_built_in(id) {
            ids.push(id.to_owned());
        }
    }
    ids.sort();
    for id in ids {
        if let Ok(source) = read_source(theme_path, &id) {
            sources.push(source);
        }
    }
    Ok(sources)
}

fn preview_colors(source: &ThemeSource, scheme: EffectiveColorScheme) -> ThemePreviewColors {
    let resolved = resolve_theme_source(source, scheme);
    let hex = |color: crate::RgbaColor| {
        format!(
            "#{:02X}{:02X}{:02X}{:02X}",
            color.red, color.green, color.blue, color.alpha
        )
    };
    let mut background = resolved.panel.background;
    let mut foreground = resolved.candidate.foreground;
    let backdrop = if scheme == EffectiveColorScheme::Dark {
        crate::RgbaColor { red: 20, green: 22, blue: 26, alpha: 255 }
    } else {
        crate::RgbaColor { red: 255, green: 255, blue: 255, alpha: 255 }
    };
    // When a light theme uses a dark desktop glass panel (e.g. liquid-glass),
    // show its light UI surface and foreground in the light swatch preview.
    if scheme == EffectiveColorScheme::Light
        && relative_luminance(composite_over(background, backdrop)) < 0.35
        && resolved
            .ui
            .background_color
            .is_some_and(|bg| relative_luminance(bg) >= 0.5)
    {
        background = resolved.ui.background_color.unwrap();
        if let Some(fg) = resolved
            .mobile
            .pointer("/candidateBar/foreground")
            .and_then(rgba_value)
        {
            foreground = fg;
        }
    } else if background.alpha < 220 {
        // Semi-transparent glass / wallpaper panels should stay true to their
        // theme hue rather than turning washed-out over an opposite-polarity card.
        background = resolved
            .ui
            .background_color
            .filter(|bg| bg.alpha >= 220)
            .unwrap_or_else(|| composite_over(background, backdrop));
    } else if background.alpha < 255 {
        background = composite_over(background, backdrop);
    }
    ThemePreviewColors {
        background: hex(background),
        foreground: hex(foreground),
        accent: hex(resolved
            .ui
            .accent_color
            .unwrap_or(resolved.candidate.selected_border_color)),
    }
}

fn theme_category(id: &str) -> &'static str {
    if SOLID_BUILT_IN_IDS.contains(&id) {
        "solid"
    } else {
        "custom"
    }
}

fn offered_sources_for(
    theme_path: &Path,
    os: &str,
    current_id: Option<&str>,
) -> Result<Vec<ThemeSource>, String> {
    let directory = theme_path.with_file_name("themes");
    check_store_path(theme_path, &directory)?;
    let palette = system_source(theme_path);
    let has_palette = palette.is_some();
    let default_id = default_theme_id_for(os, has_palette);
    let mut solid = Vec::new();
    let mut custom = Vec::new();
    for &(id, yaml) in BUILT_IN_THEMES {
        if !is_theme_offered_for(id, os, has_palette, current_id) {
            continue;
        }
        let source = if id == SYSTEM_THEME_ID {
            let Some(source) = palette.clone() else {
                continue;
            };
            source
        } else {
            parse_built_in_theme(id, yaml)
        };
        if theme_category(id) == "solid" {
            solid.push(source);
        } else if id == default_id {
            custom.insert(0, source);
        } else {
            custom.push(source);
        }
    }
    solid.extend(custom);
    let entries = match fs::read_dir(&directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(solid),
        Err(error) => return Err(format!("List themes {}: {error}", directory.display())),
    };
    let mut ids = Vec::new();
    for entry in entries {
        let path = entry.map_err(|error| error.to_string())?.path();
        if path.extension().and_then(|extension| extension.to_str()) != Some("yaml") {
            continue;
        }
        let Some(id) = path.file_stem().and_then(|stem| stem.to_str()) else {
            continue;
        };
        if !is_built_in(id) {
            ids.push(id.to_owned());
        }
    }
    ids.sort();
    for id in ids {
        if let Ok(source) = read_source(theme_path, &id) {
            solid.push(source);
        }
    }
    Ok(solid)
}

/// List offered presets for `os` (platform default first in `custom`) and validated own sources.
pub fn list_themes_for(theme_path: &Path, os: &str) -> Result<Vec<ThemeSummary>, String> {
    let _lock = lock_store_at(theme_path, false)?;
    check_store_path(theme_path, theme_path)?;
    let base = read_base(theme_path)?;
    let has_palette = system_source(theme_path).is_some();
    let unchosen = is_unchosen(theme_path, &base)?;
    let default_id = default_theme_id_for(os, has_palette);
    let current = if unchosen {
        default_id
    } else {
        base.get("themeId").and_then(Value::as_str).unwrap_or("")
    };
    offered_sources_for(theme_path, os, (!current.is_empty()).then_some(current))?
        .into_iter()
        .map(|source| {
            let built_in = is_built_in(source.id());
            let key = if unchosen && source.id() == default_id {
                DEFAULT_ADJUSTMENTS_KEY.to_owned()
            } else {
                source.id().to_owned()
            };
            let drawn = drawn_source_for(Some(theme_path), source, &key)?;
            Ok(ThemeSummary {
                id: drawn.id().into(),
                name: drawn.name().into(),
                built_in,
                category: theme_category(drawn.id()).into(),
                current: drawn.id() == current,
                light: preview_colors(&drawn, EffectiveColorScheme::Light),
                dark: preview_colors(&drawn, EffectiveColorScheme::Dark),
            })
        })
        .collect()
}

/// List embedded presets offered on this platform and validated installed source files.
pub fn list_themes(theme_path: &Path) -> Result<Vec<ThemeSummary>, String> {
    list_themes_for(theme_path, std::env::consts::OS)
}

/// List themes visible in the keyboard switcher, retaining the current theme.
pub fn list_switcher_themes(theme_path: &Path) -> Result<Vec<ThemeSummary>, String> {
    let mut themes = list_themes(theme_path)?;
    let hidden = theme_path.with_file_name("themes").join(".hidden-presets");
    if fs::symlink_metadata(&hidden).is_ok_and(|metadata| metadata.is_dir()) {
        themes.retain(|theme| {
            theme.current
                || !fs::symlink_metadata(hidden.join(&theme.id))
                    .is_ok_and(|metadata| metadata.is_file())
        });
    }
    Ok(themes)
}

fn compile_unchosen(
    theme_path: &Path,
    os: &str,
    base: &Value,
) -> Result<serde_yaml::Value, String> {
    let source = drawn_default_source_for(Some(theme_path), os)?;
    let compiled = compile_theme(&source, &value_yaml(base)?)?;
    let mut compiled: serde_yaml::Value =
        serde_yaml::from_str(&compiled).map_err(|error| error.to_string())?;
    if let Some(map) = compiled.as_mapping_mut() {
        map.remove(serde_yaml::Value::String("themeId".into()));
    }
    Ok(compiled)
}

fn write_compiled_unchosen_for(
    theme_path: &Path,
    os: &str,
    base: &Value,
) -> Result<(), String> {
    check_store_path(theme_path, theme_path)?;
    let compiled = compile_unchosen(theme_path, os, base)?;
    if let Some(parent) = theme_path.parent() {
        fs::create_dir_all(parent).map_err(|error| error.to_string())?;
    }
    crate::write_theme_yaml_atomic(theme_path, &compiled)
}

fn write_compiled_unchosen(theme_path: &Path, base: &Value) -> Result<(), String> {
    write_compiled_unchosen_for(theme_path, std::env::consts::OS, base)
}

fn write_compiled_unchosen_if_changed_for(
    theme_path: &Path,
    os: &str,
    base: &Value,
) -> Result<bool, String> {
    check_store_path(theme_path, theme_path)?;
    let compiled = compile_unchosen(theme_path, os, base)?;
    if serde_yaml::to_value(base).map_err(|error| error.to_string())? == compiled {
        return Ok(false);
    }
    if let Some(parent) = theme_path.parent() {
        fs::create_dir_all(parent).map_err(|error| error.to_string())?;
    }
    crate::write_theme_yaml_atomic(theme_path, &compiled)?;
    Ok(true)
}

fn write_compiled(theme_path: &Path, source: &ThemeSource, base: &Value) -> Result<(), String> {
    check_store_path(theme_path, theme_path)?;
    let compiled = compile_theme(source, &value_yaml(base)?)?;
    let compiled = serde_yaml::from_str(&compiled).map_err(|error| error.to_string())?;
    // A built-in theme has no library file that would have created the directory.
    if let Some(parent) = theme_path.parent() {
        fs::create_dir_all(parent).map_err(|error| error.to_string())?;
    }
    crate::write_theme_yaml_atomic(theme_path, &compiled)
}

/// Apply an existing source, preserving local UI settings and manual edits.
pub fn apply_theme(theme_path: &Path, id: &str) -> Result<(), String> {
    let _lock = lock_store_at(theme_path, true)?;
    check_store_path(theme_path, theme_path)?;
    let source = read_drawn_source(theme_path, id)?;
    resolve_manual_theme_edits_unlocked(theme_path)?;
    write_compiled(theme_path, &source, &read_base(theme_path)?)
}

fn save_library_source(theme_path: &Path, source: &ThemeSource) -> Result<(), String> {
    let content = canonical_source_json(source)?;
    let path = source_path(theme_path, source.id());
    check_store_path(theme_path, &path)?;
    // JSON is valid YAML and keeps every accepted canonical source within 64 KiB.
    write_store_file_atomic(&path, &content)
}

fn write_store_file_atomic(path: &Path, content: &str) -> Result<(), String> {
    crate::write_file_atomic(path, content.as_bytes())
        .map_err(|error| format!("Write theme store file {}: {error}", path.display()))
}

/// Duplicate into the editable namespace without changing the active theme.
/// Adjustments on the source theme are baked into the duplicate, which starts with no record.
pub fn duplicate_theme(theme_path: &Path, id: &str) -> Result<String, String> {
    let _lock = lock_store_at(theme_path, true)?;
    let base_doc = read_base(theme_path)?;
    let key = adjustments_key_for_id(theme_path, &base_doc, id)?;
    let mut source = drawn_source_for(Some(theme_path), read_source(theme_path, id)?, &key)?;
    let base = format!(
        "my.{}",
        id.trim_start_matches("keytao.").trim_start_matches("my.")
    );
    let next = unused_copy_id(theme_path, &base)?;
    let name = unused_copy_name(theme_path, source.name())?;
    source.value["meta"]["id"] = json!(next);
    source.value["meta"]["name"] = json!(name);
    let source =
        crate::source::parse_theme_source_json(&crate::share::canonical_json(&source.value)?)?;
    save_library_source(theme_path, &source)?;
    Ok(source.id().into())
}

/// Rename an editable source without changing its identity or compiled appearance.
pub fn rename_theme(theme_path: &Path, id: &str, name: &str) -> Result<(), String> {
    let _lock = lock_store_at(theme_path, true)?;
    crate::source::validate_theme_id(id)?;
    if is_built_in(id) {
        return Err("Built-in themes cannot be renamed".into());
    }
    let name = name.trim();
    if name.is_empty() || name.graphemes(true).count() > 64 {
        return Err("Theme name must contain 1–64 characters".into());
    }
    let source = read_source(theme_path, id)?;
    let drawn = drawn_source_for(Some(theme_path), source.clone(), id)?;
    let mut renamed = source.value.clone();
    renamed["meta"]["name"] = json!(name);
    let renamed = parse_source_value(renamed)?;
    if renamed.name() != name {
        return Err("Theme name contains unsupported characters".into());
    }
    check_store_path(theme_path, theme_path)?;
    let mut base = read_base(theme_path)?;
    if base.get("themeId").and_then(Value::as_str) == Some(id)
        && base.get("compiledHash").is_none()
        && !compiled_theme_has_manual_edits(&drawn, &value_yaml(&base)?)?
    {
        // Preserve legacy appearance identity before the source name changes its hash.
        base["compiledHash"] = json!(crate::source::compiled_appearance_hash(&base)?);
        let base = serde_yaml::to_value(base).map_err(|error| error.to_string())?;
        crate::write_theme_yaml_atomic(theme_path, &base)?;
    }
    save_library_source(theme_path, &renamed)
}

/// Deleting the active installed theme safely selects the embedded default.
pub fn delete_theme(theme_path: &Path, id: &str) -> Result<(), String> {
    let _lock = lock_store_at(theme_path, true)?;
    crate::source::validate_theme_id(id)?;
    if is_built_in(id) {
        return Err("Built-in themes cannot be deleted".into());
    }
    let path = source_path(theme_path, id);
    check_store_path(theme_path, &path)?;
    if !fs::metadata(&path)
        .map_err(|error| error.to_string())?
        .is_file()
    {
        return Err("Theme source is not a file".into());
    }
    check_store_path(theme_path, theme_path)?;
    let base = read_base(theme_path)?;
    let active = base.get("themeId").and_then(Value::as_str) == Some(id);
    if active {
        if read_source(theme_path, id).is_ok() {
            resolve_manual_theme_edits_unlocked(theme_path)?;
        } else {
            backup_manual_theme(theme_path)?;
        }
    }
    let original_record = read_adjustments_for(theme_path, id);
    remove_adjustments_for(theme_path, id)?;
    if active {
        if let Err(error) = write_compiled_unchosen(theme_path, &read_base(theme_path)?) {
            let _ = write_adjustments_for(theme_path, id, &original_record);
            return Err(error);
        }
    }
    if let Err(error) = fs::remove_file(path).map_err(|error| error.to_string()) {
        let _ = write_adjustments_for(theme_path, id, &original_record);
        return Err(error);
    }
    Ok(())
}

/// Whether `id` belongs to the read-only built-in namespace (`keytao.*`).
pub fn is_built_in_theme_id(id: &str) -> bool {
    is_built_in(id)
}

/// Whether `id` is an installed own theme source in `themes/`.
pub fn is_own_theme_installed(theme_path: &Path, id: &str) -> bool {
    !is_built_in(id) && read_source(theme_path, id).is_ok()
}

/// Snapshot of a user-owned theme prepared for cloud sync.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OwnThemeEntry {
    pub id: String,
    pub name: String,
    pub export_json: String,
    pub background_images: Vec<String>,
    pub modified_epoch_ms: u64,
}

/// Extract all non-bundled background image IDs referenced by a theme document.
pub fn extract_non_bundled_background_images(value: &Value) -> Vec<String> {
    let mut images = std::collections::BTreeSet::new();
    let mut collect_slot = |container: &Value| {
        for path in [
            &["pc", "panel", "backgroundImage"][..],
            &["mobile", "keyboard", "backgroundImage"][..],
        ] {
            let mut cur = container;
            for seg in path {
                match cur.get(*seg) {
                    Some(next) => cur = next,
                    None => {
                        cur = &Value::Null;
                        break;
                    }
                }
            }
            if let Some(id) = cur.as_str() {
                if crate::is_theme_background_id(id) && !crate::is_builtin_theme_background(id) {
                    images.insert(id.to_owned());
                }
            }
        }
    };
    collect_slot(value);
    for variant in ["light", "dark"] {
        if let Some(v) = value.get(variant) {
            collect_slot(v);
        }
    }
    images.into_iter().collect()
}

fn file_mtime_epoch_ms(path: &Path) -> u64 {
    fs::metadata(path)
        .and_then(|meta| meta.modified())
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_millis().min(u64::MAX as u128) as u64)
        .unwrap_or(0)
}

fn read_own_theme_entry_unlocked(
    theme_path: &Path,
    base: &Value,
    adj_mtime: u64,
    id: &str,
) -> Result<Option<OwnThemeEntry>, String> {
    if is_built_in(id) || crate::source::validate_theme_id(id).is_err() {
        return Ok(None);
    }
    let path = source_path(theme_path, id);
    if !fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file()) {
        return Ok(None);
    }
    let Ok(source) = read_source(theme_path, id) else {
        return Ok(None);
    };
    let key = adjustments_key_for_id(theme_path, base, id)?;
    let has_adj = !read_adjustments_for(theme_path, &key).is_empty();
    let drawn = drawn_source_for(Some(theme_path), source, &key)?;
    let export_json = export_theme_source_json(&drawn)?;
    let parsed: Value = serde_json::from_str(&export_json).map_err(|error| error.to_string())?;
    let background_images = extract_non_bundled_background_images(&parsed);
    let mut modified_epoch_ms = file_mtime_epoch_ms(&path);
    if has_adj && adj_mtime > modified_epoch_ms {
        modified_epoch_ms = adj_mtime;
    }
    Ok(Some(OwnThemeEntry {
        id: drawn.id().to_owned(),
        name: drawn.name().to_owned(),
        export_json,
        background_images,
        modified_epoch_ms,
    }))
}

/// List valid user-owned theme IDs in `themes/` by filename only (no YAML reads).
pub fn list_own_theme_ids(theme_path: &Path) -> Result<Vec<String>, String> {
    let directory = source_path(theme_path, DEFAULT_THEME_ID)
        .parent()
        .unwrap()
        .to_owned();
    check_store_path(theme_path, &directory)?;
    let entries = match fs::read_dir(&directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(format!("Read themes directory {}: {error}", directory.display())),
    };
    let mut ids = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if !fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file()) {
            continue;
        }
        let Some(id) = path
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.strip_suffix(".yaml"))
        else {
            continue;
        };
        if !is_built_in(id) && crate::source::validate_theme_id(id).is_ok() {
            ids.push(id.to_owned());
        }
    }
    ids.sort();
    Ok(ids)
}

/// Read and export a single user-owned theme (including its local quick adjustments).
pub fn read_own_theme_for_cloud(
    theme_path: &Path,
    id: &str,
) -> Result<Option<OwnThemeEntry>, String> {
    let _lock = lock_store_at(theme_path, false)?;
    let base = read_base(theme_path)?;
    let adj_mtime = file_mtime_epoch_ms(&adjustments_path(theme_path));
    read_own_theme_entry_unlocked(theme_path, &base, adj_mtime, id)
}

/// List all user-owned themes in `themes/` (excluding built-ins) with canonical
/// export JSON, referenced non-bundled background image IDs, and modification time.
pub fn list_own_themes_for_cloud(theme_path: &Path) -> Result<Vec<OwnThemeEntry>, String> {
    let _lock = lock_store_at(theme_path, false)?;
    let ids = list_own_theme_ids(theme_path)?;
    let base = read_base(theme_path)?;
    let adj_mtime = file_mtime_epoch_ms(&adjustments_path(theme_path));
    let mut own = Vec::with_capacity(ids.len());
    for id in ids {
        if let Some(entry) = read_own_theme_entry_unlocked(theme_path, &base, adj_mtime, &id)? {
            own.push(entry);
        }
    }
    Ok(own)
}

fn backup_broken_theme_source(theme_path: &Path, id: &str) -> Result<Option<PathBuf>, String> {
    let path = source_path(theme_path, id);
    check_store_path(theme_path, &path)?;
    if !fs::symlink_metadata(&path).is_ok_and(|meta| meta.is_file()) {
        return Ok(None);
    }
    if read_source(theme_path, id).is_ok() {
        return Ok(None);
    }
    let content = fs::read(&path).map_err(|e| format!("Read broken theme {}: {e}", path.display()))?;
    let mut timestamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|e| e.to_string())?
        .as_secs();
    loop {
        let backup = path.with_file_name(format!("{id}.broken-{timestamp}.bak"));
        check_store_path(theme_path, &backup)?;
        match fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&backup)
        {
            Ok(mut file) => {
                file.write_all(&content)
                    .and_then(|()| file.sync_all())
                    .map_err(|e| format!("Back up broken theme {}: {e}", backup.display()))?;
                return Ok(Some(backup));
            }
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => timestamp += 1,
            Err(error) => {
                return Err(format!("Back up broken theme {}: {error}", backup.display()));
            }
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CloudThemeSaveOutcome {
    Saved(String),
    LocalChanged,
}

/// Save a cloud-synced own theme under its exact `id`. Preserves manual edits on
/// `theme.yaml` and broken local source files, compiles the incoming cloud source
/// alone (never baking stale local quick adjustments), writes compiled `theme.yaml`
/// then `themes/<id>.yaml` atomically with rollback, and never switches active theme.
pub fn save_cloud_theme(
    theme_path: &Path,
    id: &str,
    source_json: &str,
) -> Result<String, String> {
    match save_cloud_theme_checked(theme_path, id, source_json, None)? {
        CloudThemeSaveOutcome::Saved(name) => Ok(name),
        CloudThemeSaveOutcome::LocalChanged => unreachable!(),
    }
}

/// Like `save_cloud_theme`, but verifies under the store write lock that the local
/// drawn export JSON (including `.theme-adjustments.json`) still matches
/// `expected_drawn_export_json`. If quick settings or the source changed during
/// download, returns `Ok(CloudThemeSaveOutcome::LocalChanged)` without writing.
pub fn save_cloud_theme_if_unchanged(
    theme_path: &Path,
    id: &str,
    source_json: &str,
    expected_drawn_export_json: &str,
) -> Result<CloudThemeSaveOutcome, String> {
    save_cloud_theme_checked(theme_path, id, source_json, Some(expected_drawn_export_json))
}

fn save_cloud_theme_checked(
    theme_path: &Path,
    id: &str,
    source_json: &str,
    expected_drawn_export_json: Option<&str>,
) -> Result<CloudThemeSaveOutcome, String> {
    crate::source::validate_theme_id(id)?;
    if is_built_in(id) {
        return Err("Built-in themes cannot be synced as own items".into());
    }
    let parsed = crate::source::parse_theme_source_json(source_json)?;
    if parsed.id() != id {
        return Err("Cloud theme id does not match source meta.id".into());
    }
    let portable_json = export_theme_source_json(&parsed)?;
    let source = crate::source::parse_theme_source_json(&portable_json)?;
    let _lock = lock_store_at(theme_path, true)?;
    check_store_path(theme_path, theme_path)?;

    if let Some(expected) = expected_drawn_export_json {
        let base = read_base(theme_path)?;
        if let Some(current) = read_own_theme_entry_unlocked(theme_path, &base, 0, id)? {
            if current.export_json != expected {
                return Ok(CloudThemeSaveOutcome::LocalChanged);
            }
        }
    }

    backup_broken_theme_source(theme_path, id)?;

    let mut base = read_base(theme_path)?;
    if base.get("themeId").and_then(Value::as_str) == Some(id) {
        // If a previous save_cloud_theme crashed between writing theme.yaml and
        // themes/<id>.yaml, theme.yaml already matches the incoming cloud source;
        // do not misclassify that half-applied update as a manual edit.
        let already_matches = value_yaml(&base)
            .ok()
            .is_some_and(|yaml| {
                compiled_theme_has_manual_edits(&source, &yaml).ok() == Some(false)
                    && compile_theme(&source, &yaml)
                        .ok()
                        .and_then(|text| yaml_object(&text).ok())
                        .and_then(|v| v.get("themeHash").cloned())
                        == base.get("themeHash").cloned()
            });
        if !already_matches {
            resolve_manual_theme_edits_unlocked(theme_path)?;
            base = read_base(theme_path)?;
        }
    }

    let active = base.get("themeId").and_then(Value::as_str) == Some(id);
    let src_path = source_path(theme_path, source.id());
    check_store_path(theme_path, &src_path)?;
    let src_content = canonical_source_json(&source)?;
    if let Some(parent) = src_path.parent() {
        fs::create_dir_all(parent).map_err(|error| error.to_string())?;
    }
    if active {
        let compiled_text = compile_theme(&source, &value_yaml(&base)?)?;
        let compiled_yaml: serde_yaml::Value =
            serde_yaml::from_str(&compiled_text).map_err(|error| error.to_string())?;
        let compiled_bytes = serde_yaml::to_string(&compiled_yaml)
            .map_err(|e| format!("序列化主题配置失败: {e}"))?;
        if let Some(parent) = theme_path.parent() {
            fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        }
        // Write compiled theme.yaml first, then library source second, staging both
        // before any rename. On error neither changes; on crash between renames the
        // library source stays old so the next sync finishes converging both files.
        crate::write_two_files_atomic(
            (theme_path, compiled_bytes.as_bytes()),
            (&src_path, src_content.as_bytes()),
        )
        .map_err(|e| format!("写入主题配置失败 {}: {e}", theme_path.display()))?;
    } else {
        write_store_file_atomic(&src_path, &src_content)?;
    }
    if !read_adjustments_for(theme_path, id).is_empty() {
        remove_adjustments_for(theme_path, id)?;
    }
    Ok(CloudThemeSaveOutcome::Saved(source.name().to_owned()))
}

/// Allocate a fresh globally unique `my.<slug>-<10 hex>` theme ID for moving a
/// conflicting local own theme off `old_id`.
pub fn allocate_cloud_move_theme_id(theme_path: &Path, old_id: &str) -> Result<String, String> {
    let _lock = lock_store_at(theme_path, true)?;
    let base = format!(
        "my.{}",
        old_id
            .trim_start_matches("keytao.")
            .trim_start_matches("my.")
    );
    unused_copy_id(theme_path, &base)
}

/// Step 1 of the conflict move rule: write this device's own theme from `old_id`
/// under `new_id` with the next free numbered name, without touching `old_id`,
/// adjustments, or `theme.yaml`. Idempotent if `new_id` already exists on disk.
pub fn copy_own_theme_to_id(
    theme_path: &Path,
    old_id: &str,
    new_id: &str,
) -> Result<(String, String), String> {
    crate::source::validate_theme_id(old_id)?;
    crate::source::validate_theme_id(new_id)?;
    if is_built_in(old_id) || is_built_in(new_id) {
        return Err("Built-in themes cannot be moved as own items".into());
    }
    let _lock = lock_store_at(theme_path, true)?;
    if let Ok(existing) = read_source(theme_path, new_id) {
        return Ok((existing.id().to_owned(), existing.name().to_owned()));
    }
    let mut raw = read_source(theme_path, old_id)?;
    let next_name = unused_copy_name(theme_path, raw.name())?;
    raw.value["meta"]["id"] = json!(new_id);
    raw.value["meta"]["name"] = json!(next_name);
    let copied =
        crate::source::parse_theme_source_json(&crate::share::canonical_json(&raw.value)?)?;
    save_library_source(theme_path, &copied)?;
    Ok((copied.id().to_owned(), copied.name().to_owned()))
}

/// Step 2 of the conflict move rule: move local pointers (`.theme-adjustments.json`
/// and active `theme.yaml`) from `old_id` to `new_id` while keeping the exact visible
/// appearance and quick settings intact. Returns `true` if `theme.yaml` was repointed.
/// Idempotent across crash recovery.
pub fn repoint_theme_references(
    theme_path: &Path,
    old_id: &str,
    new_id: &str,
) -> Result<bool, String> {
    crate::source::validate_theme_id(old_id)?;
    crate::source::validate_theme_id(new_id)?;
    let _lock = lock_store_at(theme_path, true)?;
    check_store_path(theme_path, theme_path)?;

    let old_adj = read_adjustments_for(theme_path, old_id);
    if !old_adj.is_empty() && read_adjustments_for(theme_path, new_id).is_empty() {
        write_adjustments_for(theme_path, new_id, &old_adj)?;
    }

    let base = read_base(theme_path)?;
    if base.get("themeId").and_then(Value::as_str) != Some(old_id) {
        return Ok(false);
    }

    let has_manual = (|| -> Result<bool, String> {
        let Ok(raw_old) = read_source(theme_path, old_id) else {
            return Ok(false);
        };
        let drawn_old = drawn_source_for(Some(theme_path), raw_old.clone(), old_id)?;
        compiled_theme_has_manual_edits_for_pair(&raw_old, &drawn_old, &value_yaml(&base)?)
    })()?;
    if has_manual {
        resolve_manual_theme_edits_unlocked(theme_path)?;
        return Ok(false);
    }

    let raw_new = read_source(theme_path, new_id)?;
    let drawn_new = drawn_source_for(Some(theme_path), raw_new, new_id)?;
    write_compiled(theme_path, &drawn_new, &base)?;
    Ok(true)
}

pub fn export_theme(theme_path: &Path, id: &str) -> Result<ThemeExport, String> {
    let _lock = lock_store_at(theme_path, false)?;
    let base = read_base(theme_path)?;
    let key = adjustments_key_for_id(theme_path, &base, id)?;
    let source = drawn_source_for(Some(theme_path), read_source(theme_path, id)?, &key)?;
    let json = export_theme_source_json(&source)?;
    let share_string = encode_theme_share(&source)?;
    Ok(ThemeExport {
        id: id.into(),
        file_name: format!("{id}.keytao-theme.json"),
        json,
        use_file: share_string.len() > THEME_SHARE_FILE_THRESHOLD,
        share_string,
    })
}

fn resolve_store_import_conflict(
    theme_path: &Path,
    incoming: &ThemeSource,
    overwrite: bool,
) -> Result<ThemeImportResolution, String> {
    let mut resolution =
        resolve_import_conflict(incoming, &installed_sources(theme_path)?, overwrite)?;
    if overwrite
        && !is_built_in(incoming.id())
        && resolution.disposition == ThemeImportDisposition::AlreadyInstalled
        && !read_adjustments_for(theme_path, incoming.id()).is_empty()
    {
        let portable =
            crate::source::parse_theme_source_json(&export_theme_source_json(incoming)?)?;
        resolution = ThemeImportResolution {
            disposition: ThemeImportDisposition::Overwrite,
            source: Some(portable),
        };
    }
    if matches!(
        resolution.disposition,
        ThemeImportDisposition::Install | ThemeImportDisposition::SaveAsCopy
    ) {
        let source = resolution.source.as_mut().unwrap();
        if resolution.disposition == ThemeImportDisposition::SaveAsCopy {
            let base = if is_built_in(incoming.id()) {
                format!("my.{}", incoming.id().trim_start_matches("keytao."))
            } else {
                incoming.id().to_owned()
            };
            source.value["meta"]["id"] = json!(unused_copy_id(theme_path, &base)?);
            *source = crate::source::parse_theme_source_json(&crate::share::canonical_json(
                &source.value,
            )?)?;
        }
        let path = source_path(theme_path, source.id());
        check_store_path(theme_path, &path)?;
        // Invalid source files still reserve their filenames until explicitly overwritten.
        if path.try_exists().map_err(|error| error.to_string())? {
            if overwrite && resolution.disposition == ThemeImportDisposition::Install {
                resolution.disposition = ThemeImportDisposition::Overwrite;
            } else {
                let base = if is_built_in(incoming.id()) {
                    format!("my.{}", incoming.id().trim_start_matches("keytao."))
                } else {
                    incoming.id().to_owned()
                };
                source.value["meta"]["id"] = json!(unused_copy_id(theme_path, &base)?);
                if resolution.disposition == ThemeImportDisposition::Install {
                    source.value["meta"]["name"] = json!(format!(
                        "{}（副本）",
                        source.name().graphemes(true).take(60).collect::<String>()
                    ));
                }
                *source = crate::source::parse_theme_source_json(&crate::share::canonical_json(
                    &source.value,
                )?)?;
                resolution.disposition = ThemeImportDisposition::SaveAsCopy;
            }
        }
    }
    Ok(resolution)
}

pub fn preview_theme_import(theme_path: &Path, text: &str) -> Result<ThemeImportPreview, String> {
    let _lock = lock_store_at(theme_path, false)?;
    let incoming = decode_theme_share(text)?;
    let resolution = resolve_store_import_conflict(theme_path, &incoming, false)?;
    let conflict = resolution.disposition == ThemeImportDisposition::SaveAsCopy;
    Ok(ThemeImportPreview {
        id: incoming.id().into(),
        name: incoming.name().into(),
        can_overwrite: conflict && !is_built_in(incoming.id()),
        conflict,
    })
}

/// Import portable text with the shared conflict rules and original diagnostics.
pub fn import_theme(
    theme_path: &Path,
    text: &str,
    overwrite: bool,
) -> Result<ThemeImportResult, String> {
    let incoming = decode_theme_share(text)?;
    let _lock = lock_store_at(theme_path, true)?;
    check_store_path(theme_path, theme_path)?;
    let resolution = resolve_store_import_conflict(theme_path, &incoming, overwrite)?;
    let source = resolution.source.as_ref().unwrap_or(&incoming);
    let disposition = match resolution.disposition {
        ThemeImportDisposition::Install => "installed",
        ThemeImportDisposition::AlreadyInstalled => "alreadyInstalled",
        ThemeImportDisposition::SaveAsCopy => "copied",
        ThemeImportDisposition::Overwrite => "overwritten",
    };
    if resolution.source.is_some() {
        let base = read_base(theme_path)?;
        let active = base.get("themeId").and_then(Value::as_str) == Some(source.id());
        if active {
            if read_source(theme_path, source.id()).is_ok() {
                resolve_manual_theme_edits_unlocked(theme_path)?;
            } else {
                backup_manual_theme(theme_path)?;
            }
        }
        let original_record = read_adjustments_for(theme_path, source.id());
        let cleared_record = resolution.disposition == ThemeImportDisposition::Overwrite
            && !original_record.is_empty();
        if resolution.disposition == ThemeImportDisposition::Overwrite {
            remove_adjustments_for(theme_path, source.id())?;
        }
        if active {
            let drawn = drawn_source_for(Some(theme_path), source.clone(), source.id())?;
            let write_result = (|| {
                save_library_source(theme_path, source)?;
                write_compiled(theme_path, &drawn, &read_base(theme_path)?)
            })();
            if let Err(error) = write_result {
                if cleared_record {
                    let _ = write_adjustments_for(theme_path, source.id(), &original_record);
                }
                return Err(error);
            }
        } else if let Err(error) = save_library_source(theme_path, source) {
            if cleared_record {
                let _ = write_adjustments_for(theme_path, source.id(), &original_record);
            }
            return Err(error);
        }
    }
    Ok(ThemeImportResult {
        id: source.id().into(),
        name: source.name().into(),
        disposition: disposition.into(),
        renamed_from: (source.id() != incoming.id()).then(|| incoming.id().into()),
        dropped: incoming.report.dropped,
        clamped: incoming.report.clamped,
        unknown: incoming.report.unknown,
        warnings: incoming.report.warnings,
    })
}

/// Migrate a local v2 document and pin every value changed by the new resolver.
/// Local `ui` behavior settings remain in the compilation base, never in source.
pub fn migrate_v2_theme(yaml: &str, id: &str, name: &str) -> Result<ThemeSource, String> {
    let original = yaml_object(yaml)?;
    let mut resolve_doc = original.clone();
    if !resolve_doc["ui"].is_object() {
        resolve_doc["ui"] = json!({});
    }
    if let Some(ui) = resolve_doc["ui"].as_object_mut() {
        for alias in ["color_scheme", "nightMode", "night_mode"] {
            ui.remove(alias);
        }
        ui.insert("colorScheme".into(), json!("auto"));
    }
    let yaml = value_yaml(&resolve_doc)?;
    let mut value = json!({"version": 3, "meta": {"id": id, "name": name, "appearance": "both"}});
    map_legacy_layer(&original, &mut value);
    let compiled = original.get("themeHash").is_some();
    if compiled {
        value.as_object_mut().unwrap().remove("mobile");
        let light = original.pointer("/resolvedUi/light/effectiveColorScheme");
        let dark = original.pointer("/resolvedUi/dark/effectiveColorScheme");
        if light == dark && light.is_some_and(|v| matches!(v.as_str(), Some("light" | "dark"))) {
            value["meta"]["appearance"] = light.unwrap().clone();
        }
    }
    for (variant, alias) in [("light", "light"), ("dark", "night")] {
        if let Some(layer) = original.get(variant).or_else(|| original.get(alias)) {
            let mut mapped = json!({});
            map_legacy_layer(layer, &mut mapped);
            if compiled {
                mapped.as_object_mut().unwrap().remove("mobile");
            }
            value[variant] = mapped;
        }
        if compiled {
            if let Some(ui) = original.pointer(&format!("/resolvedUi/{variant}")) {
                let mut ui = ui.clone();
                crate::source::encode_colors(&mut ui);
                for key in ["accentColor", "cornerRadius", "backgroundColor"] {
                    if let Some(value_ui) = ui.get(key).filter(|v| !v.is_null()) {
                        value[variant]["common"][key] = value_ui.clone();
                    }
                }
            }
        }
    }
    let mut source = parse_source_value(value)?;
    for (variant, scheme) in [
        ("light", EffectiveColorScheme::Light),
        ("dark", EffectiveColorScheme::Dark),
    ] {
        let old = crate::resolve_compiled_theme_yaml(&yaml, scheme);
        let new = resolve_theme_source(&source, scheme);
        let old_flat = resolved_to_flat(&old);
        let new_flat = resolved_to_flat(&new);
        let mut mapped_old = json!({});
        let mut mapped_new = json!({});
        map_legacy_layer(&old_flat, &mut mapped_old);
        map_legacy_layer(&new_flat, &mut mapped_new);
        let differences = difference(&mapped_old, &mapped_new);
        let value = source
            .value
            .as_object_mut()
            .ok_or("Theme source must be an object")?;
        merge(
            value.entry(variant).or_insert_with(|| json!({})),
            &differences,
        );
        source = parse_source_value(source.value)?;
    }
    for (variant, scheme) in [
        ("light", EffectiveColorScheme::Light),
        ("dark", EffectiveColorScheme::Dark),
    ] {
        let old = crate::resolve_compiled_theme_yaml(&yaml, scheme);
        let new = resolve_theme_source(&source, scheme);
        let mut old_mobile = old.mobile;
        let mut new_mobile = new.mobile;
        crate::source::encode_colors(&mut old_mobile);
        crate::source::encode_colors(&mut new_mobile);
        let mobile = difference(&old_mobile, &new_mobile);
        merge(&mut source.value[variant]["mobile"], &mobile);
    }
    parse_source_value(source.value)
}

/// Return the current source's safe path, or `None` for an unmigrated v2 file.
pub fn current_theme_source_path(theme_path: &Path) -> Result<Option<PathBuf>, String> {
    check_store_path(theme_path, theme_path)?;
    let base = read_base(theme_path)?;
    source_path_from_base(theme_path, &base)
}

fn source_path_from_base(theme_path: &Path, base: &Value) -> Result<Option<PathBuf>, String> {
    let Some(id) = base.get("themeId").and_then(Value::as_str) else {
        return Ok(None);
    };
    // Validate before using a document-supplied id as a filename.
    let source =
        parse_source_value(json!({"version": 3, "meta": {"id": id, "name": "Current theme"}}))?;
    Ok(Some(source_path(theme_path, source.id())))
}

/// Per-theme quick-control adjustments kept beside the untouched theme source.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ThemeAdjustments {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accent_color: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub background_color: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub corner_radius: Option<f32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_family: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_weight: Option<crate::FontWeight>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub font_size: Option<f32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub orientation: Option<crate::PanelOrientation>,
}

impl ThemeAdjustments {
    pub fn is_empty(&self) -> bool {
        self.accent_color.is_none()
            && self.background_color.is_none()
            && self.corner_radius.is_none()
            && self.font_family.is_none()
            && self.font_weight.is_none()
            && self.font_size.is_none()
            && self.orientation.is_none()
    }

    pub fn to_changed_controls(&self) -> ChangedControls {
        ChangedControls {
            accent: self.accent_color.is_some(),
            background: self.background_color.is_some(),
            corner_radius: self.corner_radius.is_some(),
            font_family: self.font_family.is_some(),
            font_weight: self.font_weight.is_some(),
            orientation: self.orientation.is_some(),
            font_size: self.font_size.is_some(),
        }
    }

    /// Tolerantly parse a JSON object, ignoring unknown keys and invalid field values.
    pub fn from_tolerant_value(value: &Value) -> Self {
        let Some(map) = value.as_object() else {
            return Self::default();
        };
        Self {
            accent_color: map
                .get("accentColor")
                .and_then(Value::as_str)
                .and_then(|s| crate::normalize_hex_color(s).ok()),
            background_color: map
                .get("backgroundColor")
                .and_then(Value::as_str)
                .and_then(|s| crate::normalize_hex_color(s).ok()),
            corner_radius: map
                .get("cornerRadius")
                .and_then(Value::as_f64)
                .filter(|v| v.is_finite())
                .map(|v| (v as f32).clamp(0.0, 28.0)),
            font_family: map
                .get("fontFamily")
                .and_then(Value::as_str)
                .and_then(normalize_font_family),
            font_weight: map
                .get("fontWeight")
                .and_then(|v| serde_json::from_value::<crate::FontWeight>(v.clone()).ok()),
            font_size: map
                .get("fontSize")
                .and_then(Value::as_f64)
                .filter(|v| v.is_finite())
                .map(|v| {
                    (v as f32).clamp(
                        crate::MIN_CANDIDATE_FONT_SIZE,
                        crate::MAX_CANDIDATE_FONT_SIZE,
                    )
                }),
            orientation: map
                .get("orientation")
                .and_then(|v| serde_json::from_value::<crate::PanelOrientation>(v.clone()).ok()),
        }
    }

    pub fn to_json_value(&self) -> Value {
        serde_json::to_value(self).expect("ThemeAdjustments serializes")
    }
}

/// Sanitize a JSON object into a canonical `ThemeAdjustments` JSON object (preserving `{}`).
pub fn sanitize_theme_adjustments_value(value: &Value) -> Option<Value> {
    if !value.is_object() {
        return None;
    }
    Some(ThemeAdjustments::from_tolerant_value(value).to_json_value())
}

fn normalize_font_family(raw: &str) -> Option<String> {
    let families: Vec<_> = raw
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    if families.is_empty()
        || families.len() > 8
        || families.iter().any(|s| {
            s.chars().count() > 64
                || s.chars().any(|c| {
                    c.is_control()
                        || matches!(c, '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}')
                })
        })
    {
        return None;
    }
    Some(families.join(", "))
}

pub(crate) fn adjustments_path(theme_path: &Path) -> PathBuf {
    source_path(theme_path, SYSTEM_THEME_ID).with_file_name(".theme-adjustments.json")
}

/// Whether the side adjustments file exists as a regular file.
pub fn has_adjustments_file(theme_path: &Path) -> bool {
    let path = adjustments_path(theme_path);
    check_store_path(theme_path, &path).is_ok()
        && fs::symlink_metadata(&path).is_ok_and(|metadata| metadata.is_file())
}

fn read_adjustments_map_for_write(
    theme_path: &Path,
) -> Result<BTreeMap<String, ThemeAdjustments>, String> {
    let path = adjustments_path(theme_path);
    check_store_path(theme_path, &path)?;
    let metadata = match fs::symlink_metadata(&path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(BTreeMap::new()),
        Err(error) => {
            return Err(format!(
                "Inspect theme adjustments {}: {error}",
                path.display()
            ))
        }
    };
    if !metadata.is_file() || metadata.len() >= MAX_ADJUSTMENTS_BYTES as u64 {
        return Err(format!(
            "Invalid or oversized theme adjustments {}",
            path.display()
        ));
    }
    let mut bytes = Vec::new();
    fs::File::open(&path)
        .and_then(|file| file.take(MAX_ADJUSTMENTS_BYTES as u64).read_to_end(&mut bytes))
        .map_err(|error| format!("Read theme adjustments {}: {error}", path.display()))?;
    if bytes.len() >= MAX_ADJUSTMENTS_BYTES {
        return Err(format!(
            "Theme adjustments exceed 64 KiB: {}",
            path.display()
        ));
    }
    let Value::Object(entries) = serde_json::from_slice::<Value>(&bytes)
        .map_err(|error| format!("Parse theme adjustments {}: {error}", path.display()))?
    else {
        return Err(format!(
            "Theme adjustments root must be a JSON object: {}",
            path.display()
        ));
    };
    let mut out = BTreeMap::new();
    for (key, val) in entries {
        if key != DEFAULT_ADJUSTMENTS_KEY && crate::source::validate_theme_id(&key).is_err() {
            continue;
        }
        let record = ThemeAdjustments::from_tolerant_value(&val);
        if !record.is_empty() {
            out.insert(key, record);
        }
    }
    Ok(out)
}

fn read_adjustments_map(theme_path: &Path) -> BTreeMap<String, ThemeAdjustments> {
    read_adjustments_map_for_write(theme_path).unwrap_or_else(|error| {
        eprintln!("Warning: {error}");
        BTreeMap::new()
    })
}

fn read_adjustments_for(theme_path: &Path, key: &str) -> ThemeAdjustments {
    read_adjustments_map(theme_path)
        .remove(key)
        .unwrap_or_default()
}

fn write_adjustments_map(
    theme_path: &Path,
    map: &BTreeMap<String, ThemeAdjustments>,
) -> Result<(), String> {
    let path = adjustments_path(theme_path);
    check_store_path(theme_path, &path)?;
    if let Ok(metadata) = fs::symlink_metadata(&path) {
        if !metadata.is_file() {
            return Err(format!(
                "Theme adjustments path is not a regular file: {}",
                path.display()
            ));
        }
    }
    if map.is_empty() {
        match fs::remove_file(&path) {
            Ok(()) => return Ok(()),
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(error) => {
                return Err(format!(
                    "Remove theme adjustments {}: {error}",
                    path.display()
                ))
            }
        }
    }
    let content = serde_json::to_string(map).map_err(|error| error.to_string())?;
    if content.len() >= MAX_ADJUSTMENTS_BYTES {
        return Err("Theme adjustments exceed 64 KiB".into());
    }
    write_store_file_atomic(&path, &content)
}

fn write_adjustments_for(
    theme_path: &Path,
    key: &str,
    record: &ThemeAdjustments,
) -> Result<(), String> {
    let mut map = read_adjustments_map_for_write(theme_path)?;
    let current = map.get(key).cloned().unwrap_or_default();
    if &current == record {
        return Ok(());
    }
    if record.is_empty() {
        map.remove(key);
    } else {
        map.insert(key.to_owned(), record.clone());
    }
    write_adjustments_map(theme_path, &map)
}

fn remove_adjustments_for(theme_path: &Path, key: &str) -> Result<(), String> {
    let mut map = read_adjustments_map_for_write(theme_path)?;
    if map.remove(key).is_none() {
        return Ok(());
    }
    write_adjustments_map(theme_path, &map)
}

fn adjustments_key_for_id(theme_path: &Path, base: &Value, id: &str) -> Result<String, String> {
    if is_unchosen(theme_path, base)? && id == default_theme_id(Some(theme_path)) {
        Ok(DEFAULT_ADJUSTMENTS_KEY.to_owned())
    } else {
        Ok(id.to_owned())
    }
}

/// The single source-of-truth function that produces "the source that is drawn":
/// untouched theme source + persisted adjustment record for `adjustments_key`.
fn drawn_source_for(
    theme_path: Option<&Path>,
    source: ThemeSource,
    adjustments_key: &str,
) -> Result<ThemeSource, String> {
    let Some(theme_path) = theme_path else {
        return Ok(source);
    };
    let record = read_adjustments_for(theme_path, adjustments_key);
    adjusted(&source, &record)
}

fn read_drawn_source(theme_path: &Path, id: &str) -> Result<ThemeSource, String> {
    let raw = read_source(theme_path, id)?;
    drawn_source_for(Some(theme_path), raw, id)
}

fn drawn_default_source_for(theme_path: Option<&Path>, os: &str) -> Result<ThemeSource, String> {
    let raw = default_theme_source_for(theme_path, os);
    drawn_source_for(theme_path, raw, DEFAULT_ADJUSTMENTS_KEY)
}

fn drawn_default_source(theme_path: Option<&Path>) -> Result<ThemeSource, String> {
    drawn_default_source_for(theme_path, std::env::consts::OS)
}

/// Return the untouched active source and its current adjustment record, or `None` for an
/// unmigrated v2 file.
pub(crate) fn drawn_theme_source_parts(
    theme_path: Option<&Path>,
) -> Result<Option<(ThemeSource, ThemeAdjustments)>, String> {
    let Some(theme_path) = theme_path else {
        return Ok(Some((default_theme_source(None), ThemeAdjustments::default())));
    };
    let base = read_base(theme_path)?;
    if is_unchosen(theme_path, &base)? {
        return Ok(Some((
            default_theme_source(Some(theme_path)),
            read_adjustments_for(theme_path, DEFAULT_ADJUSTMENTS_KEY),
        )));
    }
    let Some(raw) = read_current_theme_source(theme_path)? else {
        return Ok(None);
    };
    let record = read_adjustments_for(theme_path, raw.id());
    Ok(Some((raw, record)))
}

/// The source behind what is drawn now (untouched source + adjustments), or `None` for an
/// unmigrated v2 file.
pub(crate) fn drawn_theme_source(
    theme_path: Option<&Path>,
) -> Result<Option<ThemeSource>, String> {
    let Some((raw, record)) = drawn_theme_source_parts(theme_path)? else {
        return Ok(None);
    };
    adjusted(&raw, &record).map(Some)
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ChangedControls {
    pub accent: bool,
    pub background: bool,
    pub corner_radius: bool,
    pub font_family: bool,
    pub font_weight: bool,
    pub orientation: bool,
    pub font_size: bool,
}

fn active_adjustments_unlocked(theme_path: &Path) -> Result<ThemeAdjustments, String> {
    check_store_path(theme_path, theme_path)?;
    let base = read_base(theme_path)?;
    if is_unchosen(theme_path, &base)? {
        return Ok(read_adjustments_for(theme_path, DEFAULT_ADJUSTMENTS_KEY));
    }
    let Some(id) = base.get("themeId").and_then(Value::as_str) else {
        return Ok(ThemeAdjustments::default());
    };
    Ok(read_adjustments_for(theme_path, id))
}

/// Return the active theme's quick-control adjustments record.
pub fn get_theme_adjustments(theme_path: &Path) -> Result<ThemeAdjustments, String> {
    let _lock = lock_store_at(theme_path, false)?;
    active_adjustments_unlocked(theme_path)
}

/// Remove the quick-control adjustment record for a specific theme id (e.g. when hiding a built-in).
pub fn clear_theme_adjustments(theme_path: &Path, id: &str) -> Result<(), String> {
    crate::source::validate_theme_id(id)?;
    let _lock = lock_store_at(theme_path, true)?;
    check_store_path(theme_path, theme_path)?;
    let original_record = read_adjustments_for(theme_path, id);
    if original_record.is_empty() {
        return Ok(());
    }
    remove_adjustments_for(theme_path, id)?;
    let base = read_base(theme_path)?;
    if !is_unchosen(theme_path, &base)?
        && base.get("themeId").and_then(Value::as_str) == Some(id)
    {
        if let Ok(raw) = read_source(theme_path, id) {
            if let Err(error) = write_compiled(theme_path, &raw, &base) {
                let _ = write_adjustments_for(theme_path, id, &original_record);
                return Err(error);
            }
        }
    }
    Ok(())
}

pub fn current_changed_controls(theme_path: &Path) -> Result<ChangedControls, String> {
    let _lock = lock_store_at(theme_path, false)?;
    Ok(active_adjustments_unlocked(theme_path)?.to_changed_controls())
}

fn apply_single_adjustment(
    record: &mut ThemeAdjustments,
    key: &str,
    value: Option<Value>,
) -> Result<(), String> {
    let value = value.filter(|v| !v.is_null());
    match key {
        "accentColor" => {
            record.accent_color = match value {
                None => None,
                Some(Value::String(s)) => Some(crate::normalize_hex_color(&s)?),
                Some(_) => return Err("accentColor must be a #RRGGBB string".into()),
            };
        }
        "backgroundColor" => {
            record.background_color = match value {
                None => None,
                Some(Value::String(s)) => Some(crate::normalize_hex_color(&s)?),
                Some(_) => return Err("backgroundColor must be a #RRGGBB string".into()),
            };
        }
        "cornerRadius" => {
            record.corner_radius = match value {
                None => None,
                Some(Value::Number(n)) => {
                    let v = n
                        .as_f64()
                        .ok_or_else(|| "cornerRadius must be a finite number".to_string())?;
                    Some(crate::normalize_corner_radius(v as f32)?)
                }
                Some(_) => return Err("cornerRadius must be a number".into()),
            };
        }
        "fontFamily" => {
            record.font_family = match value {
                None => None,
                Some(Value::String(s)) if s.trim().is_empty() => None,
                Some(Value::String(s)) => Some(
                    normalize_font_family(&s)
                        .ok_or_else(|| "fontFamily contains invalid font names".to_string())?,
                ),
                Some(_) => return Err("fontFamily must be a string".into()),
            };
        }
        "fontWeight" => {
            record.font_weight = match value {
                None => None,
                Some(val @ Value::String(_)) => Some(
                    serde_json::from_value(val)
                        .map_err(|_| "fontWeight must be a valid font weight".to_string())?,
                ),
                Some(_) => return Err("fontWeight must be a string".into()),
            };
        }
        "fontSize" => {
            record.font_size = match value {
                None => None,
                Some(Value::Number(n)) => {
                    let v = n
                        .as_f64()
                        .ok_or_else(|| "fontSize must be a finite number".to_string())?;
                    Some(crate::normalize_candidate_font_size(v as f32)?)
                }
                Some(_) => return Err("fontSize must be a number".into()),
            };
        }
        "orientation" => {
            record.orientation = match value {
                None => None,
                Some(val @ Value::String(_)) => Some(
                    serde_json::from_value(val)
                        .map_err(|_| "orientation must be horizontal or vertical".to_string())?,
                ),
                Some(_) => return Err("orientation must be a string".into()),
            };
        }
        _ => return Err(format!("Unsupported theme adjustment key: {key}")),
    }
    Ok(())
}

/// Set or reset one quick-control adjustment on the active theme.
/// Writes the adjustment record first, then atomically compiles `theme.yaml`.
pub fn set_theme_adjustment(
    theme_path: &Path,
    key: &str,
    value: Option<Value>,
) -> Result<ThemeAdjustments, String> {
    // Validate key and value before any migration or filesystem writes.
    let mut probe = ThemeAdjustments::default();
    apply_single_adjustment(&mut probe, key, value.clone())?;

    let _lock = lock_store_at(theme_path, true)?;
    resolve_manual_theme_edits_unlocked(theme_path)?;
    let base = read_base(theme_path)?;
    let was_unchosen = is_unchosen(theme_path, &base)?;
    let (raw_source, adj_key) = if was_unchosen {
        (
            default_theme_source(Some(theme_path)),
            DEFAULT_ADJUSTMENTS_KEY.to_owned(),
        )
    } else {
        let id = base
            .get("themeId")
            .and_then(Value::as_str)
            .ok_or("Missing current theme source")?
            .to_owned();
        (read_source(theme_path, &id)?, id)
    };
    let mut record = read_adjustments_for(theme_path, &adj_key);
    let original_record = record.clone();
    apply_single_adjustment(&mut record, key, value)?;
    let drawn = adjusted(&raw_source, &record)?;
    let changed = record != original_record;
    if changed {
        write_adjustments_for(theme_path, &adj_key, &record)?;
    }
    let compiled_result = if was_unchosen {
        write_compiled_unchosen(theme_path, &base)
    } else {
        write_compiled(theme_path, &drawn, &base)
    };
    if let Err(error) = compiled_result {
        if changed {
            let _ = write_adjustments_for(theme_path, &adj_key, &original_record);
        }
        return Err(error);
    }
    Ok(record)
}

/// Apply a synced theme id and/or adjustments record according to the sync contract.
/// Returns whether the target theme exists here (and was applied).
pub fn apply_synced_theme(
    theme_path: &Path,
    theme_id: Option<&str>,
    adjustments_json: Option<&str>,
) -> Result<bool, String> {
    apply_synced_theme_for(theme_path, theme_id, adjustments_json, std::env::consts::OS)
}

pub(crate) fn apply_synced_theme_for(
    theme_path: &Path,
    theme_id: Option<&str>,
    adjustments_json: Option<&str>,
    os: &str,
) -> Result<bool, String> {
    let incoming_record = match adjustments_json {
        None => None,
        Some(raw) => {
            let parsed: Value = serde_json::from_str(raw)
                .map_err(|error| format!("Invalid theme adjustments JSON: {error}"))?;
            if !parsed.is_object() {
                return Err("Theme adjustments must be a JSON object".into());
            }
            Some(ThemeAdjustments::from_tolerant_value(&parsed))
        }
    };
    let theme_id = theme_id.map(str::trim).filter(|id| !id.is_empty());

    let _lock = lock_store_at(theme_path, true)?;
    check_store_path(theme_path, theme_path)?;

    if let Some(id) = theme_id {
        let Ok(raw_source) = read_source(theme_path, id) else {
            return Ok(false);
        };
        resolve_manual_theme_edits_unlocked(theme_path)?;
        let original_record = read_adjustments_for(theme_path, id);
        let effective = match incoming_record {
            Some(record) => {
                write_adjustments_for(theme_path, id, &record)?;
                record
            }
            None => original_record.clone(),
        };
        let drawn = adjusted(&raw_source, &effective)?;
        if let Err(error) = write_compiled(theme_path, &drawn, &read_base(theme_path)?) {
            if effective != original_record {
                let _ = write_adjustments_for(theme_path, id, &original_record);
            }
            return Err(error);
        }
        return Ok(true);
    }

    let base = read_base(theme_path)?;
    if !is_unchosen(theme_path, &base)? {
        return Ok(false);
    }
    if let Some(record) = incoming_record {
        resolve_manual_theme_edits_unlocked(theme_path)?;
        let original_record = read_adjustments_for(theme_path, DEFAULT_ADJUSTMENTS_KEY);
        write_adjustments_for(theme_path, DEFAULT_ADJUSTMENTS_KEY, &record)?;
        if let Err(error) = write_compiled_unchosen_for(theme_path, os, &read_base(theme_path)?) {
            if record != original_record {
                let _ = write_adjustments_for(
                    theme_path,
                    DEFAULT_ADJUSTMENTS_KEY,
                    &original_record,
                );
            }
            return Err(error);
        }
    }
    Ok(true)
}

/// Whether nobody picked the shown accent via quick controls.
pub fn accent_comes_with_theme(theme_path: &Path, _ui: &crate::UiTheme) -> bool {
    let Ok(Some((_, record))) = drawn_theme_source_parts(Some(theme_path)) else {
        return false;
    };
    record.accent_color.is_none()
}

/// Read the active v3 source without performing a migration or any writes.
pub fn read_current_theme_source(theme_path: &Path) -> Result<Option<ThemeSource>, String> {
    let Some(path) = current_theme_source_path(theme_path)? else {
        return Ok(None);
    };
    read_source(
        theme_path,
        path.file_stem()
            .and_then(|id| id.to_str())
            .ok_or("Invalid theme filename")?,
    )
    .map(Some)
}

fn editor_snapshot_unlocked(
    theme_path: &Path,
    platform: crate::editor::EditorPlatform,
) -> Result<String, String> {
    check_store_path(theme_path, theme_path)?;
    let base = read_base(theme_path)?;
    let yaml = value_yaml(&base)?;
    let unchosen = is_unchosen(theme_path, &base)?;
    let stored_source = read_current_theme_source(theme_path)?;
    let has_stored_source = stored_source.is_some() && !unchosen;
    let (mut source, raw_source, changed_controls) = match stored_source {
        _ if unchosen => {
            let raw = default_theme_source(Some(theme_path));
            (
                drawn_source_for(Some(theme_path), raw.clone(), DEFAULT_ADJUSTMENTS_KEY)?,
                Some(raw),
                read_adjustments_for(theme_path, DEFAULT_ADJUSTMENTS_KEY).to_changed_controls(),
            )
        }
        Some(raw) => {
            let record = read_adjustments_for(theme_path, raw.id());
            (
                drawn_source_for(Some(theme_path), raw.clone(), raw.id())?,
                Some(raw),
                record.to_changed_controls(),
            )
        }
        None => (
            migrate_v2_theme(&yaml, CURRENT_THEME_ID, MIGRATED_THEME_NAME)?,
            None,
            ChangedControls::default(),
        ),
    };
    if has_stored_source
        && raw_source.as_ref().map_or_else(
            || compiled_theme_has_manual_edits(&source, &yaml),
            |raw| compiled_theme_has_manual_edits_for_pair(raw, &source, &yaml),
        )?
    {
        let id = unused_preview_copy_id(theme_path, CURRENT_THEME_ID)?;
        source = preserve_manual_changes(source.clone(), &base, &id).unwrap_or(source);
    }
    let local = crate::resolve_compiled_theme_yaml(&yaml, EffectiveColorScheme::Light).ui;
    let resolved = |scheme| {
        let mut theme = resolve_theme_source(&source, scheme);
        theme
            .font
            .resolve_family_in(Some(&crate::font_resolution::user_fonts_dir(theme_path)));
        theme.ui.color_scheme = local.color_scheme;
        theme.ui.embedded_composition = local.embedded_composition;
        theme.ui.hide_candidate_panel = local.hide_candidate_panel;
        theme.ui.show_tray_mode_indicator = local.show_tray_mode_indicator;
        theme.ui.candidate_panel_max_width = local.candidate_panel_max_width;
        theme
    };
    let source: Value = serde_json::from_str(&canonical_source_json(&source)?)
        .map_err(|error| error.to_string())?;
    serde_json::to_string(&json!({
        "source": source,
        "resolvedLight": resolved(EffectiveColorScheme::Light),
        "resolvedDark": resolved(EffectiveColorScheme::Dark),
        "colorScheme": local.color_scheme,
        "capabilities": crate::editor::editor_capabilities(platform),
        "changedControls": changed_controls,
    }))
    .map_err(|error| error.to_string())
}

/// Read the editor source and both resolved variants without mutating files.
pub fn get_theme_editor(
    theme_path: &Path,
    platform: crate::editor::EditorPlatform,
) -> Result<String, String> {
    let _lock = lock_store_at(theme_path, false)?;
    editor_snapshot_unlocked(theme_path, platform)
}

/// Save one appearance-specific edit in the full theme editor.
/// Starts from the adjusted look, bakes adjustments + edit into the theme (in place for an own
/// theme, or into a new copy for a built-in theme), and removes the old adjustment record.
pub fn update_theme_editor(
    theme_path: &Path,
    platform: crate::editor::EditorPlatform,
    target: &str,
    path: &str,
    value: Option<Value>,
) -> Result<String, String> {
    // Validate before any migration, backup, or fork can write to the store.
    crate::editor::edit_theme_source_field(
        &default_theme_source(Some(theme_path)),
        target,
        path,
        value.clone(),
    )?;
    let _lock = lock_store_at(theme_path, true)?;
    resolve_manual_theme_edits_unlocked(theme_path)?;
    let base = read_base(theme_path)?;
    let old_key = if is_unchosen(theme_path, &base)? {
        DEFAULT_ADJUSTMENTS_KEY.to_owned()
    } else {
        base.get("themeId")
            .and_then(Value::as_str)
            .unwrap_or(DEFAULT_ADJUSTMENTS_KEY)
            .to_owned()
    };
    let source = drawn_theme_source(Some(theme_path))?.ok_or("Missing current theme source")?;
    let mut next = crate::editor::edit_theme_source_field(&source, target, path, value)?;
    let changed = canonical_source_json(&source)? != canonical_source_json(&next)?;
    if changed {
        let forked = is_built_in(source.id());
        if forked {
            let (id, name) = fork_identity(theme_path, &source)?;
            next.value["meta"]["id"] = json!(id);
            next.value["meta"]["name"] = json!(name);
            next = parse_source_value(next.value)?;
        }
        let original_record = read_adjustments_for(theme_path, &old_key);
        let original_source_bytes = (!forked)
            .then(|| fs::read(source_path(theme_path, next.id())).ok())
            .flatten();
        save_library_source(theme_path, &next)?;
        if let Err(error) = remove_adjustments_for(theme_path, &old_key) {
            if forked {
                let _ = fs::remove_file(source_path(theme_path, next.id()));
            } else if let Some(bytes) = original_source_bytes {
                let _ = fs::write(source_path(theme_path, next.id()), bytes);
            }
            return Err(error);
        }
        if let Err(error) = write_compiled(theme_path, &next, &base) {
            let _ = write_adjustments_for(theme_path, &old_key, &original_record);
            if forked {
                let _ = fs::remove_file(source_path(theme_path, next.id()));
            } else if let Some(bytes) = original_source_bytes {
                let _ = fs::write(source_path(theme_path, next.id()), bytes);
            }
            return Err(error);
        }
    }
    editor_snapshot_unlocked(theme_path, platform)
}

/// Appearance selection is local; it never replays source styling values.
pub fn set_theme_editor_color_scheme(
    theme_path: &Path,
    platform: crate::editor::EditorPlatform,
    color_scheme: Option<UiColorScheme>,
) -> Result<String, String> {
    let _lock = lock_store_at(theme_path, true)?;
    check_store_path(theme_path, theme_path)?;
    let (mut base, _) = read_yaml_for_update(theme_path)?;
    let root = base.as_mapping_mut().ok_or("Theme must be a mapping")?;
    let ui = root
        .entry(serde_yaml::Value::String("ui".into()))
        .or_insert_with(|| serde_yaml::Value::Mapping(serde_yaml::Mapping::new()))
        .as_mapping_mut()
        .ok_or("Theme UI must be a mapping")?;
    for alias in ["color_scheme", "nightMode", "night_mode"] {
        ui.remove(serde_yaml::Value::String(alias.into()));
    }
    if let Some(color_scheme) = color_scheme {
        ui.insert(
            serde_yaml::Value::String("colorScheme".into()),
            serde_yaml::to_value(color_scheme).map_err(|error| error.to_string())?,
        );
    } else {
        ui.remove(serde_yaml::Value::String("colorScheme".into()));
    }
    crate::write_theme_yaml_atomic(theme_path, &base)?;
    editor_snapshot_unlocked(theme_path, platform)
}

/// Perform or resume the one-time migration without replacing existing sources.
/// Rebuild from the compiled appearance when the active source was removed.
/// Also move a legacy keyboard block only when `keyboard.yaml` does not exist.
#[cfg(test)]
fn migrate_current_theme_once(theme_path: &Path) -> Result<bool, String> {
    migrate_current_theme_once_for(theme_path, std::env::consts::OS)
}

#[cfg(test)]
fn migrate_current_theme_once_for(theme_path: &Path, os: &str) -> Result<bool, String> {
    let _lock = lock_store_at(theme_path, true)?;
    check_store_path(theme_path, theme_path)?;
    let (base, _) = read_base_for_update(theme_path)?;
    migrate_theme_from_base_for(theme_path, &base, os)
}

fn migrate_retired_to_own_copy(
    theme_path: &Path,
    base: &Value,
    retired: ThemeSource,
    old_id: &str,
) -> Result<bool, String> {
    let old_name = retired.name().to_owned();
    let slug = old_id.trim_start_matches("keytao.");
    let copy_id = unused_copy_id(theme_path, &format!("my.{slug}"))?;
    let yaml = value_yaml(base)?;
    let old_adj = read_adjustments_for(theme_path, old_id);
    let drawn_retired = adjusted(&retired, &old_adj)?;
    let has_manual = compiled_theme_has_manual_edits_for_pair(&retired, &drawn_retired, &yaml)?;
    let (mut migrated, carried_adj) = if has_manual {
        let copy = preserve_manual_changes(drawn_retired, base, &copy_id)
            .or_else(|_| migrate_v2_theme(&yaml, &copy_id, &old_name))?;
        (copy, ThemeAdjustments::default())
    } else {
        (retired, old_adj.clone())
    };
    migrated.value["meta"]["id"] = json!(copy_id);
    migrated.value["meta"]["name"] = json!(old_name);
    let migrated = parse_source_value(migrated.value)?;
    let drawn_copy = adjusted(&migrated, &carried_adj)?;
    save_library_source(theme_path, &migrated)?;
    if !carried_adj.is_empty() {
        write_adjustments_for(theme_path, &copy_id, &carried_adj)?;
    }
    if let Err(error) = write_compiled(theme_path, &drawn_copy, base) {
        if !carried_adj.is_empty() {
            let _ = remove_adjustments_for(theme_path, &copy_id);
        }
        let _ = fs::remove_file(source_path(theme_path, migrated.id()));
        return Err(error);
    }
    if !old_adj.is_empty() {
        let _ = remove_adjustments_for(theme_path, old_id);
    }
    Ok(true)
}

fn migrate_adjustments_to_default(theme_path: &Path, old_id: &str) -> Result<(), String> {
    let old_adj = read_adjustments_for(theme_path, old_id);
    if old_adj.is_empty() {
        return Ok(());
    }
    let mut target = read_adjustments_for(theme_path, DEFAULT_ADJUSTMENTS_KEY);
    if target.accent_color.is_none() {
        target.accent_color = old_adj.accent_color;
    }
    if target.background_color.is_none() {
        target.background_color = old_adj.background_color;
    }
    if target.corner_radius.is_none() {
        target.corner_radius = old_adj.corner_radius;
    }
    if target.font_family.is_none() {
        target.font_family = old_adj.font_family;
    }
    if target.font_weight.is_none() {
        target.font_weight = old_adj.font_weight;
    }
    if target.font_size.is_none() {
        target.font_size = old_adj.font_size;
    }
    if target.orientation.is_none() {
        target.orientation = old_adj.orientation;
    }
    write_adjustments_for(theme_path, DEFAULT_ADJUSTMENTS_KEY, &target)?;
    remove_adjustments_for(theme_path, old_id)?;
    Ok(())
}

fn migrate_theme_from_base(theme_path: &Path, base: &Value) -> Result<bool, String> {
    migrate_theme_from_base_for(theme_path, base, std::env::consts::OS)
}

fn migrate_theme_from_base_for(theme_path: &Path, base: &Value, os: &str) -> Result<bool, String> {
    let theme_id = base.get("themeId").and_then(Value::as_str);
    if theme_id.and_then(built_in_yaml).is_some() {
        return Ok(false);
    }
    if is_unchosen(theme_path, base)? {
        extract_legacy_keyboard(theme_path, base)?;
        return write_compiled_unchosen_if_changed_for(theme_path, os, base);
    }
    if let Some(id) = theme_id.filter(|id| is_built_in(id)) {
        if id == OLD_SYSTEM_DEFAULT_THEME_ID {
            if has_compiled_manual_edits(base)? {
                let copy_id = unused_copy_id(theme_path, "my.system")?;
                let source = migrate_v2_theme(&value_yaml(base)?, &copy_id, "系统默认")?;
                save_source_and_compile(theme_path, &source, base)?;
                let _ = remove_adjustments_for(theme_path, id);
                return Ok(true);
            }
            migrate_adjustments_to_default(theme_path, id)?;
            return write_compiled_unchosen_if_changed_for(theme_path, os, base);
        }
        if id == OLD_STANDARD_THEME_ID {
            let standard = crate::default_look::source();
            let old_adj = read_adjustments_for(theme_path, id);
            let drawn_standard = adjusted(&standard, &old_adj)?;
            if compiled_theme_has_manual_edits_for_pair(
                &standard,
                &drawn_standard,
                &value_yaml(base)?,
            )? {
                return migrate_retired_to_own_copy(theme_path, base, standard, id);
            }
            migrate_adjustments_to_default(theme_path, id)?;
            return write_compiled_unchosen_if_changed_for(theme_path, os, base);
        }
        if let Some(retired) = retired_theme_source(id) {
            return migrate_retired_to_own_copy(theme_path, base, retired, id);
        }
        // Unknown keytao.* id that no version ever knew falls back to the platform default.
        return write_compiled_unchosen_if_changed_for(theme_path, os, base);
    }
    if let Some(path) = source_path_from_base(theme_path, base)? {
        if path
            .try_exists()
            .map_err(|e| format!("Read theme source {}: {e}", path.display()))?
        {
            return Ok(false);
        }
    }
    let yaml = value_yaml(base)?;
    let path = source_path(theme_path, CURRENT_THEME_ID);
    let id = if path
        .try_exists()
        .map_err(|e| format!("Read theme source {}: {e}", path.display()))?
    {
        unused_copy_id(theme_path, CURRENT_THEME_ID)?
    } else {
        CURRENT_THEME_ID.into()
    };
    let source = migrate_v2_theme(&yaml, &id, MIGRATED_THEME_NAME)?;
    save_source_and_compile(theme_path, &source, base)?;
    Ok(true)
}

/// Refresh an installed source at App startup without overwriting manual edits.
/// A conflicting compiled file is left intact for `resolve_manual_theme_edits_unlocked`.
pub fn refresh_current_theme(theme_path: &Path) -> Result<bool, String> {
    check_store_path(theme_path, theme_path)?;
    if read_base_document(theme_path)?.1 {
        return Ok(false);
    }
    let _lock = lock_store_at(theme_path, true)?;
    refresh_current_theme_unlocked_for(theme_path, std::env::consts::OS)
}

fn refresh_current_theme_unlocked_for(theme_path: &Path, os: &str) -> Result<bool, String> {
    check_store_path(theme_path, theme_path)?;
    if read_base_document(theme_path)?.1 {
        return Ok(false);
    }
    let (base, _) = read_base_for_update(theme_path)?;
    if migrate_theme_from_base_for(theme_path, &base, os)? {
        return Ok(true);
    }
    if is_unchosen(theme_path, &base)? {
        return Ok(false);
    }
    let (raw, source) = if base.get("themeId").and_then(Value::as_str) == Some(SYSTEM_THEME_ID) {
        let Some(raw) = system_source(theme_path) else {
            return write_compiled_unchosen_if_changed_for(theme_path, os, &base);
        };
        let drawn = drawn_source_for(Some(theme_path), raw.clone(), SYSTEM_THEME_ID)?;
        (raw, drawn)
    } else {
        let id = base
            .get("themeId")
            .and_then(Value::as_str)
            .ok_or("Missing current theme source")?;
        let raw = read_source(theme_path, id)?;
        let drawn = drawn_source_for(Some(theme_path), raw.clone(), id)?;
        (raw, drawn)
    };
    let base = read_base(theme_path)?;
    let yaml = value_yaml(&base)?;
    if compiled_theme_has_manual_edits_for_pair(&raw, &source, &yaml)? {
        return Ok(false);
    }
    let compiled = compile_theme(&source, &yaml)?;
    let compiled: serde_yaml::Value = serde_yaml::from_str(&compiled).map_err(|e| e.to_string())?;
    if serde_yaml::to_value(&base).map_err(|e| e.to_string())? == compiled {
        return Ok(false);
    }
    crate::write_theme_yaml_atomic(theme_path, &compiled)?;
    Ok(true)
}

/// Store the Android system palette and refresh the compiled theme when selected or unchosen.
pub fn set_system_palette(theme_path: &Path, palette: Option<&str>) -> Result<bool, String> {
    set_system_palette_for(theme_path, palette, std::env::consts::OS)
}

fn set_system_palette_for(
    theme_path: &Path,
    palette: Option<&str>,
    os: &str,
) -> Result<bool, String> {
    let _lock = lock_store_at(theme_path, true)?;
    check_store_path(theme_path, theme_path)?;
    let path = system_palette_path(theme_path);
    check_store_path(theme_path, &path)?;
    let canonical = palette.map(normalize_palette).transpose()?;
    if let Some(canonical) = &canonical {
        if read_system_palette(&path)?.as_deref() == Some(canonical.as_bytes()) {
            return Ok(false);
        }
    } else if !path
        .try_exists()
        .map_err(|error| format!("Inspect system palette {}: {error}", path.display()))?
    {
        return Ok(false);
    }
    let base = read_base(theme_path)?;
    let active = base.get("themeId").and_then(Value::as_str) == Some(SYSTEM_THEME_ID)
        || (os == "android" && is_unchosen(theme_path, &base)?);
    if let Some(canonical) = canonical {
        write_store_file_atomic(&path, &canonical)?;
    } else {
        match fs::remove_file(&path) {
            Ok(()) => (),
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
            Err(error) => return Err(format!("Remove system palette {}: {error}", path.display())),
        }
    }
    if active {
        refresh_current_theme_unlocked_for(theme_path, os)?;
    }
    Ok(true)
}

/// Detect manual changes to compiled appearance. An intact compiled hash lets
/// source edits and defaults upgrades recompile without a false conflict.
/// Local UI flags can be edited independently without causing a source conflict.
pub fn compiled_theme_has_manual_edits(
    source: &ThemeSource,
    compiled_yaml: &str,
) -> Result<bool, String> {
    let actual = yaml_object(compiled_yaml)?;
    if ["accentColor", "cornerRadius", "backgroundColor"]
        .iter()
        .any(|key| actual["ui"].get(*key).is_some())
    {
        return Ok(true);
    }
    if let Some(hash) = actual.get("compiledHash").and_then(Value::as_str) {
        return Ok(hash != crate::source::compiled_appearance_hash(&actual)?);
    }
    let expected = yaml_object(&compile_theme(source, compiled_yaml)?)?;
    if actual.get("themeHash") != expected.get("themeHash") {
        return Ok(true);
    }
    for key in [
        "font",
        "panel",
        "candidate",
        "navigation",
        "modeHint",
        "light",
        "dark",
        "mobile",
    ] {
        if actual.get(key) != expected.get(key) {
            return Ok(true);
        }
    }
    for variant in ["light", "dark"] {
        for key in [
            "accentColor",
            "cornerRadius",
            "backgroundColor",
            "effectiveColorScheme",
        ] {
            if actual["resolvedUi"][variant].get(key) != expected["resolvedUi"][variant].get(key) {
                return Ok(true);
            }
        }
    }
    Ok(false)
}

/// Like `compiled_theme_has_manual_edits`, but also recognizes a clean legacy
/// `theme.yaml` (without `compiledHash`) compiled from the untouched `raw`
/// source before an adjustment record was written, so startup can self-repair it.
fn compiled_theme_has_manual_edits_for_pair(
    raw: &ThemeSource,
    drawn: &ThemeSource,
    compiled_yaml: &str,
) -> Result<bool, String> {
    if !compiled_theme_has_manual_edits(drawn, compiled_yaml)? {
        return Ok(false);
    }
    let actual = yaml_object(compiled_yaml)?;
    if actual.get("compiledHash").is_none()
        && !compiled_theme_has_manual_edits(raw, compiled_yaml)?
    {
        return Ok(false);
    }
    Ok(true)
}

/// Resolve a compiled-file conflict by saving the current v2 look as a new source.
/// Return the active source path. Unrepresentable edits are backed up beside the
/// compilation and logged before reapplying the source. A failed backup leaves the
/// original files untouched.
fn resolve_manual_theme_edits_unlocked(theme_path: &Path) -> Result<PathBuf, String> {
    check_store_path(theme_path, theme_path)?;
    let (mut base, backup) = read_base_for_update(theme_path)?;
    if migrate_theme_from_base(theme_path, &base)? {
        base = read_base(theme_path)?;
    }
    if is_unchosen(theme_path, &base)? {
        let source = drawn_default_source(Some(theme_path))?;
        if backup.is_some() {
            write_compiled_unchosen(theme_path, &base)?;
        }
        return Ok(source_path(theme_path, source.id()));
    }
    let id = base
        .get("themeId")
        .and_then(Value::as_str)
        .ok_or("Missing current theme source")?;
    let raw = read_source(theme_path, id)?;
    let source = drawn_source_for(Some(theme_path), raw.clone(), id)?;
    let yaml = value_yaml(&base)?;
    if !compiled_theme_has_manual_edits_for_pair(&raw, &source, &yaml)? {
        if backup.is_some() {
            write_compiled(theme_path, &source, &base)?;
        }
        return Ok(source_path(theme_path, source.id()));
    }
    let id = unused_copy_id(theme_path, CURRENT_THEME_ID)?;
    let next = match preserve_manual_changes(source.clone(), &base, &id) {
        Ok(copy) => copy,
        Err(error) => {
            let backup = match &backup {
                Some(path) => path.clone(),
                None => backup_manual_theme(theme_path)?,
            };
            eprintln!(
                "Warning: {error}; manual theme backed up to {}; continuing from the source",
                backup.display()
            );
            source
        }
    };
    save_source_and_compile(theme_path, &next, &base)?;
    Ok(source_path(theme_path, next.id()))
}

fn backup_manual_theme(theme_path: &Path) -> Result<PathBuf, String> {
    let content = fs::read(theme_path).map_err(|e| e.to_string())?;
    let mut timestamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_err(|e| e.to_string())?
        .as_secs();
    loop {
        let mut name = theme_path
            .file_name()
            .ok_or("Missing theme filename")?
            .to_os_string();
        name.push(format!(".manual-{timestamp}.bak"));
        let backup = theme_path.with_file_name(name);
        match fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&backup)
        {
            Ok(mut file) => {
                file.write_all(&content)
                    .and_then(|()| file.sync_all())
                    .map_err(|e| format!("Back up manual theme {}: {e}", backup.display()))?;
                return Ok(backup);
            }
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                timestamp = timestamp
                    .checked_add(1)
                    .ok_or("Theme backup timestamp overflow")?;
            }
            Err(error) => {
                return Err(format!(
                    "Back up manual theme {}: {error}",
                    backup.display()
                ))
            }
        }
    }
}

fn preserve_manual_changes(
    mut source: ThemeSource,
    actual: &Value,
    id: &str,
) -> Result<ThemeSource, String> {
    if actual.get("ui").is_some_and(|v| !v.is_object()) {
        return Err("Local UI settings must be a mapping; original files were preserved".into());
    }
    let expected = yaml_object(&compile_theme(&source, &value_yaml(actual)?)?)?;
    for (variant, scheme) in [
        ("light", EffectiveColorScheme::Light),
        ("dark", EffectiveColorScheme::Dark),
    ] {
        let actual = compiled_variant_for_migration(actual, scheme)?;
        let expected = compiled_variant_for_migration(&expected, scheme)?;
        let mut changed = difference(&actual, &expected);
        for (axis, sides) in [
            ("paddingX", ["paddingLeft", "paddingRight"]),
            ("paddingY", ["paddingTop", "paddingBottom"]),
        ] {
            if changed["panel"].get(axis).is_some() {
                for side in sides {
                    changed["panel"][side] = actual["panel"][side].clone();
                }
            }
        }
        let mut mapped = json!({});
        map_legacy_layer(&changed, &mut mapped);
        if let Some(selected) = mapped
            .pointer_mut("/mobile/keyboard/keyStates/selected")
            .and_then(Value::as_object_mut)
        {
            selected.remove("softBackground");
        }
        let mut partial = json!({"version":3,"meta":{"id":"my.validate","name":"Validate"}});
        partial[variant] = mapped;
        let partial = parse_source_value(partial)?;
        if let Some(patch) = partial.valid.get(variant) {
            merge(&mut source.value[variant], patch);
        }
    }
    source.value["meta"]["id"] = Value::String(id.into());
    source.value["meta"]["name"] = Value::String(format!("{} (copy)", source.name()));
    source = parse_source_value(source.value)?;
    // Compiled mobile colors can stay unchanged when a desktop knob is edited.
    for (variant, scheme) in [
        ("light", EffectiveColorScheme::Light),
        ("dark", EffectiveColorScheme::Dark),
    ] {
        let actual = compiled_variant_for_migration(actual, scheme)?;
        let mut expected = resolve_theme_source(&source, scheme).mobile;
        crate::source::encode_colors(&mut expected);
        let mobile = difference(&actual["mobile"], &expected);
        if mobile.as_object().is_some_and(|v| !v.is_empty()) {
            merge(&mut source.value[variant]["mobile"], &mobile);
        }
    }
    let source = parse_source_value(source.value)?;
    let mut candidate = yaml_object(&compile_theme(&source, &value_yaml(actual)?)?)?;
    let mut actual = actual.clone();
    for value in [&mut candidate, &mut actual] {
        value["ui"]["colorScheme"] = json!("auto");
    }
    let candidate = value_yaml(&candidate)?;
    let actual = value_yaml(&actual)?;
    for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
        let expected =
            crate::resolved_theme_json(&crate::resolve_compiled_theme_yaml(&actual, scheme))
                .map_err(|e| e.to_string())?;
        let compiled =
            crate::resolved_theme_json(&crate::resolve_compiled_theme_yaml(&candidate, scheme))
                .map_err(|e| e.to_string())?;
        if compiled != expected {
            return Err("Manual theme changes cannot be represented by a v3 source; original files were preserved".into());
        }
    }
    Ok(source)
}

fn compiled_variant_for_migration(
    root: &Value,
    scheme: EffectiveColorScheme,
) -> Result<Value, String> {
    let mut legacy = root.clone();
    legacy["ui"]["colorScheme"] = json!("auto");
    let theme = crate::resolve_compiled_theme_yaml(&value_yaml(&legacy)?, scheme);
    let mut flat = resolved_to_flat(&theme);
    flat["ui"] = serde_json::to_value(&theme.ui).map_err(|e| e.to_string())?;
    crate::source::encode_colors(&mut flat["ui"]);
    let mut mobile = theme.mobile;
    if let Some(base) = root.get("mobile") {
        merge(&mut mobile, base);
    }
    let variant = if scheme == EffectiveColorScheme::Dark {
        "dark"
    } else {
        "light"
    };
    if let Some(variant) = root.get(variant).or_else(|| {
        if variant == "dark" {
            root.get("night")
        } else {
            None
        }
    }) {
        if let Some(patch) = variant.get("mobile") {
            merge(&mut mobile, patch);
        }
    }
    crate::source::encode_colors(&mut mobile);
    flat["mobile"] = mobile;
    Ok(flat)
}

pub(crate) fn write_source_settings(
    theme_path: &Path,
    color_scheme: UiColorScheme,
    accent_color: Option<String>,
    corner_radius: Option<Option<f32>>,
    background_color: Option<String>,
    orientation: Option<crate::PanelOrientation>,
    font_size: Option<f32>,
    changed_fields: Option<u8>,
) -> Result<(), String> {
    let _lock = lock_store_at(theme_path, true)?;
    resolve_manual_theme_edits_unlocked(theme_path)?;
    let mut base = read_base(theme_path)?;
    let was_unchosen = is_unchosen(theme_path, &base)?;
    let (raw_source, adj_key) = if was_unchosen {
        (
            default_theme_source(Some(theme_path)),
            DEFAULT_ADJUSTMENTS_KEY.to_owned(),
        )
    } else {
        let id = base
            .get("themeId")
            .and_then(Value::as_str)
            .ok_or("Missing current theme source")?
            .to_owned();
        (read_source(theme_path, &id)?, id)
    };
    let mut record = read_adjustments_for(theme_path, &adj_key);
    let original_record = record.clone();

    if let Some(fields) = changed_fields {
        if let Some(accent) = accent_color {
            record.accent_color = (!accent.is_empty()).then_some(accent);
        }
        if fields & crate::IME_UI_RADIUS_CHANGED != 0 {
            if let Some(radius) = corner_radius {
                record.corner_radius = radius;
            }
        }
        if fields & crate::IME_UI_BACKGROUND_CHANGED != 0 {
            if let Some(bg) = background_color {
                record.background_color = (!bg.is_empty()).then_some(bg);
            }
        }
        if fields & crate::IME_UI_ORIENTATION_CHANGED != 0 {
            if let Some(value) = orientation {
                record.orientation = Some(value);
            }
        }
        if fields & crate::IME_UI_FONT_SIZE_CHANGED != 0 {
            if let Some(size) = font_size {
                record.font_size = Some(size);
            }
        }
    } else {
        let current = crate::resolve_theme_from_paths(None, Some(theme_path));
        if let Some(accent) = accent_color {
            if accent.is_empty() {
                record.accent_color = None;
            } else if !matches_shortcut_color(current.ui.accent_color, &accent) {
                record.accent_color = Some(accent);
            }
        }
        if let Some(radius) = corner_radius {
            if radius != current.ui.corner_radius {
                record.corner_radius = radius;
            }
        }
        if let Some(bg) = background_color {
            if bg.is_empty() {
                record.background_color = None;
            } else if !matches_shortcut_color(current.ui.background_color, &bg) {
                record.background_color = Some(bg);
            }
        }
        if let Some(value) = orientation {
            if value != current.panel.orientation {
                record.orientation = Some(value);
            }
        }
        if let Some(size) = font_size {
            if (size - current.font.size).abs() > 1e-6 {
                record.font_size = Some(size);
            }
        }
    }

    let drawn = adjusted(&raw_source, &record)?;
    let changed = record != original_record;
    if changed {
        write_adjustments_for(theme_path, &adj_key, &record)?;
    }
    if !base["ui"].is_object() {
        base["ui"] = json!({});
    }
    base["ui"]["colorScheme"] = serde_json::to_value(color_scheme).map_err(|e| e.to_string())?;
    let compiled_result = if was_unchosen {
        write_compiled_unchosen(theme_path, &base)
    } else {
        write_compiled(theme_path, &drawn, &base)
    };
    if let Err(error) = compiled_result {
        if changed {
            let _ = write_adjustments_for(theme_path, &adj_key, &original_record);
        }
        return Err(error);
    }
    Ok(())
}

pub(crate) fn matches_shortcut_color(color: Option<crate::RgbaColor>, hex: &str) -> bool {
    color.map(crate::opaque) == crate::parse_color(hex).map(crate::opaque)
}

fn readable_ink_over(bgs: &[crate::RgbaColor], existing: Option<crate::RgbaColor>) -> Option<String> {
    let worst = |text: crate::RgbaColor| {
        bgs.iter()
            .map(|&bg| crate::contrast_ratio(bg, composite_over(text, bg)))
            .fold(f64::MAX, f64::min)
    };
    if let Some(text) = existing {
        if worst(text) >= 4.5 {
            return None;
        }
    }
    let white = crate::rgba(255, 255, 255, 255);
    let dark = crate::rgba(20, 22, 26, 255);
    let black = crate::rgba(0, 0, 0, 255);
    let cw = worst(white);
    let cd = worst(dark);
    let ink = if cw >= 4.55 && cw >= cd {
        white
    } else if cd >= 4.65 {
        dark
    } else if cw >= worst(black) {
        white
    } else {
        black
    };
    Some(crate::source::color_hex(ink))
}

const MOBILE_KEY_GROUPS: &[(&str, &[&str])] = &[
    ("keyTypes", &["character", "function", "shift", "backspace", "space", "enter"]),
    ("keyClasses", &["accent"]),
    ("keyStates", &["selected", "shiftOn"]),
];

fn apply_accent_to_matching_surfaces(
    before_layer: &Value,
    layer: &mut Value,
    old_accent: crate::RgbaColor,
    new_accent_hex: &str,
) {
    let matches_old = |value: Option<&Value>| {
        value
            .and_then(Value::as_str)
            .and_then(crate::parse_color)
            .is_some_and(|color| color == old_accent)
    };
    let mut replaced_pc_any = false;
    let mut replaced_mobile = false;

    // 1. Surface backgrounds matching old_accent -> replace with new_accent (drop gradient).
    let surface_rules: &[(&str, &str, Option<&str>, bool)] = &[
        ("/pc/candidate", "selectedBackground", Some("selectedBackgroundGradient"), false),
        ("/pc/candidate", "pressedBackground", None, false),
        ("/pc/modeHint", "background", None, false),
        ("/mobile/keyboard/bubble", "background", Some("backgroundGradient"), true),
        ("/mobile/keyboard/key", "pressedBackground", None, true),
        ("/mobile/keyboard/toolbar", "selectedBackground", None, true),
        ("/mobile/candidateBar", "selectedBackground", Some("selectedBackgroundGradient"), true),
    ];
    for &(ptr, bg, grad, is_mobile) in surface_rules {
        if matches_old(before_layer.pointer(&format!("{ptr}/{bg}"))) {
            if let Some(obj) = layer.pointer_mut(ptr) {
                obj[bg] = json!(new_accent_hex);
                if let Some(g) = grad {
                    if let Some(map) = obj.as_object_mut() {
                        map.remove(g);
                    }
                }
                if is_mobile {
                    replaced_mobile = true;
                } else {
                    replaced_pc_any = true;
                }
            }
        }
    }
    for &(group, names) in MOBILE_KEY_GROUPS {
        for &name in names {
            let ptr = format!("/mobile/keyboard/{group}/{name}");
            if matches_old(before_layer.pointer(&format!("{ptr}/background"))) {
                if let Some(obj) = layer.pointer_mut(&ptr) {
                    obj["background"] = json!(new_accent_hex);
                    if let Some(map) = obj.as_object_mut() {
                        map.remove("backgroundGradient");
                    }
                    replaced_mobile = true;
                }
            }
            if group != "keyStates"
                && matches_old(before_layer.pointer(&format!("{ptr}/pressedBackground")))
            {
                if let Some(obj) = layer.pointer_mut(&ptr) {
                    obj["pressedBackground"] = json!(new_accent_hex);
                    replaced_mobile = true;
                }
            }
            for field in ["borderColor", "pressEffectColor"] {
                if matches_old(before_layer.pointer(&format!("{ptr}/{field}"))) {
                    set_optional(
                        layer,
                        &["mobile", "keyboard", group, name, field],
                        Some(json!(new_accent_hex)),
                    );
                    replaced_mobile = true;
                }
            }
        }
    }

    // 2. Non-surface accent marks (indicators, borders, pressEffectColor) matching old_accent.
    let mark_paths: &[(&[&str], bool)] = &[
        (&["pc", "panel", "borderColor"], false),
        (&["pc", "candidate", "selectedIndicatorColor"], false),
        (&["pc", "candidate", "selectedBorderColor"], false),
        (&["pc", "modeHint", "borderColor"], false),
        (&["mobile", "keyboard", "bubble", "borderColor"], true),
        (&["mobile", "keyboard", "key", "borderColor"], true),
        (&["mobile", "keyboard", "key", "pressEffectColor"], true),
        (&["mobile", "keyboard", "toolbar", "activeBorderColor"], true),
        (&["mobile", "candidateBar", "selectedIndicatorColor"], true),
        (&["mobile", "candidateBar", "selectedBorderColor"], true),
    ];
    for &(path, is_mobile) in mark_paths {
        if matches_old(before_layer.pointer(&format!("/{}", path.join("/")))) {
            set_optional(layer, path, Some(json!(new_accent_hex)));
            if is_mobile {
                replaced_mobile = true;
            } else {
                replaced_pc_any = true;
            }
        }
    }

    // 3. Fallbacks when PC highlight or mobile keys do not reuse common.accentColor verbatim.
    if !replaced_pc_any {
        if let Some(prev) = before_layer.pointer("/pc/candidate/selectedBackground").cloned() {
            if prev.as_str().and_then(crate::parse_color).is_some_and(|c| c.alpha >= 40) {
                if let Some(cand) = layer.pointer_mut("/pc/candidate") {
                    cand["selectedBackground"] = replace_background_rgb(&prev, &json!(new_accent_hex));
                    if let Some(map) = cand.as_object_mut() {
                        map.remove("selectedBackgroundGradient");
                    }
                }
            }
        }
    }
    if !replaced_mobile {
        if let Some(prev) = before_layer.pointer("/mobile/keyboard/keyTypes/enter/background").cloned() {
            if let Some(enter) = layer.pointer_mut("/mobile/keyboard/keyTypes/enter") {
                enter["background"] = replace_background_rgb(&prev, &json!(new_accent_hex));
                if let Some(map) = enter.as_object_mut() {
                    map.remove("backgroundGradient");
                }
            }
        } else if before_layer.pointer("/mobile/keyboard").is_some() {
            set_optional(
                layer,
                &["mobile", "keyboard", "keyTypes", "enter", "background"],
                Some(json!(new_accent_hex)),
            );
        }
    }
}

fn resolved_surface_colors(
    solid: crate::RgbaColor,
    gradient: &[crate::RgbaColor],
    below: &[crate::RgbaColor],
) -> Vec<crate::RgbaColor> {
    let fills: &[crate::RgbaColor] = if gradient.is_empty() {
        std::slice::from_ref(&solid)
    } else {
        gradient
    };
    let mut out = Vec::with_capacity(fills.len() * below.len());
    for &b in below {
        for &f in fills {
            out.push(composite_over(f, b));
        }
    }
    out
}

fn mobile_fills(obj: &Value, key: &str, grad_key: &str, below: &[crate::RgbaColor]) -> Vec<crate::RgbaColor> {
    let stops: Vec<_> = obj
        .get(grad_key)
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(crate::source::resolved_color)
                .collect()
        })
        .unwrap_or_default();
    if !stops.is_empty() {
        return resolved_surface_colors(stops[0], &stops, below);
    }
    let solid = obj
        .get(key)
        .and_then(crate::source::resolved_color)
        .unwrap_or(crate::rgba(0, 0, 0, 0));
    resolved_surface_colors(solid, &[], below)
}

fn enforce_resolved_readability(value: &mut Value) -> Result<(), String> {
    for _pass in 0..2 {
        let before = value.clone();
        enforce_resolved_readability_pass(value)?;
        if *value == before {
            break;
        }
    }
    Ok(())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ResolvedTextSurface {
    PcCandidate,
    PcSelectedCandidate,
    PcPressedCandidate,
    PcPanel,
    PcPanelDisabled,
    PcModeHint,
    MobileCandidateItem,
    MobileCandidatePreedit,
    MobileCandidateSelected,
    MobileToolbarButton,
    MobileToolbarSelected,
    MobileBubble,
    MobileBaseKey,
    MobileBaseKeySwipeHint,
    MobileBaseKeyPressed,
    MobileKeyLayer { pressed: bool },
}

/// Map every resolved JSON text-color pointer (`*foreground*`, `*labelColor*`, `*commentColor*`)
/// derived from `ResolvedImeTheme` and `mobile_theme` to the surface drawn behind it.
fn resolved_foreground_surface(pointer: &str) -> Option<ResolvedTextSurface> {
    match pointer {
        "/candidate/foreground" | "/candidate/labelColor" | "/candidate/commentColor" => {
            Some(ResolvedTextSurface::PcCandidate)
        }
        "/candidate/selectedForeground"
        | "/candidate/selectedLabelColor"
        | "/candidate/selectedCommentColor" => Some(ResolvedTextSurface::PcSelectedCandidate),
        "/candidate/pressedForeground" => Some(ResolvedTextSurface::PcPressedCandidate),
        "/navigation/foreground" => Some(ResolvedTextSurface::PcPanel),
        "/navigation/disabledForeground" => Some(ResolvedTextSurface::PcPanelDisabled),
        "/modeHint/foreground" => Some(ResolvedTextSurface::PcModeHint),
        "/mobile/candidateBar/foreground"
        | "/mobile/candidateBar/labelColor"
        | "/mobile/candidateBar/commentColor" => Some(ResolvedTextSurface::MobileCandidateItem),
        "/mobile/candidateBar/preeditForeground" => {
            Some(ResolvedTextSurface::MobileCandidatePreedit)
        }
        "/mobile/candidateBar/selectedForeground"
        | "/mobile/candidateBar/selectedLabelColor"
        | "/mobile/candidateBar/selectedCommentColor" => {
            Some(ResolvedTextSurface::MobileCandidateSelected)
        }
        "/mobile/keyboard/toolbar/foreground" => Some(ResolvedTextSurface::MobileToolbarButton),
        "/mobile/keyboard/toolbar/selectedForeground" => {
            Some(ResolvedTextSurface::MobileToolbarSelected)
        }
        "/mobile/keyboard/bubble/foreground" => Some(ResolvedTextSurface::MobileBubble),
        "/mobile/keyboard/key/foreground" | "/mobile/keyboard/key/hintForeground" => {
            Some(ResolvedTextSurface::MobileBaseKey)
        }
        "/mobile/keyboard/key/swipeHintForeground" => {
            Some(ResolvedTextSurface::MobileBaseKeySwipeHint)
        }
        "/mobile/keyboard/key/pressedForeground" => Some(ResolvedTextSurface::MobileBaseKeyPressed),
        _ => {
            let rest = pointer.strip_prefix("/mobile/keyboard/")?;
            let mut parts = rest.split('/');
            let group = parts.next()?;
            let _name = parts.next()?;
            let field = parts.next()?;
            if parts.next().is_some() {
                return None;
            }
            if !matches!(
                group,
                "keyTypes" | "keyClasses" | "keyStates" | "keyRows" | "keyIds"
            ) {
                return None;
            }
            match field {
                "foreground" | "hintForeground" => {
                    Some(ResolvedTextSurface::MobileKeyLayer { pressed: false })
                }
                "pressedForeground" => Some(ResolvedTextSurface::MobileKeyLayer { pressed: true }),
                _ => None,
            }
        }
    }
}

/// Walk a resolved theme JSON object and collect every text-color JSON pointer
/// (`*foreground*` case-insensitive, plus `labelColor`/`commentColor` variants).
fn collect_resolved_text_pointers(value: &Value, prefix: &str, out: &mut Vec<String>) {
    if let Some(map) = value.as_object() {
        for (key, child) in map {
            let ptr = format!("{prefix}/{key}");
            let lower = key.to_ascii_lowercase();
            if child.is_object() && child.get("red").is_some() && child.get("alpha").is_some() {
                if lower.contains("foreground")
                    || matches!(
                        key.as_str(),
                        "labelColor"
                            | "selectedLabelColor"
                            | "commentColor"
                            | "selectedCommentColor"
                    )
                {
                    out.push(ptr);
                }
            } else {
                collect_resolved_text_pointers(child, &ptr, out);
            }
        }
    }
}

/// Convert a resolved theme JSON pointer to its source path under a variant (`light`/`dark`).
fn resolved_pointer_to_source_path(pointer: &str) -> Vec<&str> {
    let parts: Vec<&str> = pointer.trim_start_matches('/').split('/').collect();
    if matches!(
        parts.first().copied(),
        Some("candidate" | "navigation" | "modeHint")
    ) {
        let mut out = Vec::with_capacity(parts.len() + 1);
        out.push("pc");
        out.extend(parts);
        out
    } else {
        parts
    }
}

struct ResolvedSurfaces {
    panel_bgs: Vec<crate::RgbaColor>,
    cand_bgs: Vec<crate::RgbaColor>,
    sel_bgs: Vec<crate::RgbaColor>,
    pressed_bgs: Vec<crate::RgbaColor>,
    mh_bgs: Vec<crate::RgbaColor>,
    kb_bgs: Vec<crate::RgbaColor>,
    item_bgs: Vec<crate::RgbaColor>,
    exp_bgs: Vec<crate::RgbaColor>,
    preedit_bgs: Vec<crate::RgbaColor>,
    bar_sel_bgs: Vec<crate::RgbaColor>,
    tb_bar_bgs: Vec<crate::RgbaColor>,
    tb_bgs: Vec<crate::RgbaColor>,
    tb_sel_bgs: Vec<crate::RgbaColor>,
    bubble_bgs: Vec<crate::RgbaColor>,
    key_bgs: Vec<crate::RgbaColor>,
    swipe_bgs: Vec<crate::RgbaColor>,
    key_pressed_bgs: Vec<crate::RgbaColor>,
    char_key_def: crate::mobile_layout::MobileKey,
}

impl ResolvedSurfaces {
    fn from_resolved(resolved: &ResolvedImeTheme, scheme: EffectiveColorScheme) -> Self {
        let backdrop = if scheme == EffectiveColorScheme::Dark {
            crate::rgba(20, 22, 26, 255)
        } else {
            crate::rgba(255, 255, 255, 255)
        };
        let panel_bgs = resolved_surface_colors(
            resolved.panel.background,
            &resolved.panel.background_gradient,
            &[backdrop],
        );
        let cand_bgs = resolved_surface_colors(resolved.candidate.background, &[], &panel_bgs);
        let sel_bgs = resolved_surface_colors(
            resolved.candidate.selected_background,
            &resolved.candidate.selected_background_gradient,
            &panel_bgs,
        );
        let pressed_bgs =
            resolved_surface_colors(resolved.candidate.pressed_background, &[], &panel_bgs);
        let mut mh_below = panel_bgs.clone();
        if !mh_below.contains(&backdrop) {
            mh_below.push(backdrop);
        }
        let mh_bgs = resolved_surface_colors(resolved.mode_hint.background, &[], &mh_below);

        let kb = &resolved.mobile["keyboard"];
        let kb_bgs = mobile_fills(kb, "background", "backgroundGradient", &[backdrop]);
        let bar = &resolved.mobile["candidateBar"];
        let bar_bgs = mobile_fills(bar, "background", "", &kb_bgs);
        let item_bgs = mobile_fills(bar, "itemBackground", "", &bar_bgs);
        let exp_bgs = mobile_fills(bar, "expandedBackground", "", &kb_bgs);
        let preedit_bgs = mobile_fills(bar, "preeditBackground", "", &bar_bgs);
        let bar_sel_bgs = mobile_fills(
            bar,
            "selectedBackground",
            "selectedBackgroundGradient",
            &bar_bgs,
        );
        let toolbar = &kb["toolbar"];
        let tb_bar_bgs = mobile_fills(toolbar, "background", "", &kb_bgs);
        let tb_bgs = mobile_fills(toolbar, "buttonBackground", "", &tb_bar_bgs);
        let tb_sel_bgs = mobile_fills(toolbar, "selectedBackground", "", &tb_bar_bgs);
        let bubble = &kb["bubble"];
        let bubble_bgs = mobile_fills(bubble, "background", "backgroundGradient", &[backdrop]);
        let base_key = &kb["key"];
        let key_bgs = mobile_fills(base_key, "background", "backgroundGradient", &kb_bgs);
        let key_pressed_bgs = mobile_fills(base_key, "pressedBackground", "", &kb_bgs);
        let char_key_def: crate::mobile_layout::MobileKey =
            serde_json::from_value(json!({"label": "a", "action": {"type": "input"}})).unwrap();
        let char_style = crate::mobile_theme::resolve_mobile_key_style(
            &resolved.mobile,
            &char_key_def,
            false,
            false,
            false,
        );
        let mut swipe_bgs = key_bgs.clone();
        for bg in mobile_fills(&char_style, "background", "backgroundGradient", &kb_bgs) {
            if !swipe_bgs.contains(&bg) {
                swipe_bgs.push(bg);
            }
        }
        Self {
            panel_bgs,
            cand_bgs,
            sel_bgs,
            pressed_bgs,
            mh_bgs,
            kb_bgs,
            item_bgs,
            exp_bgs,
            preedit_bgs,
            bar_sel_bgs,
            tb_bar_bgs,
            tb_bgs,
            tb_sel_bgs,
            bubble_bgs,
            key_bgs,
            swipe_bgs,
            key_pressed_bgs,
            char_key_def,
        }
    }

    fn colors_for(
        &self,
        resolved: &ResolvedImeTheme,
        ptr: &str,
        surface: ResolvedTextSurface,
    ) -> Vec<crate::RgbaColor> {
        match surface {
            ResolvedTextSurface::PcCandidate => self.cand_bgs.clone(),
            ResolvedTextSurface::PcSelectedCandidate => self.sel_bgs.clone(),
            ResolvedTextSurface::PcPressedCandidate => self.pressed_bgs.clone(),
            ResolvedTextSurface::PcPanel | ResolvedTextSurface::PcPanelDisabled => {
                self.panel_bgs.clone()
            }
            ResolvedTextSurface::PcModeHint => self.mh_bgs.clone(),
            ResolvedTextSurface::MobileCandidateItem => self.item_bgs.clone(),
            ResolvedTextSurface::MobileCandidatePreedit => self.preedit_bgs.clone(),
            ResolvedTextSurface::MobileCandidateSelected => self.bar_sel_bgs.clone(),
            ResolvedTextSurface::MobileToolbarButton => self.tb_bgs.clone(),
            ResolvedTextSurface::MobileToolbarSelected => self.tb_sel_bgs.clone(),
            ResolvedTextSurface::MobileBubble => self.bubble_bgs.clone(),
            ResolvedTextSurface::MobileBaseKey => self.key_bgs.clone(),
            ResolvedTextSurface::MobileBaseKeySwipeHint => self.swipe_bgs.clone(),
            ResolvedTextSurface::MobileBaseKeyPressed => self.key_pressed_bgs.clone(),
            ResolvedTextSurface::MobileKeyLayer { pressed } => {
                let rest = ptr.strip_prefix("/mobile/keyboard/").unwrap_or("");
                let parts: Vec<_> = rest.split('/').collect();
                let (group, name) = (parts[0], parts[1]);
                let style = self.resolve_layer_style(resolved, group, name);
                if pressed {
                    mobile_fills(&style, "pressedBackground", "", &self.kb_bgs)
                } else {
                    let mut bgs =
                        mobile_fills(&style, "background", "backgroundGradient", &self.kb_bgs);
                    if group == "keyStates" && name == "selected" {
                        if let Some(soft) = resolved.mobile["keyboard"]["keyStates"]["selected"]
                            .get("softBackground")
                            .and_then(crate::source::resolved_color)
                        {
                            for bg in resolved_surface_colors(soft, &[], &self.kb_bgs) {
                                if !bgs.contains(&bg) {
                                    bgs.push(bg);
                                }
                            }
                        }
                    }
                    bgs
                }
            }
        }
    }

    fn resolve_layer_style(&self, resolved: &ResolvedImeTheme, group: &str, name: &str) -> Value {
        match group {
            "keyTypes" => {
                let action = match name {
                    "character" => "input",
                    "function" => "mode",
                    other => other,
                };
                let kd =
                    serde_json::from_value(json!({"label": "a", "action": {"type": action}}))
                        .unwrap();
                crate::mobile_theme::resolve_mobile_key_style(
                    &resolved.mobile,
                    &kd,
                    false,
                    false,
                    false,
                )
            }
            "keyClasses" => {
                let kd = serde_json::from_value(
                    json!({"label": "a", "action": {"type": "input"}, "style": name}),
                )
                .unwrap();
                crate::mobile_theme::resolve_mobile_key_style(
                    &resolved.mobile,
                    &kd,
                    false,
                    false,
                    false,
                )
            }
            "keyStates" => {
                let action = if name == "shiftOn" { "shift" } else { "input" };
                let kd =
                    serde_json::from_value(json!({"label": "a", "action": {"type": action}}))
                        .unwrap();
                crate::mobile_theme::resolve_mobile_key_style(
                    &resolved.mobile,
                    &kd,
                    false,
                    name == "selected",
                    name == "shiftOn",
                )
            }
            "keyRows" => {
                let row = name.parse::<usize>().ok();
                crate::mobile_theme::resolve_mobile_key_style_at(
                    &resolved.mobile,
                    &self.char_key_def,
                    row,
                    false,
                    false,
                    false,
                )
            }
            "keyIds" => {
                let kd = serde_json::from_value(
                    json!({"label": name, "value": name, "action": {"type": "input"}}),
                )
                .unwrap();
                crate::mobile_theme::resolve_mobile_key_style(
                    &resolved.mobile,
                    &kd,
                    false,
                    false,
                    false,
                )
            }
            _ => Value::Null,
        }
    }
}

fn enforce_resolved_readability_pass(value: &mut Value) -> Result<(), String> {
    let candidate = parse_source_value(value.clone())?;
    let appearance = candidate
        .valid
        .pointer("/meta/appearance")
        .and_then(Value::as_str)
        .unwrap_or("both");
    let variants: &[(&str, EffectiveColorScheme)] = match appearance {
        "light" => &[("light", EffectiveColorScheme::Light)],
        "dark" => &[("dark", EffectiveColorScheme::Dark)],
        _ => &[
            ("light", EffectiveColorScheme::Light),
            ("dark", EffectiveColorScheme::Dark),
        ],
    };

    for &(variant, scheme) in variants {
        let resolved = resolve_theme_source(&candidate, scheme);
        let resolved_json = serde_json::to_value(&resolved).map_err(|e| e.to_string())?;
        let surfaces = ResolvedSurfaces::from_resolved(&resolved, scheme);
        let mut pointers = Vec::new();
        collect_resolved_text_pointers(&resolved_json, "", &mut pointers);

        let mut updates: Vec<(Vec<String>, String)> = Vec::new();
        let mut eff_bar_items: Vec<crate::RgbaColor> = Vec::new();
        let mut eff_tb_fg: Option<crate::RgbaColor> = None;
        let mut eff_tb_sfg: Option<crate::RgbaColor> = None;

        for ptr in &pointers {
            let Some(surface) = resolved_foreground_surface(ptr) else {
                continue;
            };
            let Some(fg) = resolved_json
                .pointer(ptr)
                .and_then(crate::source::resolved_color)
            else {
                continue;
            };
            let bgs = surfaces.colors_for(&resolved, ptr, surface);
            let eff_fg = if surface == ResolvedTextSurface::PcPanelDisabled {
                if let Some(ink_hex) = readable_ink_over(&bgs, Some(crate::opaque(fg))) {
                    if let Some(ink) = crate::parse_color(&ink_hex) {
                        let muted = crate::with_alpha(ink, fg.alpha.max(0x60));
                        let mut full = vec![variant.to_owned()];
                        full.extend(
                            resolved_pointer_to_source_path(ptr)
                                .into_iter()
                                .map(str::to_owned),
                        );
                        updates.push((full, crate::source::color_hex(muted)));
                        muted
                    } else {
                        fg
                    }
                } else {
                    fg
                }
            } else if let Some(ink) = readable_ink_over(&bgs, Some(fg)) {
                let mut full = vec![variant.to_owned()];
                full.extend(
                    resolved_pointer_to_source_path(ptr)
                        .into_iter()
                        .map(str::to_owned),
                );
                let parsed = crate::parse_color(&ink).unwrap_or(fg);
                updates.push((full, ink));
                parsed
            } else {
                fg
            };
            match surface {
                ResolvedTextSurface::MobileCandidateItem => eff_bar_items.push(eff_fg),
                ResolvedTextSurface::MobileToolbarButton => eff_tb_fg = Some(eff_fg),
                ResolvedTextSurface::MobileToolbarSelected => eff_tb_sfg = Some(eff_fg),
                _ => {}
            }
        }

        // Also ensure inherited keyTypes/keyClasses/keyStates/keyRows/keyIds whose
        // layer overrides background (without explicit foreground) get readable ink.
        const KEY_SPECS: &[(&str, &str)] = &[
            ("keyTypes", "character"),
            ("keyTypes", "function"),
            ("keyTypes", "shift"),
            ("keyTypes", "backspace"),
            ("keyTypes", "space"),
            ("keyTypes", "enter"),
            ("keyClasses", "accent"),
            ("keyStates", "selected"),
            ("keyStates", "shiftOn"),
        ];
        let kb = &resolved.mobile["keyboard"];
        for &(group, name) in KEY_SPECS {
            let style = surfaces.resolve_layer_style(&resolved, group, name);
            let ptr_fg = format!("/mobile/keyboard/{group}/{name}/foreground");
            let style_bgs = surfaces.colors_for(
                &resolved,
                &ptr_fg,
                ResolvedTextSurface::MobileKeyLayer { pressed: false },
            );
            for field in ["foreground", "hintForeground"] {
                if kb[group][name].get(field).is_some() {
                    continue;
                }
                if let Some(fg) = style.get(field).and_then(crate::source::resolved_color) {
                    if let Some(ink) = readable_ink_over(&style_bgs, Some(fg)) {
                        updates.push((
                            vec![
                                variant.to_owned(),
                                "mobile".into(),
                                "keyboard".into(),
                                group.into(),
                                name.into(),
                                field.into(),
                            ],
                            ink,
                        ));
                    }
                }
            }
            if group != "keyStates" && kb[group][name].get("pressedForeground").is_none() {
                let pressed_bgs = mobile_fills(&style, "pressedBackground", "", &surfaces.kb_bgs);
                if let Some(fg) = style
                    .get("pressedForeground")
                    .and_then(crate::source::resolved_color)
                {
                    if let Some(ink) = readable_ink_over(&pressed_bgs, Some(fg)) {
                        updates.push((
                            vec![
                                variant.to_owned(),
                                "mobile".into(),
                                "keyboard".into(),
                                group.into(),
                                name.into(),
                                "pressedForeground".into(),
                            ],
                            ink,
                        ));
                    }
                }
            }
        }
        for (group, names) in [
            ("keyRows", kb.get("keyRows").and_then(Value::as_object)),
            ("keyIds", kb.get("keyIds").and_then(Value::as_object)),
        ] {
            for name in names.into_iter().flat_map(Map::keys) {
                let style = surfaces.resolve_layer_style(&resolved, group, name);
                let style_bgs =
                    mobile_fills(&style, "background", "backgroundGradient", &surfaces.kb_bgs);
                for field in ["foreground", "hintForeground"] {
                    if kb[group][name].get(field).is_some() {
                        continue;
                    }
                    if let Some(fg) = style.get(field).and_then(crate::source::resolved_color) {
                        if let Some(ink) = readable_ink_over(&style_bgs, Some(fg)) {
                            updates.push((
                                vec![
                                    variant.to_owned(),
                                    "mobile".into(),
                                    "keyboard".into(),
                                    group.into(),
                                    name.clone(),
                                    field.into(),
                                ],
                                ink,
                            ));
                        }
                    }
                }
                if kb[group][name].get("pressedForeground").is_none() {
                    let pressed_bgs =
                        mobile_fills(&style, "pressedBackground", "", &surfaces.kb_bgs);
                    if let Some(fg) = style
                        .get("pressedForeground")
                        .and_then(crate::source::resolved_color)
                    {
                        if let Some(ink) = readable_ink_over(&pressed_bgs, Some(fg)) {
                            updates.push((
                                vec![
                                    variant.to_owned(),
                                    "mobile".into(),
                                    "keyboard".into(),
                                    group.into(),
                                    name.clone(),
                                    "pressedForeground".into(),
                                ],
                                ink,
                            ));
                        }
                    }
                }
            }
        }

        let exp_override = eff_bar_items
            .iter()
            .any(|&fg| {
                surfaces
                    .exp_bgs
                    .iter()
                    .map(|&bg| crate::contrast_ratio(bg, composite_over(fg, bg)))
                    .fold(f64::MAX, f64::min)
                    < 4.5
            })
            .then(|| crate::source::color_hex(surfaces.item_bgs[0]));

        let toolbar = &kb["toolbar"];
        let mut toolbar_tints: Vec<(&str, &str)> = Vec::new();
        if let Some(tb_fg) = eff_tb_fg {
            for field in ["activeBackground", "pressedBackground"] {
                let target_fg = if field == "pressedBackground"
                    && toolbar["pressedBackground"] == toolbar["selectedBackground"]
                {
                    eff_tb_sfg.unwrap_or(tb_fg)
                } else {
                    tb_fg
                };
                let bgs = mobile_fills(toolbar, field, "", &surfaces.tb_bar_bgs);
                let worst = bgs
                    .iter()
                    .map(|&bg| crate::contrast_ratio(bg, composite_over(target_fg, bg)))
                    .fold(f64::MAX, f64::min);
                if worst < 4.5 {
                    toolbar_tints.push((
                        field,
                        if relative_luminance(target_fg) > 0.5 {
                            "#14161AE6"
                        } else {
                            "#FFFFFFE6"
                        },
                    ));
                }
            }
        }

        for (path, hex) in updates {
            let refs: Vec<&str> = path.iter().map(String::as_str).collect();
            set_optional(value, &refs, Some(json!(hex)));
        }
        if let Some(hex) = exp_override {
            set_optional(
                value,
                &[variant, "mobile", "candidateBar", "expandedBackground"],
                Some(json!(hex)),
            );
        }
        for (field, tint) in toolbar_tints {
            set_optional(
                value,
                &[variant, "mobile", "keyboard", "toolbar", field],
                Some(json!(tint)),
            );
        }
    }
    Ok(())
}

/// Pure function: compute the drawn theme source from the untouched source and an adjustment record.
/// An empty record returns the untouched source unchanged; results are independent of edit order.
pub fn adjusted(source: &ThemeSource, record: &ThemeAdjustments) -> Result<ThemeSource, String> {
    if record.is_empty() {
        return Ok(source.clone());
    }
    let before = source.value.clone();
    let mut value = source.value.clone();
    let is_legacy_recipe = crate::default_look::is_any_recipe(&before);

    // 1. Background color
    if let Some(bg_hex) = &record.background_color {
        let bg_val = Value::String(bg_hex.clone());
        for variant in [None, Some("light"), Some("dark")] {
            let before_mode_hint_bg = match variant {
                Some(v) => before.get(v).and_then(|l| l.pointer("/pc/modeHint/background")),
                None => before.pointer("/pc/modeHint/background"),
            };
            let mode_hint_is_translucent = before_mode_hint_bg
                .and_then(Value::as_str)
                .and_then(crate::parse_color)
                .is_some_and(|color| color.alpha < 255);
            let layer = match variant {
                Some(v) => match value.get_mut(v) {
                    Some(layer) => layer,
                    None => continue,
                },
                None => &mut value,
            };
            if variant.is_none() || !layer["common"]["backgroundColor"].is_null() {
                set_optional(layer, &["common", "backgroundColor"], Some(bg_val.clone()));
            }
            if layer.pointer("/pc/panel/background").is_some() {
                set_optional(layer, &["pc", "panel", "background"], Some(bg_val.clone()));
            }
            if mode_hint_is_translucent {
                set_optional(layer, &["pc", "modeHint", "background"], Some(bg_val.clone()));
            }
            remove_field(layer, &["pc", "panel", "material"]);
            remove_field(layer, &["pc", "panel", "backgroundImage"]);
            remove_field(layer, &["pc", "panel", "backgroundGradient"]);
            remove_field(layer, &["pc", "panel", "backgroundGradientAngle"]);
            if !is_legacy_recipe {
                if layer.pointer("/mobile/keyboard/background").is_some() {
                    set_optional(
                        layer,
                        &["mobile", "keyboard", "background"],
                        Some(bg_val.clone()),
                    );
                }
                if layer.pointer("/mobile/keyboard/pageBackground").is_some() {
                    set_optional(
                        layer,
                        &["mobile", "keyboard", "pageBackground"],
                        Some(bg_val.clone()),
                    );
                }
                remove_field(layer, &["mobile", "keyboard", "backgroundImage"]);
                remove_field(layer, &["mobile", "keyboard", "backgroundOpacity"]);
                remove_field(layer, &["mobile", "keyboard", "backgroundGradient"]);
                remove_field(layer, &["mobile", "keyboard", "backgroundGradientAngle"]);
                remove_field(layer, &["mobile", "candidateBar", "material"]);
                if layer
                    .pointer("/mobile/candidateBar/expandedBackground")
                    .is_some()
                {
                    set_optional(
                        layer,
                        &["mobile", "candidateBar", "expandedBackground"],
                        Some(bg_val.clone()),
                    );
                }
            }
        }
    }

    // 2. Accent color
    if let Some(accent_hex) = &record.accent_color {
        let accent_val = Value::String(accent_hex.clone());
        for variant in [None, Some("light"), Some("dark")] {
            let before_layer = match variant {
                Some(v) => match before.get(v) {
                    Some(layer) => layer,
                    None => continue,
                },
                None => &before,
            };
            let layer = match variant {
                Some(v) => match value.get_mut(v) {
                    Some(layer) => layer,
                    None => continue,
                },
                None => &mut value,
            };
            if variant.is_none() || !layer["common"]["accentColor"].is_null() {
                set_optional(layer, &["common", "accentColor"], Some(accent_val.clone()));
            }
            if !is_legacy_recipe {
                let old_accent = before_layer["common"]["accentColor"]
                    .as_str()
                    .or_else(|| before["common"]["accentColor"].as_str())
                    .and_then(crate::parse_color);
                if let Some(old_accent) = old_accent {
                    apply_accent_to_matching_surfaces(before_layer, layer, old_accent, accent_hex);
                }
            }
        }
    }

    // 3. Corner radius
    if let Some(radius) = record.corner_radius {
        let radius = crate::normalize_corner_radius(radius)?;
        let radius_val = json!(radius);
        for variant in [None, Some("light"), Some("dark")] {
            let before_layer = match variant {
                Some(v) => match before.get(v) {
                    Some(layer) => layer,
                    None => continue,
                },
                None => &before,
            };
            let layer = match variant {
                Some(v) => match value.get_mut(v) {
                    Some(layer) => layer,
                    None => continue,
                },
                None => &mut value,
            };
            if variant.is_none() || !layer["common"]["cornerRadius"].is_null() {
                set_optional(layer, &["common", "cornerRadius"], Some(radius_val.clone()));
            }
            remove_field(layer, &["pc", "panel", "cornerRadius"]);
            if !is_legacy_recipe {
                for key_type in [
                    "character",
                    "function",
                    "shift",
                    "backspace",
                    "space",
                    "enter",
                ] {
                    remove_field(
                        layer,
                        &["mobile", "keyboard", "keyTypes", key_type, "cornerRadius"],
                    );
                }
                remove_field(layer, &["mobile", "keyboard", "toolbar", "buttonCornerRadius"]);
                remove_field(layer, &["mobile", "candidateBar", "cornerRadius"]);
                let has_pinned_candidate = before.pointer("/pc/candidate/cornerRadius").is_some()
                    || before_layer.pointer("/pc/candidate/cornerRadius").is_some();
                if variant.is_none() && has_pinned_candidate {
                    set_optional(
                        layer,
                        &["mobile", "keyboard", "key", "cornerRadius"],
                        Some(json!((f64::from(radius) * 10.0 / 13.0).clamp(0.0, 24.0))),
                    );
                } else {
                    remove_field(layer, &["mobile", "keyboard", "key", "cornerRadius"]);
                }
            }
        }
    }

    // 4. Font family
    if let Some(family) = &record.font_family {
        for variant in ["light", "dark"] {
            if let Some(layer) = value.get_mut(variant) {
                remove_field(layer, &["common", "font", "family"]);
            }
        }
        set_optional(&mut value, &["common", "font", "family"], Some(json!(family)));
    }

    // 5. Font weight
    if let Some(weight) = record.font_weight {
        let weight_val = serde_json::to_value(weight).map_err(|e| e.to_string())?;
        for variant in [None, Some("light"), Some("dark")] {
            let layer = match variant {
                Some(v) => match value.get_mut(v) {
                    Some(layer) => layer,
                    None => continue,
                },
                None => &mut value,
            };
            if variant.is_some() {
                remove_field(layer, &["common", "font", "weight"]);
                remove_field(layer, &["mobile", "keyboard", "key", "fontWeight"]);
            }
            for key_type in [
                "character",
                "function",
                "shift",
                "backspace",
                "space",
                "enter",
            ] {
                remove_field(
                    layer,
                    &["mobile", "keyboard", "keyTypes", key_type, "fontWeight"],
                );
            }
            remove_field(
                layer,
                &["mobile", "keyboard", "keyClasses", "accent", "fontWeight"],
            );
        }
        set_optional(&mut value, &["common", "font", "weight"], Some(weight_val.clone()));
        set_optional(
            &mut value,
            &["mobile", "keyboard", "key", "fontWeight"],
            Some(weight_val),
        );
    }

    // 6. Font size
    if let Some(size) = record.font_size {
        let size = crate::normalize_candidate_font_size(size)?;
        for variant in ["light", "dark"] {
            if let Some(layer) = value.get_mut(variant) {
                remove_field(layer, &["pc", "font", "size"]);
            }
        }
        set_optional(&mut value, &["pc", "font", "size"], Some(json!(size)));
    }

    // 7. Orientation
    if let Some(orientation) = record.orientation {
        let orientation_val = serde_json::to_value(orientation).map_err(|e| e.to_string())?;
        for variant in ["light", "dark"] {
            if let Some(layer) = value.get_mut(variant) {
                remove_field(layer, &["pc", "panel", "orientation"]);
            }
        }
        set_optional(&mut value, &["pc", "panel", "orientation"], Some(orientation_val));
    }

    if is_legacy_recipe {
        crate::default_look::follow_controls(&before, &mut value);
    } else if record.accent_color.is_some() || record.background_color.is_some() {
        enforce_resolved_readability(&mut value)?;
    }

    parse_source_value(value)
}

fn replace_background_rgb(previous: &Value, next: &Value) -> Value {
    let alpha = previous
        .as_str()
        .filter(|previous| previous.len() != 7)
        .and_then(crate::parse_color)
        .map(|color| color.alpha);
    match (alpha, next.as_str()) {
        (Some(alpha), Some(rgb)) => json!(format!("{rgb}{alpha:02X}")),
        _ => next.clone(),
    }
}

fn remove_field(value: &mut Value, path: &[&str]) {
    let Some(object) = value.as_object_mut() else {
        return;
    };
    if path.len() == 1 {
        object.remove(path[0]);
    } else if let Some(child) = object.get_mut(path[0]) {
        remove_field(child, &path[1..]);
        if child.as_object().is_some_and(Map::is_empty) {
            object.remove(path[0]);
        }
    }
}

fn source_path(theme_path: &Path, id: &str) -> PathBuf {
    theme_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("themes")
        .join(format!("{id}.yaml"))
}

fn unused_preview_copy_id(theme_path: &Path, id: &str) -> Result<String, String> {
    for suffix in 2u64.. {
        let suffix = format!("-{suffix}");
        let root = &id[..id.len().min(64 - suffix.len())];
        let copy = format!("{}{suffix}", root.trim_end_matches(['.', '-', '_']));
        match fs::symlink_metadata(source_path(theme_path, &copy)) {
            Ok(_) => (),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(copy),
            Err(error) => return Err(format!("Inspect theme copy id: {error}")),
        }
    }
    unreachable!()
}

fn unused_copy_id(theme_path: &Path, id: &str) -> Result<String, String> {
    let base_root = id.trim_end_matches(['.', '-', '_']);
    for _ in 0..1024 {
        let suffix = format!("-{}", crate::random_id_token());
        let root = &base_root[..base_root.len().min(64 - suffix.len())];
        let copy = format!("{}{suffix}", root.trim_end_matches(['.', '-', '_']));
        if crate::source::validate_theme_id(&copy).is_err() {
            continue;
        }
        match fs::symlink_metadata(source_path(theme_path, &copy)) {
            Ok(_) => (),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(copy),
            Err(error) => return Err(format!("Inspect theme copy id: {error}")),
        }
    }
    Err("Failed to allocate a unique theme copy id".into())
}

fn unused_copy_name(theme_path: &Path, original_name: &str) -> Result<String, String> {
    let names: Vec<String> = installed_sources(theme_path)?
        .into_iter()
        .map(|source| source.name().to_string())
        .collect();
    let existing: std::collections::HashSet<&str> = names.iter().map(String::as_str).collect();
    Ok(crate::next_numbered_copy_name(
        &existing,
        original_name,
        Some(64),
    ))
}

/// The id and name an edited built-in continues under.
fn fork_identity(theme_path: &Path, built_in: &ThemeSource) -> Result<(String, String), String> {
    let source = read_source(theme_path, built_in.id())?;
    let id = unused_copy_id(theme_path, &format!("my.{}", &source.id()[7..]))?;
    Ok((id, unused_copy_name(theme_path, source.name())?))
}

fn read_base(path: &Path) -> Result<Value, String> {
    read_base_document(path).map(|(base, _)| base)
}

fn read_base_document(path: &Path) -> Result<(Value, bool), String> {
    match fs::read_to_string(path) {
        Ok(yaml) => crate::source::parse_compilation_base(&yaml),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok((json!({}), false)),
        Err(e) => Err(format!("Read theme {}: {e}", path.display())),
    }
}

fn yaml_object(yaml: &str) -> Result<Value, String> {
    crate::source::parse_compilation_base(yaml).map(|(base, _)| base)
}

/// Read a compilation base for an explicit setting write, backing up any
/// unreadable document or invalid mapping sections before they are replaced.
pub fn read_theme_for_update(theme_path: &Path) -> Result<serde_yaml::Value, String> {
    check_store_path(theme_path, theme_path)?;
    read_yaml_for_update(theme_path).map(|(base, _)| base)
}

fn read_base_for_update(theme_path: &Path) -> Result<(Value, Option<PathBuf>), String> {
    let (base, backup) = read_yaml_for_update(theme_path)?;
    let base = serde_json::to_value(base).map_err(|e| e.to_string())?;
    Ok((base, backup))
}

fn read_yaml_for_update(theme_path: &Path) -> Result<(serde_yaml::Value, Option<PathBuf>), String> {
    let yaml = match fs::read_to_string(theme_path) {
        Ok(yaml) => yaml,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            return Ok((serde_yaml::Value::Mapping(serde_yaml::Mapping::new()), None));
        }
        Err(error) => return Err(format!("Read theme {}: {error}", theme_path.display())),
    };
    let (base, repaired) = match crate::source::parse_compilation_base_yaml(&yaml) {
        Ok(parsed) => parsed,
        Err(error) => {
            eprintln!("Warning: {error}; replacing unreadable theme document");
            (serde_yaml::Value::Mapping(serde_yaml::Mapping::new()), true)
        }
    };
    let backup = if repaired {
        let backup = backup_manual_theme(theme_path)?;
        eprintln!("Warning: original theme backed up to {}", backup.display());
        Some(backup)
    } else {
        None
    };
    Ok((base, backup))
}

fn parse_source_value(value: Value) -> Result<ThemeSource, String> {
    parse_local_theme_source(value)
}

fn value_yaml(value: &Value) -> Result<String, String> {
    serde_yaml::to_string(value).map_err(|e| e.to_string())
}

fn save_source_and_compile(
    theme_path: &Path,
    source: &ThemeSource,
    base: &Value,
) -> Result<(), String> {
    let compiled = compile_theme(source, &value_yaml(base)?)?;
    check_store_path(theme_path, theme_path)?;
    let source_file = source_path(theme_path, source.id());
    let created = !source_file.exists();
    save_library_source(theme_path, source)?;
    let result = (|| {
        extract_legacy_keyboard(theme_path, base)?;
        let compiled_yaml = serde_yaml::from_str(&compiled).map_err(|e| e.to_string())?;
        crate::write_theme_yaml_atomic(theme_path, &compiled_yaml)
    })();
    if result.is_err() && created {
        let _ = fs::remove_file(&source_file);
    }
    result
}

fn extract_legacy_keyboard(theme_path: &Path, base: &Value) -> Result<(), String> {
    let Some(keyboard) = base.get("keyboard") else {
        return Ok(());
    };
    let path = theme_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("keyboard.yaml");
    let content = value_yaml(keyboard)?;
    match fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&path)
    {
        Ok(mut file) => file
            .write_all(content.as_bytes())
            .and_then(|()| file.sync_all())
            .map_err(|e| e.to_string()),
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
        Err(e) => Err(format!("Write keyboard migration {}: {e}", path.display())),
    }
}

fn map_legacy_layer(old: &Value, source: &mut Value) {
    if old.get("ui").is_some() {
        let mut ui = serde_json::to_value(
            crate::resolve_legacy_theme_yaml(
                &value_yaml(old).expect("theme serializes"),
                EffectiveColorScheme::Light,
            )
            .ui,
        )
        .expect("resolved UI serializes");
        crate::source::encode_colors(&mut ui);
        for key in ["accentColor", "cornerRadius", "backgroundColor"] {
            if let Some(value) = ui.get(key).filter(|v| !v.is_null()) {
                source["common"][key] = value.clone();
            }
        }
    }
    if let Some(font) = old.get("font").and_then(Value::as_object) {
        for (key, value) in font {
            if matches!(key.as_str(), "family" | "weight") {
                source["common"]["font"][key] = value.clone();
            } else {
                source["pc"]["font"][key] = value.clone();
            }
        }
    }
    for key in ["panel", "candidate", "navigation", "modeHint"] {
        if let Some(value) = old.get(key).or_else(|| {
            if key == "modeHint" {
                old.get("mode_hint")
            } else {
                None
            }
        }) {
            source["pc"][key] = value.clone();
        }
    }
    if let Some(mobile) = old.get("mobile") {
        let mut mobile = mobile.clone();
        crate::source::encode_colors(&mut mobile);
        source["mobile"] = mobile;
    }
}

fn difference(old: &Value, new: &Value) -> Value {
    let mut result = Map::new();
    if let Some(old) = old.as_object() {
        for (key, value) in old {
            if value == &new[key] {
                continue;
            }
            let changed = if value.is_object() {
                difference(value, &new[key])
            } else {
                value.clone()
            };
            if changed.as_object().is_none_or(|v| !v.is_empty()) {
                result.insert(key.clone(), changed);
            }
        }
    }
    Value::Object(result)
}

fn set_optional(root: &mut Value, path: &[&str], value: Option<Value>) {
    let Some(value) = value else { return };
    let mut parent = root;
    for key in &path[..path.len() - 1] {
        if !parent.is_object() {
            *parent = json!({});
        }
        parent = &mut parent[*key];
    }
    if !parent.is_object() {
        *parent = json!({});
    }
    let key = path[path.len() - 1];
    if value.is_null() {
        parent.as_object_mut().unwrap().remove(key);
    } else {
        parent[key] = value;
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::material_you::tests::SDK_PALETTE;

    struct TempDir(PathBuf);
    impl TempDir {
        fn new() -> Self {
            static SEQUENCE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
            let path = std::env::temp_dir().join(format!(
                "keytao-theme-store-{}-{}",
                std::process::id(),
                SEQUENCE.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
            ));
            fs::create_dir_all(&path).unwrap();
            Self(path)
        }
        fn theme(&self) -> PathBuf {
            self.0.join("theme.yaml")
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn write_system_palette_fixture(dir: &TempDir) -> PathBuf {
        let sidecar = dir.0.join("themes/.system-palette.json");
        fs::create_dir_all(sidecar.parent().unwrap()).unwrap();
        fs::write(&sidecar, SDK_PALETTE).unwrap();
        sidecar
    }

    #[test]
    fn switcher_hides_presets_unless_current() {
        let dir = TempDir::new();
        let theme = dir.theme();
        let marker = dir.0.join("themes/.hidden-presets/keytao.peach");
        fs::create_dir_all(marker.parent().unwrap()).unwrap();
        fs::write(&marker, "").unwrap();
        // Removed preset markers in .hidden-presets do no harm and do not hide new themes.
        fs::write(dir.0.join("themes/.hidden-presets/keytao.calm"), "").unwrap();
        fs::write(dir.0.join("themes/.hidden-presets/keytao.standard"), "").unwrap();

        let visible = list_switcher_themes(&theme).unwrap();
        assert!(!visible.iter().any(|entry| entry.id == "keytao.peach"));
        assert!(visible.iter().any(|entry| entry.id == BLANK_THEME_ID));

        apply_theme(&theme, "keytao.peach").unwrap();
        assert!(list_switcher_themes(&theme)
            .unwrap()
            .iter()
            .any(|entry| entry.id == "keytao.peach" && entry.current));
    }

    #[test]
    fn default_theme_id_depends_on_platform_and_palette() {
        for (os, has_palette, expected) in [
            ("android", true, SYSTEM_THEME_ID),
            ("android", false, FLOW_THEME_ID),
            ("ios", false, LIQUID_GLASS_THEME_ID),
            ("ios", true, LIQUID_GLASS_THEME_ID),
            ("macos", false, MACOS_THEME_ID),
            ("macos", true, MACOS_THEME_ID),
            ("windows", false, WINDOWS_THEME_ID),
            ("windows", true, WINDOWS_THEME_ID),
            ("linux", false, GNOME_THEME_ID),
            ("linux", true, GNOME_THEME_ID),
            ("unknown", false, BLANK_THEME_ID),
        ] {
            assert_eq!(
                default_theme_id_for(os, has_palette),
                expected,
                "{os} palette={has_palette}"
            );
        }
        // Linux uses GNOME regardless of desktop environment (GNOME, KDE, or unset).
        for desktop in [Some("GNOME"), Some("KDE"), Some("ubuntu:GNOME"), None] {
            let _ = desktop;
            assert_eq!(default_theme_id_for("linux", false), GNOME_THEME_ID);
        }
    }

    #[test]
    fn library_offers_platform_themes_and_keeps_foreign_current_theme() {
        let dir = TempDir::new();
        let theme = dir.theme();
        let ids_for = |os: &str| -> Vec<String> {
            list_themes_for(&theme, os)
                .unwrap()
                .into_iter()
                .map(|entry| entry.id)
                .collect()
        };

        assert_eq!(
            ids_for("macos"),
            vec![
                "keytao.blank",
                "keytao.peach",
                "keytao.phosphor",
                "keytao.macos",
                "keytao.flow",
                "keytao.keycap",
                "keytao.ridge",
                "keytao.sky",
                "keytao.leaves",
                "keytao.liquid-glass",
            ]
        );
        assert_eq!(
            ids_for("windows"),
            vec![
                "keytao.blank",
                "keytao.peach",
                "keytao.phosphor",
                "keytao.windows",
                "keytao.flow",
                "keytao.keycap",
                "keytao.ridge",
                "keytao.sky",
                "keytao.leaves",
                "keytao.liquid-glass",
            ]
        );
        assert_eq!(
            ids_for("linux"),
            vec![
                "keytao.blank",
                "keytao.peach",
                "keytao.phosphor",
                "keytao.gnome",
                "keytao.flow",
                "keytao.keycap",
                "keytao.ridge",
                "keytao.sky",
                "keytao.leaves",
                "keytao.liquid-glass",
            ]
        );
        assert_eq!(
            ids_for("ios"),
            vec![
                "keytao.blank",
                "keytao.peach",
                "keytao.phosphor",
                "keytao.liquid-glass",
                "keytao.flow",
                "keytao.keycap",
                "keytao.ridge",
                "keytao.sky",
                "keytao.leaves",
            ]
        );
        assert_eq!(
            ids_for("android"),
            vec![
                "keytao.blank",
                "keytao.peach",
                "keytao.phosphor",
                "keytao.flow",
                "keytao.keycap",
                "keytao.ridge",
                "keytao.sky",
                "keytao.leaves",
                "keytao.liquid-glass",
            ]
        );

        // Foreign PC theme selected (e.g. synced from Windows onto macOS / Linux / iOS / Android)
        // stays listed as current on every platform and resolves cleanly.
        apply_theme(&theme, WINDOWS_THEME_ID).unwrap();
        for os in ["macos", "linux", "ios", "android"] {
            let listed = list_themes_for(&theme, os).unwrap();
            assert!(
                listed
                    .iter()
                    .any(|entry| entry.id == WINDOWS_THEME_ID && entry.current),
                "{os} must list foreign current theme"
            );
            assert!(
                listed.iter().all(|entry| entry.id != GNOME_THEME_ID || os == "linux"),
                "{os} must not list unrelated foreign PC theme"
            );
        }

        // Android with system palette puts Material You first in 定制.
        let android_dir = TempDir::new();
        write_system_palette_fixture(&android_dir);
        let android_ids: Vec<_> = list_themes_for(&android_dir.theme(), "android")
            .unwrap()
            .into_iter()
            .map(|entry| entry.id)
            .collect();
        assert_eq!(android_ids[3], SYSTEM_THEME_ID);
    }

    #[test]
    fn system_palette_listed_after_sidecar() {
        let dir = TempDir::new();
        let theme = dir.theme();
        assert!(list_themes(&theme)
            .unwrap()
            .iter()
            .all(|entry| entry.id != SYSTEM_THEME_ID));
        assert!(apply_theme(&theme, SYSTEM_THEME_ID).is_err());

        write_system_palette_fixture(&dir);
        let listed = list_themes(&theme).unwrap();
        let entry = listed
            .iter()
            .find(|entry| entry.id == SYSTEM_THEME_ID)
            .expect("Material You listed once palette exists");
        assert!(entry.built_in);
        assert_eq!(entry.category, "custom");
        assert_eq!(entry.light.accent, "#475D92FF");
    }

    #[test]
    fn system_palette_refresh_falls_back_without_sidecar() {
        let dir = TempDir::new();
        let theme = dir.theme();
        let sidecar = write_system_palette_fixture(&dir);
        let source = material_you_source(SDK_PALETTE).unwrap();
        let base = json!({"ui": {"colorScheme": "dark"}});
        write_compiled(&theme, &source, &base).unwrap();
        assert!(!refresh_current_theme(&theme).unwrap());
        assert_eq!(read_base(&theme).unwrap()["themeId"], SYSTEM_THEME_ID);

        fs::remove_file(&sidecar).unwrap();
        assert!(refresh_current_theme(&theme).unwrap());
        let stored = read_base(&theme).unwrap();
        assert!(stored.get("themeId").is_none());
        assert!(is_theme_unchosen(&theme).unwrap());
        assert_eq!(stored["ui"]["colorScheme"], "dark");
    }

    #[test]
    fn system_palette_write_is_canonical_and_leaves_inactive_theme_intact() {
        let dir = TempDir::new();
        let theme = dir.theme();
        apply_theme(&theme, DEFAULT_THEME_ID).unwrap();
        let original = fs::read(&theme).unwrap();
        let sidecar = dir.0.join("themes/.system-palette.json");

        assert!(set_system_palette(&theme, Some(SDK_PALETTE)).unwrap());
        let written = fs::read_to_string(&sidecar).unwrap();
        assert_eq!(written, serde_json::from_str::<Value>(SDK_PALETTE).unwrap().to_string());
        assert!(list_themes(&theme).unwrap().iter().any(|entry| entry.id == SYSTEM_THEME_ID));
        let modified = fs::metadata(&sidecar).unwrap().modified().unwrap();
        assert!(!set_system_palette(&theme, Some(&SDK_PALETTE.to_ascii_lowercase())).unwrap());
        assert_eq!(fs::metadata(&sidecar).unwrap().modified().unwrap(), modified);
        assert!(set_system_palette(&theme, Some("{}")).is_err());
        assert_eq!(fs::read_to_string(&sidecar).unwrap(), written);

        let changed = SDK_PALETTE.replace("#475D92", "#385278");
        assert!(set_system_palette(&theme, Some(&changed)).unwrap());
        assert_eq!(fs::read(&theme).unwrap(), original);
    }

    #[test]
    fn system_palette_changes_recompile_active_theme_and_removal_resets_it() {
        let dir = TempDir::new();
        let theme = dir.theme();
        let sidecar = dir.0.join("themes/.system-palette.json");
        assert!(set_system_palette(&theme, Some(SDK_PALETTE)).unwrap());
        apply_theme(&theme, SYSTEM_THEME_ID).unwrap();
        assert_eq!(read_base(&theme).unwrap()["resolvedUi"]["light"]["accentColor"], "#475D92FF");

        let changed = SDK_PALETTE.replace("#475D92", "#385278");
        assert!(set_system_palette(&theme, Some(&changed)).unwrap());
        let stored = read_base(&theme).unwrap();
        assert_eq!(stored["themeId"], SYSTEM_THEME_ID);
        assert_eq!(stored["resolvedUi"]["light"]["accentColor"], "#385278FF");
        assert!(!refresh_current_theme(&theme).unwrap());

        assert!(set_system_palette(&theme, None).unwrap());
        assert!(!sidecar.exists());
        assert!(read_base(&theme).unwrap().get("themeId").is_none());
        assert!(is_theme_unchosen(&theme).unwrap());
        assert!(!set_system_palette(&theme, None).unwrap());
    }

    #[test]
    fn system_palette_corrupt_sidecar_is_hidden_and_refresh_falls_back() {
        let dir = TempDir::new();
        let theme = dir.theme();
        let sidecar = write_system_palette_fixture(&dir);
        apply_theme(&theme, SYSTEM_THEME_ID).unwrap();
        fs::write(sidecar, "{}").unwrap();

        assert!(list_themes(&theme)
            .unwrap()
            .iter()
            .all(|entry| entry.id != SYSTEM_THEME_ID));
        assert!(apply_theme(&theme, SYSTEM_THEME_ID).is_err());
        assert!(duplicate_theme(&theme, SYSTEM_THEME_ID).is_err());
        assert!(get_theme_editor(&theme, crate::editor::EditorPlatform::Android).is_err());
        assert!(refresh_current_theme(&theme).unwrap());
        assert!(read_base(&theme).unwrap().get("themeId").is_none());
        assert!(is_theme_unchosen(&theme).unwrap());
    }

    #[test]
    fn system_palette_duplicate_keeps_generated_colors_after_palette_removal() {
        let dir = TempDir::new();
        let theme = dir.theme();
        assert!(set_system_palette(&theme, Some(SDK_PALETTE)).unwrap());
        let copy_id = duplicate_theme(&theme, SYSTEM_THEME_ID).unwrap();
        assert!(copy_id.starts_with("my."));
        assert!(set_system_palette(&theme, None).unwrap());

        let listed = list_themes(&theme).unwrap();
        let copy = listed.iter().find(|entry| entry.id == copy_id).unwrap();
        assert!(!copy.built_in);
        assert_eq!(copy.category, "custom");
        assert_eq!(copy.light.accent, "#475D92FF");
        assert_eq!(copy.dark.accent, "#B0C6FFFF");
    }

    #[test]
    fn editor_store_roundtrips_each_section_and_keeps_variants_separate() {
        let dir = TempDir::new();
        apply_theme(&dir.theme(), BLANK_THEME_ID).unwrap();
        let initial_count = installed_sources(&dir.theme()).unwrap().len();
        let platform = crate::editor::EditorPlatform::Macos;
        let fields = [
            ("common.accentColor", json!("#12345678")),
            ("pc.panel.paddingX", json!(13)),
            (
                "mobile.keyboard.keyTypes.enter.foreground",
                json!("#FEDCBA98"),
            ),
            ("mobile.candidateBar.showComment", json!(false)),
        ];
        let mut forked_id: Option<String> = None;
        for target in ["light", "dark"] {
            for (path, value) in &fields {
                let snapshot =
                    update_theme_editor(&dir.theme(), platform, target, path, Some(value.clone()))
                        .unwrap();
                let snapshot: Value = serde_json::from_str(&snapshot).unwrap();
                let id = snapshot["source"]["meta"]["id"].as_str().unwrap();
                match &forked_id {
                    None => {
                        assert!(id.starts_with("my.blank-"), "unexpected forked id: {id}");
                        crate::source::validate_theme_id(id).unwrap();
                        forked_id = Some(id.to_owned());
                    }
                    Some(expected) => assert_eq!(id, expected),
                }
                let source = read_source(&dir.theme(), id).unwrap();
                let pointer = format!("/{target}/{}", path.replace('.', "/"));
                assert_eq!(
                    crate::share::canonical_json(source.value.pointer(&pointer).unwrap()).unwrap(),
                    crate::share::canonical_json(snapshot["source"].pointer(&pointer).unwrap()).unwrap()
                );
                let compiled = fs::read_to_string(dir.theme()).unwrap();
                assert!(!compiled_theme_has_manual_edits(&source, &compiled).unwrap());
                update_theme_editor(&dir.theme(), platform, target, path, None).unwrap();
                assert!(read_source(&dir.theme(), id)
                    .unwrap()
                    .value
                    .pointer(&pointer)
                    .is_none());
            }
        }
        let snapshot: Value =
            serde_json::from_str(&get_theme_editor(&dir.theme(), platform).unwrap()).unwrap();
        assert_eq!(snapshot["resolvedLight"]["mobile"]["isDark"], false);
        assert_eq!(snapshot["resolvedDark"]["mobile"]["isDark"], true);
        assert_eq!(installed_sources(&dir.theme()).unwrap().len(), initial_count + 1);
    }

    #[test]
    fn editor_local_appearance_preserves_source_and_hand_edited_styles() {
        let dir = TempDir::new();
        apply_theme(&dir.theme(), DEFAULT_THEME_ID).unwrap();
        let initial_count = installed_sources(&dir.theme()).unwrap().len();
        let platform = crate::editor::EditorPlatform::Macos;
        let before = fs::read_to_string(dir.theme()).unwrap();
        let mut manual = yaml_object(&before).unwrap();
        manual["panel"]["paddingX"] = json!(17);
        fs::write(dir.theme(), value_yaml(&manual).unwrap()).unwrap();
        let before_read = fs::read_to_string(dir.theme()).unwrap();
        let preview: Value =
            serde_json::from_str(&get_theme_editor(&dir.theme(), platform).unwrap()).unwrap();
        assert_eq!(preview["resolvedLight"]["panel"]["paddingX"], 17.0);
        assert_eq!(
            preview["resolvedDark"]["panel"]["paddingX"],
            crate::resolve_compiled_theme_yaml(&before_read, EffectiveColorScheme::Dark).panel.padding_x
        );
        assert_eq!(fs::read_to_string(dir.theme()).unwrap(), before_read);
        assert_eq!(installed_sources(&dir.theme()).unwrap().len(), initial_count);
        let snapshot =
            set_theme_editor_color_scheme(&dir.theme(), platform, Some(UiColorScheme::Dark)).unwrap();
        let snapshot: Value = serde_json::from_str(&snapshot).unwrap();
        assert_eq!(snapshot["colorScheme"], "dark");
        let snapshot = set_theme_editor_color_scheme(&dir.theme(), platform, None).unwrap();
        let snapshot: Value = serde_json::from_str(&snapshot).unwrap();
        assert_eq!(snapshot["colorScheme"], "auto");
        assert!(read_base(&dir.theme()).unwrap()["ui"].get("colorScheme").is_none());
        assert_eq!(snapshot["source"], preview["source"]);
        let after = read_base(&dir.theme()).unwrap();
        assert_eq!(after["themeId"], DEFAULT_THEME_ID);
        assert_eq!(after["panel"]["paddingX"], 17);
        assert_eq!(installed_sources(&dir.theme()).unwrap().len(), initial_count);
        assert!(
            compiled_theme_has_manual_edits(
                &default_theme_source(Some(&dir.theme())),
                &value_yaml(&after).unwrap()
            )
            .unwrap()
        );
        let snapshot = update_theme_editor(
            &dir.theme(),
            platform,
            "dark",
            "pc.font.size",
            Some(json!(26)),
        )
        .unwrap();
        let snapshot: Value = serde_json::from_str(&snapshot).unwrap();
        let saved_id = snapshot["source"]["meta"]["id"].as_str().unwrap();
        assert!(saved_id.starts_with("my.current-"), "unexpected id: {saved_id}");
        assert_eq!(snapshot["source"]["meta"]["name"], preview["source"]["meta"]["name"]);
        assert_eq!(
            snapshot["source"]["meta"]["appearance"],
            preview["source"]["meta"]["appearance"]
        );
        assert_eq!(snapshot["source"]["light"], preview["source"]["light"]);
        assert_eq!(snapshot["resolvedLight"]["panel"]["paddingX"], 17.0);
        assert_eq!(snapshot["resolvedDark"]["font"]["size"], 26.0);
        assert_eq!(snapshot["colorScheme"], "auto");
    }

    #[test]
    fn editor_invalid_edits_have_no_filesystem_side_effects() {
        let dir = TempDir::new();
        let platform = crate::editor::EditorPlatform::Macos;
        for (target, path, value) in [
            ("base", "common.accentColor", Some(json!("#FFFFFF"))),
            ("light", "meta.id", Some(json!("../../escape"))),
            (
                "dark",
                "mobile.candidateBar.showComment",
                Some(json!("false")),
            ),
            (
                "light",
                "common.font",
                Some(json!({"family": "New", "weight": "unsupported"})),
            ),
            (
                "dark",
                "common.font",
                Some(json!({"family": 42, "weight": "regular"})),
            ),
        ] {
            assert!(update_theme_editor(&dir.theme(), platform, target, path, value).is_err());
            assert!(!dir.theme().exists());
            assert!(!dir.0.join("themes").exists());
        }
        let snapshot = get_theme_editor(&dir.theme(), platform).unwrap();
        assert!(snapshot.contains(default_theme_id(Some(&dir.theme()))));
        assert!(!dir.theme().exists());
    }

    #[test]
    fn v2_migration_golden_corpus_is_byte_identical_in_both_schemes() {
        let corpus = [
            ("default", crate::DEFAULT_THEME_YAML),
            ("mobile-color-channel", "mobile:\n  keyboard:\n    key:\n      borderColor: '#FF222C1C'\n"),
            ("accent", "ui:\n  accentColor: '#FF3366'\n"),
            ("accent-explicit", "ui:\n  accentColor: '#30AA70'\ncandidate:\n  selectedBackground: '#F1E2D3'\n  pressedBackground: '#ABCDEF'\nmodeHint:\n  foreground: '#010203'\n"),
            ("corner-explicit", "ui:\n  cornerRadius: 25\ncandidate:\n  cornerRadius: 2\nnavigation:\n  cornerRadius: 1\n"),
            ("dark-background-on-light", "ui:\n  backgroundColor: '#151A20'\n  colorScheme: light\nlight:\n  candidate:\n    foreground: '#152535'\ndark:\n  candidate:\n    foreground: '#EEF0FF'\n"),
            ("font-light", "font:\n  weight: light\n  size: 27\n"),
            ("font-heavy", "font:\n  weight: heavy\n  family: 'PingFang SC, Microsoft YaHei UI, Noto Sans CJK SC'\n"),
            ("invalid-short-accent", "ui: {accentColor: '#abc'}\n"),
            ("invalid-alpha-background", "ui: {backgroundColor: '#20304080'}\n"),
            ("legacy-text", "font: {family: ' A ,B,  C D '}\ncandidate: {labelSuffix: '12345678'}\nmodeHint: {chineseText: '12345678', englishText: 'ABCDEFGH'}\n"),
            ("every-ui-flag", "ui:\n  color_scheme: auto\n  nightMode: false\n  embedded_composition: true\n  hide_candidate_panel: true\n  show_tray_mode_indicator: false\n  accentColor: '#FA8444'\n  cornerRadius: 9\n  backgroundColor: '#F0EEE8'\nfont:\n  family: 'A, B, C'\n  weight: ultralight\npanel:\n  maxWidth: 450\ncandidate:\n  maxWidth: 250\n"),
        ];
        let dir = TempDir::new();
        for (name, yaml) in corpus {
            let source = migrate_v2_theme(yaml, "my.golden", name).unwrap();
            let source = parse_theme_source_yaml(&source.to_yaml().unwrap()).unwrap();
            assert!(source.value.get("ui").is_none());
            fs::write(dir.theme(), compile_theme(&source, yaml).unwrap()).unwrap();
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let old = crate::resolve_legacy_theme_yaml(yaml, scheme);
                let new = crate::resolve_theme_from_paths_with_system_scheme(
                    None,
                    Some(&dir.theme()),
                    scheme,
                );
                assert_eq!(
                    crate::resolved_theme_json(&new).unwrap(),
                    crate::resolved_theme_json(&old).unwrap(),
                    "{name} {scheme:?}"
                );
            }
        }
    }

    #[test]
    fn migration_is_once_and_extracts_keyboard_without_overwriting_it() {
        for existing_keyboard in [false, true] {
            let dir = TempDir::new();
            fs::write(
                dir.theme(),
                "ui:\n  accentColor: '#123456'\nkeyboard:\n  height: 260\n",
            )
            .unwrap();
            let keyboard = dir.0.join("keyboard.yaml");
            if existing_keyboard {
                fs::write(&keyboard, "height: 310\n").unwrap();
            }
            assert!(migrate_current_theme_once(&dir.theme()).unwrap());
            let saved = fs::read_to_string(dir.0.join("themes/my.current.yaml")).unwrap();
            assert!(!migrate_current_theme_once(&dir.theme()).unwrap());
            assert_eq!(
                saved,
                fs::read_to_string(dir.0.join("themes/my.current.yaml")).unwrap()
            );
            let layout: Value =
                serde_yaml::from_str(&fs::read_to_string(keyboard).unwrap()).unwrap();
            assert_eq!(layout["height"], if existing_keyboard { 310 } else { 260 });
            let compiled = read_base(&dir.theme()).unwrap();
            assert_eq!(compiled["version"], 2);
            assert!(compiled.get("common").is_none());
            assert!(compiled.get("keyboard").is_none());
            assert!(compiled["ui"].get("accentColor").is_none());
        }
    }

    #[test]
    fn migration_recovers_orphaned_and_missing_sources() {
        for (missing_source, appearance) in [
            (false, "both"),
            (true, "both"),
            (true, "light"),
            (true, "dark"),
        ] {
            let dir = TempDir::new();
            fs::write(dir.theme(), "ui: {accentColor: '#FF0000'}\n").unwrap();
            if missing_source {
                migrate_current_theme_once(&dir.theme()).unwrap();
                let mut source = read_current_theme_source(&dir.theme()).unwrap().unwrap();
                source.value["meta"]["appearance"] = json!(appearance);
                let source = parse_source_value(source.value).unwrap();
                save_source_and_compile(&dir.theme(), &source, &read_base(&dir.theme()).unwrap())
                    .unwrap();
                fs::remove_dir_all(dir.0.join("themes")).unwrap();
            } else {
                fs::create_dir_all(dir.0.join("themes")).unwrap();
                fs::write(dir.0.join("themes/my.current.yaml"), "orphaned source").unwrap();
            }
            let before: Vec<_> = [EffectiveColorScheme::Light, EffectiveColorScheme::Dark]
                .into_iter()
                .map(|scheme| {
                    crate::resolved_theme_json(&crate::resolve_theme_from_paths_with_system_scheme(
                        None,
                        Some(&dir.theme()),
                        scheme,
                    ))
                    .unwrap()
                })
                .collect();
            assert!(refresh_current_theme(&dir.theme()).unwrap());
            assert!(!refresh_current_theme(&dir.theme()).unwrap());
            for (index, scheme) in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark]
                .into_iter()
                .enumerate()
            {
                assert_eq!(
                    crate::resolved_theme_json(
                        &crate::resolve_theme_from_paths_with_system_scheme(
                            None,
                            Some(&dir.theme()),
                            scheme
                        )
                    )
                    .unwrap(),
                    before[index]
                );
            }
            crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Dark, None).unwrap();
            assert_eq!(
                read_base(&dir.theme()).unwrap()["ui"]["colorScheme"],
                "dark"
            );
            assert!(read_current_theme_source(&dir.theme()).unwrap().is_some());
        }
    }

    #[test]
    fn writeback_keeps_migrated_text_verbatim() {
        let dir = TempDir::new();
        fs::write(
            dir.theme(),
            "font: {family: ' A ,B,  C D '}\ncandidate: {labelSuffix: '12345678'}\n",
        )
        .unwrap();
        crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Auto, None).unwrap();
        crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Dark, None).unwrap();
        let theme = crate::resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&dir.theme()),
            EffectiveColorScheme::Light,
        );
        assert_eq!(theme.font.family.as_deref(), Some(" A ,B,  C D "));
        assert_eq!(theme.candidate.label_suffix, "12345678");
    }

    #[test]
    fn manual_edit_detection_preserves_edits_as_a_new_source() {
        let dir = TempDir::new();
        fs::write(dir.theme(), "version: 2\npanel: {gap: 5}\n").unwrap();
        migrate_current_theme_once(&dir.theme()).unwrap();
        let original = fs::read_to_string(dir.0.join("themes/my.current.yaml")).unwrap();
        let source = read_current_theme_source(&dir.theme()).unwrap().unwrap();
        let mut base = read_base(&dir.theme()).unwrap();
        let mut bad_hash = base.clone();
        bad_hash["themeHash"] = Value::String("0000000000000000".into());
        assert!(
            !compiled_theme_has_manual_edits(&source, &value_yaml(&bad_hash).unwrap()).unwrap()
        );
        base["ui"]["hideCandidatePanel"] = Value::Bool(true);
        assert!(
            !compiled_theme_has_manual_edits(&source, &value_yaml(&base).unwrap()).unwrap()
        );
        base["candidate"]["labelSuffix"] = Value::String(")".into());
        fs::write(dir.theme(), value_yaml(&base).unwrap()).unwrap();
        assert!(compiled_theme_has_manual_edits(&source, &value_yaml(&base).unwrap()).unwrap());
        let path = resolve_manual_theme_edits_unlocked(&dir.theme()).unwrap();
        let new = read_current_theme_source(&dir.theme()).unwrap().unwrap();
        let compiled = read_base(&dir.theme()).unwrap();
        assert!(
            !compiled_theme_has_manual_edits(&new, &value_yaml(&compiled).unwrap()).unwrap()
        );
        assert_eq!(
            fs::read_to_string(dir.0.join("themes/my.current.yaml")).unwrap(),
            original
        );
        let file_name = path.file_name().unwrap().to_str().unwrap();
        assert!(
            file_name.starts_with("my.current-") && file_name.ends_with(".yaml"),
            "unexpected manual copy file: {file_name}"
        );
        assert_eq!(compiled["candidate"]["labelSuffix"], ")");
    }

    #[test]
    fn save_manual_copy_preserves_both_resolved_variants_and_source_partial() {
        let dir = TempDir::new();
        let source = parse_source_value(json!({"version":3,"meta":{"id":"my.original","name":"Original","author":"Author","appearance":"both"},"common":{"accentColor":"#123456","cornerRadius":21,"font":{"family":"A, B","weight":"heavy"}},"future":{"keep":true},"dark":{"pc":{"candidate":{"foreground":"#FFEECC"}}}})).unwrap();
        save_source_and_compile(
            &dir.theme(),
            &source,
            &json!({"ui":{"hideCandidatePanel":true}}),
        )
        .unwrap();
        let mut manual = read_base(&dir.theme()).unwrap();
        manual["candidate"]["labelSuffix"] = json!(")");
        manual["dark"]["candidate"]["labelSuffix"] = json!("]");
        fs::write(dir.theme(), value_yaml(&manual).unwrap()).unwrap();
        let before: Vec<_> = [EffectiveColorScheme::Light, EffectiveColorScheme::Dark]
            .into_iter()
            .map(|scheme| {
                crate::resolved_theme_json(&crate::resolve_theme_from_paths_with_system_scheme(
                    None,
                    Some(&dir.theme()),
                    scheme,
                ))
                .unwrap()
            })
            .collect();
        resolve_manual_theme_edits_unlocked(&dir.theme()).unwrap();
        let copy = read_current_theme_source(&dir.theme()).unwrap().unwrap();
        assert_eq!(copy.value["meta"]["author"], "Author");
        assert_eq!(copy.value["future"]["keep"], true);
        assert_eq!(copy.value["common"], source.value["common"]);
        assert_eq!(copy.value["light"]["pc"]["candidate"]["labelSuffix"], ")");
        assert_eq!(copy.value["dark"]["pc"]["candidate"]["labelSuffix"], "]");
        assert!(copy.value["light"].get("mobile").is_none());
        for (index, scheme) in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark]
            .into_iter()
            .enumerate()
        {
            let after =
                crate::resolved_theme_json(&crate::resolve_theme_from_paths_with_system_scheme(
                    None,
                    Some(&dir.theme()),
                    scheme,
                ))
                .unwrap();
            assert_eq!(after, before[index], "{scheme:?}");
        }
        assert!(dir.0.join("themes/my.original.yaml").is_file());
    }

    #[test]
    fn unrepresentable_manual_changes_are_backed_up_without_blocking_writeback() {
        for appearance in ["light", "both"] {
            let dir = TempDir::new();
            let source = parse_source_value(json!({"version":3,"meta":{"id":"my.original","name":"Original","appearance":appearance},"common":{"accentColor":"#123456"}})).unwrap();
            save_source_and_compile(
                &dir.theme(),
                &source,
                &json!({"ui":{"hideCandidatePanel":true,"showTrayModeIndicator":false},"future":{"keep":true}}),
            ).unwrap();
            let source_path = dir.0.join("themes/my.original.yaml");
            let original_source = fs::read_to_string(&source_path).unwrap();
            let mut manual = read_base(&dir.theme()).unwrap();
            if appearance == "light" {
                manual["dark"]["candidate"]["labelSuffix"] = json!(")");
            } else {
                manual["mobile"]["keyboard"]["keyStates"]["selected"]["background"] =
                    serde_json::to_value(crate::parse_color("#ABCDEF").unwrap()).unwrap();
            }
            let original_compiled = value_yaml(&manual).unwrap();
            fs::write(dir.theme(), &original_compiled).unwrap();
            for _ in 0..3 {
                crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Auto, None).unwrap();
                let compiled = read_base(&dir.theme()).unwrap();
                assert_eq!(compiled["ui"]["hideCandidatePanel"], true);
                assert_eq!(compiled["ui"]["showTrayModeIndicator"], false);
                assert_eq!(compiled["future"]["keep"], true);
            }
            assert_eq!(fs::read_to_string(&source_path).unwrap(), original_source);
            let backups: Vec<_> = fs::read_dir(&dir.0)
                .unwrap()
                .map(|entry| entry.unwrap().path())
                .filter(|path| {
                    path.file_name()
                        .unwrap()
                        .to_string_lossy()
                        .starts_with("theme.yaml.manual-")
                })
                .collect();
            assert_eq!(backups.len(), 1);
            assert_eq!(fs::read_to_string(&backups[0]).unwrap(), original_compiled);
            assert!(!dir.0.join("themes/my.current-2.yaml").exists());
        }
    }

    #[test]
    fn source_writeback_preserves_unknown_fields_and_keeps_v2_separate() {
        let dir = TempDir::new();
        fs::write(
            dir.theme(),
            "version: 2\nui:\n  showTrayModeIndicator: false\npanel:\n  gap: 5\n",
        )
        .unwrap();
        migrate_current_theme_once(&dir.theme()).unwrap();
        let path = dir.0.join("themes/my.current.yaml");
        let mut source = read_current_theme_source(&dir.theme()).unwrap().unwrap();
        source.value["future"] = json!({"untouched": true});
        source = parse_source_value(source.value).unwrap();
        save_source_and_compile(&dir.theme(), &source, &read_base(&dir.theme()).unwrap()).unwrap();
        crate::write_ime_ui_settings_to_path(
            &dir.theme(),
            UiColorScheme::Dark,
            crate::PanelOrientation::Horizontal,
            Some("#123456".into()),
            27.0,
            Some(22.0),
            "#445566".into(),
        )
        .unwrap();
        let source = read_current_theme_source(&dir.theme()).unwrap().unwrap();
        assert_eq!(source.value["future"]["untouched"], true);
        assert_eq!(source.value["version"], 3);
        assert!(source.value.get("ui").is_none());
        assert!(path.is_file());
        let drawn = drawn_theme_source(Some(&dir.theme())).unwrap().unwrap();
        assert_eq!(drawn.value["pc"]["font"]["size"], 27.0);
        let compiled = read_base(&dir.theme()).unwrap();
        assert_eq!(compiled["version"], 2);
        assert_eq!(compiled["ui"]["colorScheme"], "dark");
        assert_eq!(compiled["ui"]["showTrayModeIndicator"], false);
        assert_eq!(compiled["font"]["size"], 27.0);
        assert!(compiled["ui"].get("accentColor").is_none());
        assert!(compiled.get("common").is_none());
    }

    #[test]
    fn quick_appearance_updates_edited_variants_without_replaying_untouched_values() {
        let dir = TempDir::new();
        let path = dir.theme();
        let source = parse_source_value(json!({
            "version": 3,
            "meta": {"id": "my.shortcuts", "name": "Shortcuts", "appearance": "both"},
            "light": {
                "common": {"accentColor": "#558844", "backgroundColor": "#F0E0D0", "cornerRadius": 14},
                "pc": {
                    "font": {"size": 18, "commentSize": 12},
                    "panel": {"background": "#D0F0E080", "cornerRadius": 20},
                    "candidate": {"selectedLabelColor": "#002200", "selectedBackground": "#667788", "cornerRadius": 3}
                }
            },
            "dark": {
                "common": {"accentColor": "#AA99DD", "backgroundColor": "#202020", "cornerRadius": 16},
                "pc": {"font": {"size": 28, "commentSize": 22}, "panel": {"background": "#202020A0"}}
            }
        }))
        .unwrap();
        save_source_and_compile(&path, &source, &json!({"ui": {"colorScheme": "light"}}))
            .unwrap();
        let resolve = |scheme| {
            crate::resolve_theme_from_paths_with_system_scheme(None, Some(&path), scheme)
        };
        let color = |hex| crate::parse_color(hex).unwrap();

        // The App submits the current variant's displayed values with a mode-only change.
        crate::write_ime_ui_settings_to_path(
            &path,
            UiColorScheme::Auto,
            crate::PanelOrientation::Horizontal,
            None,
            18.0,
            Some(14.0),
            "#F0E0D0".into(),
        )
        .unwrap();
        assert_eq!(
            read_current_theme_source(&path).unwrap().unwrap().value,
            source.value
        );
        assert!(get_theme_adjustments(&path).unwrap().is_empty());
        let mut base = read_base(&path).unwrap();
        base["ui"]["colorScheme"] = json!("light");
        write_compiled(&path, &source, &base).unwrap();

        // Selecting the current swatch reapplies it through adjustments while keeping source untouched.
        crate::write_ime_ui_settings_to_path_with_changes(
            &path,
            UiColorScheme::Light,
            crate::PanelOrientation::Horizontal,
            Some("#558844".into()),
            32.0,
            Some(14.0),
            "#F0E0D0".into(),
            Some(crate::IME_UI_RADIUS_CHANGED | crate::IME_UI_BACKGROUND_CHANGED),
        )
        .unwrap();
        let light = resolve(EffectiveColorScheme::Light);
        assert_eq!(light.panel.background, color("#F0E0D0"));
        assert_eq!(light.panel.corner_radius, 14.0);
        assert_eq!(light.candidate.selected_background, color("#558844"));
        assert_eq!(light.font.size, 18.0);
        // Reset adjustments before next step.
        remove_adjustments_for(&path, "my.shortcuts").unwrap();
        save_source_and_compile(&path, &source, &base).unwrap();

        let preview = crate::resolve_candidate_panel_preview_from_paths(
            None,
            Some(&path),
            EffectiveColorScheme::Dark,
            UiColorScheme::Auto,
            "#EE5500",
            18.0,
            Some(9.0),
            "#E8DED2",
        )
        .unwrap();

        // A shortcut edit wins over the same controls in either variant without modifying the theme file.
        crate::write_ime_ui_settings_to_path(
            &path,
            UiColorScheme::Auto,
            crate::PanelOrientation::Horizontal,
            Some("#EE5500".into()),
            18.0,
            Some(9.0),
            "#E8DED2".into(),
        )
        .unwrap();
        assert_eq!(
            read_current_theme_source(&path).unwrap().unwrap().value,
            source.value
        );
        let light = resolve(EffectiveColorScheme::Light);
        let dark = resolve(EffectiveColorScheme::Dark);
        for theme in [&light, &dark] {
            assert_eq!(theme.ui.accent_color, Some(color("#EE5500")));
            assert_eq!(theme.panel.corner_radius, 9.0);
            assert!(
                crate::contrast_ratio(
                    composite_over(theme.candidate.selected_background, theme.panel.background),
                    theme.candidate.selected_label_color
                ) >= 4.5
            );
        }
        assert_eq!(light.panel.background, color("#E8DED2"));
        assert_eq!(dark.panel.background, color("#E8DED2"));
        assert_eq!(light.candidate.corner_radius, 3.0);
        assert_eq!(light.candidate.selected_background, color("#EE5500"));
        assert_eq!(light.font.size, 18.0);
        assert_eq!(dark.font.size, 28.0);
        assert_eq!(light.font.comment_size, 12.0);
        assert_eq!(dark.font.comment_size, 22.0);
        assert_eq!(
            crate::resolved_theme_json(&preview).unwrap(),
            crate::resolved_theme_json(&crate::scaled_candidate_panel(&dark)).unwrap()
        );

        // Clearing radius and background restores the theme's own values, not generic defaults.
        crate::write_theme_appearance_to_path(
            &path,
            UiColorScheme::Auto,
            None,
            Some(None),
            Some(String::new()),
        )
        .unwrap();
        let light = resolve(EffectiveColorScheme::Light);
        let dark = resolve(EffectiveColorScheme::Dark);
        assert_eq!(light.ui.corner_radius, Some(14.0));
        assert_eq!(dark.ui.corner_radius, Some(16.0));
        assert_eq!(light.panel.corner_radius, 20.0);
        assert_eq!(light.panel.background, color("#D0F0E080"));
        assert_eq!(dark.panel.background, color("#202020A0"));
    }

    #[test]
    fn invalid_local_ui_is_repaired_without_panicking_or_losing_source_fields() {
        for invalid in [json!([]), json!(false)] {
            let dir = TempDir::new();
            fs::write(
                dir.theme(),
                "font: {size: 27}\ncandidate: {labelSuffix: ')'}\nfuture: {keep: true}\n",
            )
            .unwrap();
            migrate_current_theme_once(&dir.theme()).unwrap();
            let mut base = read_base(&dir.theme()).unwrap();
            base["ui"] = invalid;
            let original = value_yaml(&base).unwrap();
            fs::write(dir.theme(), &original).unwrap();
            for _ in 0..2 {
                crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Dark, None).unwrap();
                let base = read_base(&dir.theme()).unwrap();
                assert_eq!(base["ui"]["colorScheme"], "dark");
                assert_eq!(base["font"]["size"], 27.0);
                assert_eq!(base["candidate"]["labelSuffix"], ")");
                assert_eq!(base["future"]["keep"], true);
                assert_manual_backup(&dir, &original);
            }
        }
    }

    fn assert_manual_backup(dir: &TempDir, original: &str) {
        let backups: Vec<_> = fs::read_dir(&dir.0)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .filter(|path| {
                path.file_name()
                    .unwrap()
                    .to_string_lossy()
                    .starts_with("theme.yaml.manual-")
            })
            .collect();
        assert_eq!(backups.len(), 1);
        let name = backups[0].file_name().unwrap().to_str().unwrap();
        name.strip_prefix("theme.yaml.manual-")
            .unwrap()
            .strip_suffix(".bak")
            .unwrap()
            .parse::<u64>()
            .unwrap();
        assert_eq!(fs::read_to_string(&backups[0]).unwrap(), original);
    }

    #[test]
    fn malformed_theme_is_backed_up_before_requested_settings_are_written() {
        for original in ["ui: [", "ui:\n  colorScheme: [dark", "- not-a-mapping"] {
            let dir = TempDir::new();
            fs::write(dir.theme(), original).unwrap();
            crate::write_ime_ui_settings_to_path(
                &dir.theme(),
                UiColorScheme::Dark,
                crate::PanelOrientation::Horizontal,
                Some("#123456".into()),
                27.0,
                Some(9.0),
                "#654321".into(),
            )
            .unwrap();
            let base = read_base(&dir.theme()).unwrap();
            assert_eq!(base["ui"]["colorScheme"], "dark");
            assert_eq!(base["panel"]["orientation"], "horizontal");
            assert_eq!(base["font"]["size"], 27.0);
            assert!(is_theme_unchosen(&dir.theme()).unwrap());
            let record = get_theme_adjustments(&dir.theme()).unwrap();
            assert_eq!(record.accent_color.as_deref(), Some("#123456"));
            assert_eq!(record.corner_radius, Some(9.0));
            assert_eq!(record.background_color.as_deref(), Some("#654321"));
            assert_eq!(record.font_size, Some(27.0));
            assert_manual_backup(&dir, original);
        }
    }

    #[test]
    fn malformed_theme_writeback_never_overwrites_existing_sources() {
        for active in [CURRENT_THEME_ID, "my.other"] {
            for original in ["ui: [", "ui:\n  colorScheme: [dark", "- not-a-mapping"] {
                let dir = TempDir::new();
                let mut originals = Vec::new();
                for id in ["my.current", "my.current-2", "my.other"] {
                    let source = parse_source_value(json!({
                        "version": 3, "meta": {"id": id, "name": "Custom"},
                        "common": {
                            "accentColor": "#123456FF", "cornerRadius": 9,
                            "backgroundColor": "#654321",
                        },
                    }))
                    .unwrap();
                    save_source_and_compile(&dir.theme(), &source, &json!({})).unwrap();
                    let path = source_path(&dir.theme(), id);
                    originals.push((path.clone(), fs::read(&path).unwrap()));
                }
                let source = parse_theme_source_yaml(
                    &fs::read_to_string(source_path(&dir.theme(), active)).unwrap(),
                )
                .unwrap();
                fs::write(dir.theme(), compile_theme(&source, "{}").unwrap()).unwrap();
                fs::write(dir.theme(), original).unwrap();
                for _ in 0..2 {
                    crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Dark, None).unwrap();
                    for (path, content) in &originals {
                        assert_eq!(&fs::read(path).unwrap(), content, "{}", path.display());
                    }
                    assert_eq!(
                        read_base(&dir.theme()).unwrap()["ui"]["colorScheme"],
                        "dark"
                    );
                    assert!(drawn_theme_source(Some(&dir.theme())).unwrap().is_some());
                    assert_manual_backup(&dir, original);
                }
            }
        }
    }

    #[test]
    fn migration_discards_only_invalid_mapping_sections_and_backs_up_original() {
        for section in ["ui", "panel", "light", "dark"] {
            for invalid in [json!([]), json!(false)] {
                let dir = TempDir::new();
                let mut base = json!({
                    "ui": {"embeddedComposition": true, "hideCandidatePanel": true, "showTrayModeIndicator": false},
                    "font": {"size": 27}, "candidate": {"labelSuffix": ")"},
                    "future": {"keep": [1, 2]},
                });
                base[section] = invalid;
                let original = value_yaml(&base).unwrap();
                fs::write(dir.theme(), &original).unwrap();
                crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Dark, None).unwrap();
                let saved = read_base(&dir.theme()).unwrap();
                assert_eq!(saved["ui"]["colorScheme"], "dark");
                if section != "ui" {
                    assert_eq!(saved["ui"]["embeddedComposition"], true);
                    assert_eq!(saved["ui"]["hideCandidatePanel"], true);
                    assert_eq!(saved["ui"]["showTrayModeIndicator"], false);
                }
                assert_eq!(saved["font"]["size"], 27.0);
                assert_eq!(saved["candidate"]["labelSuffix"], ")");
                assert_eq!(saved["future"]["keep"], json!([1, 2]));
                assert_manual_backup(&dir, &original);
            }
        }
    }

    #[test]
    fn startup_refresh_falls_back_from_removed_built_in_theme() {
        let dir = TempDir::new();
        let theme = dir.theme();
        let surface = "retired";
        let image = format!("{surface}-steel");
        let base = json!({
            "version": 3,
            "themeId": "keytao.removed-for-test",
            "mobile": {"keyboard": {"keySurface": surface, "backgroundImage": image}},
            "ui": {"colorScheme": "dark"},
        });
        fs::write(&theme, value_yaml(&base).unwrap()).unwrap();

        assert!(refresh_current_theme(&theme).unwrap());
        let compiled = fs::read_to_string(&theme).unwrap();
        let resolved = yaml_object(&compiled).unwrap();
        assert!(resolved.get("themeId").is_none());
        assert!(is_theme_unchosen(&theme).unwrap());
        assert!(list_themes(&theme)
            .unwrap()
            .into_iter()
            .any(|entry| entry.id == default_theme_id(Some(&theme)) && entry.current));
        assert!(!compiled.contains("keySurface"));
        assert!(!compiled.contains(&image));
        assert_eq!(resolved["ui"]["colorScheme"], "dark");
        assert!(!dir.0.join("themes").exists());
        assert!(!refresh_current_theme(&theme).unwrap());
    }

    #[test]
    fn startup_refresh_updates_old_compilation_without_confusing_manual_edits() {
        let dir = TempDir::new();
        apply_theme(&dir.theme(), BLANK_THEME_ID).unwrap();
        let source = read_current_theme_source(&dir.theme()).unwrap().unwrap();
        let mut older = read_base(&dir.theme()).unwrap();
        older["font"]["labelSize"] = json!(17);
        older["compiledHash"] = json!(crate::source::compiled_appearance_hash(&older).unwrap());
        fs::write(dir.theme(), value_yaml(&older).unwrap()).unwrap();
        assert!(!compiled_theme_has_manual_edits(&source, &value_yaml(&older).unwrap()).unwrap());
        assert!(refresh_current_theme(&dir.theme()).unwrap());
        assert!(!refresh_current_theme(&dir.theme()).unwrap());
        let mut manual = read_base(&dir.theme()).unwrap();
        manual["font"]["labelSize"] = json!(19);
        fs::write(dir.theme(), value_yaml(&manual).unwrap()).unwrap();
        assert!(!refresh_current_theme(&dir.theme()).unwrap());
        assert_eq!(read_base(&dir.theme()).unwrap()["font"]["labelSize"], 19);
    }

    #[test]
    fn local_source_edits_recompile_without_forking_or_losing_changes() {
        for refresh in [false, true] {
            let dir = TempDir::new();
            fs::write(dir.theme(), "panel: {gap: 5}\n").unwrap();
            migrate_current_theme_once(&dir.theme()).unwrap();
            let mut source = read_current_theme_source(&dir.theme()).unwrap().unwrap();
            source.value["common"]["accentColor"] = json!("#00FF00FF");
            fs::write(
                dir.0.join("themes/my.current.yaml"),
                source.to_yaml().unwrap(),
            )
            .unwrap();
            if refresh {
                assert!(refresh_current_theme(&dir.theme()).unwrap());
            }
            crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Auto, None).unwrap();
            let source = read_current_theme_source(&dir.theme()).unwrap().unwrap();
            assert_eq!(source.id(), CURRENT_THEME_ID);
            assert_eq!(source.value["common"]["accentColor"], "#00FF00FF");
            assert_eq!(
                crate::resolve_theme_from_paths_with_system_scheme(
                    None,
                    Some(&dir.theme()),
                    EffectiveColorScheme::Light
                )
                .ui
                .accent_color,
                crate::parse_color("#00FF00")
            );
        }
    }

    #[test]
    fn manual_legacy_ui_knobs_are_not_silently_recompiled_away() {
        for (key, value) in [
            ("accentColor", json!("#FF0000")),
            ("cornerRadius", json!(25)),
            ("backgroundColor", json!("#203040")),
        ] {
            let dir = TempDir::new();
            apply_theme(&dir.theme(), BLANK_THEME_ID).unwrap();
            let source = read_current_theme_source(&dir.theme()).unwrap().unwrap();
            let mut base = read_base(&dir.theme()).unwrap();
            base["ui"][key] = value;
            let yaml = value_yaml(&base).unwrap();
            fs::write(dir.theme(), &yaml).unwrap();
            assert!(compiled_theme_has_manual_edits(&source, &yaml).unwrap());
            assert!(!refresh_current_theme(&dir.theme()).unwrap());
            assert_eq!(fs::read_to_string(dir.theme()).unwrap(), yaml);
        }
    }

    fn manual_appearance_writebacks(
        section: &str,
        key: &str,
        value: Value,
        preserve_manual_edit: bool,
    ) {
        let dir = TempDir::new();
        fs::write(dir.theme(), "ui: {embeddedComposition: true, hideCandidatePanel: true, showTrayModeIndicator: false}\ncandidate: {labelSuffix: ')'}\nfuture: {keep: true}\n").unwrap();
        migrate_current_theme_once(&dir.theme()).unwrap();
        let original_source = fs::read_to_string(dir.0.join("themes/my.current.yaml")).unwrap();
        let source = read_current_theme_source(&dir.theme()).unwrap().unwrap();
        let mut base = read_base(&dir.theme()).unwrap();
        base[section][key] = value;
        let manual_yaml = value_yaml(&base).unwrap();
        fs::write(dir.theme(), &manual_yaml).unwrap();
        let expected_yaml = if preserve_manual_edit {
            manual_yaml.clone()
        } else {
            compile_theme(&source, &manual_yaml).unwrap()
        };
        let expected: Vec<_> = [EffectiveColorScheme::Light, EffectiveColorScheme::Dark]
            .into_iter()
            .map(|scheme| {
                crate::resolved_theme_json(&crate::resolve_compiled_theme_yaml(
                    &expected_yaml,
                    scheme,
                ))
                .unwrap()
            })
            .collect();
        for _ in 0..3 {
            crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Auto, None).unwrap();
            let backups: Vec<_> = fs::read_dir(&dir.0)
                .unwrap()
                .map(|entry| entry.unwrap().path())
                .filter(|path| {
                    let name = path.file_name().unwrap().to_string_lossy();
                    name.starts_with("theme.yaml.manual-") && name.ends_with(".bak")
                })
                .collect();
            if preserve_manual_edit {
                assert!(backups.is_empty());
            } else {
                assert_eq!(backups.len(), 1);
                assert_eq!(fs::read_to_string(&backups[0]).unwrap(), manual_yaml);
            }
            let base = read_base(&dir.theme()).unwrap();
            assert_eq!(base["ui"]["embeddedComposition"], true);
            assert_eq!(base["ui"]["hideCandidatePanel"], true);
            assert_eq!(base["ui"]["showTrayModeIndicator"], false);
            assert_eq!(base["future"]["keep"], true);
            for (index, scheme) in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark]
                .into_iter()
                .enumerate()
            {
                let theme = crate::resolve_theme_from_paths_with_system_scheme(
                    None,
                    Some(&dir.theme()),
                    scheme,
                );
                assert_eq!(theme.candidate.label_suffix, ")");
                assert_eq!(crate::resolved_theme_json(&theme).unwrap(), expected[index]);
            }
        }
        let current_id = read_current_theme_source(&dir.theme())
            .unwrap()
            .unwrap()
            .id()
            .to_owned();
        if preserve_manual_edit {
            assert!(
                current_id.starts_with("my.current-"),
                "unexpected preserved manual id: {current_id}"
            );
        } else {
            assert_eq!(current_id, CURRENT_THEME_ID);
        }
        assert_eq!(
            fs::read_to_string(dir.0.join("themes/my.current.yaml")).unwrap(),
            original_source
        );
    }

    #[test]
    fn manual_accent_survives_three_source_writebacks() {
        manual_appearance_writebacks("ui", "accentColor", json!("#FF0000"), true);
    }

    #[test]
    fn manual_radius_survives_three_writebacks() {
        manual_appearance_writebacks("ui", "cornerRadius", json!(25), true);
    }

    #[test]
    fn manual_background_is_backed_up_before_three_source_writebacks() {
        manual_appearance_writebacks("ui", "backgroundColor", json!("#203040"), false);
    }

    #[test]
    fn manual_panel_color_survives_three_source_writebacks() {
        manual_appearance_writebacks("panel", "background", json!("#11223344"), true);
    }

    #[test]
    fn built_in_quick_controls_keep_id_and_document_ids_cannot_escape_themes_directory() {
        let dir = TempDir::new();
        apply_theme(&dir.theme(), "keytao.peach").unwrap();
        crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Auto, Some("#123456".into()))
            .unwrap();
        assert_eq!(
            read_current_theme_source(&dir.theme())
                .unwrap()
                .unwrap()
                .id(),
            "keytao.peach"
        );
        assert!(!source_path(&dir.theme(), "my.peach-2").exists());
        assert_eq!(
            get_theme_adjustments(&dir.theme()).unwrap().accent_color.as_deref(),
            Some("#123456")
        );
        for id in ["../escape", "con.theme", "my.nul"] {
            fs::write(
                dir.theme(),
                value_yaml(&json!({"version":2,"themeId":id})).unwrap(),
            )
            .unwrap();
            assert!(current_theme_source_path(&dir.theme()).is_err());
        }
    }

    #[test]
    fn built_in_editor_forks_with_incrementing_numbered_names_and_activates_copy() {
        let dir = TempDir::new();
        let platform = crate::editor::EditorPlatform::Macos;
        apply_theme(&dir.theme(), "keytao.liquid-glass").unwrap();

        let first: Value = serde_json::from_str(
            &update_theme_editor(
                &dir.theme(),
                platform,
                "light",
                "pc.candidate.paddingY",
                Some(json!(9)),
            )
            .unwrap(),
        )
        .unwrap();
        let first_id = first["source"]["meta"]["id"].as_str().unwrap().to_owned();
        assert!(first_id.starts_with("my.liquid-glass-"), "unexpected id: {first_id}");
        crate::source::validate_theme_id(&first_id).unwrap();
        assert_eq!(first["source"]["meta"]["name"], "液态玻璃 2");
        let base = read_base(&dir.theme()).unwrap();
        assert_eq!(base["themeId"], first_id);
        assert_eq!(base["candidate"]["paddingY"], 9.0);

        // Editing the built-in theme again allocates the next unused number and a distinct unique id.
        apply_theme(&dir.theme(), "keytao.liquid-glass").unwrap();
        let second: Value = serde_json::from_str(
            &update_theme_editor(
                &dir.theme(),
                platform,
                "light",
                "pc.candidate.paddingY",
                Some(json!(11)),
            )
            .unwrap(),
        )
        .unwrap();
        let second_id = second["source"]["meta"]["id"].as_str().unwrap().to_owned();
        assert!(second_id.starts_with("my.liquid-glass-"), "unexpected id: {second_id}");
        assert_ne!(second_id, first_id);
        assert_eq!(second["source"]["meta"]["name"], "液态玻璃 3");
        let base = read_base(&dir.theme()).unwrap();
        assert_eq!(base["themeId"], second_id);
        assert_eq!(base["candidate"]["paddingY"], 11.0);
    }

    fn import_source(id: &str, extra: Value) -> String {
        let mut source = json!({"version":3,"meta":{"id":id,"name":"薄荷"}});
        merge(&mut source, &extra);
        source.to_string()
    }

    #[test]
    fn library_roundtrip_keeps_source_partial_and_local_ui() {
        let dir = TempDir::new();
        fs::write(dir.theme(), "ui: {colorScheme: dark, embeddedComposition: true, hideCandidatePanel: true, showTrayModeIndicator: false}\n").unwrap();
        let result = import_theme(
            &dir.theme(),
            &import_source(
                "rea.mint",
                json!({
                    "common":{"accentColor":"#2bb38a"},
                    "ui":{"colorScheme":"light"},"themeId":"local","keyboard":{"rows":[]},
                    "mobile":{"keyboard":{"height":900,"key":{"foreground":"#123"}}}
                }),
            ),
            false,
        )
        .unwrap();
        assert_eq!(result.disposition, "installed");
        apply_theme(&dir.theme(), &result.id).unwrap();
        let exported = export_theme(&dir.theme(), &result.id).unwrap();
        assert_eq!(exported.file_name, "rea.mint.keytao-theme.json");
        assert!(!exported.use_file);
        let value: Value = serde_json::from_str(&exported.json).unwrap();
        assert!(value.get("ui").is_none());
        assert!(value.get("themeId").is_none());
        assert!(value.get("keyboard").is_none());
        assert!(value["mobile"]["keyboard"].get("height").is_none());
        assert_eq!(value["common"]["accentColor"], "#2BB38AFF");
        assert!(value.get("pc").is_none());
        let other = TempDir::new();
        let imported = import_theme(&other.theme(), &exported.share_string, false).unwrap();
        assert_eq!(
            export_theme(&other.theme(), &imported.id).unwrap().json,
            exported.json
        );
        let current = list_themes(&dir.theme()).unwrap();
        assert_eq!(current.iter().filter(|theme| theme.current).count(), 1);
        let selected = current.iter().find(|theme| theme.id == result.id).unwrap();
        assert!(!selected.built_in);
        assert_eq!(selected.light.accent, "#2BB38AFF");
        for colors in [&selected.light, &selected.dark] {
            assert_eq!(colors.background.len(), 9);
            assert_eq!(colors.foreground.len(), 9);
        }
        let ui = &read_base(&dir.theme()).unwrap()["ui"];
        assert_eq!(ui["colorScheme"], "dark");
        assert_eq!(ui["embeddedComposition"], true);
        assert_eq!(ui["hideCandidatePanel"], true);
        assert_eq!(ui["showTrayModeIndicator"], false);
    }

    #[test]
    fn library_conflicts_preserve_reports_and_recompile_current_overwrites() {
        let dir = TempDir::new();
        let original = import_source("my.mint", json!({"common":{"accentColor":"#123"}}));
        assert!(
            !preview_theme_import(&dir.theme(), &original)
                .unwrap()
                .conflict
        );
        import_theme(&dir.theme(), &original, false).unwrap();
        let path = source_path(&dir.theme(), "my.mint");
        let original_yaml = fs::read_to_string(&path).unwrap();
        let duplicate = import_theme(&dir.theme(), &original, true).unwrap();
        assert_eq!(duplicate.disposition, "alreadyInstalled");
        assert_eq!(fs::read_to_string(&path).unwrap(), original_yaml);
        let changed = import_source(
            "my.mint",
            json!({
                "common":{"accentColor":"#abc","cornerRadius":100},
                "pc":{"candidate":{"foreground":"bad","labelColor":"#456"}},
                "future":{"keep":true}
            }),
        );
        let preview = preview_theme_import(&dir.theme(), &changed).unwrap();
        assert!(preview.conflict && preview.can_overwrite);
        let copy = import_theme(&dir.theme(), &changed, false).unwrap();
        assert!(copy.id.starts_with("my.mint-"), "unexpected copy id: {}", copy.id);
        assert_ne!(copy.id, "my.mint");
        assert_eq!(copy.name, "薄荷（副本）");
        assert_eq!(copy.renamed_from.as_deref(), Some("my.mint"));
        assert!(copy
            .dropped
            .iter()
            .any(|field| field.contains("foreground")));
        assert!(copy
            .clamped
            .iter()
            .any(|field| field.contains("cornerRadius")));
        assert!(copy.unknown.iter().any(|field| field.contains("future")));
        assert_eq!(
            read_source(&dir.theme(), &copy.id).unwrap().value["pc"]["candidate"]["labelColor"],
            "#445566FF"
        );
        apply_theme(&dir.theme(), "my.mint").unwrap();
        crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Dark, None).unwrap();
        let overwritten = import_theme(&dir.theme(), &changed, true).unwrap();
        assert_eq!(overwritten.disposition, "overwritten");
        assert_eq!(read_base(&dir.theme()).unwrap()["themeId"], "my.mint");
        assert_eq!(
            read_base(&dir.theme()).unwrap()["ui"]["colorScheme"],
            "dark"
        );
        let compiled = crate::resolve_compiled_theme_yaml(
            &fs::read_to_string(dir.theme()).unwrap(),
            EffectiveColorScheme::Light,
        );
        assert_eq!(compiled.ui.accent_color, crate::parse_color("#AABBCC"));
    }

    #[test]
    fn library_rename_validates_and_persists_without_changing_theme_identity() {
        let dir = TempDir::new();
        import_theme(
            &dir.theme(),
            &import_source(
                "my.mint",
                json!({"common":{"accentColor":"#123"},"future":{"keep":true}}),
            ),
            false,
        )
        .unwrap();
        apply_theme(&dir.theme(), "my.mint").unwrap();
        let path = source_path(&dir.theme(), "my.mint");
        let original_source = fs::read_to_string(&path).unwrap();
        let original_compiled = fs::read_to_string(dir.theme()).unwrap();
        for name in ["".into(), "   ".into(), "x".repeat(65), "a\nb".into()] {
            assert!(rename_theme(&dir.theme(), "my.mint", &name).is_err());
            assert_eq!(fs::read_to_string(&path).unwrap(), original_source);
            assert_eq!(fs::read_to_string(dir.theme()).unwrap(), original_compiled);
        }
        assert!(rename_theme(&dir.theme(), DEFAULT_THEME_ID, "Renamed").is_err());
        assert!(!source_path(&dir.theme(), DEFAULT_THEME_ID).exists());
        rename_theme(&dir.theme(), "my.mint", "  新主题  ").unwrap();
        let mut expected = parse_theme_source_yaml(&original_source).unwrap().value;
        expected["meta"]["name"] = json!("新主题");
        let persisted = read_source(&dir.theme(), "my.mint").unwrap();
        assert_eq!(persisted.value, expected);
        assert_eq!(persisted.name(), "新主题");
        assert_eq!(fs::read_to_string(dir.theme()).unwrap(), original_compiled);
        let library = list_themes(&dir.theme()).unwrap();
        let renamed = library.iter().find(|theme| theme.id == "my.mint").unwrap();
        assert_eq!(renamed.name, "新主题");
        assert!(renamed.current && !renamed.built_in);

        for manual_edit in [false, true] {
            let dir = TempDir::new();
            import_theme(&dir.theme(), &original_source, false).unwrap();
            apply_theme(&dir.theme(), "my.mint").unwrap();
            let mut legacy = read_base(&dir.theme()).unwrap();
            legacy.as_object_mut().unwrap().remove("compiledHash");
            if manual_edit {
                legacy["panel"]["paddingX"] = json!(99);
            }
            let legacy_yaml = value_yaml(&legacy).unwrap();
            fs::write(dir.theme(), &legacy_yaml).unwrap();
            assert_eq!(
                compiled_theme_has_manual_edits(
                    &read_source(&dir.theme(), "my.mint").unwrap(),
                    &legacy_yaml,
                )
                .unwrap(),
                manual_edit,
            );
            assert!(rename_theme(&dir.theme(), "my.mint", " ").is_err());
            assert_eq!(fs::read_to_string(dir.theme()).unwrap(), legacy_yaml);
            rename_theme(&dir.theme(), "my.mint", "新主题").unwrap();
            if manual_edit {
                assert_eq!(fs::read_to_string(dir.theme()).unwrap(), legacy_yaml);
                assert!(compiled_theme_has_manual_edits(
                    &read_source(&dir.theme(), "my.mint").unwrap(),
                    &legacy_yaml,
                )
                .unwrap());
            } else {
                let mut upgraded = read_base(&dir.theme()).unwrap();
                assert!(upgraded
                    .as_object_mut()
                    .unwrap()
                    .remove("compiledHash")
                    .is_some());
                assert_eq!(upgraded, legacy);
                assert!(!compiled_theme_has_manual_edits(
                    &read_source(&dir.theme(), "my.mint").unwrap(),
                    &fs::read_to_string(dir.theme()).unwrap(),
                )
                .unwrap());
                let snapshot = update_theme_editor(
                    &dir.theme(),
                    crate::editor::EditorPlatform::Macos,
                    "light",
                    "common.accentColor",
                    Some(json!("#ABCDEF")),
                )
                .unwrap();
                let snapshot: Value = serde_json::from_str(&snapshot).unwrap();
                assert_eq!(snapshot["source"]["meta"]["id"], "my.mint");
                assert!(fs::read_dir(&dir.0).unwrap().all(|entry| !entry
                    .unwrap()
                    .file_name()
                    .to_string_lossy()
                    .starts_with("theme.yaml.manual-")));
            }
        }
    }

    fn drawn(theme: &Path) -> crate::ResolvedImeTheme {
        crate::resolve_theme_from_paths_with_system_scheme(None, Some(theme), EffectiveColorScheme::Light)
    }

    fn drawn_as(theme: &Path, id: &str) -> bool {
        let source = read_source(theme, id).unwrap();
        let expected = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let theme = drawn(theme);
        resolved_to_flat(&theme) == resolved_to_flat(&expected) && theme.mobile == expected.mobile
    }

    /// What the first start of an earlier version left behind.
    fn migrated_by_earlier_version(dir: &TempDir, yaml: &str) {
        fs::write(dir.theme(), yaml).unwrap();
        let source = migrate_v2_theme(yaml, CURRENT_THEME_ID, MIGRATED_THEME_NAME).unwrap();
        save_source_and_compile(&dir.theme(), &source, &yaml_object(yaml).unwrap()).unwrap();
        assert_eq!(read_base(&dir.theme()).unwrap()["themeId"], CURRENT_THEME_ID);
    }

    #[test]
    fn nobody_who_never_chose_a_theme_keeps_the_old_default() {
        let flags = "version: 2\nui: {colorScheme: dark, hideCandidatePanel: true}\n";
        for (migrated, yaml) in [(false, ""), (false, flags), (true, ""), (true, flags)] {
            let dir = TempDir::new();
            let theme = dir.theme();
            if migrated {
                migrated_by_earlier_version(&dir, yaml);
            } else if !yaml.is_empty() {
                fs::write(&theme, yaml).unwrap();
            }
            let expected_default = default_theme_id(Some(&theme));
            // Drawn before anything is written, and the library and the editor agree.
            if yaml.is_empty() {
                assert!(drawn_as(&theme, expected_default), "{migrated}");
            }
            let current = |theme: &Path| {
                list_themes(theme).unwrap().into_iter().find(|entry| entry.current).unwrap().id
            };
            assert_eq!(current(&theme), expected_default);
            let platform = crate::editor::EditorPlatform::Macos;
            let editor: Value = serde_json::from_str(&get_theme_editor(&theme, platform).unwrap()).unwrap();
            assert_eq!(editor["source"]["meta"]["id"], expected_default);
            let before = crate::resolved_theme_json(&drawn(&theme)).unwrap();
            assert!(refresh_current_theme(&theme).unwrap());
            assert!(!refresh_current_theme(&theme).unwrap());
            assert!(is_theme_unchosen(&theme).unwrap());
            assert!(read_base(&theme).unwrap().get("themeId").is_none());
            assert_eq!(crate::resolved_theme_json(&drawn(&theme)).unwrap(), before);
            assert_eq!(current(&theme), expected_default);
            if !yaml.is_empty() {
                assert_eq!(drawn(&theme).ui.color_scheme, UiColorScheme::Dark);
                assert!(drawn(&theme).ui.hide_candidate_panel);
            }
        }
    }

    #[test]
    fn every_choice_of_an_earlier_version_keeps_its_look() {
        for own in [
            "ui: {accentColor: '#D87A32'}\n",
            "ui: {cornerRadius: 4}\n",
            "ui: {backgroundColor: '#1B2A22'}\n",
            "font: {size: 20}\n",
            "font: {family: 'Songti SC'}\n",
            "panel: {orientation: vertical}\n",
        ] {
            for migrated in [false, true] {
                let dir = TempDir::new();
                let theme = dir.theme();
                if migrated {
                    migrated_by_earlier_version(&dir, own);
                } else {
                    fs::write(&theme, own).unwrap();
                }
                let old = crate::resolve_compiled_theme_yaml(
                    &fs::read_to_string(&theme).unwrap(),
                    EffectiveColorScheme::Light,
                );
                let old = crate::resolved_theme_json(&old).unwrap();
                assert_eq!(crate::resolved_theme_json(&drawn(&theme)).unwrap(), old, "{own}");
                refresh_current_theme(&theme).unwrap();
                assert_eq!(read_base(&theme).unwrap()["themeId"], CURRENT_THEME_ID, "{own}");
                assert_eq!(resolved_to_flat(&drawn(&theme))["candidate"]["labelSuffix"], ".", "{own}");
            }
        }
        // A hand edit of the file that the first start wrote is a choice too.
        let dir = TempDir::new();
        migrated_by_earlier_version(&dir, "");
        let mut edited = read_base(&dir.theme()).unwrap();
        edited["panel"]["gap"] = json!(9);
        fs::write(dir.theme(), value_yaml(&edited).unwrap()).unwrap();
        assert_eq!(drawn(&dir.theme()).panel.gap, 9.0);
        assert_eq!(drawn(&dir.theme()).candidate.label_suffix, ".");
    }

    #[test]
    fn an_accent_on_a_fresh_install_recolors_the_new_default() {
        let dir = TempDir::new();
        let theme = dir.theme();
        apply_theme(&theme, BLANK_THEME_ID).unwrap();
        crate::write_theme_ui_to_path(&theme, UiColorScheme::Auto, Some("#0F9F8F".into())).unwrap();
        assert_eq!(read_base(&theme).unwrap()["themeId"], BLANK_THEME_ID);
        assert!(!source_path(&theme, "my.blank-2").exists());
        let own = drawn(&theme);
        let picked = crate::parse_color("#0F9F8F").unwrap();
        assert_eq!(own.candidate.selected_indicator_color, Some(picked));
        assert_eq!(rgba(&own.mobile["keyboard"]["keyTypes"]["enter"]["background"]), picked);
        assert_eq!(rgba(&own.mobile["candidateBar"]["selectedIndicatorColor"]), picked);
        assert_eq!(own.candidate.label_suffix, "");
        assert_eq!(own.panel.shadow_layers.len(), 2);

        // Fresh install on the current platform stays unchosen and recolors via the default record.
        let fresh = TempDir::new();
        let fresh_theme = fresh.theme();
        crate::write_theme_ui_to_path(&fresh_theme, UiColorScheme::Auto, Some("#0F9F8F".into()))
            .unwrap();
        assert!(is_theme_unchosen(&fresh_theme).unwrap());
        assert!(read_base(&fresh_theme).unwrap().get("themeId").is_none());
        assert_eq!(drawn(&fresh_theme).ui.accent_color, Some(picked));
    }

    #[test]
    fn embedded_presets_apply_and_keep_their_ids_on_restart() {
        let dir = TempDir::new();
        write_system_palette_fixture(&dir);
        for &(id, yaml) in BUILT_IN_THEMES {
            let preset = if id == SYSTEM_THEME_ID {
                system_source(&dir.theme()).unwrap()
            } else {
                parse_built_in_theme(id, yaml)
            };
            assert!(preset.report.dropped.is_empty(), "{id}: {:?}", preset.report.dropped);
            assert!(preset.report.clamped.is_empty(), "{id}: {:?}", preset.report.clamped);
            assert!(preset.report.unknown.is_empty(), "{id}: {:?}", preset.report.unknown);
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let theme = resolve_theme_source(&preset, scheme);
                let backdrop = if scheme == EffectiveColorScheme::Dark {
                    crate::rgba(20, 22, 26, 255)
                } else {
                    crate::rgba(255, 255, 255, 255)
                };
                let panel_bg = over(theme.panel.background, backdrop);
                let sel_bg = over(theme.candidate.selected_background, panel_bg);
                for (name, background, foreground) in [
                    ("candidate.fg", panel_bg, theme.candidate.foreground),
                    ("candidate.comment", panel_bg, theme.candidate.comment_color),
                    ("candidate.sel_fg", sel_bg, theme.candidate.selected_foreground),
                    ("candidate.sel_comment", sel_bg, theme.candidate.selected_comment_color),
                ] {
                    let ratio = crate::contrast_ratio(background, over(foreground, background));
                    assert!(ratio >= 4.5, "{id} {scheme:?} {name}: {ratio:.2}");
                }
            }
            apply_theme(&dir.theme(), id).unwrap();
            assert!(!migrate_current_theme_once(&dir.theme()).unwrap());
            assert_eq!(read_current_theme_source(&dir.theme()).unwrap().unwrap().id(), id);
            assert!(!source_path(&dir.theme(), id).exists());
            assert!(list_themes(&dir.theme()).unwrap().iter().any(|preset| {
                preset.id == id && preset.built_in && preset.current
            }));
        }
    }

    pub(crate) fn assert_custom_theme(source: &ThemeSource) {
        assert_eq!(theme_category(source.id()), "custom");
    }

    fn rgba(value: &Value) -> crate::RgbaColor {
        rgba_value(value).unwrap()
    }

    fn over(fg: crate::RgbaColor, bg: crate::RgbaColor) -> crate::RgbaColor {
        let a = fg.alpha as f32 / 255.0;
        let inv = 1.0 - a;
        crate::RgbaColor {
            red: (fg.red as f32 * a + bg.red as f32 * inv).round().clamp(0.0, 255.0) as u8,
            green: (fg.green as f32 * a + bg.green as f32 * inv).round().clamp(0.0, 255.0) as u8,
            blue: (fg.blue as f32 * a + bg.blue as f32 * inv).round().clamp(0.0, 255.0) as u8,
            alpha: 255,
        }
    }

    fn mobile_key_colors(
        mobile: &Value,
        keyboard_bg: crate::RgbaColor,
        spec: Value,
    ) -> (crate::RgbaColor, crate::RgbaColor) {
        mobile_key_fills(mobile, keyboard_bg, spec, None)[0]
    }

    /// (bg, fg) for the solid fill, then one per gradient stop (D6).
    fn mobile_key_fills(
        mobile: &Value,
        keyboard_bg: crate::RgbaColor,
        spec: Value,
        row: Option<usize>,
    ) -> Vec<(crate::RgbaColor, crate::RgbaColor)> {
        let key: crate::mobile_layout::MobileKey = serde_json::from_value(spec).unwrap();
        let style = crate::mobile_theme::resolve_mobile_key_style_at(
            mobile, &key, row, false, false, false,
        );
        let stops = style["backgroundGradient"].as_array().into_iter().flatten();
        std::iter::once(&style["background"])
            .chain(stops)
            .map(|fill| {
                let bg = over(rgba(fill), keyboard_bg);
                (bg, over(rgba(&style["foreground"]), bg))
            })
            .collect()
    }

    pub(crate) fn assert_mobile_contrast(
        id: &str,
        scheme: EffectiveColorScheme,
        mobile: &Value,
    ) -> (String, f64) {
        let base = if scheme == EffectiveColorScheme::Dark {
            crate::RgbaColor { red: 17, green: 18, blue: 20, alpha: 255 }
        } else {
            crate::RgbaColor { red: 255, green: 255, blue: 255, alpha: 255 }
        };
        let kb = &mobile["keyboard"];
        let tb = &kb["toolbar"];
        let cb = &mobile["candidateBar"];
        let kb_bg = over(rgba(&kb["background"]), base);
        let tb_bg = over(rgba(&tb["background"]), kb_bg);
        let tb_btn = over(rgba(&tb["buttonBackground"]), tb_bg);
        let tb_act = over(rgba(&tb["activeBackground"]), tb_bg);
        let tb_sel = over(rgba(&tb["selectedBackground"]), tb_bg);
        let tb_prs = over(rgba(&tb["pressedBackground"]), tb_bg);
        let tb_fg = over(rgba(&tb["foreground"]), tb_btn);
        let tb_sfg = over(rgba(&tb["selectedForeground"]), tb_sel);
        let tb_fg_prs = over(rgba(&tb["foreground"]), tb_prs);
        let cb_bg = over(rgba(&cb["background"]), kb_bg);
        let cb_item = over(rgba(&cb["itemBackground"]), cb_bg);
        let cb_sel = over(rgba(&cb["selectedBackground"]), cb_bg);
        let cb_exp = over(rgba(&cb["expandedBackground"]), base);
        let cb_fg = over(rgba(&cb["foreground"]), cb_item);
        let cb_sfg = over(rgba(&cb["selectedForeground"]), cb_sel);

        let key_colors = |spec| mobile_key_fills(mobile, kb_bg, spec, None);
        let rows: Vec<_> = kb["keyRows"]
            .as_object()
            .into_iter()
            .flat_map(Map::keys)
            .filter_map(|row| row.parse::<usize>().ok())
            .map(|row| {
                let fills = mobile_key_fills(mobile, kb_bg, json!({"label": "a"}), Some(row));
                (format!("keyRows.{row}"), fills)
            })
            .collect();
        let pairs = [
            ("key.fg/bg", key_colors(json!({"label": "a"}))),
            (
                "accent.fg/bg",
                key_colors(json!({"label": "a", "style": "accent"})),
            ),
            ("toolbar.fg/btn", vec![(tb_btn, tb_fg)]),
            ("toolbar.fg/act", vec![(tb_act, tb_fg)]),
            ("toolbar.sfg/sel", vec![(tb_sel, tb_sfg)]),
            (
                "toolbar.prs",
                vec![(
                    tb_prs,
                    if tb["pressedBackground"] == tb["selectedBackground"] {
                        tb_sfg
                    } else {
                        tb_fg_prs
                    },
                )],
            ),
            ("candidate.fg/item", vec![(cb_item, cb_fg)]),
            ("candidate.sfg/sel", vec![(cb_sel, cb_sfg)]),
            ("candidate.fg/exp", vec![(cb_exp, cb_fg)]),
            (
                "keyTypes.function",
                key_colors(json!({"label": "mode", "action": {"type": "mode"}})),
            ),
            (
                "keyTypes.enter",
                key_colors(json!({"label": "enter", "action": {"type": "enter"}})),
            ),
            (
                "keyTypes.space",
                key_colors(json!({"label": "space", "action": {"type": "space"}})),
            ),
            (
                "keyTypes.backspace",
                key_colors(json!({"label": "backspace", "action": {"type": "backspace"}})),
            ),
            (
                "keyTypes.shift",
                key_colors(json!({"label": "shift", "action": {"type": "shift"}})),
            ),
        ];
        let mut lowest = (String::new(), f64::INFINITY);
        let named = pairs
            .into_iter()
            .map(|(name, fills)| (name.to_owned(), fills));
        for (name, fills) in named.chain(rows) {
            for (stop, (bg, fg)) in fills.into_iter().enumerate() {
                let name = match stop {
                    0 => name.clone(),
                    stop => format!("{name} stop {}", stop - 1),
                };
                let ratio = crate::contrast_ratio(bg, fg);
                assert!(
                    ratio >= 4.5,
                    "{id} {scheme:?} {name} contrast {ratio:.2} < 4.5 (bg={bg:?}, fg={fg:?})"
                );
                if ratio < lowest.1 {
                    lowest = (name, ratio);
                }
            }
        }
        lowest
    }

    #[test]
    #[should_panic(expected = "keyTypes.space contrast 1.00 < 4.5")]
    fn mobile_contrast_rejects_white_space_with_inherited_function_foreground() {
        let yaml = built_in_yaml("keytao.peach").unwrap();
        let mut source = parse_built_in_theme("keytao.peach", yaml).value;
        let id = "test.inherited-space";
        source["meta"]["id"] = json!(id);
        let key_types = &mut source["light"]["mobile"]["keyboard"]["keyTypes"];
        key_types["function"] = json!({"background": "#1F4E9C", "foreground": "#FFFFFF"});
        key_types["space"] = json!({"background": "#FFFFFF"});
        let scheme = EffectiveColorScheme::Light;
        let theme = resolve_theme_source(&parse_source_value(source).unwrap(), scheme);

        assert_mobile_contrast(id, scheme, &theme.mobile);
    }

    // D6: the explicit background passes, so only a per-stop check catches this.
    #[test]
    #[should_panic(expected = "key.fg/bg stop 1 contrast 1.00 < 4.5")]
    fn mobile_contrast_checks_every_key_gradient_stop() {
        let yaml = built_in_yaml("keytao.peach").unwrap();
        let mut source = parse_built_in_theme("keytao.peach", yaml).value;
        let id = "test.low-contrast-stop";
        source["meta"]["id"] = json!(id);
        source["light"]["mobile"]["keyboard"]["key"]["backgroundGradient"] =
            json!(["#FFFFFF", "#163A7A"]);
        source["light"]["mobile"]["keyboard"]["key"]["foreground"] = json!("#163A7A");
        let scheme = EffectiveColorScheme::Light;
        let theme = resolve_theme_source(&parse_source_value(source).unwrap(), scheme);

        assert_mobile_contrast(id, scheme, &theme.mobile);
    }

    #[test]
    fn library_categories_and_mobile_contrast_cover_all_built_in_themes() {
        let dir = TempDir::new();
        write_system_palette_fixture(&dir);
        let copy_id = duplicate_theme(&dir.theme(), "keytao.ridge").unwrap();
        let listed = list_themes_for(&dir.theme(), "android").unwrap();
        let expected_order = [
            ("keytao.blank", "留白", "solid"),
            ("keytao.peach", "蜜桃", "solid"),
            ("keytao.phosphor", "荧屏", "solid"),
            ("keytao.material-you", "Material You", "custom"),
            ("keytao.flow", "流光", "custom"),
            ("keytao.keycap", "键帽", "custom"),
            ("keytao.ridge", "远山", "custom"),
            ("keytao.sky", "晴空", "custom"),
            ("keytao.leaves", "叶影", "custom"),
            ("keytao.liquid-glass", "液态玻璃", "custom"),
        ];
        assert_eq!(listed.len(), expected_order.len() + 1);
        for (index, (id, name, category)) in expected_order.into_iter().enumerate() {
            assert_eq!(
                (listed[index].id.as_str(), listed[index].name.as_str(), listed[index].category.as_str()),
                (id, name, category),
                "index {index}"
            );
            assert!(listed[index].built_in, "{id}");
        }
        assert_eq!(listed.last().unwrap().id, copy_id);
        assert!(!listed.last().unwrap().built_in);
        assert_eq!(listed.last().unwrap().category, "custom");

        assert_eq!(BUILT_IN_THEMES.len(), 13);
        for &(id, yaml) in BUILT_IN_THEMES {
            let source = if id == SYSTEM_THEME_ID {
                system_source(&dir.theme()).unwrap()
            } else {
                parse_built_in_theme(id, yaml)
            };
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let theme = resolve_theme_source(&source, scheme);
                assert_mobile_contrast(id, scheme, &theme.mobile);
            }
        }

        for (scheme, source_overrides) in [
            (
                EffectiveColorScheme::Light,
                json!({
                    "meta": {"appearance": "light"},
                    "mobile": {"keyboard": {"background": "#202020"}}
                }),
            ),
            (
                EffectiveColorScheme::Dark,
                json!({
                    "meta": {"appearance": "dark"},
                    "mobile": {"keyboard": {"background": "#F0F0F0"}}
                }),
            ),
            (
                EffectiveColorScheme::Light,
                json!({
                    "light": {"mobile": {"keyboard": {"background": "#1A1A1ACC"}}}
                }),
            ),
        ] {
            let mut source = json!({
                "version": 3,
                "meta": {"id": "my.flip", "name": "Flipped keyboard"},
                "common": {"accentColor": "#3264D0"},
            });
            merge(&mut source, &source_overrides);
            let theme = resolve_theme_source(&parse_source_value(source).unwrap(), scheme);
            let kb = &theme.mobile["keyboard"];
            let base = crate::parse_color(if scheme == EffectiveColorScheme::Dark {
                "#111214"
            } else {
                "#FFFFFF"
            })
            .unwrap();
            let kb_bg = over(rgba(&kb["background"]), base);
            for (name, key, spec) in [(
                "function",
                &kb["keyTypes"]["function"],
                json!({"label": "mode", "action": {"type": "mode"}}),
            )] {
                assert!(key.get("foreground").is_none(), "{name} must inherit foreground");
                let (bg, fg) = mobile_key_colors(&theme.mobile, kb_bg, spec);
                let ratio = crate::contrast_ratio(bg, fg);
                assert!(
                    ratio >= 4.5,
                    "{source_overrides} {name} contrast {ratio:.2} < 4.5"
                );
            }
        }
    }

    /// Android unchosen default follows system palette arrival, wallpaper changes, and fallback.
    #[test]
    fn android_unchosen_follows_palette_and_keeps_explicit_choice() {
        let dir = TempDir::new();
        let theme = dir.theme();
        fs::write(&theme, "ui:\n  colorScheme: auto\n").unwrap();

        // 1. Fresh Android install without palette -> 流光, unchosen.
        assert!(refresh_current_theme_unlocked_for(&theme, "android").unwrap());
        assert!(!refresh_current_theme_unlocked_for(&theme, "android").unwrap());
        assert!(is_theme_unchosen(&theme).unwrap());
        assert!(read_base(&theme).unwrap().get("themeId").is_none());
        let flow_light = resolve_theme_source(
            &parse_built_in_theme(FLOW_THEME_ID, built_in_yaml(FLOW_THEME_ID).unwrap()),
            EffectiveColorScheme::Light,
        );
        let blank_light = resolve_theme_source(
            &parse_built_in_theme(BLANK_THEME_ID, built_in_yaml(BLANK_THEME_ID).unwrap()),
            EffectiveColorScheme::Light,
        );
        assert_eq!(
            crate::resolve_compiled_theme_yaml(
                &fs::read_to_string(&theme).unwrap(),
                EffectiveColorScheme::Light
            )
            .mobile["keyboard"]["background"],
            flow_light.mobile["keyboard"]["background"]
        );

        // 2. System palette arrives -> moves to Material You while staying unchosen.
        assert!(set_system_palette_for(&theme, Some(SDK_PALETTE), "android").unwrap());
        assert!(is_theme_unchosen(&theme).unwrap());
        assert!(read_base(&theme).unwrap().get("themeId").is_none());
        let mat_accent = crate::resolve_compiled_theme_yaml(
            &fs::read_to_string(&theme).unwrap(),
            EffectiveColorScheme::Light,
        )
        .ui
        .accent_color;
        assert_eq!(mat_accent, crate::parse_color("#475D92"));
        assert!(!refresh_current_theme_unlocked_for(&theme, "android").unwrap());

        // 3. Wallpaper changes -> follows the new palette.
        let updated_palette = SDK_PALETTE.replace("#475D92", "#A40065");
        assert!(set_system_palette_for(&theme, Some(&updated_palette), "android").unwrap());
        assert!(is_theme_unchosen(&theme).unwrap());
        assert_eq!(
            crate::resolve_compiled_theme_yaml(
                &fs::read_to_string(&theme).unwrap(),
                EffectiveColorScheme::Light
            )
            .ui
            .accent_color,
            crate::parse_color("#A40065")
        );

        // 4. Palette removed or broken -> falls back to 流光 without a reset loop.
        fs::write(system_palette_path(&theme), "{broken").unwrap();
        assert!(refresh_current_theme_unlocked_for(&theme, "android").unwrap());
        assert!(!refresh_current_theme_unlocked_for(&theme, "android").unwrap());
        assert!(is_theme_unchosen(&theme).unwrap());
        assert_eq!(
            crate::resolve_compiled_theme_yaml(
                &fs::read_to_string(&theme).unwrap(),
                EffectiveColorScheme::Light
            )
            .mobile["keyboard"]["background"],
            flow_light.mobile["keyboard"]["background"]
        );

        // 5. Explicitly choosing 留白 on Android keeps 留白 even when a palette arrives.
        apply_theme(&theme, BLANK_THEME_ID).unwrap();
        assert!(!is_theme_unchosen(&theme).unwrap());
        assert_eq!(read_base(&theme).unwrap()["themeId"], BLANK_THEME_ID);
        assert!(set_system_palette_for(&theme, Some(SDK_PALETTE), "android").unwrap());
        assert_eq!(read_base(&theme).unwrap()["themeId"], BLANK_THEME_ID);
        assert_eq!(
            crate::resolve_compiled_theme_yaml(
                &fs::read_to_string(&theme).unwrap(),
                EffectiveColorScheme::Light
            )
            .mobile["keyboard"]["background"],
            blank_light.mobile["keyboard"]["background"]
        );
    }

    #[test]
    fn migration_selects_platform_default_for_android_ios_and_desktop() {
        let legacy_standard = compile_theme(&crate::default_look::source(), "ui:\n  colorScheme: dark\n").unwrap();
        for (os, with_palette, expected_id) in [
            ("android", true, SYSTEM_THEME_ID),
            ("android", false, FLOW_THEME_ID),
            ("ios", false, LIQUID_GLASS_THEME_ID),
            ("macos", false, MACOS_THEME_ID),
            ("windows", false, WINDOWS_THEME_ID),
            ("linux", false, GNOME_THEME_ID),
        ] {
            for seed in [
                legacy_standard.clone(),
                "version: 2\nthemeId: keytao.system\nui:\n  colorScheme: dark\n".to_owned(),
                "version: 2\nthemeId: keytao.never-existed\nui:\n  colorScheme: dark\n".to_owned(),
                "version: 2\nui:\n  colorScheme: dark\n".to_owned(),
            ] {
                let dir = TempDir::new();
                let theme = dir.theme();
                if with_palette {
                    write_system_palette_fixture(&dir);
                }
                fs::write(&theme, &seed).unwrap();
                assert!(migrate_current_theme_once_for(&theme, os).unwrap(), "{os} {with_palette}");
                assert!(!migrate_current_theme_once_for(&theme, os).unwrap(), "{os} {with_palette}");
                assert!(is_theme_unchosen(&theme).unwrap(), "{os} {with_palette}");
                assert!(read_base(&theme).unwrap().get("themeId").is_none());
                let expected = if expected_id == SYSTEM_THEME_ID {
                    system_source(&theme).unwrap()
                } else {
                    parse_built_in_theme(expected_id, built_in_yaml(expected_id).unwrap())
                };
                let resolved = crate::resolve_compiled_theme_yaml(
                    &fs::read_to_string(&theme).unwrap(),
                    EffectiveColorScheme::Dark,
                );
                let target = resolve_theme_source(&expected, EffectiveColorScheme::Dark);
                assert_eq!(resolved.mobile["keyboard"]["background"], target.mobile["keyboard"]["background"], "{os} {expected_id}");
                assert_eq!(resolved.ui.color_scheme, UiColorScheme::Dark);
            }
        }
        // Also prove `keytao.system` migration on all three PC OSes matches `main` bit-for-bit
        // in both Light and Dark appearances (not just keyboard background).
        for (os, expected_id) in [
            ("macos", MACOS_THEME_ID),
            ("windows", WINDOWS_THEME_ID),
            ("linux", GNOME_THEME_ID),
        ] {
            let dir = TempDir::new();
            let theme = dir.theme();
            fs::write(&theme, "version: 2\nthemeId: keytao.system\nui:\n  colorScheme: auto\n")
                .unwrap();
            assert!(migrate_current_theme_once_for(&theme, os).unwrap());
            assert!(!migrate_current_theme_once_for(&theme, os).unwrap());
            let expected =
                parse_built_in_theme(expected_id, built_in_yaml(expected_id).unwrap());
            let yaml = fs::read_to_string(&theme).unwrap();
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let actual = crate::resolve_compiled_theme_yaml(&yaml, scheme);
                let target = resolve_theme_source(&expected, scheme);
                assert_eq!(
                    crate::resolved_theme_json(&actual).unwrap(),
                    crate::resolved_theme_json(&target).unwrap(),
                    "{os} keytao.system {scheme:?}"
                );
            }
        }
    }

    #[test]
    fn quick_controls_visibly_change_and_stay_readable_on_all_three_defaults() {
        let dir = TempDir::new();
        write_system_palette_fixture(&dir);
        let defaults = [
            parse_built_in_theme(BLANK_THEME_ID, built_in_yaml(BLANK_THEME_ID).unwrap()),
            parse_built_in_theme(FLOW_THEME_ID, built_in_yaml(FLOW_THEME_ID).unwrap()),
            parse_built_in_theme(LIQUID_GLASS_THEME_ID, built_in_yaml(LIQUID_GLASS_THEME_ID).unwrap()),
            parse_built_in_theme(MACOS_THEME_ID, built_in_yaml(MACOS_THEME_ID).unwrap()),
            parse_built_in_theme(WINDOWS_THEME_ID, built_in_yaml(WINDOWS_THEME_ID).unwrap()),
            parse_built_in_theme(GNOME_THEME_ID, built_in_yaml(GNOME_THEME_ID).unwrap()),
            system_source(&dir.theme()).unwrap(),
        ];
        for base_source in defaults {
            let id = base_source.id().to_owned();
            // 1. Accent visibly changes both PC and mobile and keeps text readable (>= 4.5).
            for accent in ["#16A34A", "#FFD400", "#101010", "#D87A32"] {
                let edited = adjusted(
                    &base_source,
                    &ThemeAdjustments {
                        accent_color: Some(accent.into()),
                        ..Default::default()
                    },
                )
                .unwrap();
                assert_ne!(look(&base_source), look(&edited), "{id} accent {accent}");
                for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                    let before = resolve_theme_source(&base_source, scheme);
                    let after = resolve_theme_source(&edited, scheme);
                    assert_ne!(
                        before.mobile, after.mobile,
                        "{id} {scheme:?} mobile did not change for accent {accent}"
                    );
                    let backdrop = if scheme == EffectiveColorScheme::Dark {
                        crate::rgba(20, 22, 26, 255)
                    } else {
                        crate::rgba(255, 255, 255, 255)
                    };
                    let kb_bg = over(rgba(&after.mobile["keyboard"]["background"]), backdrop);
                    let (enter_bg, enter_fg) = mobile_key_colors(
                        &after.mobile,
                        kb_bg,
                        json!({"label": "↵", "action": {"type": "enter"}}),
                    );
                    let ratio = crate::contrast_ratio(enter_bg, enter_fg);
                    assert!(ratio >= 4.5, "{id} {scheme:?} enter contrast {ratio:.2} for {accent}");
                }
            }
            // 2. Ground visibly changes both PC and mobile and keeps text readable (>= 4.5).
            for ground in ["#1C1D21", "#F2E9D8"] {
                let edited = adjusted(
                    &base_source,
                    &ThemeAdjustments {
                        background_color: Some(ground.into()),
                        ..Default::default()
                    },
                )
                .unwrap();
                for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                    let before = resolve_theme_source(&base_source, scheme);
                    let after = resolve_theme_source(&edited, scheme);
                    assert_ne!(before.panel.background, after.panel.background, "{id} {scheme:?}");
                    assert_ne!(
                        before.mobile["keyboard"]["background"],
                        after.mobile["keyboard"]["background"],
                        "{id} {scheme:?}"
                    );
                    let backdrop = if scheme == EffectiveColorScheme::Dark {
                        crate::rgba(20, 22, 26, 255)
                    } else {
                        crate::rgba(255, 255, 255, 255)
                    };
                    let panel_bg = over(after.panel.background, backdrop);
                    let ratio = crate::contrast_ratio(panel_bg, over(after.candidate.foreground, panel_bg));
                    assert!(ratio >= 4.5, "{id} {scheme:?} panel contrast {ratio:.2} on {ground}");
                    let kb_bg = over(rgba(&after.mobile["keyboard"]["background"]), backdrop);
                    let key_bg = over(rgba(&after.mobile["keyboard"]["key"]["background"]), kb_bg);
                    let key_fg = over(rgba(&after.mobile["keyboard"]["key"]["foreground"]), key_bg);
                    let kratio = crate::contrast_ratio(key_bg, key_fg);
                    assert!(kratio >= 4.5, "{id} {scheme:?} key contrast {kratio:.2} on {ground}");
                }
            }
            // 3. Corner radius visibly changes both PC panel and mobile keys across values.
            let small = adjusted(
                &base_source,
                &ThemeAdjustments {
                    corner_radius: Some(3.0),
                    ..Default::default()
                },
            )
            .unwrap();
            let large = adjusted(
                &base_source,
                &ThemeAdjustments {
                    corner_radius: Some(24.0),
                    ..Default::default()
                },
            )
            .unwrap();
            let after_small = resolve_theme_source(&small, EffectiveColorScheme::Light);
            let after_large = resolve_theme_source(&large, EffectiveColorScheme::Light);
            assert_eq!(after_small.panel.corner_radius, 3.0, "{id}");
            assert_eq!(after_large.panel.corner_radius, 24.0, "{id}");
            assert!(
                after_large.mobile["keyboard"]["key"]["cornerRadius"].as_f64().unwrap()
                    > after_small.mobile["keyboard"]["key"]["cornerRadius"].as_f64().unwrap(),
                "{id} mobile key radius must scale with slider"
            );
        }
    }

    #[test]
    fn library_builtin_protection_and_fork_names_are_stable() {
        let dir = TempDir::new();
        let expected_default = default_theme_id(Some(&dir.theme()));
        let default = list_themes(&dir.theme()).unwrap();
        assert_eq!(default.len(), 10);
        assert!(default.iter().any(|entry| entry.id == expected_default && entry.built_in && entry.current));
        assert!(delete_theme(&dir.theme(), DEFAULT_THEME_ID).is_err());
        apply_theme(&dir.theme(), DEFAULT_THEME_ID).unwrap();
        assert!(!source_path(&dir.theme(), DEFAULT_THEME_ID).exists());
        crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Dark, None).unwrap();
        assert_eq!(
            read_base(&dir.theme()).unwrap()["themeId"],
            DEFAULT_THEME_ID
        );
        assert!(!source_path(&dir.theme(), DEFAULT_THEME_ID).exists());
        let current = resolve_theme_source(
            &parse_built_in_theme(DEFAULT_THEME_ID, built_in_yaml(DEFAULT_THEME_ID).unwrap()),
            EffectiveColorScheme::Dark,
        );
        let bg_hex = current
            .ui
            .background_color
            .map(|c| format!("#{:02X}{:02X}{:02X}", c.red, c.green, c.blue))
            .unwrap_or_default();
        crate::write_ime_ui_settings_to_path(
            &dir.theme(),
            UiColorScheme::Dark,
            current.panel.orientation,
            None,
            current.font.size,
            current.ui.corner_radius,
            bg_hex,
        )
        .unwrap();
        assert_eq!(
            read_base(&dir.theme()).unwrap()["themeId"],
            DEFAULT_THEME_ID
        );
        assert!(!source_path(&dir.theme(), DEFAULT_THEME_ID).exists());
        assert!(!source_path(&dir.theme(), "my.blank-2").exists());
        let dup1 = duplicate_theme(&dir.theme(), DEFAULT_THEME_ID).unwrap();
        let dup2 = duplicate_theme(&dir.theme(), DEFAULT_THEME_ID).unwrap();
        assert!(dup1.starts_with("my.blank-"), "unexpected dup1: {dup1}");
        assert!(dup2.starts_with("my.blank-"), "unexpected dup2: {dup2}");
        assert_ne!(dup1, dup2);
        crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Auto, Some("#123456".into()))
            .unwrap();
        assert_eq!(read_base(&dir.theme()).unwrap()["themeId"], DEFAULT_THEME_ID);
        update_theme_editor(
            &dir.theme(),
            crate::editor::EditorPlatform::Macos,
            "light",
            "pc.candidate.paddingY",
            Some(json!(9)),
        )
        .unwrap();
        let forked_id = read_base(&dir.theme()).unwrap()["themeId"]
            .as_str()
            .unwrap()
            .to_owned();
        assert!(forked_id.starts_with("my.blank-"), "unexpected forked_id: {forked_id}");
        assert_ne!(forked_id, dup1);
        assert_ne!(forked_id, dup2);
        let builtin = import_source(DEFAULT_THEME_ID, json!({"common":{"accentColor":"#F00"}}));
        let preview = preview_theme_import(&dir.theme(), &builtin).unwrap();
        assert!(preview.conflict && !preview.can_overwrite);
        let result = import_theme(&dir.theme(), &builtin, true).unwrap();
        assert_eq!(result.disposition, "copied");
        assert!(result.id.starts_with("my.blank-"), "unexpected imported copy id: {}", result.id);
        assert_ne!(result.id, forked_id);
        assert!(delete_theme(&dir.theme(), "keytao.other").is_err());
        delete_theme(&dir.theme(), &forked_id).unwrap();
        assert!(is_theme_unchosen(&dir.theme()).unwrap());
        assert!(list_themes(&dir.theme())
            .unwrap()
            .into_iter()
            .any(|entry| entry.id == expected_default && entry.current));
        assert!(refresh_current_theme(&dir.theme()).is_ok());
        assert!(!source_path(&dir.theme(), &forked_id).exists());
    }

    #[test]
    fn library_serializes_duplicate_naming_and_handles_long_ids() {
        let dir = TempDir::new();
        let id = format!("my.{}", "x".repeat(61));
        import_theme(&dir.theme(), &import_source(&id, json!({})), false).unwrap();
        let path = dir.theme();
        let mut threads = Vec::new();
        for _ in 0..4 {
            let path = path.clone();
            let id = id.clone();
            threads.push(std::thread::spawn(move || {
                duplicate_theme(&path, &id).unwrap()
            }));
        }
        let mut copies: Vec<_> = threads
            .into_iter()
            .map(|thread| thread.join().unwrap())
            .collect();
        copies.sort();
        copies.dedup();
        assert_eq!(copies.len(), 4);
        for id in copies {
            crate::source::validate_theme_id(&id).unwrap();
            assert_eq!(id.len(), 64);
            assert!(read_source(&path, &id).is_ok());
        }
    }

    #[test]
    fn library_limits_reject_without_writes_and_large_shares_use_files() {
        let dir = TempDir::new();
        for invalid in [
            "version: 3\nmeta: {id: my.yaml, name: YAML}".to_owned(),
            import_source("../escape", json!({})),
            import_source("my.con", json!({})),
            import_source("my.large", json!({"future":"x".repeat(65536)})),
            import_source("my.new", json!({"version":4})),
            format!("keytao-theme:3:{}", "A".repeat(96 * 1024)),
        ] {
            assert!(import_theme(&dir.theme(), &invalid, false).is_err());
            assert!(!dir.theme().exists());
            assert!(!dir.0.join("themes").exists());
        }
        let mut seed = 1u32;
        let noise: String = (0..12000)
            .map(|_| {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                char::from(b'!' + ((seed >> 24) % 90) as u8)
            })
            .collect();
        import_theme(
            &dir.theme(),
            &import_source("my.file", json!({"future":noise})),
            false,
        )
        .unwrap();
        let exported = export_theme(&dir.theme(), "my.file").unwrap();
        assert!(exported.share_string.len() > 4000);
        assert!(exported.use_file);
    }

    #[test]
    fn library_stores_canonical_limit_without_yaml_expansion() {
        let dir = TempDir::new();
        let mut source = json!({"version":3,"meta":{"id":"my.boundary","name":"Boundary"},
            "future":vec![json!({"a":{"b":{"c":0}}}); 2500],"padding":""});
        let padding = crate::source::MAX_THEME_SOURCE_BYTES - source.to_string().len();
        source["padding"] = json!("x".repeat(padding));
        let text = source.to_string();
        assert_eq!(text.len(), crate::source::MAX_THEME_SOURCE_BYTES);
        assert!(
            serde_yaml::to_string(&source).unwrap().len() > crate::source::MAX_THEME_SOURCE_BYTES
        );
        import_theme(&dir.theme(), &text, false).unwrap();
        assert_eq!(
            fs::read(source_path(&dir.theme(), "my.boundary"))
                .unwrap()
                .len(),
            crate::source::MAX_THEME_SOURCE_BYTES
        );
        assert_eq!(list_themes(&dir.theme()).unwrap().len(), 11);
        assert_eq!(
            export_theme(&dir.theme(), "my.boundary")
                .unwrap()
                .json
                .len(),
            crate::source::MAX_THEME_SOURCE_BYTES
        );
        apply_theme(&dir.theme(), "my.boundary").unwrap();
        assert_eq!(
            read_current_theme_source(&dir.theme())
                .unwrap()
                .unwrap()
                .id(),
            "my.boundary"
        );
    }

    #[test]
    fn library_self_import_compares_normalized_legacy_exports() {
        let dir = TempDir::new();
        let source = parse_theme_source_yaml("version: 3\nmeta: {id: my.legacy, name: Legacy}\ncommon: {font: {family: ' A , B '}}\npc: {candidate: {labelSuffix: '12345678'}}\n").unwrap();
        save_source_and_compile(&dir.theme(), &source, &json!({})).unwrap();
        let original = fs::read(source_path(&dir.theme(), source.id())).unwrap();
        let exported = export_theme(&dir.theme(), source.id()).unwrap();
        assert!(
            !preview_theme_import(&dir.theme(), &exported.share_string)
                .unwrap()
                .conflict
        );
        let imported = import_theme(&dir.theme(), &exported.share_string, false).unwrap();
        assert_eq!(imported.disposition, "alreadyInstalled");
        assert_eq!(
            fs::read(source_path(&dir.theme(), source.id())).unwrap(),
            original
        );
    }

    #[test]
    fn a_share_from_before_a_built_in_was_renamed_is_not_a_new_theme() {
        let dir = TempDir::new();
        let mut old =
            parse_built_in_theme(LIQUID_GLASS_THEME_ID, built_in_yaml(LIQUID_GLASS_THEME_ID).unwrap())
                .value;
        old["meta"]["name"] = json!("系统液态玻璃");
        let imported = import_theme(&dir.theme(), &old.to_string(), false).unwrap();
        assert_eq!(imported.disposition, "alreadyInstalled");
        old["common"]["accentColor"] = json!("#123456");
        let imported = import_theme(&dir.theme(), &old.to_string(), false).unwrap();
        assert_eq!(imported.disposition, "copied");
    }

    #[cfg(unix)]
    #[test]
    fn library_regression_allows_symlinked_data_directory_ancestors() {
        use std::os::unix::fs::symlink;
        let dir = TempDir::new();
        let data = dir.0.join("data");
        let alias = dir.0.join("alias");
        fs::create_dir(&data).unwrap();
        symlink(&data, &alias).unwrap();
        let theme = alias.join("theme.yaml");
        crate::write_theme_appearance_to_path(
            &theme,
            UiColorScheme::Dark,
            Some("#123456".into()),
            None,
            None,
        )
        .unwrap();
        assert_eq!(
            read_theme_for_update(&theme).unwrap()["ui"]["colorScheme"],
            "dark"
        );
        assert!(!migrate_current_theme_once(&theme).unwrap());
        refresh_current_theme(&theme).unwrap();
        let source = import_source("my.linked", json!({}));
        preview_theme_import(&theme, &source).unwrap();
        import_theme(&theme, &source, false).unwrap();
        apply_theme(&theme, "my.linked").unwrap();
        assert!(list_themes(&theme)
            .unwrap()
            .iter()
            .any(|item| item.id == "my.linked" && item.current));
        export_theme(&theme, "my.linked").unwrap();
        duplicate_theme(&theme, "my.linked").unwrap();
        delete_theme(&theme, "my.linked").unwrap();
        assert!(is_theme_unchosen(&theme).unwrap());
        assert!(list_themes(&theme)
            .unwrap()
            .into_iter()
            .any(|item| item.id == default_theme_id(Some(&theme)) && item.current));
    }

    #[test]
    fn library_regression_skips_invalid_sources_during_listing_and_import() {
        for (file, content) in [
            ("my.foo copy.yaml", import_source("my.foo", json!({}))),
            ("my.bar.yaml", import_source("my.foo", json!({}))),
            ("my.broken.yaml", "version: [".into()),
        ] {
            let dir = TempDir::new();
            let good = import_source("my.good", json!({}));
            import_theme(&dir.theme(), &good, false).unwrap();
            let bad_path = dir.0.join("themes").join(file);
            fs::write(&bad_path, &content).unwrap();
            let themes = list_themes(&dir.theme()).unwrap();
            assert_eq!(themes.len(), 11);
            assert!(themes.iter().any(|theme| theme.id == "my.good"));
            let incoming = import_source("my.new", json!({}));
            assert!(
                !preview_theme_import(&dir.theme(), &incoming)
                    .unwrap()
                    .conflict
            );
            assert_eq!(
                import_theme(&dir.theme(), &incoming, false).unwrap().id,
                "my.new"
            );
            assert_eq!(fs::read_to_string(&bad_path).unwrap(), content);
        }
    }

    #[test]
    fn library_regression_preserves_invalid_source_import_collisions() {
        let dir = TempDir::new();
        fs::create_dir(dir.0.join("themes")).unwrap();
        for id in ["my.bad", "my.bad-2"] {
            fs::write(source_path(&dir.theme(), id), "version: [").unwrap();
        }
        let incoming = import_source("my.bad", json!({}));
        let preview = preview_theme_import(&dir.theme(), &incoming).unwrap();
        assert!(preview.conflict && preview.can_overwrite);
        let imported = import_theme(&dir.theme(), &incoming, false).unwrap();
        assert!(imported.id.starts_with("my.bad-"), "unexpected copy id: {}", imported.id);
        assert_ne!(imported.id, "my.bad-2");
        assert_eq!(imported.disposition, "copied");
        for id in ["my.bad", "my.bad-2"] {
            assert_eq!(
                fs::read_to_string(source_path(&dir.theme(), id)).unwrap(),
                "version: ["
            );
        }
        assert_eq!(
            import_theme(&dir.theme(), &incoming, true)
                .unwrap()
                .disposition,
            "overwritten"
        );
        let changed = import_source("my.bad", json!({"common":{"accentColor":"#123"}}));
        let second_copy = import_theme(&dir.theme(), &changed, false).unwrap();
        assert!(
            second_copy.id.starts_with("my.bad-"),
            "unexpected second copy id: {}",
            second_copy.id
        );
        assert_ne!(second_copy.id, "my.bad-2");
        assert_ne!(second_copy.id, imported.id);
        assert_eq!(
            fs::read_to_string(source_path(&dir.theme(), "my.bad-2")).unwrap(),
            "version: ["
        );
        apply_theme(&dir.theme(), "my.bad").unwrap();
        let compiled = fs::read_to_string(dir.theme()).unwrap();
        fs::write(source_path(&dir.theme(), "my.bad"), "version: [").unwrap();
        assert_eq!(
            import_theme(&dir.theme(), &changed, true)
                .unwrap()
                .disposition,
            "overwritten"
        );
        assert_eq!(read_base(&dir.theme()).unwrap()["themeId"], "my.bad");
        assert!(!compiled_theme_has_manual_edits(
            &read_source(&dir.theme(), "my.bad").unwrap(),
            &fs::read_to_string(dir.theme()).unwrap(),
        )
        .unwrap());
        assert!(fs::read_dir(&dir.0).unwrap().any(|entry| {
            let path = entry.unwrap().path();
            path.extension().and_then(|extension| extension.to_str()) == Some("bak")
                && fs::read_to_string(path).ok().as_deref() == Some(&compiled)
        }));
    }

    #[test]
    fn library_regression_deletes_invalid_sources_and_preserves_active_compilation() {
        for active in [false, true] {
            for invalid in [
                "version: [".to_owned(),
                import_source("my.other", json!({})),
            ] {
                let dir = TempDir::new();
                import_theme(&dir.theme(), &import_source("my.broken", json!({})), false).unwrap();
                if active {
                    apply_theme(&dir.theme(), "my.broken").unwrap();
                    let mut base = read_base(&dir.theme()).unwrap();
                    base["panel"]["gap"] = json!(13);
                    fs::write(dir.theme(), value_yaml(&base).unwrap()).unwrap();
                }
                let compiled = fs::read_to_string(dir.theme()).ok();
                let path = source_path(&dir.theme(), "my.broken");
                fs::write(&path, invalid).unwrap();
                delete_theme(&dir.theme(), "my.broken").unwrap();
                assert!(!path.exists());
                if active {
                    assert!(read_base(&dir.theme()).unwrap().get("themeId").is_none());
                    assert!(is_theme_unchosen(&dir.theme()).unwrap());
                    assert!(fs::read_dir(&dir.0).unwrap().any(|entry| {
                        let path = entry.unwrap().path();
                        path.extension().and_then(|extension| extension.to_str()) == Some("bak")
                            && fs::read_to_string(path).ok() == compiled
                    }));
                }
            }
        }
    }

    #[cfg(unix)]
    #[test]
    fn library_rejects_symlink_escapes_and_mismatched_ids() {
        use std::os::unix::fs::symlink;
        let dir = TempDir::new();
        let outside = TempDir::new();
        symlink(&outside.0, dir.0.join("themes")).unwrap();
        let source = import_source("my.escape", json!({}));
        assert!(import_theme(&dir.theme(), &source, false).is_err());
        assert!(list_themes(&dir.theme()).is_err());
        assert!(!outside.0.join("my.escape.yaml").exists());
        fs::remove_file(dir.0.join("themes")).unwrap();
        import_theme(&dir.theme(), &source, false).unwrap();
        let path = source_path(&dir.theme(), "my.escape");
        fs::remove_file(&path).unwrap();
        fs::write(outside.0.join("source.yaml"), &source).unwrap();
        symlink(outside.0.join("source.yaml"), &path).unwrap();
        assert!(apply_theme(&dir.theme(), "my.escape").is_err());
        assert!(delete_theme(&dir.theme(), "my.escape").is_err());
        assert!(export_theme(&dir.theme(), "my.escape").is_err());
        assert_eq!(
            fs::read_to_string(outside.0.join("source.yaml")).unwrap(),
            source
        );
        fs::remove_file(&path).unwrap();
        fs::write(&path, import_source("my.other", json!({}))).unwrap();
        assert!(apply_theme(&dir.theme(), "my.escape").is_err());
        apply_theme(&dir.theme(), DEFAULT_THEME_ID).unwrap();
        let compiled = fs::read(dir.theme()).unwrap();
        fs::write(outside.theme(), &compiled).unwrap();
        fs::remove_file(dir.theme()).unwrap();
        symlink(outside.theme(), dir.theme()).unwrap();
        assert!(read_theme_for_update(&dir.theme()).is_err());
        assert!(crate::write_theme_ui_to_path(&dir.theme(), UiColorScheme::Dark, None).is_err());
        assert_eq!(fs::read(outside.theme()).unwrap(), compiled);
    }

    #[test]
    fn liquid_glass_pc_keeps_readable_ink_and_elevation_in_both_schemes() {
        let yaml = built_in_yaml("keytao.liquid-glass").unwrap();
        let source = parse_built_in_theme("keytao.liquid-glass", yaml);
        let light = resolve_theme_source(&source, EffectiveColorScheme::Light);
        let dark = resolve_theme_source(&source, EffectiveColorScheme::Dark);

        assert_eq!(light.panel.material, crate::PanelMaterial::Liquid);
        assert!(light.panel.shadow, "light PC liquid glass enables elevation shadow");
        assert!(light.mode_hint.shadow, "light PC liquid glass mode hint enables elevation shadow");
        assert!(
            light.panel.background.red >= 245
                && light.panel.background.green >= 245
                && light.panel.background.blue >= 245,
            "light PC liquid glass background should be neutral white glass, got {:?}",
            light.panel.background
        );
        assert!(
            light.panel.background.alpha > 170 && light.panel.background.alpha < 210,
            "light PC liquid glass alpha should stay airy and translucent, got {}",
            light.panel.background.alpha
        );
        assert!(
            light.candidate.foreground.red < 40
                && light.candidate.foreground.green < 50
                && light.candidate.foreground.blue < 70,
            "light PC liquid glass candidate text must use deep crisp ink, got {:?}",
            light.candidate.foreground
        );
        assert_eq!(
            light.candidate.selected_foreground,
            crate::parse_color("#FFFFFF").unwrap()
        );
        assert_eq!(light.candidate.corner_radius, 12.0);
        assert_eq!(light.mode_hint.background, light.panel.background);
        assert_eq!(light.mode_hint.foreground, light.candidate.foreground);

        // Verify software/cross-platform readability on both pure white and dark underlying windows.
        let white_desktop = crate::RgbaColor { red: 255, green: 255, blue: 255, alpha: 255 };
        let dark_desktop = crate::RgbaColor { red: 20, green: 22, blue: 26, alpha: 255 };
        for surface in [
            over(light.panel.background, white_desktop),
            over(light.panel.background, dark_desktop),
        ] {
            assert!(
                crate::contrast_ratio(surface, light.candidate.foreground) >= 7.0,
                "foreground contrast too low on {surface:?}"
            );
            assert!(
                crate::contrast_ratio(surface, light.candidate.label_color) >= 4.5,
                "label contrast too low on {surface:?}"
            );
            let selected = over(light.candidate.selected_background, surface);
            assert!(
                crate::contrast_ratio(selected, light.candidate.selected_foreground) >= 5.0,
                "selected foreground contrast too low on {selected:?}"
            );
            assert!(
                crate::contrast_ratio(selected, light.candidate.selected_comment_color) >= 4.5,
                "selected comment contrast too low on {selected:?}"
            );
        }

        // Light theme library swatch still resolves to a light surface with dark foreground.
        let light_swatch = preview_colors(&source, EffectiveColorScheme::Light);
        assert_eq!(light_swatch.background, "#ECF1F9FF");
        assert_eq!(light_swatch.foreground, "#142238FF");
        assert_eq!(light_swatch.accent, "#3264D0FF");

        assert_eq!(dark.panel.material, crate::PanelMaterial::Liquid);
        assert!(dark.panel.shadow);
        assert!(dark.mode_hint.shadow);
        assert_eq!(dark.panel.background, crate::parse_color("#20293A66").unwrap());
        assert_eq!(dark.candidate.foreground, crate::parse_color("#F2F6FF").unwrap());
        assert_eq!(dark.candidate.selected_background, crate::parse_color("#38568096").unwrap());
        assert_eq!(dark.mode_hint.background, dark.panel.background);
        assert_eq!(dark.mode_hint.foreground, dark.candidate.foreground);
    }

    #[test]
    fn startup_refresh_upgrades_stale_liquid_glass_builtin_compilation() {
        let dir = TempDir::new();
        apply_theme(&dir.theme(), "keytao.liquid-glass").unwrap();
        let mut stale = read_base(&dir.theme()).unwrap();
        stale["panel"]["shadow"] = json!(false);
        stale["panel"]["background"] = json!("#FAFCFFD8");
        stale["candidate"]["selectedBackground"] = json!("#CADBFAC8");
        stale["candidate"]["selectedForeground"] = json!("#11254DFF");
        stale["modeHint"]["shadow"] = json!(false);
        stale["compiledHash"] = json!(crate::source::compiled_appearance_hash(&stale).unwrap());
        crate::write_theme_yaml_atomic(&dir.theme(), &serde_yaml::to_value(&stale).unwrap()).unwrap();

        assert!(refresh_current_theme(&dir.theme()).unwrap());
        let refreshed = read_base(&dir.theme()).unwrap();
        assert_eq!(refreshed["themeId"], "keytao.liquid-glass");
        assert_eq!(refreshed["panel"]["shadow"], true);
        assert_eq!(refreshed["panel"]["background"], "#FCFDFFBA");
        assert_eq!(refreshed["candidate"]["selectedBackground"], "#0844BFD3");
        assert_eq!(refreshed["candidate"]["selectedForeground"], "#FFFFFFFF");
        assert_eq!(refreshed["modeHint"]["shadow"], true);
        assert_eq!(refreshed["dark"]["panel"]["shadow"], true);
        assert_eq!(refreshed["dark"]["modeHint"]["shadow"], true);
        assert!(!refresh_current_theme(&dir.theme()).unwrap());
    }

    #[test]
    fn font_weight_applies_to_candidate_and_keys_on_every_builtin_and_resets_exactly() {
        let weights = [
            ("light", crate::FontWeight::Light),
            ("semibold", crate::FontWeight::SemiBold),
            ("bold", crate::FontWeight::Bold),
        ];
        for &(id, yaml) in BUILT_IN_THEMES {
            let base = if id == SYSTEM_THEME_ID {
                material_you_source(crate::material_you::tests::SDK_PALETTE).unwrap()
            } else {
                parse_built_in_theme(id, yaml)
            };
            let before_light =
                crate::resolved_theme_json(&resolve_theme_source(&base, EffectiveColorScheme::Light))
                    .unwrap();
            let before_dark =
                crate::resolved_theme_json(&resolve_theme_source(&base, EffectiveColorScheme::Dark))
                    .unwrap();

            for (name, expected_weight) in weights {
                let mut edited = base.clone();
                for target in ["light", "dark"] {
                    edited = crate::editor::edit_theme_source_field(
                        &edited,
                        target,
                        "common.font.weight",
                        Some(json!(name)),
                    )
                    .unwrap();
                }
                for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                    let resolved = resolve_theme_source(&edited, scheme);
                    assert_eq!(
                        resolved.font.weight, expected_weight,
                        "{id} {scheme:?} candidate weight for {name}"
                    );
                    assert_eq!(
                        resolved.mobile["keyboard"]["key"]["fontWeight"], name,
                        "{id} {scheme:?} key weight for {name}"
                    );
                }
                let mut reset = edited;
                for target in ["light", "dark"] {
                    reset = crate::editor::edit_theme_source_field(
                        &reset,
                        target,
                        "common.font.weight",
                        None,
                    )
                    .unwrap();
                }
                assert_eq!(
                    crate::resolved_theme_json(&resolve_theme_source(
                        &reset,
                        EffectiveColorScheme::Light
                    ))
                    .unwrap(),
                    before_light,
                    "{id} light look after weight reset"
                );
                assert_eq!(
                    crate::resolved_theme_json(&resolve_theme_source(
                        &reset,
                        EffectiveColorScheme::Dark
                    ))
                    .unwrap(),
                    before_dark,
                    "{id} dark look after weight reset"
                );
            }
        }

        // End-to-end through update_theme_editor on disk: built-in forks on change,
        // updates both appearances (candidate + mobile keys), and resets back to the theme's exact look.
        let dir = TempDir::new();
        for id in [MACOS_THEME_ID, WINDOWS_THEME_ID, GNOME_THEME_ID, BLANK_THEME_ID] {
            apply_theme(&dir.theme(), id).unwrap();
            let base = read_current_theme_source(&dir.theme()).unwrap().unwrap();
            let before = [EffectiveColorScheme::Light, EffectiveColorScheme::Dark].map(|scheme| {
                crate::resolved_theme_json(&resolve_theme_source(&base, scheme)).unwrap()
            });
            for target in ["light", "dark"] {
                update_theme_editor(
                    &dir.theme(),
                    crate::editor::EditorPlatform::Windows,
                    target,
                    "common.font.weight",
                    Some(json!("semibold")),
                )
                .unwrap();
            }
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let drawn = crate::resolve_theme_from_paths_with_system_scheme(
                    None,
                    Some(&dir.theme()),
                    scheme,
                );
                assert_eq!(drawn.font.weight, crate::FontWeight::SemiBold, "{id} {scheme:?}");
                assert_eq!(
                    drawn.mobile["keyboard"]["key"]["fontWeight"], "semibold",
                    "{id} {scheme:?}"
                );
            }
            for target in ["light", "dark"] {
                update_theme_editor(
                    &dir.theme(),
                    crate::editor::EditorPlatform::Windows,
                    target,
                    "common.font.weight",
                    None,
                )
                .unwrap();
            }
            let after_source = read_current_theme_source(&dir.theme()).unwrap().unwrap();
            for (index, scheme) in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark]
                .into_iter()
                .enumerate()
            {
                assert_eq!(
                    crate::resolved_theme_json(&resolve_theme_source(&after_source, scheme))
                        .unwrap(),
                    before[index],
                    "{id} disk reset {scheme:?}"
                );
            }
        }

        // An own theme keeps all its other values when changing and resetting weight.
        let own = parse_source_value(json!({
            "version": 3,
            "meta": {"id": "my.weighted", "name": "Weighted", "appearance": "both"},
            "common": {"accentColor": "#16A34A", "font": {"family": "PingFang SC", "weight": "light"}},
            "pc": {"panel": {"paddingX": 18}},
            "mobile": {"keyboard": {"key": {"fontWeight": "bold"}}},
            "dark": {"pc": {"panel": {"paddingY": 14}}}
        }))
        .unwrap();
        let before_own = [EffectiveColorScheme::Light, EffectiveColorScheme::Dark].map(|scheme| {
            crate::resolved_theme_json(&resolve_theme_source(&own, scheme)).unwrap()
        });
        let mut weighted = own.clone();
        for target in ["light", "dark"] {
            weighted = crate::editor::edit_theme_source_field(
                &weighted,
                target,
                "common.font.weight",
                Some(json!("heavy")),
            )
            .unwrap();
        }
        for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
            let resolved = resolve_theme_source(&weighted, scheme);
            assert_eq!(resolved.font.weight, crate::FontWeight::Heavy);
            assert_eq!(resolved.mobile["keyboard"]["key"]["fontWeight"], "heavy");
            assert_eq!(resolved.font.family.as_deref(), Some("PingFang SC"));
            assert_eq!(resolved.panel.padding_x, 18.0);
        }
        assert_eq!(weighted.value["dark"]["pc"]["panel"]["paddingY"], 14.0);
        let mut restored = weighted;
        for target in ["light", "dark"] {
            restored = crate::editor::edit_theme_source_field(
                &restored,
                target,
                "common.font.weight",
                None,
            )
            .unwrap();
        }
        for (index, scheme) in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark]
            .into_iter()
            .enumerate()
        {
            assert_eq!(
                crate::resolved_theme_json(&resolve_theme_source(&restored, scheme)).unwrap(),
                before_own[index]
            );
        }
        assert_eq!(restored.value["common"]["accentColor"], "#16A34AFF");
        assert_eq!(restored.value["pc"]["panel"]["paddingX"], 18.0);
        assert_eq!(restored.value["dark"]["pc"]["panel"]["paddingY"], 14.0);
    }

    #[test]
    fn migrating_edited_system_theme_with_fixed_color_scheme_preserves_both_appearances() {
        for fixed_scheme in ["dark", "light"] {
            let dir = TempDir::new();
            let path = dir.theme();
            // Simulate a v4.0.0-alpha.2 compiled keytao.system (macOS look) with a manual edit
            // (font.size: 22.0) and a fixed ui.colorScheme (dark or light).
            let mac = parse_built_in_theme(MACOS_THEME_ID, built_in_yaml(MACOS_THEME_ID).unwrap());
            let mut compiled = yaml_object(&compile_theme(&mac, &format!("ui:\n  colorScheme: {fixed_scheme}\n")).unwrap()).unwrap();
            compiled["themeId"] = json!(OLD_SYSTEM_DEFAULT_THEME_ID);
            compiled["font"]["size"] = json!(22.0);
            compiled["light"]["font"]["size"] = json!(22.0);
            compiled["dark"]["font"]["size"] = json!(22.0);
            fs::write(&path, value_yaml(&compiled).unwrap()).unwrap();

            assert!(migrate_current_theme_once_for(&path, "macos").unwrap());
            let migrated = read_current_theme_source(&path).unwrap().unwrap();
            assert!(migrated.id().starts_with("my.system"), "got {}", migrated.id());

            // Fixed colorScheme setting stays intact in compiled theme.yaml.
            let base = read_base(&path).unwrap();
            assert_eq!(base["ui"]["colorScheme"], json!(fixed_scheme));

            // Both light and dark variants keep their own distinct colors (light #F9F9F9, dark #303030)
            // and the manual edit (font.size = 22.0).
            let light = resolve_theme_source(&migrated, EffectiveColorScheme::Light);
            let dark = resolve_theme_source(&migrated, EffectiveColorScheme::Dark);
            assert_eq!(light.panel.background, crate::parse_color("#F9F9F9").unwrap(), "fixed={fixed_scheme}");
            assert_eq!(dark.panel.background, crate::parse_color("#303030").unwrap(), "fixed={fixed_scheme}");
            assert_eq!(light.font.size, 22.0);
            assert_eq!(dark.font.size, 22.0);
        }

        // Also test direct migrate_v2_theme (used by retired fallback) with fixed colorScheme: dark.
        let mac = parse_built_in_theme(MACOS_THEME_ID, built_in_yaml(MACOS_THEME_ID).unwrap());
        let mut compiled = yaml_object(&compile_theme(&mac, "ui:\n  colorScheme: dark\n").unwrap()).unwrap();
        compiled["themeId"] = json!("keytao.calm");
        compiled["font"]["size"] = json!(21.0);
        let migrated = migrate_v2_theme(&value_yaml(&compiled).unwrap(), "my.calm-2", "素雅").unwrap();
        let light = resolve_theme_source(&migrated, EffectiveColorScheme::Light);
        let dark = resolve_theme_source(&migrated, EffectiveColorScheme::Dark);
        assert_eq!(light.panel.background, crate::parse_color("#F9F9F9").unwrap());
        assert_eq!(dark.panel.background, crate::parse_color("#303030").unwrap());
    }

    #[test]
    fn sky_and_leaves_dark_candidate_bar_meet_contrast_over_brightest_image_blocks() {
        for (id, brightest_16x16_hex, expected_bg) in [
            ("keytao.sky", "#8583A2", "#0D0B2470"),
            ("keytao.leaves", "#878A62", "#0A130C70"),
        ] {
            let source = parse_built_in_theme(id, built_in_yaml(id).unwrap());
            let resolved = resolve_theme_source(&source, EffectiveColorScheme::Dark);
            let bar = &resolved.mobile["candidateBar"];
            let bar_bg = crate::source::resolved_color(&bar["background"]).unwrap();
            assert_eq!(
                bar_bg,
                crate::parse_color(expected_bg).unwrap(),
                "{id} dark candidateBar.background"
            );
            let block = crate::parse_color(brightest_16x16_hex).unwrap();
            let effective_bg = composite_over(bar_bg, block);
            for field in ["foreground", "labelColor", "commentColor", "preeditForeground"] {
                let ink = crate::source::resolved_color(&bar[field]).unwrap();
                let ratio = crate::contrast_ratio(effective_bg, composite_over(ink, effective_bg));
                assert!(
                    ratio >= 4.5,
                    "{id} dark candidateBar.{field} over {brightest_16x16_hex}: {ratio:.2} < 4.5"
                );
            }
        }
    }

    fn all_15_theme_sources(dir: &TempDir) -> Vec<(String, ThemeSource)> {
        set_system_palette(&dir.theme(), Some(SDK_PALETTE)).unwrap();
        let own = parse_source_value(json!({
            "version": 3,
            "meta": {"id": "my.own-pastel", "name": "Own Pastel", "appearance": "both"},
            "common": {"cornerRadius": 12, "font": {"family": "Georgia, serif", "weight": "regular"}},
            "light": {
                "common": {"accentColor": "#2D6A4F", "backgroundColor": "#FAF3E0"},
                "pc": {
                    "panel": {"background": "#FAF3E0"},
                    "candidate": {"foreground": "#1B4332", "selectedBackground": "#2D6A4F", "selectedForeground": "#FFFFFF"}
                },
                "mobile": {"keyboard": {"background": "#FAF3E0", "key": {"background": "#FFFFFFB0", "foreground": "#1B4332"}}}
            },
            "dark": {
                "common": {"accentColor": "#95D5B2", "backgroundColor": "#1A1D24"},
                "pc": {
                    "panel": {"background": "#1A1D24"},
                    "candidate": {"foreground": "#E9ECEF", "selectedBackground": "#95D5B2", "selectedForeground": "#101815"}
                },
                "mobile": {"keyboard": {"background": "#1A1D24", "key": {"background": "#2A2E38B0", "foreground": "#E9ECEF"}}}
            }
        }))
        .unwrap();
        let market = parse_source_value(json!({
            "version": 3,
            "meta": {"id": "my.market-glass", "name": "Market Glass", "appearance": "both"},
            "common": {"accentColor": "#6366F1", "cornerRadius": 16},
            "light": {
                "pc": {"panel": {"background": "#EEF2FFD8"}, "candidate": {"foreground": "#1E1B4B", "selectedBackground": "#6366F1C8", "selectedForeground": "#FFFFFF"}},
                "mobile": {"keyboard": {"background": "#E0E7FF", "key": {"background": "#FFFFFF99", "foreground": "#1E1B4B"}}}
            },
            "dark": {
                "pc": {"panel": {"background": "#1E1B4BD8"}, "candidate": {"foreground": "#EEF2FF", "selectedBackground": "#818CF8C8", "selectedForeground": "#0F172A"}},
                "mobile": {"keyboard": {"background": "#1E1B4B", "key": {"background": "#312E8199", "foreground": "#EEF2FF"}}}
            }
        }))
        .unwrap();
        save_library_source(&dir.theme(), &own).unwrap();
        save_library_source(&dir.theme(), &market).unwrap();
        let mut all: Vec<(String, ThemeSource)> = BUILT_IN_THEMES
            .iter()
            .map(|&(id, _)| (id.to_owned(), read_source(&dir.theme(), id).unwrap()))
            .collect();
        all.push((own.id().to_owned(), own));
        all.push((market.id().to_owned(), market));
        all
    }

    fn assert_pc_contrast(name: &str, scheme: EffectiveColorScheme, theme: &ResolvedImeTheme) {
        let backdrop = if scheme == EffectiveColorScheme::Dark {
            crate::rgba(20, 22, 26, 255)
        } else {
            crate::rgba(255, 255, 255, 255)
        };
        let panel_bgs = resolved_surface_colors(
            theme.panel.background,
            &theme.panel.background_gradient,
            &[backdrop],
        );
        let sel_bgs = resolved_surface_colors(
            theme.candidate.selected_background,
            &theme.candidate.selected_background_gradient,
            &panel_bgs,
        );
        let check = |label: &str, bgs: &[crate::RgbaColor], fg: crate::RgbaColor| {
            for &bg in bgs {
                let ratio = crate::contrast_ratio(bg, composite_over(fg, bg));
                assert!(ratio >= 4.5, "{name} {scheme:?} {label}: {ratio:.2} < 4.5");
            }
        };
        check("candidate.foreground", &panel_bgs, theme.candidate.foreground);
        check("candidate.labelColor", &panel_bgs, theme.candidate.label_color);
        check("candidate.commentColor", &panel_bgs, theme.candidate.comment_color);
        check("navigation.foreground", &panel_bgs, theme.navigation.foreground);
        check("candidate.selectedForeground", &sel_bgs, theme.candidate.selected_foreground);
        check("candidate.selectedLabelColor", &sel_bgs, theme.candidate.selected_label_color);
        check("candidate.selectedCommentColor", &sel_bgs, theme.candidate.selected_comment_color);
        let pressed_bgs = resolved_surface_colors(theme.candidate.pressed_background, &[], &panel_bgs);
        check("candidate.pressedForeground", &pressed_bgs, theme.candidate.pressed_foreground);
        let mh_bgs = resolved_surface_colors(theme.mode_hint.background, &[], &panel_bgs);
        check("modeHint.foreground", &mh_bgs, theme.mode_hint.foreground);
    }

    #[test]
    fn adjustments_core_invariants_across_all_13_own_and_market_themes() {
        const ACCENTS: [&str; 10] = [
            "#3B73D9", "#0F9F8F", "#D87A32", "#8B5CF6", "#16A34A",
            "#E5484D", "#DB2777", "#FFD400", "#101010", "#475569",
        ];
        const BACKGROUNDS: [&str; 10] = [
            "#1A2B3C", "#1C1D21", "#1B2A22", "#272230", "#808080",
            "#F5EFE6", "#F6F5F2", "#EDF1F6", "#EDF3EE", "#4D7298",
        ];
        let controls: [(&str, Value); 7] = [
            ("accentColor", json!("#D87A32")),
            ("backgroundColor", json!("#1A2B3C")),
            ("cornerRadius", json!(4.0)),
            ("fontFamily", json!("PingFang SC, Noto Sans SC")),
            ("fontWeight", json!("bold")),
            ("fontSize", json!(22.0)),
            ("orientation", json!("vertical")),
        ];

        let dir = TempDir::new();
        let path = dir.theme();
        let themes = all_15_theme_sources(&dir);
        assert_eq!(themes.len(), 15);

        for (id, raw) in &themes {
            let orig_json = canonical_source_json(raw).unwrap();

            // 1. Empty record = original, byte for byte.
            let same = adjusted(raw, &ThemeAdjustments::default()).unwrap();
            assert_eq!(canonical_source_json(&same).unwrap(), orig_json, "{id} empty record");

            // 2. Set and reset each control = never set, same id, no new file, exact original look.
            apply_theme(&path, id).unwrap();
            let before_yaml = fs::read_to_string(&path).unwrap();
            let before_files: Vec<_> = fs::read_dir(path.with_file_name("themes"))
                .unwrap()
                .map(|e| e.unwrap().file_name())
                .collect();
            for (key, val) in &controls {
                let rec = set_theme_adjustment(&path, key, Some(val.clone())).unwrap();
                assert!(!rec.is_empty(), "{id} set {key}");
                assert_eq!(read_base(&path).unwrap()["themeId"], *id, "{id} kept id on {key}");
                let rec = set_theme_adjustment(&path, key, None).unwrap();
                assert!(rec.is_empty(), "{id} reset {key}");
                assert_eq!(read_base(&path).unwrap()["themeId"], *id, "{id} kept id after reset {key}");
                assert_eq!(fs::read_to_string(&path).unwrap(), before_yaml, "{id} reset {key} == never set");
                assert!(!adjustments_path(&path).exists(), "{id} no leftover adjustments file");
            }
            let after_files: Vec<_> = fs::read_dir(path.with_file_name("themes"))
                .unwrap()
                .map(|e| e.unwrap().file_name())
                .collect();
            assert_eq!(before_files, after_files, "{id} no new file created");

            // 3. Every pair of controls in both orders gives the exact same record and compiled yaml.
            for i in 0..controls.len() {
                for j in (i + 1)..controls.len() {
                    let (ka, va) = &controls[i];
                    let (kb, vb) = &controls[j];
                    let mut ab = ThemeAdjustments::default();
                    apply_single_adjustment(&mut ab, ka, Some(va.clone())).unwrap();
                    apply_single_adjustment(&mut ab, kb, Some(vb.clone())).unwrap();
                    let mut ba = ThemeAdjustments::default();
                    apply_single_adjustment(&mut ba, kb, Some(vb.clone())).unwrap();
                    apply_single_adjustment(&mut ba, ka, Some(va.clone())).unwrap();
                    assert_eq!(ab, ba, "{id} pair ({ka}, {kb}) record");
                    assert_eq!(
                        compile_theme(&adjusted(raw, &ab).unwrap(), "").unwrap(),
                        compile_theme(&adjusted(raw, &ba).unwrap(), "").unwrap(),
                        "{id} pair ({ka}, {kb}) compiled"
                    );
                }
            }
            if matches!(id.as_str(), BLANK_THEME_ID | MACOS_THEME_ID | "my.own-pastel" | "my.market-glass") {
                for (ka, va, kb, vb) in [
                    ("accentColor", json!("#D87A32"), "backgroundColor", json!("#1A2B3C")),
                    ("cornerRadius", json!(4.0), "fontWeight", json!("bold")),
                ] {
                    set_theme_adjustment(&path, ka, Some(va.clone())).unwrap();
                    set_theme_adjustment(&path, kb, Some(vb.clone())).unwrap();
                    let ab_yaml = fs::read_to_string(&path).unwrap();
                    set_theme_adjustment(&path, ka, None).unwrap();
                    set_theme_adjustment(&path, kb, None).unwrap();
                    set_theme_adjustment(&path, kb, Some(vb)).unwrap();
                    set_theme_adjustment(&path, ka, Some(va)).unwrap();
                    assert_eq!(ab_yaml, fs::read_to_string(&path).unwrap(), "{id} disk ({ka}, {kb})");
                    set_theme_adjustment(&path, kb, None).unwrap();
                    set_theme_adjustment(&path, ka, None).unwrap();
                }
            }

            // 4. Contrast >= 4.5 with 10 accents, 10 backgrounds, and combined accent+background.
            for accent in ACCENTS {
                let adj = adjusted(
                    raw,
                    &ThemeAdjustments { accent_color: Some(accent.into()), ..Default::default() },
                )
                .unwrap();
                for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                    let r = resolve_theme_source(&adj, scheme);
                    assert_pc_contrast(&format!("{id} accent {accent}"), scheme, &r);
                    assert_mobile_contrast(&format!("{id} accent {accent}"), scheme, &r.mobile);
                }
            }
            for bg in BACKGROUNDS {
                let adj = adjusted(
                    raw,
                    &ThemeAdjustments { background_color: Some(bg.into()), ..Default::default() },
                )
                .unwrap();
                for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                    let r = resolve_theme_source(&adj, scheme);
                    assert_pc_contrast(&format!("{id} bg {bg}"), scheme, &r);
                    assert_mobile_contrast(&format!("{id} bg {bg}"), scheme, &r.mobile);
                }
            }
            for (accent, bg) in [("#D87A32", "#1A2B3C"), ("#FFD400", "#F5EFE6"), ("#101010", "#1C1D21")] {
                let adj = adjusted(
                    raw,
                    &ThemeAdjustments {
                        accent_color: Some(accent.into()),
                        background_color: Some(bg.into()),
                        ..Default::default()
                    },
                )
                .unwrap();
                for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                    let r = resolve_theme_source(&adj, scheme);
                    assert_pc_contrast(&format!("{id} {accent}+{bg}"), scheme, &r);
                    assert_mobile_contrast(&format!("{id} {accent}+{bg}"), scheme, &r.mobile);
                }
            }
        }

        // 5. Font family set/reset ("") restores phosphor monospace and ridge serif without setting fontWeight.
        for (id, expected_substr) in [("keytao.phosphor", "Menlo"), ("keytao.ridge", "Noto Serif SC")] {
            apply_theme(&path, id).unwrap();
            set_theme_adjustment(&path, "fontFamily", Some(json!("PingFang SC"))).unwrap();
            let changed = current_changed_controls(&path).unwrap();
            assert!(changed.font_family && !changed.font_weight, "{id} fontFamily only");
            set_theme_adjustment(&path, "fontFamily", Some(json!(""))).unwrap();
            assert!(get_theme_adjustments(&path).unwrap().is_empty(), "{id} empty string resets fontFamily");
            let r = crate::resolve_theme_from_paths_with_system_scheme(None, Some(&path), EffectiveColorScheme::Light);
            assert!(r.font.family.as_deref().unwrap_or("").contains(expected_substr), "{id} font restored");
        }
    }

    #[test]
    fn adjustments_persistence_lifecycle_crash_broken_file_and_sync() {
        let dir = TempDir::new();
        let path = dir.theme();
        set_system_palette(&path, Some(SDK_PALETTE)).unwrap();

        // 1. Per-theme isolation: switching away and coming back restores adjustments.
        apply_theme(&path, BLANK_THEME_ID).unwrap();
        set_theme_adjustment(&path, "accentColor", Some(json!("#D87A32"))).unwrap();
        set_theme_adjustment(&path, "cornerRadius", Some(json!(4.0))).unwrap();
        apply_theme(&path, "keytao.peach").unwrap();
        assert!(get_theme_adjustments(&path).unwrap().is_empty());
        apply_theme(&path, BLANK_THEME_ID).unwrap();
        assert_eq!(get_theme_adjustments(&path).unwrap().accent_color.as_deref(), Some("#D87A32"));
        assert_eq!(get_theme_adjustments(&path).unwrap().corner_radius, Some(4.0));
        assert_eq!(drawn(&path).ui.accent_color, crate::parse_color("#D87A32"));

        // 2. Restart, refresh_current_theme, built-in upgrade, and palette change keep adjustments.
        assert!(!refresh_current_theme(&path).unwrap());
        // Simulate stale built-in compilation (intact compiledHash, older appearance): refresh upgrades + keeps adjustments.
        let older_blank = parse_built_in_theme(BLANK_THEME_ID, built_in_yaml(BLANK_THEME_ID).unwrap());
        write_compiled(&path, &older_blank, &read_base(&path).unwrap()).unwrap();
        assert!(refresh_current_theme(&path).unwrap());
        assert_eq!(drawn(&path).ui.accent_color, crate::parse_color("#D87A32"));
        assert_eq!(read_base(&path).unwrap()["themeId"], BLANK_THEME_ID);

        // Changed Material You palette keeps adjustments (both chosen and unchosen Android).
        apply_theme(&path, SYSTEM_THEME_ID).unwrap();
        set_theme_adjustment(&path, "cornerRadius", Some(json!(6.0))).unwrap();
        let alt_palette = SDK_PALETTE.replace("#475D92", "#A40065");
        assert!(set_system_palette_for(&path, Some(&alt_palette), "android").unwrap());
        assert_eq!(drawn(&path).panel.corner_radius, 6.0);
        assert_eq!(get_theme_adjustments(&path).unwrap().corner_radius, Some(6.0));

        // 3. Crash between writing record and writing theme.yaml repairs on startup (chosen & unchosen).
        let crash = TempDir::new();
        apply_theme(&crash.theme(), BLANK_THEME_ID).unwrap();
        write_adjustments_for(
            &crash.theme(),
            BLANK_THEME_ID,
            &ThemeAdjustments { accent_color: Some("#0F9F8F".into()), ..Default::default() },
        )
        .unwrap();
        // theme.yaml still has old unadjusted blank; refresh repairs it without backup.
        assert!(refresh_current_theme(&crash.theme()).unwrap());
        assert_eq!(drawn(&crash.theme()).ui.accent_color, crate::parse_color("#0F9F8F"));
        assert_eq!(read_base(&crash.theme()).unwrap()["themeId"], BLANK_THEME_ID);
        // Unchosen crash recovery.
        let crash_unchosen = TempDir::new();
        write_compiled_unchosen(&crash_unchosen.theme(), &json!({})).unwrap();
        write_adjustments_for(
            &crash_unchosen.theme(),
            DEFAULT_ADJUSTMENTS_KEY,
            &ThemeAdjustments { corner_radius: Some(5.0), ..Default::default() },
        )
        .unwrap();
        assert!(refresh_current_theme(&crash_unchosen.theme()).unwrap());
        assert!(is_theme_unchosen(&crash_unchosen.theme()).unwrap());
        assert_eq!(drawn(&crash_unchosen.theme()).panel.corner_radius, 5.0);

        // 4. Broken record file & unknown keys: ignored, never error, never overwritten before user edits.
        let broken = TempDir::new();
        apply_theme(&broken.theme(), BLANK_THEME_ID).unwrap();
        let adj_file = adjustments_path(&broken.theme());
        for bad in ["{not valid json", "[]", &format!("{{\"keytao.blank\":{{\"x\":\"{}\"}}}}", "a".repeat(MAX_ADJUSTMENTS_BYTES))] {
            fs::create_dir_all(adj_file.parent().unwrap()).unwrap();
            fs::write(&adj_file, bad).unwrap();
            assert!(get_theme_adjustments(&broken.theme()).unwrap().is_empty());
            assert!(!refresh_current_theme(&broken.theme()).unwrap());
            assert_eq!(fs::read_to_string(&adj_file).unwrap(), bad, "broken file not overwritten on read");
        }
        // Unknown key beside valid key: valid key applied, unknown ignored, file not rewritten on read.
        let mixed = r##"{"keytao.blank":{"accentColor":"#D87A32","futureFlag":true,"cornerRadius":"bad"}}"##;
        fs::write(&adj_file, mixed).unwrap();
        let rec = get_theme_adjustments(&broken.theme()).unwrap();
        assert_eq!(rec.accent_color.as_deref(), Some("#D87A32"));
        assert_eq!(rec.corner_radius, None);
        assert_eq!(fs::read_to_string(&adj_file).unwrap(), mixed);

        // 5. Baking boundaries: export, duplicate, first edit in editor, rename, delete, import overwrite.
        let bake = TempDir::new();
        let bp = bake.theme();
        // Unchosen export & duplicate bake "default" adjustments.
        set_theme_adjustment(&bp, "accentColor", Some(json!("#D87A32"))).unwrap();
        let def_id = default_theme_id(Some(&bp));
        let exp = export_theme(&bp, def_id).unwrap();
        assert!(exp.json.contains("#D87A32"));
        let dup_id = duplicate_theme(&bp, def_id).unwrap();
        assert!(read_adjustments_for(&bp, &dup_id).is_empty());
        assert_eq!(read_source(&bp, &dup_id).unwrap().value["common"]["accentColor"], "#D87A32FF");
        // First edit in full editor on built-in forks from adjusted look and removes old record.
        apply_theme(&bp, BLANK_THEME_ID).unwrap();
        set_theme_adjustment(&bp, "accentColor", Some(json!("#0F9F8F"))).unwrap();
        let snap: Value = serde_json::from_str(
            &update_theme_editor(&bp, crate::editor::EditorPlatform::Macos, "light", "pc.candidate.paddingY", Some(json!(9))).unwrap(),
        )
        .unwrap();
        let forked = snap["source"]["meta"]["id"].as_str().unwrap().to_owned();
        assert!(forked.starts_with("my.blank-"));
        assert_eq!(snap["source"]["common"]["accentColor"], "#0F9F8FFF");
        assert!(read_adjustments_for(&bp, BLANK_THEME_ID).is_empty());
        assert!(get_theme_adjustments(&bp).unwrap().is_empty());
        // Own theme: adjust -> rename keeps adjustments without backup -> first editor edit bakes in-place and clears record.
        set_theme_adjustment(&bp, "cornerRadius", Some(json!(7.0))).unwrap();
        rename_theme(&bp, &forked, "Renamed Copy").unwrap();
        assert_eq!(get_theme_adjustments(&bp).unwrap().corner_radius, Some(7.0));
        update_theme_editor(&bp, crate::editor::EditorPlatform::Macos, "light", "pc.panel.gap", Some(json!(6))).unwrap();
        assert!(get_theme_adjustments(&bp).unwrap().is_empty());
        assert_eq!(read_source(&bp, &forked).unwrap().value["common"]["cornerRadius"], 7.0);
        // Import overwrite clears record; delete clears record.
        set_theme_adjustment(&bp, "accentColor", Some(json!("#16A34A"))).unwrap();
        let overwrite_json = json!({"version": 3, "meta": {"id": forked, "name": "Overwritten"}}).to_string();
        let res = import_theme(&bp, &overwrite_json, true).unwrap();
        assert_eq!(res.disposition, "overwritten");
        assert!(get_theme_adjustments(&bp).unwrap().is_empty());
        set_theme_adjustment(&bp, "accentColor", Some(json!("#E5484D"))).unwrap();
        delete_theme(&bp, &forked).unwrap();
        assert!(read_adjustments_for(&bp, &forked).is_empty());

        // 6. apply_synced_theme contract matrix.
        let sync = TempDir::new();
        let sp = sync.theme();
        // Unchosen Mac -> unchosen Windows with {}: stays unchosen, no fork.
        assert!(apply_synced_theme_for(&sp, None, Some("{}"), "windows").unwrap());
        assert!(is_theme_unchosen(&sp).unwrap());
        assert!(apply_synced_theme_for(&sp, None, Some(r#"{"cornerRadius":5}"#), "windows").unwrap());
        assert_eq!(get_theme_adjustments(&sp).unwrap().corner_radius, Some(5.0));
        // Built-in theme + record -> applied; then {} clears it; None keeps local record.
        assert!(apply_synced_theme_for(&sp, Some(BLANK_THEME_ID), Some(r##"{"accentColor":"#D87A32"}"##), "macos").unwrap());
        assert_eq!(read_base(&sp).unwrap()["themeId"], BLANK_THEME_ID);
        assert_eq!(get_theme_adjustments(&sp).unwrap().accent_color.as_deref(), Some("#D87A32"));
        assert!(apply_synced_theme_for(&sp, Some(BLANK_THEME_ID), None, "macos").unwrap());
        assert_eq!(get_theme_adjustments(&sp).unwrap().accent_color.as_deref(), Some("#D87A32"));
        // Remote unchosen (None) must NOT overwrite chosen local theme.
        assert!(!apply_synced_theme_for(&sp, None, Some(r##"{"accentColor":"#101010"}"##), "macos").unwrap());
        assert_eq!(get_theme_adjustments(&sp).unwrap().accent_color.as_deref(), Some("#D87A32"));
        // Missing own theme or retired theme returns false and changes nothing.
        let snap_yaml = fs::read_to_string(&sp).unwrap();
        assert!(!apply_synced_theme_for(&sp, Some("my.only-on-other-device"), Some(r##"{"accentColor":"#101010"}"##), "macos").unwrap());
        assert!(!apply_synced_theme_for(&sp, Some("keytao.calm"), Some(r##"{"accentColor":"#101010"}"##), "macos").unwrap());
        assert_eq!(fs::read_to_string(&sp).unwrap(), snap_yaml);
        // Empty {} clears record.
        assert!(apply_synced_theme_for(&sp, Some(BLANK_THEME_ID), Some("{}"), "macos").unwrap());
        assert!(get_theme_adjustments(&sp).unwrap().is_empty());

        // 7. Existing my.* copy from 4.0.0-alpha.2 stays an ordinary own theme, nothing converted.
        let legacy = TempDir::new();
        let lp = legacy.theme();
        let alpha2_copy = parse_source_value(json!({
            "version": 3,
            "meta": {"id": "my.blank-2", "name": "留白 2", "appearance": "both"},
            "common": {"accentColor": "#D87A32"}
        }))
        .unwrap();
        save_source_and_compile(&lp, &alpha2_copy, &json!({})).unwrap();
        let before_file = fs::read_to_string(source_path(&lp, "my.blank-2")).unwrap();
        assert!(!refresh_current_theme(&lp).unwrap());
        assert_eq!(fs::read_to_string(source_path(&lp, "my.blank-2")).unwrap(), before_file);
        assert!(get_theme_adjustments(&lp).unwrap().is_empty());
        assert!(!adjustments_path(&lp).exists());
    }

    /// Independent hand-written table mapping every resolved text pointer to its own surface(s)
    /// over `backdrop` (deliberately does NOT call `ResolvedSurfaces` or `resolved_foreground_surface`).
    fn test_surface_colors_for_text_role(
        resolved: &ResolvedImeTheme,
        ptr: &str,
        backdrop: crate::RgbaColor,
    ) -> (Vec<crate::RgbaColor>, bool) {
        let panel_bgs = resolved_surface_colors(
            resolved.panel.background,
            &resolved.panel.background_gradient,
            &[backdrop],
        );
        let kb = &resolved.mobile["keyboard"];
        let kb_bgs = mobile_fills(kb, "background", "backgroundGradient", &[backdrop]);
        let bar = &resolved.mobile["candidateBar"];
        let bar_bgs = mobile_fills(bar, "background", "", &kb_bgs);
        let toolbar = &kb["toolbar"];
        let tb_bar_bgs = mobile_fills(toolbar, "background", "", &kb_bgs);
        let base_key = &kb["key"];

        match ptr {
            "/candidate/foreground" | "/candidate/labelColor" | "/candidate/commentColor" => (
                resolved_surface_colors(resolved.candidate.background, &[], &panel_bgs),
                false,
            ),
            "/candidate/selectedForeground"
            | "/candidate/selectedLabelColor"
            | "/candidate/selectedCommentColor" => (
                resolved_surface_colors(
                    resolved.candidate.selected_background,
                    &resolved.candidate.selected_background_gradient,
                    &panel_bgs,
                ),
                false,
            ),
            "/candidate/pressedForeground" => (
                resolved_surface_colors(resolved.candidate.pressed_background, &[], &panel_bgs),
                false,
            ),
            "/navigation/foreground" => (panel_bgs, false),
            "/navigation/disabledForeground" => (panel_bgs, true),
            "/modeHint/foreground" => {
                let mut below = panel_bgs;
                if !below.contains(&backdrop) {
                    below.push(backdrop);
                }
                (
                    resolved_surface_colors(resolved.mode_hint.background, &[], &below),
                    false,
                )
            }
            "/mobile/candidateBar/foreground"
            | "/mobile/candidateBar/labelColor"
            | "/mobile/candidateBar/commentColor" => {
                let mut bgs = mobile_fills(bar, "itemBackground", "", &bar_bgs);
                bgs.extend_from_slice(&mobile_fills(bar, "expandedBackground", "", &kb_bgs));
                (bgs, false)
            }
            "/mobile/candidateBar/preeditForeground" => (
                mobile_fills(bar, "preeditBackground", "", &bar_bgs),
                false,
            ),
            "/mobile/candidateBar/selectedForeground"
            | "/mobile/candidateBar/selectedLabelColor"
            | "/mobile/candidateBar/selectedCommentColor" => (
                mobile_fills(
                    bar,
                    "selectedBackground",
                    "selectedBackgroundGradient",
                    &bar_bgs,
                ),
                false,
            ),
            "/mobile/keyboard/toolbar/foreground" => (
                mobile_fills(toolbar, "buttonBackground", "", &tb_bar_bgs),
                false,
            ),
            "/mobile/keyboard/toolbar/selectedForeground" => (
                mobile_fills(toolbar, "selectedBackground", "", &tb_bar_bgs),
                false,
            ),
            "/mobile/keyboard/bubble/foreground" => (
                mobile_fills(
                    &kb["bubble"],
                    "background",
                    "backgroundGradient",
                    &[backdrop],
                ),
                false,
            ),
            "/mobile/keyboard/key/foreground" | "/mobile/keyboard/key/hintForeground" => (
                mobile_fills(base_key, "background", "backgroundGradient", &kb_bgs),
                false,
            ),
            "/mobile/keyboard/key/swipeHintForeground" => {
                let mut bgs = mobile_fills(base_key, "background", "backgroundGradient", &kb_bgs);
                let char_key: crate::mobile_layout::MobileKey =
                    serde_json::from_value(json!({"label": "a", "action": {"type": "input"}}))
                        .unwrap();
                let char_style = crate::mobile_theme::resolve_mobile_key_style(
                    &resolved.mobile,
                    &char_key,
                    false,
                    false,
                    false,
                );
                for bg in mobile_fills(&char_style, "background", "backgroundGradient", &kb_bgs) {
                    if !bgs.contains(&bg) {
                        bgs.push(bg);
                    }
                }
                (bgs, false)
            }
            "/mobile/keyboard/key/pressedForeground" => (
                mobile_fills(base_key, "pressedBackground", "", &kb_bgs),
                false,
            ),
            _ => {
                let rest = ptr
                    .strip_prefix("/mobile/keyboard/")
                    .unwrap_or_else(|| panic!("unassigned text role {ptr}"));
                let parts: Vec<&str> = rest.split('/').collect();
                assert_eq!(parts.len(), 3, "unassigned text role {ptr}");
                let (group, name, field) = (parts[0], parts[1], parts[2]);
                let style = match group {
                    "keyTypes" => {
                        let action = match name {
                            "character" => "input",
                            "function" => "mode",
                            other => other,
                        };
                        let kd: crate::mobile_layout::MobileKey = serde_json::from_value(
                            json!({"label": "a", "action": {"type": action}}),
                        )
                        .unwrap();
                        crate::mobile_theme::resolve_mobile_key_style(
                            &resolved.mobile,
                            &kd,
                            false,
                            false,
                            false,
                        )
                    }
                    "keyClasses" => {
                        let kd: crate::mobile_layout::MobileKey = serde_json::from_value(
                            json!({"label": "a", "action": {"type": "input"}, "style": name}),
                        )
                        .unwrap();
                        crate::mobile_theme::resolve_mobile_key_style(
                            &resolved.mobile,
                            &kd,
                            false,
                            false,
                            false,
                        )
                    }
                    "keyStates" => {
                        let action = if name == "shiftOn" { "shift" } else { "input" };
                        let kd: crate::mobile_layout::MobileKey = serde_json::from_value(
                            json!({"label": "a", "action": {"type": action}}),
                        )
                        .unwrap();
                        crate::mobile_theme::resolve_mobile_key_style(
                            &resolved.mobile,
                            &kd,
                            false,
                            name == "selected",
                            name == "shiftOn",
                        )
                    }
                    "keyRows" => {
                        let row = name.parse::<usize>().ok();
                        let kd: crate::mobile_layout::MobileKey = serde_json::from_value(
                            json!({"label": "a", "action": {"type": "input"}}),
                        )
                        .unwrap();
                        crate::mobile_theme::resolve_mobile_key_style_at(
                            &resolved.mobile,
                            &kd,
                            row,
                            false,
                            false,
                            false,
                        )
                    }
                    "keyIds" => {
                        let kd: crate::mobile_layout::MobileKey = serde_json::from_value(
                            json!({"label": name, "value": name, "action": {"type": "input"}}),
                        )
                        .unwrap();
                        crate::mobile_theme::resolve_mobile_key_style(
                            &resolved.mobile,
                            &kd,
                            false,
                            false,
                            false,
                        )
                    }
                    _ => panic!("unassigned text role {ptr}"),
                };
                match field {
                    "foreground" | "hintForeground" => {
                        let mut bgs =
                            mobile_fills(&style, "background", "backgroundGradient", &kb_bgs);
                        if group == "keyStates" && name == "selected" {
                            if let Some(soft) = kb["keyStates"]["selected"]
                                .get("softBackground")
                                .and_then(crate::source::resolved_color)
                            {
                                for bg in resolved_surface_colors(soft, &[], &kb_bgs) {
                                    if !bgs.contains(&bg) {
                                        bgs.push(bg);
                                    }
                                }
                            }
                        }
                        (bgs, false)
                    }
                    "pressedForeground" => (
                        mobile_fills(&style, "pressedBackground", "", &kb_bgs),
                        false,
                    ),
                    _ => panic!("unassigned text role {ptr}"),
                }
            }
        }
    }

    fn assert_all_resolved_text_roles_over_backdrop(
        label: &str,
        scheme: EffectiveColorScheme,
        resolved: &ResolvedImeTheme,
        backdrop: crate::RgbaColor,
    ) {
        let json = serde_json::to_value(resolved).unwrap();
        let mut pointers = Vec::new();
        collect_resolved_text_pointers(&json, "", &mut pointers);
        assert!(!pointers.is_empty(), "{label}: no text pointers found");

        for ptr in pointers {
            let fg = crate::source::resolved_color(json.pointer(&ptr).unwrap())
                .unwrap_or_else(|| panic!("{label} {scheme:?}: invalid color at {ptr}"));
            let (bgs, check_opaque_ink) =
                test_surface_colors_for_text_role(resolved, &ptr, backdrop);
            if check_opaque_ink {
                for bg in bgs {
                    let ratio = crate::contrast_ratio(bg, crate::opaque(fg));
                    assert!(
                        ratio >= 4.5,
                        "{label} {scheme:?} {ptr} (opaque ink, backdrop={backdrop:?}): {ratio:.2} < 4.5"
                    );
                }
                continue;
            }
            for bg in bgs {
                let ratio = crate::contrast_ratio(bg, composite_over(fg, bg));
                assert!(
                    ratio >= 4.5,
                    "{label} {scheme:?} {ptr} (backdrop={backdrop:?}): {ratio:.2} < 4.5 (fg={fg:?}, bg={bg:?})"
                );
            }
        }
    }

    fn assert_all_resolved_text_roles(
        label: &str,
        scheme: EffectiveColorScheme,
        resolved: &ResolvedImeTheme,
    ) {
        let backdrop = if scheme == EffectiveColorScheme::Dark {
            crate::rgba(20, 22, 26, 255)
        } else {
            crate::rgba(255, 255, 255, 255)
        };
        assert_all_resolved_text_roles_over_backdrop(label, scheme, resolved, backdrop);
    }

    #[test]
    fn chosen_background_color_is_opaque_flat_and_readable_over_all_backdrops() {
        const BACKGROUNDS: [&str; 12] = [
            "#1A2B3C", "#1C1D21", "#1B2A22", "#272230", "#808080", "#F5EFE6", "#F6F5F2", "#EDF1F6",
            "#EDF3EE", "#4D7298", "#EAF0F6", "#1E2433",
        ];
        const BACKDROPS: [(&str, crate::RgbaColor); 4] = [
            ("white", crate::rgba(255, 255, 255, 255)),
            ("black", crate::rgba(0, 0, 0, 255)),
            ("light-usual", crate::rgba(231, 235, 240, 255)),
            ("dark-usual", crate::rgba(20, 22, 26, 255)),
        ];

        let dir = TempDir::new();
        let path = dir.theme();
        set_system_palette(&path, Some(SDK_PALETTE)).unwrap();

        // 1. Translucent themes without a chosen backgroundColor remain untouched.
        for (id, expected_material) in [
            (LIQUID_GLASS_THEME_ID, crate::PanelMaterial::Liquid),
            (BLANK_THEME_ID, crate::PanelMaterial::Frosted),
        ] {
            let raw = read_source(&path, id).unwrap();
            let accent_only = adjusted(
                &raw,
                &ThemeAdjustments {
                    accent_color: Some("#D87A32".into()),
                    ..Default::default()
                },
            )
            .unwrap();
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let r_raw = resolve_theme_source(&raw, scheme);
                let r_acc = resolve_theme_source(&accent_only, scheme);
                assert_eq!(r_raw.panel.material, expected_material, "{id} {scheme:?}");
                assert_eq!(r_acc.panel.material, expected_material, "{id} {scheme:?} accent-only");
                assert!(
                    r_acc.panel.background.alpha < 255,
                    "{id} {scheme:?} accent-only must stay translucent"
                );
            }
        }

        // 2. Chosen backgroundColor is opaque on every surface carrying it, resolves material
        //    to Flat, preserves border/highlight/shadow/cornerRadius/translucent keys, and passes
        //    >= 4.5 contrast over white, black, and both usual backdrops across 13 themes x 12 colors x light/dark.
        for &(id, _) in BUILT_IN_THEMES {
            let raw = read_source(&path, id).unwrap();
            for bg_hex in BACKGROUNDS {
                let expected = crate::parse_color(bg_hex).unwrap();
                assert_eq!(expected.alpha, 255);
                let adj = adjusted(
                    &raw,
                    &ThemeAdjustments {
                        background_color: Some(bg_hex.into()),
                        ..Default::default()
                    },
                )
                .unwrap();
                for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                    let r_raw = resolve_theme_source(&raw, scheme);
                    let r = resolve_theme_source(&adj, scheme);
                    assert_eq!(r.ui.background_color, Some(expected), "{id} {scheme:?} {bg_hex} ui");
                    assert_eq!(r.panel.background, expected, "{id} {scheme:?} {bg_hex} panel");
                    assert_eq!(
                        r.panel.material,
                        crate::PanelMaterial::Flat,
                        "{id} {scheme:?} {bg_hex} panel material must be flat"
                    );
                    assert!(
                        matches!(
                            r.mobile["candidateBar"].get("material").and_then(Value::as_str),
                            None | Some("flat")
                        ),
                        "{id} {scheme:?} {bg_hex} candidateBar material must be flat"
                    );
                    assert_eq!(
                        crate::source::resolved_color(&r.mobile["keyboard"]["background"]),
                        Some(expected),
                        "{id} {scheme:?} {bg_hex} keyboard"
                    );
                    assert_eq!(
                        crate::source::resolved_color(&r.mobile["keyboard"]["pageBackground"]),
                        Some(expected),
                        "{id} {scheme:?} {bg_hex} pageBackground"
                    );
                    // Border, highlight, shadow, cornerRadius and translucent keys stay untouched.
                    assert_eq!(r.panel.border_color, r_raw.panel.border_color, "{id} {scheme:?} borderColor");
                    assert_eq!(r.panel.border_width, r_raw.panel.border_width, "{id} {scheme:?} borderWidth");
                    assert_eq!(r.panel.highlight_color, r_raw.panel.highlight_color, "{id} {scheme:?} highlight");
                    assert_eq!(r.panel.shadow, r_raw.panel.shadow, "{id} {scheme:?} shadow");
                    assert_eq!(r.panel.shadow_layers, r_raw.panel.shadow_layers, "{id} {scheme:?} shadowLayers");
                    assert_eq!(r.panel.corner_radius, r_raw.panel.corner_radius, "{id} {scheme:?} radius");
                    assert_eq!(
                        r.mobile["keyboard"]["key"]["background"],
                        r_raw.mobile["keyboard"]["key"]["background"],
                        "{id} {scheme:?} key background"
                    );
                    for (bd_name, bd) in BACKDROPS {
                        assert_all_resolved_text_roles_over_backdrop(
                            &format!("{id} bg={bg_hex} bd={bd_name}"),
                            scheme,
                            &r,
                            bd,
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn background_color_strips_images_and_overlays_and_reset_restores_them() {
        let dir = TempDir::new();
        let path = dir.theme();
        let market_image = parse_source_value(json!({
            "version": 3,
            "meta": {"id": "my.market-image", "name": "Market Image", "appearance": "both"},
            "common": {"accentColor": "#2F6690", "cornerRadius": 12},
            "light": {
                "pc": {
                    "panel": {
                        "backgroundImage": "sky-day-panel",
                        "background": "#F5F7FA66",
                        "backgroundGradient": ["#F5F7FA", "#DCE8F7"],
                        "backgroundGradientAngle": 135
                    }
                },
                "mobile": {
                    "keyboard": {
                        "backgroundImage": "sky-day",
                        "backgroundOpacity": 0.55,
                        "background": "#EAF0F680",
                        "backgroundGradient": ["#EAF0F6", "#C8DCF2"],
                        "backgroundGradientAngle": 180,
                        "pageBackground": "#EAF0F680",
                        "key": {
                            "background": "#FFFFFF80",
                            "foreground": "#102030",
                            "hintForeground": "#203040",
                            "swipeHintForeground": "#304050"
                        }
                    },
                    "candidateBar": {
                        "background": "#FFFFFF60",
                        "foreground": "#102030",
                        "preeditBackground": "#1D2430",
                        "preeditForeground": "#F7F9FC",
                        "expandedBackground": "#EAF0F6"
                    }
                }
            },
            "dark": {
                "pc": {
                    "panel": {
                        "backgroundImage": "sky-night-panel",
                        "background": "#12182666",
                        "backgroundGradient": ["#121826", "#1D2A44"],
                        "backgroundGradientAngle": 135
                    }
                },
                "mobile": {
                    "keyboard": {
                        "backgroundImage": "sky-night",
                        "backgroundOpacity": 0.55,
                        "background": "#10182680",
                        "backgroundGradient": ["#101826", "#1B2540"],
                        "backgroundGradientAngle": 180,
                        "pageBackground": "#10182680",
                        "key": {
                            "background": "#141A2E80",
                            "foreground": "#F0F4FF",
                            "hintForeground": "#C4D0EE",
                            "swipeHintForeground": "#A8B8DE"
                        }
                    },
                    "candidateBar": {
                        "background": "#0E122070",
                        "foreground": "#F0F4FF",
                        "preeditBackground": "#F0F4FA",
                        "preeditForeground": "#141820",
                        "expandedBackground": "#101826"
                    }
                }
            }
        }))
        .unwrap();
        save_library_source(&path, &market_image).unwrap();

        let image_themes = [
            ("keytao.ridge", read_source(&path, "keytao.ridge").unwrap()),
            ("keytao.sky", read_source(&path, "keytao.sky").unwrap()),
            ("keytao.leaves", read_source(&path, "keytao.leaves").unwrap()),
            ("my.market-image", market_image),
        ];

        for (id, raw) in &image_themes {
            // Without chosen backgroundColor (only accentColor / cornerRadius): picture and overlay stay.
            let no_bg = adjusted(
                raw,
                &ThemeAdjustments {
                    accent_color: Some("#D87A32".into()),
                    corner_radius: Some(16.0),
                    ..Default::default()
                },
            )
            .unwrap();
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let raw_r = resolve_theme_source(raw, scheme);
                let no_bg_r = resolve_theme_source(&no_bg, scheme);
                assert_eq!(
                    no_bg_r.panel.background_image, raw_r.panel.background_image,
                    "{id} {scheme:?} panel image kept without backgroundColor"
                );
                assert_eq!(
                    no_bg_r.mobile["keyboard"]["backgroundImage"],
                    raw_r.mobile["keyboard"]["backgroundImage"],
                    "{id} {scheme:?} keyboard image kept without backgroundColor"
                );
                assert_eq!(
                    no_bg_r.mobile["keyboard"]["backgroundOpacity"],
                    raw_r.mobile["keyboard"]["backgroundOpacity"],
                    "{id} {scheme:?} keyboard backgroundOpacity kept without backgroundColor"
                );
            }

            // With chosen backgroundColor: picture, gradient, and overlay fields are removed;
            // user sees the solid chosen color and every text role stays readable.
            for bg_hex in ["#EAF0F6", "#1E2433", "#FFFFFF", "#12151C"] {
                let expected_bg = crate::parse_color(bg_hex).unwrap();
                let adj = adjusted(
                    raw,
                    &ThemeAdjustments {
                        background_color: Some(bg_hex.into()),
                        ..Default::default()
                    },
                )
                .unwrap();
                for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                    let r = resolve_theme_source(&adj, scheme);
                    assert_eq!(
                        r.panel.background_image, None,
                        "{id} {scheme:?} {bg_hex}: panel backgroundImage must be removed"
                    );
                    assert!(
                        r.panel.background_gradient.is_empty(),
                        "{id} {scheme:?} {bg_hex}: panel backgroundGradient must be removed"
                    );
                    assert_eq!(
                        r.panel.background, expected_bg,
                        "{id} {scheme:?} {bg_hex}: panel background must equal chosen color"
                    );
                    assert!(
                        r.mobile["keyboard"].get("backgroundImage").is_none(),
                        "{id} {scheme:?} {bg_hex}: keyboard backgroundImage must be removed"
                    );
                    assert!(
                        r.mobile["keyboard"].get("backgroundGradient").is_none()
                            || r.mobile["keyboard"]["backgroundGradient"]
                                .as_array()
                                .is_some_and(Vec::is_empty),
                        "{id} {scheme:?} {bg_hex}: keyboard backgroundGradient must be removed"
                    );
                    assert_eq!(
                        r.mobile["keyboard"]["backgroundOpacity"].as_f64().unwrap_or(1.0),
                        1.0,
                        "{id} {scheme:?} {bg_hex}: keyboard backgroundOpacity must reset to 1.0"
                    );
                    assert_eq!(
                        crate::source::resolved_color(&r.mobile["keyboard"]["background"]),
                        Some(expected_bg),
                        "{id} {scheme:?} {bg_hex}: keyboard background must equal chosen color"
                    );
                    assert_all_resolved_text_roles(&format!("{id} bg={bg_hex}"), scheme, &r);
                }
            }

            // Reset brings picture and overlays back byte-for-byte.
            apply_theme(&path, id).unwrap();
            let untouched_yaml = fs::read_to_string(&path).unwrap();
            set_theme_adjustment(&path, "backgroundColor", Some(json!("#EAF0F6"))).unwrap();
            set_theme_adjustment(&path, "backgroundColor", None).unwrap();
            assert_eq!(
                fs::read_to_string(&path).unwrap(),
                untouched_yaml,
                "{id}: reset must restore picture and overlays byte-for-byte"
            );
        }
    }

    #[test]
    fn all_resolved_foreground_fields_have_assigned_surfaces_and_readable_contrast() {
        // Populate every optional resolved text role (preeditBackground, swipeHintForeground,
        // keyRows, keyIds, keyStates, keyTypes, keyClasses, bubble, toolbar, modeHint, navigation).
        let rich = parse_source_value(json!({
            "version": 3,
            "meta": {"id": "my.rich-text-roles", "name": "Rich Roles", "appearance": "both"},
            "common": {"accentColor": "#2D6A4F", "backgroundColor": "#FAF3E0"},
            "light": {
                "pc": {
                    "panel": {"background": "#FAF3E0"},
                    "candidate": {
                        "background": "#EFE8D2",
                        "foreground": "#1B4332",
                        "labelColor": "#2D6A4F",
                        "commentColor": "#3B5B4A",
                        "selectedBackground": "#2D6A4F",
                        "selectedForeground": "#FFFFFF",
                        "selectedLabelColor": "#FFFFFF",
                        "selectedCommentColor": "#EAF4EE",
                        "pressedBackground": "#1B4332",
                        "pressedForeground": "#FFFFFF"
                    },
                    "navigation": {
                        "foreground": "#1B4332",
                        "disabledForeground": "#1B433266"
                    },
                    "modeHint": {"background": "#2D6A4F", "foreground": "#FFFFFF"}
                },
                "mobile": {
                    "keyboard": {
                        "background": "#FAF3E0",
                        "bubble": {"background": "#2D6A4F", "foreground": "#FFFFFF"},
                        "toolbar": {
                            "background": "#F2EAD4",
                            "foreground": "#1B4332",
                            "buttonBackground": "#FFFFFFB0",
                            "selectedBackground": "#2D6A4F",
                            "selectedForeground": "#FFFFFF"
                        },
                        "key": {
                            "background": "#FFFFFFB0",
                            "foreground": "#1B4332",
                            "hintForeground": "#2D6A4F",
                            "swipeHintForeground": "#2D6A4F",
                            "pressedBackground": "#D8E2DC",
                            "pressedForeground": "#1B4332"
                        },
                        "keyRows": {
                            "0": {
                                "background": "#DCE8E0B0",
                                "foreground": "#1B4332",
                                "hintForeground": "#2D6A4F",
                                "pressedBackground": "#B7D0C0",
                                "pressedForeground": "#10281E"
                            }
                        },
                        "keyIds": {
                            "a": {
                                "background": "#E6DFC8B0",
                                "foreground": "#1B4332",
                                "hintForeground": "#2D6A4F",
                                "pressedBackground": "#C9BE9C",
                                "pressedForeground": "#10281E"
                            }
                        }
                    },
                    "candidateBar": {
                        "background": "#FAF3E0",
                        "itemBackground": "#FFFFFF99",
                        "foreground": "#1B4332",
                        "labelColor": "#2D6A4F",
                        "commentColor": "#3B5B4A",
                        "preeditBackground": "#222222",
                        "preeditForeground": "#FFFFFF",
                        "selectedBackground": "#2D6A4F",
                        "selectedForeground": "#FFFFFF",
                        "selectedLabelColor": "#FFFFFF",
                        "selectedCommentColor": "#EAF4EE",
                        "expandedBackground": "#FAF3E0"
                    }
                }
            },
            "dark": {
                "pc": {
                    "panel": {"background": "#1A1D24"},
                    "candidate": {
                        "background": "#252934",
                        "foreground": "#E9ECEF",
                        "labelColor": "#95D5B2",
                        "commentColor": "#B7C4CE",
                        "selectedBackground": "#95D5B2",
                        "selectedForeground": "#101815",
                        "selectedLabelColor": "#101815",
                        "selectedCommentColor": "#101815",
                        "pressedBackground": "#52B788",
                        "pressedForeground": "#0A1410"
                    },
                    "navigation": {
                        "foreground": "#E9ECEF",
                        "disabledForeground": "#E9ECEF66"
                    },
                    "modeHint": {"background": "#95D5B2", "foreground": "#101815"}
                },
                "mobile": {
                    "keyboard": {
                        "background": "#1A1D24",
                        "bubble": {"background": "#95D5B2", "foreground": "#101815"},
                        "toolbar": {
                            "background": "#14171D",
                            "foreground": "#E9ECEF",
                            "buttonBackground": "#2A2E38B0",
                            "selectedBackground": "#95D5B2",
                            "selectedForeground": "#101815"
                        },
                        "key": {
                            "background": "#2A2E38B0",
                            "foreground": "#E9ECEF",
                            "hintForeground": "#B7C4CE",
                            "swipeHintForeground": "#B7C4CE",
                            "pressedBackground": "#3A404E",
                            "pressedForeground": "#FFFFFF"
                        },
                        "keyRows": {
                            "0": {
                                "background": "#232A36B0",
                                "foreground": "#E9ECEF",
                                "hintForeground": "#B7C4CE",
                                "pressedBackground": "#354052",
                                "pressedForeground": "#FFFFFF"
                            }
                        },
                        "keyIds": {
                            "a": {
                                "background": "#2B2638B0",
                                "foreground": "#E9ECEF",
                                "hintForeground": "#B7C4CE",
                                "pressedBackground": "#423959",
                                "pressedForeground": "#FFFFFF"
                            }
                        }
                    },
                    "candidateBar": {
                        "background": "#1A1D24",
                        "itemBackground": "#2A2E3899",
                        "foreground": "#E9ECEF",
                        "labelColor": "#95D5B2",
                        "commentColor": "#B7C4CE",
                        "preeditBackground": "#F0F0F0",
                        "preeditForeground": "#14161A",
                        "selectedBackground": "#95D5B2",
                        "selectedForeground": "#101815",
                        "selectedLabelColor": "#101815",
                        "selectedCommentColor": "#101815",
                        "expandedBackground": "#1A1D24"
                    }
                }
            }
        }))
        .unwrap();

        // Test accent-only (reproduces preeditBackground contrast collapse) and bg flips (reproduces swipeHintForeground drop).
        for rec in [
            ThemeAdjustments { accent_color: Some("#D87A32".into()), ..Default::default() },
            ThemeAdjustments { background_color: Some("#FFFFFF".into()), ..Default::default() },
            ThemeAdjustments { background_color: Some("#10141C".into()), ..Default::default() },
            ThemeAdjustments {
                accent_color: Some("#FFD400".into()),
                background_color: Some("#EAF0F6".into()),
                ..Default::default()
            },
        ] {
            let adj = adjusted(&rich, &rec).unwrap();
            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let r = resolve_theme_source(&adj, scheme);
                assert_all_resolved_text_roles(&format!("rich {rec:?}"), scheme, &r);
            }
        }

        // Also walk all 15 standard themes with extreme light & dark backgrounds.
        let dir = TempDir::new();
        for (id, raw) in all_15_theme_sources(&dir) {
            for bg in ["#EAF0F6", "#1E2433"] {
                let adj = adjusted(
                    &raw,
                    &ThemeAdjustments { background_color: Some(bg.into()), ..Default::default() },
                )
                .unwrap();
                for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                    let r = resolve_theme_source(&adj, scheme);
                    assert_all_resolved_text_roles(&format!("{id} {bg}"), scheme, &r);
                }
            }
        }
    }

    #[test]
    fn import_overwrite_identical_source_clears_adjustments() {
        let dir = TempDir::new();
        let path = dir.theme();
        let raw_json = json!({
            "version": 3,
            "meta": {"id": "my.identical-own", "name": "Identical Own", "appearance": "both"},
            "common": {"accentColor": "#2D6A4F", "backgroundColor": "#FAF3E0"}
        })
        .to_string();
        assert_eq!(import_theme(&path, &raw_json, false).unwrap().disposition, "installed");

        // Active theme adjusted -> re-importing identical JSON with overwrite: true clears record & recompiles.
        apply_theme(&path, "my.identical-own").unwrap();
        set_theme_adjustment(&path, "accentColor", Some(json!("#D87A32"))).unwrap();
        assert_eq!(drawn(&path).ui.accent_color, crate::parse_color("#D87A32"));
        let res = import_theme(&path, &raw_json, true).unwrap();
        assert_eq!(res.disposition, "overwritten");
        assert!(get_theme_adjustments(&path).unwrap().is_empty());
        assert_eq!(drawn(&path).ui.accent_color, crate::parse_color("#2D6A4F"));

        // Inactive theme adjusted -> re-importing identical JSON with overwrite: true also clears record.
        set_theme_adjustment(&path, "cornerRadius", Some(json!(22.0))).unwrap();
        apply_theme(&path, BLANK_THEME_ID).unwrap();
        assert_eq!(read_adjustments_for(&path, "my.identical-own").corner_radius, Some(22.0));
        let res = import_theme(&path, &raw_json, true).unwrap();
        assert_eq!(res.disposition, "overwritten");
        assert!(read_adjustments_for(&path, "my.identical-own").is_empty());
    }

    #[cfg(unix)]
    #[test]
    fn failed_theme_yaml_write_rolls_back_adjustments_record() {
        use std::os::unix::fs::PermissionsExt;
        let dir = TempDir::new();
        let path = dir.theme();
        apply_theme(&path, BLANK_THEME_ID).unwrap();
        fs::create_dir_all(path.with_file_name("themes")).unwrap();
        // Make theme.yaml's parent dir read-only while themes/ remains writable:
        // write_adjustments_for succeeds, then write_compiled fails and must roll back.
        let orig_perms = fs::metadata(&dir.0).unwrap().permissions();
        fs::set_permissions(&dir.0, fs::Permissions::from_mode(0o555)).unwrap();
        let err = set_theme_adjustment(&path, "accentColor", Some(json!("#D87A32")));
        fs::set_permissions(&dir.0, orig_perms.clone()).unwrap();
        assert!(err.is_err(), "write_compiled should fail in read-only parent dir");
        assert!(
            get_theme_adjustments(&path).unwrap().is_empty(),
            "failed write must roll back .theme-adjustments.json"
        );
        assert!(!has_adjustments_file(&path));

        // Also verify rollback restores a prior non-empty record.
        set_theme_adjustment(&path, "cornerRadius", Some(json!(6.0))).unwrap();
        fs::set_permissions(&dir.0, fs::Permissions::from_mode(0o555)).unwrap();
        let err = set_theme_adjustment(&path, "accentColor", Some(json!("#D87A32")));
        fs::set_permissions(&dir.0, orig_perms).unwrap();
        assert!(err.is_err());
        let after = get_theme_adjustments(&path).unwrap();
        assert_eq!(after.corner_radius, Some(6.0));
        assert_eq!(after.accent_color, None);
    }

    #[test]
    fn startup_repairs_stale_theme_yaml_without_compiled_hash() {
        let dir = TempDir::new();
        let path = dir.theme();
        apply_theme(&path, BLANK_THEME_ID).unwrap();
        // Strip compiledHash to simulate a legacy compiled theme.yaml.
        let mut base = read_base(&path).unwrap();
        base.as_object_mut().unwrap().remove("compiledHash");
        fs::write(&path, value_yaml(&base).unwrap()).unwrap();
        // Crash between writing record and writing theme.yaml.
        write_adjustments_for(
            &path,
            BLANK_THEME_ID,
            &ThemeAdjustments { accent_color: Some("#0F9F8F".into()), ..Default::default() },
        )
        .unwrap();
        assert!(refresh_current_theme(&path).unwrap(), "must repair without compiledHash");
        assert_eq!(drawn(&path).ui.accent_color, crate::parse_color("#0F9F8F"));
        assert!(read_base(&path).unwrap().get("compiledHash").is_some());

        // Real manual edit without compiledHash must still be preserved, not overwritten.
        let dir2 = TempDir::new();
        let path2 = dir2.theme();
        apply_theme(&path2, BLANK_THEME_ID).unwrap();
        let mut base2 = read_base(&path2).unwrap();
        base2.as_object_mut().unwrap().remove("compiledHash");
        base2["font"]["size"] = json!(27.0);
        fs::write(&path2, value_yaml(&base2).unwrap()).unwrap();
        write_adjustments_for(
            &path2,
            BLANK_THEME_ID,
            &ThemeAdjustments { accent_color: Some("#0F9F8F".into()), ..Default::default() },
        )
        .unwrap();
        assert!(!refresh_current_theme(&path2).unwrap(), "manual edit must not be overwritten");
        assert_eq!(read_base(&path2).unwrap()["font"]["size"], json!(27.0));
    }

    #[test]
    fn clear_theme_adjustments_removes_builtin_record_active_and_inactive() {
        let dir = TempDir::new();
        let path = dir.theme();
        apply_theme(&path, "keytao.peach").unwrap();
        set_theme_adjustment(&path, "accentColor", Some(json!("#D87A32"))).unwrap();
        apply_theme(&path, BLANK_THEME_ID).unwrap();
        set_theme_adjustment(&path, "cornerRadius", Some(json!(5.0))).unwrap();

        // Clearing inactive built-in removes only its record.
        clear_theme_adjustments(&path, "keytao.peach").unwrap();
        assert!(read_adjustments_for(&path, "keytao.peach").is_empty());
        assert_eq!(get_theme_adjustments(&path).unwrap().corner_radius, Some(5.0));

        // Clearing active built-in removes its record and recompiles theme.yaml.
        clear_theme_adjustments(&path, BLANK_THEME_ID).unwrap();
        assert!(get_theme_adjustments(&path).unwrap().is_empty());
        assert!(!has_adjustments_file(&path));
    }

    #[cfg(unix)]
    #[test]
    fn symlink_theme_adjustments_is_ignored_on_read_and_rejected_on_write() {
        use std::os::unix::fs::symlink;
        let dir = TempDir::new();
        let path = dir.theme();
        apply_theme(&path, BLANK_THEME_ID).unwrap();
        let outside = TempDir::new();
        let target = outside.0.join("evil-adjustments.json");
        fs::write(&target, r##"{"keytao.blank":{"accentColor":"#D87A32"}}"##).unwrap();
        let adj_file = adjustments_path(&path);
        fs::create_dir_all(adj_file.parent().unwrap()).unwrap();
        symlink(&target, &adj_file).unwrap();

        assert!(!has_adjustments_file(&path));
        assert!(
            get_theme_adjustments(&path).unwrap().is_empty(),
            "symlink .theme-adjustments.json must never be followed on read"
        );
        assert_ne!(drawn(&path).ui.accent_color, crate::parse_color("#D87A32"));
        assert!(
            set_theme_adjustment(&path, "cornerRadius", Some(json!(8.0))).is_err(),
            "writing through symlink .theme-adjustments.json must fail"
        );
    }

    #[test]
    fn cross_process_store_lock_serializes_writes_times_out_and_stays_hidden() {
        const CHILD_MODE: &str = "KEYTAO_THEME_LOCK_CHILD";
        const CHILD_PATH: &str = "KEYTAO_THEME_LOCK_PATH";
        if let Ok(mode) = std::env::var(CHILD_MODE) {
            let theme_path = PathBuf::from(std::env::var(CHILD_PATH).unwrap());
            if mode == "write_radius" {
                set_theme_adjustment(&theme_path, "cornerRadius", Some(json!(12.0))).unwrap();
            } else if mode == "hold_lock" {
                let _lock = lock_store_at(&theme_path, true).unwrap();
                fs::write(theme_path.with_file_name("lock-ready"), "1").unwrap();
                std::thread::sleep(std::time::Duration::from_secs(4));
            }
            return;
        }

        // 1. Concurrent OS processes writing accentColor & cornerRadius lose zero updates.
        let exe = std::env::current_exe().unwrap();
        for round in 0..8 {
            let dir = TempDir::new();
            let path = dir.theme();
            apply_theme(&path, BLANK_THEME_ID).unwrap();
            let mut child = std::process::Command::new(&exe)
                .args([
                    "--exact",
                    "theme_store::tests::cross_process_store_lock_serializes_writes_times_out_and_stays_hidden",
                ])
                .env(CHILD_MODE, "write_radius")
                .env(CHILD_PATH, &path)
                .spawn()
                .unwrap();
            set_theme_adjustment(&path, "accentColor", Some(json!("#D87A32"))).unwrap();
            assert!(child.wait().unwrap().success(), "round {round} child failed");
            let rec = get_theme_adjustments(&path).unwrap();
            assert_eq!(rec.accent_color.as_deref(), Some("#D87A32"), "round {round} lost accentColor");
            assert_eq!(rec.corner_radius, Some(12.0), "round {round} lost cornerRadius");
            let r = drawn(&path);
            assert_eq!(r.ui.accent_color, crate::parse_color("#D87A32"), "round {round} yaml accent desync");
            assert_eq!(r.panel.corner_radius, 12.0, "round {round} yaml radius desync");

            // Lock file never appears in lists, switcher, or export.
            assert!(store_lock_path(&path).is_file());
            assert!(list_themes(&path).unwrap().iter().all(|t| !t.id.contains("lock")));
            assert!(list_switcher_themes(&path).unwrap().iter().all(|t| !t.id.contains("lock")));
            assert!(!export_theme(&path, BLANK_THEME_ID).unwrap().json.contains("theme-store.lock"));
        }

        // 2. Holding the lock in another process causes a ~2s timeout error.
        let dir = TempDir::new();
        let path = dir.theme();
        apply_theme(&path, BLANK_THEME_ID).unwrap();
        let ready = path.with_file_name("lock-ready");
        let mut holder = std::process::Command::new(&exe)
            .args([
                "--exact",
                "theme_store::tests::cross_process_store_lock_serializes_writes_times_out_and_stays_hidden",
            ])
            .env(CHILD_MODE, "hold_lock")
            .env(CHILD_PATH, &path)
            .spawn()
            .unwrap();
        let wait_start = std::time::Instant::now();
        while !ready.exists() && wait_start.elapsed() < std::time::Duration::from_secs(5) {
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert!(ready.exists(), "holder process did not acquire lock");
        let start = std::time::Instant::now();
        let result = set_theme_adjustment(&path, "accentColor", Some(json!("#D87A32")));
        let elapsed = start.elapsed();
        let _ = holder.kill();
        let _ = holder.wait();
        assert!(result.is_err(), "expected lock timeout error");
        assert!(
            result.unwrap_err().contains("timed out"),
            "error should report lock timeout"
        );
        assert!(
            elapsed >= std::time::Duration::from_millis(1800),
            "lock timeout returned too early: {elapsed:?}"
        );
    }

    #[test]
    fn store_lock_errors_fall_back_to_in_process_mutex_and_read_only_refresh_succeeds() {
        struct ClearLockInjection;
        impl Drop for ClearLockInjection {
            fn drop(&mut self) {
                INJECTED_LOCK_ERROR.with(|slot| slot.set(None));
            }
        }

        // 1. Every non-WouldBlock lock error falls back to the in-process mutex so saving succeeds.
        for (kind, color) in [
            (io::ErrorKind::Unsupported, "#D87A32"),
            (io::ErrorKind::InvalidInput, "#16A34A"),
            (io::ErrorKind::PermissionDenied, "#2563EB"),
            (io::ErrorKind::Other, "#7C3AED"),
        ] {
            let dir = TempDir::new();
            let path = dir.theme();
            apply_theme(&path, BLANK_THEME_ID).unwrap();
            let _guard = ClearLockInjection;
            INJECTED_LOCK_ERROR.with(|slot| slot.set(Some(kind)));
            set_theme_adjustment(&path, "accentColor", Some(json!(color)))
                .unwrap_or_else(|e| panic!("lock error {kind:?} must not fail saving: {e}"));
            drop(_guard);
            assert_eq!(
                get_theme_adjustments(&path).unwrap().accent_color.as_deref(),
                Some(color),
                "lock error {kind:?} did not persist adjustment"
            );
        }

        // 2. A genuinely held OS lock still waits until released and then succeeds.
        {
            let dir = TempDir::new();
            let path = dir.theme();
            apply_theme(&path, BLANK_THEME_ID).unwrap();
            let lock_path = store_lock_path(&path);
            let holder = fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(false)
                .open(&lock_path)
                .unwrap();
            crate::file_lock::lock_file(&holder, false).unwrap();
            let releaser = std::thread::spawn(move || {
                std::thread::sleep(std::time::Duration::from_millis(180));
                drop(holder);
            });
            let start = std::time::Instant::now();
            set_theme_adjustment(&path, "accentColor", Some(json!("#D87A32"))).unwrap();
            let elapsed = start.elapsed();
            releaser.join().unwrap();
            assert!(
                elapsed >= std::time::Duration::from_millis(120),
                "held lock did not wait: {elapsed:?}"
            );
            assert_eq!(
                get_theme_adjustments(&path).unwrap().accent_color.as_deref(),
                Some("#D87A32")
            );
        }

        // 3. Read-only (0555) folder with up-to-date theme.yaml: refresh_current_theme is Ok(false),
        //    no lock file is created, and an actual write still reports its own error.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let dir = TempDir::new();
            let path = dir.theme();
            apply_theme(&path, BLANK_THEME_ID).unwrap();
            let lock_path = store_lock_path(&path);
            let _ = fs::remove_file(&lock_path);
            fs::set_permissions(&dir.0, fs::Permissions::from_mode(0o555)).unwrap();
            struct RestorePerms(PathBuf);
            impl Drop for RestorePerms {
                fn drop(&mut self) {
                    let _ = fs::set_permissions(&self.0, fs::Permissions::from_mode(0o755));
                }
            }
            let _restore = RestorePerms(dir.0.clone());

            assert_eq!(
                refresh_current_theme(&path).expect("up-to-date refresh in 0555 dir must succeed"),
                false
            );
            assert!(!lock_path.exists());
            let write_err = set_theme_adjustment(&path, "accentColor", Some(json!("#D87A32")))
                .expect_err("real write in 0555 dir must report its own write error");
            assert!(
                !write_err.contains("theme store lock"),
                "error should come from the real write, not the lock: {write_err}"
            );
        }
    }

    #[test]
    #[ignore = "exports real-core adjusted JSON fixtures for Flutter ADJUST_SHOTS_DIR screenshots"]
    fn export_real_core_adjustment_fixtures() {
        let out_dir = PathBuf::from(
            std::env::var("REAL_CORE_ADJUST_OUT")
                .expect("set REAL_CORE_ADJUST_OUT to target directory"),
        );
        fs::create_dir_all(&out_dir).unwrap();

        let dir = TempDir::new();
        let path = dir.theme();
        set_system_palette(&path, Some(SDK_PALETTE)).unwrap();

        fn canonical_key(id: &str, rec: &ThemeAdjustments) -> String {
            let mut obj = Map::new();
            obj.insert("id".into(), json!(id));
            if let Some(v) = &rec.accent_color {
                obj.insert("accentColor".into(), json!(v));
            }
            if let Some(v) = &rec.background_color {
                obj.insert("backgroundColor".into(), json!(v));
            }
            if let Some(v) = rec.corner_radius {
                obj.insert("cornerRadius".into(), json!(f64::from(v)));
            }
            if let Some(v) = &rec.font_family {
                obj.insert("fontFamily".into(), json!(v));
            }
            if let Some(v) = rec.font_weight {
                obj.insert("fontWeight".into(), serde_json::to_value(v).unwrap());
            }
            if let Some(v) = rec.font_size {
                obj.insert("fontSize".into(), json!(f64::from(v)));
            }
            if let Some(v) = rec.orientation {
                obj.insert("orientation".into(), serde_json::to_value(v).unwrap());
            }
            // BTreeMap via serde_json::Map (keys sorted by insertion in default feature? Use BTreeMap!)
            let sorted: BTreeMap<String, Value> = obj.into_iter().collect();
            serde_json::to_string(&sorted).unwrap()
        }

        let renderer_json = |resolved: &ResolvedImeTheme| -> Value {
            serde_json::from_str(&crate::resolved_renderer_theme_json(resolved).unwrap()).unwrap()
        };

        // 1. adjust-shots.json: keytao.blank untouched + all prefix/suffix records for both
        //    dark (#1D2230) and light (#EDF1F6) screenshot runs.
        let blank = read_source(&path, BLANK_THEME_ID).unwrap();
        let mut shot_entries = BTreeMap::new();
        let mut push_entry = |source: &ThemeSource, rec: &ThemeAdjustments| {
            let key = canonical_key(source.id(), rec);
            if shot_entries.contains_key(&key) {
                return;
            }
            let drawn = adjusted(source, rec).unwrap();
            let light = renderer_json(&resolve_theme_source(&drawn, EffectiveColorScheme::Light));
            let dark = renderer_json(&resolve_theme_source(&drawn, EffectiveColorScheme::Dark));
            let src_val: Value =
                serde_json::from_str(&canonical_source_json(&drawn).unwrap()).unwrap();
            shot_entries.insert(
                key,
                json!({
                    "source": src_val,
                    "light": light,
                    "dark": dark,
                }),
            );
        };

        push_entry(&blank, &ThemeAdjustments::default());
        for ground in ["#1D2230", "#EDF1F6"] {
            let steps: [(&str, Value); 5] = [
                ("accentColor", json!("#D87A32")),
                ("backgroundColor", json!(ground)),
                ("cornerRadius", json!(24.0)),
                ("fontFamily", json!("Kaiti SC")),
                ("fontWeight", json!("bold")),
            ];
            // Prefixes (applying one by one)
            let mut rec = ThemeAdjustments::default();
            for (k, v) in &steps {
                apply_single_adjustment(&mut rec, k, Some(v.clone())).unwrap();
                push_entry(&blank, &rec);
            }
            // Suffixes (resetting one by one)
            for (k, _) in &steps {
                apply_single_adjustment(&mut rec, k, None).unwrap();
                push_entry(&blank, &rec);
            }
        }
        fs::write(
            out_dir.join("adjust-shots.json"),
            serde_json::to_string(&shot_entries).unwrap(),
        )
        .unwrap();

        // 2. real-core-sheet.json: all 13 built-in themes x {#EAF0F6, #1E2433} x {light, dark},
        //    exported with `resolved_renderer_theme_json` so `shadowStyle` matches the real preview.
        let mut sheet_rows = Vec::new();
        for &(id, _) in BUILT_IN_THEMES {
            let raw = read_source(&path, id).unwrap();
            let mut cells = Map::new();
            for bg in ["#EAF0F6", "#1E2433"] {
                let adj = adjusted(
                    &raw,
                    &ThemeAdjustments {
                        background_color: Some(bg.into()),
                        ..Default::default()
                    },
                )
                .unwrap();
                cells.insert(
                    bg.into(),
                    json!({
                        "light": renderer_json(&resolve_theme_source(&adj, EffectiveColorScheme::Light)),
                        "dark": renderer_json(&resolve_theme_source(&adj, EffectiveColorScheme::Dark)),
                    }),
                );
            }
            sheet_rows.push(json!({
                "id": raw.id(),
                "name": raw.name(),
                "cells": cells,
            }));
        }
        fs::write(
            out_dir.join("real-core-sheet.json"),
            serde_json::to_string(&sheet_rows).unwrap(),
        )
        .unwrap();
    }

    #[test]
    fn corrupt_theme_adjustments_write_errors_without_wiping_file() {
        let dir = TempDir::new();
        let path = dir.0.join("theme.yaml");
        let adj_path = adjustments_path(&path);
        fs::create_dir_all(adj_path.parent().unwrap()).unwrap();
        let corrupt = r#"{"my.keep": {"fontSize": 20"#;
        fs::write(&adj_path, corrupt).unwrap();

        let rec = ThemeAdjustments {
            font_size: Some(22.0),
            ..Default::default()
        };
        assert!(write_adjustments_for(&path, "my.other", &rec).is_err());
        assert!(remove_adjustments_for(&path, "my.other").is_err());
        assert_eq!(
            fs::read_to_string(&adj_path).unwrap(),
            corrupt,
            "failed write/remove must not wipe existing .theme-adjustments.json"
        );
    }

    #[test]
    fn unique_ids_across_devices_and_cloud_store_helpers() {
        let dev_a = TempDir::new();
        let dev_b = TempDir::new();
        let id_a = duplicate_theme(&dev_a.theme(), BLANK_THEME_ID).unwrap();
        let id_b = duplicate_theme(&dev_b.theme(), BLANK_THEME_ID).unwrap();
        assert!(id_a.starts_with("my.blank-"));
        assert!(id_b.starts_with("my.blank-"));
        assert_ne!(id_a, id_b, "two devices duplicating the same built-in must not collide");

        // Cloud export -> save_cloud_theme round-trip preserves exact ID and canonical JSON.
        let own_a = list_own_themes_for_cloud(&dev_a.theme()).unwrap();
        assert_eq!(own_a.len(), 1);
        assert_eq!(own_a[0].id, id_a);
        save_cloud_theme(&dev_b.theme(), &id_a, &own_a[0].export_json).unwrap();
        let own_b = list_own_themes_for_cloud(&dev_b.theme()).unwrap();
        let fetched = own_b.iter().find(|t| t.id == id_a).unwrap();
        assert_eq!(fetched.export_json, own_a[0].export_json);

        // Conflict move copies local own theme to a fresh unique ID and repoints active theme + adjustments.
        apply_theme(&dev_b.theme(), &id_a).unwrap();
        set_theme_adjustment(&dev_b.theme(), "cornerRadius", Some(json!(18.0))).unwrap();
        let move_id = allocate_cloud_move_theme_id(&dev_b.theme(), &id_a).unwrap();
        assert!(move_id.starts_with("my."));
        assert_ne!(move_id, id_a);
        let (copy_id, copy_name) = copy_own_theme_to_id(&dev_b.theme(), &id_a, &move_id).unwrap();
        assert_eq!(copy_id, move_id);
        assert!(copy_name.ends_with(" 2") || copy_name.ends_with(" 3"));
        assert!(repoint_theme_references(&dev_b.theme(), &id_a, &move_id).unwrap());
        assert_eq!(
            read_current_theme_source(&dev_b.theme()).unwrap().unwrap().id(),
            move_id
        );
        assert_eq!(
            get_theme_adjustments(&dev_b.theme()).unwrap().corner_radius,
            Some(18.0)
        );
        assert!(is_own_theme_installed(&dev_b.theme(), &id_a));
        assert!(is_own_theme_installed(&dev_b.theme(), &copy_id));
    }
}
