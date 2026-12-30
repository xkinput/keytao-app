//! Check the actual Swift decoder field list without building a platform frontend.
use keytao_theme::{source::*, *};
use serde_json::{json, Value};

fn swift_fields(name: &str) -> Vec<(&'static str, &'static str)> {
    let swift = include_str!("../../keytao-macos-ime/Sources/KeyTaoIME/ImeTheme.swift");
    let declaration = format!("struct {name}: Codable");
    swift
        .split_once(&declaration)
        .unwrap()
        .1
        .split("\n    }")
        .next()
        .unwrap()
        .lines()
        .map(str::trim)
        .filter_map(|line| line.strip_prefix("var "))
        .filter(|line| !line.contains('{'))
        .filter_map(|line| line.split_once(": "))
        .collect()
}

fn check_fields(name: &str, value: &Value) {
    for (field, kind) in swift_fields(name) {
        let field_value = value.get(field);
        if kind.ends_with('?') && field_value.is_none_or(Value::is_null) {
            continue;
        }
        let v = field_value.unwrap_or_else(|| panic!("Swift {name}.{field} missing"));
        match kind.trim_end_matches('?') {
            "String"
            | "ThemeFontWeight"
            | "CandidateCommentPosition"
            | "CandidatePanelOrientation"
            | "ThemeColorScheme"
            | "EffectiveThemeColorScheme" => assert!(v.is_string(), "{name}.{field}"),
            "CGFloat" | "TimeInterval" | "Int" => assert!(v.is_number(), "{name}.{field}"),
            "Bool" => assert!(v.is_boolean(), "{name}.{field}"),
            "ThemeColor" => {
                for component in ["red", "green", "blue", "alpha"] {
                    assert!(
                        v[component].as_u64().is_some_and(|n| n <= 255),
                        "{name}.{field}.{component}"
                    );
                }
            }
            "ShadowStyle" => check_fields("ShadowStyle", v),
            _ => panic!("Unrecognized Swift decoder type: {kind}"),
        }
    }
}

#[test]
fn compiled_json_round_trips_against_swift_decoder_fields() {
    for appearance in ["both", "light", "dark"] {
        let source = parse_theme_source_json(&json!({
            "version": 3,
            "meta": {"id": "my.contract", "name": "Contract", "appearance": appearance},
            "common": {"accentColor": "#12345678", "font": {"family": "A, B", "weight": "heavy"}},
            "pc": {"font": {"commentSize": 17}, "candidate": {"commentPosition": "below"}},
            "light": {"pc": {"candidate": {"selectedIndicatorColor": "#137B87"}}},
            "mobile": {
                "keyboard": {"key": {"background": "#12345678"}},
                "candidateBar": {"commentPosition": "inline", "commentFontSize": 30}
            }
        }).to_string()).unwrap();
        let compiled = compile_theme(&source, "").unwrap();
        let path = std::env::temp_dir().join(format!(
            "keytao-swift-contract-{}-{appearance}.yaml",
            std::process::id()
        ));
        std::fs::write(&path, compiled).unwrap();
        for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
            let theme = resolve_theme_from_paths_with_system_scheme(None, Some(&path), scheme);
            let encoded = resolved_renderer_theme_json(&theme).unwrap();
            let decoded: Value = serde_json::from_str(&encoded).unwrap();
            for (name, field) in [
                ("Ui", "ui"),
                ("Font", "font"),
                ("Panel", "panel"),
                ("CandidateOption", "candidate"),
                ("Navigation", "navigation"),
                ("ModeHint", "modeHint"),
            ] {
                check_fields(name, &decoded[field]);
            }
            assert_eq!(decoded["version"], 2);
            assert_eq!(decoded["candidate"]["commentPosition"], "below");
            assert_eq!(decoded["font"]["commentSize"], 17.0);
            assert_eq!(decoded["mobile"]["candidateBar"]["commentPosition"], "inline");
            assert_eq!(decoded["mobile"]["candidateBar"]["commentFontSize"], 24.0);
            assert_eq!(
                decoded["mobile"],
                resolve_theme_source(&source, scheme).mobile
            );
            assert_eq!(
                decoded,
                serde_json::from_str::<Value>(&serde_json::to_string(&decoded).unwrap()).unwrap()
            );
        }
        std::fs::remove_file(path).unwrap();
    }
}

#[test]
fn v3_preview_matches_saved_source_and_preserves_explicit_styles() {
    let source=parse_theme_source_json(&json!({"version":3,"meta":{"id":"my.preview","name":"Preview","appearance":"both"},"pc":{"candidate":{"selectedBackground":"#11223344","cornerRadius":3}},"mobile":{"keyboard":{"key":{"background":"#10203040"}}}}).to_string()).unwrap();
    let dir = std::env::temp_dir().join(format!("keytao-source-preview-{}", std::process::id()));
    std::fs::create_dir_all(dir.join("themes")).unwrap();
    let path = dir.join("theme.yaml");
    let source_path = dir.join("themes/my.preview.yaml");
    let original = source.to_yaml().unwrap();
    std::fs::write(&source_path, &original).unwrap();
    std::fs::write(&path, compile_theme(&source, "").unwrap()).unwrap();
    let preview = resolve_candidate_panel_preview_from_paths(
        None,
        Some(&path),
        EffectiveColorScheme::Dark,
        UiColorScheme::Light,
        "#445566",
        24.0,
        Some(20.0),
        "#FFFFFF",
    )
    .unwrap();
    assert_eq!(std::fs::read_to_string(&source_path).unwrap(), original);
    write_ime_ui_settings_to_path(
        &path,
        UiColorScheme::Light,
        PanelOrientation::Horizontal,
        Some("#445566".into()),
        24.0,
        Some(20.0),
        "#FFFFFF".into(),
    )
    .unwrap();
    let saved = scaled_candidate_panel(&resolve_theme_from_paths_with_system_scheme(
        None,
        Some(&path),
        EffectiveColorScheme::Dark,
    ));
    assert_eq!(
        resolved_theme_json(&preview).unwrap(),
        resolved_theme_json(&saved).unwrap()
    );
    assert_eq!(saved.candidate.selected_background.alpha, 0x44);
    assert_eq!(saved.candidate.corner_radius, 3.0);
    std::fs::remove_dir_all(dir).unwrap();
}

#[test]
fn resolved_json_omits_effective_file_and_index_without_imported_fonts() {
    let dir = std::env::temp_dir().join(format!("keytao-no-imported-json-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("theme.yaml");

    // Unknown family: no effective_family, no effectiveFile/effectiveIndex.
    std::fs::write(&path, "font:\n  family: \"Nonexistent Custom Family\"\n").unwrap();
    let theme = resolve_theme_from_paths_with_system_scheme(
        None,
        Some(&path),
        EffectiveColorScheme::Light,
    );
    assert_eq!(theme.font.effective_family, None);
    assert_eq!(theme.font.effective_file, None);
    assert_eq!(theme.font.effective_index, 0);
    let decoded: Value = serde_json::from_str(&resolved_theme_json(&theme).unwrap()).unwrap();
    assert!(decoded["font"].get("effectiveFile").is_none());
    assert!(decoded["font"].get("effectiveIndex").is_none());

    // System font without imported fonts: on non-Android JSON stays identical (no effectiveFile/effectiveIndex).
    let mut system_db = fontdb::Database::new();
    system_db.load_system_fonts();
    if let Some(system_family) = system_db
        .faces()
        .flat_map(|face| face.families.iter())
        .map(|(name, _)| name.as_str())
        .find(|name| !name.starts_with('.') && name.is_ascii())
    {
        std::fs::write(&path, format!("font:\n  family: \"{system_family}\"\n")).unwrap();
        let theme = resolve_theme_from_paths_with_system_scheme(
            None,
            Some(&path),
            EffectiveColorScheme::Light,
        );
        assert_eq!(theme.font.effective_family.as_deref(), Some(system_family));
        #[cfg(not(target_os = "android"))]
        {
            assert_eq!(theme.font.effective_file, None);
            assert_eq!(theme.font.effective_index, 0);
            let json_text = resolved_theme_json(&theme).unwrap();
            let decoded: Value = serde_json::from_str(&json_text).unwrap();
            assert!(decoded["font"].get("effectiveFile").is_none());
            assert!(decoded["font"].get("effectiveIndex").is_none());
        }
    }
    let _ = std::fs::remove_dir_all(&dir);
}
