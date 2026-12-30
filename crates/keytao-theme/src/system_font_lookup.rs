//! Per-platform targeted system font lookup without enumerating all system fonts.
//!
//! Each platform queries only the requested family name(s):
//! - macOS / iOS: CoreText descriptor matching (`kCTFontFamilyNameAttribute`)
//! - Windows: DirectWrite system font collection (`FindFamilyName`)
//! - Linux: runtime-loaded `libfontconfig.so.1` (`FcFontList`), falling back to
//!   an atomically persisted scan cache if fontconfig is absent
//! - Android: `/system/etc/font_fallback.xml` and `/system/etc/fonts.xml`
//!   candidate filtering + bounded header-only reads of matching files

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

/// Look up a single system font family using the platform's targeted query.
pub(super) fn find_system_face(choice: &str) -> Option<ResolvedFontFace> {
    if let Some(canonical) = always_installed_family(choice) {
        return Some(ResolvedFontFace {
            family: canonical.to_owned(),
            file: None,
            index: 0,
        });
    }
    find_system_face_uncached(choice)
}

/// Bypass the `always_installed_family` shortcut (used by tests that compare
/// the OS query directly against a full `fontdb` scan).
pub(super) fn find_system_face_uncached(choice: &str) -> Option<ResolvedFontFace> {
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
        return windows_dwrite::find_family(choice).map(|family| ResolvedFontFace {
            family,
            file: None,
            index: 0,
        });
    }
    #[cfg(target_os = "linux")]
    {
        return linux::find_family(choice).map(|family| ResolvedFontFace {
            family,
            file: None,
            index: 0,
        });
    }
    #[cfg(target_os = "android")]
    {
        return android::find_face(choice);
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
    use super::{select_best_face, FaceDescriptor, FaceStyle};
    use std::{ffi::OsString, os::windows::ffi::OsStringExt, path::PathBuf};
    use windows::{
        core::{Interface, PCWSTR},
        Win32::{
            Foundation::BOOL,
            Graphics::DirectWrite::{
                DWriteCreateFactory, IDWriteFactory, IDWriteFactory6, IDWriteFont,
                IDWriteFontCollection, IDWriteFontFamily, IDWriteLocalFontFileLoader,
                DWRITE_FACTORY_TYPE_SHARED, DWRITE_FONT_FAMILY_MODEL_TYPOGRAPHIC,
                DWRITE_FONT_SIMULATIONS_NONE, DWRITE_FONT_STYLE_ITALIC, DWRITE_FONT_STYLE_OBLIQUE,
            },
        },
    };

    fn system_collections() -> Vec<IDWriteFontCollection> {
        let Ok(factory) =
            (unsafe { DWriteCreateFactory::<IDWriteFactory>(DWRITE_FACTORY_TYPE_SHARED) })
        else {
            return Vec::new();
        };
        let mut cols = Vec::with_capacity(2);
        // Typographic family model matches OpenType name ID 16 -> ID 1 (same as `fontdb`).
        if let Ok(factory6) = factory.cast::<IDWriteFactory6>() {
            if let Ok(col2) = unsafe {
                factory6.GetSystemFontCollection(false, DWRITE_FONT_FAMILY_MODEL_TYPOGRAPHIC)
            } {
                if let Ok(col) = col2.cast::<IDWriteFontCollection>() {
                    cols.push(col);
                }
            }
        }
        // Fallback / WWS collection (also supports Windows < 10 1809 and refreshes cache).
        let mut wws: Option<IDWriteFontCollection> = None;
        if unsafe { factory.GetSystemFontCollection(&mut wws, true) }.is_ok() {
            if let Some(col) = wws {
                cols.push(col);
            }
        }
        cols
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

    pub(super) fn find_family(choice: &str) -> Option<String> {
        if choice.is_empty() || choice.bytes().any(|b| b == 0) {
            return None;
        }
        let wide: Vec<u16> = choice.encode_utf16().chain(std::iter::once(0)).collect();
        for collection in system_collections() {
            if let Some(family) = find_family_in_collection(&collection, &wide) {
                if let Some(name) = matching_canonical_name(&family, choice) {
                    return Some(name);
                }
            }
        }
        None
    }

    fn font_file_and_index(font: &IDWriteFont) -> Option<(PathBuf, u32)> {
        let face = unsafe { font.CreateFontFace().ok()? };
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

    /// Resolve a system font family and CSS weight (100..=900) to its local
    /// font file path and TTC face index via DirectWrite without scanning disk.
    pub(crate) fn find_font_file(family_name: &str, wanted_weight: u16) -> Option<(PathBuf, u32)> {
        if family_name.is_empty() || family_name.bytes().any(|b| b == 0) {
            return None;
        }
        let wide: Vec<u16> = family_name
            .encode_utf16()
            .chain(std::iter::once(0))
            .collect();
        for collection in system_collections() {
            let Some(family) = find_family_in_collection(&collection, &wide) else {
                continue;
            };
            let count = unsafe { family.GetFontCount() };
            if count == 0 {
                continue;
            }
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
                let is_real = unsafe { font.GetSimulations() } == DWRITE_FONT_SIMULATIONS_NONE;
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
            let Some(best_idx) = select_best_face(&descs, wanted_weight, 5, FaceStyle::Normal)
            else {
                continue;
            };
            if let Some(found) = font_file_and_index(&pool[best_idx].0) {
                return Some(found);
            }
        }
        None
    }
}

// ── Linux (runtime dlopen libfontconfig.so.1 + cached scan fallback) ──────────

#[cfg(target_os = "linux")]
mod linux {
    use super::cached_scan;
    use std::{
        ffi::{c_char, c_int, c_void, CStr, CString},
        path::PathBuf,
        ptr,
        sync::{Mutex, OnceLock},
    };

    const FC_RESULT_MATCH: c_int = 0;

    #[repr(C)]
    struct FcFontSet {
        nfont: c_int,
        sfont: c_int,
        fonts: *mut *mut c_void,
    }

    struct FontconfigApi {
        _handle: *mut c_void,
        fc_init: unsafe extern "C" fn() -> c_int,
        fc_config_upto_date: unsafe extern "C" fn(*mut c_void) -> c_int,
        fc_init_reinitialize: unsafe extern "C" fn() -> c_int,
        fc_pattern_create: unsafe extern "C" fn() -> *mut c_void,
        fc_pattern_destroy: unsafe extern "C" fn(*mut c_void),
        fc_pattern_add_string: unsafe extern "C" fn(*mut c_void, *const c_char, *const u8) -> c_int,
        fc_pattern_get_string:
            unsafe extern "C" fn(*const c_void, *const c_char, c_int, *mut *mut u8) -> c_int,
        fc_object_set_create: unsafe extern "C" fn() -> *mut c_void,
        fc_object_set_add: unsafe extern "C" fn(*mut c_void, *const c_char) -> c_int,
        fc_object_set_destroy: unsafe extern "C" fn(*mut c_void),
        fc_font_list: unsafe extern "C" fn(*mut c_void, *mut c_void, *mut c_void) -> *mut FcFontSet,
        fc_font_set_destroy: unsafe extern "C" fn(*mut FcFontSet),
    }

    // SAFETY: `FontconfigApi` stores function pointers loaded from a process-lifetime
    // `dlopen` handle, and all fontconfig calls are serialized through `FC_LOCK`.
    unsafe impl Send for FontconfigApi {}
    unsafe impl Sync for FontconfigApi {}

    unsafe fn load_sym<T>(handle: *mut c_void, name: &[u8]) -> Option<T> {
        let ptr = libc::dlsym(handle, name.as_ptr().cast());
        if ptr.is_null() {
            return None;
        }
        Some(std::mem::transmute_copy(&ptr))
    }

    fn fontconfig_api() -> Option<&'static FontconfigApi> {
        static API: OnceLock<Option<FontconfigApi>> = OnceLock::new();
        API.get_or_init(|| unsafe {
            let handle = libc::dlopen(
                b"libfontconfig.so.1\0".as_ptr().cast(),
                libc::RTLD_LAZY | libc::RTLD_LOCAL,
            );
            if handle.is_null() {
                return None;
            }
            let api = FontconfigApi {
                _handle: handle,
                fc_init: load_sym(handle, b"FcInit\0")?,
                fc_config_upto_date: load_sym(handle, b"FcConfigUptoDate\0")?,
                fc_init_reinitialize: load_sym(handle, b"FcInitReinitialize\0")?,
                fc_pattern_create: load_sym(handle, b"FcPatternCreate\0")?,
                fc_pattern_destroy: load_sym(handle, b"FcPatternDestroy\0")?,
                fc_pattern_add_string: load_sym(handle, b"FcPatternAddString\0")?,
                fc_pattern_get_string: load_sym(handle, b"FcPatternGetString\0")?,
                fc_object_set_create: load_sym(handle, b"FcObjectSetCreate\0")?,
                fc_object_set_add: load_sym(handle, b"FcObjectSetAdd\0")?,
                fc_object_set_destroy: load_sym(handle, b"FcObjectSetDestroy\0")?,
                fc_font_list: load_sym(handle, b"FcFontList\0")?,
                fc_font_set_destroy: load_sym(handle, b"FcFontSetDestroy\0")?,
            };
            if (api.fc_init)() == 0 {
                libc::dlclose(handle);
                return None;
            }
            Some(api)
        })
        .as_ref()
    }

    fn fallback_font_dirs() -> Vec<PathBuf> {
        let mut dirs = vec![
            PathBuf::from("/usr/share/fonts"),
            PathBuf::from("/usr/local/share/fonts"),
        ];
        if let Some(home) = std::env::var_os("HOME") {
            let home = PathBuf::from(home);
            dirs.push(home.join(".fonts"));
            dirs.push(home.join(".local/share/fonts"));
        }
        dirs
    }

    pub(super) fn find_family(choice: &str) -> Option<String> {
        if choice.is_empty() || choice.bytes().any(|b| b == 0) {
            return None;
        }
        let Some(api) = fontconfig_api() else {
            let dirs = fallback_font_dirs();
            let cache_path = cached_scan::default_cache_path();
            return cached_scan::find_family_in_dirs(choice, &dirs, cache_path.as_deref());
        };
        let Ok(c_choice) = CString::new(choice) else {
            return None;
        };
        static FC_LOCK: Mutex<()> = Mutex::new(());
        let _guard = FC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        unsafe {
            if (api.fc_config_upto_date)(ptr::null_mut()) == 0 {
                let _ = (api.fc_init_reinitialize)();
            }
            let pat = (api.fc_pattern_create)();
            if pat.is_null() {
                return None;
            }
            let family_key = b"family\0".as_ptr().cast::<c_char>();
            (api.fc_pattern_add_string)(pat, family_key, c_choice.as_ptr().cast());
            let os = (api.fc_object_set_create)();
            if os.is_null() {
                (api.fc_pattern_destroy)(pat);
                return None;
            }
            (api.fc_object_set_add)(os, family_key);
            let fs = (api.fc_font_list)(ptr::null_mut(), pat, os);
            let mut best: Option<String> = None;
            if !fs.is_null() {
                let n = (*fs).nfont.max(0) as usize;
                for i in 0..n {
                    let font_pat = *(*fs).fonts.add(i);
                    if font_pat.is_null() {
                        continue;
                    }
                    let mut idx = 0;
                    loop {
                        let mut val: *mut u8 = ptr::null_mut();
                        if (api.fc_pattern_get_string)(font_pat, family_key, idx, &mut val)
                            != FC_RESULT_MATCH
                            || val.is_null()
                        {
                            break;
                        }
                        if let Ok(name) = CStr::from_ptr(val.cast()).to_str() {
                            if name.eq_ignore_ascii_case(choice)
                                && best.as_deref().is_none_or(|cur| name < cur)
                            {
                                best = Some(name.to_owned());
                            }
                        }
                        idx += 1;
                    }
                }
                (api.fc_font_set_destroy)(fs);
            }
            (api.fc_object_set_destroy)(os);
            (api.fc_pattern_destroy)(pat);
            best
        }
    }
}

// ── Android (/system/etc/font_fallback.xml & /system/etc/fonts.xml) ───────────

#[cfg(any(target_os = "android", test))]
pub(super) mod android {
    use super::{super::metadata, ResolvedFontFace};
    use std::{
        collections::{HashMap, HashSet},
        path::{Path, PathBuf},
        sync::Mutex,
    };
    #[cfg(target_os = "android")]
    use std::{fs, sync::OnceLock};

    #[derive(Clone, Debug, PartialEq, Eq)]
    pub(crate) struct AndroidFontEntry {
        pub xml_family: Option<String>,
        pub lang: Option<String>,
        pub weight: u16,
        pub normal_style: bool,
        pub index: u32,
        pub path: PathBuf,
        pub stem_norm: String,
    }

    #[derive(Clone, Debug, Default)]
    pub(crate) struct AndroidFontIndex {
        pub entries: Vec<AndroidFontEntry>,
        pub aliases: HashMap<String, String>,
    }

    #[derive(Clone, Debug)]
    pub(crate) struct CachedAndroidFace {
        families: Vec<String>,
        weight: u16,
        normal_style: bool,
        index: u32,
    }

    fn normalize_alnum(text: &str) -> String {
        text.chars()
            .filter(char::is_ascii_alphanumeric)
            .map(|c| c.to_ascii_lowercase())
            .collect()
    }

    fn ascii_tokens(text: &str) -> Vec<String> {
        let mut tokens = Vec::new();
        let mut cur = String::new();
        for ch in text.chars() {
            if ch.is_ascii_alphanumeric() {
                cur.push(ch.to_ascii_lowercase());
            } else if !cur.is_empty() {
                tokens.push(std::mem::take(&mut cur));
            }
        }
        if !cur.is_empty() {
            tokens.push(cur);
        }
        tokens
    }

    fn parse_attr<'a>(tag: &'a str, name: &str) -> Option<&'a str> {
        let bytes = tag.as_bytes();
        let mut i = 0;
        while i < bytes.len() {
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            let key_start = i;
            while i < bytes.len()
                && !bytes[i].is_ascii_whitespace()
                && bytes[i] != b'='
                && bytes[i] != b'/'
                && bytes[i] != b'>'
            {
                i += 1;
            }
            let key = &tag[key_start..i];
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            if i >= bytes.len() || bytes[i] != b'=' {
                if i < bytes.len() {
                    i += 1;
                }
                continue;
            }
            i += 1; // skip '='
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
            let val = &tag[val_start..i];
            if i < bytes.len() {
                i += 1;
            }
            if key == name {
                return Some(val);
            }
        }
        None
    }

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

    pub(crate) fn parse_android_fonts_xml(
        xml: &str,
        font_dirs: &[&Path],
        out: &mut AndroidFontIndex,
    ) {
        let clean = strip_xml_comments(xml);
        let bytes = clean.as_bytes();
        let mut pos = 0usize;
        let mut cur_family: Option<String> = None;
        let mut cur_lang: Option<String> = None;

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

            if raw_tag.is_empty() || raw_tag.starts_with('?') || raw_tag.starts_with('!') {
                continue;
            }
            if let Some(closing) = raw_tag.strip_prefix('/') {
                let name = closing.trim();
                if name == "family" {
                    cur_family = None;
                    cur_lang = None;
                }
                continue;
            }

            let self_closing = raw_tag.ends_with('/');
            let tag_body = raw_tag.strip_suffix('/').unwrap_or(raw_tag).trim();
            let tag_name = tag_body
                .split(|c: char| c.is_ascii_whitespace())
                .next()
                .unwrap_or("");
            let attrs = tag_body[tag_name.len()..].trim();

            match tag_name {
                "family" => {
                    if !self_closing {
                        cur_family = parse_attr(attrs, "name").map(str::to_owned);
                        cur_lang = parse_attr(attrs, "lang").map(str::to_owned);
                    }
                }
                "alias" => {
                    if let (Some(name), Some(to)) =
                        (parse_attr(attrs, "name"), parse_attr(attrs, "to"))
                    {
                        out.aliases
                            .insert(normalize_alnum(name), normalize_alnum(to));
                    }
                }
                "font" if !self_closing => {
                    let Some(close_rel) = clean[pos..].find("</font>") else {
                        continue;
                    };
                    let inner = clean[pos..pos + close_rel].trim();
                    pos += close_rel + "</font>".len();
                    // Android 10+ may nest <axis .../> inside <font>; filename is the leading text.
                    let filename = inner.split('<').next().unwrap_or("").trim();
                    if filename.is_empty() {
                        continue;
                    }
                    let weight = parse_attr(attrs, "weight")
                        .and_then(|v| v.parse::<u16>().ok())
                        .unwrap_or(400);
                    let normal_style =
                        parse_attr(attrs, "style").is_none_or(|v| v.eq_ignore_ascii_case("normal"));
                    let index = parse_attr(attrs, "index")
                        .and_then(|v| v.parse::<u32>().ok())
                        .unwrap_or(0);
                    let resolved_path = font_dirs
                        .iter()
                        .map(|dir| dir.join(filename))
                        .find(|p| p.is_file())
                        .or_else(|| font_dirs.first().map(|dir| dir.join(filename)));
                    let Some(path) = resolved_path else {
                        continue;
                    };
                    let stem = Path::new(filename)
                        .file_stem()
                        .and_then(|s| s.to_str())
                        .unwrap_or(filename);
                    out.entries.push(AndroidFontEntry {
                        xml_family: cur_family.clone(),
                        lang: cur_lang.clone(),
                        weight,
                        normal_style,
                        index,
                        path,
                        stem_norm: normalize_alnum(stem),
                    });
                }
                _ => {}
            }
        }
    }

    fn strip_style_suffix(stem_norm: &str) -> &str {
        for suffix in [
            "regular", "medium", "semibold", "bold", "light", "thin", "black", "italic", "oblique",
            "static", "vf", "variable",
        ] {
            if let Some(stripped) = stem_norm.strip_suffix(suffix) {
                if !stripped.is_empty() {
                    return stripped;
                }
            }
        }
        stem_norm
    }

    fn is_region_suffix(token: &str) -> bool {
        matches!(
            token,
            "sc" | "tc" | "jp" | "kr" | "hk" | "cn" | "gb" | "hans" | "hant"
        )
    }

    fn entry_matches_choice(
        entry: &AndroidFontEntry,
        choice: &str,
        choice_norm: &str,
        core_tokens: &[String],
        has_non_ascii: bool,
        aliases: &HashMap<String, String>,
    ) -> bool {
        if let Some(xml_fam) = entry.xml_family.as_deref() {
            let fam_norm = normalize_alnum(xml_fam);
            if fam_norm == choice_norm {
                return true;
            }
            if let Some(target) = aliases.get(choice_norm) {
                if fam_norm == *target {
                    return true;
                }
            }
        }
        if has_non_ascii {
            let cjk_lang = entry.lang.as_deref().is_some_and(|lang| {
                let l = lang.to_ascii_lowercase();
                l.contains("zh") || l.contains("hans") || l.contains("hant")
            });
            let cjk_stem = entry.stem_norm.contains("cjk")
                || entry.stem_norm.contains("hans")
                || entry.stem_norm.contains("fallback")
                || entry.stem_norm.contains("harmony")
                || entry.stem_norm.contains("misans")
                || entry.stem_norm.contains("song")
                || entry.stem_norm.contains("kai")
                || entry.stem_norm.contains("hei");
            return cjk_lang || cjk_stem;
        }
        if !core_tokens.is_empty() {
            let all_core = core_tokens
                .iter()
                .all(|tok| entry.stem_norm.contains(tok.as_str()));
            if all_core {
                // Avoid matching e.g. `NotoSansArabic` for `Noto Sans SC`: when `choice`
                // includes a CJK region suffix (`sc`, `tc`, ...), require the stem to
                // mention either that suffix, `cjk`, `hans`, `hant`, or `fallback`.
                let has_cjk_region = ascii_tokens(choice).iter().any(|t| is_region_suffix(t));
                if !has_cjk_region
                    || entry.stem_norm.contains("cjk")
                    || entry.stem_norm.contains("hans")
                    || entry.stem_norm.contains("hant")
                    || entry.stem_norm.contains("fallback")
                    || ascii_tokens(choice)
                        .iter()
                        .filter(|t| is_region_suffix(t))
                        .any(|t| {
                            entry.stem_norm.ends_with(t.as_str())
                                || entry.stem_norm.contains(t.as_str())
                        })
                {
                    return true;
                }
            }
        }
        let stem_base = strip_style_suffix(&entry.stem_norm);
        !stem_base.is_empty() && stem_base == choice_norm
    }

    pub(crate) fn find_face_in_index(
        choice: &str,
        index: &AndroidFontIndex,
        face_cache: &Mutex<HashMap<PathBuf, Vec<CachedAndroidFace>>>,
    ) -> Option<ResolvedFontFace> {
        let choice_norm = normalize_alnum(choice);
        let has_non_ascii = !choice.is_ascii();
        let all_tokens = ascii_tokens(choice);
        let core_tokens: Vec<String> = all_tokens
            .iter()
            .filter(|t| !is_region_suffix(t))
            .cloned()
            .collect();

        let mut candidate_paths: Vec<PathBuf> = Vec::new();
        let mut seen = HashSet::new();
        for entry in &index.entries {
            if entry_matches_choice(
                entry,
                choice,
                &choice_norm,
                &core_tokens,
                has_non_ascii,
                &index.aliases,
            ) && seen.insert(entry.path.clone())
            {
                candidate_paths.push(entry.path.clone());
            }
        }

        let mut best: Option<(u16, String, PathBuf, u32)> = None;
        for path in candidate_paths {
            let faces = {
                let cached = face_cache
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(&path)
                    .cloned();
                match cached {
                    Some(faces) => faces,
                    None => {
                        let parsed = metadata::parse_system_font_metadata_from_file(&path)
                            .map(|file| {
                                file.faces
                                    .into_iter()
                                    .map(|face| CachedAndroidFace {
                                        families: face.names.families.clone(),
                                        weight: face.weight,
                                        normal_style: face.normal_style,
                                        index: face.index,
                                    })
                                    .collect::<Vec<_>>()
                            })
                            .unwrap_or_default();
                        face_cache
                            .lock()
                            .unwrap_or_else(|e| e.into_inner())
                            .insert(path.clone(), parsed.clone());
                        parsed
                    }
                }
            };
            for face in &faces {
                if !face.normal_style {
                    continue;
                }
                let Some(canonical) = face
                    .families
                    .iter()
                    .filter(|name| name.eq_ignore_ascii_case(choice))
                    .min()
                else {
                    continue;
                };
                let dist = face.weight.abs_diff(400);
                let better = best.as_ref().is_none_or(|(best_dist, best_fam, _, _)| {
                    (dist, canonical.as_str()) < (*best_dist, best_fam.as_str())
                });
                if better {
                    best = Some((dist, canonical.clone(), path.clone(), face.index));
                }
            }
        }

        best.map(|(_, family, path, index)| ResolvedFontFace {
            family,
            file: Some(path.to_string_lossy().into_owned()),
            index,
        })
    }

    #[cfg(target_os = "android")]
    pub(super) fn find_face(choice: &str) -> Option<ResolvedFontFace> {
        static INDEX: OnceLock<AndroidFontIndex> = OnceLock::new();
        static FACE_CACHE: OnceLock<Mutex<HashMap<PathBuf, Vec<CachedAndroidFace>>>> =
            OnceLock::new();
        let index = INDEX.get_or_init(|| {
            let mut out = AndroidFontIndex::default();
            let system_dirs = [Path::new("/system/fonts"), Path::new("/product/fonts")];
            let product_dirs = [Path::new("/product/fonts"), Path::new("/system/fonts")];
            for (xml_path, dirs) in [
                ("/system/etc/font_fallback.xml", &system_dirs[..]),
                ("/system/etc/fonts.xml", &system_dirs[..]),
                ("/product/etc/fonts_customization.xml", &product_dirs[..]),
            ] {
                if let Ok(xml) = fs::read_to_string(xml_path) {
                    parse_android_fonts_xml(&xml, dirs, &mut out);
                }
            }
            out
        });
        let cache = FACE_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
        find_face_in_index(choice, index, cache)
    }
}

// ── Atomic Disk-Cached Scan Fallback (when no OS query API is available) ──────

#[cfg(any(
    target_os = "linux",
    not(any(
        target_os = "macos",
        target_os = "ios",
        target_os = "windows",
        target_os = "android"
    )),
    test
))]
pub(super) mod cached_scan {
    use super::super::metadata;
    use serde::{Deserialize, Serialize};
    use std::{
        collections::BTreeSet,
        fs,
        path::{Path, PathBuf},
        sync::{Mutex, OnceLock},
        time::UNIX_EPOCH,
    };

    const CACHE_VERSION: u32 = 1;

    #[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
    struct DirStamp {
        path: String,
        mtime_nanos: u128,
        len: u64,
    }

    #[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
    struct FontCacheFile {
        version: u32,
        os_version: String,
        stamps: Vec<DirStamp>,
        families: Vec<String>,
    }

    #[cfg(target_os = "linux")]
    pub(crate) fn default_cache_path() -> Option<PathBuf> {
        dirs::cache_dir().map(|dir| dir.join("keytao").join("system-fonts-v1.json"))
    }

    fn os_version_tag() -> String {
        #[cfg(target_os = "linux")]
        if let Ok(content) = fs::read_to_string("/etc/os-release") {
            if let Some(line) = content.lines().find(|l| l.starts_with("PRETTY_NAME=")) {
                return line.to_owned();
            }
        }
        format!("{}-{}", std::env::consts::OS, std::env::consts::ARCH)
    }

    fn collect_dir_stamps(dirs: &[PathBuf]) -> Vec<DirStamp> {
        let mut stamps = Vec::new();
        for dir in dirs {
            let Ok(meta) = fs::metadata(dir) else {
                continue;
            };
            if !meta.is_dir() {
                continue;
            }
            let mtime_nanos = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_nanos())
                .unwrap_or(0);
            stamps.push(DirStamp {
                path: dir.to_string_lossy().into_owned(),
                mtime_nanos,
                len: meta.len(),
            });
        }
        stamps.sort_by(|a, b| a.path.cmp(&b.path));
        stamps
    }

    fn scan_dir_recursive(dir: &Path, out: &mut BTreeSet<String>, depth: usize) {
        if depth > 6 {
            return;
        }
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(meta) = fs::metadata(&path) else {
                continue;
            };
            if meta.is_dir() {
                scan_dir_recursive(&path, out, depth + 1);
            } else if meta.is_file() {
                if let Ok(parsed) = metadata::parse_system_font_metadata_from_file(&path) {
                    for face in parsed.faces {
                        for name in &face.names.families {
                            out.insert(name.clone());
                        }
                    }
                }
            }
        }
    }

    pub(crate) fn load_or_scan_families(
        dirs: &[PathBuf],
        cache_path: Option<&Path>,
    ) -> Vec<String> {
        let os_version = os_version_tag();
        let stamps = collect_dir_stamps(dirs);

        static MEM: OnceLock<Mutex<Option<FontCacheFile>>> = OnceLock::new();
        let mem = MEM.get_or_init(|| Mutex::new(None));
        if cache_path.is_none() {
            // Uncached test/fallback calls bypass the shared slot if custom paths are passed.
        } else if let Ok(guard) = mem.lock() {
            if let Some(cached) = guard.as_ref() {
                if cached.version == CACHE_VERSION
                    && cached.os_version == os_version
                    && cached.stamps == stamps
                {
                    return cached.families.clone();
                }
            }
        }

        if let Some(path) = cache_path {
            if let Ok(bytes) = fs::read(path) {
                if let Ok(cached) = serde_json::from_slice::<FontCacheFile>(&bytes) {
                    if cached.version == CACHE_VERSION
                        && cached.os_version == os_version
                        && cached.stamps == stamps
                    {
                        if let Ok(mut guard) = mem.lock() {
                            *guard = Some(cached.clone());
                        }
                        return cached.families;
                    }
                }
            }
        }

        let mut families_set = BTreeSet::new();
        for dir in dirs {
            scan_dir_recursive(dir, &mut families_set, 0);
        }
        let families: Vec<String> = families_set.into_iter().collect();
        let record = FontCacheFile {
            version: CACHE_VERSION,
            os_version,
            stamps,
            families: families.clone(),
        };
        if let Some(path) = cache_path {
            if let Ok(bytes) = serde_json::to_vec(&record) {
                let _ = crate::write_file_atomic(path, &bytes);
            }
            if let Ok(mut guard) = mem.lock() {
                *guard = Some(record);
            }
        }
        families
    }

    pub(crate) fn find_family_in_dirs(
        choice: &str,
        dirs: &[PathBuf],
        cache_path: Option<&Path>,
    ) -> Option<String> {
        let families = load_or_scan_families(dirs, cache_path);
        families
            .into_iter()
            .find(|family| family.eq_ignore_ascii_case(choice))
    }
}
