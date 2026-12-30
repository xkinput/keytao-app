use crate::{Core, CoreError, scheme_types::InstallResult};
use keytao_core::runtime_log::AppOperation;
use serde::Deserialize;
use std::{
    fs::File,
    io::BufReader,
    path::Path,
};

pub(crate) fn is_default_custom(filename: &str) -> bool {
    filename == "default.custom.yaml" || filename == "default-custom.yaml"
}

pub fn is_protected_user_file(relative: &str) -> bool {
    !relative.contains('/')
        && !is_default_custom(relative)
        && (relative.ends_with(".user.dict.yaml")
            || relative.ends_with(".user.yaml")
            || relative == "user.yaml"
            || relative == "user_dict.txt"
            || relative == "keytao.user.remove.txt"
            || relative == keytao_core::ACTIVE_SCHEME_MANIFEST
            || relative.ends_with("_user.txt")
            || (relative.starts_with(".keytao-sync-base-") && relative.ends_with(".json")))
}

#[derive(serde::Serialize)]
pub struct ProtectedFileInstall {
    pub protected: bool,
    pub write: bool,
    pub backup_name: Option<String>,
    pub log: Option<String>,
}

pub fn prepare_protected_file_install(
    relative: &str,
    existing: Option<&[u8]>,
) -> ProtectedFileInstall {
    let mut decision = ProtectedFileInstall {
        protected: is_protected_user_file(relative),
        write: true,
        backup_name: None,
        log: None,
    };
    if !decision.protected {
        return decision;
    }
    if relative.starts_with(".keytao-sync-base-") || relative == "keytao.user.remove.txt" {
        decision.write = false;
        decision.log = Some(format!("[KEPT] {relative}"));
        return decision;
    }
    let Some(existing) = existing else {
        return decision;
    };
    let validity = std::str::from_utf8(existing)
        .map_err(|error| error.to_string())
        .and_then(|text| {
            if relative.ends_with(".yaml") {
                let text = text.strip_prefix('\u{feff}').unwrap_or(text);
                // Match Rime: only the first document counts (dictionary entries follow
                // the header's document end) and duplicate keys are not errors.
                serde_yaml::Deserializer::from_str(text)
                    .next()
                    .map(serde::de::IgnoredAny::deserialize)
                    .transpose()
                    .map(|_| ())
                    .map_err(|error| error.to_string())
            } else {
                Ok(())
            }
        });
    match validity {
        Ok(()) => {
            decision.write = false;
            decision.log = Some(format!("[KEPT] {relative}"));
        }
        Err(error) => {
            let seconds = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs();
            let backup_name = format!("{relative}.broken-{seconds}");
            decision.log = Some(format!(
                "[BROKEN] {relative}: {error} (backup: {backup_name})"
            ));
            decision.backup_name = Some(backup_name);
        }
    }
    decision
}

pub fn prepare_rime_lua_install(
    package_content: Option<&str>,
    addon_lines: &[&str],
) -> Option<String> {
    keytao_core::generate_rime_lua_content(package_content, addon_lines)
}

pub fn merge_default_custom(existing: Option<&str>, zip_content: &str) -> (String, Vec<String>) {
    keytao_core::merge_default_custom_content(existing, zip_content)
        .unwrap_or_else(|_| (zip_content.to_string(), Vec::new()))
}

pub(crate) fn merge_local_default_custom(
    existing: Option<&str>,
    package: &str,
) -> Result<(String, Vec<String>), String> {
    let Some(existing) = existing else {
        return Ok(merge_default_custom(None, package));
    };
    let mut incoming: serde_yaml::Value =
        serde_yaml::from_str(package).map_err(|error| format!("方案配置无效：{error}"))?;
    let current: serde_yaml::Value = serde_yaml::from_str(existing)
        .map_err(|error| format!("default.custom.yaml 无效：{error}"))?;
    let patch = incoming
        .get_mut("patch")
        .and_then(serde_yaml::Value::as_mapping_mut)
        .ok_or("方案配置缺少 patch")?;
    // A local package chooses schemas without resetting the user's other settings.
    if let Some(current_patch) = current.get("patch").and_then(serde_yaml::Value::as_mapping) {
        for (key, value) in current_patch {
            if key.as_str() != Some("schema_list") {
                patch.insert(key.clone(), value.clone());
            }
        }
    }
    let incoming = serde_yaml::to_string(&incoming).map_err(|error| error.to_string())?;
    Ok(merge_default_custom(Some(existing), &incoming))
}

pub async fn install_live_scheme(
    core: &Core,
    zip_path: String,
    root: &Path,
    scheme_key: &str,
    version: Option<&str>,
) -> Result<InstallResult, CoreError> {
    AppOperation::run_async("install_scheme_package", async {
        crate::deploy::ensure_not_using_libjd(core, root)?;
        crate::package_migration::ensure_before_write(core, root).await?;
        crate::packages::store_cloud_archive_reader(
            core,
            scheme_key,
            version,
            "official",
            None,
            BufReader::new(File::open(&zip_path)?),
            root,
            None,
        )?;
        crate::component_versions::invalidate_external_version_cache();
        emit_progress(core, "done", 100, "安装完成！".into());
        Ok(InstallResult {
            merged_schemas: Vec::new(),
            logs: Vec::new(),
            verify: Vec::new(),
        })
    })
    .await
}

fn emit_progress(core: &Core, stage: &str, percent: u32, message: String) {
    core.emit(crate::CoreEvent::InstallProgress(
        crate::events::InstallProgress {
            stage: stage.into(),
            percent,
            message,
        },
    ));
}

#[cfg(target_os = "android")]
pub async fn prepare_android_install(
    core: &Core,
    root: &Path,
    url: String,
) -> Result<String, CoreError> {
    std::fs::create_dir_all(root)
        .map_err(|e| CoreError::Other(format!("创建 Android 输入法目录失败: {e}")))?;
    crate::download::download_to_temp(core, url).await
}
