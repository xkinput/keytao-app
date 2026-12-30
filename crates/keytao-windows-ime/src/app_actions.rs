//! Launch the settings app outside the host application's input thread.

use windows::{
    core::{w, Error, Result, HSTRING, PCWSTR},
    Win32::{
        Foundation::E_FAIL,
        System::Com::{
            CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE,
        },
        UI::{
            Shell::{ShellExecuteExW, SEE_MASK_FLAG_NO_UI, SEE_MASK_NOASYNC, SHELLEXECUTEINFOW},
            WindowsAndMessaging::SW_SHOWNORMAL,
        },
    },
};

use crate::{globals::DllActivityGuard, guard};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum AppAction {
    OpenApp,
    Redeploy,
    WordWindow,
    AiAssistant,
    AiLiveTranslate,
    AiLivePolish,
    VoiceModelDownload,
    MicrophoneSettings,
}

impl From<keytao_core::ai_shortcuts::AiShortcutAction> for AppAction {
    fn from(action: keytao_core::ai_shortcuts::AiShortcutAction) -> Self {
        match action {
            keytao_core::ai_shortcuts::AiShortcutAction::Assistant => Self::AiAssistant,
            keytao_core::ai_shortcuts::AiShortcutAction::LiveTranslate => Self::AiLiveTranslate,
            keytao_core::ai_shortcuts::AiShortcutAction::LivePolish => Self::AiLivePolish,
        }
    }
}

impl AppAction {
    pub(crate) fn uri(self) -> &'static str {
        match self {
            Self::OpenApp => "keytao://ime/open",
            Self::Redeploy => "keytao://ime/redeploy",
            Self::WordWindow => "keytao://ime/quick-add",
            Self::AiAssistant => "keytao://ime/ai-assistant",
            Self::AiLiveTranslate => "keytao://ime/ai-assistant?mode=translate&live=1",
            Self::AiLivePolish => "keytao://ime/ai-assistant?mode=polish&live=1",
            Self::VoiceModelDownload => "keytao://ime/voice",
            Self::MicrophoneSettings => "ms-settings:privacy-microphone",
        }
    }
}

pub(crate) fn launch_action(action: AppAction) -> Result<()> {
    keytao_core::rt_log!(
        keytao_core::runtime_log::Level::Info,
        "ui",
        "app_action_launch",
        action = action.uri()
    );
    spawn_action(action, |action| open_action_uri(action.uri())).map(|_| ())
}

pub(crate) fn launch_word_action(
    request: keytao_core::lua_action::LuaActionRequest,
    insert: bool,
) -> Result<()> {
    let path = if insert {
        "insert-code-word"
    } else {
        "edit-code-order"
    };
    let query = form_urlencoded::Serializer::new(String::new())
        .extend_pairs(
            [
                ("packageKey", request.package_key),
                ("schema", request.schema),
                ("code", request.code),
                ("word", request.word),
            ]
            .into_iter()
            .filter_map(|(name, value)| value.map(|value| (name, value))),
        )
        .finish();
    spawn_action(AppAction::WordWindow, move |_| {
        open_action_uri(&format!("keytao://ime/{path}?{query}"))
    })
    .map(|_| ())
}

pub(crate) fn launch_staged_word_action(
    request: keytao_core::lua_action::LuaActionRequest,
) -> Result<()> {
    spawn_action(AppAction::WordWindow, move |action| {
        let root = keytao_core::default_user_data_dir()
            .ok_or_else(|| Error::new(E_FAIL, "KeyTao user directory is unavailable"))?;
        keytao_core::lua_action::stage_quick_add_action(&root, &request).map_err(|error| {
            Error::new(E_FAIL, format!("Could not queue candidate action: {error}"))
        })?;
        open_action_uri(action.uri())
    })
    .map(|_| ())
}

fn spawn_action(
    action: AppAction,
    execute: impl FnOnce(AppAction) -> Result<()> + Send + 'static,
) -> Result<std::thread::JoinHandle<()>> {
    // Acquire before spawning: COM can release the menu object as soon as its
    // callback returns. Keep the TIP alive until all worker code has finished.
    let dll_guard = DllActivityGuard::new();
    std::thread::Builder::new()
        .name("keytao-app-action".into())
        .spawn(move || {
            let _dll_guard = dll_guard;
            if let Err(error) = guard(|| execute(action)) {
                keytao_core::rt_log!(
                    keytao_core::runtime_log::Level::Info,
                    "error",
                    "app_action_launch_failed",
                    action = action.uri(),
                    hresult = format!("0x{:08X}", error.code().0 as u32),
                    msg = error.to_string()
                );
            }
        })
        .map_err(|error| {
            Error::new(
                E_FAIL,
                format!("Unable to queue KeyTao app action: {error}"),
            )
        })
}

fn open_action_uri(uri: &str) -> Result<()> {
    // Shell handlers can use COM. This fresh worker owns its apartment and
    // never inherits the host's TSF context, engine or foreground editor.
    unsafe {
        CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE).ok()?;
    }
    struct ComApartment;
    impl Drop for ComApartment {
        fn drop(&mut self) {
            unsafe { CoUninitialize() };
        }
    }
    let _apartment = ComApartment;
    let uri = HSTRING::from(uri);
    let mut info = SHELLEXECUTEINFOW {
        cbSize: std::mem::size_of::<SHELLEXECUTEINFOW>() as u32,
        fMask: SEE_MASK_FLAG_NO_UI | SEE_MASK_NOASYNC,
        lpVerb: w!("open"),
        lpFile: PCWSTR(uri.as_ptr()),
        nShow: SW_SHOWNORMAL.0,
        ..Default::default()
    };
    // Paths are fixed; candidate fields are encoded as query values.
    unsafe { ShellExecuteExW(&mut info) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::mpsc, time::Duration};

    #[test]
    fn menu_action_returns_while_launcher_waits_on_its_own_thread() {
        let caller = std::thread::current().id();
        let (started_tx, started_rx) = mpsc::channel();
        let (finish_tx, finish_rx) = mpsc::channel();
        let worker = spawn_action(AppAction::Redeploy, move |action| {
            started_tx
                .send((std::thread::current().id(), action))
                .unwrap();
            finish_rx.recv_timeout(Duration::from_secs(5)).unwrap();
            Ok(())
        })
        .unwrap();
        let (worker_id, action) = started_rx.recv_timeout(Duration::from_secs(5)).unwrap();
        assert_ne!(worker_id, caller);
        assert_eq!(action, AppAction::Redeploy);
        assert!(!worker.is_finished());
        finish_tx.send(()).unwrap();
        worker.join().unwrap();
    }

    #[test]
    fn voice_action_uris_match_contract() {
        assert_eq!(AppAction::VoiceModelDownload.uri(), "keytao://ime/voice");
        assert_eq!(
            AppAction::MicrophoneSettings.uri(),
            "ms-settings:privacy-microphone"
        );
    }
}
