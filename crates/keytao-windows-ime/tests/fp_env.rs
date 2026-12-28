#[path = "../src/fp_env.rs"]
mod fp_env;

use std::panic::{catch_unwind, AssertUnwindSafe};

#[test]
fn returns_closure_value() {
    let value = fp_env::with_masked_fp_exceptions(|| 42_u32);
    assert_eq!(value, 42);
}

#[test]
fn propagates_panic() {
    let result = catch_unwind(AssertUnwindSafe(|| {
        fp_env::with_masked_fp_exceptions(|| -> () {
            panic!("boom");
        });
    }));
    assert!(result.is_err());
}

#[cfg(any(
    target_arch = "x86_64",
    all(target_arch = "x86", target_feature = "sse")
))]
mod sse_tests {
    use super::fp_env;
    use std::hint::black_box;
    use std::panic::{catch_unwind, AssertUnwindSafe};
    use std::sync::atomic::{AtomicBool, Ordering};

    struct RestoreMxcsrOnDrop(u32);

    impl RestoreMxcsrOnDrop {
        unsafe fn set(value: u32) -> Self {
            let original = fp_env::read_mxcsr();
            fp_env::write_mxcsr(value);
            Self(original)
        }
    }

    impl Drop for RestoreMxcsrOnDrop {
        fn drop(&mut self) {
            unsafe {
                fp_env::write_mxcsr(self.0);
            }
        }
    }

    #[inline(never)]
    fn clamp_pair(padding_x: f32, inline_gap: f32) -> (f32, f32) {
        (padding_x.clamp(7.0, 9.0), inline_gap.clamp(2.0, 4.0))
    }

    #[test]
    fn normalizes_unmasked_mxcsr_and_restores_host_state() {
        // 0x1900: EmEditor / DirectWrite unmasked IM/ZM/OM
        // 0x1920: unmasked IM/ZM/OM with sticky PE flag already set
        // 0x5900: unmasked + round toward +infinity (RC = 10)
        // 0x9940: unmasked + FTZ + DAZ
        for host_mxcsr in [0x1900_u32, 0x1920, 0x5900, 0x9940] {
            let _restore = unsafe { RestoreMxcsrOnDrop::set(host_mxcsr) };
            assert_eq!(unsafe { fp_env::read_mxcsr() }, host_mxcsr);

            let (nan_div, inf_div, overflow, clamped) = fp_env::with_masked_fp_exceptions(|| {
                assert_eq!(unsafe { fp_env::read_mxcsr() }, fp_env::DEFAULT_MXCSR);

                let nan_div = black_box(0.0_f32) / black_box(0.0_f32);
                let inf_div = black_box(1.0_f32) / black_box(0.0_f32);
                let overflow = black_box(f32::MAX) * black_box(2.0_f32);
                let clamped = clamp_pair(black_box(f32::NAN), black_box(3.5_f32));
                (nan_div, inf_div, overflow, clamped)
            });

            assert!(nan_div.is_nan());
            assert!(inf_div.is_infinite());
            assert!(overflow.is_infinite());
            assert!(clamped.0.is_nan());
            assert_eq!(clamped.1, 3.5_f32);
            assert_eq!(
                unsafe { fp_env::read_mxcsr() },
                host_mxcsr,
                "host MXCSR 0x{host_mxcsr:04X} must be restored verbatim"
            );
        }
    }

    #[test]
    fn fast_path_skips_ldmxcsr_when_only_sticky_flags_differ() {
        let host_mxcsr = fp_env::DEFAULT_MXCSR | 0x0020; // sticky PE bit only
        let _restore = unsafe { RestoreMxcsrOnDrop::set(host_mxcsr) };

        fp_env::with_masked_fp_exceptions(|| {
            let inside = unsafe { fp_env::read_mxcsr() };
            assert_eq!(inside & !fp_env::MXCSR_STATUS_MASK, fp_env::DEFAULT_MXCSR);
            assert_eq!(
                inside & 0x0020,
                0x0020,
                "fast path should not rewrite MXCSR when control bits are already default"
            );
        });

        assert_eq!(
            unsafe { fp_env::read_mxcsr() } & !fp_env::MXCSR_STATUS_MASK,
            fp_env::DEFAULT_MXCSR
        );
    }

    #[test]
    fn restores_mxcsr_on_panic_and_keeps_exceptions_masked_during_unwind() {
        let host_mxcsr = 0x1900_u32;
        let _restore = unsafe { RestoreMxcsrOnDrop::set(host_mxcsr) };
        let drop_ran = AtomicBool::new(false);

        struct UnwindProbe<'a>(&'a AtomicBool);

        impl Drop for UnwindProbe<'_> {
            fn drop(&mut self) {
                let current = unsafe { fp_env::read_mxcsr() };
                assert_eq!(current & !fp_env::MXCSR_STATUS_MASK, fp_env::DEFAULT_MXCSR);
                let nan = black_box(0.0_f32) / black_box(0.0_f32);
                assert!(nan.is_nan());
                self.0.store(true, Ordering::SeqCst);
            }
        }

        let caught = catch_unwind(AssertUnwindSafe(|| {
            fp_env::with_masked_fp_exceptions(|| -> () {
                let _probe = UnwindProbe(&drop_ran);
                panic!("unwind under unmasked host MXCSR");
            });
        }));

        assert!(caught.is_err());
        assert!(drop_ran.load(Ordering::SeqCst));
        assert_eq!(unsafe { fp_env::read_mxcsr() }, host_mxcsr);
    }

    #[test]
    fn handles_nested_and_reentrant_callbacks() {
        let outer_host = 0x1900_u32;
        let inner_host = 0x5900_u32;
        let _restore = unsafe { RestoreMxcsrOnDrop::set(outer_host) };

        fp_env::with_masked_fp_exceptions(|| {
            assert_eq!(unsafe { fp_env::read_mxcsr() }, fp_env::DEFAULT_MXCSR);

            // Simulate a host re-entry that temporarily alters MXCSR before
            // invoking another guarded KeyTao callback.
            unsafe { fp_env::write_mxcsr(inner_host) };
            fp_env::with_masked_fp_exceptions(|| {
                assert_eq!(unsafe { fp_env::read_mxcsr() }, fp_env::DEFAULT_MXCSR);
                let nan = black_box(0.0_f32) / black_box(0.0_f32);
                assert!(nan.is_nan());
            });
            assert_eq!(unsafe { fp_env::read_mxcsr() }, inner_host);
        });

        assert_eq!(unsafe { fp_env::read_mxcsr() }, outer_host);
    }
}

#[cfg(target_arch = "x86")]
mod x87_tests {
    use super::fp_env;
    use std::panic::{catch_unwind, AssertUnwindSafe};

    struct RestoreX87FcwOnDrop(u16);

    impl RestoreX87FcwOnDrop {
        unsafe fn set(value: u16) -> Self {
            let original = fp_env::read_x87_fcw();
            fp_env::write_x87_fcw(value);
            Self(original)
        }
    }

    impl Drop for RestoreX87FcwOnDrop {
        fn drop(&mut self) {
            unsafe {
                core::arch::asm!("fnclex", options(nostack, preserves_flags));
                fp_env::write_x87_fcw(self.0);
            }
        }
    }

    #[test]
    fn normalizes_unmasked_x87_fcw_and_clears_sticky_flags_before_restore() {
        let unmasked_ie = fp_env::DEFAULT_X87_FCW & !0x0001;
        let _restore = unsafe { RestoreX87FcwOnDrop::set(unmasked_ie) };
        assert_eq!(unsafe { fp_env::read_x87_fcw() }, unmasked_ie);

        fp_env::with_masked_fp_exceptions(|| {
            assert_eq!(unsafe { fp_env::read_x87_fcw() }, fp_env::DEFAULT_X87_FCW);
            // Generate a masked x87 invalid operation (0.0 / 0.0) so FSW.IE = 1.
            unsafe {
                core::arch::asm!(
                    "fldz",
                    "fldz",
                    "fdivp st(1), st(0)",
                    "fstp st(0)",
                    options(nostack, preserves_flags),
                );
            }
        });

        assert_eq!(unsafe { fp_env::read_x87_fcw() }, unmasked_ie);
        // Without `fnclex` prior to `fldcw`, `fwait` would raise a delayed #MF.
        unsafe {
            core::arch::asm!("fwait", options(nostack, preserves_flags));
        }
    }

    #[test]
    fn restores_x87_fcw_on_panic() {
        let unmasked_ie = fp_env::DEFAULT_X87_FCW & !0x0001;
        let _restore = unsafe { RestoreX87FcwOnDrop::set(unmasked_ie) };

        let caught = catch_unwind(AssertUnwindSafe(|| {
            fp_env::with_masked_fp_exceptions(|| -> () {
                assert_eq!(unsafe { fp_env::read_x87_fcw() }, fp_env::DEFAULT_X87_FCW);
                panic!("unwind under unmasked x87 FCW");
            });
        }));

        assert!(caught.is_err());
        assert_eq!(unsafe { fp_env::read_x87_fcw() }, unmasked_ie);
    }
}
