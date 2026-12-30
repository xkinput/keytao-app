//! DLL entry point and exported COM/IME functions.
//!
//! Windows TSF TIP architecture (mirrors keytao-linux-ime structure):
//!
//!   DllGetClassObject            — returns ClassFactory
//!   ClassFactory::CreateInstance — creates TextService COM object
//!   ITfTextInputProcessor::Activate  — registers KeyEventSink + ThreadMgrSink
//!   ITfKeyEventSink::OnKeyDown       — engine.process_key → update panel
//!
//! Build:   cargo build --target x86_64-pc-windows-msvc --release
//! Install: regsvr32 keytao_windows_ime.dll

#![cfg(target_os = "windows")]
#![allow(non_snake_case)]

mod accessible_caret;
mod ai_key_tracker;
mod app_actions;
mod appcontainer;
mod candidate_ui;
mod candidate_win;
mod chord_state_refresh;
mod color_emoji;
mod composition_rules;
mod deferred_keys;
mod display_attribute;
mod edit_session;
pub mod engine_backend;
use keytao_ime_ipc::engine_config;
mod engine_host;
mod engine_pipe;
pub mod engine_status;
mod fp_env;
mod globals;
mod input_context;
mod key_event_sink;
mod key_map;
mod language_bar;
mod outline_font;
mod panel;
mod panel_anchor;
mod panel_placement;
pub mod pipe_security;
mod preserved_keys;
mod registration;
mod solo_shift;
mod state;
mod text_service;
mod voice_bar_paint;
mod voice_runtime;
mod voice_state;
mod voice_win;

#[doc(hidden)]
pub use panel::{clear_font_cache, load_font};

use std::path::PathBuf;
use windows::{
    core::{Interface, Result, GUID, HRESULT},
    Win32::{
        Foundation::{
            BOOL, E_POINTER, E_UNEXPECTED, HANDLE, HMODULE, RPC_E_CHANGED_MODE, S_FALSE, S_OK,
        },
        System::Com::{
            CoInitializeEx, CoTaskMemFree, CoUninitialize, IClassFactory, COINIT_MULTITHREADED,
        },
        System::LibraryLoader::DisableThreadLibraryCalls,
        UI::Shell::{
            FOLDERID_LocalAppData, SHGetKnownFolderPath, KF_FLAG_FORCE_PACKAGE_REDIRECTION,
        },
    },
};

use globals::{can_unload, DLL_INSTANCE};
use text_service::ClassFactory;

pub(crate) fn guard<T>(f: impl FnOnce() -> Result<T>) -> Result<T> {
    fp_env::with_masked_fp_exceptions(|| {
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(f))
            .unwrap_or_else(|_| Err(E_UNEXPECTED.into()))
    })
}

// ── Well-known GUIDs ──────────────────────────────────────────────────────────

/// TextService CLSID — {4A5C6D7E-8F90-1A2B-3C4D-5E6F7A8B9C0D}
pub const CLSID_TEXT_SERVICE: GUID = GUID {
    data1: 0x4A5C6D7E,
    data2: 0x8F90,
    data3: 0x1A2B,
    data4: [0x3C, 0x4D, 0x5E, 0x6F, 0x7A, 0x8B, 0x9C, 0x0D],
};

/// Language profile GUID — {1B2C3D4E-5F60-7A8B-9C0D-1E2F3A4B5C6D}
pub const GUID_PROFILE: GUID = GUID {
    data1: 0x1B2C3D4E,
    data2: 0x5F60,
    data3: 0x7A8B,
    data4: [0x9C, 0x0D, 0x1E, 0x2F, 0x3A, 0x4B, 0x5C, 0x6D],
};

/// Simplified Chinese (zh-CN)
pub const LANGID_CHINESE_SIMPLIFIED: u16 = 0x0804;

/// Branding icon resource embedded in keytao_windows_ime.dll.
pub const PROFILE_ICON_INDEX: u32 = 0;

/// Display attribute used for active KeyTao composition text.
pub const GUID_DISPLAY_ATTRIBUTE_INPUT: GUID = GUID {
    data1: 0x9d1c2d2e,
    data2: 0x241c,
    data3: 0x4df3,
    data4: [0xb0, 0x63, 0x29, 0x2d, 0x4c, 0xe3, 0x7b, 0x91],
};

/// Display attribute used for the candidate preview in hidden mode.
pub const GUID_DISPLAY_ATTRIBUTE_CONVERTED: GUID = GUID {
    data1: 0xb3ad4ee6,
    data2: 0x862d,
    data3: 0x4f59,
    data4: [0x81, 0x9a, 0x75, 0xe4, 0x8c, 0x2d, 0x64, 0xa0],
};

/// Windows Input Indicator identifies the tray's mode button by this GUID.
pub const GUID_LANG_BAR_INPUT_MODE: GUID = windows::Win32::UI::TextServices::GUID_LBI_INPUTMODE;

pub const MODE_ICON_CHINESE_RESOURCE_ID: u32 = 2;
pub const MODE_ICON_ENGLISH_RESOURCE_ID: u32 = 3;

// ── DLL entry ─────────────────────────────────────────────────────────────────

#[no_mangle]
pub extern "system" fn DllMain(hinstance: HMODULE, reason: u32, _: *mut ()) -> BOOL {
    guard(|| {
        const DLL_PROCESS_ATTACH: u32 = 1;
        if reason == DLL_PROCESS_ATTACH {
            let _ = DLL_INSTANCE.set(hinstance.0 as _);
            unsafe {
                let _ = DisableThreadLibraryCalls(hinstance);
            }
        }
        Ok(())
    })
    .map_or(BOOL::from(false), |_| BOOL::from(true))
}

fn appcontainer_log_root() -> Option<PathBuf> {
    unsafe {
        let initialized = CoInitializeEx(None, COINIT_MULTITHREADED);
        if initialized.is_err() && initialized != RPC_E_CHANGED_MODE {
            return None;
        }
        let path = SHGetKnownFolderPath(
            &FOLDERID_LocalAppData,
            KF_FLAG_FORCE_PACKAGE_REDIRECTION,
            HANDLE::default(),
        )
        .ok()
        .and_then(|value| {
            let text = value.to_string();
            CoTaskMemFree(Some(value.0.cast()));
            text.ok()
        });
        if initialized.is_ok() {
            CoUninitialize();
        }
        path.map(|path| PathBuf::from(path).join("KeyTao"))
    }
}

fn init_runtime_log() {
    use keytao_core::runtime_log::{init_with_settings_path, SETTINGS_FILE};

    // Keep thread creation and user-directory lookup outside DllMain's loader lock.
    let (user_dir, settings_path) = if matches!(appcontainer::is_appcontainer(), Ok(true)) {
        let (Some(private_root), Ok(public_root)) =
            (appcontainer_log_root(), appcontainer::public_schema_root())
        else {
            return;
        };
        (private_root, Some(public_root.join(SETTINGS_FILE)))
    } else {
        let Some(user_dir) = keytao_core::default_user_data_dir() else {
            return;
        };
        (user_dir, None)
    };
    // The writer outlives COM objects. Pin before starting it.
    if globals::pin_module().is_ok() {
        init_with_settings_path(&user_dir, "windows-ime", settings_path.as_deref());
    }
}

// ── COM DLL exports ───────────────────────────────────────────────────────────

#[no_mangle]
/// # Safety
///
/// COM must pass valid GUID pointers and a writable output pointer.
pub unsafe extern "system" fn DllGetClassObject(
    rclsid: *const GUID,
    riid: *const GUID,
    ppv: *mut *mut std::ffi::c_void,
) -> HRESULT {
    guard(|| unsafe {
        if rclsid.is_null() || riid.is_null() || ppv.is_null() {
            return Err(E_POINTER.into());
        }
        *ppv = std::ptr::null_mut();
        let clsid = &*rclsid;
        if *clsid != CLSID_TEXT_SERVICE {
            return Err(windows::Win32::Foundation::CLASS_E_CLASSNOTAVAILABLE.into());
        }
        init_runtime_log();
        let factory: IClassFactory = ClassFactory::new().into();
        factory.query(riid, ppv as *mut _).ok()
    })
    .map(|_| S_OK)
    .unwrap_or_else(|error| error.code())
}

#[no_mangle]
pub extern "system" fn DllCanUnloadNow() -> HRESULT {
    guard(|| Ok(if can_unload() { S_OK } else { S_FALSE })).unwrap_or(E_UNEXPECTED)
}

#[no_mangle]
pub extern "system" fn DllRegisterServer() -> HRESULT {
    guard(|| {
        init_runtime_log();
        state::append_diagnostic("DllRegisterServer started");
        match registration::register() {
            Ok(()) => {
                state::append_diagnostic("DllRegisterServer succeeded");
                Ok(S_OK)
            }
            Err(error) => {
                state::append_diagnostic(format!(
                    "DllRegisterServer failed: {} (0x{:08x})",
                    error,
                    error.code().0 as u32
                ));
                let _ = registration::unregister();
                Ok(error.code())
            }
        }
    })
    .unwrap_or(E_UNEXPECTED)
}

#[no_mangle]
pub extern "system" fn DllUnregisterServer() -> HRESULT {
    guard(registration::unregister)
        .map(|_| S_OK)
        .unwrap_or_else(|error| error.code())
}
