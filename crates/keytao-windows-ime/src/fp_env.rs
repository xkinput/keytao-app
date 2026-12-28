//! Save, normalize, and restore thread floating-point control state at host
//! callback boundaries.
//!
//! Host applications (for example EmEditor with DirectWrite) may invoke Windows
//! TSF COM callbacks or `wnd_proc` with SSE (or, on 32-bit x86, x87) floating-
//! point exceptions unmasked (such as `MXCSR = 0x1900`). Rust/LLVM generates
//! scalar and SIMD floating-point code under the standard IEEE-754 assumption
//! that all FP exceptions are masked and rounding is round-to-nearest-even.
//!
//! `with_masked_fp_exceptions` installs the canonical masked FP environment for
//! the duration of the callback—including panic unwinding—and restores the
//! host's exact prior register state on exit.

#[cfg(any(
    target_arch = "x86_64",
    all(target_arch = "x86", target_feature = "sse")
))]
pub(crate) const DEFAULT_MXCSR: u32 = 0x1F80;

#[cfg(any(
    target_arch = "x86_64",
    all(target_arch = "x86", target_feature = "sse")
))]
pub(crate) const MXCSR_STATUS_MASK: u32 = 0x003F;

#[cfg(all(target_arch = "x86", target_os = "windows"))]
pub(crate) const DEFAULT_X87_FCW: u16 = 0x027F;

#[cfg(all(target_arch = "x86", not(target_os = "windows")))]
pub(crate) const DEFAULT_X87_FCW: u16 = 0x037F;

#[cfg(any(target_arch = "x86_64", target_arch = "x86"))]
pub(crate) fn with_masked_fp_exceptions<T>(f: impl FnOnce() -> T) -> T {
    let _guard = FpEnvGuard::enter();
    call_protected(f)
}

#[cfg(not(any(target_arch = "x86_64", target_arch = "x86")))]
pub(crate) fn with_masked_fp_exceptions<T>(f: impl FnOnce() -> T) -> T {
    f()
}

#[cfg(any(target_arch = "x86_64", target_arch = "x86"))]
#[inline(never)]
fn call_protected<T>(f: impl FnOnce() -> T) -> T {
    // Prevent LLVM from inferring `readnone`/`speculatable` on `call_protected`
    // and reordering it before `FpEnvGuard::enter` or after `FpEnvGuard::drop`.
    compiler_fp_barrier();
    let result = f();
    compiler_fp_barrier();
    result
}

#[cfg(any(target_arch = "x86_64", target_arch = "x86"))]
#[inline(always)]
fn compiler_fp_barrier() {
    unsafe {
        core::arch::asm!("", options(nostack, preserves_flags));
    }
}

#[cfg(any(target_arch = "x86_64", target_arch = "x86"))]
struct FpEnvGuard {
    #[cfg(any(target_arch = "x86_64", target_feature = "sse"))]
    restore_mxcsr: Option<u32>,
    #[cfg(target_arch = "x86")]
    restore_x87_fcw: Option<u16>,
}

#[cfg(any(target_arch = "x86_64", target_arch = "x86"))]
impl FpEnvGuard {
    #[inline(never)]
    fn enter() -> Self {
        #[cfg(any(target_arch = "x86_64", target_feature = "sse"))]
        let restore_mxcsr = unsafe {
            let saved = read_mxcsr();
            if (saved & !MXCSR_STATUS_MASK) != DEFAULT_MXCSR {
                write_mxcsr(DEFAULT_MXCSR);
                Some(saved)
            } else {
                None
            }
        };

        #[cfg(target_arch = "x86")]
        let restore_x87_fcw = unsafe {
            let saved = read_x87_fcw();
            if saved != DEFAULT_X87_FCW {
                write_x87_fcw(DEFAULT_X87_FCW);
                Some(saved)
            } else {
                None
            }
        };

        Self {
            #[cfg(any(target_arch = "x86_64", target_feature = "sse"))]
            restore_mxcsr,
            #[cfg(target_arch = "x86")]
            restore_x87_fcw,
        }
    }
}

#[cfg(any(target_arch = "x86_64", target_arch = "x86"))]
impl Drop for FpEnvGuard {
    fn drop(&mut self) {
        #[cfg(any(target_arch = "x86_64", target_feature = "sse"))]
        if let Some(saved) = self.restore_mxcsr {
            unsafe {
                // `LDMXCSR` never raises `#XM` from restored sticky status bits.
                write_mxcsr(saved);
            }
        }

        #[cfg(target_arch = "x86")]
        if let Some(saved) = self.restore_x87_fcw {
            unsafe {
                clear_and_write_x87_fcw(saved);
            }
        }
    }
}

#[cfg(any(
    target_arch = "x86_64",
    all(target_arch = "x86", target_feature = "sse")
))]
#[inline(never)]
pub(crate) unsafe fn read_mxcsr() -> u32 {
    let mut value: u32 = 0;
    core::arch::asm!(
        "stmxcsr dword ptr [{0}]",
        in(reg) &mut value,
        options(nostack, preserves_flags),
    );
    value
}

#[cfg(any(
    target_arch = "x86_64",
    all(target_arch = "x86", target_feature = "sse")
))]
#[inline(never)]
pub(crate) unsafe fn write_mxcsr(value: u32) {
    core::arch::asm!(
        "ldmxcsr dword ptr [{0}]",
        in(reg) &value,
        options(nostack, preserves_flags),
    );
}

#[cfg(target_arch = "x86")]
#[inline(never)]
pub(crate) unsafe fn read_x87_fcw() -> u16 {
    let mut value: u16 = 0;
    core::arch::asm!(
        "fnstcw word ptr [{0}]",
        in(reg) &mut value,
        options(nostack, preserves_flags),
    );
    value
}

#[cfg(target_arch = "x86")]
#[inline(never)]
pub(crate) unsafe fn write_x87_fcw(value: u16) {
    core::arch::asm!(
        "fldcw word ptr [{0}]",
        in(reg) &value,
        options(nostack, preserves_flags),
    );
}

#[cfg(target_arch = "x86")]
#[inline(never)]
unsafe fn clear_and_write_x87_fcw(value: u16) {
    // Clear sticky x87 exception flags accumulated while masked so restoring an
    // unmasked host control word does not trigger a delayed `#MF` on the host's
    // next waiting x87 instruction.
    core::arch::asm!(
        "fnclex",
        "fldcw word ptr [{0}]",
        in(reg) &value,
        options(nostack, preserves_flags),
    );
}
