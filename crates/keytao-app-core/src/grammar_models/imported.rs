use super::*;
use crate::package_store::PackageStore;

#[derive(Debug, Serialize)]
pub struct ImportedModelDefaults {
    pub files: BTreeMap<String, u64>,
    pub schema_languages: BTreeMap<String, String>,
}

pub(crate) fn imported_override_language(id: &str) -> String {
    format!(".keytao-shared-{id}")
}

pub fn imported_model_defaults(
    core: &Core,
    key: &str,
) -> Result<Option<ImportedModelDefaults>, CoreError> {
    if !crate::scheme::is_local_scheme_key(key) {
        return Ok(None);
    }
    let _guard = core
        .pending_package
        .lock()
        .unwrap_or_else(|err| err.into_inner());
    let package = PackageStore::new(core).checked_package_path(key)?;
    let (stored, _) = PackageStore::file_inventory_at(&package, key, false)?;
    let files = stored
        .files
        .iter()
        .filter(|f| f.path.ends_with(".gram") && f.size > 0)
        .map(|f| (f.path.clone(), f.size))
        .collect::<BTreeMap<_, _>>();
    let root = crate::packages::safe_path(&package, "files").map_err(CoreError::Other)?;
    let mut schema_languages = BTreeMap::new();
    for entry in &stored.files {
        if let Some(id) = entry
            .path
            .strip_suffix(".schema.yaml")
            .filter(|id| !id.contains('/'))
            && let Some(language) = crate::grammar_hint::imported_schema_language(&root, id)
                .map_err(CoreError::Other)?
        {
            schema_languages.insert(id.to_owned(), language);
        }
    }
    Ok(
        (!files.is_empty() || !schema_languages.is_empty()).then_some(ImportedModelDefaults {
            files,
            schema_languages,
        }),
    )
}

#[cfg(all(test, any(target_os = "macos", target_os = "linux")))]
mod tests {
    use super::*;
    use crate::scheme_host::tests::AddonHost;

    #[tokio::test]
    async fn imported_defaults_follow_each_schema_and_preserve_packaged_weights() {
        if crate::run_librime_test_in_child(
            "grammar_models::imported::tests::imported_defaults_follow_each_schema_and_preserve_packaged_weights",
        ) {
            return;
        }
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let host = AddonHost::new(root);
        host.write_bundled_keytao();
        let local = root.join("import");
        fs::create_dir(&local).unwrap();
        let grammar = OCTAGRAM_HANS_ID;
        fs::write(local.join("default.yaml"), "schema_list: [{schema: demo}, {schema: demo_alt}, {schema: demo_patch}, {schema: demo_linked}, {schema: demo_missing}]\n").unwrap();
        fs::write(
            local.join("defaults.yaml"),
            format!("grammar: {{language: {grammar}}}\noptions: {{menu/page_size: 6}}\n"),
        )
        .unwrap();
        for id in [
            "demo",
            "demo_alt",
            "demo_patch",
            "demo_linked",
            "demo_missing",
        ] {
            let mut schema = format!(
                "schema: {{schema_id: {id}, name: {id}}}\nengine: {{translators: [table_translator]}}\ntranslator: {{dictionary: demo}}\n"
            );
            if id == "demo_patch" {
                schema.push_str("__patch: defaults:/options\n");
                fs::write(
                    local.join("demo_patch.custom.yaml"),
                    "patch: {grammar/language: unused}\n",
                )
                .unwrap();
            } else if id == "demo_linked" {
                schema.push_str("__patch: [defaults:/options, 'demo_linked.custom:/patch?']\n");
                fs::write(
                    local.join("demo_linked.custom.yaml"),
                    "patch: {grammar/language: unused}\n",
                )
                .unwrap();
            } else if id == "demo_missing" {
                schema.push_str(&format!(
                    "grammar: {{language: {OCTAGRAM_HANT_ID}}}\n__patch: []\n"
                ));
            }
            fs::write(local.join(format!("{id}.schema.yaml")), schema).unwrap();
        }
        fs::write(
            local.join("demo.custom.yaml"),
            "patch: {grammar: {__include: 'defaults:/grammar'}}\n",
        )
        .unwrap();
        fs::write(
            local.join("demo.dict.yaml"),
            "---\nname: demo\nversion: '1'\n...\n甲\tj\n",
        )
        .unwrap();
        fs::write(local.join(format!("{grammar}.gram")), b"package").unwrap();
        fs::write(local.join("unused.gram"), b"spare").unwrap();
        let key = crate::packages::import_local_scheme(&host.core, &local, "Demo", None).unwrap();
        let defaults = imported_model_defaults(&host.core, &key).unwrap().unwrap();
        assert_eq!(defaults.files.len(), 2);
        assert_eq!(defaults.files[&format!("{grammar}.gram")], 7);
        assert_eq!(
            defaults.schema_languages,
            BTreeMap::from([
                ("demo".into(), grammar.into()),
                ("demo_linked".into(), "unused".into()),
                ("demo_missing".into(), OCTAGRAM_HANT_ID.into()),
            ])
        );
        let missing_file = format!("{OCTAGRAM_HANT_ID}.gram");
        assert!(!defaults.files.contains_key(&missing_file));
        let runtime = keytao_core::RuntimeDirs::isolated_user_data_dir(root, &key).unwrap();
        let compiled = |id: &str| -> Option<String> {
            let build = keytao_core::RuntimeDirs::build_dir(&runtime).unwrap();
            let bytes = fs::read(build.join(format!("{id}.schema.yaml"))).unwrap();
            let doc = crate::upload_bundle::read_rime_yaml(&bytes).unwrap();
            doc["grammar"]["language"].as_str().map(str::to_owned)
        };
        host.deploy_package(&key).await.unwrap();
        assert_eq!(compiled("demo").as_deref(), Some(grammar));
        assert_eq!(compiled("demo_linked").as_deref(), Some("unused"));
        set_schema_model(&host.core, &key, "demo_linked", None, &host)
            .await
            .unwrap();
        assert_eq!(compiled("demo_linked").as_deref(), Some(""));
        assert!(
            compiled("demo_alt")
                .as_deref()
                .unwrap_or_default()
                .is_empty(),
            "unexpected sibling language: {:?}",
            compiled("demo_alt")
        );
        let off = set_schema_model(&host.core, &key, "demo", None, &host)
            .await
            .unwrap();
        assert_eq!(off.schema_models[&key]["demo"], IMPORTED_MODEL_OFF);
        assert_eq!(compiled("demo").as_deref(), Some(""));
        fs::create_dir_all(root.join("models")).unwrap();
        fs::write(
            root.join(store_relative_path(&format!("{grammar}.gram"))),
            valid_test_gram_bytes(b"global"),
        )
        .unwrap();
        // With relative models/ paths, an unrelated user file named `.keytao-shared-*.gram`
        // in runtime/ is never touched or collided with.
        let alias = runtime.join(format!("{}.gram", imported_override_language(grammar)));
        fs::write(&alias, b"personal").unwrap();
        set_schema_model(&host.core, &key, "demo_alt", Some(grammar), &host)
            .await
            .unwrap();
        assert_eq!(
            compiled("demo_alt"),
            Some(managed_grammar_language(&key, grammar))
        );
        assert_eq!(fs::read(&alias).unwrap(), b"personal");
        fs::remove_file(&alias).unwrap();
        let restored = set_schema_model(
            &host.core,
            &key,
            "demo",
            Some(IMPORTED_MODEL_DEFAULT),
            &host,
        )
        .await
        .unwrap();
        assert!(!restored.schema_models[&key].contains_key("demo"));
        assert_eq!(compiled("demo").as_deref(), Some(grammar));
        assert_eq!(
            fs::read(runtime.join(format!("{grammar}.gram"))).unwrap(),
            b"package"
        );
        assert_eq!(
            fs::read(local.join("demo.custom.yaml")).unwrap(),
            b"patch: {grammar: {__include: 'defaults:/grammar'}}\n"
        );
        let err = set_schema_model(&host.core, &key, "demo_patch", Some(grammar), &host)
            .await
            .unwrap_err();
        assert!(
            err.to_string().contains("demo_patch.custom:/patch?"),
            "{err}"
        );
        let status = status(&host.core, root).unwrap();
        assert!(!status.schema_models[&key].contains_key("demo_patch"));
        assert_eq!(
            compiled("demo_alt"),
            Some(managed_grammar_language(&key, grammar))
        );
        assert_eq!(compiled("demo").as_deref(), Some(grammar));
        assert!(
            compiled("demo_patch")
                .as_deref()
                .unwrap_or_default()
                .is_empty()
        );
        // A missing native model must stay missing even if another schema chooses that download.
        let shared = root.join(store_relative_path(&missing_file));
        fs::write(&shared, valid_test_gram_bytes(b"download")).unwrap();
        let legacy_link = runtime.join(&missing_file);
        fs::hard_link(&shared, &legacy_link).unwrap();
        set_schema_model(&host.core, &key, "demo_alt", Some(OCTAGRAM_HANT_ID), &host)
            .await
            .unwrap();
        assert_eq!(compiled("demo_missing").as_deref(), Some(OCTAGRAM_HANT_ID));
        let expected_hant = managed_grammar_language(&key, OCTAGRAM_HANT_ID);
        assert_eq!(compiled("demo_alt").as_deref(), Some(expected_hant.as_str()));
        assert!(!runtime.join(format!("{}.gram", imported_override_language(OCTAGRAM_HANT_ID))).exists());
        // Simulate an already-deployed release with per-schema choices and a legacy link in runtime/.
        let settings_path = root.join(keytao_core::RuntimeDirs::SETTINGS_FILE);
        let mut settings: serde_json::Value =
            serde_json::from_slice(&fs::read(&settings_path).unwrap()).unwrap();
        settings
            .as_object_mut()
            .unwrap()
            .remove("private_imported_model_links");
        fs::write(settings_path, serde_json::to_vec(&settings).unwrap()).unwrap();
        let legacy_alias = runtime.join(format!("{}.gram", imported_override_language(OCTAGRAM_HANT_ID)));
        fs::hard_link(&shared, &legacy_alias).unwrap();
        let count = || host.deploys.load(std::sync::atomic::Ordering::SeqCst);
        let before = count();
        let updated = refresh_schema_model_status(&host.core, root, &host)
            .await
            .unwrap();
        assert!(
            updated.migration_errors.is_empty(),
            "{:?}",
            updated.migration_errors
        );
        assert_eq!(count(), before + 1);
        assert!(!legacy_alias.exists());
        refresh_schema_model_status(&host.core, root, &host)
            .await
            .unwrap();
        assert_eq!(count(), before + 1);
        set_schema_model(
            &host.core,
            &key,
            "demo_alt",
            Some(IMPORTED_MODEL_DEFAULT),
            &host,
        )
        .await
        .unwrap();
        assert!(!legacy_alias.exists());
    }
}
