//! Non-flaky work-count budget check in a fresh process: resolving the default
//! theme must parse at most one built-in preset, never the full preset catalog.

use keytao_theme::{
    resolve_theme_from_paths_with_system_scheme, theme_store::built_in_presets_parsed_count,
    EffectiveColorScheme,
};

#[test]
fn first_default_theme_resolution_parses_at_most_one_built_in_preset() {
    let dir = std::env::temp_dir().join(format!("keytao-work-budget-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let missing_theme = dir.join("theme.yaml");

    assert_eq!(built_in_presets_parsed_count(), 0);
    let first = resolve_theme_from_paths_with_system_scheme(
        None,
        Some(&missing_theme),
        EffectiveColorScheme::Light,
    );
    assert_eq!(first.font.effective_family, None);
    assert_eq!(
        built_in_presets_parsed_count(),
        1,
        "first resolution must parse only the active platform preset, not all built-in presets"
    );

    let second = resolve_theme_from_paths_with_system_scheme(
        None,
        Some(&missing_theme),
        EffectiveColorScheme::Dark,
    );
    assert_eq!(second.font.effective_family, None);
    assert_eq!(
        built_in_presets_parsed_count(),
        1,
        "repeat resolution must reuse the cached preset without parsing more"
    );

    let _ = std::fs::remove_dir_all(&dir);
}
