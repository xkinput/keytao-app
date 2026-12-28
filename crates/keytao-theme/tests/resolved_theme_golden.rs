use keytao_theme::{
    resolve_theme_from_paths_with_system_scheme, resolved_renderer_theme_json, resolved_theme_json,
    source::*, EffectiveColorScheme,
};
use serde_json::Value;

#[test]
fn default_resolved_json_matches_renderer_contract_in_both_appearances() {
    let source = parse_theme_source_json(
        r#"{"version":3,"meta":{"id":"keytao.default","name":"Default","appearance":"both"}}"#,
    )
    .unwrap();
    for (scheme, golden, ios_golden) in [
        (
            EffectiveColorScheme::Light,
            include_str!("fixtures/default-light.json"),
            include_str!("fixtures/default-ios-light.json"),
        ),
        (
            EffectiveColorScheme::Dark,
            include_str!("fixtures/default-dark.json"),
            include_str!("fixtures/default-ios-dark.json"),
        ),
    ] {
        let actual: Value = serde_json::from_str(
            &resolved_renderer_theme_json(&resolve_theme_source(&source, scheme)).unwrap(),
        )
        .unwrap();
        let expected: Value = serde_json::from_str(if cfg!(target_os = "ios") {
            ios_golden
        } else {
            golden
        })
        .unwrap();
        assert_eq!(
            actual, expected,
            "{scheme:?} renderer fields or defaults changed"
        );
    }
}

/// What KeyTao looks like until somebody chooses a theme (platform default), plus 留白 contract.
#[test]
fn the_look_without_a_theme_matches_its_contract_in_both_appearances() {
    let blank = parse_theme_source_json(include_str!("../presets/blank.json")).unwrap();
    for (scheme, golden) in [
        (EffectiveColorScheme::Light, include_str!("fixtures/blank-light.json")),
        (EffectiveColorScheme::Dark, include_str!("fixtures/blank-dark.json")),
    ] {
        let actual: Value = serde_json::from_str(
            &resolved_renderer_theme_json(&resolve_theme_source(&blank, scheme)).unwrap(),
        )
        .unwrap();
        assert_eq!(actual, serde_json::from_str::<Value>(golden).unwrap(), "{scheme:?}");
    }
    let default_id = keytao_theme::theme_store::default_theme_id(None);
    let default_yaml = match default_id {
        "keytao.macos" => include_str!("../presets/macos.yaml"),
        "keytao.windows" => include_str!("../presets/windows.yaml"),
        "keytao.gnome" => include_str!("../presets/gnome.yaml"),
        "keytao.liquid-glass" => include_str!("../presets/liquid-glass.yaml"),
        "keytao.flow" => include_str!("../presets/flow.json"),
        _ => include_str!("../presets/blank.json"),
    };
    let expected_source = parse_theme_source_yaml(default_yaml).unwrap();
    for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
        let theme = resolve_theme_from_paths_with_system_scheme(None, None, scheme);
        let actual: Value =
            serde_json::from_str(&resolved_renderer_theme_json(&theme).unwrap()).unwrap();
        let expected: Value = serde_json::from_str(
            &resolved_renderer_theme_json(&resolve_theme_source(&expected_source, scheme)).unwrap(),
        )
        .unwrap();
        assert_eq!(actual, expected, "{default_id} {scheme:?}");
    }
}

#[test]
fn emergency_renderer_fallbacks_match_the_look_without_a_theme() {
    let flow = parse_theme_source_json(include_str!("../presets/flow.json")).unwrap();
    let android_json =
        resolved_renderer_theme_json(&resolve_theme_source(&flow, EffectiveColorScheme::Light))
            .unwrap();
    let liquid_glass =
        parse_theme_source_yaml(include_str!("../presets/liquid-glass.yaml")).unwrap();
    let ios_json = resolved_renderer_theme_json(&resolve_theme_source(
        &liquid_glass,
        EffectiveColorScheme::Light,
    ))
    .unwrap();

    if std::env::var_os("KEYTAO_UPDATE_PHONE_FALLBACKS").is_some() {
        let root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"));
        std::fs::write(
            root.join("../../flutter_app/android/app/src/main/assets/keytao-default-theme.json"),
            format!("{android_json}\n"),
        )
        .unwrap();
        std::fs::write(
            root.join("../keytao-ios-ime/Sources/KeyTaoIOSIME/Resources/default-theme-light.json"),
            format!("{ios_json}\n"),
        )
        .unwrap();
        return;
    }

    let expected_android: Value = serde_json::from_str(&android_json).unwrap();
    let android =
        include_str!("../../../flutter_app/android/app/src/main/assets/keytao-default-theme.json");
    assert_eq!(
        serde_json::from_str::<Value>(android).unwrap(),
        expected_android,
        "Android bundled fallback must match 流光 (keytao.flow) light"
    );

    let expected_ios: Value = serde_json::from_str(&ios_json).unwrap();
    let ios = include_str!(
        "../../keytao-ios-ime/Sources/KeyTaoIOSIME/Resources/default-theme-light.json"
    );
    assert_eq!(
        serde_json::from_str::<Value>(ios).unwrap(),
        expected_ios,
        "iOS bundled fallback must match 液态玻璃 (keytao.liquid-glass) light"
    );

    let swift = include_str!("../../keytao-macos-ime/Sources/KeyTaoIME/ImeTheme.swift");
    // The Mac starts with its own look too.
    let mac = parse_theme_source_yaml(include_str!("../presets/macos.yaml")).unwrap();
    for (name, scheme) in [
        ("fallbackLightJSON", EffectiveColorScheme::Light),
        ("fallbackDarkJSON", EffectiveColorScheme::Dark),
    ] {
        let fallback = swift
            .split_once(&format!("private static let {name} = #\""))
            .unwrap()
            .1
            .split_once("\"#")
            .unwrap()
            .0;
        let expected: Value = serde_json::from_str(
            &resolved_renderer_theme_json(&resolve_theme_source(&mac, scheme)).unwrap(),
        )
        .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(fallback).unwrap(),
            expected,
            "{name}"
        );
    }
}

#[test]
fn editor_and_native_candidate_metrics_use_the_same_rust_scale() {
    let source_json =
        r#"{"version":3,"meta":{"id":"my.scaled","name":"Scaled"},"pc":{"font":{"size":34}}}"#;
    let source = parse_theme_source_json(source_json).unwrap();
    let theme = resolve_theme_source(&source, EffectiveColorScheme::Light);
    let preview: Value = serde_json::from_str(
        &keytao_theme::editor::resolve_theme_editor_preview(source_json, false).unwrap(),
    )
    .unwrap();
    let native: Value = serde_json::from_str(
        &resolved_renderer_theme_json(&keytao_theme::scaled_candidate_panel(&theme)).unwrap(),
    )
    .unwrap();
    assert_eq!(preview, native);
    assert_eq!(preview["panel"]["paddingX"], 16.0);
    assert_eq!(preview["mobile"], theme.mobile);
    let legacy: Value = serde_json::from_str(&resolved_theme_json(&theme).unwrap()).unwrap();
    assert!(legacy["candidate"].get("preeditCaretColor").is_none());
    assert!(legacy["panel"].get("shadowStyle").is_none());
    assert!(legacy["modeHint"].get("shadowStyle").is_none());
}
