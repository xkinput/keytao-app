// Runtime SIMD dispatch for llamafile_sgemm.
// Compiled strictly with baseline ISA flags so feature probing never executes
// an unguarded instruction on older processors.

#include "keytao_sensevoice.h"
#include "llamafile/sgemm.h"

#include <atomic>
#include <cstdint>

#if defined(KEYTAO_SV_DISPATCH_ARM64_DOTPROD)
#if defined(__linux__) || defined(__ANDROID__)
#include <sys/auxv.h>
#ifndef HWCAP_ASIMDDP
#define HWCAP_ASIMDDP (1UL << 20)
#endif
#elif defined(__APPLE__)
#include <sys/sysctl.h>
#elif defined(_WIN32)
#include <windows.h>
#ifndef PF_ARM_V82_DP_INSTRUCTIONS_AVAILABLE
#define PF_ARM_V82_DP_INSTRUCTIONS_AVAILABLE 43
#endif
#endif
#endif

#if defined(KEYTAO_SV_DISPATCH_X86_AVX2)
#if defined(_MSC_VER)
#include <intrin.h>
#include <immintrin.h>
#else
#include <cpuid.h>
#endif
#endif

extern "C" {

#if defined(KEYTAO_SV_DISPATCH_ARM64_DOTPROD) || defined(KEYTAO_SV_DISPATCH_X86_AVX2)
bool keytao_llamafile_sgemm_base(
    const struct ggml_compute_params * params,
    int64_t m, int64_t n, int64_t k,
    const void * A, int64_t lda,
    const void * B, int64_t ldb,
    void * C, int64_t ldc,
    int Atype, int Btype, int Ctype);
#endif

#if defined(KEYTAO_SV_DISPATCH_ARM64_DOTPROD)
bool keytao_llamafile_sgemm_dotprod(
    const struct ggml_compute_params * params,
    int64_t m, int64_t n, int64_t k,
    const void * A, int64_t lda,
    const void * B, int64_t ldb,
    void * C, int64_t ldc,
    int Atype, int Btype, int Ctype);
#endif

#if defined(KEYTAO_SV_DISPATCH_X86_AVX2)
bool keytao_llamafile_sgemm_avx2(
    const struct ggml_compute_params * params,
    int64_t m, int64_t n, int64_t k,
    const void * A, int64_t lda,
    const void * B, int64_t ldb,
    void * C, int64_t ldc,
    int Atype, int Btype, int Ctype);
#endif

} // extern "C"

namespace {

#if defined(KEYTAO_SV_DISPATCH_ARM64_DOTPROD)
bool detect_arm64_dotprod() {
#if defined(__linux__) || defined(__ANDROID__)
    return (getauxval(AT_HWCAP) & HWCAP_ASIMDDP) != 0;
#elif defined(__APPLE__)
    int val = 0;
    size_t len = sizeof(val);
    return sysctlbyname("hw.optional.arm.FEAT_DotProd", &val, &len, nullptr, 0) == 0 && val != 0;
#elif defined(_WIN32)
    return IsProcessorFeaturePresent(PF_ARM_V82_DP_INSTRUCTIONS_AVAILABLE) != 0;
#else
    return false;
#endif
}

bool has_arm64_dotprod() {
    static const bool supported = detect_arm64_dotprod();
    return supported;
}
#endif

#if defined(KEYTAO_SV_DISPATCH_X86_AVX2)
bool detect_x86_avx2_fma_f16c() {
    uint32_t eax = 0, ebx = 0, ecx = 0, edx = 0;
#if defined(_MSC_VER)
    int regs[4] = {0, 0, 0, 0};
    __cpuid(regs, 0);
    if (regs[0] < 7) {
        return false;
    }
    __cpuid(regs, 1);
    ecx = static_cast<uint32_t>(regs[2]);
    const bool osxsave = (ecx & (1u << 27)) != 0;
    const bool avx = (ecx & (1u << 28)) != 0;
    const bool fma = (ecx & (1u << 12)) != 0;
    const bool f16c = (ecx & (1u << 29)) != 0;
    if (!osxsave || !avx || !fma || !f16c) {
        return false;
    }
    const uint64_t xcr0 = _xgetbv(0);
    if ((xcr0 & 0x6u) != 0x6u) {
        return false;
    }
    __cpuidex(regs, 7, 0);
    ebx = static_cast<uint32_t>(regs[1]);
    return (ebx & (1u << 5)) != 0;
#else
    if (__get_cpuid_max(0, nullptr) < 7) {
        return false;
    }
    __cpuid(1, eax, ebx, ecx, edx);
    const bool osxsave = (ecx & (1u << 27)) != 0;
    const bool avx = (ecx & (1u << 28)) != 0;
    const bool fma = (ecx & (1u << 12)) != 0;
    const bool f16c = (ecx & (1u << 29)) != 0;
    if (!osxsave || !avx || !fma || !f16c) {
        return false;
    }
    uint32_t xcr0_lo = 0, xcr0_hi = 0;
    __asm__ __volatile__("xgetbv" : "=a"(xcr0_lo), "=d"(xcr0_hi) : "c"(0));
    if ((xcr0_lo & 0x6u) != 0x6u) {
        return false;
    }
    __cpuid_count(7, 0, eax, ebx, ecx, edx);
    return (ebx & (1u << 5)) != 0;
#endif
}

bool has_x86_avx2() {
    static const bool supported = detect_x86_avx2_fma_f16c();
    return supported;
}
#endif

} // namespace

#if defined(KEYTAO_SV_DISPATCH_ARM64_DOTPROD) || defined(KEYTAO_SV_DISPATCH_X86_AVX2)
extern "C" bool llamafile_sgemm(
    const struct ggml_compute_params * params,
    int64_t m, int64_t n, int64_t k,
    const void * A, int64_t lda,
    const void * B, int64_t ldb,
    void * C, int64_t ldc,
    int Atype, int Btype, int Ctype) {
    try {
#if defined(KEYTAO_SV_DISPATCH_ARM64_DOTPROD)
        if (has_arm64_dotprod()) {
            return keytao_llamafile_sgemm_dotprod(params, m, n, k, A, lda, B, ldb, C, ldc, Atype, Btype, Ctype);
        }
        return keytao_llamafile_sgemm_base(params, m, n, k, A, lda, B, ldb, C, ldc, Atype, Btype, Ctype);
#elif defined(KEYTAO_SV_DISPATCH_X86_AVX2)
        if (has_x86_avx2()) {
            return keytao_llamafile_sgemm_avx2(params, m, n, k, A, lda, B, ldb, C, ldc, Atype, Btype, Ctype);
        }
        return keytao_llamafile_sgemm_base(params, m, n, k, A, lda, B, ldb, C, ldc, Atype, Btype, Ctype);
#endif
    } catch (...) {
        return false;
    }
}
#endif

extern "C" const char * keytao_sv_simd_variant(void) {
    try {
#if defined(KEYTAO_SV_DISPATCH_ARM64_DOTPROD)
        return has_arm64_dotprod() ? "arm64-dotprod-runtime" : "arm64-base-runtime";
#elif defined(KEYTAO_SV_DISPATCH_X86_AVX2)
        return has_x86_avx2() ? "x86_64-avx2-runtime" : "x86_64-base-runtime";
#elif defined(__aarch64__) && defined(__ARM_FEATURE_DOTPROD)
        return "arm64-dotprod-static";
#elif defined(__ARM_NEON)
        return "arm-neon-static";
#else
        return "generic";
#endif
    } catch (...) {
        return "unknown";
    }
}
