use crate::CoreError;
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    io::ErrorKind,
    path::Path,
};

pub(crate) const STATE_FILE: &str = "app-state.json";

#[derive(Serialize)]
pub struct OnboardingState {
    pub completed: bool,
}

pub(crate) fn should_complete_onboarding(first_run: bool, local_scheme_installed: bool) -> bool {
    first_run && local_scheme_installed
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn legacy_installed_scheme_migrates_and_saves_only_package_state() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join(STATE_FILE),
            r#"{
                "auth_token": "test-token",
                "user": {"id": 7},
                "onboarding_completed": true,
                "legacy_imported": true,
                "installed_scheme": "xmjd-feiding",
                "installed_scheme_version": "v1"
            }"#,
        )
        .unwrap();

        let state = AppState::load(dir.path()).unwrap();
        state.save(dir.path()).unwrap();
        let saved: serde_json::Value =
            serde_json::from_slice(&fs::read(dir.path().join(STATE_FILE)).unwrap()).unwrap();
        assert_eq!(
            saved["installed_packages"],
            serde_json::json!({"xmjd-feiding": {"version": "v1"}})
        );
        assert_eq!(saved["active_scheme"], "xmjd-feiding");
        assert!(saved.get("installed_scheme").is_none());
        assert!(saved.get("installed_scheme_version").is_none());
        assert_eq!(saved["auth_token"], "test-token");
        assert_eq!(saved["user"], serde_json::json!({"id": 7}));
        assert_eq!(saved["onboarding_initialized"], true);
        assert!(AppState::load(dir.path()).unwrap() == state);
        assert!(serde_json::from_str::<AppState>("{}").is_err());
    }

    #[test]
    fn state_without_installed_scheme_deserializes() {
        let state: AppState = serde_json::from_str(
            r#"{
                "auth_token": "test-token",
                "user": {"id": 7},
                "onboarding_completed": true,
                "onboarding_initialized": true,
                "legacy_imported": true
            }"#,
        )
        .unwrap();
        assert!(state.installed_packages.is_empty());
        assert!(state.active_scheme.is_none());
        assert_eq!(state.app_update_prereleases, None);
        assert!(!state.reduce_motion);
    }

    #[test]
    fn reduce_motion_survives_restart() {
        let dir = tempfile::tempdir().unwrap();
        let state = AppState {
            reduce_motion: true,
            ..AppState::default()
        };
        state.save(dir.path()).unwrap();
        assert!(AppState::load(dir.path()).unwrap().reduce_motion);
    }

    #[test]
    fn old_user_rule_requires_first_run_and_installed_scheme() {
        assert!(should_complete_onboarding(true, true));
        assert!(!should_complete_onboarding(true, false));
        assert!(!should_complete_onboarding(false, true));
        assert!(!should_complete_onboarding(false, false));
    }

    #[test]
    fn dismissed_scheme_versions_survive_save_and_legacy_state_defaults_empty() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join(STATE_FILE),
            r#"{"auth_token":null,"user":null,"onboarding_completed":true,"legacy_imported":true,"dismissed_scheme_updates":{"xmjd":"20261105"}}"#,
        ).unwrap();
        let state = AppState::load(dir.path()).unwrap();
        state.save(dir.path()).unwrap();
        let saved: serde_json::Value =
            serde_json::from_slice(&fs::read(dir.path().join(STATE_FILE)).unwrap()).unwrap();
        assert_eq!(
            saved["dismissed_scheme_updates"],
            serde_json::json!({"xmjd":"20261105"})
        );
        fs::write(
            dir.path().join(STATE_FILE),
            r#"{"auth_token":null,"user":null,"onboarding_completed":true,"legacy_imported":true}"#,
        )
        .unwrap();
        AppState::load(dir.path())
            .unwrap()
            .save(dir.path())
            .unwrap();
        let saved: serde_json::Value =
            serde_json::from_slice(&fs::read(dir.path().join(STATE_FILE)).unwrap()).unwrap();
        assert_eq!(saved["dismissed_scheme_updates"], serde_json::json!({}));
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct InstalledPackage {
    pub version: Option<String>,
}

#[derive(Clone, Default, Serialize, Deserialize)]
#[serde(from = "StoredAppState")]
pub struct AppState {
    pub auth_token: Option<String>,
    pub user: Option<serde_json::Value>,
    pub account_generation: u64,
    pub onboarding_completed: bool,
    // Existing files already finalized onboarding; fresh/recovered defaults have
    // not. Persist this distinction when auth writes precede root resolution.
    #[serde(default = "existing_onboarding_initialized")]
    pub onboarding_initialized: bool,
    pub legacy_imported: bool,
    pub installed_packages: BTreeMap<String, InstalledPackage>,
    pub active_scheme: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app_update_prereleases: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app_update_runtime: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exact_update_prereleases: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exact_update_runtime: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub website_origin: Option<String>,
    pub website_hidden: bool,
    pub reduce_motion: bool,
    pub dismissed_scheme_updates: BTreeMap<String, String>,
    pub scheme_sync_settings: serde_json::Value,
    pub follow_account_sync: bool,
    pub synced_schemes: BTreeSet<String>,
    pub last_scheme_sync_at: Option<String>,
    #[serde(default)]
    pub scheme_profile_dirty: bool,
    #[serde(skip)]
    pub scheme_profile_revision: u64,
    pub scheme_cloud_ids: BTreeMap<String, String>,
    pub last_deploy: Option<crate::deploy::DeployRecord>,
}

impl PartialEq for AppState {
    fn eq(&self, other: &Self) -> bool {
        // `scheme_profile_revision` is transient (#[serde(skip)]) and excluded
        // from persisted-state equality across reloads.
        self.auth_token == other.auth_token
            && self.user == other.user
            && self.account_generation == other.account_generation
            && self.onboarding_completed == other.onboarding_completed
            && self.onboarding_initialized == other.onboarding_initialized
            && self.legacy_imported == other.legacy_imported
            && self.installed_packages == other.installed_packages
            && self.active_scheme == other.active_scheme
            && self.app_update_prereleases == other.app_update_prereleases
            && self.app_update_runtime == other.app_update_runtime
            && self.exact_update_prereleases == other.exact_update_prereleases
            && self.exact_update_runtime == other.exact_update_runtime
            && self.website_origin == other.website_origin
            && self.website_hidden == other.website_hidden
            && self.reduce_motion == other.reduce_motion
            && self.dismissed_scheme_updates == other.dismissed_scheme_updates
            && self.scheme_sync_settings == other.scheme_sync_settings
            && self.follow_account_sync == other.follow_account_sync
            && self.synced_schemes == other.synced_schemes
            && self.last_scheme_sync_at == other.last_scheme_sync_at
            && self.scheme_profile_dirty == other.scheme_profile_dirty
            && self.scheme_cloud_ids == other.scheme_cloud_ids
            && self.last_deploy == other.last_deploy
    }
}

#[derive(Deserialize)]
struct StoredAppState {
    auth_token: Option<String>,
    user: Option<serde_json::Value>,
    #[serde(default)]
    account_generation: u64,
    onboarding_completed: bool,
    #[serde(default = "existing_onboarding_initialized")]
    onboarding_initialized: bool,
    legacy_imported: bool,
    installed_packages: Option<BTreeMap<String, InstalledPackage>>,
    active_scheme: Option<String>,
    app_update_prereleases: Option<bool>,
    app_update_runtime: Option<String>,
    exact_update_prereleases: Option<bool>,
    exact_update_runtime: Option<String>,
    website_origin: Option<String>,
    #[serde(default)]
    website_hidden: bool,
    #[serde(default)]
    reduce_motion: bool,
    #[serde(default)]
    dismissed_scheme_updates: BTreeMap<String, String>,
    #[serde(default)]
    scheme_sync_settings: serde_json::Value,
    #[serde(default)]
    follow_account_sync: bool,
    #[serde(default)]
    synced_schemes: BTreeSet<String>,
    last_scheme_sync_at: Option<String>,
    #[serde(default)]
    scheme_profile_dirty: bool,
    #[serde(default)]
    scheme_cloud_ids: BTreeMap<String, String>,
    last_deploy: Option<crate::deploy::DeployRecord>,
    installed_scheme: Option<String>,
    installed_scheme_version: Option<String>,
}

impl From<StoredAppState> for AppState {
    fn from(state: StoredAppState) -> Self {
        let (installed_packages, active_scheme) = match state.installed_packages {
            Some(packages) => (packages, state.active_scheme),
            None => {
                let mut packages = BTreeMap::new();
                if let Some(scheme) = state.installed_scheme.as_ref() {
                    packages.insert(
                        scheme.clone(),
                        InstalledPackage {
                            version: state.installed_scheme_version,
                        },
                    );
                }
                (packages, state.installed_scheme)
            }
        };
        Self {
            auth_token: state.auth_token,
            user: state.user,
            account_generation: state.account_generation,
            onboarding_completed: state.onboarding_completed,
            onboarding_initialized: state.onboarding_initialized,
            legacy_imported: state.legacy_imported,
            installed_packages,
            active_scheme,
            app_update_prereleases: state.app_update_prereleases,
            app_update_runtime: state.app_update_runtime,
            exact_update_prereleases: state.exact_update_prereleases,
            exact_update_runtime: state.exact_update_runtime,
            website_origin: state.website_origin,
            website_hidden: state.website_hidden,
            reduce_motion: state.reduce_motion,
            dismissed_scheme_updates: state.dismissed_scheme_updates,
            scheme_sync_settings: state.scheme_sync_settings,
            follow_account_sync: state.follow_account_sync,
            synced_schemes: state.synced_schemes,
            last_scheme_sync_at: state.last_scheme_sync_at,
            scheme_profile_dirty: state.scheme_profile_dirty,
            scheme_profile_revision: 0,
            scheme_cloud_ids: state.scheme_cloud_ids,
            last_deploy: state.last_deploy,
        }
    }
}

fn existing_onboarding_initialized() -> bool {
    true
}

impl AppState {
    pub(crate) fn authenticated_account_id(&self) -> Option<i64> {
        self.auth_token.as_deref().filter(|token| !token.trim().is_empty())?;
        self.user.as_ref()?.get("id")?.as_i64().filter(|id| *id > 0)
    }

    pub fn load(data_dir: &Path) -> Result<Self, CoreError> {
        match fs::read(data_dir.join(STATE_FILE)) {
            Ok(bytes) => Ok(serde_json::from_slice(&bytes)?),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(Self::default()),
            Err(error) => Err(error.into()),
        }
    }

    pub(crate) fn save(&self, data_dir: &Path) -> Result<(), CoreError> {
        fs::create_dir_all(data_dir)?;
        // A same-directory temporary file keeps replacement on one filesystem.
        // tempfile creates private (0600) files on Unix and removes them on error.
        let mut temporary = tempfile::Builder::new()
            .prefix(".app-state-")
            .suffix(".tmp")
            .tempfile_in(data_dir)?;
        serde_json::to_writer_pretty(temporary.as_file_mut(), self)?;
        temporary.as_file().sync_all()?;
        temporary
            .persist(data_dir.join(STATE_FILE))
            .map_err(|error| CoreError::from(error.error))?;
        Ok(())
    }
}
