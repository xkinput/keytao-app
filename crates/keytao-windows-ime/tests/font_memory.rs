#![cfg(target_os = "windows")]
//! Keep one test here: private memory is measured for the whole process.

use windows::Win32::System::{
    ProcessStatus::{GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS_EX},
    Threading::GetCurrentProcess,
};

/// Expanding every glyph of a CJK face takes hundreds of megabytes.
const LIMIT: usize = 16 * 1024 * 1024;

fn private_bytes() -> usize {
    let mut counters = PROCESS_MEMORY_COUNTERS_EX::default();
    let size = std::mem::size_of_val(&counters) as u32;
    // SAFETY: the size selects the EX layout and the buffer is writable for that size.
    unsafe {
        GetProcessMemoryInfo(
            GetCurrentProcess(),
            (&mut counters as *mut PROCESS_MEMORY_COUNTERS_EX).cast(),
            size,
        )
    }
    .expect("read process memory");
    counters.PrivateUsage
}

#[test]
fn candidate_fonts_stay_out_of_private_memory() {
    let before = private_bytes();
    let fonts =
        keytao_windows_ime::load_font(None, None, 0).expect("load Windows candidate fonts");
    let loaded = private_bytes().saturating_sub(before);
    let glyphs: Vec<_> = ('\u{4e00}'..='\u{4e63}')
        .map(|ch| fonts.rasterize(ch, 24.0).expect("visible CJK glyph"))
        .collect();
    let rasterized = private_bytes().saturating_sub(before);

    println!("private bytes (default): +{loaded} after load, +{rasterized} after 100 glyphs");
    assert_eq!(glyphs.len(), 100);
    assert!(loaded < LIMIT, "loading fonts took {loaded} private bytes");
    assert!(
        rasterized < LIMIT,
        "100 glyphs took {rasterized} private bytes"
    );

    // Copy a real multi-megabyte CJK font outside C:\Windows\Fonts so it loads
    // through the imported-font mapped path on a fixed local drive.
    let source = [
        r"C:\Windows\Fonts\msyh.ttc",
        r"C:\Windows\Fonts\simsun.ttc",
        r"C:\Windows\Fonts\simhei.ttf",
    ]
    .into_iter()
    .find(|path| std::path::Path::new(path).is_file())
    .expect("Windows CJK font exists");
    let imported_path = std::env::temp_dir().join(format!(
        "keytao-imported-font-memory-{}.ttc",
        std::process::id()
    ));
    std::fs::copy(source, &imported_path).expect("copy CJK font to temp imported path");

    let before_imported = private_bytes();
    let imported = keytao_windows_ime::load_font(
        Some("KeyTaoImportedMemoryFont"),
        imported_path.to_str(),
        0,
    )
    .expect("load imported mapped font");
    let imported_loaded = private_bytes().saturating_sub(before_imported);
    let imported_glyphs: Vec<_> = ('\u{4e64}'..='\u{4ec7}')
        .map(|ch| imported.rasterize(ch, 24.0).expect("visible imported CJK glyph"))
        .collect();
    let imported_rasterized = private_bytes().saturating_sub(before_imported);

    println!(
        "private bytes (imported): +{imported_loaded} after load, +{imported_rasterized} after 100 glyphs"
    );
    assert_eq!(imported_glyphs.len(), 100);
    assert!(
        imported_loaded < LIMIT,
        "loading imported mapped font took {imported_loaded} private bytes"
    );
    assert!(
        imported_rasterized < LIMIT,
        "100 imported glyphs took {imported_rasterized} private bytes"
    );

    // Leaving the imported font must drop its mapping so the file can be removed directly.
    keytao_windows_ime::clear_font_cache();
    drop(imported);
    drop(fonts);
    std::fs::remove_file(&imported_path).expect("remove unmapped imported font file");
}
