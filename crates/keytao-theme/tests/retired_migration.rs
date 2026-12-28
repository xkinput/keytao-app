use keytao_theme::{
    resolve_theme_from_paths_with_system_scheme, resolved_theme_json,
    share::canonical_json,
    theme_store::{
        default_theme_id, is_retired_built_in_theme, is_theme_unchosen, list_themes,
        refresh_current_theme,
    },
    EffectiveColorScheme,
};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::fs;
use std::path::PathBuf;

struct TempDir(PathBuf);

impl TempDir {
    fn new(tag: &str) -> Self {
        static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let dir = std::env::temp_dir().join(format!(
            "keytao-retired-{tag}-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        Self(dir)
    }

    fn theme(&self) -> PathBuf {
        self.0.join("theme.yaml")
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn stable_resolved_hash(theme: &keytao_theme::ResolvedImeTheme) -> String {
    let mut v: Value = serde_json::from_str(&resolved_theme_json(theme).unwrap()).unwrap();
    if let Some(font) = v.get_mut("font").and_then(Value::as_object_mut) {
        font.remove("effectiveFamily");
        font.remove("effectiveFile");
        font.remove("effectiveIndex");
    }
    let canon = canonical_json(&v).unwrap();
    format!("{:x}", Sha256::digest(canon.as_bytes()))
}

/// Every retired built-in theme compiled by the old version migrates cleanly:
/// - `keytao.system` and untouched `keytao.standard` -> platform default (unchosen)
/// - every other retired id (including `keytao.default`) -> own copy with the old name,
///   staying selected, with bit-for-bit identical resolved light & dark themes compared
///   against the golden hashes captured from the old version!
/// - running refresh a second time changes nothing.
#[test]
fn every_retired_built_in_theme_migrates_losslessly_against_old_version_golden() {
    let golden: Vec<Value> = serde_json::from_str(include_str!(
        "fixtures/retired-migration-golden.json"
    ))
    .unwrap();
    assert_eq!(golden.len(), 41);

    for entry in &golden {
        let id = entry["id"].as_str().unwrap();
        let name = entry["name"].as_str().unwrap();
        let compiled_yaml = entry["compiledYaml"].as_str().unwrap();
        let old_light_hash = entry["lightHash"].as_str().unwrap();
        let old_dark_hash = entry["darkHash"].as_str().unwrap();

        assert!(is_retired_built_in_theme(id), "{id} should be retired");

        let dir = TempDir::new("all");
        let theme_path = dir.theme();
        fs::write(&theme_path, compiled_yaml).unwrap();

        assert!(refresh_current_theme(&theme_path).unwrap(), "first refresh for {id}");
        // Running migration twice changes nothing.
        let after_first = fs::read_to_string(&theme_path).unwrap();
        assert!(!refresh_current_theme(&theme_path).unwrap(), "second refresh for {id}");
        assert_eq!(fs::read_to_string(&theme_path).unwrap(), after_first, "idempotent for {id}");

        let listed = list_themes(&theme_path).unwrap();
        let current = listed.iter().find(|t| t.current).expect("one theme is current");

        if id == "keytao.system" || id == "keytao.standard" {
            assert!(is_theme_unchosen(&theme_path).unwrap(), "{id} should reset to unchosen");
            assert_eq!(current.id, default_theme_id(Some(&theme_path)), "{id}");
            assert!(!dir.0.join("themes").exists(), "{id} should not create own copy");
        } else {
            assert!(!is_theme_unchosen(&theme_path).unwrap(), "{id} stays chosen");
            assert!(!current.built_in, "{id} becomes an own copy");
            assert_eq!(current.name, name, "{id} keeps old name");
            assert_eq!(current.category, "custom", "{id} category is custom");

            let new_light = resolve_theme_from_paths_with_system_scheme(
                None,
                Some(&theme_path),
                EffectiveColorScheme::Light,
            );
            let new_dark = resolve_theme_from_paths_with_system_scheme(
                None,
                Some(&theme_path),
                EffectiveColorScheme::Dark,
            );
            assert_eq!(
                stable_resolved_hash(&new_light),
                old_light_hash,
                "{id} light look drifted after migration"
            );
            assert_eq!(
                stable_resolved_hash(&new_dark),
                old_dark_hash,
                "{id} dark look drifted after migration"
            );
        }
    }
}

/// An edited `keytao.standard` (or edited retired built-in) keeps its own settings (font, size,
/// color scheme, manual changes) and is saved as an own copy with the old name.
#[test]
fn edited_old_standard_and_retired_themes_preserve_user_settings() {
    let golden: Vec<Value> = serde_json::from_str(include_str!(
        "fixtures/retired-migration-golden.json"
    ))
    .unwrap();
    let standard = golden.iter().find(|e| e["id"] == "keytao.standard").unwrap();
    let dir = TempDir::new("std-edit");
    let theme_path = dir.theme();
    let mut doc: serde_yaml::Value =
        serde_yaml::from_str(standard["compiledYaml"].as_str().unwrap()).unwrap();
    doc["font"]["size"] = serde_yaml::Value::from(23.0);
    doc["font"]["family"] = serde_yaml::Value::from("Songti SC");
    doc["dark"]["font"]["size"] = serde_yaml::Value::from(23.0);
    doc["dark"]["font"]["family"] = serde_yaml::Value::from("Songti SC");
    doc["ui"]["colorScheme"] = serde_yaml::Value::from("dark");
    doc["ui"]["hideCandidatePanel"] = serde_yaml::Value::from(true);
    let edited_yaml = serde_yaml::to_string(&doc).unwrap();
    fs::write(&theme_path, &edited_yaml).unwrap();

    let before_light = resolve_theme_from_paths_with_system_scheme(
        None,
        Some(&theme_path),
        EffectiveColorScheme::Light,
    );
    let before_dark = resolve_theme_from_paths_with_system_scheme(
        None,
        Some(&theme_path),
        EffectiveColorScheme::Dark,
    );
    let before_light_hash = stable_resolved_hash(&before_light);
    let before_dark_hash = stable_resolved_hash(&before_dark);

    assert!(refresh_current_theme(&theme_path).unwrap());
    assert!(!refresh_current_theme(&theme_path).unwrap());

    let listed = list_themes(&theme_path).unwrap();
    let current = listed.iter().find(|t| t.current).unwrap();
    assert!(!current.built_in);
    assert_eq!(current.name, "KeyTao 默认");

    let after_light = resolve_theme_from_paths_with_system_scheme(
        None,
        Some(&theme_path),
        EffectiveColorScheme::Light,
    );
    let after_dark = resolve_theme_from_paths_with_system_scheme(
        None,
        Some(&theme_path),
        EffectiveColorScheme::Dark,
    );
    assert_eq!(after_light.font.size, 23.0);
    assert_eq!(after_light.font.family.as_deref(), Some("Songti SC"));
    assert_eq!(after_light.ui.color_scheme, keytao_theme::UiColorScheme::Dark);
    assert!(after_light.ui.hide_candidate_panel);
    assert_eq!(stable_resolved_hash(&after_light), before_light_hash);
    assert_eq!(stable_resolved_hash(&after_dark), before_dark_hash);
}

/// If a file cannot be written during migration, the old state is left completely intact.
#[cfg(unix)]
#[test]
fn unwritable_store_leaves_old_state_intact() {
    use std::os::unix::fs::PermissionsExt;

    let golden: Vec<Value> = serde_json::from_str(include_str!(
        "fixtures/retired-migration-golden.json"
    ))
    .unwrap();
    let celadon = golden.iter().find(|e| e["id"] == "keytao.celadon").unwrap();
    let yaml = celadon["compiledYaml"].as_str().unwrap();

    // Case 1: themes/ directory is read-only -> cannot write library copy, theme.yaml stays intact.
    let dir = TempDir::new("ro-themes");
    let theme_path = dir.theme();
    fs::write(&theme_path, yaml).unwrap();
    let themes_dir = dir.0.join("themes");
    fs::create_dir_all(&themes_dir).unwrap();
    fs::set_permissions(&themes_dir, fs::Permissions::from_mode(0o555)).unwrap();
    let res = refresh_current_theme(&theme_path);
    fs::set_permissions(&themes_dir, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(res.is_err());
    assert_eq!(fs::read_to_string(&theme_path).unwrap(), yaml);
    assert_eq!(fs::read_dir(&themes_dir).unwrap().count(), 0);

    // Case 2: parent dir is read-only (themes/ writable) -> library copy is rolled back on failure.
    let dir2 = TempDir::new("ro-root");
    let theme_path2 = dir2.theme();
    fs::write(&theme_path2, yaml).unwrap();
    let themes_dir2 = dir2.0.join("themes");
    fs::create_dir_all(&themes_dir2).unwrap();
    fs::set_permissions(&dir2.0, fs::Permissions::from_mode(0o555)).unwrap();
    let res2 = refresh_current_theme(&theme_path2);
    fs::set_permissions(&dir2.0, fs::Permissions::from_mode(0o755)).unwrap();
    assert!(res2.is_err());
    assert_eq!(fs::read_to_string(&theme_path2).unwrap(), yaml);
    assert_eq!(fs::read_dir(&themes_dir2).unwrap().count(), 0);
}
