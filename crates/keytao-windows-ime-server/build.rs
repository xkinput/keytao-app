fn main() {
    println!("cargo:rerun-if-env-changed=KEYTAO_WIN7_THUNKS_OBJ");
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = std::env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    let target_arch = std::env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    if target_os == "windows"
        && target_env == "msvc"
        && matches!(target_arch.as_str(), "x86_64" | "x86")
    {
        if let Ok(thunks_obj) = std::env::var("KEYTAO_WIN7_THUNKS_OBJ") {
            let trimmed = thunks_obj.trim();
            if !trimmed.is_empty() {
                println!("cargo:rustc-link-arg={trimmed}");
            }
        }
    }
}
