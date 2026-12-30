use std::{
    collections::{BTreeMap, BTreeSet},
    fs,
    path::Path,
};

use serde_yaml::Value;

const FILTER: &str = "lua_filter@*keytao_grammar_hint";
pub(crate) const SCRIPT: &str = include_str!("keytao_grammar_hint.lua");
pub(crate) const SCRIPT_PATH: &str = "lua/keytao_grammar_hint.lua";
const MAX_INCLUDE_DEPTH: usize = 4;

fn valid_language(language: &str) -> bool {
    keytao_core::managed_models_relative_target(language).is_some()
        || crate::packages::validate_relative(language).is_ok()
}

fn read_yaml(path: &Path) -> Result<Option<Value>, String> {
    match fs::read(path) {
        Ok(content) => crate::upload_bundle::read_rime_yaml(&content)
            .map(Some)
            .map_err(|error| format!("Invalid {}: {error}", path.display())),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.to_string()),
    }
}

fn parse_language_field(value: &Value) -> Option<Option<String>> {
    match value {
        Value::String(language) => Some(
            valid_language(language)
                .then(|| language.clone()),
        ),
        Value::Null => Some(None),
        _ => None,
    }
}

fn resolve_yaml_pointer<'a>(doc: &'a Value, pointer: &str) -> Option<&'a Value> {
    let trimmed = pointer.trim_start_matches('/');
    if trimmed.is_empty() {
        return Some(doc);
    }
    let mut current = doc;
    for part in trimmed.split('/') {
        if part.is_empty() {
            continue;
        }
        current = current.as_mapping()?.get(Value::String(part.to_owned()))?;
    }
    Some(current)
}

pub(crate) fn with_reference<T>(
    root: &Path,
    document: &Value,
    reference: &str,
    visit: impl FnOnce(&Value, &Value) -> T,
) -> Option<T> {
    let reference = reference.trim().trim_end_matches('?');
    let (file_spec, pointer) = match reference.split_once(':') {
        Some((file, pointer)) => (file.trim(), pointer.trim()),
        None => ("", reference),
    };
    if file_spec.is_empty() {
        if let Some(node) = resolve_yaml_pointer(document, pointer) {
            return Some(visit(document, node));
        }
        // Retain compatibility with older packages using a bare file name.
        if reference.contains(':') { return None; }
        return with_reference(root, document, &format!("{reference}:"), visit);
    }
    let file_name = if file_spec.ends_with(".yaml") || file_spec.ends_with(".yml") {
        file_spec.to_owned()
    } else {
        format!("{file_spec}.yaml")
    };
    let path = crate::packages::safe_path(root, &file_name).ok()?;
    let doc = read_yaml(&path).ok()??;
    Some(visit(&doc, resolve_yaml_pointer(&doc, pointer)?))
}

/// Returns `Some(Some(lang))` when a valid `grammar.language` is set,
/// `Some(None)` when explicitly cleared to `""` or `null`, or `None` when not specified.
fn extract_grammar_language(root: &Path, value: &Value, depth: usize) -> Option<Option<String>> {
    grammar_language_in(root, value, value, depth, false, false)
}

fn grammar_language_in(root: &Path, document: &Value, value: &Value, depth: usize, in_grammar: bool, in_patch: bool) -> Option<Option<String>> {
    if depth > MAX_INCLUDE_DEPTH { return None; }
    let mapping = value.as_mapping()?;
    let directive_language = |key: &str| {
        let target = mapping.get(key)?;
        let entries = match target {
            Value::Sequence(items) => items.as_slice(),
            _ => std::slice::from_ref(target),
        };
        entries.iter().rev().find_map(|entry| {
            if let Some(reference) = entry.as_str() {
                with_reference(root, document, reference, |doc, node| grammar_language_in(root, doc, node, depth + 1, in_grammar, in_patch || key == "__patch")).flatten()
            } else {
                grammar_language_in(root, document, entry, depth + 1, in_grammar, in_patch || key == "__patch")
            }
        })
    };
    let mut found = directive_language("__include");
    if in_grammar {
        return directive_language("__patch")
            .or_else(|| mapping.get("language/=").and_then(parse_language_field))
            .or_else(|| mapping.get("language").and_then(parse_language_field))
            .or(found);
    }

    for field in ["grammar", "grammar/+", "grammar/="] {
        let Some(grammar) = mapping.get(field) else { continue; };
        if let Some(language) = grammar_language_in(root, document, grammar, depth, true, in_patch) {
            found = Some(language);
        } else if field == "grammar/=" || field == "grammar" && (in_patch || grammar.is_null()) {
            found = Some(None);
        }
    }

    for field in ["grammar/language", "grammar/language/="] {
        if let Some(lang) = mapping.get(field).and_then(parse_language_field) {
            found = Some(lang);
        }
    }

    for patch_key in ["patch", "patch/+"] {
        if let Some(patch) = mapping.get(Value::String(patch_key.into())) {
            if let Some(lang) = grammar_language_in(root, document, patch, depth, false, true) {
                found = Some(lang);
            }
        }
    }

    directive_language("__patch").or(found)
}

fn resolve_schema_grammar_language(root: &Path, schema: &Value, custom: &Value) -> Option<String> {
    let mut language = extract_grammar_language(root, schema, 0).flatten();
    if let Some(override_lang) = extract_grammar_language(root, custom, 0) {
        language = override_lang;
    }
    language
}

pub(crate) fn imported_schema_language(root: &Path, id: &str) -> Result<Option<String>, String> {
    let schema = read_yaml(&crate::packages::safe_path(root, &format!("{id}.schema.yaml"))?)?
        .unwrap_or_default();
    if schema.get("__patch").is_some() {
        return Ok(extract_grammar_language(root, &schema, 0).flatten());
    }
    let custom = read_yaml(&crate::packages::safe_path(root, &format!("{id}.custom.yaml"))?)?
        .unwrap_or_default();
    Ok(resolve_schema_grammar_language(root, &schema, &custom))
}

pub(crate) fn shipped_grammar_languages(
    root: &Path,
    schemas: &BTreeSet<String>,
) -> BTreeMap<String, String> {
    let mut result = BTreeMap::new();
    for id in schemas {
        for relative in [format!("{id}.schema.yaml"), format!("{id}.custom.yaml")] {
            if let Ok(path) = crate::packages::safe_path(root, &relative)
                && let Ok(Some(config)) = read_yaml(&path)
                && let Some(Some(language)) = extract_grammar_language(root, &config, 0)
            {
                result.insert(relative, language);
            }
        }
    }
    result
}

pub(crate) fn ensure_grammar_model_for_schemas(
    root: &Path,
    package_key: &str,
    schemas: &BTreeSet<String>,
    addon_defaults: Option<&BTreeMap<String, String>>,
    imported_package: bool,
    choices: &crate::runtime_materialize::ModelChoices,
    held_back_models: &BTreeMap<String, String>,
) -> Result<bool, String> {
    let supports_grammar = !cfg!(target_os = "ios") || crate::wanxiang::grammar_supported();
    let mut changed = false;
    for id in schemas {
        if id == crate::addon::EASY_EN_ADDON_ID {
            continue;
        }
        let result = (|| -> Result<(), String> {
            let schema_file = format!("{id}.schema.yaml");
            let schema_path = crate::packages::safe_path(root, &schema_file)?;
            let Some(schema) = read_yaml(&schema_path)? else {
                return Err("Active schema is unavailable".into());
            };
            let relative = format!("{id}.custom.yaml");
            let path = crate::packages::safe_path(root, &relative)?;
            let content = match fs::read_to_string(&path) {
                Ok(content) => content,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
                Err(error) => return Err(error.to_string()),
            };
            let without_wanxiang =
                crate::managed_custom::set_patch(&content, "wanxiang-grammar", None)?;
            let without_managed =
                crate::managed_custom::set_patch(&without_wanxiang, "grammar-hint", None)?;
            let custom = crate::upload_bundle::read_rime_yaml(without_managed.as_bytes())
                .map_err(|error| error.to_string())?;
            let managed_patch = if supports_grammar {
                choices.models.get(id).and_then(|model| {
                    let language = if let Some(bare_file) = held_back_models.get(model) {
                        bare_file
                            .strip_suffix(".gram")
                            .unwrap_or(model)
                            .to_owned()
                    } else {
                        crate::grammar_models::deployed_grammar_language(
                            package_key,
                            model,
                            imported_package,
                        )
                    };
                    crate::grammar_models::managed_patch_for_schema(model, &language, choices.parameters_for(id, model), |class| {
                        crate::runtime_materialize::translator_namespaces(root, &schema, &custom, class)
                    })
                })
            } else {
                None
            };
            let (source, native_language) = match extract_grammar_language(root, &custom, 0) {
                Some(language) => (&relative, language),
                None => (&schema_file, extract_grammar_language(root, &schema, 0).flatten()),
            };
            let patch = if choices.models.get(id).is_some_and(|model| model == crate::grammar_models::IMPORTED_MODEL_OFF) {
                Some("{grammar/language: ''}")
            } else if imported_package {
                managed_patch.as_deref()
            } else if let Some(defaults) = addon_defaults {
                // An unrelated edit to the same file does not opt into its shipped model.
                let shipped = native_language
                    .as_ref()
                    .is_some_and(|lang| defaults.get(source) == Some(lang));
                managed_patch.as_deref().or(shipped.then_some("{grammar/language: ''}"))
            } else if native_language.is_none() {
                managed_patch.as_deref()
            } else {
                None
            };
            let updated =
                crate::managed_custom::set_patch(&without_wanxiang, "wanxiang-grammar", patch)?;
            changed |= crate::managed_custom::write_custom(root, &relative, &content, &updated)?;
            Ok(())
        })();
        if let Err(error) = result {
            if choices.models.contains_key(id) && supports_grammar {
                return Err(format!("无法生成 {id} 的语法模型设置：{error}"));
            }
            tracing::warn!(schema = id, %error, "Skipped managed grammar model patch");
        }
    }
    Ok(changed)
}

pub(crate) fn ensure_for_schemas(root: &Path, schemas: &BTreeSet<String>) -> Result<bool, String> {
    let supports_grammar = !cfg!(target_os = "ios") || crate::wanxiang::grammar_supported();
    let mut changed = false;
    let mut needed = false;
    let mut uncertain = false;
    for id in schemas {
        let result = (|| -> Result<(), String> {
            let schema_path = crate::packages::safe_path(root, &format!("{id}.schema.yaml"))?;
            let Some(schema) = read_yaml(&schema_path)? else {
                return Err("Active schema is unavailable".into());
            };
            let relative = format!("{id}.custom.yaml");
            let path = crate::packages::safe_path(root, &relative)?;
            let content = match fs::read_to_string(&path) {
                Ok(content) => content,
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
                Err(error) => return Err(error.to_string()),
            };
            let original = crate::managed_custom::set_patch(&content, "grammar-hint", None)?;
            let custom: Value =
                serde_yaml::from_str(&original).map_err(|error| error.to_string())?;
            let has_grammar =
                supports_grammar && resolve_schema_grammar_language(root, &schema, &custom).is_some();
            if has_grammar {
                let script = crate::packages::safe_path(root, SCRIPT_PATH)?;
                let existing = match fs::read(&script) {
                    Ok(bytes) => Some(bytes),
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
                    Err(error) => return Err(error.to_string()),
                };
                if existing
                    .as_deref()
                    .is_some_and(|bytes| bytes != SCRIPT.as_bytes())
                {
                    return Err("User-modified grammar hint script was preserved".into());
                }
                if existing.is_none() {
                    fs::create_dir_all(script.parent().unwrap())
                        .map_err(|error| error.to_string())?;
                    crate::scheme_files::write_file_atomic(&script, SCRIPT.as_bytes())
                        .map_err(|error| error.to_string())?;
                    changed = true;
                }
                needed = true;
            }
            // Deduplication must see the marked candidates after the Lua filter yields them.
            let patch = (has_grammar && !original.contains(FILTER))
                .then_some("{engine/filters/@before 0: lua_filter@*keytao_grammar_hint}");
            let updated = crate::managed_custom::set_patch(&original, "grammar-hint", patch)?;
            changed |= crate::managed_custom::write_custom(root, &relative, &content, &updated)?;
            Ok(())
        })();
        if let Err(error) = result {
            uncertain = true;
            tracing::warn!(schema = id, %error, "Skipped grammar hint filter patch");
        }
    }
    if !needed && !uncertain {
        changed |= crate::managed_custom::strip_file(root, SCRIPT_PATH)?;
    }
    Ok(changed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn imported_grammar_map_operations_match_rime_patch_semantics() {
        let root = tempfile::tempdir().unwrap();
        fs::write(root.path().join("demo.schema.yaml"), "grammar: {language: original}\n").unwrap();
        for (patch, expected) in [
            ("grammar/+: {language: weights/demo}", Some("weights/demo")),
            ("grammar/+: {rear_penalty: -2}", Some("original")),
            ("grammar/=: {language: alternate}", Some("alternate")),
            ("grammar/=: {rear_penalty: -2}", None),
            ("grammar: {rear_penalty: -2}", None),
            ("grammar/language/=: alternate", Some("alternate")),
            ("grammar/+: {language/=: alternate}", Some("alternate")),
        ] {
            fs::write(root.path().join("demo.custom.yaml"), format!("patch: {{{patch}}}\n")).unwrap();
            assert_eq!(imported_schema_language(root.path(), "demo").unwrap().as_deref(), expected, "{patch}");
        }
    }

    #[cfg(not(target_os = "ios"))]
    #[test]
    fn lssp_repeated_layout_patches_allow_grammar_selection() {
        let dir = tempfile::tempdir().unwrap();
        let id = "triple_pinyin_lssp";
        let path = dir.path().join(format!("{id}.schema.yaml"));
        let schema = "schema: {schema_id: triple_pinyin_lssp}\nengine: {filters: [uniquifier]}\nlayout:\n  algebra:\n    __patch: layout:/one\n    __patch: layout:/two\n";
        fs::write(&path, schema).unwrap();
        let schemas = BTreeSet::from([id.to_owned()]);
        let defaults = shipped_grammar_languages(dir.path(), &schemas);
        assert!(
            ensure_grammar_model_for_schemas(
                dir.path(),
                "lssp",
                &schemas,
                Some(&defaults),
                false,
                &crate::runtime_materialize::ModelChoices {
                    models: BTreeMap::from([(id.to_owned(), crate::grammar_models::WANXIANG_HANS_ID.to_owned())]),
                    ..Default::default()
                },
                &BTreeMap::new(),
            )
            .unwrap()
        );
        assert!(ensure_for_schemas(dir.path(), &schemas).unwrap());
        let custom = fs::read_to_string(dir.path().join(format!("{id}.custom.yaml"))).unwrap();
        assert!(custom.contains("grammar/language: ../../models/wanxiang-lts-zh-hans"));
        assert!(custom.contains("engine/filters/@before 0: lua_filter@*keytao_grammar_hint"));
        assert_eq!(fs::read_to_string(path).unwrap(), schema);
    }

    #[test]
    fn registers_for_schema_custom_and_included_grammar_configs() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join("wanxiang.schema.yaml"),
            "schema:\n  schema_id: wanxiang\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
        )
        .unwrap();
        fs::write(
            dir.path().join("rime_ice.schema.yaml"),
            "schema:\n  schema_id: rime_ice\n",
        )
        .unwrap();
        fs::write(
            dir.path().join("rime_ice.custom.yaml"),
            "patch:\n  grammar/language: wanxiang-lts-zh-hans\n",
        )
        .unwrap();
        fs::write(
            dir.path().join("grammar.yaml"),
            "patch:\n  grammar:\n    language: custom-model\n",
        )
        .unwrap();
        fs::write(
            dir.path().join("frost.schema.yaml"),
            "schema:\n  schema_id: frost\n",
        )
        .unwrap();
        fs::write(
            dir.path().join("frost.custom.yaml"),
            "patch:\n  __include: grammar:/patch\n",
        )
        .unwrap();
        fs::write(
            dir.path().join("plain.schema.yaml"),
            "schema:\n  schema_id: plain\n",
        )
        .unwrap();

        let schemas = BTreeSet::from([
            "wanxiang".to_owned(),
            "rime_ice".to_owned(),
            "frost".to_owned(),
            "plain".to_owned(),
        ]);

        let configured = shipped_grammar_languages(dir.path(), &schemas);
        assert_eq!(
            configured,
            BTreeMap::from([
                ("frost.custom.yaml".to_owned(), "custom-model".to_owned()),
                ("rime_ice.custom.yaml".to_owned(), "wanxiang-lts-zh-hans".to_owned()),
                ("wanxiang.schema.yaml".to_owned(), "wanxiang-lts-zh-hans".to_owned()),
            ])
        );

        assert!(ensure_for_schemas(dir.path(), &schemas).unwrap());
        assert!(dir.path().join(SCRIPT_PATH).is_file());
        for id in ["wanxiang", "rime_ice", "frost"] {
            let content = fs::read_to_string(dir.path().join(format!("{id}.custom.yaml"))).unwrap();
            assert!(content.contains(FILTER), "{id} missing filter");
        }
        assert!(!dir.path().join("plain.custom.yaml").exists());
        assert!(!ensure_for_schemas(dir.path(), &schemas).unwrap());
    }

    #[test]
    fn custom_empty_language_disables_and_cleans_up_script() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join("wanxiang.schema.yaml"),
            "schema:\n  schema_id: wanxiang\ngrammar:\n  language: wanxiang-lts-zh-hans\n",
        )
        .unwrap();
        let schemas = BTreeSet::from(["wanxiang".to_owned()]);
        assert!(ensure_for_schemas(dir.path(), &schemas).unwrap());
        assert!(dir.path().join(SCRIPT_PATH).is_file());

        // User explicitly disables grammar in custom yaml.
        fs::write(
            dir.path().join("wanxiang.custom.yaml"),
            "patch:\n  grammar/language: ''\n",
        )
        .unwrap();
        assert!(ensure_for_schemas(dir.path(), &schemas).unwrap());
        assert!(!dir.path().join(SCRIPT_PATH).exists());
        assert_eq!(
            fs::read_to_string(dir.path().join("wanxiang.custom.yaml")).unwrap(),
            "patch:\n  grammar/language: ''\n"
        );
    }

    #[test]
    fn user_modified_script_is_preserved() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join("wanxiang.schema.yaml"),
            "grammar:\n  language: wanxiang-lts-zh-hans\n",
        )
        .unwrap();
        fs::create_dir_all(dir.path().join("lua")).unwrap();
        fs::write(dir.path().join(SCRIPT_PATH), "-- custom\n").unwrap();
        let schemas = BTreeSet::from(["wanxiang".to_owned()]);
        assert!(!ensure_for_schemas(dir.path(), &schemas).unwrap());
        assert_eq!(
            fs::read_to_string(dir.path().join(SCRIPT_PATH)).unwrap(),
            "-- custom\n"
        );
        assert!(!crate::managed_custom::strip_file(dir.path(), SCRIPT_PATH).unwrap());
    }
}
