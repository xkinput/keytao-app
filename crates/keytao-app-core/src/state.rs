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
        assert_eq!(state.last_cloud_profile, None);
        assert_eq!(state.last_local_profile, None);
        assert!(!state.upload_whole_profile);
        assert_eq!(state.pending_apply, None);
        assert!(!state.reduce_motion);
    }

    #[test]
    fn seen_and_base_invariant_on_load_drops_unpaired_field_and_preserves_new_fields() {
        let dir = tempfile::tempdir().unwrap();
        let prof = serde_json::json!({"version": 1, "active_scheme": null, "packages": [], "settings": {}});
        // Only last_cloud_profile -> both load as None
        fs::write(
            dir.path().join(STATE_FILE),
            serde_json::to_vec(&serde_json::json!({
                "auth_token": "t",
                "user": {"id": 7},
                "onboarding_completed": true,
                "legacy_imported": true,
                "last_scheme_sync_at": "2026-12-29T00:00:00Z",
                "last_cloud_profile": prof
            }))
            .unwrap(),
        )
        .unwrap();
        let loaded = AppState::load(dir.path()).unwrap();
        assert_eq!(loaded.last_cloud_profile, None);
        assert_eq!(loaded.last_local_profile, None);
        assert_eq!(loaded.last_scheme_sync_at.as_deref(), Some("2026-12-29T00:00:00Z"));

        // Only last_local_profile -> both load as None
        fs::write(
            dir.path().join(STATE_FILE),
            serde_json::to_vec(&serde_json::json!({
                "auth_token": "t",
                "user": {"id": 7},
                "onboarding_completed": true,
                "legacy_imported": true,
                "last_local_profile": prof
            }))
            .unwrap(),
        )
        .unwrap();
        let loaded = AppState::load(dir.path()).unwrap();
        assert_eq!(loaded.last_cloud_profile, None);
        assert_eq!(loaded.last_local_profile, None);

        // Both present + upload_whole_profile + pending_apply -> all preserved
        let state = AppState {
            auth_token: Some("t".into()),
            user: Some(serde_json::json!({"id": 7})),
            onboarding_completed: true,
            onboarding_initialized: true,
            legacy_imported: true,
            last_cloud_profile: Some(prof.clone()),
            last_local_profile: Some(prof.clone()),
            upload_whole_profile: true,
            pending_apply: Some(PendingApply {
                profile: prof.clone(),
                offer: prof.clone(),
                update_at: Some("2026-12-29T01:00:00Z".into()),
            }),
            ..AppState::default()
        };
        state.save(dir.path()).unwrap();
        assert!(AppState::load(dir.path()).unwrap() == state);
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

    #[test]
    fn app_state_derives_partial_eq_and_ignores_transient_revision() {
        assert!(
            !include_str!("state.rs")
                .lines()
                .any(|line| line.trim_start().starts_with("impl PartialEq for AppState")),
            "AppState must derive PartialEq so new persisted fields cannot be forgotten"
        );
        let mut a = AppState::default();
        a.scheme_profile_revision = ProfileRevision(99);
        assert!(a == AppState::default());
        let mut b = AppState::default();
        b.scheme_profile_dirty = true;
        assert!(a != b);
    }

    #[test]
    fn legacy_update_runtime_fields_are_ignored_without_dropping_other_settings() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join(STATE_FILE),
            r#"{
                "auth_token": "test-token",
                "user": {"id": 42},
                "onboarding_completed": true,
                "onboarding_initialized": true,
                "legacy_imported": true,
                "installed_packages": {"keytao": {"version": "v1"}},
                "active_scheme": "keytao",
                "app_update_prereleases": true,
                "app_update_runtime": "exact",
                "exact_update_prereleases": false,
                "exact_update_runtime": "exact",
                "reduce_motion": true
            }"#,
        )
        .unwrap();

        let state = AppState::load(dir.path()).unwrap();
        assert_eq!(state.auth_token.as_deref(), Some("test-token"));
        assert_eq!(state.user, Some(serde_json::json!({"id": 42})));
        assert_eq!(state.active_scheme.as_deref(), Some("keytao"));
        assert_eq!(state.app_update_prereleases, Some(true));
        assert!(state.reduce_motion);

        state.save(dir.path()).unwrap();
        let saved: serde_json::Value =
            serde_json::from_slice(&fs::read(dir.path().join(STATE_FILE)).unwrap()).unwrap();
        assert!(saved.get("app_update_runtime").is_none());
        assert!(saved.get("exact_update_runtime").is_none());
        assert!(saved.get("exact_update_prereleases").is_none());
        assert_eq!(saved["app_update_prereleases"], true);
        assert_eq!(saved["active_scheme"], "keytao");
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct InstalledPackage {
    pub version: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct PendingApply {
    pub profile: serde_json::Value,
    pub offer: serde_json::Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub update_at: Option<String>,
}

/// Transient in-memory revision counter excluded from persisted-state equality.
#[derive(Clone, Copy, Debug, Default)]
pub struct ProfileRevision(pub u64);

impl PartialEq for ProfileRevision {
    fn eq(&self, _other: &Self) -> bool {
        true
    }
}

impl Eq for ProfileRevision {}

impl ProfileRevision {
    pub fn get(self) -> u64 {
        self.0
    }

    pub fn bump(&mut self) {
        self.0 = self.0.wrapping_add(1);
    }

    pub fn delta_since(self, before: Self) -> u64 {
        self.0.wrapping_sub(before.0)
    }
}

#[derive(Clone, Default, PartialEq, Serialize, Deserialize)]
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
    // Set when this version actually starts the guide for a fresh desktop user.
    // Older state files omit it so Windows/Linux upgrades count as finished.
    #[serde(default)]
    pub onboarding_started: bool,
    pub legacy_imported: bool,
    pub installed_packages: BTreeMap<String, InstalledPackage>,
    pub active_scheme: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app_update_prereleases: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub website_origin: Option<String>,
    pub website_hidden: bool,
    pub reduce_motion: bool,
    pub dismissed_scheme_updates: BTreeMap<String, String>,
    pub scheme_sync_settings: serde_json::Value,
    pub follow_account_sync: bool,
    pub synced_schemes: BTreeSet<String>,
    pub last_scheme_sync_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_cloud_profile: Option<serde_json::Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_local_profile: Option<serde_json::Value>,
    #[serde(default)]
    pub scheme_profile_dirty: bool,
    #[serde(default)]
    pub upload_whole_profile: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_apply: Option<PendingApply>,
    #[serde(skip)]
    pub scheme_profile_revision: ProfileRevision,
    pub scheme_cloud_ids: BTreeMap<String, String>,
    pub last_deploy: Option<crate::deploy::DeployRecord>,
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
    #[serde(default)]
    onboarding_started: bool,
    legacy_imported: bool,
    installed_packages: Option<BTreeMap<String, InstalledPackage>>,
    active_scheme: Option<String>,
    app_update_prereleases: Option<bool>,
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
    last_cloud_profile: Option<serde_json::Value>,
    #[serde(default)]
    last_local_profile: Option<serde_json::Value>,
    #[serde(default)]
    scheme_profile_dirty: bool,
    #[serde(default)]
    upload_whole_profile: bool,
    #[serde(default)]
    pending_apply: Option<PendingApply>,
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
        // Invariant: base exists iff seen exists. A file with only one loads as neither.
        let (last_cloud_profile, last_local_profile) =
            match (state.last_cloud_profile, state.last_local_profile) {
                (Some(seen), Some(base)) => (Some(seen), Some(base)),
                _ => (None, None),
            };
        Self {
            auth_token: state.auth_token,
            user: state.user,
            account_generation: state.account_generation,
            onboarding_completed: state.onboarding_completed,
            onboarding_initialized: state.onboarding_initialized,
            onboarding_started: state.onboarding_started,
            legacy_imported: state.legacy_imported,
            installed_packages,
            active_scheme,
            app_update_prereleases: state.app_update_prereleases,
            website_origin: state.website_origin,
            website_hidden: state.website_hidden,
            reduce_motion: state.reduce_motion,
            dismissed_scheme_updates: state.dismissed_scheme_updates,
            scheme_sync_settings: state.scheme_sync_settings,
            follow_account_sync: state.follow_account_sync,
            synced_schemes: state.synced_schemes,
            last_scheme_sync_at: state.last_scheme_sync_at,
            last_cloud_profile,
            last_local_profile,
            scheme_profile_dirty: state.scheme_profile_dirty,
            upload_whole_profile: state.upload_whole_profile,
            pending_apply: state.pending_apply,
            scheme_profile_revision: ProfileRevision::default(),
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

    pub(crate) fn load_if_present(data_dir: &Path) -> Result<Option<Self>, CoreError> {
        match fs::read(data_dir.join(STATE_FILE)) {
            Ok(bytes) => Ok(Some(serde_json::from_slice(&bytes)?)),
            Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error.into()),
        }
    }

    pub fn load(data_dir: &Path) -> Result<Self, CoreError> {
        Ok(Self::load_if_present(data_dir)?.unwrap_or_default())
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
