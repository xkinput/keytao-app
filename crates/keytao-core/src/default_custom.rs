use super::*;
use serde_yaml::{Mapping, Value};
use std::collections::HashSet;

#[cfg(any(target_os = "android", test))]
pub(crate) fn android_auxiliary_dictionary_marker() -> &'static str {
    "KeyTao Android auxiliary deployment"
}

#[cfg(any(target_os = "android", test))]
pub(crate) fn patch_android_auxiliary_dictionary(content: &str) -> Option<String> {
    let marker = android_auxiliary_dictionary_marker();
    let mut changed = false;
    let mut output = String::with_capacity(content.len() + marker.len());
    for line in content.split_inclusive('\n') {
        let (body, newline) = line
            .strip_suffix('\n')
            .map_or((line, ""), |body| (body, "\n"));
        if !changed && body.trim() == "use_preset_vocabulary: true" {
            let indent = &body[..body.len() - body.trim_start().len()];
            output.push_str(indent);
            output.push_str("use_preset_vocabulary: false # ");
            output.push_str(marker);
            output.push_str(newline);
            changed = true;
        } else {
            output.push_str(line);
        }
    }
    changed.then_some(output)
}

pub(crate) fn clean_yaml_scalar(value: &str) -> String {
    let trimmed = value.trim();
    if trimmed.starts_with('"') || trimmed.starts_with('\'') {
        let quote = trimmed.chars().next().unwrap();
        return trimmed[1..]
            .find(quote)
            .map(|end| trimmed[1..1 + end].to_string())
            .unwrap_or_else(|| trimmed[1..].to_string());
    }
    trimmed
        .split_once('#')
        .map_or(trimmed, |(head, _)| head)
        .trim()
        .to_string()
}

pub(crate) fn schema_list_from_yaml(value: Option<&Value>) -> Vec<String> {
    let Some(Value::Sequence(entries)) = value else {
        return Vec::new();
    };

    entries
        .iter()
        .filter_map(|entry| match entry {
            Value::Mapping(mapping) => mapping
                .get(Value::String("schema".to_string()))
                .and_then(Value::as_str)
                .map(ToOwned::to_owned),
            Value::String(schema) => Some(schema.clone()),
            _ => None,
        })
        .collect()
}

pub(crate) fn make_schema_list_value(schemas: &[String]) -> Value {
    Value::Sequence(
        schemas
            .iter()
            .map(|schema| {
                let mut mapping = Mapping::new();
                mapping.insert(
                    Value::String("schema".to_string()),
                    Value::String(schema.clone()),
                );
                Value::Mapping(mapping)
            })
            .collect(),
    )
}

pub(crate) fn is_keytao_managed_schema(schema: &str) -> bool {
    schema == "snow_jiandao"
        || ["keytao", "txjx", "xmjd6", "keydo"]
            .iter()
            .any(|prefix| schema.starts_with(prefix))
}

pub fn is_addon_schema(schema: &str) -> bool {
    matches!(
        schema,
        "easy_en"
            | "wanxiang"
            | "rime_ice"
            | "rime_mint"
            | "rime_frost"
            | "triple_pinyin_lssp"
            | "melt_eng"
            | "radical_pinyin"
            | "wubi98_mint"
            | "rime_mint_melt_eng"
            | "rime_mint_radical_pinyin"
            | "rime_mint_stroke"
            | "rime_frost_aux"
            | "kagiroi"
            | "kagiroi_flick"
            | "jaroomaji"
            | "bopomofo"
            | "bopomofo_tw"
            | "rime_frost_melt_eng"
            | "rime_frost_radical_pinyin"
            | "lssp_stroke"
    )
}

fn dedupe_schemas(schemas: impl IntoIterator<Item = String>) -> Vec<String> {
    let mut seen = HashSet::new();
    schemas
        .into_iter()
        .filter(|schema| !schema.trim().is_empty())
        .filter(|schema| seen.insert(schema.clone()))
        .collect()
}

fn merge_schema_lists(existing_schemas: Vec<String>, package_schemas: Vec<String>) -> Vec<String> {
    let user_schemas = existing_schemas
        .iter()
        .filter(|schema| !is_addon_schema(schema))
        .cloned();
    let package_schemas_without_addons = package_schemas
        .iter()
        .filter(|schema| !is_addon_schema(schema))
        .cloned();
    let addon_schemas = existing_schemas
        .iter()
        .chain(package_schemas.iter())
        .filter(|schema| is_addon_schema(schema))
        .cloned();
    dedupe_schemas(
        user_schemas
            .chain(package_schemas_without_addons)
            .chain(addon_schemas),
    )
}

fn is_managed_default_patch_key(key: &str) -> bool {
    matches!(
        key,
        "schema_list"
            | "switcher"
            | "menu"
            | "ascii_composer"
            | "recognizer"
            | "key_binder"
            | "punctuator"
            | "selector"
    ) || key.starts_with("menu/")
        || key.starts_with("ascii_composer/")
        || key.starts_with("recognizer/")
        || key.starts_with("key_binder/")
        || key.starts_with("punctuator/")
        || key.starts_with("selector/")
}

fn merge_yaml_mapping(existing: &Mapping, package: &Mapping, inside_patch: bool) -> Mapping {
    let mut merged = package.clone();

    for (key, existing_value) in existing {
        let key_name = key.as_str();
        match (key_name, package.get(key)) {
            (Some("schema_list"), Some(package_value)) => {
                let package_schemas = schema_list_from_yaml(Some(package_value));
                let existing_schemas = schema_list_from_yaml(Some(existing_value));
                let merged_schemas = merge_schema_lists(existing_schemas, package_schemas);
                merged.insert(key.clone(), make_schema_list_value(&merged_schemas));
            }
            (Some(key_name), Some(_)) if inside_patch && is_managed_default_patch_key(key_name) => {
            }
            (Some(key_name), None) if inside_patch && is_managed_default_patch_key(key_name) => {}
            (_, Some(Value::Mapping(package_map))) => {
                if let Value::Mapping(existing_map) = existing_value {
                    merged.insert(
                        key.clone(),
                        Value::Mapping(merge_yaml_mapping(
                            existing_map,
                            package_map,
                            key_name == Some("patch"),
                        )),
                    );
                }
            }
            (_, Some(_)) => {}
            (_, None) => {
                merged.insert(key.clone(), existing_value.clone());
            }
        }
    }

    merged
}

fn string_merge_default_custom(
    existing: Option<&str>,
    package_content: &str,
) -> (String, Vec<String>) {
    let package_schemas = parse_schema_list(package_content);
    let existing_schemas = existing.map(parse_schema_list).unwrap_or_default();
    let user_schemas: Vec<String> = existing_schemas
        .iter()
        .filter(|schema| !is_keytao_managed_schema(schema) && !is_addon_schema(schema))
        .cloned()
        .collect();
    let merged_schemas = merge_schema_lists(existing_schemas, package_schemas);

    let mut out = String::new();
    let mut in_list = false;
    for line in package_content.lines() {
        let t = line.trim();
        if !in_list {
            out.push_str(line);
            out.push('\n');
            if t.contains("schema_list:") {
                in_list = true;
                for schema in &merged_schemas {
                    out.push_str(&format!("    - schema: {schema}\n"));
                }
            }
        } else if t.starts_with("- schema:") {
        } else {
            in_list = false;
            out.push_str(line);
            out.push('\n');
        }
    }

    (out, user_schemas)
}

pub fn merge_default_custom_content(
    existing: Option<&str>,
    package_content: &str,
) -> Result<(String, Vec<String>), String> {
    let package_yaml = match serde_yaml::from_str::<Value>(package_content) {
        Ok(Value::Mapping(mapping)) => mapping,
        _ => return Ok(string_merge_default_custom(existing, package_content)),
    };

    let user_schemas: Vec<String> = existing
        .map(parse_schema_list)
        .unwrap_or_default()
        .into_iter()
        .filter(|schema| !is_keytao_managed_schema(schema) && !is_addon_schema(schema))
        .collect();

    let merged_yaml = if let Some(existing) = existing {
        match serde_yaml::from_str::<Value>(existing) {
            Ok(Value::Mapping(existing_mapping)) => {
                Value::Mapping(merge_yaml_mapping(&existing_mapping, &package_yaml, false))
            }
            _ => Value::Mapping(package_yaml.clone()),
        }
    } else {
        Value::Mapping(package_yaml.clone())
    };

    let mut merged = serde_yaml::to_string(&merged_yaml).map_err(|e| e.to_string())?;
    if let Some(stripped) = merged.strip_prefix("---\n") {
        merged = stripped.to_string();
    }

    Ok((merged, user_schemas))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn android_auxiliary_dictionary_disables_preset_vocabulary() {
        let content = "---\nname: liangfen\nuse_preset_vocabulary: true\n...\n";
        let patched = patch_android_auxiliary_dictionary(content).expect("patched dictionary");
        assert!(
            patched.contains("use_preset_vocabulary: false # KeyTao Android auxiliary deployment")
        );
        assert!(patch_android_auxiliary_dictionary(&patched).is_none());
    }

    #[test]
    fn merge_default_custom_keeps_user_schemas() {
        let existing = "patch:\n  schema_list:\n    - schema: user_schema\n    - schema: keytao_old\n    - schema: txjx\n";
        let package = "patch:\n  schema_list:\n    - schema: keytao\n    - schema: keytao-dz\n";
        let (merged, user) = merge_default_custom_content(Some(existing), package).unwrap();
        assert_eq!(user, vec!["user_schema"]);
        assert!(merged.contains("- schema: user_schema"));
        assert!(merged.contains("- schema: keytao"));
        assert!(merged.contains("- schema: keytao-dz"));
        assert!(merged.contains("- schema: keytao_old"));
        assert!(merged.contains("- schema: txjx"));
    }

    #[test]
    fn merge_default_custom_preserves_addon_after_package_schemas() {
        let existing = "patch:\n  schema_list:\n    - schema: user_schema\n    - schema: easy_en\n    - schema: wanxiang\n    - schema: rime_ice\n    - schema: rime_mint\n    - schema: rime_frost\n    - schema: snow_jiandao\n    - schema: triple_pinyin_lssp\n    - schema: keydo\n";
        let package = "patch:\n  schema_list:\n    - schema: keytao\n    - schema: wanxiang\n    - schema: rime_ice\n    - schema: rime_mint\n    - schema: rime_frost\n    - schema: snow_jiandao\n    - schema: triple_pinyin_lssp\n    - schema: keytao-dz\n";
        let (merged, user) = merge_default_custom_content(Some(existing), package).unwrap();
        let schemas = parse_schema_list(&merged);

        assert_eq!(user, vec!["user_schema"]);
        assert_eq!(
            schemas,
            vec![
                "user_schema",
                "snow_jiandao",
                "keydo",
                "keytao",
                "keytao-dz",
                "easy_en",
                "wanxiang",
                "rime_ice",
                "rime_mint",
                "rime_frost",
                "triple_pinyin_lssp"
            ]
        );
    }

    #[test]
    fn merge_default_custom_accepts_non_keytao_package_schemas() {
        let existing = "patch:\n  schema_list:\n    - schema: user_schema\n    - schema: keytao\n    - schema: xmjd6\n";
        let package = "patch:\n  schema_list:\n    - schema: txjx\n";
        let (merged, user) = merge_default_custom_content(Some(existing), package).unwrap();
        assert_eq!(user, vec!["user_schema"]);
        assert!(merged.contains("- schema: user_schema"));
        assert!(merged.contains("- schema: txjx"));
        assert!(merged.contains("- schema: keytao"));
        assert!(merged.contains("- schema: xmjd6"));
    }

    #[test]
    fn merge_default_custom_keeps_user_keys_and_replaces_managed_patch_keys() {
        let existing = "patch:\n  custom_user_patch: true\n  menu:\n    page_size: 9\n  ascii_composer:\n    switch_key:\n      Caps_Lock: noop\n  ascii_composer/good_old_caps_lock: true\n  schema_list:\n    - schema: user_schema\n    - schema: keydo\n";
        let package = "patch:\n  switcher:\n    caption: current\n  menu:\n    page_size: 6\n  schema_list:\n    - schema: txjx\n";
        let (merged, _) = merge_default_custom_content(Some(existing), package).unwrap();
        assert!(merged.contains("custom_user_patch: true"));
        assert!(merged.contains("page_size: 6"));
        assert!(merged.contains("- schema: user_schema"));
        assert!(merged.contains("- schema: txjx"));
        assert!(!merged.contains("Caps_Lock"));
        assert!(!merged.contains("good_old_caps_lock"));
        assert!(merged.contains("- schema: keydo"));
    }
}
