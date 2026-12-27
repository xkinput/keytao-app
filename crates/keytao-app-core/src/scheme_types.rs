use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize, Clone)]
pub struct ReleaseInfo {
    pub version: String,
    pub name: String,
    pub published_at: String,
    pub body: String,
    pub download_url: String,
}

#[derive(Serialize, Deserialize, Clone)]
#[serde(rename_all = "camelCase")]
pub struct SchemeReleaseInfo {
    pub scheme: String,
    pub label: String,
    pub version: String,
    pub name: String,
    pub published_at: Option<String>,
    pub download_url: String,
    pub asset_name: String,
}

#[derive(Serialize, Clone)]
pub struct VerifyEntry {
    pub path: String,
    pub ok: bool,
    pub note: String,
}

#[derive(Serialize, Clone)]
pub struct InstallResult {
    pub merged_schemas: Vec<String>,
    pub logs: Vec<String>,
    pub verify: Vec<VerifyEntry>,
}

#[derive(Serialize, Clone)]
pub struct AddonSchemaStatus {
    pub installed: bool,
    pub deployed: bool,
    pub version: String,
    pub english_available: bool,
}

#[derive(Serialize)]
pub struct AppUpdateInfo {
    pub current_version: String,
    pub latest_version: String,
    pub has_update: bool,
    pub release_url: String,
    pub install_mode: Option<String>,
    pub tag_name: String,
    pub runtime: String,
    pub channel: String,
    pub current_runtime: String,
    pub requires_uninstall: bool,
}

#[derive(Serialize, Clone)]
pub struct LocalSchemaInfo {
    pub installed: bool,
    pub deployed: bool,
    pub build_available: bool,
    pub version: Option<String>,
    pub schemas: Vec<String>,
    pub deploy_warning: Option<String>,
}
