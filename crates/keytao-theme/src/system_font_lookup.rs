//! Per-platform targeted system font lookup without enumerating all system fonts.
//!
//! Each platform uses its safest, fastest lookup strategy:
//! - macOS / iOS: CoreText descriptor matching (`kCTFontFamilyNameAttribute`)
//! - Windows: DirectWrite system font collection (`FindFamilyName`) + `WIN32_FAMILY_NAME`
//!   fallback via `IDWriteFontSet`
//! - Linux & Android: atomically persisted header-only `cached_scan` validated by
//!   directory stamps and OS/build fingerprint (non-blocking on Android keyboard UI thread)

use super::ResolvedFontFace;

/// Guaranteed platform families that require no system lookup at all.
/// Kept strictly to fonts shipped on every installation of the target OS.
pub(super) fn always_installed_family(choice: &str) -> Option<&'static str> {
    #[cfg(target_os = "macos")]
    const ALWAYS: &[&str] = &[
        "PingFang SC",
        "苹方-简",
        "Hiragino Sans GB",
        "Menlo",
        "Helvetica",
        "Helvetica Neue",
        "Courier",
    ];
    #[cfg(target_os = "ios")]
    const ALWAYS: &[&str] = &[
        "PingFang SC",
        "苹方-简",
        "Hiragino Sans",
        "Menlo",
        "Helvetica",
        "Helvetica Neue",
        "Courier",
    ];
    #[cfg(target_os = "windows")]
    const ALWAYS: &[&str] = &["Segoe UI", "Consolas", "Courier New", "Arial", "Tahoma"];
    #[cfg(not(any(target_os = "macos", target_os = "ios", target_os = "windows")))]
    const ALWAYS: &[&str] = &[];

    ALWAYS
        .iter()
        .copied()
        .find(|family| family.eq_ignore_ascii_case(choice))
}

/// Per-resolution lookup state so Windows `checkForUpdates` runs at most once
/// per theme resolution and only after a miss.
pub(super) struct LookupSession {
    #[cfg(target_os = "windows")]
    windows_refresh_budget: bool,
}

impl LookupSession {
    pub(super) fn new() -> Self {
        Self {
            #[cfg(target_os = "windows")]
            windows_refresh_budget: true,
        }
    }
}

/// Look up a single system font family using the platform's targeted query.
pub(super) fn find_system_face(
    choice: &str,
    session: &mut LookupSession,
) -> Option<ResolvedFontFace> {
    if let Some(canonical) = always_installed_family(choice) {
        return Some(ResolvedFontFace {
            family: canonical.to_owned(),
            file: None,
            index: 0,
        });
    }
    find_system_face_uncached(choice, session)
}

/// Bypass the `always_installed_family` shortcut (used by tests that compare
/// the OS query directly against a full `fontdb` scan).
pub(super) fn find_system_face_uncached(
    choice: &str,
    _session: &mut LookupSession,
) -> Option<ResolvedFontFace> {
    #[cfg(any(target_os = "macos", target_os = "ios"))]
    {
        return apple::find_family(choice).map(|family| ResolvedFontFace {
            family,
            file: None,
            index: 0,
        });
    }
    #[cfg(target_os = "windows")]
    {
        return windows_dwrite::find_family(choice, &mut _session.windows_refresh_budget).map(
            |family| ResolvedFontFace {
                family,
                file: None,
                index: 0,
            },
        );
    }
    #[cfg(target_os = "linux")]
    {
        return cached_scan::find_linux_family(choice).map(|family| ResolvedFontFace {
            family,
            file: None,
            index: 0,
        });
    }
    #[cfg(target_os = "android")]
    {
        return cached_scan::find_android_face(choice);
    }
    #[cfg(not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "windows",
        target_os = "linux",
        target_os = "android"
    )))]
    {
        return cached_scan::find_family_in_dirs(choice, &[], None).map(|family| {
            ResolvedFontFace {
                family,
                file: None,
                index: 0,
            }
        });
    }
}

/// CSS Fonts Level 3 style/stretch/weight matching, identical to `fontdb`'s
/// `find_best_match` so the Windows DirectWrite face picker selects the exact
/// same face and weight as `fontdb::Database::query`.
#[cfg(any(target_os = "windows", test))]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum FaceStyle {
    Normal,
    Oblique,
    Italic,
}

#[cfg(any(target_os = "windows", test))]
#[derive(Clone, Copy, Debug)]
pub(super) struct FaceDescriptor {
    pub stretch: u16,
    pub style: FaceStyle,
    pub weight: u16,
}

#[cfg(any(target_os = "windows", test))]
pub(super) fn select_best_face(
    candidates: &[FaceDescriptor],
    wanted_weight: u16,
    wanted_stretch: u16,
    wanted_style: FaceStyle,
) -> Option<usize> {
    if candidates.is_empty() {
        return None;
    }
    let mut matching: Vec<usize> = (0..candidates.len()).collect();

    // Step 4a: font-stretch (1..=9, Normal = 5)
    let matching_stretch = if matching
        .iter()
        .any(|&i| candidates[i].stretch == wanted_stretch)
    {
        wanted_stretch
    } else if wanted_stretch <= 5 {
        matching
            .iter()
            .filter(|&&i| candidates[i].stretch < wanted_stretch)
            .min_by_key(|&&i| wanted_stretch - candidates[i].stretch)
            .map(|&i| candidates[i].stretch)
            .or_else(|| {
                matching
                    .iter()
                    .min_by_key(|&&i| candidates[i].stretch - wanted_stretch)
                    .map(|&i| candidates[i].stretch)
            })?
    } else {
        matching
            .iter()
            .filter(|&&i| candidates[i].stretch > wanted_stretch)
            .min_by_key(|&&i| candidates[i].stretch - wanted_stretch)
            .map(|&i| candidates[i].stretch)
            .or_else(|| {
                matching
                    .iter()
                    .min_by_key(|&&i| wanted_stretch - candidates[i].stretch)
                    .map(|&i| candidates[i].stretch)
            })?
    };
    matching.retain(|&i| candidates[i].stretch == matching_stretch);

    // Step 4b: font-style
    let style_order = match wanted_style {
        FaceStyle::Italic => [FaceStyle::Italic, FaceStyle::Oblique, FaceStyle::Normal],
        FaceStyle::Oblique => [FaceStyle::Oblique, FaceStyle::Italic, FaceStyle::Normal],
        FaceStyle::Normal => [FaceStyle::Normal, FaceStyle::Oblique, FaceStyle::Italic],
    };
    let matching_style = *style_order
        .iter()
        .find(|&&style| matching.iter().any(|&i| candidates[i].style == style))?;
    matching.retain(|&i| candidates[i].style == matching_style);

    // Step 4c: font-weight
    let matching_weight = if matching
        .iter()
        .any(|&i| candidates[i].weight == wanted_weight)
    {
        wanted_weight
    } else if (400..450).contains(&wanted_weight)
        && matching.iter().any(|&i| candidates[i].weight == 500)
    {
        500
    } else if (450..=500).contains(&wanted_weight)
        && matching.iter().any(|&i| candidates[i].weight == 400)
    {
        400
    } else if wanted_weight <= 500 {
        matching
            .iter()
            .filter(|&&i| candidates[i].weight <= wanted_weight)
            .min_by_key(|&&i| wanted_weight - candidates[i].weight)
            .map(|&i| candidates[i].weight)
            .or_else(|| {
                matching
                    .iter()
                    .min_by_key(|&&i| candidates[i].weight - wanted_weight)
                    .map(|&i| candidates[i].weight)
            })?
    } else {
        matching
            .iter()
            .filter(|&&i| candidates[i].weight >= wanted_weight)
            .min_by_key(|&&i| candidates[i].weight - wanted_weight)
            .map(|&i| candidates[i].weight)
            .or_else(|| {
                matching
                    .iter()
                    .min_by_key(|&&i| wanted_weight - candidates[i].weight)
                    .map(|&i| candidates[i].weight)
            })?
    };
    matching.retain(|&i| candidates[i].weight == matching_weight);

    matching.into_iter().next()
}

/// Pure `fontdb` family-acceptance check on raw OpenType `name` table bytes.
///
/// DirectWrite's `TYPOGRAPHIC_FAMILY_NAME` strips trailing weight/width words
/// (e.g. `Medium`, `Condensed`) from `name` ID 1 even when `name` ID 16 is
/// absent. `fontdb` uses `name` ID 16 if present and falls back to `name` ID 1
/// only when ID 16 is absent. Inspecting the face's `name` table ensures a
/// `WIN32_FAMILY_NAME` fallback match is accepted if and only if `fontdb`
/// accepted it before.
#[cfg(any(target_os = "windows", test))]
pub(crate) fn win32_name_table_accepts_family(name_table: &[u8], choice: &str) -> Option<String> {
    let families = super::metadata::parse_name_table_families(name_table).ok()?;
    families
        .into_iter()
        .filter(|name| name.eq_ignore_ascii_case(choice))
        .min()
}

/// Select the best face from a Windows candidate list, preferring real
/// (non-simulated) faces and applying CSS Fonts Level 3 matching.
#[cfg(any(target_os = "windows", test))]
pub(crate) fn select_win32_fallback_face<T>(
    candidates: &[(T, FaceDescriptor, bool)],
    wanted_weight: u16,
) -> Option<&T> {
    let has_real = candidates.iter().any(|(_, _, is_real)| *is_real);
    let filtered_indices: Vec<usize> = candidates
        .iter()
        .enumerate()
        .filter(|(_, (_, _, is_real))| !has_real || *is_real)
        .map(|(i, _)| i)
        .collect();
    let descs: Vec<FaceDescriptor> = filtered_indices
        .iter()
        .map(|&i| candidates[i].1)
        .collect();
    let best_pos = select_best_face(&descs, wanted_weight, 5, FaceStyle::Normal)?;
    Some(&candidates[filtered_indices[best_pos]].0)
}

// ── macOS & iOS (CoreText) ────────────────────────────────────────────────────

#[cfg(any(target_os = "macos", target_os = "ios"))]
mod apple {
    use super::super::metadata;
    use std::{
        collections::HashSet,
        ffi::{c_void, CStr},
        path::PathBuf,
        ptr,
    };

    type CFTypeRef = *const c_void;
    type CFAllocatorRef = *const c_void;
    type CFStringRef = *const c_void;
    type CFDictionaryRef = *const c_void;
    type CFSetRef = *const c_void;
    type CFArrayRef = *const c_void;
    type CFURLRef = *const c_void;
    type CTFontDescriptorRef = *const c_void;
    type CFIndex = isize;
    type CFStringEncoding = u32;

    const K_CF_STRING_ENCODING_UTF8: CFStringEncoding = 0x0800_0100;
    const K_CF_URL_POSIX_PATH_STYLE: CFIndex = 0;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;
        static kCFTypeSetCallBacks: c_void;

        fn CFRelease(cf: CFTypeRef);
        fn CFStringCreateWithBytes(
            alloc: CFAllocatorRef,
            bytes: *const u8,
            num_bytes: CFIndex,
            encoding: CFStringEncoding,
            is_external_representation: u8,
        ) -> CFStringRef;
        fn CFStringGetCStringPtr(the_string: CFStringRef, encoding: CFStringEncoding) -> *const i8;
        fn CFStringGetLength(the_string: CFStringRef) -> CFIndex;
        fn CFStringGetMaximumSizeForEncoding(
            length: CFIndex,
            encoding: CFStringEncoding,
        ) -> CFIndex;
        fn CFStringGetCString(
            the_string: CFStringRef,
            buffer: *mut i8,
            buffer_size: CFIndex,
            encoding: CFStringEncoding,
        ) -> u8;
        fn CFDictionaryCreate(
            allocator: CFAllocatorRef,
            keys: *const CFTypeRef,
            values: *const CFTypeRef,
            num_values: CFIndex,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> CFDictionaryRef;
        fn CFSetCreate(
            allocator: CFAllocatorRef,
            values: *const CFTypeRef,
            num_values: CFIndex,
            callbacks: *const c_void,
        ) -> CFSetRef;
        fn CFArrayGetCount(the_array: CFArrayRef) -> CFIndex;
        fn CFArrayGetValueAtIndex(the_array: CFArrayRef, idx: CFIndex) -> CFTypeRef;
        fn CFURLCopyFileSystemPath(an_url: CFURLRef, path_style: CFIndex) -> CFStringRef;
    }

    #[link(name = "CoreText", kind = "framework")]
    extern "C" {
        static kCTFontFamilyNameAttribute: CFStringRef;
        static kCTFontURLAttribute: CFStringRef;

        fn CTFontDescriptorCreateWithAttributes(attributes: CFDictionaryRef)
            -> CTFontDescriptorRef;
        fn CTFontDescriptorCreateMatchingFontDescriptors(
            descriptor: CTFontDescriptorRef,
            mandatory_attributes: CFSetRef,
        ) -> CFArrayRef;
        fn CTFontDescriptorCopyAttribute(
            descriptor: CTFontDescriptorRef,
            attribute: CFStringRef,
        ) -> CFTypeRef;
    }

    struct CfGuard(CFTypeRef);
    impl Drop for CfGuard {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CFRelease(self.0) };
            }
        }
    }

    unsafe fn cf_string_to_rust(cf: CFStringRef) -> Option<String> {
        if cf.is_null() {
            return None;
        }
        let fast = CFStringGetCStringPtr(cf, K_CF_STRING_ENCODING_UTF8);
        if !fast.is_null() {
            return CStr::from_ptr(fast).to_str().ok().map(str::to_owned);
        }
        let len = CFStringGetLength(cf);
        let max = CFStringGetMaximumSizeForEncoding(len, K_CF_STRING_ENCODING_UTF8) + 1;
        if max <= 0 {
            return None;
        }
        let mut buf = vec![0u8; max as usize];
        let ok = CFStringGetCString(cf, buf.as_mut_ptr().cast(), max, K_CF_STRING_ENCODING_UTF8);
        if ok == 0 {
            return None;
        }
        CStr::from_ptr(buf.as_ptr().cast())
            .to_str()
            .ok()
            .map(str::to_owned)
    }

    pub(super) fn find_family(choice: &str) -> Option<String> {
        if choice.is_empty() || choice.bytes().any(|b| b == 0) {
            return None;
        }
        unsafe {
            let cf_name = CFStringCreateWithBytes(
                ptr::null(),
                choice.as_ptr(),
                choice.len() as CFIndex,
                K_CF_STRING_ENCODING_UTF8,
                0,
            );
            if cf_name.is_null() {
                return None;
            }
            let _name_guard = CfGuard(cf_name);

            let key = kCTFontFamilyNameAttribute;
            let dict = CFDictionaryCreate(
                ptr::null(),
                &key,
                &cf_name,
                1,
                &kCFTypeDictionaryKeyCallBacks,
                &kCFTypeDictionaryValueCallBacks,
            );
            if dict.is_null() {
                return None;
            }
            let _dict_guard = CfGuard(dict);

            let desc = CTFontDescriptorCreateWithAttributes(dict);
            if desc.is_null() {
                return None;
            }
            let _desc_guard = CfGuard(desc);

            let mandatory = CFSetCreate(ptr::null(), &key, 1, &kCFTypeSetCallBacks);
            if mandatory.is_null() {
                return None;
            }
            let _mandatory_guard = CfGuard(mandatory);

            let matches = CTFontDescriptorCreateMatchingFontDescriptors(desc, mandatory);
            if matches.is_null() {
                return None;
            }
            let _matches_guard = CfGuard(matches);

            let count = CFArrayGetCount(matches);
            if count <= 0 {
                return None;
            }

            let mut best_direct: Option<String> = None;
            let mut matched_paths: Vec<PathBuf> = Vec::new();
            let mut seen_paths: HashSet<PathBuf> = HashSet::new();

            for idx in 0..count {
                let item = CFArrayGetValueAtIndex(matches, idx);
                if item.is_null() {
                    continue;
                }
                let attr = CTFontDescriptorCopyAttribute(item, kCTFontFamilyNameAttribute);
                let _attr_guard = CfGuard(attr);
                if let Some(family) = cf_string_to_rust(attr) {
                    if family.eq_ignore_ascii_case(choice) {
                        if best_direct.as_ref().is_none_or(|cur| family < *cur) {
                            best_direct = Some(family);
                        }
                    }
                }
                if best_direct.is_none() {
                    let url = CTFontDescriptorCopyAttribute(item, kCTFontURLAttribute);
                    let _url_guard = CfGuard(url);
                    if !url.is_null() {
                        let cf_path = CFURLCopyFileSystemPath(url, K_CF_URL_POSIX_PATH_STYLE);
                        let _path_guard = CfGuard(cf_path);
                        if let Some(path_str) = cf_string_to_rust(cf_path) {
                            let path = PathBuf::from(path_str);
                            if seen_paths.insert(path.clone()) {
                                matched_paths.push(path);
                            }
                        }
                    }
                }
            }

            if best_direct.is_some() {
                return best_direct;
            }

            // CoreText matched a localized family name (e.g. "楷体-简" -> "Kaiti SC").
            // Try reading only the matched font file's OpenType `name` table to recover
            // exact canonical casing; if the file uses Apple-specific table layout or
            // exceeds bounded limits, CoreText still confirmed `choice` is installed.
            let mut best_localized: Option<String> = None;
            for path in matched_paths {
                let Ok(parsed) = metadata::parse_system_font_metadata_from_file(&path) else {
                    continue;
                };
                for face in &parsed.faces {
                    for name in &face.names.families {
                        if name.eq_ignore_ascii_case(choice)
                            && best_localized.as_ref().is_none_or(|cur| name < cur)
                        {
                            best_localized = Some(name.clone());
                        }
                    }
                }
            }
            best_localized.or_else(|| Some(choice.to_owned()))
        }
    }
}

// ── Windows (DirectWrite) ─────────────────────────────────────────────────────

#[cfg(target_os = "windows")]
pub(super) mod windows_dwrite {
    use super::{
        super::metadata, select_best_face, select_win32_fallback_face,
        win32_name_table_accepts_family, FaceDescriptor, FaceStyle,
    };
    use std::{
        ffi::OsString,
        os::windows::ffi::OsStringExt,
        path::PathBuf,
        sync::OnceLock,
    };
    use windows::{
        core::{Interface, PCWSTR},
        Win32::{
            Foundation::BOOL,
            Graphics::DirectWrite::{
                DWriteCreateFactory, IDWriteFactory, IDWriteFactory3, IDWriteFactory6,
                IDWriteFont, IDWriteFontCollection, IDWriteFontFace, IDWriteFontFace3,
                IDWriteFontFamily, IDWriteLocalFontFileLoader, DWRITE_FACTORY_TYPE_SHARED,
                DWRITE_FONT_FAMILY_MODEL_TYPOGRAPHIC, DWRITE_FONT_PROPERTY,
                DWRITE_FONT_PROPERTY_ID_WIN32_FAMILY_NAME, DWRITE_FONT_SIMULATIONS_NONE,
                DWRITE_FONT_STYLE_ITALIC, DWRITE_FONT_STYLE_OBLIQUE, DWRITE_LOCALITY_LOCAL,
            },
        },
    };

    const OPENTYPE_NAME_TAG: u32 = u32::from_le_bytes(*b"name");

    /// Process-lifetime DirectWrite shared factory. Lazily initialized on first
    /// font lookup (never inside `DllMain`).
    struct SharedFactory {
        factory: IDWriteFactory,
        factory3: Option<IDWriteFactory3>,
        factory6: Option<IDWriteFactory6>,
    }

    // SAFETY: `DWRITE_FACTORY_TYPE_SHARED` returns a free-threaded DirectWrite
    // factory safe to call concurrently across threads for the process lifetime.
    unsafe impl Send for SharedFactory {}
    unsafe impl Sync for SharedFactory {}

    fn shared_factory() -> Option<&'static SharedFactory> {
        static FACTORY: OnceLock<Option<SharedFactory>> = OnceLock::new();
        FACTORY
            .get_or_init(|| {
                let factory = unsafe {
                    DWriteCreateFactory::<IDWriteFactory>(DWRITE_FACTORY_TYPE_SHARED)
                }
                .ok()?;
                let factory3 = factory.cast::<IDWriteFactory3>().ok();
                let factory6 = factory.cast::<IDWriteFactory6>().ok();
                Some(SharedFactory {
                    factory,
                    factory3,
                    factory6,
                })
            })
            .as_ref()
    }

    fn typographic_collection(sf: &SharedFactory) -> Option<IDWriteFontCollection> {
        // Typographic family model matches OpenType name ID 16 -> ID 1 (same as `fontdb`).
        if let Some(factory6) = &sf.factory6 {
            if let Ok(col2) = unsafe {
                factory6.GetSystemFontCollection(false, DWRITE_FONT_FAMILY_MODEL_TYPOGRAPHIC)
            } {
                if let Ok(col) = col2.cast::<IDWriteFontCollection>() {
                    return Some(col);
                }
            }
        }
        // Fallback for Windows versions older than 10 1809 without `IDWriteFactory6`.
        let mut wws: Option<IDWriteFontCollection> = None;
        unsafe { sf.factory.GetSystemFontCollection(&mut wws, false) }.ok()?;
        wws
    }

    fn refresh_system_fonts(sf: &SharedFactory) {
        let mut refreshed: Option<IDWriteFontCollection> = None;
        let _ = unsafe { sf.factory.GetSystemFontCollection(&mut refreshed, true) };
    }

    fn find_family_in_collection(
        collection: &IDWriteFontCollection,
        wide_name: &[u16],
    ) -> Option<IDWriteFontFamily> {
        let mut index = 0u32;
        let mut exists = BOOL(0);
        unsafe {
            collection
                .FindFamilyName(PCWSTR(wide_name.as_ptr()), &mut index, &mut exists)
                .ok()?;
        }
        if !exists.as_bool() {
            return None;
        }
        unsafe { collection.GetFontFamily(index).ok() }
    }

    fn matching_canonical_name(family: &IDWriteFontFamily, choice: &str) -> Option<String> {
        let names = unsafe { family.GetFamilyNames().ok()? };
        let count = unsafe { names.GetCount() };
        let mut best: Option<String> = None;
        for idx in 0..count {
            let Ok(len) = (unsafe { names.GetStringLength(idx) }) else {
                continue;
            };
            let mut buf = vec![0u16; len as usize + 1];
            if unsafe { names.GetString(idx, &mut buf) }.is_err() {
                continue;
            }
            let Ok(name) = String::from_utf16(&buf[..len as usize]) else {
                continue;
            };
            if name.eq_ignore_ascii_case(choice) && best.as_ref().is_none_or(|cur| name < *cur) {
                best = Some(name);
            }
        }
        best
    }

    struct FontTableGuard<'a> {
        face: &'a IDWriteFontFace,
        context: *mut std::ffi::c_void,
    }

    impl Drop for FontTableGuard<'_> {
        fn drop(&mut self) {
            unsafe { self.face.ReleaseFontTable(self.context) };
        }
    }

    fn read_name_table_and_match(face: &IDWriteFontFace, choice: &str) -> Option<String> {
        let mut data_ptr = std::ptr::null_mut();
        let mut data_size = 0u32;
        let mut table_context = std::ptr::null_mut();
        let mut exists = BOOL(0);
        unsafe {
            face.TryGetFontTable(
                OPENTYPE_NAME_TAG,
                &mut data_ptr,
                &mut data_size,
                &mut table_context,
                &mut exists,
            )
            .ok()?;
        }
        if !exists.as_bool() {
            return None;
        }
        let _guard = FontTableGuard {
            face,
            context: table_context,
        };
        if data_ptr.is_null() || data_size == 0 || data_size > metadata::MAX_NAME_TABLE_BYTES {
            return None;
        }
        let bytes = unsafe { std::slice::from_raw_parts(data_ptr.cast::<u8>(), data_size as usize) };
        win32_name_table_accepts_family(bytes, choice)
    }

    /// Second look when the typographic collection misses: query `IDWriteFontSet`
    /// on `DWRITE_FONT_PROPERTY_ID_WIN32_FAMILY_NAME` and accept only faces whose
    /// OpenType `name` table matches `choice` under `fontdb`'s rule (accepts fonts
    /// without `name` ID 16 like `"Franklin Gothic Medium"`, rejects WWS-only names
    /// when `name` ID 16 defines a different typographic family).
    fn find_win32_matching_faces(
        sf: &SharedFactory,
        choice: &str,
        wide_name: &[u16],
    ) -> Vec<(IDWriteFontFace3, FaceDescriptor, bool, String)> {
        let Some(factory3) = &sf.factory3 else {
            return Vec::new();
        };
        let Ok(font_set) = (unsafe { factory3.GetSystemFontSet() }) else {
            return Vec::new();
        };
        let prop = DWRITE_FONT_PROPERTY {
            propertyId: DWRITE_FONT_PROPERTY_ID_WIN32_FAMILY_NAME,
            propertyValue: PCWSTR(wide_name.as_ptr()),
            localeName: PCWSTR::null(),
        };
        let Ok(matching) = (unsafe { font_set.GetMatchingFonts2(&[prop]) }) else {
            return Vec::new();
        };
        let count = unsafe { matching.GetFontCount() };
        let mut results = Vec::new();
        for idx in 0..count {
            let Ok(face_ref) = (unsafe { matching.GetFontFaceReference(idx) }) else {
                continue;
            };
            if unsafe { face_ref.GetLocality() } != DWRITE_LOCALITY_LOCAL {
                continue;
            }
            let Ok(face3) = (unsafe { face_ref.CreateFontFace() }) else {
                continue;
            };
            let Ok(base_face) = face3.cast::<IDWriteFontFace>() else {
                continue;
            };
            let Some(canonical) = read_name_table_and_match(&base_face, choice) else {
                continue;
            };
            let style = match unsafe { face3.GetStyle() } {
                s if s == DWRITE_FONT_STYLE_ITALIC => FaceStyle::Italic,
                s if s == DWRITE_FONT_STYLE_OBLIQUE => FaceStyle::Oblique,
                _ => FaceStyle::Normal,
            };
            let stretch = (unsafe { face3.GetStretch() }.0 as u16).clamp(1, 9);
            let weight = unsafe { face3.GetWeight() }.0 as u16;
            let is_real = unsafe { base_face.GetSimulations() } == DWRITE_FONT_SIMULATIONS_NONE;
            results.push((
                face3,
                FaceDescriptor {
                    stretch,
                    style,
                    weight,
                },
                is_real,
                canonical,
            ));
        }
        results
    }

    fn find_family_once(sf: &SharedFactory, choice: &str, wide: &[u16]) -> Option<String> {
        if let Some(collection) = typographic_collection(sf) {
            if let Some(family) = find_family_in_collection(&collection, wide) {
                if let Some(name) = matching_canonical_name(&family, choice) {
                    return Some(name);
                }
            }
        }
        find_win32_matching_faces(sf, choice, wide)
            .into_iter()
            .map(|(_, _, _, canonical)| canonical)
            .min()
    }

    pub(super) fn find_family(choice: &str, allow_refresh: &mut bool) -> Option<String> {
        if choice.is_empty() || choice.bytes().any(|b| b == 0) {
            return None;
        }
        let sf = shared_factory()?;
        let wide: Vec<u16> = choice.encode_utf16().chain(std::iter::once(0)).collect();
        if let Some(found) = find_family_once(sf, choice, &wide) {
            return Some(found);
        }
        if *allow_refresh {
            *allow_refresh = false;
            refresh_system_fonts(sf);
            return find_family_once(sf, choice, &wide);
        }
        None
    }

    fn font_file_and_index_from_face(face: &IDWriteFontFace) -> Option<(PathBuf, u32)> {
        let index = unsafe { face.GetIndex() };
        let mut num_files = 0u32;
        unsafe { face.GetFiles(&mut num_files, None).ok()? };
        if num_files == 0 {
            return None;
        }
        let mut files = vec![None; num_files as usize];
        unsafe {
            face.GetFiles(&mut num_files, Some(files.as_mut_ptr()))
                .ok()?
        };
        let file = files.into_iter().next().flatten()?;
        let loader = unsafe { file.GetLoader().ok()? };
        let local_loader: IDWriteLocalFontFileLoader = loader.cast().ok()?;
        let mut key_ptr = std::ptr::null_mut();
        let mut key_size = 0u32;
        unsafe { file.GetReferenceKey(&mut key_ptr, &mut key_size).ok()? };
        let path_len = unsafe {
            local_loader
                .GetFilePathLengthFromKey(key_ptr, key_size)
                .ok()?
        };
        let mut buf = vec![0u16; path_len as usize + 1];
        unsafe {
            local_loader
                .GetFilePathFromKey(key_ptr, key_size, &mut buf)
                .ok()?
        };
        let path = PathBuf::from(OsString::from_wide(&buf[..path_len as usize]));
        Some((path, index))
    }

    fn find_font_file_once(
        sf: &SharedFactory,
        family_name: &str,
        wide: &[u16],
        wanted_weight: u16,
    ) -> Option<(PathBuf, u32)> {
        if let Some(collection) = typographic_collection(sf) {
            if let Some(family) = find_family_in_collection(&collection, wide) {
                let count = unsafe { family.GetFontCount() };
                if count > 0 {
                    let mut real_fonts: Vec<(IDWriteFont, FaceDescriptor)> = Vec::new();
                    let mut all_fonts: Vec<(IDWriteFont, FaceDescriptor)> = Vec::new();
                    for i in 0..count {
                        let Ok(font) = (unsafe { family.GetFont(i) }) else {
                            continue;
                        };
                        let style = match unsafe { font.GetStyle() } {
                            s if s == DWRITE_FONT_STYLE_ITALIC => FaceStyle::Italic,
                            s if s == DWRITE_FONT_STYLE_OBLIQUE => FaceStyle::Oblique,
                            _ => FaceStyle::Normal,
                        };
                        let stretch = (unsafe { font.GetStretch() }.0 as u16).clamp(1, 9);
                        let weight = unsafe { font.GetWeight() }.0 as u16;
                        let desc = FaceDescriptor {
                            stretch,
                            style,
                            weight,
                        };
                        let is_real =
                            unsafe { font.GetSimulations() } == DWRITE_FONT_SIMULATIONS_NONE;
                        if is_real {
                            real_fonts.push((font.clone(), desc));
                        }
                        all_fonts.push((font, desc));
                    }
                    let pool = if real_fonts.is_empty() {
                        &all_fonts
                    } else {
                        &real_fonts
                    };
                    let descs: Vec<FaceDescriptor> = pool.iter().map(|(_, d)| *d).collect();
                    if let Some(best_idx) =
                        select_best_face(&descs, wanted_weight, 5, FaceStyle::Normal)
                    {
                        if let Ok(face) = unsafe { pool[best_idx].0.CreateFontFace() } {
                            if let Some(found) = font_file_and_index_from_face(&face) {
                                return Some(found);
                            }
                        }
                    }
                }
            }
        }

        let win32_matches: Vec<(IDWriteFontFace3, FaceDescriptor, bool)> =
            find_win32_matching_faces(sf, family_name, wide)
                .into_iter()
                .map(|(face, desc, is_real, _)| (face, desc, is_real))
                .collect();
        let best_face3 = select_win32_fallback_face(&win32_matches, wanted_weight)?;
        let base_face: IDWriteFontFace = best_face3.cast().ok()?;
        font_file_and_index_from_face(&base_face)
    }

    /// Resolve a system font family and CSS weight (100..=900) to its local
    /// font file path and TTC face index via DirectWrite without scanning disk.
    pub(crate) fn find_font_file(family_name: &str, wanted_weight: u16) -> Option<(PathBuf, u32)> {
        if family_name.is_empty() || family_name.bytes().any(|b| b == 0) {
            return None;
        }
        let sf = shared_factory()?;
        let wide: Vec<u16> = family_name
            .encode_utf16()
            .chain(std::iter::once(0))
            .collect();
        if let Some(found) = find_font_file_once(sf, family_name, &wide, wanted_weight) {
            return Some(found);
        }
        refresh_system_fonts(sf);
        find_font_file_once(sf, family_name, &wide, wanted_weight)
    }
}

// ── Atomic Disk-Cached Header-Only Scan (Linux & Android) ────────────────────

#[cfg_attr(
    any(target_os = "macos", target_os = "ios", target_os = "windows"),
    allow(dead_code)
)]
pub(crate) mod cached_scan {
    use super::super::metadata;
    use super::ResolvedFontFace;
    use serde::{Deserialize, Serialize};
    use std::{
        collections::HashSet,
        fs,
        io::Read,
        path::{Path, PathBuf},
        sync::{
            atomic::{AtomicBool, Ordering},
            Arc, Mutex, OnceLock,
        },
        time::UNIX_EPOCH,
    };

    const CACHE_MAGIC: &str = "keytao-system-fonts";
    const CACHE_VERSION: u32 = 2;
    const MAX_CACHE_FILE_BYTES: u64 = 8 * 1024 * 1024;
    const MAX_SCAN_DEPTH: usize = 6;
    #[cfg(any(target_os = "linux", test))]
    const MAX_CONFIG_INCLUDE_DEPTH: usize = 16;

    #[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
    pub(crate) struct DirStamp {
        pub path: String,
        pub mtime_nanos: u128,
        pub len: u64,
    }

    #[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
    pub(crate) struct CachedFaceRecord {
        pub family: String,
        pub file: String,
        pub index: u32,
        pub weight: u16,
        pub normal_style: bool,
    }

    #[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
    pub(crate) struct FontCacheFile {
        magic: String,
        version: u32,
        platform: String,
        fingerprint: String,
        stamps: Vec<DirStamp>,
        pub(crate) faces: Vec<CachedFaceRecord>,
    }

    #[derive(Clone, Debug, Default)]
    struct CacheRuntimeConfig {
        cache_path: Option<PathBuf>,
        fingerprint: Option<String>,
        non_blocking: bool,
    }

    fn runtime_config() -> &'static Mutex<CacheRuntimeConfig> {
        static CONFIG: OnceLock<Mutex<CacheRuntimeConfig>> = OnceLock::new();
        CONFIG.get_or_init(|| Mutex::new(CacheRuntimeConfig::default()))
    }

    fn mem_cache() -> &'static Mutex<Option<(Option<PathBuf>, Arc<FontCacheFile>)>> {
        static MEM: OnceLock<Mutex<Option<(Option<PathBuf>, Arc<FontCacheFile>)>>> =
            OnceLock::new();
        MEM.get_or_init(|| Mutex::new(None))
    }

    fn warm_lock() -> &'static Mutex<()> {
        static LOCK: OnceLock<Mutex<()>> = OnceLock::new();
        LOCK.get_or_init(|| Mutex::new(()))
    }

    static NEEDS_WARM: AtomicBool = AtomicBool::new(false);

    /// Configure the system font cache path, OS/build fingerprint override, and
    /// whether cache misses must return immediately without scanning on the
    /// caller's thread (used by the Android keyboard UI thread).
    pub(crate) fn configure_cache(
        cache_path: PathBuf,
        fingerprint: Option<String>,
        non_blocking: bool,
    ) {
        let fingerprint = fingerprint
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty());
        let mut cfg = runtime_config()
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let path_changed = cfg.cache_path.as_ref() != Some(&cache_path);
        let fp_changed = fingerprint.is_some() && cfg.fingerprint != fingerprint;
        cfg.cache_path = Some(cache_path);
        if fingerprint.is_some() {
            cfg.fingerprint = fingerprint;
        }
        cfg.non_blocking = non_blocking;
        drop(cfg);
        if path_changed || fp_changed {
            if let Ok(mut guard) = mem_cache().lock() {
                *guard = None;
            }
        }
    }

    pub(crate) fn needs_warm() -> bool {
        NEEDS_WARM.load(Ordering::Acquire)
    }

    pub(crate) fn take_needs_warm() -> bool {
        NEEDS_WARM.swap(false, Ordering::AcqRel)
    }

    #[cfg(test)]
    pub(crate) fn clear_mem_cache_for_tests() {
        if let Ok(mut guard) = mem_cache().lock() {
            *guard = None;
        }
    }

    fn current_platform_tag() -> String {
        format!("{}-{}", std::env::consts::OS, std::env::consts::ARCH)
    }

    pub(crate) fn default_cache_path() -> Option<PathBuf> {
        if let Ok(cfg) = runtime_config().lock() {
            if let Some(path) = cfg.cache_path.clone() {
                return Some(path);
            }
        }
        dirs::cache_dir().map(|dir| dir.join("keytao").join("system-fonts-v2.json"))
    }

    #[cfg(target_os = "android")]
    fn android_system_property_fingerprint() -> Option<String> {
        extern "C" {
            fn __system_property_get(
                name: *const libc::c_char,
                value: *mut libc::c_char,
            ) -> libc::c_int;
        }
        let mut buf = [0u8; 256];
        let len = unsafe {
            __system_property_get(
                b"ro.build.fingerprint\0".as_ptr().cast(),
                buf.as_mut_ptr().cast(),
            )
        };
        if len > 0 {
            let bytes = &buf[..(len as usize).min(buf.len())];
            if let Ok(text) = std::str::from_utf8(bytes) {
                let trimmed = text.trim();
                if !trimmed.is_empty() {
                    return Some(trimmed.to_owned());
                }
            }
        }
        None
    }

    pub(crate) fn default_fingerprint() -> String {
        if let Ok(cfg) = runtime_config().lock() {
            if let Some(fp) = cfg.fingerprint.clone() {
                return fp;
            }
        }
        #[cfg(target_os = "android")]
        if let Some(fp) = android_system_property_fingerprint() {
            return fp;
        }
        #[cfg(target_os = "linux")]
        if let Ok(content) = fs::read_to_string("/etc/os-release") {
            if let Some(line) = content.lines().find(|l| l.starts_with("PRETTY_NAME=")) {
                return line.to_owned();
            }
        }
        current_platform_tag()
    }

    /// Standard Android system font folders (superset of what the App picker scans).
    #[cfg(target_os = "android")]
    pub(crate) fn android_font_dirs() -> Vec<PathBuf> {
        vec![
            PathBuf::from("/system/fonts"),
            PathBuf::from("/product/fonts"),
            PathBuf::from("/system_ext/fonts"),
        ]
    }

    fn is_font_extension(path: &Path) -> bool {
        matches!(
            path.extension().and_then(|e| e.to_str()),
            Some("ttf" | "ttc" | "otf" | "otc" | "TTF" | "TTC" | "OTF" | "OTC")
        )
    }

    fn collect_dir_stamps_recursive(
        dir: &Path,
        depth: usize,
        seen_dirs: &mut HashSet<PathBuf>,
        out: &mut Vec<DirStamp>,
    ) {
        if depth > MAX_SCAN_DEPTH {
            return;
        }
        let Ok(meta) = fs::metadata(dir) else {
            return;
        };
        if !meta.is_dir() {
            return;
        }
        let canonical = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
        if !seen_dirs.insert(canonical) {
            return;
        }
        let mtime_nanos = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        out.push(DirStamp {
            path: dir.to_string_lossy().into_owned(),
            mtime_nanos,
            len: meta.len(),
        });
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        let mut subdirs = Vec::new();
        for entry in entries.flatten() {
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if ft.is_dir() {
                subdirs.push(entry.path());
            } else if ft.is_symlink() {
                let p = entry.path();
                if fs::metadata(&p).is_ok_and(|m| m.is_dir()) {
                    subdirs.push(p);
                }
            }
        }
        subdirs.sort();
        for sub in subdirs {
            collect_dir_stamps_recursive(&sub, depth + 1, seen_dirs, out);
        }
    }

    pub(crate) fn collect_dir_stamps(dirs: &[PathBuf]) -> Vec<DirStamp> {
        let mut stamps = Vec::new();
        let mut seen_dirs = HashSet::new();
        for dir in dirs {
            collect_dir_stamps_recursive(dir, 0, &mut seen_dirs, &mut stamps);
        }
        stamps.sort_by(|a, b| a.path.cmp(&b.path));
        stamps.dedup_by(|a, b| a.path == b.path);
        stamps
    }

    fn scan_dir_recursive(
        dir: &Path,
        depth: usize,
        seen_dirs: &mut HashSet<PathBuf>,
        seen_files: &mut HashSet<PathBuf>,
        symlink_queue: &mut Vec<PathBuf>,
        out: &mut Vec<CachedFaceRecord>,
    ) {
        if depth > MAX_SCAN_DEPTH {
            return;
        }
        let Ok(meta) = fs::metadata(dir) else {
            return;
        };
        if !meta.is_dir() {
            return;
        }
        let canonical_dir = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
        if !seen_dirs.insert(canonical_dir) {
            return;
        }
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        let mut paths: Vec<(PathBuf, fs::FileType)> = entries
            .flatten()
            .filter_map(|e| e.file_type().ok().map(|ft| (e.path(), ft)))
            .collect();
        paths.sort_by(|a, b| a.0.cmp(&b.0));

        let mut subdirs = Vec::new();
        for (path, ft) in paths {
            if ft.is_dir() {
                subdirs.push(path);
            } else if ft.is_file() {
                if !is_font_extension(&path) {
                    continue;
                }
                let canonical = fs::canonicalize(&path).unwrap_or_else(|_| path.clone());
                if seen_files.insert(canonical) {
                    scan_font_file(&path, out);
                }
            } else if ft.is_symlink() {
                if let Ok(target_meta) = fs::metadata(&path) {
                    if target_meta.is_dir() {
                        subdirs.push(path);
                    } else if target_meta.is_file() && is_font_extension(&path) {
                        symlink_queue.push(path);
                    }
                }
            }
        }
        for sub in subdirs {
            scan_dir_recursive(&sub, depth + 1, seen_dirs, seen_files, symlink_queue, out);
        }
    }

    fn scan_font_file(path: &Path, out: &mut Vec<CachedFaceRecord>) {
        let Ok(parsed) = metadata::parse_system_font_metadata_from_file(path) else {
            return;
        };
        let file = path.to_string_lossy().into_owned();
        for face in parsed.faces {
            for family in &face.names.families {
                out.push(CachedFaceRecord {
                    family: family.clone(),
                    file: file.clone(),
                    index: face.index,
                    weight: face.weight,
                    normal_style: face.normal_style,
                });
            }
        }
    }

    fn scan_dirs_to_faces(dirs: &[PathBuf]) -> Vec<CachedFaceRecord> {
        let mut faces = Vec::new();
        let mut seen_dirs = HashSet::new();
        let mut seen_files = HashSet::new();
        let mut symlink_queue = Vec::new();
        for dir in dirs {
            scan_dir_recursive(
                dir,
                0,
                &mut seen_dirs,
                &mut seen_files,
                &mut symlink_queue,
                &mut faces,
            );
        }
        // Scan symlinked font files only if their canonical target was not already
        // scanned as a regular file (matches `fontdb` on `DroidSans.ttf -> Roboto-Regular.ttf`
        // while still picking up OEM symlinks into external partitions).
        symlink_queue.sort();
        for path in symlink_queue {
            let canonical = fs::canonicalize(&path).unwrap_or_else(|_| path.clone());
            if seen_files.insert(canonical) {
                scan_font_file(&path, &mut faces);
            }
        }
        faces
    }

    fn is_owned_by_current_user(_meta: &fs::Metadata) -> bool {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            extern "C" {
                fn geteuid() -> u32;
            }
            return _meta.uid() == unsafe { geteuid() };
        }
        #[cfg(not(unix))]
        {
            true
        }
    }

    fn read_valid_cache(
        path: &Path,
        expected_fingerprint: &str,
        expected_stamps: &[DirStamp],
    ) -> Option<FontCacheFile> {
        let link_meta = fs::symlink_metadata(path).ok()?;
        if !link_meta.is_file() || link_meta.len() == 0 || link_meta.len() > MAX_CACHE_FILE_BYTES {
            return None;
        }
        if !is_owned_by_current_user(&link_meta) {
            return None;
        }
        let file = fs::File::open(path).ok()?;
        let handle_meta = file.metadata().ok()?;
        if !handle_meta.is_file()
            || handle_meta.len() == 0
            || handle_meta.len() > MAX_CACHE_FILE_BYTES
            || !is_owned_by_current_user(&handle_meta)
        {
            return None;
        }
        let mut bytes = Vec::with_capacity(handle_meta.len() as usize);
        file.take(MAX_CACHE_FILE_BYTES + 1)
            .read_to_end(&mut bytes)
            .ok()?;
        if bytes.len() as u64 > MAX_CACHE_FILE_BYTES {
            return None;
        }
        let cached: FontCacheFile = serde_json::from_slice(&bytes).ok()?;
        if cached.magic != CACHE_MAGIC
            || cached.version != CACHE_VERSION
            || cached.platform != current_platform_tag()
            || cached.fingerprint != expected_fingerprint
            || cached.stamps != expected_stamps
        {
            return None;
        }
        Some(cached)
    }

    fn load_valid_cache(
        cache_path: Option<&Path>,
        fingerprint: &str,
        stamps: &[DirStamp],
    ) -> Option<Arc<FontCacheFile>> {
        let platform = current_platform_tag();
        if let Some(path) = cache_path {
            if let Ok(guard) = mem_cache().lock() {
                if let Some((cached_path, cached)) = guard.as_ref() {
                    if cached_path.as_deref() == Some(path)
                        && cached.magic == CACHE_MAGIC
                        && cached.version == CACHE_VERSION
                        && cached.platform == platform
                        && cached.fingerprint == fingerprint
                        && cached.stamps == stamps
                    {
                        return Some(Arc::clone(cached));
                    }
                }
            }
            if let Some(cached) = read_valid_cache(path, fingerprint, stamps) {
                let arc = Arc::new(cached);
                if let Ok(mut guard) = mem_cache().lock() {
                    *guard = Some((Some(path.to_path_buf()), Arc::clone(&arc)));
                }
                return Some(arc);
            }
        }
        None
    }

    fn build_and_store_cache(
        dirs: &[PathBuf],
        cache_path: Option<&Path>,
        fingerprint: &str,
        stamps: Vec<DirStamp>,
    ) -> Arc<FontCacheFile> {
        let faces = scan_dirs_to_faces(dirs);
        let record = FontCacheFile {
            magic: CACHE_MAGIC.to_owned(),
            version: CACHE_VERSION,
            platform: current_platform_tag(),
            fingerprint: fingerprint.to_owned(),
            stamps,
            faces,
        };
        if let Some(path) = cache_path {
            if let Ok(bytes) = serde_json::to_vec(&record) {
                let _ = crate::write_file_atomic(path, &bytes);
            }
        }
        let arc = Arc::new(record);
        if let Some(path) = cache_path {
            if let Ok(mut guard) = mem_cache().lock() {
                *guard = Some((Some(path.to_path_buf()), Arc::clone(&arc)));
            }
        }
        arc
    }

    pub(crate) fn select_cached_face(
        faces: &[CachedFaceRecord],
        choice: &str,
        include_file: bool,
    ) -> Option<ResolvedFontFace> {
        let canonical = faces
            .iter()
            .map(|f| f.family.as_str())
            .filter(|name| name.eq_ignore_ascii_case(choice))
            .min()?
            .to_owned();
        if !include_file {
            return Some(ResolvedFontFace {
                family: canonical,
                file: None,
                index: 0,
            });
        }
        let best = faces
            .iter()
            .filter(|f| f.normal_style && f.family == canonical)
            .min_by_key(|f| f.weight.abs_diff(400));
        let (file, index) = match best {
            Some(face) => (Some(face.file.clone()), face.index),
            None => (None, 0),
        };
        Some(ResolvedFontFace {
            family: canonical,
            file,
            index,
        })
    }

    /// Look up `choice` in `dirs` using the optional on-disk cache validated by
    /// `stamps` + `fingerprint`. Returns `(face, cache_missed_nonblocking)`.
    pub(crate) fn find_face_in_dirs_with_policy(
        choice: &str,
        dirs: &[PathBuf],
        cache_path: Option<&Path>,
        fingerprint: &str,
        include_file: bool,
        non_blocking: bool,
    ) -> (Option<ResolvedFontFace>, bool) {
        if choice.is_empty() || choice.bytes().any(|b| b == 0) {
            return (None, false);
        }
        let stamps = collect_dir_stamps(dirs);
        if let Some(cached) = load_valid_cache(cache_path, fingerprint, &stamps) {
            return (select_cached_face(&cached.faces, choice, include_file), false);
        }
        if non_blocking {
            return (None, true);
        }
        let built = build_and_store_cache(dirs, cache_path, fingerprint, stamps);
        (select_cached_face(&built.faces, choice, include_file), false)
    }

    #[cfg(not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "windows",
        target_os = "linux",
        target_os = "android"
    )))]
    pub(crate) fn find_family_in_dirs(
        choice: &str,
        dirs: &[PathBuf],
        cache_path: Option<&Path>,
    ) -> Option<String> {
        let fingerprint = default_fingerprint();
        find_face_in_dirs_with_policy(choice, dirs, cache_path, &fingerprint, false, false)
            .0
            .map(|face| face.family)
    }

    /// Scan `dirs` and write the cache atomically if missing or stale.
    /// Returns `true` if the cache was rebuilt, `false` if it was already valid.
    pub(crate) fn warm_cache_in_dirs(
        dirs: &[PathBuf],
        cache_path: Option<&Path>,
        fingerprint: &str,
    ) -> bool {
        let _guard = warm_lock().lock().unwrap_or_else(|e| e.into_inner());
        let stamps = collect_dir_stamps(dirs);
        if load_valid_cache(cache_path, fingerprint, &stamps).is_some() {
            NEEDS_WARM.store(false, Ordering::Release);
            return false;
        }
        let _ = build_and_store_cache(dirs, cache_path, fingerprint, stamps);
        NEEDS_WARM.store(false, Ordering::Release);
        true
    }

    #[cfg(target_os = "android")]
    pub(crate) fn find_android_face(choice: &str) -> Option<ResolvedFontFace> {
        let (cache_path, non_blocking) = {
            let cfg = runtime_config()
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            (
                cfg.cache_path.clone().or_else(|| {
                    dirs::cache_dir().map(|dir| dir.join("keytao").join("system-fonts-v2.json"))
                }),
                cfg.non_blocking,
            )
        };
        let dirs = android_font_dirs();
        let fingerprint = default_fingerprint();
        let (face, missed) = find_face_in_dirs_with_policy(
            choice,
            &dirs,
            cache_path.as_deref(),
            &fingerprint,
            true,
            non_blocking,
        );
        if missed {
            NEEDS_WARM.store(true, Ordering::Release);
        }
        face
    }

    pub(crate) fn warm_platform_cache() -> bool {
        #[cfg(target_os = "android")]
        {
            let dirs = android_font_dirs();
            let cache_path = default_cache_path();
            let fingerprint = default_fingerprint();
            return warm_cache_in_dirs(&dirs, cache_path.as_deref(), &fingerprint);
        }
        #[cfg(target_os = "linux")]
        {
            let dirs = linux_font_dirs();
            let cache_path = default_cache_path();
            let fingerprint = default_fingerprint();
            return warm_cache_in_dirs(&dirs, cache_path.as_deref(), &fingerprint);
        }
        #[cfg(not(any(target_os = "android", target_os = "linux")))]
        {
            false
        }
    }

    // ── Linux `fonts.conf` folder discovery (matching `fontdb` rules) ────────

    #[cfg(any(target_os = "linux", test))]
    pub(crate) struct FontconfigEnv {
        pub home: Option<PathBuf>,
        pub fontconfig_file: Option<PathBuf>,
        pub fontconfig_path: Option<PathBuf>,
        pub xdg_config_home: Option<PathBuf>,
        pub xdg_data_home: Option<PathBuf>,
        pub etc_fonts_dir: PathBuf,
    }

    #[cfg(any(target_os = "linux", test))]
    impl FontconfigEnv {
        pub(crate) fn from_process() -> Self {
            let non_empty = |key: &str| {
                std::env::var_os(key)
                    .filter(|v| !v.is_empty())
                    .map(PathBuf::from)
            };
            Self {
                home: non_empty("HOME"),
                fontconfig_file: non_empty("FONTCONFIG_FILE"),
                fontconfig_path: non_empty("FONTCONFIG_PATH"),
                xdg_config_home: non_empty("XDG_CONFIG_HOME"),
                xdg_data_home: non_empty("XDG_DATA_HOME"),
                etc_fonts_dir: PathBuf::from("/etc/fonts"),
            }
        }

        fn expand_tilde(&self, raw: &str) -> PathBuf {
            let path = Path::new(raw);
            if let Ok(stripped) = path.strip_prefix("~") {
                if let Some(home) = &self.home {
                    return home.join(stripped);
                }
            }
            path.to_path_buf()
        }

        fn resolve_dir(&self, raw: &str, prefix: &str, config_file: &Path) -> PathBuf {
            let expanded = self.expand_tilde(raw);
            if expanded.is_absolute() {
                return expanded;
            }
            match prefix {
                "xdg" => {
                    let base = self
                        .xdg_data_home
                        .as_deref()
                        .and_then(|p| p.to_str())
                        .map(|s| self.expand_tilde(s))
                        .filter(|p| p.is_absolute())
                        .unwrap_or_else(|| self.expand_tilde("~/.local/share"));
                    base.join(expanded)
                }
                "relative" => config_file
                    .parent()
                    .unwrap_or_else(|| Path::new("."))
                    .join(expanded),
                _ => Path::new(".").join(expanded),
            }
        }

        fn resolve_include(&self, raw: &str, prefix: &str, config_file: &Path) -> PathBuf {
            let expanded = self.expand_tilde(raw);
            if expanded.is_absolute() {
                return expanded;
            }
            match prefix {
                "xdg" => {
                    let base = self
                        .xdg_config_home
                        .as_deref()
                        .and_then(|p| p.to_str())
                        .map(|s| self.expand_tilde(s))
                        .filter(|p| p.is_absolute())
                        .unwrap_or_else(|| self.expand_tilde("~/.config"));
                    base.join(expanded)
                }
                "relative" => config_file
                    .parent()
                    .unwrap_or_else(|| Path::new("."))
                    .join(expanded),
                "cwd" => Path::new(".").join(expanded),
                _ => {
                    let base = self
                        .fontconfig_path
                        .as_deref()
                        .unwrap_or(self.etc_fonts_dir.as_path());
                    base.join(expanded)
                }
            }
        }
    }

    #[cfg(any(target_os = "linux", test))]
    fn strip_xml_comments(xml: &str) -> String {
        let mut out = String::with_capacity(xml.len());
        let mut rest = xml;
        while let Some(start) = rest.find("<!--") {
            out.push_str(&rest[..start]);
            match rest[start + 4..].find("-->") {
                Some(end) => rest = &rest[start + 4 + end + 3..],
                None => return out,
            }
        }
        out.push_str(rest);
        out
    }

    #[cfg(any(target_os = "linux", test))]
    fn parse_xml_attr<'a>(attrs: &'a str, key: &str) -> Option<&'a str> {
        let bytes = attrs.as_bytes();
        let mut i = 0;
        while i < bytes.len() {
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            let start = i;
            while i < bytes.len()
                && !bytes[i].is_ascii_whitespace()
                && bytes[i] != b'='
                && bytes[i] != b'/'
                && bytes[i] != b'>'
            {
                i += 1;
            }
            let name = &attrs[start..i];
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            if i >= bytes.len() || bytes[i] != b'=' {
                if i < bytes.len() {
                    i += 1;
                }
                continue;
            }
            i += 1;
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            if i >= bytes.len() {
                break;
            }
            let quote = bytes[i];
            if quote != b'"' && quote != b'\'' {
                continue;
            }
            i += 1;
            let val_start = i;
            while i < bytes.len() && bytes[i] != quote {
                i += 1;
            }
            let val = &attrs[val_start..i];
            if i < bytes.len() {
                i += 1;
            }
            if name == key {
                return Some(val);
            }
        }
        None
    }

    #[cfg(any(target_os = "linux", test))]
    fn merge_fontconfig_file(
        config_path: &Path,
        env: &FontconfigEnv,
        depth: usize,
        visited: &mut HashSet<PathBuf>,
        dirs: &mut Vec<PathBuf>,
    ) -> bool {
        if depth > MAX_CONFIG_INCLUDE_DEPTH {
            return false;
        }
        let Ok(canonical) = fs::canonicalize(config_path) else {
            return false;
        };
        if !visited.insert(canonical) {
            return true;
        }
        let Ok(xml) = fs::read_to_string(config_path) else {
            return false;
        };
        let clean = strip_xml_comments(&xml);
        let bytes = clean.as_bytes();
        let mut pos = 0usize;
        while pos < bytes.len() {
            let Some(lt_rel) = clean[pos..].find('<') else {
                break;
            };
            let lt = pos + lt_rel;
            let Some(gt_rel) = clean[lt + 1..].find('>') else {
                break;
            };
            let gt = lt + 1 + gt_rel;
            let raw_tag = clean[lt + 1..gt].trim();
            pos = gt + 1;

            if raw_tag.is_empty()
                || raw_tag.starts_with('?')
                || raw_tag.starts_with('!')
                || raw_tag.starts_with('/')
            {
                continue;
            }
            let self_closing = raw_tag.ends_with('/');
            let body = raw_tag.strip_suffix('/').unwrap_or(raw_tag).trim();
            let tag_name = body
                .split(|c: char| c.is_ascii_whitespace())
                .next()
                .unwrap_or("");
            let attrs = body[tag_name.len()..].trim();
            match tag_name {
                "reset-dirs" => {
                    dirs.clear();
                    if !self_closing {
                        if let Some(close) = clean[pos..].find("</reset-dirs>") {
                            pos += close + "</reset-dirs>".len();
                        }
                    }
                }
                "dir" if !self_closing => {
                    let Some(close) = clean[pos..].find("</dir>") else {
                        continue;
                    };
                    let raw_text = clean[pos..pos + close].trim();
                    pos += close + "</dir>".len();
                    if !raw_text.is_empty() {
                        let prefix = parse_xml_attr(attrs, "prefix").unwrap_or("default");
                        dirs.push(env.resolve_dir(raw_text, prefix, config_path));
                    }
                }
                "include" if !self_closing => {
                    let Some(close) = clean[pos..].find("</include>") else {
                        continue;
                    };
                    let raw_text = clean[pos..pos + close].trim();
                    pos += close + "</include>".len();
                    if !raw_text.is_empty() {
                        let prefix = parse_xml_attr(attrs, "prefix").unwrap_or("default");
                        let inc_path = env.resolve_include(raw_text, prefix, config_path);
                        include_fontconfig_path(&inc_path, env, depth + 1, visited, dirs);
                    }
                }
                _ => {}
            }
        }
        true
    }

    #[cfg(any(target_os = "linux", test))]
    fn include_fontconfig_path(
        include_path: &Path,
        env: &FontconfigEnv,
        depth: usize,
        visited: &mut HashSet<PathBuf>,
        dirs: &mut Vec<PathBuf>,
    ) {
        let Ok(meta) = fs::metadata(include_path) else {
            return;
        };
        if meta.is_file() {
            let _ = merge_fontconfig_file(include_path, env, depth, visited, dirs);
        } else if meta.is_dir() {
            let Ok(read_dir) = fs::read_dir(include_path) else {
                return;
            };
            let mut configs: Vec<PathBuf> = read_dir
                .flatten()
                .filter_map(|entry| {
                    let ft = entry.file_type().ok()?;
                    if !(ft.is_file() || ft.is_symlink()) {
                        return None;
                    }
                    let name = entry.file_name();
                    let name_str = name.to_str()?;
                    if name_str.starts_with(|c: char| c.is_ascii_digit())
                        && name_str.ends_with(".conf")
                    {
                        Some(entry.path())
                    } else {
                        None
                    }
                })
                .collect();
            configs.sort();
            for cfg in configs {
                let _ = merge_fontconfig_file(&cfg, env, depth, visited, dirs);
            }
        }
    }

    /// Resolve Linux system font directories using the same `fonts.conf` rules
    /// as `fontdb`, always ensuring `~/.local/share/fonts` and `~/.fonts` are
    /// included when `FONTCONFIG_FILE` is not explicitly overridden.
    #[cfg(any(target_os = "linux", test))]
    pub(crate) fn linux_font_dirs_with_env(env: &FontconfigEnv) -> Vec<PathBuf> {
        let mut dirs = Vec::new();
        let mut visited = HashSet::new();

        if let Some(cfg_file) = &env.fontconfig_file {
            let _ = merge_fontconfig_file(cfg_file, env, 0, &mut visited, &mut dirs);
        } else {
            let xdg_config_home = env
                .xdg_config_home
                .clone()
                .or_else(|| env.home.as_ref().map(|h| h.join(".config")));
            let read_global = match xdg_config_home {
                Some(ref base) => !merge_fontconfig_file(
                    &base.join("fontconfig/fonts.conf"),
                    env,
                    0,
                    &mut visited,
                    &mut dirs,
                ),
                None => true,
            };
            if read_global {
                let _ = merge_fontconfig_file(
                    &env.etc_fonts_dir.join("local.conf"),
                    env,
                    0,
                    &mut visited,
                    &mut dirs,
                );
            }
            let _ = merge_fontconfig_file(
                &env.etc_fonts_dir.join("fonts.conf"),
                env,
                0,
                &mut visited,
                &mut dirs,
            );

            if dirs.is_empty() {
                dirs.push(PathBuf::from("/usr/share/fonts"));
                dirs.push(PathBuf::from("/usr/local/share/fonts"));
            }
            if let Some(xdg_data) = env.xdg_data_home.as_deref() {
                dirs.push(xdg_data.join("fonts"));
            }
            if let Some(home) = env.home.as_deref() {
                dirs.push(home.join(".local/share/fonts"));
                dirs.push(home.join(".fonts"));
            }
        }

        let mut deduped = Vec::with_capacity(dirs.len());
        let mut seen = HashSet::new();
        for dir in dirs {
            if seen.insert(dir.clone()) {
                deduped.push(dir);
            }
        }
        deduped
    }

    #[cfg(target_os = "linux")]
    pub(crate) fn linux_font_dirs() -> Vec<PathBuf> {
        linux_font_dirs_with_env(&FontconfigEnv::from_process())
    }

    #[cfg(target_os = "linux")]
    pub(crate) fn find_linux_family(choice: &str) -> Option<String> {
        let dirs = linux_font_dirs();
        let cache_path = default_cache_path();
        let fingerprint = default_fingerprint();
        find_face_in_dirs_with_policy(
            choice,
            &dirs,
            cache_path.as_deref(),
            &fingerprint,
            false,
            false,
        )
        .0
        .map(|face| face.family)
    }
}
