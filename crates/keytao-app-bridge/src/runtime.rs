use crate::{api::types::*, frb_generated::StreamSink, host::BridgeHost};
use keytao_app_core::ime_host::ImeHost;
use keytao_app_core::{AppEnv, Core, CoreEvent, EventSink, Platform};
use keytao_core::DeployStep;
use std::{
    path::PathBuf,
    sync::{Arc, Mutex, OnceLock},
};

static STATE: OnceLock<BridgeState> = OnceLock::new();
static INIT_LOCK: Mutex<()> = Mutex::new(());

pub(crate) struct BridgeState {
    pub core: Arc<Core>,
    pub host: BridgeHost,
    pub events: Arc<BridgeEvents>,
    pub install_lock: tokio::sync::Mutex<()>,
    pub sync_lock: tokio::sync::Mutex<()>,
}

pub(crate) fn state() -> Result<&'static BridgeState, String> {
    STATE
        .get()
        .ok_or_else(|| "Core is not initialized; call init_core first".into())
}

fn desktop_voice_supported(platform: Platform) -> bool {
    match platform {
        Platform::MacOs | Platform::Linux => true,
        Platform::Windows => {
            #[cfg(target_os = "windows")]
            {
                keytao_app_core::ime_status::windows::supports_voice_helper()
            }
            #[cfg(not(target_os = "windows"))]
            {
                true
            }
        }
        Platform::Android | Platform::Ios => false,
    }
}

pub(crate) fn initialize(config: BridgeConfig) -> Result<BridgeInfo, String> {
    let _guard = INIT_LOCK
        .lock()
        .map_err(|_| "Core initialization lock poisoned")?;
    let root = BridgeHost::resolve_root(config.user_root_override.as_deref())?;
    let habits_dir = match config.input_habits_dir_override.as_deref() {
        Some(dir) if !dir.trim().is_empty() => absolute_dir(dir)?,
        _ => root.clone(),
    };
    let platform = match config.platform {
        BridgePlatform::Windows => Platform::Windows,
        BridgePlatform::MacOs => Platform::MacOs,
        BridgePlatform::Linux => Platform::Linux,
        BridgePlatform::Android => Platform::Android,
        BridgePlatform::Ios => Platform::Ios,
    };
    let env = AppEnv {
        data_dir: absolute_dir(&config.data_dir)?,
        cache_dir: absolute_dir(&config.cache_dir)?,
        resource_dir: absolute_dir(&config.resource_dir)?,
        app_version: config.app_version.clone(),
        platform,
    };
    if let Some(state) = STATE.get() {
        let current = state.core.env();
        let current_root = state.host.user_root()?;
        let current_habits_dir = state.host.input_habits_dir()?;
        if current.data_dir != env.data_dir
            || current.cache_dir != env.cache_dir
            || current.resource_dir != env.resource_dir
            || current.platform != env.platform
            || current_root != root
            || current_habits_dir != habits_dir
        {
            return Err("Core is already initialized; restart the process to change config".into());
        }
        let preferences = state.core.state();
        return Ok(BridgeInfo {
            platform: config.platform,
            app_version: current.app_version.clone(),
            user_root: current_root.to_string_lossy().into_owned(),
            bundled_scheme_directory: Some(
                keytao_app_core::deploy::deploy_shared_data_dir(&state.core, &current_root)
                    .to_string_lossy()
                    .into_owned(),
            ),
            app_update_prereleases: keytao_app_core::update::includes_prereleases(&state.core),
            app_update_runtime: keytao_app_core::update::update_runtime_str(&state.core)
                .to_string(),
            website_origin: preferences.website_origin,
            website_hidden: preferences.website_hidden,
            reduce_motion: preferences.reduce_motion,
            desktop_voice_supported: desktop_voice_supported(current.platform),
        });
    }
    keytao_core::runtime_log::init_desktop_app(&root);
    keytao_core::runtime_log::AppOperation::run("bridge_initialize", || {
        let events = Arc::new(BridgeEvents::default());
        let core = Core::new(env, events.clone()).map_err(|error| error.to_string())?;
        core.set_ios_prediction_auth_root(root.clone());
        core.initialize_onboarding(Some(root.clone()))
            .map_err(|error| error.to_string())?;
        #[cfg(target_os = "windows")]
        keytao_app_core::logs::sync_windows_runtime_log_settings(&root);
        let preferences = core.state();
        let info = BridgeInfo {
            platform: config.platform,
            app_version: config.app_version,
            user_root: root.to_string_lossy().into_owned(),
            bundled_scheme_directory: Some(
                keytao_app_core::deploy::deploy_shared_data_dir(&core, &root)
                    .to_string_lossy()
                    .into_owned(),
            ),
            app_update_prereleases: keytao_app_core::update::includes_prereleases(&core),
            app_update_runtime: keytao_app_core::update::update_runtime_str(&core).to_string(),
            website_origin: preferences.website_origin,
            website_hidden: preferences.website_hidden,
            reduce_motion: preferences.reduce_motion,
            desktop_voice_supported: desktop_voice_supported(platform),
        };
        let host = BridgeHost::new(core.clone(), root, habits_dir);
        STATE
            .set(BridgeState {
                core,
                host,
                events,
                install_lock: tokio::sync::Mutex::new(()),
                sync_lock: tokio::sync::Mutex::new(()),
            })
            .map_err(|_| "Core is already initialized")?;
        Ok(info)
    })
}

pub(crate) fn absolute_dir(value: &str) -> Result<PathBuf, String> {
    let path = PathBuf::from(value);
    if !path.is_absolute() {
        return Err("Bridge directories must be non-empty absolute paths".into());
    }
    Ok(path)
}

// Core exposes some response fields only through its serialization contract.
pub(crate) fn dto<T: serde::de::DeserializeOwned>(
    value: impl serde::Serialize,
) -> Result<T, String> {
    let value = serde_json::to_value(value).map_err(|error| error.to_string())?;
    serde_json::from_value(value).map_err(|error| error.to_string())
}

#[derive(Default)]
pub(crate) struct BridgeEvents(Mutex<Option<StreamSink<BridgeEvent>>>);

impl BridgeEvents {
    pub fn register(&self, sink: StreamSink<BridgeEvent>) -> Result<(), String> {
        let mut current = self.0.lock().map_err(|_| "Event stream lock poisoned")?;
        sink.add(BridgeEvent {
            kind: BridgeEventKind::Ready,
            install_progress: None,
            cloud_transfer_progress: None,
            deploy_progress: None,
            windows_ime_status: None,
        })
        .map_err(|error| error.to_string())?;
        *current = Some(sink);
        Ok(())
    }
}

impl EventSink for BridgeEvents {
    fn emit(&self, event: CoreEvent) {
        let mut current = self.0.lock().unwrap_or_else(|error| error.into_inner());
        if let Some(sink) = current.as_ref() {
            if sink.add(event.into()).is_err() {
                *current = None;
            }
        }
    }
}

impl From<CoreEvent> for BridgeEvent {
    fn from(event: CoreEvent) -> Self {
        let mut dto = Self {
            kind: BridgeEventKind::WindowsImeAction,
            install_progress: None,
            cloud_transfer_progress: None,
            deploy_progress: None,
            windows_ime_status: None,
        };
        match event {
            CoreEvent::InstallProgress(progress) => {
                dto.kind = BridgeEventKind::InstallProgress;
                dto.install_progress = Some(InstallProgressDto {
                    stage: progress.stage,
                    percent: progress.percent,
                    message: progress.message,
                });
            }
            CoreEvent::CloudTransferProgress(progress) => {
                dto.kind = BridgeEventKind::CloudTransferProgress;
                dto.cloud_transfer_progress = Some(CloudTransferProgressDto {
                    direction: progress.direction,
                    scheme_key: progress.scheme_key,
                    bytes_transferred: progress.bytes_transferred,
                    total_bytes: progress.total_bytes,
                });
            }
            CoreEvent::DeployProgress(progress) => {
                dto.kind = BridgeEventKind::DeployProgress;
                dto.deploy_progress = Some(DeployProgressDto {
                    package_key: progress.package_key,
                    package_name: progress.package_name,
                    index: progress.index,
                    total: progress.total,
                    step: match progress.step {
                        DeployStep::Materialize => DeployStepDto::Materialize,
                        DeployStep::Compile => DeployStepDto::Compile,
                        DeployStep::Validate => DeployStepDto::Validate,
                        DeployStep::Prune => DeployStepDto::Prune,
                        DeployStep::Skip => DeployStepDto::Skip,
                        DeployStep::Done => DeployStepDto::Done,
                        DeployStep::Failed => DeployStepDto::Failed,
                    },
                    error: progress.error,
                    legacy_message: progress.legacy_message,
                    queued_package_keys: progress.queued_package_keys,
                });
            }
            CoreEvent::WindowsImeStatus(status) => {
                dto.kind = BridgeEventKind::WindowsImeStatus;
                dto.windows_ime_status = Some(WindowsImeStatusDto {
                    packaged: status.packaged,
                    registered: status.registered,
                    registered_dll: status.registered_dll,
                    profile_enabled: status.profile_enabled,
                    registration_busy: status.registration_busy,
                    registration_state: status.registration_state,
                    registration_error: status.registration_error,
                    runtime_dir: status.runtime_dir,
                    registered_path: status.registered_path,
                    profile_status: status.profile_status,
                    message: status.message,
                });
            }
            CoreEvent::WindowsImeAction(()) => {}
        }
        dto
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cloud_transfer_progress_forwards_byte_counts_and_scheme() {
        let event: BridgeEvent =
            CoreEvent::CloudTransferProgress(keytao_app_core::events::CloudTransferProgress {
                direction: "upload".into(),
                scheme_key: "xmjd-feiding".into(),
                bytes_transferred: 65_536,
                total_bytes: 90_000,
            })
            .into();
        assert_eq!(event.kind, BridgeEventKind::CloudTransferProgress);
        let progress = event.cloud_transfer_progress.unwrap();
        assert_eq!(progress.direction, "upload");
        assert_eq!(progress.scheme_key, "xmjd-feiding");
        assert_eq!(progress.bytes_transferred, 65_536);
        assert_eq!(progress.total_bytes, 90_000);
        assert!(event.install_progress.is_none());
        assert!(event.deploy_progress.is_none());
        assert!(event.windows_ime_status.is_none());
    }

    #[test]
    fn desktop_voice_support_distinguishes_desktop_and_mobile_platforms() {
        assert!(desktop_voice_supported(Platform::MacOs));
        assert!(desktop_voice_supported(Platform::Linux));
        assert!(!desktop_voice_supported(Platform::Android));
        assert!(!desktop_voice_supported(Platform::Ios));
    }
}
