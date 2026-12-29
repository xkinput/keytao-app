use std::env;
use std::path::{Path, PathBuf};

fn configure_common(
    build: &mut cc::Build,
    ggml_inc: &Path,
    ggml_src: &Path,
    ggml_cpu: &Path,
    sv_dir: &Path,
    version_header: &Path,
) {
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    let target_family = env::var("CARGO_CFG_TARGET_FAMILY").unwrap_or_default();
    let is_msvc = target_env == "msvc";
    // llamafile_sgemm's ARM NEON path requires AArch64 fp16 intrinsics (vld1q_f16);
    // 32-bit armv7 uses ggml-cpu's NEON quants.c + vec.cpp directly.
    let use_llamafile = target_arch != "arm";

    build
        .include(ggml_inc)
        .include(ggml_src)
        .include(ggml_cpu)
        .include(sv_dir)
        .define("GGML_USE_CPU", None)
        .define("GGML_SCHED_MAX_COPIES", "4")
        .warnings(false);
    // Pass GGML_VERSION / GGML_COMMIT via a force-included header in OUT_DIR
    // instead of quoted -D defines so no compiler wrapper or shell can mangle them.
    if is_msvc {
        // cc does not turn C++ exceptions on: clang-cl then refuses `try`, and cl
        // skips destructors while unwinding.
        build.flag("/EHsc");
        build.flag("/FI").flag(version_header);
    } else {
        build.flag("-include").flag(version_header);
    }
    if use_llamafile {
        build.define("GGML_USE_LLAMAFILE", "1");
    }

    if target_family == "unix" {
        build.define("_XOPEN_SOURCE", "600");
    }
    if target_os == "linux" || target_os == "android" {
        build.define("_GNU_SOURCE", None);
    }
    if target_os == "macos" || target_os == "ios" {
        build.define("_DARWIN_C_SOURCE", None);
    }
    if target_os == "macos" && env::var_os("MACOSX_DEPLOYMENT_TARGET").is_none() {
        build.flag("-mmacosx-version-min=11.0");
    }
    if target_os == "windows" {
        build.define("_CRT_SECURE_NO_WARNINGS", None);
    }
    if !is_msvc {
        build.flag("-ffunction-sections").flag("-fdata-sections");
        // Always optimize ggml hot kernels even in debug builds so tests run at real speed.
        build.opt_level(3);
    } else {
        build.opt_level(2);
    }
    if target_os == "android" {
        build.cpp_link_stdlib("c++_static");
    }
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let vendor = manifest_dir.join("vendor");
    let ggml = vendor.join("ggml");
    let ggml_inc = ggml.join("include");
    let ggml_src = ggml.join("src");
    let ggml_cpu = ggml_src.join("ggml-cpu");
    let sv_dir = vendor.join("sensevoice");

    let target_arch = env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    let is_msvc = target_env == "msvc";
    let is_win_arm64_msvc = target_arch == "aarch64" && target_os == "windows" && is_msvc;

    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let version_header = out_dir.join("ggml_version_defines.h");
    std::fs::write(
        &version_header,
        "#ifndef GGML_VERSION\n#define GGML_VERSION \"0.9.5\"\n#endif\n#ifndef GGML_COMMIT\n#define GGML_COMMIT \"8086439a\"\n#endif\n",
    )
    .expect("write ggml_version_defines.h");

    println!("cargo:rerun-if-changed={}", sv_dir.display());
    println!("cargo:rerun-if-changed={}", ggml_inc.display());
    println!("cargo:rerun-if-changed={}", ggml_src.display());

    if target_os == "windows" {
        // ggml reads the CPU name from the registry.
        println!("cargo:rustc-link-lib=dylib=advapi32");
    }

    // Decide runtime SIMD dispatch strategy:
    // - macOS arm64: static dotprod (all Apple Silicon Macs support it)
    // - Android/Linux/iOS/Windows arm64: runtime dispatch between ARMv8-A base and ARMv8.2-A+dotprod
    // - x86_64 (all OSes): runtime dispatch between baseline x86-64 and AVX2+FMA+F16C
    // - armv7: NEON
    let dispatch_arm64_dotprod = target_arch == "aarch64" && target_os != "macos";
    let dispatch_x86_avx2 = target_arch == "x86_64";
    let is_arm = target_arch == "aarch64" || target_arch == "arm";
    let is_x86 = target_arch == "x86_64" || target_arch == "x86";

    // 1. C core files (baseline ISA flags so no unguarded instructions are emitted)
    let mut c_build = cc::Build::new();
    configure_common(
        &mut c_build,
        &ggml_inc,
        &ggml_src,
        &ggml_cpu,
        &sv_dir,
        &version_header,
    );
    if is_win_arm64_msvc {
        let compiler = c_build.get_compiler();
        assert!(
            compiler.is_like_clang_cl(),
            "Windows ARM64 ggml requires clang-cl.exe (upstream ggml does not support cl.exe for ARM64); got {}",
            compiler.path().display()
        );
        c_build.flag("/std:c11").flag("/clang:-march=armv8-a");
    } else if !is_msvc {
        c_build.flag("-std=c11");
    }
    if target_arch == "aarch64" {
        if target_os == "macos" {
            c_build.flag("-march=armv8.2-a+dotprod");
        } else if !is_msvc {
            c_build.flag("-march=armv8-a");
        }
    } else if target_arch == "arm" && !is_msvc {
        c_build.flag("-mfpu=neon");
    }
    c_build
        .file(ggml_src.join("ggml.c"))
        .file(ggml_src.join("ggml-alloc.c"))
        .file(ggml_src.join("ggml-quants.c"))
        .file(ggml_cpu.join("ggml-cpu.c"))
        .file(ggml_cpu.join("quants.c"));
    if is_arm {
        c_build.file(ggml_cpu.join("arch/arm/quants.c"));
    } else if is_x86 {
        c_build.file(ggml_cpu.join("arch/x86/quants.c"));
    } else {
        c_build.define("GGML_CPU_GENERIC", None);
    }
    c_build.compile("keytao_ggml_c");

    // 2. C++ core files + SenseVoice engine wrapper (baseline ISA flags)
    let mut cpp_build = cc::Build::new();
    cpp_build.cpp(true);
    configure_common(
        &mut cpp_build,
        &ggml_inc,
        &ggml_src,
        &ggml_cpu,
        &sv_dir,
        &version_header,
    );
    if is_msvc {
        cpp_build.flag("/std:c++17");
        if is_win_arm64_msvc {
            cpp_build.flag("/clang:-march=armv8-a");
        }
    } else {
        cpp_build.flag("-std=c++17");
    }
    if target_arch == "aarch64" {
        if target_os == "macos" {
            cpp_build.flag("-march=armv8.2-a+dotprod");
        } else if !is_msvc {
            cpp_build.flag("-march=armv8-a");
        }
    } else if target_arch == "arm" && !is_msvc {
        cpp_build.flag("-mfpu=neon");
    }
    if dispatch_arm64_dotprod {
        cpp_build.define("KEYTAO_SV_DISPATCH_ARM64_DOTPROD", None);
    } else if dispatch_x86_avx2 {
        cpp_build.define("KEYTAO_SV_DISPATCH_X86_AVX2", None);
    }
    cpp_build
        .file(ggml_src.join("ggml.cpp"))
        .file(ggml_src.join("ggml-backend.cpp"))
        .file(ggml_src.join("ggml-backend-meta.cpp"))
        .file(ggml_src.join("ggml-threading.cpp"))
        .file(ggml_cpu.join("ggml-cpu.cpp"))
        .file(ggml_cpu.join("binary-ops.cpp"))
        .file(ggml_cpu.join("unary-ops.cpp"))
        .file(ggml_cpu.join("ops.cpp"))
        .file(ggml_cpu.join("vec.cpp"))
        .file(ggml_cpu.join("traits.cpp"))
        .file(sv_dir.join("keytao_sensevoice.cpp"))
        .file(sv_dir.join("sgemm_dispatch.cpp"));
    if !dispatch_arm64_dotprod && !dispatch_x86_avx2 && target_arch != "arm" {
        cpp_build.file(ggml_cpu.join("llamafile/sgemm.cpp"));
    }
    cpp_build.compile("keytao_ggml_cpp");

    // 3. Hot matmul kernel variants compiled separately for runtime CPU dispatch
    if dispatch_arm64_dotprod {
        let mut base = cc::Build::new();
        base.cpp(true);
        configure_common(
            &mut base,
            &ggml_inc,
            &ggml_src,
            &ggml_cpu,
            &sv_dir,
            &version_header,
        );
        if is_win_arm64_msvc {
            base.flag("/std:c++17").flag("/clang:-march=armv8-a");
        } else if is_msvc {
            base.flag("/std:c++17");
        } else {
            base.flag("-std=c++17").flag("-march=armv8-a");
        }
        base.file(sv_dir.join("sgemm_base.cpp"))
            .compile("keytao_sgemm_base");

        let mut dot = cc::Build::new();
        dot.cpp(true);
        configure_common(
            &mut dot,
            &ggml_inc,
            &ggml_src,
            &ggml_cpu,
            &sv_dir,
            &version_header,
        );
        if is_win_arm64_msvc {
            dot.flag("/std:c++17")
                .flag("/clang:-march=armv8.2-a+dotprod");
        } else if is_msvc {
            dot.flag("/std:c++17").flag("/arch:armv8.2");
        } else {
            dot.flag("-std=c++17").flag("-march=armv8.2-a+dotprod");
        }
        dot.file(sv_dir.join("sgemm_dotprod.cpp"))
            .compile("keytao_sgemm_dotprod");
    } else if dispatch_x86_avx2 {
        let mut base = cc::Build::new();
        base.cpp(true);
        configure_common(
            &mut base,
            &ggml_inc,
            &ggml_src,
            &ggml_cpu,
            &sv_dir,
            &version_header,
        );
        if is_msvc {
            base.flag("/std:c++17");
        } else {
            base.flag("-std=c++17");
        }
        base.file(sv_dir.join("sgemm_base.cpp"))
            .compile("keytao_sgemm_base");

        let mut avx2 = cc::Build::new();
        avx2.cpp(true);
        configure_common(
            &mut avx2,
            &ggml_inc,
            &ggml_src,
            &ggml_cpu,
            &sv_dir,
            &version_header,
        );
        if is_msvc {
            avx2.flag("/std:c++17").flag("/arch:AVX2");
        } else {
            avx2.flag("-std=c++17")
                .flag("-mavx2")
                .flag("-mfma")
                .flag("-mf16c");
        }
        avx2.file(sv_dir.join("sgemm_avx2.cpp"))
            .compile("keytao_sgemm_avx2");
    }

    if target_os == "linux" {
        println!("cargo:rustc-link-lib=pthread");
        println!("cargo:rustc-link-lib=m");
    } else if target_os == "android" {
        println!("cargo:rustc-link-lib=log");
        println!("cargo:rustc-link-lib=m");
        println!("cargo:rustc-link-arg=-Wl,--gc-sections");
    }
}
