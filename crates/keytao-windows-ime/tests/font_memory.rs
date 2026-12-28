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
    let fonts = keytao_windows_ime::load_font(None, None, 0).expect("load Windows candidate fonts");
    let loaded = private_bytes().saturating_sub(before);
    let glyphs: Vec<_> = ('\u{4e00}'..='\u{4e63}')
        .map(|ch| fonts.rasterize(ch, 24.0).expect("visible CJK glyph"))
        .collect();
    let rasterized = private_bytes().saturating_sub(before);

    println!("private bytes: +{loaded} after load, +{rasterized} after 100 glyphs");
    assert_eq!(glyphs.len(), 100);
    assert!(loaded < LIMIT, "loading fonts took {loaded} private bytes");
    assert!(
        rasterized < LIMIT,
        "100 glyphs took {rasterized} private bytes"
    );
}
