use crate::{write_file_atomic, RuntimeDirs};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, fs, io, path::Path};

pub const RERANKER_ID: &str = "metasequoia-4m";
pub const RERANKER_25M_ID: &str = "metasequoia-25m";
const FILE: &str = ".keytao-library-usage.json";

#[derive(Default, Deserialize, Serialize)]
#[serde(default)]
struct Usage {
    schemes: BTreeMap<String, u64>,
    models: BTreeMap<String, u64>,
    last: Option<(String, String)>,
}

fn increment(counts: &mut BTreeMap<String, u64>, key: &str) {
    let count = counts.entry(key.to_owned()).or_default();
    *count = count.saturating_add(1);
}

fn update(root: &Path, change: impl FnOnce(&mut Usage) -> bool) {
    let write = || -> io::Result<()> {
        let _lock = crate::isolated_deploy::lock(&root.join(".keytao-library-usage.lock"), true)
            .map_err(io::Error::other)?;
        let path = root.join(FILE);
        let mut usage = match fs::symlink_metadata(&path) {
            Ok(entry) if entry.is_file() => serde_json::from_slice(&fs::read(&path)?)?,
            Ok(_) => return Err(io::Error::other("invalid library usage file")),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Usage::default(),
            Err(error) => return Err(error),
        };
        if change(&mut usage) {
            write_file_atomic(&path, &serde_json::to_vec(&usage)?)?;
        }
        Ok(())
    };
    if let Err(error) = write() {
        crate::rt_log!(
            crate::Level::Info,
            "library",
            "usage_save_failed",
            msg = error.to_string()
        );
    }
}

pub(crate) fn schema_selected(root: &Path, dirs: &RuntimeDirs, id: &str) {
    if let Some(key) = &dirs.active_package_key {
        activated(root, key, id, true);
        return;
    }
    // Native Rime sessions receive the loaded runtime directory; only credit its active package.
    let control = root
        .ancestors()
        .skip(1)
        .take(2)
        .find(|p| p.ends_with("runtime"))
        .and_then(Path::parent);
    if let Some(control) = control {
        if let Some(key) = RuntimeDirs::active_package_key(control).filter(|key| {
            RuntimeDirs::isolated_user_data_dir(control, key).as_deref() == Some(root)
        }) {
            activated(control, &key, id, true);
        }
    } else if let Some(key) = RuntimeDirs::flat_active_package_key(root) {
        activated(root, &key, id, true);
    }
}

/// Record only successful activations. Replaying a selection in another IME process is a no-op.
pub(crate) fn activated(root: &Path, package: &str, schema: &str, rime: bool) {
    update(root, |usage| {
        let selection = (package.to_owned(), schema.to_owned());
        if usage.last.as_ref() == Some(&selection) {
            return false;
        }
        usage.last = Some(selection);
        increment(
            &mut usage.schemes,
            package.strip_prefix("builtin/").unwrap_or(package),
        );
        if !rime || !crate::engine_choice::read(root, Some(package)).is_rime() {
            return true;
        }
        if let Some(settings) =
            crate::runtime_dirs::read_regular_file(&root.join(RuntimeDirs::SETTINGS_FILE))
                .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        {
            if let Some(id) = settings["schema_models"][package][schema].as_str() {
                increment(&mut usage.models, id);
            }
            let rerankers = &settings["reranker_schemas"][package];
            if let Some(model) = rerankers[schema].as_str() {
                increment(&mut usage.models, model);
            } else if rerankers.as_array().is_some_and(|ids| ids.iter().any(|id| id == schema))
            {
                increment(&mut usage.models, RERANKER_ID);
            }
        }
        true
    });
}

pub fn model_enabled(root: &Path, id: &str) {
    update(root, |usage| {
        increment(&mut usage.models, id);
        true
    });
}

pub fn scheme_removed(root: &Path, package: &str) {
    update(root, |usage| {
        let key = package.strip_prefix("builtin/").unwrap_or(package);
        if usage.schemes.contains_key(key) {
            return false;
        }
        usage.schemes.entry(key.to_owned()).or_default();
        true
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn selections_persist_and_only_credit_the_effective_schema_models() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        let settings = serde_json::json!({
            "schema_models": {"keytao": {"sentence": "grammar"}},
            "reranker_schemas": {"keytao": ["sentence"], "other": {"sentence": RERANKER_25M_ID}}
        });
        fs::write(root.join(RuntimeDirs::SETTINGS_FILE), settings.to_string()).unwrap();
        activated(root, "keytao", "sentence", true);
        activated(root, "keytao", "sentence", true);
        activated(root, "other", "sentence", true);
        activated(root, "keytao", "table", true);
        activated(root, "keytao", "sentence", false);
        model_enabled(root, "grammar");
        let usage: Usage = serde_json::from_slice(&fs::read(root.join(FILE)).unwrap()).unwrap();
        assert_eq!(usage.schemes["keytao"], 3);
        assert_eq!(usage.schemes["other"], 1);
        assert_eq!(usage.models["grammar"], 2);
        assert_eq!(usage.models[RERANKER_ID], 1);
        assert_eq!(usage.models[RERANKER_25M_ID], 1);
    }

    #[test]
    fn scheme_removed_records_zero_strips_builtin_preserves_counts_and_tolerates_corrupt_file() {
        let fixture = crate::preview::PreviewDirectory::create().unwrap();
        let root = fixture.path();
        activated(root, "builtin/keytao", "keytao", false);
        scheme_removed(root, "builtin/keytao");
        scheme_removed(root, "builtin/txjx");
        scheme_removed(root, "local-rime-wubi86");
        let usage: Usage = serde_json::from_slice(&fs::read(root.join(FILE)).unwrap()).unwrap();
        assert_eq!(usage.schemes["keytao"], 1);
        assert_eq!(usage.schemes["txjx"], 0);
        assert_eq!(usage.schemes["local-rime-wubi86"], 0);

        fs::write(root.join(FILE), b"{broken").unwrap();
        scheme_removed(root, "xmjd");
        assert_eq!(fs::read(root.join(FILE)).unwrap(), b"{broken");
    }
}
