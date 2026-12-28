//! The look of the retired `keytao.standard` default: glass keys on a tinted ground.
//!
//! Kept so own copies of the old default continue to follow accent, ground and radius controls
//! through `follow_controls` and `brings_accent`, and so edited `keytao.standard` installs
//! migrate faithfully.

use serde_json::{json, Value};

use crate::source::{parse_theme_source_json, ThemeSource, THEME_SOURCE_VERSION};
use crate::{mobile_theme::relative_luminance, parse_color, EffectiveColorScheme, RgbaColor, UiTheme};

pub(crate) const OLD_DEFAULT_THEME_ID: &str = "keytao.standard";
pub const DEFAULT_ACCENT: &str = "#3B73D9";

type Rgb = [f64; 3];

fn rgb(hex: &str) -> Rgb {
    let color = parse_color(hex).expect("recipe color");
    [color.red, color.green, color.blue].map(f64::from)
}

fn bytes(color: Rgb) -> RgbaColor {
    let [red, green, blue] = color.map(|channel| channel.round() as u8);
    RgbaColor { red, green, blue, alpha: 255 }
}

fn mix(a: Rgb, b: Rgb, amount: f64) -> Rgb {
    std::array::from_fn(|i| (a[i] + (b[i] - a[i]) * amount).round())
}

fn hex(color: Rgb, alpha: f64) -> String {
    let RgbaColor { red, green, blue, .. } = bytes(color);
    let alpha = (alpha * 255.0).round() as u8;
    format!("#{red:02X}{green:02X}{blue:02X}{alpha:02X}")
}

fn contrast(a: Rgb, b: Rgb) -> f64 {
    let (a, b) = (relative_luminance(bytes(a)), relative_luminance(bytes(b)));
    f64::from((a.max(b) + 0.05) / (a.min(b) + 0.05))
}

/// Turn the hue by `degrees` and add `lighter` to the HSL lightness.
fn turn(color: Rgb, degrees: f64, lighter: f64) -> Rgb {
    let [r, g, b] = color.map(|channel| channel / 255.0);
    let (high, low) = (r.max(g).max(b), r.min(g).min(b));
    let (delta, light) = (high - low, (high + low) / 2.0);
    let (mut hue, mut saturation) = (0.0, 0.0);
    if delta > 0.0 {
        saturation = delta / (1.0 - (2.0 * light - 1.0).abs());
        hue = degrees
            + 60.0
                * if high == r {
                    ((g - b) / delta + 6.0) % 6.0
                } else if high == g {
                    (b - r) / delta + 2.0
                } else {
                    (r - g) / delta + 4.0
                };
    }
    let light = (light + lighter).clamp(0.0, 1.0);
    let chroma = (1.0 - (2.0 * light - 1.0).abs()) * saturation;
    [0.0, 8.0, 4.0].map(|n| {
        let k = (n + hue / 30.0 + 12.0) % 12.0;
        (255.0 * (light - chroma / 2.0 * (k - 3.0).min(9.0 - k).clamp(-1.0, 1.0))).round()
    })
}

/// Move a text toward black or white until it reaches 4.5:1 on every background.
fn readable(text: Rgb, backgrounds: &[Rgb]) -> Rgb {
    let worst = |color| {
        backgrounds
            .iter()
            .map(|background| contrast(color, *background))
            .fold(f64::MAX, f64::min)
    };
    if worst(text) >= 4.5 {
        return text;
    }
    let (black, white) = ([0.0; 3], [255.0; 3]);
    let ink = if worst(black) > worst(white) { black } else { white };
    (1..=20)
        .map(|step| mix(text, ink, f64::from(step) / 20.0))
        .find(|color| worst(*color) >= 4.5)
        .unwrap_or(ink)
}

/// The two ends and the middle of a translucent gradient over each background.
fn over(stops: [(Rgb, f64); 2], backgrounds: &[Rgb]) -> Vec<Rgb> {
    let [(from, a), (to, b)] = stops.map(|(color, alpha)| (color, (alpha * 255.0).round() / 255.0));
    let middle = (mix(from, to, 0.5), (a + b) / 2.0);
    [(from, a), middle, (to, b)]
        .into_iter()
        .flat_map(|(color, alpha)| backgrounds.iter().map(move |below| mix(*below, color, alpha)))
        .collect()
}

/// Over a middle tone a tint can leave no readable text at all. Fade it until black or white is.
fn calm(stops: [(Rgb, f64); 2], backgrounds: &[&[Rgb]]) -> [(Rgb, f64); 2] {
    let legible = |stops, below: &[Rgb]| {
        let fills = over(stops, below);
        [[0.0; 3], [255.0; 3]]
            .into_iter()
            .any(|ink| fills.iter().all(|fill| contrast(ink, *fill) >= 4.5))
    };
    (0..10)
        .map(|step| stops.map(|(color, alpha)| (color, alpha * 0.8_f64.powi(step))))
        .find(|stops| backgrounds.iter().all(|below| legible(*stops, below)))
        .unwrap_or(stops.map(|(color, _)| (color, 0.0)))
}

fn layer(dark: bool, accent: &str, ground: Option<&str>, radius: Option<f64>) -> Value {
    let pick = |light: &'static str, night: &'static str| rgb(if dark { night } else { light });
    let by = |light: f64, night: f64| if dark { night } else { light };
    let solid = |color| hex(color, 1.0);
    let (white, black) = ([255.0; 3], [0.0; 3]);
    let a = rgb(accent);

    // Text on the accent. White wins wherever it is readable.
    let on = if contrast(white, a) >= 4.5 { white } else { black };
    let second = if accent.eq_ignore_ascii_case(DEFAULT_ACCENT) {
        rgb("#5558DC")
    } else {
        turn(a, 18.0, 0.0)
    };
    let away = if on == white { black } else { white };
    let second = (0..=20)
        .map(|step| mix(second, away, f64::from(step) / 20.0))
        .find(|color| contrast(on, *color) >= 4.55)
        .unwrap_or(away);

    let ground = ground.map(rgb);
    let (top, low) = match ground {
        Some(ground) => (mix(ground, white, by(0.2, 0.05)), mix(ground, black, by(0.05, 0.18))),
        None => (
            mix(pick("#EDF1F9", "#171B28"), a, by(0.07, 0.09)),
            mix(pick("#DBE1EE", "#0B0E17"), a, by(0.11, 0.05)),
        ),
    };
    let grounds = [top, mix(top, low, 0.5), low];
    let panel = match ground {
        Some(ground) => [by(0.5, 0.12), by(0.3, 0.06)].map(|amount| mix(ground, white, amount)),
        None if dark => [mix(rgb("#252B40"), a, 0.08), mix(rgb("#181D2D"), a, 0.06)],
        None => [white, mix(rgb("#F6F8FD"), a, 0.03)],
    };
    let panels = [panel[0], mix(panel[0], panel[1], 0.5), panel[1]];

    let glass = pick("#FFFFFF", "#BACBFF");
    let letters = [(glass, by(0.98, 0.26)), (glass, by(0.86, 0.19))];
    let letters = calm(letters, &[&grounds]);
    let functions = if dark {
        [(glass, 0.13), (glass, 0.09)]
    } else {
        [(mix(rgb("#5A6C94"), a, 0.6), 0.22), (mix(rgb("#4C6192"), a, 0.6), 0.26)]
    };
    let functions = calm(functions, &[&grounds]);
    let soft = [
        (turn(a, -4.0, by(0.1, 0.02)), by(0.26, 0.42)),
        (turn(a, 20.0, by(0.12, 0.04)), by(0.24, 0.38)),
    ];
    let soft = calm(soft, &[&grounds, &panels]);
    let pressed = if dark { (glass, 0.42) } else { (mix(rgb("#C6D5F7"), a, 0.06), 1.0) };
    let ink = pick("#161D2E", "#F2F5FD");
    let dim = pick("#515C76", "#B3BDD6");
    let bubble = if dark {
        [mix(rgb("#46516F"), a, 0.12), mix(rgb("#363F59"), a, 0.12)]
    } else {
        [white, rgb("#F4F7FF")]
    };

    let letter_faces = over(letters, &grounds);
    let function_faces = over(functions, &grounds);
    let soft_text = mix(a, pick("#081538", "#FFFFFF"), by(0.52, 0.72));
    let bar_selected = solid(readable(soft_text, &over(soft, &grounds)));
    let panel_selected = solid(readable(soft_text, &over(soft, &panels)));
    let bar_text = |color| readable(color, &grounds);
    let panel_text = |color| solid(readable(color, &panels));
    let key_text = |color, faces: &[Rgb]| solid(readable(color, faces));

    let pressed = calm([pressed; 2], &[&grounds])[0];
    let pressed_text = key_text(ink, &over([pressed; 2], &grounds));
    let pressed = hex(pressed.0, pressed.1);

    let stops = |stops: [(Rgb, f64); 2]| json!(stops.map(|(color, alpha)| hex(color, alpha)));
    let face = |fill: [(Rgb, f64); 2], angle: u16| {
        json!({
            "background": hex(fill[0].0, fill[0].1),
            "backgroundGradient": stops(fill),
            "backgroundGradientAngle": angle,
            "borderColor": "transparent",
        })
    };
    // The light and the shadow belong to keys only: toolbar buttons and candidates draw
    // those of the base key.
    let raised = |light: String, shade: String| {
        json!({
            "highlightColor": light, "highlightOffsetY": -1, "highlightBlur": 0,
            "shadowColor": shade, "shadowOffsetY": 1, "shadowBlur": by(1.5, 0.0),
        })
    };
    let join = |parts: &[Value]| {
        let mut all = json!({});
        for part in parts {
            crate::source::merge(&mut all, part);
        }
        all
    };
    let shade = pick("#1C3068", "#01030A");
    let letter_light = if dark { hex(rgb("#D2E0FF"), 0.2) } else { solid(white) };
    let letter = join(&[
        face(letters, 180),
        raised(letter_light, hex(shade, by(0.2, 0.55))),
        json!({"hintForeground": key_text(dim, &letter_faces), "pressedBackground": pressed,
               "pressedForeground": pressed_text}),
    ]);
    let function = join(&[
        face(functions, 180),
        raised(hex(white, by(0.42, 0.12)), hex(shade, by(0.14, 0.45))),
        json!({"foreground": key_text(ink, &function_faces), "hintForeground": key_text(dim, &function_faces),
               "pressedBackground": pressed, "pressedForeground": pressed_text, "fontScale": 1.07}),
    ]);
    let enter = join(&[
        face([(a, 1.0), (second, 1.0)], 135),
        raised(hex(white, by(0.5, 0.3)), hex(second, by(0.42, 0.5))),
        json!({"foreground": solid(on), "hintForeground": solid(on),
               "pressedBackground": solid(mix(a, away, 0.26)), "pressedForeground": solid(on)}),
    ]);
    let state = join(&[
        face(soft, 180),
        json!({"foreground": bar_selected,
               "hintForeground": key_text(dim, &over(soft, &grounds))}),
    ]);

    // Two decimals survive JSON unchanged, so `follow_controls` finds them again.
    let radius_of = |own: f64, share: f64| {
        radius.map_or(own, |radius| (radius * share * 100.0).round() / 100.0)
    };
    let candidate_radius = radius_of(8.0, 9.0 / 13.0);
    let key_radius = radius_of(8.0, 10.0 / 13.0);
    let edge = if dark { hex(rgb("#B4CAFF"), 0.18) } else { hex(rgb("#1F3F86"), 0.15) };
    let drop = pick("#1C3068", "#010309");
    let shadows = |far: (f64, f64, f64), near: f64| {
        json!([
            {"color": hex(drop, far.2), "offsetY": far.0, "blurRadius": far.1},
            {"color": hex(drop, near), "offsetY": 2, "blurRadius": 6},
        ])
    };
    let choice = |text: String, dim: String, selected: &String| {
        json!({
            "foreground": text, "labelColor": dim, "commentColor": dim,
            "selectedBackground": hex(soft[0].0, soft[0].1),
            "selectedBackgroundGradient": stops(soft), "selectedBackgroundGradientAngle": 135,
            "selectedForeground": selected, "selectedLabelColor": selected,
            "selectedCommentColor": selected,
            "borderColor": "transparent", "selectedBorderColor": "transparent",
        })
    };
    // A picked ground stays the solid color for readers without gradients.
    let panel_fill = match ground {
        Some(ground) => solid(ground),
        None => solid(pick("#FBFCFF", "#1B2136")),
    };
    json!({
        "common": {"accentColor": accent},
        "pc": {
            "panel": {
                "background": panel_fill, "backgroundGradient": panel.map(solid),
                "backgroundGradientAngle": 180,
                "highlightColor": if dark { hex(rgb("#D2E0FF"), 0.12) } else { solid(white) },
                "shadowLayers": shadows((12.0, 32.0, by(0.16, 0.5)), by(0.08, 0.4)),
                "borderColor": edge, "cornerRadius": radius_of(12.0, 1.0),
            },
            "candidate": join(&[
                choice(panel_text(ink), panel_text(dim), &panel_selected),
                json!({"hoverBackground": if dark { hex(glass, 0.08) } else { hex(a, 0.07) },
                       "pressedBackground": hex(soft[0].0, soft[0].1),
                       "pressedForeground": panel_selected, "cornerRadius": candidate_radius}),
            ]),
            "navigation": {"foreground": panel_text(dim), "disabledForeground": hex(dim, 0.5), "cornerRadius": radius_of(8.0, 8.0 / 13.0),
                "hoverBackground": if dark { hex(glass, 0.1) } else { hex(a, 0.08) }},
            "modeHint": {"background": panel_fill, "foreground": panel_text(soft_text),
                "borderColor": edge, "cornerRadius": radius_of(10.0, 11.0 / 13.0)},
        },
        "mobile": {
            "keyboard": {
                "background": solid(top), "backgroundGradient": [solid(top), solid(low)],
                "backgroundGradientAngle": 180,
                "key": {
                    "background": hex(letters[0].0, letters[0].1), "backgroundGradient": stops(letters),
                    "backgroundGradientAngle": 180, "foreground": key_text(ink, &letter_faces),
                    "hintForeground": key_text(dim, &letter_faces), "pressedBackground": pressed,
                    "pressedForeground": pressed_text, "cornerRadius": key_radius,
                },
                "keyTypes": {
                    "character": letter, "function": function, "shift": function,
                    "space": join(&[letter.clone(), json!({"foreground": key_text(dim, &letter_faces)})]),
                    "enter": enter,
                },
                "keyClasses": {"accent": function},
                "keyStates": {"selected": state, "shiftOn": state},
                "toolbar": {
                    "foreground": solid(bar_text(pick("#38435E", "#D5DDF2"))),
                    "selectedForeground": bar_selected, "selectedBackground": hex(soft[0].0, soft[0].1),
                    "pressedBackground": hex(soft[0].0, soft[0].1), "buttonCornerRadius": key_radius,
                },
                "floating": {"borderColor": edge},
                "bubble": {
                    "background": solid(bubble[0]), "backgroundGradient": bubble.map(solid),
                    "foreground": key_text(ink, &bubble),
                    "borderColor": if dark { hex(rgb("#B4CAFF"), 0.26) } else { hex(rgb("#1F3F86"), 0.12) },
                    "shadowLayers": shadows((8.0, 24.0, by(0.22, 0.6)), by(0.12, 0.5)),
                },
            },
            "candidateBar": join(&[
                choice(solid(bar_text(ink)), solid(bar_text(dim)), &bar_selected),
                // The expanded rows cover the keys.
                json!({"expandedBackground": solid(top), "preeditForeground": solid(bar_text(pick("#263442", "#EEF3F7"))),
                       "cornerRadius": radius_of(8.0, 8.0 / 13.0)}),
            ]),
        },
    })
}

fn source_value(controls: [Controls; 2]) -> Value {
    let [light, dark] = controls;
    json!({
        "version": THEME_SOURCE_VERSION,
        "meta": {"id": OLD_DEFAULT_THEME_ID, "name": "KeyTao 默认", "appearance": "both"},
        "common": {"font": {"weight": "medium"}},
        "pc": {
            "font": {"size": 17, "labelSize": 12, "commentSize": 13, "preeditSize": 13},
            "panel": {"orientation": "horizontal", "borderWidth": 1, "paddingX": 4, "paddingY": 4,
                "gap": 2, "preeditGap": 2, "preeditPaddingX": 10, "preeditMinHeight": 20.75},
            "candidate": {"commentPosition": "inline", "borderWidth": 0, "paddingX": 10, "paddingY": 4,
                "minHeight": 34, "inlineGap": 6, "labelSuffix": "", "verticalFullWidth": true,
                "background": "transparent"},
            "navigation": {"buttonSize": 28},
            "modeHint": {"textOutlineColor": "transparent", "borderWidth": 1, "width": 40, "height": 32,
                "fontSize": 18},
        },
        "mobile": {
            "keyboard": {
                "key": {"borderWidth": 0, "borderColor": "transparent", "shadowColor": "transparent",
                    "shadowOffsetY": 0, "fontScale": 1.1, "hintFontScale": 1.05, "fontWeight": "regular"},
                "toolbar": {"background": "transparent", "buttonBackground": "transparent",
                    "buttonBorderColor": "transparent", "buttonBorderWidth": 0,
                    "activeBackground": "transparent", "activeBorderColor": "transparent"},
                "enterIcon": true,
                "bubble": {"cornerRadius": 12, "gap": -6, "fontSize": 28},
            },
            "candidateBar": {"itemBackground": "transparent",
                "borderWidth": 0, "selectedBorderWidth": 0, "paddingX": 8, "inlineGap": 6,
                "labelFontSize": 12, "labelSuffix": ""},
        },
        "light": light.layer(false),
        "dark": dark.layer(true),
    })
}

/// The controls of one appearance, as the App, the keyboards and the editor store them.
#[derive(Clone, Default, PartialEq)]
struct Controls {
    accent: Option<String>,
    ground: Option<String>,
    radius: Option<f64>,
}

impl Controls {
    fn of(source: &Value, variant: &str) -> Self {
        let field = |key: &str| {
            [&source[variant]["common"][key], &source["common"][key]]
                .into_iter()
                .find(|value| !value.is_null())
        };
        let color = |key| {
            let value = parse_color(field(key)?.as_str()?)?;
            Some(format!("#{:02X}{:02X}{:02X}", value.red, value.green, value.blue))
        };
        Self {
            accent: color("accentColor"),
            ground: color("backgroundColor"),
            radius: field("cornerRadius").and_then(Value::as_f64),
        }
    }

    fn layer(&self, dark: bool) -> Value {
        let ground = self.ground.as_deref();
        // A picked ground decides between dark and light text in both appearances.
        let dark = ground.map_or(dark, |ground| relative_luminance(bytes(rgb(ground))) < 0.18);
        layer(dark, self.accent.as_deref().unwrap_or(DEFAULT_ACCENT), ground, self.radius)
    }
}

pub(crate) fn source() -> ThemeSource {
    parse_theme_source_json(&source_value(Default::default()).to_string())
        .expect("built-in theme source is valid")
}

const VARIANTS: [&str; 2] = ["light", "dark"];

fn recipe_for(source: &Value) -> Value {
    let controls = VARIANTS.map(|variant| Controls::of(source, variant));
    parse_theme_source_json(&source_value(controls).to_string()).expect("recipe is valid").value
}

/// The bubble has no control of its own, so it tells this recipe from another theme that
/// happens to share a color or a radius.
fn is_recipe(source: &Value, recipe: &Value, variant: &str) -> bool {
    let bubble = |value: &Value| value[variant]["mobile"]["keyboard"]["bubble"].clone();
    bubble(source) == bubble(recipe)
}

pub(crate) fn is_any_recipe(source: &Value) -> bool {
    let recipe = recipe_for(source);
    VARIANTS.iter().any(|variant| is_recipe(source, &recipe, variant))
}

/// Whether the shown accent is the one that this recipe brings. A picked one also stands
/// outside the appearances.
pub(crate) fn brings_accent(source: &Value, ui: &UiTheme) -> bool {
    let own = |color: Option<RgbaColor>| color == parse_color(DEFAULT_ACCENT);
    let dark = ui.effective_color_scheme == EffectiveColorScheme::Dark;
    own(ui.accent_color)
        && !own(source["common"]["accentColor"].as_str().and_then(parse_color))
        && is_recipe(source, &recipe_for(source), VARIANTS[usize::from(dark)])
}

/// Recolor what still has the colors of this recipe after an accent, ground or radius edit.
/// Fields that the user or another theme set are left alone.
pub(crate) fn follow_controls(before: &Value, after: &mut Value) {
    let changed = |variant: &&str| Controls::of(before, variant) != Controls::of(after, variant);
    if !VARIANTS.iter().any(changed) {
        return;
    }
    let (old, new) = (recipe_for(before), recipe_for(after));
    fn follow(before: &Value, after: &mut Value, old: &Value, new: &Value) {
        for (key, old) in old.as_object().into_iter().flatten() {
            let (Some(before), new) = (before.get(key), &new[key]) else {
                continue;
            };
            if old.is_object() {
                follow(before, &mut after[key], old, new);
            } else if before == old {
                after[key] = new.clone();
            }
        }
    }
    for variant in VARIANTS {
        if is_recipe(before, &old, variant) {
            let picked = after[variant]["common"]["accentColor"].clone();
            if !picked.is_null() && picked != before[variant]["common"]["accentColor"] {
                after["common"]["accentColor"] = picked;
            }
            follow(&before[variant], &mut after[variant], &old[variant], &new[variant]);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::source::resolve_theme_source;
    use crate::theme_store::{edit_source_settings, tests::assert_mobile_contrast};
    use crate::EffectiveColorScheme::{Dark, Light};

    /// What the App offers (`options.dart`), then a few harder ones.
    const ACCENTS: [&str; 13] = [
        "#3B73D9", "#0F9F8F", "#D87A32", "#8B5CF6", "#4F46E5", "#0284C7", "#16A34A", "#E5484D",
        "#DB2777", "#475569", "#FFD400", "#101010", "#C2185B",
    ];
    const GROUNDS: [&str; 13] = [
        "#1C1D21", "#1D2230", "#1E2924", "#272230", "#F6F5F2", "#F1ECE4", "#EDF1F6", "#EDF3EE",
        "#F2E9D8", "#1B2A22", "#808080", "#1963C5", "#4D7298",
    ];

    fn edited(accent: Option<&str>, radius: Option<f32>, ground: Option<&str>) -> ThemeSource {
        let own = |color: Option<&str>| color.map(str::to_owned);
        edit_source_settings(source(), own(accent), radius.map(Some), own(ground), None, None).unwrap()
    }

    #[test]
    fn every_field_of_the_recipe_is_known_and_valid() {
        let report = source().report;
        assert!(report.unknown.is_empty(), "{:?}", report.unknown);
        assert!(report.dropped.is_empty(), "{:?}", report.dropped);
        assert!(report.clamped.is_empty(), "{:?}", report.clamped);
    }

    /// Text over every stop of every gradient it can lie on.
    #[test]
    fn text_stays_readable_for_every_accent_and_ground() {
        for accent in ACCENTS {
            for ground in [None].into_iter().chain(GROUNDS.map(Some)) {
                let source = edited(Some(accent), None, ground);
                for scheme in [Light, Dark] {
                    let name = format!("{accent} on {ground:?}");
                    let theme = resolve_theme_source(&source, scheme);
                    assert_mobile_contrast(&name, scheme, &theme.mobile);
                    let own = |value: &Value| crate::source::resolved_color(value).unwrap();
                    let list = |value: &Value| value.as_array().unwrap().iter().map(own).collect::<Vec<_>>();
                    let check = |part: &str, text: RgbaColor, below: &[RgbaColor], fill: &[RgbaColor]| {
                        let of = |c: RgbaColor| [c.red, c.green, c.blue].map(f64::from);
                        for below in below {
                            for fill in fill {
                                let back = mix(of(*below), of(*fill), f64::from(fill.alpha) / 255.0);
                                let ratio = contrast(of(text), back);
                                assert!(ratio >= 4.5, "{name} {scheme:?} {part}: {ratio:.2}");
                            }
                        }
                    };
                    let keyboard = &theme.mobile["keyboard"];
                    let bar = &theme.mobile["candidateBar"];
                    let grounds = list(&keyboard["backgroundGradient"]);
                    let clear = [crate::rgba(0, 0, 0, 0)];
                    for (kind, style) in keyboard["keyTypes"].as_object().unwrap() {
                        if let Some(stops) = style.get("backgroundGradient") {
                            let text = style.get("foreground").unwrap_or(&keyboard["key"]["foreground"]);
                            check(kind, own(text), &grounds, &list(stops));
                            check(kind, own(&style["hintForeground"]), &grounds, &list(stops));
                        }
                    }
                    for kind in ["character", "function", "shift", "space", "enter"] {
                        let style = &keyboard["keyTypes"][kind];
                        let fill = [own(&style["pressedBackground"])];
                        check(&format!("pressed {kind}"), own(&style["pressedForeground"]), &grounds, &fill);
                    }
                    for state in ["selected", "shiftOn"] {
                        let style = &keyboard["keyStates"][state];
                        check(state, own(&style["foreground"]), &grounds, &list(&style["backgroundGradient"]));
                    }
                    for field in ["foreground", "labelColor", "commentColor"] {
                        check(field, own(&bar[field]), &grounds, &clear);
                    }
                    check("toolbar", own(&keyboard["toolbar"]["foreground"]), &grounds, &clear);
                    let soft = list(&bar["selectedBackgroundGradient"]);
                    check("bar", own(&bar["selectedForeground"]), &grounds, &soft);
                    let bubble = &keyboard["bubble"];
                    check("bubble", own(&bubble["foreground"]), &list(&bubble["backgroundGradient"]), &clear);
                    let panel = &theme.panel.background_gradient;
                    let candidate = &theme.candidate;
                    for text in [candidate.foreground, candidate.label_color, candidate.comment_color] {
                        check("panel", text, panel, &clear);
                    }
                    check("mode hint", theme.mode_hint.foreground, panel, &clear);
                    check("selected", candidate.selected_foreground, panel, &candidate.selected_background_gradient);
                }
            }
        }
    }

    /// So one bundled fallback serves every platform.
    #[test]
    fn nothing_is_left_to_a_platform() {
        for scheme in [Light, Dark] {
            let theme = resolve_theme_source(&source(), scheme);
            let layer = &source().value[if scheme == Dark { "dark" } else { "light" }]["mobile"];
            let mut mobile = source().value["mobile"].clone();
            crate::source::merge(&mut mobile, layer);
            let [ios, other] = [true, false].map(|ios| {
                crate::mobile_theme::resolve_mobile_theme_for_platform(&theme, &mobile, scheme == Dark, ios)
            });
            assert_eq!(ios, other);
        }
    }

    #[test]
    fn controls_recolor_the_recipe_and_leave_own_fields_alone() {
        let mut own = source().value;
        own["light"]["pc"]["candidate"]["foreground"] = json!("#123456FF");
        let own = parse_theme_source_json(&own.to_string()).unwrap();
        let edit = |source, accent: &str| {
            edit_source_settings(source, Some(accent.into()), Some(Some(4.0)), None, None, None).unwrap()
        };
        let after = edit(own.clone(), "#0F9F8F");
        let enter = "/light/mobile/keyboard/keyTypes/enter/backgroundGradient/0";
        assert_eq!(after.value.pointer(enter).unwrap(), "#0F9F8FFF");
        assert_eq!(after.value["light"]["pc"]["candidate"]["foreground"], "#123456FF");
        assert_eq!(after.value["light"]["pc"]["candidate"]["cornerRadius"], f64::from(2.77_f32));
        assert_eq!(after.value["dark"]["pc"]["candidate"]["foreground"], "#F2F5FDFF");
        // A second edit still finds the recipe, and clearing both goes back to the start.
        let back = edit_source_settings(
            edit(after, "#D87A32"), Some(String::new()), Some(None), None, None, None,
        )
        .unwrap();
        for scheme in [Light, Dark] {
            let [back, own] = [&back, &own].map(|source| resolve_theme_source(source, scheme));
            assert_eq!(back.mobile, own.mobile);
            assert_eq!(back.panel.corner_radius, own.panel.corner_radius);
        }
        // Another theme that happens to share a radius keeps it.
        let other = json!({"version": 3, "meta": {"id": "my.other", "name": "Other"},
            "light": {"pc": {"candidate": {"cornerRadius": 8}}}});
        let other = edit(parse_theme_source_json(&other.to_string()).unwrap(), "#0F9F8F");
        assert_eq!(other.value["light"]["pc"]["candidate"]["cornerRadius"], 8.0);
    }
}
