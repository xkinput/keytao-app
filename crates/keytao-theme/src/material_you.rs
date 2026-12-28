//! Generate a v3 theme source from Android's system palette.

use std::collections::BTreeMap;

use serde_json::{json, Value};

use crate::source::{parse_theme_source_json, ThemeSource, THEME_SOURCE_VERSION};

pub const SYSTEM_THEME_ID: &str = "keytao.material-you";
pub(crate) const MAX_PALETTE_BYTES: usize = 64 * 1024;

const SHADES: [&str; 17] = [
    "accent1_0",
    "accent1_100",
    "accent1_200",
    "accent1_300",
    "accent1_600",
    "accent1_700",
    "accent1_800",
    "accent2_100",
    "accent2_700",
    "neutral1_10",
    "neutral1_50",
    "neutral1_100",
    "neutral1_700",
    "neutral1_800",
    "neutral1_900",
    "neutral2_200",
    "neutral2_700",
];

fn parse_palette(json: &str) -> Result<BTreeMap<&'static str, String>, String> {
    if json.len() >= MAX_PALETTE_BYTES {
        return Err("System palette must be smaller than 64 KiB".into());
    }
    let palette: Value = serde_json::from_str(json).map_err(|error| error.to_string())?;
    SHADES
        .into_iter()
        .map(|key| {
            let color = palette
                .get(key)
                .and_then(Value::as_str)
                .and_then(|value| value.strip_prefix('#'))
                .filter(|hex| hex.len() == 6 && hex.bytes().all(|byte| byte.is_ascii_hexdigit()))
                .ok_or_else(|| format!("Missing or invalid system palette shade {key}"))?;
            Ok((key, format!("#{}", color.to_ascii_uppercase())))
        })
        .collect()
}

pub(crate) fn normalize_palette(json: &str) -> Result<String, String> {
    serde_json::to_string(&parse_palette(json)?).map_err(|error| error.to_string())
}

pub(crate) fn material_you_source(palette_json: &str) -> Result<ThemeSource, String> {
    let palette = parse_palette(palette_json)?;
    let appearance = |dark| {
        let shade = |light, dark_shade| palette.get(if dark { dark_shade } else { light });
        let accent = shade("accent1_600", "accent1_200");
        let background = shade("neutral1_50", "neutral1_900");
        let foreground = shade("neutral1_900", "neutral1_100");
        let muted = shade("neutral2_700", "neutral2_200");
        let border = shade("neutral2_200", "neutral2_700");
        let tonal_background = shade("accent2_100", "accent2_700");
        let tonal_foreground = shade("accent2_700", "accent2_100");
        let key_background = shade("neutral1_10", "neutral1_800");
        let tonal_key = json!({"background": tonal_background, "foreground": tonal_foreground});

        json!({
            "common": {"accentColor": accent, "backgroundColor": background},
            "pc": {
                "panel": {"background": background, "borderColor": border},
                "candidate": {
                    "foreground": foreground,
                    "labelColor": muted,
                    "commentColor": muted,
                    "selectedBackground": tonal_background,
                    "selectedForeground": tonal_foreground,
                    "selectedCommentColor": tonal_foreground,
                    "selectedLabelColor": accent,
                    "selectedBorderColor": accent,
                },
            },
            "mobile": {"keyboard": {
                "background": background,
                "key": {
                    "background": key_background,
                    "foreground": foreground,
                    "hintForeground": muted,
                    "borderColor": border,
                    "pressedBackground": shade("neutral1_100", "neutral1_700"),
                },
                "keyTypes": {
                    "function": tonal_key,
                    "enter": {
                        "background": accent,
                        "foreground": shade("accent1_0", "accent1_800"),
                        "pressedBackground": shade("accent1_700", "accent1_300"),
                    },
                },
                "keyClasses": {
                    "accent": tonal_key,
                },
                "keyStates": {"shiftOn": {
                    "background": shade("accent1_100", "accent1_700"),
                    "foreground": shade("accent1_700", "accent1_100"),
                    "borderColor": accent,
                }},
                "toolbar": {
                    "background": background,
                    "foreground": muted,
                    "activeBackground": tonal_background,
                    "selectedForeground": accent,
                },
            }},
        })
    };

    let source = json!({
        "version": THEME_SOURCE_VERSION,
        "meta": {"id": SYSTEM_THEME_ID, "name": "Material You", "appearance": "both"},
        "light": appearance(false),
        "dark": appearance(true),
    });
    parse_theme_source_json(&source.to_string())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::source::resolve_theme_source;
    use crate::theme_store::tests::{assert_custom_theme, assert_mobile_contrast};
    use crate::{contrast_ratio, EffectiveColorScheme};

    // Android SDK 36, platforms/android-36/data/res/values/colors.xml.
    pub(crate) const SDK_PALETTE: &str = r##"{
        "accent1_0": "#FFFFFF", "accent1_100": "#D9E2FF", "accent1_200": "#B0C6FF",
        "accent1_300": "#94AAE4", "accent1_600": "#475D92", "accent1_700": "#2F4578",
        "accent1_800": "#152E60", "accent2_100": "#DCE2F9", "accent2_700": "#404659",
        "neutral1_10": "#FEFBFF", "neutral1_50": "#F1F0F7", "neutral1_100": "#E2E2E9",
        "neutral1_700": "#45464C", "neutral1_800": "#2F3036", "neutral1_900": "#1A1B20",
        "neutral2_200": "#C5C6D0", "neutral2_700": "#44464F"
    }"##;

    const HIGH_CHROMA_PALETTE: &str = r##"{
        "accent1_0": "#FFFFFF", "accent1_100": "#FFD8EA", "accent1_200": "#FFACD6",
        "accent1_300": "#F87EBA", "accent1_600": "#A40065", "accent1_700": "#7D004C",
        "accent1_800": "#570034", "accent2_100": "#A5F2DB", "accent2_700": "#005141",
        "neutral1_10": "#FFFBFC", "neutral1_50": "#F8EFF2", "neutral1_100": "#EADFE3",
        "neutral1_700": "#484548", "neutral1_800": "#333033", "neutral1_900": "#1E1A1D",
        "neutral2_200": "#CEC3C9", "neutral2_700": "#4B4448"
    }"##;

    const NEAR_GREY_PALETTE: &str = r##"{
        "accent1_0": "#FFFFFF", "accent1_100": "#E2E2E6", "accent1_200": "#C5C6CB",
        "accent1_300": "#AAABB0", "accent1_600": "#5E5E64", "accent1_700": "#46464B",
        "accent1_800": "#303035", "accent2_100": "#E4E2E5", "accent2_700": "#48464A",
        "neutral1_10": "#FCFCFC", "neutral1_50": "#F1F1F1", "neutral1_100": "#E2E2E2",
        "neutral1_700": "#464646", "neutral1_800": "#303030", "neutral1_900": "#1B1B1B",
        "neutral2_200": "#C6C6C7", "neutral2_700": "#464647"
    }"##;

    #[test]
    fn normalization_rejects_missing_invalid_and_oversized_palettes() {
        let mut palette: Value = serde_json::from_str(SDK_PALETTE).unwrap();
        palette.as_object_mut().unwrap().remove("accent1_600");
        assert!(normalize_palette(&palette.to_string()).is_err());

        for value in [json!("#475D9Z"), json!("#475D92FF"), json!(47592)] {
            palette["accent1_600"] = value;
            assert!(normalize_palette(&palette.to_string()).is_err());
        }

        let at_limit = format!(
            "{SDK_PALETTE}{}",
            " ".repeat(MAX_PALETTE_BYTES - SDK_PALETTE.len())
        );
        assert!(normalize_palette(&at_limit[..MAX_PALETTE_BYTES - 1]).is_ok());
        assert!(normalize_palette(&at_limit).is_err());
    }

    #[test]
    fn normalization_retains_only_sorted_uppercase_shades() {
        let mut palette: Value = serde_json::from_str(&SDK_PALETTE.to_ascii_lowercase()).unwrap();
        palette["extra"] = json!(false);
        let canonical = normalize_palette(&palette.to_string()).unwrap();
        assert_eq!(canonical, normalize_palette(SDK_PALETTE).unwrap());
        assert_eq!(
            canonical,
            serde_json::from_str::<Value>(SDK_PALETTE)
                .unwrap()
                .to_string()
        );
    }

    #[test]
    fn generated_palettes_keep_desktop_and_mobile_colors_readable() {
        for (name, palette) in [
            ("SDK 36", SDK_PALETTE),
            ("High chroma", HIGH_CHROMA_PALETTE),
            ("Near grey", NEAR_GREY_PALETTE),
        ] {
            let source = material_you_source(palette).unwrap();
            assert_eq!(source.id(), SYSTEM_THEME_ID);
            assert!(
                source.report.dropped.is_empty(),
                "{name}: {:?}",
                source.report
            );
            assert!(
                source.report.clamped.is_empty(),
                "{name}: {:?}",
                source.report
            );
            assert!(
                source.report.unknown.is_empty(),
                "{name}: {:?}",
                source.report
            );
            assert_custom_theme(&source);

            for scheme in [EffectiveColorScheme::Light, EffectiveColorScheme::Dark] {
                let theme = resolve_theme_source(&source, scheme);
                for (background, foreground) in [
                    (theme.panel.background, theme.candidate.foreground),
                    (theme.panel.background, theme.candidate.comment_color),
                    (
                        theme.candidate.selected_background,
                        theme.candidate.selected_foreground,
                    ),
                    (
                        theme.candidate.selected_background,
                        theme.candidate.selected_comment_color,
                    ),
                ] {
                    assert!(
                        contrast_ratio(background, foreground) >= 4.5,
                        "{name} {scheme:?}"
                    );
                }
                let (pair, ratio) = assert_mobile_contrast(name, scheme, &theme.mobile);
                println!("{name} {scheme:?}: {pair} {ratio:.3}");
            }
        }
    }
}
